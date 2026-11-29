import Foundation

// MARK: Workbench history

/// The Workbench’s past runs, the newest 30 for each connection, saved as JSON files in a folder the app gives
/// (in Application Support): one list of runs per connection, and each run’s results in a file of their own, read
/// only when a run is opened. A result larger than 1 MB isn’t kept; a marker says so.
public final class RedisWorkbenchHistory: Sendable {
    /// Runs kept for each connection.
    public static let maximumEntries = 30
    /// The most a result may take, as JSON, to be kept.
    public static let maximumStoredResultBytes = 1_048_576

    public let directory: URL
    /// Each connection’s list, once read.
    private let lists = LockedValue<[RedisProfile.ID: [RedisWorkbenchHistoryEntry]]>([:])

    public init(directory: URL) {
        self.directory = directory
    }

    // MARK: Reading

    /// A connection’s runs, newest first, without their results.
    public func entries(for connection: RedisProfile.ID) throws -> [RedisWorkbenchHistoryEntry] {
        try lists.withLock { lists in try Self.list(connection, in: &lists, directory: directory) }
    }

    /// A run with its results, read from its file. Results that were too large to keep come back as `.notStored`.
    public func run(_ entry: RedisWorkbenchHistoryEntry, for connection: RedisProfile.ID) throws -> RedisWorkbenchRun {
        let url = Self.resultsURL(entry.id, connection: connection, directory: directory)
        let results: [RedisWorkbenchArchivedResult]
        if FileManager.default.fileExists(atPath: url.path) {
            results = try JSONDecoder().decode([RedisWorkbenchArchivedResult].self, from: Data(contentsOf: url))
        } else {
            results = []
        }
        return RedisWorkbenchRun(id: entry.id, script: entry.script, resultsMode: entry.resultsMode, replyMode: entry.replyMode,
                                 results: results.map(\.result), commandCount: entry.commandCount, succeeded: entry.succeeded, failed: entry.failed,
                                 startedAt: entry.date, duration: entry.duration, wasCancelled: entry.wasCancelled, database: entry.database)
    }

    // MARK: Changing

    /// Keeps a run, newest first, dropping the oldest beyond 30, and answers with its entry.
    @discardableResult
    public func add(_ run: RedisWorkbenchRun, for connection: RedisProfile.ID) throws -> RedisWorkbenchHistoryEntry {
        let entry = RedisWorkbenchHistoryEntry(run)
        let archived = run.results.map { RedisWorkbenchArchivedResult($0, limit: Self.maximumStoredResultBytes) }
        let directory = directory
        try lists.withLock { lists in
            var list = try Self.list(connection, in: &lists, directory: directory)
            let folder = Self.folder(connection, directory: directory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(archived).write(to: Self.resultsURL(entry.id, connection: connection, directory: directory), options: .atomic)
            list.removeAll { $0.id == entry.id }
            list.insert(entry, at: 0)
            for dropped in list.dropFirst(Self.maximumEntries) {
                try? FileManager.default.removeItem(at: Self.resultsURL(dropped.id, connection: connection, directory: directory))
            }
            list = Array(list.prefix(Self.maximumEntries))
            try Self.save(list, connection: connection, directory: directory)
            lists[connection] = list
        }
        return entry
    }

    /// Forgets one run.
    public func remove(_ entry: RedisWorkbenchHistoryEntry.ID, for connection: RedisProfile.ID) throws {
        let directory = directory
        try lists.withLock { lists in
            var list = try Self.list(connection, in: &lists, directory: directory)
            list.removeAll { $0.id == entry }
            try? FileManager.default.removeItem(at: Self.resultsURL(entry, connection: connection, directory: directory))
            try Self.save(list, connection: connection, directory: directory)
            lists[connection] = list
        }
    }

    /// Forgets a connection’s runs (Clear Results).
    public func clear(_ connection: RedisProfile.ID) throws {
        try deleteHistory(of: connection)
    }

    /// Deletes everything kept for a connection, for when the connection itself is deleted.
    public func deleteHistory(of connection: RedisProfile.ID) throws {
        let directory = directory
        try lists.withLock { lists in
            lists[connection] = []
            let folder = Self.folder(connection, directory: directory)
            if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        }
    }

    // MARK: Files

    private static func folder(_ connection: RedisProfile.ID, directory: URL) -> URL {
        directory.appendingPathComponent(connection.rawValue.uuidString, isDirectory: true)
    }

    private static func listURL(_ connection: RedisProfile.ID, directory: URL) -> URL {
        folder(connection, directory: directory).appendingPathComponent("runs.json")
    }

    private static func resultsURL(_ entry: UUID, connection: RedisProfile.ID, directory: URL) -> URL {
        folder(connection, directory: directory).appendingPathComponent(entry.uuidString + ".json")
    }

    private static func list(_ connection: RedisProfile.ID, in lists: inout [RedisProfile.ID: [RedisWorkbenchHistoryEntry]],
                             directory: URL) throws -> [RedisWorkbenchHistoryEntry] {
        if let list = lists[connection] { return list }
        let url = listURL(connection, directory: directory)
        let list = FileManager.default.fileExists(atPath: url.path)
            ? try JSONDecoder().decode([RedisWorkbenchHistoryEntry].self, from: Data(contentsOf: url)) : []
        lists[connection] = list
        return list
    }

    private static func save(_ list: [RedisWorkbenchHistoryEntry], connection: RedisProfile.ID, directory: URL) throws {
        let folder = folder(connection, directory: directory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(list).write(to: listURL(connection, directory: directory), options: .atomic)
    }
}

/// One past run, without its results: what the history list shows.
public struct RedisWorkbenchHistoryEntry: Hashable, Sendable, Codable, Identifiable {
    /// The run’s ID.
    public var id: UUID
    public var date: Date
    public var script: String
    /// The commands that ran, as written, one for each line of the script that held one.
    public var commands: [String]
    public var resultsMode: RedisWorkbenchResultsMode
    public var replyMode: RedisReplyText.Mode
    /// The logical database the connection was in after the run.
    public var database: Int
    public var commandCount: Int
    public var succeeded: Int
    public var failed: Int
    public var duration: Duration
    public var wasCancelled: Bool

    public init(_ run: RedisWorkbenchRun) {
        id = run.id
        date = run.startedAt
        script = run.script
        var seen: Set<Int> = []
        commands = run.results.filter { seen.insert($0.commandID).inserted }.map(\.text)
        if commands.isEmpty { commands = RedisScript(run.script).commands.map(\.text) }
        resultsMode = run.resultsMode
        replyMode = run.replyMode
        database = run.database
        commandCount = run.commandCount
        succeeded = run.succeeded
        failed = run.failed
        duration = run.duration
        wasCancelled = run.wasCancelled
    }

    /// “3 commands: 2 succeeded, 1 failed”.
    public var summary: String {
        var text = "\(commandCount) \(commandCount == 1 ? "command" : "commands"): \(succeeded) succeeded, \(failed) failed"
        if wasCancelled { text += "; the run was cancelled" }
        return text
    }
}

// MARK: Results as JSON

/// A result as JSON: bytes as text when they’re UTF-8 (else base64), integers as digits so none loses precision.
struct RedisWorkbenchArchivedResult: Codable {
    var id: Int
    var commandID: Int
    var text: String
    var arguments: [RedisWorkbenchArchivedBytes]
    var outcome: RedisWorkbenchArchivedOutcome
    var executedAt: Date
    var roundTrip: Duration
    var batchCount: Int
    var node: RedisWorkbenchArchivedNode?
    var database: Int
    var nodeResults: [RedisWorkbenchArchivedNodeResult]
    var lines: [Int]?

    init(_ result: RedisWorkbenchResult, limit: Int) {
        id = result.id
        commandID = result.commandID
        text = result.text
        arguments = result.arguments.map(RedisWorkbenchArchivedBytes.init)
        outcome = RedisWorkbenchArchivedOutcome(result.outcome)
        executedAt = result.executedAt
        roundTrip = result.roundTrip
        batchCount = result.batchCount
        node = result.node.map(RedisWorkbenchArchivedNode.init)
        database = result.database
        nodeResults = result.nodeResults.map(RedisWorkbenchArchivedNodeResult.init)
        lines = result.lines.map { [$0.lowerBound, $0.upperBound] }
        if let size = try? JSONEncoder().encode(self).count, size > limit {
            outcome = RedisWorkbenchArchivedOutcome(.notStored(Self.tooLarge(size)))
            nodeResults = nodeResults.map { node in
                var copy = node
                copy.outcome = RedisWorkbenchArchivedOutcome(.notStored(Self.tooLarge(size)))
                return copy
            }
        }
    }

    static func tooLarge(_ size: Int) -> String {
        let megabytes = String(format: "%.1f", Double(size) / 1_048_576)
        return "This result took \(megabytes) MB, more than the 1 MB history keeps, so it wasn’t saved. Run the command again to see it."
    }

    var result: RedisWorkbenchResult {
        RedisWorkbenchResult(id: id, commandID: commandID, text: text, arguments: arguments.map(\.data), outcome: outcome.outcome, executedAt: executedAt,
                             roundTrip: roundTrip, batchCount: batchCount, node: node?.node, database: database,
                             nodeResults: nodeResults.map(\.result), lines: lines.flatMap { $0.count == 2 && $0[0] <= $0[1] ? $0[0]...$0[1] : nil })
    }
}

struct RedisWorkbenchArchivedNode: Codable {
    var host: String
    var port: Int
    var replica: Bool?
    var nodeID: String?

    init(_ node: RedisNode) {
        host = node.host
        port = node.port
        replica = node.role == .replica ? true : nil
        nodeID = node.nodeID
    }

    var node: RedisNode { RedisNode(host: host, port: port, role: replica == true ? .replica : .primary, nodeID: nodeID) }
}

struct RedisWorkbenchArchivedNodeResult: Codable {
    var node: RedisWorkbenchArchivedNode
    var outcome: RedisWorkbenchArchivedOutcome
    var roundTrip: Duration

    init(_ result: RedisWorkbenchNodeResult) {
        node = RedisWorkbenchArchivedNode(result.node)
        outcome = RedisWorkbenchArchivedOutcome(result.outcome)
        roundTrip = result.roundTrip
    }

    var result: RedisWorkbenchNodeResult {
        RedisWorkbenchNodeResult(node: node.node, outcome: outcome.outcome, roundTrip: roundTrip)
    }
}

/// Bytes as text when they’re UTF-8, else as base64.
struct RedisWorkbenchArchivedBytes: Codable {
    var data: Data

    init(_ data: Data) { self.data = data }

    private enum CodingKeys: String, CodingKey { case text = "s", base64 = "b" }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let text = try container.decodeIfPresent(String.self, forKey: .text) {
            data = Data(text.utf8)
        } else {
            data = Data(base64Encoded: try container.decode(String.self, forKey: .base64)) ?? Data()
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let text = String(data: data, encoding: .utf8) {
            try container.encode(text, forKey: .text)
        } else {
            try container.encode(data.base64EncodedString(), forKey: .base64)
        }
    }
}

struct RedisWorkbenchArchivedOutcome: Codable {
    var kind: String
    var message: String?
    var value: RedisWorkbenchArchivedValue?

    init(_ outcome: RedisWorkbenchOutcome) {
        switch outcome {
        case .reply(let value): kind = "reply"; self.value = RedisWorkbenchArchivedValue(value)
        case .refused(let text): kind = "refused"; message = text
        case .skipped(let text): kind = "skipped"; message = text
        case .timedOut(let text): kind = "timedOut"; message = text
        case .cancelled: kind = "cancelled"
        case .failed(let text): kind = "failed"; message = text
        case .notStored(let text): kind = "notStored"; message = text
        }
    }

    var outcome: RedisWorkbenchOutcome {
        switch kind {
        case "reply": .reply(value?.value ?? .null)
        case "refused": .refused(message ?? "")
        case "skipped": .skipped(message ?? "")
        case "timedOut": .timedOut(message ?? "")
        case "cancelled": .cancelled
        case "failed": .failed(message ?? "")
        default: .notStored(message ?? "")
        }
    }
}

/// A reply as JSON, every kind in both protocols.
enum RedisWorkbenchArchivedValue: Codable {
    case value(RedisValue)

    init(_ value: RedisValue) { self = .value(value) }

    var value: RedisValue {
        if case .value(let value) = self { return value }
        return .null
    }

    private enum CodingKeys: String, CodingKey { case type = "t", value = "v", format = "f" }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        func text() throws -> String { try container.decode(String.self, forKey: .value) }
        func list() throws -> [RedisValue] { try container.decode([RedisWorkbenchArchivedValue].self, forKey: .value).map(\.value) }
        switch type {
        case "simple": self = .value(.simple(try text()))
        case "error": self = .value(.error(RedisError(message: try text())))
        case "integer": self = .value(.integer(Int64(try text()) ?? 0))
        case "bulk": self = .value(.bulk(try container.decode(RedisWorkbenchArchivedBytes.self, forKey: .value).data))
        case "null": self = .value(.null)
        case "array": self = .value(.array(try list()))
        case "double": self = .value(.double(RedisValue.bulk(try text()).double ?? .nan))
        case "boolean": self = .value(.boolean(try container.decode(Bool.self, forKey: .value)))
        case "bigNumber": self = .value(.bigNumber(try text()))
        case "verbatim": self = .value(.verbatim(format: try container.decode(String.self, forKey: .format), text: try text()))
        case "map":
            let entries = try list()
            self = .value(.map(stride(from: 0, to: entries.count - entries.count % 2, by: 2).map { RedisPair(key: entries[$0], value: entries[$0 + 1]) }))
        case "set": self = .value(.set(try list()))
        case "push": self = .value(.push(try list()))
        default: self = .value(.null)
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        func list(_ values: [RedisValue]) throws { try container.encode(values.map(RedisWorkbenchArchivedValue.init), forKey: .value) }
        switch value {
        case .simple(let text): try container.encode("simple", forKey: .type); try container.encode(text, forKey: .value)
        case .error(let error): try container.encode("error", forKey: .type); try container.encode(error.message, forKey: .value)
        case .integer(let number): try container.encode("integer", forKey: .type); try container.encode(String(number), forKey: .value)
        case .bulk(let data): try container.encode("bulk", forKey: .type); try container.encode(RedisWorkbenchArchivedBytes(data), forKey: .value)
        case .null: try container.encode("null", forKey: .type)
        case .array(let values): try container.encode("array", forKey: .type); try list(values)
        case .double(let number): try container.encode("double", forKey: .type); try container.encode(RedisArgument.text(number), forKey: .value)
        case .boolean(let flag): try container.encode("boolean", forKey: .type); try container.encode(flag, forKey: .value)
        case .bigNumber(let digits): try container.encode("bigNumber", forKey: .type); try container.encode(digits, forKey: .value)
        case .verbatim(let format, let text):
            try container.encode("verbatim", forKey: .type)
            try container.encode(format, forKey: .format)
            try container.encode(text, forKey: .value)
        case .map(let pairs): try container.encode("map", forKey: .type); try list(pairs.flatMap { [$0.key, $0.value] })
        case .set(let values): try container.encode("set", forKey: .type); try list(values)
        case .push(let values): try container.encode("push", forKey: .type); try list(values)
        }
    }
}
