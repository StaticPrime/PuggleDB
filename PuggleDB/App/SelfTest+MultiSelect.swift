#if DEBUG
import AppKit
import PuggleDBKit

/// Several rows selected in a sidebar (Shift-click, ⌘-click) and acted on together, in every kind's window. The full
/// self-test runs these checks last; `-DBSelfTestMultiSelect YES` (with `-DBSelfTest YES`) runs only them. They use the
/// in-memory samples and files of their own only: MongoDB's sample server (collections in a database of their own,
/// dropped by the checks), the made-up PostgreSQL server (which runs no SQL: its reviews are read and closed), the
/// made-up SQL Server, the Redis sample (databases 4, 9 and 10, flushed by the checks), and a SQLite database file made
/// in the app's container and removed after, and the made-up DynamoDB account (SelfTest+DynamoDB.swift). Check names
/// start with "multiselect ". MariaDB's (MySQL windows') run against a live server, as the MariaDB self-test's
/// "multiselect" area (SelfTest+MariaDBLive.swift).
extension SelfTest {
    static func checkMultiSelect(app: AppModel, from mongoWindow: MainWindowController) async {
        // The MongoDB window holds a connection, so the other kinds' windows open beside it rather than in its place.
        guard let mongo = app.library.connections.first(where: { $0.kind == .mongoDB }) else {
            check("multiselect: the sample MongoDB connection is there", false)
            return
        }
        let open = mongoWindow.workspace.connect(mongo)
        check("multiselect: the sample MongoDB connection connects", await waitFor(20) { open.session != nil && open.databases != nil }, "\(open.state)")
        if checks(.mongoDB) { await checkMongoMultiSelect(window: mongoWindow, connection: open) }
        // Only the made-up servers: Truncate, Drop and Flush are reviewed or run here.
        if checks(.postgreSQL), DebugLaunchOptions.usesSamplePostgres {
            mongoWindow.bringForward()
            await checkPostgresMultiSelect(app: app, from: mongoWindow)
        }
        if checks(.sqlServer), DebugLaunchOptions.usesSampleSQLServer {
            mongoWindow.bringForward()
            await checkRelationalMultiSelect(app: app, from: mongoWindow)
        }
        if checks(.redis), DebugLaunchOptions.usesSampleRedis {
            mongoWindow.bringForward()
            await checkRedisMultiSelect(app: app, from: mongoWindow)
        }
        if checks(.sqlite) {
            mongoWindow.bringForward()
            await checkSQLiteMultiSelect(app: app, from: mongoWindow)
        }
        if checks(.dynamoDB) {
            mongoWindow.bringForward()
            await checkDynamoDBMultiSelect(app: app, from: mongoWindow)
        }
        MenuBuilder.follow(.mongoDB)
        mongoWindow.bringForward()
    }

    // MARK: MongoDB

    private static func checkMongoMultiSelect(window controller: MainWindowController, connection open: OpenConnection) async {
        typealias W = MainWindowController
        guard let session = open.session, let window = controller.window else { return }
        let workspace = controller.workspace
        let tree = controller.connectionTree
        let id = open.id
        let database = "puggledb_selftest_multiselect"
        let namespaces = ["alpha", "beta", "gamma"].map { CollectionNamespace(database: database, collection: $0) }
        for (index, namespace) in namespaces.enumerated() {
            let documents: [BSONDocument] = [["n": .int32(Int32(index))], ["n": .int32(Int32(index + 10))]]
            _ = try? await session.insert(try RawDocumentBatch(documents), into: namespace, options: WriteOptions())
        }
        await open.loadDatabases()
        await open.database(database)?.loadCollections()
        let listed = open.database(database)?.collections?.map(\.name) ?? []
        guard ["alpha", "beta", "gamma"].allSatisfy(listed.contains) else {
            check("multiselect mongodb: three collections are made to select", false, listed.joined(separator: ", "))
            return
        }
        let rows = namespaces.map { TreeSelection.collection(id, $0) }

        // Selecting several.
        tree.select(rows)
        check("multiselect mongodb: three collections are selected in the tree, the last one clicked leading",
              workspace.treeSelections == rows && workspace.treeSelection == rows.last && tree.selectedItems.count == 3,
              "\(workspace.treeSelections.count) in the workspace, \(tree.selectedItems.count) in the tree")
        check("multiselect mongodb: one of them leading keeps them all selected, and a row outside them is selected alone", {
            workspace.treeSelection = rows[0]
            let kept = workspace.treeSelections == rows
            workspace.treeSelection = .database(id, database)
            return kept && workspace.treeSelections.isEmpty
        }())
        tree.select(rows)

        // The tree's menu for them.
        let menu = NSMenu()
        tree.buildSeveral(menu, rows: tree.selectedItems)
        let titles = menu.items.map { $0.isSeparatorItem ? "—" : $0.title }
        check("multiselect mongodb: their menu exports, copies, refreshes, clears and drops the three",
              titles == ["Export 3 Collections…", "Copy 3 Collections", "—", "Refresh", "Copy Names", "Copy Namespaces", "—", "Clear 3 Collections…",
                         "Drop 3 Collections…"], titles.joined(separator: " | "))
        let names = menu.items.first { $0.title == "Copy Names" }?.representedObject as? String
        check("multiselect mongodb: Copy Names copies each name", Set(names?.split(separator: "\n").map(String.init) ?? []) == ["alpha", "beta", "gamma"],
              names ?? "")

        // The window's commands for them.
        check("multiselect mongodb: Export, Copy, Clear and Drop work on several collections",
              isEnabled(#selector(W.exportTreeSelection(_:)), in: window) && isEnabled(#selector(W.copyCollections(_:)), in: window)
                  && isEnabled(#selector(W.clearCollection(_:)), in: window) && isEnabled(#selector(W.dropCollection(_:)), in: window))
        check("multiselect mongodb: commands for one collection wait until one is selected",
              !isEnabled(#selector(W.renameCollection(_:)), in: window) && !isEnabled(#selector(W.showIndexes(_:)), in: window)
                  && !isEnabled(#selector(W.openSelectedCollection(_:)), in: window) && !isEnabled(#selector(W.dropDatabase(_:)), in: window))
        MenuBuilder.follow(.mongoDB)
        if let drop = menuBarItem(#selector(W.dropCollection(_:))) {
            _ = controller.validateMenuItem(drop)
            let several = drop.title
            tree.select([rows[0]])
            _ = controller.validateMenuItem(drop)
            check("multiselect mongodb: the menu bar says how many it drops, and goes back with one selected",
                  several == "Drop 3 Collections…" && drop.title == "Drop Collection…", several + " / " + drop.title)
            tree.select(rows)
        }
        let source = controller.severalExportSource()
        check("multiselect mongodb: Export takes every collection selected, named for their database",
              source?.choices.count == 1 && source?.choices.first?.title == "The 3 collections selected" && source?.name == database,
              "\(source?.choices.map(\.title) ?? []) \(source?.name ?? "")")
        check("multiselect mongodb: collections of two databases are exported to files named with their databases",
              ExportSheetState.listName(CollectionNamespace(database: "shop", collection: "orders"),
                                   among: [CollectionNamespace(database: "shop", collection: "orders"), CollectionNamespace(database: "petclinic", collection: "orders")])
                  == "shop.orders"
                  && ExportSheetState.listName(namespaces[0], among: namespaces) == "alpha")

        // Copy, and a drag of several rows read as one.
        controller.copyCollections(nil)
        check("multiselect mongodb: Copy puts the three on the clipboard", Set(CollectionClipboard.read()?.namespaces ?? []) == Set(namespaces))
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("com.pugglesoft.puggledb.selftest.multiselect"))
        pasteboard.clearContents()
        pasteboard.writeObjects([CollectionClipboard(connection: open, namespaces: [namespaces[0]], database: database).pasteboardItem,
                                 CollectionClipboard(connection: open, namespaces: [namespaces[1], namespaces[0]], database: database).pasteboardItem])
        let dragged = CollectionClipboard.read(from: pasteboard)
        check("multiselect mongodb: several rows dragged together are read as one, each collection once",
              dragged?.namespaces == [namespaces[0], namespaces[1]] && dragged?.database == nil, "\(dragged?.namespaces ?? [])")
        pasteboard.clearContents()

        // Refresh reads their database's collections again.
        _ = try? await session.insert(try RawDocumentBatch([["n": .int32(1)]]), into: CollectionNamespace(database: database, collection: "delta"),
                                      options: WriteOptions())
        tree.refreshSelection()
        check("multiselect mongodb: Refresh with several collections selected lists their database again",
              await waitFor(5) { open.database(database)?.collections?.contains { $0.name == "delta" } == true })
        tree.select(rows)

        // Clear, after asking once.
        controller.clearCollection(nil)
        let asked = await answerFrontAlert(on: window)
        let emptied = await waitFor(10) {
            window.attachedSheet != nil
        }
        var counts: [Int] = []
        for namespace in namespaces { counts.append((try? await session.count(of: namespace, spec: QuerySpec())) ?? -1) }
        check("multiselect mongodb: Clear asks once, naming them, then empties every collection",
              asked?.contains("Delete every document in 3 collections?") == true && asked?.contains("alpha, beta and gamma") == true && emptied
                  && counts == [0, 0, 0], "\(asked ?? "no question") \(counts)")
        let told = await answerFrontAlert(on: window)
        check("multiselect mongodb: …and says how many documents went", told?.contains("6 documents were deleted from 3 collections.") == true, told ?? "")

        // Drop two, after asking once.
        tree.select(Array(rows.prefix(2)))
        controller.dropCollection(nil)
        let dropQuestion = await answerFrontAlert(on: window)
        let dropped = await waitFor(10) {
            let names = open.database(database)?.collections?.map(\.name) ?? []
            return !names.contains("alpha") && !names.contains("beta") && names.contains("gamma")
        }
        check("multiselect mongodb: Drop asks once, then drops the collections selected and no other",
              dropQuestion?.contains("Drop 2 collections?") == true && dropped, dropQuestion ?? "no question")
        check("multiselect mongodb: …and their database is selected", await waitFor { workspace.treeSelection == .database(id, database) && workspace.treeSelections.isEmpty })

        // Rows of a database and a collection: only what works on any rows.
        tree.select([.database(id, database), .collection(id, namespaces[2])])
        let mixed = NSMenu()
        tree.buildSeveral(mixed, rows: tree.selectedItems)
        check("multiselect mongodb: a database selected with a collection offers Refresh and Copy Names only",
              mixed.items.map(\.title) == ["Refresh", "Copy Names"], mixed.items.map(\.title).joined(separator: " | "))
        check("multiselect mongodb: …and Export, Clear and Drop wait",
              !isEnabled(#selector(W.exportTreeSelection(_:)), in: window) && !isEnabled(#selector(W.clearCollection(_:)), in: window)
                  && !isEnabled(#selector(W.dropCollection(_:)), in: window))

        // Clean up.
        for name in ["gamma", "delta"] { try? await session.dropCollection(CollectionNamespace(database: database, collection: name)) }
        workspace.treeSelection = .connection(id)
        await open.loadDatabases()
    }

    // MARK: PostgreSQL

    private static func checkPostgresMultiSelect(app: AppModel, from mongoWindow: MainWindowController) async {
        typealias P = PostgresWindowController
        guard let mongoNSWindow = mongoWindow.window else { return }
        let saved = SamplePostgres.connection("Self-Test Multi-Select PostgreSQL", color: .teal)
        try? await app.library.save(saved, secrets: ConnectionSecrets())
        guard let controller = app.connect([saved], from: mongoNSWindow, inNewWindow: false) as? PostgresWindowController, let window = controller.window,
              let connection = controller.workspace.connection(saved.id) else {
            check("multiselect postgresql: the made-up server opens in a PostgreSQL window", false)
            await app.library.delete([saved.id])
            return
        }
        MenuBuilder.follow(.postgreSQL)
        let workspace = controller.workspace
        let explorer = controller.explorer
        let id = connection.id
        guard await waitFor(20, { connection.session != nil && connection.databases != nil }), let pugshop = connection.database("pugshop") else {
            check("multiselect postgresql: the made-up server connects", false, "\(connection.state)")
            controller.window?.close()
            await app.library.delete([saved.id])
            return
        }
        await pugshop.loadSchemas()
        await pugshop.schema("public")?.loadObjects()
        await pugshop.schema("audit")?.loadObjects()
        func ref(_ schema: String, _ name: String) -> PGRelationRef { PGRelationRef(database: "pugshop", schema: schema, name: name) }
        let customers = ref("public", "customers"), orders = ref("public", "orders"), changes = ref("audit", "changes")
        let view = ref("public", "active_customers"), sequence = ref("public", "orders_id_seq")
        let tables = [customers, orders, changes].map { PostgresTreeSelection.relation(id, $0) }

        // Selecting several, and the explorer telling the workspace.
        explorer.select(tables)
        check("multiselect postgresql: three tables of two schemas are selected in the explorer and the workspace",
              workspace.treeSelections == tables && workspace.treeSelection == tables.last && explorer.selectedItems.count == 3,
              "\(workspace.treeSelections.count) in the workspace, \(explorer.selectedItems.count) in the explorer")
        if let row = explorer.selectedItems.firstIndex(where: { $0.selection == tables[1] }).map({ explorer.outline.row(forItem: explorer.selectedItems[$0]) }) {
            explorer.outline.deselectRow(row)
            let two = workspace.treeSelections
            check("multiselect postgresql: a row taken out of the selection (⌘-click) leaves the workspace with the others",
                  Set(two) == [tables[0], tables[2]] && workspace.treeSelection.map(two.contains) == true, "\(two)")
            if let other = explorer.selectedItems.first.map({ explorer.outline.row(forItem: $0) }) {
                explorer.outline.deselectRow(other)
                check("multiselect postgresql: …and with one left, it's the selection", workspace.treeSelections.isEmpty
                      && workspace.treeSelection == explorer.selectedItems.first?.selection && explorer.selectedItems.count == 1)
            }
        }
        explorer.select(tables)

        // The explorer's menu for them.
        let menu = NSMenu()
        explorer.buildSeveral(menu, rows: explorer.selectedItems)
        let titles = menu.items.map { $0.isSeparatorItem ? "—" : $0.title }
        check("multiselect postgresql: their menu exports, copies, refreshes, truncates and drops the three",
              titles == ["Export 3 Tables…", "Copy 3 Tables", "—", "Refresh", "Copy Names", "Copy Qualified Names", "—", "Truncate 3 Tables…", "Drop 3 Tables…"],
              titles.joined(separator: " | "))
        let qualified = menu.items.first { $0.title == "Copy Qualified Names" }?.representedObject as? String
        check("multiselect postgresql: Copy Qualified Names copies each with its schema",
              Set(qualified?.split(separator: "\n").map(String.init) ?? []) == ["public.customers", "public.orders", "audit.changes"], qualified ?? "")

        // The window's commands for them.
        check("multiselect postgresql: Export, Copy, Dump, Truncate and Drop work on several tables",
              isEnabled(#selector(P.exportExplorerSelection(_:)), in: window) && isEnabled(#selector(P.exportDocuments(_:)), in: window)
                  && isEnabled(#selector(P.copyTables(_:)), in: window) && isEnabled(#selector(P.dumpToSQLFile(_:)), in: window)
                  && isEnabled(#selector(P.truncateTable(_:)), in: window) && isEnabled(#selector(P.dropRelation(_:)), in: window)
                  && isEnabled(#selector(P.dropTable(_:)), in: window))
        check("multiselect postgresql: commands for one object wait until one is selected",
              !isEnabled(#selector(P.showStructure(_:)), in: window) && !isEnabled(#selector(P.renameRelation(_:)), in: window)
                  && !isEnabled(#selector(P.vacuumTable(_:)), in: window) && !isEnabled(#selector(P.duplicateTable(_:)), in: window)
                  && !isEnabled(#selector(P.pasteTables(_:)), in: window) && !isEnabled(#selector(P.dropSchema(_:)), in: window))
        if let truncate = menuBarItem(#selector(P.truncateTable(_:))), let copy = menuBarItem(#selector(P.copyTables(_:))) {
            _ = controller.validateMenuItem(truncate)
            _ = controller.validateMenuItem(copy)
            let several = [truncate.title, copy.title]
            explorer.select([tables[0]])
            _ = controller.validateMenuItem(truncate)
            check("multiselect postgresql: the menu bar says how many it truncates and copies, and goes back with one selected",
                  several == ["Truncate 3 Tables…", "Copy 3 Tables"] && truncate.title == "Truncate Table…",
                  several.joined(separator: ", ") + " / " + truncate.title)
            explorer.select(tables)
        }
        check("multiselect postgresql: Import aims at the database the tables share, the table chosen in the sheet",
              controller.severalRowsPlace == .database(id, "pugshop"))
        if case .relations(let refs)? = controller.severalDumpScope?.scope {
            check("multiselect postgresql: Dump writes the tables selected", Set(refs) == [customers, orders, changes])
        } else {
            check("multiselect postgresql: Dump writes the tables selected", false)
        }
        let export = controller.exportSeveralRelations()
        check("multiselect postgresql: Export takes every table selected, a file each",
              export?.choices.first?.title == "3 tables, a file each" && export?.name == "tables" && window.attachedSheet != nil,
              "\(export?.choices.map(\.title) ?? []) \(export?.name ?? "")")
        await endTransferSheets(on: window)

        // Copy, and a drag of several rows read as one.
        controller.copyTables(nil)
        check("multiselect postgresql: Copy puts the three on the clipboard", Set(PostgresTableClipboard.read()?.tables ?? []) == [customers, orders, changes])
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("com.pugglesoft.puggledb.selftest.multiselect"))
        pasteboard.clearContents()
        pasteboard.writeObjects([PostgresTableClipboard(connection: connection, tables: [customers]).pasteboardItem,
                                 PostgresTableClipboard(connection: connection, tables: [orders, customers]).pasteboardItem])
        check("multiselect postgresql: several rows dragged together are read as one, each table once",
              PostgresTableClipboard.read(from: pasteboard)?.tables == [customers, orders])
        pasteboard.clearContents()

        // Truncate: one statement for them all, one review.
        controller.truncateTable(nil)
        if let review = PostgresChangeState.shown, await waitFor(5, { window.attachedSheet != nil }) {
            let statement = review.change.statements.first ?? ""
            check("multiselect postgresql: Truncate reviews one TRUNCATE of the three, no name to type",
                  review.title == "Delete every row in 3 tables?" && review.change.statements.count == 1 && statement.hasPrefix("TRUNCATE ")
                      && ["public.customers", "public.orders", "audit.changes"].allSatisfy(statement.contains) && review.confirmName == nil,
                  review.title + " / " + statement)
            if let restart = review.options.firstIndex(where: { $0.id == "restart" }) { review.options[restart].isOn = true }
            check("multiselect postgresql: …with RESTART IDENTITY when chosen", review.change.statements.first?.contains("RESTART IDENTITY") == true,
                  review.change.statements.first ?? "")
            review.close()
            _ = await waitFor { window.attachedSheet == nil }
        } else {
            check("multiselect postgresql: Truncate opens its review", false)
        }

        // Drop: a table, a view and a sequence, views first and sequences last, in one transaction.
        let objects = [customers, view, sequence].map { PostgresTreeSelection.relation(id, $0) }
        explorer.select(objects)
        let objectsMenu = NSMenu()
        explorer.buildSeveral(objectsMenu, rows: explorer.selectedItems)
        let objectTitles = objectsMenu.items.map { $0.isSeparatorItem ? "—" : $0.title }
        check("multiselect postgresql: a table, a view and a sequence are dropped together, not truncated or exported",
              objectTitles == ["Refresh", "Copy Names", "Copy Qualified Names", "—", "Drop 3 Objects…"]
                  && !isEnabled(#selector(P.truncateTable(_:)), in: window) && !isEnabled(#selector(P.dropTable(_:)), in: window)
                  && !isEnabled(#selector(P.exportDocuments(_:)), in: window) && isEnabled(#selector(P.dropRelation(_:)), in: window),
              objectTitles.joined(separator: " | "))
        controller.dropRelation(nil)
        if let review = PostgresChangeState.shown, await waitFor(5, { window.attachedSheet != nil }) {
            check("multiselect postgresql: Drop reviews a DROP for each kind, views first and sequences last, in one transaction",
                  review.title == "Drop 3 objects?" && review.confirmName == nil && review.change.mode == .together
                      && review.change.statements == ["DROP VIEW IF EXISTS public.active_customers", "DROP TABLE IF EXISTS public.customers",
                                                      "DROP SEQUENCE IF EXISTS public.orders_id_seq"],
                  review.title + " / " + review.change.statements.joined(separator: "; "))
            if let cascade = review.options.firstIndex(where: { $0.id == "cascade" }) { review.options[cascade].isOn = true }
            check("multiselect postgresql: …each with CASCADE when chosen", review.change.statements.allSatisfy { $0.hasSuffix(" CASCADE") })
            review.close()
            _ = await waitFor { window.attachedSheet == nil }
        } else {
            check("multiselect postgresql: Drop opens its review", false)
        }
        check("multiselect postgresql: tables of one kind are dropped in one statement",
              PostgresChangeSQL.drop([(customers, .table), (orders, .partitionedTable)], cascade: false) == ["DROP TABLE IF EXISTS public.customers, public.orders"])

        // Rows that aren't all relations of one database.
        explorer.select([.schema(id, database: "pugshop", schema: "audit"), .schema(id, database: "pugshop", schema: "public")])
        if case .schemas(let database, let schemas)? = controller.severalDumpScope?.scope {
            check("multiselect postgresql: two schemas selected are dumped together", database == "pugshop" && schemas == ["audit", "public"], "\(schemas)")
        } else {
            check("multiselect postgresql: two schemas selected are dumped together", false)
        }
        explorer.select([.schema(id, database: "pugshop", schema: "audit"), .relation(id, customers)])
        let mixed = NSMenu()
        explorer.buildSeveral(mixed, rows: explorer.selectedItems)
        check("multiselect postgresql: a schema selected with a table offers Refresh only, and the table commands wait",
              mixed.items.map(\.title) == ["Refresh"] && !isEnabled(#selector(P.dropRelation(_:)), in: window)
                  && !isEnabled(#selector(P.exportDocuments(_:)), in: window) && !isEnabled(#selector(P.dumpToSQLFile(_:)), in: window),
              mixed.items.map(\.title).joined(separator: " | "))

        // Clean up.
        workspace.treeSelection = .connection(id)
        controller.window?.close()
        await app.library.delete([saved.id])
        MenuBuilder.follow(.mongoDB)
    }

    // MARK: SQL Server (what SQL windows share)

    private static func checkRelationalMultiSelect(app: AppModel, from mongoWindow: MainWindowController) async {
        guard let mongoNSWindow = mongoWindow.window else { return }
        let saved = SampleSQLServer.connection("Self-Test Multi-Select SQL Server")
        try? await app.library.save(saved, secrets: ConnectionSecrets())
        guard let controller = app.connect([saved], from: mongoNSWindow, inNewWindow: false) as? SQLServerWindowController,
              let connection = controller.workspace.connection(saved.id) else {
            check("multiselect sqlserver: the made-up server opens in a SQL Server window", false)
            await app.library.delete([saved.id])
            return
        }
        let id = connection.id
        guard await waitFor(20, { connection.session != nil && connection.databases != nil }) else {
            check("multiselect sqlserver: the made-up server connects", false)
            controller.window?.close()
            await app.library.delete([saved.id])
            return
        }
        await connection.loadExplorerRoots()
        var tableNodes: [RelationalExplorerNode] = []
        if let databases = connection.explorerRoots?.first(where: { $0.kind == "databases" }) {
            await connection.loadChildren(of: databases)
            if let pugshop = connection.explorerChildren[databases.id]?.first(where: { $0.title == "pugshop" }) {
                await connection.loadChildren(of: pugshop)
                if let tables = connection.explorerChildren[pugshop.id]?.first(where: { $0.kind == "tables" }) {
                    await connection.loadChildren(of: tables)
                    let listed = connection.explorerChildren[tables.id] ?? []
                    tableNodes = ["Customers", "Orders"].compactMap { name in listed.first { $0.object?.name == name && $0.object?.schema == "dbo" } }
                }
            }
        }
        guard tableNodes.count == 2 else {
            check("multiselect sqlserver: the made-up server lists two tables to select", false)
            controller.window?.close()
            await app.library.delete([saved.id])
            return
        }
        for node in tableNodes { await connection.loadChildren(of: node) }
        controller.explorer.select(tableNodes.map { .node(id, $0) })
        guard let clicked = controller.explorer.item(for: tableNodes[0].id, in: id) else {
            check("multiselect sqlserver: the two tables show in the explorer", false)
            controller.window?.close()
            await app.library.delete([saved.id])
            return
        }
        let menu = NSMenu()
        controller.explorer.build(menu, for: clicked)
        let titles = menu.items.map(\.title)
        let refresh = menu.items.first { $0.title == "Refresh" }
        check("multiselect sqlserver: two tables' menu exports, copies, truncates and drops them both",
              ["Export…", "Copy Tables", "Truncate Tables…", "Drop…", "Copy Names", "Refresh"].allSatisfy(titles.contains), titles.joined(separator: " | "))
        check("multiselect sqlserver: Refresh acts on both rows selected", (refresh?.representedObject as? [RelationalExplorerItem])?.count == 2)
        let readBefore = tableNodes.allSatisfy { connection.explorerChildren[$0.id] != nil }
        if let refresh { controller.explorer.refreshClicked(refresh) }
        check("multiselect sqlserver: …and both read what's under them again", readBefore && tableNodes.allSatisfy { connection.explorerChildren[$0.id] == nil })

        // Truncate: Run waits until the foreign keys that point at them are read, then the review names those that stop
        // SQL Server's TRUNCATE, from the other table selected too.
        controller.truncateTable(nil)
        if let review = RelationalChangeState.shown, review.title == "Delete every row in 2 tables?" {
            let waited = review.change.statements.isEmpty && !review.canRun && review.warning?.hasPrefix("Reading") == true
            let read = await waitFor(10) { review.warning?.hasPrefix("Reading") == false }
            let warning = review.warning ?? ""
            check("multiselect sqlserver: Truncate of two tables waits for the foreign keys that point at them, then names those that stop it, from each other too",
                  waited && read && review.change.statements.count == 2 && review.change.statements.allSatisfy { $0.hasPrefix("TRUNCATE TABLE") }
                      && warning.contains("dbo.Orders (") && warning.contains("dbo.OrderLines ("), warning + " / " + review.change.statements.joined(separator: "; "))
            review.close()
            _ = await waitFor { controller.window?.attachedSheet == nil }
        } else {
            check("multiselect sqlserver: Truncate of two tables opens its review", false, RelationalChangeState.shown?.title ?? "none")
        }

        // Clean up.
        controller.workspace.treeSelections = []
        controller.workspace.treeSelection = .connection(id)
        controller.window?.close()
        await app.library.delete([saved.id])
        MenuBuilder.follow(.mongoDB)
    }

    // MARK: SQLite

    /// The SQLite file's tables: three linked by foreign keys (visits → pets → owners), a fourth on its own, an index
    /// and a view.
    private static let sqliteMultiSelectScript = """
        CREATE TABLE owners (id INTEGER PRIMARY KEY, name TEXT NOT NULL);
        CREATE TABLE pets (id INTEGER PRIMARY KEY, owner_id INTEGER NOT NULL, name TEXT NOT NULL,
            CONSTRAINT pets_owner FOREIGN KEY (owner_id) REFERENCES owners (id));
        CREATE TABLE visits (id INTEGER PRIMARY KEY, pet_id INTEGER NOT NULL, day TEXT NOT NULL,
            CONSTRAINT visits_pet FOREIGN KEY (pet_id) REFERENCES pets (id));
        CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL);
        CREATE INDEX idx_visits_day ON visits (day);
        CREATE VIEW pet_owners AS SELECT pets.name AS pet, owners.name AS owner FROM pets JOIN owners ON owners.id = pets.owner_id;
        INSERT INTO notes VALUES (1, 'Walk at noon'), (2, 'Bath on Friday');
        """

    /// The linked tables' rows, put back after they're emptied.
    private static let sqliteMultiSelectRows = """
        INSERT INTO owners VALUES (1, 'Ada'), (2, 'Grace');
        INSERT INTO pets VALUES (1, 1, 'Biscuit'), (2, 2, 'Waffles');
        INSERT INTO visits VALUES (1, 1, '2026-12-01'), (2, 2, '2026-12-02');
        """

    /// A SQLite file of its own, made in the app's container (which the sandbox lets PuggleDB use without asking), opened
    /// in a SQLite window, and removed after.
    private static func checkSQLiteMultiSelect(app: AppModel, from mongoWindow: MainWindowController) async {
        guard let mongoNSWindow = mongoWindow.window else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB multi-select self-test \(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let saved: SavedConnection
        do {
            var profile = try await SQLiteConnector().createDatabase(at: folder.appendingPathComponent("Multi-Select.sqlite"))
            profile.name = "Self-Test Multi-Select (SQLite)"
            let maker = try await SQLiteConnector().open(profile)
            do {
                _ = try await maker.execute(sqliteMultiSelectScript + "\n" + sqliteMultiSelectRows, in: maker.defaultDatabase)
            } catch {
                await maker.disconnect()
                throw error
            }
            await maker.disconnect()
            saved = SavedConnection(sqlite: profile)
        } catch {
            check("multiselect sqlite: a database file is made with tables to select", false, OpenConnection.message(error))
            return
        }
        try? await app.library.save(saved, secrets: ConnectionSecrets())
        guard let controller = app.connect(saved, from: mongoNSWindow, inNewWindow: false) as? SQLiteWindowController, let window = controller.window,
              let connection = controller.workspace.connection(saved.id) else {
            check("multiselect sqlite: the file opens in a SQLite window", false)
            await app.library.delete([saved.id])
            return
        }
        MenuBuilder.follow(.sqlite)
        await checkSQLiteSeveralTables(controller: controller, window: window, connection: connection, folder: folder)

        // Clean up.
        controller.workspace.closeTabs { _ in true }
        controller.workspace.treeSelections = []
        controller.workspace.treeSelection = .connection(connection.id)
        controller.workspace.disconnect(saved.id)
        window.close()
        await app.library.delete([saved.id])
        MenuBuilder.follow(.mongoDB)
    }

    private static func checkSQLiteSeveralTables(controller: SQLiteWindowController, window: NSWindow, connection: RelationalOpenConnection, folder: URL) async {
        typealias S = SQLiteWindowController
        let workspace = controller.workspace
        let explorer = controller.explorer
        let id = connection.id
        guard await waitFor(15, { connection.sqliteSession != nil && connection.explorerRoots != nil }), let session = connection.session,
              let dialect = connection.dialect as? SQLiteDialect else {
            check("multiselect sqlite: the file opens in a SQLite window", false, "\(connection.state)")
            return
        }
        func children(_ node: RelationalExplorerNode?) async -> [RelationalExplorerNode] {
            guard let node else { return [] }
            if connection.explorerChildren[node.id] == nil { await connection.loadChildren(of: node) }
            return connection.explorerChildren[node.id] ?? []
        }
        let folders = await children(connection.explorerRoots?.first { $0.title == "main" })
        func listed(_ kind: SQLiteExplorerKind) async -> [RelationalExplorerNode] { await children(folders.first { $0.kind == kind.rawValue }) }
        let tables = await listed(.tables)
        let named = ["owners", "pets", "visits"].compactMap { name in tables.first { $0.title == name } }
        let view = await listed(.views).first { $0.title == "pet_owners" }
        let index = await listed(.indexes).first { $0.title == "idx_visits_day" }
        guard named.count == 3, let view, let index else {
            check("multiselect sqlite: the explorer lists the file's tables, view and index", false, tables.map(\.title).joined(separator: ", "))
            return
        }
        let refs = named.compactMap(\.object)
        let rows = named.map { RelationalTreeSelection.node(id, $0) }
        func value(_ sql: String) async -> String? { (try? await session.query(sql, in: "main"))?.rows.first?.first ?? nil }
        func counts() async -> [String] {
            var found: [String] = []
            for table in ["owners", "pets", "visits", "notes"] { found.append(await value("SELECT count(*) FROM " + table) ?? "?") }
            return found
        }

        // The keyboard in a table tab: Export… and Check Table… act on the tab's table, whatever the explorer has selected.
        let notes = workspace.openTable(RelationalObjectRef(database: "main", schema: "", name: "notes"), in: connection)
        notes.startIfNeeded()
        _ = await waitFor(20) { notes.details != nil && !notes.isRunning }
        let selected = await waitFor(5) {
            explorer.select(rows)
            return explorer.outline.selectedRowIndexes.count == 3
        }
        let inTab = await waitFor(5) {
            notes.grid.focus()
            return controller.isTabContentFocused
        }
        check("multiselect sqlite: with the keyboard in a table tab, Export… and Check Table… act on its table while three tables are selected",
              selected && inTab && workspace.treeSelections == rows && controller.tabExportChoices?.name == "notes" && controller.sqliteTableTarget?.table == "notes",
              "\(workspace.treeSelections.count) selected, \(controller.tabExportChoices?.name ?? "no tab export")")

        // A row's context menu: the rows stay selected, and the explorer takes the keyboard.
        guard let clicked = explorer.item(for: named[1].id, in: id) else {
            check("multiselect sqlite: the three tables show in the explorer", false)
            return
        }
        explorer.prepareMenu(forRow: explorer.outline.row(forItem: clicked))
        let menu = NSMenu()
        explorer.build(menu, for: clicked)
        let titles = menu.items.map(\.title)
        var transferred: [RelationalObjectRef] = []
        if case .objects(let found)? = controller.selectedTransferItems?.items { transferred = found }
        check("multiselect sqlite: a context menu on one of three tables selected keeps them selected and takes the keyboard, so its commands act on them",
              workspace.treeSelections == rows && controller.explorerHasKeyboard && controller.tabExportChoices == nil && controller.sqliteTableTarget == nil
                  && transferred == refs, "\(workspace.treeSelections.count) selected, \(transferred.map(\.name))")
        check("multiselect sqlite: their menu exports, copies, scripts, truncates and drops the three, with Refresh and Copy Names for each",
              ["Export…", "Copy Tables", "Generate Scripts…", "Truncate Tables…", "Drop…", "Copy Names", "Refresh"].allSatisfy(titles.contains)
                  && (menu.items.first { $0.title == "Refresh" }?.representedObject as? [RelationalExplorerItem])?.count == 3
                  && (menu.items.first { $0.title == "Copy Names" }?.representedObject as? [RelationalExplorerItem])?.count == 3,
              titles.joined(separator: " | "))
        check("multiselect sqlite: …without SQLite's items for one table, Rename, Duplicate or Show Dependencies",
              ["New Index…", "New Trigger…", "Check Table…", "Analyze Table…", "Rebuild Indexes…", "Rename Table…", "Duplicate Table…", "Show Dependencies"]
                  .allSatisfy { !titles.contains($0) }, titles.joined(separator: " | "))
        check("multiselect sqlite: Export, Copy, Generate Scripts, Truncate and Drop work on the three; SQLite's table tools, Rename and Duplicate wait",
              isEnabled(#selector(S.exportDocuments(_:)), in: window) && isEnabled(#selector(S.copyTables(_:)), in: window)
                  && isEnabled(#selector(S.truncateTable(_:)), in: window) && isEnabled(#selector(S.dropTable(_:)), in: window)
                  && controller.generateScriptsPlace?.chosen.count == 3 && !isEnabled(#selector(S.checkTables(_:)), in: window)
                  && !isEnabled(#selector(S.analyzeTables(_:)), in: window) && !isEnabled(#selector(S.rebuildIndexes(_:)), in: window)
                  && !isEnabled(#selector(S.renameTable(_:)), in: window) && !isEnabled(#selector(S.duplicateTable(_:)), in: window))

        // Export: a file for each table.
        controller.exportDocuments(nil)
        let opened = await waitFor(5) { window.attachedSheet != nil }
        await endTransferSheets(on: window)
        let exportFolder = folder.appendingPathComponent("Export", isDirectory: true)
        try? FileManager.default.createDirectory(at: exportFolder, withIntermediateDirectories: true)
        if let export = RelationalExportSheet.show(source: .objects(refs), connection: connection, over: window, name: "main") {
            let several = export.isSeveral
            _ = await finishTransfer(export.start(to: .folder(exportFolder)))
            let files = ((try? FileManager.default.contentsOfDirectory(atPath: exportFolder.path)) ?? []).sorted()
            check("multiselect sqlite: Export… opens on the three tables, and writes a file for each",
                  opened && several && files.count == 3 && ["owners", "pets", "visits"].allSatisfy { name in files.contains { $0.contains(name) } },
                  files.joined(separator: ", "))
        } else {
            check("multiselect sqlite: Export… opens on the three tables, and writes a file for each", false)
        }
        await endTransferSheets(on: window)

        // Copy.
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("com.pugglesoft.puggledb.selftest.multiselect"))
        pasteboard.clearContents()
        if let place = controller.tablesToCopy { controller.copyTables(place.items, node: place.node, on: place.connection, to: pasteboard) }
        let copied = await waitFor(5) { RelationalTableClipboard.read(from: pasteboard)?.tables == refs }
        check("multiselect sqlite: Copy Tables puts the three on the clipboard", copied)
        pasteboard.clearContents()

        // Truncate the three: their rows deleted in one transaction whose foreign keys are checked as it commits, so the
        // table others point at is emptied first without failing.
        controller.truncateTable(nil)
        if let review = RelationalChangeState.shown, review.title == "Delete every row in 3 tables?" {
            let waited = review.change.statements.isEmpty && !review.canRun && review.warning?.hasPrefix("Reading") == true
            _ = await waitFor(10) { review.warning?.hasPrefix("Reading") == false }
            let expected = ["PRAGMA defer_foreign_keys = ON"] + refs.map { "DELETE FROM " + dialect.qualifiedName($0) }
            check("multiselect sqlite: Truncate of three linked tables waits for their foreign keys, then deletes their rows in one transaction checked as it commits",
                  waited && review.change.statements == expected && review.change.mode == .together && review.warning == nil,
                  review.change.statements.joined(separator: "; ") + " / " + (review.warning ?? ""))
            review.typedName = review.confirmName ?? ""
            let ran = await review.run()
            let after = await counts()
            check("multiselect sqlite: …and empties them, the table others point at first, leaving the table not selected",
                  ran && after == ["0", "0", "0", "2"], (review.problem ?? "") + " \(after)")
            if RelationalChangeState.shown === review { review.close() }
            _ = await waitFor { window.attachedSheet == nil }
        } else {
            check("multiselect sqlite: Truncate of three tables opens its review", false, RelationalChangeState.shown?.title ?? "none")
        }

        // Two of them while the third's rows still point at them: the review says so, and the commit fails, changing nothing.
        _ = try? await session.execute(sqliteMultiSelectRows, in: "main")
        explorer.select(Array(rows.prefix(2)))
        controller.truncateTable(nil)
        if let review = RelationalChangeState.shown, review.title == "Delete every row in 2 tables?" {
            _ = await waitFor(10) { review.warning?.hasPrefix("Reading") == false }
            let warning = review.warning ?? ""
            review.typedName = review.confirmName ?? ""
            let ran = await review.run()
            let after = await counts()
            check("multiselect sqlite: emptying two while the third's rows point at them says so, in SQLite's words and not a server's, fails as it commits, and changes nothing",
                  warning.contains("visits") && warning.contains("SQLite won’t delete") && !warning.contains("server")
                      && !ran && review.problem?.contains("FOREIGN KEY constraint failed") == true && after == ["2", "2", "2", "2"],
                  warning + " / " + (review.problem ?? "it ran") + " \(after)")
            review.close()
            _ = await waitFor { window.attachedSheet == nil }
            let written = (try? await session.execute("INSERT INTO notes VALUES (3, 'Nails on Monday')", in: "main")) != nil
            check("multiselect sqlite: …and the connection goes on working", written && after == ["2", "2", "2", "2"])
        } else {
            check("multiselect sqlite: Truncate of two tables opens its review", false, RelationalChangeState.shown?.title ?? "none")
        }

        // Drop the three, the view and the index (selected tables first): the view and the index go first, then each table
        // after the tables whose keys point at it, in one transaction.
        // The Truncate's refresh forgot the folders it read: they're read again, as opening them in the sidebar does.
        let objects = [named[0], named[1], named[2], view, index]
        for kind: SQLiteExplorerKind in [.tables, .views, .indexes] { _ = await listed(kind) }
        let objectsSelected = await waitFor(5) {
            explorer.select(objects.map { .node(id, $0) })
            return explorer.outline.selectedRowIndexes.count == 5
        }
        let selectedCount = explorer.outline.selectedRowIndexes.count
        controller.dropTable(nil)
        if let review = RelationalChangeState.shown, review.title == "Drop 5 objects?" {
            _ = await waitFor(10) { review.warning?.hasPrefix("Reading") == false }
            let expected = [view, index, named[2], named[1], named[0]].compactMap(\.target).flatMap { dialect.drop($0.dropTarget, cascade: false) }
            check("multiselect sqlite: Drop of three linked tables, a view and an index drops the view and the index first, then each table after those that point at it",
                  objectsSelected && review.change.statements == expected && review.change.mode == .together,
                  "\(selectedCount) rows selected: " + review.change.statements.joined(separator: "; "))
            review.typedName = review.confirmName ?? ""
            let ran = await review.run()
            let left = await value("SELECT group_concat(name, ',') FROM (SELECT name FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%' ORDER BY name)")
            check("multiselect sqlite: …and drops them, leaving the table not selected", ran && left == "notes", (review.problem ?? "") + " " + (left ?? "nothing"))
            if RelationalChangeState.shown === review { review.close() }
            _ = await waitFor { window.attachedSheet == nil }
        } else {
            check("multiselect sqlite: Drop of five objects opens its review", false, RelationalChangeState.shown?.title ?? "none")
        }
    }

    // MARK: MariaDB (MySQL windows)

    /// Several tables of a MariaDB database, in a scratch database on the live test server (the MariaDB self-test's
    /// "multiselect" area): their menu with MySQL's table maintenance, Export and Copy, Truncate (foreign key checks off
    /// while tables pointed at only from each other are emptied), and Drop in an order MariaDB takes.
    static func checkMariaDBMultiSelect(controller: MySQLWindowController, connection: RelationalOpenConnection) async {
        typealias M = MySQLWindowController
        guard let window = controller.window else { return }
        let explorer = controller.explorer
        let id = connection.id
        await withMySQLScratch("multiselect", in: controller, on: connection) { database, session in
            guard let dialect = connection.dialect as? MySQLDialect else { return }
            func execute(_ sql: String) async throws { _ = try await session.execute(sql, in: database) }
            for statement in [
                "CREATE TABLE owners (id INT PRIMARY KEY, name VARCHAR(40) NOT NULL)",
                "CREATE TABLE pets (id INT PRIMARY KEY, owner_id INT NOT NULL, name VARCHAR(40) NOT NULL, "
                    + "CONSTRAINT pets_owner FOREIGN KEY (owner_id) REFERENCES owners (id))",
                "CREATE TABLE visits (id INT PRIMARY KEY, pet_id INT NOT NULL, day DATE NOT NULL, CONSTRAINT visits_pet FOREIGN KEY (pet_id) REFERENCES pets (id))",
                "CREATE TABLE notes (id INT PRIMARY KEY, body VARCHAR(80) NOT NULL)",
                "CREATE VIEW pet_owners AS SELECT pets.name AS pet, owners.name AS owner FROM pets JOIN owners ON owners.id = pets.owner_id",
                "INSERT INTO notes VALUES (1, 'Walk at noon'), (2, 'Bath on Friday')",
            ] { try await execute(statement) }
            func fill() async throws {
                try await execute("INSERT INTO owners VALUES (1, 'Ada'), (2, 'Grace')")
                try await execute("INSERT INTO pets VALUES (1, 1, 'Biscuit'), (2, 2, 'Waffles')")
                try await execute("INSERT INTO visits VALUES (1, 1, '2026-12-01'), (2, 2, '2026-12-02')")
            }
            try await fill()
            func counts() async -> [String] {
                var found: [String] = []
                for table in ["owners", "pets", "visits", "notes"] {
                    found.append(await mySQLValue("SELECT COUNT(*) FROM `\(database)`.`\(table)`", session: session) ?? "?")
                }
                return found
            }
            func children(_ node: RelationalExplorerNode?) async -> [RelationalExplorerNode] {
                guard let node else { return [] }
                return await mySQLChildren(of: node, in: connection)
            }
            await connection.loadExplorerRoots()
            let databases = await children(connection.explorerRoots?.first { $0.kind == MySQLExplorerKind.databases.rawValue })
            let folders = await children(databases.first { $0.database == database })
            let tables = await children(folders.first { $0.kind == MySQLExplorerKind.tables.rawValue })
            let views = await children(folders.first { $0.kind == MySQLExplorerKind.views.rawValue })
            let named = ["owners", "pets", "visits"].compactMap { name in tables.first { $0.object?.name == name } }
            guard named.count == 3, let view = views.first(where: { $0.object?.name == "pet_owners" }) else {
                check("mariadb multiselect: the explorer lists the scratch database's tables and view", false, (tables + views).map(\.title).joined(separator: ", "))
                return
            }
            let refs = named.compactMap(\.object)
            let rows = named.map { RelationalTreeSelection.node(id, $0) }

            // Three tables selected, and their menu.
            let selected = await waitFor(5) {
                explorer.select(rows)
                return explorer.outline.selectedRowIndexes.count == 3
            }
            guard selected, let clicked = explorer.item(for: named[1].id, in: id) else {
                check("mariadb multiselect: three tables are selected in the explorer", false)
                return
            }
            explorer.prepareMenu(forRow: explorer.outline.row(forItem: clicked))
            let menu = NSMenu()
            explorer.build(menu, for: clicked)
            let titles = menu.items.map(\.title)
            check("mariadb multiselect: three tables' menu exports, copies, scripts, truncates and drops them, and analyzes, optimizes and checks them all",
                  ["Export…", "Copy Tables", "Generate Scripts…", "Truncate Tables…", "Drop…", "Copy Names", "Refresh", "Analyze Tables…", "Optimize Tables…",
                   "Check Tables…"].allSatisfy(titles.contains)
                      && ["New Trigger…", "Analyze Table…", "Rename Table…", "Duplicate Table…", "Show Dependencies"].allSatisfy { !titles.contains($0) },
                  titles.joined(separator: " | "))
            check("mariadb multiselect: …each working on the three, Refresh too",
                  isEnabled(#selector(M.exportDocuments(_:)), in: window) && isEnabled(#selector(M.copyTables(_:)), in: window)
                      && isEnabled(#selector(M.truncateTable(_:)), in: window) && isEnabled(#selector(M.dropTable(_:)), in: window)
                      && isEnabled(#selector(M.analyzeTables(_:)), in: window) && isEnabled(#selector(M.optimizeTables(_:)), in: window)
                      && isEnabled(#selector(M.checkTables(_:)), in: window) && controller.maintenanceTarget?.tables == refs
                      && (menu.items.first { $0.title == "Refresh" }?.representedObject as? [RelationalExplorerItem])?.count == 3,
                  controller.maintenanceTarget.map { "\($0.tables.map(\.name))" } ?? "no maintenance target")

            // Export: a file for each table. Copy: the three.
            let exportFolder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB MariaDB multi-select \(UUID().uuidString)",
                                                                                            isDirectory: true)
            try? FileManager.default.createDirectory(at: exportFolder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: exportFolder) }
            var transferred: [RelationalObjectRef] = []
            if case .objects(let found)? = controller.selectedTransferItems?.items { transferred = found }
            if transferred == refs, let export = RelationalExportSheet.show(source: .objects(transferred), connection: connection, over: window, name: database) {
                let several = export.isSeveral
                _ = await finishTransfer(export.start(to: .folder(exportFolder)))
                let files = ((try? FileManager.default.contentsOfDirectory(atPath: exportFolder.path)) ?? []).sorted()
                check("mariadb multiselect: Export takes the three tables selected, and writes a file for each",
                      several && files.count == 3 && ["owners", "pets", "visits"].allSatisfy { name in files.contains { $0.contains(name) } },
                      files.joined(separator: ", "))
            } else {
                check("mariadb multiselect: Export takes the three tables selected, and writes a file for each", false, "\(transferred.map(\.name))")
            }
            await endTransferSheets(on: window)
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("com.pugglesoft.puggledb.selftest.multiselect"))
            pasteboard.clearContents()
            if let place = controller.tablesToCopy { controller.copyTables(place.items, node: place.node, on: place.connection, to: pasteboard) }
            let copied = await waitFor(5) { RelationalTableClipboard.read(from: pasteboard)?.tables == refs }
            check("mariadb multiselect: Copy Tables puts the three on the clipboard", copied)
            pasteboard.clearContents()

            // Two of them while the third's foreign key points at them: each is truncated as it is, the review saying
            // the keys stop it.
            explorer.select(Array(rows.prefix(2)))
            controller.truncateTable(nil)
            if let review = RelationalChangeState.shown, review.title == "Delete every row in 2 tables?" {
                _ = await waitFor(20) { review.warning?.hasPrefix("Reading") == false }
                let warning = review.warning ?? ""
                check("mariadb multiselect: Truncate of two tables a third's foreign key points at keeps MariaDB's checks on, saying the keys stop it",
                      review.change.statements == dialect.truncate(Array(refs.prefix(2)), options: []) && warning.contains("visits_pet")
                          && warning.contains("pets_owner") && !warning.contains("checks are off"), warning + " / " + review.change.statements.joined(separator: "; "))
                review.close()
                _ = await waitFor { window.attachedSheet == nil }
            } else {
                check("mariadb multiselect: Truncate of two tables opens its review", false, RelationalChangeState.shown?.title ?? "none")
            }

            // The three, pointed at only from each other: MariaDB's foreign key checks are off while they're emptied, on
            // the change's own connection.
            explorer.select(rows)
            controller.truncateTable(nil)
            if let review = RelationalChangeState.shown, review.title == "Delete every row in 3 tables?" {
                let waited = review.change.statements.isEmpty && !review.canRun
                _ = await waitFor(20) { review.warning?.hasPrefix("Reading") == false }
                let warning = review.warning ?? ""
                check("mariadb multiselect: Truncate of three tables pointed at only from each other turns MariaDB's foreign key checks off around them",
                      waited && review.change.statements == ["SET FOREIGN_KEY_CHECKS = 0"] + dialect.truncate(refs, options: []) + ["SET FOREIGN_KEY_CHECKS = 1"]
                          && warning.contains("MariaDB’s foreign key checks are off"), warning + " / " + review.change.statements.joined(separator: "; "))
                review.typedName = review.confirmName ?? ""
                let ran = await review.run()
                let after = await counts()
                let checks = await mySQLValue("SELECT @@foreign_key_checks", session: session)
                check("mariadb multiselect: …and empties them, leaving the table not selected and the other connections' checks on",
                      ran && after == ["0", "0", "0", "2"] && checks == "1", (review.problem ?? "") + " \(after) checks \(checks ?? "?")")
                if RelationalChangeState.shown === review { review.close() }
                _ = await waitFor { window.attachedSheet == nil }
            } else {
                check("mariadb multiselect: Truncate of three tables opens its review", false, RelationalChangeState.shown?.title ?? "none")
            }

            // Drop the three and the view (selected tables first): the view goes first, then each table after those
            // whose keys point at it.
            // The Truncate's refresh forgot the folders it read: they're read again, as opening them in the sidebar does.
            try await fill()
            for kind in [MySQLExplorerKind.tables, .views] { _ = await children(folders.first { $0.kind == kind.rawValue }) }
            let objects = [named[0], named[1], named[2], view]
            let objectsSelected = await waitFor(5) {
                explorer.select(objects.map { .node(id, $0) })
                return explorer.outline.selectedRowIndexes.count == 4
            }
            let selectedCount = explorer.outline.selectedRowIndexes.count
            controller.dropTable(nil)
            if let review = RelationalChangeState.shown, review.title == "Drop 4 objects?" {
                _ = await waitFor(20) { review.warning?.hasPrefix("Reading") == false }
                let statements = review.change.statements
                let order = ["pet_owners", "visits", "pets", "owners"].map { name in statements.firstIndex { $0.contains("`\(name)`") } ?? -1 }
                check("mariadb multiselect: Drop of three linked tables and a view drops the view first, then each table after those that point at it",
                      objectsSelected && !order.contains(-1) && order == order.sorted() && Set(order).count == 4,
                      "\(selectedCount) rows selected: " + statements.joined(separator: "; "))
                review.typedName = review.confirmName ?? ""
                let ran = await review.run()
                let left = await mySQLValue("SELECT GROUP_CONCAT(TABLE_NAME ORDER BY TABLE_NAME) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '\(database)'",
                                            session: session)
                check("mariadb multiselect: …and drops them all, leaving the table not selected", ran && left == "notes",
                      (review.problem ?? "") + " " + (left ?? "nothing"))
                if RelationalChangeState.shown === review { review.close() }
                _ = await waitFor { window.attachedSheet == nil }
            } else {
                check("mariadb multiselect: Drop of four objects opens its review", false, RelationalChangeState.shown?.title ?? "none")
            }
        }
        controller.workspace.treeSelections = []
        controller.workspace.treeSelection = .connection(id)
    }

    // MARK: Redis

    private static func checkRedisMultiSelect(app: AppModel, from mongoWindow: MainWindowController) async {
        typealias R = RedisWindowController
        guard let mongoNSWindow = mongoWindow.window, let saved = app.library.connections.first(where: { $0.kind == .redis }) else {
            check("multiselect redis: the sample Redis connection is there", false)
            return
        }
        guard let controller = app.connect([saved], from: mongoNSWindow, inNewWindow: false) as? RedisWindowController, let window = controller.window,
              let connection = controller.workspace.connection(saved.id) else {
            check("multiselect redis: the sample opens in a Redis window", false)
            return
        }
        MenuBuilder.follow(.redis)
        let workspace = controller.workspace
        let explorer = controller.explorer
        let id = connection.id
        guard await waitFor(10, { connection.session != nil && connection.keyspace != nil }), let session = connection.session else {
            check("multiselect redis: the sample connects", false, "\(connection.state)")
            controller.window?.close()
            return
        }
        let databases = [4, 9, 10]
        let prefix = "puggledb:selftest:multiselect:"
        for database in databases {
            _ = try? await session.pipeline([RedisCommand("SET", RedisArgument(prefix + "a"), "1"), RedisCommand("SET", RedisArgument(prefix + "b"), "2")],
                                            database: database)
        }
        await connection.refreshKeyspace()
        let rows = databases.map { RedisTreeSelection.database(id, $0) }

        // Selecting several.
        explorer.select(rows)
        check("multiselect redis: three databases are selected in the explorer and the workspace",
              workspace.treeSelections == rows && workspace.treeSelection == rows.last && explorer.selectedItems.count == 3,
              "\(workspace.treeSelections.count) in the workspace, \(explorer.selectedItems.count) in the explorer")
        let menu = NSMenu()
        explorer.buildSeveral(menu, rows: explorer.selectedItems)
        let titles = menu.items.map { $0.isSeparatorItem ? "—" : $0.title }
        check("multiselect redis: their menu exports, copies, refreshes and flushes the three",
              titles == ["Export 3 Databases…", "Copy 3 Databases To…", "—", "Copy Numbers", "Refresh", "—", "Flush 3 Databases…"],
              titles.joined(separator: " | "))
        check("multiselect redis: Export, Copy and Flush work on several databases",
              isEnabled(#selector(R.exportSelectedDatabases(_:)), in: window) && isEnabled(#selector(R.copySelectedDatabases(_:)), in: window)
                  && isEnabled(#selector(R.flushDatabase(_:)), in: window))
        check("multiselect redis: commands for one database wait until one is selected",
              !isEnabled(#selector(R.openBrowser(_:)), in: window) && !isEnabled(#selector(R.newConsole(_:)), in: window)
                  && !isEnabled(#selector(R.importDocuments(_:)), in: window) && !isEnabled(#selector(R.uploadCommands(_:)), in: window))
        if let flush = menuBarItem(#selector(R.flushDatabase(_:))) {
            _ = controller.validateMenuItem(flush)
            let several = flush.title
            explorer.select([rows[0]])
            _ = controller.validateMenuItem(flush)
            check("multiselect redis: the menu bar says how many it flushes, and goes back with one selected",
                  several == "Flush 3 Databases…" && flush.title != several, several + " / " + flush.title)
            explorer.select(rows)
        }

        // Export: a file for each database.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB multi-select self-test \(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        if let export = RedisExportKeysSheet.show(connection: connection, database: databases[0], databases: databases, connections: workspace.connections,
                                                  over: window) {
            check("multiselect redis: Export Keys starts on the three databases, to a folder", export.isSeveral && export.destination == .folder
                  && export.databasesText == "db4, db9 and db10")
            let operations = export.startEach(inFolder: folder)
            var reports: [TransferReport?] = []
            for operation in operations { reports.append(await finishTransfer(operation)) }
            let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
            let named = databases.allSatisfy { database in files.contains { $0.hasPrefix(RedisExportKeysSheet.baseName(connection.name, database: database) + " ") } }
            check("multiselect redis: …and writes a file for each, with its keys", operations.count == 3 && named
                  && reports.allSatisfy { $0?.documents == 2 }, files.joined(separator: ", ") + " \(reports.map { $0?.documents ?? -1 })")
        } else {
            check("multiselect redis: Export Keys opens for three databases", false)
        }
        await endTransferSheets(on: window)

        // Copy: each into the database of the same number, here on the same server under a prefix.
        if let copy = RedisCopyKeysSheet.show(source: connection, database: databases[0], databases: databases, over: window) {
            check("multiselect redis: Copy Keys To won't copy the databases onto themselves", copy.setupProblem?.contains("onto themselves") == true,
                  copy.setupProblem ?? "")
            copy.adding = "copy:"
            check("multiselect redis: …but goes ahead with a prefix", copy.setupProblem == nil && copy.jobs.map { $0.job.targetDatabase } == databases,
                  copy.setupProblem ?? "")
            let before = app.operations.operations.count
            copy.start()
            let started = Array(app.operations.operations.prefix(app.operations.operations.count - before))
            for operation in started { _ = await finishTransfer(operation) }
            var copied: [Int] = []
            for database in databases {
                let reply = try? await session.send(RedisCommand("EXISTS", RedisArgument("copy:" + prefix + "a"), RedisArgument("copy:" + prefix + "b")),
                                                    database: database)
                copied.append(Int(reply?.int ?? -1))
            }
            check("multiselect redis: …each database's keys going into the database of its number", started.count == 3 && copied == [2, 2, 2],
                  "\(started.count) operations, \(copied)")
        } else {
            check("multiselect redis: Copy Keys To opens for three databases", false)
        }
        await endTransferSheets(on: window)

        // Flush, after asking once.
        explorer.select(rows)
        controller.flushDatabase(nil)
        let asked = await answerFrontAlert(on: window)
        let flushed = await waitFor(10) { databases.allSatisfy { (connection.keys(in: $0) ?? 0) == 0 } }
        var sizes: [Int] = []
        for database in databases { sizes.append(Int((try? await session.send(RedisCommand("DBSIZE"), database: database))?.int ?? -1)) }
        check("multiselect redis: Flush asks once, naming them, then empties the three", asked?.contains("Flush 3 databases?") == true
              && asked?.contains("db4, db9 and db10") == true && flushed && sizes == [0, 0, 0], "\(asked ?? "no question") \(sizes)")
        check("multiselect redis: …and the connection is selected, as they're no longer listed",
              await waitFor { workspace.treeSelection == .connection(id) && workspace.treeSelections.isEmpty })

        // Clean up.
        controller.window?.close()
        MenuBuilder.follow(.mongoDB)
    }

    // MARK: Helpers

    /// The menu bar's item for an action.
    private static func menuBarItem(_ action: Selector) -> NSMenuItem? {
        func find(in menu: NSMenu?) -> NSMenuItem? {
            for item in menu?.items ?? [] {
                if item.action == action { return item }
                if let found = find(in: item.submenu) { return found }
            }
            return nil
        }
        return find(in: NSApp.mainMenu)
    }

    /// Answers the alert in front of a window with its first button, once one is there, and returns its words.
    private static func answerFrontAlert(on window: NSWindow) async -> String? {
        var alert: NSWindow?
        _ = await waitFor(5) {
            var front = window
            while let sheet = front.attachedSheet { front = sheet }
            if front !== window, front is NSPanel { alert = front }
            return alert != nil
        }
        guard let alert, let parent = alert.sheetParent else { return nil }
        let words = alertTexts(in: alert.contentView).joined(separator: "\n")
        parent.endSheet(alert, returnCode: .alertFirstButtonReturn)
        _ = await waitFor(2) { parent.attachedSheet !== alert }
        return words
    }

    private static func alertTexts(in view: NSView?) -> [String] {
        guard let view else { return [] }
        let own = (view as? NSTextField).map { [$0.stringValue] } ?? []
        return own + view.subviews.flatMap { alertTexts(in: $0) }
    }
}
#endif
