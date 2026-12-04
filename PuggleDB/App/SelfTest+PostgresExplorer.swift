#if DEBUG
import AppKit
import PuggleDBKit

extension SelfTest {
    /// The PostgreSQL self-test's checks of the explorer (see SelfTest+Postgres.swift), on the sample database: the
    /// toolbar with nothing selected, a table's children and how they load, dragging, the context menus, Generate
    /// SQL, the structure tab and its changes through the Review SQL sheet (a column added, changed and dropped, an
    /// index, constraints, a server error), a table made, emptied, renamed and dropped, a schema and a database made
    /// and dropped, maintenance, a function dropped, and DDL shown. Everything it makes is named puggledb_selftest_…
    /// and is gone again at the end.
    static func checkPostgresExplorer(app: AppModel, controller: PostgresWindowController, connection: PostgresOpenConnection) async {
        guard let session = connection.session, let window = controller.window else {
            check("explorer: the window and its connection are there", false)
            return
        }
        let workspace = controller.workspace
        let explorer = controller.explorer
        let id = connection.id
        let database = "pugshop"
        let orders = PGRelationRef(database: database, schema: "public", name: "orders")
        await cleanUpExplorerScratch(session)
        defer { workspace.closeTabs { _ in true } }

        // MARK: The SQL changes are written with
        let lines = PGRelationRef(database: database, schema: "Sales", name: "Order Lines")
        check("explorer: changes quote the names that need it, and write comments as strings",
              PostgresChangeSQL.addColumn(.init(name: "Gift Note", type: "text", comment: "It’s Biscuit's"), to: lines)
                  == ["ALTER TABLE \"Sales\".\"Order Lines\" ADD COLUMN \"Gift Note\" text",
                      "COMMENT ON COLUMN \"Sales\".\"Order Lines\".\"Gift Note\" IS 'It’s Biscuit''s'"]
                  && PostgresChangeSQL.dropIndex("Lines By Day", on: lines, concurrently: false, cascade: true) == "DROP INDEX \"Sales\".\"Lines By Day\" CASCADE"
                  && PostgresChangeSQL.rename(lines, kind: .materializedView, to: "user") == "ALTER MATERIALIZED VIEW \"Sales\".\"Order Lines\" RENAME TO \"user\""
                  && PostgresChangeSQL.createIndex(name: "", on: lines, keys: [.init(text: "Order ID"), .init(text: "lower(note)")],
                                                   columns: ["Order ID", "note"], method: "gin", isUnique: false, predicate: "", concurrently: false)
                      == "CREATE INDEX ON \"Sales\".\"Order Lines\" USING gin (\"Order ID\", (lower(note)))"
                  && PostgresChangeSQL.dropDatabase("Pug Shop", force: true) == "DROP DATABASE \"Pug Shop\" WITH (FORCE)")
        check("explorer: Generate SQL’s parameters are named after their columns, never twice the same",
              PostgresSQLTemplates.parameterNames(["Order ID", "order_id", "2nd"]) == ["Order ID": "order_id", "order_id": "order_id_2", "2nd": "_2nd"])
        check("explorer: a review runs several statements in one transaction, and says so",
              PostgresChange(statements: ["SELECT 1", "SELECT 2"], database: database).script == "BEGIN;\nSELECT 1;\nSELECT 2;\nCOMMIT;"
                  && PostgresChange(statements: ["VACUUM"], mode: .eachOnItsOwn, database: database).script == "VACUUM;")

        // MARK: The toolbar, with nothing selected
        workspace.closeTabs { _ in true }
        workspace.treeSelection = nil
        func toolbarItem(_ identifier: String) -> NSToolbarItem? {
            window.toolbar?.items.first { $0.itemIdentifier.rawValue == identifier }
        }
        let toolbarEnabled = await waitFor(5) {
            ["Disconnect", "NewConsole", "Refresh"].allSatisfy { toolbarItem($0)?.isEnabled == true }
        }
        check("explorer: with nothing selected, Disconnect, Console and Refresh in the toolbar act on the window’s only connection",
              toolbarEnabled, ["Disconnect", "NewConsole", "Refresh"].map { "\($0) \(toolbarItem($0)?.isEnabled == true)" }.joined(separator: ", "))
        controller.newConsole(nil)
        check("explorer: Console with nothing selected opens a console on the only connection’s database",
              workspace.selectedTab?.title == "Console" && workspace.selectedTab?.database == database && workspace.selectedTab?.connection === connection)
        workspace.closeTabs { _ in true }

        // MARK: A table's children
        guard let shop = connection.database(database) else {
            check("explorer: the sample database is listed", false)
            return
        }
        await shop.loadSchemas()
        guard let publicSchema = shop.schema("public") else {
            check("explorer: the public schema is listed", false)
            return
        }
        await publicSchema.loadObjects()
        // The explorer reloads its rows a moment after the catalog is read: reveal a row once it's there.
        func reveal(_ selection: PostgresTreeSelection) async {
            _ = await waitFor { explorer.treeItem(for: selection) != nil }
            explorer.reveal(selection)
        }
        await reveal(.folder(id, database: database, schema: "public", .tables))
        guard let ordersRow = explorer.treeItem(for: .relation(id, orders)) else {
            check("explorer: orders is in the Tables folder", false)
            return
        }
        let unopened = explorer.children(of: ordersRow)
        check("explorer: a table that hasn’t been opened has a row waiting for its children",
              unopened.count == 1 && { if case .message = unopened[0].kind { true } else { false } }())
        explorer.outline.expandItem(ordersRow)
        let loaded = await waitFor(10) { explorer.children(of: ordersRow).count > 1 }
        let folders = explorer.children(of: ordersRow).compactMap { row -> PostgresRelationFolder? in
            if case .relationFolder(_, _, let folder) = row.kind { folder } else { nil }
        }
        check("explorer: opening a table lists its Columns, Keys and Constraints and Indexes (Triggers only when it has some)",
              loaded && folders == [.columns, .constraints, .indexes],
              "\(folders) \(explorer.children(of: ordersRow).map(\.key)) \(publicSchema.detailErrors) \(publicSchema.details.keys.map(\.text).sorted())")
        func rows(_ folder: PostgresRelationFolder, of row: PostgresTreeItem) -> [PostgresTreeItem] {
            explorer.children(of: row).first { if case .relationFolder(_, _, folder) = $0.kind { true } else { false } }
                .map { explorer.children(of: $0) } ?? []
        }
        let columnRows = rows(.columns, of: ordersRow)
        let columns = columnRows.compactMap { row -> (PGColumnInfo, Bool)? in
            if case .column(_, _, let column, let isForeignKey) = row.kind { (column, isForeignKey) } else { nil }
        }
        check("explorer: the Columns folder lists the columns in order with their types",
              columns.map(\.0.name) == ["id", "public_id", "customer_id", "status", "invoice_number", "ordered_at", "shipped_at", "shipping_address", "note"]
                  && columns.first?.0.type.name == "integer", columns.map(\.0.name).joined(separator: ", "))
        func icon(_ row: PostgresTreeItem?) -> String? {
            guard let row else { return nil }
            let cell = TreeCellView()
            cell.configure(row, workspace: workspace, childCount: 0)
            return cell.icon.image?.accessibilityDescription
        }
        check("explorer: the primary key’s column has a key, and a foreign key’s column another",
              columns.first { $0.0.name == "id" }?.0.isPrimaryKey == true && columns.first { $0.0.name == "customer_id" }?.1 == true
                  && icon(columnRows.first) == "primary key" && icon(columnRows.dropFirst(2).first) == "foreign key",
              "\(icon(columnRows.first) ?? "none"), \(icon(columnRows.dropFirst(2).first) ?? "none")")
        let constraintRows = rows(.constraints, of: ordersRow).compactMap { row -> PGConstraint? in
            if case .constraint(_, _, let constraint) = row.kind { constraint } else { nil }
        }
        check("explorer: Keys and Constraints lists the primary key, the unique key and the foreign key",
              Set(constraintRows.map(\.name)) == ["orders_pkey", "orders_public_id_key", "orders_customer_id_fkey"]
                  && constraintRows.first { $0.kind == .foreignKey }.map { TreeCellView.summary($0, on: orders) } == "→ customers",
              constraintRows.map(\.name).joined(separator: ", "))
        let indexRows = rows(.indexes, of: ordersRow).compactMap { row -> PGIndex? in
            if case .index(_, _, let index) = row.kind { index } else { nil }
        }
        let summaries = Dictionary(indexRows.map { ($0.name, TreeCellView.summary($0)) }, uniquingKeysWith: { first, _ in first })
        check("explorer: Indexes lists each index with its method and whether it’s unique",
              summaries["orders_pkey"] == "primary · btree" && summaries["orders_public_id_key"] == "unique · btree"
                  && summaries["orders_open_idx"] == "btree" && summaries["orders_customer_id_idx"] == "btree", "\(summaries)")
        // Customers has a trigger, events partitions, and a view has only columns.
        let customers = PGRelationRef(database: database, schema: "public", name: "customers")
        let events = PGRelationRef(database: database, schema: "public", name: "events")
        let view = PGRelationRef(database: database, schema: "public", name: "big_spenders")
        for name in [customers.name, events.name, view.name] { await publicSchema.loadDetails(of: name) }
        await reveal(.folder(id, database: database, schema: "public", .views))
        _ = await waitFor { explorer.treeItem(for: .relation(id, customers)).map { explorer.children(of: $0).count > 1 } == true }
        let triggers = explorer.treeItem(for: .relation(id, customers)).map { rows(.triggers, of: $0) } ?? []
        check("explorer: a table with a trigger has a Triggers folder, with when it runs",
              triggers.count == 1 && { if case .trigger(_, _, let trigger) = triggers[0].kind {
                  trigger.name == "customers_set_updated_at" && TreeCellView.timing(trigger) == "before update" } else { false } }())
        let partitions = explorer.treeItem(for: .relation(id, events)).map { rows(.partitions, of: $0) } ?? []
        check("explorer: a partitioned table’s partitions are in a Partitions folder under it", partitions.count == 7, "\(partitions.count)")
        func hasFolders(_ relation: PGRelationRef) -> Bool {
            guard let row = explorer.treeItem(for: .relation(id, relation)), let first = explorer.children(of: row).first else { return false }
            if case .relationFolder = first.kind { return true }
            return false
        }
        _ = await waitFor { hasFolders(view) }
        let viewFolders = explorer.treeItem(for: .relation(id, view)).map { explorer.children(of: $0) }?.compactMap { row -> PostgresRelationFolder? in
            if case .relationFolder(_, _, let folder) = row.kind { folder } else { nil }
        }
        check("explorer: a view has only its columns", viewFolders == [.columns],
              "\(String(describing: viewFolders)) \(explorer.treeItem(for: .relation(id, view)).map { explorer.children(of: $0).map(\.key) } ?? []) "
                + "\(publicSchema.detailErrors) \(publicSchema.details.keys.map(\.text).sorted())")

        // MARK: Dragging
        func draggedText(_ row: PostgresTreeItem?) -> String? {
            guard let row else { return nil }
            return (explorer.outlineView(explorer.outline, pasteboardWriterForItem: row) as? NSPasteboardItem)?.string(forType: .string)
        }
        check("explorer: a table drags out as its qualified name, a column as its name, a schema as its own name",
              draggedText(ordersRow) == "public.orders" && draggedText(columnRows.dropFirst(2).first) == "customer_id"
                && draggedText(explorer.treeItem(for: .schema(id, database: database, schema: "public"))) == "public",
              "\(String(describing: draggedText(ordersRow))) \(String(describing: draggedText(columnRows.dropFirst(2).first)))")

        // MARK: Context menus
        func menu(for row: PostgresTreeItem?) -> NSMenu {
            let menu = NSMenu()
            guard let row else { return menu }
            explorer.select(row)
            explorer.build(menu, for: row)
            menu.update()
            return menu
        }
        func enabled(_ menu: NSMenu) -> Set<String> { Set(menu.items.filter { !$0.isSeparatorItem && $0.isEnabled }.map(\.title)) }
        let connectionMenu = enabled(menu(for: explorer.treeItem(for: .connection(id))))
        check("explorer: a connection’s menu has Refresh, New Console, New Database…, Copy Connection String and Disconnect",
              ["Refresh", "New Console", "New Database…", "Copy Connection String", "Disconnect “Pug Shop (PostgreSQL)”"].allSatisfy(connectionMenu.contains),
              connectionMenu.sorted().joined(separator: ", "))
        let databaseMenu = enabled(menu(for: explorer.treeItem(for: .database(id, database))))
        check("explorer: a database’s menu has New Console, New Schema…, Refresh, Drop Database… and Copy Name",
              ["New Console", "New Schema…", "Refresh", "Drop Database…", "Copy Name", "Show DDL"].allSatisfy(databaseMenu.contains),
              databaseMenu.sorted().joined(separator: ", "))
        let schemaMenu = enabled(menu(for: explorer.treeItem(for: .schema(id, database: database, schema: "public"))))
        check("explorer: a schema’s menu has New Table…, New View…, New Console, Refresh and Drop Schema…",
              ["New Table…", "New View…", "New Console", "Refresh", "Drop Schema…", "Show DDL"].allSatisfy(schemaMenu.contains),
              schemaMenu.sorted().joined(separator: ", "))
        let tableMenu = menu(for: ordersRow)
        let tableItems = enabled(tableMenu)
        check("explorer: a table’s menu has Open, Structure, Show DDL, Generate SQL, the copies, Rename…, Maintenance, Truncate… and Drop…",
              ["Open", "Structure", "Show DDL", "Generate SQL", "Copy Name", "Copy Qualified Name", "Rename…", "Maintenance", "Truncate…",
               "Drop Table…", "Refresh"].allSatisfy(tableItems.contains), tableItems.sorted().joined(separator: ", "))
        let generate = tableMenu.items.first { $0.title == "Generate SQL" }?.submenu?.items.map(\.title) ?? []
        let maintenance = tableMenu.items.first { $0.title == "Maintenance" }?.submenu?.items.map(\.title) ?? []
        check("explorer: Generate SQL makes SELECT, INSERT, UPDATE and DELETE; Maintenance vacuums, analyzes and reindexes",
              generate == ["SELECT", "INSERT", "UPDATE", "DELETE"] && maintenance == ["Vacuum…", "Analyze…", "Reindex…"], "\(generate) \(maintenance)")
        let viewMenu = enabled(menu(for: explorer.treeItem(for: .relation(id, view))))
        check("explorer: a view can be dropped but not truncated",
              viewMenu.contains("Drop View…") && !viewMenu.contains("Truncate…") && !viewMenu.contains("Drop Table…"), viewMenu.sorted().joined(separator: ", "))
        let tableOnly = [#selector(PostgresWindowController.truncateTable(_:)), #selector(PostgresWindowController.dropTable(_:))]
        check("explorer: the menu bar’s Truncate Table… and Drop Table… are for tables only",
              tableOnly.allSatisfy { !controller.validateMenuItem(NSMenuItem(title: "", action: $0, keyEquivalent: "")) })
        await connection.database(database)?.schema("analytics")?.loadObjects()
        let dailySales = PGRelationRef(database: database, schema: "analytics", name: "daily_sales")
        await reveal(.folder(id, database: database, schema: "analytics", .materializedViews))
        _ = await waitFor { explorer.treeItem(for: .relation(id, dailySales)) != nil }
        let matviewMenu = enabled(menu(for: explorer.treeItem(for: .relation(id, dailySales))))
        check("explorer: a materialized view’s menu has Refresh Materialized View…",
              matviewMenu.contains("Refresh Materialized View…") && !matviewMenu.contains("Truncate…"), matviewMenu.sorted().joined(separator: ", "))

        // MARK: Generate SQL
        if let details = publicSchema.details[ScalarName("orders")] {
            let insert = PostgresSQLTemplates.template(.insert, for: orders, columns: details.columns, key: details.rowIdentity)
            let update = PostgresSQLTemplates.template(.update, for: orders, columns: details.columns, key: details.rowIdentity)
            check("explorer: Generate SQL’s INSERT leaves the identity out and asks for each value",
                  insert.hasPrefix("INSERT INTO public.orders (\n    public_id,") && insert.contains(":customer_id") && !insert.contains("    id,"), insert)
            check("explorer: Generate SQL’s UPDATE finds the row by its primary key",
                  update.hasPrefix("UPDATE public.orders\nSET\n    public_id = :public_id,") && update.hasSuffix("WHERE id = :id;\n"), update)
        }
        let before = workspace.tabs.count
        if let insertItem = tableMenu.items.first(where: { $0.title == "Generate SQL" })?.submenu?.items.first(where: { $0.title == "INSERT" }),
           let action = insertItem.action {
            explorer.select(ordersRow)
            NSApp.sendAction(action, to: insertItem.target, from: insertItem)
        }
        check("explorer: Generate SQL opens its statement in a new console on the table’s database",
              await waitFor { workspace.tabs.count == before + 1 } && workspace.selectedTab?.title == "Console" && workspace.selectedTab?.database == database)
        workspace.closeTabs { _ in true }

        // MARK: The structure tab
        let structureTab = workspace.openStructure(orders, in: connection)
        guard let structure = structureTab.structure else {
            check("explorer: Structure opens a structure tab", false)
            return
        }
        let read = await waitFor(10) { structure.details != nil }
        check("explorer: the structure tab reads the table’s columns, constraints, indexes, triggers and what refers to it",
              read && structure.count(.columns) == 9 && structure.count(.constraints) == 3 && structure.count(.indexes) == 4
                  && structure.count(.triggers) == 0 && structure.count(.references) == 1
                  && structure.sections == [.columns, .constraints, .indexes, .triggers, .references],
              "\(structure.sections.map { "\($0.rawValue) \(structure.count($0) ?? -1)" })")
        check("explorer: Structure opens once per table", workspace.openStructure(orders, in: connection) === structureTab)
        let viewStructure = workspace.openStructure(view, in: connection).structure
        _ = await waitFor(10) { viewStructure?.details != nil }
        check("explorer: a view’s structure has its columns and its definition",
              viewStructure?.sections == [.columns, .definition] && viewStructure?.details?.viewDefinition?.contains("SELECT") == true)
        workspace.selectedTabID = structureTab.id

        func formFlow<Form>(_ type: Form.Type) async -> (PostgresFormFlow, Form)? {
            _ = await waitFor { PostgresFormFlow.shown?.form is Form && window.attachedSheet != nil }
            guard let flow = PostgresFormFlow.shown, let form = flow.form as? Form else { return nil }
            return (flow, form)
        }
        func columnNames() async -> [String] {
            ((try? await PostgresCatalog.columns(of: orders, session: session)) ?? []).map(\.name)
        }

        // A column added through the review sheet.
        structure.addColumn()
        if let (flow, form) = await formFlow(PostgresColumnForm.self) {
            form.name = "puggledb_selftest_note"
            form.type = "text"
            form.isNotNull = true
            form.defaultExpression = "'none'"
            form.comment = "Made by the self-test"
            flow.showReview()
            let script = flow.review?.change.script ?? ""
            let notYet = await !columnNames().contains("puggledb_selftest_note")
            check("explorer: Add Column shows the exact SQL it will run, in a transaction, before it runs",
                  script == "BEGIN;\nALTER TABLE public.orders ADD COLUMN puggledb_selftest_note text NOT NULL DEFAULT 'none';\n"
                      + "COMMENT ON COLUMN public.orders.puggledb_selftest_note IS 'Made by the self-test';\nCOMMIT;" && notYet, script)
            let ran = await flow.review?.run() ?? false
            check("explorer: Run adds the column, closes the sheet, and the structure tab and the explorer show it",
                  every(ran, await waitFor { window.attachedSheet == nil },
                        await waitFor(10) { structure.details?.columns.contains { $0.name == "puggledb_selftest_note" } == true },
                        await waitFor(10) { publicSchema.details[ScalarName("orders")]?.columns.contains { $0.name == "puggledb_selftest_note" } == true }))
        } else {
            check("explorer: Add Column opens its sheet", false)
        }

        // The same column changed: renamed, a new type, nullable, its comment.
        structure.editColumn("puggledb_selftest_note")
        if let (flow, form) = await formFlow(PostgresColumnForm.self) {
            form.name = "puggledb_selftest_memo"
            form.type = "varchar(40)"
            form.isNotNull = false
            form.comment = ""
            flow.showReview()
            let script = flow.review?.change.script ?? ""
            check("explorer: Edit Column converts the type with USING, then comments and renames, in one transaction",
                  script == "BEGIN;\nALTER TABLE public.orders\n    ALTER COLUMN puggledb_selftest_note TYPE varchar(40) USING puggledb_selftest_note::varchar(40),\n"
                      + "    ALTER COLUMN puggledb_selftest_note DROP NOT NULL;\nCOMMENT ON COLUMN public.orders.puggledb_selftest_note IS NULL;\n"
                      + "ALTER TABLE public.orders RENAME COLUMN puggledb_selftest_note TO puggledb_selftest_memo;\nCOMMIT;", script)
            let ran = await flow.review?.run() ?? false
            let changed = await waitFor(10) {
                structure.details?.columns.first { $0.name == "puggledb_selftest_memo" }.map {
                    $0.type.name == "character varying(40)" && $0.isNullable && $0.comment == nil } == true
            }
            check("explorer: Run changes the column", ran && changed)
        } else {
            check("explorer: Edit Column opens its sheet", false)
        }

        // A change the server refuses says why, and stays on the sheet.
        structure.addColumn()
        if let (flow, form) = await formFlow(PostgresColumnForm.self) {
            form.name = "puggledb_selftest_required"
            form.type = "integer"
            form.isNotNull = true
            flow.showReview()
            let ran = await flow.review?.run() ?? true
            let unchanged = await !columnNames().contains("puggledb_selftest_required")
            check("explorer: a change the server refuses shows the server’s message on the sheet, and nothing changes",
                  !ran && flow.review?.problem?.contains("contains null values") == true && window.attachedSheet != nil && unchanged,
                  flow.review?.problem ?? "no message")
            flow.close()
            _ = await waitFor { window.attachedSheet == nil }
        }

        // The column dropped.
        structure.dropColumn("puggledb_selftest_memo")
        if let review = PostgresChangeState.shown, await waitFor(5, { window.attachedSheet != nil }) {
            check("explorer: Drop Column reviews ALTER TABLE … DROP COLUMN", review.change.script == "ALTER TABLE public.orders DROP COLUMN puggledb_selftest_memo;",
                  review.change.script)
            let ran = await review.run()
            let gone = await waitFor(10) { structure.details?.columns.contains { $0.name == "puggledb_selftest_memo" } == false }
            let goneFromServer = await !columnNames().contains("puggledb_selftest_memo")
            check("explorer: Run drops the column, and the structure tab shows it gone", ran && gone && goneFromServer)
        } else {
            check("explorer: Drop Column opens its review", false)
        }

        // An index made without locking the table, then dropped the same way.
        structure.addIndex()
        if let (flow, form) = await formFlow(PostgresIndexForm.self) {
            form.name = "puggledb_selftest_idx"
            form.keys = [.init(text: "customer_id"), .init(text: "ordered_at", isDescending: true)]
            form.usesCondition = true
            form.condition = "status <> 'cancelled'"
            form.concurrently = true
            flow.showReview()
            let change = flow.review?.change
            check("explorer: Add Index with CONCURRENTLY reviews its statement, to run outside a transaction",
                  change?.script == "CREATE INDEX CONCURRENTLY puggledb_selftest_idx ON public.orders (customer_id, ordered_at DESC)\nWHERE status <> 'cancelled';"
                      && change?.mode == .eachOnItsOwn, change?.script ?? "")
            let ran = await flow.review?.run() ?? false
            check("explorer: Run makes the index", every(ran, await waitFor(10) {
                structure.details?.indexes.first { $0.name == "puggledb_selftest_idx" }?.predicate?.contains("cancelled") == true
            }))
        }
        structure.dropIndex("puggledb_selftest_idx")
        if let review = PostgresChangeState.shown, review.options.contains(where: { $0.id == "concurrently" }) {
            review.options[review.options.firstIndex { $0.id == "concurrently" } ?? 0].isOn = true
            check("explorer: Drop Index can drop it without locking the table",
                  review.change.script == "DROP INDEX CONCURRENTLY public.puggledb_selftest_idx;" && review.change.mode == .eachOnItsOwn, review.change.script)
            let ran = await review.run()
            check("explorer: Run drops the index",
                  every(ran, await waitFor(10) { structure.details?.indexes.contains { $0.name == "puggledb_selftest_idx" } == false }))
        } else {
            check("explorer: Drop Index opens its review", false)
        }

        // A check constraint added and dropped.
        structure.addConstraint(.check)
        if let (flow, form) = await formFlow(PostgresConstraintForm.self) {
            form.name = "puggledb_selftest_check"
            form.expression = "shipped_at IS NULL OR shipped_at >= ordered_at"
            flow.showReview()
            check("explorer: Add Check Constraint reviews ALTER TABLE … ADD CONSTRAINT … CHECK",
                  flow.review?.change.script
                      == "ALTER TABLE public.orders ADD CONSTRAINT puggledb_selftest_check CHECK (shipped_at IS NULL OR shipped_at >= ordered_at);",
                  flow.review?.change.script ?? "")
            let ran = await flow.review?.run() ?? false
            check("explorer: Run adds the check", every(ran, await waitFor(10) { structure.constraints.contains { $0.name == "puggledb_selftest_check" } }))
        }
        structure.dropConstraint("puggledb_selftest_check")
        if let review = PostgresChangeState.shown {
            let ran = await review.run()
            check("explorer: Drop Constraint drops it",
                  every(ran, review.change.script == "ALTER TABLE public.orders DROP CONSTRAINT puggledb_selftest_check;",
                        await waitFor(10) { !structure.constraints.contains { $0.name == "puggledb_selftest_check" } }), review.change.script)
        }
        structure.addConstraint(.unique)
        if let (flow, form) = await formFlow(PostgresConstraintForm.self) {
            form.columns = [.init(name: "customer_id"), .init(name: "ordered_at")]
            flow.showReview()
            check("explorer: Add Unique Constraint reviews ALTER TABLE … ADD UNIQUE, letting the server name it",
                  flow.review?.change.script == "ALTER TABLE public.orders ADD UNIQUE (customer_id, ordered_at);", flow.review?.change.script ?? "")
            flow.close()
            _ = await waitFor { window.attachedSheet == nil }
        }

        // MARK: A table made, given a foreign key, emptied, renamed and dropped
        workspace.closeTabs { _ in true }
        workspace.treeSelection = .schema(id, database: database, schema: "public")
        controller.newTable(nil)
        let pets = PGRelationRef(database: database, schema: "public", name: "puggledb_selftest_pets")
        if let (flow, form) = await formFlow(PostgresNewTableForm.self) {
            form.name = pets.name
            form.rows = [
                .init(column: .init(name: "id", type: "bigint", identity: .always, isPrimaryKey: true)),
                .init(column: .init(name: "name", type: "text", isNotNull: true)),
                .init(column: .init(name: "owner_id", type: "integer")),
                .init(column: .init(name: "", type: "text")),
            ]
            check("explorer: New Table shows its CREATE TABLE as it’s filled in, leaving out rows without a name",
                  form.preview == "CREATE TABLE public.puggledb_selftest_pets (\n    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,\n"
                      + "    name text NOT NULL,\n    owner_id integer\n);", form.preview)
            let made = await flow.runNow()
            check("explorer: Create makes the table, and the explorer lists and selects it",
                  every(made, await waitFor(10) { publicSchema.relation(pets.name) != nil && workspace.treeSelection == .relation(id, pets) }))
        } else {
            check("explorer: New Table opens its sheet", false)
        }
        let petsStructure = workspace.openStructure(pets, in: connection).structure
        _ = await waitFor(10) { petsStructure?.details != nil }
        petsStructure?.addForeignKey(on: "owner_id")
        if let (flow, form) = await formFlow(PostgresForeignKeyForm.self) {
            _ = await waitFor(10) { !form.targets.isEmpty }
            await form.choose(customers)
            form.onDelete = .cascade
            flow.showReview()
            check("explorer: Add Foreign Key pairs the column with the other table’s key",
                  flow.review?.change.script == "ALTER TABLE public.puggledb_selftest_pets ADD FOREIGN KEY (owner_id)\n    REFERENCES public.customers (id) ON DELETE CASCADE;",
                  flow.review?.change.script ?? "")
            let ran = await flow.review?.run() ?? false
            check("explorer: Run adds the foreign key", every(ran, await waitFor(10) {
                petsStructure?.constraints.contains { $0.kind == .foreignKey && $0.foreignKey?.table == customers } == true
            }))
        }
        workspace.closeTabs { _ in true }
        workspace.treeSelection = .relation(id, pets)
        controller.truncateTable(nil)
        if let review = PostgresChangeState.shown {
            review.options[review.options.firstIndex { $0.id == "restart" } ?? 0].isOn = true
            let refused = !review.canRun
            review.typedName = pets.name
            check("explorer: Truncate… asks for the table’s name, then reviews TRUNCATE … RESTART IDENTITY",
                  refused && review.canRun && review.change.script == "TRUNCATE public.puggledb_selftest_pets RESTART IDENTITY;", review.change.script)
            check("explorer: Run empties the table", await review.run())
        }
        controller.renameRelation(nil)
        let dogs = PGRelationRef(database: database, schema: "public", name: "puggledb_selftest_dogs")
        if let (flow, form) = await formFlow(PostgresRenameForm.self) {
            form.name = dogs.name
            flow.showReview()
            check("explorer: Rename… reviews ALTER TABLE … RENAME TO",
                  flow.review?.change.script == "ALTER TABLE public.puggledb_selftest_pets RENAME TO puggledb_selftest_dogs;", flow.review?.change.script ?? "")
            let ran = await flow.review?.run() ?? false
            check("explorer: Run renames it, and the explorer follows", every(ran, await waitFor(10) {
                publicSchema.relation(dogs.name) != nil && publicSchema.relation(pets.name) == nil && workspace.treeSelection == .relation(id, dogs)
            }))
        }
        workspace.openStructure(dogs, in: connection)
        workspace.treeSelection = .relation(id, dogs)
        controller.dropRelation(nil)
        if let review = PostgresChangeState.shown {
            review.options[0].isOn = true
            review.typedName = dogs.name
            check("explorer: Drop… asks for a table’s name and offers CASCADE",
                  review.confirmName == dogs.name && review.change.script == "DROP TABLE public.puggledb_selftest_dogs CASCADE;", review.change.script)
            let ran = await review.run()
            let listed = await waitFor(10) { publicSchema.relation(dogs.name) == nil }
            check("explorer: Run drops it, closes its tabs and the explorer lists it no more",
                  ran && listed && !workspace.tabs.contains { $0.relation == dogs })
        }

        // MARK: DDL
        let ddlTab = workspace.openDDL(.relation(orders), named: orders.name, schema: orders.schema, in: connection)
        _ = await waitFor(10) { ddlTab.ddl?.text != nil }
        check("explorer: a DDL tab shows the SQL that makes the table", ddlTab.ddl?.text?.contains("CREATE TABLE public.orders (") == true,
              ddlTab.ddl?.error ?? "")
        check("explorer: its SQL is colored as PostgreSQL’s", PostgresSQL.tokens(in: ddlTab.ddl?.text ?? "").contains { $0.kind == .keyword })
        let consoles = workspace.tabs.count
        ddlTab.ddl?.openInConsole()
        check("explorer: Open in Console opens the DDL in a new console", workspace.tabs.count == consoles + 1 && workspace.selectedTab?.title == "Console")
        if let function = publicSchema.functions?.first(where: { $0.name == "top_products" }) {
            workspace.treeSelection = .function(id, database: database, schema: "public", oid: function.oid)
            controller.showDDL(nil)
            _ = await waitFor(10) { workspace.selectedTab?.ddl?.text != nil }
            check("explorer: Show DDL on a function shows its definition",
                  workspace.selectedTab?.ddl?.text?.contains("FUNCTION public.top_products") == true, workspace.selectedTab?.ddl?.error ?? "")
        }
        workspace.treeSelection = .schema(id, database: database, schema: "public")
        controller.showDDL(nil)
        check("explorer: Show DDL on a schema opens the schema’s", workspace.selectedTab?.ddl?.object == .schema(database: database, name: "public"))
        workspace.closeTabs { _ in true }

        // MARK: A schema made and dropped
        workspace.treeSelection = .database(id, database)
        controller.newSchema(nil)
        let scratchSchema = "puggledb_selftest_schema"
        if let (flow, form) = await formFlow(PostgresNewSchemaForm.self) {
            form.name = scratchSchema
            form.comment = "Made by the self-test"
            check("explorer: New Schema shows its SQL", form.preview == "BEGIN;\nCREATE SCHEMA puggledb_selftest_schema;\n"
                  + "COMMENT ON SCHEMA puggledb_selftest_schema IS 'Made by the self-test';\nCOMMIT;", form.preview)
            check("explorer: Create makes the schema and selects it", every(await flow.runNow(), await waitFor(10) {
                shop.schema(scratchSchema) != nil && workspace.treeSelection == .schema(id, database: database, schema: scratchSchema)
            }))
        }
        controller.dropSchema(nil)
        if let review = PostgresChangeState.shown {
            review.options[0].isOn = true
            review.typedName = scratchSchema
            check("explorer: Drop Schema… reviews DROP SCHEMA with CASCADE", review.change.script == "DROP SCHEMA puggledb_selftest_schema CASCADE;")
            check("explorer: Run drops the schema", every(await review.run(), await waitFor(10) { shop.schema(scratchSchema) == nil }))
        }

        // MARK: A database made and dropped, outside a transaction
        workspace.treeSelection = .connection(id)
        controller.addDatabase(nil)
        let scratchDatabase = "puggledb_selftest_db"
        if let (flow, form) = await formFlow(PostgresNewDatabaseForm.self) {
            form.name = scratchDatabase
            form.template = "template0"
            check("explorer: New Database shows CREATE DATABASE, to run on its own",
                  form.preview == "CREATE DATABASE puggledb_selftest_db ENCODING 'UTF8' TEMPLATE template0;"
                      && flow.makeChange()?.change.mode == .eachOnItsOwn, form.preview)
            check("explorer: Create makes the database, and the explorer lists and selects it", every(await flow.runNow(), await waitFor(10) {
                connection.database(scratchDatabase) != nil && workspace.treeSelection == .database(id, scratchDatabase)
            }))
        }
        // Opening it leaves the explorer's own connections to it, which Drop Database closes for it.
        await connection.database(scratchDatabase)?.loadSchemas()
        controller.dropDatabase(nil)
        if let review = PostgresChangeState.shown {
            let forced = await waitFor(10) { review.isOn("force") }
            check("explorer: Drop Database… asks for the name, and closes PuggleDB’s own connections to it first",
                  forced && !review.canRun && review.change.script == "DROP DATABASE puggledb_selftest_db WITH (FORCE);" && review.change.mode == .eachOnItsOwn,
                  review.change.script)
            review.typedName = scratchDatabase
            check("explorer: Run drops the database", every(await review.run(), await waitFor(10) { connection.database(scratchDatabase) == nil }),
                  review.problem ?? "")
        }

        // MARK: Maintenance, each statement on its own
        func dismissAlert() async {
            _ = await waitFor { window.attachedSheet != nil }
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            _ = await waitFor { window.attachedSheet == nil }
        }
        workspace.treeSelection = .relation(id, orders)
        controller.vacuumTable(nil)
        if let review = PostgresChangeState.shown {
            check("explorer: Vacuum… reviews VACUUM (ANALYZE), to run outside a transaction",
                  review.change.script == "VACUUM (ANALYZE) public.orders;" && review.change.mode == .eachOnItsOwn, review.change.script)
            check("explorer: Run vacuums the table (which only works outside a transaction)", await review.run(), review.problem ?? "")
            await dismissAlert()
        }
        controller.reindex(.index(orders, name: "orders_open_idx"), named: "orders_open_idx", on: connection)
        if let review = PostgresChangeState.shown {
            check("explorer: Reindex… on an index rebuilds that index", every(review.change.script == "REINDEX INDEX public.orders_open_idx;", await review.run()),
                  review.problem ?? review.change.script)
            await dismissAlert()
        }
        workspace.treeSelection = .relation(id, dailySales)
        controller.refreshMaterializedView(nil)
        if let review = PostgresChangeState.shown {
            check("explorer: Refresh Materialized View… refreshes it",
                  every(review.change.script == "REFRESH MATERIALIZED VIEW analytics.daily_sales;", await review.run()), review.problem ?? review.change.script)
            await dismissAlert()
        }

        // MARK: A function dropped
        _ = try? await session.execute("CREATE FUNCTION public.puggledb_selftest_fn(a integer) RETURNS integer LANGUAGE sql AS 'SELECT a'", in: database)
        await publicSchema.loadObjects()
        if let function = publicSchema.functions?.first(where: { $0.name == "puggledb_selftest_fn" }) {
            workspace.treeSelection = .function(id, database: database, schema: "public", oid: function.oid)
            controller.dropFunction(nil)
            if let review = PostgresChangeState.shown {
                check("explorer: Drop Function… reviews DROP FUNCTION with its arguments",
                      review.change.script == "DROP FUNCTION public.puggledb_selftest_fn(a integer);", review.change.script)
                check("explorer: Run drops the function", every(await review.run(), await waitFor(10) {
                    publicSchema.functions?.contains { $0.name == "puggledb_selftest_fn" } == false
                }))
            }
        } else {
            check("explorer: a function made for the self-test is listed", false)
        }

        await cleanUpExplorerScratch(session)
        workspace.treeSelection = .connection(id)
    }

    /// Whether every condition holds (each worked out, unlike with &&).
    private static func every(_ conditions: Bool...) -> Bool { conditions.allSatisfy { $0 } }

    /// Drops whatever the explorer's checks made, in case a run stopped half-way.
    private static func cleanUpExplorerScratch(_ session: any PostgresSession) async {
        let statements = [
            "DROP TABLE IF EXISTS public.puggledb_selftest_pets, public.puggledb_selftest_dogs CASCADE",
            "ALTER TABLE public.orders DROP COLUMN IF EXISTS puggledb_selftest_note, DROP COLUMN IF EXISTS puggledb_selftest_memo, "
                + "DROP COLUMN IF EXISTS puggledb_selftest_required, DROP CONSTRAINT IF EXISTS puggledb_selftest_check",
            "DROP INDEX IF EXISTS public.puggledb_selftest_idx",
            "DROP SCHEMA IF EXISTS puggledb_selftest_schema CASCADE",
            "DROP FUNCTION IF EXISTS public.puggledb_selftest_fn(integer)",
        ]
        for statement in statements { _ = try? await session.execute(statement, in: "pugshop") }
        _ = try? await session.execute("DROP DATABASE IF EXISTS puggledb_selftest_db WITH (FORCE)", in: "postgres")
    }
}
#endif
