#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI

/// Amazon DynamoDB's offline checks (`-DBSelfTestOnly dynamodb`, and the full run): the kind's registration, the made-up
/// account's answers, the window on it (the explorer, its filter, menus, drags and summary, the status line, the
/// toolbar, the menu bar's names, expired credentials and the closing questions), then each area's checks in that
/// window. Check names start "dynamodb".
extension SelfTest {
    static func checkDynamoDBOffline(app: AppModel, from mongoWindow: MainWindowController) async {
        if let named = dynamoDBNamedAreas {
            print("SELFTEST AREAS \(dynamoDBAreaOrder.filter(named.contains).joined(separator: ","))")
            let unknown = named.subtracting(dynamoDBAreaOrder).sorted()
            check("dynamodb areas: -DBSelfTestDynamoDBAreas names only the self-test’s areas", unknown.isEmpty,
                  "\(unknown.joined(separator: ",")) not among \(dynamoDBAreaOrder.joined(separator: ","))")
        }
        checkDynamoDBKind(app: app)
        checkDynamoDBAnswers()
        checkDynamoDBPlaces()
        await checkDynamoDBWindow(app: app, from: mongoWindow)
        if checksDynamoDBArea("window"), SampleDynamoDB.liveLocalEndpoint != nil { await checkDynamoDBLocal(app: app, from: mongoWindow) }
        checkDynamoDBMenus(from: mongoWindow)
    }

    // MARK: The areas

    /// The window's own checks ("window"), then every area's, in the order they run in the made-up account's window.
    static let dynamoDBAreaOrder = ["window", "connect", "items", "console", "data", "tables", "ops", "dax"]

    /// The areas `-DBSelfTestDynamoDBAreas` names (a comma-separated list such as "window" or "items,console"), or nil
    /// when it isn't given and every area runs.
    static let dynamoDBNamedAreas: Set<String>? = UserDefaults.standard.string(forKey: "DBSelfTestDynamoDBAreas").map { list in
        Set(list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
    }

    /// Whether this run checks `area`: when `-DBSelfTestDynamoDBAreas` names it, or isn't given.
    static func checksDynamoDBArea(_ area: String) -> Bool {
        dynamoDBNamedAreas?.contains(area) ?? true
    }

    // MARK: The kind

    private static func checkDynamoDBKind(app: AppModel) {
        let kind = DatabaseKind.dynamoDB
        check("dynamodb: Amazon DynamoDB is offered in New Connection and opens in DynamoDB windows of its own, on the made-up account here",
              DatabaseKind.offered.contains(kind) && kind.isSupported && kind.windowKind == .dynamoDB && kind.displayName == "Amazon DynamoDB"
                  && DatabaseWindowController.frameAutosaveName(for: kind) == "PuggleDBDynamoDBWindow" && DebugLaunchOptions.usesSampleDynamoDB
                  && QueryBody.dynamoDBPartiQL("SELECT * FROM orders").databaseKind == .dynamoDB,
              "\(DatabaseKind.offered.map(\.rawValue)) \(kind.windowKind)")
    }

    // MARK: The made-up account

    /// The dispatcher's base answers, as DynamoDB gives them: ListTables page by page, DescribeTable and its counts, and
    /// the errors with their `__type`, HTTP status and CRC32.
    private static func checkDynamoDBAnswers() {
        SampleDynamoDB.account.reset()
        func ask(_ operation: String, _ body: [String: Any]) -> (status: Int, headers: [String: String], json: [String: Any]) {
            let reply = SampleDynamoDB.answer(service: .dynamoDB, target: DynamoDBService.dynamoDB.target(operation), body: SampleDynamoDB.reply(body))
            return (reply.status, reply.headers, SampleDynamoDB.json(reply.body))
        }
        let first = ask("ListTables", ["Limit": 2])
        let second = ask("ListTables", ["Limit": 2, "ExclusiveStartTableName": first.json["LastEvaluatedTableName"] as? String ?? ""])
        check("dynamodb account: ListTables lists the made-up tables by name, two at a time, from where the last page ended",
              first.json["TableNames"] as? [String] == ["customers", "events"] && first.json["LastEvaluatedTableName"] as? String == "events"
                  && second.json["TableNames"] as? [String] == ["orders", "products"] && second.json["LastEvaluatedTableName"] == nil,
              "\(first.json) | \(second.json)")
        let orders = ask("DescribeTable", ["TableName": "orders"])
        let table = orders.json["Table"] as? [String: Any] ?? [:]
        let globals = table["GlobalSecondaryIndexes"] as? [[String: Any]] ?? []
        check("dynamodb account: DescribeTable describes a table with its keys, indexes and counts from its items",
              orders.status == 200 && table["ItemCount"] as? Int == 6 && (table["TableSizeBytes"] as? Int ?? 0) > 0
                  && globals.first?["IndexName"] as? String == "status-index" && globals.first?["ItemCount"] as? Int == 6
                  && (table["LocalSecondaryIndexes"] as? [[String: Any]])?.first?["IndexName"] as? String == "by-total"
                  && orders.headers["x-amz-crc32"] == String(SampleDynamoDBCRC32.checksum(SampleDynamoDB.reply(orders.json))),
              "\(orders.status) \(table.keys.sorted())")
        let missing = ask("DescribeTable", ["TableName": "kennels"])
        let unknown = ask("FlyToTheMoon", [:])
        let invalid = ask("ListTables", ["Limit": 0])
        check("dynamodb account: a missing table, an unknown operation and a bad limit are refused as DynamoDB refuses them, with HTTP 400",
              missing.status == 400 && missing.json["__type"] as? String == "com.amazonaws.dynamodb.v20120810#ResourceNotFoundException"
                  && missing.json["message"] as? String == "Requested resource not found: Table: kennels not found"
                  && unknown.status == 400 && unknown.json["__type"] as? String == "com.amazon.coral.service#UnknownOperationException"
                  && invalid.status == 400 && (invalid.json["Message"] as? String ?? "").contains("greater than or equal to 1"),
              "\(missing.json) | \(unknown.json) | \(invalid.json)")
        check("dynamodb account: CRC32 is IEEE's, as DynamoDB sends in x-amz-crc32",
              SampleDynamoDBCRC32.checksum(Data("123456789".utf8)) == 0xCBF4_3926)
        SampleDynamoDB.account.reset()
    }

    // MARK: Where a connection goes

    /// The status line's and the explorer's words for where a connection's requests go.
    private static func checkDynamoDBPlaces() {
        let region = DynamoDBProfile(deployment: .aws, region: "us-west-2", usesFIPS: true)
        let local = DynamoDBProfile(deployment: .local)
        let custom = DynamoDBProfile(deployment: .customEndpoint, region: "eu-west-1",
                                     endpointURL: "https://vpce-0abc123-xyz.dynamodb.eu-west-1.vpce.amazonaws.com")
        let dax = DynamoDBProfile(deployment: .dax, region: "us-east-1",
                                  dax: DynamoDBDAXSettings(clusterEndpoint: "daxs://orders-cache.abc123.dax-clusters.us-east-1.amazonaws.com"))
        let words = [region, local, custom, dax].map(DynamoDBConnectionPlace.long)
        check("dynamodb window: the status line says where requests go: a region (with FIPS), DynamoDB local, a custom endpoint, a DAX cluster",
              words == ["Amazon DynamoDB in us-west-2 (FIPS)", "DynamoDB local at localhost:8000",
                        "Amazon DynamoDB at vpce-0abc123-xyz.dynamodb.eu-west-1.vpce.amazonaws.com (eu-west-1)", "DAX cluster orders-cache · us-east-1"],
              words.joined(separator: " | "))
    }

    // MARK: The window

    private static func checkDynamoDBWindow(app: AppModel, from mongoWindow: MainWindowController) async {
        guard let mongoNSWindow = mongoWindow.window else { return }
        SampleDynamoDB.account.reset()
        let saved = SampleDynamoDB.connection("Self-Test DynamoDB")
        try? await app.library.save(saved, secrets: SampleDynamoDB.secrets)
        let controller = app.connect(saved, from: mongoNSWindow, inNewWindow: false) as? DynamoDBWindowController
        if let controller, let nsWindow = controller.window, let open = controller.workspace.connection(saved.id) {
            // The explorer reloads its rows on the next turn after the tables arrive, so wait for its rows too.
            let listed = await waitFor(15) {
                open.session != nil && open.tables != nil && !open.isListingTables && !controller.explorer.listedTables(open.id).isEmpty
            }
            check("dynamodb window: a DynamoDB connection chosen in a MongoDB window connects in a DynamoDB window of its own, whose explorer lists the account’s tables",
                  listed && controller.kind == .dynamoDB && app.dynamoDBWindows.contains { $0 === controller }
                      && open.tables == ["customers", "events", "orders", "products"]
                      && controller.explorer.listedTables(open.id) == ["customers", "events", "orders", "products"]
                      && nsWindow.frameAutosaveName == "PuggleDBDynamoDBWindow" && app.openDynamoDBConnection(saved.id) === open,
                  "\(open.state) \(open.tables ?? []) \(open.tablesError ?? "")")
            let reread = AppSettings(defaults: DebugLaunchOptions.sampleDefaults).lastWindowKind
            check("dynamodb window: PuggleDB opens with a DynamoDB window next time",
                  app.settings.lastWindowKind == .dynamoDB && reread == .dynamoDB, "\(app.settings.lastWindowKind) \(reread)")
            if listed {
                if checksDynamoDBArea("window") {
                    await checkDynamoDBExplorer(controller, open: open)
                    await checkDynamoDBChrome(controller, open: open)
                    await checkDynamoDBExpiry(controller, open: open)
                    await checkDynamoDBClosing(controller, open: open)
                }
                // Each area's checks, as far as `-DBSelfTestDynamoDBAreas` allows.
                if checksDynamoDBArea("connect") { await checkDynamoDBConnect(controller, open: open) }
                if checksDynamoDBArea("items") { await checkDynamoDBItems(controller, open: open) }
                if checksDynamoDBArea("console") { await checkDynamoDBConsole(controller, open: open) }
                if checksDynamoDBArea("data") { await checkDynamoDBData(controller, open: open) }
                if checksDynamoDBArea("tables") { await checkDynamoDBTables(controller, open: open) }
                if checksDynamoDBArea("ops") { await checkDynamoDBOps(controller, open: open) }
                if checksDynamoDBArea("dax") { await checkDynamoDBDAX(controller, open: open) }
            }
            controller.workspace.disconnect(saved.id)
            nsWindow.close()
        } else {
            check("dynamodb window: a DynamoDB connection opens in a DynamoDB window", false, "\(app.windows.map(\.kind))")
        }
        await app.library.delete([saved.id])
        SampleDynamoDB.account.reset()
        MenuBuilder.follow(.mongoDB)
        mongoWindow.bringForward()
    }

    /// The explorer: a table describes itself as it's selected and opens to its indexes; the summary under the tree; the
    /// filter; drags; context menus; several rows; Refresh.
    private static func checkDynamoDBExplorer(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        let explorer = controller.explorer
        let workspace = controller.workspace
        let id = open.id
        func messages(_ items: [DynamoDBTreeItem]) -> [String] {
            items.compactMap { item in if case .message(let text, _, _) = item.kind { text } else { nil } }
        }
        func names(_ items: [DynamoDBTreeItem]) -> [String] {
            items.compactMap { item in
                switch item.kind {
                case .table(_, let name), .index(_, _, let name): name
                default: nil
                }
            }
        }

        // A table selected is described, and opens to its indexes.
        workspace.treeSelection = .table(id, table: "orders")
        explorer.reveal(.table(id, table: "orders"))
        let described = await waitFor(10) { open.descriptions["orders"] != nil && !open.describing.contains("orders") }
        _ = await waitFor(3) { names(explorer.children(of: .table(id, table: "orders"))) == ["by-total", "status-index"] }
        let indexRows = explorer.children(of: .table(id, table: "orders"))
        check("dynamodb explorer: a table selected is described (DescribeTable), and opens to its global and local secondary indexes",
              described && names(indexRows) == ["by-total", "status-index"] && SampleDynamoDB.account.sent.contains(DynamoDBService.dynamoDB.target("DescribeTable")),
              "\(names(indexRows)) \(messages(indexRows)) \(open.describeErrors)")
        let facts = open.facts(of: "orders")
        let index = facts?.index("status-index")
        check("dynamodb explorer: the summary sums the table up: its keys, about how many items, on-demand capacity, its indexes",
              facts?.keyWords == "customerId (String) + orderDate (String)" && facts?.itemCount == 6 && facts?.billingWords == "On-demand"
                  && facts?.indexes.map(\.shortKind) == ["LSI", "GSI"] && index?.keyWords == "status (String) + orderDate (String)"
                  && index.map(DynamoDBTableFacts.projectionWords) == "All attributes"
                  && DynamoDBTableFacts.approximateCount(facts?.itemCount) == "≈ 6 items",
              "\(String(describing: facts))")
        for table in ["customers", "events", "products"] { await open.describe(table) }
        let bare = await waitFor(3) { explorer.children(of: .table(id, table: "customers")).isEmpty }
        let customers = open.facts(of: "customers")
        let events = open.facts(of: "events")
        let products = open.facts(of: "products")
        check("dynamodb explorer: …provisioned capacity, a stream, deletion protection and the Standard-IA table class in its words",
              customers?.billingWords == "Provisioned (5 read, 5 write)" && DynamoDBTableFacts.streamWords(events?.streamViewType) == "On, new and old images"
                  && products?.deletionProtection == true && products?.tableClassWords == "Standard-IA" && customers?.indexes.isEmpty == true && bare,
              "\(customers?.billingWords ?? "") \(events?.streamViewType ?? "") \(products?.tableClassWords ?? "")")

        // The filter.
        explorer.setFilter("OR")
        let filtered = explorer.listedTables(id)
        explorer.setFilter("kennel")
        let none = messages(explorer.children(ofConnection: id))
        explorer.setFilter("")
        check("dynamodb explorer: the filter narrows the tables by name, ignoring case, and says when none match",
              filtered == ["orders"] && none == ["No tables match “kennel”"] && explorer.listedTables(id).count == 4,
              "\(filtered) \(none)")

        // Drags.
        check("dynamodb explorer: tables and indexes drag out as their names",
              DynamoDBExplorerController.dragText(.table(id, "orders")) == "orders"
                  && DynamoDBExplorerController.dragText(.index(id, table: "orders", index: "status-index")) == "status-index"
                  && DynamoDBExplorerController.dragText(.connection(id)) == nil)

        // Context menus.
        func titles(_ item: DynamoDBTreeItem?) -> [String] {
            guard let item else { return [] }
            let menu = NSMenu()
            explorer.build(menu, for: item)
            return menu.items.map { $0.isSeparatorItem ? "-" : $0.title }
        }
        let tableMenu = titles(explorer.treeItem(for: .table(id, table: "orders")))
        let connectionMenu = titles(explorer.treeItem(for: .connection(id)))
        check("dynamodb explorer: a table’s context menu copies its name and ARN and refreshes it; a connection’s edits, refreshes and disconnects it",
              ["Copy Name", "Copy ARN", "Refresh"].allSatisfy(tableMenu.contains) && ["Edit Connection…", "Refresh", "Disconnect"].allSatisfy(connectionMenu.contains),
              "\(tableMenu) | \(connectionMenu)")

        // Several rows.
        explorer.select([.table(id, table: "orders"), .table(id, table: "products")])
        let several = workspace.selectedTreeRows
        let rows = [explorer.treeItem(for: .table(id, table: "orders")), explorer.treeItem(for: .table(id, table: "products"))].compactMap { $0 }
        let severalMenu = NSMenu()
        explorer.buildSeveral(severalMenu, rows: rows)
        let copyNames = severalMenu.items.first { $0.title == "Copy Names" }?.representedObject as? String
        check("dynamodb explorer: several tables selected together get one menu, which copies their names and refreshes them",
              several == [.table(id, table: "orders"), .table(id, table: "products")] && copyNames == "orders\nproducts"
                  && severalMenu.items.contains { $0.title == "Refresh" } && workspace.treeSelection == .table(id, table: "products"),
              "\(several) \(severalMenu.items.map(\.title))")

        // Refresh lists the tables again, and describes again those described.
        explorer.select([.connection(id)])
        SampleDynamoDB.account.clearSent()
        controller.refreshTree(nil)
        let refreshed = await waitFor(10) {
            let sent = SampleDynamoDB.account.sent
            return sent.filter { $0.hasSuffix(".DescribeTable") }.count >= 4 && !open.isListingTables && open.describing.isEmpty
        }
        check("dynamodb explorer: Refresh Connection lists the tables again, and describes again the tables described",
              refreshed && SampleDynamoDB.account.sent.first == DynamoDBService.dynamoDB.target("ListTables"),
              SampleDynamoDB.account.sent.joined(separator: ", "))
    }

    /// The window's title, status line and toolbar, and Reveal in Sidebar.
    private static func checkDynamoDBChrome(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        guard let window = controller.window else { return }
        let workspace = controller.workspace
        workspace.treeSelection = .table(open.id, table: "orders")
        _ = await waitFor(2) { window.subtitle == "orders" }
        check("dynamodb window: the title names the connection, and the subtitle what the explorer has selected",
              window.title == "Self-Test DynamoDB" && window.subtitle == "orders", "\(window.title) | \(window.subtitle)")
        check("dynamodb window: the status line says the connection in front reaches Amazon DynamoDB in us-west-2",
              workspace.frontConnection === open && DynamoDBConnectionPlace.long(open.profile) == "Amazon DynamoDB in us-west-2" && open.place == "us-west-2",
              DynamoDBConnectionPlace.long(open.profile))
        let toolbar = (window.toolbar?.items ?? []).map(\.itemIdentifier.rawValue)
        check("dynamodb window: the toolbar has Connect, the sidebar, Disconnect, Console, Refresh and Operations",
              ["Connect", "Disconnect", "NewConsole", "Refresh", "Operations"].allSatisfy(toolbar.contains), toolbar.joined(separator: ", "))
        check("dynamodb window: Disconnect and Refresh act on the connection selected; Reveal in Sidebar waits for a tab",
              controller.canPerform(#selector(DynamoDBWindowController.disconnectSelected(_:)))
                  && controller.canPerform(#selector(DynamoDBWindowController.refreshSelected(_:)))
                  && controller.canPerform(#selector(DynamoDBWindowController.filterExplorer(_:)))
                  && !controller.canPerform(#selector(DynamoDBWindowController.revealInSidebar(_:))))

        // A tab: the strip, the title, Reveal in Sidebar.
        let model = controller.workspace.open(identity: "selftest:events", in: open) { DynamoDBSelfTestTabModel(connection: open) }
        let again = controller.workspace.open(identity: "selftest:events", in: open) { DynamoDBSelfTestTabModel(connection: open) }
        _ = await waitFor(2) { window.subtitle == "events · Self-Test" }
        let tab = workspace.selectedTab
        check("dynamodb window: a tab opens once per thing it shows, and the window’s subtitle says where it is",
              again === model && workspace.tabs.count == 1 && tab?.subtitle == "Self-Test DynamoDB · us-west-2" && window.subtitle == "events · Self-Test",
              "\(workspace.tabs.count) \(tab?.subtitle ?? "") | \(window.subtitle)")
        controller.revealInSidebar(nil)
        check("dynamodb window: Reveal in Sidebar selects the tab’s table in the explorer",
              workspace.treeSelection == .table(open.id, table: "events") && controller.explorer.selectedItem?.selection == .table(open.id, table: "events"),
              "\(String(describing: workspace.treeSelection))")
        if let tab { workspace.removeTab(tab.id) }
        await checkToolbarRoom("dynamodb", "Console and Refresh", controller: controller, sidebarWidth: 260, tools: ["NewConsole", "Refresh"])
    }

    /// Expired credentials: the connection says so and offers to sign in again, keeping its tabs; signing in again lists
    /// the tables. A connection that can't be reached says why.
    private static func checkDynamoDBExpiry(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        let model = controller.workspace.open(identity: "selftest:expiry", in: open) { DynamoDBSelfTestTabModel(connection: open) }
        SampleDynamoDB.account.expireCredentials()
        await open.listTables()
        let lost = open.loss == .credentials && open.session == nil && open.wasLost
        func failure(_ id: ConnectionProfile.ID) -> [String] {
            controller.explorer.children(ofConnection: id).compactMap { item -> String? in if case .message(let text, true, _?) = item.kind { text } else { nil } }
        }
        _ = await waitFor(3) { !failure(open.id).isEmpty }
        let message = failure(open.id).first ?? ""
        check("dynamodb window: when AWS says the credentials expired, the connection says so in AWS’s words and offers to sign in again, keeping its tabs",
              lost && message.contains("expired") && controller.workspace.tab(of: model) != nil,
              "\(open.state) \(String(describing: open.loss)) \(message)")
        open.start()
        let back = await waitFor(10) { open.session != nil && open.tables?.count == 4 && open.loss == nil }
        check("dynamodb window: signing in again connects and lists the tables, with the tab still open",
              back && controller.workspace.tab(of: model) != nil, "\(open.state)")
        if let tab = controller.workspace.tab(of: model) { controller.workspace.removeTab(tab.id) }

        let unreachable = SampleDynamoDB.connection("Unreachable DynamoDB", deployment: .customEndpoint,
                                                    endpoint: "http://\(SampleDynamoDB.unreachableHost):8000")
        let failed = controller.workspace.connect(unreachable)
        let refused = await waitFor(5) { if case .failed = failed.state { !failure(unreachable.id).isEmpty } else { false } }
        check("dynamodb window: a connection that can’t be reached says why in the explorer, and offers to try again",
              refused && failure(unreachable.id) == [SampleDynamoDB.unreachableMessage], "\(failed.state) \(failure(unreachable.id))")
        controller.workspace.disconnect(unreachable.id)
        controller.workspace.treeSelection = .connection(open.id)
    }

    /// The closing questions: a tab with something to lose is asked about before the window closes and before its
    /// connection disconnects; Cancel keeps both.
    private static func checkDynamoDBClosing(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        guard let window = controller.window else { return }
        let model = controller.workspace.open(identity: "selftest:closing", in: open) { DynamoDBSelfTestTabModel(connection: open) }
        DynamoDBWorkspaceModel.asksInAutomatedRuns = true
        defer { DynamoDBWorkspaceModel.asksInAutomatedRuns = false }
        func cancelSheet() async -> String {
            guard await waitFor(3, { window.attachedSheet != nil }), let sheet = window.attachedSheet else { return "" }
            let text = (sheet.contentView?.subviews ?? []).compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: " ")
            window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
            _ = await waitFor(2) { window.attachedSheet == nil }
            return text
        }
        let closes = controller.asksBeforeClosing(window)
        let closeQuestion = await cancelSheet()
        var disconnected = false
        controller.askBeforeDisconnecting(open.id) { disconnected = true }
        let disconnectQuestion = await cancelSheet()
        check("dynamodb window: closing the window and disconnecting ask first about a tab with something to lose; Cancel keeps it",
              !closes && closeQuestion.contains("Close the window with “Self-Test” not saved?") && !disconnected
                  && disconnectQuestion.contains("Disconnect “Self-Test DynamoDB” with a tab not saved?") && model.pendingWork != nil
                  && controller.workspace.tab(of: model) != nil,
              "\(closeQuestion) | \(disconnectQuestion)")
        model.discardPendingWork()
        check("dynamodb window: with nothing to lose, closing asks nothing", controller.asksBeforeClosing(window))
        if let tab = controller.workspace.tab(of: model) { controller.workspace.removeTab(tab.id) }
    }

    // MARK: The menu bar

    private static func checkDynamoDBMenus(from mongoWindow: MainWindowController) {
        defer {
            MenuBuilder.follow(.mongoDB)
            mongoWindow.bringForward()
        }
        typealias D = DynamoDBWindowController
        func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in [item] + (item.submenu.map { $0 === NSApp.servicesMenu ? [] : items(in: $0) } ?? []) }
        }
        MenuBuilder.follow(.mongoDB)
        MenuBuilder.follow(.dynamoDB)
        let all = NSApp.mainMenu.map(items) ?? []
        func menuItem(_ action: Selector) -> NSMenuItem? { all.first { $0.action == action } }
        func shown(_ action: Selector) -> Bool { menuItem(action)?.isHidden == false }
        let tops = NSApp.mainMenu?.items.map(\.title) ?? []
        let names: [(Selector, String)] = [
            (#selector(D.runQuery(_:)), "Run"), (#selector(D.runScript(_:)), "Run All"), (#selector(D.insertDocument(_:)), "Add Item…"),
            (#selector(D.countDocuments(_:)), "Count Items"), (#selector(D.clearQuery(_:)), "Clear Filter"),
            (#selector(D.newConsole(_:)), "New PartiQL Console"), (#selector(D.filterExplorer(_:)), "Filter Tables…"),
            (#selector(D.revealInSidebar(_:)), "Reveal in Sidebar"), (#selector(D.disconnectSelected(_:)), "Disconnect"),
        ]
        let misnamed = names.filter { menuItem($0.0)?.title != $0.1 || !shown($0.0) }.map { menuItem($0.0)?.title ?? "\($0.0)" }
        check("dynamodb menus: a DynamoDB window’s menu bar has Table and Item menus, and names the commands its tabs share in DynamoDB’s words",
              tops.contains("Table") && tops.contains("Item") && misnamed.isEmpty, "\(tops) \(misnamed)")
        let others = [#selector(RedisWindowController.openBrowser(_:)), #selector(PostgresWindowController.showStructure(_:)),
                      #selector(MainWindowController.openAggregationEditor(_:)), #selector(RelationalWindowController.runBatch(_:))]
        let showing = others.filter(shown).map { "\($0)" }
        check("dynamodb menus: …and hides the other kinds’ commands", showing.isEmpty, showing.joined(separator: ", "))
    }
}

// MARK: Several rows

extension SelfTest {
    /// Several rows selected together in a DynamoDB window's explorer, on the made-up account (`-DBSelfTestMultiSelect
    /// YES`, SelfTest+MultiSelect.swift): tables get one menu that copies their names; Refresh describes each table
    /// once, and a connection selected with its rows lists its tables once, without refreshing those rows again. The
    /// areas' items for several tables (Export Items…, Delete Table…) are their own checks'.
    static func checkDynamoDBMultiSelect(app: AppModel, from mongoWindow: MainWindowController) async {
        guard let mongoNSWindow = mongoWindow.window else { return }
        SampleDynamoDB.account.reset()
        let saved = SampleDynamoDB.connection("Self-Test Multi-Select DynamoDB")
        try? await app.library.save(saved, secrets: SampleDynamoDB.secrets)
        defer { SampleDynamoDB.account.reset() }
        guard let controller = app.connect(saved, from: mongoNSWindow, inNewWindow: false) as? DynamoDBWindowController,
              let open = controller.workspace.connection(saved.id) else {
            check("multiselect dynamodb: the made-up account opens in a DynamoDB window", false, "\(app.windows.map(\.kind))")
            await app.library.delete([saved.id])
            return
        }
        let id = open.id
        let explorer = controller.explorer
        func sent(_ operation: String) -> Int {
            SampleDynamoDB.account.sent.filter { $0 == DynamoDBService.dynamoDB.target(operation) }.count
        }
        if await waitFor(15, { open.tables?.count == 4 && !open.isListingTables }) {
            // Three tables: one menu, which copies their names.
            explorer.select(["customers", "events", "orders"].map { .table(id, table: $0) })
            let rows = explorer.selectedItems
            let menu = NSMenu()
            explorer.buildSeveral(menu, rows: rows)
            let titles = menu.items.map(\.title)
            let names = menu.items.first { $0.title == "Copy Names" }?.representedObject as? String
            check("multiselect dynamodb: three tables selected together get one menu, which copies their names and refreshes them",
                  rows.count == 3 && names == "customers\nevents\norders" && titles.contains("Refresh"), titles.joined(separator: " | "))

            // Refresh describes each once.
            _ = await waitFor(10) { open.describing.isEmpty }
            SampleDynamoDB.account.clearSent()
            controller.refreshTree(nil)
            let described = await waitFor(10) { sent("DescribeTable") >= 3 && open.describing.isEmpty }
            check("multiselect dynamodb: Refresh describes each table selected again, once",
                  described && sent("DescribeTable") == 3 && sent("ListTables") == 0, SampleDynamoDB.account.sent.joined(separator: ", "))

            // The connection, a table and its index: the connection is refreshed once, and its rows with it.
            await open.describe("orders")
            explorer.reveal(.index(id, table: "orders", index: "status-index"))
            _ = await waitFor(3) { explorer.treeItem(for: .index(id, table: "orders", index: "status-index")) != nil }
            explorer.select([.connection(id), .table(id, table: "orders"), .index(id, table: "orders", index: "status-index")])
            let mixed = explorer.selectedItems
            let mixedMenu = NSMenu()
            explorer.buildSeveral(mixedMenu, rows: mixed)
            let describedBefore = open.descriptions.count
            SampleDynamoDB.account.clearSent()
            if let refresh = mixedMenu.items.first(where: { $0.title == "Refresh" }) { explorer.refreshRowsClicked(refresh) }
            let once = await waitFor(10) {
                sent("ListTables") == 1 && sent("DescribeTable") >= describedBefore && !open.isListingTables && open.describing.isEmpty
            }
            check("multiselect dynamodb: a connection selected with a table and its index: no Copy Names, and Refresh lists the tables once and describes each described table once",
                  mixed.count == 3 && !mixedMenu.items.contains { $0.title == "Copy Names" } && once && sent("DescribeTable") == describedBefore,
                  "\(mixed.count) rows; \(SampleDynamoDB.account.sent.joined(separator: ", "))")
        } else {
            check("multiselect dynamodb: the made-up account lists its tables", false, "\(open.state)")
        }
        controller.workspace.disconnect(saved.id)
        controller.window?.close()
        await app.library.delete([saved.id])
        MenuBuilder.follow(.mongoDB)
    }
}

// MARK: DynamoDB local

extension SelfTest {
    /// The window on DynamoDB local itself, in a live run that sets `PUGGLEDB_LIVE_DYNAMODB_LOCAL` (DynamoDB local alone
    /// is enough, as the README's Tests say): a table made for the check is listed and described with its index, and the
    /// status line says it's DynamoDB local. The table is deleted afterwards.
    fileprivate static func checkDynamoDBLocal(app: AppModel, from mongoWindow: MainWindowController) async {
        guard let endpoint = SampleDynamoDB.liveLocalEndpoint, let mongoNSWindow = mongoWindow.window else { return }
        let table = "selftest-pugs"
        let saved = SampleDynamoDB.connection("Self-Test DynamoDB local", deployment: .local, endpoint: endpoint)
        let made: String?
        do {
            let session = try await DynamoDBConnector().connect(saved, secrets: SampleDynamoDB.secrets)
            _ = try? await session.client.send(DynamoDBSelfTestDeleteTableRequest(tableName: table))
            _ = try await session.client.send(DynamoDBSelfTestCreateTableRequest.pugs(table))
            await session.close()
            made = nil
        } catch {
            made = OpenConnection.message(error)
        }
        check("dynamodb local: the self-test makes a table on DynamoDB local at \(endpoint)", made == nil, made ?? "")
        guard made == nil else { return }
        try? await app.library.save(saved, secrets: SampleDynamoDB.secrets)
        let controller = app.connect(saved, from: mongoNSWindow, inNewWindow: false) as? DynamoDBWindowController
        if let controller, let nsWindow = controller.window, let open = controller.workspace.connection(saved.id) {
            let listed = await waitFor(15) { open.tables?.contains(table) == true && !open.isListingTables }
            controller.workspace.treeSelection = .table(open.id, table: table)
            controller.explorer.reveal(.table(open.id, table: table))
            let described = await waitFor(10) { open.descriptions[table] != nil }
            let facts = open.facts(of: table)
            let index = facts?.index("by-breed")
            check("dynamodb local: a DynamoDB local connection opens in a DynamoDB window, whose explorer lists and describes its tables and indexes",
                  listed && described && facts?.keyWords == "name (String)" && index?.shortKind == "GSI"
                      && index?.keyWords == "breed (String) + name (String)" && index.map(DynamoDBTableFacts.projectionWords) == "Keys only"
                      && facts?.billingWords == "On-demand",
                  "\(open.state) \(open.tables ?? []) \(open.tablesError ?? "") \(String(describing: facts))")
            let place = DynamoDBConnectionPlace.long(open.profile)
            check("dynamodb local: the status line says it’s DynamoDB local, at its address",
                  place.hasPrefix("DynamoDB local at ") && place.contains(URL(string: endpoint)?.port.map(String.init) ?? endpoint), place)
            if let session = open.session { _ = try? await session.client.send(DynamoDBSelfTestDeleteTableRequest(tableName: table)) }
            controller.workspace.disconnect(saved.id)
            nsWindow.close()
        } else {
            check("dynamodb local: a DynamoDB local connection opens in a DynamoDB window", false, "\(app.windows.map(\.kind))")
        }
        await app.library.delete([saved.id])
        MenuBuilder.follow(.mongoDB)
        mongoWindow.bringForward()
    }
}

/// CreateTable, for the DynamoDB local check: a table made for it, before the Tables area can make one.
nonisolated struct DynamoDBSelfTestCreateTableRequest: DynamoDBRequest {
    static let service = DynamoDBService.dynamoDB
    static let operation = "CreateTable"
    /// The request's JSON.
    let json: Data

    var isWrite: Bool { true }

    func body() throws -> Data { json }

    static func response(from data: Data) throws -> Data { data }

    /// An on-demand table keyed by `name`, with a global index by `breed` that projects the keys.
    static func pugs(_ table: String) -> Self {
        func key(_ name: String, _ type: String) -> [String: Any] { ["AttributeName": name, "KeyType": type] }
        let json: [String: Any] = [
            "TableName": table, "BillingMode": "PAY_PER_REQUEST",
            "AttributeDefinitions": [["AttributeName": "name", "AttributeType": "S"], ["AttributeName": "breed", "AttributeType": "S"]],
            "KeySchema": [key("name", "HASH")],
            "GlobalSecondaryIndexes": [["IndexName": "by-breed", "KeySchema": [key("breed", "HASH"), key("name", "RANGE")],
                                        "Projection": ["ProjectionType": "KEYS_ONLY"]]],
        ]
        return Self(json: (try? JSONSerialization.data(withJSONObject: json)) ?? Data())
    }
}

/// DeleteTable, for the DynamoDB local check's clean-up.
nonisolated struct DynamoDBSelfTestDeleteTableRequest: DynamoDBRequest {
    static let service = DynamoDBService.dynamoDB
    static let operation = "DeleteTable"
    let tableName: String

    var isWrite: Bool { true }

    func body() throws -> Data { try JSONSerialization.data(withJSONObject: ["TableName": tableName]) }

    static func response(from data: Data) throws -> Data { data }
}

/// A tab with something to lose, for the window's checks: it works on `events`.
final class DynamoDBSelfTestTabModel: DynamoDBTabModel {
    let connection: DynamoDBOpenConnection
    weak var hostWindow: NSWindow?
    private(set) var pendingWork: String? = "an item’s changes not saved"

    init(connection: DynamoDBOpenConnection) {
        self.connection = connection
    }

    var tabTitle: String { "Self-Test" }
    var tabSymbol: String { "checkmark.seal" }
    var tableName: String? { "events" }

    func discardPendingWork() { pendingWork = nil }

    func close() {}

    func makeView(app: AppModel) -> AnyView { AnyView(Text("Self-Test")) }
}
#endif
