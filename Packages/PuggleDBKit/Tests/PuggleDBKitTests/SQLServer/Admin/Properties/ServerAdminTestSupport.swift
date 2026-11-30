import Foundation
import Testing
@testable import PuggleDBKit

// Shared by the server administration’s suites (Server Status, security, properties, health, logs, reports, topology,
// Azure and the maintenance task); add to it rather than writing another.

/// A SQL Server session with no server behind it: every run is answered by `respond` with the events a server would
/// send, and every call is recorded. Pooled and dedicated connections both go to the same responder.
final class ServerAdminSession: SQLServerSession, @unchecked Sendable {
    // Unchecked: `log` and `connections` are only touched under `lock`.

    /// One run, as it was sent.
    struct Call: Hashable {
        var sql: String
        var database: String
        var options: RelationalExecuteOptions
        /// Sent on a connection of its own (`openConnection`), rather than a pooled one.
        var isDedicated: Bool
    }

    /// Answers a run: the events the server sends for `sql` in `database`. A throw ends the run’s stream with it.
    typealias Responder = @Sendable (_ sql: String, _ database: String) throws -> [RelationalEvent]

    let profile: SQLServerProfile
    let server: SQLServerServerInfo
    let isReadOnly: Bool
    let defaultDatabase: String
    private let respond: Responder
    private let lock = NSLock()
    private var log: [Call] = []
    private var connections: [ServerAdminConnection] = []

    init(server: SQLServerServerInfo = ServerAdminTest.sql2022, isReadOnly: Bool = false, defaultDatabase: String = "master", respond: @escaping Responder) {
        var profile = SQLServerProfile(name: "Test", host: "db.example.com", database: defaultDatabase, authentication: .sqlLogin(user: "sa"))
        profile.isReadOnly = isReadOnly
        profile.kind = server.isAzureSQLDatabase ? .azureSQL : .sqlServer
        self.profile = profile
        self.server = server
        self.isReadOnly = isReadOnly
        self.defaultDatabase = defaultDatabase
        self.respond = respond
    }

    /// A session that answers from a list of markers: the first whose text the SQL holds gives the events; anything
    /// else gets an error message, as a server refusing it would.
    convenience init(server: SQLServerServerInfo = ServerAdminTest.sql2022, isReadOnly: Bool = false, defaultDatabase: String = "master",
                     replies: [(String, [RelationalEvent])]) {
        self.init(server: server, isReadOnly: isReadOnly, defaultDatabase: defaultDatabase) { sql, _ in
            replies.first { sql.contains($0.0) }?.1 ?? [.message(Scripted.error("Not scripted: \(sql)"))]
        }
    }

    var kind: DatabaseKind { profile.kind }
    var dialect: any RelationalDialect { SQLServerDialect(server: server) }
    var serverDescription: String { server.serverDescription }
    var serverVersion: String { server.productVersion }
    var user: String { server.login }

    /// Every run, in order.
    var calls: [Call] { lock.withLock { log } }
    /// The SQL of every run, in order.
    var sentSQL: [String] { calls.map(\.sql) }
    /// Every connection made, pooled and dedicated.
    var openedConnections: [ServerAdminConnection] { lock.withLock { connections } }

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
        for connection in openedConnections { await connection.close() }
    }

    private func connection(to database: String, isDedicated: Bool) -> ServerAdminConnection {
        let inner = ScriptedRelationalConnection(database: database) { [weak self] sql, _, options in
            guard let self else { throw DatabaseError.connection(message: "The session is closed.") }
            self.lock.withLock { self.log.append(Call(sql: sql, database: database, options: options, isDedicated: isDedicated)) }
            return try self.respond(sql, database)
        }
        let connection = ServerAdminConnection(inner: inner)
        lock.withLock { connections.append(connection) }
        return connection
    }
}

/// A connection of a `ServerAdminSession`: runs go to the session’s responder through a scripted relational connection.
final class ServerAdminConnection: SQLServerConnection, @unchecked Sendable {
    let inner: ScriptedRelationalConnection
    let processID = 77

    init(inner: ScriptedRelationalConnection) {
        self.inner = inner
    }

    var database: String { inner.database }
    var currentDatabase: String { get async { inner.database } }
    var transactionStatus: RelationalTransactionStatus { get async { await inner.transactionStatus } }
    var isClosed: Bool { inner.isClosed }

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        inner.run(sql, parameters: parameters, options: options)
    }

    func callProcedure(_ name: String, parameters: [SQLServerParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        inner.run("EXEC " + name, parameters: [], options: options)
    }

    func bulkLoad(into table: RelationalObjectRef, columns: [SQLServerBulkColumn], rows: AsyncThrowingStream<[RelationalRow], any Error>,
                  options: SQLServerBulkLoadOptions) async throws -> Int {
        throw DatabaseError.configuration(message: "Bulk loads aren’t scripted.")
    }

    func apply(_ options: SQLServerSessionOptions) async throws {}
    func reset() async throws {}
    func cancel() async { await inner.cancel() }
    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async { await inner.setMessageHandler(handler) }
    func close() async { await inner.close() }
}

/// Servers and results for the server administration’s suites.
enum ServerAdminTest {
    static let sql2017 = SQLServerServerInfo(serverName: "BOX", productVersion: "14.0.3465.1", majorVersion: 14, productLevel: "RTM", updateLevel: "CU31",
                                             edition: "Developer Edition (64-bit)", engineEdition: .enterprise, collation: "SQL_Latin1_General_CP1_CI_AS",
                                             login: "sa", hostPlatform: "Linux")
    static let sql2019 = SQLServerServerInfo(serverName: "BOX", productVersion: "15.0.4385.2", majorVersion: 15, productLevel: "RTM", updateLevel: "CU28",
                                             edition: "Developer Edition (64-bit)", engineEdition: .enterprise, collation: "SQL_Latin1_General_CP1_CI_AS",
                                             login: "sa", hostPlatform: "Windows")
    static let sql2022 = SQLServerServerInfo(serverName: "BOX", productVersion: "16.0.4135.4", majorVersion: 16, productLevel: "RTM", updateLevel: "CU15",
                                             edition: "Developer Edition (64-bit)", engineEdition: .enterprise, collation: "SQL_Latin1_General_CP1_CI_AS",
                                             login: "sa", hostPlatform: "Linux")
    static let sql2025 = SQLServerServerInfo(serverName: "BOX", productVersion: "17.0.1000.7", majorVersion: 17, productLevel: "RTM",
                                             edition: "Developer Edition (64-bit)", engineEdition: .enterprise, collation: "SQL_Latin1_General_CP1_CI_AS",
                                             login: "sa", hostPlatform: "Linux")
    static let standard2022 = SQLServerServerInfo(serverName: "BOX", productVersion: "16.0.4135.4", majorVersion: 16, productLevel: "RTM",
                                                  edition: "Standard Edition (64-bit)", engineEdition: .standard, collation: "SQL_Latin1_General_CP1_CI_AS",
                                                  login: "sa", hostPlatform: "Windows")
    static let express2019 = SQLServerServerInfo(serverName: "BOX\\SQLEXPRESS", instanceName: "SQLEXPRESS", productVersion: "15.0.2000.5", majorVersion: 15,
                                                 productLevel: "RTM", edition: "Express Edition (64-bit)", engineEdition: .express,
                                                 collation: "SQL_Latin1_General_CP1_CI_AS", login: "sa", hostPlatform: "Windows")
    static let azure = SQLServerServerInfo(serverName: "shop-server", productVersion: "12.0.2000.8", majorVersion: 12, productLevel: "RTM",
                                           edition: "SQL Azure", engineEdition: .sqlDatabase, collation: "SQL_Latin1_General_CP1_CI_AS", login: "admin",
                                           defaultDatabase: "shop", hostPlatform: "Windows")
    static let managedInstance = SQLServerServerInfo(serverName: "mi-shop", productVersion: "12.0.2000.8", majorVersion: 12, productLevel: "RTM",
                                                     edition: "SQL Azure", engineEdition: .managedInstance, collation: "SQL_Latin1_General_CP1_CI_AS",
                                                     login: "admin", hostPlatform: "Windows")

    /// The events of a result set whose values are all text: what the administration’s queries read.
    static func rows(_ columns: [String], _ rows: [RelationalRow]) -> [RelationalEvent] {
        Scripted.resultSet(columns, rows)
    }

    /// An error as SQL Server sends one.
    static func error(_ text: String, number: Int = 50000, level: Int = 16) -> [RelationalEvent] {
        [.message(Scripted.error(text, number: number, level: level))]
    }

    /// A date from ISO 8601 text in UTC.
    static func utc(_ text: String) -> Date {
        SQLServerServerAdmin.date(text)!
    }
}

/// What the server administration’s live suites share. They work in scratch databases (`SQLServerLive`), name every
/// server-level object they make `puggledb_t_<area>_<8 hex>`, remove it before they end (even after a failure), and put
/// back any server setting they change.
enum ServerAdminLive {
    /// `puggledb_t_<area>_<8 hex>`: a name no one else uses, which the shared servers’ rules allow.
    static func name(_ area: String) -> String {
        SQLServerLive.scratchName(area)
    }

    /// Runs SQL in a database and throws its first error, as a test expects it to work.
    @discardableResult
    static func run(_ sql: String, in database: String, session: any SQLServerSession) async throws -> [RelationalResult] {
        try await session.execute(sql, parameters: [], in: database, options: RelationalExecuteOptions(timeout: .seconds(120)))
    }

    /// Runs clean-up statements one by one in a database, whatever each does: what a test made goes even when the test
    /// failed half-way.
    static func cleanUp(_ statements: [String], in database: String, session: any SQLServerSession) async {
        for statement in statements {
            _ = try? await session.execute(statement, parameters: [], in: database, options: RelationalExecuteOptions(timeout: .seconds(120)))
        }
    }

    /// Runs `body` with a live session to a scratch database, and always runs `cleanUp` (in `master`) afterwards.
    static func withScratch(_ suite: String, on server: SQLServerLive.Server = .sql2022, cleanUp: [String] = [],
                            _ body: (any SQLServerSession, String) async throws -> Void) async throws {
        try await SQLServerLive.withScratchDatabase(suite, on: server) { session, database in
            do {
                try await body(session, database)
            } catch {
                await ServerAdminLive.cleanUp(cleanUp, in: "master", session: session)
                throw error
            }
            await ServerAdminLive.cleanUp(cleanUp, in: "master", session: session)
        }
    }

    /// A table of `rows` rows with a clustered key and a nonclustered index, for health and maintenance suites.
    static func makeOrders(rows: Int, in database: String, session: any SQLServerSession) async throws {
        try await run("""
            CREATE TABLE dbo.orders (id int NOT NULL CONSTRAINT PK_orders PRIMARY KEY CLUSTERED, customer_id int NOT NULL, total decimal(10, 2) NOT NULL,
                                     note char(400) NOT NULL DEFAULT 'x');
            CREATE NONCLUSTERED INDEX IX_orders_customer ON dbo.orders (customer_id);
            WITH n AS (SELECT TOP (\(rows)) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS i FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b)
            INSERT dbo.orders (id, customer_id, total) SELECT i, i % 97, i * 1.5 FROM n;
            """, in: database, session: session)
    }
}
