#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI

/// The self-test's checks of the MySQL window itself. The main self-test's (`checkMySQLWindowOffline`, also with
/// `-DBSelfTestOnly mysql`), with no MySQL server: its connections go through made-up connectors that never connect
/// (`MadeUpMySQLConnector`), or to made-up servers (`MadeUpMySQLServer`), and nothing of PuggleDB's MySQL client runs.
/// They check that Amazon Aurora MySQL connections open MySQL windows, the window's toolbar, its connecting messages and
/// badge, its own tools' tabs, its commands, saved queries, the menu bar for five kinds and its shortcuts, pasted strings,
/// the Aurora editor and Choose Cluster… (on made-up clusters); then each area's own checks without a server
/// (`checkMySQL<Area>Offline`). The MySQL self-test's (`checkMySQLWindow`), against a real server. Check names start
/// with "mysql window: ".
extension SelfTest {
    static func checkMySQLWindowOffline(app: AppModel, from mongoWindow: MainWindowController) async {
        guard let mongoNSWindow = mongoWindow.window else { return }
        defer { MenuBuilder.follow(.mongoDB) }
        let aurora = mySQLConnection("Self-Test Aurora", host: "puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com")
        let waking = mySQLConnection("Self-Test Aurora Waking", color: .orange, host: "puggledb-test.cluster-ro-c0ffee123abc.us-east-1.rds.amazonaws.com")
        let production = mySQLConnection("Self-Test Aurora Production", color: .red, environment: .production, isReadOnly: true)
        for saved in [aurora, waking, production] { try? await app.library.save(saved, secrets: ConnectionSecrets(password: "pug")) }

        // MARK: Kinds and windows
        check("mysql window: MySQL and Amazon Aurora MySQL connections open in MySQL windows through PuggleDB’s MySQL connector, and both tiles can be chosen",
              DatabaseKind.auroraMySQL.windowKind == .mySQL && DatabaseKind.mySQL.windowKind == .mySQL && DatabaseKind.mySQL.isSupported
                  && app.relationalConnector(for: .auroraMySQL) != nil && app.relationalConnector(for: .mySQL) != nil
                  && AppModel.liveRelationalConnectors()[.mySQL] is MySQLWindowConnector)
        let windowsBefore = app.windows.count
        guard let window = app.connect([aurora], from: mongoNSWindow, inNewWindow: false) as? MySQLWindowController, let nsWindow = window.window else {
            check("mysql window: an Amazon Aurora MySQL connection opens in a MySQL window", false)
            return
        }
        let workspace = window.workspace
        check("mysql window: an Aurora connection from a MongoDB window opens a MySQL window",
              window.kind == .mySQL && app.windows.count == windowsBefore + 1 && app.frontmostWindow === window && app.mySQLWindows.count == 1,
              "\(app.windows.map(\.kind))")
        check("mysql window: the first MySQL window keeps its frame under its own autosave name", nsWindow.frameAutosaveName == "PuggleDBMySQLWindow")
        let reread = AppSettings(defaults: DebugLaunchOptions.sampleDefaults).lastWindowKind
        check("mysql window: PuggleDB opens with a MySQL window next time, once Amazon Aurora MySQL can be chosen",
              app.settings.lastWindowKind == .mySQL && reread == (DatabaseKind.auroraMySQL.isSupported ? .mySQL : .mongoDB), "\(reread)")
        guard let open = workspace.connection(aurora.id) else {
            check("mysql window: the connection is in the MySQL window", false)
            return
        }
        let failed = await waitFor(20) { if case .failed = open.state { true } else { false } }
        var saysWhy = false
        if case .failed(let message) = open.state { saysWhy = message.contains("can’t be reached") }
        check("mysql window: a connection that can’t connect says why", failed && saysWhy, "\(open.state)")
        check("mysql window: the window’s title follows the selected connection", await waitFor { nsWindow.title == "Self-Test Aurora" }, nsWindow.title)
        check("mysql window: before it connects, a connection is Aurora as its settings say, with no session",
              open.isAurora && open.mySQLProfile?.kind == .auroraMySQL && open.mySQLSession == nil && open.awsSettings?.region == "us-east-1")

        // MARK: Waking up
        let wakingOpen = workspace.connect(waking, using: MadeUpMySQLConnector(behavior: .waking))
        let isWaking = await waitFor(10) { window.mySQL.isWakingUp(wakingOpen) }
        check("mysql window: a paused serverless instance waking up shows in the explorer and the toolbar’s badge",
              isWaking && window.connectingMessage(for: wakingOpen) == "Waking up (20 s so far)…", window.connectingMessage(for: wakingOpen))
        await checkMySQLToolbarRoomWithBadge(window: window, waking: wakingOpen)
        workspace.disconnect(waking.id)
        check("mysql window: disconnecting stops the wait, which is forgotten",
              await waitFor(10) { MySQLConnectActivity.shared.progress[waking.id] == nil } && workspace.connection(waking.id) == nil)
        // A step reported for a connection that isn't connecting (it failed) isn't shown: its row says just Connecting….
        let attempt = UUID()
        MySQLConnectActivity.begin(open.id, attempt: attempt)
        MySQLConnectActivity.shared.report(.waitingForServer(elapsed: .seconds(20)), for: open.id, attempt: attempt)
        let stale = window.connectingMessage(for: open)
        MySQLConnectActivity.finish(open.id, attempt: attempt)
        check("mysql window: a connection that isn’t connecting shows no step reported for it, only Connecting…",
              stale == "Connecting…" && window.mySQL.connectProgress(of: open) == nil, stale)

        // MARK: The toolbar
        if let toolbar = nsWindow.toolbar {
            let identifiers = window.toolbarDefaultItemIdentifiers(toolbar).map(\.rawValue)
            let wanted = ["Connect", "Disconnect", "MySQLDatabase", "Run", "Explain", "NewConsole", "Refresh", "AuroraStatus", "MySQLProcesses",
                          "MySQLServerStatus", "Import", "Export", "Inspector", "Operations"]
            check("mysql window: the toolbar has the database picker, Run, Explain and the Aurora badge, beside the SQL windows’ own",
                  wanted.allSatisfy(identifiers.contains) && identifiers.firstIndex(of: "MySQLDatabase") ?? 99 < identifiers.firstIndex(of: "NewConsole") ?? 0,
                  identifiers.joined(separator: ", "))
            let badge = window.toolbar(toolbar, itemForItemIdentifier: MySQLWindowController.MySQLToolbarItem.aurora, willBeInsertedIntoToolbar: false)
            let picker = window.toolbar(toolbar, itemForItemIdentifier: MySQLWindowController.MySQLToolbarItem.database, willBeInsertedIntoToolbar: false)
            check("mysql window: the database picker and the Aurora badge are views of their own", badge?.view != nil && picker?.view != nil)
        }
        check("mysql window: Run and Explain go to the selected tab, so they’re disabled with none",
              !isEnabled(#selector(RelationalWindowController.runQuery(_:)), in: nsWindow)
                  && !isEnabled(#selector(RelationalWindowController.explainQuery(_:)), in: nsWindow))
        check("mysql window: the database picker and Use Database wait for a connected connection",
              !window.canChooseDatabase && !isEnabled(#selector(MySQLWindowController.useDatabase(_:)), in: nsWindow))

        // MARK: The window's own tools
        check("mysql window: the window’s own tools have identities the menus, launch options and self-tests share",
              MySQLToolKind.processes.identity() == "mysql.processes" && MySQLToolKind.privileges.identity(database: "pugshop") == "mysql.privileges:pugshop"
                  && MySQLToolKind.serverStatus.identity(database: "pugshop") == "mysql.serverStatus" && MySQLToolKind.auroraCluster.identity() == "aurora.cluster"
                  && MySQLToolKind.named("InnoDB Status") == .innoDBStatus && MySQLToolKind.named("auroracluster") == .auroraCluster
                  && MySQLToolKind.allCases.filter(\.isAuroraOnly) == [.auroraCluster])
        let tool = window.mySQL.openTool(.processes, in: open) { SelfTestMySQLTool(connection: open, identity: MySQLToolKind.processes.identity()) }
        let again = window.mySQL.openTool(.processes, in: open) { SelfTestMySQLTool(connection: open, identity: MySQLToolKind.processes.identity()) }
        check("mysql window: a tool of the window’s own opens once per connection", tool != nil && again === tool && workspace.tabs.count == 1
              && window.mySQL.toolTab(.processes, in: open) != nil)
        if let tool, let tab = workspace.tab(of: tool) {
            workspace.selectedTabID = tab.id
            check("mysql window: a shared command goes to the selected tool that answers it", isEnabled(#selector(RelationalWindowController.runQuery(_:)), in: nsWindow)
                  && !isEnabled(#selector(RelationalWindowController.stopQuery(_:)), in: nsWindow))
            window.runQuery(nil)
            check("mysql window: …and runs it", tool.runs == 1)
        }
        workspace.closeTabs { _ in true }
        check("mysql window: closing the tabs leaves none, nor a selected one (the window shows its welcome then)",
              workspace.tabs.isEmpty && workspace.selectedTabID == nil && workspace.selectedTab == nil)

        // MARK: Commands
        workspace.treeSelection = .connection(open.id)
        let unbuilt: [Selector] = [
            #selector(MySQLWindowController.showAuroraCluster(_:)), #selector(MySQLWindowController.failOverAuroraCluster(_:)),
            #selector(MySQLWindowController.rebootAuroraInstance(_:)), #selector(MySQLWindowController.showInnoDBStatus(_:)),
            #selector(MySQLWindowController.showTopQueries(_:)), #selector(MySQLWindowController.showServerStatus(_:)),
            #selector(MySQLWindowController.analyzeTables(_:)), #selector(MySQLWindowController.showSecurity(_:)),
        ]
        let enabledUnbuilt = unbuilt.filter { isEnabled($0, in: nsWindow) }.map { NSStringFromSelector($0) }
        check("mysql window: the window’s own tools’ commands are disabled while the selected connection isn’t connected",
              open.session == nil && enabledUnbuilt.isEmpty, enabledUnbuilt.joined(separator: ", "))
        let unused: [Selector] = [
            #selector(RelationalWindowController.runBatch(_:)), #selector(RelationalWindowController.toggleScriptCommands(_:)),
            #selector(RelationalWindowController.toggleActualPlan(_:)), #selector(RelationalWindowController.newSchema(_:)),
        ]
        check("mysql window: the SQL windows’ commands MySQL has no use for are disabled in it, their shortcuts too",
              unused.allSatisfy { !isEnabled($0, in: nsWindow) } && unused.allSatisfy { MySQLWindowController.unusedSharedCommands.contains($0) })
        check("mysql window: a MySQL window answers the SQL windows’ shared commands",
              isEnabled(#selector(DatabaseWindowController.showConnectionManager(_:)), in: nsWindow)
                  && isEnabled(#selector(RelationalWindowController.disconnectSelected(_:)), in: nsWindow)
                  && isEnabled(#selector(RelationalWindowController.toggleInspector(_:)), in: nsWindow)
                  && !isEnabled(#selector(RelationalWindowController.newConsole(_:)), in: nsWindow))
        check("mysql window: MongoDB’s, Redis’s and SQL Server’s own commands are disabled in a MySQL window",
              !isEnabled(#selector(MainWindowController.openShell(_:)), in: nsWindow) && !isEnabled(#selector(RedisWindowController.newKey(_:)), in: nsWindow)
                  && !isEnabled(#selector(SQLServerWindowController.backUpDatabase(_:)), in: nsWindow))
        check("mysql window: MySQL’s own commands are disabled in a MongoDB window",
              !isEnabled(#selector(MySQLWindowController.showInnoDBStatus(_:)), in: mongoNSWindow)
                  && !isEnabled(#selector(MySQLWindowController.useDatabase(_:)), in: mongoNSWindow)
                  && !isEnabled(#selector(MySQLWindowController.showAuroraCluster(_:)), in: mongoNSWindow))

        // MARK: Saved MySQL queries
        mongoWindow.bringForward()
        let query = SavedQuery(name: "Self-Test Aurora query", body: .mySQL("SELECT COUNT(*) FROM customers;"),
                               target: QueryTarget(connectionID: aurora.id, connectionName: aurora.name, database: "pugshop"))
        check("mysql window: a saved MySQL query opens in a console in its connection’s window",
              app.load(query) == nil && app.frontmostWindow === window && workspace.selectedTab?.console?.database == "pugshop"
                  && workspace.selectedTab?.console?.script == "SELECT COUNT(*) FROM customers;" && workspace.selectedTab?.savedQueryID == query.id)
        let sqlServerQuery = SavedQuery(name: "Self-Test T-SQL", body: .sqlServer("SELECT 1"))
        check("mysql window: a MySQL window opens only MySQL queries", workspace.load(sqlServerQuery) == "It isn’t a MySQL query.")
        workspace.closeTabs { _ in true }

        // MARK: Production connections
        app.connect([production], from: nsWindow, inNewWindow: false)
        workspace.treeSelection = .connection(production.id)
        check("mysql window: a read-only connection says so in the window’s subtitle, and a production one leaves “Production” to its tabs’ headers",
              await waitFor { nsWindow.subtitle == "Read-Only" } && workspace.connection(production.id)?.isProduction == true, nsWindow.subtitle)
        window.explorer.reload()
        let productionRow = window.explorer.row(RelationalExplorerItem.connectionKey(production.id)).flatMap(window.explorer.cell)
        check("mysql window: the explorer marks a production connection with a shield, not a second “Production”",
              productionRow?.showsProductionShield == true && productionRow?.badgeTexts.isEmpty == true
                  && productionRow?.toolTip?.hasSuffix("Production: changes are confirmed before they’re made") == true,
              productionRow.map { "shield: \($0.showsProductionShield); badges: \($0.badgeTexts); tip: \($0.toolTip ?? "")" } ?? "no row")
        await checkMySQLToolbarRoom(window: window, nsWindow: nsWindow)
        workspace.disconnect(production.id)

        // MARK: Each area's checks without a server
        workspace.treeSelection = .connection(open.id)
        await checkMySQLExplorerOffline(app: app, controller: window)
        await checkMySQLConsoleOffline(app: app, controller: window)
        await checkMySQLTableOffline(app: app, controller: window)
        await checkMySQLStructureOffline(app: app, controller: window)
        await checkMySQLPlansOffline(app: app, controller: window)
        await checkMySQLTransferOffline(app: app, controller: window)
        await checkMySQLServerAdminOffline(app: app, controller: window)
        await checkMySQLAuroraOffline(app: app, controller: window)
        await checkMySQLExpiredOffline(app: app, controller: window)
        await checkMySQLWordsOffline(app: app, controller: window)
        await checkMySQLNamesWrittenTwoWays(app: app, controller: window)

        // MARK: The menu bar, pasted strings and the editor
        checkMenusForFiveKinds()
        checkMySQLShortcuts()
        checkMySQLLinks(app: app)
        let mySQLScript = RelationalScriptTask(connectionID: aurora.id, database: "pugshop", script: .text("SELECT 1;"))
        let otherScript = RelationalScriptTask(connectionID: ConnectionProfile.ID(UUID()), database: "shop", script: .text("SELECT 1"))
        check("mysql window: a MySQL script task counts statements in Tasks and Operations, another kind’s batches",
              app.tasks.unit(of: .relationalScript(mySQLScript)) == .statements && app.tasks.unit(of: .relationalScript(otherScript)) == .batches)
        let scriptAs = [RelationalScriptKind.createOrAlter, .execute].map(\.displayName)
        check("mysql window: Script As says CREATE OR REPLACE and CALL in MySQL windows, as MySQL writes them, and SQL Server’s words in SQL Server’s",
              scriptAs.map { MenuBuilder.title($0, in: .auroraMySQL) } == ["CREATE OR REPLACE", "CALL"]
                  && scriptAs.map { MenuBuilder.title($0, in: .sqlServer) } == ["CREATE OR ALTER", "EXECUTE"])
        await checkMySQLEditor(app: app, over: nsWindow)
        await checkMySQLConnect(app: app, over: nsWindow)

        // MARK: Cleaning up
        window.window?.close()
        check("mysql window: closing the MySQL window disconnects its connections",
              !app.isConnected(aurora.id) && app.windows.count == windowsBefore && app.mySQLWindows.isEmpty)
        let orphan = SavedQuery(name: "Self-Test Aurora query without a connection", body: .mySQL("SELECT 1;"))
        check("mysql window: a MySQL query without a connection asks for a MySQL connection first",
              app.load(orphan) == "Connect to a MySQL server first: the query has no connection of its own.")
        await app.library.delete([aurora.id, waking.id, production.id])
        mongoWindow.bringForward()
    }

    /// The toolbar at 1,280 points, the sidebar 280 as it first is, with the inspector closed and open, while a production,
    /// read-only connection is in front: Export, Processes and Status keep their places rather than going to the » menu.
    private static func checkMySQLToolbarRoom(window: MySQLWindowController, nsWindow: NSWindow) async {
        let inspector = window.workspace.inspector
        await checkToolbarRoom("mysql", "Export, Processes and Status", controller: window, sidebarWidth: 280,
                               tools: ["Export", "MySQLProcesses", "MySQLServerStatus"],
                               inspector: ToolbarCheckInspector(isShown: { inspector.isShown }, show: { inspector.isShown = $0 }))
    }

    /// The toolbar at 1,280 points, the sidebar 280 as it first is, with the inspector closed and open, while the
    /// connection in front is waking up, so the Aurora badge shows (“Waking Up”, the widest it is): the badge, Export,
    /// Processes and Status keep their places rather than going to the » menu. The explorer's selection is put back.
    private static func checkMySQLToolbarRoomWithBadge(window: MySQLWindowController, waking: RelationalOpenConnection) async {
        let workspace = window.workspace, inspector = workspace.inspector
        let selection = workspace.treeSelection
        workspace.treeSelection = .connection(waking.id)
        let shows = await waitFor(5) { workspace.frontConnection === waking && window.showsAuroraBadge }
        check("mysql window: the toolbar’s badge shows while the connection in front wakes up", shows,
              "in front: \(workspace.frontConnection?.name ?? "none"), waking: \(window.mySQL.isWakingUp(waking))")
        if shows {
            await checkToolbarRoom("mysql", "the Aurora badge (Waking Up), Export, Processes and Status", controller: window, sidebarWidth: 280,
                                   tools: ["AuroraStatus", "Export", "MySQLProcesses", "MySQLServerStatus"],
                                   inspector: ToolbarCheckInspector(isShown: { inspector.isShown }, show: { inspector.isShown = $0 }))
        }
        workspace.treeSelection = selection
    }

    /// A pasteboard of the checks' own, standing in for the clipboard: other apps (another self-test among them) don't
    /// change it while a check reads it, and the clipboard is left as it was. Released when the check is done.
    private static func privatePasteboard() -> NSPasteboard {
        NSPasteboard(name: NSPasteboard.Name("PuggleDB self-test clipboard \(UUID().uuidString)"))
    }

    /// A saved Amazon Aurora MySQL connection for the checks: a password sign-in to the host as typed, in us-east-1.
    static func mySQLConnection(_ name: String, color: ConnectionColor = .teal, host: String = "puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com",
                                environment: MySQLEnvironment = .unspecified, isReadOnly: Bool = false) -> SavedConnection {
        SavedConnection(mySQL: MySQLProfile(id: MySQLProfile.ID(UUID()), name: name, color: color, kind: .auroraMySQL, host: host,
                                            authentication: .password(user: "admin"), environment: environment, isReadOnly: isReadOnly))
    }

    /// The menu bar as each kind of window has it, now that there are five: a MySQL window's Table and Row menus and its
    /// names for the commands it shares, the other kinds' commands hidden in it, the SQL windows' commands it has no use
    /// for hidden too, its own hidden in the others', and every key equivalent still the menu bar's only one.
    private static func checkMenusForFiveKinds() {
        typealias M = MySQLWindowController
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

        // Named afresh: a key pressed over a table tab has AppKit put that tab's words (Run Query) on the items.
        MenuBuilder.follow(.mongoDB)
        MenuBuilder.follow(.mySQL)
        check("mysql window: a MySQL window’s menu bar has Table and Row menus",
              menuTitle(holding: #selector(Q.showStructure(_:))) == "Table" && menuTitle(holding: #selector(Q.submitChanges(_:))) == "Row",
              menuTitle(holding: #selector(Q.showStructure(_:))) ?? "")
        let names: [(Selector, String)] = [
            (#selector(Q.runQuery(_:)), "Run Statement"), (#selector(Q.runScript(_:)), "Run All"), (#selector(Q.explainQuery(_:)), "Explain"),
            (#selector(Q.explainAnalyze(_:)), "Explain Analyze"), (#selector(Q.restoreSQLFile(_:)), "Run SQL File…"),
            (#selector(M.showServerSettings(_:)), "Server Variables"), (#selector(M.showServerActivity(_:)), "Processes"),
            (#selector(M.showSecurity(_:)), "Accounts and Roles"), (#selector(M.showErrorLogs(_:)), "Server Logs"),
            (#selector(M.showServerStatus(_:)), "Server Status"), (#selector(Q.addDatabase(_:)), "New Database…"), (#selector(Q.insertDocument(_:)), "Add Row"),
            (#selector(Q.countDocuments(_:)), "Count Rows"), (#selector(Q.clearQuery(_:)), "Clear Filter"),
            (#selector(Q.openSelectedCollection(_:)), "Open Table in New Tab"), (#selector(Q.newConsole(_:)), "New Console"),
        ]
        let misnamed = names.filter { title($0.0) != $0.1 || !shown($0.0) }.map { title($0.0) ?? "\($0.0)" }
        check("mysql window: …names the commands it shares as MySQL does, and shows them", misnamed.isEmpty, misnamed.joined(separator: ", "))
        let foreign: [Selector] = [
            #selector(W.openShell(_:)), #selector(W.openSQL(_:)), #selector(W.addCollection(_:)), #selector(W.addGridFSBucket(_:)),
            #selector(ResultActions.editDocument(_:)), #selector(R.newKey(_:)), #selector(R.toggleCLI(_:)), #selector(R.flushDatabase(_:)),
            #selector(W.manageUsers(_:)), #selector(W.showCurrentOperations(_:)), #selector(R.toggleRawOutput(_:)), #selector(P.openReferencingRows(_:)),
            #selector(W.openAggregationEditor(_:)), #selector(R.switchDatabase(_:)), #selector(S.backUpDatabase(_:)), #selector(S.showAgent(_:)),
            #selector(S.showQueryStore(_:)), #selector(S.showReport(_:)), #selector(S.takeDatabaseOffline(_:)), #selector(S.rebuildIndexes(_:)),
            #selector(S.showAzureSettings(_:)), #selector(S.showDatabaseUsers(_:)),
        ]
        check("mysql window: …hides MongoDB’s, PostgreSQL’s, Redis’s and SQL Server’s own commands", foreign.allSatisfy(hidden),
              foreign.filter { !hidden($0) }.map { title($0) ?? "" }.joined(separator: ", "))
        let unused: [Selector] = [
            #selector(Q.runBatch(_:)), #selector(Q.toggleScriptCommands(_:)), #selector(Q.toggleClientStatistics(_:)), #selector(Q.resetClientStatistics(_:)),
            #selector(Q.toggleActualPlan(_:)), #selector(Q.toggleLiveQueryStatistics(_:)), #selector(Q.newSchema(_:)), #selector(Q.dropSchema(_:)),
        ]
        check("mysql window: …hides the SQL windows’ commands MySQL has no use for (batches, schemas…)", unused.allSatisfy(hidden),
              unused.filter { !hidden($0) }.map { title($0) ?? "" }.joined(separator: ", "))
        let own: [Selector] = [
            #selector(M.showInnoDBStatus(_:)), #selector(M.showTopQueries(_:)), #selector(M.showAuroraCluster(_:)), #selector(M.failOverAuroraCluster(_:)),
            #selector(M.rebootAuroraInstance(_:)), #selector(M.analyzeTables(_:)), #selector(M.optimizeTables(_:)), #selector(M.checkTables(_:)),
            #selector(M.useDatabase(_:)), #selector(M.showPrivileges(_:)), #selector(M.showTableHealth(_:)), #selector(M.showDatabaseProperties(_:)),
            #selector(M.showServerLocks(_:)), #selector(Q.toggleInspector(_:)), #selector(Q.generateScripts(_:)), #selector(Q.scriptAs(_:)),
            #selector(Q.newObject(_:)), #selector(Q.submitChanges(_:)), #selector(Q.openRowsReferencing(_:)), #selector(ResultActions.copyValue(_:)),
        ]
        check("mysql window: …shows its own commands, and the SQL windows’ shared ones", own.allSatisfy(shown),
              own.filter { !shown($0) }.map { title($0) ?? "\($0)" }.joined(separator: ", "))
        let submenus = [("Use Database shown", submenuItem("Use Database")?.isHidden == false),
                        ("Database Tasks hidden", submenuItem("Database Tasks")?.isHidden == true), ("Reports hidden", submenuItem("Reports")?.isHidden == true),
                        ("Script As shown", submenuItem("Script As")?.isHidden == false), ("New Object shown", submenuItem("New Object")?.isHidden == false),
                        ("Switch Database hidden", submenuItem("Switch Database")?.isHidden == true), ("Format hidden", submenuItem("Format")?.isHidden == true)]
            .filter { !$0.1 }.map(\.0)
        check("mysql window: …and its submenus", submenus.isEmpty, submenus.joined(separator: ", "))

        for kind in [DatabaseKind.mongoDB, .postgreSQL, .redis, .sqlServer] {
            MenuBuilder.follow(kind)
            let mySQLOnly: [Selector] = [#selector(M.showInnoDBStatus(_:)), #selector(M.showTopQueries(_:)), #selector(M.showAuroraCluster(_:)),
                                         #selector(M.failOverAuroraCluster(_:)), #selector(M.analyzeTables(_:)), #selector(M.checkTables(_:))]
            let leaks = mySQLOnly.filter { !hidden($0) }.map { title($0) ?? "" } + (submenuItem("Use Database")?.isHidden == true ? [] : ["Use Database"])
            check("mysql window: a \(kind.displayName) window’s menu bar hides MySQL’s commands", leaks.isEmpty, leaks.joined(separator: ", "))
        }
        MenuBuilder.follow(.sqlServer)
        check("mysql window: what MySQL has no use for still shows in SQL Server windows",
              shown(#selector(Q.runBatch(_:))) && shown(#selector(Q.toggleScriptCommands(_:))) && shown(#selector(Q.newSchema(_:))) && shown(#selector(Q.toggleActualPlan(_:))))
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
        check("mysql window: with five kinds of window, no two menu items share a key equivalent", duplicates.isEmpty, duplicates.joined(separator: ", "))
    }

    /// Keyboard Shortcuts lists every shortcut a MySQL window's menus have.
    private static func checkMySQLShortcuts() {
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
        let mySQLItems = (NSApp.mainMenu.map(items) ?? []).filter { item in
            guard let action = item.action, !item.keyEquivalent.isEmpty else { return false }
            return MenuBuilder.owners(of: action).contains(.mySQL)
        }
        let missing = mySQLItems.filter { !listed.contains(shortcut($0)) }.map { "\($0.title) \(shortcut($0))" }
        check("mysql window: Keyboard Shortcuts lists every shortcut a MySQL window’s menus have", !mySQLItems.isEmpty && missing.isEmpty,
              missing.joined(separator: ", "))
        check("mysql window: Keyboard Shortcuts has groups for MySQL windows, consoles and tables",
              ["MySQL windows", "MySQL consoles", "MySQL tables"].allSatisfy { name in
                  KeyboardShortcutsSheet.groups.contains { $0.0 == name }
              })
    }

    /// Pasted strings and links go to the editor for their kind: `mysql://` and `jdbc:mysql://` links and `Server=…;Port=…`
    /// settings to MySQL's, Amazon RDS endpoints (and strings to them) to Amazon Aurora MySQL's; SQL Server's
    /// `Server=` strings, PostgreSQL's and the other kinds' still go to theirs.
    private static func checkMySQLLinks(app: AppModel) {
        let mySQLStrings = ["mysql://admin@db.pugshop.example:3306/pugshop", "jdbc:mysql://db.pugshop.example:3306/pugshop",
                            "MySQL://127.0.0.1:13394", "Server=db.pugshop.example;Port=3306;Database=pugshop;Uid=pug",
                            "Server=127.0.0.1;Port=13394;SslMode=Required;Database=pugshop"]
        let auroraStrings = ["mysql://admin@puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com:3306/pugshop",
                             "jdbc:mysql://puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com/pugshop",
                             "Server=puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com;Port=3306;Database=pugshop",
                             "puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com",
                             "puggledb-test-instance-1.c0ffee123abc.eu-west-1.rds.amazonaws.com:3306"]
        let strings: [(String, DatabaseKind?)] = mySQLStrings.map { ($0, .mySQL) } + auroraStrings.map { ($0, .auroraMySQL) } + [
            ("sqlserver://pug@db.pugshop.example:1433/pugshop", .sqlServer),
            ("Server=tcp:db.pugshop.example,1433;Database=pugshop;User Id=pug;Encrypt=True", .sqlServer),
            // SQL Server's port, or its own keywords, say a Server=…;Port=… string is SQL Server's.
            ("Server=db.pugshop.example;Port=1433;Database=pugshop;User Id=sa", .sqlServer),
            ("Server=db.pugshop.example;Port=14330;Database=pugshop;Encrypt=True", .sqlServer),
            ("Server=db.pugshop.example;Port=14330;Database=pugshop;TrustServerCertificate=True", .sqlServer),
            // Settings that name the host and user as PostgreSQL's do are MySQL's on its port.
            ("Host=db.pugshop.example;Port=3306;Database=pugshop;Username=pug", .mySQL),
            ("host=db.pugshop.example dbname=pugshop", .postgreSQL), ("redis://cache.pugshop.example:6379/0", .redis),
            ("mongodb://db.pugshop.example/shop", .mongoDB), ("db.pugshop.example", nil),
        ]
        let wrong = strings.filter { ConnectionManagerState.kind(ofConnectionString: $0.0) != $0.1 }
            .map { "\($0.0) → \(ConnectionManagerState.kind(ofConnectionString: $0.0).map(\.rawValue) ?? "nothing")" }
        // PostgreSQL's port in a Host=…;Port=… string, its settings on a port of its own, and another kind's RDS instance by
        // its port, aren't MySQL's.
        let claimed = ["Host=db.pugshop.example;Port=5432;Database=pugshop;Username=pug", "Host=db.pugshop.example;Port=5433;Database=pugshop;Username=pug",
                       "pugshop.c0ffee123abc.us-east-1.rds.amazonaws.com:5432",
                       "pugshop.c0ffee123abc.us-east-1.rds.amazonaws.com:1433"]
            .filter { ConnectionManagerState.kind(ofConnectionString: $0)?.windowKind == .mySQL }
        check("mysql window: MySQL strings are MySQL’s to paste, Amazon RDS endpoints and strings to them Aurora’s, and the other kinds’ theirs",
              wrong.isEmpty && claimed.isEmpty && mySQLStrings.allSatisfy(MySQLConnectionDraft.looksLikeConnectionString),
              (wrong + claimed).joined(separator: " | "))
        let jdbc = "jdbc:mysql://db.pugshop.example:3307/pugshop?user=pug"
        let mySQL = try? MySQLConnectionDraft(parsing: jdbc, kind: .mySQL, library: app.library)
        let aurora = try? MySQLConnectionDraft(parsing: jdbc, kind: .auroraMySQL, library: app.library)
        check("mysql window: a jdbc:mysql:// link fills either editor as its mysql:// link would, with AWS settings only for Aurora",
              [mySQL, aurora].allSatisfy { $0?.profile.host == "db.pugshop.example" && $0?.port == "3307" && $0?.profile.database == "pugshop" && $0?.user == "pug" }
                  && mySQL?.profile.kind == .mySQL && mySQL?.profile.aws == nil && mySQL?.profile.tlsMode == .preferred
                  && mySQL?.profile.certificateAuthorities == .system && aurora?.profile.kind == .auroraMySQL && aurora?.profile.aws != nil,
              [mySQL, aurora].map { $0.map { "\($0.profile.kind.rawValue) \($0.profile.host):\($0.port)/\($0.profile.database)" } ?? "not read" }
                .joined(separator: " | "))
        // An Aurora connection made or changed from a string keeps Aurora's TLS where the string says nothing: Verify
        // Identity unless it has an ssl-mode, and Amazon RDS's authorities, which no string names.
        let endpoint = "puggledb-test.cluster-c0ffee123abc.eu-west-1.rds.amazonaws.com"
        let drafts = ["mysql://admin@\(endpoint)/pugshop?ssl-mode=VERIFY_IDENTITY", "mysql://admin@\(endpoint)/pugshop",
                      "jdbc:mysql://\(endpoint):3306/pugshop?user=admin", "mysql://admin@\(endpoint)/pugshop?ssl-mode=REQUIRED"]
            .map { try? MySQLConnectionDraft(parsing: $0, kind: .auroraMySQL, library: app.library) }
        var changed = MySQLConnectionDraft(kind: .auroraMySQL)
        try? changed.apply(connectionString: "mysql://admin@\(endpoint)/pugshop")
        let auroraTLS = (drafts + [changed]).map { $0.map { "\($0.profile.tlsMode.sslModeName) \($0.profile.certificateAuthorities.displayName) \($0.profile.aws?.region ?? "no AWS")" } ?? "not read" }
        check("mysql window: an Aurora connection made or changed from a string keeps Aurora’s TLS: Verify Identity unless the string has an ssl-mode, against Amazon RDS’s authorities",
              auroraTLS == ["VERIFY_IDENTITY Amazon RDS eu-west-1", "VERIFY_IDENTITY Amazon RDS eu-west-1", "VERIFY_IDENTITY Amazon RDS eu-west-1",
                            "REQUIRED Amazon RDS eu-west-1", "VERIFY_IDENTITY Amazon RDS eu-west-1"],
              auroraTLS.joined(separator: " | "))
        // The paste page fills in a MySQL string from the clipboard on either MySQL tile, since each takes the other's.
        let clipboard = privatePasteboard()
        func filled(from text: String) -> [String] {
            clipboard.clearContents()
            clipboard.setString(text, forType: .string)
            return [DatabaseKind.mySQL, .auroraMySQL, .redis].map { ConnectionManagerState.clipboardString(for: $0, on: clipboard) ?? "nothing" }
        }
        let auroraLink = "mysql://admin@puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com/pugshop"
        let mySQLLink = "mysql://pug@db.pugshop.example/pugshop", redisLink = "redis://cache.pugshop.example:6379/0"
        let fills = [filled(from: auroraLink), filled(from: mySQLLink), filled(from: redisLink)]
        clipboard.releaseGlobally()
        check("mysql window: the paste page fills in a MySQL string from the clipboard on either MySQL tile, and another kind’s only on its own tile",
              fills == [[auroraLink, auroraLink, "nothing"], [mySQLLink, mySQLLink, "nothing"], ["nothing", "nothing", redisLink]],
              fills.map { $0.joined(separator: ", ") }.joined(separator: " | "))
        let parts = MySQLConnectionDraft.hostAndPort("puggledb.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com:3307")
        check("mysql window: an endpoint with its port splits in two, and an IPv6 address keeps its colons",
              parts.host == "puggledb.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com" && parts.port == "3307"
                  && MySQLConnectionDraft.hostAndPort("::1").host == "::1" && MySQLConnectionDraft.hostAndPort("[::1]:3306") == ("::1", "3306"))
        let urlTypes = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? []
        let schemes = Set(urlTypes.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] })
        check("mysql window: PuggleDB opens mysql:// links, as its URL types say",
              AppDelegate.connectionSchemes.contains("mysql") && schemes.contains("mysql") && schemes == AppDelegate.connectionSchemes,
              schemes.sorted().joined(separator: ", "))
    }

    /// The Connection Manager's Amazon Aurora MySQL pages, and the Aurora editor's checks, Choose Cluster… (on made-up
    /// clusters), saving, editing and Test Connection (through the made-up connector).
    private static func checkMySQLEditor(app: AppModel, over window: NSWindow) async {
        // The tile's pages: a string or by hand.
        ConnectionManager.show(app: app, over: window, startingWith: .newConnection)
        _ = await waitFor { window.attachedSheet != nil }

        // Copy URI and Copy Connection String: the saved Aurora connection's mysql:// link, never its password ("pug").
        if let saved = app.library.connections.first(where: { $0.kind == .auroraMySQL && $0.displayName == "Self-Test Aurora" }), let manager = ConnectionManager.shownState {
            let clipboard = privatePasteboard()
            manager.selection = [saved.id]
            manager.copyConnectionStrings(to: clipboard)
            manager.selection = []
            let copied = clipboard.string(forType: .string) ?? ""
            clipboard.releaseGlobally()
            let read = try? MySQLConnectionString.parse(copied)
            check("mysql window: Copy Connection String writes an Aurora connection’s mysql:// link, never its password",
                  copied.hasPrefix("mysql://admin@puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com") && read?.password == nil
                      && read?.profile.host == "puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com", copied)
        } else {
            check("mysql window: Copy Connection String writes an Aurora connection’s mysql:// link, never its password", false, "no saved Aurora connection")
        }
        let state = ConnectionManager.shownState
        state?.choosePasteOrManual(.auroraMySQL)
        var asksForString = false
        if case .pasteOrManual(.auroraMySQL)? = state?.page { asksForString = true }
        state?.usesPastedString = false
        state?.continueFromPaste(.auroraMySQL)
        var editorKind: DatabaseKind?
        if case .mySQLEditor(let editor)? = state?.page { editorKind = editor.draft.profile.kind }
        check("mysql window: Amazon Aurora MySQL asks for a connection string, or opens its editor to set it up by hand",
              asksForString && editorKind == .auroraMySQL, "\(String(describing: editorKind))")
        state?.choosePasteOrManual(.auroraMySQL)
        state?.usesPastedString = true
        state?.pastedString = "puggledb-test.cluster-c0ffee123abc.us-west-2.rds.amazonaws.com:3307"
        state?.continueFromPaste(.auroraMySQL)
        var pasted: MySQLConnectionEditorState?
        if case .mySQLEditor(let editor)? = state?.page { pasted = editor }
        check("mysql window: a pasted Aurora endpoint fills in the host, the port and the region",
              pasted?.draft.profile.host == "puggledb-test.cluster-c0ffee123abc.us-west-2.rds.amazonaws.com" && pasted?.draft.port == "3307"
                  && pasted?.draft.profile.aws?.region == "us-west-2" && pasted?.draft.profile.name.isEmpty == false)
        if let pasted {
            let host = pasted.draft.profile.host
            pasted.draft.profile.host = "mysql://admin@db.pugshop.example"
            let refusal = pasted.validate() ?? ""
            pasted.draft.profile.host = host
            check("mysql window: a connection string typed as the host points to the Cluster tab’s Paste or Copy… button", refusal.contains("use Paste or Copy… on the Cluster tab"), refusal)
        }
        state?.choosePasteOrManual(.auroraMySQL)
        state?.pastedString = "mysql://admin@puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com:3307/pugshop"
        state?.continueFromPaste(.auroraMySQL)
        var linked: MySQLConnectionEditorState?
        if case .mySQLEditor(let editor)? = state?.page { linked = editor }
        check("mysql window: a pasted mysql:// link to an Aurora endpoint opens the Aurora editor, read",
              linked?.draft.profile.kind == .auroraMySQL && linked?.draft.profile.host == "puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com"
                  && linked?.draft.port == "3307" && linked?.draft.profile.aws?.region == "us-east-1",
              linked?.problem ?? linked?.draft.profile.host ?? "no editor")
        state?.choosePasteOrManual(.auroraMySQL)
        state?.pastedString = "redis://cache.pugshop.example:6379/0"
        state?.continueFromPaste(.auroraMySQL)
        let redisRefusal = state?.pasteProblem ?? ""
        check("mysql window: another kind’s string pasted for Aurora says which kind it is",
              redisRefusal == "That’s a Redis connection string. To use it, go Back and choose Redis.", redisRefusal)
        // Aurora's tile takes MySQL's strings, and its page and its refusal name them all.
        var auroraTakes: [String] = []
        for text in ["jdbc:mysql://db.pugshop.example:3307/pugshop", "Server=db.pugshop.example;Port=3307;Database=pugshop;Uid=pug", "not a connection string"] {
            state?.choosePasteOrManual(.auroraMySQL)
            state?.pastedString = text
            state?.continueFromPaste(.auroraMySQL)
            if case .mySQLEditor(let editor)? = state?.page {
                auroraTakes.append("\(editor.draft.profile.kind.rawValue) \(editor.draft.profile.host):\(editor.draft.port)")
            } else {
                auroraTakes.append(state?.pasteProblem ?? "nothing")
            }
        }
        let auroraForms = ConnectionManagerState.pasteForms(for: .auroraMySQL)
        check("mysql window: Aurora’s paste page takes jdbc:mysql:// links and Server=… settings, and its words and its refusal name them",
              auroraTakes == ["auroramysql db.pugshop.example:3307", "auroramysql db.pugshop.example:3307",
                              "That isn’t an Amazon Aurora MySQL connection string: it’s a mysql:// or jdbc:mysql:// link, Server=… settings, "
                                + "or an endpoint’s host name ending in .rds.amazonaws.com."]
                  && auroraForms.contains("jdbc:mysql://") && auroraForms.contains("Server=… settings") && auroraForms.contains("host name"),
              (auroraTakes + [auroraForms]).joined(separator: " | "))
        state?.choosePasteOrManual(.auroraMySQL)
        state?.pastedString = "mysql://admin@db.pugshop.example:3307/pugshop"
        state?.continueFromPaste(.auroraMySQL)
        var ownName: MySQLConnectionEditorState?
        if case .mySQLEditor(let editor)? = state?.page { ownName = editor }
        check("mysql window: a MySQL string pasted for Aurora makes an Aurora connection to its host: a cluster behind a name of its own",
              ownName?.draft.profile.kind == .auroraMySQL && ownName?.draft.profile.host == "db.pugshop.example" && ownName?.draft.port == "3307"
                  && ownName?.draft.profile.aws != nil,
              ownName.map { "\($0.draft.profile.kind.rawValue) \($0.draft.profile.host)" } ?? (state?.pasteProblem ?? "no editor"))
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }

        // What the editor asks for.
        let editor = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(), isNew: true, environment: [:])
        editor.draft.profile.name = "Self-Test Aurora Editor"
        let noHost = editor.validate()
        editor.draft.typeHost("puggledb-test.cluster-c0ffee123abc.eu-west-1.rds.amazonaws.com:3306")
        let typed = (editor.draft.profile.host, editor.draft.port, editor.draft.profile.aws?.region)
        editor.draft.port = "99999"
        let badPort = editor.validate()
        editor.draft.port = ""
        let noUser = editor.validate()
        editor.draft.signIn = .awsIAM
        let noIAMUser = editor.validate()
        editor.draft.iamUser = "jane_iam"
        editor.draft.profile.tlsMode = .preferred
        let iamWithoutTLS = editor.validation(connecting: false)
        editor.draft.profile.tlsMode = .verifyIdentity
        let noKeys = editor.validation(connecting: true)
        editor.draft.signIn = .secretsManager
        let noSecret = editor.validate()
        editor.draft.signIn = .password
        editor.draft.user = "admin"
        editor.draft.password = "pug"
        editor.region.wrappedValue = "nowhere"
        let badRegion = editor.validate()
        editor.region.wrappedValue = "eu-west-1"
        check("mysql window: the Aurora editor asks for a host, a port it can use, the sign-in’s account, TLS for IAM, a region, and AWS keys to sign in with IAM",
              noHost == "Type the endpoint’s host name, or choose the cluster with Choose Cluster…."
                  && typed == ("puggledb-test.cluster-c0ffee123abc.eu-west-1.rds.amazonaws.com", "3306", "eu-west-1")
                  && badPort?.hasPrefix("The port is a number") == true && noUser == "Type the MySQL user name."
                  && noIAMUser?.hasPrefix("Type the database user that signs in with IAM") == true && iamWithoutTLS?.tab == .tls
                  && noKeys?.tab == .cluster && noKeys?.message.contains("access key ID") == true && noSecret == "Type the secret’s name or ARN."
                  && badRegion?.contains("isn’t an AWS region") == true && editor.validate() == nil,
              [noHost, badPort, noUser, noIAMUser, iamWithoutTLS?.message, noKeys?.message, noSecret, badRegion, editor.validate()]
                .map { $0 ?? "none" }.joined(separator: " | "))
        let withEnvironment = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(), isNew: true,
                                                         environment: ["AWS_ACCESS_KEY_ID": "AKIAEXAMPLE", "AWS_SECRET_ACCESS_KEY": "example"])
        check("mysql window: the AWS_* variables are offered only when PuggleDB was opened with them", !editor.offersEnvironmentKeys && withEnvironment.offersEnvironmentKeys)

        // Choose Cluster…
        editor.chooseCluster()
        editor.clusterChooser?.load()
        var refused = ""
        if case .failed(let message)? = editor.clusterChooser?.state { refused = message }
        check("mysql window: Choose Cluster… without AWS keys says what’s missing, and asks AWS nothing", refused.contains("access key ID"), refused)
        editor.finishChoosingCluster(nil)
        editor.draft.accessKeyID = SampleAurora.accessKeyID
        editor.draft.awsSecretAccessKey = SampleAurora.secretAccessKey
        editor.clusterLoader = SampleAurora.loader
        editor.chooseCluster()
        guard let chooser = editor.clusterChooser else {
            check("mysql window: Choose Cluster… opens", false)
            return
        }
        chooser.load()
        _ = await waitFor { chooser.state == .loaded }
        check("mysql window: Choose Cluster… lists the region’s clusters with their version, capacity and IAM sign-in",
              chooser.clusters.map(\.identifier) == ["puggledb-test", "puggledb-test-84"] && chooser.selectedClusterID == "puggledb-test"
                  && AuroraClusterChooserModel.capacity(of: chooser.clusters[0]) == "0–2 ACU; pauses after 5 minutes"
                  && AuroraClusterChooserModel.capacity(of: chooser.clusters[1]) == "db.r7g.large"
                  && AuroraClusterChooserModel.version(of: chooser.clusters[1]) == "Aurora MySQL 8.4.12" && chooser.region.code == "eu-west-1",
              "\(chooser.state) \(chooser.clusters.map(\.identifier))")
        let rows = chooser.clusters.first.map { AuroraClusterChooserModel.endpoints(of: $0) } ?? []
        check("mysql window: a cluster’s endpoints are its writer, its readers, its custom endpoints and its instances",
              rows.map(\.choice) == [.writer, .reader, .custom(name: "puggledb-analytics"), .instance(id: "puggledb-test-instance-1"),
                                     .instance(id: "puggledb-test-instance-2")], rows.map(\.title).joined(separator: ", "))
        chooser.endpoint = .reader
        if let cluster = chooser.selectedCluster { editor.finishChoosingCluster((cluster, chooser.endpoint)) }
        check("mysql window: choosing the cluster’s reader endpoint fills in the host, the cluster, the endpoint, its region and its managed secret",
              editor.clusterChooser == nil && editor.draft.profile.host == "puggledb-test.cluster-ro-c0ffee123abc.us-east-1.rds.amazonaws.com"
                  && editor.draft.profile.aws?.clusterIdentifier == "puggledb-test" && editor.draft.profile.aws?.endpoint == .reader
                  && editor.draft.profile.aws?.region == "us-east-1" && editor.draft.managedSecretARN?.hasPrefix("arn:aws:secretsmanager:") == true
                  && editor.draft.user == "admin" && editor.draft.port.isEmpty, editor.draft.profile.host)
        editor.draft.chooseSignIn(.secretsManager)
        check("mysql window: choosing AWS Secrets Manager starts with the cluster’s managed secret, and the AWS keys read it",
              editor.draft.signIn == .secretsManager && editor.draft.secretID == editor.draft.managedSecretARN && editor.validation(connecting: true) == nil,
              editor.validation(connecting: true)?.message ?? "")
        editor.draft.secretID = "pugshop/admin"
        editor.useManagedSecret()
        check("mysql window: Use the Cluster’s Secret puts the managed secret back", editor.draft.secretID == editor.draft.managedSecretARN)
        editor.draft.chooseSignIn(.password)
        editor.draft.typeHost("puggledb-test-instance-2.c0ffee123abc.us-east-1.rds.amazonaws.com")
        check("mysql window: typing another of the chosen cluster’s endpoints makes it the endpoint, and a host of its own is the host as typed",
              editor.draft.profile.aws?.endpoint == .instance(id: "puggledb-test-instance-2")
                  && { () -> Bool in
                      var copy = editor.draft
                      copy.typeHost("db.pugshop.example")
                      return copy.profile.aws?.endpoint == .manual
                  }())

        // Saving and editing.
        guard let saved = await editor.save() else {
            check("mysql window: a new Aurora connection is saved", false, editor.problem ?? "")
            return
        }
        let secrets = try? await app.library.secrets(for: saved.id)
        check("mysql window: a new Aurora connection is saved with its endpoint, cluster and sign-in, its password and AWS secret key in the secret store",
              saved.kind == .auroraMySQL && saved.mySQL?.host == "puggledb-test-instance-2.c0ffee123abc.us-east-1.rds.amazonaws.com"
                  && saved.mySQL?.authentication == .password(user: "admin") && saved.mySQL?.aws?.credentials == .accessKey(accessKeyID: SampleAurora.accessKeyID)
                  && saved.mySQL?.aws?.clusterIdentifier == "puggledb-test" && secrets?.password == "pug"
                  && secrets?.awsSecretAccessKey == SampleAurora.secretAccessKey && secrets?.awsSessionToken == nil)
        ConnectionManager.show(app: app, over: window, startingWith: .edit(saved.id))
        _ = await waitFor { window.attachedSheet != nil }
        var edited: MySQLConnectionEditorState?
        if case .mySQLEditor(let editor)? = ConnectionManager.shownState?.page { edited = editor }
        _ = await waitFor { edited?.draft.password == "pug" }
        check("mysql window: editing an Aurora connection opens its editor, with its password and AWS keys",
              edited?.draft.user == "admin" && edited?.draft.password == "pug" && edited?.draft.accessKeyID == SampleAurora.accessKeyID
                  && edited?.draft.awsSecretAccessKey == SampleAurora.secretAccessKey && edited?.hasChanges == false)
        edited?.test()
        _ = await waitFor(10) { edited?.isTesting == false }
        check("mysql window: Test Connection goes through the app’s connector for Amazon Aurora MySQL",
              edited?.testFailure?.contains("can’t be reached") == true, edited?.testFailure ?? "")
        edited?.showsTest = false
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }
        await app.library.delete([saved.id])
        await checkMySQLPlainEditor(app: app, over: window)
    }

    /// The Connection Manager's MySQL pages and the MySQL editor: the tile's paste and by-hand pages, a pasted string's
    /// settings (its password kept for the keychain, never in the string the settings make), what the editor asks for, no
    /// AWS settings ever, saving, Copy Connection String, editing, duplicating, Test Connection (through the made-up
    /// connector), and `mysql://` links opening the editor for their kind.
    private static func checkMySQLPlainEditor(app: AppModel, over window: NSWindow) async {
        ConnectionManager.show(app: app, over: window, startingWith: .newConnection)
        _ = await waitFor { window.attachedSheet != nil }
        let state = ConnectionManager.shownState
        func page() -> MySQLConnectionEditorState? {
            if case .mySQLEditor(let editor)? = state?.page { editor } else { nil }
        }
        state?.choosePasteOrManual(.mySQL)
        var asksForString = false
        if case .pasteOrManual(.mySQL)? = state?.page { asksForString = true }
        state?.usesPastedString = false
        state?.continueFromPaste(.mySQL)
        let byHand = page()
        check("mysql window: MySQL asks for a connection string, or opens its own editor: Server, Authentication, TLS, SSH, Proxy and Advanced",
              asksForString && byHand?.draft.profile.kind == .mySQL && byHand?.tab == .server
                  && byHand?.tabs == [.server, .authentication, .tls, .ssh, .proxy, .advanced],
              byHand.map { "\($0.draft.profile.kind.rawValue): \($0.tabs.map(\.rawValue))" } ?? "no editor")
        check("mysql window: a new MySQL connection uses TLS when the server offers it, trusts the Mac’s authorities, and has no AWS settings",
              byHand?.draft.profile.tlsMode == .preferred && byHand?.draft.profile.certificateAuthorities == .system && byHand?.draft.profile.aws == nil)

        state?.choosePasteOrManual(.mySQL)
        state?.usesPastedString = true
        state?.pastedString = "mysql://pug:Pug%20Secret@db.pugshop.example:3307/pugshop?ssl-mode=VERIFY_CA&connect-timeout=12"
        state?.continueFromPaste(.mySQL)
        let pasted = page()
        check("mysql window: a pasted mysql:// string fills in the MySQL editor, its password kept for the keychain and never in the string it makes",
              pasted?.draft.profile.kind == .mySQL && pasted?.draft.profile.host == "db.pugshop.example" && pasted?.draft.port == "3307"
                  && pasted?.draft.profile.database == "pugshop" && pasted?.draft.user == "pug" && pasted?.draft.profile.tlsMode == .verifyCA
                  && pasted?.draft.profile.connectTimeoutSeconds == 12 && pasted?.draft.password == "Pug Secret" && pasted?.draft.profile.aws == nil
                  && pasted?.draft.connectionString.contains("Secret") == false && pasted?.draft.profile.name == "db.pugshop.example:3307/pugshop",
              pasted.map { $0.problem ?? $0.draft.connectionString } ?? "no editor")
        state?.choosePasteOrManual(.mySQL)
        state?.pastedString = "pugshop.c0ffee123abc.us-east-1.rds.amazonaws.com:3306"
        state?.continueFromPaste(.mySQL)
        let rdsInstance = page()
        check("mysql window: an Amazon RDS endpoint pasted for MySQL makes a MySQL connection to it, with no AWS settings",
              rdsInstance?.draft.profile.kind == .mySQL && rdsInstance?.draft.profile.host == "pugshop.c0ffee123abc.us-east-1.rds.amazonaws.com"
                  && rdsInstance?.draft.port == "3306" && rdsInstance?.draft.profile.aws == nil && rdsInstance?.draft.profile.name.isEmpty == false,
              rdsInstance.map { "\($0.draft.profile.kind.rawValue) \($0.draft.profile.host):\($0.draft.port)" } ?? (state?.pasteProblem ?? "no editor"))
        state?.choosePasteOrManual(.mySQL)
        state?.pastedString = "mysql://admin@puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com/pugshop"
        state?.continueFromPaste(.mySQL)
        let auroraOnMySQL = page()
        check("mysql window: a string to an Aurora endpoint pasted for MySQL makes a MySQL connection, as the tile chosen says",
              auroraOnMySQL?.draft.profile.kind == .mySQL && auroraOnMySQL?.draft.profile.aws == nil
                  && auroraOnMySQL?.draft.profile.host == "puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com")
        var refusals: [String] = []
        for text in ["Server=tcp:db.pugshop.example,1433;Database=pugshop;Encrypt=True", "not a connection string"] {
            state?.choosePasteOrManual(.mySQL)
            state?.pastedString = text
            state?.continueFromPaste(.mySQL)
            refusals.append(state?.pasteProblem ?? "")
        }
        check("mysql window: a string of another kind pasted for MySQL says which kind it is, and one of no kind what MySQL’s look like",
              refusals == ["That’s a Microsoft SQL Server connection string. To use it, go Back and choose Microsoft SQL Server.",
                           "That isn’t a MySQL connection string: it starts with mysql:// or jdbc:mysql://, or has Server=… settings."],
              refusals.joined(separator: " | "))
        state?.choosePasteOrManual(.mySQL)
        state?.pastedString = "mysql://root@db1.pugshop.example,db2.pugshop.example/pugshop"
        state?.continueFromPaste(.mySQL)
        let severalHosts = page()?.problem ?? state?.pasteProblem ?? ""
        check("mysql window: a string with several hosts says PuggleDB connects to one server, without Aurora’s advice for MySQL’s servers",
              severalHosts.contains("connects to one server") && !severalHosts.contains("Aurora"), severalHosts)
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }

        // What the editor asks for: no region, keys or IAM ever.
        let editor = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(kind: .mySQL), isNew: true, environment: [:])
        editor.draft.profile.name = "Self-Test MySQL"
        let startsWith = editor.draft.profile.host
        editor.draft.profile.host = ""
        let noHost = editor.validation(connecting: false)
        editor.draft.profile.host = "mysql://admin@db.pugshop.example"
        let typedString = editor.validate()
        editor.draft.profile.host = "db.pugshop.example"
        editor.draft.port = "70000"
        let badPort = editor.validation(connecting: false)
        editor.draft.port = "3307"
        let noUser = editor.validation(connecting: false)
        editor.draft.user = "admin"
        editor.draft.password = "pug"
        editor.draft.parameters = [ParameterRow(key: "host", value: "elsewhere")]
        let duplicateHost = editor.validate()
        editor.draft.parameters = []
        check("mysql window: a new MySQL connection starts with localhost, and the editor asks for a host, a port it can use and the account, on its Server and Authentication tabs, and nothing of AWS’s to connect",
              startsWith == "localhost" && noHost?.message == "Type the server’s host name or IP address." && noHost?.tab == .server
                  && typedString?.contains("use Paste or Copy… on the Server tab") == true && badPort?.tab == .server
                  && noUser?.message == "Type the MySQL user name." && noUser?.tab == .authentication
                  && duplicateHost == "host has a setting of its own, on the Server tab: set it there instead." && editor.validation(connecting: true) == nil,
              [noHost?.message, typedString, badPort?.message, noUser?.message, duplicateHost, editor.validation(connecting: true)?.message]
                .map { $0 ?? "none" }.joined(separator: " | "))
        // Paste or Copy…: what a string doesn't set stays, and what it does is read, as New Connection reads it.
        var applied = MySQLConnectionDraft(kind: .mySQL)
        applied.profile.sessionTimeZone = "+00:00"
        applied.profile.sqlMode = "ANSI"
        applied.profile.initStatements = "SET @pug = 1"
        applied.profile.connectTimeoutSeconds = 12
        applied.user = "admin"
        try? applied.apply(connectionString: "mysql://root@db.pugshop.example:3306/pugshop?local-infile=false&application-name=Pug%20Shop&default-command-timeout=45")
        let kept = applied.profile.sessionTimeZone == "+00:00" && applied.profile.sqlMode == "ANSI" && applied.profile.initStatements == "SET @pug = 1"
            && applied.profile.connectTimeoutSeconds == 12 && applied.profile.tlsMode == .preferred
        let read = !applied.profile.allowsLocalFiles && applied.profile.applicationName == "Pug Shop" && applied.profile.commandTimeoutSeconds == 45
            && applied.profile.host == "db.pugshop.example" && applied.port.isEmpty && applied.profile.database == "pugshop" && applied.user == "root"
        var again = applied
        try? again.apply(connectionString: applied.connectionString)
        check("mysql window: Paste or Copy… keeps what a string doesn’t set (the time zone, SQL mode, statements, connect timeout), reads what it does (local files, the application name, the command timeout), and its own string changes nothing",
              kept && read && again.makeProfile() == applied.makeProfile(),
              "\(applied.profile.sessionTimeZone ?? "no time zone"), \(applied.profile.sqlMode ?? "no SQL mode"), local files \(applied.profile.allowsLocalFiles), "
                + "\(applied.profile.applicationName), \(applied.profile.commandTimeoutSeconds.map(String.init) ?? "no command timeout"), \(applied.user)")
        // A string's time zone, SQL mode and statements run on connecting go to their own fields, so the connection
        // saves, and Copy… writes them back.
        let sessionString = "mysql://root@db.pugshop.example/pugshop?time-zone=%2B00%3A00&sql-mode=ANSI&init-command=SET%20%40pug%20%3D%201"
        let session = try? MySQLConnectionDraft(parsing: sessionString, kind: .mySQL, library: app.library)
        let sessionEditor = session.map { MySQLConnectionEditorState(app: app, draft: $0, isNew: true, environment: [:]) }
        let copiedBack = session?.connectionString ?? ""
        // The SQL and sql_mode a string brings are looked at first (SelfTest+MySQLConnect.swift).
        sessionEditor?.keepStringSettings()
        check("mysql window: a string’s time-zone, sql-mode and init-command fill the Advanced tab’s own fields, so the connection saves, and Copy… writes them back",
              session?.profile.sessionTimeZone == "+00:00" && session?.profile.sqlMode == "ANSI" && session?.profile.initStatements == "SET @pug = 1"
                  && session?.parameters.isEmpty == true && sessionEditor?.validate() == nil && copiedBack.contains("time-zone=%2B00%3A00")
                  && copiedBack.contains("sql-mode=ANSI") && copiedBack.contains("init-command=SET"),
              sessionEditor?.validate() ?? copiedBack)
        editor.draft.profile.tlsMode = .verifyCA
        guard let saved = await editor.save() else {
            check("mysql window: a new MySQL connection is saved", false, editor.problem ?? "")
            return
        }
        let secrets = try? await app.library.secrets(for: saved.id)
        check("mysql window: a new MySQL connection is saved with its host, port and account, its password in the secret store, and no AWS settings or keys",
              saved.kind == .mySQL && saved.mySQL?.host == "db.pugshop.example" && saved.mySQL?.port == 3307
                  && saved.mySQL?.authentication == .password(user: "admin") && saved.mySQL?.aws == nil && secrets?.password == "pug"
                  && secrets?.awsSecretAccessKey == nil && secrets?.awsSessionToken == nil)
        var stray = editor.draft
        stray.profile.aws = MySQLAWSSettings(region: "us-east-1")
        stray.signIn = .awsIAM
        stray.accessKeyID = SampleAurora.accessKeyID
        stray.awsSecretAccessKey = SampleAurora.secretAccessKey
        check("mysql window: a MySQL connection never gets AWS settings, keys or sign-ins, whatever its settings held",
              stray.makeProfile().aws == nil && stray.makeProfile().authentication == .password(user: "admin") && stray.secrets.awsSecretAccessKey == nil
                  && stray.secrets.password == "pug")

        // Copy Connection String: the mysql:// link, never the password.
        ConnectionManager.show(app: app, over: window)
        _ = await waitFor { window.attachedSheet != nil }
        let clipboard = privatePasteboard()
        if let manager = ConnectionManager.shownState {
            manager.selection = [saved.id]
            manager.copyConnectionStrings(to: clipboard)
            manager.selection = []
        }
        let copied = clipboard.string(forType: .string) ?? ""
        clipboard.releaseGlobally()
        check("mysql window: Copy Connection String writes a MySQL connection’s mysql:// link, never its password",
              copied == "mysql://admin@db.pugshop.example:3307?ssl-mode=VERIFY_CA", copied)

        // Editing, duplicating and Test Connection.
        ConnectionManager.shownState?.open(.edit(saved.id), askingIn: nil)
        var edited: MySQLConnectionEditorState?
        _ = await waitFor {
            if case .mySQLEditor(let shown)? = ConnectionManager.shownState?.page { edited = shown }
            return edited?.draft.password == "pug"
        }
        check("mysql window: editing a MySQL connection opens the MySQL editor on its Server tab, with its password",
              edited?.draft.profile.kind == .mySQL && edited?.tab == .server && edited?.draft.user == "admin" && edited?.draft.password == "pug"
                  && edited?.hasChanges == false)
        edited?.test()
        _ = await waitFor(10) { edited?.isTesting == false }
        check("mysql window: a MySQL connection’s Test Connection goes through the app’s MySQL connector",
              edited?.testFailure?.contains("can’t be reached") == true, edited?.testFailure ?? "")
        edited?.showsTest = false
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }

        // A server a MySQL connection doesn't work with (MariaDB, MySQL before 8.0) is refused right after its greeting:
        // Test Connection's Connecting step fails with the sentence, and the sign-in never runs.
        let refused = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(kind: .mySQL), isNew: true,
                                                 connector: MadeUpMySQLConnector(behavior: .mariadb), environment: [:])
        refused.draft.profile.host = "db.pugshop.example"
        refused.draft.user = "admin"
        refused.draft.password = "pug"
        refused.test()
        _ = await waitFor(10) { !refused.isTesting && refused.testSteps.contains { $0.kind == .connecting && $0.outcome == .failed } }
        let connecting = refused.testSteps.first { $0.kind == .connecting }
        // The MySQL client's own sentence for MariaDB's greeting, which the made-up server is refused with.
        let sentence = MySQLServerSupport.refusal(greetingVersion: "5.5.5-11.4.2-MariaDB-log", kind: .mySQL) ?? "none"
        check("mysql window: Test Connection to MariaDB fails on Connecting with the sentence saying to choose MariaDB in New Connection, before signing in",
              sentence.contains("MariaDB 11.4.2") && sentence.contains("choose MariaDB in New Connection")
                  && refused.showsTest && connecting?.outcome == .failed && connecting?.detail == sentence
                  && refused.testFailure == sentence && refused.testResult == nil
                  && !refused.testSteps.contains { $0.kind == .authenticating },
              refused.testSteps.map { "\($0.kind.rawValue) \($0.outcome): \($0.detail)" }.joined(separator: " | ") + " · " + (refused.testFailure ?? "no failure"))
        refused.close()
        let copy = try? await app.library.duplicate(saved.id)
        var copySecrets: ConnectionSecrets?
        if let copy { copySecrets = try? await app.library.secrets(for: copy.id) }
        check("mysql window: duplicating a MySQL connection copies its settings and password",
              copy?.kind == .mySQL && copy?.name == "Self-Test MySQL copy" && copy?.mySQL?.host == "db.pugshop.example" && copySecrets?.password == "pug")
        await app.library.delete([saved.id] + (copy.map { [$0.id] } ?? []))

        // mysql:// links from other apps: the editor for their kind, filled in, nothing saved.
        let before = app.library.connections.count
        var opened: [String] = []
        for link in ["mysql://pug@db.pugshop.example:3307/pugshop", "mysql://admin@puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com/pugshop"] {
            guard let url = URL(string: link), let delegate = NSApp.delegate as? AppDelegate else { continue }
            delegate.application(NSApp, open: [url])
            var shown: MySQLConnectionEditorState?
            _ = await waitFor {
                if case .mySQLEditor(let editor)? = ConnectionManager.shownState?.page { shown = editor }
                return shown != nil
            }
            opened.append(shown.map { "\($0.draft.profile.kind.rawValue) \($0.draft.profile.host):\($0.draft.port) \($0.isNew) "
                + "\($0.draft.profile.tlsMode.sslModeName) \($0.draft.profile.certificateAuthorities.displayName)" } ?? "nothing")
            ConnectionManager.closeIfOpen()
            _ = await waitFor { NSApp.windows.allSatisfy { $0.attachedSheet == nil } }
        }
        check("mysql window: a mysql:// link opens a new connection in the MySQL editor with MySQL’s TLS, or Aurora’s with Aurora’s for an Amazon RDS host, and saves nothing",
              opened == ["mysql db.pugshop.example:3307 true PREFERRED This Mac’s",
                         "auroramysql puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com: true VERIFY_IDENTITY Amazon RDS"]
                  && app.library.connections.count == before, opened.joined(separator: " | "))

        // Paste URI: the clipboard's string to an Amazon RDS host opens Aurora's editor, with Aurora's TLS.
        let uriClipboard = privatePasteboard()
        uriClipboard.clearContents()
        uriClipboard.setString("mysql://admin@puggledb-test.cluster-c0ffee123abc.us-west-2.rds.amazonaws.com/pugshop", forType: .string)
        ConnectionManager.show(app: app, over: window)
        _ = await waitFor { window.attachedSheet != nil }
        ConnectionManager.shownState?.importFromClipboard(uriClipboard)
        var fromClipboard: MySQLConnectionEditorState?
        if case .mySQLEditor(let editor)? = ConnectionManager.shownState?.page { fromClipboard = editor }
        uriClipboard.releaseGlobally()
        check("mysql window: Paste URI with a string to an Amazon RDS host opens Aurora’s editor, verifying the identity against Amazon RDS’s authorities",
              fromClipboard?.draft.profile.kind == .auroraMySQL && fromClipboard?.draft.profile.tlsMode == .verifyIdentity
                  && fromClipboard?.draft.profile.certificateAuthorities == .amazonRDS && fromClipboard?.draft.profile.aws?.region == "us-west-2",
              fromClipboard.map { "\($0.draft.profile.kind.rawValue) \($0.draft.profile.tlsMode.sslModeName) \($0.draft.profile.certificateAuthorities.displayName)" }
                ?? "no editor")
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }
    }

    // MARK: The MySQL self-test

    /// The MySQL self-test's checks of the window on a real server (see SelfTest+MySQL.swift): what the server says about
    /// itself, its databases, the database picker, and a lost connection's Reconnect. A server that isn't Aurora shows
    /// none of Aurora's parts.
    static func checkMySQLWindow(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection) async {
        let workspace = controller.workspace
        guard let nsWindow = controller.window, let server = connection.mySQLServerInfo else {
            check("mysql window: the connection knows its server", false)
            return
        }
        // MySQL 8.0, 8.4, 9.7, and the year.month releases after it (26.10).
        check("mysql window: the window knows the server as it describes itself",
              connection.serverDescription == server.serverDescription && server.flavor == (runsMariaDB ? .mariaDB : .mysql)
                  && server.version >= MySQLVersion(major: 8),
              connection.serverDescription)
        check("mysql window: a server that isn’t Aurora shows none of Aurora’s parts, and nothing is left of connecting",
              !connection.isAurora && controller.mySQL.auroraInstance(of: connection) == nil && MySQLConnectActivity.shared.progress[connection.id] == nil)
        check("mysql window: the databases are listed, the system’s marked",
              connection.database("mysql")?.isSystem == true && connection.database("information_schema")?.isSystem == true,
              connection.databases.map { $0.map { $0.name + ($0.isSystem ? " (system)" : "") }.joined(separator: ", ") } ?? "")
        check("mysql window: the window’s title follows the connection", await waitFor { nsWindow.title == connection.name }, nsWindow.title)
        check("mysql window: once connected, a database can be chosen", controller.canChooseDatabase
              && isEnabled(#selector(MySQLWindowController.useDatabase(_:)), in: nsWindow))
        controller.chooseDatabase("mysql")
        check("mysql window: choosing a database selects it, and the window’s commands act on it",
              controller.selectedDatabase == "mysql" && workspace.frontDatabase == "mysql", controller.selectedDatabase ?? "none")
        await checkMySQLExplorerLists(connection)
        connection.noteFailure(DatabaseError.connection(message: "The self-test dropped the connection."))
        check("mysql window: a lost connection says so", connection.session == nil && connection.wasLost)
        connection.start()
        let reconnected = await waitFor(60) { connection.session != nil && connection.databases != nil }
        check("mysql window: Reconnect connects again", reconnected && !connection.wasLost, "\(connection.state)")
        workspace.treeSelection = .connection(connection.id)
    }
}

extension SelfTest {
    /// The explorer lists the server's databases: a scratch database (`puggledb_t_appshell_…`, dated as the live tests
    /// date theirs) shows under its Databases folder once made, and goes once dropped.
    private static func checkMySQLExplorerLists(_ connection: RelationalOpenConnection) async {
        guard let session = connection.session else { return }
        await connection.loadExplorerRoots()
        let roots = connection.explorerRoots ?? []
        check("mysql window: the explorer reads its top rows from the server", !roots.isEmpty && connection.explorerErrors[""] == nil,
              connection.explorerErrors[""] ?? roots.map(\.title).joined(separator: ", "))
        guard let folder = roots.first(where: { $0.kind == "databases" }) else { return }
        let scratch = "puggledb_t_appshell_" + String(format: "%08x", UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970)))
        func listed() async -> [String] {
            connection.forgetChildren(of: folder.id)
            await connection.loadChildren(of: folder)
            return (connection.explorerChildren[folder.id] ?? []).compactMap { $0.kind == RelationalExplorerKinds.database ? $0.database : nil }
        }
        do {
            _ = try await session.execute("CREATE DATABASE `\(scratch)`", in: "")
            let afterMaking = await listed()
            _ = try await session.execute("DROP DATABASE `\(scratch)`", in: "")
            let afterDropping = await listed()
            check("mysql window: the explorer lists the server’s databases: one made shows, and goes once dropped",
                  afterMaking.contains(scratch) && !afterDropping.contains(scratch) && connection.explorerErrors[folder.id] == nil,
                  afterMaking.joined(separator: ", "))
        } catch {
            _ = try? await session.execute("DROP DATABASE IF EXISTS `\(scratch)`", in: "")
            check("mysql window: the explorer lists the server’s databases: one made shows, and goes once dropped", false, OpenConnection.message(error))
        }
        await connection.refreshDatabases()
    }
}

/// A tool of a MySQL window's own, for the checks: it answers Run.
private final class SelfTestMySQLTool: RelationalToolTabModel {
    let connection: RelationalOpenConnection
    weak var hostWindow: NSWindow?
    let identity: String
    private(set) var runs = 0

    init(connection: RelationalOpenConnection, identity: String) {
        self.connection = connection
        self.identity = identity
    }

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { "Self-Test Tool" }
    var tabSymbol: String { "checkmark.seal" }
    var tabIdentity: String? { identity }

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
