#if DEBUG
import AppKit
import PuggleDBKit

/// The Explorer area's self-test checks: `checkSQLServerExplorer` against a real server (the SQL Server self-test, see
/// SelfTest+SQLServer.swift) and `checkSQLServerExplorerOnSample` against the made-up `SampleSQLServer` (the main self-test,
/// from `checkSQLServerShell`). Check names start with "sqlserver explorer: ". Each leaves the window as it found it: its
/// tabs closed, the explorer's selection back on the connection, and on a real server nothing left but what it found
/// (objects it makes are named `puggledb_t_…`).
extension SelfTest {
    // MARK: On the made-up server

    static func checkSQLServerExplorerOnSample(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        let explorer = controller.explorer
        let workspace = controller.workspace
        let id = connection.id
        _ = explorer.view
        let pasteboard = NSPasteboard.general.string(forType: .string)
        defer {
            if let pasteboard {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(pasteboard, forType: .string)
            }
        }
        // The tree as the person sees it.
        let shown = await waitFor(10) {
            guard let connectionItem = explorer.row(RelationalExplorerItem.connectionKey(id)), explorer.isExpanded(connectionItem) else { return false }
            return explorer.item(for: "databases", in: id).map(explorer.isExpanded) == true && connection.explorerChildren["databases"] != nil
        }
        guard let connectionItem = explorer.row(RelationalExplorerItem.connectionKey(id)) else {
            check("sqlserver explorer: the connection is a row of the explorer", false)
            return
        }
        explorer.reload()
        let roots = explorer.childItems(of: connectionItem).compactMap(\.node).map(\.title)
        check("sqlserver explorer: a connection opens to the kind's tree, and its Databases folder opens by itself",
              shown && roots == ["Databases", "Security", "Server Objects", "Management", "SQL Server Agent"], roots.joined(separator: ", "))
        guard let databasesItem = explorer.item(for: "databases", in: id) else { return }
        let databases = explorer.childItems(of: databasesItem)
        check("sqlserver explorer: a folder that's been read shows how many it holds",
              explorer.cell(for: databasesItem)?.detail.stringValue == "4", explorer.cell(for: databasesItem)?.detail.stringValue ?? "")
        if let archive = databases.first(where: { $0.node?.title == "archive" }), let cell = explorer.cell(for: archive) {
            check("sqlserver explorer: an offline database is badged, dimmed and doesn't open",
                  cell.badgeTexts == ["Offline"] && cell.label.textColor == .tertiaryLabelColor
                      && explorer.outlineView(explorer.outline, isItemExpandable: archive) == false, cell.badgeTexts.joined(separator: ", "))
        } else {
            check("sqlserver explorer: an offline database is badged, dimmed and doesn't open", false)
        }
        guard let pugshopItem = databases.first(where: { $0.node?.title == "pugshop" }), let pugshop = pugshopItem.node else { return }
        explorer.expand(pugshopItem)
        let read = await waitFor { connection.explorerChildren[pugshop.id] != nil }
        explorer.reload()
        check("sqlserver explorer: opening a database reads its folders", read
              && explorer.childItems(of: pugshopItem).compactMap(\.node).map(\.title) == ["Tables", "Views", "Synonyms", "Programmability", "Security"])
        guard let tablesItem = explorer.childItems(of: pugshopItem).first(where: { $0.node?.kind == "tables" }), let tablesNode = tablesItem.node else { return }
        explorer.expand(tablesItem)
        _ = await waitFor { connection.explorerChildren[tablesNode.id] != nil }
        explorer.reload()
        let tables = explorer.childItems(of: tablesItem)
        let invoices = tables.first { $0.node?.title == "sales.Invoices" }
        check("sqlserver explorer: tables show their rows and their kind's badges",
              tables.contains { $0.node?.title == "dbo.Orders" } && invoices.flatMap(explorer.cell)?.badgeTexts == ["System-Versioned"]
                  && tables.first { $0.node?.title == "dbo.Orders" }.flatMap(explorer.cell)?.detail.stringValue == "\(Int64(5_418).formatted()) rows",
              tables.compactMap(\.node?.title).joined(separator: ", "))
        guard let customersItem = tables.first(where: { $0.node?.title == "dbo.Customers" }), let customers = customersItem.node,
              let ordersItem = tables.first(where: { $0.node?.title == "dbo.Orders" }), let orders = ordersItem.node else { return }

        // Selecting rows.
        explorer.select([.node(id, customers)])
        check("sqlserver explorer: selecting a row selects it in the window, which commands act on",
              workspace.treeSelection?.node?.id == customers.id && explorer.outline.selectedRow == explorer.outline.row(forItem: customersItem)
                  && controller.explorerNode?.node.id == customers.id)
        workspace.treeSelection = .node(id, orders)
        let followed = await waitFor { explorer.outline.selectedRow == explorer.outline.row(forItem: ordersItem) }
        check("sqlserver explorer: the explorer follows a selection made elsewhere", followed)
        explorer.outline.selectRowIndexes(IndexSet([explorer.outline.row(forItem: customersItem), explorer.outline.row(forItem: ordersItem)]),
                                          byExtendingSelection: false)
        let dropItem = NSMenuItem(title: "Drop Table…", action: #selector(RelationalWindowController.dropTable(_:)), keyEquivalent: "")
        _ = controller.validateMenuItem(dropItem)
        check("sqlserver explorer: several rows can be selected, and commands say how many they act on",
              workspace.treeSelections.count == 2 && dropItem.title == "Drop 2 Tables…" && controller.canPerform(#selector(RelationalWindowController.dropTable(_:)))
                  && !controller.canPerform(#selector(RelationalWindowController.renameTable(_:))), dropItem.title)
        explorer.select([.node(id, customers)])
        _ = controller.validateMenuItem(dropItem)
        check("sqlserver explorer: Drop Table… is named for what's selected", dropItem.title == "Drop Table…" && workspace.treeSelections.isEmpty, dropItem.title)

        // The keyboard.
        explorer.openSelected()
        let opened = await waitFor { workspace.selectedTab?.table?.object == customers.object }
        check("sqlserver explorer: Return opens the selected table's rows", opened)
        workspace.closeTabs { _ in true }
        check("sqlserver explorer: type-ahead finds rows by their names",
              explorer.outlineView(explorer.outline, typeSelectStringFor: nil, item: customersItem) == "dbo.Customers")

        // Context menus.
        await checkSampleMenus(controller: controller, connection: connection, connectionItem: connectionItem, pugshopItem: pugshopItem,
                               customersItem: customersItem)

        // Dragging out.
        guard let dialect = connection.dialect, let customersRef = customers.object else { return }
        explorer.select([.node(id, customers)])
        let writer = explorer.outlineView(explorer.outline, pasteboardWriterForItem: customersItem) as? NSPasteboardItem
        let copied = writer?.data(forType: RelationalTableClipboard.type).flatMap { try? JSONDecoder().decode(RelationalTableClipboard.self, from: $0) }
        check("sqlserver explorer: a table drags out as its name, quoted as T-SQL needs, and as copied tables for drops on databases",
              writer?.string(forType: .string) == dialect.qualifiedName(customersRef) && copied?.tables == [customersRef], writer?.string(forType: .string) ?? "nothing")
        explorer.outline.selectRowIndexes(IndexSet([explorer.outline.row(forItem: customersItem), explorer.outline.row(forItem: ordersItem)]),
                                          byExtendingSelection: false)
        let first = explorer.outlineView(explorer.outline, pasteboardWriterForItem: customersItem) as? NSPasteboardItem
        let second = explorer.outlineView(explorer.outline, pasteboardWriterForItem: ordersItem)
        let both = first?.data(forType: RelationalTableClipboard.type).flatMap { try? JSONDecoder().decode(RelationalTableClipboard.self, from: $0) }
        check("sqlserver explorer: several selected tables drag out as one item of copied tables", both?.tables.count == 2 && second == nil,
              both.map { $0.tables.map(\.displayName).joined(separator: ", ") } ?? "nothing")
        let dropPasteboard = NSPasteboard(name: NSPasteboard.Name("PuggleDBSelfTestExplorerDrop"))
        let emptyPasteboard = NSPasteboard(name: NSPasteboard.Name("PuggleDBSelfTestExplorerEmpty"))
        dropPasteboard.clearContents()
        emptyPasteboard.clearContents()
        if let writer { dropPasteboard.writeObjects([writer]) }
        check("sqlserver explorer: copied tables can be dropped on a database, as the Transfer area says",
              controller.canAcceptTransferDrop(on: .node(id, pugshop), pasteboard: dropPasteboard)
                  && !controller.canAcceptTransferDrop(on: .node(id, pugshop), pasteboard: emptyPasteboard))
        dropPasteboard.releaseGlobally()
        emptyPasteboard.releaseGlobally()
        explorer.select([.node(id, customers)])
        explorer.expand(customersItem)
        _ = await waitFor { connection.explorerChildren[customers.id] != nil }
        explorer.reload()
        if let columnsItem = explorer.childItems(of: customersItem).first(where: { $0.node?.kind == "columns" }), let columnsNode = columnsItem.node {
            explorer.expand(columnsItem)
            _ = await waitFor { connection.explorerChildren[columnsNode.id] != nil }
            explorer.reload()
            let email = explorer.childItems(of: columnsItem).first { $0.node?.title == "Email" }
            let columnWriter = email.flatMap { explorer.outlineView(explorer.outline, pasteboardWriterForItem: $0) as? NSPasteboardItem }
            check("sqlserver explorer: a column drags out as a column for the query builders, and its name for editors",
                  columnWriter?.data(forType: .queryPart) != nil && columnWriter?.string(forType: .string) == dialect.quoteIdentifier("Email"))
            if let emailNode = email?.node {
                explorer.select([.node(id, emailNode)])
                controller.copyQualifiedName(nil)
                check("sqlserver explorer: Copy Qualified Name writes a column with its table",
                      NSPasteboard.general.string(forType: .string) == dialect.qualifiedName(customersRef) + "." + dialect.quoteIdentifier("Email"),
                      NSPasteboard.general.string(forType: .string) ?? "")
                let properties = SQLServerPropertiesModel(node: emailNode, connection: connection)
                await properties.load()
                check("sqlserver explorer: a column's description is found on its table's column, as the server keeps it",
                      properties.savedDescription == "Where receipts are sent", properties.problem ?? properties.savedDescription)
            }
        }

        // The search.
        await checkSampleSearch(controller: controller, connection: connection, orders: orders)

        // The filter.
        explorer.select([.connection(id)])
        explorer.setFilter("Cust", for: id)
        explorer.reload()
        let filteredTables = explorer.childItems(of: tablesItem).compactMap(\.node?.title)
        check("sqlserver explorer: a filter shows only the names that match, and the connection says it's filtered",
              filteredTables == ["dbo.Customers"] && explorer.cell(for: connectionItem)?.showsFilterFunnel == true
                  && explorer.cell(for: tablesItem)?.detail.stringValue == "1 of 7", filteredTables.joined(separator: ", "))
        check("sqlserver explorer: the filter is kept for the connection", RelationalExplorerFilters.text(for: id) == "Cust" && explorer.filterField.stringValue == "Cust")
        explorer.setFilter("", for: id)
        explorer.reload()
        check("sqlserver explorer: clearing the filter shows everything again", explorer.childItems(of: tablesItem).count == tables.count)

        // Commands.
        await checkSampleCommands(controller: controller, connection: connection, customers: customers, orders: orders, pugshop: pugshop)
        // The inspector.
        await checkSampleDetails(controller: controller, connection: connection, customers: customers)
        // Sheets.
        await checkSampleSheets(controller: controller, connection: connection, customers: customers, orders: orders, pugshop: pugshop)

        // Refreshing.
        explorer.select([.node(id, tablesNode)])
        let before = SampleSQLServer.recorder.requests.count
        explorer.refreshSelection()
        let forgotten = connection.explorerChildren[tablesNode.id] == nil
        let reread = await waitFor { connection.explorerChildren[tablesNode.id] != nil }
        check("sqlserver explorer: Refresh reads the selected folder again", forgotten && reread && SampleSQLServer.recorder.requests.count >= before)

        // Back as it was.
        workspace.closeTabs { _ in true }
        explorer.clearSearch()
        explorer.select([.connection(id)])
    }

    /// The context menus of a connection, a database, a table and a procedure: the shared items, SQL Server's, each a
    /// command of the window (enabled as it says), in groups.
    private static func checkSampleMenus(controller: SQLServerWindowController, connection: RelationalOpenConnection, connectionItem: RelationalExplorerItem,
                                         pugshopItem: RelationalExplorerItem, customersItem: RelationalExplorerItem) async {
        let explorer = controller.explorer
        func titles(_ item: RelationalExplorerItem) -> [String] {
            if let selection = item.selection { explorer.select([selection]) }
            let menu = NSMenu()
            explorer.build(menu, for: item)
            return menu.items.map { $0.isSeparatorItem ? "—" : $0.title }
        }
        func menu(_ item: RelationalExplorerItem) -> NSMenu {
            if let selection = item.selection { explorer.select([selection]) }
            let menu = NSMenu()
            explorer.build(menu, for: item)
            return menu
        }
        let connectionTitles = titles(connectionItem)
        check("sqlserver explorer: a connection's menu has its consoles, databases, the server's tools and Disconnect",
              ["New Console", "New Database…", "Server Status", "Server Properties", "SQL Server Agent", "Edit Connection…", "Disconnect"]
                  .allSatisfy(connectionTitles.contains), connectionTitles.joined(separator: " | "))
        let databaseTitles = titles(pugshopItem)
        check("sqlserver explorer: a database's menu has New Schema…, New ▸, its backups and tasks, and Drop Database…",
              ["New Console", "New Schema…", "New", "Back Up Database…", "Database Tasks", "Query Store", "Generate Scripts…", "Drop Database…"]
                  .allSatisfy(databaseTitles.contains) && databaseTitles.last == "Show Details", databaseTitles.joined(separator: " | "))
        let tableMenu = menu(customersItem)
        let tableTitles = tableMenu.items.map { $0.isSeparatorItem ? "—" : $0.title }
        check("sqlserver explorer: a table's menu opens it, scripts it, selects its rows, copies, renames, truncates and drops it",
              ["Open Table", "Structure", "Show DDL", "Select Top Rows", "Script As", "Show Dependencies", "Duplicate Table…", "Copy Qualified Name",
               "Rename Table…", "Truncate Table…", "Drop Table…", "Rebuild Indexes…", "Update Statistics…", "Copy Name", "Refresh"]
                  .allSatisfy(tableTitles.contains), tableTitles.joined(separator: " | "))
        let open = tableMenu.items.first { $0.title == "Open Table" }
        let rename = tableMenu.items.first { $0.title == "Rename Table…" }
        check("sqlserver explorer: its items are the window's commands, enabled as the window says",
              open?.target === controller && open.map(controller.validateMenuItem) == true && rename.map(controller.validateMenuItem) == true)
        if let scriptAs = tableMenu.items.first(where: { $0.title == "Script As" })?.submenu {
            explorer.menuNeedsUpdate(scriptAs)
            let kinds = scriptAs.items.map(\.title)
            check("sqlserver explorer: Script As ▸ lists what the table can be scripted as, as Structure's command",
                  kinds.contains("CREATE") && kinds.contains("DROP") && kinds.contains("SELECT") && !kinds.contains("ALTER")
                      && scriptAs.items.allSatisfy { $0.action == #selector(RelationalWindowController.scriptAs(_:)) }, kinds.joined(separator: ", "))
        }
        // A procedure, from the database's Programmability folder.
        guard let pugshop = pugshopItem.node else { return }
        let programmability = connection.explorerChildren[pugshop.id]?.first { $0.kind == "programmability" }
        if let programmability {
            await explorer.loadAndWait(programmability, in: connection)
            if let procedures = connection.explorerChildren[programmability.id]?.first(where: { $0.title == "Stored Procedures" }) {
                await explorer.loadAndWait(procedures, in: connection)
                if let procedure = connection.explorerChildren[procedures.id]?.first {
                    explorer.select([.node(connection.id, procedure)])
                    explorer.reload()
                    if let item = explorer.item(for: procedure.id, in: connection.id) {
                        let procedureTitles = titles(item)
                        check("sqlserver explorer: a procedure's menu runs it, changes it in a console and drops it",
                              ["Execute Procedure…", "Modify in Console", "Show DDL", "Drop Procedure…", "Rename Procedure…"].allSatisfy(procedureTitles.contains),
                              procedureTitles.joined(separator: " | "))
                    }
                }
            }
        }
    }

    /// The search across databases, a result revealed in the tree, and Reveal in Sidebar from a table's tab.
    private static func checkSampleSearch(controller: SQLServerWindowController, connection: RelationalOpenConnection, orders: RelationalExplorerNode) async {
        let explorer = controller.explorer
        let workspace = controller.workspace
        let id = connection.id
        controller.findInExplorer(nil)
        check("sqlserver explorer: Find in Explorer goes to the search field", controller.window?.firstResponder === explorer.searchField.currentEditor())
        explorer.searchFor("Order")
        await explorer.search.waitUntilDone()
        explorer.reload()
        let groups = explorer.childItems(of: nil)
        let group = groups.first { $0.connectionID == id }
        let results = group.map(explorer.childItems) ?? []
        let found = results.compactMap(\.node?.title)
        check("sqlserver explorer: the search finds objects in every database, under their connection's heading",
              found.contains("dbo.Orders") && found.contains("dbo.OrderLines") && found.contains("dbo.OrderNumbers") && group.map(explorer.isExpanded) == true,
              found.joined(separator: ", "))
        if let result = results.first(where: { $0.node?.title == "dbo.Orders" }), let cell = explorer.cell(for: result) {
            check("sqlserver explorer: a result says where it is", cell.detail.stringValue == "pugshop", cell.detail.stringValue)
            explorer.select([.node(id, orders)])
            controller.revealInSidebar(nil)
            let revealed = await waitFor { !explorer.search.isActive && explorer.item(for: orders.id, in: id) != nil
                && explorer.outline.selectedRow == explorer.item(for: orders.id, in: id).map(explorer.outline.row(forItem:)) }
            check("sqlserver explorer: Reveal in Sidebar ends the search and selects the result in the tree", revealed)
        }
        explorer.clearSearch()
        // From a table's tab: its table, wherever it is.
        let invoices = RelationalObjectRef(database: "pugshop", schema: "sales", name: "Invoices")
        workspace.openTable(invoices, in: connection)
        controller.revealInSidebar(nil)
        let fromTab = await waitFor { workspace.treeSelection?.node?.object == invoices }
        check("sqlserver explorer: Reveal in Sidebar finds the tab's table in the tree", fromTab, workspace.treeSelection?.node?.title ?? "nothing")
        workspace.closeTabs { _ in true }
    }

    /// Open Table, Select Top Rows, Modify in Console, Show Dependencies and Copy Qualified Name.
    private static func checkSampleCommands(controller: SQLServerWindowController, connection: RelationalOpenConnection, customers: RelationalExplorerNode,
                                            orders: RelationalExplorerNode, pugshop: RelationalExplorerNode) async {
        let explorer = controller.explorer
        let workspace = controller.workspace
        let id = connection.id
        explorer.select([.node(id, customers)])
        controller.copyQualifiedName(nil)
        check("sqlserver explorer: Copy Qualified Name writes the object's schema-qualified name, quoted as T-SQL needs",
              customers.object.map { NSPasteboard.general.string(forType: .string) == connection.dialect?.qualifiedName($0) } == true,
              NSPasteboard.general.string(forType: .string) ?? "")
        controller.openSelectedCollection(nil)
        check("sqlserver explorer: Open Table in New Tab opens the selected table", workspace.selectedTab?.table?.object == customers.object)
        workspace.closeTabs { _ in true }
        controller.selectTopRows(nil)
        let console = await waitFor { workspace.selectedTab?.console != nil }
        let script = workspace.selectedTab?.console?.script ?? ""
        check("sqlserver explorer: Select Top Rows opens a console with the table's first thousand rows' SELECT",
              console && script.contains("[dbo].[Customers]") && script.contains("1000") && workspace.selectedTab?.console?.database == "pugshop", script)
        workspace.closeTabs { _ in true }
        let procedure = connection.explorerChildren.values.flatMap { $0 }.first { $0.title == "dbo.usp_PlaceOrder" }
        if let procedure {
            explorer.select([.node(id, procedure)])
            check("sqlserver explorer: a procedure can be changed in a console, and its dependencies shown",
                  controller.canPerform(#selector(RelationalWindowController.modifyInConsole(_:)))
                      && controller.canPerform(#selector(RelationalWindowController.showDependencies(_:))))
            controller.modifyInConsole(nil)
            let opened = await waitFor { workspace.selectedTab?.console != nil }
            check("sqlserver explorer: Modify in Console opens the procedure's ALTER", opened
                  && workspace.selectedTab?.console?.script.hasPrefix("ALTER PROCEDURE [dbo].[usp_PlaceOrder]") == true,
                  workspace.selectedTab?.console?.script ?? "")
            workspace.closeTabs { _ in true }
            controller.showDependencies(nil)
            let sheet = await waitFor { RelationalDependenciesModel.shown?.isLoading == false }
            let model = RelationalDependenciesModel.shown
            check("sqlserver explorer: Show Dependencies shows what uses it, and says what it can't see",
                  sheet && model?.rows.isEmpty == true && model?.note?.contains("dynamic SQL") == true, model?.note ?? "no sheet")
            model?.close()
        }
        // What isn't possible is disabled.
        explorer.select([.node(id, pugshop)])
        check("sqlserver explorer: commands for tables are off for a database, and New Schema… is on",
              !controller.canPerform(#selector(RelationalWindowController.selectTopRows(_:)))
                  && !controller.canPerform(#selector(RelationalWindowController.truncateTable(_:)))
                  && controller.canPerform(#selector(RelationalWindowController.newSchema(_:)))
                  && controller.canPerform(#selector(RelationalWindowController.dropDatabase(_:))))
        if let system = connection.explorerChildren["databases"]?.first(where: { $0.kind == "systemDatabases" }) {
            await explorer.loadAndWait(system, in: connection)
        }
        if let master = connection.explorerChildren.values.flatMap({ $0 }).first(where: { $0.kind == "database" && $0.title == "master" }) {
            explorer.select([.node(id, master)])
            check("sqlserver explorer: a system database can't be dropped", !controller.canPerform(#selector(RelationalWindowController.dropDatabase(_:))))
        }
    }

    /// The Details pane's properties, dependencies, extended properties and a statistic's histogram.
    private static func checkSampleDetails(controller: SQLServerWindowController, connection: RelationalOpenConnection, customers: RelationalExplorerNode) async {
        let workspace = controller.workspace
        controller.explorer.select([.node(connection.id, customers)])
        workspace.inspector.show("explorer.details")
        let model = workspace.areaState("explorer.details") { RelationalDetailsModel() }
        await model.load(.node(connection.id, customers), connection: connection, force: true)
        check("sqlserver explorer: the Details pane reads the selected table's details and dependencies",
              model.details?.object.ref == customers.object && model.dependencies?.note?.contains("dynamic SQL") == true,
              model.detailsError ?? model.dependenciesError ?? "")
        let properties = SQLServerPropertiesModel(node: customers, connection: connection)
        await properties.load()
        check("sqlserver explorer: a table's extended properties are read, its description first",
              properties.savedDescription == "Everyone who has bought something" && properties.others.map(\.name) == ["Owner"], properties.problem ?? "")
        properties.description = "Everyone who has bought something (puggledb_t_note)"
        if let review = properties.review(SQLServerExtendedProperties.descriptionName, to: properties.description, title: "Save the description") {
            check("sqlserver explorer: a description is saved by T-SQL shown first, which adds or updates MS_Description",
                  review.change.script.contains("sp_updateextendedproperty") && review.change.script.contains("sp_addextendedproperty")
                      && review.change.script.contains("N'Customers'"), review.change.script)
            SampleSQLServer.recorder.clear()
            let ran = await review.run()
            check("sqlserver explorer: …and runs in the table's database", ran && SampleSQLServer.recorder.requests.contains { $0.sql.contains("puggledb_t_note") && $0.database == "pugshop" },
                  review.problem ?? "")
        }
        let statistic = SQLServerStatisticModel(name: "PK_Customers", object: customers.object ?? RelationalObjectRef(database: "", schema: "", name: ""),
                                                connection: connection)
        await statistic.load()
        check("sqlserver explorer: an index's statistics show its histogram and density",
              statistic.details?.histogram.count == 6 && statistic.details?.statistic.origin == .index
                  && statistic.details?.densityVector?.first?.columns == "CustomerID", statistic.problem ?? "")
        workspace.inspector.isShown = false
    }

    /// The sheets that show their SQL: rename, new schema and database, duplicate (each run against the made-up
    /// server), and drop and truncate (looked at, then cancelled).
    private static func checkSampleSheets(controller: SQLServerWindowController, connection: RelationalOpenConnection, customers: RelationalExplorerNode,
                                          orders: RelationalExplorerNode, pugshop: RelationalExplorerNode) async {
        let explorer = controller.explorer
        let workspace = controller.workspace
        let id = connection.id

        // Rename.
        explorer.select([.node(id, customers)])
        workspace.openTable(customers.object!, in: connection)
        explorer.select([.node(id, customers)])
        controller.renameTable(nil)
        if let flow = RelationalFormFlow.shown, let form = flow.form as? RelationalExplorerNameForm {
            check("sqlserver explorer: Rename asks for the new name, and won't take the old one", form.original == "Customers" && form.problem != nil)
            form.name = "puggledb_t_customers"
            flow.showReview()
            let written = await waitFor { flow.review?.change.statements.isEmpty == false }
            let script = flow.review?.change.script ?? ""
            check("sqlserver explorer: Rename shows the T-SQL that renames the table", written && script.contains("sp_rename") && script.contains("puggledb_t_customers"),
                  script)
            SampleSQLServer.recorder.clear()
            let ran = await flow.review?.run() ?? false
            check("sqlserver explorer: …runs it, and closes the tabs showing the old name", ran
                  && SampleSQLServer.recorder.sentSQL.contains { $0.contains("sp_rename") } && workspace.tabs.isEmpty, flow.review?.problem ?? "")
            if RelationalFormFlow.shown === flow { flow.close() }
        } else {
            check("sqlserver explorer: Rename asks for the new name, and won't take the old one", false)
        }

        // New Schema.
        explorer.select([.node(id, pugshop)])
        controller.newSchema(nil)
        if let flow = RelationalFormFlow.shown, let form = flow.form as? RelationalExplorerNameForm {
            form.name = "puggledb_t_reports"
            form.extra = "dbo"
            let preview = form.schemaChange(dialect: connection.dialect!, database: "pugshop").script
            check("sqlserver explorer: New Schema… shows its CREATE SCHEMA, with the owner", preview.contains("CREATE SCHEMA [puggledb_t_reports]")
                  && preview.contains("AUTHORIZATION [dbo]"), preview)
            SampleSQLServer.recorder.clear()
            let ran = await flow.runNow()
            check("sqlserver explorer: …and makes it in the selected database", ran
                  && SampleSQLServer.recorder.requests.contains { $0.sql.contains("CREATE SCHEMA [puggledb_t_reports]") && $0.database == "pugshop" },
                  flow.running?.problem ?? "")
            if RelationalFormFlow.shown === flow { flow.close() }
        }

        // New Database.
        explorer.select([.connection(id)])
        controller.addDatabase(nil)
        if let flow = RelationalFormFlow.shown, let form = flow.form as? RelationalExplorerNameForm {
            form.name = "pugshop"
            check("sqlserver explorer: New Database… won't take a name the server has", form.problem?.contains("already") == true, form.problem ?? "")
            form.name = "puggledb_t_shop"
            SampleSQLServer.recorder.clear()
            let ran = await flow.runNow()
            check("sqlserver explorer: New Database… runs CREATE DATABASE on its own", ran
                  && SampleSQLServer.recorder.sentSQL.contains { $0.hasPrefix("CREATE DATABASE [puggledb_t_shop]") }, flow.running?.problem ?? "")
            if RelationalFormFlow.shown === flow { flow.close() }
        }

        // Drop, with what points at it.
        explorer.select([.node(id, orders)])
        controller.dropTable(nil)
        if let state = RelationalChangeState.shown {
            let read = await waitFor { state.warning?.hasPrefix("Reading") == false }
            check("sqlserver explorer: Drop Table… shows its DROP, the foreign keys that point at it and what dynamic SQL hides, and asks for the name",
                  read && state.change.script.contains("DROP TABLE [dbo].[Orders]") && state.warning?.contains("dbo.OrderLines (FK_OrderLines_Orders)") == true
                      && state.warning?.contains("dynamic SQL") == true && state.confirmName == "Orders" && !state.canRun,
                  (state.warning ?? "") + " " + state.change.script)
            state.close()
        } else {
            check("sqlserver explorer: Drop Table… shows its DROP, the foreign keys that point at it and what dynamic SQL hides, and asks for the name", false)
        }

        // Truncate.
        explorer.select([.node(id, customers)])
        controller.truncateTable(nil)
        if let state = RelationalChangeState.shown {
            let warned = await waitFor { state.warning != nil }
            check("sqlserver explorer: Truncate Table… shows its TRUNCATE, warns about the foreign keys that stop it, and asks for the name",
                  warned && state.change.script.contains("TRUNCATE TABLE [dbo].[Customers]") && state.warning?.contains("dbo.Orders") == true
                      && state.confirmName == "Customers", state.change.script)
            state.close()
        }

        // Duplicate.
        controller.duplicateTable(nil)
        if let flow = RelationalFormFlow.shown, let form = flow.form as? RelationalDuplicateForm {
            check("sqlserver explorer: Duplicate Table… suggests a name beside the table", form.name == "Customers_copy")
            form.name = "puggledb_t_customers_copy"
            flow.showReview()
            let written = await waitFor { flow.review?.change.statements.isEmpty == false }
            let script = flow.review?.change.script ?? ""
            let copy = connection.dialect?.qualifiedName(RelationalObjectRef(database: "pugshop", schema: "dbo", name: "puggledb_t_customers_copy")) ?? ""
            check("sqlserver explorer: Duplicate shows the copy's CREATE TABLE, keys, rows and indexes, in one transaction",
                  written && script.contains("CREATE TABLE [dbo].[puggledb_t_customers_copy]") && script.contains("INSERT INTO \(copy) (")
                      && script.contains("PK_puggledb_t_customers_copy") && script.hasPrefix("SET XACT_ABORT ON;\nGO\n\nBEGIN TRANSACTION;\nGO\n"), script)
            SampleSQLServer.recorder.clear()
            let ran = await flow.review?.run() ?? false
            check("sqlserver explorer: …and runs it", ran && SampleSQLServer.recorder.sentSQL.contains { $0.contains("INSERT INTO \(copy) (") },
                  flow.review?.problem ?? "")
            if RelationalFormFlow.shown === flow { flow.close() }
        }
        workspace.closeTabs { _ in true }
    }

    // MARK: On a real server

    static func checkSQLServerExplorer(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        guard let session = connection.session else { return }
        _ = controller.explorer.view
        let database = "puggledb_t_explorer"
        let drop = "IF DB_ID(N'\(database)') IS NOT NULL BEGIN ALTER DATABASE [\(database)] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [\(database)]; END"
        _ = try? await session.execute(drop, in: "master")
        await checkLiveExplorer(controller: controller, connection: connection, session: session, database: database)
        // Nothing left but what was there.
        controller.workspace.closeTabs { _ in true }
        controller.explorer.clearSearch()
        controller.explorer.select([.connection(connection.id)])
        _ = try? await session.execute(drop, in: "master")
        controller.explorer.noteDatabasesChanged(on: connection)
    }

    /// Whether an object is in a database (`OBJECT_ID` isn't NULL).
    private static func exists(_ object: String, in database: String, session: any RelationalSession) async -> Bool {
        guard let result = try? await session.query("SELECT OBJECT_ID(N'\(object)') AS id", in: database), let row = result.rows.first,
              let value = row.first else { return false }
        return value != nil
    }

    /// The live checks, in a scratch database of their own made with the New Database sheet (which the caller drops).
    private static func checkLiveExplorer(controller: SQLServerWindowController, connection: RelationalOpenConnection, session: any RelationalSession,
                                          database: String) async {
        let explorer = controller.explorer
        let workspace = controller.workspace
        let id = connection.id
        explorer.select([.connection(id)])
        controller.addDatabase(nil)
        guard let flow = RelationalFormFlow.shown, let form = flow.form as? RelationalExplorerNameForm else {
            check("sqlserver explorer: New Database… makes a database on the server, and the explorer lists it", false)
            return
        }
        form.name = database
        let made = await flow.runNow()
        if RelationalFormFlow.shown === flow { flow.close() }
        let listed = await waitFor(20) { connection.database(database) != nil }
        check("sqlserver explorer: New Database… makes a database on the server, and the explorer lists it", made && listed, flow.running?.problem ?? "")
        guard listed else { return }
        let setup = """
            CREATE TABLE dbo.puggledb_t_owners (OwnerID int IDENTITY(1,1) NOT NULL CONSTRAINT PK_puggledb_t_owners PRIMARY KEY, Name nvarchar(60) NOT NULL);
            CREATE TABLE dbo.puggledb_t_pets (PetID int IDENTITY(1,1) NOT NULL CONSTRAINT PK_puggledb_t_pets PRIMARY KEY, OwnerID int NOT NULL
                CONSTRAINT FK_puggledb_t_pets_owners REFERENCES dbo.puggledb_t_owners (OwnerID), Name nvarchar(60) NOT NULL);
            INSERT INTO dbo.puggledb_t_owners (Name) VALUES (N'Ada'), (N'Grace'), (N'Linus');
            INSERT INTO dbo.puggledb_t_pets (OwnerID, Name) VALUES (1, N'Biscuit'), (1, N'Pickle'), (2, N'Mochi');
            CREATE STATISTICS puggledb_t_pet_names ON dbo.puggledb_t_pets (Name) WITH FULLSCAN;
            """
        do {
            _ = try await session.execute(setup, in: database)
            _ = try await session.execute("""
                CREATE VIEW dbo.puggledb_t_pet_owners AS
                SELECT p.Name AS Pet, o.Name AS Owner FROM dbo.puggledb_t_pets AS p JOIN dbo.puggledb_t_owners AS o ON o.OwnerID = p.OwnerID
                """, in: database)
        } catch {
            check("sqlserver explorer: the scratch database gets its tables", false, OpenConnection.message(error))
            return
        }
        // The search finds a table, and reveals it in the tree through its ancestors.
        explorer.searchFor("puggledb_t_pets")
        await explorer.search.waitUntilDone(timeout: .seconds(30))
        explorer.reload()
        let result = explorer.childItems(of: nil).first { $0.connectionID == id }.map(explorer.childItems)?
            .first { $0.node?.kind == "table" && $0.node?.title == "dbo.puggledb_t_pets" }
        check("sqlserver explorer: the search finds a table in any database", result != nil)
        guard let pets = result?.node, let petsRef = pets.object else { return }
        let revealed = await explorer.reveal(pets, in: connection)
        check("sqlserver explorer: a search result is revealed in the tree, its ancestors opened",
              revealed && workspace.treeSelection?.node?.id == pets.id && explorer.item(for: pets.id, in: id) != nil)
        // The Details pane: extended properties, a statistic's histogram, what uses the table.
        let properties = SQLServerPropertiesModel(node: pets, connection: connection)
        await properties.load()
        if let review = properties.review(SQLServerExtendedProperties.descriptionName, to: "Pets and who they belong to", title: "Save") {
            let saved = await review.run()
            await properties.load()
            check("sqlserver explorer: a table's description is saved as MS_Description and read back",
                  saved && properties.savedDescription == "Pets and who they belong to", review.problem ?? properties.problem ?? "")
        }
        let statistic = SQLServerStatisticModel(name: "puggledb_t_pet_names", object: petsRef, connection: connection)
        await statistic.load()
        check("sqlserver explorer: a statistic's histogram is read", statistic.details?.histogram.isEmpty == false, statistic.problem ?? "")
        let model = workspace.areaState("explorer.details") { RelationalDetailsModel() }
        await model.load(.node(id, pets), connection: connection, force: true)
        let usedBy = model.dependencies?.usedBy.map(\.name) ?? []
        check("sqlserver explorer: the Details pane lists what uses the table", usedBy.contains("puggledb_t_pet_owners"),
              model.dependenciesError ?? usedBy.joined(separator: ", "))
        // Select Top Rows, through the scripting layer's SELECT.
        controller.selectTopRows(nil)
        let opened = await waitFor(10) { workspace.selectedTab?.console != nil }
        check("sqlserver explorer: Select Top Rows opens the table's SELECT TOP (1000) with its columns named",
              opened && workspace.selectedTab?.console?.script.contains("TOP (1000)") == true && workspace.selectedTab?.console?.script.contains("[Name]") == true,
              workspace.selectedTab?.console?.script ?? "")
        workspace.closeTabs { _ in true }
        // Rename, through the scripting layer's plan.
        explorer.select([.node(id, pets)])
        controller.renameTable(nil)
        if let flow = RelationalFormFlow.shown, let form = flow.form as? RelationalExplorerNameForm {
            form.name = "puggledb_t_animals"
            flow.showReview()
            _ = await waitFor(20) { flow.review?.change.statements.isEmpty == false || flow.review?.warning?.hasPrefix("The rename") == true }
            let ran = await flow.review?.run() ?? false
            let renamed = await exists("dbo.puggledb_t_animals", in: database, session: session)
            check("sqlserver explorer: Rename runs the scripting layer's plan, and the table has its new name", ran && renamed,
                  flow.review?.problem ?? flow.review?.warning ?? "")
            if RelationalFormFlow.shown === flow { flow.close() }
        }
        // A table made elsewhere shows once the window checks for changes.
        await explorer.checkForChanges(force: true)
        _ = try? await session.execute("CREATE TABLE dbo.puggledb_t_late (ID int NOT NULL)", in: database)
        await explorer.checkForChanges(force: true)
        let late = await waitFor(20) { explorer.loadedNodes(in: connection).contains { $0.title == "dbo.puggledb_t_late" } }
        check("sqlserver explorer: a table made elsewhere shows once the window comes forward and finds the change", late)
        // Drop, with what points at it, through the scripting layer's plan.
        guard let owners = explorer.loadedNodes(in: connection).first(where: { $0.title == "dbo.puggledb_t_owners" && $0.kind == "table" }) else {
            check("sqlserver explorer: Drop Table… lists the foreign keys that point at the table, and offers to drop them", false)
            return
        }
        explorer.select([.node(id, owners)])
        controller.dropTable(nil)
        guard let state = RelationalChangeState.shown else { return }
        _ = await waitFor(20) { state.warning?.hasPrefix("Reading") == false }
        check("sqlserver explorer: Drop Table… lists the foreign keys that point at the table, and offers to drop them",
              state.options.contains { $0.id == "fks" } && state.warning?.contains("puggledb_t_animals") == true, state.warning ?? "")
        if let index = state.options.firstIndex(where: { $0.id == "fks" }) { state.options[index].isOn = true }
        state.typedName = "puggledb_t_owners"
        let ran = await state.run()
        let gone = await !exists("dbo.puggledb_t_owners", in: database, session: session)
        check("sqlserver explorer: …and drops it with them, in one transaction", ran && gone, state.problem ?? state.change.script)
        if RelationalChangeState.shown === state { state.close() }
    }
}
#endif
