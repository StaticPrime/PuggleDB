import Foundation
import os

// MARK: Overview

/// What the metrics strip shows: one reading of the server, or of every node of a cluster, from `INFO`.
///
/// A metric is nil (hidden) when any node that answered lacks it, so a cluster never shows a total that leaves a node
/// out without saying so. In a cluster, CPU, commands per second and network traffic add up every node, replicas
/// included; memory and keys add up the primaries (their copies on replicas would count twice); connected clients is
/// the median node’s count.
public struct RedisOverview: Hashable, Sendable {
    /// CPU use, which takes two readings to work out.
    public enum CPU: Hashable, Sendable {
        /// The server doesn’t report CPU time (INFO is restricted, or a proxy or managed service reports none).
        case unavailable
        /// The first reading since polling started: CPU use is worked out from the next one on.
        case calculating
        /// Percent of one core, added up over the nodes, and the most they could use together: 100 for each I/O
        /// thread each node runs (`io-threads`).
        case percent(Double, maximum: Double)

        /// The percentage, when there is one.
        public var percentValue: Double? {
            if case .percent(let value, _) = self { value } else { nil }
        }
    }

    /// When the reading was taken.
    public var date: Date
    /// The server’s version (in a cluster, the first node’s).
    public var version: RedisVersion?
    /// The server’s name for itself ("redis"; other servers that speak its protocol give their own).
    public var serverName: String
    /// Standalone, cluster or Sentinel.
    public var mode: RedisServerInfo.Mode
    /// The server’s role, outside a cluster: a primary, or a replica of another server.
    public var role: RedisNode.Role?
    /// How long the server has run, in seconds: in a cluster, the node that has run longest.
    public var uptimeSeconds: Int64?
    /// The user may not run INFO (or it’s renamed or turned off), so every metric is hidden.
    public var isRestricted: Bool
    /// CPU use since the previous reading.
    public var cpu: CPU
    /// Commands per second, as the server measures them (`instantaneous_ops_per_sec`).
    public var commandsPerSecond: Double?
    /// Network traffic in, in kilobits per second (`instantaneous_input_kbps`), fractions kept.
    public var networkInputKbps: Double?
    /// Network traffic out, in kilobits per second (`instantaneous_output_kbps`), fractions kept.
    public var networkOutputKbps: Double?
    /// Bytes of memory used (`used_memory`).
    public var usedMemory: Int64?
    /// The most memory used since the server started (`used_memory_peak`).
    public var peakMemory: Int64?
    /// The memory limit (`maxmemory`); 0 when there’s none.
    public var maxMemory: Int64?
    /// Memory the system gave the server for each byte the server uses (`mem_fragmentation_ratio`); for several
    /// primaries, their ratios weighted by the memory each uses.
    public var fragmentationRatio: Double?
    /// Keys in every logical database: INFO’s keyspace section, or in a cluster each primary’s `DBSIZE`.
    public var totalKeys: Int64?
    /// Each logical database that has keys (outside a cluster).
    public var keyspace: [RedisKeyspaceEntry]
    /// The logical database the window shows.
    public var database: Int
    /// Keys in that database, outside a cluster.
    public var keysInDatabase: Int64?
    /// Connected clients: in a cluster, the median node’s count, which can end in .5.
    public var connectedClients: Double?
    /// Each node’s own numbers.
    public var nodes: [RedisOverviewNode]
    /// Nodes that didn’t answer, while others did; their numbers are left out of the totals above.
    public var problems: [RedisMonitorNodeProblem]

    public init(date: Date = Date(), version: RedisVersion? = nil, serverName: String = "redis", mode: RedisServerInfo.Mode = .standalone,
                role: RedisNode.Role? = nil, uptimeSeconds: Int64? = nil, isRestricted: Bool = false, cpu: CPU = .unavailable,
                commandsPerSecond: Double? = nil, networkInputKbps: Double? = nil, networkOutputKbps: Double? = nil, usedMemory: Int64? = nil,
                peakMemory: Int64? = nil, maxMemory: Int64? = nil, fragmentationRatio: Double? = nil, totalKeys: Int64? = nil,
                keyspace: [RedisKeyspaceEntry] = [], database: Int = 0, keysInDatabase: Int64? = nil, connectedClients: Double? = nil,
                nodes: [RedisOverviewNode] = [], problems: [RedisMonitorNodeProblem] = []) {
        self.date = date
        self.version = version
        self.serverName = serverName
        self.mode = mode
        self.role = role
        self.uptimeSeconds = uptimeSeconds
        self.isRestricted = isRestricted
        self.cpu = cpu
        self.commandsPerSecond = commandsPerSecond
        self.networkInputKbps = networkInputKbps
        self.networkOutputKbps = networkOutputKbps
        self.usedMemory = usedMemory
        self.peakMemory = peakMemory
        self.maxMemory = maxMemory
        self.fragmentationRatio = fragmentationRatio
        self.totalKeys = totalKeys
        self.keyspace = keyspace
        self.database = database
        self.keysInDatabase = keysInDatabase
        self.connectedClients = connectedClients
        self.nodes = nodes
        self.problems = problems
    }

    /// Whether any metric is shown. With none (INFO refused everywhere), the strip is empty and polling can stop.
    public var hasMetrics: Bool {
        cpu != .unavailable || commandsPerSecond != nil || usedMemory != nil || totalKeys != nil || connectedClients != nil
    }
}

/// One node’s part of an overview.
public struct RedisOverviewNode: Hashable, Sendable, Identifiable {
    /// The node.
    public var node: RedisNode
    /// The node’s role as INFO gives it (`role:master`, `role:slave`).
    public var role: RedisNode.Role?
    /// The node’s CPU use since its previous reading.
    public var cpu: RedisOverview.CPU
    /// The node’s `io-threads` setting (1 when it can’t be read).
    public var ioThreads: Int
    /// Its commands per second.
    public var commandsPerSecond: Double?
    /// Its network traffic in, in kilobits per second.
    public var networkInputKbps: Double?
    /// Its network traffic out, in kilobits per second.
    public var networkOutputKbps: Double?
    /// Bytes of memory it uses.
    public var usedMemory: Int64?
    /// Keys on it: `DBSIZE` for a cluster primary, else its keyspace section.
    public var keys: Int64?
    /// Clients connected to it.
    public var connectedClients: Int?
    /// Seconds since it started.
    public var uptimeSeconds: Int64?
    /// Its version.
    public var version: RedisVersion?
    /// INFO as the node sent it; nil when it was refused.
    public var info: RedisInfo?

    public var id: String { node.id }

    public init(node: RedisNode, role: RedisNode.Role? = nil, cpu: RedisOverview.CPU = .unavailable, ioThreads: Int = 1, commandsPerSecond: Double? = nil,
                networkInputKbps: Double? = nil, networkOutputKbps: Double? = nil, usedMemory: Int64? = nil, keys: Int64? = nil,
                connectedClients: Int? = nil, uptimeSeconds: Int64? = nil, version: RedisVersion? = nil, info: RedisInfo? = nil) {
        self.node = node
        self.role = role
        self.cpu = cpu
        self.ioThreads = ioThreads
        self.commandsPerSecond = commandsPerSecond
        self.networkInputKbps = networkInputKbps
        self.networkOutputKbps = networkOutputKbps
        self.usedMemory = usedMemory
        self.keys = keys
        self.connectedClients = connectedClients
        self.uptimeSeconds = uptimeSeconds
        self.version = version
        self.info = info
    }
}

/// One reading’s numbers, for the metrics strip’s sparklines. A metric the reading hid is nil, which a chart draws as
/// a gap.
public struct RedisMetricsPoint: Hashable, Sendable, Identifiable {
    /// When the reading was taken.
    public var date: Date
    /// CPU use in percent of one core; nil while it’s worked out, or hidden.
    public var cpuPercent: Double?
    /// Commands per second.
    public var commandsPerSecond: Double?
    /// Network traffic in, in kilobits per second.
    public var networkInputKbps: Double?
    /// Network traffic out, in kilobits per second.
    public var networkOutputKbps: Double?
    /// Bytes of memory used.
    public var usedMemory: Int64?
    /// Keys in every logical database.
    public var totalKeys: Int64?
    /// Connected clients (in a cluster, the median node’s).
    public var connectedClients: Double?

    public var id: Date { date }

    public init(date: Date, cpuPercent: Double? = nil, commandsPerSecond: Double? = nil, networkInputKbps: Double? = nil, networkOutputKbps: Double? = nil,
                usedMemory: Int64? = nil, totalKeys: Int64? = nil, connectedClients: Double? = nil) {
        self.date = date
        self.cpuPercent = cpuPercent
        self.commandsPerSecond = commandsPerSecond
        self.networkInputKbps = networkInputKbps
        self.networkOutputKbps = networkOutputKbps
        self.usedMemory = usedMemory
        self.totalKeys = totalKeys
        self.connectedClients = connectedClients
    }

    /// The numbers of a reading.
    public init(_ overview: RedisOverview) {
        self.init(date: overview.date, cpuPercent: overview.cpu.percentValue, commandsPerSecond: overview.commandsPerSecond,
                  networkInputKbps: overview.networkInputKbps, networkOutputKbps: overview.networkOutputKbps, usedMemory: overview.usedMemory,
                  totalKeys: overview.totalKeys, connectedClients: overview.connectedClients)
    }
}

// MARK: Sampler

/// Takes the metrics strip’s readings: `INFO` from the server (from every node of a cluster, replicas included, at
/// once), `DBSIZE` from each cluster primary, and each node’s `io-threads` setting the first time it’s seen. CPU use is
/// the CPU time the server reports (`used_cpu_sys` + `used_cpu_user`) that passed between two readings, over the time
/// that passed on this Mac’s clock between them.
///
/// Keep one sampler for a session’s life, so `io-threads` is asked once, and call `reset()` when polling starts again
/// after a pause, so the first CPU figure doesn’t average over the pause.
public final class RedisOverviewSampler: Sendable {
    /// How often the strip refreshes unless the user changes it: every 5 seconds.
    public static let defaultRefreshInterval: TimeInterval = 5
    /// The refresh intervals a user may choose.
    public static let refreshIntervals: ClosedRange<TimeInterval> = 1...999.9
    /// Readings kept for the sparklines: ten minutes at the default interval.
    public static let defaultHistoryLength = 120

    /// An interval the user typed, made valid: rounded to a tenth of a second and kept within 1…999.9 seconds.
    public static func validRefreshInterval(_ seconds: TimeInterval) -> TimeInterval {
        guard seconds.isFinite else { return defaultRefreshInterval }
        let rounded = (seconds * 10).rounded() / 10
        return min(max(rounded, refreshIntervals.lowerBound), refreshIntervals.upperBound)
    }

    private struct Baseline: Sendable {
        var time: ContinuousClock.Instant
        var cpuSeconds: Double
        var runID: String?
    }

    private struct State: Sendable {
        var baselines: [String: Baseline] = [:]
        var ioThreads: [String: Int] = [:]
        /// What `HELLO` said when INFO was refused, asked once.
        var hello: RedisOverviewHello?
        var askedHello = false
        var history: RedisMonitorRing<RedisMetricsPoint>
    }

    /// The session it reads.
    public let session: any RedisSession
    /// The logical database the window shows, for its key count.
    public let database: Int
    private let state: OSAllocatedUnfairLock<State>
    private let now: @Sendable () -> ContinuousClock.Instant
    private let today: @Sendable () -> Date

    /// A sampler for `session` showing `database`’s keys, keeping `historyLength` readings for the sparklines.
    public convenience init(session: any RedisSession, database: Int, historyLength: Int = RedisOverviewSampler.defaultHistoryLength) {
        self.init(session: session, database: database, historyLength: historyLength, now: { ContinuousClock.now }, today: { Date() })
    }

    init(session: any RedisSession, database: Int, historyLength: Int, now: @escaping @Sendable () -> ContinuousClock.Instant,
         today: @escaping @Sendable () -> Date) {
        self.session = session
        self.database = database
        self.now = now
        self.today = today
        state = OSAllocatedUnfairLock(initialState: State(history: RedisMonitorRing(capacity: historyLength)))
    }

    /// Forgets the previous CPU readings, so the next reading’s CPU says `.calculating`. Call it when polling starts
    /// again.
    public func reset() {
        state.withLock { $0.baselines.removeAll() }
    }

    /// The readings so far, oldest first, up to the history length.
    public var history: [RedisMetricsPoint] {
        state.withLock { $0.history.elements }
    }

    /// Forgets the readings kept for the sparklines.
    public func clearHistory() {
        state.withLock { $0.history.removeAll() }
    }

    /// Takes a reading. Throws only when no node answered at all (the connection is lost, or every node is
    /// unreachable); a refused INFO gives an overview with `isRestricted` set and its metrics hidden, and nodes that
    /// didn’t answer while others did are listed in `problems`.
    public func sample() async throws -> RedisOverview {
        let session = session
        let topology = await session.topology
        let isCluster = topology.isCluster
        let nodes = isCluster ? topology.nodes : Array(topology.primaries.prefix(1))
        let database = isCluster ? 0 : self.database
        let knownThreads = state.withLock { $0.ioThreads }
        let now = now
        let outcomes = await RedisMonitorSupport.eachNode(nodes) { node in
            try await Self.read(node: node, session: session, database: database, isCluster: isCluster,
                                asksThreads: knownThreads[node.address] == nil, now: now)
        }
        var readings: [RedisOverviewReading] = []
        var problems: [RedisMonitorNodeProblem] = []
        var firstError: (any Error)?
        for (node, result) in outcomes {
            switch result {
            case .success(let reading): readings.append(reading)
            case .failure(let error):
                if error is CancellationError { throw error }
                firstError = firstError ?? error
                problems.append(RedisMonitorSupport.problem(on: node, error))
            }
        }
        if readings.isEmpty, let firstError { throw firstError }

        var hello = state.withLock { $0.hello }
        if let first = readings.first, readings.allSatisfy({ $0.info == nil }), !state.withLock({ $0.askedHello }) {
            hello = await Self.hello(node: first.node, session: session, database: database)
            let answer = hello
            state.withLock { state in
                state.askedHello = true
                state.hello = answer
            }
        }
        let answered = readings
        let (cpus, threads) = state.withLock { state -> ([RedisOverview.CPU], [Int]) in
            var cpus: [RedisOverview.CPU] = []
            var threads: [Int] = []
            for reading in answered {
                if let asked = reading.ioThreads { state.ioThreads[reading.node.address] = asked }
                let nodeThreads = state.ioThreads[reading.node.address] ?? 1
                threads.append(nodeThreads)
                cpus.append(Self.cpu(reading, ioThreads: nodeThreads, baselines: &state.baselines))
            }
            return (cpus, threads)
        }
        let overview = Self.aggregate(readings: readings, cpus: cpus, ioThreads: threads, isCluster: isCluster, database: self.database,
                                      server: session.server, hello: hello, problems: problems, date: today())
        state.withLock { $0.history.append(RedisMetricsPoint(overview)) }
        return overview
    }

    // MARK: Reading

    /// One node’s INFO, its `DBSIZE` when it’s a cluster primary, and its `io-threads` when asked.
    static func read(node: RedisNode, session: any RedisSession, database: Int, isCluster: Bool, asksThreads: Bool,
                     now: @Sendable () -> ContinuousClock.Instant) async throws -> RedisOverviewReading {
        var reading = RedisOverviewReading(node: node, time: now())
        do {
            let reply = try await session.send(RedisCommand("INFO"), database: database, on: node)
            reading.time = now()
            reading.info = RedisInfo(parsing: RedisMonitorSupport.text(reply) ?? "")
        } catch let error as RedisError {
            reading.refusal = error
        }
        if isCluster, let info = reading.info, (info["role"] ?? "master") == "master" {
            reading.databaseSize = try? await session.send(RedisCommand("DBSIZE"), database: database, on: node).int
        }
        if asksThreads {
            let reply = try? await session.send(RedisCommand("CONFIG", "GET", "io-threads"), database: database, on: node)
            let value = reply.flatMap { RedisMonitorSupport.configPairs($0).first { $0.name == "io-threads" }?.value }
            reading.ioThreads = value.flatMap { Int($0) }.map { max($0, 1) } ?? 1
        }
        return reading
    }

    /// What `HELLO` (without arguments, which changes nothing) tells when INFO is refused: the version and role (Redis
    /// 6 and later). Sessions that keep HELLO off their shared connections get it on a connection of its own, closed
    /// at once.
    static func hello(node: RedisNode, session: any RedisSession, database: Int) async -> RedisOverviewHello? {
        let command = RedisCommand("HELLO")
        var reply: RedisValue?
        do {
            reply = try await session.send(command, database: database, on: node)
        } catch DatabaseError.invalidWrite {
            let name = ((session.profile.clientName ?? "PuggleDB") + "-overview").replacingOccurrences(of: " ", with: "-")
            if let connection = try? await session.openConnection(database: database, on: node, name: name) {
                reply = try? await connection.send(command)
                await connection.close()
            }
        } catch {
            reply = nil
        }
        guard let reply, reply.pairs != nil else { return nil }
        return RedisOverviewHello(version: reply.field("version")?.string.flatMap { RedisVersion($0) },
                                  role: reply.field("role")?.string.flatMap(Self.role),
                                  serverName: reply.field("server")?.string)
    }

    /// CPU use since the node’s previous reading, which this reading replaces. A node whose CPU time is missing or 0
    /// (what proxies and some managed services report) can’t say; one seen for the first time, or restarted since
    /// (its run ID changed, or its CPU time went backwards), starts over.
    private static func cpu(_ reading: RedisOverviewReading, ioThreads: Int, baselines: inout [String: Baseline]) -> RedisOverview.CPU {
        let key = reading.node.address
        guard let info = reading.info, let system = info.double("used_cpu_sys"), let user = info.double("used_cpu_user"), system != 0 else {
            baselines[key] = nil
            return .unavailable
        }
        let total = system + user
        let previous = baselines[key]
        baselines[key] = Baseline(time: reading.time, cpuSeconds: total, runID: info["run_id"])
        guard let previous, previous.runID == info["run_id"], total >= previous.cpuSeconds else { return .calculating }
        let elapsed = previous.time.duration(to: reading.time)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        guard seconds > 0 else { return .calculating }
        return .percent((total - previous.cpuSeconds) / seconds * 100, maximum: Double(ioThreads) * 100)
    }

    static func role(_ text: String) -> RedisNode.Role? {
        switch text.lowercased() {
        case "master", "primary": .primary
        case "slave", "replica": .replica
        default: nil
        }
    }

    // MARK: Aggregating

    /// Adds up the nodes’ readings by the strip’s rules.
    static func aggregate(readings: [RedisOverviewReading], cpus: [RedisOverview.CPU], ioThreads: [Int], isCluster: Bool, database: Int,
                          server: RedisServerInfo, hello: RedisOverviewHello?, problems: [RedisMonitorNodeProblem], date: Date) -> RedisOverview {
        func all<T>(_ values: [T?]) -> [T]? {
            values.contains { $0 == nil } || values.isEmpty ? nil : values.compactMap { $0 }
        }
        let infos = readings.map(\.info)
        // With several nodes, memory and keys count the primaries: nodes INFO calls a master, or that don’t say.
        let primaryReadings = readings.count > 1 ? readings.filter { ($0.info?["role"] ?? "master") == "master" } : readings

        var overview = RedisOverview(date: date, serverName: hello?.serverName ?? server.serverName, mode: server.mode, database: database, problems: problems)
        overview.isRestricted = infos.contains { $0 == nil }
        overview.version = infos.first?.flatMap { $0["redis_version"] }.flatMap { RedisVersion($0) } ?? hello?.version ?? server.version
        if !isCluster {
            overview.role = infos.first?.flatMap { $0["role"] }.flatMap(role) ?? hello?.role
        }
        overview.uptimeSeconds = infos.compactMap { $0?.int("uptime_in_seconds") }.max()

        if cpus.contains(.unavailable) || cpus.isEmpty {
            overview.cpu = .unavailable
        } else if cpus.contains(.calculating) {
            overview.cpu = .calculating
        } else {
            overview.cpu = .percent(cpus.compactMap(\.percentValue).reduce(0, +), maximum: Double(ioThreads.reduce(0, +)) * 100)
        }
        overview.commandsPerSecond = all(infos.map { $0?.double("instantaneous_ops_per_sec") })?.reduce(0, +)
        overview.networkInputKbps = all(infos.map { $0?.double("instantaneous_input_kbps") })?.reduce(0, +)
        overview.networkOutputKbps = all(infos.map { $0?.double("instantaneous_output_kbps") })?.reduce(0, +)
        overview.connectedClients = all(infos.map { $0?.double("connected_clients") }).map(median)

        let primaryInfos = primaryReadings.map(\.info)
        let used = all(primaryInfos.map { $0?.int("used_memory") })
        overview.usedMemory = used?.reduce(0, +)
        overview.peakMemory = all(primaryInfos.map { $0?.int("used_memory_peak") })?.reduce(0, +)
        if let limits = all(primaryInfos.map { $0?.int("maxmemory") }) {
            overview.maxMemory = limits.contains(0) ? 0 : limits.reduce(0, +)
        }
        if let ratios = all(primaryInfos.map { $0?.double("mem_fragmentation_ratio") }) {
            if ratios.count == 1 {
                overview.fragmentationRatio = ratios[0]
            } else if let used, used.reduce(0, +) > 0 {
                overview.fragmentationRatio = zip(ratios, used).map { $0 * Double($1) }.reduce(0, +) / Double(used.reduce(0, +))
            }
        }

        if isCluster {
            let keys = primaryReadings.map { reading -> Int64? in
                if let size = reading.databaseSize { return size }
                guard let info = reading.info, info.section("Keyspace") != nil else { return nil }
                return Int64(info.keyspace.first { $0.database == 0 }?.keys ?? 0)
            }
            overview.totalKeys = all(keys)?.reduce(0, +)
        } else if let info = infos.first ?? nil, info.section("Keyspace") != nil {
            overview.keyspace = info.keyspace
            overview.totalKeys = Int64(info.keyspace.reduce(0) { $0 + $1.keys })
            overview.keysInDatabase = Int64(info.keyspace.first { $0.database == database }?.keys ?? 0)
        }

        overview.nodes = zip(readings, zip(cpus, ioThreads)).map { reading, extra in
            let info = reading.info
            let keys: Int64? = reading.databaseSize ?? info.flatMap { info in
                info.section("Keyspace") == nil ? nil : Int64(info.keyspace.reduce(0) { $0 + $1.keys })
            }
            return RedisOverviewNode(node: reading.node, role: info?["role"].flatMap(role), cpu: extra.0, ioThreads: extra.1,
                                     commandsPerSecond: info?.double("instantaneous_ops_per_sec"), networkInputKbps: info?.double("instantaneous_input_kbps"),
                                     networkOutputKbps: info?.double("instantaneous_output_kbps"), usedMemory: info?.int("used_memory"), keys: keys,
                                     connectedClients: info?.int("connected_clients").map { Int($0) }, uptimeSeconds: info?.int("uptime_in_seconds"),
                                     version: info?["redis_version"].flatMap { RedisVersion($0) }, info: info)
        }
        return overview
    }

    /// The middle value, or the average of the two middle ones.
    static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }
}

/// What one node answered for a reading.
struct RedisOverviewReading: Sendable {
    var node: RedisNode
    var info: RedisInfo?
    /// Why INFO was refused, when it was.
    var refusal: RedisError?
    var databaseSize: Int64?
    /// The node’s `io-threads`, when it was asked this time.
    var ioThreads: Int?
    /// When INFO’s answer arrived.
    var time: ContinuousClock.Instant
}

/// What `HELLO` says about a server whose INFO is refused.
struct RedisOverviewHello: Sendable {
    var version: RedisVersion?
    var role: RedisNode.Role?
    var serverName: String?
}
