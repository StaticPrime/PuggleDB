import Foundation

/// How many entries to read from each server’s slow log.
public enum RedisSlowLogCount: Int, Hashable, Sendable, CaseIterable, Identifiable, Codable {
    case ten = 10
    case twentyFive = 25
    case fifty = 50
    case hundred = 100
    /// Everything the server keeps (`SLOWLOG GET -1`).
    case all = -1

    /// What the Slow Log shows unless the user picks another count.
    public static let defaultCount = RedisSlowLogCount.fifty

    public var id: Int { rawValue }

    /// The count as a menu shows it: “50”, or “All”.
    public var displayName: String { self == .all ? "All" : "\(rawValue)" }
}

/// The unit slow log durations are shown and typed in.
public enum RedisSlowLogUnit: String, Hashable, Sendable, CaseIterable, Codable {
    case milliseconds
    case microseconds

    /// Milliseconds, unless the user chooses microseconds.
    public static let defaultUnit = RedisSlowLogUnit.milliseconds

    /// The unit’s symbol: “ms” or “µs”.
    public var symbol: String { self == .milliseconds ? "ms" : "µs" }

    /// A duration or threshold in microseconds, in this unit: 10,000 µs is 10 ms. A threshold below 0 (logging off)
    /// stays -1 in either unit.
    public func value(microseconds: Int64) -> Double {
        if microseconds < 0 { return -1 }
        return self == .milliseconds ? Double(microseconds) / 1000 : Double(microseconds)
    }

    /// A value typed in this unit, in whole microseconds: 1.5 ms is 1,500 µs. A value below 0 is -1, which turns
    /// logging off.
    public func microseconds(_ value: Double) -> Int64 {
        guard value.isFinite else { return -1 }
        if value < 0 { return -1 }
        return Int64((self == .milliseconds ? value * 1000 : value).rounded())
    }
}

/// One command the slow log kept.
public struct RedisSlowLogEntry: Hashable, Sendable, Identifiable {
    /// The entry’s number on its server: numbers grow with each entry, and are unique per server, not across a cluster.
    public var entryID: Int64
    /// When the command ran, to the second.
    public var time: Date
    /// How long the command took to run, in microseconds (time spent waiting for the network isn’t counted).
    public var duration: Int64
    /// The command and its arguments as the server logged them. The server keeps at most 32 (on Redis 8.12,
    /// `slowlog-entry-max-argc`), the last then saying how many more there were, and cuts each string to 128 bytes
    /// (`slowlog-entry-max-string-len`), ending it with how many more bytes there were.
    public var arguments: [Data]
    /// The client’s address ("172.17.0.1:59890"), on Redis 4.0 and later.
    public var clientAddress: String?
    /// The client’s name (`CLIENT SETNAME`), on Redis 4.0 and later; nil when it has none.
    public var clientName: String?
    /// How many arguments the command had before the log cut them, on Redis 8.10 and later.
    public var argumentCount: Int?
    /// The server’s upper-bound estimate of the CPU time the command used, in microseconds, on Redis 8.10 and later;
    /// nil when it wasn’t measured (a blocked command, one under 10 ms, or with off-CPU tracking turned off).
    public var cpuTime: Int64?
    /// The server that logged it.
    public var node: RedisNode

    public var id: String { "\(node.address)/\(entryID)" }

    public init(entryID: Int64, time: Date, duration: Int64, arguments: [Data], clientAddress: String? = nil, clientName: String? = nil,
                argumentCount: Int? = nil, cpuTime: Int64? = nil, node: RedisNode) {
        self.entryID = entryID
        self.time = time
        self.duration = duration
        self.arguments = arguments
        self.clientAddress = clientAddress
        self.clientName = clientName
        self.argumentCount = argumentCount
        self.cpuTime = cpuTime
        self.node = node
    }

    /// The command’s name in capitals ("HSET"), or "" for an empty entry.
    public var commandName: String {
        arguments.first.map { String(decoding: $0, as: UTF8.self).uppercased() } ?? ""
    }

    /// Whether the server left out arguments: the last one then says how many ("... (11 more arguments)").
    public var isArgumentListCut: Bool {
        guard let last = arguments.last else { return false }
        return RedisSlowLog.isMoreArgumentsNote(last)
    }

    /// The command as one line for a table cell: arguments quoted where they need it (with `\xHH` for bytes that
    /// aren’t text), the server’s note about left-out arguments as it wrote it, and the whole cut to `limit`
    /// characters with “…” when longer.
    public func commandText(limit: Int = 500) -> String {
        RedisSlowLog.displayText(arguments, limit: limit)
    }
}

/// Every server’s slow log, newest entry first, and the servers that couldn’t be read.
public struct RedisSlowLogResult: Hashable, Sendable {
    /// Entries from every server, newest first.
    public var entries: [RedisSlowLogEntry]
    /// Servers that couldn’t be read, and why.
    public var problems: [RedisMonitorNodeProblem]

    public init(entries: [RedisSlowLogEntry], problems: [RedisMonitorNodeProblem] = []) {
        self.entries = entries
        self.problems = problems
    }

    /// When the oldest entry shown ran.
    public var oldest: Date? { entries.map(\.time).min() }
}

/// What the slow log keeps: the server’s four slow log settings.
public struct RedisSlowLogSettings: Hashable, Sendable {
    /// `slowlog-log-slower-than`, in microseconds: commands that take longer are logged. -1 logs nothing, and 0 logs
    /// every command.
    public var slowerThan: Int64
    /// `slowlog-max-len`: how many entries the server keeps, dropping the oldest.
    public var maxLength: Int64
    /// `slowlog-entry-max-argc`: arguments kept per entry (Redis 8.12 and later; 32 before).
    public var maxArguments: Int64?
    /// `slowlog-entry-max-string-len`: bytes kept per argument (Redis 8.12 and later; 128 before).
    public var maxStringLength: Int64?

    /// The server’s defaults: commands over 10 ms, 128 entries.
    public static let defaults = RedisSlowLogSettings(slowerThan: 10_000, maxLength: 128)

    public init(slowerThan: Int64, maxLength: Int64, maxArguments: Int64? = nil, maxStringLength: Int64? = nil) {
        self.slowerThan = slowerThan
        self.maxLength = maxLength
        self.maxArguments = maxArguments
        self.maxStringLength = maxStringLength
    }

    /// Whether logging is off (`slowlog-log-slower-than` below 0).
    public var isOff: Bool { slowerThan < 0 }
    /// Whether every command is logged (`slowlog-log-slower-than` 0).
    public var logsEverything: Bool { slowerThan == 0 }

    /// What the threshold means, as a sentence in `unit`: “Commands slower than 10 ms are logged.”
    public func summary(in unit: RedisSlowLogUnit) -> String {
        if isOff { return "The slow log is off." }
        if logsEverything { return "Every command is logged." }
        let value = unit.value(microseconds: slowerThan)
        let number = value.rounded() == value ? String(Int64(value)) : String(value)
        return "Commands slower than \(number) \(unit.symbol) are logged."
    }
}

/// One server’s slow log settings, or why they couldn’t be read.
public struct RedisSlowLogNodeSettings: Hashable, Sendable, Identifiable {
    /// The server.
    public var node: RedisNode
    /// Its settings; nil when they couldn’t be read.
    public var settings: RedisSlowLogSettings?
    /// Why the settings couldn’t be read or changed there, as a sentence.
    public var problem: String?

    public var id: String { node.id }

    public init(node: RedisNode, settings: RedisSlowLogSettings?, problem: String? = nil) {
        self.node = node
        self.settings = settings
        self.problem = problem
    }
}

/// The Slow Log: the commands each server logged as slow, clearing them, and the settings that decide what’s logged. In
/// a cluster every primary keeps its own log and settings, so each call goes to all of them (and to replicas, when
/// asked), and entries come back merged by time.
public enum RedisSlowLog {
    /// Up to `count` entries from each server’s slow log, newest first: by time, then by server, then newest entry
    /// first. A server that can’t be read is listed in `problems`; when none can, the first error is thrown.
    public static func entries(count: RedisSlowLogCount = .defaultCount, includeReplicas: Bool = false,
                               session: any RedisSession) async throws -> RedisSlowLogResult {
        let nodes = await self.nodes(includeReplicas: includeReplicas, session: session)
        let database = await RedisMonitorSupport.database(session.profile.database, for: session)
        let outcomes = await RedisMonitorSupport.eachNode(nodes) { node in
            try parse(try await session.send(RedisCommand("SLOWLOG", "GET", RedisArgument(count.rawValue)), database: database, on: node), node: node)
        }
        let (lists, problems) = try RedisMonitorSupport.gather(outcomes)
        return RedisSlowLogResult(entries: merged(lists.map(\.1), nodes: nodes), problems: problems)
    }

    /// Entries kept, added up over the servers (`SLOWLOG LEN`).
    public static func length(includeReplicas: Bool = false, session: any RedisSession) async throws -> Int {
        let nodes = await self.nodes(includeReplicas: includeReplicas, session: session)
        let database = await RedisMonitorSupport.database(session.profile.database, for: session)
        let outcomes = await RedisMonitorSupport.eachNode(nodes) { node in
            Int(try await session.send(RedisCommand("SLOWLOG", "LEN"), database: database, on: node).int ?? 0)
        }
        return try RedisMonitorSupport.gather(outcomes).values.reduce(0) { $0 + $1.1 }
    }

    /// Empties every server’s slow log (`SLOWLOG RESET`), and says which servers refused. Throws when every one did.
    /// Refused on a read-only connection, before anything is sent.
    public static func reset(includeReplicas: Bool = false, session: any RedisSession) async throws -> [RedisMonitorNodeProblem] {
        try RedisMonitorSupport.requireWritable(session)
        let nodes = await self.nodes(includeReplicas: includeReplicas, session: session)
        let database = await RedisMonitorSupport.database(session.profile.database, for: session)
        let outcomes = await RedisMonitorSupport.eachNode(nodes) { node in
            _ = try await session.send(RedisCommand("SLOWLOG", "RESET"), database: database, on: node)
        }
        return try RedisMonitorSupport.gather(outcomes).problems
    }

    /// Empties one server’s slow log (`SLOWLOG RESET`). Refused on a read-only connection, before anything is sent.
    public static func reset(on node: RedisNode, session: any RedisSession) async throws {
        try RedisMonitorSupport.requireWritable(session)
        let database = await RedisMonitorSupport.database(session.profile.database, for: session)
        _ = try await session.send(RedisCommand("SLOWLOG", "RESET"), database: database, on: node)
    }

    /// Each primary’s slow log settings (`CONFIG GET slowlog*`). Throws a `RedisServerConfigError` when no server lets
    /// them be read, which managed services often don’t.
    public static func settings(session: any RedisSession) async throws -> [RedisSlowLogNodeSettings] {
        let nodes = await RedisMonitorSupport.primaries(of: session)
        let database = await RedisMonitorSupport.database(session.profile.database, for: session)
        let outcomes = await RedisMonitorSupport.eachNode(nodes) { node in
            try await readSettings(database: database, on: node, session: session)
        }
        let (values, problems) = try RedisMonitorSupport.gather(outcomes)
        return nodes.map { node in
            if let value = values.first(where: { $0.0 == node }) { return RedisSlowLogNodeSettings(node: node, settings: value.1) }
            return RedisSlowLogNodeSettings(node: node, settings: nil, problem: problems.first { $0.node == node }?.message)
        }
    }

    /// Changes the settings given (nil leaves one as it is) on every primary with `CONFIG SET`, then reads them back, so
    /// each node shows what it now has, or why it refused. Throws when every node refused, and before anything is sent
    /// for values the server can’t take (a threshold below -1, a negative length) and on a read-only connection.
    public static func apply(slowerThan: Int64? = nil, maxLength: Int64? = nil, maxArguments: Int64? = nil, maxStringLength: Int64? = nil,
                             session: any RedisSession) async throws -> [RedisSlowLogNodeSettings] {
        try RedisMonitorSupport.requireWritable(session)
        if let slowerThan, slowerThan < -1 {
            throw RedisServerConfigError.invalid("The threshold can’t be below -1: use -1 to turn the slow log off, or 0 to log every command.")
        }
        for (value, name) in [(maxLength, "number of entries kept"), (maxArguments, "number of arguments kept"), (maxStringLength, "length of arguments kept")] {
            if let value, value < 0 { throw RedisServerConfigError.invalid("The \(name) can’t be negative.") }
        }
        var changes: [(String, Int64)] = []
        if let slowerThan { changes.append(("slowlog-log-slower-than", slowerThan)) }
        if let maxLength { changes.append(("slowlog-max-len", maxLength)) }
        if let maxArguments { changes.append(("slowlog-entry-max-argc", maxArguments)) }
        if let maxStringLength { changes.append(("slowlog-entry-max-string-len", maxStringLength)) }
        let nodes = await RedisMonitorSupport.primaries(of: session)
        let database = await RedisMonitorSupport.database(session.profile.database, for: session)
        let pending = changes
        let outcomes = await RedisMonitorSupport.eachNode(nodes) { node -> RedisSlowLogNodeSettings in
            var refusal: (any Error)?
            for (name, value) in pending where refusal == nil {
                do {
                    _ = try await session.send(RedisCommand("CONFIG", "SET", RedisArgument(name), RedisArgument(value)), database: database, on: node)
                } catch let error as RedisError {
                    refusal = RedisServerConfigError(error, command: "CONFIG SET", setting: name)
                }
            }
            let settings = try? await readSettings(database: database, on: node, session: session)
            if let refusal {
                if settings == nil { throw refusal }
                return RedisSlowLogNodeSettings(node: node, settings: settings, problem: RedisMonitorSupport.describe(refusal))
            }
            return RedisSlowLogNodeSettings(node: node, settings: settings)
        }
        let (values, problems) = try RedisMonitorSupport.gather(outcomes)
        return nodes.map { node in
            values.first { $0.0 == node }?.1 ?? RedisSlowLogNodeSettings(node: node, settings: nil, problem: problems.first { $0.node == node }?.message)
        }
    }

    // MARK: Reading replies

    /// A `SLOWLOG GET` reply: entries of 4 fields (Redis 2.2), 6 (4.0 added the client’s address and name) or 8 (8.10
    /// added the argument count and CPU estimate).
    static func parse(_ reply: RedisValue, node: RedisNode) throws -> [RedisSlowLogEntry] {
        guard let items = reply.elements else { throw DatabaseError.invalidReply(InvalidReplyError(field: "SLOWLOG GET")) }
        return try items.map { item in
            guard let fields = item.elements, fields.count >= 4, let id = fields[0].int, let time = fields[1].int, let duration = fields[2].int,
                  let arguments = fields[3].elements else {
                throw DatabaseError.invalidReply(InvalidReplyError(field: "SLOWLOG GET"))
            }
            let name = fields.count > 5 ? fields[5].string : nil
            return RedisSlowLogEntry(entryID: id, time: Date(timeIntervalSince1970: TimeInterval(time)), duration: duration,
                                     arguments: arguments.map { $0.data ?? Data(($0.string ?? "").utf8) },
                                     clientAddress: fields.count > 4 ? fields[4].string.flatMap { $0.isEmpty ? nil : $0 } : nil,
                                     clientName: name.flatMap { $0.isEmpty ? nil : $0 },
                                     argumentCount: fields.count > 6 ? fields[6].int.map { Int($0) } : nil,
                                     cpuTime: fields.count > 7 ? fields[7].int.flatMap { $0 > 0 ? $0 : nil } : nil,
                                     node: node)
        }
    }

    /// Several servers’ entries as one list, newest first: by time, then in the servers’ order, then newest entry
    /// first.
    static func merged(_ lists: [[RedisSlowLogEntry]], nodes: [RedisNode]) -> [RedisSlowLogEntry] {
        let order = Dictionary(nodes.enumerated().map { ($1.address, $0) }, uniquingKeysWith: { first, _ in first })
        return lists.flatMap { $0 }.sorted { lhs, rhs in
            if lhs.time != rhs.time { return lhs.time > rhs.time }
            let left = order[lhs.node.address] ?? .max
            let right = order[rhs.node.address] ?? .max
            if left != right { return left < right }
            return lhs.entryID > rhs.entryID
        }
    }

    /// Whether an argument is the server’s note that it left out the rest: "... (11 more arguments)".
    static func isMoreArgumentsNote(_ argument: Data) -> Bool {
        let text = String(decoding: argument, as: UTF8.self)
        return text.hasPrefix("... (") && text.hasSuffix(" more arguments)")
    }

    /// Arguments as one line: each quoted as the command line reads it, but the server’s note about left-out arguments
    /// as it is, cut to `limit` characters with “…”.
    static func displayText(_ arguments: [Data], limit: Int) -> String {
        let parts = arguments.enumerated().map { index, argument in
            index == arguments.count - 1 && isMoreArgumentsNote(argument) ? String(decoding: argument, as: UTF8.self) : RedisCommandLine.quote(argument)
        }
        let line = parts.joined(separator: " ")
        guard limit > 0, line.count > limit else { return line }
        return String(line.prefix(max(limit - 1, 0))) + "…"
    }

    static func readSettings(database: Int, on node: RedisNode, session: any RedisSession) async throws -> RedisSlowLogSettings {
        let reply: RedisValue
        do {
            reply = try await session.send(RedisCommand("CONFIG", "GET", "slowlog*"), database: database, on: node)
        } catch let error as RedisError {
            throw RedisServerConfigError(error, command: "CONFIG GET")
        }
        let pairs = Dictionary(RedisMonitorSupport.configPairs(reply).map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        guard let slowerThan = pairs["slowlog-log-slower-than"].flatMap({ Int64($0) }), let maxLength = pairs["slowlog-max-len"].flatMap({ Int64($0) }) else {
            throw DatabaseError.invalidReply(InvalidReplyError(field: "slowlog-log-slower-than"))
        }
        return RedisSlowLogSettings(slowerThan: slowerThan, maxLength: maxLength, maxArguments: pairs["slowlog-entry-max-argc"].flatMap { Int64($0) },
                                    maxStringLength: pairs["slowlog-entry-max-string-len"].flatMap { Int64($0) })
    }

    static func nodes(includeReplicas: Bool, session: any RedisSession) async -> [RedisNode] {
        includeReplicas ? await RedisMonitorSupport.everyNode(of: session) : await RedisMonitorSupport.primaries(of: session)
    }
}
