#if DEBUG
import AppKit
import PuggleDBKit

/// The AdminServer area's self-test checks: `checkSQLServerAdminServer` against a real server (the SQL Server self-test, see
/// SelfTest+SQLServer.swift) and `checkSQLServerAdminServerOnSample` against the made-up `SampleSQLServer` (the main self-test,
/// from `checkSQLServerShell`). Check names start with "sqlserver admin server: ". Each leaves the window as it found it: its
/// tabs closed, the explorer's selection back on the connection, and on a real server nothing left but what it found
/// (objects it makes are named `puggledb_t_…`).
extension SelfTest {
    // MARK: On the sample

    static func checkSQLServerAdminServerOnSample(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        guard let nsWindow = controller.window, connection.sqlServerSession != nil else {
            check("sqlserver admin server: the sample connection is connected", false)
            return
        }
        let workspace = controller.workspace
        let tabsBefore = Set(workspace.tabs.map(\.id))
        let spanBefore = SQLServerServerStatusModel.minimumQuerySpan
        workspace.treeSelection = .connection(connection.id)
        defer {
            SQLServerServerStatusModel.minimumQuerySpan = spanBefore
            SQLServerChangeReview.shown?.close()
            workspace.closeTabs { !tabsBefore.contains($0.id) }
            workspace.treeSelection = .connection(connection.id)
        }
        /// Sends a menu command up the window's own chain, as the menu bar does.
        func send(_ action: Selector, _ sender: Any? = nil) {
            _ = (nsWindow.firstResponder ?? nsWindow).tryToPerform(action, with: sender)
        }
        typealias S = SQLServerWindowController

        // MARK: The menu commands
        let on: [Selector] = [#selector(S.showServerStatus(_:)), #selector(S.showServerActivity(_:)), #selector(S.showServerLocks(_:)),
                              #selector(S.showServerSettings(_:)), #selector(S.showDatabaseProperties(_:)), #selector(S.showSecurity(_:)),
                              #selector(S.showDatabaseUsers(_:)), #selector(S.showPrivileges(_:)), #selector(S.showTableHealth(_:)),
                              #selector(S.checkDatabaseIntegrity(_:)), #selector(S.showErrorLogs(_:)), #selector(S.showResourceGovernor(_:)),
                              #selector(S.showAlwaysOn(_:)), #selector(S.showLinkedServers(_:))]
        check("sqlserver admin server: a SQL Server connection's server commands are on", on.allSatisfy(controller.canPerform),
              on.filter { !controller.canPerform($0) }.map { NSStringFromSelector($0) }.joined(separator: ", "))
        check("sqlserver admin server: …and Azure Settings is off, saying why",
              !controller.canPerform(#selector(S.showAzureSettings(_:))) && controller.unavailableReason(of: #selector(S.showAzureSettings(_:))) != nil)
        check("sqlserver admin server: Rebuild Indexes… and Update Statistics… wait for a table",
              !controller.canPerform(#selector(S.rebuildIndexes(_:))) && !controller.canPerform(#selector(S.updateStatistics(_:))))
        let entries = S.reportEntries
        check("sqlserver admin server: Reports ▸ lists every standard report, the server's before the database's",
              entries.count == SQLServerReport.allCases.count && entries.first?.id == SQLServerReport.serverDashboard.rawValue
                  && entries.firstIndex { $0.isDatabaseReport }.map { index in entries[index...].allSatisfy(\.isDatabaseReport) } == true,
              "\(entries.count)")
        check("sqlserver admin server: Privileges with the connection selected shows the server's permissions", controller.privilegeSecurable() == .server)
        let table = RelationalObjectRef(database: "pugshop", schema: "dbo", name: "Orders")
        workspace.treeSelection = .node(connection.id, RelationalExplorerNode(id: "databases/database:pugshop/tables/table:dbo.Orders", kind: "table",
                                                                              title: "dbo.Orders", symbol: "tablecells", database: "pugshop", object: table))
        check("sqlserver admin server: …with a table selected, the table's; and Rebuild Indexes… is on",
              controller.privilegeSecurable() == .object(table) && controller.healthTable == table && controller.canPerform(#selector(S.rebuildIndexes(_:))))
        workspace.treeSelection = .connection(connection.id)

        await checkServerStatusOnSample(controller: controller, connection: connection, send: send)
        await checkSecurityOnSample(controller: controller, connection: connection)
        await checkPrivilegesOnSample(controller: controller, connection: connection, table: table)
        await checkPropertiesOnSample(controller: controller, connection: connection)
        await checkHealthOnSample(app: app, controller: controller, connection: connection)
        await checkLogsAndReportsOnSample(controller: controller, connection: connection, send: send)
        await checkTopologyOnSample(controller: controller, connection: connection)
        await checkAzureOnSample(controller: controller)
        checkSQLServerListsSort("admin server")
    }

    // MARK: Server Status

    private static func checkServerStatusOnSample(controller: SQLServerWindowController, connection: RelationalOpenConnection,
                                                  send: (Selector, Any?) -> Void) async {
        let workspace = controller.workspace
        send(#selector(SQLServerWindowController.showServerStatus(_:)), nil)
        guard let model = workspace.selectedTab?.model as? SQLServerServerStatusModel else {
            check("sqlserver admin server: Server Status (⌥⌘S) opens a Server Status tab", false)
            return
        }
        check("sqlserver admin server: Server Status (⌥⌘S) opens a Server Status tab, on its charts",
              model.tabIdentity == SQLServerServerStatusModel.identity && model.pane == .charts && model.connection === connection)
        model.interval = 1
        await model.tick()
        try? await Task.sleep(for: .milliseconds(1100))
        await model.tick()
        let rates = model.latestRates
        check("sqlserver admin server: …its charts draw processor time, waiting tasks, database I/O and batch requests from two readings",
              rates?.processorTime != nil && (rates?.batchRequests ?? 0) > 0 && !model.processorChart.points.isEmpty && !model.ioChart.points.isEmpty
                  && !model.batchChart.points.isEmpty && model.waitingChart.points.last?.value == 4,
              "\(String(describing: rates))")
        send(#selector(SQLServerWindowController.showServerActivity(_:)), nil)
        check("sqlserver admin server: Server Activity brings the same tab forward, on its processes",
              workspace.selectedTab?.model === model && model.pane == .processes)

        await model.tick()
        let head = model.processes.first { $0.sessionID == 53 }
        let chain = model.chains.first
        check("sqlserver admin server: Processes finds the sleeping head blocker of a blocking chain, and the sessions waiting on it",
              head?.isHeadBlocker == true && head?.taskState == nil && model.chains.count == 1 && chain?.blockedCount == 2 && model.blockedCount == 2,
              "\(model.chains.map { "\($0.process.sessionID):\($0.blockedCount)" })")
        let own = model.processes.first(where: \.isOwnSession)
        check("sqlserver admin server: …marks PuggleDB's own session, which it won't kill",
              own.map { SQLServerServerStatus.killRefusal(for: $0) != nil } == true)
        model.showsSleeping = false
        check("sqlserver admin server: …hides sleeping sessions on request, but not a sleeping head blocker",
              model.shownProcesses.contains { $0.sessionID == 53 } && !model.shownProcesses.contains { $0.sessionID == 64 })
        model.showsSleeping = true
        if let blocked = model.processes.first(where: { $0.sessionID == 54 }) { model.selectedProcessIDs = [blocked.id] }
        let detailed = await waitFor { model.details?.sessionID == 54 && model.details?.runningObject != nil }
        check("sqlserver admin server: …a selected session shows its last batch, what it runs now (and where) and its locks",
              detailed && model.details?.lastBatch?.contains("usp_ShipOrder") == true && model.details?.runningObject == "pugshop.dbo.usp_ShipOrder"
                  && model.details?.locks.contains { $0.isWaiting } == true,
              model.details?.runningObject ?? "none")
        await model.tick()
        check("sqlserver admin server: …and keeps the selection across refreshes", model.selectedProcess?.sessionID == 54)
        await checkProcessesSort(model, window: controller.window)
        await noteSortable("Its Locks", ["Mode", "On"], in: controller.window)

        SampleSQLServer.recorder.clear()
        model.killSelected()
        let review = SQLServerChangeReview.shown
        check("sqlserver admin server: Kill Process… shows KILL and what it does before it runs",
              review?.changes.first?.script == "KILL 54;" && review?.title.contains("54") == true && review?.message.contains("transaction") == true,
              review?.changes.first?.script ?? "no review")
        if let review, let session = connection.sqlServerSession {
            _ = try? await review.apply?(session)
            review.close()
        }
        check("sqlserver admin server: …and stops the session with it",
              SampleSQLServer.recorder.sentSQL.contains { SampleSQLServerData.key($0) == "kill 54" }, SampleSQLServer.recorder.sentSQL.joined(separator: " | "))
        check("sqlserver admin server: Tools ▸ Kill Process… acts on the front Server Status tab's session",
              controller.canPerform(#selector(SQLServerWindowController.killServerProcess(_:))) && controller.frontServerStatus === model)

        model.isPaused = true
        let held = await waitFor(3) { model.holdReason == "Paused." }
        check("sqlserver admin server: Pause holds the refresh, and says so", held, model.holdReason ?? "not held")
        model.isPaused = false

        model.show(.waits)
        await model.tick()
        try? await Task.sleep(for: .milliseconds(1100))
        await model.tick()
        check("sqlserver admin server: Waits adds up the wait types by category between two readings, idle ones hidden",
              model.shownWaits.contains { $0.category == .lock && $0.waitTimePerSecond > 0 } && !model.shownWaits.contains { $0.category.isHiddenByDefault }
                  && model.waitRates.contains { $0.category == .idle },
              model.shownWaits.map(\.category.displayName).joined(separator: ", "))
        await noteSortable("Waits", ["Category", "Wait Time"], in: controller.window)

        model.show(.files)
        await model.tick()
        try? await Task.sleep(for: .milliseconds(1100))
        await model.tick()
        check("sqlserver admin server: File I/O works out each file's reads, writes and response time",
              model.fileRates.count == 6 && model.fileRates.contains { $0.file.database == "tempdb" && $0.writtenMegabytesPerSecond > 0 },
              "\(model.fileRates.count)")
        await noteSortable("File I/O", ["Database", "File", "Kind"], in: controller.window)

        SQLServerServerStatusModel.minimumQuerySpan = 1
        model.show(.queries)
        await model.tick()
        let measuring = model.isMeasuringQueries
        try? await Task.sleep(for: .milliseconds(1100))
        await model.tick()
        let top = model.recentQueries.first
        check("sqlserver admin server: Expensive Queries measures the plan cache between two readings, with each query's text, naming the plan cache",
              measuring && !model.recentQueries.isEmpty && top?.statement?.isEmpty == false && top?.source == .planCache && (top?.cpuPerSecond ?? 0) > 0
                  && model.querySource.explanation.contains("plan cache"),
              "\(model.recentQueries.count) \(top?.statement ?? "")")
        model.queryDatabase = "pugshop"
        let queryStore = await waitFor { model.querySource == .queryStore(database: "pugshop") }
        await model.tick()
        check("sqlserver admin server: …and a database's Query Store when it's on there",
              queryStore && model.recentQueries.first?.id == "query 41" && model.querySource.explanation.contains("Query Store"),
              model.recentQueries.first?.id ?? "none")
        await noteSortable("Expensive Queries", ["Query", "Executions"], in: controller.window)
        model.queryMode = .running
        await model.tick()
        check("sqlserver admin server: …and the queries running now, with their memory grants",
              model.activeQueries.count == 2 && model.activeQueries.first?.grantedMemoryKB == 8192, "\(model.activeQueries.count)")
        await noteSortable("Running Now", ["Session", "Query", "For"], in: controller.window)
        model.queryDatabase = nil
        model.queryMode = .recent

        model.show(.locks)
        await model.tick()
        check("sqlserver admin server: Locks lists who holds and who waits, the waiting first",
              model.locks.count >= 6 && model.locks.first?.isWaiting == true && model.waitedLockCount == 2, "\(model.locks.count)")
        await noteSortable("Locks", ["Session", "Status", "Mode"], in: controller.window)
        model.onlyWaitedLocks = true
        let waited = model.shownLocks.count
        model.onlyWaitedLocks = false
        model.reveal(55)
        check("sqlserver admin server: …and a lock's session is revealed in Processes",
              waited == 2 && model.pane == .processes && model.selectedProcess?.sessionID == 55)
        await checkServerStatusProblemBars(model, window: controller.window)
        model.close()
    }

    // MARK: Security

    private static func checkSecurityOnSample(controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        guard let model = controller.openSecurity() else {
            check("sqlserver admin server: Security opens", false)
            return
        }
        let read = await waitFor { model.loaded.contains(.logins) }
        check("sqlserver admin server: Security lists the logins, SQL Server's own apart, with locked-out ones marked",
              read && model.shownLogins.count == 5 && model.logins.count == 6 && model.logins.first { $0.name == "shop_admin" }?.isLocked == true
                  && model.logins.first { $0.name == "pug" }?.serverRoles == ["sysadmin"],
              "\(model.shownLogins.count) of \(model.logins.count)")
        await noteSortable("Logins", ["Name", "Signs In With"], in: controller.window)

        let editor = SQLServerLoginEditor(connection: connection, existing: nil)
        editor.load()
        editor.draft.name = "puggledb_t_login"
        editor.draft.password = "Pug-Secret-41"
        editor.confirmPassword = "Pug-Secret-4"
        check("sqlserver admin server: the login sheet says when the password and its confirmation differ",
              editor.problems.contains { $0.contains("don’t match") }, editor.problems.joined(separator: " "))
        editor.confirmPassword = "Pug-Secret-41"
        editor.draft.defaultDatabase = "pugshop"
        editor.mappingDatabase = "pugshop"
        let mapped = await waitFor { editor.editedMappings["pugshop".scalarName] != nil && editor.databaseRoles["pugshop".scalarName] != nil }
        editor.setMapped(true)
        if var mapping = editor.editedMappings["pugshop".scalarName] {
            mapping.roles = ["db_datareader"]
            editor.editedMappings["pugshop".scalarName] = mapping
        }
        let changes = editor.changes
        let shown = SQLServerAdminScript.display(changes, azure: false)
        let copied = SQLServerAdminScript.copy(changes, azure: false)
        check("sqlserver admin server: a new login's T-SQL is CREATE LOGIN, then its user and role in the database it's mapped into",
              mapped && editor.problems.isEmpty && changes.count == 2 && changes[0].script.hasPrefix("CREATE LOGIN [puggledb_t_login]")
                  && changes[1].database == "pugshop" && changes[1].script.contains("CREATE USER [puggledb_t_login] FOR LOGIN [puggledb_t_login]")
                  && changes[1].script.contains("db_datareader"),
              copied)
        check("sqlserver admin server: …shown with the password hidden and each database named, copied with it",
              !shown.contains("Pug-Secret-41") && shown.contains("••••") && shown.contains("USE [pugshop];") && copied.contains("Pug-Secret-41"))
        SampleSQLServer.recorder.clear()
        let runner = SQLServerChangeRunner()
        let applied = await runner.run(changes, on: connection, risk: .edit, title: "New Login", action: "Create Login", window: controller.window)
        let requests = SampleSQLServer.recorder.requests
        check("sqlserver admin server: …and runs in that order, the login in master and the user in its database",
              applied && requests.first?.database == "master" && requests.first?.sql.hasPrefix("CREATE LOGIN") == true
                  && requests.contains { $0.database == "pugshop" && $0.sql.hasPrefix("CREATE USER") },
              runner.problem ?? requests.map { "\($0.database): \($0.sql.prefix(30))" }.joined(separator: " | "))

        if let shopApp = model.logins.first(where: { $0.name == "shop_app" }) {
            let existing = SQLServerLoginEditor(connection: connection, existing: shopApp)
            existing.load()
            let loaded = await waitFor { !existing.permissionRows.isEmpty && existing.effective != nil }
            existing.permissionCells.setGrant("VIEW SERVER STATE", true)
            let script = existing.changes.map(\.script).joined(separator: "\n")
            check("sqlserver admin server: an existing login's Securables page shows its server permissions and what it has in effect, and a ticked box grants",
                  loaded && existing.serverPermissions.contains { $0.permission == "CONNECT SQL" && $0.state == .grant }
                      && existing.effective?.contains("CONNECT SQL") == true && script == "GRANT VIEW SERVER STATE TO [shop_app]",
                  "\(loaded) \(existing.permissionRows.count) rows, \(existing.serverPermissions.map { "\($0.grantee) \($0.permission)" }), "
                      + "effective \(existing.effective.map { $0.sorted().joined(separator: ",") } ?? "nil"), \(existing.securablesNote ?? ""): \(script)")
            existing.draft.isEnabled = false
            check("sqlserver admin server: …and its Status page disables it", existing.changes.first?.script.contains("DISABLE") == true,
                  existing.changes.first?.script ?? "")
        }

        model.selectedLogins = ["shop_admin"]
        model.dropLogins()
        let drop = SQLServerChangeReview.shown
        check("sqlserver admin server: Drop… shows DROP LOGIN, saying its users stay",
              drop?.changes.first?.script == "DROP LOGIN [shop_admin]" && drop?.message.contains("users stay") == true && drop?.isDestructive == true,
              drop?.changes.first?.script ?? "no review")
        drop?.close()

        model.show(.serverRoles)
        _ = await waitFor { model.loaded.contains(.serverRoles) }
        check("sqlserver admin server: Server Roles lists SQL Server's roles and the server's own, with their members",
              model.serverRoles.first { $0.name == "monitoring" }.map { !$0.isFixed && $0.members == ["reporting"] } == true
                  && model.serverRoles.first { $0.name == "sysadmin" }?.isFixed == true)
        await noteSortable("Server Roles", ["Role", "Members", "Owner"], in: controller.window)
        model.show(.credentials)
        _ = await waitFor { model.loaded.contains(.credentials) }
        check("sqlserver admin server: Credentials lists them, their secrets never", model.credentials.count == 1)
        await noteSortable("Credentials", ["Name", "Identity"], in: controller.window)
        model.show(.audits)
        _ = await waitFor { model.loaded.contains(.audits) }
        check("sqlserver admin server: Audits lists them with their state and specifications",
              model.audits.first?.isEnabled == true && model.specifications.first?.actions.count == 2)
        await noteSortable("Audits", ["Audit", "State"], in: controller.window)

        guard let users = controller.openDatabaseUsers(of: "pugshop") else {
            check("sqlserver admin server: Users and Roles opens", false)
            return
        }
        users.load()
        _ = await waitFor { users.hasLoaded }
        check("sqlserver admin server: Users and Roles lists a database's users, SQL Server's own apart, the orphaned one marked",
              users.shownUsers.count == 4 && users.users.count == 8 && users.orphanedCount == 1, "\(users.shownUsers.count) of \(users.users.count)")
        check("sqlserver admin server: …its roles, application roles and schemas",
              users.roles.first { $0.name == "order_clerks" }?.isFixed == false && users.applicationRoles.count == 1
                  && users.shownSchemas.map(\.name) == ["audit", "sales"],
              users.shownSchemas.map(\.name).joined(separator: ", "))
        await noteSortable("Users", ["User", "Kind", "Login"], in: controller.window)
        users.show(.roles)
        await noteSortable("Roles", ["Role", "Members", "Owner", "Owns"], in: controller.window)
        users.show(.applicationRoles)
        await noteSortable("Application Roles", ["Application Role", "Default Schema"], in: controller.window)
        users.show(.schemas)
        await noteSortable("Schemas", ["Schema", "Owner"], in: controller.window)
        users.show(.users)
        if let orphan = users.users.first(where: \.isOrphaned) {
            users.dropUser(orphan)
            let review = SQLServerChangeReview.shown
            check("sqlserver admin server: …and Drop… shows DROP USER in the database",
                  review?.changes.first?.database == "pugshop" && review?.changes.first?.script.contains("DROP USER [old_etl]") == true,
                  review?.changes.first?.script ?? "no review")
            review?.close()
        }
    }

    // MARK: Privileges

    private static func checkPrivilegesOnSample(controller: SQLServerWindowController, connection: RelationalOpenConnection, table: RelationalObjectRef) async {
        guard let model = controller.openPrivileges(of: .object(table)) else {
            check("sqlserver admin server: Privileges opens", false)
            return
        }
        model.load()
        _ = await waitFor { !model.rows.isEmpty && !model.principals.isEmpty }
        check("sqlserver admin server: Privileges lists everyone with a permission on a table, and the permissions a table takes",
              Set(model.principals.map(\.name)) == ["shop_app", "reporting", "order_clerks", "old_etl"] && model.rows.contains { $0.name == "SELECT" }
                  && model.cells["order_clerks"]?.state("SELECT") == .grantWithGrantOption && model.cells["old_etl"]?.state("DELETE") == .deny,
              model.principals.map(\.name).joined(separator: ", "))
        model.selectedPrincipal = "shop_app"
        let effective = await waitFor { model.effective != nil }
        check("sqlserver admin server: …with what the selected user has in effect", effective && model.effective?.contains("SELECT") == true)
        await noteSortable("Privileges", ["Permission", "Grant"], except: ["Grant", "With Grant", "Deny"], in: controller.window)
        model.selectedPrincipal = "order_clerks"
        _ = await waitFor { model.effectiveNote != nil }
        check("sqlserver admin server: …and why a role has none to show", model.effectiveNote?.contains("role") == true)
        model.cells["reporting", default: SQLServerPermissionCells()].setGrant("INSERT", true)
        model.cells["reporting", default: SQLServerPermissionCells()].setDeny("UPDATE", true)
        model.cells["old_etl", default: SQLServerPermissionCells()].setDeny("DELETE", false)
        let script = model.change.script
        check("sqlserver admin server: ticked boxes become GRANT and DENY, cleared ones REVOKE, and column permissions stay",
              script.contains("GRANT INSERT ON OBJECT::[dbo].[Orders] TO [reporting]") && script.contains("DENY UPDATE ON OBJECT::[dbo].[Orders] TO [reporting]")
                  && script.contains("REVOKE DELETE ON OBJECT::[dbo].[Orders] FROM [old_etl]") && !script.contains("audit_reader"),
              script)
        SampleSQLServer.recorder.clear()
        model.apply()
        if let review = SQLServerChangeReview.shown { _ = await review.run() }
        check("sqlserver admin server: …and Apply… runs them in the table's database",
              SampleSQLServer.recorder.requests.contains { $0.database == "pugshop" && $0.sql.contains("GRANT INSERT") },
              SampleSQLServer.recorder.sentSQL.joined(separator: " | "))
        // Names with colons and dots in them: each securable is a tab of its own (`RelationalTabIdentity` quotes each name).
        let pairs: [(SQLServerSecurable, SQLServerSecurable)] = [
            (.user(database: "a:b", name: "c"), .user(database: "a", name: "b:c")),
            (.object(RelationalObjectRef(database: "x", schema: "a.b", name: "c")), .object(RelationalObjectRef(database: "x", schema: "a", name: "b.c"))),
            (.database("a:b"), .schema(database: "a", name: "b")),
        ]
        let apart = pairs.map { one, other in SQLServerPrivilegesModel.identity(one) != SQLServerPrivilegesModel.identity(other) }
        let written = SQLServerPrivilegesModel.identity(.object(RelationalObjectRef(database: "pugshop", schema: "dbo", name: #"Or:d"ers"#)))
        check("sqlserver admin server: Privileges opens a tab of its own for each securable whose names hold colons or dots, so the database “a:b” with the user “c” "
              + "isn’t the database “a” with the user “b:c”, nor the schema “a.b” with the table “c” the schema “a” with the table “b.c”",
              apart == [true, true, true] && written == #"sqlserver.privileges:"OBJECT"."pugshop"."dbo"."Or:d\"ers""#, "\(apart) \(written)")
    }

    // MARK: Properties

    private static func checkPropertiesOnSample(controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        guard let server = controller.openServerProperties() else {
            check("sqlserver admin server: Server Properties opens", false)
            return
        }
        server.load()
        _ = await waitFor { server.overview != nil && !server.options.isEmpty }
        let remote = server.options.first { $0.name == "remote access" }
        let maxdop = server.options.first { $0.name == "max degree of parallelism" }
        check("sqlserver admin server: Server Properties shows the server and its settings, badging what waits for a restart or RECONFIGURE",
              server.overview?.name == "PUGSHOP-SQL" && server.options.count == 20 && remote?.needsRestart == true && maxdop?.needsReconfigure == true
                  && server.waitingCount == 3,
              "\(server.options.count) \(server.waitingCount)")
        server.pane = .settings
        await noteSortable("Server Properties", ["Setting", "Configured"], in: controller.window)
        server.pane = .general
        if let memory = server.options.first(where: { $0.name == "max server memory (MB)" }) {
            server.setText("8192", of: memory)
            let script = SQLServerServerProperties.configure(server.values, options: server.options).script
            check("sqlserver admin server: an edited setting becomes sp_configure and RECONFIGURE",
                  server.problems.isEmpty && script.contains("max server memory (MB)") && script.contains("8192") && script.contains("RECONFIGURE"), script)
            server.setText("lots", of: memory)
            check("sqlserver admin server: …and a value that isn't a number is refused", server.problems.contains { $0.contains("whole number") })
            server.edits = [:]
        }
        check("sqlserver admin server: the sign-in settings say why Linux can't change them with T-SQL", server.signInUnavailableReason != nil)

        guard let database = controller.openDatabaseProperties(of: "pugshop") else {
            check("sqlserver admin server: Database Properties opens", false)
            return
        }
        database.load()
        _ = await waitFor { database.properties != nil }
        check("sqlserver admin server: Database Properties shows a database's facts and options",
              database.properties?.value(of: .recoveryModel) == "FULL" && database.properties?.sizeMB == 612 && database.properties?.userCount == 4)
        if let recovery = database.properties?.options.first(where: { $0.option == .recoveryModel }) {
            database.setText("SIMPLE", of: recovery)
        }
        check("sqlserver admin server: …an edited option becomes ALTER DATABASE",
              database.optionChange.script.contains("ALTER DATABASE [pugshop] SET RECOVERY SIMPLE") && database.optionProblems.isEmpty,
              database.optionChange.script)
        if let snapshot = database.properties?.options.first(where: { $0.option == .readCommittedSnapshot }) {
            database.setText("ON", of: snapshot)
            database.others = .rollbackImmediate
        }
        check("sqlserver admin server: …and one that needs the database to itself says how others are treated",
              database.needsExclusiveAccess && database.optionChange.script.contains("WITH ROLLBACK IMMEDIATE"), database.optionChange.script)
        database.edits = [:]
        database.pane = .files
        _ = await waitFor { database.storage != nil }
        check("sqlserver admin server: Files lists the files and filegroups, read-only ones marked",
              database.storage?.files.count == 3 && database.storage?.filegroups.first { $0.name == "ARCHIVE" }?.isReadOnly == true
                  && database.storage?.files.first { $0.isLog }.map { $0.growth == .percent(10) && $0.maxSize == .unlimited } == true)
        await noteSortable("Files", ["File", "Kind", "Filegroup"], in: controller.window)
        await noteSortable("Filegroups", ["Filegroup", "Holds"], in: controller.window)
        database.pane = .changeTracking
        _ = await waitFor { database.changeTracking != nil }
        database.editedTracking.isEnabled = false
        check("sqlserver admin server: Change Tracking reads its retention, and turning it off is ALTER DATABASE",
              database.changeTracking?.retention == 2 && database.trackingChange.script.contains("CHANGE_TRACKING = OFF"), database.trackingChange.script)
        database.pane = .configurations
        _ = await waitFor { !database.configurations.isEmpty }
        check("sqlserver admin server: Scoped Configurations lists them, changed ones marked",
              database.configurations.count == 6 && database.configurations.contains { $0.isDefault == false })
        await noteSortable("Scoped Configurations", ["Configuration", "Value"], in: controller.window)
        await checkDatabasePropertiesProblemBar(database, window: controller.window)
    }

    // MARK: Table health

    private static func checkHealthOnSample(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        guard let model = controller.openTableHealth(of: "pugshop") else {
            check("sqlserver admin server: Table Health opens", false)
            return
        }
        _ = await waitFor { model.loaded.contains(.fragmentation) }
        check("sqlserver admin server: Table Health says what each index needs under the thresholds, small ones left alone",
              model.shownFragmentation.count == 3 && model.fragmentation.first { $0.index == "PK_Orders" }?.recommendation == .rebuild
                  && model.fragmentation.first { $0.index == "IX_Orders_Customer" }?.recommendation == .reorganize
                  && model.fragmentation.first { $0.index == "PK_OrderLines" }?.recommendation == SQLServerIndexAction.none,
              model.fragmentation.map { "\($0.index): \($0.recommendation)" }.joined(separator: ", "))
        await noteSortable("Fragmentation", ["Table", "Index", "Kind", "Fragmentation"], in: controller.window)
        model.maintainIndexes()
        let review = SQLServerChangeReview.shown
        let script = review?.changes.map(\.script).joined(separator: "\n") ?? ""
        check("sqlserver admin server: Maintain All… rebuilds and reorganizes as each index needs, online on this edition",
              script.contains("ALTER INDEX [PK_Orders] ON [dbo].[Orders] REBUILD") && script.contains("REORGANIZE") && script.contains("ONLINE = ON")
                  && !script.contains("PK_Customers"),
              script)
        review?.close()
        model.show(.statistics)
        _ = await waitFor { model.loaded.contains(.statistics) }
        check("sqlserver admin server: Statistics shows how much has changed since each was updated",
              model.statistics.count == 4 && (model.statistics.first { $0.table.name == "Invoices" }?.modificationRatio ?? 0) > 0.2)
        await noteSortable("Statistics", ["Table", "Statistics"], in: controller.window)
        model.show(.unused)
        _ = await waitFor { model.loaded.contains(.unused) }
        check("sqlserver admin server: Unused Indexes lists those nothing reads, since SQL Server started",
              model.shownUsage.map(\.index) == ["IX_Orders_Status", "IX_Invoices_Legacy"] && model.usage?.since != nil,
              model.shownUsage.map(\.index).joined(separator: ", "))
        await noteSortable("Unused Indexes", ["Table", "Index", "Reads"], in: controller.window)
        model.show(.missing)
        _ = await waitFor { model.loaded.contains(.missing) }
        await noteSortable("Missing Indexes", ["Table", "Equality"], in: controller.window)
        if let first = model.missing.first {
            model.createIndex(first)
            let create = SQLServerChangeReview.shown
            check("sqlserver admin server: Missing Indexes offers each suggestion's CREATE INDEX, in its database",
                  model.missing.count == 2 && create?.changes.first?.script.hasPrefix("CREATE") == true && create?.changes.first?.database == "pugshop",
                  create?.changes.first?.script ?? "no review")
            create?.close()
        }
        model.show(.integrity)
        _ = await waitFor { model.loaded.contains(.integrity) }
        check("sqlserver admin server: Integrity shows when the database last passed DBCC CHECKDB, and the error log's checks",
              model.lastGoodCheck.flatMap { $0 } != nil && model.checkEntries.count == 2, "\(model.checkEntries.count)")
        await noteSortable("Integrity", ["When", "What the error log says"], in: controller.window)
        SQLServerHealthSheets.checkIntegrity(of: "pugshop", connection: connection, over: controller.window)
        let check1 = SQLServerChangeReview.shown
        if let index = check1?.options.firstIndex(where: { $0.id == "physical" }) { check1?.options[index].isOn = true }
        check("sqlserver admin server: Check Integrity… shows DBCC CHECKDB with the options chosen",
              check1?.changes.first?.script.contains("DBCC CHECKDB (N'pugshop')") == true && check1?.changes.first?.script.contains("PHYSICAL_ONLY") == true,
              check1?.changes.first?.script ?? "no review")
        check1?.close()

        // The maintenance task editor, on a task as Save as Task… makes it.
        let task = TaskDefinition(name: "Self-Test Maintenance", job: .sqlServerMaintenance(SQLServerMaintenanceTask(connectionID: connection.id, databases: ["pugshop"])))
        app.tasks.save(task)
        defer { app.tasks.edit { $0.remove([task.id]) } }
        let editor = SQLServerMaintenanceTaskEditorState(task: task, model: app.tasks)
        check("sqlserver admin server: the maintenance task editor reads a task's databases, steps and thresholds",
              !editor.everyDatabase && editor.databaseNames == ["pugshop"] && editor.checksIntegrity && editor.rebuildAbove == 30 && editor.problems.isEmpty
                  && editor.connections.contains { $0.id == connection.id },
              editor.problems.joined(separator: " "))
        editor.reorganizeAbove = 40
        let threshold = editor.problems.contains { $0.contains("Rebuilding should start above") }
        editor.reorganizeAbove = 10
        editor.databases = "pugshop, analytics, PUGSHOP"
        editor.updatesStatistics = false
        let saved = editor.save()
        let edited: SQLServerMaintenanceTask? = if case .sqlServerMaintenance(let maintenance)? = app.tasks.library[task.id]?.job { maintenance } else { nil }
        check("sqlserver admin server: …refuses thresholds the wrong way round, and saves what was edited",
              threshold && saved && edited?.databases == ["pugshop", "analytics"] && edited?.reorganizeAbove == 10 && edited?.updatesStatistics == false,
              "\(String(describing: edited))")
    }

    // MARK: Logs and reports

    private static func checkLogsAndReportsOnSample(controller: SQLServerWindowController, connection: RelationalOpenConnection,
                                                    send: (Selector, Any?) -> Void) async {
        guard let logs = controller.openErrorLogs() else {
            check("sqlserver admin server: Error Logs opens", false)
            return
        }
        logs.start()
        _ = await waitFor { logs.hasLoaded && logs.archives.count == 3 }
        let dates = logs.entries.map(\.date)
        check("sqlserver admin server: Error Logs reads the current log newest first, with its archives",
              logs.entries.count == SampleSQLServerAdmin.logLines.count && dates == dates.sorted(by: >) && logs.archives.map(\.displayName).first == "Current",
              "\(logs.entries.count) \(logs.archives.count)")
        await noteSortable("Error Logs", ["Date", "Source", "Message"], in: controller.window)
        logs.searchText = "Login failed"
        logs.search()
        _ = await waitFor { logs.entries.count == 2 }
        check("sqlserver admin server: …searched by the server", logs.entries.count == 2 && logs.entries.allSatisfy { $0.message.contains("Login failed") },
              "\(logs.entries.count)")
        logs.cycle()
        let cycle = SQLServerChangeReview.shown
        check("sqlserver admin server: Start New Log… shows sp_cycle_errorlog", cycle?.changes.first?.script == "EXEC sys.sp_cycle_errorlog",
              cycle?.changes.first?.script ?? "no review")
        cycle?.close()

        send(#selector(SQLServerWindowController.showReport(_:)), SQLServerReport.serverDashboard.rawValue)
        let dashboard = controller.workspace.selectedTab?.model as? SQLServerReportModel
        _ = await waitFor { dashboard?.result != nil }
        let cpu = dashboard?.result?.sections.first { $0.chart != nil }
        check("sqlserver admin server: Reports ▸ Server Dashboard opens a report tab with its sections and a chart",
              dashboard?.report == .serverDashboard && dashboard?.result?.sections.count == 3 && cpu.map { !SQLServerReportModel.chartPoints($0).isEmpty } == true
                  && dashboard?.grids.count == 3,
              dashboard?.problem ?? "\(dashboard?.result?.sections.count ?? -1)")
        let memory = controller.openReport(.memoryConsumption)
        _ = await waitFor { memory?.result != nil }
        check("sqlserver admin server: …Memory Consumption with its pie chart of memory clerks",
              memory?.result?.sections.count == 4 && memory?.result?.sections[2].chart?.kind == .pie
                  && SQLServerReportModel.chartPoints(memory!.result!.sections[2]).count == 6,
              memory?.problem ?? "")
        let disk = controller.openReport(.diskUsageByTopTables, database: "pugshop")
        _ = await waitFor { disk?.result != nil }
        check("sqlserver admin server: …and a database's report in a tab of its own",
              disk?.tabIdentity == "sqlserver.report:diskUsageByTopTables:pugshop" && disk?.result?.sections.first?.table.rows.count == 5,
              disk?.problem ?? "")
    }

    // MARK: Topology

    private static func checkTopologyOnSample(controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        let governor = controller.openTopology(.resourceGovernor)
        governor?.load()
        _ = await waitFor { governor?.hasLoaded == true }
        check("sqlserver admin server: Resource Governor shows its classifier, pools and workload groups, read-only",
              governor?.resourceGovernor.map { $0.isEnabled && $0.pools.count == 3 && $0.groups.count == 3 && $0.classifier == "dbo.rg_classifier" } == true)
        await noteSortable("Resource Pools", ["Pool", "CPU", "Memory"], in: controller.window)
        await noteSortable("Workload Groups", ["Workload Group", "Pool"], in: controller.window)
        let alwaysOn = controller.openTopology(.alwaysOn)
        alwaysOn?.load()
        _ = await waitFor { alwaysOn?.hasLoaded == true }
        check("sqlserver admin server: Always On says when it's off", alwaysOn?.alwaysOn?.isHadrEnabled == false)
        let linked = controller.openTopology(.linkedServers)
        linked?.load()
        _ = await waitFor { linked?.hasLoaded == true }
        if let server = linked?.linkedServers.first { linked?.test(server) }
        let tested = await waitFor { linked?.tests["ARCHIVE01"] != nil }
        check("sqlserver admin server: Linked Servers lists them with their logins, and Test Connection asks one to answer",
              linked?.linkedServers.first?.logins.count == 2 && tested && linked?.tests["ARCHIVE01"]?.succeeded == true)
        await noteSortable("Linked Servers", ["Linked Server", "Product"], except: ["Test"], in: controller.window)
    }

    // MARK: Azure SQL Database

    private static func checkAzureOnSample(controller: SQLServerWindowController) async {
        let workspace = controller.workspace
        guard let azure = workspace.connections.first(where: { $0.isAzureSQLDatabase && $0.sqlServerSession != nil }) else {
            check("sqlserver admin server: an Azure SQL Database sample connection is open", false)
            return
        }
        workspace.treeSelection = .connection(azure.id)
        defer { workspace.treeSelection = workspace.connections.first.map { .connection($0.id) } }
        check("sqlserver admin server: on Azure SQL Database, Azure Settings is on and Error Logs off, saying why",
              controller.canPerform(#selector(SQLServerWindowController.showAzureSettings(_:)))
                  && !controller.canPerform(#selector(SQLServerWindowController.showErrorLogs(_:)))
                  && controller.unavailableReason(of: #selector(SQLServerWindowController.showErrorLogs(_:))) != nil)
        guard let model = controller.openAzureSettings() else {
            check("sqlserver admin server: Azure Settings opens", false)
            return
        }
        _ = await waitFor { model.loaded.contains(.firewall) }
        check("sqlserver admin server: Azure Settings lists the server's and the database's firewall rules",
              model.serverRules.count == 2 && model.databaseRules.count == 1 && model.serverRules.contains(where: \.allowsAzureServices))
        await noteSortable("Firewall", ["Rule", "For"], in: controller.window)
        if let rule = model.databaseRules.first {
            model.deleteRule(rule)
            let review = SQLServerChangeReview.shown
            check("sqlserver admin server: …and deleting one shows its procedure in the database",
                  review?.changes.first?.script.contains("sp_delete_database_firewall_rule") == true && review?.changes.first?.database == model.database,
                  review?.changes.first?.script ?? "no review")
            review?.close()
        }
        model.show(.resources)
        _ = await waitFor { model.loaded.contains(.resources) }
        check("sqlserver admin server: …its resource use over the last hour and day", !model.recent.isEmpty && model.history.count == 96)
        model.show(.scale)
        _ = await waitFor { model.loaded.contains(.scale) }
        check("sqlserver admin server: …its service objective and operations", model.objective?.serviceObjective == "GP_S_Gen5_2" && model.operations.count == 1)
        model.show(.tuning)
        _ = await waitFor { model.loaded.contains(.tuning) }
        check("sqlserver admin server: …automatic tuning with its recommendations",
              model.tuning?.options.count == 4 && model.tuning?.recommendations.count == 1 && model.tuning?.actualMode == "AUTO")
        await noteSortable("Automatic Tuning", ["Option", "Wanted"], in: controller.window)
        await noteSortable("Recommendations", ["Recommendation", "Why"], in: controller.window)
        model.show(.replication)
        _ = await waitFor { model.loaded.contains(.replication) }
        check("sqlserver admin server: …and geo-replication", model.links.first?.partnerServer == "pugshop-dr")
        await noteSortable("Geo-Replication", ["Partner", "This Database Is"], in: controller.window)
    }

    // MARK: Against a real server

    static func checkSQLServerAdminServer(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        guard let session = connection.sqlServerSession else {
            check("sqlserver admin server: the live connection is connected", false)
            return
        }
        let workspace = controller.workspace
        let tabsBefore = Set(workspace.tabs.map(\.id))
        let database = "puggledb_t_admin"
        let login = "puggledb_t_login"
        defer {
            SQLServerChangeReview.shown?.close()
            workspace.closeTabs { !tabsBefore.contains($0.id) }
            workspace.treeSelection = .connection(connection.id)
        }
        /// Runs changes as the sheets do; true when every one was applied.
        func apply(_ changes: [SQLServerAdminChange], _ what: String) async -> Bool {
            let runner = SQLServerChangeRunner()
            let ok = await runner.run(changes, on: connection, risk: .edit, title: what, action: "Apply", window: controller.window)
            if !ok { print("SELFTEST NOTE \(what): \(runner.problem ?? "")") }
            return ok
        }
        let cleanUp = [SQLServerAdminChange(batches: ["""
            IF DB_ID(N'\(database)') IS NOT NULL BEGIN ALTER DATABASE [\(database)] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [\(database)]; END
            """, "IF SUSER_ID(N'\(login)') IS NOT NULL DROP LOGIN [\(login)]"], database: "master")]
        _ = await apply(cleanUp, "Leftovers")
        defer { Task { _ = try? await cleanUp[0].apply(session: session) } }

        // Server Status
        if let status = controller.openServerStatus(.charts) {
            await status.tick()
            try? await Task.sleep(for: .milliseconds(1200))
            await status.tick()
            check("sqlserver admin server: live Server Status draws its charts from two readings",
                  status.latestRates?.processorTime != nil && !status.batchChart.points.isEmpty, status.chartProblem ?? "")
            status.show(.processes)
            await status.tick()
            check("sqlserver admin server: live Processes lists the sessions, PuggleDB's own marked and not killable",
                  status.processes.contains { $0.isOwnSession && SQLServerServerStatus.killRefusal(for: $0) != nil } && status.processesProblem == nil,
                  status.processesProblem ?? "")
            status.show(.waits)
            await status.tick()
            try? await Task.sleep(for: .milliseconds(1200))
            await status.tick()
            check("sqlserver admin server: live Waits works out rates by category", !status.waitRates.isEmpty, status.waitsProblem ?? "")
            status.show(.files)
            await status.tick()
            try? await Task.sleep(for: .milliseconds(1200))
            await status.tick()
            check("sqlserver admin server: live File I/O lists every database file", status.fileRates.contains { $0.file.database == "master" }, status.filesProblem ?? "")
            status.show(.locks)
            await status.tick()
            check("sqlserver admin server: live Locks reads the lock list", status.hasLoadedLocks && status.locksProblem == nil, status.locksProblem ?? "")
            status.close()
        }

        // Security: a login, a database, its user and permissions
        let editor = SQLServerLoginEditor(connection: connection, existing: nil)
        editor.draft.name = login
        editor.draft.password = "Pug-Test-Login-1"
        editor.confirmPassword = "Pug-Test-Login-1"
        editor.draft.checksPolicy = false
        let loginMade = await apply(editor.changes, "Create the login")
        let databaseMade = await apply([SQLServerAdminChange(batches: ["CREATE DATABASE [\(database)]"], database: "master")], "Create the database")
        let created = loginMade && databaseMade
        let logins = (try? await SQLServerSecurity.logins(session: session)) ?? []
        check("sqlserver admin server: live, the login sheet's CREATE LOGIN makes the login", created && logins.contains { $0.name == login })
        if let made = logins.first(where: { $0.name == login }) {
            let mapping = SQLServerLoginMapping(database: database, user: login, defaultSchema: "dbo", roles: ["db_datareader"])
            let mapped = await apply([SQLServerSecurity.remapLogin(login, from: SQLServerLoginMapping(database: database), to: mapping)], "Map the login")
            let read = try? await SQLServerSecurity.loginMapping(for: made, in: database, session: session)
            check("sqlserver admin server: live, User Mapping makes its user, with its role, in the database",
                  mapped && read?.user == login && read?.roles == ["db_datareader"], "\(String(describing: read))")
            var draft = SQLServerLoginDraft(made)
            draft.isEnabled = false
            _ = await apply([SQLServerSecurity.alterLogin(made, to: draft, server: session.server)], "Disable the login")
            let disabled = ((try? await SQLServerSecurity.logins(session: session)) ?? []).first { $0.name == login }?.isDisabled
            check("sqlserver admin server: live, the Status page disables the login", disabled == true)
        }
        let tableMade = await apply([SQLServerAdminChange(batches: ["CREATE TABLE dbo.puggledb_t_table (id int NOT NULL PRIMARY KEY, name nvarchar(40) NULL)",
                                                                    "INSERT INTO dbo.puggledb_t_table (id, name) SELECT TOP (2000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), N'pug' FROM sys.all_columns"],
                                                          database: database)], "Make a table")
        let tableRef = RelationalObjectRef(database: database, schema: "dbo", name: "puggledb_t_table")
        if tableMade, let privileges = controller.openPrivileges(of: .object(tableRef)) {
            var cells = SQLServerPermissionCells()
            cells.setGrant("SELECT", true)
            cells.setDeny("DELETE", true)
            privileges.cells[login] = cells
            let granted = await apply([privileges.change], "Grant")
            let read = (try? await SQLServerSecurity.permissions(on: .object(tableRef), session: session)) ?? []
            let effective = (try? await SQLServerSecurity.effectivePermissions(on: .object(tableRef), for: .user(login), session: session)) ?? []
            check("sqlserver admin server: live, Privileges grants and denies on a table, and the user has SELECT in effect",
                  granted && read.contains { $0.grantee == login && $0.permission == "SELECT" && $0.state == .grant }
                      && read.contains { $0.grantee == login && $0.permission == "DELETE" && $0.state == .deny }
                      && effective.contains { $0.permission == "SELECT" } && !effective.contains { $0.permission == "DELETE" },
                  read.map { "\($0.grantee) \($0.permission) \($0.state)" }.joined(separator: ", "))
        }

        // Properties
        if let properties = try? await SQLServerDatabaseSettings.properties(of: database, session: session) {
            let changed = await apply([SQLServerDatabaseSettings.alterOptions(of: database, from: properties, changes: [.recoveryModel: "SIMPLE"],
                                                                              server: session.server)], "Recovery model")
            let after = try? await SQLServerDatabaseSettings.properties(of: database, session: session)
            check("sqlserver admin server: live, Database Properties changes an option and reads it back",
                  changed && after?.value(of: .recoveryModel) == "SIMPLE" && after?.sizeMB != nil)
        }
        let storage = try? await SQLServerDatabaseSettings.storage(of: database, session: session)
        check("sqlserver admin server: live, Files lists the database's files and filegroups",
              storage?.files.contains(where: \.isLog) == true && storage?.filegroups.contains { $0.name == "PRIMARY" && $0.isDefault } == true)
        let options = (try? await SQLServerServerProperties.configurationOptions(session: session)) ?? []
        check("sqlserver admin server: live, Server Properties reads every setting with its default", options.count > 50
              && options.first { $0.name == "max server memory (MB)" }?.defaultValue == 2_147_483_647, "\(options.count)")

        // Health
        let fragmentation = (try? await SQLServerHealth.indexFragmentation(in: database, mode: .sampled, session: session)) ?? []
        check("sqlserver admin server: live, Table Health reads an index's fragmentation and page density",
              fragmentation.contains { $0.table.name == "puggledb_t_table" && $0.pageDensityPercent != nil }, "\(fragmentation.count)")
        let rebuilt = await apply([SQLServerHealth.indexMaintenance(fragmentation.filter { $0.table.name == "puggledb_t_table" }, action: .rebuild,
                                                                    server: session.server)], "Rebuild")
        let updated = await apply([SQLServerHealth.updateStatistics(of: tableRef, sample: .fullScan)], "Update statistics")
        check("sqlserver admin server: live, Rebuild Indexes… and Update Statistics… run", rebuilt && updated)
        let integrity = try? await SQLServerHealth.checkIntegrity(of: database, session: session)
        check("sqlserver admin server: live, Check Integrity… runs DBCC CHECKDB and finds nothing wrong",
              integrity.map { !$0.foundProblems } == true, integrity?.summary ?? "didn't run")

        // Logs, reports and topology
        if let logs = controller.openErrorLogs() {
            logs.start()
            _ = await waitFor(15) { logs.hasLoaded }
            check("sqlserver admin server: live Error Logs reads the log, newest first",
                  !logs.entries.isEmpty && logs.entries.map(\.date) == logs.entries.map(\.date).sorted(by: >), logs.problem ?? "")
        }
        let dashboard = try? await SQLServerReports.run(.serverDashboard, session: session)
        let disk = try? await SQLServerReports.run(.diskUsageByTopTables, database: database, session: session)
        check("sqlserver admin server: live reports run", dashboard?.sections.isEmpty == false
              && disk?.sections.first?.table.rows.contains { $0.contains("puggledb_t_table") } == true)
        let governor = try? await SQLServerTopology.resourceGovernor(session: session)
        let alwaysOn = try? await SQLServerTopology.alwaysOn(session: session)
        check("sqlserver admin server: live Resource Governor and Always On read",
              governor?.pools.contains { $0.name == "default" } == true && alwaysOn != nil)

        let cleaned = await apply(cleanUp, "Clean up")
        let left = ((try? await SQLServerSecurity.logins(session: session)) ?? []).contains { $0.name == login }
        check("sqlserver admin server: live, everything it made is gone", cleaned && !left)
    }
}
#endif
