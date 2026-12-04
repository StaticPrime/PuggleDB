#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI
import os

/// The Admin area's checks on a made-up MySQL server (`MadeUpMySQLServer`), with no server and nothing sent: renaming and
/// dropping an account whose name isn't ASCII, a change stopped or taken only in part, Locks' Show in Processes and
/// Processes' selection and details behind a name that leads to several servers and across a restart, and the server
/// tools' lists, sorted by a click on a column's header and fitting a tab about 600 pt wide. Part of the main self-test
/// (`-DBSelfTest YES`, or `-DBSelfTestOnly mysql`); check names start "mysql admin: ".
extension SelfTest {
    static func checkMySQLChangesAndLists(app: AppModel, controller: MySQLWindowController) async {
        let workspace = controller.workspace
        let selectionBefore = workspace.treeSelection
        let server = MadeUpMySQLServer("Self-Test Changes and Lists")
        guard let connection = await server.connect(app: app, in: workspace) else {
            check("mysql admin: a made-up MySQL server connects for changes and lists", false)
            return
        }
        await checkMySQLAccountOutsideASCII(controller, server: server, connection: connection)
        await checkMySQLAccountStopped(controller, server: server, connection: connection)
        await checkMySQLLogTurnedOnInPart(controller, server: server, connection: connection)
        await checkMySQLShowInProcesses(controller, server: server, connection: connection)
        await checkMySQLProcessesByServer(controller, server: server, connection: connection)
        await checkMySQLServerLists(app: app, server: server, connection: connection)
        server.respond(nil)
        workspace.closeTabs { $0.connection === connection }
        workspace.disconnect(server.saved.id)
        await app.library.delete([server.saved.id])
        workspace.treeSelection = selectionBefore
    }

    // MARK: Accounts

    /// Drop… and a rename in Edit… of an account whose user name isn't ASCII also remove the rows MySQL leaves of it in
    /// mysql.procs_priv (under its name's UTF-8 read as latin1), and the rename grants its privileges on routines again to the
    /// new name. The explorer's Drop… removes those rows too, unless an account has that other spelling.
    private static func checkMySQLAccountOutsideASCII(_ controller: MySQLWindowController, server: MadeUpMySQLServer, connection: RelationalOpenConnection) async {
        server.respond { sql in
            if sql.contains("FROM mysql.procs_priv"), sql.contains("jÃ¼rgen") {
                return MadeUpMySQLServer.rows(["User", "Host", "Db", "Routine_name", "Routine_type", "Grantor", "Proc_priv"],
                                              [["jÃ¼rgen", "%", "shop", "restock", "PROCEDURE", "admin@%", "Execute"]])
            }
            return MadeUpMySQLAccounts.answer(sql, extra: [["jürgen", "%", "caching_sha2_password", "1", "N", "N"]])
        }
        guard let accounts = controller.openAccounts(on: connection) else {
            check("mysql admin: Accounts and Roles opens on a made-up server for a name outside ASCII", false)
            return
        }
        await accounts.load()
        accounts.select(MySQLAccountName(user: "jürgen"))
        accounts.dropSelected()
        let drop = MySQLServerChangeReview.shown?.change.statements ?? []
        MySQLServerChangeReview.shown?.close()
        accounts.editSelected()
        let sheet = MySQLAccountSheetState.shown
        sheet?.draft.name = MySQLAccountName(user: "juergen")
        _ = await waitFor(5) { sheet?.change.statements.count == 3 }
        let rename = sheet?.change.statements ?? []
        let canApply = sheet?.canApply ?? false
        sheet?.close()
        check("mysql admin: Drop… of an account whose name isn’t ASCII also drops what MySQL leaves of it in mysql.procs_priv, and a rename grants its privileges on routines to the new name first",
              drop == ["DROP USER `jürgen`@`%`", "DROP USER IF EXISTS `jÃ¼rgen`@`%`"] && rename.count == 3 && canApply
                  && rename.first == "RENAME USER `jürgen`@`%` TO `juergen`@`%`" && rename.last == "DROP USER IF EXISTS `jÃ¼rgen`@`%`"
                  && rename[1].hasPrefix("GRANT EXECUTE ON PROCEDURE `shop`.`restock` TO `juergen`@`%`"),
              (drop + ["then"] + rename).joined(separator: "; "))
        controller.workspace.closeTabs { $0.connection === connection }
        // The explorer's Drop… removes them too, but never an account the server has by that other spelling.
        var explorer: [[String]] = []
        if let session = connection.session, let dialect = connection.dialect as? MySQLDialect {
            let user = RelationalDefinitionTarget.other(kind: MySQLExplorerKind.user.rawValue, database: nil, schema: nil, name: "`jürgen`@`%`", parent: nil)
            func statements() async -> [String] {
                (try? await dialect.explorerDropPlan([user], options: RelationalExplorerDropOptions(), session: session).statements) ?? ["no plan"]
            }
            explorer.append(await statements())
            server.respond { sql in
                MadeUpMySQLAccounts.answer(sql, extra: [["jürgen", "%", "caching_sha2_password", "1", "N", "N"], ["jÃ¼rgen", "%", "caching_sha2_password", "1", "N", "N"]])
            }
            explorer.append(await statements())
        }
        check("mysql admin: the explorer’s Drop… of a user whose name isn’t ASCII also drops what MySQL leaves of it in mysql.procs_priv, but never an account with that other spelling",
              explorer == [["DROP USER `jürgen`@`%`", "DROP USER IF EXISTS `jÃ¼rgen`@`%`"], ["DROP USER `jürgen`@`%`"]], "\(explorer)")
    }

    /// Stop while a new user is made, which the server made all the same: the list is read again, and the sheet goes on as
    /// the account's Edit…, its password not set again.
    private static func checkMySQLAccountStopped(_ controller: MySQLWindowController, server: MadeUpMySQLServer, connection: RelationalOpenConnection) async {
        let made = OSAllocatedUnfairLock(initialState: false)
        server.respond { sql in
            if sql.hasPrefix("CREATE USER `slow`@") {
                made.withLock { $0 = true }
                try? await Task.sleep(for: .seconds(3))
                return []
            }
            return MadeUpMySQLAccounts.answer(sql, extra: made.withLock { $0 } ? [["slow", "%", "caching_sha2_password", "1", "N", "N"]] : [])
        }
        guard let accounts = controller.openAccounts(on: connection) else {
            check("mysql admin: Accounts and Roles opens on a made-up server for a stopped change", false)
            return
        }
        await accounts.load()
        accounts.newAccount(role: false)
        let sheet = MySQLAccountSheetState.shown
        sheet?.draft.name = MySQLAccountName(user: "slow")
        sheet?.password = "Pug-Pass-1"
        sheet?.showsPassword = true
        let applying = Task { await sheet?.apply() ?? true }
        _ = await waitFor(5) { server.sent.contains { $0.hasPrefix("CREATE USER `slow`@") } }
        sheet?.runner.stop()
        let finished = await applying.value
        let listed = await waitFor(5) { accounts.hasLoaded && !accounts.isLoading && accounts.accounts.contains { $0.name.user == "slow" } }
        let left = sheet?.change.statements ?? []
        check("mysql admin: Stop while a new user is made, which the server made all the same, lists it and goes on as its Edit…, the password not set again",
              !finished && listed && sheet?.title == "Edit slow@%" && sheet?.password == "" && !left.contains { $0.hasPrefix("CREATE USER") },
              "finished \(finished) · listed \(listed) · \(sheet?.title ?? "no sheet") · \(sheet?.change.redactedStatements ?? []) · \(sheet?.runner.problem ?? "no problem")")
        sheet?.close()
        controller.workspace.closeTabs { $0.connection === connection }
    }

    // MARK: Logs

    /// Turn On… that the server takes only in part (log_output, but not the log's own switch): Server Logs reads its settings
    /// again, so it shows the log_output the server took.
    private static func checkMySQLLogTurnedOnInPart(_ controller: MySQLWindowController, server: MadeUpMySQLServer, connection: RelationalOpenConnection) async {
        let toTable = OSAllocatedUnfairLock(initialState: false)
        server.respond { sql in
            if sql.hasPrefix("SET PERSIST log_output") {
                toTable.withLock { $0 = true }
                return []
            }
            if sql.hasPrefix("SET PERSIST slow_query_log") {
                return MadeUpMySQLServer.refused("Variable 'slow_query_log' can't be set to the value of 'ON'", number: 1231)
            }
            if sql.contains("@@log_output") { return MadeUpMySQLServer.rows(["log_output", "slow_log"], [[toTable.withLock { $0 } ? "TABLE" : "FILE", "0"]]) }
            return MadeUpMySQLServer.administration(sql, slowLogIsOn: false)
        }
        guard let logs = controller.openLogs(on: connection, log: .slow) else {
            check("mysql admin: Server Logs opens on a made-up server for a change taken in part", false)
            return
        }
        await logs.load()
        logs.turnOn()
        let review = MySQLServerChangeReview.shown
        let statements = review?.change.statements ?? []
        _ = await review?.run()
        let reread = await waitFor(5) { logs.settings?.output == ["TABLE"] }
        check("mysql admin: Turn On… that the server takes only in part reads the log’s settings again, so Server Logs shows the log_output it took",
              statements.count == 2 && review?.runner.applied.count == 1 && reread,
              "\(statements.joined(separator: "; ")) · applied \(review?.runner.applied.count ?? 0) · log_output \(logs.settings?.output.joined(separator: ",") ?? "not read")")
        review?.close()
        controller.workspace.closeTabs { $0.connection === connection }
    }

    // MARK: Show in Processes

    /// Locks' Show in Processes selects a wait's connection only where Processes lists it from the server that listed the
    /// wait; where Processes' list comes from another server the address leads to, whose connection by that number is
    /// another one, nothing is selected and Processes says so. A refresh keeps Processes' selection while it reads the list
    /// on the same server, and clears it, saying so, when it reads it on another.
    private static func checkMySQLShowInProcesses(_ controller: MySQLWindowController, server: MadeUpMySQLServer, connection: RelationalOpenConnection) async {
        let processesFrom = OSAllocatedUnfairLock(initialState: "puggledb-test-server-2")
        server.respond { sql in
            if sql.contains("data_lock_waits") {
                return MadeUpMySQLServer.rows(["waiting_trx", "blocking_trx", "waiting_pid", "blocking_pid", "db", "table_name", "index_name", "lock_type",
                                               "waiting_mode", "blocking_mode", "lock_data", "waiting_query", "blocking_query", "wait_started", "server_uuid"],
                                              [["1849", "1850", "43", "42", "shop", "t", "PRIMARY", "RECORD", "X,REC_NOT_GAP", "X,REC_NOT_GAP", "2",
                                                "UPDATE t SET v = 1 WHERE id = 2", nil, "1764590400", "puggledb-test-server-1"]])
            }
            if sql.contains("performance_schema.processlist") {
                let from = processesFrom.withLock { $0 }
                return MadeUpMySQLServer.rows(["id", "user", "host", "db", "command", "seconds", "state", "info", "is_own", "server_uuid"],
                                              [["42", "app", "10.0.0.9:4711", "shop", "Sleep", "3", nil, nil, "0", from],
                                               ["43", "app", "10.0.0.9:4712", "shop", "Query", "2", "updating", "UPDATE t SET v = 1 WHERE id = 2", "0", from]])
            }
            return []
        }
        guard let locks = controller.openLocks(on: connection, pane: .waits) else {
            check("mysql admin: Locks opens on a made-up server for Show in Processes", false)
            return
        }
        locks.polling.isPaused = true
        await locks.tick()
        let wait = locks.waits.first
        // Processes' list comes from the other server: nothing selected, and a sentence.
        locks.showProcess(wait?.blockingProcessID, listedBy: wait?.server)
        let processes = controller.openProcesses(on: connection)
        processes?.polling.isPaused = true
        processes?.selection = [43]
        let settledOther = await waitFor(5) { processes?.pendingShow == nil && processes?.hasLoaded == true }
        let other = (selection: processes?.selection ?? [], notice: processes?.notice?.text ?? "no notice")
        // Then from the server that listed the wait: the waiting connection is selected, and the sentence goes.
        processesFrom.withLock { $0 = "puggledb-test-server-1" }
        locks.showProcess(wait?.waitingProcessID, listedBy: wait?.server)
        let settledSame = await waitFor(5) { processes?.pendingShow == nil }
        let same = (selection: processes?.selection ?? [], notice: processes?.notice?.text)
        check("mysql admin: Locks’ Show in Processes selects a wait’s connection only where Processes lists it from the server that listed the wait, and says so where the list comes from another server the address leads to",
              wait?.server == "puggledb-test-server-1" && settledOther && settledSame && other.selection.isEmpty
                  && other.notice.contains("another of the servers the address leads to") && same.selection == [43] && same.notice == nil,
              "wait from \(wait?.server ?? "nothing") · other server: \(other.selection.sorted()), \(other.notice) · same server: \(same.selection.sorted()), "
                + "\(same.notice ?? "no notice")")
        // A refresh from the same server keeps the selection; one from another server clears it rather than selecting that
        // server's connection 43, and says so.
        await processes?.tick()
        let kept = (selection: processes?.selection ?? [], notice: processes?.notice?.text)
        processesFrom.withLock { $0 = "puggledb-test-server-2" }
        await processes?.tick()
        let cleared = (selection: processes?.selection ?? [0], notice: processes?.notice?.text ?? "no notice",
                       listed: processes?.processes.contains { $0.id == 43 && $0.server == "puggledb-test-server-2" } == true)
        check("mysql admin: Processes keeps its selection while a refresh reads the list on the same server, and clears it, saying so, when one reads it on another server the address leads to",
              kept.selection == [43] && kept.notice == nil && cleared.listed && cleared.selection.isEmpty
                  && cleared.notice.contains("now comes from another of the servers the address leads to"),
              "same server: \(kept.selection.sorted()), \(kept.notice ?? "no notice") · other server: \(cleared.selection.sorted()), \(cleared.notice), "
                + "connection 43 listed there: \(cleared.listed)")
        server.respond(nil)
        controller.workspace.closeTabs { $0.connection === connection }
    }

    /// Processes reads the selected connection's details on the server that listed it, and says so where it doesn't reach
    /// that server again, rather than showing the connection by that number on another. A refresh keeps the selection
    /// through a reconnect to the same running server, and clears it, saying so, once its number names another connection:
    /// the server started again (numbering its connections from the start), or another user or host has it.
    private static func checkMySQLProcessesByServer(_ controller: MySQLWindowController, server: MadeUpMySQLServer, connection: RelationalOpenConnection) async {
        // The server a connection reaches, and when the listing server started and whose connection 43 is.
        let reached = OSAllocatedUnfairLock(initialState: "puggledb-test-server-2")
        let listing = OSAllocatedUnfairLock(initialState: (started: "1764500000", user: "app", host: "10.0.0.9:4712"))
        server.respond { sql in
            // Which server a connection reached, and each row of the details saying so too.
            if sql.hasPrefix("SELECT @@server_uuid") { return MadeUpMySQLServer.rows(["server_uuid", "connection_id"], [[reached.withLock { $0 }, nil]]) }
            if sql.contains("FROM performance_schema.threads WHERE PROCESSLIST_ID = 43") {
                return MadeUpMySQLServer.rows(["THREAD_ID", "server_uuid"], [["77", reached.withLock { $0 }]])
            }
            guard sql.contains("performance_schema.processlist") else { return [] }
            let now = listing.withLock { $0 }
            return MadeUpMySQLServer.rows(["id", "user", "host", "db", "command", "seconds", "state", "info", "is_own", "server_started", "server_uuid"],
                                          [["42", "app", "10.0.0.9:4711", "shop", "Sleep", "3", nil, nil, "0", now.started, "puggledb-test-server-1"],
                                           ["43", now.user, now.host, "shop", "Query", "2", "updating", "UPDATE t SET v = 1 WHERE id = 2", "0", now.started,
                                            "puggledb-test-server-1"]])
        }
        guard let processes = controller.openProcesses(on: connection) else {
            check("mysql admin: Processes opens on a made-up server for its selection and details", false)
            return
        }
        processes.polling.isPaused = true
        await processes.tick()
        // Every connection reaches the other server: nothing of its connection 43 is read, and a sentence says why.
        server.forgetSent()
        processes.selection = [43]
        let refused = await waitFor(5) { processes.detailsProblem != nil }
        let elsewhere = (problem: processes.detailsProblem ?? "no sentence", shown: processes.details != nil,
                         readThere: server.sent.contains { $0.contains("WHERE PROCESSLIST_ID = 43") || $0.contains("trx_mysql_thread_id = 43") })
        // Then a connection reaches the server that listed it, and the details are read there.
        reached.withLock { $0 = "puggledb-test-server-1" }
        await processes.tick()
        let read = (thread: processes.details?.threadID, problem: processes.detailsProblem)
        check("mysql admin: Processes reads the selected connection’s details on the server that listed it, and says so where it doesn’t reach that server again, rather than showing another server’s connection by that number",
              refused && elsewhere.problem.contains("didn’t reach that one again") && !elsewhere.shown && !elsewhere.readThere && read.thread == 77 && read.problem == nil,
              "other server: \(elsewhere.problem), details \(elsewhere.shown ? "shown" : "none"), read there: \(elsewhere.readThere) · "
                + "listing server: thread \(read.thread.map(String.init) ?? "none"), \(read.problem ?? "no sentence")")
        // A reconnect to the same running server keeps the selection.
        if connection.session != nil { connection.noteFailure(DatabaseError.connection(message: "The self-test dropped the connection.")) }
        connection.start()
        let reconnected = await waitFor(10) { connection.session != nil && connection.databases != nil }
        await processes.tick()
        let kept = (selection: processes.selection, notice: processes.notice?.text)
        // The server started again: its connection 43 is another one.
        listing.withLock { $0.started = "1764590000" }
        await processes.tick()
        let restarted = (selection: processes.selection, notice: processes.notice?.text ?? "no notice")
        // Selected anew, then another user's connection from another host has the number, on the same running server.
        processes.notice = nil
        processes.selection = [43]
        listing.withLock { $0 = (started: "1764590000", user: "report", host: "10.0.0.7:5100") }
        await processes.tick()
        let renumbered = (selection: processes.selection, notice: processes.notice?.text ?? "no notice")
        check("mysql admin: Processes keeps its selection through a reconnect to the same running server, and clears it, saying so, once its number names another connection: the server started again, or another user’s from another host",
              reconnected && kept.selection == [43] && kept.notice == nil && restarted.selection.isEmpty && restarted.notice.contains("started again")
                  && renumbered.selection.isEmpty && renumbered.notice.contains("report@10.0.0.7:5100"),
              "after a reconnect: \(kept.selection.sorted()), \(kept.notice ?? "no notice") · after a restart: \(restarted.selection.sorted()), \(restarted.notice) · "
                + "another user’s: \(renumbered.selection.sorted()), \(renumbered.notice)")
        server.respond(nil)
        controller.workspace.closeTabs { $0.connection === connection }
    }

    // MARK: Lists

    /// Every list of the server tools sorts by a click on a column's header, as PostgreSQL's lists do, keeping its selection
    /// and its order through a refresh, and fits a tab 600 pt wide without scrolling sideways.
    private static func checkMySQLServerLists(app: AppModel, server: MadeUpMySQLServer, connection: RelationalOpenConnection) async {
        server.respond { sql in
            if sql.contains("@@log_output") { return MadeUpMySQLServer.rows(["log_output", "slow_log", "general_log"], [["TABLE", "1", "1"]]) }
            let accounts = MadeUpMySQLAccounts.answer(sql)
            return accounts.isEmpty ? MadeUpMySQLServer.administration(sql) : accounts
        }
        var lists: [(name: String, view: AnyView)] = [("Processes", MySQLProcessesModel(connection: connection).makeView(app: app))]
        for pane in [MySQLLocksModel.Pane.waits, .dataLocks, .metadataLocks, .transactions] {
            lists.append(("Locks (\(pane))", MySQLLocksModel(connection: connection, pane: pane).makeView(app: app)))
        }
        lists += [("Server Variables", MySQLServerVariablesModel(connection: connection).makeView(app: app)),
                  ("Top Queries", MySQLTopQueriesModel(connection: connection).makeView(app: app)),
                  ("Accounts and Roles", MySQLAccountsModel(connection: connection).makeView(app: app)),
                  ("Privileges", MySQLDatabasePrivilegesModel(connection: connection, database: "shop").makeView(app: app))]
        for pane in [MySQLTableHealthModel.Pane.sizes, .keys, .autoIncrement] {
            lists.append(("Table Health (\(pane))", MySQLTableHealthModel(connection: connection, database: "shop", pane: pane).makeView(app: app)))
        }
        for log in [MySQLServerLogsModel.Log.error, .slow, .general] {
            lists.append(("Server Logs (\(log))", MySQLServerLogsModel(connection: connection, log: log).makeView(app: app)))
        }
        var unsorted: [String] = [], wide: [String] = [], missing: [String] = []
        for list in lists {
            await hostMySQLList(list.view, width: 600) { host in
                let tables = mySQLListViews(in: host, NSTableView.self)
                if tables.isEmpty { missing.append(list.name) }
                for table in tables {
                    if !table.tableColumns.contains(where: { $0.sortDescriptorPrototype != nil }) { unsorted.append(list.name) }
                    let room = table.enclosingScrollView?.contentView.bounds.width ?? 0
                    if table.frame.width > room + 1 { wide.append("\(list.name) \(Int(table.frame.width)) pt in \(Int(room))") }
                }
            }
        }
        check("mysql admin: every server tool’s list sorts by a click on a column’s header", unsorted.isEmpty && missing.isEmpty,
              "not sorted: \(unsorted.joined(separator: ", ")) · no list: \(missing.joined(separator: ", "))")
        check("mysql admin: every server tool’s list fits a tab 600 pt wide without scrolling sideways", wide.isEmpty && missing.isEmpty,
              wide.joined(separator: " · "))

        // Account's header clicked twice (Z to A): the selection stays, and so does the order when the list is read again.
        let accounts = MySQLAccountsModel(connection: connection)
        await accounts.load()
        let appAccount = MySQLAccountName(user: "app")
        accounts.select(appAccount)
        var sorted: [String] = [], refreshed: [String] = []
        await hostMySQLList(accounts.makeView(app: app), width: 900) { host in
            guard let table = mySQLListViews(in: host, NSTableView.self).first,
                  let prototype = table.tableColumns.first(where: { $0.title == "Account" })?.sortDescriptorPrototype else { return }
            table.sortDescriptors = [prototype.reversedSortDescriptor as? NSSortDescriptor ?? prototype]
            _ = await waitFor(2) { accounts.shown.first?.name.user == "reader" }
            sorted = accounts.shown.map(\.name.user)
            await accounts.load()
            refreshed = accounts.shown.map(\.name.user)
        }
        check("mysql admin: a list sorted by a click on its header keeps its selection and details, and its order when it’s read again",
              sorted == ["reader", "app", "admin"] && refreshed == sorted && accounts.selected?.name == appAccount,
              "sorted \(sorted) · read again \(refreshed) · selected \(accounts.selected?.name.description ?? "nothing")")
    }

    /// Shows a tool's view in a window of its own, `width` points wide, while `look` looks at it.
    private static func hostMySQLList(_ view: AnyView, width: CGFloat, look: (NSView) async -> Void) async {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(400))
        host.layoutSubtreeIfNeeded()
        await look(host)
        window.contentView = nil
    }

    private static func mySQLListViews<V: NSView>(in view: NSView, _ type: V.Type) -> [V] {
        var found: [V] = []
        for subview in view.subviews {
            if let match = subview as? V { found.append(match) } else { found += mySQLListViews(in: subview, type) }
        }
        return found
    }
}
#endif
