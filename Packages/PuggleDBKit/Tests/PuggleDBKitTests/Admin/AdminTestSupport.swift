import Foundation
import Testing
@testable import PuggleDBKit

/// Sessions on the in-memory server for the user, role, index and validation tests, through the real client.
enum AdminTest {
    /// A session to `server`, signed in as `user` of `database` with `password` when given.
    static func session(
        _ server: some MongoCommandHandler,
        readOnly: Bool = false,
        user: String? = nil,
        password: String? = nil,
        database: String = "admin"
    ) async throws -> any MongoSession {
        let connector = MongoClientConnector(transportFactory: InMemoryTransportFactory(handler: server), dnsResolver: StaticDNSResolver(), appVersion: "9.9.9")
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()))
        let uri = user.map { "mongodb://\($0)@localhost:27017/?authSource=\(database)" } ?? "mongodb://localhost:27017"
        profile.apply(try ConnectionString.parse(uri))
        profile.isReadOnly = readOnly
        return try await connector.connect(ConnectionRequest(profile: profile, secrets: ConnectionSecrets(password: password)))
    }

    /// Runs `body` with a session, disconnecting after.
    static func withSession(
        _ server: some MongoCommandHandler,
        readOnly: Bool = false,
        _ body: (any MongoSession) async throws -> Void
    ) async throws {
        let session = try await session(server, readOnly: readOnly)
        do {
            try await body(session)
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }

    /// Whether `user` of `database` can sign in with `password`.
    static func signsIn(_ server: InMemoryMongoServer, user: String, password: String, database: String) async -> Bool {
        do {
            let session = try await session(server, user: user, password: password, database: database)
            await session.disconnect()
            return true
        } catch {
            return false
        }
    }

    /// The server's refusal in `error`, as "code CodeName message".
    static func refusal(_ error: any Error) -> String {
        guard case .server(let refusal)? = error as? DatabaseError else { return "not a refusal: \(error)" }
        return "\(refusal.code ?? 0) \(refusal.codeName ?? "") \(refusal.message)"
    }
}

/// A server that answers as another one does, except that some commands (by name, or an aggregation by its first
/// stage) are refused as given: for statistics a user may not read, or a server that echoes what it was sent.
struct RefusingServer: MongoCommandHandler {
    let inner: any MongoCommandHandler
    /// Refusals by command name, or by `$stage` for an aggregation.
    let refusals: [String: BSONDocument]
    let log: CommandLog

    init(_ inner: any MongoCommandHandler, refusals: [String: BSONDocument], log: CommandLog = CommandLog()) {
        self.inner = inner
        self.refusals = refusals
        self.log = log
    }

    static func unauthorized(_ message: String = "not authorized on shop to execute command") -> BSONDocument {
        ["ok": .double(0), "errmsg": .string(message), "code": .int32(13), "codeName": .string("Unauthorized")]
    }

    func handle(_ command: BSONDocument) async -> BSONDocument {
        log.append(command)
        guard let name = command.keys.first else { return await inner.handle(command) }
        if name == "aggregate", let stage = command["pipeline"]?.arrayValue?.first?.documentValue?.keys.first, let refusal = refusals[stage] {
            return refusal
        }
        if let refusal = refusals[name] { return refusal }
        return await inner.handle(command)
    }
}

/// The commands a test's server received, in order.
final class CommandLog: Sendable {
    private let commands = LockedValue<[BSONDocument]>([])

    func append(_ command: BSONDocument) {
        commands.withLock { $0.append(command) }
    }

    var all: [BSONDocument] { commands.value }

    func named(_ name: String) -> [BSONDocument] {
        all.filter { $0.keys.first == name }
    }
}
