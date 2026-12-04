#if DEBUG
import AppKit
import PuggleDBKit

extension SelfTest {
    /// The PostgreSQL self-test's checks of the table (see SelfTest+Postgres.swift), on the sample database: paging and
    /// filtering, sorting by a header, editing (submitted, read back, reverted; rows added and deleted), foreign keys,
    /// and the visual query builder with the filter bar. Everything it changes it puts back.
    static func checkPostgresTable(app: AppModel, controller: PostgresWindowController, connection: PostgresOpenConnection) async {
        let workspace = controller.workspace
        let tabsBefore = Set(workspace.tabs.map(\.id))
        defer {
            for tab in workspace.tabs where !tabsBefore.contains(tab.id) {
                tab.table?.revert()
                workspace.closeTab(tab.id)
            }
        }
        func relation(_ name: String) -> PGRelationRef { PGRelationRef(database: "pugshop", schema: "public", name: name) }
        func loaded(_ table: PostgresTableModel) async -> Bool {
            await waitFor(15) { table.ranQuery != nil && !table.isRunning }
        }
        func run(_ table: PostgresTableModel, where condition: String = "", orderBy: String = "") async {
            table.whereText = condition
            table.orderByText = orderBy
            table.readBarIntoBuilder()
            table.run()
            _ = await waitFor(10) { !table.isRunning }
        }

        guard let orders = workspace.openTable(relation("orders"), in: connection).table else {
            check("PostgreSQL: a table opens in a tab", false)
            return
        }
        let opened = await loaded(orders)
        check("PostgreSQL: a table tab reads the table's structure and its first page", opened && orders.details != nil && orders.runError == nil,
              orders.runError ?? "")
        guard opened, orders.runError == nil else { return }
        let grid = orders.grid
        orders.setPageSize(50)
        _ = await waitFor { !orders.isRunning }
        // Without an ORDER BY the server's order changes as rows are updated: page through them by key.
        await run(orders, orderBy: "id")

        // MARK: Columns and paging
        let id = grid.columnIndex(named: "id") ?? 0
        let customerID = grid.columnIndex(named: "customer_id") ?? 0
        check("PostgreSQL: the grid's columns come with their types and keys",
              grid.columns[id].isPrimaryKey && grid.columns[id].type.category == .integer && grid.columns[customerID].foreignKey?.table.name == "customers"
                  && grid.columns.first { $0.name == "status" }?.type.enumLabels?.contains("shipped") == true)
        check("PostgreSQL: the first page shows a page of rows, with the planner's estimate of them all",
              grid.rows.count == 50 && grid.value(row: 0, column: id) == "1" && orders.readout == "1–50 of ~200", orders.readout)
        orders.nextPage()
        _ = await waitFor { !orders.isRunning && orders.pagination.pageIndex == 1 }
        check("PostgreSQL: the next page shows the rows after it", grid.value(row: 0, column: id) == "51" && orders.readout == "51–100 of ~200",
              orders.readout)
        orders.lastPage()
        _ = await waitFor(10) { !orders.isRunning && !orders.isCounting && orders.pagination.pageIndex == 3 }
        check("PostgreSQL: Last Page counts the rows first, then shows the last of them",
              orders.exactTotal == 200 && orders.readout == "151–200 of 200" && !orders.canGoToNext, orders.readout)
        orders.firstPage()
        _ = await waitFor { !orders.isRunning && orders.pagination.pageIndex == 0 }
        check("PostgreSQL: First Page goes back to the start", grid.value(row: 0, column: id) == "1")

        // MARK: Filtering
        await run(orders, where: "status = 'cancelled'")
        let statuses = grid.rows.compactMap { $0.value(grid.columnIndex(named: "status") ?? 0) }
        check("PostgreSQL: a WHERE filters the rows, and a page that isn't full counts them",
              statuses.count == 8 && statuses.allSatisfy { $0 == "cancelled" } && orders.readout == "1–8 of 8", orders.readout)
        grid.select(rows: [0, 2])
        let exportChoices = orders.exportChoices()
        let filteredExport: Bool = if case .relation(_, let query?)? = exportChoices.first?.source { query.whereClause == "status = 'cancelled'" } else { false }
        let selectedExport: Bool = if exportChoices.count == 3, case .rows(let columns, let rows, "orders") = exportChoices[1].source,
                                      let status = columns.firstIndex(where: { $0.name == "status" }) {
            rows.count == 2 && rows.allSatisfy { $0[status] == "cancelled" }
        } else { false }
        check("PostgreSQL: Export offers the rows the filter gives, the selected rows and every row of the table",
              exportChoices.map(\.title) == ["The rows the filter gives (8)", "The 2 selected rows", "Every row of orders"] && filteredExport && selectedExport,
              "\(exportChoices.map(\.title))")
        grid.select(rows: [])
        let ran = orders.ranQuery
        orders.whereText = "status = 'cancelled"
        check("PostgreSQL: an unclosed string in the WHERE is a problem, marked where it starts",
              orders.whereProblem?.range.location == 9 && orders.whereProblem?.message.contains("closed") == true,
              orders.whereProblem.map { "\($0.message) at \($0.range)" } ?? "none")
        orders.run()
        check("PostgreSQL: a WHERE with a problem is never sent", orders.ranQuery == ran && orders.notice?.isError == true && !orders.isRunning)
        orders.orderByText = "ordered_at DESC; DROP TABLE orders"
        check("PostgreSQL: a semicolon in the ORDER BY is a problem too", orders.orderByProblem != nil)

        // MARK: Sorting by a header
        await run(orders)
        grid.controller.sort(PostgresGridSortRequest(column: customerID, ascending: nil, adding: false))
        _ = await waitFor { !orders.isRunning && orders.ranQuery?.orderBy == "customer_id" }
        var customers = grid.rows.compactMap { $0.value(customerID).flatMap(Int.init) }
        check("PostgreSQL: clicking a header sorts by its column, writing the ORDER BY",
              orders.orderByText == "customer_id" && customers == customers.sorted() && grid.sortIndicators == [PostgresGridSort(column: "customer_id", ascending: true)]
                  && orders.builder.sort.map(\.column) == ["customer_id"], orders.orderByText)
        grid.controller.sort(PostgresGridSortRequest(column: customerID, ascending: nil, adding: false))
        _ = await waitFor { !orders.isRunning && orders.ranQuery?.orderBy == "customer_id DESC" }
        customers = grid.rows.compactMap { $0.value(customerID).flatMap(Int.init) }
        check("PostgreSQL: clicking it again sorts the other way", orders.orderByText == "customer_id DESC" && customers == customers.sorted(by: >),
              orders.orderByText)
        grid.controller.sort(PostgresGridSortRequest(column: id, ascending: nil, adding: true))
        _ = await waitFor { !orders.isRunning && orders.ranQuery?.orderBy == "customer_id DESC, id" }
        check("PostgreSQL: ⇧-clicking another header sorts by it next", orders.orderByText == "customer_id DESC, id"
              && grid.sortIndicators.map(\.column) == ["customer_id", "id"], orders.orderByText)

        // MARK: The keyboard
        await run(orders, where: "id <= 3", orderBy: "id")
        func key(_ code: UInt16, _ characters: String = "") -> NSEvent? {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: controller.window?.windowNumber ?? 0,
                             context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
        }
        grid.select(rows: [1])
        let shown = grid.shownColumns
        if let right = key(124) { _ = grid.controller.handleKey(right); _ = grid.controller.handleKey(right) }
        check("PostgreSQL: the right arrow moves the focused cell across the row", grid.focusedColumn == shown[1] && grid.selectedRows == [1],
              "\(String(describing: grid.focusedColumn))")
        if let left = key(123) { _ = grid.controller.handleKey(left) }
        check("PostgreSQL: the left arrow moves it back", grid.focusedColumn == shown[0])
        if let delete = key(51, "\u{7F}") { _ = grid.controller.handleKey(delete) }
        check("PostgreSQL: Delete marks the selected rows to be deleted, waiting", grid.rows[1].isDeleted && orders.hasChanges)
        orders.revert()
        if let escape = key(53, "\u{1B}") { _ = grid.controller.handleKey(escape) }
        check("PostgreSQL: Escape gives the focus back to whole rows", grid.focusedColumn == nil && grid.selectedRows == [1])

        // MARK: A console's grid sorts its rows itself
        let console = PostgresResultsGridModel()
        console.show(columns: [PGColumn(name: "n", typeOID: PGTypeOID.int4), PGColumn(name: "word", typeOID: PGTypeOID.text)],
                     rows: [["10", "ten"], ["9", "nine"], [nil, "none"], ["100", "hundred"]])
        console.controller.sort(PostgresGridSortRequest(column: 0, ascending: nil, adding: false))
        check("PostgreSQL: a grid without an ORDER BY to write sorts its rows by their type, NULLs last",
              console.rows.map { $0.value(1) } == ["nine", "ten", "hundred", "none"] && console.sortIndicators == [PostgresGridSort(column: "n", ascending: true)],
              console.rows.compactMap { $0.value(1) }.joined(separator: ", "))
        console.select(rows: [0, 1], column: 1)
        check("PostgreSQL: ⌘C copies the focused cells' values, a line each", console.copyText() == "nine\nten")
        console.select(rows: [3])
        check("PostgreSQL: …or whole rows as tab-separated values", console.copyText() == "\tnone", (console.copyText() ?? "nil").debugDescription)

        // MARK: Copying
        let csv = grid.text(rows: [0], format: .csv)
        let inserts = grid.text(rows: [0, 1], format: .sqlInsert)
        check("PostgreSQL: rows copy as CSV and as INSERTs into their table",
              csv.hasPrefix("id,public_id,customer_id,status") && inserts.components(separatedBy: "INSERT INTO public.orders (").count == 3,
              String(csv.prefix(60)))

        // MARK: An edit submitted, read back, then reverted
        let note = grid.columnIndex(named: "note") ?? 0
        let originalNote = grid.value(row: 0, column: note)
        grid.setValue("Self-test: leave it by the door", row: 0, column: note)
        check("PostgreSQL: an edited cell waits to be submitted", orders.hasChanges && grid.rows[0].edited == [note] && grid.changedRowCount == 1)
        let preview = (try? orders.previewSQL()) ?? ""
        check("PostgreSQL: Preview SQL shows the UPDATE that finds the row by its key, in a transaction",
              preview.hasPrefix("BEGIN;\nUPDATE public.orders SET note = 'Self-test: leave it by the door'::text WHERE id = '1'::integer RETURNING *;")
                  && preview.hasSuffix("COMMIT;"), preview)
        let submitted = await orders.submit()
        check("PostgreSQL: Submit sends the change, and the row comes back as the server stored it",
              submitted && !orders.hasChanges && grid.value(row: 0, column: note) == "Self-test: leave it by the door" && orders.notice?.text == "1 row changed.",
              orders.notice?.text ?? "")
        orders.refresh()
        _ = await waitFor { !orders.isRunning }
        check("PostgreSQL: reading the page again shows the change", grid.value(row: 0, column: note) == "Self-test: leave it by the door")
        grid.setValue("Not this one", row: 0, column: note)
        orders.revert()
        check("PostgreSQL: Revert drops a change that wasn't submitted", !orders.hasChanges && grid.value(row: 0, column: note) == "Self-test: leave it by the door")
        grid.setValue(originalNote, row: 0, column: note)
        _ = await orders.submit()
        orders.refresh()
        _ = await waitFor { !orders.isRunning }
        check("PostgreSQL: the edit is put back as it was", grid.value(row: 0, column: note) == originalNote && !orders.hasChanges)
        grid.setValue("Self-test: undo me", row: 0, column: note)
        // The undo group closes at the end of the run loop's turn.
        try? await Task.sleep(for: .milliseconds(60))
        controller.window?.undoManager?.undo()
        check("PostgreSQL: Undo puts an edited cell back", grid.value(row: 0, column: note) == originalNote && !orders.hasChanges)
        try? await Task.sleep(for: .milliseconds(60))
        controller.window?.undoManager?.redo()
        check("PostgreSQL: …and Redo changes it again", grid.value(row: 0, column: note) == "Self-test: undo me" && orders.hasChanges)
        orders.revert()
        workspace.selectedTabID = workspace.tabs.first { $0.table === orders }?.id
        func menuItem(_ action: Selector) -> (enabled: Bool, title: String) {
            let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
            return (controller.validateMenuItem(item), item.title)
        }
        let count = menuItem(#selector(PostgresWindowController.countDocuments(_:)))
        let add = menuItem(#selector(PostgresWindowController.insertDocument(_:)))
        check("PostgreSQL: the menu bar's shared commands take rows' words in a table tab",
              count == (true, "Count Rows") && add == (true, "Add Row") && menuItem(#selector(PostgresWindowController.runQuery(_:))).enabled,
              "\(count) \(add)")
        check("PostgreSQL: Submit Changes waits for a change", !menuItem(#selector(PostgresWindowController.submitChanges(_:))).enabled)
        grid.setValue("Self-test: menus", row: 0, column: note)
        check("PostgreSQL: …and is there once there's one", menuItem(#selector(PostgresWindowController.submitChanges(_:))).enabled
              && menuItem(#selector(PostgresWindowController.revertChanges(_:))).enabled)
        orders.revert()
        let refused = grid.setValue("twelve", row: 0, column: customerID)
        check("PostgreSQL: a value that isn't of the column's type is refused before anything waits",
              refused == "“twelve” isn’t a whole number." && !orders.hasChanges, refused ?? "accepted")
        check("PostgreSQL: NULL is refused for a NOT NULL column", grid.setValue(nil, row: 0, column: customerID) != nil && !orders.hasChanges)

        // MARK: The value editor
        let status = grid.columnIndex(named: "status") ?? 0
        grid.openValueEditor(row: 1, column: note)
        let editor = PostgresValueEditor.shown
        let startedNull = editor?.isNull == true
        editor?.text = "Two lines,\nin the value editor"
        check("PostgreSQL: typing into a NULL value in the value editor makes it a value", startedNull && editor?.isNull == false)
        editor?.commit()
        check("PostgreSQL: the value editor sets a cell's value", grid.value(row: 1, column: note) == "Two lines,\nin the value editor" && orders.hasChanges
              && PostgresValueEditor.shown == nil)
        orders.revert()
        grid.openValueEditor(row: 1, column: status)
        PostgresValueEditor.shown?.text = "lost"
        check("PostgreSQL: the value editor checks a value against the column's type",
              PostgresValueEditor.shown?.problem?.contains("lost") == true, PostgresValueEditor.shown?.problem ?? "no problem")
        PostgresValueEditor.shown?.close()

        // MARK: A row added and deleted
        guard let categories = workspace.openTable(relation("categories"), in: connection).table, await loaded(categories) else {
            check("PostgreSQL: categories opens", false)
            return
        }
        let categoryGrid = categories.grid
        let categoryCount = categoryGrid.rows.count
        let added = categoryGrid.addRow()
        check("PostgreSQL: a new row starts with every cell at its default",
              categoryGrid.rows[added].isNew && categoryGrid.rows[added].defaults.count == categoryGrid.columns.count && categories.hasChanges)
        check("PostgreSQL: a new row without a value its column needs isn't sent",
              categories.changesProblem()?.contains("“id”") == true, categories.changesProblem() ?? "no problem")
        categoryGrid.setValue("9901", row: added, column: categoryGrid.columnIndex(named: "id") ?? 0)
        categoryGrid.setValue("Self-Test Category", row: added, column: categoryGrid.columnIndex(named: "name") ?? 0)
        let insertPreview = (try? categories.previewSQL()) ?? ""
        check("PostgreSQL: a new row's INSERT names only the cells given a value",
              insertPreview.contains("INSERT INTO public.categories (id, name) VALUES ('9901'::integer, 'Self-Test Category'::text) RETURNING *;"), insertPreview)
        let inserted = await categories.submit()
        check("PostgreSQL: Submit inserts the row, which comes back as stored",
              inserted && !categoryGrid.rows[added].isNew && categoryGrid.value(row: added, column: categoryGrid.columnIndex(named: "id") ?? 0) == "9901"
                  && categories.notice?.text == "1 row added.", categories.notice?.text ?? "")
        categoryGrid.select(rows: [added])
        categories.deleteSelectedRows()
        check("PostgreSQL: a row to delete waits, marked, until it's submitted", categoryGrid.rows[added].isDeleted && categories.hasChanges)
        let deleted = await categories.submit()
        categories.refresh()
        _ = await waitFor { !categories.isRunning }
        check("PostgreSQL: Submit deletes it", deleted && categoryGrid.rows.count == categoryCount
              && !categoryGrid.rows.contains { $0.value(categoryGrid.columnIndex(named: "id") ?? 0) == "9901" })

        // MARK: Defaults, identity and generated columns
        guard let customersTable = workspace.openTable(relation("customers"), in: connection).table, await loaded(customersTable) else { return }
        let customerGrid = customersTable.grid
        let newCustomer = customerGrid.addRow()
        let customerKey = customerGrid.columnIndex(named: "id") ?? 0
        check("PostgreSQL: an identity ALWAYS cell can't be typed into, in a new row or an old one",
              !customerGrid.canEdit(row: newCustomer, column: customerKey) && !customerGrid.canEdit(row: 0, column: customerKey))
        customerGrid.setValue("Self Test", row: newCustomer, column: customerGrid.columnIndex(named: "name") ?? 0)
        customerGrid.setValue("self.test@pugmail.example", row: newCustomer, column: customerGrid.columnIndex(named: "email") ?? 0)
        let customerInsert = (try? customersTable.previewSQL()) ?? ""
        check("PostgreSQL: the INSERT leaves the identity and the defaults to the server",
              customerInsert.contains("INSERT INTO public.customers (name, email) VALUES ('Self Test'::text, 'self.test@pugmail.example'::")
                  && customerInsert.contains(") RETURNING *;"),
              customerInsert)
        customersTable.revert()
        guard let lines = workspace.openTable(relation("order_items"), in: connection).table, await loaded(lines) else { return }
        let lineTotal = lines.grid.columnIndex(named: "line_total") ?? 0
        check("PostgreSQL: a generated column can't be changed", !lines.grid.canEdit(row: 0, column: lineTotal)
              && lines.grid.canEdit(row: 0, column: lines.grid.columnIndex(named: "quantity") ?? 0))

        // MARK: Foreign keys
        await run(orders, where: "id = 5")
        let customerOfOrder = grid.value(row: 0, column: customerID) ?? ""
        grid.select(rows: [0], column: customerID)
        orders.goToReferencedRow()
        let referenced = workspace.selectedTab?.table
        _ = await waitFor(10) { referenced.map { $0.ranQuery != nil && !$0.isRunning } ?? false }
        check("PostgreSQL: Go to Referenced Row opens the referenced table filtered to that row",
              referenced?.relation.name == "customers" && referenced?.whereText == "id = '\(customerOfOrder)'" && referenced?.grid.rows.count == 1
                  && referenced?.grid.value(row: 0, column: referenced?.grid.columnIndex(named: "id") ?? 0) == customerOfOrder,
              referenced?.whereText ?? "no tab")
        if let referenced {
            referenced.grid.select(rows: [0])
            let references = referenced.referencingRows()
            let tables = Set(references.map(\.reference.table.name))
            check("PostgreSQL: Rows Referencing This lists the foreign keys that point at the row's table",
                  tables.isSuperset(of: ["orders", "reviews"]), tables.sorted().joined(separator: ", "))
            if let fromOrders = references.first(where: { $0.reference.table.name == "orders" }) {
                referenced.openReferencingRows(fromOrders.reference)
                let referencing = workspace.selectedTab?.table
                _ = await waitFor(10) { referencing.map { $0.ranQuery != nil && !$0.isRunning } ?? false }
                let ids = referencing?.grid.rows.compactMap { $0.value(referencing?.grid.columnIndex(named: "customer_id") ?? 0) } ?? []
                check("PostgreSQL: …and opens the rows that point at it", referencing?.relation.name == "orders" && !ids.isEmpty
                      && ids.allSatisfy { $0 == customerOfOrder } && ids.count == referencing?.exactTotal, "\(ids)")
            }
        }

        // MARK: The builder and the filter bar
        workspace.selectedTabID = workspace.tabs.first { $0.table === orders }?.id
        orders.clearFilter()
        orders.editBuilder { builder in
            builder.add(PGCondition(column: "status", op: .equals, values: ["shipped"]))
            builder.add(PGCondition(column: "customer_id", op: .isIn, values: ["3", "7"]))
            builder.sortBy("ordered_at", ascending: false)
        }
        check("PostgreSQL: the builder writes the WHERE and ORDER BY into the filter bar",
              orders.whereText == "status = 'shipped' AND customer_id IN (3, 7)" && orders.orderByText == "ordered_at DESC",
              orders.whereText + " / " + orders.orderByText)
        orders.whereText = "status = 'delivered' OR note IS NOT NULL"
        orders.barEdited()
        let followed = await waitFor(3) { orders.builder.root.match == .any && orders.builder.root.items.count == 2 }
        check("PostgreSQL: typing in the filter bar changes the builder once typing pauses", followed
              && orders.builder.root.items.compactMap(\.condition).map(\.column) == ["status", "note"])
        let builderBefore = orders.builder
        orders.whereText = "status = ("
        check("PostgreSQL: a filter bar with a problem leaves the builder as it was, and says why",
              !orders.readBarIntoBuilder() && orders.builder == builderBefore && orders.builderNote != nil)
        orders.clearFilter()
        check("PostgreSQL: Clear empties the filter bar and the builder", orders.whereText.isEmpty && orders.orderByText.isEmpty && orders.builder.isEmpty)

        // MARK: Dropping on the builder
        await run(orders, where: "id = 1")
        orders.clearFilter()
        guard let cell = grid.drag(row: 0, column: status), let part = PostgresBuilderParts.part(from: cell.data) else {
            check("PostgreSQL: a cell can be dragged", false)
            return
        }
        orders.drop([part], on: .end(group: orders.builder.root.id))
        let statusValue = grid.value(row: 0, column: status) ?? ""
        check("PostgreSQL: a cell dropped on the builder makes a condition on its column and value",
              orders.builder.root.items.last?.condition.map { $0.column == "status" && $0.op == .equals && $0.values == [statusValue] } == true
                  && orders.whereText == "status = '\(statusValue)'", orders.whereText)
        if grid.value(row: 0, column: note) == nil, let nullCell = grid.drag(row: 0, column: note), let nullPart = PostgresBuilderParts.part(from: nullCell.data) {
            orders.drop([nullPart], on: .end(group: orders.builder.root.id))
            check("PostgreSQL: a NULL cell makes IS NULL", orders.whereText == "status = '\(statusValue)' AND note IS NULL", orders.whereText)
        }
        if let header = grid.drag(row: nil, column: customerID), let headerPart = PostgresBuilderParts.part(from: header.data) {
            orders.drop([headerPart], on: .sort(nil))
            check("PostgreSQL: a header dropped on Order By sorts by its column", orders.orderByText == "customer_id", orders.orderByText)
        }
        if let explorerPart = PostgresBuilderParts.part(from: QueryPartDrag.field("ordered_at", value: nil).data) {
            orders.drop([explorerPart], on: .columns(nil))
            check("PostgreSQL: a plain column drag (the explorer's) goes into the columns shown", orders.builder.postgresSelectColumns() == ["ordered_at"])
        }
        let foreign = PostgresColumnDrag(column: "name", relation: relation("customers"))
        let conditionsBefore = orders.builder.root.items.count
        orders.drop([.column(foreign)], on: .end(group: orders.builder.root.id))
        check("PostgreSQL: a column from another table isn't taken", orders.builder.root.items.count == conditionsBefore && orders.builderNote != nil)
        orders.run()
        _ = await waitFor { !orders.isRunning }
        check("PostgreSQL: the builder's columns are the page's, with the key that finds the rows",
              grid.columns.map(\.name) == ["ordered_at", "id"], grid.columns.map(\.name).joined(separator: ", "))
        // A row added by double-clicking starts without a column, then takes the one chosen from its menu.
        orders.editBuilder { builder in
            builder.sort.append(PGSortColumn(column: ""))
            builder.columns.append(PGSelectColumn(column: ""))
        }
        check("PostgreSQL: a sort row or column without a column yet is left out",
              orders.orderByText == "customer_id" && orders.builder.postgresSelectColumns() == ["ordered_at"], orders.orderByText)
        if let newSort = orders.builder.sort.last, let newColumn = orders.builder.columns.last {
            orders.editBuilder { $0.updateSort(newSort.id) { $0.column = "ordered_at" } }
            orders.editBuilder { $0.updateSort(newSort.id) { $0.ascending = false } }
            orders.editBuilder { $0.updateColumn(newColumn.id) { $0.column = "status" } }
        }
        orders.run()
        _ = await waitFor { !orders.isRunning }
        check("PostgreSQL: a sort row or column added empty takes the column chosen for it",
              orders.orderByText == "customer_id, ordered_at DESC" && grid.columns.map(\.name) == ["ordered_at", "status", "id"],
              orders.orderByText + " / " + grid.columns.map(\.name).joined(separator: ", "))
        orders.clearFilter()

        // MARK: Closing with changes asks first
        await run(orders, where: "id <= 3", orderBy: "id")
        grid.setValue("Self-test: closing", row: 0, column: grid.columnIndex(named: "note") ?? 0)
        let ordersTab = workspace.tabs.first { $0.table === orders }
        if let ordersTab, let window = controller.window {
            workspace.closeTab(ordersTab.id)
            let asked = await waitFor(3) { window.attachedSheet != nil }
            check("PostgreSQL: closing a tab with changes asks first", asked && workspace.tabs.contains { $0.id == ordersTab.id })
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .alertThirdButtonReturn) }
            _ = await waitFor(3) { window.attachedSheet == nil }
            check("PostgreSQL: …and Cancel keeps the tab and its changes", workspace.tabs.contains { $0.id == ordersTab.id } && orders.hasChanges)
            check("PostgreSQL: closing the window with changes asks first", !controller.windowShouldClose(window) && window.attachedSheet != nil)
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .alertSecondButtonReturn) }
            _ = await waitFor(3) { window.attachedSheet == nil }
            var disconnected = false
            controller.confirmDiscardingTableChanges(of: connection.id) { disconnected = true }
            check("PostgreSQL: so does disconnecting", !disconnected && window.attachedSheet != nil)
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .alertSecondButtonReturn) }
            _ = await waitFor(3) { window.attachedSheet == nil }
            check("PostgreSQL: …and Cancel keeps the window, the connection and the changes", !disconnected && orders.hasChanges && window.isVisible)
            orders.revert()
            workspace.closeTab(ordersTab.id)
            check("PostgreSQL: without changes it closes at once", !workspace.tabs.contains { $0.id == ordersTab.id })
        }

        // MARK: What can't be edited
        guard let view = workspace.openTable(relation("big_spenders"), in: connection).table, await loaded(view) else { return }
        check("PostgreSQL: a view's rows can't be edited", view.editing.allowsChanges == false && !view.grid.isEditable
              && !view.grid.canEdit(row: 0, column: 0), "\(view.editing)")
        guard let session = connection.session else { return }
        let scratch = relation("table_selftest_notes")
        _ = try? await session.execute("CREATE TABLE public.table_selftest_notes (note text, written_at timestamptz DEFAULT now())", in: "pugshop")
        if let notes = workspace.openTable(scratch, in: connection).table, await loaded(notes) {
            check("PostgreSQL: a table without a key takes new rows only, and says why",
                  notes.editing.reason?.contains("no primary key") == true && notes.editing.allowsChanges && notes.grid.isEditable, "\(notes.editing)")
            let row = notes.grid.addRow()
            notes.grid.setValue("written by the self-test", row: row, column: 0)
            let saved = await notes.submit()
            notes.grid.select(rows: [row])
            notes.deleteSelectedRows()
            check("PostgreSQL: …which go in, and can't be deleted once they're there",
                  saved && notes.grid.rows.count == 1 && !notes.grid.rows[0].isDeleted && !notes.hasChanges, notes.notice?.text ?? "")
            if let tab = workspace.tabs.first(where: { $0.table === notes }) { workspace.closeTab(tab.id) }
        }
        _ = try? await session.execute("DROP TABLE IF EXISTS public.table_selftest_notes", in: "pugshop")
        await checkPostgresTwinColumns(workspace: workspace, connection: connection, session: session)

        // MARK: Open in Console
        let consoleSQL = PGTableQuery(relation: relation("orders"), whereClause: "status = 'paid'", orderBy: "id").selectSQL
        check("PostgreSQL: Open in Console takes the table's SELECT", consoleSQL == "SELECT * FROM public.orders WHERE status = 'paid' ORDER BY id", consoleSQL)
        let tabCount = workspace.tabs.count
        view.whereText = "orders > 1"
        view.openInConsole()
        check("PostgreSQL: Open in Console opens a console on the table's database", workspace.tabs.count == tabCount + 1
              && workspace.selectedTab?.table == nil && workspace.selectedTab?.database == "pugshop")
    }

    /// A table with two columns whose names differ only in how an accent is written: the grid finds each by its own
    /// name; editing both in one row sends one UPDATE that sets each to its own value, and each reads back its own;
    /// sorting by one header, then adding the other, sorts by both; and sorting by one alone, then by the other alone,
    /// moves the header's arrow to the other. The table is dropped after.
    private static func checkPostgresTwinColumns(workspace: PostgresWorkspaceModel, connection: PostgresOpenConnection,
                                                 session: any PostgresSession) async {
        func bytes(_ text: String?) -> [UInt8] { Array((text ?? "").utf8) }
        func sortsBy(_ table: PostgresTableModel, _ orderBy: String) -> Bool {
            !table.isRunning && bytes(table.ranQuery?.orderBy) == bytes(orderBy)
        }
        let column = writtenTwoWays("puggledb_t_col")
        let (composed, decomposed) = (PostgresSQL.quoteIdentifier(column.composed), PostgresSQL.quoteIdentifier(column.decomposed))
        let dropped = "DROP TABLE IF EXISTS public.table_selftest_twins"
        _ = try? await session.execute(dropped, in: "pugshop")
        let made = (try? await session.execute("CREATE TABLE public.table_selftest_twins (id integer PRIMARY KEY, \(composed) text, \(decomposed) text); "
            + "INSERT INTO public.table_selftest_twins VALUES (1, 'a', 'b')", in: "pugshop")) != nil
        let ref = PGRelationRef(database: "pugshop", schema: "public", name: "table_selftest_twins")
        guard made, let table = workspace.openTable(ref, in: connection).table,
              await waitFor(15, { table.ranQuery != nil && !table.isRunning }), table.runError == nil else {
            check("PostgreSQL: a table with two columns whose names differ only in how an accent is written is made and opened", false)
            _ = try? await session.execute(dropped, in: "pugshop")
            return
        }
        let grid = table.grid
        let one = grid.columnIndex(named: column.composed), other = grid.columnIndex(named: column.decomposed)
        check("PostgreSQL: the grid finds each of two columns whose names differ only in how an accent is written by its own name",
              one != nil && other != nil && one != other && one.map { bytes(grid.columns[$0].name) } == bytes(column.composed)
                  && other.map { bytes(grid.columns[$0].name) } == bytes(column.decomposed), "\(String(describing: one)), \(String(describing: other))")
        if let one, let other {
            grid.setValue("x", row: 0, column: one)
            grid.setValue("y", row: 0, column: other)
            let planned = (try? table.plannedStatements()) ?? []
            let update = planned.first?.sql ?? ""
            check("PostgreSQL: editing both of them in one row sends one UPDATE that sets each to its own value",
                  planned.count == 1 && Data(update.utf8).range(of: Data("SET \(composed) = $1::text, \(decomposed) = $2::text WHERE".utf8)) != nil
                      && planned.first?.parameters == ["x", "y", "1"], update)
            let submitted = await table.submit()
            table.refresh()
            _ = await waitFor { !table.isRunning }
            check("PostgreSQL: …and each reads back its own value", submitted && grid.value(row: 0, column: one) == "x" && grid.value(row: 0, column: other) == "y",
                  table.notice?.text ?? "")
            let orderBy = "\(composed), \(decomposed) DESC"
            grid.controller.sort(PostgresGridSortRequest(column: one, ascending: true, adding: false))
            _ = await waitFor { sortsBy(table, composed) }
            grid.controller.sort(PostgresGridSortRequest(column: other, ascending: false, adding: true))
            _ = await waitFor { sortsBy(table, orderBy) }
            check("PostgreSQL: sorting by one of their headers, then adding the other, sorts by both",
                  bytes(table.orderByText) == bytes(orderBy) && grid.sortIndicators.map { bytes($0.column) } == [bytes(column.composed), bytes(column.decomposed)],
                  table.orderByText)
            // The header's arrow, drawn by the grid's table view.
            func arrow(on index: Int) -> Bool {
                let tableView = grid.controller.tableView
                return tableView.tableColumns.first { grid.controller.modelColumn($0) == index }.map { tableView.indicatorImage(in: $0) != nil } ?? false
            }
            grid.controller.sort(PostgresGridSortRequest(column: one, ascending: true, adding: false))
            let first = await waitFor { sortsBy(table, composed) } && arrow(on: one) && !arrow(on: other)
            grid.controller.sort(PostgresGridSortRequest(column: other, ascending: true, adding: false))
            let moved = await waitFor { sortsBy(table, decomposed) }
            check("PostgreSQL: sorting by one of them alone, then by the other alone, sorts by the other and moves the header's arrow to it",
                  first && moved && arrow(on: other) && !arrow(on: one) && grid.sortIndicators.map { bytes($0.column) } == [bytes(column.decomposed)],
                  "\(table.orderByText); arrow on the first \(arrow(on: one)), on the other \(arrow(on: other))")
        }
        if let tab = workspace.tabs.first(where: { $0.table === table }) { workspace.closeTab(tab.id) }
        _ = try? await session.execute(dropped, in: "pugshop")
    }
}
#endif
