#if DEBUG
import AppKit
import PuggleDBKit
import os

extension SelfTest {
    /// The main self-test's checks of a PostgreSQL console with no server and no window (`-DBSelfTest YES`, or
    /// `-DBSelfTestOnly postgresql`): its own connection on Reconnect and Change Database, on a made-up server that takes
    /// one console connection at a time, as a role at its CONNECTION LIMIT does; and the data a COPY in it sends.
    static func checkPostgresConsoleModel(app: AppModel) async {
        checkPostgresCopyLines()
        let server = SelfTestOneConnectionServer()
        let own = AppModel(store: nil, secrets: SelfTestHeldSecrets(), connector: app.connector, defaults: DebugLaunchOptions.sampleDefaults,
                           postgresConnector: SelfTestOneConnectionConnector(server: server), postgresCatalog: SamplePostgres.catalog)
        let workspace = PostgresWorkspaceModel(app: own)
        let saved = SamplePostgres.connection("Self-Test One Connection")
        try? await own.library.save(saved, secrets: ConnectionSecrets())
        let open = workspace.connect(saved)
        guard await waitFor(5, { open.session != nil }) else {
            check("PostgreSQL: the made-up server that takes one console connection connects", false, "\(open.state)")
            return
        }
        /// A console on `database` that has its connection.
        func readyConsole(on database: String) async -> (tab: PostgresTab, console: PostgresConsoleModel)? {
            _ = await waitFor(5) { server.openCount == 0 }
            let tab = workspace.openConsole(in: open, database: database)
            guard let console = tab.console, await waitFor(5, { console.connectionState == .ready }) else { return nil }
            return (tab, console)
        }
        /// The console has a connection again, another than `old`, to `database`.
        func hasAnother(_ console: PostgresConsoleModel, than old: (any PostgresConnection)?, to database: String) async -> Bool {
            await waitFor(5) {
                guard let connection = console.serverConnection, console.connectionState == .ready else { return false }
                return connection !== old && connection.database == database
            }
        }

        if let ready = await readyConsole(on: "pugshop") {
            let (tab, console) = ready
            let old = console.serverConnection
            console.reconnect()
            check("PostgreSQL: a console’s Reconnect closes its connection before it opens another, so a role at its connection limit gets one again",
                  await hasAnother(console, than: old, to: "pugshop"), "\(console.connectionState), \(server.refusedCount) refused")
            workspace.removeTab(tab.id)
        } else {
            check("PostgreSQL: a console on the made-up server that takes one connection connects", false)
        }
        if let ready = await readyConsole(on: "pugshop") {
            let (tab, console) = ready
            let old = console.serverConnection
            console.switchDatabase(to: "analytics")
            check("PostgreSQL: a console’s Change Database closes its connection before it opens one to the database chosen",
                  await hasAnother(console, than: old, to: "analytics") && console.database == "analytics",
                  "\(console.connectionState), \(server.refusedCount) refused")
            workspace.removeTab(tab.id)
        } else {
            check("PostgreSQL: a second console on the made-up server that takes one connection connects", false)
        }
        workspace.disconnect(saved.id)
        _ = await waitFor(5) { server.openCount == 0 }
        withExtendedLifetime(own) {}
    }

    /// The data a COPY in a console sends, as Run and Run All pass it: the script's statements, then each COPY's data.
    private static func checkPostgresCopyLines() {
        func copied(_ script: String) -> [Data] {
            PostgresSQL.statements(in: script).compactMap { PostgresConsoleText.copyFromStdin($0.text)?.data }
        }
        let lineFeeds = copied("COPY t (a) FROM stdin;\n1\n2\n\\.\nSELECT 1;\n")
        let both = copied("COPY t (a) FROM stdin;\r\n1\r\n2\r\n\\.\r\nSELECT 1;\r\n")
        let returns = copied("COPY t (a) FROM stdin;\r1\r2\r\\.\rSELECT 1;\r")
        let unended = copied("COPY t (a) FROM stdin;\r\n1\r\n2")
        check("PostgreSQL: a COPY’s data lines end where the server ends them, at a line feed, a carriage return or both, and keep their own ends",
              lineFeeds == [Data("1\n2\n".utf8)] && both == [Data("1\r\n2\r\n".utf8)] && returns == [Data("1\r2\r".utf8)] && unended == [Data("1\r\n2\r\n".utf8)],
              [lineFeeds, both, returns, unended].map { $0.map { String(decoding: $0, as: UTF8.self).debugDescription }.joined() }.joined(separator: " | "))
        let marker = PostgresConsoleText.copyFromStdin("COPY t (a) FROM stdin;\r\n1\r\n\\.\r\nSELECT 1;\r\n")?.data
        check("PostgreSQL: a COPY’s data ends at a \\. line that a carriage return ends, and what follows isn’t sent as data",
              marker == Data("1\r\n".utf8), marker.map { String(decoding: $0, as: UTF8.self).debugDescription } ?? "nil")
    }
}

// MARK: - A made-up server that takes one console connection

/// How many console connections the made-up server has given and not yet seen closed, and how many it refused.
nonisolated private final class SelfTestOneConnectionServer: Sendable {
    private struct State {
        var open = 0
        var refused = 0
        var processIDs: Int32 = 4_000
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var openCount: Int { state.withLock { $0.open } }
    var refusedCount: Int { state.withLock { $0.refused } }

    /// A connection when none is open, as a role at a connection limit of one gets; otherwise the server's refusal.
    func open(_ database: String) throws -> SelfTestOneConnectionConnection {
        let processID = try state.withLock { state -> Int32 in
            guard state.open == 0 else {
                state.refused += 1
                throw PGError(PGNotice(severity: "FATAL", code: "53300", message: "too many connections for role \"pug\""))
            }
            state.open += 1
            state.processIDs += 1
            return state.processIDs
        }
        return SelfTestOneConnectionConnection(server: self, database: database, processID: processID)
    }

    func closed() {
        state.withLock { $0.open -= 1 }
    }
}

/// Connects to the made-up server that takes one console connection.
nonisolated private struct SelfTestOneConnectionConnector: PostgresConnector {
    let server: SelfTestOneConnectionServer

    func test(_ request: PostgresConnectionRequest, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws -> PostgresTestResult {
        throw DatabaseError.configuration(message: "The made-up server has no Test Connection.")
    }

    func connect(_ request: PostgresConnectionRequest) async throws -> any PostgresSession {
        SelfTestOneConnectionSession(profile: request.profile, server: server)
    }
}

/// A session on the made-up server: it lists the sample's databases and opens consoles' connections; it runs no SQL of
/// its own.
nonisolated private final class SelfTestOneConnectionSession: PostgresSession {
    let profile: PostgresProfile
    let server: SelfTestOneConnectionServer
    let serverVersion = PGServerVersion(number: 170_002, text: "17.2 (PuggleDB made-up server)")
    var user: String { profile.username }

    init(profile: PostgresProfile, server: SelfTestOneConnectionServer) {
        self.profile = profile
        self.server = server
    }

    func databases() async throws -> [PGDatabase] { SamplePostgres.databases }

    func execute(_ sql: String, parameters: [String?], in database: String, options: PGExecuteOptions) async throws -> [PGResult] {
        throw Self.noSQL
    }

    func withConnection<T: Sendable>(to database: String, _ body: @concurrent @Sendable (any PostgresConnection) async throws -> T) async throws -> T {
        throw Self.noSQL
    }

    func openConnection(to database: String) async throws -> any PostgresConnection {
        try server.open(database)
    }

    func disconnect() async {}

    private static var noSQL: DatabaseError { .configuration(message: "The made-up server runs only consoles’ connections.") }
}

/// A console's connection on the made-up server. Its close takes a moment, as over a network, and the server counts it
/// as open until the close is done.
nonisolated private final class SelfTestOneConnectionConnection: PostgresConnection {
    let server: SelfTestOneConnectionServer
    let database: String
    let processID: Int32
    private let isClosed = OSAllocatedUnfairLock(initialState: false)

    init(server: SelfTestOneConnectionServer, database: String, processID: Int32) {
        self.server = server
        self.database = database
        self.processID = processID
    }

    var transactionStatus: PGTransactionStatus { .idle }
    var parameters: [String: String] { [:] }

    func execute(_ sql: String, parameters: [String?], options: PGExecuteOptions) async throws -> [PGResult] { [PGResult()] }

    func stream(_ sql: String, parameters: [String?], batchSize: Int, columns: @concurrent @Sendable ([PGColumn]) async throws -> Void,
                rows: @concurrent @Sendable ([PGRow]) async throws -> Void) async throws -> String {
        throw DatabaseError.configuration(message: "The made-up server streams no rows.")
    }

    func copyOut(_ sql: String, chunk: @concurrent @Sendable (Data) async throws -> Void) async throws -> String {
        throw DatabaseError.configuration(message: "The made-up server copies nothing.")
    }

    func copyIn(_ sql: String, next: @concurrent @Sendable () async throws -> Data?) async throws -> String {
        throw DatabaseError.configuration(message: "The made-up server copies nothing.")
    }

    func cancel() async {}
    func setNoticeHandler(_ handler: (@Sendable (PGNotice) -> Void)?) async {}
    func setNotificationHandler(_ handler: (@Sendable (PGNotification) -> Void)?) async {}

    func close() async {
        guard isClosed.withLock({ closed in defer { closed = true }; return !closed }) else { return }
        try? await Task.sleep(for: .milliseconds(150))
        server.closed()
    }
}
#endif
