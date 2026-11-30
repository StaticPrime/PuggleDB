import Foundation
import Testing
@testable import PuggleDBKit

// Shared by the suites of backups, restores, server files, database tasks, SQL Server Agent, Extended Events and Query
// Store; add to it rather than writing another.

/// A SQL Server session with no server behind it: every run is answered by a responder from the SQL as sent and the
/// database it runs in, and every call is recorded, pooled or on a connection of its own.
final class AdminDataSession: SQLServerSession, @unchecked Sendable {
    // Unchecked: `log` and `opened` are only touched under `lock`.

    /// One run, as it was sent.
    struct Call: Hashable {
        var sql: String
        var database: String
        /// On a connection of its own (`openConnection`) rather than a pooled one.
        var isDedicated: Bool
        var options: RelationalExecuteOptions
        /// The connection it ran on, counting from 1 in the order they were opened or lent.
        var connection: Int
    }

    /// Answers a run: the events a server sends for `sql` in `database`. A throw ends the run’s stream with it, as a
    /// lost connection or a timeout would.
    typealias Responder = @Sendable (_ sql: String, _ database: String) throws -> [RelationalEvent]

    let profile: SQLServerProfile
    let server: SQLServerServerInfo
    private let respond: Responder
    private let lock = NSLock()
    private var log: [Call] = []
    private var opened: [AdminDataConnection] = []

    init(server: SQLServerServerInfo = AdminDataTest.sql2022, profile: SQLServerProfile = SQLServerProfile(name: "Test"), respond: @escaping Responder) {
        self.server = server
        self.profile = profile
        self.respond = respond
    }

    var kind: DatabaseKind { server.isAzureSQLDatabase ? .azureSQL : .sqlServer }
    var dialect: any RelationalDialect { SQLServerDialect(server: server) }
    var serverDescription: String { server.serverDescription }
    var serverVersion: String { server.productVersion }
    var user: String { server.login }
    var isReadOnly: Bool { profile.isReadOnly }
    var defaultDatabase: String { server.isAzureSQLDatabase ? "shop" : "master" }

    /// Every run, in order.
    var calls: [Call] { lock.withLock { log } }
    /// The SQL of every run, in order.
    var sentSQL: [String] { calls.map(\.sql) }
    /// Every connection opened or lent, in order.
    var connections: [AdminDataConnection] { lock.withLock { opened } }

    func databases() async throws -> [RelationalDatabase] {
        [RelationalDatabase(name: "master", isSystem: true, state: "ONLINE"), RelationalDatabase(name: "shop", state: "ONLINE")]
    }

    func withConnection<T: Sendable>(to database: String, _ body: @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
        try await body(connection(to: database, isDedicated: false))
    }

    func openConnection(to database: String) async throws -> any RelationalConnection {
        connection(to: database, isDedicated: true)
    }

    func openConnection(database: String?) async throws -> any SQLServerConnection {
        connection(to: database ?? defaultDatabase, isDedicated: true)
    }

    func disconnect() async {
        for connection in connections { await connection.close() }
    }

    private func connection(to database: String, isDedicated: Bool) -> AdminDataConnection {
        let number = lock.withLock { opened.count + 1 }
        let connection = AdminDataConnection(database: database, processID: 50 + number) { [weak self] sql, options in
            guard let self else { throw DatabaseError.connection(message: "The session is closed.") }
            self.lock.withLock {
                self.log.append(Call(sql: sql, database: database, isDedicated: isDedicated, options: options, connection: number))
            }
            return try self.respond(sql, database)
        }
        lock.withLock { opened.append(connection) }
        return connection
    }
}

/// A connection from an `AdminDataSession`: runs go to the session’s responder, messages to the message handler as
/// they’re sent.
final class AdminDataConnection: SQLServerConnection, @unchecked Sendable {
    // Unchecked: mutable state is only touched under `lock`.
    typealias Responder = @Sendable (_ sql: String, _ options: RelationalExecuteOptions) throws -> [RelationalEvent]

    let database: String
    let processID: Int
    private let respond: Responder
    private let lock = NSLock()
    private var closed = false
    private var handler: (@Sendable (RelationalMessage) -> Void)?

    init(database: String, processID: Int, respond: @escaping Responder) {
        self.database = database
        self.processID = processID
        self.respond = respond
    }

    var isClosed: Bool { lock.withLock { closed } }
    var currentDatabase: String { get async { database } }
    var transactionStatus: RelationalTransactionStatus { get async { .idle } }

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        AsyncThrowingStream { continuation in
            guard !isClosed else {
                continuation.finish(throwing: DatabaseError.connection(message: "The connection is closed."))
                return
            }
            do {
                for event in try respond(sql, options) {
                    if case .message(let message) = event { lock.withLock { handler }?(message) }
                    continuation.yield(event)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    func callProcedure(_ name: String, parameters: [SQLServerParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        run("EXEC " + name, parameters: [], options: options)
    }

    func bulkLoad(into table: RelationalObjectRef, columns: [SQLServerBulkColumn], rows: AsyncThrowingStream<[RelationalRow], any Error>,
                  options: SQLServerBulkLoadOptions) async throws -> Int {
        throw DatabaseError.configuration(message: "Bulk loads aren’t scripted.")
    }

    func apply(_ options: SQLServerSessionOptions) async throws {}
    func reset() async throws {}
    func cancel() async {}

    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async {
        lock.withLock { self.handler = handler }
    }

    func close() async {
        lock.withLock { closed = true }
    }
}

// MARK: Builders

/// Servers, replies and backup sets for the suites.
enum AdminDataTest {
    static let sql2022 = SQLServerServerInfo(serverName: "box", productVersion: "16.0.4325.4", majorVersion: 16, productLevel: "RTM", updateLevel: "CU28",
                                             edition: "Developer Edition (64-bit)", engineEdition: .enterprise, collation: "SQL_Latin1_General_CP1_CI_AS",
                                             login: "sa", hostPlatform: "Linux")
    static let sql2025 = server(major: 17)
    static let sql2017 = server(major: 14)
    static let windows2019 = server(major: 15, platform: "Windows")
    static let express = server(major: 16, edition: .express)
    static let azure = server(major: 12, edition: .sqlDatabase)
    static let managedInstance = server(major: 12, edition: .managedInstance, platform: "Windows")

    static func server(major: Int, edition: SQLServerEngineEdition = .enterprise, platform: String = "Linux") -> SQLServerServerInfo {
        SQLServerServerInfo(serverName: "box", productVersion: "\(major).0.1000.0", majorVersion: major, productLevel: "RTM", edition: edition.displayName,
                            engineEdition: edition, collation: "SQL_Latin1_General_CP1_CI_AS", login: "sa", hostPlatform: platform)
    }

    /// A session that answers with the first rule whose text the SQL contains (rules in order), the server’s clock for
    /// the clock query (New York in winter unless a rule answers it), and an error for anything else.
    static func session(server: SQLServerServerInfo = sql2022, _ rules: [(String, [RelationalEvent])] = []) -> AdminDataSession {
        AdminDataSession(server: server) { sql, _ in
            if let rule = rules.first(where: { sql.contains($0.0) }) { return rule.1 }
            if sql.contains("SYSDATETIMEOFFSET()") { return clock() }
            return [.message(Scripted.error("Not scripted: \(sql)"))]
        }
    }

    /// The clock query’s reply: the server’s local time and its offset from UTC.
    static func clock(local: String = "2026-11-29T09:45:00", offsetMinutes: Int = -300) -> [RelationalEvent] {
        Scripted.resultSet(["local_now", "offset_minutes", "zone_name"], [[local, String(offsetMinutes), "(UTC-05:00) Eastern Time (US & Canada)"]])
    }

    /// The New York winter clock the default session answers with.
    static let newYorkClock = SQLServerServerClock(now: utc("2026-11-29T14:45:00Z"), utcOffsetSeconds: -18_000)
    static let utcClock = SQLServerServerClock(now: utc("2026-11-29T14:45:00Z"), utcOffsetSeconds: 0)

    /// "2026-11-28T08:00:00Z" as a date.
    static func utc(_ text: String) -> Date {
        TaskTest.utc(text)
    }

    /// A date from the server’s local time in New York’s winter offset.
    static func local(_ text: String) -> Date {
        newYorkClock.date(fromServerTime: text)!
    }

    /// A result set of text columns, as the server would send it.
    static func rows(_ columns: [String], _ rows: [[String?]]) -> [RelationalEvent] {
        Scripted.resultSet(columns, rows)
    }

    /// A result set from rows written as column-to-value dictionaries (columns in name order), for results with many
    /// columns where only some matter.
    static func table(_ rows: [[String: String?]]) -> [RelationalEvent] {
        let columns = Array(Set(rows.flatMap(\.keys))).sorted()
        return Scripted.resultSet(columns, rows.map { row in columns.map { row[$0] ?? nil } })
    }

    /// An info message, as SQL Server sends one.
    static func info(_ text: String, number: Int) -> RelationalEvent {
        .message(Scripted.info(text, number: number))
    }

    /// An error message, as SQL Server sends one.
    static func error(_ text: String, number: Int = 50000, level: Int = 16) -> RelationalEvent {
        .message(Scripted.error(text, number: number, level: level))
    }

    /// The database family every test backup belongs to.
    static let family = UUID(uuidString: "6B74A3C6-9945-42B2-9F3A-F045CF081AB8")!

    /// A backup set of `shop` for the planner: LSNs as plain numbers, finished at a local time in New York.
    static func set(_ type: SQLServerBackupSetType, _ id: String, first: Int, last: Int, finished: String, copyOnly: Bool = false, base: String? = nil,
                    database: String = "shop", family: UUID = family, fork: UUID? = nil, bulkLogged: Bool = false, damaged: Bool = false,
                    devices: [String]? = nil, familyCount: Int = 1) -> SQLServerBackupSet {
        SQLServerBackupSet(id: id, database: database, type: type, isCopyOnly: copyOnly, position: 1,
                           devices: (devices ?? ["/backups/\(id).bak"]).enumerated().map { SQLServerBackupDevice(kind: .disk, path: $1, familySequence: $0 + 1) },
                           familyCount: familyCount, firstLSN: SQLServerLSN(String(first)), lastLSN: SQLServerLSN(String(last)),
                           checkpointLSN: SQLServerLSN(String(first)), differentialBaseGUID: base.map(guid), backupSetGUID: guid(id), familyGUID: family,
                           firstRecoveryForkGUID: fork ?? family, lastRecoveryForkGUID: fork ?? family, hasBulkLoggedData: bulkLogged, isDamaged: damaged,
                           finished: local(finished))
    }

    /// A stable GUID for a name, so sets can name their bases.
    static func guid(_ name: String) -> UUID {
        var bytes = Array(name.utf8.prefix(16))
        bytes += Array(repeating: 7, count: 16 - bytes.count)
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11], bytes[12],
                           bytes[13], bytes[14], bytes[15]))
    }

    /// Text with plain spaces: the locale’s times put a narrow no-break space before AM and PM.
    static func plain(_ text: String) -> String {
        TaskTest.plain(text)
    }

    static let posix = Locale(identifier: "en_US_POSIX")
    static let newYork = TimeZone(secondsFromGMT: -18_000)!
}

// MARK: Live

/// What the live suites of the server tools share: names for what they make on the shared servers, and removing it.
enum AdminDataLive {
    /// `puggledb_t_<base>_<8 hex>`, for jobs, event sessions, databases and backup files a suite makes.
    static func name(_ base: String) -> String {
        "puggledb_t_" + base + "_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
    }

    /// Deletes backup files the suite wrote (only `puggledb_t_…` ones, and only backup files: the server checks).
    static func deleteBackupFiles(_ paths: [String], session: any SQLServerSession) async {
        for path in paths where SQLServerServerPath.lastComponent(path).hasPrefix("puggledb_t_") {
            _ = try? await session.execute("EXEC master.dbo.xp_delete_file 0, \(AdminDataSQL.literal(path));", in: "master")
        }
    }

    /// Drops a database the suite made, and forgets its backup history.
    static func dropDatabase(_ name: String, session: any SQLServerSession) async {
        guard SQLServerLive.isScratchName(name) else { return }
        _ = try? await session.execute("""
            IF DB_ID(\(AdminDataSQL.literal(name))) IS NOT NULL
            BEGIN
                ALTER DATABASE \(AdminDataSQL.name(name)) SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
                DROP DATABASE \(AdminDataSQL.name(name));
            END
            EXEC msdb.dbo.sp_delete_database_backuphistory @database_name = \(AdminDataSQL.literal(name));
            """, in: "master")
    }

    /// Waits until `condition` holds, checking every half second, for at most `seconds`.
    static func eventually(within seconds: Double = 30, _ condition: () async throws -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(500))
        }
        return try await condition()
    }
}
