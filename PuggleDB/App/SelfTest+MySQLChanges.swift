#if DEBUG
import AppKit
import PuggleDBKit

/// The checks of changes that can't simply be made, in a MySQL window on a real server (the "changes" area): a change
/// waits only so long for a transaction that has read its table, says where to look when it isn't given the table, and
/// can be stopped from its sheet; a submit that fails in a table without transactions; and an account that may have no
/// more connections. Check names start "mysql changes: ". Make only objects named `puggledb_t_…` (in a scratch database of
/// that name), and remove them.
extension SelfTest {
    static func checkMySQLChanges(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection) async {
        await withMySQLScratch("changes", in: controller, on: connection) { database, session in
            guard let dialect = connection.dialect as? MySQLDialect, let structure = RelationalConnectionChangeRunner(connection),
                  let explorer = RelationalExplorerChangeRunner(connection) else {
                check("mysql changes: the window’s connection is connected", false, "\(connection.state)")
                return
            }
            let table = "puggledb_t_locked"
            for sql in ["CREATE TABLE \(table) (id INT PRIMARY KEY, name VARCHAR(40))",
                        "CREATE TRIGGER puggledb_t_kept BEFORE DELETE ON \(table) FOR EACH ROW SET @puggledb_t = 1"] { _ = try await session.execute(sql, in: database) }
            let trigger = try await MySQLCatalogReader(server: dialect.server)
                .triggerDefinition("puggledb_t_kept", on: RelationalObjectRef(database: database, schema: "", name: table), session: session)
            func value(_ sql: String) async -> String? { (try? await session.query(sql, in: database))?.rows.first.flatMap { $0.first ?? nil } }
            func columns() async -> String? {
                await value("SELECT GROUP_CONCAT(COLUMN_NAME ORDER BY ORDINAL_POSITION) FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = '\(database)' AND TABLE_NAME = '\(table)'")
            }
            @MainActor func review(_ statement: String, by runner: any RelationalChangeRunning, change: (inout RelationalChange) -> Void = { _ in }) -> RelationalChangeState {
                var made = dialect.structureChange([statement], together: false, database: database)
                change(&made)
                return RelationalChangeState(title: "Self-test", message: "", actionTitle: "Run", connection: runner, change: made)
            }

            // What a change waits, and that nothing else does.
            let kept = review("INSERT INTO \(table) SELECT 1, @@SESSION.lock_wait_timeout", by: structure)
            let ran = await kept.run()
            let waited = await value("SELECT name FROM \(table) WHERE id = 1")
            let pooled = await value("SELECT @@SESSION.lock_wait_timeout = @@GLOBAL.lock_wait_timeout")
            check("mysql changes: a change sets how long it waits for locks, shown with its SQL, on its own connection only",
                  ran && waited == "\(MySQLChangeRunning.lockWaitSeconds)" && pooled == "1"
                      && kept.change.script.hasPrefix("SET SESSION lock_wait_timeout = \(MySQLChangeRunning.lockWaitSeconds);\nINSERT INTO"),
                  "\(waited ?? "nothing") · \(kept.problem ?? kept.change.script)")

            // A transaction that has read the table keeps it from being changed until it ends.
            let holder = try await session.openConnection(to: database)
            _ = try await holder.execute("START TRANSACTION")
            _ = try await holder.execute("SELECT COUNT(*) FROM \(table)")
            let refused = review("ALTER TABLE \(table) ADD COLUMN refused INT", by: structure) { $0.setup = ["SET SESSION lock_wait_timeout = 1"] }
            let made = await refused.run()
            check("mysql changes: a change that isn’t given its table in time says so, and where to see which session holds it",
                  !made && refused.problem?.hasPrefix("Lock wait timeout exceeded") == true && refused.problem?.contains("Connection ▸ Locks") == true,
                  refused.problem ?? "no problem")

            // Stop, while it waits.
            let waiting = "SELECT COUNT(*) FROM information_schema.PROCESSLIST WHERE DB = '\(database)' AND STATE LIKE 'Waiting for table metadata lock%'"
            var edited = trigger.draft
            edited.body = "SET @puggledb_t = 2"
            for (name, state) in [("a structure’s", review("ALTER TABLE \(table) ADD COLUMN stopped INT", by: structure)),
                                  ("the explorer’s", review("DROP TABLE \(table)", by: explorer)),
                                  ("a trigger’s", MySQLStoredProgramSheets.review(of: dialect.editTrigger(trigger, to: edited), dialect: dialect, runner: structure) {})] {
                let running = Task { await state.run() }
                var isWaiting = false
                for _ in 0..<100 where !isWaiting {
                    isWaiting = await value(waiting) == "1"
                    if !isWaiting { try? await Task.sleep(for: .milliseconds(50)) }
                }
                let canStop = state.canStop
                let clock = ContinuousClock()
                let asked = clock.now
                state.stop()
                let finished = await running.value
                let took = asked.duration(to: clock.now)
                let left = await value(waiting)
                let after = await columns()
                let kept = await value("SELECT ACTION_STATEMENT FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = '\(database)'")
                check("mysql changes: \(name) change that’s waiting for a lock stops when asked, on the server too, and changes nothing",
                      isWaiting && canStop && !finished && took < .seconds(10) && left == "0" && after == "id,name" && kept == trigger.draft.body
                          && state.problem?.hasPrefix("Stopped") == true && !state.isRunning && !state.canStop && state.canRun,
                      "waiting \(isWaiting), took \(took), left \(left ?? ""), columns \(after ?? "none"), trigger \(kept ?? "none") · \(state.problem ?? "no problem")")
            }
            check("mysql changes: …and the window’s connection goes on", connection.session === session && !connection.wasLost, "\(connection.state)")

            // Once the transaction ends, the change is made.
            _ = try await holder.execute("COMMIT")
            await holder.close()
            let again = review("ALTER TABLE \(table) ADD COLUMN made INT", by: structure)
            let applied = await again.run()
            let final = await columns()
            check("mysql changes: the change is made once the transaction that held its table ends", applied && final == "id,name,made", again.problem ?? final ?? "")
        }
        await checkMySQLKeptRows(controller: controller, connection: connection)
        await checkMySQLConnectionLimit(app: app, controller: controller, like: connection)
        await checkMySQLChangesAsOrdinaryAccount(app: app, like: connection)
    }

    /// A submit that fails part way in a MyISAM table: what went before stays, the grid and the notice say so.
    private static func checkMySQLKeptRows(controller: MySQLWindowController, connection: RelationalOpenConnection) async {
        await withMySQLScratch("keptrows", in: controller, on: connection) { database, session in
            for sql in ["CREATE TABLE puggledb_t_myisam (id INT PRIMARY KEY, name VARCHAR(20)) ENGINE = MyISAM",
                        "INSERT INTO puggledb_t_myisam VALUES (1, 'one'), (2, 'two'), (3, 'three')"] { _ = try await session.execute(sql, in: database) }
            let table = controller.workspace.openTable(RelationalObjectRef(database: database, schema: "", name: "puggledb_t_myisam"), in: connection)
            table.startIfNeeded()
            let ready = await waitFor(20) { table.details != nil && !table.isRunning && table.grid.rows.count == 3 }
            guard ready, let id = table.grid.columnIndex(named: "id"), let name = table.grid.columnIndex(named: "name") else {
                check("mysql changes: a MyISAM table opens with its rows", false, table.runError ?? "")
                return
            }
            _ = table.grid.setValue("uno", row: 0, column: name)
            _ = table.grid.addRow(values: [id: "2", name: "twice"])
            let submitted = await table.submit()
            let stored = try await session.query("SELECT id, name FROM puggledb_t_myisam ORDER BY id", in: database).rows
            let changesLeft = table.grid.rows.filter(\.hasChanges).count
            check("mysql changes: a submit that fails part way in a MyISAM table says which changes stay, and keeps only the rest waiting",
                  !submitted && stored == [["1", "uno"], ["2", "two"], ["3", "three"]] && changesLeft == 1 && table.grid.value(row: 0, column: name) == "uno"
                      && table.notice?.text.contains("stays, as MyISAM has no transactions: 1 row changed.") == true
                      && table.notice?.text.contains("Nothing was saved") == false,
                  "\(table.notice?.text ?? "no notice") · \(stored) · \(changesLeft) waiting")
            table.grid.revertChanges()
        }
    }

    /// An account that may have only a few connections: a console refused one more says so, and what's open goes on.
    private static func checkMySQLConnectionLimit(app: AppModel, controller: MySQLWindowController, like connection: RelationalOpenConnection) async {
        guard let administrator = connection.session, var profile = connection.mySQLProfile, let password = DebugLaunchOptions.rawArgument("DBMySQLPassword") else {
            check("mysql changes: an account’s connection limit", false, "\(connection.state)")
            return
        }
        let account = "'puggledb_t_few'@'%'"
        profile.id = MySQLProfile.ID(UUID())
        profile.name = "Self-Test Few Connections"
        profile.authentication = .password(user: "puggledb_t_few")
        profile.database = "pugshop"
        let saved = SavedConnection(mySQL: profile)
        do {
            _ = try await administrator.execute("CREATE USER \(account) IDENTIFIED BY '\(password)' WITH MAX_USER_CONNECTIONS 3", in: "")
            _ = try await administrator.execute("GRANT SELECT ON pugshop.* TO \(account)", in: "")
            try await app.library.save(saved, secrets: ConnectionSecrets(password: password))
            let few = controller.workspace.connect(saved)
            _ = await waitFor(20) { few.session != nil && few.databases != nil }
            let session = few.session
            let first = controller.workspace.openConsole(in: few, database: "pugshop")
            _ = await waitFor(20) { first.connectionState != .connecting }
            _ = try await first.serverConnection?.execute("START TRANSACTION")
            var refusal: String?
            for _ in 0..<3 where refusal == nil {
                let next = controller.workspace.openConsole(in: few, database: "pugshop")
                _ = await waitFor(20) { next.connectionState != .connecting }
                if case .failed(let message) = next.connectionState { refusal = message }
            }
            let answer = try await first.serverConnection?.query("SELECT 1").rows
            let status = await first.serverConnection?.transactionStatus
            check("mysql changes: a console refused one more connection by the account’s limit says so, and what’s open goes on: the connection isn’t lost, and another console keeps its transaction",
                  refusal?.contains("max_user_connections") == true && session != nil && few.session === session && !few.wasLost
                      && answer == [["1"]] && status == .inTransaction,
                  "\(refusal ?? "nothing was refused") · lost: \(few.wasLost) · \(status.map { "\($0)" } ?? "no console connection")")
        } catch {
            check("mysql changes: the connection limit’s checks run to the end", false, OpenConnection.message(error))
        }
        controller.workspace.disconnect(saved.id)
        await app.library.delete([saved.id])
        _ = try? await administrator.execute("DROP USER IF EXISTS \(account)", in: "")
    }

    /// An ordinary account (`-DBMySQLLimitedUser`) may set how long its changes wait.
    private static func checkMySQLChangesAsOrdinaryAccount(app: AppModel, like connection: RelationalOpenConnection) async {
        guard let user = DebugLaunchOptions.mySQLLimitedUser else { return }
        guard var profile = connection.mySQLProfile, let password = DebugLaunchOptions.rawArgument("DBMySQLPassword"),
              let connector = app.relationalConnector(for: .mySQL) else {
            check("mysql changes: an ordinary account’s changes may set how long they wait", false, "\(connection.state)")
            return
        }
        profile.id = MySQLProfile.ID(UUID())
        profile.authentication = .password(user: user)
        profile.database = ""
        do {
            let session = try await connector.connect(SavedConnection(mySQL: profile), secrets: ConnectionSecrets(password: password))
            let own = try await session.openConnection(to: "")
            for statement in (session.dialect as? any RelationalChangeLocking)?.changeLockSetup ?? [] { _ = try await own.execute(statement) }
            let waits = try await own.query("SELECT @@SESSION.lock_wait_timeout").rows.first?.first ?? nil
            await own.close()
            await session.disconnect()
            check("mysql changes: an ordinary account’s changes may set how long they wait", waits == "\(MySQLChangeRunning.lockWaitSeconds)", waits ?? "")
        } catch {
            check("mysql changes: an ordinary account’s changes may set how long they wait", false, OpenConnection.message(error))
        }
    }
}
#endif
