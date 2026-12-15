import AppKit
import PuggleDBKit

/// Builds the menu bar: PuggleDB, File, Edit, View, Connection, Collection, Document, Query, Tools, Window and Help.
/// Commands travel the responder chain: the results views answer the editing ones (Copy Value, Delete…), and the key
/// window answers the rest, acting on the selected tab or what its sidebar has selected. A MongoDB window
/// (`MainWindowController`), a PostgreSQL one (`PostgresWindowController`), a Redis one (`RedisWindowController`), a SQL
/// Server one (`SQLServerWindowController`), a MySQL one (`MySQLWindowController`) and a SQLite one
/// (`SQLiteWindowController`; the three are `RelationalWindowController`s)
/// answer the commands they share under the same selectors (`DatabaseWindowController` has the ones every window has),
/// so one item serves every kind; the menu bar follows the window in front (`follow`), hiding the other kinds' commands
/// and naming the rest in its words (a Redis window's Collection and Document menus are its Key and Value menus, a SQL
/// window's its Table and Row menus). A SQL window's areas can add items of their own at the end of a menu
/// (`RelationalWindowController.areaMenuItems`), and a SQL kind can hide the shared commands it has no use for
/// (`RelationalWindowController.unusedSharedCommands`).
///
/// Every key equivalent is the menu bar's only one: a hidden item still answers its key equivalent, so two items may
/// never share one, even when they never show together.
enum MenuBuilder {
    typealias W = MainWindowController
    typealias P = PostgresWindowController
    typealias R = RedisWindowController
    /// The SQL windows' shared commands (every SQL kind's window answers them).
    typealias Q = RelationalWindowController
    /// SQL Server's own commands.
    typealias S = SQLServerWindowController
    /// MySQL's (and Amazon Aurora's) own commands.
    typealias M = MySQLWindowController
    /// SQLite's own commands.
    typealias L = SQLiteWindowController
    /// Snowflake's own commands.
    typealias F = SnowflakeWindowController
    /// Amazon Redshift's own commands.
    typealias A = RedshiftWindowController
    /// Amazon DynamoDB's commands: its window's, and its areas' (`DynamoDBWindowController.kindMenuItems`).
    typealias D = DynamoDBWindowController

    static func item(_ title: String, _ action: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command,
                     symbol: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return item
    }

    /// The menus a SQL window's area can add items to, by their titles as built (a SQL window's Collection and Document
    /// menus are its Table and Row menus).
    enum TopMenu {
        case file, edit, view, connection, collection, document, query, tools
    }

    /// A menu item a SQL window's area adds at the end of one of the menus, after a separator
    /// (`RelationalWindowController.areaMenuItems`). Its key equivalent must be the menu bar's only one, too.
    struct Extra {
        let menu: TopMenu
        let item: NSMenuItem
    }

    /// The items the SQL windows' areas add to a menu, after a separator (nothing when they add none): the shared areas'
    /// once, then each kind's own areas'.
    private static func areaItems(_ menu: TopMenu) -> [NSMenuItem] {
        let kinds = S.kindMenuItems + M.kindMenuItems + L.kindMenuItems + F.kindMenuItems + A.kindMenuItems + D.kindMenuItems
        let items = (Q.sharedAreaMenuItems + kinds).filter { $0.menu == menu }.map(\.item)
        return items.isEmpty ? [] : [.separator()] + items
    }

    static func makeMainMenu() -> NSMenu {
        let main = NSMenu(title: "Main")
        let appItem = NSMenuItem()
        appItem.submenu = makeAppMenu()
        main.addItem(appItem)
        let menus: [(String, [NSMenuItem])] = [
            ("File", fileItems() + areaItems(.file)), ("Edit", editItems() + areaItems(.edit)), ("View", viewItems() + areaItems(.view)),
            ("Connection", connectionItems() + areaItems(.connection)), ("Collection", collectionItems() + areaItems(.collection)),
            ("Document", documentItems() + areaItems(.document)), ("Query", queryItems() + areaItems(.query)),
            ("Tools", redisToolItems() + areaItems(.tools)),
        ]
        for (title, items) in menus {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            item.submenu = menu
            main.addItem(item)
        }
        let windowItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        let windowMenu = makeWindowMenu()
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.windowsMenu = windowMenu
        let helpItem = NSMenuItem(title: "Help", action: nil, keyEquivalent: "")
        let helpMenu = NSMenu(title: "Help")
        helpMenu.addItem(item("Keyboard Shortcuts", #selector(W.showKeyboardShortcuts(_:)), "/", symbol: "keyboard"))
        helpItem.submenu = helpMenu
        main.addItem(helpItem)
        NSApp.helpMenu = helpMenu
        rememberCanonicalTitles(in: main)
        return main
    }

    static func makeAppMenu() -> NSMenu {
        let menu = NSMenu(title: "PuggleDB")
        menu.addItem(item("About PuggleDB", #selector(AppDelegate.showAboutWindow(_:))))
        menu.addItem(item("Check for Updates…", #selector(AppDelegate.checkForUpdates(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Settings…", #selector(AppDelegate.showSettings(_:)), ","))
        menu.addItem(.separator())
        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "Services")
        services.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        menu.addItem(services)
        menu.addItem(.separator())
        menu.addItem(item("Hide PuggleDB", #selector(NSApplication.hide(_:)), "h"))
        menu.addItem(item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]))
        menu.addItem(item("Show All", #selector(NSApplication.unhideAllApplications(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Quit PuggleDB", #selector(NSApplication.terminate(_:)), "q"))
        return menu
    }

    static func makeWindowMenu() -> NSMenu {
        let menu = NSMenu(title: "Window")
        menu.addItem(item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"))
        menu.addItem(item("Zoom", #selector(NSWindow.performZoom(_:))))
        menu.addItem(.separator())
        menu.addItem(item("PuggleDB", #selector(AppDelegate.showMainWindow(_:)), "0"))
        menu.addItem(item("Operations", #selector(W.showOperations(_:)), "o", [.command, .option]))
        menu.addItem(item("Tasks", #selector(W.showTasks(_:)), "t", [.command, .option]))
        menu.addItem(.separator())
        menu.addItem(item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))))
        return menu
    }

    private static func fileItems() -> [NSMenuItem] {
        [
            item("Connection Manager…", #selector(W.showConnectionManager(_:)), "n"),
            item("New Connection…", #selector(W.newConnection(_:)), "n", [.command, .shift]),
            // SQLite's database files, which PuggleDB opens from Finder too.
            item("Open…", #selector(AppDelegate.openDatabaseFile(_:))),
            item("New SQLite Database…", #selector(AppDelegate.newSQLiteDatabase(_:))),
            .separator(),
            item("Open Collection in New Tab", #selector(W.openSelectedCollection(_:)), "t"),
            item("Open Aggregation Editor", #selector(W.openAggregationEditor(_:)), "a", [.command, .shift]),
            item("Open Shell", #selector(W.openShell(_:)), "l"),
            item("Open SQL", #selector(W.openSQL(_:)), "l", [.command, .shift]),
            item("New Console", #selector(P.newConsole(_:)), "n", [.command, .option]),
            // A SQL window's scripts and plans, as files.
            item("Open Script…", #selector(Q.openScriptFile(_:)), "o", [.command, .shift]),
            item("Save Script As…", #selector(Q.saveScriptFile(_:))),
            item("Open Plan File…", #selector(Q.openPlanFile(_:))),
            item("Save Plan As…", #selector(Q.savePlanFile(_:))),
            .separator(),
            item("Save Query…", #selector(W.saveQuery(_:)), "s"),
            item("Saved Queries…", #selector(W.showSavedQueries(_:)), "o"),
            .separator(),
            item("Import…", #selector(W.importDocuments(_:)), "i", [.command, .shift]),
            item("Export…", #selector(W.exportDocuments(_:)), "x", [.command, .shift]),
            item("Dump to SQL File…", #selector(P.dumpToSQLFile(_:))),
            item("Restore from SQL File…", #selector(P.restoreSQLFile(_:))),
            item("Generate Scripts…", #selector(Q.generateScripts(_:))),
            // Redis's (Import… and Export… are its Import Keys… and Export Keys…).
            item("Upload Commands…", #selector(R.uploadCommands(_:))),
            item("Copy Keys To…", #selector(R.copyKeysTo(_:))),
            .separator(),
            item("Import Redis Connections…", #selector(R.importRedisConnections(_:))),
            item("Export Redis Connections…", #selector(R.exportRedisConnections(_:))),
            .separator(),
            item("Close Tab", #selector(W.closeTab(_:)), "w"),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w", [.command, .shift]),
        ]
    }

    private static func editItems() -> [NSMenuItem] {
        let find = NSMenuItem(title: "Find", action: nil, keyEquivalent: "")
        let findMenu = NSMenu(title: "Find")
        let findItem = item("Find…", #selector(NSResponder.performTextFinderAction(_:)), "f")
        findItem.tag = NSTextFinder.Action.showFindInterface.rawValue
        let next = item("Find Next", #selector(NSResponder.performTextFinderAction(_:)), "g")
        next.tag = NSTextFinder.Action.nextMatch.rawValue
        let previous = item("Find Previous", #selector(NSResponder.performTextFinderAction(_:)), "g", [.command, .shift])
        previous.tag = NSTextFinder.Action.previousMatch.rawValue
        [findItem, next, previous].forEach(findMenu.addItem)
        find.submenu = findMenu
        return [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Delete", #selector(NSText.delete(_:))),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
            .separator(),
            item("Copy Value", #selector(ResultActions.copyValue(_:)), "c", [.command, .option]),
            item("Copy Field", #selector(ResultActions.copyField(_:))),
            item("Copy Field Path", #selector(ResultActions.copyFieldPath(_:)), "c", [.command, .option, .shift]),
            item("Copy Document", #selector(ResultActions.copyDocuments(_:)), "c", [.command, .shift]),
            item("Paste Documents", #selector(ResultActions.pasteDocuments(_:))),
            .separator(),
            find,
        ]
    }

    private static func viewItems() -> [NSMenuItem] {
        let sidebar = item("Show Sidebar", #selector(NSSplitViewController.toggleSidebar(_:)), "s", [.command, .control])
        let fullScreen = item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control])
        return [
            item("Tree View", #selector(W.showTree(_:)), "1", [.command, .option], symbol: ResultView.tree.symbol),
            item("Table View", #selector(W.showTable(_:)), "2", [.command, .option], symbol: ResultView.table.symbol),
            item("JSON View", #selector(W.showJSON(_:)), "3", [.command, .option], symbol: ResultView.json.symbol),
            item("Record View", #selector(P.showRecordView(_:)), "4", [.command, .option], symbol: "list.bullet.rectangle"),
            .separator(),
            item("Show Visual Query Builder", #selector(W.toggleQueryBuilder(_:)), "b"),
            sidebar,
            item("Show Inspector", #selector(Q.toggleInspector(_:)), "i", [.command, .control], symbol: "sidebar.right"),
            // A SQL console's results.
            .separator(),
            item("Show Results as Grid", #selector(Q.showResultsAsGrid(_:)), "1", [.command, .control], symbol: "tablecells"),
            item("Show Results as Text", #selector(Q.showResultsAsText(_:)), "2", [.command, .control], symbol: "text.alignleft"),
            item("Hide Results", #selector(Q.toggleResultsPane(_:)), "r", [.command, .shift]),
            // A Redis window's drawer and inspector.
            .separator(),
            item("Show CLI", #selector(R.toggleCLI(_:)), "l", [.command, .option], symbol: RedisDrawerModel.Panel.cli.symbol),
            item("Clear CLI", #selector(R.clearCLI(_:))),
            item("Show Command Helper", #selector(R.toggleCommandHelper(_:)), symbol: RedisDrawerModel.Panel.commandHelper.symbol),
            item("Show Profiler", #selector(R.toggleProfiler(_:)), symbol: RedisDrawerModel.Panel.profiler.symbol),
            item("Show Tips", #selector(R.toggleTips(_:)), "0", [.command, .option], symbol: RedisInspectorModel.Pane.tips.symbol),
            item("Show Tutorials", #selector(R.toggleTutorials(_:)), symbol: RedisInspectorModel.Pane.tutorials.symbol),
            overviewUpdatesItem(),
            .separator(),
            // ⇧⌘[ arrives as "{", so the shortcut is bound to the braces.
            item("Show Previous Tab", #selector(W.showPreviousTab(_:)), "{"),
            item("Show Next Tab", #selector(W.showNextTab(_:)), "}"),
            .separator(),
            fullScreen,
        ]
    }

    private static func connectionItems() -> [NSMenuItem] {
        [
            item("Connection Manager…", #selector(W.showConnectionManager(_:))),
            item("Edit Connection…", #selector(W.editSelectedConnection(_:))),
            item("Disconnect", #selector(W.disconnectSelected(_:)), "d", [.control, .option]),
            item("Refresh Connection", #selector(W.refreshTree(_:))),
            switchDatabaseItem(),
            useDatabaseItem(),
            // Redis's tabs (New Workbench is File ▸ New Console's place).
            .separator(),
            item("Open Browser", #selector(R.openBrowser(_:)), "b", [.command, .option], symbol: RedisTab.Category.browser.symbol),
            item("Search Indexes", #selector(R.showSearchIndexes(_:)), "f", [.command, .shift], symbol: RedisTab.Category.search.symbol),
            item("New Search Index…", #selector(R.newSearchIndex(_:))),
            .separator(),
            item("Add Database…", #selector(W.addDatabase(_:))),
            item("Drop Database…", #selector(W.dropDatabase(_:))),
            // PostgreSQL's schemas.
            item("New Schema…", #selector(P.newSchema(_:))),
            item("Drop Schema…", #selector(P.dropSchema(_:))),
            item("Flush Database…", #selector(R.flushDatabase(_:))),
            // SQL Server's databases: their tasks, backups and restores.
            sqlServerDatabaseTasksItem(),
            .separator(),
            item("Back Up Database…", #selector(S.backUpDatabase(_:))),
            item("Restore Database…", #selector(S.restoreDatabase(_:))),
            item("Backup History", #selector(S.showBackupHistory(_:))),
            .separator(),
            item("Server Status", #selector(W.showServerStatus(_:)), "s", [.command, .option]),
            item("Current Operations", #selector(W.showCurrentOperations(_:))),
            item("Server Activity", #selector(P.showServerActivity(_:))),
            item("Locks", #selector(P.showServerLocks(_:))),
            item("Server Settings", #selector(P.showServerSettings(_:))),
            item("Database Properties", #selector(S.showDatabaseProperties(_:))),
            // MySQL's own tools.
            item("InnoDB Status", #selector(M.showInnoDBStatus(_:))),
            item("Top Queries", #selector(M.showTopQueries(_:))),
            .separator(),
            item("Manage Users", #selector(W.manageUsers(_:))),
            item("Manage Roles", #selector(W.manageRoles(_:))),
            item("Security", #selector(S.showSecurity(_:))),
            item("Users and Roles", #selector(S.showDatabaseUsers(_:))),
            item("Privileges", #selector(P.showPrivileges(_:))),
            item("Database Statistics", #selector(W.showDatabaseStatistics(_:))),
            item("Table Health", #selector(P.showTableHealth(_:))),
            item("Query Store", #selector(S.showQueryStore(_:))),
            // Redis's tools (Query Profiler is its Profiler).
            item("Database Analysis", #selector(R.showDatabaseAnalysis(_:)), symbol: RedisTab.Category.analysis.symbol),
            item("Slow Log", #selector(R.showSlowLog(_:)), symbol: RedisTab.Category.slowLog.symbol),
            item("Pub/Sub", #selector(R.showPubSub(_:)), symbol: RedisTab.Category.pubSub.symbol),
            item("Cluster Details", #selector(R.showClusterDetails(_:)), symbol: RedisTab.Category.cluster.symbol),
            item("Clients", #selector(R.showClients(_:)), symbol: RedisTab.Category.clients.symbol),
            item("Server Configuration", #selector(R.showServerConfig(_:)), symbol: RedisTab.Category.serverConfig.symbol),
            item("Query Profiler", #selector(W.showQueryProfiler(_:))),
            // SQL Server's other tools.
            item("SQL Server Agent", #selector(S.showAgent(_:))),
            item("Extended Events", #selector(S.showExtendedEvents(_:))),
            item("Error Logs", #selector(S.showErrorLogs(_:))),
            sqlServerReportsItem(),
            .separator(),
            item("Resource Governor", #selector(S.showResourceGovernor(_:))),
            item("Always On", #selector(S.showAlwaysOn(_:))),
            item("Linked Servers", #selector(S.showLinkedServers(_:))),
            item("Azure Settings", #selector(S.showAzureSettings(_:))),
            // Amazon Aurora's cluster (a MySQL window's, when the server is Aurora).
            .separator(),
            item("Aurora Cluster", #selector(M.showAuroraCluster(_:)), symbol: MySQLToolKind.auroraCluster.symbol),
            item("Fail Over…", #selector(M.failOverAuroraCluster(_:))),
            item("Reboot Instance…", #selector(M.rebootAuroraInstance(_:))),
            .separator(),
            item("Add GridFS Bucket…", #selector(W.addGridFSBucket(_:))),
            item("Open GridFS Bucket", #selector(W.openGridFSBucket(_:))),
            item("Add Files to Bucket…", #selector(W.uploadFilesToBucket(_:))),
            item("Drop GridFS Bucket…", #selector(W.dropGridFSBucket(_:))),
        ]
    }

    private static func collectionItems() -> [NSMenuItem] {
        [
            item("Open in New Tab", #selector(W.openSelectedCollection(_:))),
            .separator(),
            item("Add Collection…", #selector(W.addCollection(_:))),
            item("Add View…", #selector(W.addView(_:))),
            item("Rename Collection…", #selector(W.renameCollection(_:))),
            item("Clear Collection…", #selector(W.clearCollection(_:))),
            item("Drop Collection…", #selector(W.dropCollection(_:))),
            .separator(),
            item("Copy Collection", #selector(W.copyCollections(_:))),
            item("Paste Collections…", #selector(W.pasteCollections(_:))),
            item("Duplicate Collection…", #selector(W.duplicateCollection(_:))),
            item("Copy Table", #selector(P.copyTables(_:))),
            item("Paste Tables…", #selector(P.pasteTables(_:))),
            item("Duplicate Table…", #selector(P.duplicateTable(_:))),
            .separator(),
            item("Indexes", #selector(W.showIndexes(_:)), "i", [.command, .option]),
            item("Validation Rules…", #selector(W.showValidationRules(_:))),
            item("Analyze Schema", #selector(W.analyzeSchema(_:))),
            item("Compare To…", #selector(W.compareCollection(_:))),
            item("Statistics", #selector(W.showCollectionStatistics(_:))),
            // PostgreSQL's tables (Add View… above makes a view in either kind of window).
            .separator(),
            item("New Table…", #selector(P.newTable(_:))),
            item("Structure", #selector(P.showStructure(_:))),
            item("Show DDL", #selector(P.showDDL(_:))),
            item("Rename Table…", #selector(P.renameTable(_:))),
            item("Truncate Table…", #selector(P.truncateTable(_:))),
            item("Drop Table…", #selector(P.dropTable(_:))),
        ] + relationalObjectItems() + redisKeyItems()
    }

    /// A SQL window's other commands for the explorer's selected object: new objects of other kinds, its scripts, its
    /// diagram and dependencies, its rows in a console, and SQL Server's maintenance.
    private static func relationalObjectItems() -> [NSMenuItem] {
        let newObject = NSMenuItem(title: "New Object", action: nil, keyEquivalent: "")
        let kinds = NSMenu(title: "New Object")
        for kind in Q.newObjectKinds {
            let kindItem = item(kind.title, #selector(Q.newObject(_:)))
            kindItem.representedObject = kind.id
            kinds.addItem(kindItem)
        }
        newObject.submenu = kinds
        let scriptAs = NSMenuItem(title: "Script As", action: nil, keyEquivalent: "")
        let scripts = NSMenu(title: "Script As")
        for (index, kind) in Q.scriptKinds.enumerated() {
            let scriptItem = item(kind.displayName, #selector(Q.scriptAs(_:)))
            scriptItem.tag = index
            scripts.addItem(scriptItem)
        }
        scriptAs.submenu = scripts
        return [
            newObject,
            .separator(),
            scriptAs,
            item("Show Diagram", #selector(Q.showDiagram(_:)), symbol: "point.3.connected.trianglepath.dotted"),
            item("Show Dependencies", #selector(Q.showDependencies(_:))),
            item("Copy Qualified Name", #selector(Q.copyQualifiedName(_:))),
            .separator(),
            item("Select Top Rows", #selector(Q.selectTopRows(_:))),
            item("Modify in Console", #selector(Q.modifyInConsole(_:))),
            // MySQL's procedures, functions and triggers, in their sheets.
            item("Edit Routine or Trigger…", #selector(M.editStoredProgram(_:)), symbol: "square.and.pencil"),
            item("Execute Procedure…", #selector(Q.executeProcedure(_:))),
            .separator(),
            item("Rebuild Indexes…", #selector(S.rebuildIndexes(_:))),
            item("Update Statistics…", #selector(S.updateStatistics(_:))),
            // MySQL's table maintenance.
            item("Analyze Table…", #selector(M.analyzeTables(_:))),
            item("Optimize Table…", #selector(M.optimizeTables(_:))),
            item("Check Table…", #selector(M.checkTables(_:))),
        ]
    }

    /// Connection ▸ Database Tasks ▸ (a SQL Server window's): the selected database taken offline or online, detached,
    /// attached, shrunk or checked.
    private static func sqlServerDatabaseTasksItem() -> NSMenuItem {
        let tasks = NSMenuItem(title: "Database Tasks", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "Database Tasks")
        [
            item("Take Offline", #selector(S.takeDatabaseOffline(_:))),
            item("Bring Online", #selector(S.bringDatabaseOnline(_:))),
            .separator(),
            item("Detach…", #selector(S.detachDatabase(_:))),
            item("Attach…", #selector(S.attachDatabase(_:))),
            .separator(),
            item("Shrink…", #selector(S.shrinkDatabase(_:))),
            item("Check Integrity…", #selector(S.checkDatabaseIntegrity(_:))),
        ].forEach(menu.addItem)
        tasks.submenu = menu
        return tasks
    }

    /// Connection ▸ Reports ▸ (a SQL Server window's): the standard reports, the server's then the database's
    /// (`SQLServerWindowController.reportEntries`); each item's `representedObject` is the report's ID.
    private static func sqlServerReportsItem() -> NSMenuItem {
        let reports = NSMenuItem(title: "Reports", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "Reports")
        var previousWasDatabase: Bool?
        for entry in S.reportEntries {
            if let previousWasDatabase, previousWasDatabase != entry.isDatabaseReport { menu.addItem(.separator()) }
            previousWasDatabase = entry.isDatabaseReport
            let reportItem = item(entry.title, #selector(S.showReport(_:)))
            reportItem.representedObject = entry.id
            menu.addItem(reportItem)
        }
        reports.submenu = menu
        return reports
    }

    /// A Redis window's Key menu (its Collection menu): the selected Browser's keys.
    private static func redisKeyItems() -> [NSMenuItem] {
        [
            .separator(),
            item("New Key…", #selector(R.newKey(_:)), "k", [.command, .shift]),
            item("Rename Key…", #selector(R.renameKey(_:))),
            item("Duplicate Key…", #selector(R.duplicateKey(_:))),
            item("Delete Key…", #selector(R.deleteKey(_:))),
            .separator(),
            item("Set Time to Live…", #selector(R.setKeyTTL(_:))),
            item("Remove Time to Live", #selector(R.persistKey(_:))),
            item("Copy Key Name", #selector(R.copyKeyName(_:))),
            .separator(),
            item("Refresh Key", #selector(R.refreshKey(_:)), "r", [.command, .option]),
            item("Auto-Refresh", #selector(R.toggleKeyAutoRefresh(_:))),
            .separator(),
            item("Scan More", #selector(R.scanMore(_:))),
            item("Scan to the End", #selector(R.scanToEnd(_:))),
            .separator(),
            item("Delete Keys Matching…", #selector(R.deleteKeysMatching(_:))),
        ]
    }

    private static func documentItems() -> [NSMenuItem] {
        [
            item("Insert Document…", #selector(W.insertDocument(_:)), "d"),
            item("View Document (JSON)…", #selector(ResultActions.viewDocument(_:))),
            item("Edit Document (JSON)…", #selector(ResultActions.editDocument(_:)), "j"),
            item("Duplicate Document", #selector(ResultActions.duplicateDocument(_:))),
            item("Delete Document…", #selector(ResultActions.deleteDocuments(_:))),
            .separator(),
            item("Edit Value / Type…", #selector(ResultActions.editValue(_:)), "e"),
            item("Add Field / Value…", #selector(ResultActions.addField(_:)), "k"),
            item("Rename Field…", #selector(ResultActions.renameField(_:))),
            item("Remove Field…", #selector(ResultActions.removeField(_:))),
            .separator(),
            item("Update Documents…", #selector(W.showUpdateDialog(_:)), "u"),
            item("Delete Documents…", #selector(W.showDeleteDialog(_:))),
            .separator(),
            item("Add Field to Query", #selector(ResultActions.addFieldToQuery(_:))),
            item("Add Field to Projection", #selector(ResultActions.addFieldToProjection(_:))),
            item("Add Field to Sort", #selector(ResultActions.addFieldToSort(_:))),
        ] + postgresRowItems() + relationalRowItems() + redisValueItems()
    }

    /// A SQL window's Rows Referencing This ▸ (its own submenu, filled as it opens).
    private static func relationalRowItems() -> [NSMenuItem] {
        // Its action only lets the window say whether there's anything to list.
        let referencing = NSMenuItem(title: "Rows Referencing This", action: #selector(Q.openRowsReferencing(_:)), keyEquivalent: "")
        referencing.submenu = RelationalReferencingRowsMenu.makeMenu()
        return [referencing]
    }

    /// A Redis window's Value menu (its Document menu) beyond the items it shares with MongoDB's (Add Element… is Insert
    /// Document…, Delete Element… is Delete Document…, Edit Value is Edit Value / Type…): how the selected key's value
    /// is shown, and the whole of a big one.
    private static func redisValueItems() -> [NSMenuItem] {
        let format = NSMenuItem(title: "Format", action: nil, keyEquivalent: "")
        let formats = NSMenu(title: "Format")
        // A separator between the formats' groups (text views, text formats, serializations, vectors, timestamps).
        let groupStarts = Set(RedisValueFormat.menuGroups.dropFirst().compactMap { $0.first?.id })
        for (index, entry) in R.valueFormats.enumerated() {
            if groupStarts.contains(entry.id) { formats.addItem(.separator()) }
            let formatItem = item(entry.title, #selector(R.setValueFormat(_:)))
            formatItem.tag = index
            formatItem.representedObject = entry.id
            formats.addItem(formatItem)
        }
        format.submenu = formats
        return [
            .separator(),
            format,
            .separator(),
            item("Load Whole Value", #selector(R.loadWholeValue(_:))),
            item("Save Value to File…", #selector(R.saveValueToFile(_:))),
        ]
    }

    /// Connection ▸ Switch Database ▸ db0…dbN (a Redis window's): its submenu lists the logical databases of the
    /// connection in front as it opens. Its own action only makes it a Redis window's item.
    private static func switchDatabaseItem() -> NSMenuItem {
        let switchItem = NSMenuItem(title: "Switch Database", action: #selector(R.switchDatabase(_:)), keyEquivalent: "")
        switchItem.submenu = RedisDatabaseMenu.makeMenu()
        return switchItem
    }

    /// Connection ▸ Use Database ▸ (a MySQL window's): its submenu lists the databases of the connection in front as it
    /// opens, as the toolbar's database picker does. Its own action only makes it a MySQL window's item.
    private static func useDatabaseItem() -> NSMenuItem {
        let useItem = NSMenuItem(title: "Use Database", action: #selector(M.useDatabase(_:)), keyEquivalent: "")
        useItem.submenu = MySQLDatabaseMenu.makeMenu()
        return useItem
    }

    /// View ▸ Overview Updates ▸ Every Second…Every 30 Seconds (a Redis window's): how often the toolbar's overview
    /// reads the server in front. Each item's tag is its seconds.
    private static func overviewUpdatesItem() -> NSMenuItem {
        let updates = NSMenuItem(title: "Overview Updates", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "Overview Updates")
        for seconds in RedisRefreshInterval.choices {
            let intervalItem = item(RedisRefreshInterval.title(seconds), #selector(R.setOverviewInterval(_:)))
            intervalItem.tag = Int(seconds)
            menu.addItem(intervalItem)
        }
        updates.submenu = menu
        return updates
    }

    /// A Redis window's Tools menu: what its server tools do, each acting on its tool's tab in front (the Profiler,
    /// wherever it is). It shows in Redis windows only; the tools themselves open from the Connection menu.
    private static func redisToolItems() -> [NSMenuItem] {
        [
            item("New Analysis Report", #selector(R.runDatabaseAnalysis(_:)), symbol: RedisTab.Category.analysis.symbol),
            item("Stop Analysis", #selector(R.stopDatabaseAnalysis(_:))),
            item("Delete Analysis Report…", #selector(R.deleteAnalysisReport(_:))),
            .separator(),
            item("Configure Slow Log…", #selector(R.configureSlowLog(_:)), symbol: RedisTab.Category.slowLog.symbol),
            item("Clear Slow Log…", #selector(R.clearSlowLog(_:))),
            item("Show Durations in Microseconds", #selector(R.toggleSlowLogUnit(_:))),
            item("Refresh Automatically", #selector(R.toggleToolAutoRefresh(_:))),
            .separator(),
            item("Start Profiler", #selector(R.startProfiler(_:)), symbol: RedisDrawerModel.Panel.profiler.symbol),
            item("Pause Profiler", #selector(R.pauseProfiler(_:))),
            item("Stop Profiler", #selector(R.stopProfiler(_:))),
            item("Clear Profiler", #selector(R.clearProfiler(_:))),
            item("Save Profiler Log…", #selector(R.saveProfilerLog(_:))),
            .separator(),
            item("Subscribe", #selector(R.subscribeToChannels(_:)), symbol: RedisTab.Category.pubSub.symbol),
            item("Unsubscribe from All", #selector(R.unsubscribeFromAll(_:))),
            item("Publish", #selector(R.publishMessage(_:))),
            item("Clear Messages", #selector(R.clearPubSubMessages(_:))),
            .separator(),
            item("Kill Client…", #selector(R.killClient(_:)), symbol: RedisTab.Category.clients.symbol),
            .separator(),
            item("Edit Setting…", #selector(R.editServerSetting(_:)), symbol: RedisTab.Category.serverConfig.symbol),
            item("Rewrite Configuration File…", #selector(R.rewriteServerConfig(_:))),
        ]
    }

    /// A PostgreSQL table tab's rows (Add Row is Insert Document's ⌘D there).
    private static func postgresRowItems() -> [NSMenuItem] {
        // Its action only lets the window say whether there's anything to list.
        let referencing = NSMenuItem(title: "Rows Referencing This", action: #selector(P.openReferencingRows(_:)), keyEquivalent: "")
        referencing.submenu = PostgresReferencingRowsMenu.makeMenu()
        return [
            .separator(),
            item("Duplicate Row", #selector(P.duplicateRows(_:)), "d", [.command, .shift]),
            item("Delete Rows", #selector(P.deleteRows(_:))),
            item("Edit Value…", #selector(P.editCellValue(_:))),
            item("Set NULL", #selector(P.setCellNull(_:))),
            item("Set DEFAULT", #selector(P.setCellDefault(_:))),
            .separator(),
            item("Submit Changes", #selector(P.submitChanges(_:)), "s", [.command, .shift]),
            item("Revert Changes", #selector(P.revertChanges(_:))),
            item("Preview SQL…", #selector(P.previewChanges(_:))),
            .separator(),
            item("Go to Referenced Row", #selector(P.goToReferencedRow(_:))),
            referencing,
        ]
    }

    private static func queryItems() -> [NSMenuItem] {
        let pageSize = NSMenuItem(title: "Page Size", action: nil, keyEquivalent: "")
        let pageSizes = NSMenu(title: "Page Size")
        for size in Pagination.pageSizes {
            let sizeItem = item("\(size)", #selector(W.setPageSize(_:)))
            sizeItem.tag = size
            pageSizes.addItem(sizeItem)
        }
        pageSize.submenu = pageSizes
        return [
            item("Run Query", #selector(W.runQuery(_:)), "\r"),
            item("Run Entire Script", #selector(W.runScript(_:)), "\r", [.command, .shift]),
            item("Run Batch", #selector(Q.runBatch(_:)), "\r", [.command, .control]),
            item("Refresh", #selector(W.refreshSelected(_:)), "r"),
            item("Stop", #selector(W.stopQuery(_:)), "."),
            item("Count Documents", #selector(W.countDocuments(_:))),
            item("Explain", #selector(W.explainQuery(_:)), "e", [.command, .shift]),
            item("Explain Analyze", #selector(P.explainAnalyze(_:)), "e", [.command, .option, .shift]),
            // A SQL console's plans and statistics.
            item("Include Actual Plan", #selector(Q.toggleActualPlan(_:))),
            item("Include Live Query Statistics", #selector(Q.toggleLiveQueryStatistics(_:))),
            item("Include Client Statistics", #selector(Q.toggleClientStatistics(_:))),
            item("Compare Plans…", #selector(Q.comparePlans(_:))),
            item("Show Query Code", #selector(W.showQueryCode(_:))),
            item("Clear Query", #selector(W.clearQuery(_:))),
            // A Redis Workbench's or Search's results.
            .separator(),
            item("Raw Output", #selector(R.toggleRawOutput(_:))),
            item("Group Results", #selector(R.toggleGroupResults(_:))),
            item("Run on Every Primary", #selector(R.toggleRunOnEveryPrimary(_:))),
            item("Clear Results", #selector(R.clearResults(_:))),
            .separator(),
            item("Format SQL", #selector(P.formatSQL(_:)), "f", [.command, .option, .shift]),
            item("Comment or Uncomment Lines", #selector(P.toggleComment(_:)), "/", [.command, .option]),
            // A SQL console's editing help.
            item("Check Syntax", #selector(Q.checkSyntax(_:)), "k", [.command, .option]),
            item("Specify Values…", #selector(Q.specifyTemplateValues(_:)), "m", [.command, .shift]),
            item("Insert Snippet…", #selector(Q.insertSnippet(_:))),
            item("Script Commands", #selector(Q.toggleScriptCommands(_:))),
            item("Session Options…", #selector(Q.showSessionOptions(_:))),
            item("Refresh Completions", #selector(Q.refreshCompletions(_:))),
            .separator(),
            item("Commit Transaction", #selector(P.commitTransaction(_:)), "\r", [.command, .option]),
            item("Roll Back Transaction", #selector(P.rollbackTransaction(_:)), ".", [.command, .option]),
            .separator(),
            item("Query History…", #selector(W.showQueryHistory(_:)), "y"),
            item("Open Query in Aggregation Editor", #selector(W.openQueryInAggregationEditor(_:))),
            item("Open Query in Console", #selector(P.openQueryInConsole(_:))),
            .separator(),
            item("First Page", #selector(W.firstPage(_:)), "[", [.command, .option]),
            item("Previous Page", #selector(W.previousPage(_:)), "["),
            item("Next Page", #selector(W.nextPage(_:)), "]"),
            item("Last Page", #selector(W.lastPage(_:)), "]", [.command, .option]),
            pageSize,
        ]
    }
}

// MARK: - Following the window in front

extension MenuBuilder {
    /// The commands each kind's views answer (rather than its window controller), up the responder chain: MongoDB's
    /// results views answer the editing ones, a PostgreSQL or SQL grid answers Copy Value. A Redis window's controller
    /// answers its own.
    private static let viewActions: [DatabaseKind: Set<Selector>] = [
        .mongoDB: [
            #selector(ResultActions.copyValue(_:)), #selector(ResultActions.copyField(_:)), #selector(ResultActions.copyFieldPath(_:)),
            #selector(ResultActions.copyDocuments(_:)), #selector(ResultActions.pasteDocuments(_:)), #selector(ResultActions.viewDocument(_:)),
            #selector(ResultActions.editDocument(_:)), #selector(ResultActions.duplicateDocument(_:)), #selector(ResultActions.deleteDocuments(_:)),
            #selector(ResultActions.editValue(_:)), #selector(ResultActions.addField(_:)), #selector(ResultActions.renameField(_:)),
            #selector(ResultActions.removeField(_:)), #selector(ResultActions.addFieldToQuery(_:)),
            #selector(ResultActions.addFieldToProjection(_:)), #selector(ResultActions.addFieldToSort(_:)),
        ],
        .postgreSQL: [#selector(ResultActions.copyValue(_:))],
        .redis: [],
        .sqlServer: [#selector(ResultActions.copyValue(_:))],
        .mySQL: [#selector(ResultActions.copyValue(_:))],
        .sqlite: [#selector(ResultActions.copyValue(_:))],
        .snowflake: [#selector(ResultActions.copyValue(_:))],
        .redshift: [#selector(ResultActions.copyValue(_:))],
        // What a DynamoDB table tab's items views answer: the Items area says (`DynamoDBWindowController.itemsViewActions`).
        .dynamoDB: D.itemsViewActions,
    ]

    /// Menus and commands named for MongoDB (their titles as built), and what the other kinds' windows call them: a
    /// PostgreSQL window as its explorer does (the Table and Row menus), a Redis window in its words (the Key and Value
    /// menus, New Workbench, Add Element…), a SQL Server window as SQL Server does (Show Estimated Plan, Server
    /// Properties, Run SQL File…), a MySQL window as MySQL does (Processes, Server Variables, Accounts and Roles, Script As
    /// ▸ CREATE OR REPLACE and CALL).
    private static let names: [DatabaseKind: [String: String]] = [
        .postgreSQL: [
            "Collection": "Table", "Document": "Row", "Add Database…": "New Database…", "Add View…": "New View…",
            "Open Collection in New Tab": "Open Table in New Tab",
        ],
        .redis: [
            "Collection": "Key", "Document": "Value", "New Console": "New Workbench", "Import…": "Import Keys…", "Export…": "Export Keys…",
            "Insert Document…": "Add Element…", "Delete Document…": "Delete Element…", "Edit Value / Type…": "Edit Value",
            "Tree View": "Show Keys as Tree", "Table View": "Show Keys as List", "Run Query": "Run", "Run Entire Script": "Run All",
            "Explain Analyze": "Profile", "Query Profiler": "Profiler",
        ],
        .sqlServer: [
            "Collection": "Table", "Document": "Row", "Add Database…": "New Database…", "Add View…": "New View…",
            "Open Collection in New Tab": "Open Table in New Tab", "Insert Document…": "Add Row", "Count Documents": "Count Rows",
            "Clear Query": "Clear Filter", "Run Query": "Run Statement", "Run Entire Script": "Run All", "Explain": "Show Estimated Plan",
            "Explain Analyze": "Show Actual Plan", "Restore from SQL File…": "Run SQL File…", "Server Settings": "Server Properties",
        ],
        .mySQL: [
            "Collection": "Table", "Document": "Row", "Add Database…": "New Database…", "Add View…": "New View…",
            "Open Collection in New Tab": "Open Table in New Tab", "Insert Document…": "Add Row", "Count Documents": "Count Rows",
            "Clear Query": "Clear Filter", "Run Query": "Run Statement", "Run Entire Script": "Run All", "Restore from SQL File…": "Run SQL File…",
            "Server Settings": "Server Variables", "Server Activity": "Processes", "Security": "Accounts and Roles", "Error Logs": "Server Logs",
            "CREATE OR ALTER": "CREATE OR REPLACE", "EXECUTE": "CALL", "Stored Procedure…": "Procedure…",
        ],
        .sqlite: [
            "Collection": "Table", "Document": "Row", "Add View…": "New View…", "Open Collection in New Tab": "Open Table in New Tab",
            "Insert Document…": "Add Row", "Count Documents": "Count Rows", "Clear Query": "Clear Filter", "Run Query": "Run Statement",
            "Run Entire Script": "Run All", "Restore from SQL File…": "Run SQL File…", "Server Settings": "Database Settings",
            "Explain": "Show Estimated Plan", "Explain Analyze": "Show Actual Plan",
        ],
        .snowflake: [
            "Collection": "Table", "Document": "Row", "Add Database…": "New Database…", "Add View…": "New View…",
            "Open Collection in New Tab": "Open Table in New Tab", "Insert Document…": "Add Row", "Count Documents": "Count Rows",
            "Clear Query": "Clear Filter", "Run Query": "Run Statement", "Run Entire Script": "Run All", "Restore from SQL File…": "Run SQL File…",
            "Explain": "Show Estimated Plan", "Explain Analyze": "Show Actual Plan", "CREATE OR ALTER": "CREATE OR REPLACE", "EXECUTE": "CALL",
            "Stored Procedure…": "Procedure…", "Security": "Users and Roles",
        ],
        .redshift: [
            "Collection": "Table", "Document": "Row", "Add Database…": "New Database…", "Add View…": "New View…",
            "Open Collection in New Tab": "Open Table in New Tab", "Insert Document…": "Add Row", "Count Documents": "Count Rows",
            "Clear Query": "Clear Filter", "Run Query": "Run Statement", "Run Entire Script": "Run All", "Restore from SQL File…": "Run SQL File…",
            "Explain": "Show Estimated Plan", "Explain Analyze": "Show Actual Plan", "CREATE OR ALTER": "CREATE OR REPLACE", "EXECUTE": "CALL",
            "Stored Procedure…": "Procedure…", "Security": "Users, Groups and Roles",
        ],
        // A DynamoDB window's Table and Item menus, and the shared commands its tabs answer, in DynamoDB's words.
        .dynamoDB: [
            "Collection": "Table", "Document": "Item", "Open Collection in New Tab": "Open Table in New Tab", "Open in New Tab": "Open Table",
            "New Console": "New PartiQL Console", "Import…": "Import Items…", "Export…": "Export Items…",
            "Add Collection…": "Create Table…", "Drop Collection…": "Delete Table…", "Clear Collection…": "Delete All Items…",
            "Duplicate Collection…": "Duplicate Table…", "Copy Collection": "Copy Table", "Paste Collections…": "Paste Tables…",
            "Insert Document…": "Add Item…", "View Document (JSON)…": "View Item (JSON)…", "Edit Document (JSON)…": "Edit Item (JSON)…",
            "Duplicate Document": "Duplicate Item", "Delete Document…": "Delete Item…", "Update Documents…": "Update Items…",
            "Delete Documents…": "Delete Items…", "Add Field / Value…": "Add Attribute…", "Rename Field…": "Rename Attribute…",
            "Remove Field…": "Remove Attribute…", "Add Field to Query": "Add Attribute to Filter",
            "Add Field to Projection": "Add Attribute to Projection", "Copy Field": "Copy Attribute", "Copy Field Path": "Copy Attribute Path",
            "Copy Document": "Copy Item", "Paste Documents": "Paste Items", "Count Documents": "Count Items", "Clear Query": "Clear Filter",
            "Run Query": "Run", "Run Entire Script": "Run All", "Show Visual Query Builder": "Show Query Builder",
            "Filter Explorer…": "Filter Tables…",
        ],
    ]

    /// What a kind's windows call a command whose title as built is `title`, as the menu bar names it in them: Script As
    /// ▸ EXECUTE is CALL in a MySQL window.
    static func title(_ title: String, in kind: DatabaseKind) -> String {
        names[kind.windowKind]?[title] ?? title
    }

    /// Each kind of window, and the window controller class that answers its commands.
    private static let windowClasses: [(kind: DatabaseKind, controller: AnyClass)] = [
        (.mongoDB, W.self), (.postgreSQL, P.self), (.redis, R.self), (.sqlServer, S.self), (.mySQL, M.self), (.sqlite, L.self),
        (.snowflake, F.self), (.redshift, A.self), (.dynamoDB, D.self),
    ]

    /// The window kinds the menu bar can follow.
    private static let windowKinds = Set(windowClasses.map(\.kind))

    /// The kind of database whose window in front the menu bar follows; nil until a window comes forward.
    @MainActor private static var followedKind: DatabaseKind?
    /// The commands the window in front hides beyond its kind's (`DatabaseWindowController.hiddenMenuCommands`).
    @MainActor private static var followedHidden: Set<Selector> = []

    /// Each item's title as built (MongoDB's), by item: the title it's given back, or renamed from, as the menu bar
    /// follows another kind of window, whatever a window's validation called it since.
    @MainActor private static var canonicalTitles: [ObjectIdentifier: String] = [:]

    /// Remembers every item's title as built, menus and submenus too (the menus filled as they open aren't built yet,
    /// and keep their own titles).
    @MainActor private static func rememberCanonicalTitles(in menu: NSMenu) {
        for item in menu.items where !item.isSeparatorItem {
            canonicalTitles[ObjectIdentifier(item)] = item.title
            if let submenu = item.submenu, submenu !== NSApp.servicesMenu {
                canonicalTitles[ObjectIdentifier(submenu)] = submenu.title
                rememberCanonicalTitles(in: submenu)
            }
        }
    }

    /// The Edit menu's text commands, which every text field answers: they show in every kind's windows, even though a
    /// PostgreSQL window's controller answers Copy and Paste too (copying tables in its explorer). A hidden item's
    /// shortcut does nothing, so hiding them would take ⌘C and ⌘V from every text field once another kind's window had
    /// been in front.
    private static let textEditingActions: Set<Selector> = [
        #selector(NSText.cut(_:)), #selector(NSText.copy(_:)), #selector(NSText.paste(_:)), #selector(NSText.delete(_:)),
        #selector(NSText.selectAll(_:)), Selector(("undo:")), Selector(("redo:")),
    ]

    /// The kinds of database whose windows answer a command: those whose window controllers have it, or whose views
    /// answer it, unless the kind has no use for it (a SQL kind's `unusedSharedCommands`). Empty for the app's own
    /// commands and the text views'.
    static func owners(of action: Selector) -> Set<DatabaseKind> {
        guard !textEditingActions.contains(action) else { return [] }
        return Set(windowClasses.filter { entry in
            if (entry.controller as? RelationalWindowController.Type)?.unusedSharedCommands.contains(action) == true { return false }
            return entry.controller.instancesRespond(to: action) || viewActions[entry.kind]?.contains(action) == true
        }.map(\.kind))
    }

    /// Whether an item shows in a kind's windows: a command only some kinds answer is hidden in the others'. An item
    /// with a submenu and no command of its own (AppKit gives it `submenuAction:`) shows when anything in its submenu
    /// does. A kind of new object a SQL kind doesn't have (`unusedNewObjectKinds`) is hidden in its windows.
    static func shows(_ item: NSMenuItem, in kind: DatabaseKind) -> Bool {
        if let action = item.action, action != #selector(NSMenu.submenuAction(_:)) {
            if action == #selector(Q.newObject(_:)), let object = item.representedObject as? String,
               (windowClasses.first { $0.kind == kind.windowKind }?.controller as? RelationalWindowController.Type)?.unusedNewObjectKinds.contains(object) == true {
                return false
            }
            let owners = owners(of: action)
            return owners.isEmpty || owners.contains(kind) || owners.isSuperset(of: windowKinds)
        }
        guard let submenu = item.submenu, submenu !== NSApp.servicesMenu else { return true }
        let items = submenu.items.filter { !$0.isSeparatorItem }
        return items.isEmpty || items.contains { shows($0, in: kind) }
    }

    /// The title an item has in the followed kind's windows: its name there, else its title as built. Nil for an item
    /// the menu bar didn't build (one a menu fills as it opens). Windows start from it as they set titles for what they
    /// show (`RedisWindowController.validateMenuItem`).
    @MainActor static func followedTitle(of item: NSMenuItem) -> String? {
        guard let canonical = canonicalTitles[ObjectIdentifier(item)] else { return nil }
        return followedKind.flatMap { names[$0]?[canonical] } ?? canonical
    }

    /// The menu bar for the kind of database in the window in front: the other kinds' commands are hidden (and a menu
    /// with nothing left in it), and the menus and commands are named in its words (a PostgreSQL or SQL Server window's
    /// Table and Row menus, a Redis window's Key and Value menus). `hidden` are commands the window hides too, for now
    /// (a MySQL window's Aurora commands while it has no Aurora connection).
    @MainActor static func follow(_ kind: DatabaseKind, hiding hidden: Set<Selector> = []) {
        guard kind != followedKind || hidden != followedHidden, let main = NSApp.mainMenu else { return }
        followedKind = kind
        followedHidden = hidden
        for top in main.items {
            guard let menu = top.submenu, menu !== NSApp.servicesMenu else { continue }
            if let canonical = canonicalTitles[ObjectIdentifier(menu)] {
                let title = names[kind]?[canonical] ?? canonical
                menu.title = title
                top.title = title
            }
            apply(kind, hiding: hidden, to: menu)
            if canonicalTitles[ObjectIdentifier(top)] != nil {
                top.isHidden = !menu.items.contains { !$0.isSeparatorItem && !$0.isHidden }
            }
        }
    }

    /// Names and shows or hides a menu's items (and its submenus') for a kind of window, hiding `hidden` too. Only the
    /// items the menu bar built are touched: the ones AppKit adds (Start Dictation, the windows in the Window menu…) keep
    /// what AppKit set.
    @MainActor private static func apply(_ kind: DatabaseKind, hiding hidden: Set<Selector>, to menu: NSMenu) {
        for item in menu.items where !item.isSeparatorItem {
            guard let canonical = canonicalTitles[ObjectIdentifier(item)] else { continue }
            item.title = names[kind]?[canonical] ?? canonical
            item.isHidden = !shows(item, in: kind) || item.action.map(hidden.contains) == true
            if let submenu = item.submenu, submenu !== NSApp.servicesMenu, canonicalTitles[ObjectIdentifier(submenu)] != nil {
                apply(kind, hiding: hidden, to: submenu)
            }
        }
        hideLoneSeparators(in: menu)
    }

    /// Hides separators with nothing shown between them and the one before, or before or after everything shown.
    private static func hideLoneSeparators(in menu: NSMenu) {
        var afterSeparator = true
        for item in menu.items {
            if item.isSeparatorItem {
                item.isHidden = afterSeparator
                afterSeparator = true
            } else if !item.isHidden {
                afterSeparator = false
            }
        }
        if let last = menu.items.last(where: { !$0.isHidden }), last.isSeparatorItem { last.isHidden = true }
    }
}

/// The commands the results views answer, for the menus' selectors.
@objc protocol ResultActions {
    func copyValue(_ sender: Any?)
    func copyField(_ sender: Any?)
    func copyFieldPath(_ sender: Any?)
    func copyDocuments(_ sender: Any?)
    func pasteDocuments(_ sender: Any?)
    func viewDocument(_ sender: Any?)
    func editDocument(_ sender: Any?)
    func duplicateDocument(_ sender: Any?)
    func deleteDocuments(_ sender: Any?)
    func editValue(_ sender: Any?)
    func addField(_ sender: Any?)
    func renameField(_ sender: Any?)
    func removeField(_ sender: Any?)
    func addFieldToQuery(_ sender: Any?)
    func addFieldToProjection(_ sender: Any?)
    func addFieldToSort(_ sender: Any?)
}
