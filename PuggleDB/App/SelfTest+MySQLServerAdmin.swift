#if DEBUG
import AppKit
import PuggleDBKit

/// The Admin area's self-test checks in a MySQL window: the administration tools against a real server (accounts,
/// status, processes, variables, InnoDB, locks, top queries, logs, maintenance). Check names start "mysql admin: ".
/// Make only objects named `puggledb_t_…` (in a scratch database of that name), and remove them; leave the window as it
/// was found (tabs closed, the explorer's selection back on the connection).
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
                  && MySQLServerChangeRunner.redacted(create).allSatisfy { !$0.contains("Pass-1") }, create.redactedScript)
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
        check("mysql admin: a database pattern matches as GRANT reads it",
              MySQLDatabasePrivilegesModel.like("pugshop", pattern: "pug%") && MySQLDatabasePrivilegesModel.like("pug_hop", pattern: "pug\\_hop")
                  && !MySQLDatabasePrivilegesModel.like("pugXhop", pattern: "pug\\_hop") && MySQLDatabasePrivilegesModel.like("pugshop", pattern: "pug_hop"))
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
        let role = MySQLAccountName(user: "puggledb_t_role_\(suffix)")
        workspace.treeSelection = .connection(connection.id)
        do {
            try await run("CREATE DATABASE `\(database)`", session)
            try await run("CREATE TABLE t (id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(40), qty INT, KEY idx_name (name), KEY idx_name_qty (name, qty))",
                          session, in: database)
            try await run("INSERT INTO t (name, qty) VALUES ('a', 1), ('b', 2), ('c', 3)", session, in: database)
            try await run("CREATE TABLE nokey (a INT, b INT)", session, in: database)
            await connection.refreshDatabases()
            check("mysql admin: the scratch database is made", connection.database(database) != nil)
            let context = MySQLServerAdminTestContext(controller: controller, connection: connection, session: session, window: nsWindow, database: database,
                                                      user: user, role: role)
            await checkMySQLAdminCommands(context)
            await checkMySQLAdminStatus(context)
            await checkMySQLAdminProcesses(context)
            await checkMySQLAdminLocks(context)
            await checkMySQLAdminVariables(context)
            await checkMySQLAdminTopQueriesAndLogs(context, suffix: suffix)
            await checkMySQLAdminAccounts(context)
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
        try? await run("DROP USER IF EXISTS \(user.sqlName)", session)
        try? await run("DROP ROLE IF EXISTS \(role.sqlName)", session)
        try? await run("DROP DATABASE IF EXISTS `\(database)`", session)
        await connection.refreshDatabases()
        workspace.closeTabs { !tabsBefore.contains($0.id) }
        workspace.treeSelection = .connection(connection.id)
    }

    /// Runs a statement for the checks' own setup.
    private static func run(_ sql: String, _ session: any MySQLSession, in database: String = "") async throws {
        _ = try await session.execute(sql, in: database)
    }

    /// A connection of the checks' own (one they can block, kill or deadlock), with its connection ID.
    private static func ownConnection(_ session: any MySQLSession, database: String = "") async throws -> (connection: any RelationalConnection, id: UInt64) {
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
              controller.maintenanceTables == [context.table] && controller.canPerform(#selector(M.analyzeTables(_:)))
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
                  && !context.controller.canPerform(#selector(M.killMySQLQuery(_:))))
        }
        guard let sleeper = try? await ownConnection(context.session) else {
            check("mysql admin: a connection to stop is opened", false)
            return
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
        check("mysql admin: …and its details show its statement in full", detailed && processes.details?.currentStatement?.sql?.contains("SLEEP(30)") == true)
        context.send(#selector(M.killMySQLQuery(_:)))
        if let review = MySQLServerChangeReview.shown {
            check("mysql admin: Kill Query shows KILL QUERY before it runs", review.change.statements == ["KILL QUERY \(sleeper.id)"] && review.canApply,
                  review.change.statements.joined(separator: "; "))
            let applied = await review.run()
            await sleep.value
            check("mysql admin: …and stops the statement, keeping the connection", applied && Date().timeIntervalSince(started) < 25,
                  review.runner.problem ?? "")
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
        await sleeper.connection.close()
    }

    // MARK: Locks and InnoDB

    private static func checkMySQLAdminLocks(_ context: MySQLServerAdminTestContext) async {
        typealias M = MySQLWindowController
        let database = context.database
        guard let holder = try? await ownConnection(context.session, database: database),
              let waiter = try? await ownConnection(context.session, database: database) else {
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
        let metadata = await waitFor(10) { locks.loaded.contains(.metadataLocks) && locks.metadataLocks.contains { $0.name == "t" && $0.database == database } }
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
        guard let other = try? await ownConnection(context.session, database: database) else { return }
        _ = try? await waiter.connection.execute("START TRANSACTION")
        _ = try? await other.connection.execute("START TRANSACTION")
        _ = try? await waiter.connection.execute("UPDATE t SET qty = qty WHERE id = 1")
        _ = try? await other.connection.execute("UPDATE t SET qty = qty WHERE id = 2")
        let first = Task { _ = try? await waiter.connection.execute("UPDATE t SET qty = qty + 1 WHERE id = 2") }
        try? await Task.sleep(for: .milliseconds(400))
        _ = try? await other.connection.execute("UPDATE t SET qty = qty + 1 WHERE id = 1")
        await first.value
        _ = try? await waiter.connection.execute("ROLLBACK")
        _ = try? await other.connection.execute("ROLLBACK")
        await waiter.connection.close()
        await other.connection.close()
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
        variables.selection = "max_connections"
        check("mysql admin: a global variable can be edited on MySQL", variables.selectedRefusal == nil && variables.tabRefusal == nil,
              variables.selectedRefusal ?? "")
        variables.editSelected()
        guard let edit = MySQLVariableEditState.shown, let current = Int(maxConnections?.globalValue ?? "") else {
            check("mysql admin: Edit Value… opens its sheet", false)
            return
        }
        edit.value = String(current + 1)
        check("mysql admin: Edit Value… shows SET GLOBAL before it runs", edit.change.statements == ["SET GLOBAL max_connections = \(current + 1)"] && edit.canApply,
              edit.change.statements.joined())
        edit.mode = .persist
        check("mysql admin: …or SET PERSIST", edit.change.statements.first?.hasPrefix("SET PERSIST max_connections") == true)
        edit.mode = .global
        let applied = await edit.apply()
        check("mysql admin: an account without SYSTEM_VARIABLES_ADMIN is refused with what’s needed, as on Aurora",
              !applied && edit.runner.problem?.contains("SYSTEM_VARIABLES_ADMIN") == true, edit.runner.problem ?? "applied")
        check("mysql admin: …and Server Variables turns read-only, saying so", variables.tabRefusal != nil && variables.selectedRefusal != nil && !edit.canApply)
        edit.close()
        variables.search = ""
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
        check("mysql admin: Top Queries lists the costliest statements", top.unavailableReason == nil && !top.digests.isEmpty, top.problem ?? "")
        top.order = .count
        await top.load()
        check("mysql admin: …in the order asked for", top.digests.map(\.count) == top.digests.map(\.count).sorted(by: >) && !top.digests.isEmpty)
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
        check("mysql admin: Server Logs reads the error log", !logs.errorEntries.isEmpty && logs.unavailableReason == nil, logs.problem ?? logs.unavailableReason ?? "")
        logs.log = .slow
        await logs.load()
        check("mysql admin: …and the slow query log, with the statement that took too long",
              logs.slowEntries.contains { $0.sql.contains(marker) && $0.queryTime >= 1 }, logs.problem ?? logs.unavailableReason ?? "\(logs.slowEntries.count) entries")
        logs.rotate()
        if let review = MySQLServerChangeReview.shown {
            check("mysql admin: Empty Log… shows the TRUNCATE first, as MySQL has no rotation procedure",
                  review.change.statements == ["TRUNCATE TABLE mysql.slow_log"] && review.isDestructive)
            review.close()
        } else {
            check("mysql admin: Empty Log… shows the TRUNCATE first, as MySQL has no rotation procedure", false)
        }
        logs.log = .general
        await logs.load()
        check("mysql admin: the general log, off, says how to turn it on", logs.unavailableReason?.contains("general_log") == true, logs.unavailableReason ?? "")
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
        check("mysql admin: Accounts and Roles lists the users and roles", accounts.accounts.contains { $0.name.user == "admin" }
              && accounts.accounts.contains { $0.name.user == "rds_superuser_role" && $0.isRole }, accounts.problem ?? "")
        if let reserved = accounts.accounts.first(where: { $0.name.user == "mysql.sys" }) {
            accounts.selection = reserved.id
            check("mysql admin: MySQL’s own accounts are marked and can’t be changed", reserved.reservation == .mysql && accounts.selectedRefusal != nil)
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
                  statements.contains { $0.contains("GRANT") && $0.contains("`\(database.replacingOccurrences(of: "_", with: "\\_"))`.*") || $0.contains("`\(database)`.*") }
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
        check("mysql admin: Analyze makes a column’s histogram, with its buckets, showing the statement first",
              listed && maintenance.statement == "ANALYZE TABLE `\(context.database)`.`t` UPDATE HISTOGRAM ON `qty` WITH 16 BUCKETS", maintenance.statement)
        await maintenance.run()
        let made = maintenance.results?.contains { $0.text.contains("Histogram statistics created") } == true
        let madeText = maintenance.problem ?? maintenance.results?.map(\.text).joined(separator: " | ") ?? ""
        maintenance.analyzeKind = .dropHistograms
        let dropStatement = maintenance.statement
        await maintenance.run()
        let dropped = maintenance.results?.contains { $0.text.contains("Histogram statistics removed") } == true
        check("mysql admin: …and the server makes it, then drops it with DROP HISTOGRAM",
              made && dropped && dropStatement == "ANALYZE TABLE `\(context.database)`.`t` DROP HISTOGRAM ON `qty`",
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
            }
        } else {
            check("mysql admin: Database Properties reads the defaults and contents", false)
        }
        context.selectConnection()
        context.send(#selector(M.showReplication(_:)))
        if let replication = context.front(MySQLReplicationModel.self) {
            await replication.load()
            check("mysql admin: Replication shows only what applies: nothing, with no binary log and no source",
                  replication.hasLoaded && replication.problem == nil && !replication.hasAnything && replication.channels.isEmpty, replication.problem ?? "")
        } else {
            check("mysql admin: Replication shows only what applies: nothing, with no binary log and no source", false)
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
