#if DEBUG
import AppKit
import PuggleDBKit
import os

/// The self-test's checks of what every SQL kind's windows share, on a made-up MySQL server
/// (`SelfTestRelationalServer`): an open connection goes by the settings saved since it last tried, a change that waits
/// for a lock waits only so long and can be stopped, a table without transactions keeps what a submit saved before it
/// failed, and Change Column… and Rename… change what’s edited and nothing else.
/// They use the windows' models without a window, so nothing shows on screen. Check names start with "sql shell: ".
extension SelfTest {
    static func checkRelationalShell(app: AppModel) async {
        await checkEditedSettings(app)
        await checkWaitingChanges(app)
        await checkKeptRows()
        checkSpacedColumn()
        checkSpacedRename()
    }

    /// An app of the check's own: its saved connections in memory, and the made-up server for MySQL's.
    private static func ownApp(_ app: AppModel, secrets: any SecretStore, server: SelfTestRelationalServer) -> AppModel {
        AppModel(store: nil, secrets: secrets, connector: app.connector, defaults: DebugLaunchOptions.sampleDefaults, relationalConnectors: [.mySQL: server])
    }

    private static func isConnected(_ connection: RelationalOpenConnection) -> Bool { connection.session != nil }

    private static func hasFailed(_ connection: RelationalOpenConnection) -> Bool {
        if case .failed = connection.state { true } else { false }
    }

    // MARK: Settings saved since

    /// Edit Connection… on a connection that failed, was lost, or is still connecting: Retry, Reconnect and Save & Connect
    /// go by what's saved now.
    private static func checkEditedSettings(_ app: AppModel) async {
        let server = SelfTestRelationalServer()
        let secrets = SelfTestHeldSecrets()
        let own = ownApp(app, secrets: secrets, server: server)
        let workspace = RelationalWorkspaceModel(app: own, kind: .mySQL)
        server.update { $0.unreachable = ["wrong.example"] }
        var profile = MySQLProfile(name: "Self-Test Edited", kind: .mySQL, host: "wrong.example", authentication: .password(user: "pug"), tlsMode: .disabled)
        func save(password: String) async { try? await own.library.save(SavedConnection(mySQL: profile), secrets: ConnectionSecrets(password: password)) }
        func saveAndConnect(password: String) async {
            await save(password: password)
            if let saved = own.library[profile.id] { workspace.connect(saved) }
        }

        await save(password: "old")
        let open = workspace.connect(SavedConnection(mySQL: profile))
        _ = await waitFor { hasFailed(open) }
        profile.host = "right.example"
        profile.port = 3307
        profile.tlsMode = .required
        await save(password: "new")
        open.start()
        _ = await waitFor { isConnected(open) }
        check("sql shell: Retry connects with the settings and the password saved since, and the new password never goes to the old host",
              server.attempts == ["wrong.example:3306 DISABLED pug old", "right.example:3307 REQUIRED pug new"] && isConnected(open)
                  && open.saved.mySQL?.host == "right.example",
              server.attempts.joined(separator: " | "))

        // What areas kept was about the account as it was: it stays while the settings do.
        MySQLServerAccess.of(open).note("This account can’t maintain tables here.", in: .maintenance)
        open.noteFailure(DatabaseError.connection(message: "The self-test dropped the connection."))
        open.start()
        _ = await waitFor { isConnected(open) }
        check("sql shell: Reconnect with the same settings keeps what the window kept for the connection",
              isConnected(open) && MySQLServerAccess.of(open).refusal(.maintenance) != nil, "\(open.state)")
        open.noteFailure(DatabaseError.connection(message: "The self-test dropped the connection."))
        profile.name = "Self-Test Renamed"
        profile.authentication = .password(user: "admin")
        await save(password: "newer")
        open.start()
        _ = await waitFor { isConnected(open) }
        check("sql shell: Reconnect after a lost connection goes by them too, and lets go of what the window kept for the account it had",
              server.attempts.last == "right.example:3307 REQUIRED admin newer" && open.name == "Self-Test Renamed"
                  && MySQLServerAccess.of(open).refusal(.maintenance) == nil,
              "\(server.attempts.last ?? "") \(open.name) \(MySQLServerAccess.of(open).refusal(.maintenance) ?? "")")

        // Save & Connect on a connection that failed, then on one still connecting.
        open.noteFailure(DatabaseError.connection(message: "The self-test dropped the connection."))
        profile.host = "slow.example"
        server.update { $0.silent = ["slow.example"] }
        await saveAndConnect(password: "slow")
        _ = await waitFor { server.attempts.last?.hasPrefix("slow.example") == true }
        check("sql shell: Save & Connect on a connection that failed connects with what was just saved",
              server.attempts.last == "slow.example:3307 REQUIRED admin slow" && !isConnected(open), server.attempts.last ?? "")
        profile.host = "quick.example"
        await saveAndConnect(password: "quick")
        _ = await waitFor { isConnected(open) }
        check("sql shell: Save & Connect on one still connecting stops that attempt and connects with what was just saved",
              server.attempts.last == "quick.example:3307 REQUIRED admin quick" && isConnected(open) && server.stoppedAttempts == 1
                  && workspace.connections.count == 1, "\(server.attempts.suffix(2).joined(separator: " | ")) · \(server.stoppedAttempts) stopped")
        let attempts = server.attempts.count
        profile.host = "elsewhere.example"
        await saveAndConnect(password: "elsewhere")
        check("sql shell: Save & Connect on a connection that’s connected keeps its session, as Connect does",
              server.attempts.count == attempts && isConnected(open) && open.saved.mySQL?.host == "quick.example", server.attempts.last ?? "")

        // A save stores the secrets before the settings: a retry in the middle of one waits for both.
        open.noteFailure(DatabaseError.connection(message: "The self-test dropped the connection."))
        profile.host = "moved.example"
        await secrets.hold()
        let saving = Task { await save(password: "moved") }
        for _ in 0..<100 where await !secrets.isHolding { try? await Task.sleep(for: .milliseconds(20)) }
        open.start()
        try? await Task.sleep(for: .milliseconds(400))
        let meanwhile = Array(server.attempts.dropFirst(attempts))
        await secrets.release()
        await saving.value
        _ = await waitFor { isConnected(open) }
        check("sql shell: a retry while a new host and password are being saved waits for both, so the new password never goes to the old host",
              meanwhile.isEmpty && server.attempts.last == "moved.example:3307 REQUIRED admin moved" && isConnected(open),
              "meanwhile: \(meanwhile.joined(separator: " | ")) · then: \(server.attempts.last ?? "")")

        // A connection that isn't in the library goes on with the settings it was made with.
        let unsaved = workspace.connect(SavedConnection(mySQL: MySQLProfile(name: "Self-Test Unsaved", host: "unsaved.example", authentication: .password(user: "pug"))))
        _ = await waitFor { isConnected(unsaved) }
        check("sql shell: a connection that isn’t saved connects with the settings it was made with",
              isConnected(unsaved) && server.attempts.last?.hasPrefix("unsaved.example:3306") == true, server.attempts.last ?? "")
        for connection in workspace.connections { workspace.disconnect(connection.id) }
        withExtendedLifetime(own) {}
    }
}

extension SelfTest {
    // MARK: Changes that wait for a lock

    /// A change on MySQL: how long it waits, what it says when a lock isn't given up, and Stop.
    private static func checkWaitingChanges(_ app: AppModel) async {
        let server = SelfTestRelationalServer()
        let own = ownApp(app, secrets: MemorySecretStore(), server: server)
        let workspace = RelationalWorkspaceModel(app: own, kind: .mySQL)
        let open = workspace.connect(SavedConnection(mySQL: MySQLProfile(name: "Self-Test Locks", host: "locks.example", authentication: .password(user: "pug"))))
        _ = await waitFor { isConnected(open) && open.databases != nil }
        guard let dialect = open.dialect as? MySQLDialect, let structure = RelationalConnectionChangeRunner(open),
              let explorer = RelationalExplorerChangeRunner(open) else {
            check("sql shell: a change waits only so long for a lock", false, "\(open.state)")
            return
        }
        let wait = "SET SESSION lock_wait_timeout = \(MySQLChangeRunning.lockWaitSeconds)"
        let adds = ["c", "d", "e"].map { "ALTER TABLE t ADD \($0) INT" }
        let runners: [(name: String, runner: any RelationalChangeRunning)] = [("a structure’s", structure), ("the explorer’s", explorer)]
        func review(_ statements: [String], by runner: any RelationalChangeRunning) -> RelationalChangeState {
            RelationalChangeState(title: "Self-test", message: "", actionTitle: "Run", connection: runner,
                                  change: dialect.structureChange(statements, together: true, database: "shop"))
        }
        func sent() -> [String] { server.sent.map(RelationalChange.trimmed) }

        for (name, runner) in runners {
            server.update { $0.sent = [] }
            let state = review(Array(adds.prefix(2)), by: runner)
            let ran = await state.run()
            check("sql shell: \(name) change says how long it waits for locks before its statements, in the SQL it shows and the SQL it sends",
                  ran && sent() == [wait] + adds.prefix(2) && state.change.script.hasPrefix(wait + ";\n" + adds[0]),
                  "\(sent().joined(separator: " | ")) · \(state.problem ?? "")")

            server.update { $0.failures = [adds[1]: RelationalMessage(severity: .error, code: "HY000", number: 1205, message: "Lock wait timeout exceeded; try restarting transaction")] }
            let refused = review(adds, by: runner)
            let made = await refused.run()
            check("sql shell: \(name) change that isn’t given its lock says so, what was applied, and where to see which session holds it",
                  !made && refused.problem?.contains("Lock wait timeout exceeded; try restarting transaction. Another session holds a lock") == true
                      && refused.problem?.contains("Connection ▸ Locks") == true && refused.problem?.contains("applied") == true,
                  refused.problem ?? "no problem")

            server.update { state in
                state.failures = [:]
                state.held = [adds[1]]
                state.sent = []
            }
            let stopped = review(adds, by: runner)
            let running = Task { await stopped.run() }
            _ = await waitFor { sent().contains(adds[1]) }
            let offered = stopped.canStop
            stopped.stop()
            let isStopping = stopped.isStopping
            let finished = await running.value
            check("sql shell: \(name) change that’s running can be stopped: nothing after its statement is sent, and it says what that leaves",
                  offered && isStopping && !finished && !sent().contains(adds[2]) && !stopped.isRunning && !stopped.isStopping && stopped.canRun
                      && stopped.problem == "Stopped at statement 2 of 3. The server undoes a statement that’s stopped part way, unless it had just finished: "
                          + "refresh to see. The statement before it was applied, and stays applied.",
                  "offered \(offered) · \(stopped.problem ?? "no problem") · \(sent().joined(separator: " | "))")

            // Rows changed together, in a transaction.
            let rows = ["UPDATE t SET a = 1", "DELETE FROM t WHERE a = 2"]
            server.update { state in
                state.held = [rows[1]]
                state.sent = []
            }
            let together = review(rows, by: runner)
            let runningTogether = Task { await together.run() }
            _ = await waitFor { sent().contains(rows[1]) }
            together.stop()
            let committed = await runningTogether.value
            check("sql shell: …and one that changes rows together is rolled back",
                  !committed && sent().last == "ROLLBACK" && !sent().contains("COMMIT")
                      && together.problem == "Stopped. The transaction was rolled back, so nothing was changed.",
                  "\(together.problem ?? "no problem") · \(sent().joined(separator: " | "))")

            server.update { state in
                state.held = [wait]
                state.sent = []
            }
            let early = review(adds, by: runner)
            let runningEarly = Task { await early.run() }
            _ = await waitFor { sent().contains(wait) }
            early.stop()
            _ = await runningEarly.value
            check("sql shell: …and one stopped before its first statement says nothing was changed",
                  sent() == [wait] && early.problem == "Stopped before anything ran, so nothing was changed.", early.problem ?? "no problem")
            server.update { $0.held = [] }
        }
        check("sql shell: stopping changes loses nothing else that’s open", isConnected(open) && server.disconnects == 0, "\(open.state)")

        // The other kinds' changes run as they did: nothing set first, and no Stop.
        let tSQL = RelationalChange(statements: ["ALTER TABLE dbo.t ADD c int"], database: "shop", dialect: SQLServerDialect(server: nil))
        check("sql shell: SQL Server’s and PostgreSQL’s changes wait as they did, and end by themselves",
              tSQL.setup.isEmpty && !((SQLServerDialect(server: nil) as Any) is any RelationalChangeLocking) && !((PostgresDialect() as Any) is any RelationalChangeLocking))
        for connection in workspace.connections { workspace.disconnect(connection.id) }
        withExtendedLifetime(own) {}
    }
}

extension SelfTest {
    // MARK: Rows in tables without transactions

    /// A submit that fails part way, in a table whose storage engine keeps each change as it's made.
    private static func checkKeptRows() async {
        let server = SelfTestRelationalServer()
        server.update { $0.failures = ["INSERT INTO pets VALUES (7)": RelationalMessage(severity: .error, code: "23000", number: 1062, message: "Duplicate entry '7' for key 'pets.PRIMARY'")] }
        let session = SelfTestRelationalSession(server: server)
        let statements = [RelationalTableRowStatement(row: 0, kind: .update, sql: "UPDATE pets SET a = 1 WHERE id = 1", parameters: []),
                          RelationalTableRowStatement(row: 3, kind: .insert, sql: "INSERT INTO pets VALUES (7)", parameters: [])]
        var failure: RelationalTableSubmitFailure?
        do {
            _ = try await RelationalTableModel.runInTransaction(statements, verbs: session.dialect.transactionVerbs, database: "shop", session: session, options: RelationalExecuteOptions())
        } catch {
            failure = error as? RelationalTableSubmitFailure
        }
        func details(_ engine: String) -> RelationalTableDetails {
            RelationalTableDetails(object: RelationalObject(ref: RelationalObjectRef(database: "shop", schema: "", name: "pets"), kind: .table), columns: [],
                                   properties: ["Engine": engine])
        }
        let dialect = MySQLDialect(server: nil)
        let engines = ["MyISAM", "MEMORY", "ARCHIVE", "CSV", "InnoDB"].map { dialect.keepsChanges(in: details($0)) }
        check("sql shell: a submit that fails part way in a MySQL table without transactions says what stays, and in others that nothing was saved",
              failure?.position == 1 && failure?.done.count == 1 && failure?.keptSomething == true
                  && failure?.message(rowNumber: "New row 1") == "Nothing was saved. New row 1: Duplicate entry '7' for key 'pets.PRIMARY'"
                  && failure?.message(rowNumber: "New row 1", keeping: engines[0] ?? "", saved: "1 row changed.")
                      == "New row 1 wasn’t saved: Duplicate entry '7' for key 'pets.PRIMARY'. What was sent before it stays, as MyISAM has no transactions: 1 row changed."
                  && engines.dropLast().allSatisfy { $0 != nil } && engines.last == .some(nil),
              failure.map { "\($0.position) \($0.done.count) · " + $0.message(rowNumber: "New row 1", keeping: engines[0] ?? "", saved: "1 row changed.") } ?? "no failure")
        let several = RelationalTableSubmitFailure(position: 0, reason: .rowCount(3, .update))
        check("sql shell: …and a change there that reached several rows says they stay changed",
              several.keptSomething && several.message(rowNumber: "Row 2", keeping: "MyISAM has no transactions", saved: nil)
                  == "Row 2 changed 3 rows rather than one, and that stays, as MyISAM has no transactions."
                  && !RelationalTableSubmitFailure(position: 0, reason: .server("no")).keptSomething)
    }

    // MARK: Names with white space

    /// Change Column… on a column whose name and description start or end with white space, in a table that has another column
    /// named without it.
    private static func checkSpacedColumn() {
        let column = RelationalColumnDraft(name: " a", type: "int", comment: "note ")
        let form = RelationalColumnForm(original: column, types: ["int"], takenNames: ["a"], capabilities: [])
        let opened = form.draft, problem = form.problem
        form.isNullable = false
        let changed = form.draft
        form.name = " b "
        form.comment = " other "
        let typed = form.draft
        check("sql shell: Change Column… leaves a name and a description that weren’t edited as they are, white space and all, and trims those typed",
              opened == column && problem == nil && changed == RelationalColumnDraft(name: " a", type: "int", isNullable: false, comment: "note ")
                  && typed == RelationalColumnDraft(name: "b", type: "int", isNullable: false, comment: "other"),
              "“\(opened.name)” “\(opened.comment ?? "")” \(problem ?? "") “\(typed.name)”")
    }

    /// Rename… on a table whose name starts and ends with a space, beside one named without them.
    private static func checkSpacedRename() {
        let form = RelationalExplorerNameForm(what: "table", existing: [], maxLength: 128, original: " a ")
        let untouched = form.problem
        form.name = " b "
        let typed = (problem: form.problem, name: form.trimmedName)
        form.name = "a"
        let unspaced = form.problem
        form.name = " a "
        check("sql shell: Rename… takes the name a table has, white space and all, for no new name, and trims a name typed",
              untouched == "Type its new name." && typed.problem == nil && typed.name == "b" && unspaced == nil && form.problem == untouched,
              "untouched: \(untouched ?? "no problem"); typed: “\(typed.name)” \(typed.problem ?? ""); unspaced: \(unspaced ?? "no problem")")
    }
}

// MARK: - A made-up server

/// A made-up MySQL server for the checks of the SQL windows' models: it records what each attempt to connect was given
/// and every statement it's sent, can't be reached or says nothing where a check asks, and answers each statement (a
/// change of rows with one row), holds it, or refuses it with an error a check gives it.
nonisolated final class SelfTestRelationalServer: RelationalConnecting {
    struct State {
        /// Each attempt to connect: "host:port TLS mode user password".
        var attempts: [String] = []
        /// Hosts that can't be reached.
        var unreachable: Set<String> = []
        /// Hosts that never answer: an attempt waits until it's stopped.
        var silent: Set<String> = []
        /// How many attempts were stopped as they waited.
        var stoppedAttempts = 0
        /// How many sessions were closed.
        var disconnects = 0
        /// Every statement sent, in order.
        var sent: [String] = []
        /// Statements that run until they're stopped.
        var held: Set<String> = []
        /// Statements refused with an error.
        var failures: [String: RelationalMessage] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func update(_ change: @Sendable (inout State) -> Void) { state.withLock { change(&$0) } }

    var attempts: [String] { state.withLock { $0.attempts } }
    var stoppedAttempts: Int { state.withLock { $0.stoppedAttempts } }
    var disconnects: Int { state.withLock { $0.disconnects } }
    var sent: [String] { state.withLock { $0.sent } }

    func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        throw DatabaseError.configuration(message: "The made-up server has no Test Connection.")
    }

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        guard let profile = saved.mySQL else { throw DatabaseError.configuration(message: "The made-up server takes MySQL connections.") }
        let (isUnreachable, isSilent) = state.withLock { state in
            state.attempts.append("\(profile.host):\(profile.effectivePort) \(profile.tlsMode.sslModeName) \(profile.authentication.userName ?? "") \(secrets.password ?? "")")
            return (state.unreachable.contains(profile.host), state.silent.contains(profile.host))
        }
        if isSilent {
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                state.withLock { $0.stoppedAttempts += 1 }
                throw error
            }
        }
        if isUnreachable { throw DatabaseError.connection(message: "Couldn’t connect to \(profile.host): the server couldn’t be reached.") }
        return SelfTestRelationalSession(server: self)
    }

    fileprivate func disconnected() { state.withLock { $0.disconnects += 1 } }

    /// Takes a statement: whether it runs until it's stopped, and the error it's refused with.
    fileprivate func take(_ sql: String) -> (isHeld: Bool, failure: RelationalMessage?) {
        state.withLock { state in
            state.sent.append(sql)
            let statement = sql.hasSuffix(";") ? String(sql.dropLast()) : sql
            return (state.held.contains(statement), state.failures[statement])
        }
    }
}

/// A session on the made-up server.
nonisolated private final class SelfTestRelationalSession: RelationalSession {
    let server: SelfTestRelationalServer

    init(server: SelfTestRelationalServer) {
        self.server = server
    }

    var kind: DatabaseKind { .mySQL }
    var dialect: any RelationalDialect { MySQLDialect(server: MySQLServerInfo(versionString: "8.4.0")) }
    var serverDescription: String { "MySQL 8.4.0" }
    var serverVersion: String { "8.4.0" }
    var user: String { "pug" }
    var isReadOnly: Bool { false }
    var defaultDatabase: String { "" }

    func databases() async throws -> [RelationalDatabase] { [RelationalDatabase(name: "shop")] }

    func withConnection<T: Sendable>(to database: String, _ body: @concurrent @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
        try await body(SelfTestRelationalConnection(server: server, database: database))
    }

    func openConnection(to database: String) async throws -> any RelationalConnection {
        SelfTestRelationalConnection(server: server, database: database)
    }

    func disconnect() async { server.disconnected() }
}

/// A connection on the made-up server: each statement is answered (a change of rows with one row), held until it's
/// stopped, or refused.
nonisolated private final class SelfTestRelationalConnection: RelationalConnection {
    let server: SelfTestRelationalServer
    let database: String

    init(server: SelfTestRelationalServer, database: String) {
        self.server = server
        self.database = database
    }

    var transactionStatus: RelationalTransactionStatus {
        get async { .idle }
    }

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        let (isHeld, failure) = server.take(sql)
        let count = ["INSERT", "UPDATE", "DELETE"].contains { sql.hasPrefix($0) } ? 1 : 0
        let events = OSAllocatedUnfairLock(initialState: [failure.map { RelationalEvent.message($0) } ?? .rowsAffected(count, summary: "")])
        return AsyncThrowingStream(unfolding: {
            if isHeld { try await Task.sleep(for: .seconds(60)) }
            return events.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        })
    }

    func cancel() async {}
    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async {}
    func close() async {}
}

/// Secrets kept in memory, whose saves can be held part way, once the password is stored.
actor SelfTestHeldSecrets: SecretStore {
    private var items: [String: Data] = [:]
    private var holds = false
    private(set) var isHolding = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func secret(_ kind: SecretKind, for connection: ConnectionProfile.ID) -> Data? {
        items[connection.description + "/" + kind.rawValue]
    }

    func setSecret(_ secret: Data?, _ kind: SecretKind, for connection: ConnectionProfile.ID) async {
        items[connection.description + "/" + kind.rawValue] = secret
        guard holds, kind == .password else { return }
        isHolding = true
        await withCheckedContinuation { waiting.append($0) }
        isHolding = false
    }

    func deleteSecrets(for connection: ConnectionProfile.ID) {
        for kind in SecretKind.allCases { items[connection.description + "/" + kind.rawValue] = nil }
    }

    /// Holds the next save once its password is stored, until `release()`.
    func hold() { holds = true }

    func release() {
        holds = false
        for continuation in waiting { continuation.resume() }
        waiting = []
    }
}
#endif
