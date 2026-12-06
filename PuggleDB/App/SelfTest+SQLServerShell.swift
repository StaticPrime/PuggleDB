#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI

/// The self-test's checks of the SQL Server window itself. The main self-test's (`checkSQLServerShell`), against the
/// made-up `SampleSQLServer`: SQL Server and Azure SQL Database connections open SQL Server windows, the connector
/// registry, the explorer tree from the kind's explorer, tabs and their rules, the shared commands going to the selected
/// tab's area, the inspector and the drawer, saved queries, the sample's canned runs, a lost connection, the menu bar for
/// four kinds and its shortcuts, links, the Connection Manager's SQL Server editor, the Entra client ID and lent task
/// sessions; then each area's own checks on the sample (`checkSQLServer<Area>OnSample`). The SQL Server self-test's
/// (`checkSQLServerWindow`), against a real server. Check names start with "sqlserver window: ".
extension SelfTest {
    static func checkSQLServerShell(app: AppModel, from mongoWindow: MainWindowController) async {
        guard let mongoNSWindow = mongoWindow.window else { return }
        let shop = SampleSQLServer.connection("Self-Test SQL Server")
        let azure = SampleSQLServer.connection("Self-Test Azure SQL", kind: .azureSQL, color: .blue, host: "pugshop.database.windows.net")
        let unreachable = SampleSQLServer.connection("Self-Test SQL Server Unreachable", color: .red, host: SampleSQLServer.unreachableHost)
        let production = SampleSQLServer.connection("Self-Test SQL Server Production", color: .purple, environment: .production, isReadOnly: true)
        for saved in [shop, azure, unreachable, production] { try? await app.library.save(saved, secrets: ConnectionSecrets()) }
        defer { MenuBuilder.follow(.mongoDB) }

        // MARK: Kinds and windows
        check("sqlserver window: SQL Server and Azure SQL Database can be chosen, and both open in SQL Server windows",
              DatabaseKind.sqlServer.isSupported && DatabaseKind.azureSQL.isSupported && DatabaseKind.azureSQL.windowKind == .sqlServer
                  && app.relationalConnector(for: .azureSQL) != nil)
        let windowsBefore = app.windows.count
        guard let window = app.connect([shop], from: mongoNSWindow, inNewWindow: false) as? SQLServerWindowController, let nsWindow = window.window else {
            check("sqlserver window: a SQL Server connection opens in a SQL Server window", false)
            return
        }
        let workspace = window.workspace
        check("sqlserver window: a SQL Server connection from a MongoDB window opens a SQL Server window",
              window.kind == .sqlServer && app.windows.count == windowsBefore + 1 && app.frontmostWindow === window, "\(app.windows.map(\.kind))")
        check("sqlserver window: the first SQL Server window keeps its frame under its own autosave name", nsWindow.frameAutosaveName == "PuggleDBSQLServerWindow")
        check("sqlserver window: PuggleDB opens with a SQL Server window next time", app.settings.lastWindowKind == .sqlServer)
        guard let open = workspace.connection(shop.id) else {
            check("sqlserver window: the connection is in the SQL Server window", false)
            return
        }
        let connected = await waitFor(20) { open.session != nil && open.databases != nil }
        check("sqlserver window: a SQL Server connection connects through the app's connector for its kind and lists its databases, the system's too",
              connected && open.databases?.map(\.name) == ["analytics", "archive", "master", "model", "msdb", "pugshop", "tempdb"]
                  && open.database("master")?.isSystem == true,
              open.databases.map { $0.map(\.name).joined(separator: ", ") } ?? (open.databasesError ?? "\(open.state)"))
        check("sqlserver window: it knows the server as SQL Server describes itself",
              open.serverDescription == "SQL Server 2022 (16.0.4135.4), Developer Edition (64-bit)" && open.sqlServerInfo?.majorVersion == 16
                  && !open.isAzureSQLDatabase && open.initialDatabase == "pugshop", open.serverDescription)
        check("sqlserver window: the window's title follows the selected connection", await waitFor { nsWindow.title == "Self-Test SQL Server" }, nsWindow.title)

        app.connect([azure], from: nsWindow, inNewWindow: false)
        let azureOpen = workspace.connection(azure.id)
        check("sqlserver window: an Azure SQL Database connection opens in the SQL Server window", azureOpen != nil && app.sqlServerWindows.count == 1
              && app.windows.count == windowsBefore + 1)
        _ = await waitFor(20) { azureOpen?.databases != nil }
        check("sqlserver window: it knows it's Azure SQL Database, whose server lists master and its own databases",
              azureOpen?.isAzureSQLDatabase == true && azureOpen?.databases?.map(\.name) == ["analytics", "archive", "master", "pugshop"],
              azureOpen?.databases.map { $0.map(\.name).joined(separator: ", ") } ?? "")
        check("sqlserver window: SQL connections are found across the windows",
              app.openRelationalConnection(shop.id) === open && app.isConnected(azure.id) && app.window(showing: azure.id) === window)

        app.connect([unreachable], from: nsWindow, inNewWindow: false)
        let failing = workspace.connection(unreachable.id)
        let failed = await waitFor(20) { if case .failed = failing?.state { true } else { false } }
        var saysWhy = false
        if case .failed(let message)? = failing?.state { saysWhy = message == SampleSQLServer.unreachableMessage }
        check("sqlserver window: a SQL Server connection that can't connect says why", failed && saysWhy, "\(String(describing: failing?.state))")
        workspace.disconnect(unreachable.id)

        // MARK: The explorer tree
        await open.loadExplorerRoots()
        check("sqlserver window: the explorer tree's top nodes come from the kind's explorer",
              open.explorerRoots?.map(\.title) == ["Databases", "Security", "Server Objects", "Management", "SQL Server Agent"],
              open.explorerErrors[""] ?? (open.explorerRoots?.map(\.title).joined(separator: ", ") ?? ""))
        var pugshopNode: RelationalExplorerNode?
        if let databases = open.explorerRoots?.first {
            await open.loadChildren(of: databases)
            let children = open.explorerChildren[databases.id] ?? []
            pugshopNode = children.first { $0.title == "pugshop" }
            check("sqlserver window: a node's children are read when asked for: the databases, the system's in a folder of their own",
                  children.map(\.title) == ["System Databases", "analytics", "archive", "pugshop"], children.map(\.title).joined(separator: ", "))
            let archive = children.first { $0.title == "archive" }
            check("sqlserver window: an offline database is dimmed, says so, and doesn't open",
                  archive?.isDimmed == true && archive?.badges.map(\.text) == ["Offline"] && archive?.isExpandable == false)
            open.forgetChildren(of: databases.id)
            check("sqlserver window: a node's children can be forgotten, to be read again", open.explorerChildren[databases.id] == nil)
        }
        if let pugshopNode {
            await open.loadChildren(of: pugshopNode)
            let tables = open.explorerChildren[pugshopNode.id]?.first { $0.kind == "tables" }
            if let tables { await open.loadChildren(of: tables) }
            let names = tables.flatMap { open.explorerChildren[$0.id] }?.map(\.title) ?? []
            check("sqlserver window: a database's tables are listed under it", names.contains("dbo.Orders") && names.contains("sales.Invoices"),
                  names.joined(separator: ", "))
        }
        if let azureOpen {
            await azureOpen.loadExplorerRoots()
            check("sqlserver window: Azure SQL Database's explorer has only what it has: databases and security",
                  azureOpen.explorerRoots?.map(\.title) == ["Databases", "Security"])
        }

        // MARK: The explorer's selection and the inspector
        if let pugshopNode { workspace.treeSelection = .node(open.id, pugshopNode) }
        check("sqlserver window: the window's subtitle follows the explorer's selection", await waitFor { nsWindow.subtitle == "pugshop" }, nsWindow.subtitle)
        check("sqlserver window: commands act on the explorer's selection", window.selectedConnection === open && window.selectedDatabase == "pugshop")
        // The inspector opens as it was last (the split view remembers it), so these go from however it opened.
        check("sqlserver window: the inspector has the areas' panes, the explorer's Details first, and opens as it was last",
              workspace.inspector.panes.first?.id == "explorer.details" && workspace.inspector.isShown == !window.inspectorItem.isCollapsed)
        let wasShown = workspace.inspector.isShown
        window.toggleInspector(nil)
        let toggled = await waitFor { window.inspectorItem.isCollapsed == wasShown }
        check("sqlserver window: View ▸ Show Inspector (or Hide Inspector) shows or hides it", workspace.inspector.isShown != wasShown && toggled)
        window.toggleInspector(nil)
        let back = await waitFor { window.inspectorItem.isCollapsed != wasShown }
        check("sqlserver window: …and back again", workspace.inspector.isShown == wasShown && back)

        // MARK: Tabs
        let orders = RelationalObjectRef(database: "pugshop", schema: "dbo", name: "Orders")
        let console = workspace.openConsole(in: open, database: "pugshop", script: "SELECT 1;")
        let table = workspace.openTable(orders, in: open)
        let structure = workspace.openStructure(orders, in: open)
        let ddl = workspace.openDDL(.object(orders, .table), in: open)
        check("sqlserver window: consoles, tables, structures and definitions open in tabs, the last one selected",
              workspace.tabs.map(\.title) == ["Console", "Orders", "Orders", "Orders"] && workspace.selectedTab?.model === ddl,
              workspace.tabs.map(\.title).joined(separator: ", "))
        check("sqlserver window: a table's rows, its structure and its definition each open once",
              workspace.openTable(orders, in: open) === table && workspace.openStructure(orders, in: open) === structure
                  && workspace.openDDL(.object(orders, .table), in: open) === ddl && workspace.tabs.count == 4)
        let filtered = workspace.openTable(orders, in: open, whereClause: "Status = N'new'")
        check("sqlserver window: a filtered table opens in a tab of its own", filtered !== table && workspace.tabs.count == 5)
        workspace.closeTab(workspace.tab(of: filtered)?.id ?? UUID())
        check("sqlserver window: each tab says what it's in", workspace.tabs.first?.subtitle == "pugshop · Self-Test SQL Server",
              workspace.tabs.first?.subtitle ?? "")
        workspace.selectedTabID = workspace.tab(of: structure)?.id
        check("sqlserver window: the window's title and subtitle follow the selected tab",
              await waitFor { nsWindow.title == "Self-Test SQL Server" && nsWindow.subtitle == "pugshop · Orders" }, nsWindow.title + " / " + nsWindow.subtitle)
        let tool = workspace.openTool("selftest.tool", in: open) { SelfTestSQLServerTool(connection: open) }
        check("sqlserver window: a kind's own tool opens once per connection",
              workspace.openTool("selftest.tool", in: open) { SelfTestSQLServerTool(connection: open) } === tool && workspace.tabs.count == 5)
        if let consoleTab = workspace.tab(of: console), let tableTab = workspace.tab(of: table) {
            workspace.switchDatabase(of: consoleTab, to: "analytics")
            workspace.switchDatabase(of: tableTab, to: "analytics")
            check("sqlserver window: a console moves to another database, a table doesn't", console.database == "analytics" && table.database == "pugshop")
            workspace.moveTab(consoleTab.id, to: workspace.tabs.count)
            check("sqlserver window: a tab moves", workspace.tabs.last === consoleTab)
            workspace.selectedTabID = consoleTab.id
            workspace.selectTab(offset: 1)
            check("sqlserver window: the next tab after the last is the first", workspace.selectedTab === workspace.tabs.first)
        }

        // MARK: The shared commands go to the selected tab's area
        workspace.selectedTabID = workspace.tab(of: tool)?.id
        check("sqlserver window: a shared command goes to the selected tab: a tool that answers Run",
              isEnabled(#selector(RelationalWindowController.runQuery(_:)), in: nsWindow)
                  && !isEnabled(#selector(RelationalWindowController.stopQuery(_:)), in: nsWindow))
        window.runQuery(nil)
        check("sqlserver window: …and runs it", tool.runs == 1)
        workspace.selectedTabID = workspace.tab(of: table)?.id
        check("sqlserver window: a shared command the selected tab's area doesn't answer is disabled",
              !isEnabled(#selector(RelationalWindowController.runScript(_:)), in: nsWindow))
        check("sqlserver window: a SQL Server window answers the shared commands and its own",
              isEnabled(#selector(RelationalWindowController.closeTab(_:)), in: nsWindow)
                  && isEnabled(#selector(DatabaseWindowController.showConnectionManager(_:)), in: nsWindow)
                  && isEnabled(#selector(RelationalWindowController.disconnectSelected(_:)), in: nsWindow)
                  && isEnabled(#selector(RelationalWindowController.newConsole(_:)), in: nsWindow)
                  && isEnabled(#selector(RelationalWindowController.toggleInspector(_:)), in: nsWindow))
        check("sqlserver window: MongoDB's and Redis's commands are disabled in a SQL Server window",
              !isEnabled(#selector(MainWindowController.openShell(_:)), in: nsWindow) && !isEnabled(#selector(RedisWindowController.newKey(_:)), in: nsWindow)
                  && !isEnabled(#selector(MainWindowController.addGridFSBucket(_:)), in: nsWindow))
        check("sqlserver window: SQL Server's commands are disabled in a MongoDB window",
              !isEnabled(#selector(RelationalWindowController.runBatch(_:)), in: mongoNSWindow)
                  && !isEnabled(#selector(SQLServerWindowController.backUpDatabase(_:)), in: mongoNSWindow)
                  && !isEnabled(#selector(RelationalWindowController.toggleInspector(_:)), in: mongoNSWindow))
        if let pugshopNode { workspace.treeSelection = .node(open.id, pugshopNode) }
        window.newConsole(nil)
        check("sqlserver window: New Console opens a console on the selected database",
              workspace.selectedTab?.console?.database == "pugshop" && workspace.selectedTab?.console?.script == "")
        workspace.closeTabs { _ in true }
        check("sqlserver window: closing a tab stops it, and the window shows its welcome again", workspace.tabs.isEmpty)

        // MARK: Saved SQL Server queries
        mongoWindow.bringForward()
        let query = SavedQuery(name: "Self-Test SQL Server query", body: .sqlServer("SELECT COUNT(*) FROM dbo.Orders;"),
                               target: QueryTarget(connectionID: shop.id, connectionName: shop.name, database: "pugshop"))
        check("sqlserver window: a saved SQL Server query opens in a console in its connection's window",
              app.load(query) == nil && app.frontmostWindow === window && workspace.selectedTab?.console?.database == "pugshop"
                  && workspace.selectedTab?.console?.script == "SELECT COUNT(*) FROM dbo.Orders;" && workspace.selectedTab?.savedQueryID == query.id)
        workspace.closeTabs { _ in true }

        // MARK: The sample server
        await checkSQLServerSample(open)

        // MARK: The drawer
        check("sqlserver window: without panels, the drawer doesn't show", !workspace.drawer.hasPanels && !workspace.drawer.isOpen)
        workspace.drawer.setPanels([RelationalPanel(id: "selftest.panel", place: .drawer, title: "Self-Test", symbol: "checkmark") { _, _ in
            AnyView(Text("Self-test"))
        }])
        workspace.drawer.show("selftest.panel")
        check("sqlserver window: an area's drawer panel shows and hides", workspace.drawer.isOpen && workspace.drawer.isShowing("selftest.panel"))
        workspace.drawer.toggle("selftest.panel")
        check("sqlserver window: …and hides", !workspace.drawer.isOpen)
        workspace.drawer.setPanels(window.panels.filter { $0.place == .drawer })

        // MARK: Production connections
        app.connect([production], from: nsWindow, inNewWindow: false)
        _ = await waitFor { workspace.connection(production.id)?.session != nil }
        workspace.treeSelection = .connection(production.id)
        check("sqlserver window: a read-only connection says so in the window's subtitle, and a production one leaves “Production” to its tabs' headers",
              await waitFor { nsWindow.subtitle == "Read-Only" } && workspace.connection(production.id)?.isProduction == true,
              nsWindow.subtitle)
        await checkToolbarRoom("sqlserver", "Export, Activity and Status", controller: window, sidebarWidth: 280,
                               tools: ["Export", "Activity", "ServerStatus"],
                               inspector: ToolbarCheckInspector(isShown: { workspace.inspector.isShown }, show: { workspace.inspector.isShown = $0 }))
        workspace.disconnect(production.id)

        // MARK: A lost connection
        let tabsBefore = workspace.tabs.count
        workspace.openConsole(in: open)
        open.noteFailure(DatabaseError.connection(message: "The self-test dropped the connection."))
        check("sqlserver window: a lost connection says so and keeps its tabs", open.session == nil && open.wasLost && workspace.tabs.count == tabsBefore + 1)
        open.start()
        let reconnected = await waitFor(20) { open.session != nil && open.databases != nil }
        check("sqlserver window: Retry connects again", reconnected && !open.wasLost, "\(open.state)")
        workspace.closeTabs { _ in true }

        // MARK: Lent sessions for tasks
        let lender = SessionLender(app: app)
        let lent = try? await lender.relationalSession(for: shop.id)
        let connectedForTask = try? await lender.relationalSession(for: production.id)
        check("sqlserver window: a task borrows the window's session, or connects a SQL connection of its own through the registry",
              lent === open.session && connectedForTask != nil && connectedForTask !== open.session)
        await lender.closeOpened()

        // MARK: Each area's checks on the sample
        workspace.treeSelection = .connection(open.id)
        await checkSQLServerExplorerOnSample(app: app, controller: window, connection: open)
        await checkSQLServerConsoleOnSample(app: app, controller: window, connection: open)
        await checkSQLServerTableOnSample(app: app, controller: window, connection: open)
        await checkSQLServerStructureOnSample(app: app, controller: window, connection: open)
        await checkSQLServerPlansOnSample(app: app, controller: window, connection: open)
        await checkSQLServerTransferOnSample(app: app, controller: window, connection: open)
        await checkSQLServerAdminServerOnSample(app: app, controller: window, connection: open)
        await checkSQLServerAdminDataOnSample(app: app, controller: window, connection: open)
        await checkSQLServerConnectOnSample(app: app, controller: window, connection: open)
        await checkSQLServerPickerNamesWrittenTwoWays(app: app, controller: window)
        await checkSQLServerTwinColumns(app: app, controller: window)

        // MARK: The menu bar, links, the Connection Manager and sign-in
        checkMenusForFourKinds()
        checkSQLServerShortcuts()
        checkSQLServerLinks()
        checkSQLServerText()
        await checkSQLServerEditor(app: app, over: nsWindow)
        checkEntraClientID()

        // MARK: Cleaning up
        window.window?.close()
        check("sqlserver window: closing the SQL Server window disconnects its connections",
              !app.isConnected(shop.id) && !app.isConnected(azure.id) && app.windows.count == windowsBefore && app.sqlServerWindows.isEmpty)
        await app.library.delete([shop.id, azure.id, unreachable.id, production.id])
        mongoWindow.bringForward()
    }

    /// The made-up server's canned answers, on the session and on a connection of its own.
    private static func checkSQLServerSample(_ open: RelationalOpenConnection) async {
        guard let session = open.sqlServerSession else { return }
        SampleSQLServer.recorder.clear()
        let version = try? await session.query("SELECT @@VERSION", in: "pugshop")
        check("sqlserver window: the sample server answers SQL by its text: SELECT @@VERSION",
              (version?.rows.first?.first ?? nil)?.hasPrefix("Microsoft SQL Server 2022") == true)
        let customers = try? await session.query("select *  from dbo.Customers;", in: "pugshop")
        check("sqlserver window: …a table's rows, whatever the case and spacing", customers?.rows.count == 5 && customers?.columns.first?.name == "CustomerID")
        do {
            _ = try await session.execute("SELECT 42 AS answer", in: "pugshop")
            check("sqlserver window: …and an error for SQL it has no answer for", false)
        } catch {
            check("sqlserver window: …and an error for SQL it has no answer for", error.localizedDescription.contains("no answer"), error.localizedDescription)
        }
        guard let own = try? await session.openConnection(database: "pugshop") else {
            check("sqlserver window: the sample server opens connections of their own", false)
            return
        }
        _ = try? await own.execute("USE analytics")
        _ = try? await own.execute("BEGIN TRANSACTION")
        let database = await own.currentDatabase
        let transaction = await own.transactionStatus
        check("sqlserver window: a connection of its own follows USE and transactions", database == "analytics" && transaction == .inTransaction && own.processID > 50,
              "\(database), \(transaction)")
        let started = Date()
        let slow = Task { try await own.execute("WAITFOR DELAY '00:00:30'") }
        try? await Task.sleep(for: .milliseconds(150))
        await own.cancel()
        var cancelled = false
        if case .failure(let error) = await slow.result { cancelled = error is CancellationError }
        check("sqlserver window: Stop cancels a slow run", cancelled && Date().timeIntervalSince(started) < 10)
        await own.close()
        check("sqlserver window: the sample server records what it was sent", SampleSQLServer.recorder.sentSQL.contains("USE analytics"),
              SampleSQLServer.recorder.sentSQL.joined(separator: " | "))
    }

    /// The menu bar as each kind of window has it, now that there are four: a SQL Server window's Table and Row menus and
    /// its names for the commands it shares, the other kinds' commands hidden in it, its own hidden in theirs, and every
    /// key equivalent still the menu bar's only one.
    private static func checkMenusForFourKinds() {
        typealias S = SQLServerWindowController
        typealias Q = RelationalWindowController
        typealias W = MainWindowController
        typealias P = PostgresWindowController
        typealias R = RedisWindowController
        func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in [item] + (item.submenu.map { $0 === NSApp.servicesMenu ? [] : items(in: $0) } ?? []) }
        }
        let all = NSApp.mainMenu.map(items) ?? []
        func menuItem(_ action: Selector) -> NSMenuItem? { all.first { $0.action == action } }
        func title(_ action: Selector) -> String? { menuItem(action)?.title }
        func hidden(_ action: Selector) -> Bool { menuItem(action)?.isHidden == true }
        func shown(_ action: Selector) -> Bool { menuItem(action)?.isHidden == false }
        func menuTitle(holding action: Selector) -> String? {
            NSApp.mainMenu?.items.first { $0.submenu?.items.contains { $0.action == action } == true }?.title
        }
        func submenuItem(_ title: String) -> NSMenuItem? { all.first { $0.submenu != nil && $0.submenu?.title == title } }
        func failing(_ parts: [(String, Bool)]) -> String { parts.filter { !$0.1 }.map(\.0).joined(separator: ", ") }

        // Named afresh: a key pressed over a table tab has AppKit put that tab's words (Run Query) on the items.
        MenuBuilder.follow(.mongoDB)
        MenuBuilder.follow(.sqlServer)
        check("sqlserver window: a SQL Server window's menu bar has Table and Row menus",
              menuTitle(holding: #selector(Q.showStructure(_:))) == "Table" && menuTitle(holding: #selector(Q.submitChanges(_:))) == "Row",
              "\(menuTitle(holding: #selector(Q.showStructure(_:))) ?? "")")
        let names: [(Selector, String)] = [
            (#selector(Q.runQuery(_:)), "Run Statement"), (#selector(Q.runScript(_:)), "Run All"), (#selector(Q.explainQuery(_:)), "Show Estimated Plan"),
            (#selector(Q.explainAnalyze(_:)), "Show Actual Plan"), (#selector(Q.restoreSQLFile(_:)), "Run SQL File…"),
            (#selector(S.showServerSettings(_:)), "Server Properties"), (#selector(Q.addDatabase(_:)), "New Database…"),
            (#selector(Q.insertDocument(_:)), "Add Row"), (#selector(Q.countDocuments(_:)), "Count Rows"), (#selector(Q.clearQuery(_:)), "Clear Filter"),
            (#selector(Q.openSelectedCollection(_:)), "Open Table in New Tab"), (#selector(Q.newConsole(_:)), "New Console"),
        ]
        let misnamed = names.filter { title($0.0) != $0.1 || !shown($0.0) }.map { title($0.0) ?? "\($0.0)" }
        check("sqlserver window: …names the commands it shares as SQL Server does, and shows them", misnamed.isEmpty, misnamed.joined(separator: ", "))
        let foreign: [Selector] = [
            #selector(W.openShell(_:)), #selector(W.openSQL(_:)), #selector(W.addCollection(_:)), #selector(W.addGridFSBucket(_:)),
            #selector(ResultActions.editDocument(_:)), #selector(R.newKey(_:)), #selector(R.toggleCLI(_:)), #selector(R.flushDatabase(_:)),
            #selector(W.manageUsers(_:)), #selector(W.showCurrentOperations(_:)), #selector(R.toggleRawOutput(_:)), #selector(P.openReferencingRows(_:)),
            #selector(W.openAggregationEditor(_:)), #selector(R.switchDatabase(_:)),
        ]
        check("sqlserver window: …hides MongoDB's, PostgreSQL's and Redis's own commands", foreign.allSatisfy(hidden),
              foreign.filter { !hidden($0) }.map { title($0) ?? "" }.joined(separator: ", "))
        let own: [Selector] = [
            #selector(Q.runBatch(_:)), #selector(Q.specifyTemplateValues(_:)), #selector(Q.checkSyntax(_:)), #selector(Q.toggleInspector(_:)),
            #selector(Q.generateScripts(_:)), #selector(Q.openRowsReferencing(_:)), #selector(Q.scriptAs(_:)), #selector(Q.newObject(_:)),
            #selector(S.backUpDatabase(_:)), #selector(S.showAgent(_:)), #selector(S.showQueryStore(_:)), #selector(S.showReport(_:)),
            #selector(S.takeDatabaseOffline(_:)), #selector(Q.newSchema(_:)), #selector(Q.submitChanges(_:)), #selector(S.showServerStatus(_:)),
            #selector(ResultActions.copyValue(_:)),
        ]
        check("sqlserver window: …shows its own, and what it shares with PostgreSQL", own.allSatisfy(shown),
              own.filter { !shown($0) }.map { title($0) ?? "\($0)" }.joined(separator: ", "))
        let submenus = failing([("Database Tasks", submenuItem("Database Tasks")?.isHidden == false), ("Reports", submenuItem("Reports")?.isHidden == false),
                                ("Script As", submenuItem("Script As")?.isHidden == false), ("New Object", submenuItem("New Object")?.isHidden == false),
                                ("Page Size", submenuItem("Page Size")?.isHidden == false), ("Format hidden", submenuItem("Format")?.isHidden == true),
                                ("every script kind", submenuItem("Script As")?.submenu?.items.count == RelationalScriptKind.allCases.count)])
        check("sqlserver window: …and its submenus", submenus.isEmpty, submenus)

        for kind in [DatabaseKind.mongoDB, .postgreSQL, .redis] {
            MenuBuilder.follow(kind)
            let sqlServerOnly: [Selector] = [#selector(Q.runBatch(_:)), #selector(Q.toggleInspector(_:)), #selector(S.backUpDatabase(_:)),
                                             #selector(S.showAgent(_:)), #selector(Q.scriptAs(_:)), #selector(Q.openRowsReferencing(_:))]
            let leaks = sqlServerOnly.filter { !hidden($0) }.map { title($0) ?? "" }
                + (submenuItem("Database Tasks")?.isHidden == true ? [] : ["Database Tasks"])
            check("sqlserver window: a \(kind.displayName) window's menu bar hides SQL Server's commands", leaks.isEmpty, leaks.joined(separator: ", "))
        }
        MenuBuilder.follow(.mongoDB)

        // A hidden item still answers its key equivalent, so no two items may share one.
        var seen: [String: String] = [:]
        var duplicates: [String] = []
        for item in all where !item.keyEquivalent.isEmpty {
            var modifiers = item.keyEquivalentModifierMask.intersection([.command, .shift, .option, .control])
            var key = item.keyEquivalent
            if key.lowercased() != key {
                modifiers.insert(.shift)
                key = key.lowercased()
            }
            let shortcut = "\(modifiers.rawValue)-\(key)"
            if let other = seen[shortcut] { duplicates.append("\(other) / \(item.title)") } else { seen[shortcut] = item.title }
        }
        check("sqlserver window: with four kinds of window, no two menu items share a key equivalent", duplicates.isEmpty, duplicates.joined(separator: ", "))
    }

    /// Keyboard Shortcuts lists every shortcut a SQL Server window's menus have.
    private static func checkSQLServerShortcuts() {
        func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in [item] + (item.submenu.map { $0 === NSApp.servicesMenu ? [] : items(in: $0) } ?? []) }
        }
        // Shifted characters are written as the key and ⇧, as Keyboard Shortcuts writes them ("{" is ⇧[).
        let shifted: [String: String] = ["{": "[", "}": "]", "<": ",", ">": ".", "?": "/", ":": ";", "\"": "'", "|": "\\", "+": "=", "_": "-", "~": "`"]
        func shortcut(_ item: NSMenuItem) -> String {
            var modifiers = item.keyEquivalentModifierMask
            var key = item.keyEquivalent
            if key.lowercased() != key {
                modifiers.insert(.shift)
                key = key.lowercased()
            }
            if let unshifted = shifted[key] {
                modifiers.insert(.shift)
                key = unshifted
            }
            var text = ""
            if modifiers.contains(.control) { text += "⌃" }
            if modifiers.contains(.option) { text += "⌥" }
            if modifiers.contains(.shift) { text += "⇧" }
            if modifiers.contains(.command) { text += "⌘" }
            return text + (key == "\r" ? "↩" : key.uppercased())
        }
        let listed = KeyboardShortcutsSheet.groups.flatMap { $0.1 }.map { $0.1 }.joined(separator: " | ")
        let sqlServerItems = (NSApp.mainMenu.map(items) ?? []).filter { item in
            guard let action = item.action, !item.keyEquivalent.isEmpty else { return false }
            return MenuBuilder.owners(of: action).contains(.sqlServer)
        }
        let missing = sqlServerItems.filter { !listed.contains(shortcut($0)) }.map { "\($0.title) \(shortcut($0))" }
        check("sqlserver window: Keyboard Shortcuts lists every shortcut a SQL Server window's menus have", !sqlServerItems.isEmpty && missing.isEmpty,
              missing.joined(separator: ", "))
    }

    /// `sqlserver://` and `mssql://` links are PuggleDB's, and SQL Server strings go to SQL Server's editor.
    private static func checkSQLServerLinks() {
        let types = Bundle.main.infoDictionary?["CFBundleURLTypes"] as? [[String: Any]] ?? []
        let schemes = Set(types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] })
        check("sqlserver window: sqlserver:// and mssql:// links open in PuggleDB", schemes.isSuperset(of: ["sqlserver", "mssql"])
              && AppDelegate.connectionSchemes.isSuperset(of: ["sqlserver", "mssql"]), schemes.sorted().joined(separator: ", "))
        let strings: [(String, DatabaseKind?)] = [
            ("sqlserver://pug@db.pugshop.example:1433/pugshop", .sqlServer), ("mssql://db.pugshop.example/pugshop", .sqlServer),
            ("jdbc:sqlserver://db.pugshop.example:1433;databaseName=pugshop", .sqlServer),
            ("Server=tcp:db.pugshop.example,1433;Database=pugshop;User Id=pug;Encrypt=True", .sqlServer),
            ("Data Source=db.pugshop.example\\SQLEXPRESS;Initial Catalog=pugshop;Integrated Security=SSPI", .sqlServer),
            ("host=db.pugshop.example dbname=pugshop", .postgreSQL), ("redis://cache.pugshop.example:6379/0", .redis),
            ("mongodb://db.pugshop.example/shop", .mongoDB),
        ]
        let wrong = strings.filter { ConnectionManagerState.kind(ofConnectionString: $0.0) != $0.1 }.map(\.0)
        // Settings with a Host, as another kind's clients write them, aren't SQL Server's.
        let claimed = ["Host=db.pugshop.example;Database=pugshop;Username=pug", "Host=db.pugshop.example;Port=5432"]
            .filter { ConnectionManagerState.kind(ofConnectionString: $0) == .sqlServer }
        check("sqlserver window: SQL Server's connection strings are told from the other kinds'", wrong.isEmpty && claimed.isEmpty,
              (wrong + claimed).joined(separator: " | "))
    }

    /// The T-SQL, CSV and names the app writes and reads itself, with their brackets, quotes and dots joined to a combining
    /// mark or after a character that joins the next one: one character to Swift, two to the server.
    private static func checkSQLServerText() {
        let accent = "\u{301}", sign = "\u{600}", letter = "\u{D4E}"
        func same(_ text: String?, _ expected: String) -> Bool { text.map { Array($0.unicodeScalars) } == Array(expected.unicodeScalars) }
        func same(_ texts: [String]?, _ expected: [String]) -> Bool { texts?.map { Array($0.unicodeScalars) } == expected.map { Array($0.unicodeScalars) } }

        let name = "x]" + accent, quoted = "[x]]" + accent + "]"
        check("sqlserver window: a ] in a name is doubled whatever joins it, in the SQL of forms, consoles and scripts",
              same(SQLServerStructure.quote(name), quoted) && same(TSQLConsoleText.bracketed(name), quoted) && SQLServerStructure.quote("a]b") == "[a]]b]")
        let changes = [SQLServerAdminChange(batches: ["SELECT 1"], database: name), SQLServerAdminChange(batches: ["SELECT 2"], database: "a\r\nGO\nDROP DATABASE y")]
        let script = SQLServerAdminScript.copy(changes, azure: false), azure = SQLServerAdminScript.copy(changes, azure: true)
        check("sqlserver window: a script of changes in several databases keeps each database's name inside its brackets, or inside its comment on Azure SQL Database",
              same(script, "USE " + quoted + ";\nGO\nSELECT 1\nGO\nUSE [a\r\nGO\nDROP DATABASE y];\nGO\nSELECT 2")
                  && same(azure, "-- In " + name + ":\nSELECT 1\nGO\n-- In a  GO DROP DATABASE y:\nSELECT 2"), script + "\n\n" + azure)

        let parts = [quoted + "." + accent + "t", "a" + sign + ".t", "dbo.Orders"].map { try? SQLServerStructure.targetParts($0) }
        check("sqlserver window: a synonym's target is split at its dots and brackets whatever joins them",
              same(parts[0], [name, accent + "t"]) && same(parts[1], ["a" + sign, "t"]) && same(parts[2], ["dbo", "Orders"]))
        func type(_ base: String) -> [String]? {
            try? SQLServerStructure.newObjectStatements(.type(RelationalTypeDraft(schema: "dbo", name: "Phone", baseType: base, isNullable: true)))
        }
        check("sqlserver window: a new type's base is refused when a letter joins a ; in it, and taken as SQL Server writes it",
              type("int" + letter + ";x") == nil && type("decimal(10, 2)") == ["CREATE TYPE [dbo].[Phone] FROM decimal(10, 2) NULL;"])
        let template = SQLServerStructure.withDefaults(["schema_name": "x>" + accent + "\nGO"], in: "CREATE VIEW <schema_name, sysname, dbo>.v")
        check("sqlserver window: a template's default holds no > or line break, which would end it or start a GO line",
              same(template, "CREATE VIEW <schema_name, sysname, x " + accent + " GO>.v"), template)

        let csv = SQLServerProfilerTabModel.csv([SQLServerProfilerEvent(id: "1", eventClass: "Batch", eventName: "sql_batch_completed", text: "SELECT \"" + accent + "x")])
        check("sqlserver window: the profiler's CSV doubles a quote whatever joins it", csv.utf8.contains(("\"SELECT \"\"" + accent + "x\"").utf8), csv)
        let draft = SQLServerXEPredicateDraft(.function("sqlserver.like_i_sql_unicode_string", field: "sqlserver.sql_text", .text("%" + accent + "a" + sign + "%")))
        check("sqlserver window: an event filter's text is shown without its wildcards whatever joins them", same(draft.conditions.first?.value, accent + "a" + sign))
        check("sqlserver window: a plan handle is 0x and ASCII hex digits",
              SQLServerPlanSources.isPlanHandle("0x06000500A1") && !SQLServerPlanSources.isPlanHandle("0x\u{FF11}\u{FF12}"))
    }

    /// The Connection Manager's SQL Server and Azure SQL Database tiles, and the SQL Server editor's checks, saving,
    /// editing and Test Connection.
    private static func checkSQLServerEditor(app: AppModel, over window: NSWindow) async {
        // The whole list is the main self-test's to pin down; here, where SQL Server's two tiles go among the others.
        let offered = DatabaseKind.offered
        let afterMongoDB = offered.dropFirst().map(\.displayName)
        check("sqlserver window: New Connection offers Azure SQL Database and Microsoft SQL Server, by name among the kinds after MongoDB",
              offered.first == .mongoDB && offered.contains(.azureSQL) && offered.contains(.sqlServer) && DatabaseKind.azureSQL.isSupported
                  && DatabaseKind.sqlServer.isSupported
                  && afterMongoDB == afterMongoDB.sorted { $0.localizedStandardCompare($1) == .orderedAscending },
              offered.map(\.displayName).joined(separator: ", "))
        for kind in [DatabaseKind.sqlServer, .azureSQL] {
            ConnectionManager.show(app: app, over: window, startingWith: .newConnection)
            _ = await waitFor { window.attachedSheet != nil }
            let state = ConnectionManager.shownState
            state?.choosePasteOrManual(kind)
            var asksForString = false
            if case .pasteOrManual(kind)? = state?.page { asksForString = true }
            state?.usesPastedString = false
            state?.continueFromPaste(kind)
            var editorKind: DatabaseKind?
            if case .sqlServerEditor(let editor)? = state?.page { editorKind = editor.draft.profile.kind }
            check("sqlserver window: \(kind.displayName) asks for a connection string, or opens its editor to set it up by hand",
                  asksForString && editorKind == kind, "\(String(describing: editorKind))")
            ConnectionManager.closeIfOpen()
            _ = await waitFor { window.attachedSheet == nil }
        }

        var draft = SQLServerConnectionDraft()
        draft.profile.name = "Self-Test SQL Server Editor"
        draft.profile.host = " "
        let editor = SQLServerConnectionEditorState(app: app, draft: draft, isNew: true)
        let noServer = editor.validate()
        editor.draft.profile.host = "db.pugshop.example"
        editor.draft.port = "99999"
        let badPort = editor.validate()
        editor.draft.port = "1500"
        let noLogin = editor.validate()
        check("sqlserver window: the SQL Server editor asks for a server, a port it can use and a login",
              noServer == "Type the server’s host name or address." && badPort?.hasPrefix("The port is a number") == true
                  && noLogin == "Type the SQL Server login’s name.", [noServer, badPort, noLogin].map { $0 ?? "none" }.joined(separator: " | "))
        editor.draft.user = "pug"
        editor.draft.password = "secret"
        guard let saved = await editor.save() else {
            check("sqlserver window: a new SQL Server connection is saved", false, editor.problem ?? "")
            return
        }
        let secrets = try? await app.library.secrets(for: saved.id)
        check("sqlserver window: a new SQL Server connection is saved with its server, port and login, its password in the secret store",
              saved.sqlServer?.host == "db.pugshop.example" && saved.sqlServer?.port == 1500 && saved.sqlServer?.authentication == .sqlLogin(user: "pug")
                  && secrets?.password == "secret" && saved.kind == .sqlServer)
        ConnectionManager.show(app: app, over: window, startingWith: .edit(saved.id))
        _ = await waitFor { window.attachedSheet != nil }
        var edited: SQLServerConnectionEditorState?
        if case .sqlServerEditor(let editor)? = ConnectionManager.shownState?.page { edited = editor }
        _ = await waitFor { edited?.draft.password == "secret" }
        check("sqlserver window: editing a SQL Server connection opens SQL Server's editor, with its password",
              edited?.draft.port == "1500" && edited?.draft.user == "pug" && edited?.draft.password == "secret" && edited?.hasChanges == false)
        edited?.test()
        _ = await waitFor(10) { edited?.isTesting == false }
        check("sqlserver window: Test Connection goes through the app's connector for SQL Server",
              edited?.testFailure == nil && edited?.testResult?.serverDescription.hasPrefix("SQL Server 2022") == true
                  && edited?.testSteps.contains { $0.kind == .serverVersion && $0.outcome == .succeeded } == true, edited?.testFailure ?? "")
        edited?.showsTest = false
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }
        await app.library.delete([saved.id])
    }

    /// PuggleDB's Microsoft Entra ID client ID: the environment variable's, else the Info.plist's, else none.
    private static func checkEntraClientID() {
        let variable = SQLServerEntraSignIn.clientIDVariable
        let key = SQLServerEntraSignIn.clientIDInfoKey
        check("sqlserver window: the Entra client ID comes from the environment, else the Info.plist, never an unexpanded build setting",
              SQLServerEntraSignIn.clientID(environment: [variable: " env-id "], info: [key: "plist-id"]) == "env-id"
                  && SQLServerEntraSignIn.clientID(environment: [variable: ""], info: [key: "plist-id"]) == "plist-id"
                  && SQLServerEntraSignIn.clientID(environment: [:], info: [key: "$(PUGGLEDB_ENTRA_CLIENT_ID)"]) == nil
                  && SQLServerEntraSignIn.clientID(environment: [:], info: [:]) == nil)
        check("sqlserver window: the app's SQL Server client signs in with it, and the Info.plist has its key",
              AppModel.liveSQLServerConnector().signInHooks.entraClientID == SQLServerEntraSignIn.clientID()
                  && Bundle.main.infoDictionary?[key] != nil)
    }

    // MARK: The SQL Server self-test

    /// The SQL Server self-test's checks of the window on a real server (see SelfTest+SQLServer.swift): what the server
    /// says about itself, its databases and explorer tree, a run, a connection of its own, and a lost connection's
    /// Retry.
    static func checkSQLServerWindow(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        let workspace = controller.workspace
        guard let session = connection.sqlServerSession, let server = connection.sqlServerInfo else {
            check("sqlserver window: the connection is a SQL Server one", false)
            return
        }
        check("sqlserver window: the server says what it is", server.majorVersion >= 14 || server.engineEdition.isCloud, server.serverDescription)
        check("sqlserver window: its databases are listed, master among them", connection.database("master") != nil,
              connection.databases.map { $0.map(\.name).joined(separator: ", ") } ?? "")
        do {
            let version = try await session.query("SELECT @@VERSION", in: "master")
            check("sqlserver window: a query runs on the session", (version.rows.first?.first ?? nil)?.contains("Microsoft SQL") == true)
        } catch {
            check("sqlserver window: a query runs on the session", false, OpenConnection.message(error))
        }
        do {
            let own = try await session.openConnection(database: "tempdb")
            let database = await own.currentDatabase
            check("sqlserver window: a connection of its own opens in the database asked for", own.processID > 0 && database == "tempdb", database)
            await own.close()
        } catch {
            check("sqlserver window: a connection of its own opens in the database asked for", false, OpenConnection.message(error))
        }
        await connection.loadExplorerRoots()
        check("sqlserver window: the explorer tree's top nodes are read", connection.explorerRoots?.isEmpty == false, connection.explorerErrors[""] ?? "")
        let tabs = workspace.tabs.count
        connection.noteFailure(DatabaseError.connection(message: "The self-test dropped the connection."))
        check("sqlserver window: a lost connection says so and keeps its tabs", connection.session == nil && connection.wasLost && workspace.tabs.count == tabs)
        connection.start()
        let reconnected = await waitFor(60) { connection.session != nil && connection.databases != nil }
        check("sqlserver window: Retry connects again", reconnected, "\(connection.state)")
        workspace.treeSelection = .connection(connection.id)
    }
}

/// A tool of the self-test's own in a SQL Server window: it answers Run, and counts the runs.
private final class SelfTestSQLServerTool: RelationalToolTabModel {
    let connection: RelationalOpenConnection
    weak var hostWindow: NSWindow?
    private(set) var runs = 0

    init(connection: RelationalOpenConnection) {
        self.connection = connection
    }

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { "Self-Test Tool" }
    var tabSymbol: String { "checkmark.seal" }
    var tabIdentity: String? { "selftest.tool" }

    func canPerformSharedCommand(_ action: Selector) -> Bool? {
        action == #selector(RelationalWindowController.runQuery(_:)) ? true : nil
    }

    func performSharedCommand(_ action: Selector, sender: Any?) {
        if action == #selector(RelationalWindowController.runQuery(_:)) { runs += 1 }
    }

    func close() {}

    func makeView(app: AppModel) -> AnyView {
        AnyView(EmptyStateView(symbol: tabSymbol, title: tabTitle))
    }
}
#endif
