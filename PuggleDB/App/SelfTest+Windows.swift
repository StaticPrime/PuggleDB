#if DEBUG
import AppKit
import PuggleDBKit

/// The self-test's checks of the windows: which window a new connection goes to (`WindowRouting`, every rule), then
/// the rules carried out with real windows, MongoDB's and PostgreSQL's (against `SamplePostgres`, which runs no SQL):
/// replacing an empty window, bringing an open connection forward, "Open in a new window", frames, closing a window,
/// the PostgreSQL window's tabs and explorer, saved queries and which window answers which menu command; then the Redis
/// window's (SelfTest+RedisShell.swift), the SQL Server window's (SelfTest+SQLServerShell.swift) and the MySQL window's
/// (SelfTest+MySQLWindow.swift).
extension SelfTest {
    static func checkRouting() {
        typealias Window = WindowRouting.Window
        let mongo = Window(kind: .mongoDB, isEmpty: false)
        let emptyMongo = Window(kind: .mongoDB, isEmpty: true)
        let postgres = Window(kind: .postgreSQL, isEmpty: false)
        let emptyPostgres = Window(kind: .postgreSQL, isEmpty: true)
        let redis = Window(kind: .redis, isEmpty: false)
        let emptyRedis = Window(kind: .redis, isEmpty: true)
        func route(_ windows: [Window], from source: Int?, _ kind: DatabaseKind, newWindow: Bool = false, openIn: Int? = nil) -> WindowRouting.Route {
            WindowRouting.route(windows: windows, from: source, kind: kind, opensInNewWindow: newWindow, openIn: openIn)
        }

        // The window's own kind.
        check("routing: a connection of the window's kind goes into that window",
              route([mongo], from: 0, .mongoDB) == .thisWindow && route([postgres, mongo], from: 1, .mongoDB) == .thisWindow)
        check("routing: Open in a New Window gives it a new window", route([mongo, mongo], from: 0, .mongoDB, newWindow: true) == .newWindow)
        // Another kind.
        check("routing: another kind goes into the frontmost window of its kind",
              route([mongo, postgres, postgres], from: 0, .postgreSQL) == .otherWindow(1) && route([postgres, mongo], from: 0, .mongoDB) == .otherWindow(1))
        check("routing: another kind gets a new window when none of its kind is open", route([mongo, mongo], from: 1, .postgreSQL) == .newWindow)
        check("routing: Open in a New Window gives another kind a new window too", route([mongo, postgres], from: 0, .postgreSQL, newWindow: true) == .newWindow)
        // A window with no connections at all.
        check("routing: an empty window takes a connection of its kind",
              route([emptyMongo], from: 0, .mongoDB) == .thisWindow && route([mongo, emptyMongo], from: 1, .mongoDB) == .thisWindow)
        check("routing: an empty window of another kind is replaced by one of the connection's kind",
              route([emptyMongo], from: 0, .postgreSQL) == .replaceThisWindow && route([emptyPostgres, mongo], from: 0, .mongoDB) == .replaceThisWindow)
        check("routing: it's replaced even when a window of the connection's kind is open, or Open in a New Window is checked",
              route([emptyMongo, postgres], from: 0, .postgreSQL) == .replaceThisWindow
                  && route([emptyPostgres], from: 0, .mongoDB, newWindow: true) == .replaceThisWindow)
        check("routing: Open in a New Window leaves an empty window of the connection's kind as it is",
              route([emptyMongo], from: 0, .mongoDB, newWindow: true) == .newWindow)
        // A connection that's open already.
        check("routing: a connection open in another window is brought forward there",
              route([mongo, mongo], from: 0, .mongoDB, openIn: 1) == .otherWindow(1) && route([postgres, mongo], from: 0, .mongoDB, openIn: 1) == .otherWindow(1))
        check("routing: one open in the window it's connected from stays there", route([mongo, mongo], from: 1, .mongoDB, openIn: 1) == .thisWindow)
        check("routing: an open connection is never opened twice, whatever the checkbox or the window it's connected from",
              route([mongo, mongo], from: 0, .mongoDB, newWindow: true, openIn: 1) == .otherWindow(1)
                  && route([emptyPostgres, mongo], from: 0, .mongoDB, newWindow: true, openIn: 1) == .otherWindow(1))
        // No window to connect from: a saved query, a link, the Connection Manager on its own.
        check("routing: from no window, the frontmost window of its kind, else a new one",
              route([postgres, mongo, mongo], from: nil, .mongoDB) == .otherWindow(1) && route([postgres], from: nil, .mongoDB) == .newWindow
                  && route([], from: nil, .postgreSQL) == .newWindow)
        check("routing: from no window, Open in a New Window gives a new one", route([mongo], from: nil, .mongoDB, newWindow: true) == .newWindow)
        // Three kinds.
        check("routing: with three kinds of window, a connection goes to the frontmost window of its own kind",
              route([mongo, postgres, redis], from: 0, .redis) == .otherWindow(2) && route([redis, mongo, postgres], from: 0, .postgreSQL) == .otherWindow(2)
                  && route([redis, postgres], from: 1, .redis) == .otherWindow(0) && route([redis, postgres], from: 0, .redis) == .thisWindow)
        check("routing: an empty window of any kind is replaced by one of the connection's kind",
              route([emptyRedis], from: 0, .mongoDB) == .replaceThisWindow && route([emptyPostgres, redis], from: 0, .redis) == .replaceThisWindow)
        check("routing: Redis gets a new window when none of its kind is open", route([mongo, postgres], from: 1, .redis) == .newWindow
              && route([], from: nil, .redis) == .newWindow)
        // Four kinds: Azure SQL Database connections go where SQL Server's do (`DatabaseKind.windowKind`).
        let sqlServer = Window(kind: .sqlServer, isEmpty: false)
        let emptySQLServer = Window(kind: .sqlServer, isEmpty: true)
        let azure = DatabaseKind.azureSQL.windowKind
        check("routing: with four kinds of window, SQL Server and Azure SQL Database connections go to the frontmost SQL Server window",
              route([mongo, sqlServer], from: 0, .sqlServer) == .otherWindow(1) && route([redis, postgres, sqlServer], from: 0, azure) == .otherWindow(2)
                  && route([sqlServer], from: 0, azure) == .thisWindow && route([emptySQLServer], from: 0, azure) == .thisWindow)
        check("routing: SQL Server gets a new window when none of its kind is open, and an empty one of another kind is replaced",
              route([mongo, postgres, redis], from: 1, azure) == .newWindow && route([emptyRedis], from: 0, .sqlServer) == .replaceThisWindow
                  && route([emptySQLServer, mongo], from: 0, .mongoDB) == .replaceThisWindow)
        // Five kinds: MySQL and Amazon Aurora MySQL connections go to MySQL windows (`DatabaseKind.windowKind`).
        let mySQL = Window(kind: .mySQL, isEmpty: false)
        let emptyMySQL = Window(kind: .mySQL, isEmpty: true)
        let aurora = DatabaseKind.auroraMySQL.windowKind
        let plain = DatabaseKind.mySQL.windowKind
        check("routing: with five kinds of window, MySQL and Amazon Aurora MySQL connections go to the frontmost MySQL window",
              aurora == .mySQL && plain == .mySQL && route([mongo, sqlServer, mySQL], from: 0, aurora) == .otherWindow(2)
                  && route([mySQL, sqlServer], from: 1, aurora) == .otherWindow(0) && route([mySQL], from: 0, aurora) == .thisWindow
                  && route([emptyMySQL], from: 0, aurora) == .thisWindow && route([mongo, sqlServer, mySQL], from: 1, plain) == .otherWindow(2))
        check("routing: Aurora gets a new MySQL window when none is open, an empty one of another kind is replaced, and SQL Server’s don’t go to it",
              route([mongo, sqlServer], from: 1, aurora) == .newWindow && route([emptySQLServer], from: 0, aurora) == .replaceThisWindow
                  && route([emptyMySQL, mongo], from: 0, .mongoDB) == .replaceThisWindow && route([mySQL], from: 0, .sqlServer) == .newWindow)
    }

    static func checkWindows(app: AppModel, launchWindow: MainWindowController) async {
        // MARK: Every kind's grid, before any window
        checkGridValuesWrittenTwoWays()

        // MARK: The window PuggleDB opens with
        check("PuggleDB opens with one window, a MongoDB one the first time", app.windows.count == 1 && app.frontmostWindow === launchWindow
              && launchWindow.kind == .mongoDB, "\(app.windows.map(\.kind))")
        check("the first MongoDB window keeps its frame under its autosave name", launchWindow.window?.frameAutosaveName == "PuggleDBMainWindow")
        await checkConnectionSecrets(app: app)
        await checkConnectionEditors(app: app)
        checkLinksForNewCopy()
        checkScalarQuoting()
        guard checks(.postgreSQL) else {
            // As in the full run, the MongoDB window holds a connection when the other kinds' windows open from it, so
            // they open beside it instead of taking over an empty window.
            if let mongo = app.library.connections.first(where: { $0.kind == .mongoDB }) {
                _ = launchWindow.workspace.connect(mongo)
            }
            await checkOtherKinds(app: app, from: launchWindow)
            return
        }

        // MARK: PostgreSQL's SQL
        checkPostgresQuoting()
        await checkPostgresConsoleModel(app: app)

        let shop = SamplePostgres.connection("Self-Test PostgreSQL", color: .teal)
        let ownDatabase = SamplePostgres.connection("Self-Test Own Database", database: "analytics", color: .purple, showsAllDatabases: false)
        let unreachable = SamplePostgres.connection("Self-Test Unreachable", host: SamplePostgres.unreachableHost)
        let spare = SamplePostgres.connection("Self-Test Spare", database: "postgres")
        for saved in [shop, ownDatabase, unreachable, spare] { try? await app.library.save(saved, secrets: ConnectionSecrets()) }
        let mongoConnections = app.library.connections.filter { $0.kind == .mongoDB }
        guard mongoConnections.count >= 3, let launchFrame = launchWindow.window?.frame else {
            check("the sample connections are there for the window checks", false)
            return
        }

        // MARK: An empty window of another kind is replaced
        let first = app.connect([shop], from: launchWindow.window, inNewWindow: false) as? PostgresWindowController
        guard let postgres = first, let postgresWindow = postgres.window else {
            check("a PostgreSQL connection opens in a PostgreSQL window", false)
            return
        }
        check("connecting to PostgreSQL from an empty MongoDB window puts a PostgreSQL window in its place",
              postgresWindow.frame == launchFrame && !app.windows.contains(launchWindow) && app.frontmostWindow === postgres,
              "\(postgresWindow.frame) for \(launchFrame)")
        check("the empty window closes", await waitFor { launchWindow.window?.isVisible == false })
        check("the first PostgreSQL window keeps its frame under its own autosave name", postgresWindow.frameAutosaveName == "PuggleDBPostgresWindow")
        check("PuggleDB opens with a PostgreSQL window next time", app.settings.lastWindowKind == .postgreSQL)
        guard let shopConnection = postgres.workspace.connection(shop.id) else {
            check("the connection is in the PostgreSQL window's explorer", false)
            return
        }
        await checkPostgresDropRoleTypedName(connection: shopConnection)
        let listed = await waitFor { shopConnection.databases != nil }
        check("a PostgreSQL connection connects and lists its databases, the templates hidden",
              listed && shopConnection.databases?.map(\.name) == ["analytics", "postgres", "pugshop"],
              shopConnection.databases.map { $0.map(\.name).joined(separator: ", ") } ?? "\(shopConnection.state)")
        checkPostgresRetypedNames(connection: shopConnection)
        check("the window's title follows the selected connection", await waitFor { postgresWindow.title == "Self-Test PostgreSQL" }, postgresWindow.title)
        await checkPostgresDumpDatabaseWrittenTwoWays(connection: shopConnection, window: postgresWindow)
        checkPostgresImportNamesWrittenTwoWays(app: app, connection: shopConnection)
        await checkPostgresFormRowTwins(connection: shopConnection)
        await checkPostgresWindowNamesWrittenTwoWays(app: app, controller: postgres)
        await checkPostgresStructureNamesWrittenTwoWays(connection: shopConnection)
        checkPostgresPrivilegeTabKeys(workspace: postgres.workspace, connection: shopConnection)
        await checkPostgresRoleNameField(connection: shopConnection)

        // MARK: Same kind, other kinds, and connections already open
        app.connect([ownDatabase], from: postgresWindow, inNewWindow: false)
        let ownConnection = postgres.workspace.connection(ownDatabase.id)
        check("a connection of the window's kind goes into it", app.windows.count == 1 && postgres.workspace.connections.count == 2)
        _ = await waitFor { ownConnection?.databases != nil }
        check("a connection that doesn't show every database lists only its own", ownConnection?.databases?.map(\.name) == ["analytics"],
              ownConnection?.databases.map { $0.map(\.name).joined(separator: ", ") } ?? "")
        checkPostgresMovedMembership(connection: shopConnection)

        let mongoWindow = app.connect([mongoConnections[0]], from: postgresWindow, inNewWindow: false) as? MainWindowController
        check("a MongoDB connection from a PostgreSQL window opens a MongoDB window", mongoWindow != nil && app.windows.count == 2
              && mongoWindow?.workspace.connection(mongoConnections[0].id) != nil && app.frontmostWindow === mongoWindow)
        check("a new first MongoDB window takes the frame autosave name back", mongoWindow?.window?.frameAutosaveName == "PuggleDBMainWindow")
        guard let mongoWindow, let mongoNSWindow = mongoWindow.window else { return }

        postgres.workspace.treeSelection = nil
        let again = app.connect([shop], from: mongoNSWindow, inNewWindow: true)
        check("connecting to an open connection brings its window forward with it selected, rather than opening it twice",
              again === postgres && app.frontmostWindow === postgres && app.windows.count == 2 && postgres.workspace.connections.count == 2
                  && postgres.workspace.treeSelection == .connection(shop.id))

        app.connect([mongoConnections[1]], from: postgresWindow, inNewWindow: false)
        check("another kind goes into the frontmost window of its kind", app.windows.count == 2 && mongoWindow.workspace.connections.count == 2
              && app.frontmostWindow === mongoWindow)

        // MARK: Open in a new window
        let newMongo = app.connect([mongoConnections[2]], from: mongoNSWindow, inNewWindow: true) as? MainWindowController
        let cascaded = newMongo?.window?.frame
        check("Open in a New Window gives a connection of the same kind a window of its own",
              newMongo != nil && newMongo !== mongoWindow && app.windows.count == 3 && newMongo?.workspace.connections.count == 1)
        check("a second window of a kind cascades from the one it came from, without the autosave name",
              cascaded.map { $0.size == mongoNSWindow.frame.size && $0.origin != mongoNSWindow.frame.origin } == true
                  && newMongo?.window?.frameAutosaveName == "", "\(String(describing: cascaded)) from \(mongoNSWindow.frame)")
        check("a connection is Connected in the Connection Manager whichever window has it",
              app.isConnected(shop.id) && app.isConnected(mongoConnections[2].id) && !app.isConnected(spare.id))
        check("each MongoDB connection is found across the windows", app.openConnection(mongoConnections[2].id)?.workspace === newMongo?.workspace
              && app.openConnection(mongoConnections[0].id)?.workspace === mongoWindow.workspace)

        // MARK: Closing a window disconnects its connections
        if let newMongo, let closing = newMongo.workspace.connection(mongoConnections[2].id) {
            newMongo.window?.close()
            var disconnected = false
            if case .failed = closing.state { disconnected = true }
            check("closing a window disconnects its connections", disconnected && !app.isConnected(mongoConnections[2].id)
                  && !app.windows.contains(newMongo) && app.windows.count == 2)
        }

        // MARK: The Connection Manager's checkbox
        ConnectionManager.show(app: app, over: postgresWindow)
        _ = await waitFor { postgresWindow.attachedSheet != nil }
        let manager = ConnectionManager.shownState
        check("Open in a New Window is off when the Connection Manager opens, which connects from the window it's over",
              manager?.opensInNewWindow == false && manager?.sourceWindow === postgresWindow)
        manager?.opensInNewWindow = true
        manager?.connect(spare.id)
        let spareWindow = app.window(showing: spare.id)
        check("with Open in a New Window checked, Connect opens the connection in a new window",
              spareWindow != nil && spareWindow !== postgres && spareWindow?.kind == .postgreSQL && app.windows.count == 3)
        _ = await waitFor { postgresWindow.attachedSheet == nil }
        spareWindow?.window?.close()
        ConnectionManager.show(app: app, over: postgresWindow)
        _ = await waitFor { postgresWindow.attachedSheet != nil }
        check("…and it's off again the next time the Connection Manager opens", ConnectionManager.shownState?.opensInNewWindow == false)
        ConnectionManager.closeIfOpen()
        _ = await waitFor { postgresWindow.attachedSheet == nil }

        // MARK: A connection that fails
        app.connect([unreachable], from: postgresWindow, inNewWindow: false)
        let failing = postgres.workspace.connection(unreachable.id)
        // A busy Mac can take a while to refuse the connection.
        let failed = await waitFor(20) { if case .failed = failing?.state { true } else { false } }
        check("a PostgreSQL connection that can't connect says why", failed, "\(String(describing: failing?.state))")
        postgres.workspace.disconnect(unreachable.id)

        // MARK: The PostgreSQL window's tabs
        let workspace = postgres.workspace
        let orders = PGRelationRef(database: "pugshop", schema: "public", name: "orders")
        let console = workspace.openConsole(in: shopConnection, database: "pugshop", script: "SELECT 1;")
        let table = workspace.openTable(orders, in: shopConnection)
        let structure = workspace.openStructure(orders, in: shopConnection)
        check("consoles, tables and structures open in tabs, the last one selected",
              workspace.tabs.map(\.title) == ["Console", "orders", "orders"] && workspace.selectedTab === structure)
        check("a table's structure opens once", workspace.openStructure(orders, in: shopConnection) === structure && workspace.tabs.count == 3)
        check("the window's title and subtitle follow the selected tab",
              await waitFor { postgresWindow.title == "Self-Test PostgreSQL" && postgresWindow.subtitle == "pugshop · public.orders" },
              postgresWindow.title + " / " + postgresWindow.subtitle)
        await checkToolbarRoom("postgresql", "the tools", controller: postgres, sidebarWidth: 280,
                               tools: ["Disconnect", "NewConsole", "Refresh", "Import", "Export", "Roles", "Activity", "ServerStatus"])
        await checkToolbarOrder("postgresql", "Disconnect goes to the » menu first, and Export, Activity, Status and Operations last",
                                controller: postgres, sidebarWidth: 280, first: ["Disconnect"], last: ["Export", "Activity", "ServerStatus", "Operations"])
        workspace.moveTab(console.id, to: 3)
        check("a tab moves", workspace.tabs.map(\.id) == [table.id, structure.id, console.id])
        workspace.selectedTabID = console.id
        workspace.selectTab(offset: 1)
        check("the next tab after the last is the first", workspace.selectedTab === table)
        workspace.closeTab(table.id)
        check("closing the selected tab selects the one after it", workspace.tabs.count == 2 && workspace.selectedTab === structure)

        // MARK: Menu commands go to the key window's controller
        _ = await waitFor { mongoWindow.workspace.connections.allSatisfy { $0.session != nil } }
        check("a PostgreSQL window answers the shared commands and its own",
              isEnabled(#selector(PostgresWindowController.closeTab(_:)), in: postgresWindow)
                  && isEnabled(#selector(DatabaseWindowController.showConnectionManager(_:)), in: postgresWindow)
                  && isEnabled(#selector(PostgresWindowController.disconnectSelected(_:)), in: postgresWindow)
                  && isEnabled(#selector(PostgresWindowController.newConsole(_:)), in: postgresWindow))
        check("MongoDB's commands are disabled in a PostgreSQL window",
              !isEnabled(#selector(MainWindowController.openSelectedCollection(_:)), in: postgresWindow)
                  && !isEnabled(#selector(MainWindowController.openShell(_:)), in: postgresWindow)
                  && !isEnabled(#selector(MainWindowController.insertDocument(_:)), in: postgresWindow))
        check("PostgreSQL's commands are disabled in a MongoDB window, which answers its own",
              !isEnabled(#selector(PostgresWindowController.newConsole(_:)), in: mongoNSWindow)
                  && isEnabled(#selector(MainWindowController.openShell(_:)), in: mongoNSWindow)
                  && isEnabled(#selector(DatabaseWindowController.showConnectionManager(_:)), in: mongoNSWindow))
        workspace.treeSelection = .database(shop.id, "analytics")
        postgres.newConsole(nil)
        check("New Console opens a console on the selected database",
              workspace.selectedTab?.console?.database == "analytics" && workspace.selectedTab?.console?.script == "")

        // MARK: Saved PostgreSQL queries open in a PostgreSQL window
        mongoWindow.bringForward()
        let query = SavedQuery(name: "Self-Test PostgreSQL query", body: .postgreSQL("SELECT count(*) FROM orders;"),
                               target: QueryTarget(connectionID: shop.id, connectionName: shop.name, database: "pugshop"))
        check("a saved PostgreSQL query opens in a console in its connection's window",
              app.load(query) == nil && app.frontmostWindow === postgres
                  && workspace.selectedTab?.console?.database == "pugshop" && workspace.selectedTab?.console?.script == "SELECT count(*) FROM orders;"
                  && workspace.selectedTab?.savedQueryID == query.id)

        // MARK: Window ▸ PuggleDB
        check("Window ▸ PuggleDB brings the frontmost window forward rather than opening another",
              app.showFrontmostWindow() === postgres && app.windows.count == 2)
        mongoWindow.bringForward()
        check("the kind used last is the frontmost window's", app.settings.lastWindowKind == .mongoDB)

        // MARK: The menu bar follows the window in front
        func menuItem(_ action: Selector) -> NSMenuItem? {
            (NSApp.mainMenu?.items ?? []).compactMap(\.submenu).flatMap(\.items).first { $0.action == action }
        }
        func menuTitle(holding action: Selector) -> String? {
            NSApp.mainMenu?.items.first { $0.submenu?.items.contains { $0.action == action } == true }?.submenu?.title
        }
        MenuBuilder.follow(.postgreSQL)
        check("a PostgreSQL window's menu bar has Table and Row menus, hides MongoDB's commands, and names them as its explorer does",
              menuTitle(holding: #selector(PostgresWindowController.showStructure(_:))) == "Table"
                  && menuTitle(holding: #selector(PostgresWindowController.submitChanges(_:))) == "Row"
                  && menuItem(#selector(MainWindowController.addGridFSBucket(_:)))?.isHidden == true
                  && menuItem(#selector(ResultActions.editDocument(_:)))?.isHidden == true
                  && menuItem(#selector(PostgresWindowController.newSchema(_:)))?.isHidden == false
                  && menuItem(#selector(MainWindowController.addDatabase(_:)))?.title == "New Database…",
              "\(String(describing: menuTitle(holding: #selector(PostgresWindowController.showStructure(_:)))))")
        MenuBuilder.follow(.mongoDB)
        check("…and a MongoDB window's has its own back, with PostgreSQL's hidden",
              menuTitle(holding: #selector(MainWindowController.addCollection(_:))) == "Collection"
                  && menuTitle(holding: #selector(MainWindowController.showUpdateDialog(_:))) == "Document"
                  && menuItem(#selector(MainWindowController.addGridFSBucket(_:)))?.isHidden == false
                  && menuItem(#selector(PostgresWindowController.newSchema(_:)))?.isHidden == true
                  && menuItem(#selector(MainWindowController.addDatabase(_:)))?.title == "Add Database…")

        // MARK: Cleaning up
        postgres.window?.close()
        check("closing the PostgreSQL window disconnects its connections", !app.isConnected(shop.id) && !app.isConnected(ownDatabase.id)
              && app.windows.count == 1 && app.frontmostWindow === mongoWindow)
        await app.library.delete([shop.id, ownDatabase.id, unreachable.id, spare.id])

        await checkOtherKinds(app: app, from: mongoWindow)
    }

    /// The windows of each kind after PostgreSQL’s, as far as `-DBSelfTestOnly` allows: Redis’s, SQL Server’s, then
    /// MySQL’s, what SQL windows share, and what the other kinds go by when they connect again.
    private static func checkOtherKinds(app: AppModel, from mongoWindow: MainWindowController) async {
        // MARK: Redis windows
        if checks(.redis) {
            await checkRedisShell(app: app, from: mongoWindow)
            await checkRedisTransferSample(app: app, from: mongoWindow)
            await checkRedisConnectWithSample(app: app, from: mongoWindow)
            await checkRedisWorkbenchSample(app: app)
            await checkRedisSearchWithoutSearch(app: app, from: mongoWindow)
            mongoWindow.bringForward()
            await checkRedisToolsOnSample(app: app, from: mongoWindow)
            mongoWindow.bringForward()
            await checkRedisModuleTypesOnSample(app: app, from: mongoWindow)
            mongoWindow.bringForward()
            await checkRedisBrowserSample(app: app, from: mongoWindow)
        }

        // MARK: SQL Server windows
        if checks(.sqlServer) {
            mongoWindow.bringForward()
            await checkSQLServerShell(app: app, from: mongoWindow)
        }

        // MARK: MySQL windows
        if checks(.mySQL) {
            mongoWindow.bringForward()
            await checkMySQLWindowOffline(app: app, from: mongoWindow)
        }

        // MARK: MariaDB, in MySQL windows
        if checks(.mariaDB) {
            mongoWindow.bringForward()
            await checkMariaDBOffline(app: app, from: mongoWindow)
        }

        // MARK: SQLite windows
        if checks(.sqlite) {
            mongoWindow.bringForward()
            await checkSQLiteOffline(app: app, from: mongoWindow)
        }

        // MARK: Snowflake windows
        if checks(.snowflake) {
            mongoWindow.bringForward()
            await checkSnowflakeOffline(app: app, from: mongoWindow)
        }

        // MARK: Amazon Redshift windows
        if checks(.redshift) {
            mongoWindow.bringForward()
            await checkRedshiftOffline(app: app, from: mongoWindow)
        }

        // MARK: Amazon DynamoDB windows
        if checks(.dynamoDB) {
            mongoWindow.bringForward()
            await checkDynamoDBOffline(app: app, from: mongoWindow)
        }

        // MARK: What SQL windows share
        if checks(.sqlServer) || checks(.mySQL) { await checkRelationalShell(app: app) }
        if checks(.mySQL) || checks(.mariaDB) || checks(.postgreSQL) { await checkConsoleManualCommits(app: app) }

        // MARK: Several rows selected together
        await checkMultiSelect(app: app, from: mongoWindow)

        // MARK: Settings saved since a connection was tried
        await checkEditedConnections(app: app)

        // MARK: Deleting a connection that's open
        await checkDeletingOpenConnections(app: app, from: mongoWindow)
    }

    /// Whether a menu item for `action` would be enabled with `window` key: something up its responder chain (or its
    /// delegate) answers it, and lets it.
    static func isEnabled(_ action: Selector, in window: NSWindow) -> Bool {
        var responder: NSResponder? = window.firstResponder
        var target: AnyObject?
        while let current = responder {
            if current.responds(to: action) {
                target = current
                break
            }
            responder = current.nextResponder
        }
        if target == nil, let delegate = window.delegate, delegate.responds(to: action) { target = delegate }
        guard let target else { return false }
        guard let validator = target as? any NSMenuItemValidation else { return true }
        return validator.validateMenuItem(NSMenuItem(title: "", action: action, keyEquivalent: ""))
    }
}
#endif
