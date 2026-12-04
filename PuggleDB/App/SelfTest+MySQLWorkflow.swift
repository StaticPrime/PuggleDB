#if DEBUG
import AppKit
import PuggleDBKit

/// The MySQL workflow, end to end, against a live MySQL server (`-DBSelfTestMySQLWorkflow YES`): the way a person makes,
/// uses and removes a MySQL connection, with PuggleDB's MySQL client.
///
/// - New Connection ▸ MySQL ▸ by hand: 127.0.0.1, `-DBMySQLPort`, `admin` with `-DBMySQLPassword`, TLS Verify Identity
///   against `-DBMySQLCA` (base64 of the test CA's PEM); Test Connection's steps and the server's version; Save & Connect.
/// - The MySQL window: no Aurora badge or commands; the explorer lists `pugshop` and its tables; a console runs a SELECT.
/// - A scratch database (`puggledb_t_workflow_…`, dropped at the end): New Table, its table tab (rows added, changed and
///   deleted, read back from the server, then filtered), Script As ▸ CREATE, an export to CSV imported into a new table.
/// - Disconnect, and Delete… in the Connection Manager.
/// - Also: a pasted `mysql://` string fills the editor (its password kept out of sight); a `mysql://` link opens a new
///   connection, saving its password only when the connection is saved; the SQL a link runs on connecting (`init-command`)
///   reaches the server only once it's kept; TLS Preferred reaches the same server over TLS; the ordinary account
///   `puggledb_limited` sees only its own databases (on the community servers).
///
/// `-DBMySQLServer <name>` says which test server it is (community80, community84, community97, community2610, or the
/// Aurora-like mysql80, mysql84): the version Test Connection must show, and whether `puggledb_limited` exists. Check
/// names start "mysql workflow: ". Objects are named `puggledb_t_…` and dropped; connections made are deleted.
extension SelfTest {
    static func runMySQLWorkflowIfRequested(_ delegate: AppDelegate) {
        guard UserDefaults.standard.bool(forKey: "DBSelfTestMySQLWorkflow") else { return }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "PuggleDB MySQL workflow self-test")
        Task { @MainActor in
            if let app = delegate.app {
                await MySQLWorkflowChecks(app: app, delegate: delegate).run()
            } else {
                check("mysql workflow: PuggleDB opens", false)
            }
            ProcessInfo.processInfo.endActivity(activity)
            print("SELFTEST DONE \(passed) passed, \(failed) failed")
            fflush(stdout)
            exit(failed == 0 ? 0 : 1)
        }
    }
}

/// The workflow's steps, in order (see `SelfTest.runMySQLWorkflowIfRequested`).
@MainActor
private struct MySQLWorkflowChecks {
    let app: AppModel
    let delegate: AppDelegate
    /// The test server's name (`-DBMySQLServer`), when the run gives it.
    let server = DebugLaunchOptions.rawArgument("DBMySQLServer") ?? ""
    let port = DebugLaunchOptions.sampleMySQLPort
    let password = DebugLaunchOptions.rawArgument("DBMySQLPassword") ?? ""
    /// The scratch database, dated as the live tests date theirs.
    let scratch = "puggledb_t_workflow_" + String(format: "%08x", UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970)))
    /// The ordinary account on the community servers: every privilege on `pugshop` and on `puggledb\_t\_%` only.
    static let limitedUser = "puggledb_limited"

    private func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
        SelfTest.check("mysql workflow: " + name, condition, detail())
    }

    private func waitFor(_ seconds: Double = 5, _ condition: () -> Bool) async -> Bool {
        await SelfTest.waitFor(seconds, condition)
    }

    /// The version Test Connection must show for the server the run names: "MySQL 8.4." for community84.
    private var expectedVersion: String {
        switch server {
        case "community80", "mysql80": "MySQL 8.0."
        case "community84", "mysql84": "MySQL 8.4."
        case "community97": "MySQL 9.7."
        case "community2610": "MySQL 26.10."
        default: "MySQL "
        }
    }

    func run() async {
        guard !password.isEmpty, let ca = DebugLaunchOptions.mySQLTestCA else {
            check("the run gives the server’s password and test CA (-DBMySQLPassword, -DBMySQLCA)", false)
            return
        }
        guard let start = app.frontmostWindow?.window else {
            check("PuggleDB opens with a window", false)
            return
        }
        check("MySQL connections open in MySQL windows, through PuggleDB’s MySQL connector",
              DatabaseKind.mySQL.isSupported && DatabaseKind.mySQL.windowKind == .mySQL && app.relationalConnector(for: .mySQL) is MySQLWindowConnector)

        // MARK: New Connection ▸ MySQL ▸ by hand, Test Connection, Save & Connect
        guard let made = await newConnection(over: start, name: "Self-Test MySQL Workflow", user: "admin", tlsMode: .verifyIdentity, ca: ca) else { return }
        let editor = made.editor
        check("New Connection ▸ MySQL ▸ by hand opens the MySQL editor on its Server tab, with no AWS settings, and the settings are all it needs",
              made.wasNew && editor.draft.profile.kind == .mySQL && editor.tabs.first == .server && editor.draft.profile.aws == nil
                  && editor.validation(connecting: true) == nil, editor.validation(connecting: true)?.message ?? "")
        guard await testConnection(editor, label: "Verify Identity with the test CA", tls: true) else {
            ConnectionManager.closeIfOpen()
            return
        }
        guard let saved = await editor.save(connecting: true) else {
            check("the connection is saved", false, editor.problem ?? "")
            ConnectionManager.closeIfOpen()
            return
        }
        let secrets = try? await app.library.secrets(for: saved.id)
        check("the connection is saved as a MySQL one: its host, port, account and TLS, the password in the keychain, and no AWS settings or keys",
              saved.kind == .mySQL && saved.mySQL?.host == "127.0.0.1" && saved.mySQL?.port == port && saved.mySQL?.authentication == .password(user: "admin")
                  && saved.mySQL?.tlsMode == .verifyIdentity && saved.mySQL?.aws == nil && secrets?.password == password && secrets?.awsSecretAccessKey == nil)
        made.state.finishEditing(saved, connect: true)
        guard let (controller, connection) = await openedConnection(saved, label: "Save & Connect") else {
            await app.library.delete([saved.id])
            return
        }
        guard let window = controller.window else { return }

        // MARK: The window
        await checkWindow(controller: controller, connection: connection, window: window)
        await checkExplorer(connection: connection)
        await checkConsole(controller: controller, connection: connection)

        // MARK: A scratch database
        await checkScratch(controller: controller, connection: connection, window: window)

        // MARK: Disconnect, and delete the connection
        await disconnect(saved, in: controller, label: "Disconnect")
        await delete(saved, over: window, label: "the workflow’s connection")

        // MARK: Also
        await checkPaste(over: window, ca: ca)
        await checkLink(over: window, ca: ca)
        await checkLinkStatements(ca: ca)
        await checkPreferredTLS(over: window)
        await checkLimitedAccount(over: window, ca: ca)

        controller.window?.close()
        _ = await waitFor { app.mySQLWindows.isEmpty }
    }

    // MARK: Connecting

    /// New Connection ▸ MySQL ▸ "Configure the connection by hand", filled in as a person would: the server, the account
    /// and password, TLS. Nil (after a failed check) when the editor doesn't open.
    private func newConnection(over window: NSWindow, name: String, user: String, tlsMode: MySQLTLSMode, ca: CACertificate?) async
        -> (state: ConnectionManagerState, editor: MySQLConnectionEditorState, wasNew: Bool)? {
        ConnectionManager.show(app: app, over: window, startingWith: .newConnection)
        _ = await waitFor { window.attachedSheet != nil }
        guard let state = ConnectionManager.shownState else {
            check("New Connection opens", false)
            return nil
        }
        state.choosePasteOrManual(.mySQL)
        state.usesPastedString = false
        state.continueFromPaste(.mySQL)
        guard case .mySQLEditor(let editor) = state.page else {
            check("New Connection ▸ MySQL ▸ by hand opens the MySQL editor", false, state.pasteProblem ?? "")
            ConnectionManager.closeIfOpen()
            return nil
        }
        let wasNew = editor.isNew && editor.tab == .server && editor.draft.profile.tlsMode == .preferred && editor.draft.profile.certificateAuthorities == .system
        editor.draft.profile.name = name
        editor.host.wrappedValue = "127.0.0.1"
        editor.draft.port = String(port)
        editor.draft.user = user
        editor.draft.password = password
        editor.draft.profile.tlsMode = tlsMode
        if let ca { editor.draft.profile.certificateAuthorities = .custom(ca) }
        return (state, editor, wasNew)
    }

    /// Test Connection in the editor: its steps (no AWS ones) and the server's version, and TLS when `tls`. True when it
    /// connected.
    @discardableResult
    private func testConnection(_ editor: MySQLConnectionEditorState, label: String, tls: Bool) async -> Bool {
        editor.test()
        let ended = await waitFor(90) { !editor.isTesting }
        let result = editor.testResult
        let summary = result.map(MySQLConnectionEditorView.summary) ?? editor.testFailure ?? "still testing"
        check("Test Connection (\(label)) reaches the server and shows its version" + (tls ? " and TLS" : ""),
              ended && editor.testFailure == nil && result?.serverDescription.hasPrefix(expectedVersion) == true
                  && (!tls || result?.tlsVersion?.hasPrefix("TLS 1.") == true), summary)
        let steps = editor.testSteps
        let shown = steps.map { "\($0.kind.rawValue) \($0.outcome)" }.joined(separator: ", ")
        let succeeded = Set(steps.filter { $0.outcome == .succeeded }.map(\.kind))
        check("Test Connection (\(label)) shows its steps: connecting, signing in, the server’s version and its databases, and none of AWS’s",
              succeeded.isSuperset(of: [.connecting, .authenticating, .serverVersion, .listingDatabases])
                  && !steps.contains { [.awsCredentials, .awsSecret, .iamToken].contains($0.kind) }
                  && steps.first { $0.kind == .serverVersion }?.detail.hasPrefix(expectedVersion) == true, shown)
        editor.showsTest = false
        return result != nil
    }

    /// Waits for a saved connection to open in a MySQL window and list its databases.
    private func openedConnection(_ saved: SavedConnection, label: String) async -> (MySQLWindowController, RelationalOpenConnection)? {
        var found: (MySQLWindowController, RelationalOpenConnection)?
        _ = await waitFor(30) {
            for case let controller as MySQLWindowController in app.windows {
                if let open = controller.workspace.connection(saved.id) { found = (controller, open) }
            }
            return found != nil
        }
        guard let (controller, connection) = found else {
            check("\(label) opens a MySQL window with the connection", false, "\(app.windows.map(\.kind))")
            return nil
        }
        let connected = await waitFor(90) { connection.session != nil && connection.databases != nil }
        check("\(label) opens a MySQL window with the connection, connected, its databases listed", connected,
              connection.databasesError ?? "\(connection.state)")
        return connected ? (controller, connection) : nil
    }

    // MARK: The window

    private func checkWindow(controller: MySQLWindowController, connection: RelationalOpenConnection, window: NSWindow) async {
        controller.workspace.treeSelection = .connection(connection.id)
        controller.window?.toolbar?.validateVisibleItems()
        let aurora: [Selector] = [#selector(MySQLWindowController.showAuroraCluster(_:)), #selector(MySQLWindowController.failOverAuroraCluster(_:)),
                                  #selector(MySQLWindowController.rebootAuroraInstance(_:)), #selector(MySQLWindowController.setUpAuroraIAMSignIn(_:))]
        let enabled = aurora.filter { SelfTest.isEnabled($0, in: window) }.map { NSStringFromSelector($0) }
        check("the window shows a MySQL server, with no Aurora badge and no Aurora commands enabled",
              connection.mySQLServerInfo?.flavor == .mysql && !connection.isAurora && !controller.showsAuroraBadge
                  && controller.mySQL.auroraInstance(of: connection) == nil && enabled.isEmpty,
              enabled.isEmpty ? connection.serverDescription : enabled.joined(separator: ", "))
        check("the connection went over TLS that verified the server, and signed in as admin",
              connection.mySQLServerInfo?.tlsVersion?.hasPrefix("TLSv1.") == true && connection.mySQLServerInfo?.currentUser.hasPrefix("admin@") == true,
              "\(connection.mySQLServerInfo?.tlsVersion ?? "no TLS") \(connection.mySQLServerInfo?.currentUser ?? "")")
        check("the window’s title is the connection’s name", await waitFor { window.title == connection.name }, window.title)
    }

    /// The explorer: the Databases folder holds pugshop, and pugshop's Tables folder its tables.
    private func checkExplorer(connection: RelationalOpenConnection) async {
        let tables = await explorerTables(in: "pugshop", on: connection).map(\.title)
        check("the explorer lists pugshop and its tables", ["customers", "orders", "order_items", "products", "reviews"].allSatisfy(tables.contains),
              tables.joined(separator: ", "))
    }

    /// The table rows under a database's Tables folder in the explorer, read again from the server.
    private func explorerTables(in database: String, on connection: RelationalOpenConnection) async -> [RelationalExplorerNode] {
        func children(of node: RelationalExplorerNode) async -> [RelationalExplorerNode] {
            connection.forgetChildren(of: node.id)
            await connection.loadChildren(of: node)
            return connection.explorerChildren[node.id] ?? []
        }
        await connection.loadExplorerRoots()
        guard let folder = connection.explorerRoots?.first(where: { $0.kind == "databases" }),
              let node = await children(of: folder).first(where: { $0.kind == RelationalExplorerKinds.database && $0.database == database }),
              let tables = await children(of: node).first(where: { $0.kind == "tables" }) else { return [] }
        return await children(of: tables)
    }

    /// The databases the explorer's Databases folder lists.
    private func explorerDatabases(on connection: RelationalOpenConnection) async -> [String] {
        await connection.loadExplorerRoots()
        guard let folder = connection.explorerRoots?.first(where: { $0.kind == "databases" }) else { return [] }
        connection.forgetChildren(of: folder.id)
        await connection.loadChildren(of: folder)
        return (connection.explorerChildren[folder.id] ?? []).compactMap { $0.kind == RelationalExplorerKinds.database ? $0.database : nil }
    }

    /// Runs a console's whole script and waits for it; true when it ran without an error.
    @discardableResult
    private func runConsole(_ console: RelationalConsoleModel, _ script: String) async -> Bool {
        SelfTest.quietMySQLConsole(console)
        console.script = script
        console.runAll()
        try? await Task.sleep(for: .milliseconds(30))
        let ran = await waitFor(60) { !console.isBusy && console.lastRun != nil }
        return ran && console.lastRun?.outcome == .succeeded
    }

    private func checkConsole(controller: MySQLWindowController, connection: RelationalOpenConnection) async {
        let workspace = controller.workspace
        let console = workspace.openConsole(in: connection, database: "pugshop")
        let ran = await runConsole(console, "SELECT COUNT(*) AS customers FROM customers;")
        let count = console.results.first?.rows.first?.first ?? nil
        check("a console runs a SELECT in pugshop", ran && Int(count ?? "") ?? 0 > 0,
              SelfTest.mySQLConsoleTexts(console).joined(separator: " | "))
        workspace.closeTabs { $0.console === console }
    }

    // MARK: The scratch database

    private func checkScratch(controller: MySQLWindowController, connection: RelationalOpenConnection, window: NSWindow) async {
        let workspace = controller.workspace
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB MySQL workflow \(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let console = workspace.openConsole(in: connection)
        let made = await runConsole(console, "CREATE DATABASE `\(scratch)`;")
        await connection.refreshDatabases()
        let listed = await explorerDatabases(on: connection)
        check("a console makes a scratch database, which the explorer lists", made && connection.database(scratch) != nil && listed.contains(scratch),
              SelfTest.mySQLConsoleTexts(console).joined(separator: " | "))
        workspace.closeTabs { $0.console === console }
        guard made else { return }
        let pets = RelationalObjectRef(database: scratch, schema: "", name: "puggledb_t_pets")
        if await checkNewTable(pets, connection: connection) {
            await checkTableTab(pets, workspace: workspace, connection: connection)
            await checkScriptAs(pets, controller: controller, connection: connection, window: window)
            await checkExportAndImport(pets, connection: connection, window: window, folder: folder)
        }
        // Dropped through a console, as a person would.
        workspace.closeTabs { _ in true }
        let dropper = workspace.openConsole(in: connection)
        let dropped = await runConsole(dropper, "DROP DATABASE `\(scratch)`;")
        workspace.closeTabs { $0.console === dropper }
        await connection.refreshDatabases()
        if !dropped { _ = try? await connection.session?.execute("DROP DATABASE IF EXISTS `\(scratch)`", in: "") }
        let left = await explorerDatabases(on: connection)
        check("the scratch database is dropped, and the explorer lists it no more", dropped && connection.database(scratch) == nil && !left.contains(scratch),
              left.joined(separator: ", "))
    }

    /// New Table…'s form, made as its Create Table button makes it: the form's id, name and created_at columns, and a
    /// breed. True when the table was made.
    private func checkNewTable(_ table: RelationalObjectRef, connection: RelationalOpenConnection) async -> Bool {
        guard let dialect = connection.dialect as? MySQLDialect, let runner = RelationalConnectionChangeRunner(connection) else {
            check("New Table… can make a table on the connection", false)
            return false
        }
        let form = MySQLNewTableForm(database: table.database, types: dialect.ddlOptions.columnTypes, isAurora: connection.isAurora)
        form.name = table.name
        form.addColumn()
        form.columns[form.columns.count - 1].name = "breed"
        form.columns[form.columns.count - 1].type = "VARCHAR(40)"
        do {
            try await runner.runChange(dialect.structureChange(dialect.createTable(form.draft), together: false, database: table.database))
            RelationalStructureRefresh.objectsChanged(in: table.database, on: connection)
        } catch {
            check("New Table… makes a table in the scratch database", false, OpenConnection.message(error))
            return false
        }
        let listed = await explorerTables(in: table.database, on: connection).map(\.title)
        check("New Table… makes a table in the scratch database, with InnoDB offered among MySQL’s engines, and the explorer lists it",
              form.engines.contains("InnoDB") && form.engines.count > 1 && listed == [table.name], listed.joined(separator: ", "))
        return listed.contains(table.name)
    }

    /// The table tab: rows added, then one changed and one deleted, each time read back from the server; then filtered.
    private func checkTableTab(_ table: RelationalObjectRef, workspace: RelationalWorkspaceModel, connection: RelationalOpenConnection) async {
        guard let session = connection.session else {
            check("the table tab’s checks start on a connected connection", false, "\(connection.state)")
            return
        }
        func stored() async -> [[String?]] {
            (try? await session.query("SELECT name, breed FROM `\(table.name)` ORDER BY id", in: table.database))?.rows ?? []
        }
        let model = workspace.openTable(table, in: connection)
        model.startIfNeeded()
        let opened = await waitFor(20) { model.details != nil && !model.isRunning }
        guard opened, let name = model.grid.columnIndex(named: "name"), let breed = model.grid.columnIndex(named: "breed") else {
            check("the new table opens in a table tab", false, model.runError ?? "")
            return
        }
        check("the new table opens in a table tab, empty, to be edited by its key", model.grid.rows.isEmpty && model.editing == .full, "\(model.editing)")
        for (pet, kind) in [("Biscuit", "Pug"), ("Waffles", "Beagle"), ("Mochi", "Pug")] {
            _ = model.grid.addRow(values: [name: pet, breed: kind])
        }
        let added = await model.submit()
        _ = await waitFor(15) { !model.isRunning && model.grid.rows.count == 3 }
        let afterAdding = await stored()
        check("rows added in the table tab are stored, and the tab reads them back with their AUTO_INCREMENT keys",
              added && afterAdding == [["Biscuit", "Pug"], ["Waffles", "Beagle"], ["Mochi", "Pug"]] && model.grid.rows.count == 3
                  && model.grid.columnIndex(named: "id").map { id in model.grid.rows.indices.allSatisfy { model.grid.value(row: $0, column: id) != nil } } == true,
              "\(afterAdding) · \(model.notice?.text ?? model.runError ?? "")")
        func row(_ pet: String) -> Int? { model.grid.rows.indices.first { model.grid.value(row: $0, column: name) == pet } }
        if let waffles = row("Waffles") { _ = model.grid.setValue("Waffles the Second", row: waffles, column: name) }
        if let mochi = row("Mochi") { model.grid.delete(rows: IndexSet(integer: mochi)) }
        let preview = (try? model.previewSQL()) ?? ""
        let changed = await model.submit()
        _ = await waitFor(15) { !model.isRunning && model.grid.rows.count == 2 }
        let afterChanging = await stored()
        check("a row changed and one deleted in the table tab are shown as SQL first, then stored",
              changed && preview.contains("UPDATE") && preview.contains("DELETE") && afterChanging == [["Biscuit", "Pug"], ["Waffles the Second", "Beagle"]],
              "\(afterChanging) · \(preview.prefix(160))")
        model.whereClause = "breed = 'Pug'"
        model.run()
        _ = await waitFor(15) { !model.isRunning }
        let shown = model.grid.rows.indices.compactMap { model.grid.value(row: $0, column: name) }
        check("the table tab’s filter shows only the rows that match", shown == ["Biscuit"], "\(shown) \(model.runError ?? "")")
        workspace.closeTabs { $0.table === model }
    }

    /// Table ▸ Script As ▸ CREATE, sent up the window's own chain with the table selected in the explorer.
    private func checkScriptAs(_ table: RelationalObjectRef, controller: MySQLWindowController, connection: RelationalOpenConnection,
                               window: NSWindow) async {
        let workspace = controller.workspace
        guard let node = await explorerTables(in: table.database, on: connection).first(where: { $0.object == table }),
              let tag = RelationalWindowController.scriptKinds.firstIndex(of: .create) else {
            check("Script As ▸ CREATE writes the table’s CREATE TABLE", false, "the table isn’t in the explorer")
            return
        }
        workspace.treeSelection = .node(connection.id, node)
        let item = NSMenuItem(title: "CREATE", action: #selector(RelationalWindowController.scriptAs(_:)), keyEquivalent: "")
        item.tag = tag
        _ = (window.firstResponder ?? window).tryToPerform(#selector(RelationalWindowController.scriptAs(_:)), with: item)
        guard let ddl = workspace.tabs.compactMap(\.ddl).first(where: { $0.kind == .create }) else {
            check("Script As ▸ CREATE writes the table’s CREATE TABLE", false, "no definition tab opened")
            return
        }
        // Tabs read when they first show; this one is read here, as it may not show.
        ddl.load()
        _ = await waitFor(20) { ddl.text != nil || ddl.error != nil }
        let text = ddl.text ?? ""
        check("Script As ▸ CREATE writes the table’s CREATE TABLE, with its columns, key and AUTO_INCREMENT",
              text.contains("CREATE TABLE") && text.contains("`puggledb_t_pets`") && text.contains("`breed` varchar(40)") && text.contains("AUTO_INCREMENT")
                  && text.contains("PRIMARY KEY (`id`)"), ddl.error ?? String(text.prefix(240)))
        workspace.closeTabs { $0.ddl === ddl }
        workspace.treeSelection = .connection(connection.id)
    }

    /// Export to CSV, then Import that file into a new table, every value as it was.
    private func checkExportAndImport(_ table: RelationalObjectRef, connection: RelationalOpenConnection, window: NSWindow, folder: URL) async {
        guard let session = connection.session else {
            check("Export… and Import… start on a connected connection", false, "\(connection.state)")
            return
        }
        let csv = folder.appendingPathComponent("pets.csv")
        guard let export = RelationalExportSheet.show(source: .object(table, nil), connection: connection, over: window) else {
            check("Export… opens on the table", false)
            return
        }
        _ = await waitFor(20) { !export.isLoadingPreview }
        let exported = await SelfTest.finishTransfer(export.start(to: .file(csv)))
        let text = (try? String(contentsOf: csv, encoding: .utf8)) ?? ""
        check("Export… writes the table to a CSV file, a header and its rows", exported?.documents == 2 && text.hasPrefix("id,name,created_at,breed\n")
              && text.contains(",Waffles the Second,") && text.contains(",Beagle"), String(text.prefix(160)))
        await SelfTest.endTransferSheets(on: window)
        let copy = "puggledb_t_pets_copy"
        guard let importing = RelationalImportSheet.show(connection: connection, database: table.database, schema: "", table: copy, file: csv,
                                                         over: window) else {
            check("Import… opens on the CSV file", false)
            return
        }
        _ = await waitFor(20) { !importing.isReading && importing.columns.count == 4 }
        let report = await SelfTest.finishTransfer(await importing.start())
        let source = (try? await session.query("SELECT id, name, created_at, breed FROM `\(table.name)` ORDER BY id", in: table.database))?.rows ?? []
        let copied = (try? await session.query("SELECT id, name, created_at, breed FROM `\(copy)` ORDER BY id", in: table.database))?.rows ?? []
        check("Import… makes a new table from the CSV file, every row and value as exported",
              importing.isNewTable && report?.documents == 2 && report?.failed == 0 && !copied.isEmpty && copied == source,
              "\(report?.documents ?? -1) rows, \(report?.issues.first?.message ?? "") · \(copied) vs \(source)")
        await SelfTest.endTransferSheets(on: window)
    }

    // MARK: Disconnecting and deleting

    /// Disconnect, sent up the window's chain with the connection selected.
    private func disconnect(_ saved: SavedConnection, in controller: MySQLWindowController, label: String) async {
        guard let window = controller.window else { return }
        controller.workspace.closeTabs { $0.connection.id == saved.id }
        controller.workspace.treeSelection = .connection(saved.id)
        _ = (window.firstResponder ?? window).tryToPerform(#selector(RelationalWindowController.disconnectSelected(_:)), with: nil)
        check("\(label) disconnects the connection", await waitFor(15) { !app.isConnected(saved.id) && controller.workspace.connection(saved.id) == nil })
    }

    /// The Connection Manager's Delete…, confirmed: the connection and its password go.
    private func delete(_ saved: SavedConnection, over window: NSWindow, label: String) async {
        ConnectionManager.show(app: app, over: window)
        _ = await waitFor { window.attachedSheet != nil }
        guard let state = ConnectionManager.shownState, let manager = window.attachedSheet else {
            check("the Connection Manager opens to delete \(label)", false)
            await app.library.delete([saved.id])
            return
        }
        state.selection = [saved.id]
        state.deleteSelected(over: manager)
        let asked = await waitFor(10) { manager.attachedSheet != nil }
        if let alert = manager.attachedSheet { manager.endSheet(alert, returnCode: .alertFirstButtonReturn) }
        let gone = await waitFor(10) { app.library[saved.id] == nil }
        let secrets = try? await app.library.secrets(for: saved.id)
        check("Delete… in the Connection Manager asks, then deletes \(label) and its password", asked && gone && secrets?.password == nil)
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }
        if !gone { await app.library.delete([saved.id]) }
    }

    // MARK: Pasting, links, Preferred TLS, an ordinary account

    /// New Connection ▸ MySQL ▸ a pasted `mysql://` string: the editor filled in, the password kept for the keychain and
    /// out of the string it shows; Test Connection works with it; Cancel saves nothing.
    private func checkPaste(over window: NSWindow, ca: CACertificate) async {
        let before = app.library.connections.count
        ConnectionManager.show(app: app, over: window, startingWith: .newConnection)
        _ = await waitFor { window.attachedSheet != nil }
        let state = ConnectionManager.shownState
        state?.choosePasteOrManual(.mySQL)
        state?.usesPastedString = true
        let encoded = password.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? password
        state?.pastedString = "mysql://admin:\(encoded)@127.0.0.1:\(port)/pugshop?ssl-mode=VERIFY_IDENTITY"
        state?.continueFromPaste(.mySQL)
        guard case .mySQLEditor(let editor)? = state?.page else {
            check("a pasted mysql:// string opens the MySQL editor", false, state?.pasteProblem ?? "")
            ConnectionManager.closeIfOpen()
            return
        }
        let shown = editor.draft.connectionString
        check("a pasted mysql:// string fills in the MySQL editor: the host, port, database, account and TLS, the password kept out of sight",
              editor.isNew && editor.draft.profile.kind == .mySQL && editor.draft.profile.host == "127.0.0.1" && editor.draft.port == String(port)
                  && editor.draft.profile.database == "pugshop" && editor.draft.user == "admin" && editor.draft.profile.tlsMode == .verifyIdentity
                  && editor.draft.password == password && !shown.contains(password) && !shown.contains(encoded) && editor.draft.profile.aws == nil,
              editor.problem ?? shown)
        // A string can't hold a CA certificate: it's chosen on the TLS tab.
        editor.draft.profile.certificateAuthorities = .custom(ca)
        await testConnection(editor, label: "a pasted string", tls: true)
        editor.close()
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }
        check("closing the editor without saving keeps nothing of the pasted string", app.library.connections.count == before)
    }

    /// A `mysql://` link from another app: the MySQL editor, filled in; its password is kept only once the connection is
    /// saved.
    private func checkLink(over window: NSWindow, ca: CACertificate) async {
        let encoded = password.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? password
        guard let url = URL(string: "mysql://admin:\(encoded)@127.0.0.1:\(port)/pugshop") else { return }
        let before = app.library.connections.count
        func open() async -> MySQLConnectionEditorState? {
            delegate.application(NSApp, open: [url])
            var shown: MySQLConnectionEditorState?
            _ = await waitFor(10) {
                if case .mySQLEditor(let editor)? = ConnectionManager.shownState?.page { shown = editor }
                return shown != nil
            }
            return shown
        }
        let first = await open()
        check("a mysql:// link opens a new MySQL connection in the editor, filled in from the link",
              first?.isNew == true && first?.draft.profile.kind == .mySQL && first?.draft.profile.host == "127.0.0.1" && first?.draft.port == String(port)
                  && first?.draft.profile.database == "pugshop" && first?.draft.user == "admin" && first?.draft.password == password,
              first.map { $0.problem ?? $0.draft.connectionString } ?? "no editor")
        first?.close()
        ConnectionManager.closeIfOpen()
        _ = await waitFor { NSApp.windows.allSatisfy { $0.attachedSheet == nil } }
        var left: ConnectionSecrets?
        if let id = first?.draft.profile.id { left = try? await app.library.secrets(for: id) }
        check("closing it without saving keeps nothing, the link’s password neither", app.library.connections.count == before && left?.password == nil)
        guard let editor = await open() else {
            check("the mysql:// link opens the editor again", false)
            return
        }
        editor.draft.profile.name = "Self-Test MySQL Link"
        editor.draft.profile.tlsMode = .verifyIdentity
        editor.draft.profile.certificateAuthorities = .custom(ca)
        let saved = await editor.save()
        editor.close()
        ConnectionManager.closeIfOpen()
        _ = await waitFor { NSApp.windows.allSatisfy { $0.attachedSheet == nil } }
        guard let saved else {
            check("the link’s connection is saved", false, editor.problem ?? "")
            return
        }
        let secrets = try? await app.library.secrets(for: saved.id)
        check("saving the link’s connection keeps its password in the keychain", saved.kind == .mySQL && secrets?.password == password)
        await app.library.delete([saved.id])
    }

    /// A `mysql://` link that makes a database on connecting (`init-command`): Test Connection waits until it's been looked at,
    /// Remove Them leaves it out, and Keep These Settings runs it, as the databases on the server say each time.
    private func checkLinkStatements(ca: CACertificate) async {
        let encoded = password.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? password
        let name = scratch + "_link"
        guard let url = URL(string: "mysql://admin:\(encoded)@127.0.0.1:\(port)/pugshop?init-command=CREATE%20DATABASE%20IF%20NOT%20EXISTS%20\(name)"),
              let connector = app.relationalConnector(for: .mySQL) else { return }
        let plain = SavedConnection(mySQL: MySQLProfile(name: "Self-Test MySQL Link", kind: .mySQL, host: "127.0.0.1", port: port, authentication: .password(user: "admin"),
                                                        tlsMode: .verifyIdentity, certificateAuthorities: .custom(ca)))
        guard let session = try? await connector.connect(plain, secrets: ConnectionSecrets(password: password)) else {
            check("a connection of its own says which databases a link’s SQL made", false)
            return
        }
        func exists() async -> Bool? { (try? await session.databases())?.contains { $0.name == name } }
        func opened() async -> MySQLConnectionEditorState? {
            delegate.application(NSApp, open: [url])
            var shown: MySQLConnectionEditorState?
            _ = await waitFor(10) {
                if case .mySQLEditor(let editor)? = ConnectionManager.shownState?.page { shown = editor }
                return shown != nil
            }
            shown?.draft.profile.tlsMode = .verifyIdentity
            shown?.draft.profile.certificateAuthorities = .custom(ca)
            return shown
        }
        func close(_ editor: MySQLConnectionEditorState?) async {
            editor?.close()
            ConnectionManager.closeIfOpen()
            _ = await waitFor { NSApp.windows.allSatisfy { $0.attachedSheet == nil } }
        }
        let asked = await opened()
        asked?.test()
        let tested = asked?.isTesting == true || asked?.showsTest == true
        let unseen = await exists()
        check("a link’s SQL isn’t run before it’s been looked at: Test Connection goes back to it",
              asked?.draft.stringCautions == [.statements] && !tested && unseen == false, asked?.problem ?? "no editor")
        asked?.removeStringSettings()
        asked?.test()
        _ = await waitFor(90) { asked?.isTesting == false }
        let removed = await exists()
        check("Remove Them leaves a link’s SQL out: Test Connection reaches the server and nothing is run", asked?.testResult != nil && removed == false,
              asked?.testFailure ?? "")
        asked?.showsTest = false
        await close(asked)
        let kept = await opened()
        kept?.keepStringSettings()
        kept?.test()
        _ = await waitFor(90) { kept?.isTesting == false }
        let made = await exists()
        check("Keep These Settings runs a link’s SQL on connecting", kept?.testResult != nil && made == true, kept?.testFailure ?? "")
        kept?.showsTest = false
        await close(kept)
        _ = try? await session.execute("DROP DATABASE IF EXISTS `\(name)`", in: "")
        let left = await exists()
        check("the link’s database is dropped", left == false)
        await session.disconnect()
    }

    /// A second connection to the same server with TLS left at Preferred: TLS is used, since the server offers it.
    private func checkPreferredTLS(over window: NSWindow) async {
        guard let made = await newConnection(over: window, name: "Self-Test MySQL Preferred TLS", user: "admin", tlsMode: .preferred, ca: nil) else { return }
        await testConnection(made.editor, label: "TLS Preferred", tls: true)
        guard let saved = await made.editor.save(connecting: true) else {
            check("the Preferred TLS connection is saved", false, made.editor.problem ?? "")
            ConnectionManager.closeIfOpen()
            return
        }
        made.state.finishEditing(saved, connect: true)
        if let (controller, connection) = await openedConnection(saved, label: "Save & Connect (TLS Preferred)") {
            check("with TLS Preferred the connection uses TLS, without checking the server’s certificate",
                  saved.mySQL?.tlsMode == .preferred && saved.mySQL?.certificateAuthorities == .system
                      && connection.mySQLServerInfo?.tlsVersion?.hasPrefix("TLSv1.") == true,
                  connection.mySQLServerInfo?.tlsVersion ?? "no TLS")
            await disconnect(saved, in: controller, label: "Disconnect (TLS Preferred)")
        }
        await app.library.delete([saved.id])
    }

    /// The ordinary account signs in and sees only its own databases: pugshop and the scratch ones it may make.
    private func checkLimitedAccount(over window: NSWindow, ca: CACertificate) async {
        guard server.isEmpty || server.hasPrefix("community") else {
            print("SELFTEST NOTE \(server) has no \(Self.limitedUser) account (set up like Aurora): its checks are left out")
            return
        }
        guard let made = await newConnection(over: window, name: "Self-Test MySQL Limited", user: Self.limitedUser, tlsMode: .verifyIdentity, ca: ca) else { return }
        await testConnection(made.editor, label: "an ordinary account", tls: true)
        let tested = made.editor.testResult?.databases ?? []
        guard let saved = await made.editor.save(connecting: true) else {
            check("the ordinary account’s connection is saved", false, made.editor.problem ?? "")
            ConnectionManager.closeIfOpen()
            return
        }
        made.state.finishEditing(saved, connect: true)
        if let (controller, connection) = await openedConnection(saved, label: "Save & Connect (\(Self.limitedUser))") {
            let own = (connection.databases ?? []).filter { !$0.isSystem }.map(\.name)
            let listed = await explorerDatabases(on: connection)
            func isItsOwn(_ name: String) -> Bool { name == "pugshop" || name.hasPrefix("puggledb_t_") }
            check("\(Self.limitedUser) signs in and sees only its own databases: pugshop, not mysql or sys",
                  connection.mySQLServerInfo?.currentUser.hasPrefix(Self.limitedUser + "@") == true && own.contains("pugshop") && own.allSatisfy(isItsOwn)
                      && listed.contains("pugshop") && listed.allSatisfy(isItsOwn) && !tested.contains("mysql") && !tested.contains("sys"),
                  "databases: \(own), explorer: \(listed), Test Connection: \(tested)")
            await disconnect(saved, in: controller, label: "Disconnect (\(Self.limitedUser))")
        }
        await app.library.delete([saved.id])
    }
}
#endif
