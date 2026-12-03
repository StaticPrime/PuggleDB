import Foundation
import Testing
@testable import PuggleDBKit

// Shared by MySQL’s administration suites; add to it rather than writing another.

/// A MySQL session with no server behind it: every run is answered by a responder from the SQL as sent and the database
/// it runs in (empty for none), and every call is recorded, pooled or on a connection of its own.
final class MySQLServerAdminTestSession: MySQLSession, @unchecked Sendable {
    // Unchecked: `log` and `opened` are only touched under `lock`.

    /// One run, as it was sent.
    struct Call: Hashable {
        var sql: String
        var database: String
        /// On a connection of its own (`openConnection`) rather than a pooled one.
        var isDedicated: Bool
        var options: RelationalExecuteOptions
    }

    /// Answers a run: the events a server sends for `sql` in `database`. A throw ends the run’s stream with it.
    typealias Responder = @Sendable (_ sql: String, _ database: String) throws -> [RelationalEvent]

    let profile: MySQLProfile
    let server: MySQLServerInfo
    private let auroraInfo: AuroraInstanceInfo?
    /// The IDs it says its connections have on the server.
    private let ownIDs: Set<UInt32>
    private let respond: Responder
    private let lock = NSLock()
    private var log: [Call] = []
    private var opened: [MySQLServerAdminTestConnection] = []

    init(server: MySQLServerInfo = MySQLServerAdminTest.mysql80, isReadOnly: Bool = false, aurora: AuroraInstanceInfo? = nil,
         host: String = "db.example.com", openConnectionIDs: Set<UInt32> = [], respond: @escaping Responder) {
        var profile = MySQLProfile(name: "Test", kind: server.isAurora ? .auroraMySQL : .mySQL, host: host, authentication: .password(user: "admin"))
        profile.isReadOnly = isReadOnly
        self.profile = profile
        self.server = server
        auroraInfo = aurora
        ownIDs = openConnectionIDs
        self.respond = respond
    }

    /// A session that answers from a list of markers: the first whose text the SQL holds gives the events; anything else
    /// gets MySQL’s syntax error, as a server refusing it would.
    convenience init(server: MySQLServerInfo = MySQLServerAdminTest.mysql80, isReadOnly: Bool = false, host: String = "db.example.com",
                     replies: [(String, [RelationalEvent])]) {
        self.init(server: server, isReadOnly: isReadOnly, host: host) { sql, _ in
            replies.first { sql.contains($0.0) }?.1 ?? [.message(MySQLServerAdminTest.error("Not scripted: \(sql)", number: 1064, sqlState: "42000"))]
        }
    }

    var aurora: AuroraInstanceInfo? {
        get async { auroraInfo }
    }

    func refreshAurora() async throws {}

    var openConnectionIDs: Set<UInt32> {
        get async { ownIDs }
    }

    var kind: DatabaseKind { profile.kind }
    var dialect: any RelationalDialect { MySQLDialect(server: server) }
    var serverDescription: String { server.serverDescription }
    var serverVersion: String { server.versionString }
    var user: String { "admin" }
    var isReadOnly: Bool { profile.isReadOnly }
    var defaultDatabase: String { profile.database }

    /// Every run, in order.
    var calls: [Call] { lock.withLock { log } }
    /// The SQL of every run, in order.
    var sentSQL: [String] { calls.map(\.sql) }
    /// Every connection opened or lent, in order.
    var connections: [MySQLServerAdminTestConnection] { lock.withLock { opened } }

    func databases() async throws -> [RelationalDatabase] {
        [RelationalDatabase(name: "mysql", isSystem: true), RelationalDatabase(name: "shop")]
    }

    func withConnection<T: Sendable>(to database: String, _ body: @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
        try await body(connection(to: database, isDedicated: false))
    }

    func openConnection(to database: String) async throws -> any RelationalConnection {
        connection(to: database, isDedicated: true)
    }

    func openConnection(database: String?) async throws -> any MySQLConnection {
        connection(to: database ?? "", isDedicated: true)
    }

    func disconnect() async {
        for connection in connections { await connection.close() }
    }

    private func connection(to database: String, isDedicated: Bool) -> MySQLServerAdminTestConnection {
        let number = lock.withLock { opened.count + 1 }
        let connection = MySQLServerAdminTestConnection(database: database, connectionID: UInt32(100 + number)) { [weak self] sql, options in
            guard let self else { throw DatabaseError.connection(message: "The session is closed.") }
            self.lock.withLock { self.log.append(Call(sql: sql, database: database, isDedicated: isDedicated, options: options)) }
            return try self.respond(sql, database)
        }
        lock.withLock { opened.append(connection) }
        return connection
    }
}

/// A connection from a `MySQLServerAdminTestSession`: runs go to the responder, with the options applied as a client applies
/// them.
final class MySQLServerAdminTestConnection: MySQLConnection, @unchecked Sendable {
    // Unchecked: mutable state is only touched under `lock`.
    typealias Responder = @Sendable (_ sql: String, _ options: RelationalExecuteOptions) throws -> [RelationalEvent]

    let database: String
    let connectionID: UInt32
    private let respond: Responder
    private let lock = NSLock()
    private var closed = false
    private var warnings = false

    init(database: String, connectionID: UInt32, respond: @escaping Responder) {
        self.database = database
        self.connectionID = connectionID
        self.respond = respond
    }

    var isClosed: Bool { lock.withLock { closed } }

    var transactionStatus: RelationalTransactionStatus {
        get async { .idle }
    }

    var currentDatabase: String {
        get async { database }
    }

    var serverStatus: MySQLServerStatus {
        get async { [.autocommit] }
    }

    var fetchesWarnings: Bool {
        get async { lock.withLock { warnings } }
    }

    func setFetchesWarnings(_ fetches: Bool) async {
        lock.withLock { warnings = fetches }
    }

    func setLocalFileProvider(_ provider: (@Sendable (String) async throws -> AsyncThrowingStream<Data, any Error>)?) async {}

    func apply(_ options: MySQLSessionOptions) async throws {}

    func reset() async throws {}

    func ping() async throws {}

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        AsyncThrowingStream { continuation in
            guard !isClosed else {
                continuation.finish(throwing: DatabaseError.connection(message: "The connection is closed."))
                return
            }
            do {
                for event in ScriptedRelationalConnection.applying(options, to: try respond(sql, options)) {
                    continuation.yield(event)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    func cancel() async {}

    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async {}

    func close() async {
        lock.withLock { closed = true }
    }
}

/// Servers and replies for MySQL’s administration suites.
enum MySQLServerAdminTest {
    /// MySQL 8.0, like Aurora MySQL 3 without Aurora.
    static let mysql80 = MySQLServerInfo(versionString: "8.0.42", connectionID: 7, defaultAuthPlugin: "mysql_native_password", hostName: "box",
                                         sqlMode: "ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES,NO_ZERO_IN_DATE,NO_ZERO_DATE,ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION",
                                         currentUser: "admin@%")
    /// MySQL 8.4.
    static let mysql84 = MySQLServerInfo(versionString: "8.4.7", connectionID: 7, hostName: "box", sqlMode: "STRICT_TRANS_TABLES", currentUser: "admin@%",
                                         requiresSecureTransport: true)
    /// An older MySQL 8.0, before the Performance Schema’s process list and the REPLICA words.
    static let mysql8019 = MySQLServerInfo(versionString: "8.0.19", connectionID: 7, sqlMode: "STRICT_TRANS_TABLES", currentUser: "admin@%")
    /// Amazon Aurora MySQL 3’s writer.
    static let aurora3 = MySQLServerInfo(versionString: "8.0.39", flavor: .auroraMySQL(auroraVersion: "3.10.2"), connectionID: 7,
                                         defaultAuthPlugin: "mysql_native_password", hostName: "ip-10-0-1-5", sqlMode: "STRICT_TRANS_TABLES", currentUser: "admin@%")
    /// Amazon Aurora MySQL 3’s reader.
    static let aurora3Reader = MySQLServerInfo(versionString: "8.0.39", flavor: .auroraMySQL(auroraVersion: "3.10.2"), connectionID: 7, sqlMode: "STRICT_TRANS_TABLES",
                                               currentUser: "admin@%", innoDBReadOnly: true)
    /// Amazon Aurora MySQL 8.4’s writer, on a four-part patch version.
    static let aurora84 = MySQLServerInfo(versionString: "8.4.7", flavor: .auroraMySQL(auroraVersion: "8.4.7.1"), connectionID: 7, sqlMode: "STRICT_TRANS_TABLES",
                                          currentUser: "admin@%", requiresSecureTransport: true)
    /// MySQL 8.0 with the Performance Schema off.
    static let noPerformanceSchema = MySQLServerInfo(versionString: "8.0.42", connectionID: 7, sqlMode: "", currentUser: "admin@%", performanceSchema: false)
    /// MySQL 8.0 whose session doesn’t take backslashes as escapes.
    static let noBackslashEscapes = MySQLServerInfo(versionString: "8.0.42", connectionID: 7, sqlMode: "NO_BACKSLASH_ESCAPES,STRICT_TRANS_TABLES",
                                                    currentUser: "admin@%")

    /// The events of a result set whose values are all text.
    static func rows(_ columns: [String], _ rows: [RelationalRow]) -> [RelationalEvent] {
        Scripted.resultSet(columns, rows)
    }

    /// An error as MySQL sends one: its SQLSTATE as the code and its error number as the number.
    static func error(_ text: String, number: Int, sqlState: String = "HY000") -> RelationalMessage {
        RelationalMessage(severity: .error, code: sqlState, number: number, message: text)
    }

    /// The events of a statement the server refuses.
    static func refused(_ text: String, number: Int, sqlState: String = "HY000") -> [RelationalEvent] {
        [.message(error(text, number: number, sqlState: sqlState))]
    }

    /// The events of a statement that ran without returning rows.
    static let ok: [RelationalEvent] = [Scripted.affected(0)]

    /// MySQL’s refusal of SET GLOBAL to an account without the privilege, as Aurora’s master user gets it.
    static let setGlobalRefusal = refused("Access denied; you need (at least one of) the SUPER or SYSTEM_VARIABLES_ADMIN privilege(s) for this operation",
                                          number: 1227, sqlState: "42000")
}
