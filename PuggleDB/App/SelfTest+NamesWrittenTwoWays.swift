#if DEBUG
import AppKit
import OSLog
import PuggleDBKit
import SwiftUI
import os

/// Checks of the pickers and fields that choose a database, or a column, by its name, when two names differ only in how
/// an accent is written (`é`, and `e` with U+0301): to MySQL and PostgreSQL, and to SQL Server under a binary collation,
/// those are two databases, so each must be a choice of its own, and choosing one after the other a change that what
/// shows it sees. SwiftUI says in this process's
/// log when two of a picker's choices share an ID, or its selection has no tag, so the checks read it there. Part of the
/// main self-test (`-DBSelfTest YES`, or `-DBSelfTestOnly` with the kind).
extension SelfTest {
    // MARK: Names written two ways

    /// A name with `é` written as one scalar, and the same name with `e` and U+0301.
    static func writtenTwoWays(_ start: String, _ end: String = "") -> (composed: String, decomposed: String) {
        (start + "\u{E9}" + end, start + "e" + "\u{301}" + end)
    }

    /// Whether a change `write` makes is seen by what reads with `read`, as a view showing it (or its `onChange`) is.
    static func isSeen(_ read: () -> Void, changedBy write: () -> Void) -> Bool {
        let seen = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking(read) { seen.withLock { $0 = true } }
        write()
        return seen.withLock { $0 }
    }

    /// Lays a view out in a window that's never on screen, and lets it appear, so that SwiftUI builds its pickers.
    static func layOutOffscreen(_ view: some View, size: NSSize = NSSize(width: 900, height: 700)) async {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))
        window.contentView = nil
    }

    /// What SwiftUI has said since `start` about a picker or a list set up wrong (one ID for two of its choices, a
    /// selection none of its tags has), naming `name` written either way: it says so in this process's log.
    static func swiftUIComplaints(since start: Date, naming name: (composed: String, decomposed: String)) -> [String] {
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier),
              let entries = try? store.getEntries(at: store.position(date: start), matching: NSPredicate(format: "subsystem == %@", "com.apple.SwiftUI"))
        else { return ["This process’s log couldn’t be read."] }
        return entries.compactMap { $0 as? OSLogEntryLog }.filter { $0.date >= start }.map(\.composedMessage)
            .filter { $0.contains(name.composed) || $0.contains(name.decomposed) }
    }

    /// A name's UTF-8 bytes, to tell apart two names that `==` takes for one.
    private static func bytes(_ name: String?) -> [UInt8] { Array((name ?? "").utf8) }

    // MARK: MySQL

    /// MySQL's pickers of databases, on a made-up server with two databases whose names differ only in how an accent is
    /// written: the toolbar's and Connection ▸ Use Database ▸, the Privileges sheet's, Set Up IAM Sign-In…'s, Compare
    /// Plans', Test Connection's Open This Database, and the import's database field.
    static func checkMySQLNamesWrittenTwoWays(app: AppModel, controller: MySQLWindowController) async {
        let workspace = controller.workspace
        let tabsBefore = Set(workspace.tabs.map(\.id)), selectionBefore = workspace.treeSelection
        let shop = writtenTwoWays("puggledb_t_caf")
        let server = MadeUpMySQLServer("Self-Test Names Written Two Ways")
        server.setDatabases([RelationalDatabase(name: shop.composed), RelationalDatabase(name: shop.decomposed)])
        let listed = [shop.composed, shop.decomposed]
        server.respond { sql in
            guard sql.contains("FROM information_schema.SCHEMATA ORDER BY") else { return [] }
            return MadeUpMySQLServer.rows(["name", "character_set", "collation", "encryption"],
                                          listed.map { name -> RelationalRow in [name, "utf8mb4", "utf8mb4_0900_ai_ci", "NO"] })
        }
        guard let connection = await server.connect(app: app, in: workspace) else {
            check("mysql window: a made-up server with two databases whose names differ only in how an accent is written connects", false)
            return
        }
        await checkMySQLToolbarNames(controller, server: server, connection: connection, shop: shop)
        await checkMySQLGrantEditorNames(server: server, connection: connection, shop: shop)
        await checkMySQLSheetNames(app: app, connection: connection, shop: shop)
        workspace.closeTabs { !tabsBefore.contains($0.id) }
        workspace.disconnect(server.saved.id)
        await app.library.delete([server.saved.id])
        workspace.treeSelections = []
        workspace.treeSelection = selectionBefore
    }

    /// The toolbar's database picker and Connection ▸ Use Database ▸: each name a choice of its own, the one in front
    /// offered and checked alone, and choosing the other selects it in the explorer, or moves the console in front to it.
    private static func checkMySQLToolbarNames(_ controller: MySQLWindowController, server: MadeUpMySQLServer, connection: RelationalOpenConnection,
                                               shop: (composed: String, decomposed: String)) async {
        let workspace = controller.workspace
        // Only the one written the other way listed: the one in front is offered too.
        server.setDatabases([RelationalDatabase(name: shop.composed)])
        await connection.refreshDatabases()
        let offered = MySQLWindowController.databaseChoices(for: connection, including: shop.decomposed).user
        check("mysql window: the toolbar offers the database in front when only one whose name is written the other way is listed",
              offered.map(bytes) == [bytes(shop.decomposed), bytes(shop.composed)], "\(offered.count) offered")
        server.setDatabases([RelationalDatabase(name: shop.composed), RelationalDatabase(name: shop.decomposed)])
        await connection.refreshDatabases()
        await connection.loadExplorerRoots()
        if let folder = connection.explorerRoots?.first(where: { $0.kind == MySQLExplorerKind.databases.rawValue }) {
            await connection.loadChildren(of: folder)
        }

        // The picker, with the explorer's selection in front.
        workspace.selectedTabID = nil
        workspace.treeSelection = .node(connection.id, controller.databaseNode(named: shop.composed, in: connection))
        let start = Date()
        await layOutOffscreen(MySQLDatabaseToolbarView(workspace: workspace) { _ in }, size: NSSize(width: 320, height: 40))
        let complaints = swiftUIComplaints(since: start, naming: shop)
        check("mysql window: the toolbar’s database picker gives two databases whose names differ only in how an accent is written a choice each",
              complaints.isEmpty, complaints.first ?? "")
        let menu = MySQLDatabaseMenu.makeMenu()
        MySQLDatabaseMenu.shared.menuNeedsUpdate(menu)
        let checked = menu.items.filter { $0.state == .on }.map(\.title)
        check("mysql window: Connection ▸ Use Database ▸ checks the database in front, not the one whose name is written the other way",
              checked.map(bytes) == [bytes(shop.composed)], "\(checked.count) checked of \(menu.items.count)")

        // Nothing working in a database in front: the explorer selects the one chosen.
        controller.chooseDatabase(shop.decomposed)
        let selected = workspace.treeSelection?.database
        check("mysql window: choosing in the toolbar the database whose name is written the other way selects it in the explorer",
              bytes(selected) == bytes(shop.decomposed), "\(bytes(selected).count) bytes, explorer’s nodes \(connection.explorerChildren.count)")

        // A console in front: it moves to the one chosen, with USE.
        let console = workspace.openConsole(in: connection, database: shop.composed)
        _ = await waitFor(5) { console.connectionState == .ready }
        server.forgetSent()
        controller.chooseDatabase(shop.decomposed)
        let use = bytes("USE `" + shop.decomposed + "`")
        let moved = await waitFor(5) { server.sent.contains { bytes($0) == use } }
        check("mysql window: choosing in the toolbar the database whose name is written the other way moves the console in front to it",
              moved && bytes(console.database) == bytes(shop.decomposed), server.sent.joined(separator: "; "))
    }

    /// The Privileges sheet's Add row: each database a choice of its own, and choosing the other one lists its tables.
    private static func checkMySQLGrantEditorNames(server: MadeUpMySQLServer, connection: RelationalOpenConnection,
                                                   shop: (composed: String, decomposed: String)) async {
        let grantee = MySQLAccountName(user: "puggledb_t_names")
        let editor = MySQLGrantEditorState(grantee: grantee, isRole: false, connection: connection,
                                           original: [MySQLGrant(grantee: grantee, level: .global, privileges: ["SELECT"])],
                                           dynamicPrivileges: [], partialRevokes: false, revoked: [], focus: nil, database: shop.composed)
        let start = Date()
        await layOutOffscreen(MySQLGrantEditorSheet(state: editor))
        let complaints = swiftUIComplaints(since: start, naming: shop)
        check("mysql admin: the Privileges sheet’s database picker gives two databases whose names differ only in how an accent is written a choice each",
              complaints.isEmpty, complaints.first ?? "")
        func tableReadings() -> Int { server.sent.filter { $0.contains("FROM information_schema.TABLES WHERE TABLE_SCHEMA") }.count }
        editor.newKind = .table
        _ = await waitFor(5) { tableReadings() > 0 }
        server.forgetSent()
        let seen = isSeen({ _ = editor.newDatabase }) { editor.newDatabase = shop.decomposed }
        let read = await waitFor(5) { tableReadings() > 0 }
        check("mysql admin: choosing in the Privileges sheet the database whose name is written the other way shows it, and lists its tables",
              seen && read && bytes(editor.newDatabase) == bytes(shop.decomposed), "seen: \(seen), tables read: \(read)")
    }

    /// Set Up IAM Sign-In…, Compare Plans, Test Connection's Open This Database and the import: each database a choice of
    /// its own, and choosing the other one a change what shows it sees.
    private static func checkMySQLSheetNames(app: AppModel, connection: RelationalOpenConnection, shop: (composed: String, decomposed: String)) async {
        let iam = AuroraIAMSetupModel(connection: connection, userName: "puggledb_t_iam")
        iam.database = shop.composed
        var start = Date()
        await layOutOffscreen(AuroraIAMSetupSheet(model: iam))
        var complaints = swiftUIComplaints(since: start, naming: shop)
        check("mysql aurora: Set Up IAM Sign-In…’s database picker gives two databases whose names differ only in how an accent is written a choice each",
              complaints.isEmpty, complaints.first ?? "")
        check("mysql aurora: choosing in Set Up IAM Sign-In… the database whose name is written the other way changes the statements it shows",
              isSeen({ _ = iam.database }) { iam.database = shop.decomposed } && bytes(iam.grants.first?.level.database) == bytes(shop.decomposed))

        let plans = RelationalComparePlansModel(connection: connection, documents: [], startingWith: nil, database: shop.composed)
        plans.first.source = .stored
        start = Date()
        await layOutOffscreen(RelationalComparePlansSheet(model: plans))
        complaints = swiftUIComplaints(since: start, naming: shop)
        check("mysql plans: Compare Plans’ database picker gives two databases whose names differ only in how an accent is written a choice each",
              complaints.isEmpty, complaints.first ?? "")
        check("mysql plans: choosing in Compare Plans the database whose name is written the other way is a change it sees",
              isSeen({ _ = plans.first.database }) { plans.first.database = shop.decomposed })

        var draft = MySQLConnectionDraft(kind: .mySQL)
        draft.user = "admin"
        let editor = MySQLConnectionEditorState(app: app, draft: draft, isNew: true, connector: MadeUpDatabaseLister(databases: [shop.composed, shop.decomposed]),
                                                environment: [:])
        editor.test()
        _ = await waitFor(5) { !editor.isTesting }
        start = Date()
        await layOutOffscreen(MySQLTestConnectionView(editor: editor), size: NSSize(width: 600, height: 500))
        complaints = swiftUIComplaints(since: start, naming: shop)
        check("mysql connect: Test Connection’s Open This Database gives two databases whose names differ only in how an accent is written a choice each",
              complaints.isEmpty, complaints.first ?? "")

        guard let session = connection.session else { return }
        let state = RelationalImportState(connection: connection, session: session, database: shop.composed, schema: nil, table: nil, app: app,
                                          closer: SheetCloser())
        check("mysql transfer: choosing in the import’s database field the one whose name is written the other way is a change it sees, so it lists its tables",
              isSeen({ _ = state.database }) { state.database = shop.decomposed })
    }

    // MARK: SQL Server

    /// Test Connection's Open This Database, for a SQL Server connection: each database a choice of its own.
    static func checkSQLServerOfferNamesWrittenTwoWays(app: AppModel) async {
        let shop = writtenTwoWays("puggledb_t_offer_caf")
        var draft = SQLServerConnectionDraft()
        draft.user = "pug"
        let editor = SQLServerConnectionEditorState(app: app, draft: draft, isNew: true, connector: MadeUpDatabaseLister(databases: [shop.composed, shop.decomposed]))
        editor.test()
        _ = await waitFor(5) { !editor.isTesting }
        let start = Date()
        await layOutOffscreen(SQLServerTestConnectionView(editor: editor), size: NSSize(width: 600, height: 500))
        let complaints = swiftUIComplaints(since: start, naming: shop)
        check("sqlserver connect: Test Connection’s Open This Database gives two databases whose names differ only in how an accent is written a choice each",
              complaints.isEmpty, complaints.first ?? "")
    }

    /// Whether `text` holds `part` as written, byte by byte (`contains` takes either way of writing an accent).
    private static func holds(_ text: String, _ part: String) -> Bool {
        let bytes = Array(text.utf8), wanted = Array(part.utf8)
        return bytes.indices.contains { bytes[$0...].starts(with: wanted) }
    }

    /// SQL Server's database pickers, on the sample server's `twinsHost`, whose binary collation keeps apart two
    /// databases whose names differ only in how an accent is written (`SampleSQLServer.twinDatabases`): Back Up's,
    /// Restore's history, a job step's, Server Status' query source, a login's default database and user mapping, and the
    /// backup task editor's menu each give both a choice of their own, and choosing the other is a change that what shows
    /// it sees, made in that database; Table Health shows each one's own last good integrity check and checks in the error
    /// log; each is found by its own name, and a connection to one lists that one alone. The connections are gone again
    /// afterwards.
    static func checkSQLServerPickerNamesWrittenTwoWays(app: AppModel, controller: SQLServerWindowController) async {
        let workspace = controller.workspace
        let selectionBefore = workspace.treeSelection
        let shop = (composed: SampleSQLServer.twinDatabases[0].name, decomposed: SampleSQLServer.twinDatabases[1].name)
        let twins = SampleSQLServer.connection("Self-Test SQL Server Names Written Two Ways", color: .orange, host: SampleSQLServer.twinsHost)
        try? await app.library.save(twins, secrets: ConnectionSecrets())
        let connection = workspace.connect(twins)
        if await waitFor(10, { connection.session != nil && connection.databases != nil }) {
            let listed = (connection.databases ?? []).filter { [shop.composed, shop.decomposed].containsByScalars($0.name) }
            check("sqlserver window: a server whose binary collation keeps apart two databases whose names differ only in how an accent is written lists "
                  + "both, and takes them for two",
                  listed.count == 2 && !connection.isSameDatabase(shop.composed, shop.decomposed) && connection.isSameDatabase(shop.decomposed, shop.decomposed)
                      && connection.isSameDatabase("pugshop", "pugshop") && !connection.isSameDatabase("pugshop", "PUGSHOP"),
                  "\(listed.count) listed")
            let found = (composed: connection.database(shop.composed)?.name, decomposed: connection.database(shop.decomposed)?.name)
            check("sqlserver window: each of two databases whose names differ only in how an accent is written, which a binary collation keeps apart, is "
                  + "found by its own name",
                  bytes(found.composed) == bytes(shop.composed) && bytes(found.decomposed) == bytes(shop.decomposed),
                  "\(bytes(found.composed).count) and \(bytes(found.decomposed).count) bytes")
            await checkSQLServerOwnTwinDatabase(app: app, workspace: workspace, shop: shop)
            await checkSQLServerBackUpAndRestoreTwins(connection: connection, shop: shop)
            await checkSQLServerJobAndTaskTwins(app: app, connection: connection, shop: shop)
            await checkSQLServerStatusAndLoginTwins(connection: connection, shop: shop)
            await checkSQLServerTableHealthTwins(connection: connection, shop: shop)
        } else {
            check("sqlserver window: the sample server with two databases whose names differ only in how an accent is written connects", false,
                  connection.databasesError ?? "\(connection.state)")
        }
        workspace.disconnect(twins.id)
        await app.library.delete([twins.id])
        workspace.treeSelection = selectionBefore
    }

    /// A connection to one of the two, which doesn't show every database, lists that one alone.
    private static func checkSQLServerOwnTwinDatabase(app: AppModel, workspace: RelationalWorkspaceModel, shop: (composed: String, decomposed: String)) async {
        let own = SampleSQLServer.connection("Self-Test SQL Server Own Database Written Two Ways", database: shop.decomposed, color: .orange,
                                             host: SampleSQLServer.twinsHost, showsAllDatabases: false)
        try? await app.library.save(own, secrets: ConnectionSecrets())
        let connection = workspace.connect(own)
        let connected = await waitFor(10) { connection.session != nil && connection.databases != nil }
        let names = connection.databases?.map(\.name) ?? []
        check("sqlserver window: a connection to one of two databases whose names differ only in how an accent is written, which a binary collation "
              + "keeps apart, lists that one alone",
              connected && names.count == 1 && bytes(names.first) == bytes(shop.decomposed), connection.databasesError ?? "\(names.count) listed")
        workspace.disconnect(own.id)
        await app.library.delete([own.id])
    }

    /// Back Up's database and Restore's history database: a choice each, and choosing the other reads its facts or its
    /// history, the restore's target following it.
    private static func checkSQLServerBackUpAndRestoreTwins(connection: RelationalOpenConnection, shop: (composed: String, decomposed: String)) async {
        let backup = SQLServerBackupSheetModel(connection: connection, database: shop.composed, controller: nil)
        var start = Date()
        await layOutOffscreen(SQLServerBackupSheet(model: backup))
        var complaints = swiftUIComplaints(since: start, naming: shop)
        check("sqlserver admin data: Back Up’s database picker gives two databases whose names differ only in how an accent is written a choice each",
              complaints.isEmpty && backup.databaseNames.filter { [shop.composed, shop.decomposed].containsByScalars($0) }.count == 2,
              complaints.first ?? "\(backup.databaseNames.count) choices")
        SampleSQLServer.recorder.clear()
        let backupSeen = isSeen({ _ = backup.database }) { backup.database = shop.decomposed }
        let factsRead = await waitFor(5) { SampleSQLServer.recorder.sentSQL.contains { holds($0, "d.name = N'" + shop.decomposed + "'") } }
        check("sqlserver admin data: choosing in Back Up the database whose name is written the other way is a change it sees, and backs that one up",
              backupSeen && factsRead && bytes(backup.options.database) == bytes(shop.decomposed), "seen: \(backupSeen), facts read: \(factsRead)")

        let restore = SQLServerRestoreSheetModel(connection: connection, database: shop.composed, controller: nil)
        start = Date()
        await layOutOffscreen(SQLServerRestoreSheet(model: restore))
        complaints = swiftUIComplaints(since: start, naming: shop)
        check("sqlserver admin data: Restore’s history database picker gives two databases whose names differ only in how an accent is written a choice each",
              complaints.isEmpty && restore.databaseNames.filter { [shop.composed, shop.decomposed].containsByScalars($0) }.count == 2,
              complaints.first ?? "\(restore.databaseNames.count) choices")
        SampleSQLServer.recorder.clear()
        let restoreSeen = isSeen({ _ = restore.historyDatabase }) { restore.historyDatabase = shop.decomposed }
        let historyRead = await waitFor(5) { SampleSQLServer.recorder.sentSQL.contains { holds($0, "database_name = N'" + shop.decomposed + "'") } }
        check("sqlserver admin data: choosing in Restore the database whose name is written the other way reads its history, and restores into it",
              restoreSeen && historyRead && bytes(restore.target) == bytes(shop.decomposed),
              "seen: \(restoreSeen), history read: \(historyRead), target \(bytes(restore.target).count) bytes")
    }

    /// A job step's database and the backup task editor's menu: a choice each, and choosing the other is what the job,
    /// or the task, runs in.
    private static func checkSQLServerJobAndTaskTwins(app: AppModel, connection: RelationalOpenConnection, shop: (composed: String, decomposed: String)) async {
        let job = SQLServerJobSheetModel(connection: connection, details: nil) { _ in }
        job.draft.name = "puggledb_t_names"
        job.updateStep { $0.database = shop.composed }
        job.page = .steps
        var start = Date()
        await layOutOffscreen(SQLServerJobSheet(model: job))
        var complaints = swiftUIComplaints(since: start, naming: shop)
        check("sqlserver admin data: a job step’s database picker gives two databases whose names differ only in how an accent is written a choice each",
              complaints.isEmpty, complaints.first ?? "")
        let stepSeen = isSeen({ _ = job.selectedStep?.database }) { job.updateStep { $0.database = shop.decomposed } }
        check("sqlserver admin data: choosing for a job step the database whose name is written the other way is a change it sees, and the step runs there",
              stepSeen && holds(job.sql, "@database_name = N'" + shop.decomposed + "'") && !holds(job.sql, shop.composed), "seen: \(stepSeen)")

        let task = TaskDefinition(name: "puggledb_t_names", job: .sqlServerBackup(SQLServerBackupTask(connectionID: connection.id, database: shop.composed)))
        app.tasks.save(task)
        defer { app.tasks.edit { $0.remove([task.id]) } }
        let tasks = TasksWindowState(model: app.tasks)
        tasks.selection = [task.id]
        tasks.editSQLServerBackupTask()
        guard let editor = tasks.editingSQLServerBackup else {
            check("sqlserver admin data: the backup task editor’s menu gives two databases whose names differ only in how an accent is written a choice each", false)
            return
        }
        start = Date()
        await layOutOffscreen(SQLServerBackupTaskEditor(state: editor, close: {}), size: NSSize(width: 620, height: 680))
        complaints = swiftUIComplaints(since: start, naming: shop)
        editor.database = shop.decomposed
        var chosen: String?
        if case .sqlServerBackup(let edited)? = editor.editedJob() { chosen = edited.database }
        check("sqlserver admin data: the backup task editor’s menu gives two databases whose names differ only in how an accent is written a choice each, "
              + "and the task backs up the one chosen",
              complaints.isEmpty && editor.databaseNames.filter { [shop.composed, shop.decomposed].containsByScalars($0) }.count == 2
                  && bytes(chosen) == bytes(shop.decomposed),
              complaints.first ?? editor.problem ?? "")
        tasks.editingSQLServerBackup = nil
    }

    /// Server Status' query source, a login's default database and its user mapping: a choice (or a row) each, and
    /// choosing the other is asked about, written or mapped on its own.
    private static func checkSQLServerStatusAndLoginTwins(connection: RelationalOpenConnection, shop: (composed: String, decomposed: String)) async {
        let status = SQLServerServerStatusModel(connection: connection, pane: .queries)
        status.queryDatabase = shop.composed
        var start = Date()
        await layOutOffscreen(SQLServerServerStatusView(model: status))
        var complaints = swiftUIComplaints(since: start, naming: shop)
        check("sqlserver admin server: Server Status’ query source picker gives two databases whose names differ only in how an accent is written a choice each",
              complaints.isEmpty && status.queryDatabases.filter { [shop.composed, shop.decomposed].containsByScalars($0) }.count == 2,
              complaints.first ?? "\(status.queryDatabases.count) choices")
        SampleSQLServer.recorder.clear()
        let statusSeen = isSeen({ _ = status.queryDatabase }) { status.queryDatabase = shop.decomposed }
        let asked = await waitFor(5) {
            SampleSQLServer.recorder.requests.contains { $0.key.contains("from sys.database_query_store_options") && bytes($0.database) == bytes(shop.decomposed) }
        }
        status.close()
        check("sqlserver admin server: choosing in Server Status the database whose name is written the other way is a change it sees, and asks that one",
              statusSeen && asked, "seen: \(statusSeen), asked: \(asked)")

        let login = SQLServerLoginEditor(connection: connection, existing: nil)
        login.draft.name = "puggledb_t_names"
        login.draft.defaultDatabase = shop.composed
        login.load()
        _ = await waitFor(5) { login.databases.filter { [shop.composed, shop.decomposed].containsByScalars($0) }.count == 2 }
        start = Date()
        await layOutOffscreen(SQLServerLoginSheet(editor: login, close: {}))
        login.page = .userMapping
        await layOutOffscreen(SQLServerLoginSheet(editor: login, close: {}))
        complaints = swiftUIComplaints(since: start, naming: shop)
        check("sqlserver admin server: a login’s default database picker and user mapping give two databases whose names differ only in how an accent is "
              + "written a choice and a row each",
              complaints.isEmpty && login.databases.filter { [shop.composed, shop.decomposed].containsByScalars($0) }.count == 2,
              complaints.first ?? "\(login.databases.count) databases")
        let defaultSeen = isSeen({ _ = login.draft.defaultDatabase }) { login.draft.defaultDatabase = shop.decomposed }
        let batches = login.changes.flatMap(\.batches)
        check("sqlserver admin server: choosing as a login’s default database the one whose name is written the other way is a change it sees, and written",
              defaultSeen && batches.contains { holds($0, "DEFAULT_DATABASE = [" + shop.decomposed + "]") }, batches.joined(separator: " · "))
        login.mappingDatabase = shop.composed
        _ = await waitFor(5) { login.editedMappings[shop.composed.scalarName] != nil }
        login.setMapped(true)
        let mappingSeen = isSeen({ _ = login.mappingDatabase }) { login.mappingDatabase = shop.decomposed }
        let read = await waitFor(5) { login.editedMappings[shop.decomposed.scalarName] != nil }
        check("sqlserver admin server: mapping a login into one of two databases whose names differ only in how an accent is written leaves the other "
              + "as it was, and choosing the other reads its own",
              mappingSeen && read && login.editedMappings.count == 2 && login.isMapped(shop.composed) && !login.isMapped(shop.decomposed)
                  && bytes(login.mapping?.wrappedValue.database) == bytes(shop.decomposed),
              "seen: \(mappingSeen), read: \(read), \(login.editedMappings.count) mappings")
    }

    /// Table Health of one of the two: its integrity pane shows that database's last good check (a day ago), not the
    /// other's (five days ago), which the server lists first, and of the checks the error log's search finds for its
    /// name, the other's too, its own alone: both of them, one run with an option, past a page of the other's.
    private static func checkSQLServerTableHealthTwins(connection: RelationalOpenConnection, shop: (composed: String, decomposed: String)) async {
        let health = SQLServerTableHealthModel(connection: connection, database: shop.decomposed)
        health.show(.integrity)
        _ = await waitFor(5) { health.loaded.contains(.integrity) }
        var lastGood: Date?
        if case .some(.some(let date)) = health.lastGoodCheck { lastGood = date }
        check("sqlserver admin server: Table Health’s integrity pane of one of two databases whose names differ only in how an accent is written shows "
              + "its own last good check, not the other’s",
              lastGood.map { Date().timeIntervalSince($0) < 3 * 86_400 } == true, lastGood.map { "\($0)" } ?? "none")
        let checks = health.checkEntries.map { Array($0.message.utf8) }
        let own = Array("DBCC CHECKDB (\(shop.decomposed)".utf8)
        check("sqlserver admin server: Table Health’s integrity pane of one of two databases whose names differ only in how an accent is written lists "
              + "only its own checks from the error log, not the other’s",
              !checks.isEmpty && checks.allSatisfy { $0.starts(with: own) }, "\(checks.count) checks")
        check("sqlserver admin server: …reading on past a page of the other’s checks to its own, one run with an option among them",
              checks.count == 2 && health.checkEntries.contains { $0.message.contains(", noindex)") }, "\(checks.count) checks")
        health.close()
    }

    // MARK: PostgreSQL

    /// A PostgreSQL window on the sample server's host with two databases whose names differ only in how an accent is
    /// written (`SamplePostgres.twinDatabases`): the explorer gives each its own node and row, and keeps them when it
    /// lists them again; choosing the other in the explorer, or moving a console to it, is a change; each has its own
    /// DDL and Table Health tab, and dropping one closes only its own tabs; New Database, New Schema and New Table take
    /// a name written the other way; and a connection that lists only its own database lists the one it names.
    static func checkPostgresWindowNamesWrittenTwoWays(app: AppModel, controller: PostgresWindowController) async {
        let workspace = controller.workspace
        let tabsBefore = Set(workspace.tabs.map(\.id)), selectionBefore = workspace.treeSelection
        let shop = (composed: SamplePostgres.twinDatabases[0].name, decomposed: SamplePostgres.twinDatabases[1].name)
        let twins = SamplePostgres.connection("Self-Test Names Written Two Ways", color: .orange, host: SamplePostgres.twinsHost)
        let own = SamplePostgres.connection("Self-Test Own Database Written Two Ways", database: shop.decomposed, color: .orange,
                                            showsAllDatabases: false, host: SamplePostgres.twinsHost)
        for saved in [twins, own] { try? await app.library.save(saved, secrets: ConnectionSecrets()) }
        await checkPostgresWindowTwins(controller, twins: twins, own: own, shop: shop)
        workspace.closeTabs { !tabsBefore.contains($0.id) }
        for saved in [twins, own] { workspace.disconnect(saved.id) }
        await app.library.delete([twins.id, own.id])
        workspace.treeSelection = selectionBefore
    }

    private static func checkPostgresWindowTwins(_ controller: PostgresWindowController, twins: SavedConnection, own: SavedConnection,
                                                 shop: (composed: String, decomposed: String)) async {
        let workspace = controller.workspace
        let connection = workspace.connect(twins)
        guard await waitFor(10, { connection.databases != nil }) else {
            check("postgresql window: the sample server with two databases whose names differ only in how an accent is written connects", false,
                  "\(connection.state)")
            return
        }
        let id = connection.id
        let composedNode = connection.database(shop.composed), decomposedNode = connection.database(shop.decomposed)
        await connection.loadDatabases()
        check("postgresql window: two databases whose names differ only in how an accent is written each keep their own node when listed again",
              composedNode != nil && decomposedNode != nil && composedNode !== decomposedNode && connection.database(shop.composed) === composedNode
                  && connection.database(shop.decomposed) === decomposedNode && bytes(decomposedNode?.name) == bytes(shop.decomposed),
              "\(connection.databases?.count ?? 0) listed")

        // The explorer: a row each, found by its own selection.
        let composedSelection = PostgresTreeSelection.database(id, shop.composed), decomposedSelection = PostgresTreeSelection.database(id, shop.decomposed)
        let explorer = controller.explorer
        _ = await waitFor(5) { explorer.treeItem(for: composedSelection) != nil && explorer.treeItem(for: decomposedSelection) != nil }
        let composedRow = explorer.treeItem(for: composedSelection), decomposedRow = explorer.treeItem(for: decomposedSelection)
        check("postgresql window: the explorer gives each of the two databases a row of its own",
              composedRow != nil && decomposedRow != nil && composedRow !== decomposedRow && composedRow?.key != decomposedRow?.key
                  && composedRow?.selection == composedSelection && decomposedRow?.selection == decomposedSelection,
              "\(composedRow?.key ?? "none") and \(decomposedRow?.key ?? "none")")
        check("postgresql window: the two databases are two selections, in a set too",
              composedSelection != decomposedSelection && Set([composedSelection, decomposedSelection, .schema(id, database: shop.composed, schema: "public"),
                                                               .schema(id, database: shop.decomposed, schema: "public")]).count == 4)
        workspace.treeSelection = composedSelection
        check("postgresql window: selecting in the explorer the database whose name is written the other way is a change the window sees",
              isSeen({ _ = workspace.treeSelection }) { workspace.treeSelection = decomposedSelection })

        // A console moves to the other one.
        guard let console = workspace.openConsole(in: connection, database: shop.composed).console else { return }
        _ = await waitFor(5) { console.connectionState != .connecting }
        let moveSeen = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = console.database } onChange: { moveSeen.withLock { $0 = true } }
        console.switchDatabase(to: shop.decomposed)
        let moved = await waitFor(5) { bytes(console.database) == bytes(shop.decomposed) }
        check("postgresql window: a console moves to the database whose name is written the other way, and what shows it sees",
              moved && moveSeen.withLock { $0 }, "\(bytes(console.database).count) bytes")

        // A tab each, and dropping one closes only its own.
        let composedDDL = workspace.openDDL(.database(shop.composed), named: shop.composed, schema: nil, in: connection)
        let decomposedDDL = workspace.openDDL(.database(shop.decomposed), named: shop.decomposed, schema: nil, in: connection)
        let composedHealth = workspace.openTableHealth(of: shop.composed, in: connection)
        let decomposedHealth = workspace.openTableHealth(of: shop.decomposed, in: connection)
        check("postgresql window: each of the two databases has a DDL tab and a Table Health tab of its own",
              composedDDL !== decomposedDDL && composedHealth != nil && decomposedHealth != nil && composedHealth !== decomposedHealth)
        let composedConsole = workspace.openConsole(in: connection, database: shop.composed)
        workspace.closeTabs(inDatabase: shop.composed, in: connection)
        let open = workspace.tabs.filter { $0.connection.id == id }
        func isOpen(_ tool: PostgresTableHealthModel?) -> Bool { open.contains { tab in tool.map { tab.adminTool == .tableHealth($0) } ?? false } }
        check("postgresql window: dropping one of the two databases closes its own tabs, and only those",
              !open.contains { $0 === composedDDL || $0 === composedConsole } && !isOpen(composedHealth)
                  && open.contains { $0 === decomposedDDL } && isOpen(decomposedHealth) && open.contains { $0.console === console },
              "\(open.count) left open")

        // New Database, New Schema and New Table take a name written the other way.
        let template = writtenTwoWays("puggledb_t_tmpl")
        let newDatabase = PostgresNewDatabaseForm(user: "pug", databases: SamplePostgres.twinDatabases.filter { ScalarName.same($0.name, shop.composed) } + [
            PGDatabase(name: template.composed, isTemplate: true), PGDatabase(name: template.decomposed, isTemplate: true),
        ])
        newDatabase.name = shop.decomposed
        let takesOther = newDatabase.problem == nil
        newDatabase.name = shop.composed
        check("postgresql window: New Database takes the name of a database whose name differs only in how an accent is written, and offers both as templates",
              takesOther && newDatabase.problem != nil
                  && newDatabase.templates.filter { ScalarName.same($0, template.composed) || ScalarName.same($0, template.decomposed) }.count == 2,
              newDatabase.problem ?? "")
        let newSchema = PostgresNewSchemaForm(database: shop.composed, user: "pug", existing: [ScalarName(shop.composed)])
        newSchema.name = shop.decomposed
        let newTable = PostgresNewTableForm(database: shop.composed, schema: "public", existing: [ScalarName(shop.composed)])
        newTable.name = shop.decomposed
        newTable.rows[1].column.name = shop.composed
        newTable.rows.append(PostgresNewTableForm.Row(column: .init(name: shop.decomposed, type: "text")))
        check("postgresql window: New Schema and New Table take a name written the other way from one already there, and a new table two such columns",
              newSchema.problem == nil && newTable.problem == nil, newSchema.problem ?? newTable.problem ?? "")

        // A connection that lists only its own database: the one it names, not the other.
        let ownConnection = workspace.connect(own)
        _ = await waitFor(10) { ownConnection.databases != nil }
        check("postgresql window: a connection that lists only its own database lists the one it names, not the one written the other way",
              ownConnection.databases?.map { bytes($0.name) } == [bytes(shop.decomposed)] && ownConnection.databases?.first?.info?.owner == "ann",
              "\(ownConnection.databases?.count ?? 0) listed")
    }

    /// PostgreSQL's import: choosing in its database field the database whose name is written the other way, or for a
    /// column of the file the table's column whose name is, is a change the sheet sees.
    static func checkPostgresImportNamesWrittenTwoWays(app: AppModel, connection: PostgresOpenConnection) {
        guard let session = connection.session else {
            check("the PostgreSQL connection is connected for the import’s names written two ways", false)
            return
        }
        let shop = writtenTwoWays("puggledb_t_caf"), column = writtenTwoWays("puggledb_t_col")
        let state = PostgresImportState(connection: connection, session: session, database: shop.composed, schema: "public", table: "orders", app: app,
                                        closer: SheetCloser())
        check("choosing in PostgreSQL’s import the database whose name is written the other way is a change the sheet sees, so it lists its tables",
              isSeen({ _ = state.database }) { state.database = shop.decomposed })
        state.columns = [.init(index: 0, name: "customer", guessedType: "text", newName: "customer", type: "text")]
        state.columns[0].mapping = column.composed
        var changed = state.columns
        changed[0].mapping = column.decomposed
        check("choosing in PostgreSQL’s import the table’s column whose name is written the other way is a change the sheet sees",
              isSeen({ _ = state.columns }) { state.columns = changed } && bytes(state.columns[0].mapping) == bytes(column.decomposed))
    }

    /// PostgreSQL's structure tab and its sheets, on a made-up table (the sample server reads no tables) with two
    /// columns, constraints, indexes and triggers whose names differ only in how an accent is written: SwiftUI gives each
    /// a row and a choice of its own, saying nothing in the log about two sharing an ID; selecting the other column is a
    /// change the tab sees; Add Unique Constraint takes both columns; and Edit Column's name field gives back a name
    /// written with U+0301 as it's written, untouched and after it's focused and left without typing, so a change to
    /// the comment alone renames nothing, while the name written with é as one scalar renames it.
    static func checkPostgresStructureNamesWrittenTwoWays(connection: PostgresOpenConnection) async {
        let column = writtenTwoWays("puggledb_t_col"), constraint = writtenTwoWays("puggledb_t_chk"), index = writtenTwoWays("puggledb_t_idx")
        let trigger = writtenTwoWays("puggledb_t_trg")
        let integer = PGType(oid: PGTypeOID.int4, name: "integer", category: .integer), text = PGType(oid: PGTypeOID.text, name: "text", category: .text)
        let id = PGColumnInfo(name: "id", position: 1, type: integer, isNullable: false, isPrimaryKey: true)
        let relation = PGRelationRef(database: "pugshop", schema: "public", name: "orders")
        let details = PGTableDetails(
            relation: PGRelation(ref: relation, kind: .table),
            columns: [id, PGColumnInfo(name: column.composed, position: 2, type: text), PGColumnInfo(name: column.decomposed, position: 3, type: text)],
            constraints: [PGConstraint(name: "orders_pkey", kind: .primaryKey, columns: ["id"], definition: "PRIMARY KEY (id)")]
                + [constraint.composed, constraint.decomposed].map { PGConstraint(name: $0, kind: .check, columns: ["id"], definition: "CHECK (id > 0)") },
            indexes: [index.composed, index.decomposed].map { PGIndex(name: $0, keys: ["id"], definition: "CREATE INDEX ON public.orders (id)") },
            triggers: [trigger.composed, trigger.decomposed].map { PGTrigger(name: $0, definition: "CREATE TRIGGER", function: "touch") })

        // The tab, a section at a time, and its selection.
        let model = PostgresStructureModel(relation: relation, connection: connection, workspace: nil)
        model.show(details)
        let start = Date()
        for section in [PostgresStructureModel.Section.columns, .constraints, .indexes, .triggers] {
            model.section = section
            await layOutOffscreen(PostgresStructureView(model: model))
        }
        let complaints = [column, constraint, index, trigger].flatMap { swiftUIComplaints(since: start, naming: $0) }
        check("postgresql structure: two columns, constraints, indexes and triggers whose names differ only in how an accent is written each have a row of their own",
              complaints.isEmpty, complaints.joined(separator: " | "))
        model.selectedColumn = ScalarName(column.composed)
        check("postgresql structure: selecting the column whose name is written the other way is a change the tab sees",
              isSeen({ _ = model.selectedColumn }) { model.selectedColumn = ScalarName(column.decomposed) }
                  && bytes(model.selectedColumn?.text) == bytes(column.decomposed))

        // The sheets' column pickers, and a unique constraint on both columns.
        let sheetsStart = Date()
        let foreignKey = PostgresForeignKeyForm(details: details, connection: connection, column: column.composed)
        foreignKey.pairs.append(.init(column: column.decomposed, referenced: ""))
        let unique = PostgresConstraintForm(details: details, kind: .unique)
        unique.columns = [.init(name: column.composed), .init(name: column.decomposed)]
        await layOutOffscreen(PostgresStructureActions.formView(foreignKey), size: NSSize(width: 620, height: 480))
        await layOutOffscreen(PostgresStructureActions.formView(unique), size: NSSize(width: 620, height: 480))
        let sheetComplaints = swiftUIComplaints(since: sheetsStart, naming: column)
        check("postgresql structure: Add Foreign Key's and Add Unique Constraint's column pickers give each of the two columns a choice of its own, "
              + "and a unique constraint takes both", sheetComplaints.isEmpty && unique.problem == nil,
              (sheetComplaints + [unique.problem ?? ""]).joined(separator: " | "))

        await checkPostgresColumnNameField(details: details, column: column)
    }

    /// Edit Column's name field, on the column whose name has `e` and U+0301 (`details`' third column): it gives the
    /// name back as it's written, untouched and after it's focused and left without typing, so changing only the
    /// comment renames nothing. Were it to give the name back with é as one scalar, saving any change would rename the
    /// column. The name written with é as one scalar is another column's here (so it's taken), and, on a table without
    /// that column, a rename that's written.
    private static func checkPostgresColumnNameField(details: PGTableDetails, column: (composed: String, decomposed: String)) async {
        let original = details.columns[2]
        let form = PostgresColumnForm(details: details, original: original)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: PostgresStructureActions.formView(form))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        let untouched = bytes(form.name) == bytes(column.decomposed)
        let field = textFields(in: host).first { $0.stringValue == column.decomposed }
        var focused = false
        if let field {
            focused = window.makeFirstResponder(field)
            try? await Task.sleep(for: .milliseconds(200))
            window.makeFirstResponder(nil)
            try? await Task.sleep(for: .milliseconds(200))
        }
        let shown = field.map { bytes($0.stringValue) == bytes(column.decomposed) } ?? false
        window.contentView = nil
        let left = bytes(form.name) == bytes(column.decomposed)
        form.comment = "Self-test"
        let statements = form.statements()
        check("postgresql structure: Edit Column's name field gives back a name written with a combining accent as it's written, untouched and after it's "
              + "focused and left, so a change to the comment alone renames nothing",
              untouched && field != nil && focused && shown && left && statements.count == 1 && !statements.contains { $0.contains("RENAME") },
              "field \(field == nil ? "not found" : "found, focused \(focused), showing \(field?.stringValue.unicodeScalars.count ?? 0) scalars"); "
                  + "name \(form.name.unicodeScalars.count) scalars; \(statements.joined(separator: "; "))")
        form.name = column.composed
        let taken = form.problem?.contains("already has a column") == true
        var alone = details
        alone.columns.remove(at: 1)
        let rename = PostgresColumnForm(details: alone, original: original)
        rename.name = column.composed
        let renames = rename.problem == nil && rename.statements().count == 1 && rename.statements().first.map { statement in
            statement.contains("RENAME COLUMN") && Data(statement.utf8).range(of: Data(PostgresSQL.quoteIdentifier(column.composed).utf8)) != nil
        } == true
        check("postgresql structure: Edit Column takes the name written with é as one scalar for another name: another column's, or a rename that's written",
              taken && renames, (form.problem ?? "no problem") + " | " + rename.statements().joined(separator: "; "))
    }

    /// The text fields in a view, however deep.
    private static func textFields(in view: NSView) -> [NSTextField] {
        view.subviews.flatMap { subview -> [NSTextField] in
            ((subview as? NSTextField).map { [$0] } ?? []) + textFields(in: subview)
        }
    }

    /// Privileges tabs: an object whose names hold a slash or a dot has a tab of its own, not the tab of another whose
    /// database and names join into the same text, and so does each of two databases whose names differ only in how
    /// an accent is written.
    static func checkPostgresPrivilegeTabKeys(workspace: PostgresWorkspaceModel, connection: PostgresOpenConnection) {
        let tabsBefore = Set(workspace.tabs.map(\.id))
        func table(_ schema: String, _ name: String) -> PostgresPrivilegeTarget {
            .relation(PGRelationRef(database: "pugshop", schema: schema, name: name), kind: .table)
        }
        let twins = writtenTwoWays("puggledb_t_db")
        let pairs: [(PostgresPrivilegeTarget, PostgresPrivilegeTarget)] = [
            (.schema(database: "a/b", name: "c"), .schema(database: "a", name: "b/c")),
            (table("a/b", "c"), table("a", "b/c")),
            (table("a.b", "c"), table("a", "b.c")),
            (.database(twins.composed), .database(twins.decomposed)),
        ]
        let apart = pairs.map { one, other in
            let first = workspace.openPrivileges(of: one, in: connection), second = workspace.openPrivileges(of: other, in: connection)
            return first != nil && second != nil && first !== second && workspace.openPrivileges(of: one, in: connection) === first
        }
        check("postgresql privileges: an object whose names hold a slash or a dot has a Privileges tab of its own, so the database “a/b” with the schema “c” "
              + "isn’t the database “a” with the schema “b/c”, and so does each of two databases whose names differ only in how an accent is written",
              apart == [true, true, true, true], "\(apart)")
        workspace.closeTabs { !tabsBefore.contains($0.id) }
    }

    /// Edit Role's name field, on a made-up role whose name has `e` and U+0301 (the sample server lists no roles): it
    /// gives the name back as it's written, untouched and after it's focused and left without typing, so changing only
    /// the comment renames nothing. Were it to give the name back with é as one scalar, saving any change would rename
    /// the role. The name written with é as one scalar is another role's while that role is listed (so it's taken), and
    /// otherwise a rename that's written.
    static func checkPostgresRoleNameField(connection: PostgresOpenConnection) async {
        guard let session = connection.session else {
            check("the PostgreSQL connection is connected for Edit Role's name field", false)
            return
        }
        let name = writtenTwoWays("puggledb_t_role")
        let original = PGRole(name: name.decomposed, canLogin: true)
        let model = PostgresRolesModel(connection: connection, session: session)
        model.show([PGRole(name: name.composed, canLogin: true), original])
        let state = PostgresRoleEditorState(model: model, original: original)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 680), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: PostgresRoleEditorView(state: state) {})
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        let untouched = bytes(state.draft.name) == bytes(name.decomposed)
        let field = textFields(in: host).first { $0.stringValue == name.decomposed }
        var focused = false
        if let field {
            focused = window.makeFirstResponder(field)
            try? await Task.sleep(for: .milliseconds(200))
            window.makeFirstResponder(nil)
            try? await Task.sleep(for: .milliseconds(200))
        }
        let shown = field.map { bytes($0.stringValue) == bytes(name.decomposed) } ?? false
        window.contentView = nil
        let left = bytes(state.draft.name) == bytes(name.decomposed) && !state.isRenaming
        state.comment = "Self-test"
        let statements = roleStatements(state)
        check("postgresql roles: Edit Role's name field gives back a name written with a combining accent as it's written, untouched and after it's "
              + "focused and left, so a change to the comment alone renames nothing",
              untouched && field != nil && focused && shown && left && statements.count == 1 && !statements.contains { $0.contains("RENAME") },
              "field \(field == nil ? "not found" : "found, focused \(focused), showing \(field?.stringValue.unicodeScalars.count ?? 0) scalars"); "
                  + "name \(state.draft.name.unicodeScalars.count) scalars; \(statements.joined(separator: "; "))")

        state.comment = ""
        state.draft.name = name.composed
        var taken = false
        if case .failure(let problem) = state.built() { taken = problem.message.contains("already a role named") }
        model.show([original])
        let rename = "ALTER ROLE \(PostgresSQL.quoteIdentifier(name.decomposed)) RENAME TO \(PostgresSQL.quoteIdentifier(name.composed))"
        let renames = state.isRenaming && roleStatements(state).map { bytes($0) } == [bytes(rename)]
        check("postgresql roles: Edit Role takes the name written with é as one scalar for another name: another role's, or a rename that's written",
              taken && renames, "taken \(taken); " + roleStatements(state).joined(separator: "; "))
    }

    /// The statements Edit Role would run as it stands, or none when it says why it can't.
    private static func roleStatements(_ state: PostgresRoleEditorState) -> [String] {
        guard case .success(let built) = state.built() else { return [] }
        return state.statements(for: built.role, password: built.password)
    }

    // MARK: MongoDB

    /// Compare's collection chooser, each database a choice of its own, and Import's database field, where choosing the
    /// other one is a change the sheet sees.
    static func checkMongoCompareNamesWrittenTwoWays(app: AppModel, open: OpenConnection) async {
        let shop = writtenTwoWays("puggledb_t_caf")
        open.addDatabaseNode(shop.composed)
        open.addDatabaseNode(shop.decomposed)
        let side = CompareModel.Side(connectionID: open.id, namespace: CollectionNamespace(database: shop.decomposed, collection: "customers"))
        let start = Date()
        await layOutOffscreen(CollectionChooser(app: app, side: .constant(side), done: {}), size: NSSize(width: 360, height: 220))
        let complaints = swiftUIComplaints(since: start, naming: shop)
        check("Compare’s collection chooser gives two databases whose names differ only in how an accent is written a choice each",
              complaints.isEmpty, complaints.first ?? "")
        if let session = open.session {
            let state = ImportSheetState(connection: open, session: session, database: shop.composed, collection: nil, app: app, closer: SheetCloser())
            check("choosing in the import’s database field the one whose name is written the other way is a change the sheet sees, so it lists its collections",
                  isSeen({ _ = state.database }) { state.database = shop.decomposed })
        } else {
            check("the MongoDB connection is connected for the import’s names written two ways", false)
        }
        open.removeDatabaseNode(shop.composed)
        open.removeDatabaseNode(shop.decomposed)
    }
}

/// Test Connection on a made-up server that has `databases`, for the offer of databases to open; it takes no connections.
nonisolated private struct MadeUpDatabaseLister: RelationalConnecting {
    let databases: [String]

    func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        RelationalTestResult(serverDescription: "A made-up server", databases: databases)
    }

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        throw DatabaseError.connection(message: "The made-up server takes no connections.")
    }
}
#endif
