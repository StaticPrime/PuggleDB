import Foundation
import Testing
@testable import PuggleDBKit

// Shared by the Workbench, CLI, catalog and completion suites.

/// Replies real servers gave to `COMMAND` and `COMMAND DOCS` (Fixtures/RedisCommands), read with a small reader of
/// both protocols.
enum RedisCommandCatalogFixtures {
    /// A fixture’s reply.
    static func reply(_ name: String) throws -> RedisValue {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures/RedisCommands"))
        var reader = Reader(data: try Data(contentsOf: url))
        return try reader.value()
    }

    /// Catalogs read from the fixtures once, shared by the suites.
    static let redis8: RedisCommandCatalog = load(info: "redis-8-command.resp", docs: "redis-8-command-docs.resp3", version: RedisVersion(8, 12, 0),
                                                  modules: [RedisModule(name: "search", version: RedisVersion(moduleVersion: 81201)),
                                                            RedisModule(name: "ReJSON", version: RedisVersion(moduleVersion: 81200)),
                                                            RedisModule(name: "timeseries", version: RedisVersion(moduleVersion: 81200)),
                                                            RedisModule(name: "bf", version: RedisVersion(moduleVersion: 81200)),
                                                            RedisModule(name: "vectorset", version: RedisVersion(1))])
    static let redis72: RedisCommandCatalog = load(info: "redis-7.2-command.resp", docs: "redis-7.2-command-docs.resp", version: RedisVersion(7, 2, 17))
    static let redis62: RedisCommandCatalog = load(info: "redis-6.2-command.resp", docs: nil, version: RedisVersion(6, 2, 24))
    static let redis5: RedisCommandCatalog = load(info: "redis-5-command.resp", docs: nil, version: RedisVersion(5, 0, 14))

    private static func load(info: String, docs: String?, version: RedisVersion, modules: [RedisModule] = []) -> RedisCommandCatalog {
        // A missing fixture fails the tests that use it, through an empty catalog.
        let infoReply = try? reply(info)
        let docsReply = docs.flatMap { try? reply($0) }
        return RedisCommandCatalog(commandInfo: infoReply, commandDocs: docsReply, serverVersion: version, modules: modules)
    }

    /// Reads RESP2 and RESP3 replies.
    struct Reader {
        struct Malformed: Error {}

        let bytes: [UInt8]
        var index = 0

        init(data: Data) { bytes = Array(data) }

        mutating func line() throws -> String {
            let start = index
            while index + 1 < bytes.count, !(bytes[index] == 0x0D && bytes[index + 1] == 0x0A) { index += 1 }
            guard index + 1 < bytes.count else { throw Malformed() }
            let text = String(decoding: bytes[start..<index], as: UTF8.self)
            index += 2
            return text
        }

        mutating func blob(_ length: Int) throws -> Data {
            guard index + length + 2 <= bytes.count else { throw Malformed() }
            let data = Data(bytes[index..<index + length])
            index += length + 2
            return data
        }

        mutating func value() throws -> RedisValue {
            guard index < bytes.count else { throw Malformed() }
            let type = bytes[index]
            index += 1
            let header = try line()
            switch type {
            case UInt8(ascii: "+"): return .simple(header)
            case UInt8(ascii: "-"): return .error(RedisError(message: header))
            case UInt8(ascii: ":"): return .integer(Int64(header) ?? 0)
            case UInt8(ascii: "_"): return .null
            case UInt8(ascii: ","): return .double(RedisValue.bulk(header).double ?? 0)
            case UInt8(ascii: "#"): return .boolean(header == "t")
            case UInt8(ascii: "("): return .bigNumber(header)
            case UInt8(ascii: "$"):
                guard let length = Int(header) else { throw Malformed() }
                return length < 0 ? .null : .bulk(try blob(length))
            case UInt8(ascii: "!"):
                guard let length = Int(header) else { throw Malformed() }
                return .error(RedisError(message: String(decoding: try blob(length), as: UTF8.self)))
            case UInt8(ascii: "="):
                guard let length = Int(header) else { throw Malformed() }
                let text = String(decoding: try blob(length), as: UTF8.self)
                return .verbatim(format: String(text.prefix(3)), text: String(text.dropFirst(4)))
            case UInt8(ascii: "*"), UInt8(ascii: "~"), UInt8(ascii: ">"):
                guard let count = Int(header) else { throw Malformed() }
                if count < 0 { return .null }
                let elements = try (0..<count).map { _ in try value() }
                return type == UInt8(ascii: "*") ? .array(elements) : type == UInt8(ascii: "~") ? .set(elements) : .push(elements)
            case UInt8(ascii: "%"):
                guard let count = Int(header) else { throw Malformed() }
                return .map(try (0..<count).map { _ in RedisPair(key: try value(), value: try value()) })
            default:
                throw Malformed()
            }
        }
    }
}

/// A session whose connections can hold a command until they’re closed, to test timeouts and Cancel; everything
/// else is answered by `respond` and recorded.
final class RedisWorkbenchTestSession: RedisSession, @unchecked Sendable {
    // Unchecked: `log` and `connections` are only touched under `lock`.
    typealias Responder = @Sendable (_ command: RedisCommand, _ database: Int, _ node: RedisNode?) async -> RedisValue

    let profile = RedisProfile()
    let server: RedisServerInfo
    let nodes: [RedisNode]
    let respond: Responder
    private let lock = NSLock()
    private var log: [(command: RedisCommand, node: RedisNode?, connection: Int?)] = []
    private var connections: [RedisWorkbenchTestConnection] = []
    /// Commands that never get a reply: the connection holds them until it’s closed.
    let hangingCommands: Set<String>
    /// Commands a read-only connection refuses (a pipeline holding one is refused whole), as the client does.
    let writeCommands: Set<String>
    /// Commands whose sending loses the connection.
    let losingCommands: Set<String>
    /// Whether opening a connection fails.
    let opensFail: Bool

    init(server: RedisServerInfo = .scripted(), nodes: [RedisNode] = [RedisNode(host: "127.0.0.1", port: 6379)], hanging: Set<String> = [],
         readOnlyRefuses writeCommands: Set<String> = [], losing: Set<String> = [], opensFail: Bool = false, respond: @escaping Responder) {
        self.server = server
        self.nodes = nodes
        hangingCommands = hanging
        self.writeCommands = writeCommands
        losingCommands = losing
        self.opensFail = opensFail
        self.respond = respond
    }

    /// The command lines sent, in order, on any connection or through the session.
    var sentLines: [String] { lock.withLock { log.map(\.command.description) } }
    /// Which connection (by opening order) or node each command went to.
    var sent: [(command: RedisCommand, node: RedisNode?, connection: Int?)] { lock.withLock { log } }
    var openedConnections: [RedisWorkbenchTestConnection] { lock.withLock { connections } }

    func note(_ command: RedisCommand, node: RedisNode?, connection: Int?) {
        lock.withLock { log.append((command, node, connection)) }
    }

    var topology: RedisTopology {
        get async { nodes.count == 1 && nodes[0].slots.isEmpty ? .standalone(nodes[0]) : .cluster(nodes) }
    }

    var primaries: [RedisNode] {
        get async { nodes.filter { $0.role == .primary } }
    }

    func send(_ command: RedisCommand, database: Int) async throws -> RedisValue {
        note(command, node: nil, connection: nil)
        return try await respond(command, database, nil).unwrapped()
    }

    func pipeline(_ commands: [RedisCommand], database: Int) async throws -> [RedisValue] {
        var replies: [RedisValue] = []
        for command in commands {
            note(command, node: nil, connection: nil)
            replies.append(await respond(command, database, nil))
        }
        return replies
    }

    func send(_ command: RedisCommand, database: Int, on node: RedisNode) async throws -> RedisValue {
        note(command, node: node, connection: nil)
        return try await respond(command, database, node).unwrapped()
    }

    func pipeline(_ commands: [RedisCommand], database: Int, on node: RedisNode) async throws -> [RedisValue] {
        var replies: [RedisValue] = []
        for command in commands {
            note(command, node: node, connection: nil)
            replies.append(await respond(command, database, node))
        }
        return replies
    }

    func openConnection(database: Int, on node: RedisNode?, name: String) async throws -> any RedisConnection {
        if opensFail { throw DatabaseError.connection(message: "Couldn’t connect to 127.0.0.1:6379.") }
        let number = lock.withLock { connections.count }
        let connection = RedisWorkbenchTestConnection(session: self, number: number, node: node ?? nodes[0], database: database, name: name)
        lock.withLock { connections.append(connection) }
        return connection
    }

    func refreshTopology() async throws {}

    func disconnect() async {
        for connection in openedConnections { await connection.close() }
    }
}

/// A connection of a `RedisWorkbenchTestSession`: replies come from the session’s responder, in order; a hanging
/// command waits until the connection is closed, then fails as a lost connection would.
final class RedisWorkbenchTestConnection: RedisConnection, @unchecked Sendable {
    // Unchecked: mutable state is only touched under `lock`.
    let session: RedisWorkbenchTestSession
    let number: Int
    let node: RedisNode
    let name: String
    let protocolVersion: RedisProtocolVersion = .resp2
    let clientID: Int64? = 9
    private let lock = NSLock()
    private var currentDatabase: Int
    private var closed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(session: RedisWorkbenchTestSession, number: Int, node: RedisNode, database: Int, name: String) {
        self.session = session
        self.number = number
        self.node = node
        self.name = name
        currentDatabase = database
    }

    /// The database it was opened in or switched to.
    var database: Int {
        get async { lock.withLock { currentDatabase } }
    }

    var isClosed: Bool { lock.withLock { closed } }

    private func answer(_ command: RedisCommand) async throws -> RedisValue {
        guard !isClosed else { throw DatabaseError.connection(message: "The connection is closed.") }
        session.note(command, node: node, connection: number)
        if session.losingCommands.contains(command.name) {
            await close()
            throw DatabaseError.connection(message: "The connection to 127.0.0.1:6379 was lost.")
        }
        if session.hangingCommands.contains(command.name) {
            await withCheckedContinuation { continuation in
                let alreadyClosed = lock.withLock {
                    if closed { return true }
                    waiters.append(continuation)
                    return false
                }
                if alreadyClosed { continuation.resume() }
            }
            throw DatabaseError.connection(message: "The connection was closed.")
        }
        let reply = await session.respond(command, await database, node)
        if command.name == "SELECT", reply.error == nil, let index = command.arguments.dropFirst().first.flatMap({ Int(String(decoding: $0, as: UTF8.self)) }) {
            lock.withLock { currentDatabase = index }
        }
        return reply
    }

    func send(_ command: RedisCommand) async throws -> RedisValue {
        if session.writeCommands.contains(command.name) { throw DatabaseError.readOnly }
        return try await answer(command).unwrapped()
    }

    func pipeline(_ commands: [RedisCommand]) async throws -> [RedisValue] {
        if commands.contains(where: { session.writeCommands.contains($0.name) }) { throw DatabaseError.readOnly }
        var replies: [RedisValue] = []
        for command in commands { replies.append(try await answer(command)) }
        return replies
    }

    /// The name it was opened with.
    var connectionName: String { name }

    func sendWithoutReply(_ command: RedisCommand) async throws {}

    func messages() -> AsyncThrowingStream<RedisValue, any Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func close() async {
        let waiting = lock.withLock {
            closed = true
            let waiting = waiters
            waiters = []
            return waiting
        }
        for waiter in waiting { waiter.resume() }
    }
}

extension RedisValue {
    /// The classic rendering, for short expectations.
    var workbenchText: String { RedisReplyText.format(self) }
}
