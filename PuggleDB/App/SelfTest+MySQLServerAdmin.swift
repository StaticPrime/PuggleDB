#if DEBUG
import AppKit
import PuggleDBKit

/// The Admin area's self-test checks in a MySQL window: the administration tools against a real server (accounts,
/// status, processes, variables, InnoDB, locks, top queries, logs, maintenance, replication). Check names start
/// "mysql admin: ". Make only objects named `puggledb_t_…` (in a scratch database of that name), and remove them; leave
/// the window as it was found (tabs closed, the explorer's selection back on the connection).
///
/// The checks read how the server is set up (`MySQLServerAdminFacts`) and expect what it does: a fresh MySQL install
/// (the binary log on, `admin` a full administrator, the slow log off) or one set up like Amazon Aurora (no binary log,
/// a master user without SUPER, the slow log written to a table). A full administrator changes one harmless global
/// setting (`max_connect_errors`), the slow log's, and `partial_revokes` for a moment, and every one of them is put back,
/// whatever happens.
extension SelfTest {
    /// The main self-test's checks (`-DBSelfTest YES`, or `-DBSelfTestOnly mysql`), with no server: the area's menu
    /// items, and its sheets' rules on made-up servers (Amazon Aurora's refusals, passwords kept off the screen), in a
    /// MySQL window whose connections never connect.
    static func checkMySQLServerAdminOffline(app: AppModel, controller: MySQLWindowController) async {
        typealias M = MySQLWindowController
        guard let connection = controller.workspace.connections.first else {
            check("mysql admin: the offline window has its sample connection", false)
            return
        }
        let extras: [Selector] = [#selector(M.showReplication(_:)), #selector(M.checksumTables(_:)), #selector(M.killMySQLQuery(_:)),
                                  #selector(M.killMySQLConnection(_:)), #selector(M.toggleMySQLStatusPause(_:))]
        check("mysql admin: Replication, Checksum Table…, Kill Query…, Kill Connection… and Pause Server Status belong to MySQL windows alone",
              extras.allSatisfy { MenuBuilder.owners(of: $0) == [.mySQL] }, extras.map { "\(MenuBuilder.owners(of: $0))" }.joined(separator: " "))
        check("mysql admin: …and are off while the connection isn’t connected", extras.allSatisfy { !controller.canPerform($0) })

        let aurora = MySQLServerInfo(versionString: "8.0.39", flavor: .auroraMySQL(auroraVersion: "3.08.0"))
        let mysql = MySQLServerInfo(versionString: "8.0.40")
        let refused = MySQLServerChangeReview(title: "Change max_connections?", message: "", actionTitle: "Apply", connection: connection, area: .variables,
                                              change: MySQLVariables.setGlobal("max_connections", to: "200", server: aurora))
        check("mysql admin: on Amazon Aurora, SET GLOBAL’s review has the refusal in Apply’s place, naming the parameter group",
              !refused.canApply && refused.change.refusal?.contains("parameter group") == true, refused.change.refusal ?? "no refusal")
        check("mysql admin: on Amazon Aurora, Kill Connection runs mysql.rds_kill, and KILL elsewhere",
              MySQLServerActivity.kill(42, server: aurora).statements == ["CALL mysql.rds_kill(42)"]
                  && MySQLServerActivity.killQuery(42, server: mysql).statements == ["KILL QUERY 42"])
        let password = "Pug'gle\\Pass-1"
        let create = MySQLAccounts.create(MySQLAccountDraft(name: MySQLAccountName(user: "puggledb_t_offline"), password: password), server: mysql)
        check("mysql admin: an account’s SQL is shown with its password hidden, and copied with it",
              !create.redactedScript.contains("Pass-1") && create.redactedScript.contains("'••••••••'") && create.script.contains("Pass-1")
                  && create.redactedStatements.allSatisfy { !$0.contains("Pass-1") }, create.redactedScript)
        let variables = MySQLServerVariablesModel(connection: connection)
        check("mysql admin: Server Variables on an Aurora connection is read-only, saying where global settings change",
              connection.isAurora && variables.tabRefusal?.contains("parameter group") == true, variables.tabRefusal ?? "")
        let access = MySQLServerAccess.of(connection)
        let denied = MySQLServerAdminChangeError(serverMessage: RelationalMessage(severity: .error, number: 1227, message: "Access denied"),
                                                 failedStatement: 0, statementCount: 1, advice: "Changing accounts needs CREATE USER.")
        let before = access.refusal(.accounts)
        access.note(denied, in: .accounts)
        check("mysql admin: a privilege error turns its area read-only, saying what’s needed",
              before == nil && MySQLAccountsModel(connection: connection).tabRefusal?.contains("CREATE USER") == true && access.refusal(.logs) == nil)
        // Turn On… shows the Kit's change (MySQLLogs.tableLogging), the statements Server Logs' sentence names.
        func turnOn(_ settings: MySQLLogSettings) -> MySQLServerAdminChange { MySQLLogs.tableLogging(slowLog: true, settings: settings, server: mysql) }
        let fromFile = turnOn(MySQLLogSettings(output: ["FILE"])), besideFile = turnOn(MySQLLogSettings(output: ["FILE"], generalLogIsOn: true))
        let fromNone = turnOn(MySQLLogSettings(output: ["NONE"], slowLogIsOn: true))
        check("mysql admin: Turn On… keeps FILE in log_output only while a log that’s on writes to the file",
              !MySQLServerLogsModel.keepsFileLogging(fromFile) && MySQLServerLogsModel.keepsFileLogging(besideFile) && !MySQLServerLogsModel.keepsFileLogging(fromNone)
                  && fromFile.statements == ["SET PERSIST log_output = 'TABLE'", "SET PERSIST slow_query_log = ON"]
                  && fromNone.statements == ["SET PERSIST log_output = 'TABLE'"],
              [fromFile, besideFile, fromNone].map { $0.statements.joined(separator: "; ") }.joined(separator: " · "))
        // Turn Off… shows the Kit's change (MySQLLogs.loggingOff): SET PERSIST of the log's own switch, Aurora's refused.
        let generalOn = MySQLLogSettings(output: ["TABLE"], generalLogIsOn: true)
        let off = MySQLLogs.loggingOff(generalLog: true, settings: generalOn, server: mysql)
        check("mysql admin: Turn Off… turns a log that’s on off with SET PERSIST of its own switch, leaving log_output; on Aurora it’s the parameter group’s",
              off.statements == ["SET PERSIST general_log = OFF"] && off.refusal == nil
                  && MySQLLogs.loggingOff(generalLog: true, settings: generalOn, server: aurora).refusal?.contains("parameter group") == true
                  && MySQLLogs.loggingOff(generalLog: true, settings: MySQLLogSettings(output: ["TABLE"]), server: mysql).isEmpty,
              off.statements.joined(separator: "; "))
        // Partial revokes, on made-up ones: MySQL drops them with changes that don't name them, so the sheet says what there is.
        let grantee = MySQLAccountName(user: "puggledb_t_offline")
        let revoked = [MySQLPartialRevoke(account: grantee, database: "mysql", privileges: ["INSERT", "UPDATE"]),
                       MySQLPartialRevoke(account: grantee, database: "pugshop", privileges: ["SELECT"])]
        func grantEditor(_ revoked: [MySQLPartialRevoke]?, on: Bool = true) -> MySQLGrantEditorState {
            MySQLGrantEditorState(grantee: grantee, isRole: false, connection: connection,
                                  original: [MySQLGrant(grantee: grantee, level: .global, privileges: ["SELECT", "INSERT", "UPDATE"])],
                                  dynamicPrivileges: [], partialRevokes: on, revoked: revoked, focus: nil)
        }
        let editor = grantEditor(revoked)
        check("mysql admin: the Privileges sheet says what the account’s partial revokes are, all at the server’s level and its own at a database’s",
              editor.partialRevokeNote(for: .global) == "Partial revokes: without INSERT, UPDATE in mysql; without SELECT in pugshop."
                  && editor.partialRevokeNote(for: .database("pugshop"))?.contains("has SELECT on the whole server, but not here") == true
                  && editor.partialRevokeNote(for: .database("other")) == nil && editor.partialRevokeNote(for: .table(database: "mysql", table: "user")) == nil,
              editor.partialRevokeNote(for: .global) ?? "nothing")
        check("mysql admin: …that they couldn’t be read, only where the server has partial revokes on, and nothing where there are none",
              grantEditor(nil).partialRevokeNote(for: .global)?.contains("couldn’t be read") == true && grantEditor(nil, on: false).partialRevokeNote(for: .global) == nil
                  && grantEditor([]).partialRevokeNote(for: .global) == nil)
        check("mysql admin: a database pattern matches as GRANT reads it",
              MySQLDatabasePrivilegesModel.like("pugshop", pattern: "pug%") && MySQLDatabasePrivilegesModel.like("pug_hop", pattern: "pug\\_hop")
                  && !MySQLDatabasePrivilegesModel.like("pugXhop", pattern: "pug\\_hop") && MySQLDatabasePrivilegesModel.like("pugshop", pattern: "pug_hop"))
        // Byte by byte, as the server compares them: a mark after a wildcard or an escape doesn't hide it.
        let mark = "\u{301}"
        check("mysql admin: …whatever mark follows its wildcards and escapes",
              MySQLDatabasePrivilegesModel.like("pug" + mark + "shop" + mark, pattern: "pug%" + mark) && MySQLDatabasePrivilegesModel.like("pugs" + mark, pattern: "pug_" + mark)
                  && !MySQLDatabasePrivilegesModel.like("pugs" + mark, pattern: "pug\\_" + mark)
                  && MySQLDatabasePrivilegesModel.like("pug_" + mark, pattern: "pug\\_" + mark) && !MySQLDatabasePrivilegesModel.like("pug\u{E9}", pattern: "pug_"))
        await checkMySQLServerAdminTools(app: app, controller: controller)
        await checkMySQLAccountsOffline(app: app, controller: controller)
        await checkMySQLChangesAndLists(app: app, controller: controller)
    }

    /// The MySQL self-test's checks (`-DBSelfTestMySQL YES`), against a real server, on the window's connected
    /// connection (`-DBSelfTestMySQLAreas admin` runs only this area's).
    static func checkMySQLServerAdmin(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection) async {
        guard let session = connection.mySQLSession, let nsWindow = controller.window else {
            check("mysql admin: the sample connection is connected", false)
            return
        }
        let workspace = controller.workspace
        let tabsBefore = Set(workspace.tabs.map(\.id))
        let suffix = String(UInt32.random(in: 0...UInt32.max), radix: 16)
        let database = "puggledb_t_admin_\(suffix)"
        let user = MySQLAccountName(user: "puggledb_t_user_\(suffix)")
        let role = MySQLAccountName(user: "puggledb_t_role_\(suffix)", host: mySQLRoleHost)
        workspace.treeSelection = .connection(connection.id)
        var facts: MySQLServerAdminFacts?
        do {
            try await run("CREATE DATABASE `\(database)`", session)
            try await run("CREATE TABLE t (id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(40), qty INT, KEY idx_name (name), KEY idx_name_qty (name, qty))",
                          session, in: database)
            try await run("INSERT INTO t (name, qty) VALUES ('a', 1), ('b', 2), ('c', 3)", session, in: database)
            try await run("CREATE TABLE nokey (a INT, b INT)", session, in: database)
            await connection.refreshDatabases()
            check("mysql admin: the scratch database is made", connection.database(database) != nil)
            facts = await MySQLServerAdminFacts.read(session)
            print("SELFTEST NOTE the server: \(facts?.summary ?? "unknown")")
            let context = MySQLServerAdminTestContext(controller: controller, connection: connection, session: session, window: nsWindow, database: database,
                                                      user: user, role: role, facts: facts ?? MySQLServerAdminFacts())
            await checkMySQLAdminCommands(context)
            await checkMySQLAdminStatus(context)
            await checkMySQLAdminProcesses(context)
            await checkMySQLAdminLocks(context)
            await checkMySQLAdminVariables(context)
            await checkMySQLAdminTopQueriesAndLogs(context, suffix: suffix)
            await checkMySQLAdminAccounts(context)
            await checkMySQLAdminAccountsPartlyMade(context, suffix: suffix)
            await checkMySQLAdminOwnAccount(context, app: app, suffix: suffix)
            // MariaDB has no partial revokes.
            if !runsMariaDB {
                await checkMySQLAdminPartialRevokes(context, account: MySQLAccountName(user: MySQLServerAdminFacts.partialRevokesUserPrefix + suffix))
            }
            await checkMySQLAdminHealth(context)
            await checkMySQLAdminDatabaseAndReplication(context)
        } catch {
            check("mysql admin: the scratch database is made", false, MySQLServerText.message(error))
        }
        MySQLServerChangeReview.shown?.close()
        MySQLAccountSheetState.shown?.close()
        MySQLGrantEditorState.shown?.close()
        MySQLVariableEditState.shown?.close()
        MySQLMaintenanceState.shown?.close()
        try? await run("DROP USER IF EXISTS \(user.sqlName), \(halfMadeUser(suffix).sqlName), \(ownAccount(suffix).sqlName)", session)
        try? await run("DROP ROLE IF EXISTS \(mySQLSQLName(role)), \(mySQLSQLName(goneRole(suffix)))", session)
        try? await run("DROP DATABASE IF EXISTS `\(database)`", session)
        // The server-wide settings a full administrator's checks changed go back to what they were, whatever happened.
        if let facts { await facts.restore(session) }
        await connection.refreshDatabases()
        workspace.closeTabs { !tabsBefore.contains($0.id) }
        workspace.treeSelection = .connection(connection.id)
        // With -DBMySQLLimitedUser, the tools as an ordinary account too.
        await checkMySQLOrdinaryAccount(app: app, controller: controller, like: connection)
        // The last word: the settings the checks change, read anew.
        if let facts {
            let after = await MySQLServerAdminFacts.read(session)
            let left = after.differences(from: facts)
            check("mysql admin: the server’s settings are back as they were", facts.isRead && after.isRead && left.isEmpty,
                  after.isRead && facts.isRead ? left.joined(separator: "; ") : "they couldn’t be read")
        }
    }

    /// Runs a statement for the checks' own setup.
    private static func run(_ sql: String, _ session: any MySQLSession, in database: String = "") async throws {
        _ = try await session.execute(sql, in: database)
    }

    /// A connection of the checks' own (one they can block, kill or deadlock), with its connection ID.
    static func ownConnection(_ session: any MySQLSession, database: String = "") async throws -> (connection: any RelationalConnection, id: UInt64) {
        let connection = try await session.openConnection(to: database)
        let value = try await connection.execute("SELECT CONNECTION_ID()").last(where: \.hasResultSet)?.rows.first?.first ?? nil
        return (connection, value.flatMap { UInt64($0) } ?? 0)
    }

    // MARK: Commands

    private static func checkMySQLAdminCommands(_ context: MySQLServerAdminTestContext) async {
        typealias M = MySQLWindowController
        let controller = context.controller
        let server: [Selector] = [#selector(M.showServerStatus(_:)), #selector(M.showServerActivity(_:)), #selector(M.showServerLocks(_:)),
                                  #selector(M.showServerSettings(_:)), #selector(M.showInnoDBStatus(_:)), #selector(M.showTopQueries(_:)),
                                  #selector(M.showErrorLogs(_:)), #selector(M.showSecurity(_:)), #selector(M.showReplication(_:))]
        check("mysql admin: a connected connection’s server commands are on", server.allSatisfy(controller.canPerform),
              server.filter { !controller.canPerform($0) }.map { NSStringFromSelector($0) }.joined(separator: ", "))
        check("mysql admin: Analyze, Optimize, Check and Checksum wait for a table",
              ![#selector(M.analyzeTables(_:)), #selector(M.checkTables(_:)), #selector(M.checksumTables(_:))].contains(where: controller.canPerform))
        context.selectTable()
        check("mysql admin: …with a table selected in the explorer, they act on it",
              controller.maintenanceTarget.map { $0.connection === context.connection && $0.tables == [context.table] } == true
                  && controller.canPerform(#selector(M.analyzeTables(_:)))
                  && controller.canPerform(#selector(M.checksumTables(_:))))
        context.selectDatabase()
        check("mysql admin: with a database selected, Database Properties, Privileges and Table Health are on",
              [#selector(M.showDatabaseProperties(_:)), #selector(M.showPrivileges(_:)), #selector(M.showTableHealth(_:))].allSatisfy(controller.canPerform)
                  && controller.adminDatabase == context.database)
        context.selectConnection()
    }

    // MARK: Server Status

    private static func checkMySQLAdminStatus(_ context: MySQLServerAdminTestContext) async {
        typealias M = MySQLWindowController
        context.send(#selector(M.showServerStatus(_:)))
        guard let status = context.front(MySQLServerStatusModel.self) else {
            check("mysql admin: Server Status opens in a tab of its own", false)
            return
        }
        check("mysql admin: Server Status opens in a tab of its own", status.tabIdentity == "mysql.serverStatus")
        status.start()
        let charted = await waitFor(15) { status.readings >= 2 && !status.queriesChart.points.isEmpty }
        check("mysql admin: Server Status charts the rates between two readings", charted && status.latestRates != nil,
              status.problem ?? "\(status.readings) readings")
        check("mysql admin: …with the threads, the uptime and max_connections",
              (status.latestSample?.threadsConnected ?? 0) >= 1 && status.serverStart != nil && status.latestSample?.maxConnections != nil)
        check("mysql admin: …and no Aurora counters on MySQL", status.latestSample?.auroraValues.isEmpty == true && !status.isAurora)
        let item = NSMenuItem(title: "Pause Server Status", action: #selector(M.toggleMySQLStatusPause(_:)), keyEquivalent: "")
        context.send(#selector(M.toggleMySQLStatusPause(_:)))
        context.controller.updateAdminItem(item)
        try? await Task.sleep(for: .milliseconds(600))
        let readings = status.readings
        try? await Task.sleep(for: .seconds(2.5))
        check("mysql admin: Tools ▸ Pause Server Status holds the readings, and the item says Resume",
              status.polling.isPaused && status.readings == readings && item.title == "Resume Server Status", item.title)
        context.send(#selector(M.toggleMySQLStatusPause(_:)))
        check("mysql admin: …and resumes them", !status.polling.isPaused)
    }

    /// Server Status, its tab hidden behind Processes', asks the server nothing (it would keep a serverless instance
    /// awake), and reads again as soon as its tab shows; Processes is left in front.
    private static func checkMySQLAdminHiddenPolling(_ context: MySQLServerAdminTestContext, processes: MySQLProcessesModel) async {
        typealias M = MySQLWindowController
        let name = "mysql admin: Server Status asks nothing while its tab is hidden, and reads again as it shows"
        guard let status = context.controller.workspace.tabs.lazy.compactMap({ $0.model as? MySQLServerStatusModel }).first else {
            check(name, false, "no Server Status tab")
            return
        }
        let suspended = await waitFor(5) { status.polling.isSuspended }
        let before = status.readings
        try? await Task.sleep(for: .seconds(2.5))
        let held = status.readings == before
        context.send(#selector(M.showServerStatus(_:)))
        let resumed = await waitFor(10) { context.front(MySQLServerStatusModel.self) === status && status.readings > before && !status.polling.isSuspended }
        check(name, suspended && held && resumed, "suspended \(suspended), \(before) readings, then \(status.readings)")
        context.send(#selector(M.showServerActivity(_:)))
        _ = await waitFor(5) { context.front(MySQLProcessesModel.self) === processes }
    }

    // MARK: Processes

    private static func checkMySQLAdminProcesses(_ context: MySQLServerAdminTestContext) async {
        typealias M = MySQLWindowController
        context.send(#selector(M.showServerActivity(_:)))
        guard let processes = context.front(MySQLProcessesModel.self) else {
            check("mysql admin: Processes opens in a tab of its own", false)
            return
        }
        processes.start()
        let loaded = await waitFor(10) { processes.hasLoaded && processes.processes.contains(where: \.isOwnConnection) }
        check("mysql admin: Processes lists the connections, PuggleDB’s own marked", loaded, processes.problem ?? "")
        await checkMySQLAdminHiddenPolling(context, processes: processes)
        if let own = processes.processes.first(where: \.isOwnConnection) {
            processes.selection = [own.id]
            check("mysql admin: …which can’t be killed from here, saying why", processes.killRefusal?.contains("PuggleDB’s own") == true
                  && !context.controller.canPerform(#selector(M.killMySQLConnection(_:))))
        }
        // Another program's connections (a session of its own) aren't the window's; a console's is.
        guard let other = await MySQLServerAdminTestContext.anotherSession(like: context.connection), let sleeper = try? await ownConnection(other) else {
            check("mysql admin: a connection to stop is opened", false)
            return
        }
        if let console = try? await ownConnection(context.session) {
            var marks: [Set<UInt64>] = []
            for _ in 0..<3 {
                await processes.tick()
                marks.append(Set(processes.processes.filter(\.isOwnConnection).map(\.id)))
            }
            processes.selection = [console.id]
            check("mysql admin: …the window’s consoles’ too, on every refresh, and no other program’s",
                  marks.allSatisfy { $0.contains(console.id) && !$0.contains(sleeper.id) } && processes.killRefusal?.contains("PuggleDB’s own") == true,
                  "\(marks.map { $0.sorted() }), the console’s \(console.id), the other’s \(sleeper.id) · \(processes.killRefusal ?? "can be stopped")")
            await console.connection.close()
        } else {
            check("mysql admin: …the window’s consoles’ too, on every refresh, and no other program’s", false, "no connection")
        }
        let started = Date()
        let sleep = Task { _ = try? await sleeper.connection.execute("SELECT SLEEP(30) AS puggledb_t_sleep") }
        let running = await waitFor(10) {
            processes.processes.contains { $0.id == sleeper.id && $0.statement?.contains("SLEEP(30)") == true }
        }
        check("mysql admin: a running statement shows in the list", running)
        processes.selection = [sleeper.id]
        let item = NSMenuItem(title: "Kill Query…", action: #selector(M.killMySQLQuery(_:)), keyEquivalent: "")
        context.controller.updateAdminItem(item)
        check("mysql admin: Tools ▸ Kill Query… is on for it, naming the connection",
              context.controller.canPerform(#selector(M.killMySQLQuery(_:))) && item.title == "Kill Query \(sleeper.id)…", item.title)
        let detailed = await waitFor(10) { processes.details?.processID == sleeper.id }
        // MariaDB's details show the list's statement where its Performance Schema has no current statement.
        let shownStatement = processes.details?.currentStatement?.sql
            ?? (runsMariaDB ? processes.processes.first { $0.id == sleeper.id }?.statement : nil)
        check("mysql admin: …and its details show its statement in full", detailed && shownStatement?.contains("SLEEP(30)") == true)
        context.send(#selector(M.killMySQLQuery(_:)))
        if let review = MySQLServerChangeReview.shown {
            check("mysql admin: Kill Query shows KILL QUERY before it runs", review.change.statements == ["KILL QUERY \(sleeper.id)"] && review.canApply,
                  review.change.statements.joined(separator: "; "))
            let applied = await review.run()
            await sleep.value
            let took = Date().timeIntervalSince(started)
            let answers = (try? await sleeper.connection.query("SELECT 1 AS still"))?.rows.first?.first == "1"
            check("mysql admin: …and stops the statement, keeping the connection", applied && took < 25 && answers,
                  review.runner.problem ?? "\(Int(took)) s; the connection \(answers ? "answers" : "doesn’t answer")")
        } else {
            check("mysql admin: Kill Query shows KILL QUERY before it runs", false)
        }
        await processes.tick()
        processes.selection = [sleeper.id]
        context.send(#selector(M.killMySQLConnection(_:)))
        if let review = MySQLServerChangeReview.shown {
            check("mysql admin: Kill Connection shows KILL before it runs", review.change.statements == ["KILL \(sleeper.id)"] && review.isDestructive)
            _ = await review.run()
            let gone = await waitFor(10) { !processes.processes.contains { $0.id == sleeper.id } }
            check("mysql admin: …and the connection is gone from the list", gone, review.runner.problem ?? "")
        } else {
            check("mysql admin: Kill Connection shows KILL before it runs", false)
        }
        await other.disconnect()
    }

    // MARK: Locks and InnoDB

    private static func checkMySQLAdminLocks(_ context: MySQLServerAdminTestContext) async {
        typealias M = MySQLWindowController
        let database = context.database
        // Another program's connections, which the window may stop.
        guard let other = await MySQLServerAdminTestContext.anotherSession(like: context.connection),
              let holder = try? await ownConnection(other, database: database), let waiter = try? await ownConnection(other, database: database) else {
            check("mysql admin: connections to make a lock wait are opened", false)
            return
        }
        _ = try? await holder.connection.execute("START TRANSACTION")
        _ = try? await holder.connection.execute("SELECT * FROM t WHERE id = 1 FOR UPDATE")
        _ = try? await waiter.connection.execute("START TRANSACTION")
        let blocked = Task { (try? await waiter.connection.execute("UPDATE t SET qty = qty + 1 WHERE id = 1")) != nil }
        context.send(#selector(M.showServerLocks(_:)))
        guard let locks = context.front(MySQLLocksModel.self) else {
            check("mysql admin: Locks opens in a tab of its own", false)
            return
        }
        locks.start()
        let waiting = await waitFor(15) {
            locks.waits.contains { $0.blockingProcessID == holder.id && $0.waitingProcessID == waiter.id }
        }
        check("mysql admin: Locks shows who waits on whom, with both statements", waiting
              && locks.waits.first { $0.waitingProcessID == waiter.id }?.waitingQuery?.contains("UPDATE t") == true, locks.problem ?? "\(locks.waits.count) waits")
        locks.pane = .dataLocks
        let data = await waitFor(10) { locks.loaded.contains(.dataLocks) && locks.dataLocks.contains { !$0.isGranted && $0.table == "t" } }
        check("mysql admin: …the data locks, the waiting one marked", data, locks.problem ?? "")
        locks.pane = .metadataLocks
        // MariaDB lists them only with its METADATA_LOCK_INFO plug-in, and says so without it.
        let metadata = await waitFor(10) {
            locks.loaded.contains(.metadataLocks) && locks.metadataLocks.contains { $0.name == "t" && $0.database == database }
                || runsMariaDB && locks.problem?.contains("METADATA_LOCK_INFO") == true
        }
        check("mysql admin: …the metadata locks on the table", metadata, locks.problem ?? "")
        locks.pane = .transactions
        let transactions = await waitFor(10) { locks.loaded.contains(.transactions) && locks.transactions.contains { $0.state == "LOCK WAIT" } }
        check("mysql admin: …and the open transactions, one waiting", transactions, locks.problem ?? "")
        locks.pane = .waits
        _ = await waitFor(10) { locks.loaded.contains(.waits) && locks.waits.contains { $0.blockingProcessID == holder.id } }
        locks.selectedWait = locks.waits.first { $0.blockingProcessID == holder.id }?.id
        context.send(#selector(M.killMySQLConnection(_:)))
        let shown = await waitFor(10) { MySQLServerChangeReview.shown != nil }
        if shown, let review = MySQLServerChangeReview.shown {
            check("mysql admin: Kill Blocking Connection… shows KILL for the connection holding the lock", review.change.statements == ["KILL \(holder.id)"])
            _ = await review.run()
            let went = await blocked.value
            check("mysql admin: …and the waiting statement goes ahead", went, review.runner.problem ?? "")
        } else {
            check("mysql admin: Kill Blocking Connection… shows KILL for the connection holding the lock", false)
            blocked.cancel()
        }
        _ = try? await waiter.connection.execute("ROLLBACK")
        await holder.connection.close()

        // A deadlock, for InnoDB Status.
        guard let rival = try? await ownConnection(other, database: database) else {
            check("mysql admin: a connection to make a deadlock is opened", false)
            return
        }
        _ = try? await waiter.connection.execute("START TRANSACTION")
        _ = try? await rival.connection.execute("START TRANSACTION")
        _ = try? await waiter.connection.execute("UPDATE t SET qty = qty WHERE id = 1")
        _ = try? await rival.connection.execute("UPDATE t SET qty = qty WHERE id = 2")
        let first = Task { _ = try? await waiter.connection.execute("UPDATE t SET qty = qty + 1 WHERE id = 2") }
        try? await Task.sleep(for: .milliseconds(400))
        _ = try? await rival.connection.execute("UPDATE t SET qty = qty + 1 WHERE id = 1")
        await first.value
        _ = try? await waiter.connection.execute("ROLLBACK")
        _ = try? await rival.connection.execute("ROLLBACK")
        await other.disconnect()
        context.send(#selector(M.showInnoDBStatus(_:)))
        guard let innoDB = context.front(MySQLInnoDBStatusModel.self) else {
            check("mysql admin: InnoDB Status opens in a tab of its own", false)
            return
        }
        await innoDB.load()
        check("mysql admin: InnoDB Status reads the report in its sections", innoDB.status?.section("TRANSACTIONS") != nil
              && (innoDB.status?.sections.count ?? 0) >= 4 && innoDB.status?.historyListLength != nil, innoDB.problem ?? "")
        let deadlock = innoDB.status?.latestDeadlock
        check("mysql admin: …and lays out the latest deadlock: both transactions, and the one rolled back",
              deadlock?.transactions.count == 2 && deadlock?.victim != nil && deadlock?.transactions.allSatisfy { $0.query?.contains("UPDATE t") == true } == true,
              "\(deadlock?.transactions.count ?? 0) transactions")
    }

    // MARK: Variables

    private static func checkMySQLAdminVariables(_ context: MySQLServerAdminTestContext) async {
        typealias M = MySQLWindowController
        context.send(#selector(M.showServerSettings(_:)))
        guard let variables = context.front(MySQLServerVariablesModel.self) else {
            check("mysql admin: Server Variables opens in a tab of its own", false)
            return
        }
        await variables.load()
        let maxConnections = variables.variables.first { $0.name == "max_connections" }
        check("mysql admin: Server Variables lists the values with where they came from", maxConnections?.source != nil && variables.variables.count > 300,
              variables.problem ?? "\(variables.variables.count) variables")
        variables.search = "max_conn"
        check("mysql admin: …and searches them", variables.shown.contains { $0.name == "max_connections" } && variables.shown.count < 10)
        // max_connect_errors: a global setting nothing here depends on, which a full administrator changes and puts back.
        let name = MySQLServerAdminFacts.harmlessSetting
        variables.search = ""
        variables.selection = name
        check("mysql admin: a global variable can be edited on MySQL", variables.selectedRefusal == nil && variables.tabRefusal == nil,
              variables.selectedRefusal ?? "")
        variables.editSelected()
        guard let edit = MySQLVariableEditState.shown, let original = variables.selected?.globalValue, let current = Int(original) else {
            check("mysql admin: Edit Value… opens its sheet", false)
            return
        }
        edit.value = String(current + 1)
        check("mysql admin: Edit Value… shows SET GLOBAL before it runs", edit.change.statements == ["SET GLOBAL \(name) = \(current + 1)"] && edit.canApply,
              edit.change.statements.joined())
        if runsMariaDB {
            check("mysql admin: …and on MariaDB, which saves no settings for the next start, nothing else", edit.modes == [.global])
        } else {
            edit.mode = .persist
            check("mysql admin: …or SET PERSIST", edit.change.statements == ["SET PERSIST \(name) = \(current + 1)"], edit.change.statements.joined())
            edit.mode = .persistOnly
            check("mysql admin: …or SET PERSIST_ONLY", edit.change.statements == ["SET PERSIST_ONLY \(name) = \(current + 1)"], edit.change.statements.joined())
            edit.mode = .global
        }
        guard context.facts.isFullAdministrator else {
            let applied = await edit.apply()
            check("mysql admin: an account without SYSTEM_VARIABLES_ADMIN is refused with what’s needed, as on Aurora",
                  !applied && edit.runner.problem?.contains("SYSTEM_VARIABLES_ADMIN") == true, edit.runner.problem ?? "applied")
            check("mysql admin: …and Server Variables turns read-only, saying so", variables.tabRefusal != nil && variables.selectedRefusal != nil && !edit.canApply)
            edit.close()
            return
        }
        guard context.facts.mayChangeSettings else {
            print("SELFTEST NOTE the server had \(name) or a log setting saved with SET PERSIST, so the checks leave its settings as they are")
            edit.close()
            return
        }
        await checkMySQLAdminVariableChanges(variables, edit: edit, name: name, original: original, changed: String(current + 1),
                                             saved: String(current + 2))
    }

    /// A full administrator's changes to one global setting, each shown first and then read back as the server has it:
    /// SET GLOBAL to a new value, SET PERSIST back to the first one (saved for the next start too), SET PERSIST_ONLY of
    /// another for the next start alone, and Reset Persisted…, which forgets the saved value. It ends as it started
    /// (`MySQLServerAdminFacts.restore` makes sure).
    private static func checkMySQLAdminVariableChanges(_ variables: MySQLServerVariablesModel, edit: MySQLVariableEditState, name: String,
                                                       original: String, changed: String, saved: String) async {
        func selected() -> MySQLVariable? { variables.variables.first { $0.name == name } }
        /// Edit Value… on the variable, set to `value` the `mode` way and applied; the sheet's problem when it wasn't.
        func change(to value: String, _ mode: MySQLVariableEditState.Mode) async -> String? {
            _ = await waitFor(10) { !variables.isLoading }
            variables.selection = name
            variables.editSelected()
            guard let edit = MySQLVariableEditState.shown else { return "no sheet" }
            edit.value = value
            edit.mode = mode
            let applied = await edit.apply()
            if !applied { edit.close() }
            return applied ? nil : edit.runner.problem ?? "not applied"
        }

        edit.value = changed
        let applied = await edit.apply()
        let shown = await waitFor(10) { selected()?.globalValue == changed && variables.notice?.text.contains("\(name) = \(changed)") == true }
        check("mysql admin: a full administrator’s SET GLOBAL is applied, and Server Variables shows the new value, changed at run time",
              applied && shown && selected()?.source == .dynamic,
              edit.runner.problem ?? "\(selected()?.globalValue ?? "?") from \(selected()?.source?.rawValue ?? "?") · \(variables.notice?.text ?? "")")
        if runsMariaDB {
            // MariaDB saves no settings for the next start: SET GLOBAL puts it back.
            let back = await change(to: original, .global)
            let backShown = await waitFor(10) { selected()?.globalValue == original }
            check("mysql admin: …and SET GLOBAL puts it back", back == nil && backShown, back ?? selected()?.globalValue ?? "?")
            MySQLServerChangeReview.shown?.close()
            MySQLVariableEditState.shown?.close()
            return
        }

        let persisted = await change(to: original, .persist)
        let persistShown = await waitFor(10) { selected()?.globalValue == original && selected()?.persistedValue == original }
        check("mysql admin: …SET PERSIST puts it back, and the tab shows it saved for the next start", persisted == nil && persistShown,
              persisted ?? "\(selected()?.globalValue ?? "?"), saved \(selected()?.persistedValue ?? "nothing")")

        let persistedOnly = await change(to: saved, .persistOnly)
        let onlyShown = await waitFor(10) { selected()?.globalValue == original && selected()?.persistedValue == saved }
        check("mysql admin: …SET PERSIST_ONLY saves another value for the next start, leaving the one in use", persistedOnly == nil && onlyShown,
              persistedOnly ?? "\(selected()?.globalValue ?? "?"), saved \(selected()?.persistedValue ?? "nothing")")

        _ = await waitFor(10) { !variables.isLoading }
        variables.selection = name
        variables.resetSelected()
        if let review = MySQLServerChangeReview.shown {
            let statements = review.change.statements
            let ran = await review.run()
            let forgotten = await waitFor(10) { selected()?.persistedValue == nil && selected()?.globalValue == original }
            check("mysql admin: …and Reset Persisted… shows RESET PERSIST, then forgets the saved value, the setting keeping its value",
                  statements == ["RESET PERSIST IF EXISTS \(name)"] && ran && forgotten,
                  review.runner.problem ?? "\(statements) · saved \(selected()?.persistedValue ?? "nothing")")
        } else {
            check("mysql admin: …and Reset Persisted… shows RESET PERSIST, then forgets the saved value, the setting keeping its value", false, "no review")
        }
        MySQLServerChangeReview.shown?.close()
        MySQLVariableEditState.shown?.close()
    }

    // MARK: Top Queries and logs

    private static func checkMySQLAdminTopQueriesAndLogs(_ context: MySQLServerAdminTestContext, suffix: String) async {
        typealias M = MySQLWindowController
        let marker = "puggledb_t_slow_\(suffix)"
        try? await run("SELECT SLEEP(1.2) AS \(marker)", context.session)
        context.send(#selector(M.showTopQueries(_:)))
        guard let top = context.front(MySQLTopQueriesModel.self) else {
            check("mysql admin: Top Queries opens in a tab of its own", false)
            return
        }
        await top.load()
        if runsMariaDB, context.connection.mySQLServerInfo?.performanceSchema == false {
            // MariaDB starts with its Performance Schema off, as the 12.3 test server keeps it.
            check("mysql admin: Top Queries says it needs the Performance Schema, which is off", top.unavailableReason?.contains("Performance Schema") == true,
                  top.unavailableReason ?? top.problem ?? "")
        } else {
            check("mysql admin: Top Queries lists the costliest statements", top.unavailableReason == nil && !top.digests.isEmpty, top.problem ?? "")
            top.order = .count
            await top.load()
            check("mysql admin: …in the order asked for", top.digests.map(\.count) == top.digests.map(\.count).sorted(by: >) && !top.digests.isEmpty)
        }
        top.reset()
        if let review = MySQLServerChangeReview.shown {
            check("mysql admin: Reset… shows the TRUNCATE first and asks as a bulk change",
                  review.change.statements == ["TRUNCATE TABLE performance_schema.events_statements_summary_by_digest"] && review.risk == .bulk && review.isDestructive)
            review.close()
        } else {
            check("mysql admin: Reset… shows the TRUNCATE first and asks as a bulk change", false)
        }

        context.send(#selector(M.showErrorLogs(_:)))
        guard let logs = context.front(MySQLServerLogsModel.self) else {
            check("mysql admin: Server Logs opens in a tab of its own", false)
            return
        }
        await logs.load()
        if runsMariaDB {
            check("mysql admin: Server Logs says MariaDB writes its error log only to a file", logs.unavailableReason?.contains("only to a file") == true,
                  logs.problem ?? logs.unavailableReason ?? "\(logs.errorEntries.count) entries")
        } else {
            check("mysql admin: Server Logs reads the error log", !logs.errorEntries.isEmpty && logs.unavailableReason == nil, logs.problem ?? logs.unavailableReason ?? "")
        }
        logs.log = .slow
        await logs.load()
        if context.facts.slowLogIsReadable {
            check("mysql admin: …and the slow query log, with the statement that took too long",
                  logs.slowEntries.contains { $0.sql.contains(marker) && $0.queryTime >= 1 }, logs.problem ?? logs.unavailableReason ?? "\(logs.slowEntries.count) entries")
        } else {
            await checkMySQLAdminSlowLogTurnedOn(context, logs: logs, marker: marker)
        }
        if logs.unavailableReason == nil {
            logs.rotate()
            if let review = MySQLServerChangeReview.shown {
                check("mysql admin: Empty Log… shows the TRUNCATE first, as MySQL has no rotation procedure",
                      review.change.statements == ["TRUNCATE TABLE mysql.slow_log"] && review.isDestructive)
                review.close()
            } else {
                check("mysql admin: Empty Log… shows the TRUNCATE first, as MySQL has no rotation procedure", false)
            }
        }
        await checkMySQLAdminSlowLogTurnedOff(context, logs: logs)
        // Back as the server was (the area's cleanup makes sure again).
        await context.facts.restore(context.session)
        logs.log = .general
        await logs.load()
        let offer = logs.turnOnChange?.statements ?? []
        check("mysql admin: the general log, off, says how to turn it on, and Turn On… would turn it on with SET PERSIST",
              logs.unavailableReason?.contains("general_log") == true && offer.last?.hasPrefix("\(mySQLSetPersist) general_log") == true
                  && offer.contains { $0.hasPrefix("\(mySQLSetPersist) log_output") } == !context.facts.logOutput.uppercased().contains("TABLE"),
              (logs.unavailableReason ?? "readable") + " · " + offer.joined(separator: "; "))
        if MySQLServerAccess.of(context.connection).refusal(.variables) != nil {
            check("mysql admin: …which an account that can’t change global settings isn’t offered, the tab saying why",
                  logs.turnOnRefusal != nil && logs.turnOnRefusal == logs.editRefusal(.variables))
        }
    }

    /// The slow query log, off as MySQL installs it: Server Logs says so and offers Turn On…, which shows SET PERSIST for
    /// log_output (TABLE added) and slow_query_log; a full administrator applies it, after which the log is read from its
    /// table, a slow statement in it; then Turn Off… turns it off again (SET PERSIST slow_query_log = OFF). The checks put
    /// the settings back after.
    private static func checkMySQLAdminSlowLogTurnedOn(_ context: MySQLServerAdminTestContext, logs: MySQLServerLogsModel, marker: String) async {
        let offer = logs.turnOnChange?.statements ?? []
        check("mysql admin: the slow query log, off as MySQL installs it, says so and offers Turn On…, shown as SET PERSIST of log_output and slow_query_log",
              logs.unavailableReason != nil && offer.count == 2 && offer.first?.hasPrefix("\(mySQLSetPersist) log_output") == true && offer.first?.contains("TABLE") == true
                  && offer.last?.hasPrefix("\(mySQLSetPersist) slow_query_log") == true,
              (logs.unavailableReason ?? "readable") + " · " + offer.joined(separator: "; "))
        guard context.facts.mayChangeSettings, logs.turnOnRefusal == nil else {
            print("SELFTEST NOTE the slow query log stays off: \(logs.turnOnRefusal ?? "its settings were saved with SET PERSIST before")")
            return
        }
        logs.turnOn()
        guard let review = MySQLServerChangeReview.shown else {
            check("mysql admin: Turn On… shows the change before it’s made", false)
            return
        }
        check("mysql admin: Turn On… shows the change before it’s made", review.change.statements == offer && review.canApply && review.actionTitle == "Turn On",
              review.change.statements.joined(separator: "; "))
        let applied = await review.run()
        let on = await waitFor(10) { logs.unavailableReason == nil && logs.notice?.text.contains("is on") == true }
        check("mysql admin: …and makes it: the slow query log is on, read from its table", applied && on,
              review.runner.problem ?? logs.unavailableReason ?? logs.notice?.text ?? "")
        // A statement slower than its session's long_query_time, on a connection of the checks' own.
        if let own = try? await ownConnection(context.session) {
            _ = try? await own.connection.execute("SET SESSION long_query_time = 1")
            _ = try? await own.connection.execute("SELECT SLEEP(1.2) AS \(marker)")
            await own.connection.close()
        }
        var logged = false
        for _ in 0..<20 where !logged {
            await logs.load()
            logged = logs.slowEntries.contains { $0.sql.contains(marker) && $0.queryTime >= 1 }
            if !logged { try? await Task.sleep(for: .milliseconds(500)) }
        }
        check("mysql admin: …and the statement that took too long is in it", logged, logs.problem ?? "\(logs.slowEntries.count) entries")
    }

    /// Turn Off… for the slow query log while it's on (the checks turned it on, or the server was set up so): shown first
    /// as SET PERSIST slow_query_log = OFF; where the checks may change settings, a full administrator applies it, after
    /// which the log is off and Turn On… is offered again. The area's cleanup puts the server back as it was.
    private static func checkMySQLAdminSlowLogTurnedOff(_ context: MySQLServerAdminTestContext, logs: MySQLServerLogsModel) async {
        guard logs.log == .slow, logs.settings?.slowLogIsOn == true else { return }
        let offer = logs.turnOffChange?.statements ?? []
        check("mysql admin: the slow query log, on, offers Turn Off…, shown as SET PERSIST slow_query_log = OFF",
              offer == ["\(mySQLSetPersist) slow_query_log = OFF"], offer.joined(separator: "; "))
        guard context.facts.mayChangeSettings, logs.turnOnRefusal == nil else {
            print("SELFTEST NOTE the slow query log stays on: \(logs.turnOnRefusal ?? "the checks don’t change settings this account can’t, or that were saved before")")
            return
        }
        logs.turnOff()
        guard let review = MySQLServerChangeReview.shown else {
            check("mysql admin: Turn Off… shows the change before it’s made", false)
            return
        }
        check("mysql admin: Turn Off… shows the change before it’s made", review.change.statements == offer && review.canApply && review.actionTitle == "Turn Off",
              review.change.statements.joined(separator: "; "))
        let applied = await review.run()
        let off = await waitFor(10) { logs.notice?.text == "The slow query log is off." && logs.settings?.slowLogIsOn == false }
        check("mysql admin: …and makes it: the slow query log is off, and Turn On… is offered again",
              applied && off && logs.turnOffChange == nil && logs.turnOnChange != nil, review.runner.problem ?? logs.notice?.text ?? "the log is still on")
    }

    // MARK: Accounts and privileges

    private static func checkMySQLAdminAccounts(_ context: MySQLServerAdminTestContext) async {
        typealias M = MySQLWindowController
        let (connection, user, role, database) = (context.connection, context.user, context.role, context.database)
        context.send(#selector(M.showSecurity(_:)))
        guard let accounts = context.front(MySQLAccountsModel.self) else {
            check("mysql admin: Accounts and Roles opens in a tab of its own", false)
            return
        }
        await accounts.load()
        // A server set up like Aurora has its master user's role too.
        let auroraRole = accounts.accounts.first { $0.name.user == "rds_superuser_role" }
        // MariaDB's own account is mariadb.sys.
        let ownAccount = runsMariaDB ? "mariadb.sys" : "mysql.sys"
        check("mysql admin: Accounts and Roles lists the users and roles", accounts.accounts.contains { $0.name.user == "admin" && !$0.isRole }
              && auroraRole?.isRole != false && accounts.accounts.contains { $0.name.user == ownAccount }, accounts.problem ?? "")
        if let reserved = accounts.accounts.first(where: { $0.name.user == ownAccount }) {
            accounts.selection = reserved.id
            check("mysql admin: MySQL’s own accounts are marked and can’t be changed",
                  reserved.reservation == (runsMariaDB ? .mariaDB : .mysql) && accounts.selectedRefusal != nil)
        }
        let opened = context.controller.openAccountsNode(RelationalExplorerNode(id: "users/user:admin.%25", kind: "user", title: "admin", symbol: "person",
                                                                               values: ["user": "admin", "host": "%"]), connection: connection)
        check("mysql admin: the explorer’s user node opens Accounts and Roles on that user", opened && accounts.selected?.name.user == "admin")
        _ = context.controller.openAccountsNode(RelationalExplorerNode(id: "roles", kind: "roles", title: "Roles", symbol: "person.2"), connection: connection)
        check("mysql admin: …and the Roles folder shows the roles alone", accounts.filter == .roles && accounts.shown.allSatisfy(\.isRole))
        accounts.filter = .all

        // A new user.
        accounts.newAccount(role: false)
        guard let sheet = MySQLAccountSheetState.shown else {
            check("mysql admin: New User… opens the account sheet", false)
            return
        }
        // Only the sign-in plug-ins the server has: mysql_native_password is off on MySQL 8.4 and gone from MySQL 9.
        let active = Set(((try? await context.session.query(
            "SELECT PLUGIN_NAME FROM information_schema.PLUGINS WHERE PLUGIN_TYPE = 'AUTHENTICATION' AND PLUGIN_STATUS = 'ACTIVE'", in: ""))?.rows ?? [])
            .compactMap { $0.first ?? nil })
        let offered = sheet.pluginChoices.filter(\.usesPassword).map(\.pluginName)
        check("mysql admin: New User… offers only the sign-in plug-ins the server has", !offered.isEmpty && offered.allSatisfy(active.contains),
              "offers \(offered.joined(separator: ", ")); the server has \(active.sorted().joined(separator: ", "))")
        if !active.contains("mysql_native_password") {
            // The menu doesn't offer it, and a draft set to it anyway is refused before anything is sent.
            let before = sheet.plugin
            sheet.plugin = .native
            let refusal = sheet.problems.first { $0.contains("mysql_native_password") }
            check("mysql admin: …and refuses mysql_native_password, which the server doesn’t load, saying what to choose instead",
                  refusal?.contains("caching_sha2_password") == true && !sheet.canApply, sheet.problems.joined(separator: " "))
            sheet.plugin = before
        }
        let password = "Pug'gle\\Pass-\(user.user.suffix(4))"
        sheet.draft.name = user
        sheet.password = password
        sheet.showsPassword = true
        check("mysql admin: the account sheet shows CREATE USER with the password hidden, and copies it with the password",
              sheet.change.statements.first?.hasPrefix("CREATE USER") == true && !sheet.change.redactedScript.contains("Pass-")
                  && sheet.change.script.contains("Pass-") && sheet.problems.isEmpty && sheet.canApply, sheet.problems.joined(separator: " "))
        let made = await sheet.apply()
        let listed = await waitFor(10) { accounts.accounts.contains { $0.name == user } && accounts.selected?.name == user }
        check("mysql admin: …and makes the user, read back and selected", made && listed, sheet.runner.problem ?? "")
        // The password works.
        let signsIn = await MySQLServerAdminTestContext.signsIn(user: user.user, password: password, like: connection)
        check("mysql admin: …which signs in with its password, quotes and backslashes included", signsIn)

        // A role, given to the user as a default role.
        accounts.newAccount(role: true)
        if let roleSheet = MySQLAccountSheetState.shown {
            roleSheet.draft.name = role
            check("mysql admin: New Role… shows CREATE ROLE", roleSheet.change.statements.first?.hasPrefix("CREATE ROLE") == true)
            _ = await roleSheet.apply()
        }
        _ = await waitFor(10) { accounts.accounts.contains { $0.name == role && $0.isRole } }
        _ = await waitFor(10) { accounts.hasLoaded && !accounts.isLoading }
        accounts.select(user)
        accounts.editSelected()
        var editOutcome = "no sheet"
        // Only ever the checks’ own accounts: anything else would change the shared server’s.
        if let edit = MySQLAccountSheetState.shown, edit.existing?.name == user {
            edit.setDefault(role, true)
            edit.draft.limits.queriesPerHour = 500
            let statements = edit.change.statements
            check("mysql admin: editing grants the role, sets it as a default, and changes only the limit",
                  statements.contains { $0.hasPrefix("GRANT") && $0.contains(role.user) } && statements.contains { $0.hasPrefix("SET DEFAULT ROLE") }
                      && statements.contains { $0.hasPrefix("ALTER USER") && $0.contains("MAX_QUERIES_PER_HOUR 500") && !$0.contains("IDENTIFIED") },
                  statements.joined(separator: "; "))
            let applied = await edit.apply()
            editOutcome = applied ? "applied" : "not applied: " + (edit.runner.problem ?? edit.problems.joined(separator: " ")) + (edit.change.refusal ?? "")
        }
        MySQLAccountSheetState.shown?.close()
        let edited = await waitFor(10) {
            accounts.accounts.first { $0.name == user }.map { $0.roles.contains { $0.role == role } && $0.defaultRoles == [role] && $0.limits.queriesPerHour == 500 } ?? false
        }
        let readBack = accounts.accounts.first { $0.name == user }
        check("mysql admin: …read back as the server has it", edited,
              "\(editOutcome); roles \(readBack?.roles.map(\.role.description) ?? []), defaults \(readBack?.defaultRoles.map(\.description) ?? []), limit \(readBack?.limits.queriesPerHour ?? -1)")

        // Lock and unlock.
        _ = await waitFor(10) { accounts.hasLoaded && !accounts.isLoading }
        accounts.select(user)
        accounts.toggleLock()
        if let review = MySQLServerChangeReview.shown, review.change.statements.allSatisfy({ $0.contains(user.user) }) {
            check("mysql admin: Lock… shows ALTER USER … ACCOUNT LOCK", review.change.statements.first?.contains("ACCOUNT LOCK") == true)
            _ = await review.run()
        }
        MySQLServerChangeReview.shown?.close()
        let locked = await waitFor(10) { accounts.accounts.first { $0.name == user }?.isLocked == true }
        _ = await waitFor(10) { accounts.hasLoaded && !accounts.isLoading }
        accounts.select(user)
        accounts.toggleLock()
        if let review = MySQLServerChangeReview.shown, review.change.statements.allSatisfy({ $0.contains(user.user) }) { _ = await review.run() }
        MySQLServerChangeReview.shown?.close()
        let unlocked = await waitFor(10) { accounts.accounts.first { $0.name == user }?.isLocked == false }
        check("mysql admin: …which locks the account, and Unlock… unlocks it", locked && unlocked)

        // Privileges at the database, table and column levels.
        accounts.select(user)
        accounts.editPrivileges(focus: .database(exactly: database, partialRevokes: false))
        let editorShown = await waitFor(10) { MySQLGrantEditorState.shown != nil }
        if editorShown, let editor = MySQLGrantEditorState.shown, editor.grantee == user, let index = editor.selectedIndex {
            check("mysql admin: the Privileges sheet’s Add a level starts on the database the sheet is about, MySQL’s own databases last in its menu",
                  editor.newDatabase == database && MySQLGrantEditorState.databaseChoices(of: connection).last == "sys", editor.newDatabase)
            editor.levels[index].privileges = ["SELECT", "INSERT"]
            editor.newKind = .table
            editor.newDatabase = database
            _ = await waitFor(10) { editor.nameChoices.contains("t") }
            editor.newName = "t"
            editor.addLevel()
            if let table = editor.selectedIndex { editor.levels[table].privileges = ["UPDATE"] }
            editor.newKind = .column
            _ = await waitFor(10) { editor.columnChoices.contains("qty") }
            editor.newColumn = "qty"
            editor.addLevel()
            if let column = editor.selectedIndex { editor.levels[column].privileges = ["SELECT"] }
            let statements = editor.change.statements
            check("mysql admin: the Privileges sheet shows GRANT at the database, table and column levels",
                  statements.contains { $0.hasPrefix("GRANT") && ($0.contains("`\(database.replacingOccurrences(of: "_", with: "\\_"))`.*") || $0.contains("`\(database)`.*")) }
                      && statements.contains { $0.contains("UPDATE") && $0.contains("`t`") } && statements.contains { $0.contains("SELECT (`qty`)") }
                      && editor.problems.isEmpty && editor.canApply, statements.joined(separator: "; "))
            _ = await editor.apply()
        } else {
            check("mysql admin: the Privileges sheet shows GRANT at the database, table and column levels", false)
        }
        MySQLGrantEditorState.shown?.close()
        let granted = await waitFor(10) {
            accounts.pane == .privileges && Set(accounts.grants.map(\.level.kind)).isSuperset(of: [.database, .table, .column])
        }
        check("mysql admin: …and the account’s privileges read back at each level", granted, accounts.grantsProblem ?? "\(accounts.grants.count) grants")

        // The database's Privileges tab.
        context.selectDatabase()
        context.send(#selector(M.showPrivileges(_:)))
        if let privileges = context.front(MySQLDatabasePrivilegesModel.self) {
            await privileges.load()
            check("mysql admin: the database’s Privileges tab lists the user’s grants there", privileges.database == database
                  && privileges.grants.filter { $0.grantee == user }.count >= 3, privileges.problem ?? "\(privileges.grants.count) grants")
        } else {
            check("mysql admin: the database’s Privileges tab lists the user’s grants there", false)
        }
        context.selectConnection()
        context.send(#selector(M.showSecurity(_:)))

        // Taking a level back, SHOW GRANTS, and dropping.
        accounts.select(user)
        accounts.editPrivileges(focus: .database(exactly: database, partialRevokes: false))
        if await waitFor(10, { MySQLGrantEditorState.shown != nil }), let editor = MySQLGrantEditorState.shown {
            editor.selection = .table(database: database, table: "t")
            editor.removeSelected()
            check("mysql admin: removing a level shows REVOKE", editor.change.statements.contains { $0.hasPrefix("REVOKE") && $0.contains("`t`") },
                  editor.change.statements.joined(separator: "; "))
            editor.close()
        } else {
            check("mysql admin: removing a level shows REVOKE", false, "no Privileges sheet")
        }
        accounts.pane = .grants
        let shownGrants = await waitFor(10) { accounts.grantsText.contains { $0.contains("GRANT") && $0.contains(role.user) } }
        check("mysql admin: SHOW GRANTS shows what the account can do with its roles", shownGrants, accounts.grantsProblem ?? accounts.grantsText.joined(separator: "; "))
        accounts.pane = .overview
        for name in [user, role] {
            _ = await waitFor(10) { accounts.hasLoaded && !accounts.isLoading }
            accounts.select(name)
            accounts.dropSelected()
            if let review = MySQLServerChangeReview.shown, review.change.statements.allSatisfy({ $0.contains(name.user) }) {
                check("mysql admin: Drop… shows \(name == user ? "DROP USER" : "DROP ROLE") first",
                      review.change.statements.first?.hasPrefix(name == user ? "DROP USER" : "DROP ROLE") == true && review.isDestructive,
                      review.change.statements.joined())
                _ = await review.run()
            }
        }
        let dropped = await waitFor(10) { !accounts.accounts.contains { $0.name == user || $0.name == role } }
        check("mysql admin: …and the user and the role are gone", dropped)
    }

    // MARK: Accounts partly made, and the account signed in

    private static func halfMadeUser(_ suffix: String) -> MySQLAccountName { MySQLAccountName(user: "puggledb_t_half_\(suffix)") }
    private static func goneRole(_ suffix: String) -> MySQLAccountName { MySQLAccountName(user: "puggledb_t_gone_\(suffix)", host: mySQLRoleHost) }
    private static func ownAccount(_ suffix: String) -> MySQLAccountName { MySQLAccountName(user: "puggledb_t_own_\(suffix)") }

    /// A new user whose role is dropped before the server is asked to grant it: the user is made and listed, its sheet
    /// becomes Edit… and applies only what's left; and a name that's taken is said to be.
    private static func checkMySQLAdminAccountsPartlyMade(_ context: MySQLServerAdminTestContext, suffix: String) async {
        typealias M = MySQLWindowController
        let half = halfMadeUser(suffix), gone = goneRole(suffix)
        try? await run("CREATE ROLE \(mySQLSQLName(gone))", context.session)
        context.selectConnection()
        context.send(#selector(M.showSecurity(_:)))
        guard let accounts = context.front(MySQLAccountsModel.self) else {
            check("mysql admin: Accounts and Roles opens for a user partly made", false)
            return
        }
        await accounts.load()
        accounts.newAccount(role: false)
        let sheet = MySQLAccountSheetState.shown
        let offered = sheet?.availableRoles.contains { $0.name == gone } == true
        sheet?.draft.name = half
        sheet?.generatePassword()
        sheet?.setRole(gone, true)
        try? await run("DROP ROLE \(mySQLSQLName(gone))", context.session)
        let whole = await sheet?.apply() ?? true
        let listed = await waitFor(10) { accounts.hasLoaded && !accounts.isLoading && accounts.selected?.name == half }
        check("mysql admin: a user made without a role the server refused to grant is listed, and its sheet becomes Edit…, with only the rest left to apply",
              offered && !whole && listed && sheet?.title == "Edit \(half)" && sheet?.password == ""
                  && sheet?.change.statements == ["GRANT \(mySQLSQLName(gone)) TO \(half.sqlName)"],
              "\(sheet?.title ?? "no sheet") · \(sheet?.change.redactedStatements.joined(separator: "; ") ?? "") · \(sheet?.runner.problem ?? "no problem")")
        sheet?.setRole(gone, false)
        // MariaDB's accounts have no comments: a limit finishes it there.
        if runsMariaDB { sheet?.draft.limits.queriesPerHour = 7 } else { sheet?.comment = "half made" }
        let finished = await sheet?.apply() ?? false
        let finishedListed = await waitFor(10) {
            accounts.accounts.first { $0.name == half }.map { runsMariaDB ? $0.limits.queriesPerHour == 7 : $0.comment == "half made" } ?? false
        }
        check("mysql admin: …and it’s finished from there", finished && finishedListed, sheet?.runner.problem ?? "")
        MySQLAccountSheetState.shown?.close()
        _ = await waitFor(10) { accounts.hasLoaded && !accounts.isLoading }
        accounts.newAccount(role: false)
        let taken = MySQLAccountSheetState.shown
        taken?.draft.name = half
        taken?.generatePassword()
        _ = await taken?.apply()
        check("mysql admin: a new user whose name is taken is told so, and stays New User",
              taken?.title == "New User" && taken?.runner.problem?.hasPrefix("The server already has a user or role named \(half).") == true,
              taken?.runner.problem ?? "no problem")
        taken?.close()
        try? await run("DROP USER IF EXISTS \(half.sqlName)", context.session)
    }

    /// The account PuggleDB is signed in as, on a connection of its own: its reviews warn of what they do to the connection;
    /// a new password is the window's and the connection's from then on; and once it's expired, new consoles say to connect
    /// again, as the warning does.
    private static func checkMySQLAdminOwnAccount(_ context: MySQLServerAdminTestContext, app: AppModel, suffix: String) async {
        let own = ownAccount(suffix), first = MySQLAccounts.generatePassword(), second = MySQLAccounts.generatePassword()
        let workspace = context.controller.workspace
        guard var profile = context.connection.mySQLProfile else { return }
        do {
            try await run("CREATE USER \(own.sqlName) IDENTIFIED BY '\(first)'", context.session)
            try await run("GRANT CREATE USER ON *.* TO \(own.sqlName)", context.session)
            try await run("GRANT SELECT ON mysql.* TO \(own.sqlName)", context.session)
        } catch {
            check("mysql admin: an account that may change itself is made", false, MySQLServerText.message(error))
            return
        }
        profile.id = MySQLProfile.ID(UUID())
        profile.name = "Pug Shop (own account)"
        profile.authentication = .password(user: own.user)
        profile.database = ""
        let saved = SavedConnection(mySQL: profile)
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: first))
        let connection = workspace.connect(saved)
        let connected = await waitFor(60) { connection.session != nil && connection.databases != nil }
        if connected, let session = connection.mySQLSession, let accounts = context.controller.openAccounts(on: connection) {
            await accounts.load()
            accounts.select(own)
            accounts.toggleLock()
            let warnings = MySQLServerChangeReview.shown?.change.warnings ?? []
            MySQLServerChangeReview.shown?.close()
            check("mysql admin: Lock… warns that the account is the one PuggleDB is signed in as", accounts.selected?.name == own && warnings.count == 1
                  && warnings[0].hasPrefix("You’re signed in as \(own): "), accounts.problem ?? warnings.joined(separator: " | "))
            accounts.editSelected()
            let sheet = MySQLAccountSheetState.shown
            sheet?.password = second
            sheet?.showsPassword = true
            let offered = sheet?.offersToKeepPassword ?? false
            let changed = await sheet?.apply() ?? false
            let problem = sheet?.runner.problem
            sheet?.close()
            let kept = (try? await app.library.secrets(for: saved.id))?.password == second
            let console = try? await session.openConnection(to: "")
            let answers = await (try? console?.query("SELECT 1"))?.rows == [["1"]]
            await console?.close()
            check("mysql admin: its new password is kept in the connection, and the window’s new consoles sign in with it",
                  offered && changed && kept && answers, problem ?? "offered \(offered), changed \(changed), kept \(kept), a new console \(answers)")
            _ = await waitFor(10) { accounts.hasLoaded && !accounts.isLoading }
            accounts.select(own)
            accounts.expirePassword()
            let expires = MySQLServerChangeReview.shown?.change.warnings ?? []
            _ = await MySQLServerChangeReview.shown?.run()
            MySQLServerChangeReview.shown?.close()
            var refusal = "a new console opened"
            do {
                await (try await session.openConnection(to: "")).close()
            } catch {
                refusal = OpenConnection.message(error)
            }
            check("mysql admin: once its password has expired, a new console says to disconnect and connect again, as the warning did",
                  expires.first?.contains("until you disconnect, connect again and choose a new one") == true && refusal.contains("Disconnect, then connect again to choose a new one"),
                  "\(expires.joined(separator: " | ")) / \(refusal)")
        } else {
            check("mysql admin: an account that may change itself connects", false, "\(connection.state)")
        }
        workspace.closeTabs { $0.connection === connection }
        workspace.disconnect(connection.id)
        await app.library.delete([saved.id])
        try? await run("DROP USER IF EXISTS \(own.sqlName)", context.session)
        context.selectConnection()
    }

    // MARK: Partial revokes

    /// An account with partial revokes (privileges it has on the whole server, taken back in some databases), where the
    /// account signed in may turn `partial_revokes` on, as a full administrator may: Accounts and Roles and SHOW GRANTS
    /// show the same ones; the Privileges sheet warns of a change that would drop one, and only of that; a grant on the
    /// database drops its own, as the sheet said, and the others stay. The account is dropped and the setting put back.
    private static func checkMySQLAdminPartialRevokes(_ context: MySQLServerAdminTestContext, account: MySQLAccountName) async {
        typealias M = MySQLWindowController
        let session = context.session
        let database = context.database
        guard context.facts.isFullAdministrator else { return }
        // On already: what a run that crashed here left (put right), or someone else's, which stays as it is.
        if context.facts.partialRevokesIsOn {
            await context.facts.restore(session)
            guard await !MySQLServerAdminFacts.read(session).partialRevokesIsOn else {
                print("SELFTEST NOTE partial_revokes is on, so partial revokes aren’t checked")
                return
            }
        }
        let expected = [MySQLPartialRevoke(account: account, database: "mysql", privileges: ["INSERT", "UPDATE"]),
                        MySQLPartialRevoke(account: account, database: database, privileges: ["SELECT"])]
        do {
            try await run("SET GLOBAL partial_revokes = ON", session)
            try await run("CREATE USER \(account.sqlName) IDENTIFIED BY '\(MySQLAccounts.generatePassword())' ACCOUNT LOCK", session)
            try await run("GRANT SELECT, INSERT, UPDATE ON *.* TO \(account.sqlName)", session)
            try await run("REVOKE INSERT, UPDATE ON mysql.* FROM \(account.sqlName)", session)
            try await run("REVOKE SELECT ON `\(database)`.* FROM \(account.sqlName)", session)
        } catch {
            check("mysql admin: an account with partial revokes is made", false, MySQLServerText.message(error))
            await context.facts.restore(session)
            return
        }
        context.selectConnection()
        context.send(#selector(M.showSecurity(_:)))
        guard let accounts = context.front(MySQLAccountsModel.self) else {
            check("mysql admin: Accounts and Roles opens for partial revokes", false)
            await context.facts.restore(session)
            return
        }
        accounts.filter = .all
        accounts.search = ""
        await accounts.load()
        accounts.select(account)
        check("mysql admin: an account’s partial revokes are read with it, by database", accounts.selected?.partialRevokes == expected,
              accounts.selected.map { MySQLPartialRevoke.words($0.partialRevokes) } ?? accounts.problem ?? "not listed")
        accounts.pane = .grants
        _ = await waitFor(10) { !accounts.grantsText.isEmpty }
        check("mysql admin: …and they’re the REVOKE statements SHOW GRANTS has", accounts.shownPartialRevokes == expected,
              accounts.grantsProblem ?? accounts.grantsText.joined(separator: "; "))
        context.selectDatabase()
        context.send(#selector(M.showPrivileges(_:)))
        if let privileges = context.front(MySQLDatabasePrivilegesModel.self) {
            await privileges.load()
            check("mysql admin: the database’s Privileges tab says whose partial revokes are there",
                  privileges.revokedHere == [expected[1]] && privileges.wholeServerNote.contains("the partial revokes of \(account)"), privileges.wholeServerNote)
        } else {
            check("mysql admin: the database’s Privileges tab says whose partial revokes are there", false)
        }
        context.selectConnection()
        context.send(#selector(M.showSecurity(_:)))
        accounts.select(account)
        accounts.editPrivileges()
        if await waitFor(10, { MySQLGrantEditorState.shown?.grantee == account }), let editor = MySQLGrantEditorState.shown,
           let server = editor.levels.firstIndex(where: { $0.level == .global }) {
            let note = editor.partialRevokeNote(for: .global) ?? "nothing"
            editor.levels[server].privileges.remove("UPDATE")
            let takenAway = editor.change.warnings
            editor.levels[server].privileges.insert("UPDATE")
            let unchanged = editor.change
            check("mysql admin: the Privileges sheet shows them, and warns that taking a privilege away on the whole server drops its partial revoke",
                  editor.revoked == expected && note.contains("without INSERT, UPDATE in mysql") && takenAway.count == 1
                      && takenAway.first?.hasPrefix("Taking UPDATE away on the whole server also drops its partial revoke in mysql") == true
                      && unchanged.isEmpty && unchanged.warnings.isEmpty,
                  note + " / " + takenAway.joined(separator: " | "))
            editor.newKind = .database
            editor.newIsPattern = false
            editor.newDatabase = database
            editor.addLevel()
            if let level = editor.selectedIndex { editor.levels[level].privileges = ["SELECT"] }
            let granted = editor.change
            check("mysql admin: …and that granting it on the database ends its partial revoke there",
                  granted.warnings == ["Granting SELECT on \(database) ends its partial revoke there: SELECT on the whole server covers \(database) again, "
                      + "and MySQL adds no grant on \(database) itself."] && editor.canApply,
                  granted.warnings.joined(separator: " | ") + " / " + granted.statements.joined(separator: "; "))
            let applied = await editor.apply()
            let dropped = await waitFor(10) { accounts.hasLoaded && !accounts.isLoading && accounts.accounts.first { $0.name == account }?.partialRevokes == [expected[0]] }
            let level = MySQLPrivilegeLevel.database(exactly: database, partialRevokes: true)
            let onDatabase = (try? await MySQLAccounts.grants(on: level, session: session)) ?? []
            check("mysql admin: …which it does, and MySQL keeps the others, with no grant on the database", applied && dropped
                  && !onDatabase.contains { $0.grantee == account },
                  editor.runner.problem ?? MySQLPartialRevoke.words(accounts.accounts.first { $0.name == account }?.partialRevokes ?? []))
        } else {
            check("mysql admin: the Privileges sheet shows them, and warns that taking a privilege away on the whole server drops its partial revoke", false)
        }
        MySQLGrantEditorState.shown?.close()
        accounts.pane = .overview
        await context.facts.restore(session)
        await accounts.load()
        let after = await MySQLServerAdminFacts.read(session)
        check("mysql admin: the account is gone, and partial_revokes is off again",
              accounts.problem == nil && !accounts.accounts.contains { $0.name == account } && !after.partialRevokesIsOn)
    }

    // MARK: Table Health and maintenance

    private static func checkMySQLAdminHealth(_ context: MySQLServerAdminTestContext) async {
        typealias M = MySQLWindowController
        context.selectDatabase()
        context.send(#selector(M.showTableHealth(_:)))
        guard let health = context.front(MySQLTableHealthModel.self) else {
            check("mysql admin: Table Health opens in a tab of its own", false)
            return
        }
        health.fresh = true
        await health.load()
        check("mysql admin: Table Health lists the tables’ sizes", health.database == context.database
              && Set(health.sizes.map(\.table)).isSuperset(of: ["t", "nokey"]), health.problem ?? "")
        health.pane = .keys
        await health.load()
        check("mysql admin: …the tables without a primary key", health.withoutKey.map(\.table) == ["nokey"], health.problem ?? "")
        health.pane = .autoIncrement
        await health.load()
        check("mysql admin: …the auto-increment headroom", health.autoIncrement.contains { $0.table == "t" && $0.column == "id" && $0.nextValue >= 4 },
              health.problem ?? "")
        health.pane = .indexes
        await health.load()
        let redundant = health.redundant.first { $0.table == "t" && $0.index == "idx_name" }
        check("mysql admin: …and the indexes another one covers", redundant?.dominantIndex == "idx_name_qty", health.indexProblem ?? health.problem ?? "")
        if let redundant {
            health.selectedIndex = "redundant/" + redundant.id
            health.dropSelectedIndex()
            if let review = MySQLServerChangeReview.shown {
                check("mysql admin: Drop Index… shows the statement first", review.change.statements.first?.contains("DROP INDEX `idx_name`") == true,
                      review.change.statements.joined())
                _ = await review.run()
                let gone = await waitFor(10) { !health.redundant.contains { $0.index == "idx_name" } && health.loaded.contains(.indexes) }
                check("mysql admin: …and drops it", gone, review.runner.problem ?? "")
            } else {
                check("mysql admin: Drop Index… shows the statement first", false, "no review")
            }
        }
        health.pane = .sizes
        await health.load()
        health.selectedTables = Set(health.sizes.filter { $0.table == "t" }.map(\.id))
        health.maintain(.analyze)
        guard let maintenance = MySQLMaintenanceState.shown else {
            check("mysql admin: Analyze… opens the maintenance sheet", false)
            return
        }
        check("mysql admin: the maintenance sheet shows the statement", maintenance.statement == "ANALYZE TABLE `\(context.database)`.`t`", maintenance.statement)
        await maintenance.run()
        check("mysql admin: …and Analyze reports each table", maintenance.results?.contains { $0.text == "OK" } == true, maintenance.problem ?? "")
        maintenance.analyzeKind = .updateHistograms
        let listed = await waitFor(10) { maintenance.columns?.contains("qty") == true }
        maintenance.histogramColumns = ["qty"]
        maintenance.buckets = "16"
        // MariaDB's histograms are part of its engine-independent statistics, their size set for the one statement.
        let analyzeQty = "ANALYZE TABLE `\(context.database)`.`t` PERSISTENT FOR COLUMNS (`qty`) INDEXES ()"
        let collected = "Engine-independent statistics collected"
        check("mysql admin: Analyze makes a column’s histogram, with its buckets, showing the statement first",
              listed && maintenance.statement == (runsMariaDB ? "SET STATEMENT histogram_size = 16 FOR " + analyzeQty
                                                     : "ANALYZE TABLE `\(context.database)`.`t` UPDATE HISTOGRAM ON `qty` WITH 16 BUCKETS"), maintenance.statement)
        await maintenance.run()
        let made = maintenance.results?.contains { $0.text.contains(runsMariaDB ? collected : "Histogram statistics created") } == true
        let madeText = maintenance.problem ?? maintenance.results?.map(\.text).joined(separator: " | ") ?? ""
        maintenance.analyzeKind = .dropHistograms
        let dropStatement = maintenance.statement
        await maintenance.run()
        let dropped = maintenance.results?.contains { $0.text.contains(runsMariaDB ? collected : "Histogram statistics removed") } == true
        check("mysql admin: …and the server makes it, then drops it with DROP HISTOGRAM",
              made && dropped && dropStatement == (runsMariaDB ? "SET STATEMENT histogram_size = 0 FOR " + analyzeQty
                                                       : "ANALYZE TABLE `\(context.database)`.`t` DROP HISTOGRAM ON `qty`"),
              madeText + " / " + (maintenance.problem ?? maintenance.results?.map(\.text).joined(separator: " | ") ?? ""))
        maintenance.analyzeKind = .keys
        maintenance.operation = .check
        await maintenance.run()
        check("mysql admin: Check reports each table", maintenance.results?.contains { $0.text == "OK" } == true, maintenance.problem ?? "")
        maintenance.operation = .checksum
        await maintenance.run()
        check("mysql admin: Checksum gives each table’s checksum", maintenance.results?.first?.checksum != nil, maintenance.problem ?? "")
        maintenance.close()
        context.selectConnection()
    }

    // MARK: Database Properties and Replication

    private static func checkMySQLAdminDatabaseAndReplication(_ context: MySQLServerAdminTestContext) async {
        typealias M = MySQLWindowController
        context.selectDatabase()
        context.send(#selector(M.showDatabaseProperties(_:)))
        if let properties = context.front(MySQLDatabasePropertiesModel.self) {
            await properties.load()
            check("mysql admin: Database Properties reads the defaults and contents", properties.facts?.characterSet == "utf8mb4" && properties.facts?.tables == 2,
                  properties.problem ?? "\(String(describing: properties.facts))")
            properties.collation = "utf8mb4_bin"
            check("mysql admin: …shows ALTER DATABASE for what changed",
                  properties.change.statements == ["ALTER DATABASE \((context.connection.dialect ?? MySQLDialect(server: nil)).quoteIdentifier(context.database)) COLLATE utf8mb4_bin"], properties.change.statements.joined())
            properties.apply()
            if let review = MySQLServerChangeReview.shown {
                _ = await review.run()
                let read = await waitFor(10) { properties.facts?.collation == "utf8mb4_bin" }
                check("mysql admin: …and reads the new collation back", read, review.runner.problem ?? "")
            } else {
                check("mysql admin: …and reads the new collation back", false, "no review")
            }
        } else {
            check("mysql admin: Database Properties reads the defaults and contents", false)
        }
        context.selectConnection()
        context.send(#selector(M.showReplication(_:)))
        let name = context.facts.logBin ? "mysql admin: Replication shows the binary log, on as MySQL installs it: its format, the file being written and the files kept"
            : "mysql admin: Replication shows only what applies: nothing, with no binary log and no source"
        if let replication = context.front(MySQLReplicationModel.self) {
            await replication.load()
            if context.facts.logBin {
                let current = replication.status?.currentFile
                check(name, replication.problem == nil && replication.status?.isOn == true && replication.status?.format != nil && current != nil
                          && replication.files.contains { $0.name == current } && replication.channels.isEmpty && replication.auroraSettings.isEmpty,
                      replication.problem ?? replication.filesProblem ?? "\(current ?? "no file") · \(replication.files.count) files")
            } else {
                check(name, replication.hasLoaded && replication.problem == nil && !replication.hasAnything && replication.channels.isEmpty, replication.problem ?? "")
            }
        } else {
            check(name, false)
        }
    }
}

/// How the test server is set up, read from it before the checks, so they expect what it does, and what the server-wide
/// settings the checks change were, so they go back to them: a fresh MySQL install keeps a binary log, lets `admin` (a
/// full administrator) change global settings, and has the slow log off; a server set up like Amazon Aurora has no
/// binary log, a master user without SUPER, and its slow log written to a table.
struct MySQLServerAdminFacts {
    /// The global setting a full administrator's checks change and put back: nothing in the checks depends on it.
    static let harmlessSetting = "max_connect_errors"
    /// What the names of accounts with partial revokes start with.
    static let partialRevokesUserPrefix = "puggledb_t_part_"

    /// `@@log_bin`: the binary log is on.
    var logBin = false
    /// The account may change global settings (SYSTEM_VARIABLES_ADMIN, which SHOW GRANTS lists for a full
    /// administrator).
    var isFullAdministrator = false
    /// `@@log_output`, `@@slow_query_log` and `@@general_log` as they were.
    var logOutput = "FILE"
    var slowLogIsOn = false
    var generalLogIsOn = false
    /// `max_connect_errors` as it was.
    var harmlessValue: String?
    /// `@@partial_revokes` as it was.
    var partialRevokesIsOn = false
    /// The settings SET PERSIST had saved before the checks (`performance_schema.persisted_variables`), which they leave.
    var persistedBefore: Set<String> = []
    /// The settings were read (rather than left at what's above because they couldn't be).
    var isRead = false

    /// The settings the checks change and may save.
    private static let changedSettings = [harmlessSetting, "slow_query_log", "general_log", "log_output"]

    /// The slow log is on and written to a table, where PuggleDB reads it.
    var slowLogIsReadable: Bool { slowLogIsOn && logOutput.uppercased().contains("TABLE") }

    /// Whether the checks may change the settings they change (and put back): the account can, and none of them was
    /// saved with SET PERSIST before, which putting them back would lose.
    var mayChangeSettings: Bool {
        isFullAdministrator && persistedBefore.isDisjoint(with: Self.changedSettings)
    }

    /// The setup in a few words, for the run's log.
    var summary: String {
        "binary log \(logBin ? "on" : "off"), \(isFullAdministrator ? "a full administrator" : "an account that can’t change global settings"), "
            + "slow log \(slowLogIsOn ? "on" : "off") with log_output \(logOutput)"
    }

    /// Reads the server's setup on its pooled connections.
    static func read(_ session: any MySQLSession) async -> MySQLServerAdminFacts {
        var facts = MySQLServerAdminFacts()
        // MariaDB has no partial revokes, and its slow log's switch has a session value as well as the global one.
        let sql = SelfTest.runsMariaDB
            ? "SELECT @@log_bin, @@GLOBAL.log_output, @@GLOBAL.slow_query_log, @@GLOBAL.general_log, @@GLOBAL.\(harmlessSetting), 0"
            : "SELECT @@log_bin, @@log_output, @@slow_query_log, @@general_log, @@GLOBAL.\(harmlessSetting), @@GLOBAL.partial_revokes"
        let row = (try? await session.query(sql, in: ""))?.rows.first
        func flag(_ index: Int) -> Bool { (row?[index] ?? nil).map { ["1", "ON"].contains($0.uppercased()) } ?? false }
        facts.logBin = flag(0)
        facts.logOutput = (row?[1] ?? nil) ?? "FILE"
        facts.slowLogIsOn = flag(2)
        facts.generalLogIsOn = flag(3)
        facts.harmlessValue = row?[4] ?? nil
        facts.partialRevokesIsOn = flag(5)
        facts.isRead = row != nil
        let persisted = try? await session.query("SELECT VARIABLE_NAME FROM performance_schema.persisted_variables", in: "")
        facts.persistedBefore = Set(persisted?.rows.compactMap { ($0.first ?? nil)?.lowercased() } ?? [])
        let grants = (try? await session.query("SHOW GRANTS", in: ""))?.rows.compactMap { $0.first ?? nil } ?? []
        // MariaDB has no SYSTEM_VARIABLES_ADMIN: SUPER, which ALL PRIVILEGES holds, changes its global settings.
        facts.isFullAdministrator = SelfTest.runsMariaDB
            ? grants.contains { $0.hasPrefix("GRANT ALL PRIVILEGES ON *.*") || $0.contains("SUPER") }
            : grants.contains { $0.contains("SYSTEM_VARIABLES_ADMIN") }
        return facts
    }

    /// What isn't as `before` had it, of what the checks change: each setting whose value differs, and each saved for the
    /// next start (or no longer).
    func differences(from before: MySQLServerAdminFacts) -> [String] {
        func onOff(_ isOn: Bool) -> String { isOn ? "ON" : "OFF" }
        let values = [(Self.harmlessSetting, harmlessValue ?? "unknown", before.harmlessValue ?? "unknown"),
                      ("slow_query_log", onOff(slowLogIsOn), onOff(before.slowLogIsOn)), ("general_log", onOff(generalLogIsOn), onOff(before.generalLogIsOn)),
                      ("log_output", logOutput.uppercased(), before.logOutput.uppercased()),
                      ("partial_revokes", onOff(partialRevokesIsOn), onOff(before.partialRevokesIsOn))]
        let saved = Self.changedSettings.filter { persistedBefore.contains($0) != before.persistedBefore.contains($0) }
        return values.filter { $0.1 != $0.2 }.map { "\($0.0) is \($0.1), was \($0.2)" }
            + saved.map { persistedBefore.contains($0) ? "\($0) is saved for the next start" : "\($0) isn’t saved for the next start any more" }
    }

    /// Puts back what a full administrator's checks may have changed: the harmless setting, the slow and general logs'
    /// switches and output, and `partial_revokes` (which MySQL turns off only once the checks' accounts with partial revokes
    /// are gone), each only where it differs now, and forgets what the checks saved for the next start.
    func restore(_ session: any MySQLSession) async {
        guard isFullAdministrator else { return }
        let now = await Self.read(session)
        var statements: [String] = []
        if let value = harmlessValue, now.harmlessValue != value { statements.append("SET GLOBAL \(Self.harmlessSetting) = \(value)") }
        if now.slowLogIsOn != slowLogIsOn { statements.append("SET GLOBAL slow_query_log = \(slowLogIsOn ? "ON" : "OFF")") }
        if now.generalLogIsOn != generalLogIsOn { statements.append("SET GLOBAL general_log = \(generalLogIsOn ? "ON" : "OFF")") }
        if now.logOutput.uppercased() != logOutput.uppercased() { statements.append("SET GLOBAL log_output = '\(logOutput)'") }
        if now.partialRevokesIsOn {
            let ours = ((try? await MySQLAccounts.accounts(session: session)) ?? []).filter { $0.name.user.hasPrefix(Self.partialRevokesUserPrefix) }
            if !partialRevokesIsOn || !ours.isEmpty {
                statements += ours.map { "DROP USER IF EXISTS \($0.name.sqlName)" }
                statements.append("SET GLOBAL partial_revokes = OFF")
            }
        }
        for name in Self.changedSettings where now.persistedBefore.contains(name) && !persistedBefore.contains(name) {
            statements.append("RESET PERSIST IF EXISTS \(name)")
        }
        for statement in statements {
            do {
                _ = try await session.execute(statement, in: "")
            } catch {
                print("SELFTEST NOTE couldn’t put a setting back (\(statement)): \(OpenConnection.message(error))")
            }
        }
    }
}

/// What the area's live checks share: the window, the connection and its session, the scratch database and the
/// accounts they make, and ways to select things in the explorer and send commands as the menu bar does.
@MainActor
struct MySQLServerAdminTestContext {
    let controller: MySQLWindowController
    let connection: RelationalOpenConnection
    let session: any MySQLSession
    let window: NSWindow
    let database: String
    let user: MySQLAccountName
    let role: MySQLAccountName
    /// How the server is set up.
    let facts: MySQLServerAdminFacts

    /// The scratch table the checks maintain.
    var table: RelationalObjectRef { RelationalObjectRef(database: database, schema: "", name: "t") }

    /// Sends a menu command up the window's own chain, as the menu bar does.
    func send(_ action: Selector) {
        _ = (window.firstResponder ?? window).tryToPerform(action, with: nil)
    }

    /// The selected tab's model, as the tool it should be.
    func front<Model>(_ type: Model.Type) -> Model? {
        controller.workspace.selectedTab?.model as? Model
    }

    func selectConnection() {
        controller.workspace.treeSelection = .connection(connection.id)
    }

    func selectDatabase() {
        controller.workspace.treeSelection = .node(connection.id, controller.databaseNode(named: database, in: connection))
    }

    func selectTable() {
        let node = RelationalExplorerNode(id: "databases/database:\(database)/tables/table:t", kind: "table", title: "t", symbol: "tablecells",
                                          database: database, object: table)
        controller.workspace.treeSelection = .node(connection.id, node)
    }

    /// A session of its own, signed in as the connection's account: another program's, as far as the window knows, so its
    /// connections are ones the window may stop.
    static func anotherSession(like connection: RelationalOpenConnection) async -> (any MySQLSession)? {
        guard let profile = connection.mySQLProfile, let password = DebugLaunchOptions.rawArgument("DBMySQLPassword") else { return nil }
        return try? await AppModel.liveMySQLConnector().connect(profile, secrets: ConnectionSecrets(password: password))
    }

    /// Whether an account signs in with a password, on a connection of its own made like the window's.
    static func signsIn(user: String, password: String, like connection: RelationalOpenConnection) async -> Bool {
        guard var profile = connection.mySQLProfile else { return false }
        profile.authentication = .password(user: user)
        profile.database = ""
        do {
            let session = try await AppModel.liveMySQLConnector().connect(profile, secrets: ConnectionSecrets(password: password))
            let ok = (try? await session.execute("SELECT 1", in: "")) != nil
            await session.disconnect()
            return ok
        } catch {
            return false
        }
    }
}
#endif
