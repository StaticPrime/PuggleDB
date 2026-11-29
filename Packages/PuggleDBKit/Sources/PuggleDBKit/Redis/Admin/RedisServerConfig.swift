import Foundation

/// One server setting, as `CONFIG GET` gives it.
public struct RedisServerConfigEntry: Hashable, Sendable, Identifiable {
    /// The setting’s name, in lowercase as the server writes it ("maxmemory-policy").
    public var name: String
    /// Its value as text ("allkeys-lru", "0", "3600 1 300 100 60 10000").
    public var value: String

    public var id: String { name }

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }

    /// Settings that hold a password, whose values a window should hide until asked.
    public static let sensitiveNames: Set<String> = ["requirepass", "masterauth", "tls-key-file-pass", "tls-client-key-file-pass", "sentinel-pass"]

    /// Whether the value is a password.
    public var isSensitive: Bool { Self.sensitiveNames.contains(name) }
}

/// One server’s settings.
public struct RedisServerConfigSnapshot: Hashable, Sendable, Identifiable {
    /// The node.
    public var node: RedisNode
    /// In name order; empty when they couldn’t be read.
    public var entries: [RedisServerConfigEntry]
    /// Why they couldn’t be read, as a sentence.
    public var problem: String?

    public var id: String { node.id }

    public init(node: RedisNode, entries: [RedisServerConfigEntry], problem: String? = nil) {
        self.node = node
        self.entries = entries
        self.problem = problem
    }

    /// A setting’s value, by name.
    public subscript(name: String) -> String? {
        entries.first { $0.name == name }?.value
    }
}

/// Why a server didn’t read or change its settings.
public enum RedisServerConfigError: Error, Hashable, Sendable, LocalizedError {
    /// The user may not run the command (`NOPERM`).
    case notPermitted(command: String, message: String)
    /// The server has no such command: it’s turned off or renamed, as managed services often do.
    case unavailable(command: String, message: String)
    /// The server refused the setting or its value.
    case refused(setting: String, message: String)
    /// A setting PuggleDB won’t send.
    case invalid(String)

    /// The server’s error for a CONFIG command (`command` is "CONFIG SET", say) as a reason.
    public init(_ error: RedisError, command: String, setting: String? = nil) {
        if error.code == "NOPERM" {
            self = .notPermitted(command: command, message: error.message)
        } else if error.message.lowercased().contains("unknown command") {
            self = .unavailable(command: command, message: error.message)
        } else {
            self = .refused(setting: setting ?? "", message: error.text)
        }
    }

    public var errorDescription: String? {
        switch self {
        case .notPermitted(let command, _):
            "Your user isn’t allowed to run \(command). Sign in as a user who may run administrative commands, or ask the server’s administrator."
        case .unavailable(let command, _):
            "This server doesn’t offer \(command): managed services often turn it off. Change the setting where the service lets you."
        case .refused(let setting, let message):
            setting.isEmpty ? "The server refused the change: \(message)" : "The server didn’t accept \(setting): \(message)"
        case .invalid(let reason):
            reason
        }
    }
}

/// The server’s settings: reading them all, changing one, and writing them to the server’s configuration file. In a
/// cluster each node has settings of its own, so reading goes to every node and changing goes to the node chosen (or to
/// every primary).
public enum RedisServerConfig {
    /// Every node’s settings matching `pattern` (`CONFIG GET`, glob-style; `*` is all), each node’s in name order. A node
    /// that refuses has a `problem`; when every node refuses, the first refusal is thrown as a `RedisServerConfigError`.
    public static func read(pattern: String = "*", session: any RedisSession) async throws -> [RedisServerConfigSnapshot] {
        let nodes = await RedisMonitorSupport.everyNode(of: session)
        let database = await RedisMonitorSupport.database(session.profile.database, for: session)
        let outcomes = await RedisMonitorSupport.eachNode(nodes) { node in
            try await read(pattern: pattern, database: database, on: node, session: session)
        }
        var snapshots: [RedisServerConfigSnapshot] = []
        var firstError: (any Error)?
        for (node, result) in outcomes {
            switch result {
            case .success(let entries): snapshots.append(RedisServerConfigSnapshot(node: node, entries: entries))
            case .failure(let error):
                if error is CancellationError { throw error }
                firstError = firstError ?? error
                snapshots.append(RedisServerConfigSnapshot(node: node, entries: [], problem: RedisMonitorSupport.describe(error)))
            }
        }
        if snapshots.allSatisfy({ $0.problem != nil }), let firstError { throw firstError }
        return snapshots
    }

    /// One node’s settings matching `pattern`, in name order.
    public static func read(pattern: String = "*", on node: RedisNode, session: any RedisSession) async throws -> [RedisServerConfigEntry] {
        let database = await RedisMonitorSupport.database(session.profile.database, for: session)
        return try await read(pattern: pattern, database: database, on: node, session: session)
    }

    /// Changes one setting on one node (nil: the server, or a cluster’s first primary) with `CONFIG SET`, for as long as
    /// the server runs; `rewrite` keeps it. Refused on a read-only connection, before anything is sent.
    public static func set(_ name: String, to value: String, on node: RedisNode? = nil, session: any RedisSession) async throws {
        try RedisMonitorSupport.requireWritable(session)
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { throw RedisServerConfigError.invalid("Enter the name of the setting to change.") }
        let target = try await target(node, session: session)
        let database = await RedisMonitorSupport.database(session.profile.database, for: session)
        do {
            _ = try await session.send(RedisCommand("CONFIG", "SET", RedisArgument(name), RedisArgument(value)), database: database, on: target)
        } catch let error as RedisError {
            throw RedisServerConfigError(error, command: "CONFIG SET", setting: name)
        }
    }

    /// Changes one setting on every primary (every node but replicas, which take settings of their own), and says which
    /// nodes refused. Throws when every node refused. Refused on a read-only connection, before anything is sent.
    public static func setOnEveryPrimary(_ name: String, to value: String, session: any RedisSession) async throws -> [RedisMonitorNodeProblem] {
        try RedisMonitorSupport.requireWritable(session)
        let nodes = await RedisMonitorSupport.primaries(of: session)
        let outcomes = await RedisMonitorSupport.eachNode(nodes) { node in
            try await set(name, to: value, on: node, session: session)
        }
        return try RedisMonitorSupport.gather(outcomes).problems
    }

    /// Writes the node’s settings as they are now into its configuration file (`CONFIG REWRITE`), so they outlast a
    /// restart. The server refuses when it was started without a configuration file. Refused on a read-only connection,
    /// before anything is sent.
    public static func rewrite(on node: RedisNode? = nil, session: any RedisSession) async throws {
        try RedisMonitorSupport.requireWritable(session)
        let target = try await target(node, session: session)
        let database = await RedisMonitorSupport.database(session.profile.database, for: session)
        do {
            _ = try await session.send(RedisCommand("CONFIG", "REWRITE"), database: database, on: target)
        } catch let error as RedisError {
            throw RedisServerConfigError(error, command: "CONFIG REWRITE")
        }
    }

    /// A `CONFIG GET` reply (a flat array in RESP2, a map in RESP3) as entries in name order.
    public static func entries(from reply: RedisValue) -> [RedisServerConfigEntry] {
        RedisMonitorSupport.configPairs(reply)
            .map { RedisServerConfigEntry(name: $0.name, value: $0.value) }
            .sorted { $0.name < $1.name }
    }

    // MARK: Internals

    static func read(pattern: String, database: Int, on node: RedisNode, session: any RedisSession) async throws -> [RedisServerConfigEntry] {
        do {
            return entries(from: try await session.send(RedisCommand("CONFIG", "GET", RedisArgument(pattern)), database: database, on: node))
        } catch let error as RedisError {
            throw RedisServerConfigError(error, command: "CONFIG GET")
        }
    }

    /// The node given, or the session’s first primary.
    static func target(_ node: RedisNode?, session: any RedisSession) async throws -> RedisNode {
        if let node { return node }
        guard let first = await RedisMonitorSupport.primaries(of: session).first else {
            throw DatabaseError.connection(message: "PuggleDB isn’t connected to any of the server’s nodes.")
        }
        return first
    }
}
