import Foundation
import os

// MARK: Options and progress

/// What a Database Analysis looks at.
public struct RedisAnalysisOptions: Hashable, Sendable, Codable {
    /// The logical database (0 in a cluster).
    public var database: Int
    /// What separates namespaces in key names: the first of the connection’s key delimiters.
    public var delimiter: String
    /// Only keys matching this glob-style pattern (`SCAN … MATCH`); nil for every key.
    public var pattern: Data?
    /// Only keys of this type (`SCAN … TYPE`, Redis 6.0 and later); nil for every type.
    public var type: RedisKeyType?
    /// The most keys sampled on each primary.
    public var sampleSize: Int

    public init(database: Int = 0, delimiter: String = ":", pattern: Data? = nil, type: RedisKeyType? = nil, sampleSize: Int = RedisAnalysis.defaultSampleSize) {
        self.database = database
        self.delimiter = delimiter
        self.pattern = pattern
        self.type = type
        self.sampleSize = max(1, sampleSize)
    }

    /// The options for a connection: its first key delimiter, in `database` (else the connection’s own).
    public init(profile: RedisProfile, database: Int? = nil) {
        self.init(database: database ?? profile.database, delimiter: profile.keyDelimiters.first ?? ":")
    }
}

/// How far an analysis has got, node by node.
public struct RedisAnalysisProgress: Hashable, Sendable {
    /// What a node’s analysis is doing.
    public enum Phase: String, Hashable, Sendable {
        case waiting
        /// Counting the node’s keys (`DBSIZE`).
        case counting
        /// Finding keys (`SCAN`).
        case scanning
        /// Reading each key’s type, size, length and expiry.
        case measuring
        /// Looking for tips.
        case reviewing
        case finished
        /// The node couldn’t be analyzed; `problem` says why.
        case failed
    }

    /// One primary’s progress.
    public struct Node: Hashable, Sendable, Identifiable {
        /// The primary.
        public var node: RedisNode
        /// What it’s doing now.
        public var phase: Phase
        /// Its keys in the database (`DBSIZE`), once counted.
        public var totalKeys: Int64?
        /// `SCAN` calls made so far.
        public var scanCalls: Int
        /// Keys found for the sample so far.
        public var keysFound: Int
        /// Keys measured so far.
        public var keysMeasured: Int
        /// Why it couldn’t be analyzed, when it couldn’t.
        public var problem: String?

        public var id: String { node.id }

        public init(node: RedisNode, phase: Phase = .waiting, totalKeys: Int64? = nil, scanCalls: Int = 0, keysFound: Int = 0, keysMeasured: Int = 0,
                    problem: String? = nil) {
            self.node = node
            self.phase = phase
            self.totalKeys = totalKeys
            self.scanCalls = scanCalls
            self.keysFound = keysFound
            self.keysMeasured = keysMeasured
            self.problem = problem
        }
    }

    /// Each primary’s progress.
    public var nodes: [Node]
    /// The most keys sampled on each primary.
    public var sampleSize: Int

    public init(nodes: [Node], sampleSize: Int) {
        self.nodes = nodes
        self.sampleSize = sampleSize
    }

    /// Keys measured so far, on every node.
    public var keysMeasured: Int { nodes.reduce(0) { $0 + $1.keysMeasured } }

    /// How much is done (0…1): keys measured over the keys each node will measure (its sample, or fewer when it has
    /// fewer keys).
    public var fraction: Double {
        var done = 0.0
        var target = 0.0
        for node in nodes {
            let finished = node.phase == .finished || node.phase == .failed
            let expected: Int
            if finished || node.phase == .measuring || node.phase == .reviewing {
                expected = node.keysFound
            } else {
                expected = min(sampleSize, node.totalKeys.map { Int(clamping: $0) } ?? sampleSize)
            }
            target += Double(max(expected, finished ? 0 : 1))
            done += Double(finished ? max(expected, 0) : min(node.keysMeasured, expected))
        }
        return target > 0 ? min(done / target, 1) : 1
    }
}

/// Why an analysis can’t run.
public enum RedisAnalysisError: Error, Hashable, Sendable, LocalizedError {
    case typeFilterNeedsRedis6

    public var errorDescription: String? {
        switch self {
        case .typeFilterNeedsRedis6: "Analyzing keys of one type needs Redis 6.0 or later. Analyze every type instead."
        }
    }
}

// MARK: Analysis

/// Database Analysis: a sample of up to 10,000 keys from each primary (all of a cluster’s at once), each key’s type,
/// memory, length and expiry, and the report and tips made from them.
///
/// Keys come from the start of `SCAN`’s order, 2,000 at a time. Memory is measured exactly (`MEMORY USAGE … SAMPLES
/// 0`), except for hashes, lists, sets, sorted sets and streams of more than 50,000 elements, whose exact measure would
/// hold up the server: those are estimated from 1,000 of their elements, and the report counts them.
public enum RedisAnalysis {
    /// The most keys sampled on each primary, unless the options say otherwise.
    public static let defaultSampleSize = 10_000
    /// How many keys each `SCAN` asks for.
    public static let scanCount = 2_000
    /// Collections with more elements than this have their memory estimated rather than measured exactly.
    public static let exactMemoryLimit: Int64 = 50_000
    /// The elements an estimate looks at.
    public static let estimateSamples = 1_000
    /// Keys measured in one round trip.
    static let batchSize = 500

    /// Runs an analysis and returns its report, telling `progress` (from any thread) as it goes. Cancelling the task
    /// stops it, throwing `CancellationError`. A primary that fails is described in the report’s nodes; when every one
    /// fails, the first error is thrown.
    public static func run(options: RedisAnalysisOptions, session: any RedisSession,
                           progress: @escaping @Sendable (RedisAnalysisProgress) -> Void = { _ in }) async throws -> RedisAnalysisReport {
        if options.type != nil, !session.server.capabilities.scanType { throw RedisAnalysisError.typeFilterNeedsRedis6 }
        let started = Date()
        let clock = ContinuousClock.now
        let topology = await session.topology
        let isCluster = topology.isCluster
        let nodes = isCluster ? topology.primaries : Array(topology.primaries.prefix(1))
        let database = isCluster ? 0 : options.database
        let tracker = RedisAnalysisTracker(nodes: nodes, sampleSize: options.sampleSize, report: progress)
        tracker.publish()

        let outcomes = try await withThrowingTaskGroup(of: (Int, RedisAnalysisNodeResult, (any Error)?).self) { group in
            for (index, node) in nodes.enumerated() {
                group.addTask {
                    do {
                        let result = try await sample(node, isFirst: index == 0, options: options, database: database, session: session, tracker: tracker)
                        return (index, result, nil)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        tracker.update(node) { $0.phase = .failed; $0.problem = RedisMonitorSupport.describe(error) }
                        return (index, RedisAnalysisNodeResult(node: node, problem: RedisMonitorSupport.describe(error)), error)
                    }
                }
            }
            var outcomes = [(RedisAnalysisNodeResult, (any Error)?)?](repeating: nil, count: nodes.count)
            for try await (index, result, error) in group { outcomes[index] = (result, error) }
            return outcomes.compactMap { $0 }
        }
        try Task.checkCancellation()
        if let firstError = outcomes.first?.1, outcomes.allSatisfy({ $0.1 != nil }) { throw firstError }

        let results = outcomes.map(\.0)
        let totals = results.compactMap(\.totalKeys)
        let recommendations = RedisRecommendations.analysis(results.map(\.evidence), totalKeys: totals.isEmpty ? nil : totals.reduce(0, +),
                                                            isCluster: isCluster, serverVersion: session.server.version)
        let elapsed = clock.duration(to: .now)
        return RedisAnalysisReport.build(connectionID: session.profile.id, createdAt: started,
                                         duration: Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18,
                                         options: options, nodes: results, recommendations: recommendations)
    }

    // MARK: One node

    static func sample(_ node: RedisNode, isFirst: Bool, options: RedisAnalysisOptions, database: Int, session: any RedisSession,
                       tracker: RedisAnalysisTracker) async throws -> RedisAnalysisNodeResult {
        var result = RedisAnalysisNodeResult(node: node)
        tracker.update(node) { $0.phase = .counting }
        result.totalKeys = await count(node, database: database, session: session)
        let total = result.totalKeys
        tracker.update(node) { $0.totalKeys = total; $0.phase = .scanning }

        let (keys, calls, complete) = try await scan(node, options: options, database: database, session: session, tracker: tracker)
        result.scanCalls = calls
        result.isComplete = complete
        let found = keys.count
        tracker.update(node) { $0.keysFound = found; $0.phase = .measuring }

        let memoryUsage = session.server.capabilities.memoryUsage
        for start in stride(from: 0, to: keys.count, by: batchSize) {
            try Task.checkCancellation()
            let chunk = Array(keys[start..<min(start + batchSize, keys.count)])
            let (measured, memoryAnswered) = try await measure(chunk, node: node, database: database, session: session, memoryUsage: memoryUsage)
            result.keys += measured
            result.memoryMeasured = result.memoryMeasured || memoryAnswered
            let done = start + chunk.count
            tracker.update(node) { $0.keysMeasured = done }
        }

        tracker.update(node) { $0.phase = .reviewing }
        result.evidence = await evidence(for: result.keys, isFirst: isFirst, node: node, database: database, session: session)
        tracker.update(node) { $0.phase = .finished }
        return result
    }

    /// The node’s keys in the database: `DBSIZE`, else INFO’s keyspace line; nil when neither answers.
    static func count(_ node: RedisNode, database: Int, session: any RedisSession) async -> Int64? {
        if let size = try? await session.send(RedisCommand("DBSIZE"), database: database, on: node).int { return size }
        guard let reply = try? await session.send(RedisCommand("INFO", "keyspace"), database: database, on: node) else { return nil }
        let info = RedisInfo(parsing: RedisMonitorSupport.text(reply) ?? "")
        guard info.section("Keyspace") != nil else { return nil }
        return Int64(info.keyspace.first { $0.database == database }?.keys ?? 0)
    }

    /// Keys from the start of `SCAN`’s order, each once, up to the sample size: the keys, the SCAN calls made, and
    /// whether the scan went through every key.
    static func scan(_ node: RedisNode, options: RedisAnalysisOptions, database: Int, session: any RedisSession,
                     tracker: RedisAnalysisTracker) async throws -> (keys: [Data], calls: Int, complete: Bool) {
        let finished = Data("0".utf8)
        var cursor = finished
        var seen: Set<Data> = []
        var keys: [Data] = []
        var calls = 0
        var leftOut = false
        repeat {
            try Task.checkCancellation()
            var command = RedisCommand("SCAN", RedisArgument(cursor), "MATCH", RedisArgument(options.pattern ?? Data("*".utf8)), "COUNT",
                                       RedisArgument(scanCount))
            if let type = options.type { command.arguments += [Data("TYPE".utf8), Data(type.rawValue.utf8)] }
            let reply = try await session.send(command, database: database, on: node)
            guard let parts = reply.elements, parts.count == 2, let next = parts[0].data, let batch = parts[1].elements else {
                throw DatabaseError.invalidReply(InvalidReplyError(field: "SCAN"))
            }
            cursor = next
            calls += 1
            for name in batch.compactMap(\.data) where seen.insert(name).inserted {
                if keys.count < options.sampleSize { keys.append(name) } else { leftOut = true }
            }
            let found = keys.count
            let made = calls
            tracker.update(node) { $0.scanCalls = made; $0.keysFound = found }
        } while cursor != finished && keys.count < options.sampleSize
        return (keys, calls, cursor == finished && !leftOut)
    }

    /// Each key’s type and expiry, then its length, then its memory, a round trip each (JSON documents take one more,
    /// for their length). Keys that vanished since the scan are left out.
    static func measure(_ names: [Data], node: RedisNode, database: Int, session: any RedisSession,
                        memoryUsage: Bool) async throws -> (keys: [RedisAnalysisKey], memoryAnswered: Bool) {
        let first = try await session.pipeline(names.flatMap { [RedisCommand("TYPE", RedisArgument($0)), RedisCommand("PTTL", RedisArgument($0))] },
                                               database: database, on: node)
        var keys: [RedisAnalysisKey] = []
        for (index, name) in names.enumerated() {
            guard first.count > 2 * index + 1, first[2 * index].error == nil, let type = first[2 * index].string, type != "none" else { continue }
            keys.append(RedisAnalysisKey(name: name, type: RedisKeyType(rawValue: type), ttl: first[2 * index + 1].int ?? -1, node: node.address))
        }

        var commands: [RedisCommand] = []
        var owners: [Int] = []
        for (index, key) in keys.enumerated() {
            if let command = lengthCommand(for: key) {
                commands.append(command)
                owners.append(index)
            }
        }
        let lengths = commands.isEmpty ? [] : try await session.pipeline(commands, database: database, on: node)
        var documents: [(index: Int, command: RedisCommand)] = []
        for (position, index) in owners.enumerated() where position < lengths.count {
            let reply = lengths[position]
            guard reply.error == nil else { continue }
            switch keys[index].type {
            case .json:
                if let command = jsonLengthCommand(rootType: reply, name: keys[index].name) { documents.append((index, command)) }
            case .timeSeries:
                keys[index].length = reply.field("totalSamples")?.int
            case .graph:
                keys[index].length = graphCount(reply)
            default:
                keys[index].length = reply.int ?? reply.elements?.first?.int
            }
        }
        if !documents.isEmpty {
            let replies = try await session.pipeline(documents.map(\.command), database: database, on: node)
            for (document, reply) in zip(documents, replies) where reply.error == nil {
                keys[document.index].length = reply.int ?? reply.elements?.first?.int
            }
        }

        guard memoryUsage, !keys.isEmpty else { return (keys, false) }
        let estimated = keys.map { key in
            [.hash, .list, .set, .sortedSet, .stream].contains(key.type) && (key.length ?? 0) > exactMemoryLimit
        }
        let memoryCommands = zip(keys, estimated).map { key, estimate in
            RedisCommand("MEMORY", "USAGE", RedisArgument(key.name), "SAMPLES", RedisArgument(estimate ? estimateSamples : 0))
        }
        let memory = try await session.pipeline(memoryCommands, database: database, on: node)
        var answered = false
        for index in keys.indices where index < memory.count {
            guard memory[index].error == nil, let bytes = memory[index].int else { continue }
            keys[index].memory = bytes
            keys[index].memoryIsEstimate = estimated[index]
            answered = true
        }
        return (keys, answered)
    }

    /// The command that gives a key’s length, by its type; nil for types without one.
    static func lengthCommand(for key: RedisAnalysisKey) -> RedisCommand? {
        let name = RedisArgument(key.name)
        switch key.type {
        case .string: return RedisCommand("STRLEN", name)
        case .hash: return RedisCommand("HLEN", name)
        case .list: return RedisCommand("LLEN", name)
        case .set: return RedisCommand("SCARD", name)
        case .sortedSet: return RedisCommand("ZCARD", name)
        case .stream: return RedisCommand("XLEN", name)
        case .json: return RedisCommand("JSON.TYPE", name)
        case .timeSeries: return RedisCommand("TS.INFO", name)
        case .graph: return RedisCommand("GRAPH.QUERY", name, "MATCH (r) RETURN count(r)", "--compact")
        case .vectorSet: return RedisCommand("VCARD", name)
        default: return nil
        }
    }

    /// A JSON document’s top-level size, by the type `JSON.TYPE` gave its root: members of an object or array, or a
    /// string’s length.
    static func jsonLengthCommand(rootType reply: RedisValue, name: Data) -> RedisCommand? {
        let type = reply.string ?? reply.elements?.first?.string ?? reply.elements?.first?.elements?.first?.string
        switch type {
        case "object": return RedisCommand("JSON.OBJLEN", RedisArgument(name))
        case "array": return RedisCommand("JSON.ARRLEN", RedisArgument(name))
        case "string": return RedisCommand("JSON.STRLEN", RedisArgument(name))
        default: return nil
        }
    }

    /// The count a graph query returned: in its rows’ first row’s first value, plain or as `[type, value]`.
    static func graphCount(_ reply: RedisValue) -> Int64? {
        guard let parts = reply.elements, parts.count >= 2, let value = parts[1].elements?.first?.elements?.first else { return nil }
        return value.int ?? value.elements?.last?.int
    }

    // MARK: Evidence for tips

    /// What the tips need from a node beyond its sample: its INFO, its search indexes, its user list (first node only),
    /// its compact-encoding limits for the types sampled, and checks of up to 100 sorted sets for timestamps and for
    /// members that name hashes or JSON documents. Anything refused is left out.
    static func evidence(for keys: [RedisAnalysisKey], isFirst: Bool, node: RedisNode, database: Int,
                         session: any RedisSession) async -> RedisRecommendationEvidence {
        var evidence = RedisRecommendationEvidence(keys: keys)
        if let reply = try? await session.send(RedisCommand("INFO"), database: database, on: node) {
            evidence.info = RedisInfo(parsing: RedisMonitorSupport.text(reply) ?? "")
        }
        evidence.searchIndexCount = (try? await session.send(RedisCommand("FT._LIST"), database: database, on: node))?.elements?.count
        if isFirst {
            evidence.aclRules = (try? await session.send(RedisCommand("ACL", "LIST"), database: database, on: node))?.elements?.compactMap(\.string)
        }
        let types = Set(keys.map(\.type))
        let listpack = session.server.version >= RedisVersion(7)
        func setting(_ name: String) async -> Int64? {
            guard let reply = try? await session.send(RedisCommand("CONFIG", "GET", RedisArgument(name)), database: database, on: node) else { return nil }
            return RedisMonitorSupport.configPairs(reply).first { $0.name == name }.flatMap { Int64($0.value) }
        }
        if types.contains(.set) { evidence.setMaxIntsetEntries = await setting("set-max-intset-entries") }
        if types.contains(.hash) { evidence.hashMaxEntries = await setting(listpack ? "hash-max-listpack-entries" : "hash-max-ziplist-entries") }
        if types.contains(.sortedSet) { evidence.sortedSetMaxEntries = await setting(listpack ? "zset-max-listpack-entries" : "zset-max-ziplist-entries") }

        let sortedSets = keys.filter { $0.type == .sortedSet }.map(\.name)
        let timeCandidates = Array(sortedSets.prefix(RedisRecommendationThresholds.timeSeriesSortedSets))
        if !timeCandidates.isEmpty,
           let replies = try? await session.pipeline(timeCandidates.map { RedisCommand("ZSCAN", RedisArgument($0), "0", "COUNT", "2") }, database: database,
                                                     on: node) {
            for (name, reply) in zip(timeCandidates, replies) {
                guard let items = reply.elements, items.count == 2, let members = items[1].elements, let member = members.first else { continue }
                let score = members.count > 1 ? members[1].string : nil
                if RedisRecommendations.looksLikeTimestamp(member.string ?? "") || score.map(RedisRecommendations.looksLikeTimestamp) == true {
                    evidence.timestampSortedSet = name
                    break
                }
            }
        }
        let indexCandidates = Array(sortedSets.prefix(RedisRecommendationThresholds.indexSortedSets))
        if !indexCandidates.isEmpty,
           let firsts = try? await session.pipeline(indexCandidates.map { RedisCommand("ZRANGE", RedisArgument($0), "0", "0") }, database: database, on: node) {
            let members = zip(indexCandidates, firsts).compactMap { name, reply in reply.elements?.first?.data.map { (name, $0) } }
            // A member can name a key on another node, so these go where the session routes each key.
            if !members.isEmpty, let types = try? await session.pipeline(members.map { RedisCommand("TYPE", RedisArgument($0.1)) }, database: database) {
                for (member, reply) in zip(members, types) where reply.string == RedisKeyType.hash.rawValue || reply.string == RedisKeyType.json.rawValue {
                    evidence.indexSortedSet = member.0
                    break
                }
            }
        }
        return evidence
    }
}

/// Keeps an analysis’ progress and tells the caller each change.
final class RedisAnalysisTracker: Sendable {
    private let state: OSAllocatedUnfairLock<RedisAnalysisProgress>
    private let report: @Sendable (RedisAnalysisProgress) -> Void

    init(nodes: [RedisNode], sampleSize: Int, report: @escaping @Sendable (RedisAnalysisProgress) -> Void) {
        state = OSAllocatedUnfairLock(initialState: RedisAnalysisProgress(nodes: nodes.map { RedisAnalysisProgress.Node(node: $0) }, sampleSize: sampleSize))
        self.report = report
    }

    func update(_ node: RedisNode, _ change: @Sendable (inout RedisAnalysisProgress.Node) -> Void) {
        let snapshot = state.withLock { progress -> RedisAnalysisProgress in
            if let index = progress.nodes.firstIndex(where: { $0.node == node }) { change(&progress.nodes[index]) }
            return progress
        }
        report(snapshot)
    }

    func publish() {
        report(state.withLock { $0 })
    }
}
