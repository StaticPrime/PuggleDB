import Foundation
import Testing
@testable import PuggleDBKit

/// A PostgreSQL session for unit tests: answers every statement with `respond`, and records what ran. Shared by the
/// PostgreSQL suites; add to it rather than writing another.
final class FakePostgresSession: PostgresSession, @unchecked Sendable {
    typealias Responder = @Sendable (_ sql: String, _ parameters: [String?], _ database: String) throws -> [PGResult]

    let profile: PostgresProfile
    let serverVersion: PGServerVersion
    let user: String
    private let lock = NSLock()
    private var log: [(sql: String, parameters: [String?], database: String)] = []
    private var copiedIn: [String: Data] = [:]
    private let respond: Responder
    private let databaseList: [PGDatabase]
    /// What `COPY … TO STDOUT` sends, by statement.
    let copyOutData: @Sendable (String) -> Data
    /// Checks what a `COPY … FROM STDIN` received once it's all there, as the server would: a throw fails the copy.
    let checkCopyIn: @Sendable (_ sql: String, _ data: Data) throws -> Void
    /// Whether connections follow BEGIN, COMMIT, ROLLBACK and failures in `transactionStatus` (otherwise always idle).
    let tracksTransactions: Bool
    /// How many bytes `COPY … TO STDOUT` sends at a time (all at once by default).
    let copyOutChunkSize: Int

    init(version: Int = 170_002, user: String = "postgres", profile: PostgresProfile = PostgresProfile(name: "Fake"),
         databases: [PGDatabase] = [PGDatabase(name: "postgres")], copyOutData: @escaping @Sendable (String) -> Data = { _ in Data() },
         checkCopyIn: @escaping @Sendable (String, Data) throws -> Void = { _, _ in }, tracksTransactions: Bool = false,
         copyOutChunkSize: Int = .max, respond: @escaping Responder = { _, _, _ in [PGResult()] }) {
        self.profile = profile
        serverVersion = PGServerVersion(number: version, text: "\(version / 10_000).\(version % 100)")
        self.user = user
        databaseList = databases
        self.copyOutData = copyOutData
        self.checkCopyIn = checkCopyIn
        self.tracksTransactions = tracksTransactions
        self.copyOutChunkSize = max(copyOutChunkSize, 1)
        self.respond = respond
    }

    /// Every statement run so far, in order.
    var executed: [(sql: String, parameters: [String?], database: String)] { lock.withLock { log } }

    /// What `COPY … FROM STDIN` received, by statement.
    var copied: [String: Data] { lock.withLock { copiedIn } }

    func run(_ sql: String, _ parameters: [String?], _ database: String) throws -> [PGResult] {
        lock.withLock { log.append((sql, parameters, database)) }
        return try respond(sql, parameters, database)
    }

    func received(_ data: Data, for sql: String) {
        lock.withLock { copiedIn[sql, default: Data()].append(data) }
    }

    func databases() async throws -> [PGDatabase] { databaseList }

    func execute(_ sql: String, parameters: [String?], in database: String, options: PGExecuteOptions) async throws -> [PGResult] {
        try run(sql, parameters, database)
    }

    func withConnection<T: Sendable>(to database: String, _ body: @Sendable (any PostgresConnection) async throws -> T) async throws -> T {
        try await body(FakePostgresConnection(session: self, database: database))
    }

    func openConnection(to database: String) async throws -> any PostgresConnection {
        FakePostgresConnection(session: self, database: database)
    }

    func disconnect() async {}
}

/// A connection of a `FakePostgresSession`: runs statements through the session's responder.
final class FakePostgresConnection: PostgresConnection, @unchecked Sendable {
    let session: FakePostgresSession
    let database: String
    let processID: Int32 = 4242
    private let lock = NSLock()
    private var noticeHandler: (@Sendable (PGNotice) -> Void)?
    private var notificationHandler: (@Sendable (PGNotification) -> Void)?
    private var status = PGTransactionStatus.idle

    init(session: FakePostgresSession, database: String) {
        self.session = session
        self.database = database
    }

    var transactionStatus: PGTransactionStatus { get async { lock.withLock { status } } }

    /// Runs a statement through the session, following the transaction when the session tracks them: a failure in a
    /// transaction fails it until ROLLBACK (or ROLLBACK TO SAVEPOINT).
    private func run(_ sql: String, _ parameters: [String?]) throws -> [PGResult] {
        guard session.tracksTransactions else { return try session.run(sql, parameters, database) }
        let command = sql.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let current = lock.withLock { status }
        if current == .failed, !command.hasPrefix("ROLLBACK") {
            _ = try? session.run(sql, parameters, database)
            throw PGError(PGNotice(severity: "ERROR", code: "25P02", message: "current transaction is aborted, commands ignored until end of transaction block"))
        }
        do {
            let results = try session.run(sql, parameters, database)
            lock.withLock {
                if command.hasPrefix("BEGIN") || command.hasPrefix("START TRANSACTION") {
                    status = .inTransaction
                } else if command.hasPrefix("ROLLBACK TO") {
                    status = .inTransaction
                } else if command.hasPrefix("COMMIT") || command.hasPrefix("ROLLBACK") || command.hasPrefix("END") {
                    status = .idle
                }
            }
            return results
        } catch {
            lock.withLock { if status == .inTransaction { status = .failed } }
            throw error
        }
    }
    var parameters: [String: String] { get async { ["server_version": session.serverVersion.text, "TimeZone": "UTC", "DateStyle": "ISO, MDY"] } }

    func execute(_ sql: String, parameters: [String?], options: PGExecuteOptions) async throws -> [PGResult] {
        try run(sql, parameters)
    }

    func stream(_ sql: String, parameters: [String?], batchSize: Int, columns: @Sendable ([PGColumn]) async throws -> Void,
                rows: @Sendable ([PGRow]) async throws -> Void) async throws -> String {
        let result = try run(sql, parameters).last ?? PGResult()
        try await columns(result.columns)
        var start = 0
        while start < result.rows.count {
            try await rows(Array(result.rows[start..<min(start + max(batchSize, 1), result.rows.count)]))
            start += max(batchSize, 1)
        }
        return result.commandTag
    }

    func copyOut(_ sql: String, chunk: @Sendable (Data) async throws -> Void) async throws -> String {
        _ = try run(sql, [])
        let data = session.copyOutData(sql)
        var start = data.startIndex
        repeat {
            let end = data.index(start, offsetBy: min(session.copyOutChunkSize, data.endIndex - start))
            try await chunk(data[start..<end])
            start = end
        } while start < data.endIndex
        return "COPY \(data.split(separator: UInt8(ascii: "\n")).count)"
    }

    func copyIn(_ sql: String, next: @Sendable () async throws -> Data?) async throws -> String {
        _ = try run(sql, [])
        var lines = 0
        var all = Data()
        do {
            while let data = try await next() {
                session.received(data, for: sql)
                all.append(data)
                lines += data.split(separator: UInt8(ascii: "\n")).count
            }
            try session.checkCopyIn(sql, all)
        } catch {
            if session.tracksTransactions { lock.withLock { if status == .inTransaction { status = .failed } } }
            throw error
        }
        return "COPY \(lines)"
    }

    func cancel() async {}

    func setNoticeHandler(_ handler: (@Sendable (PGNotice) -> Void)?) async { lock.withLock { noticeHandler = handler } }
    func setNotificationHandler(_ handler: (@Sendable (PGNotification) -> Void)?) async { lock.withLock { notificationHandler = handler } }

    /// Sends a notice to whoever is listening, as the server would.
    func send(_ notice: PGNotice) { lock.withLock { noticeHandler }?(notice) }

    func close() async {}
}

extension PGResult {
    /// A result for fakes: text columns unless `types` says otherwise.
    static func rows(_ names: [String], types: [UInt32]? = nil, _ rows: [PGRow], tag: String? = nil) -> PGResult {
        let columns = names.enumerated().map { index, name in
            PGColumn(name: name, typeOID: types?[index] ?? PGTypeOID.text, typeName: "")
        }
        return PGResult(columns: columns, rows: rows, commandTag: tag ?? "SELECT \(rows.count)")
    }
}

/// A live PostgreSQL server for tests, named by `PUGGLEDB_LIVE_PG_URI` (a `postgresql://` URI with a superuser's
/// password); tests that need it are skipped without it, their suites `.enabled(if: PGLive.isAvailable), .inPGTurns`.
/// With Docker:
///
///     docker run -d --rm --name puggledb-test-pg -e POSTGRES_PASSWORD=pug -p 127.0.0.1:55400:5432 postgres:17-alpine
///     PUGGLEDB_LIVE_PG_URI='postgresql://postgres:pug@127.0.0.1:55400/postgres?sslmode=disable' swift test
enum PGLive {
    static var uri: String? { ProcessInfo.processInfo.environment["PUGGLEDB_LIVE_PG_URI"] }
    static var isAvailable: Bool { uri != nil }

    /// A session to the live server, on its database (or `database`).
    static func session(database: String? = nil) async throws -> any PostgresSession {
        guard let uri else { throw DatabaseError.configuration(message: "PUGGLEDB_LIVE_PG_URI isn't set.") }
        var (profile, password) = try PostgresConnectionString.parse(uri)
        if let database { profile.database = database }
        return try await PostgresClientConnector(appVersion: "test").connect(PostgresConnectionRequest(profile: profile, secrets: ConnectionSecrets(password: password)))
    }

    /// A session to the live server signed in as `user` with `password` (a role a test made), on its database (or
    /// `database`).
    static func session(user: String, password: String, database: String? = nil) async throws -> any PostgresSession {
        guard let uri else { throw DatabaseError.configuration(message: "PUGGLEDB_LIVE_PG_URI isn't set.") }
        var (profile, _) = try PostgresConnectionString.parse(uri)
        profile.username = user
        profile.auth = .password
        if let database { profile.database = database }
        return try await PostgresClientConnector(appVersion: "test").connect(PostgresConnectionRequest(profile: profile, secrets: ConnectionSecrets(password: password)))
    }

    /// Runs `body` with a database of its own, made for it and dropped afterwards (closing any connection left to it,
    /// from PostgreSQL 13; 12 has no `WITH (FORCE)`).
    static func withScratchDatabase(_ body: (any PostgresSession, String) async throws -> Void) async throws {
        let admin = try await session()
        let name = "puggledb_test_" + UUID().uuidString.prefix(8).lowercased()
        let drop = "DROP DATABASE IF EXISTS \(name)" + (admin.serverVersion.major >= 13 ? " WITH (FORCE)" : "")
        _ = try await admin.execute("CREATE DATABASE \(name)", in: admin.profile.initialDatabase)
        let session = try await session(database: name)
        do {
            try await body(session, name)
        } catch {
            await session.disconnect()
            _ = try? await admin.execute(drop, in: admin.profile.initialDatabase)
            await admin.disconnect()
            throw error
        }
        await session.disconnect()
        _ = try? await admin.execute(drop, in: admin.profile.initialDatabase)
        await admin.disconnect()
    }
}

/// The pug shop, PuggleDB's sample PostgreSQL database (`Tools/postgres-sample.sql`), read from the repository.
enum PGSample {
    /// The script, found from this file's place in the repository.
    static let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // Postgres
        .deletingLastPathComponent() // PuggleDBKitTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // PuggleDBKit
        .deletingLastPathComponent() // Packages
        .deletingLastPathComponent() // the repository
        .appendingPathComponent("Tools/postgres-sample.sql")

    /// The script's text: one string of statements, run as a single transaction when sent at once.
    static func script() throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    /// How many rows each table and materialized view holds once it's loaded, by qualified name.
    static let rowCounts: [String: Int] = [
        "public.categories": 14, "public.customers": 40, "public.products": 25, "public.orders": 200, "public.order_items": 600,
        "public.reviews": 60, "public.promotions": 5, "public.events": 300, "public.big_spenders": 7, "analytics.daily_sales": 149,
    ]
}

extension PGLive {
    /// Runs `body` with a database of its own holding the pug shop, made for it and dropped afterwards.
    static func withSampleDatabase(_ body: (any PostgresSession, String) async throws -> Void) async throws {
        try await withScratchDatabase { session, database in
            _ = try await session.execute(PGSample.script(), in: database)
            try await body(session, database)
        }
    }
}

// MARK: - Turns

/// PostgreSQL's live tests run a few at a time, whichever suite they're in: all at once they ask the server for more
/// connections than it lets in (`max_connections`, 100 unless set), and refuse one another. The suites' time limits leave
/// room for the wait.
struct PGLiveTurns: SuiteTrait, TestTrait, TestScoping {
    private static let gate = AsyncGate(places: 3)

    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        await Self.gate.enter()
        do {
            try await function()
        } catch {
            await Self.gate.leave()
            throw error
        }
        await Self.gate.leave()
    }
}

extension Trait where Self == PGLiveTurns {
    /// The suite's tests run a few at a time, with those of every other PostgreSQL suite that says so.
    static var inPGTurns: Self { Self() }
}
