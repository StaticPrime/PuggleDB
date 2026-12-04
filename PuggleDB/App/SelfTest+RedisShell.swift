#if DEBUG
import AppKit
import PuggleDBKit

/// The main self-test's checks of the Redis window, without a server: a Redis connection opens a Redis window, a
/// connection that can't connect says so, and against a made-up server (`SelfTestRedisConnector`) the explorer's
/// databases and search indexes, the tabs and their rules, switching databases, saved queries, the drawer, the
/// inspector, the toolbar, a lost connection, the Connection Manager's Redis editor, and the menu bar for three kinds.
extension SelfTest {
    static func checkRedisShell(app: AppModel, from mongoWindow: MainWindowController) async {
        guard let mongoNSWindow = mongoWindow.window else { return }
        let fake = SavedConnection(redis: RedisProfile(name: "Self-Test Redis", color: .orange, hosts: [RedisHost(host: SelfTestRedisConnector.host)]))
        let unreachable = SavedConnection(redis: RedisProfile(name: "Self-Test Redis Unreachable", color: .red, hosts: [RedisHost(host: "127.0.0.1", port: 1)]))
        let production = SavedConnection(redis: RedisProfile(name: "Self-Test Redis Production", color: .purple,
                                                             hosts: [RedisHost(host: SelfTestRedisConnector.host)], environment: .production,
                                                             isReadOnly: true))
        for saved in [fake, unreachable, production] { try? await app.library.save(saved, secrets: ConnectionSecrets()) }

        // MARK: A Redis connection opens a Redis window
        let windowsBefore = app.windows.count
        guard let redis = app.connect([unreachable], from: mongoNSWindow, inNewWindow: false) as? RedisWindowController, let redisWindow = redis.window else {
            check("a Redis connection opens in a Redis window", false)
            return
        }
        let workspace = redis.workspace
        let explorer = redis.explorer
        check("a Redis connection from a MongoDB window opens a Redis window", redis.kind == .redis && app.windows.count == windowsBefore + 1
              && app.frontmostWindow === redis)
        check("the first Redis window keeps its frame under its own autosave name", redisWindow.frameAutosaveName == "PuggleDBRedisWindow")
        check("PuggleDB opens with a Redis window next time", app.settings.lastWindowKind == .redis)
        check("Redis connections are found across the windows", app.redisWindows.first === redis && app.openRedisConnection(unreachable.id) != nil
              && app.isConnected(unreachable.id))
        let failing = workspace.connection(unreachable.id)
        let failed = await waitFor { if case .failed = failing?.state { true } else { false } }
        _ = await waitFor { explorer.children(ofConnection: unreachable.id).contains { if case .message(_, true, _) = $0.kind { true } else { false } } }
        let failure = explorer.children(ofConnection: unreachable.id).first
        var saysWhy = false
        if case .message(let text, true, let retry)? = failure?.kind { saysWhy = text == SampleRedis.unreachableMessage && retry != nil }
        check("a Redis connection that can't connect says why in the explorer, with Retry", failed && saysWhy, "\(String(describing: failing?.state))")

        // MARK: The explorer, against the made-up server
        let open = workspace.connect(fake, using: SelfTestRedisConnector())
        let read = await waitFor { open.keyspace != nil }
        check("a Redis connection connects and reads its keyspace", read && open.session != nil, "\(open.state)")
        check("the explorer lists the databases with keys and the connection's own, each with its keys",
              open.listedDatabases == [0, 3] && open.keys(in: 0) == 12 && open.keys(in: 3) == 5 && open.keys(in: 7) == 0, "\(open.listedDatabases)")
        func listedRows() -> [Int] {
            explorer.children(ofConnection: fake.id).compactMap { item in if case .database(_, let database) = item.kind { database } else { nil } }
        }
        check("the explorer has a row for each of them", await waitFor { listedRows() == [0, 3] }, "\(listedRows())")
        open.showsAllDatabases = true
        check("Show All Databases lists every database the server has", await waitFor { listedRows() == Array(0..<16) }, "\(listedRows())")
        open.showsAllDatabases = false
        _ = await waitFor { listedRows() == [0, 3] }
        let hasSearchFolder = explorer.children(of: .database(fake.id, 0)).contains { if case .searchIndexes = $0.kind { true } else { false } }
        check("a database has a Search Indexes folder when the server has search", hasSearchFolder)
        explorer.reveal(.searchIndexes(fake.id, database: 0))
        let listed = await waitFor { open.searchIndexes[0] != nil }
        func indexRows() -> [String] {
            explorer.children(of: .searchIndexes(fake.id, database: 0)).compactMap { item in
                if case .searchIndex(_, _, let name) = item.kind { name } else { nil }
            }
        }
        let shown = await waitFor { indexRows() == ["idx:pugs", "idx:toys"] }
        check("opening Search Indexes lists the database's indexes, each in a row", listed && open.searchIndexes[0] == ["idx:pugs", "idx:toys"] && shown,
              "\(indexRows())")
        func contextMenu(_ selection: RedisTreeSelection) -> NSMenu {
            let menu = NSMenu()
            if let row = explorer.treeItem(for: selection) { explorer.build(menu, for: row) }
            return menu
        }
        func titles(_ menu: NSMenu) -> [String] { menu.items.map { $0.isSeparatorItem ? "-" : $0.title } }
        let databaseMenu = contextMenu(.database(fake.id, 0))
        check("a database's context menu has what can be done to it, the window's commands sent to this window",
              titles(databaseMenu) == ["Open Browser", "New Workbench", "Search Indexes", "Database Analysis", "-", "Copy Number", "Refresh",
                                       "Show All Databases", "-", "Flush Database…"] && databaseMenu.items.first?.target === redis,
              titles(databaseMenu).joined(separator: ", "))
        let connectionMenu = contextMenu(.connection(fake.id))
        check("a connection's context menu has what can be done to it",
              titles(connectionMenu) == ["Open Browser", "New Workbench", "Database Analysis", "-", "Refresh", "Show All Databases", "-",
                                         "Edit Connection…", "-", "Disconnect"], titles(connectionMenu).joined(separator: ", "))
        check("an index's context menu opens it in Search", titles(contextMenu(.searchIndex(fake.id, database: 0, name: "idx:pugs"))).first == "Open in Search")
        check("databases drag out as their numbers, indexes as their names",
              RedisExplorerController.dragText(.database(fake.id, 3)) == "3"
                  && RedisExplorerController.dragText(.searchIndex(fake.id, database: 0, name: "idx:pugs")) == "idx:pugs")

        // MARK: Tabs
        workspace.treeSelection = .database(fake.id, 3)
        check("Open Browser and New Workbench can run on the selected database",
              isEnabled(#selector(RedisWindowController.openBrowser(_:)), in: redisWindow) && isEnabled(#selector(RedisWindowController.newConsole(_:)), in: redisWindow))
        redis.openBrowser(nil)
        let browser3 = workspace.selectedTab
        check("Open Browser opens the selected database's Browser", browser3?.browser?.database == 3 && browser3?.connection === open)
        if let row = explorer.treeItem(for: .database(fake.id, 0)) { explorer.open(row) }
        let browser0 = workspace.selectedTab
        check("double-clicking a database opens its Browser", browser0?.browser?.database == 0 && workspace.tabs.count == 2)
        workspace.treeSelection = .database(fake.id, 3)
        redis.openBrowser(nil)
        check("a database's Browser opens once: it's brought forward", workspace.tabs.count == 2 && workspace.selectedTab === browser3)
        redis.newConsole(nil)
        redis.newConsole(nil)
        let workbench = workspace.selectedTab
        check("New Workbench opens a Workbench each time, on the selected database",
              workspace.tabs.filter { $0.category == .workbench }.count == 2 && workbench?.workbench?.database == 3)
        let search = workspace.openSearch(in: open, database: 0)
        if let row = explorer.treeItem(for: .searchIndex(fake.id, database: 0, name: "idx:pugs")) { explorer.open(row) }
        check("an index opens in its database's Search, which opens once",
              workspace.tabs.filter { $0.category == .search }.count == 1 && workspace.selectedTab?.search === search && search.selectedIndex == "idx:pugs")
        for _ in 0..<2 {
            workspace.openSlowLog(in: open)
            workspace.openPubSub(in: open)
            workspace.openCluster(in: open)
            workspace.openClients(in: open)
            workspace.openServerConfig(in: open)
        }
        let tools: [RedisTab.Category] = [.slowLog, .pubSub, .cluster, .clients, .serverConfig]
        check("each server tool opens once per connection", tools.allSatisfy { kind in workspace.tabs.filter { $0.category == kind }.count == 1 })
        workspace.openAnalysis(in: open, database: 0)
        workspace.openAnalysis(in: open, database: 3)
        workspace.openAnalysis(in: open, database: 0)
        check("Database Analysis opens once per database", workspace.tabs.filter { $0.category == .analysis }.count == 2)
        check("tabs are titled by what they show, under their database and connection",
              browser3?.title == "Browser" && browser3?.subtitle == "db3 · Self-Test Redis" && browser3?.location == "db3 · Browser"
                  && workspace.tab(.slowLog, in: open)?.subtitle == "Self-Test Redis" && workspace.tab(.serverConfig, in: open)?.title == "Server Configuration",
              "\(browser3?.subtitle ?? "")")
        workspace.selectedTabID = browser3?.id
        check("the window's title and subtitle follow the selected tab",
              await waitFor { redisWindow.title == "Self-Test Redis" && redisWindow.subtitle == "db3 · Browser" }, redisWindow.title + " / " + redisWindow.subtitle)
        await checkToolbarRoom("redis", "the database picker, Browser, Workbench, Analysis and the overview", controller: redis, sidebarWidth: 260,
                               tools: ["Database", "Browser", "Workbench", "Analysis", "Overview"],
                               inspector: ToolbarCheckInspector(isShown: { workspace.inspector.isShown }, show: { workspace.inspector.isShown = $0 }))
        check("the connection and database in front are the selected tab's",
              workspace.frontConnection === open && workspace.frontDatabase == 3 && workspace.drawer.connection === open && workspace.inspector.database == 3)

        // MARK: Switching databases
        check("Switch Database offers every database, each with its keys",
              RedisWindowController.databaseChoices(for: open, including: 3) == Array(0..<16)
                  && RedisWindowController.databaseTitle(0, in: open) == "db0 — 12 keys" && RedisWindowController.databaseTitle(7, in: open) == "db7 — empty",
              RedisWindowController.databaseTitle(0, in: open))
        check("Switch Database can run on a connected server with several databases", isEnabled(#selector(RedisWindowController.switchDatabase(_:)), in: redisWindow))
        redis.chooseDatabase(0)
        check("switching a Browser to a database that has its own brings that one forward", workspace.selectedTab === browser0 && browser3?.browser?.database == 3)
        workspace.selectedTabID = workbench?.id
        redis.chooseDatabase(5)
        check("switching a Workbench moves it to the other database", workbench?.workbench?.database == 5 && workspace.selectedTab === workbench)
        workspace.selectedTabID = browser0?.id
        redis.chooseDatabase(7)
        check("switching a Browser to a database without one moves it there", browser0?.browser?.database == 7 && workspace.selectedTab === browser0)

        // MARK: Closing tabs
        let tabCount = workspace.tabs.count
        let next = workspace.tabs.firstIndex { $0 === browser0 }.flatMap { workspace.tabs.indices.contains($0 + 1) ? workspace.tabs[$0 + 1] : nil }
        redis.closeTab(nil)
        check("Close Tab closes the selected tab and selects the one after it", workspace.tabs.count == tabCount - 1 && workspace.selectedTab === next)
        workspace.selectedTabID = workspace.tabs.last?.id
        redis.showNextTab(nil)
        check("the next tab after the last is the first", workspace.selectedTab === workspace.tabs.first)

        // MARK: Saved queries
        mongoWindow.bringForward()
        let commands = SavedQuery(name: "Self-Test Redis commands", body: .redis("PING\nDBSIZE"),
                                  target: QueryTarget(connectionID: fake.id, connectionName: fake.name, database: "3"))
        check("a saved Redis query opens in a Workbench in its connection's window, on its database",
              app.load(commands) == nil && app.frontmostWindow === redis && workspace.selectedTab?.workbench?.script == "PING\nDBSIZE"
                  && workspace.selectedTab?.workbench?.database == 3 && workspace.selectedTab?.savedQueryID == commands.id)
        let savedSearch = SavedQuery(name: "Self-Test Redis search", body: .redisSearch(RedisSavedSearch(index: "idx:toys", command: "FT.SEARCH idx:toys *")),
                                     target: QueryTarget(connectionID: fake.id, connectionName: fake.name, database: "0", collection: "idx:toys"))
        check("a saved Redis search opens in its database's Search",
              app.load(savedSearch) == nil && workspace.selectedTab?.search === search && search.selectedIndex == "idx:toys"
                  && search.pendingSearch?.command == "FT.SEARCH idx:toys *" && search.savedQueryID == savedSearch.id)
        check("a saved query's database may be written db3 too", RedisWorkspaceModel.databaseIndex("db3") == 3 && RedisWorkspaceModel.databaseIndex("3") == 3
              && RedisWorkspaceModel.databaseIndex("three") == nil)

        // MARK: Commands, the drawer and the inspector
        check("a Redis window answers the shared commands and its own",
              isEnabled(#selector(RedisWindowController.closeTab(_:)), in: redisWindow)
                  && isEnabled(#selector(DatabaseWindowController.showConnectionManager(_:)), in: redisWindow)
                  && isEnabled(#selector(RedisWindowController.disconnectSelected(_:)), in: redisWindow)
                  && isEnabled(#selector(RedisWindowController.toggleCLI(_:)), in: redisWindow)
                  && isEnabled(#selector(RedisWindowController.toggleTips(_:)), in: redisWindow))
        check("MongoDB's and PostgreSQL's commands are disabled in a Redis window",
              !isEnabled(#selector(MainWindowController.openShell(_:)), in: redisWindow)
                  && !isEnabled(#selector(PostgresWindowController.newSchema(_:)), in: redisWindow)
                  && !isEnabled(#selector(MainWindowController.addDatabase(_:)), in: redisWindow))
        check("Redis's commands are disabled in the other windows",
              !isEnabled(#selector(RedisWindowController.openBrowser(_:)), in: mongoNSWindow)
                  && !isEnabled(#selector(RedisWindowController.toggleCLI(_:)), in: mongoNSWindow))
        let drawer = workspace.drawer
        redis.toggleCLI(nil)
        check("Show CLI opens the drawer on the CLI", drawer.openPanels == [.cli] && drawer.isOpen)
        redis.toggleProfiler(nil)
        redis.toggleCommandHelper(nil)
        check("the drawer's panels sit side by side, in their order", drawer.openPanels == [.cli, .commandHelper, .profiler])
        redis.toggleCLI(nil)
        redis.toggleCommandHelper(nil)
        redis.toggleProfiler(nil)
        check("…and hide again", !drawer.isOpen)
        redis.showQueryProfiler(nil)
        check("Connection ▸ Profiler shows the drawer's Profiler", drawer.openPanels == [.profiler])
        drawer.hide(.profiler)
        let height = drawer.height
        drawer.height = 300
        check("the drawer's height is remembered", RedisDrawerModel().height == 300)
        drawer.height = height
        // The inspector shows as it did last: start with it hidden.
        workspace.inspector.isShown = false
        _ = await waitFor { redis.inspectorItem.isCollapsed }
        redis.toggleTips(nil)
        let expanded = await waitFor { !redis.inspectorItem.isCollapsed }
        check("the Tips button shows the inspector on Tips", workspace.inspector.isShowing(.tips) && expanded)
        redis.toggleTutorials(nil)
        check("Show Tutorials switches the inspector to Tutorials", workspace.inspector.isShowing(.tutorials) && !redis.inspectorItem.isCollapsed)
        redis.toggleTutorials(nil)
        let collapsed = await waitFor { redis.inspectorItem.isCollapsed }
        check("…and hides it again", !workspace.inspector.isShown && collapsed,
              "shown: \(workspace.inspector.isShown), collapsed: \(redis.inspectorItem.isCollapsed), pane: \(workspace.inspector.pane)")

        // MARK: The toolbar
        if let toolbar = redisWindow.toolbar {
            typealias Item = RedisWindowController.ToolbarItem
            let expected = [Item.connect, Item.disconnect, Item.database, Item.browser, Item.workbench, Item.search, Item.analysis, Item.overview,
                            Item.pubSub, Item.tips, Item.operations]
            let identifiers = redis.toolbarDefaultItemIdentifiers(toolbar)
            check("the toolbar has its buttons, the database picker and the overview",
                  expected.allSatisfy(identifiers.contains) && identifiers.contains(.inspectorTrackingSeparator)
                      && Set(identifiers).isSubset(of: Set(redis.toolbarAllowedItemIdentifiers(toolbar))))
            let made = expected.compactMap { redis.toolbar(toolbar, itemForItemIdentifier: $0, willBeInsertedIntoToolbar: false) }
            check("…and makes each of them", made.count == expected.count)
            let analysis = made.first { $0.itemIdentifier == Item.analysis } as? NSMenuToolbarItem
            check("Analysis ▾ lists the tools", analysis?.menu.items.map(\.title) == ["Database Analysis", "Slow Log", "Cluster Details", "Clients", "Server Configuration"])
            analysis?.validate()
            let canOpenATool = RedisWindowController.analysisTools.contains { redis.canPerform($0.action) }
            check("…and is enabled only when one of them can open", analysis?.isEnabled == canOpenATool)
        }

        // MARK: A user without INFO
        let restricted = SavedConnection(redis: RedisProfile(name: "Self-Test Redis Restricted", hosts: [RedisHost(host: SelfTestRedisConnector.host)],
                                                             username: SelfTestRedisSession.userWithoutInfo, database: 2))
        try? await app.library.save(restricted, secrets: ConnectionSecrets())
        let limited = workspace.connect(restricted, using: SelfTestRedisConnector())
        _ = await waitFor { limited.keyspaceError != nil }
        let limitedRows = await waitFor {
            let rows = explorer.children(ofConnection: restricted.id)
            guard rows.count == 2, case .message(_, true, _) = rows[0].kind, case .database(_, 2) = rows[1].kind else { return false }
            return true
        }
        check("a user who may not run INFO still sees the connection's own database, under why its keys can't be counted",
              limitedRows && limited.keyspaceError?.contains("NOPERM") == true, limited.keyspaceError ?? "")
        workspace.disconnect(restricted.id)
        await app.library.delete([restricted.id])

        // MARK: A cluster's search indexes
        let cluster = SavedConnection(redis: RedisProfile(name: "Self-Test Redis Cluster", hosts: [RedisHost(host: SelfTestRedisConnector.clusterHost)]))
        try? await app.library.save(cluster, secrets: ConnectionSecrets())
        let clustered = workspace.connect(cluster, using: SelfTestRedisConnector())
        _ = await waitFor { clustered.keyspace != nil }
        await clustered.loadSearchIndexes(in: 0)
        check("in a cluster the explorer lists every primary's search indexes, one that only a shard holds too",
              clustered.isCluster && clustered.searchIndexes[0] == ["idx:pugs", "idx:shard", "idx:toys"],
              "\(clustered.searchIndexes[0] ?? []) \(clustered.searchIndexErrors[0] ?? "")")
        workspace.disconnect(cluster.id)
        await app.library.delete([cluster.id])

        // MARK: Production and read-only connections
        let careful = workspace.connect(production, using: SelfTestRedisConnector())
        _ = await waitFor { careful.session != nil }
        check("a production connection is marked so, and a read-only one too", careful.isProduction && careful.isReadOnly && !open.isProduction && !open.isReadOnly)
        check("an edit on a connection that isn't a production one goes ahead without a question",
              await redis.confirm(.edit, on: open, title: "Change it?", message: "", action: "Change"))
        workspace.disconnect(production.id)

        // MARK: A lost connection
        workspace.selectedTabID = browser3?.id
        let tabsBefore = workspace.tabs.count
        check("a lost connection is noticed", open.noteFailure(DatabaseError.connection(message: "The self-test dropped the connection."))
              && !open.noteFailure(RedisError(message: "ERR not a lost connection")))
        let retry = await waitFor {
            explorer.children(ofConnection: fake.id).contains { if case .message(_, true, let retry) = $0.kind { retry != nil } else { false } }
        }
        check("a lost connection says so, keeps its tabs, and offers Retry", open.wasLost && open.session == nil && workspace.tabs.count == tabsBefore && retry)
        open.start()
        check("Retry connects again", await waitFor { open.session != nil && open.keyspace != nil && !open.wasLost }, "\(open.state)")

        // MARK: The Connection Manager
        check("redis:// and rediss:// strings are Redis's, recognized before PostgreSQL's key=value pairs",
              ConnectionManagerState.kind(ofConnectionString: "redis://cache.example.com:6379/0") == .redis
                  && ConnectionManagerState.kind(ofConnectionString: "rediss://pug@cache.example.com:6380/2?sslmode=x") == .redis
                  && ConnectionManagerState.kind(ofConnectionString: "host=db.example.com dbname=shop") == .postgreSQL
                  && ConnectionManagerState.kind(ofConnectionString: "mongodb://db.example.com") == .mongoDB)
        await checkRedisConnectionManager(app: app, over: redisWindow)

        // MARK: Deleting and disconnecting
        app.disconnect(unreachable.id)
        check("deleting a Redis connection disconnects it from its window", workspace.connection(unreachable.id) == nil && !app.isConnected(unreachable.id))

        // MARK: The menu bar, for three kinds
        checkMenusForThreeKinds()

        // MARK: Cleaning up
        redisWindow.close()
        check("closing the Redis window disconnects its connections", !app.isConnected(fake.id) && app.redisWindows.isEmpty && app.windows.count == windowsBefore)
        await app.library.delete([fake.id, unreachable.id, production.id])
        mongoWindow.bringForward()
    }

    /// The Connection Manager's Redis pages: a pasted string (of Redis or of another kind), a link, setting a connection
    /// up by hand, From URI, the editor's Save, editing a saved connection, and Test Connection through the app's
    /// connector.
    private static func checkRedisConnectionManager(app: AppModel, over window: NSWindow) async {
        ConnectionManager.show(app: app, over: window)
        _ = await waitFor { window.attachedSheet != nil }
        guard let manager = ConnectionManager.shownState else {
            check("the Connection Manager opens over the Redis window", false)
            return
        }
        manager.choosePasteOrManual(.redis)
        manager.pastedString = "postgresql://pug@db.example.com/shop"
        manager.usesPastedString = true
        manager.continueFromPaste(.redis)
        check("a PostgreSQL string pasted for Redis says what it is", manager.pasteProblem?.contains("PostgreSQL connection string") == true,
              manager.pasteProblem ?? "")
        manager.pastedString = "rediss://pug:hunter2@cache.example.com:6380/2"
        manager.continueFromPaste(.redis)
        if case .redisEditor(let pasted) = manager.page {
            check("a pasted Redis string fills in the Redis editor, password and all",
                  pasted.draft.host == "cache.example.com" && pasted.draft.port == "6380" && pasted.draft.database == "2" && pasted.draft.profile.usesTLS
                      && pasted.draft.profile.username == "pug" && pasted.draft.password == "hunter2" && !pasted.draft.profile.name.isEmpty,
                  "\(pasted.draft.host):\(pasted.draft.port)/\(pasted.draft.database)")
            check("the editor's connection string never holds the password",
                  pasted.draft.connectionString.hasPrefix("rediss://pug@cache.example.com:6380/2") && !pasted.draft.connectionString.contains("hunter2"),
                  pasted.draft.connectionString)
            var draft = pasted.draft
            let name = draft.profile.name
            try? draft.apply(connectionString: "redis://other.example:6400/5")
            check("From URI fills in the server and keeps the name and password",
                  draft.host == "other.example" && draft.port == "6400" && draft.database == "5" && !draft.profile.usesTLS && draft.profile.name == name
                      && draft.password == "hunter2")
        } else {
            check("a pasted Redis string fills in the Redis editor, password and all", false, manager.pasteProblem ?? "")
        }
        ConnectionManager.show(app: app, over: window, startingWith: .connectionString("redis://links.example:6390/4"))
        var linkHost = ""
        if case .redisEditor(let linked) = manager.page { linkHost = linked.draft.host + ":" + linked.draft.port + "/" + linked.draft.database }
        check("a redis:// link opens its connection in the Redis editor", linkHost == "links.example:6390/4", linkHost)
        manager.choosePasteOrManual(.redis)
        manager.usesPastedString = false
        manager.continueFromPaste(.redis)
        guard case .redisEditor(let editor) = manager.page, editor.isNew else {
            check("a new Redis connection set up by hand opens the Redis editor", false)
            ConnectionManager.closeIfOpen()
            return
        }
        check("a new Redis connection set up by hand opens the Redis editor", editor.draft.host == "localhost" && editor.draft.port.isEmpty)
        editor.draft.profile.name = "Self-Test Redis Saved"
        editor.draft.host = "cache.example.com"
        editor.draft.port = "6380"
        editor.draft.database = "2"
        editor.draft.password = "pug"
        editor.draft.profile.tls.isEnabled = true
        let saved = await editor.save()
        var secrets: ConnectionSecrets?
        if let saved { secrets = try? await app.library.secrets(for: saved.id) }
        check("the Redis editor saves the connection's server, database, TLS and password",
              saved?.redis?.hosts == [RedisHost(host: "cache.example.com", port: 6380)] && saved?.redis?.database == 2 && saved?.redis?.usesTLS == true
                  && secrets?.password == "pug" && saved.flatMap { app.library[$0.id] } != nil, editor.problem ?? "")
        manager.edit(saved?.id)
        guard case .redisEditor(let edited) = manager.page, !edited.isNew else {
            check("editing a Redis connection opens the Redis editor", false)
            ConnectionManager.closeIfOpen()
            return
        }
        _ = await waitFor(20) { edited.draft.password == "pug" }
        check("editing a Redis connection opens the Redis editor, with its password", edited.draft.port == "6380" && edited.draft.database == "2"
              && edited.draft.password == "pug" && !edited.hasChanges)
        edited.test()
        _ = await waitFor { !edited.isTesting }
        check("Test Connection goes through the app's Redis connector", edited.testFailure == nil && edited.testResult != nil
              && edited.testSteps.contains { $0.kind == .serverVersion && $0.outcome == .succeeded }, edited.testFailure ?? "")
        edited.showsTest = false
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }
        if let saved { await app.library.delete([saved.id]) }
    }

    /// The menu bar as each kind of window has it: a Redis window's Key and Value menus and its names for the commands
    /// it shares, the other kinds' commands hidden in each, and every key equivalent the menu bar's only one.
    private static func checkMenusForThreeKinds() {
        typealias R = RedisWindowController
        typealias W = MainWindowController
        typealias P = PostgresWindowController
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

        MenuBuilder.follow(.redis)
        check("a Redis window's menu bar has Key and Value menus",
              menuTitle(holding: #selector(R.newKey(_:))) == "Key" && menuTitle(holding: #selector(R.loadWholeValue(_:))) == "Value",
              "\(menuTitle(holding: #selector(R.newKey(_:))) ?? "")")
        let names: [(Selector, String)] = [
            (#selector(R.newConsole(_:)), "New Workbench"), (#selector(R.insertDocument(_:)), "Add Element…"),
            (#selector(ResultActions.deleteDocuments(_:)), "Delete Element…"), (#selector(ResultActions.editValue(_:)), "Edit Value"),
            (#selector(R.importDocuments(_:)), "Import Keys…"), (#selector(R.exportDocuments(_:)), "Export Keys…"),
            (#selector(R.showTree(_:)), "Show Keys as Tree"), (#selector(R.showTable(_:)), "Show Keys as List"), (#selector(R.runQuery(_:)), "Run"),
            (#selector(R.runScript(_:)), "Run All"), (#selector(R.explainAnalyze(_:)), "Profile"), (#selector(R.showQueryProfiler(_:)), "Profiler"),
        ]
        let misnamed = names.filter { title($0.0) != $0.1 || !shown($0.0) }.map { title($0.0) ?? "\($0.0)" }
        check("…names the commands it shares in its words, and shows them", misnamed.isEmpty, misnamed.joined(separator: ", "))
        let foreign: [Selector] = [
            #selector(W.addDatabase(_:)), #selector(W.addView(_:)), #selector(W.addGridFSBucket(_:)), #selector(ResultActions.editDocument(_:)),
            #selector(P.newSchema(_:)), #selector(P.submitChanges(_:)), #selector(W.openShell(_:)), #selector(W.countDocuments(_:)), #selector(W.nextPage(_:)),
            #selector(P.commitTransaction(_:)), #selector(ResultActions.copyField(_:)),
        ]
        check("…hides MongoDB's and PostgreSQL's own commands", foreign.allSatisfy(hidden), foreign.filter { !hidden($0) }.map { title($0) ?? "" }.joined(separator: ", "))
        let own: [Selector] = [
            #selector(R.newKey(_:)), #selector(R.toggleCLI(_:)), #selector(R.openBrowser(_:)), #selector(R.switchDatabase(_:)), #selector(R.flushDatabase(_:)),
            #selector(R.showSlowLog(_:)), #selector(R.toggleRawOutput(_:)), #selector(R.uploadCommands(_:)), #selector(ResultActions.copyValue(_:)),
        ]
        check("…shows Redis's own, and Copy Value, which every kind has", own.allSatisfy(shown), own.filter { !shown($0) }.map { title($0) ?? "" }.joined(separator: ", "))
        func failing(_ parts: [(String, Bool)]) -> String { parts.filter { !$0.1 }.map(\.0).joined(separator: ", ") }
        let submenus = failing([("Format shown", submenuItem("Format")?.isHidden == false), ("Page Size hidden", submenuItem("Page Size")?.isHidden == true),
                                ("every format", submenuItem("Format")?.submenu?.items.filter { !$0.isSeparatorItem }.count == R.valueFormats.count)])
        check("…and a submenu shows only when something in it does (Format, not Page Size)", submenus.isEmpty, submenus)

        MenuBuilder.follow(.postgreSQL)
        let postgres = failing([
            ("Table menu", menuTitle(holding: #selector(P.showStructure(_:))) == "Table"), ("New Console", title(#selector(P.newConsole(_:))) == "New Console"),
            ("Insert Document…", title(#selector(P.insertDocument(_:))) == "Insert Document…"),
            ("New Database…", title(#selector(W.addDatabase(_:))) == "New Database…"), ("New Key hidden", hidden(#selector(R.newKey(_:)))),
            ("Show CLI hidden", hidden(#selector(R.toggleCLI(_:)))), ("Format hidden", submenuItem("Format")?.isHidden == true),
            ("Copy Value shown", shown(#selector(ResultActions.copyValue(_:)))), ("Edit Value hidden", hidden(#selector(ResultActions.editValue(_:)))),
        ])
        check("a PostgreSQL window's menu bar gets its own names back, with Redis's commands hidden", postgres.isEmpty, postgres)
        MenuBuilder.follow(.mongoDB)
        let mongo = failing([
            ("Collection menu", menuTitle(holding: #selector(W.addCollection(_:))) == "Collection"), ("Import…", title(#selector(W.importDocuments(_:))) == "Import…"),
            ("Edit Value / Type…", title(#selector(ResultActions.editValue(_:))) == "Edit Value / Type…"), ("New Key hidden", hidden(#selector(R.newKey(_:)))),
            ("Page Size shown", submenuItem("Page Size")?.isHidden == false), ("Edit Value shown", shown(#selector(ResultActions.editValue(_:)))),
        ])
        check("…and a MongoDB window's has its own back", mongo.isEmpty, mongo)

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
        check("no two menu items share a key equivalent", duplicates.isEmpty, duplicates.joined(separator: ", "))
    }
}

/// A made-up Redis server for the main self-test's window checks: version 8.2 with search, 16 databases, keys in
/// databases 0 and 3, and two search indexes in database 0. It answers INFO (except to `userWithoutInfo`) and FT._LIST;
/// anything else is refused. At `clusterHost` it's a cluster of two primaries, the second of which also holds an index of
/// its own, as one made without a search coordinator would be; FT._LIST sent to no node in particular answers as the
/// first primary.
nonisolated struct SelfTestRedisConnector: RedisConnector {
    static let host = "selftest.redis.example"
    static let clusterHost = "selftest-cluster.redis.example"

    func test(_ request: RedisConnectionRequest, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws -> RedisTestResult {
        let session = SelfTestRedisSession(profile: request.profile)
        return RedisTestResult(server: session.server, topology: .standalone(SelfTestRedisSession.node))
    }

    func connect(_ request: RedisConnectionRequest) async throws -> any RedisSession {
        SelfTestRedisSession(profile: request.profile)
    }

    func sentinelGroups(_ request: RedisConnectionRequest) async throws -> [RedisSentinelGroup] { [] }
}

/// The made-up server's session.
nonisolated final class SelfTestRedisSession: RedisSession {
    static let node = RedisNode(host: SelfTestRedisConnector.host, port: RedisHost.defaultPort)
    /// The made-up cluster's primaries.
    static let clusterNodes = [RedisNode(host: SelfTestRedisConnector.clusterHost, port: 7000, slots: [0...8191]),
                               RedisNode(host: SelfTestRedisConnector.clusterHost, port: 7001, slots: [8192...16383])]
    /// A user INFO is refused to, as an ACL user without it is.
    static let userWithoutInfo = "noinfo"
    let profile: RedisProfile
    let server: RedisServerInfo
    let isCluster: Bool

    init(profile: RedisProfile) {
        self.profile = profile
        isCluster = profile.hosts.first?.host == SelfTestRedisConnector.clusterHost
        var capabilities = RedisCapabilities(version: RedisVersion(8, 2))
        capabilities.search = true
        server = RedisServerInfo(version: RedisVersion(8, 2), mode: isCluster ? .cluster : .standalone, capabilities: capabilities,
                                 databaseCount: isCluster ? 1 : 16)
    }

    var topology: RedisTopology { isCluster ? .cluster(Self.clusterNodes) : .standalone(Self.node) }
    var primaries: [RedisNode] { isCluster ? Self.clusterNodes : [Self.node] }

    func send(_ command: RedisCommand, database: Int) async throws -> RedisValue {
        switch command.name {
        case "INFO" where profile.username == Self.userWithoutInfo:
            throw RedisError(message: "NOPERM User noinfo has no permissions to run the 'info' command")
        case "INFO":
            return .bulk("# Keyspace\r\ndb0:keys=12,expires=2,avg_ttl=1000\r\ndb3:keys=5,expires=0,avg_ttl=0\r\n")
        case "FT._LIST":
            return .array(database == 0 ? [.bulk("idx:toys"), .bulk("idx:pugs")] : [])
        default:
            throw RedisError(message: "ERR the self-test's made-up server answers only INFO and FT._LIST")
        }
    }

    func pipeline(_ commands: [RedisCommand], database: Int) async throws -> [RedisValue] {
        var replies: [RedisValue] = []
        for command in commands {
            do {
                replies.append(try await send(command, database: database))
            } catch let error as RedisError {
                replies.append(.error(error))
            }
        }
        return replies
    }

    func send(_ command: RedisCommand, database: Int, on node: RedisNode) async throws -> RedisValue {
        if isCluster, command.name == "FT._LIST", node == Self.clusterNodes[1] {
            return .array([.bulk("idx:shard"), .bulk("idx:pugs")])
        }
        return try await send(command, database: database)
    }

    func pipeline(_ commands: [RedisCommand], database: Int, on node: RedisNode) async throws -> [RedisValue] {
        try await pipeline(commands, database: database)
    }

    func openConnection(database: Int, on node: RedisNode?, name: String) async throws -> any RedisConnection {
        throw DatabaseError.configuration(message: "The self-test’s made-up server has no connections of its own.")
    }

    func refreshTopology() async throws {}

    func disconnect() async {}
}
#endif
