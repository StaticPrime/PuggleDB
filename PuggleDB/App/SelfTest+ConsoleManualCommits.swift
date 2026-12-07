#if DEBUG
import AppKit
import os
import PuggleDBKit

/// Consoles' manual commits on made-up servers whose replies say whether a transaction is open: the shared console's on
/// MySQL and MariaDB (`RelationalConsoleModel+Running.swift`), as MySQL's status flags do
/// (`RelationalConsoleSupport.serverReportsTransactionStatus`), with the table locks a START TRANSACTION would release
/// (`RelationalConsoleSupport.tableLocks(after:)`), and PostgreSQL's own console's, as ReadyForQuery does. They use the
/// consoles' models without a window. Check names start "mysql console: ", "mariadb console: " and "PostgreSQL: ".
extension SelfTest {
    static func checkConsoleManualCommits(app: AppModel) async {
        if checks(.mySQL) { await checkConsoleManualCommits(app, kind: .mySQL, info: MySQLServerInfo(versionString: "8.4.0")) }
        if checks(.mariaDB) {
            await checkConsoleManualCommits(app, kind: .mariaDB, info: MySQLServerInfo(versionString: "10.11.20-MariaDB", flavor: .mariaDB))
        }
        if checks(.postgreSQL) { await checkPostgresConsoleManualCommits(app) }
    }

    /// With auto-commit off: a statement MySQL commits around (CREATE TABLE) runs without a START TRANSACTION before it,
    /// and the change after it in the same run begins a transaction; statements in the same transaction get only the one
    /// START TRANSACTION, as before; and none is sent while the server has a transaction open, which it would commit.
    private static func checkConsoleManualCommits(_ app: AppModel, kind: DatabaseKind, info: MySQLServerInfo) async {
        let name = kind == .mariaDB ? "mariadb console" : "mysql console"
        let own = AppModel(store: nil, secrets: MemorySecretStore(), connector: app.connector, defaults: DebugLaunchOptions.sampleDefaults,
                           relationalConnectors: [.mySQL: SelfTestManualCommitServer(info: info)])
        let workspace = RelationalWorkspaceModel(app: own, kind: .mySQL)
        let profile = MySQLProfile(name: "Self-Test Manual Commits", kind: kind, host: "commits.example", authentication: .password(user: "pug"),
                                   tlsMode: .disabled)
        let open = workspace.connect(SavedConnection(mySQL: profile))
        _ = await waitFor { open.session != nil && open.databases != nil }
        let console = workspace.openConsole(in: open, database: "shop")
        guard await waitFor(10, { console.connectionState == .ready && !console.isBusy }),
              let connection = console.serverConnection as? SelfTestManualCommitConnection else {
            check("\(name): a console on the made-up server connects", false, "\(open.state) \(console.connectionState)")
            return
        }
        /// What a run sent on the console's connection.
        func run(_ script: String) async -> [String] {
            connection.clearSent()
            console.script = script
            console.runAll()
            _ = await waitFor(10) { !console.isBusy }
            return connection.sent
        }
        let create = "CREATE TABLE puggledb_t_commits (id int)"
        let insert = "INSERT INTO puggledb_t_commits VALUES (1)"
        let update = "UPDATE puggledb_t_commits SET id = 2"
        let alter = "ALTER TABLE puggledb_t_commits ADD note text"
        console.setAutoCommit(false)

        let afterCreate = await run("\(create);\n\(insert);")
        check("\(name): with auto-commit off, CREATE TABLE runs without a START TRANSACTION before it, and the INSERT after it in the same run begins a transaction",
              afterCreate == [create, "START TRANSACTION", insert] && console.transactionStatus == .inTransaction && console.lastRun?.outcome == .succeeded,
              afterCreate.joined(separator: " | "))
        let rolledBack = await run("ROLLBACK;")
        check("\(name): …which a ROLLBACK the script sends ends, with no START TRANSACTION before it", rolledBack == ["ROLLBACK"] && console.transactionStatus == .idle,
              rolledBack.joined(separator: " | "))

        let plain = await run("\(insert);\n\(update);")
        check("\(name): …and a run whose first statement may run in a transaction begins one before that statement alone, as before",
              plain == ["START TRANSACTION", insert, update] && console.transactionStatus == .inTransaction, plain.joined(separator: " | "))

        let committing = await run("\(update);\n\(alter);\n\(insert);")
        check("\(name): …while the server has a transaction open, no START TRANSACTION goes (it would commit it); after ALTER TABLE, which committed it, one begins the next",
              committing == [update, alter, "START TRANSACTION", insert] && connection.committedByBegin == 0 && console.transactionStatus == .inTransaction,
              committing.joined(separator: " | ") + " · \(connection.committedByBegin) committed by a START TRANSACTION")

        console.rollBack()
        _ = await waitFor(10) { !console.isBusy && console.transactionStatus == .idle }
        await checkConsoleTableLocks(console, name: name)
        console.rollBack()
        _ = await waitFor(10) { !console.isBusy && console.transactionStatus == .idle }
        console.setAutoCommit(true)
        workspace.closeTabs { _ in true }
        workspace.disconnect(profile.id)
    }

    /// With auto-commit off, while the session holds table locks from LOCK TABLES (or FLUSH TABLES with a list of tables
    /// WITH READ LOCK), no START TRANSACTION goes, in the run that took them or a later one, since it would release them;
    /// the messages say so once a run, and Explain Analyze, which would send one, is refused. UNLOCK TABLES, the script's
    /// own START TRANSACTION and a new connection let the locks go, and the console's START TRANSACTION comes back. FLUSH
    /// TABLES WITH READ LOCK, a failed LOCK TABLES, and LOCK TABLES in a comment, a string or a procedure's body take none.
    private static func checkConsoleTableLocks(_ console: RelationalConsoleModel, name: String) async {
        /// The console's connection now: a reconnect opens another.
        func current() -> SelfTestManualCommitConnection? { console.serverConnection as? SelfTestManualCommitConnection }
        /// What a run sent on the console's connection.
        func run(_ script: String) async -> [String] {
            current()?.clearSent()
            console.script = script
            console.runAll()
            _ = await waitFor(10) { !console.isBusy }
            return current()?.sent ?? []
        }
        func rollBack() async {
            console.rollBack()
            _ = await waitFor(10) { !console.isBusy && console.transactionStatus == .idle }
        }
        /// How many times this run's messages say `text`.
        func said(_ text: String) -> Int { console.messages.filter { $0.text == text }.count }
        /// What a run sent, the note's count, and the statements that let the locks go, for a check's detail.
        func detail(_ sent: [String], _ note: String) -> String {
            sent.joined(separator: " | ") + " · note \(said(note))× · released by \(current()?.locksReleasedBy ?? [])"
        }
        let lock = "LOCK TABLES puggledb_t_commits WRITE"
        let unlock = "UNLOCK TABLES"
        let insert = "INSERT INTO puggledb_t_commits VALUES (1)"
        let update = "UPDATE puggledb_t_commits SET id = 2"
        let select = "SELECT id FROM puggledb_t_commits"
        let note = MySQLConsoleScripts.tableLocksNote(takenBy: "LOCK TABLES")

        let locked = await run("\(lock);\n\(insert);")
        check("\(name): with auto-commit off, the INSERT after LOCK TABLES in the same run gets no START TRANSACTION, which would release the table locks, and the messages say so once",
              locked == [lock, insert] && said(note) == 1 && current()?.holdsTableLocks == true && current()?.locksReleasedBy == []
                && console.transactionStatus == .idle && console.lastRun?.outcome == .succeeded,
              detail(locked, note))
        let later = await run("\(insert);\n\(update);")
        check("\(name): …nor do the statements of the next run, from its first, with the note said once",
              later == [insert, update] && said(note) == 1 && current()?.holdsTableLocks == true && current()?.locksReleasedBy == [], detail(later, note))
        let procedure = "CREATE PROCEDURE puggledb_p_commits() BEGIN START TRANSACTION; \(insert); COMMIT; END"
        let body = await run("DELIMITER //\n\(procedure)//\nDELIMITER ;\n\(insert);")
        check("\(name): …a START TRANSACTION in a procedure's body isn't the script's own, so the locks still keep the console's back",
              body == [procedure, insert] && said(note) == 1 && current()?.holdsTableLocks == true, detail(body, note))

        current()?.clearSent()
        console.script = select
        console.editorSelection = NSRange(location: 0, length: 0)
        console.explain(analyze: true)
        _ = await waitFor(10) { !console.isBusy }
        let analyzed = current()?.sent ?? []
        let refusal = console.problem
        console.explain(analyze: false)
        _ = await waitFor(10) { !console.isBusy }
        let explained = current()?.sent ?? []
        check("\(name): …Explain Analyze, whose START TRANSACTION would release them, is refused before anything is sent, while Explain is made as before",
              analyzed.isEmpty && refusal == MySQLConsoleScripts.tableLocksPlanRefusal && explained.contains { $0.hasPrefix("EXPLAIN") }
                && !explained.contains("START TRANSACTION") && current()?.holdsTableLocks == true,
              "\(analyzed) · \(refusal ?? "no refusal") · \(explained)")

        let unlocked = await run("\(unlock);\n\(insert);")
        check("\(name): …after UNLOCK TABLES, a START TRANSACTION goes before the INSERT again, with no note",
              unlocked == [unlock, "START TRANSACTION", insert] && said(note) == 0 && current()?.locksReleasedBy == [unlock]
                && console.transactionStatus == .inTransaction,
              detail(unlocked, note))
        await rollBack()
        let own = await run("\(lock);\nSTART TRANSACTION;\n\(insert);\nCOMMIT;\n\(update);")
        check("\(name): …the script's own START TRANSACTION releases them, as the server does, so after its COMMIT the console's begins the next transaction",
              own == [lock, "START TRANSACTION", insert, "COMMIT", "START TRANSACTION", update] && said(note) == 0
                && current()?.locksReleasedBy == ["START TRANSACTION"] && console.transactionStatus == .inTransaction,
              detail(own, note))
        await rollBack()

        let globalLock = "FLUSH TABLES WITH READ LOCK"
        let global = await run("\(globalLock);\n\(select);")
        check("\(name): …FLUSH TABLES WITH READ LOCK takes the global read lock, which START TRANSACTION doesn't release, so one goes before the SELECT after it, as before",
              global == [globalLock, "START TRANSACTION", select] && said(note) == 0 && console.transactionStatus == .inTransaction, detail(global, note))
        await rollBack()
        _ = await run("\(unlock);")
        let listLock = "FLUSH TABLES puggledb_t_commits WITH READ LOCK"
        let listNote = MySQLConsoleScripts.tableLocksNote(takenBy: "FLUSH TABLES … WITH READ LOCK")
        let listed = await run("\(listLock);\n\(select);")
        check("\(name): …FLUSH TABLES with a list of tables WITH READ LOCK takes table locks, as LOCK TABLES … READ does, so the SELECT after it gets no START TRANSACTION, and the note names it",
              listed == [listLock, select] && said(listNote) == 1 && current()?.holdsTableLocks == true, detail(listed, listNote))
        _ = await run("\(unlock);")

        _ = await run("/* \(lock) */ SELECT '\(lock)';")
        await rollBack()
        let afterText = await run("\(insert);")
        check("\(name): …LOCK TABLES in a comment or a string takes none: the next run's INSERT gets its START TRANSACTION",
              afterText == ["START TRANSACTION", insert] && said(note) == 0, detail(afterText, note))
        await rollBack()
        let missing = await run("LOCK TABLES puggledb_t_missing WRITE;")
        let failed = console.lastRun?.outcome == .failed
        let afterFailure = await run("\(insert);")
        check("\(name): …nor does a LOCK TABLES that failed",
              missing.count == 1 && failed && afterFailure == ["START TRANSACTION", insert] && said(note) == 0,
              "failed \(failed) · " + detail(missing + afterFailure, note))
        await rollBack()

        console.setAutoCommit(true)
        _ = await run("\(lock);")
        console.setAutoCommit(false)
        let switched = await run("\(insert);")
        check("\(name): …LOCK TABLES run with auto-commit on counts too: once it's off, the INSERT gets no START TRANSACTION",
              switched == [insert] && said(note) == 1 && current()?.holdsTableLocks == true, detail(switched, note))
        let before = console.serverConnection
        console.reconnect()
        let reconnected = await waitFor(10) { console.serverConnection != nil && console.serverConnection !== before && console.connectionState == .ready && !console.isBusy }
        var fresh: [String] = []
        if reconnected { fresh = await run("\(insert);") }
        check("\(name): …and a reconnected session holds none: a START TRANSACTION goes before the INSERT again",
              reconnected && fresh == ["START TRANSACTION", insert] && said(note) == 0, "reconnected \(reconnected) · " + detail(fresh, note))
    }

    /// With auto-commit off, PostgreSQL's console sends no BEGIN before VACUUM, which PostgreSQL won't run in a
    /// transaction block, and the UPDATE after it in the same run begins a transaction, since the server says none is
    /// open after the VACUUM.
    private static func checkPostgresConsoleManualCommits(_ app: AppModel) async {
        let own = AppModel(store: nil, secrets: MemorySecretStore(), connector: app.connector, defaults: DebugLaunchOptions.sampleDefaults,
                           postgresConnector: SelfTestManualCommitPostgresConnector(), postgresCatalog: SamplePostgres.catalog)
        let workspace = PostgresWorkspaceModel(app: own)
        let saved = SamplePostgres.connection("Self-Test Manual Commits")
        try? await own.library.save(saved, secrets: ConnectionSecrets())
        let open = workspace.connect(saved)
        let tab = await waitFor(5, { open.session != nil }) ? workspace.openConsole(in: open, database: "pugshop") : nil
        guard let tab, let console = tab.console, await waitFor(10, { console.connectionState == .ready && !console.isBusy }),
              let connection = console.serverConnection as? SelfTestManualCommitPostgresConnection else {
            check("PostgreSQL: a console on the made-up server that reports its transactions connects", false, "\(open.state)")
            workspace.disconnect(saved.id)
            return
        }
        let vacuum = "VACUUM customers"
        let update = "UPDATE customers SET name = 'Pug' WHERE id = 1"
        let count = "SELECT count(*) FROM customers"
        console.setAutoCommit(false)
        connection.clearSent()
        console.script = "\(vacuum);\n\(update);\n\(count);"
        console.editorSelection = NSRange(location: 0, length: 0)
        console.runAll()
        try? await Task.sleep(for: .milliseconds(30))
        _ = await waitFor(10) { !console.isBusy }
        let sent = connection.sent
        check("PostgreSQL: with auto-commit off, VACUUM runs without a BEGIN before it, and the UPDATE after it in the same run begins a transaction",
              sent == [vacuum, "BEGIN", update, count] && console.transactionStatus == .inTransaction, sent.joined(separator: " | "))
        console.rollBack()
        _ = await waitFor(10) { !console.isBusy && console.transactionStatus == .idle }
        console.setAutoCommit(true)
        workspace.disconnect(saved.id)
        withExtendedLifetime(own) {}
    }
}

/// A made-up MySQL or MariaDB server for the console's manual commits (`checkConsoleManualCommits`): each connection
/// records what it's sent and answers every statement with a count, saying whether a transaction is open as MySQL's
/// status flags do.
nonisolated final class SelfTestManualCommitServer: RelationalConnecting {
    let info: MySQLServerInfo

    init(info: MySQLServerInfo) {
        self.info = info
    }

    func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        throw DatabaseError.configuration(message: "The made-up server has no Test Connection.")
    }

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        SelfTestManualCommitSession(kind: saved.kind, info: info)
    }
}

/// A session on the made-up server: MySQL's dialect for the server it describes.
nonisolated private final class SelfTestManualCommitSession: RelationalSession {
    let kind: DatabaseKind
    let info: MySQLServerInfo

    init(kind: DatabaseKind, info: MySQLServerInfo) {
        self.kind = kind
        self.info = info
    }

    var dialect: any RelationalDialect { MySQLDialect(server: info) }
    var serverDescription: String { info.versionString }
    var serverVersion: String { info.versionString }
    var user: String { "pug" }
    var isReadOnly: Bool { false }
    var defaultDatabase: String { "" }

    func databases() async throws -> [RelationalDatabase] { [RelationalDatabase(name: "shop")] }

    func withConnection<T: Sendable>(to database: String, _ body: @concurrent @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
        try await body(SelfTestManualCommitConnection(database: database))
    }

    func openConnection(to database: String) async throws -> any RelationalConnection {
        SelfTestManualCommitConnection(database: database)
    }

    func disconnect() async {}
}

/// A connection on the made-up server. Whether a transaction is open follows MySQL's rules, and each reply says so
/// when it changes: START TRANSACTION and BEGIN begin one, committing one that's open (counted in `committedByBegin`);
/// COMMIT and ROLLBACK end it; and CREATE (but CREATE TEMPORARY), ALTER, DROP, RENAME, TRUNCATE, LOCK TABLES and FLUSH
/// commit it. Table locks follow MySQL's rules too: LOCK TABLES takes them, and so does FLUSH TABLES with a list of
/// tables WITH READ LOCK or FOR EXPORT (not FLUSH TABLES WITH READ LOCK, the global read lock); UNLOCK TABLES lets them
/// go, committing a transaction open while they were held, and beginning a transaction releases them
/// (`locksReleasedBy`). A statement that names puggledb_t_missing fails, as for a table that doesn't exist.
nonisolated final class SelfTestManualCommitConnection: RelationalConnection {
    let database: String
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var sent: [String] = []
        var status = RelationalTransactionStatus.idle
        var committedByBegin = 0
        var holdsTableLocks = false
        var locksReleasedBy: [String] = []
    }

    init(database: String) {
        self.database = database
    }

    /// What was sent since `clearSent()`, oldest first.
    var sent: [String] { state.withLock { $0.sent } }

    /// How many open transactions a START TRANSACTION or BEGIN committed.
    var committedByBegin: Int { state.withLock { $0.committedByBegin } }

    /// Whether the session holds table locks.
    var holdsTableLocks: Bool { state.withLock { $0.holdsTableLocks } }

    /// The statements that let the session's table locks go since `clearSent()`, oldest first.
    var locksReleasedBy: [String] { state.withLock { $0.locksReleasedBy } }

    func clearSent() {
        state.withLock {
            $0.sent = []
            $0.locksReleasedBy = []
        }
    }

    var transactionStatus: RelationalTransactionStatus {
        get async { state.withLock { $0.status } }
    }

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        let words = sql.uppercased().split(whereSeparator: { $0.isWhitespace || $0 == ";" || $0 == "(" }).map(String.init)
        let first = words.first ?? ""
        let fails = words.contains { $0.hasPrefix("PUGGLEDB_T_MISSING") }
        let change = state.withLock { state -> RelationalTransactionStatus? in
            state.sent.append(sql)
            guard !fails else { return nil }
            let before = state.status
            switch first {
            case "BEGIN", "START":
                if state.holdsTableLocks {
                    state.holdsTableLocks = false
                    state.locksReleasedBy.append(sql)
                }
                if before == .inTransaction { state.committedByBegin += 1 }
                state.status = .inTransaction
            case "COMMIT":
                state.status = .idle
            case "ROLLBACK":
                if !words.contains("TO") { state.status = .idle }
            case "CREATE", "ALTER", "DROP", "RENAME", "TRUNCATE":
                if words.dropFirst().first != "TEMPORARY" { state.status = .idle }
            case "LOCK":
                state.status = .idle
                state.holdsTableLocks = true
            case "UNLOCK":
                if state.holdsTableLocks {
                    state.status = .idle
                    state.holdsTableLocks = false
                    state.locksReleasedBy.append(sql)
                }
            case "FLUSH":
                state.status = .idle
                let listsTables = words.count > 2 && words[1] == "TABLES" && words[2] != "WITH"
                if listsTables, words.suffix(3).elementsEqual(["WITH", "READ", "LOCK"]) || words.suffix(2).elementsEqual(["FOR", "EXPORT"]) {
                    state.holdsTableLocks = true
                }
            default:
                break
            }
            return state.status == before ? nil : state.status
        }
        let count = ["INSERT", "UPDATE", "DELETE"].contains(first) ? 1 : 0
        let missing = RelationalMessage(severity: .error, code: "42S02", number: 1146, message: "Table 'shop.puggledb_t_missing' doesn't exist")
        let events = fails ? [.message(missing)] : (change.map { [RelationalEvent.transactionStatus($0)] } ?? []) + [.rowsAffected(count, summary: "")]
        return AsyncThrowingStream { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish()
        }
    }

    func cancel() async {}
    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async {}
    func close() async {}
}

// MARK: - A made-up PostgreSQL server

/// Connects to a made-up PostgreSQL server for the console's manual commits (`checkPostgresConsoleManualCommits`).
nonisolated private struct SelfTestManualCommitPostgresConnector: PostgresConnector {
    func test(_ request: PostgresConnectionRequest, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws -> PostgresTestResult {
        throw DatabaseError.configuration(message: "The made-up server has no Test Connection.")
    }

    func connect(_ request: PostgresConnectionRequest) async throws -> any PostgresSession {
        SelfTestManualCommitPostgresSession(profile: request.profile)
    }
}

/// A session on the made-up PostgreSQL server: it lists the sample's databases and opens consoles' connections; it
/// runs no SQL of its own.
nonisolated private final class SelfTestManualCommitPostgresSession: PostgresSession {
    let profile: PostgresProfile
    let serverVersion = PGServerVersion(number: 170_002, text: "17.2 (PuggleDB made-up server)")
    var user: String { profile.username }

    init(profile: PostgresProfile) {
        self.profile = profile
    }

    func databases() async throws -> [PGDatabase] { SamplePostgres.databases }

    func execute(_ sql: String, parameters: [String?], in database: String, options: PGExecuteOptions) async throws -> [PGResult] {
        throw Self.noSQL
    }

    func withConnection<T: Sendable>(to database: String, _ body: @concurrent @Sendable (any PostgresConnection) async throws -> T) async throws -> T {
        throw Self.noSQL
    }

    func openConnection(to database: String) async throws -> any PostgresConnection {
        SelfTestManualCommitPostgresConnection(database: database)
    }

    func disconnect() async {}

    private static var noSQL: DatabaseError { .configuration(message: "The made-up server runs only consoles’ connections.") }
}

/// A console's connection on the made-up PostgreSQL server. It records what it's sent, and whether a transaction is open
/// follows PostgreSQL's rules: BEGIN and START TRANSACTION begin one; COMMIT, END, ROLLBACK and ABORT end it; VACUUM in
/// one fails it with 25001, after which the rest fail with 25P02 until it's rolled back.
nonisolated private final class SelfTestManualCommitPostgresConnection: PostgresConnection {
    let database: String
    let processID: Int32 = 4_100
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var sent: [String] = []
        var status = PGTransactionStatus.idle
    }

    init(database: String) {
        self.database = database
    }

    /// What was sent since `clearSent()`, oldest first, without the semicolons that end it.
    var sent: [String] { state.withLock { $0.sent } }

    func clearSent() {
        state.withLock { $0.sent = [] }
    }

    var transactionStatus: PGTransactionStatus {
        get async { state.withLock { $0.status } }
    }

    var parameters: [String: String] { [:] }

    func execute(_ sql: String, parameters: [String?], options: PGExecuteOptions) async throws -> [PGResult] {
        let text = sql.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ";")))
        let words = text.uppercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let first = words.first ?? ""
        let failure = state.withLock { state -> PGError? in
            state.sent.append(text)
            switch first {
            case "BEGIN", "START":
                if state.status == .idle { state.status = .inTransaction }
            case "COMMIT", "END", "ROLLBACK", "ABORT":
                if !words.contains("TO") { state.status = .idle }
            case _ where state.status == .failed:
                return PGError(PGNotice(severity: "ERROR", code: "25P02",
                                        message: "current transaction is aborted, commands ignored until end of transaction block"))
            case "VACUUM" where state.status == .inTransaction:
                state.status = .failed
                return PGError(PGNotice(severity: "ERROR", code: "25001", message: "VACUUM cannot run inside a transaction block"))
            default:
                break
            }
            return nil
        }
        if let failure { throw failure }
        return [PGResult(commandTag: first)]
    }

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
    func close() async {}
}
#endif
