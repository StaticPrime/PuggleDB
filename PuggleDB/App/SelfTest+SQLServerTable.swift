#if DEBUG
import AppKit
import PuggleDBKit

/// The Table area's self-test checks: `checkSQLServerTable` against a real server (the SQL Server self-test, see
/// SelfTest+SQLServer.swift) and `checkSQLServerTableOnSample` against the made-up `SampleSQLServer` (the main self-test,
/// from `checkSQLServerShell`). Check names start with "sqlserver table: ". Each leaves the window as it found it: its
/// tabs closed, the explorer's selection back on the connection, and on a real server nothing left but what it found
/// (objects it makes are named `puggledb_t_…`).
extension SelfTest {
    // MARK: Helpers

    /// Waits for a table tab to read its structure and a page (or fail).
    private static func tableLoaded(_ table: RelationalTableModel, seconds: Double = 30) async -> Bool {
        _ = await waitFor(seconds) { (table.details != nil && table.ranQuery != nil && !table.isRunning) || table.runError != nil }
        return table.details != nil && table.ranQuery != nil && table.runError == nil
    }

    /// Runs a table tab's filter bar with this WHERE and ORDER BY, and waits for the page.
    private static func runTable(_ table: RelationalTableModel, where condition: String = "", orderBy: String = "") async {
        table.whereClause = condition
        table.orderBy = orderBy
        table.readBarIntoBuilder()
        table.run()
        // The page starts at once; the wait is for that page, however busy the Mac is.
        _ = await waitFor(30) { !table.isRunning && table.ranQuery?.whereClause == condition && table.ranQuery?.orderBy == orderBy }
    }

    /// A menu item's enabled state and title as the window gives them.
    private static func tableMenuItem(_ action: Selector, tag: Int = 0, in controller: RelationalWindowController) -> (enabled: Bool, title: String, on: Bool) {
        let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
        item.tag = tag
        let enabled = controller.validateMenuItem(item)
        return (enabled, item.title, item.state == .on)
    }

    /// Answers the sheet the window shows with a button (`.alertFirstButtonReturn`…), once it's there.
    @discardableResult
    private static func answerSheet(of window: NSWindow, with response: NSApplication.ModalResponse) async -> Bool {
        guard await waitFor(3, { window.attachedSheet != nil }), let sheet = window.attachedSheet else { return false }
        window.endSheet(sheet, returnCode: response)
        _ = await waitFor(3) { window.attachedSheet == nil }
        return true
    }

    // MARK: On the sample

    static func checkSQLServerTableOnSample(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        let workspace = controller.workspace
        let tabsBefore = Set(workspace.tabs.map(\.id))
        let recorder = SampleSQLServer.recorder
        defer {
            for tab in workspace.tabs where !tabsBefore.contains(tab.id) {
                tab.table?.revert()
                workspace.closeTab(tab.id)
            }
            workspace.treeSelection = .connection(connection.id)
        }
        func ref(_ schema: String, _ name: String, database: String = "pugshop") -> RelationalObjectRef {
            RelationalObjectRef(database: database, schema: schema, name: name)
        }
        guard let window = controller.window else { return }

        // MARK: Opening, columns and the first page
        recorder.clear()
        let customers = workspace.openTable(ref("dbo", "Customers"), in: connection)
        customers.setPageSize(50)
        customers.startIfNeeded()
        let opened = await tableLoaded(customers)
        check("sqlserver table: a table tab reads the table's structure and its first page",
              opened && customers.grid.rows.count == 5 && customers.readout == "1–5 of 5", customers.runError ?? customers.readout)
        guard opened else { return }
        check("sqlserver table: a page is read in key order with OFFSET and FETCH",
              recorder.sentSQL.contains("SELECT * FROM [dbo].[Customers] ORDER BY [CustomerID] OFFSET 0 ROWS FETCH NEXT 50 ROWS ONLY"),
              recorder.sentSQL.last ?? "nothing sent")
        let grid = customers.grid
        let id = grid.columnIndex(named: "CustomerID") ?? 0
        let name = grid.columnIndex(named: "Name") ?? 0
        let email = grid.columnIndex(named: "Email") ?? 0
        let city = grid.columnIndex(named: "City") ?? 0
        let rowVersion = grid.columnIndex(named: "RowVersion") ?? 0
        check("sqlserver table: the grid's columns come with their types, keys and defaults",
              grid.columns[id].isPrimaryKey && grid.columns[id].type.category == .integer && !grid.columns[name].isNullable
                  && grid.columns[grid.columnIndex(named: "CreatedAt") ?? 0].defaultDescription == "(sysutcdatetime())"
                  && grid.columns[id].defaultDescription == "the next identity value")
        check("sqlserver table: identity and row version columns are the server's to write, in new rows too",
              !grid.columns[id].isEditable && !grid.columns[id].isEditableInNewRows && !grid.columns[rowVersion].isEditable
                  && !grid.columns[rowVersion].isEditableInNewRows && grid.columns[email].isEditable && grid.columns[name].isEditableInNewRows)
        check("sqlserver table: a table with a primary key can be changed, rows found by their key", customers.editing == .full && grid.isEditable)

        // MARK: Paging and counting
        customers.setPageSize(2)
        _ = await waitFor(30) { !customers.isRunning && customers.pagination.pageSize == 2 && customers.grid.rows.count == 2 }
        check("sqlserver table: a smaller page keeps the count the last page gave", customers.readout == "1–2 of 5", customers.readout)
        customers.refresh()
        _ = await waitFor(30) { !customers.isRunning && customers.exactTotal == nil }
        check("sqlserver table: read again, a full page shows the server's estimate of the rows",
              grid.rows.count == 2 && customers.readout == "1–2 of ~1,204", customers.readout)
        recorder.clear()
        customers.nextPage()
        _ = await waitFor(30) { !customers.isRunning && customers.pagination.pageIndex == 1 }
        check("sqlserver table: the next page shows the rows after it",
              grid.value(row: 0, column: id) == "3" && customers.readout == "3–4 of ~1,204"
                  && recorder.sentSQL.contains { $0.hasSuffix("OFFSET 2 ROWS FETCH NEXT 2 ROWS ONLY") }, customers.readout)
        customers.lastPage()
        _ = await waitFor(30) { !customers.isRunning && !customers.isCounting && customers.pagination.pageIndex == 2 }
        check("sqlserver table: Last Page counts the rows first, then shows the last of them",
              customers.exactTotal == 5 && customers.readout == "5–5 of 5" && !customers.canGoToNext
                  && recorder.sentSQL.contains("SELECT COUNT_BIG(*) AS [count] FROM [dbo].[Customers]"), customers.readout)
        customers.firstPage()
        _ = await waitFor(30) { !customers.isRunning && customers.pagination.pageIndex == 0 }
        check("sqlserver table: First Page goes back to the start", grid.value(row: 0, column: id) == "1")
        workspace.selectedTabID = workspace.tab(of: customers)?.id
        check("sqlserver table: Page Size ▸ checks the page's size", tableMenuItem(#selector(RelationalWindowController.setPageSize(_:)), tag: 2, in: controller).on
              && !tableMenuItem(#selector(RelationalWindowController.setPageSize(_:)), tag: 50, in: controller).on)
        customers.setPageSize(50)
        _ = await waitFor(30) { !customers.isRunning && customers.grid.rows.count == 5 }

        // MARK: Filtering
        recorder.clear()
        await runTable(customers, where: "City = N'Portland'")
        check("sqlserver table: a WHERE filters the rows, and a page that isn't full counts them",
              grid.rows.count == 1 && grid.value(row: 0, column: city) == "Portland" && customers.readout == "1–1 of 1"
                  && recorder.sentSQL.contains("SELECT * FROM [dbo].[Customers] WHERE City = N'Portland' ORDER BY [CustomerID] OFFSET 0 ROWS FETCH NEXT 50 ROWS ONLY"),
              customers.readout)
        grid.select(rows: [0])
        let exportChoices = customers.exportChoices()
        let filteredExport: Bool = if case .object(let object, let query?)? = exportChoices.first?.source {
            object.name == "Customers" && query.whereClause == "City = N'Portland'"
        } else { false }
        let selectedExport: Bool = if exportChoices.count == 3, case .rows(let columns, let rows, "Customers") = exportChoices[1].source {
            rows.count == 1 && columns.count == grid.columns.count
        } else { false }
        check("sqlserver table: Export… offers the rows the filter gives, the selected rows and every row of the table",
              exportChoices.map(\.title) == ["The rows the filter gives (1)", "The selected row", "Every row of Customers"] && filteredExport && selectedExport
                  && customers.exportName == "Customers", "\(exportChoices.map(\.title))")
        let exportSheet = customers.export()
        let exportShown = await waitFor(3) { window.attachedSheet != nil }
        check("sqlserver table: Export Rows… opens the Export sheet on the tab's rows", exportSheet != nil && exportShown)
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        _ = await waitFor(3) { window.attachedSheet == nil }
        grid.select(rows: [])
        let ran = customers.ranQuery
        customers.whereClause = "City = N'Portland"
        check("sqlserver table: an unclosed string in the WHERE is a problem, marked where it starts",
              customers.whereProblem?.range.location == 7 && customers.whereProblem?.message.contains("isn’t closed") == true,
              customers.whereProblem.map { "\($0.message) at \($0.range)" } ?? "none")
        customers.run()
        check("sqlserver table: a WHERE with a problem is never sent", customers.ranQuery == ran && customers.notice?.isError == true && !customers.isRunning)
        customers.orderBy = "Name; DROP TABLE dbo.Customers"
        check("sqlserver table: a semicolon in the ORDER BY is a problem too", customers.orderByProblem != nil)

        // MARK: Sorting by a header
        await runTable(customers)
        grid.controller.sort(RelationalGridSortRequest(column: name, ascending: nil, adding: false))
        _ = await waitFor(30) { !customers.isRunning && customers.ranQuery?.orderBy == "Name" }
        var names = grid.rows.compactMap { $0.value(name) }
        check("sqlserver table: clicking a header sorts by its column, writing the ORDER BY",
              customers.orderBy == "Name" && names == names.sorted { $0.caseInsensitiveCompare($1) == .orderedAscending }
                  && grid.sortIndicators == [RelationalGridSort(column: "Name", ascending: true)] && customers.builder.sort.map(\.column) == ["Name"],
              customers.orderBy)
        grid.controller.sort(RelationalGridSortRequest(column: name, ascending: nil, adding: false))
        _ = await waitFor(30) { !customers.isRunning && customers.ranQuery?.orderBy == "Name DESC" }
        names = grid.rows.compactMap { $0.value(name) }
        check("sqlserver table: clicking it again sorts the other way",
              customers.orderBy == "Name DESC" && names == names.sorted { $0.caseInsensitiveCompare($1) == .orderedDescending }, customers.orderBy)
        grid.controller.sort(RelationalGridSortRequest(column: city, ascending: nil, adding: true))
        _ = await waitFor(30) { !customers.isRunning && customers.ranQuery?.orderBy == "Name DESC, City" }
        check("sqlserver table: ⇧-clicking another header sorts by it next",
              customers.orderBy == "Name DESC, City" && grid.sortIndicators.map(\.column) == ["Name", "City"], customers.orderBy)
        customers.reverseSort()
        _ = await waitFor(30) { !customers.isRunning && customers.ranQuery?.orderBy == "Name, City DESC" }
        check("sqlserver table: Reverse Sort turns every sort column around", customers.orderBy == "Name, City DESC", customers.orderBy)

        // MARK: The keyboard
        await runTable(customers)
        func key(_ code: UInt16, _ characters: String = "") -> NSEvent? {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                             characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
        }
        grid.select(rows: [1])
        let shown = grid.shownColumns
        if let right = key(124) {
            _ = grid.controller.handleKey(right)
            _ = grid.controller.handleKey(right)
        }
        check("sqlserver table: the right arrow moves the focused cell across the row", grid.focusedColumn == shown[1] && grid.selectedRows == [1])
        if let left = key(123) { _ = grid.controller.handleKey(left) }
        check("sqlserver table: the left arrow moves it back", grid.focusedColumn == shown[0])
        if let delete = key(51, "\u{7F}") { _ = grid.controller.handleKey(delete) }
        check("sqlserver table: Delete marks the selected rows to be deleted, waiting", grid.rows[1].isDeleted && customers.hasChanges)
        customers.revert()
        if let escape = key(53, "\u{1B}") { _ = grid.controller.handleKey(escape) }
        check("sqlserver table: Escape gives the focus back to whole rows", grid.focusedColumn == nil && grid.selectedRows == [1])

        // MARK: Copying
        let csv = grid.text(rows: [0], format: .csv)
        let inserts = grid.text(rows: [0, 1], format: .sqlInsert)
        check("sqlserver table: rows copy as CSV, and as INSERTs into their table without the row version",
              csv.hasPrefix("CustomerID,Name,Email,City,CreatedAt,RowVersion") && inserts.components(separatedBy: "INSERT INTO [dbo].[Customers] (").count == 3
                  && !inserts.contains("[RowVersion]"), String(inserts.prefix(120)))
        grid.select(rows: [0], column: city)
        grid.focus()
        _ = await waitFor(2) { window.firstResponder === grid.controller.tableView }
        check("sqlserver table: Edit ▸ Copy Value (⌥⌘C) copies from the grid in front",
              window.firstResponder === grid.controller.tableView && isEnabled(#selector(ResultActions.copyValue(_:)), in: window))
        grid.select(rows: [])

        // MARK: An edit submitted, and one that fails
        grid.setValue("sam.ortiz@pugshop.example", row: 1, column: email)
        check("sqlserver table: an edited cell waits to be submitted", customers.hasChanges && grid.rows[1].edited == [email] && grid.changedRowCount == 1)
        let preview = (try? customers.previewSQL()) ?? ""
        check("sqlserver table: Preview SQL shows the UPDATE that finds the row by its key and checks it changed one row, in a transaction",
              preview.hasPrefix("BEGIN TRANSACTION;\nUPDATE [dbo].[Customers] SET [Email] = N'sam.ortiz@pugshop.example' OUTPUT inserted.* WHERE [CustomerID] = 2;\n")
                  && preview.contains("IF @@ROWCOUNT <> 1 THROW 50000, N'") && preview.hasSuffix("COMMIT TRANSACTION;"), preview)
        recorder.clear()
        let submitted = await customers.submit()
        let sent = recorder.requests.map(\.sql)
        let update = recorder.requests.first { $0.sql.hasPrefix("UPDATE [dbo].[Customers]") }
        check("sqlserver table: Submit sends the change in one transaction, and the row comes back as the server stored it",
              submitted && !customers.hasChanges && grid.value(row: 1, column: email) == "sam.ortiz@pugshop.example" && customers.notice?.text == "1 row changed."
                  && sent.first == "BEGIN TRANSACTION" && sent.last == "COMMIT TRANSACTION"
                  && update?.parameters.map(\.value) == ["sam.ortiz@pugshop.example", "2"], customers.notice?.text ?? "")
        grid.setValue(SampleSQLServerTable.changedMeanwhile, row: 2, column: email)
        recorder.clear()
        let failed = await customers.submit()
        check("sqlserver table: a row that changed since it was read rolls everything back, and the changes stay waiting",
              !failed && customers.hasChanges && customers.notice?.isError == true && customers.notice?.text.contains("Row 3") == true
                  && customers.notice?.text.contains("Nothing was saved") == true
                  && recorder.sentSQL.last == "IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION" && !recorder.sentSQL.contains("COMMIT TRANSACTION"),
              customers.notice?.text ?? "")
        customers.revert()
        check("sqlserver table: Revert drops the changes that weren't submitted", !customers.hasChanges && grid.value(row: 2, column: email) == nil)
        grid.setValue("Self-test: undo me", row: 0, column: city)
        // The undo group closes at the end of the run loop's turn.
        _ = await waitFor(3) { (window.undoManager?.groupingLevel ?? 0) == 0 }
        window.undoManager?.undo()
        check("sqlserver table: Undo puts an edited cell back", grid.value(row: 0, column: city) == "Portland" && !customers.hasChanges)
        _ = await waitFor(3) { (window.undoManager?.groupingLevel ?? 0) == 0 }
        window.undoManager?.redo()
        check("sqlserver table: …and Redo changes it again", grid.value(row: 0, column: city) == "Self-test: undo me" && customers.hasChanges)
        customers.revert()

        // MARK: The menu bar
        workspace.selectedTabID = workspace.tab(of: customers)?.id
        let count = tableMenuItem(#selector(RelationalWindowController.countDocuments(_:)), in: controller)
        let add = tableMenuItem(#selector(RelationalWindowController.insertDocument(_:)), in: controller)
        let run = tableMenuItem(#selector(RelationalWindowController.runQuery(_:)), in: controller)
        let clear = tableMenuItem(#selector(RelationalWindowController.clearQuery(_:)), in: controller)
        check("sqlserver table: the menu bar's shared commands take rows' words in a table tab",
              count.enabled && count.title == "Count Rows" && add.enabled && add.title == "Add Row" && run.enabled && run.title == "Run Query"
                  && clear.title == "Clear Filter" && !tableMenuItem(#selector(RelationalWindowController.runScript(_:)), in: controller).enabled,
              "\(count) \(add) \(run)")
        check("sqlserver table: Submit Changes waits for a change", !tableMenuItem(#selector(RelationalWindowController.submitChanges(_:)), in: controller).enabled)
        grid.setValue("Self-test: menus", row: 0, column: city)
        check("sqlserver table: …and is there once there's one", tableMenuItem(#selector(RelationalWindowController.submitChanges(_:)), in: controller).enabled
              && tableMenuItem(#selector(RelationalWindowController.revertChanges(_:)), in: controller).enabled
              && tableMenuItem(#selector(RelationalWindowController.previewChanges(_:)), in: controller).enabled)
        customers.revert()
        grid.select(rows: [0], column: city)
        controller.filterBySelectedValue(nil)
        _ = await waitFor(30) { !customers.isRunning && customers.ranQuery?.whereClause == "City = N'Portland'" }
        check("sqlserver table: Filter by Selected Value makes the WHERE from the cell, as T-SQL writes it",
              customers.whereClause == "City = N'Portland'" && grid.rows.count == 1, customers.whereClause)
        controller.clearQuery(nil)
        check("sqlserver table: Clear Filter empties the filter bar and the builder", customers.whereClause.isEmpty && customers.builder.isEmpty)
        controller.showRecordView(nil)
        check("sqlserver table: Record View shows one row at a time", customers.view == .record
              && tableMenuItem(#selector(RelationalWindowController.showRecordView(_:)), in: controller).on)
        controller.showTable(nil)
        check("sqlserver table: Table View shows the grid again", customers.view == .grid)
        // Clearing doesn't run the query again: Run does.
        await runTable(customers)

        // MARK: Checking values before they wait
        let refusedNull = grid.setValue(nil, row: 0, column: name)
        check("sqlserver table: NULL is refused for a NOT NULL column", refusedNull != nil && !customers.hasChanges, refusedNull ?? "accepted")
        let tooLong = grid.setValue(String(repeating: "x", count: 61), row: 0, column: city)
        check("sqlserver table: a value longer than its column holds is refused", tooLong?.contains("60") == true && !customers.hasChanges, tooLong ?? "accepted")

        // MARK: A row added, and a row deleted
        recorder.clear()
        let added = grid.addRow()
        check("sqlserver table: a new row starts with every cell at its default", grid.rows[added].isNew && grid.rows[added].defaults.count == grid.columns.count
              && customers.hasChanges && !grid.canEdit(row: added, column: id) && !grid.canEdit(row: added, column: rowVersion))
        check("sqlserver table: a new row without a value its column needs isn't sent",
              customers.changesProblem()?.contains("“Name”") == true, customers.changesProblem() ?? "no problem")
        grid.setValue("Self Test", row: added, column: name)
        grid.setValue("self.test@pugshop.example", row: added, column: email)
        let insertPreview = (try? customers.previewSQL()) ?? ""
        check("sqlserver table: a new row's INSERT names only the cells given a value, and returns the row",
              insertPreview.contains("INSERT INTO [dbo].[Customers] ([Name], [Email]) OUTPUT inserted.* VALUES (N'Self Test', N'self.test@pugshop.example');"),
              insertPreview)
        let inserted = await customers.submit()
        check("sqlserver table: Submit inserts the row, which comes back with its identity and defaults",
              inserted && !grid.rows[added].isNew && grid.value(row: added, column: id) == "6"
                  && grid.value(row: added, column: grid.columnIndex(named: "CreatedAt") ?? 0) == "2026-11-30 10:00:00.0000000"
                  && customers.notice?.text == "1 row added." && customers.pageRowCount == 6, customers.notice?.text ?? "")
        guard let fifth = grid.rows.firstIndex(where: { $0.value(id) == "5" }) else {
            check("sqlserver table: the page has customer 5 to delete", false, "\(grid.rows.count) rows")
            return
        }
        grid.select(rows: [fifth])
        customers.deleteSelectedRows()
        check("sqlserver table: a row to delete waits, marked, until it's submitted", grid.rows[fifth].isDeleted && customers.hasChanges)
        recorder.clear()
        let deleted = await customers.submit()
        check("sqlserver table: Submit deletes it, finding it by its key",
              deleted && !grid.rows.contains { $0.value(id) == "5" } && customers.notice?.text == "1 row deleted."
                  && recorder.sentSQL.contains { $0.hasPrefix("DELETE FROM [dbo].[Customers] WHERE [CustomerID] = @p1;") }, customers.notice?.text ?? "")

        // MARK: A table with a trigger, and the value editor
        let orders = workspace.openTable(ref("dbo", "Orders"), in: connection)
        orders.startIfNeeded()
        guard await tableLoaded(orders) else {
            check("sqlserver table: Orders opens", false, orders.runError ?? "")
            return
        }
        let ordersGrid = orders.grid
        let note = ordersGrid.columnIndex(named: "Note") ?? 0
        let total = ordersGrid.columnIndex(named: "Total") ?? 0
        let customerID = ordersGrid.columnIndex(named: "CustomerID") ?? 0
        let status = ordersGrid.columnIndex(named: "Status") ?? 0
        let refused = ordersGrid.setValue("twelve", row: 0, column: customerID)
        check("sqlserver table: a value that isn't of the column's type is refused before anything waits",
              refused?.contains("twelve") == true && !orders.hasChanges, refused ?? "accepted")
        ordersGrid.openValueEditor(row: 0, column: note)
        let editor = RelationalValueEditor.shown
        let startedNull = editor?.isNull == true
        editor?.text = "Two lines,\nin the value editor"
        check("sqlserver table: typing into a NULL value in the value editor makes it a value", startedNull && editor?.isNull == false)
        editor?.commit()
        check("sqlserver table: the value editor sets a cell's value", ordersGrid.value(row: 0, column: note) == "Two lines,\nin the value editor"
              && orders.hasChanges && RelationalValueEditor.shown == nil)
        recorder.clear()
        let triggered = await orders.submit()
        check("sqlserver table: on a table with a trigger, the change is read back with a SELECT rather than OUTPUT",
              triggered && ordersGrid.value(row: 0, column: note) == "Two lines,\nin the value editor"
                  && recorder.sentSQL.contains { $0.hasPrefix("UPDATE [dbo].[Orders] SET [Note] = @p1 WHERE [OrderID] = @p2;") && !$0.contains("OUTPUT")
                      && $0.contains("SELECT * FROM [dbo].[Orders] WHERE [OrderID] = @p3;") }, orders.notice?.text ?? "")
        ordersGrid.openValueEditor(row: 1, column: total)
        RelationalValueEditor.shown?.text = "lost"
        check("sqlserver table: the value editor checks a value against the column's type",
              RelationalValueEditor.shown?.problem?.contains("lost") == true, RelationalValueEditor.shown?.problem ?? "no problem")
        RelationalValueEditor.shown?.close()

        // MARK: Foreign keys
        await runTable(orders, where: "OrderID = 3")
        ordersGrid.select(rows: [0], column: customerID)
        check("sqlserver table: a foreign key's cell knows the row it points at", orders.referencedRow()?.whereClause == "CustomerID = 1",
              orders.referencedRow()?.whereClause ?? "none")
        let cellMenu = (ordersGrid.cellMenuItems?() ?? []).filter { !$0.isSeparatorItem }.map(\.title)
        check("sqlserver table: a cell's context menu has the row, filter and foreign key commands",
              cellMenu == ["Add Row", "Duplicate Row", "Delete Row", "Filter: CustomerID = 1", "Add to the Query Builder", "Go to Referenced Row in Customers",
                           "Rows Referencing This", "Show Record", "Refresh"], cellMenu.joined(separator: ", "))
        check("sqlserver table: a header's context menu adds its column to the builder",
              ordersGrid.headerMenuItems?(customerID).map(\.title) == ["Add “CustomerID” to the Query", "Add “CustomerID” to the Columns Shown"])
        orders.goToReferencedRow()
        let referenced = workspace.selectedTab?.table
        if let referenced { referenced.startIfNeeded() }
        _ = await waitFor(30) { referenced.map { $0.ranQuery != nil && !$0.isRunning } ?? false }
        check("sqlserver table: Go to Referenced Row opens the referenced table filtered to that row, in a tab of its own",
              referenced?.object.name == "Customers" && referenced?.whereClause == "CustomerID = 1" && referenced?.grid.rows.count == 1
                  && referenced?.tabIdentity == nil && referenced !== customers, referenced?.whereClause ?? "no tab")
        if let referenced {
            referenced.grid.select(rows: [0])
            let references = referenced.referencingRows()
            check("sqlserver table: Rows Referencing This lists the foreign keys that point at the row's table",
                  references.map { RelationalTableModel.title(of: $0.reference, from: "dbo") } == ["Orders (CustomerID)"]
                      && references.first?.whereClause == "CustomerID = 1"
                      && RelationalReferencingRowsMenu.items(for: referenced).map(\.title) == ["Orders (CustomerID)"])
            if let fromOrders = references.first {
                referenced.openReferencingRows(fromOrders.reference)
                let referencing = workspace.selectedTab?.table
                referencing?.startIfNeeded()
                _ = await waitFor(30) { referencing.map { $0.ranQuery != nil && !$0.isRunning } ?? false }
                let ids = referencing?.grid.rows.compactMap { $0.value(referencing?.grid.columnIndex(named: "CustomerID") ?? 0) } ?? []
                check("sqlserver table: …and opens the rows that point at it", referencing?.object.name == "Orders" && ids == ["1", "1"]
                      && referencing?.exactTotal == 2, "\(ids)")
            }
        }

        // MARK: The builder and the filter bar
        workspace.selectedTabID = workspace.tab(of: orders)?.id
        orders.clearFilter()
        orders.editBuilder { builder in
            builder.add(RelationalCondition(column: "Status", op: .equals, values: ["shipped"]))
            builder.add(RelationalCondition(column: "CustomerID", op: .isIn, values: ["1", "2"]))
            builder.sortBy("OrderedAt", ascending: false)
        }
        check("sqlserver table: the builder writes the WHERE and ORDER BY into the filter bar, as T-SQL",
              orders.whereClause == "Status = N'shipped' AND CustomerID IN (1, 2)" && orders.orderBy == "OrderedAt DESC",
              orders.whereClause + " / " + orders.orderBy)
        orders.whereClause = "Status = N'new' OR Note IS NOT NULL"
        orders.barEdited()
        let followed = await waitFor(3) { orders.builder.root.match == .any && orders.builder.root.items.count == 2 }
        check("sqlserver table: typing in the filter bar changes the builder once typing pauses",
              followed && orders.builder.root.items.compactMap(\.condition).map(\.column) == ["Status", "Note"])
        let builderBefore = orders.builder
        orders.whereClause = "Status = ("
        check("sqlserver table: a filter bar with a problem leaves the builder as it was, and says why",
              !orders.readBarIntoBuilder() && orders.builder == builderBefore && orders.builderNote != nil)
        orders.clearFilter()
        check("sqlserver table: Clear empties the filter bar and the builder", orders.whereClause.isEmpty && orders.orderBy.isEmpty && orders.builder.isEmpty)
        let products = workspace.openTable(ref("dbo", "Products"), in: connection)
        products.startIfNeeded()
        if await tableLoaded(products) {
            products.editBuilder { $0.add(RelationalCondition(column: "InStock", op: .isTrue)) }
            let written = products.whereClause
            products.readBarIntoBuilder()
            check("sqlserver table: IS TRUE is written for bit as = 1, and stays IS TRUE in the builder",
                  written == "InStock = 1" && products.builder.root.items.first?.condition?.op == .isTrue, written)
            products.clearFilter()
        }

        // MARK: Dropping on the builder
        await runTable(orders, where: "OrderID = 1")
        orders.clearFilter()
        guard let cell = ordersGrid.drag(row: 0, column: status), let part = RelationalBuilderParts.part(from: cell.data) else {
            check("sqlserver table: a cell can be dragged", false)
            return
        }
        orders.drop([part], on: .end(group: orders.builder.root.id))
        check("sqlserver table: a cell dropped on the builder makes a condition on its column and value",
              orders.builder.root.items.last?.condition.map { $0.column == "Status" && $0.op == .equals && $0.values == ["shipped"] } == true
                  && orders.whereClause == "Status = N'shipped'", orders.whereClause)
        if ordersGrid.value(row: 0, column: note) == nil, let nullCell = ordersGrid.drag(row: 0, column: note),
           let nullPart = RelationalBuilderParts.part(from: nullCell.data) {
            orders.drop([nullPart], on: .end(group: orders.builder.root.id))
            check("sqlserver table: a NULL cell makes IS NULL", orders.whereClause == "Status = N'shipped' AND Note IS NULL", orders.whereClause)
        }
        if let header = ordersGrid.drag(row: nil, column: customerID), let headerPart = RelationalBuilderParts.part(from: header.data) {
            orders.drop([headerPart], on: .sort(nil))
            check("sqlserver table: a header dropped on Order By sorts by its column", orders.orderBy == "CustomerID", orders.orderBy)
        }
        if let explorerPart = RelationalBuilderParts.part(from: QueryPartDrag.field("OrderedAt", value: nil).data) {
            orders.drop([explorerPart], on: .columns(nil))
            check("sqlserver table: a plain column drag (the explorer's) goes into the columns shown", orders.builder.columns.map(\.column) == ["OrderedAt"])
        }
        let conditionsBefore = orders.builder.root.items.count
        orders.drop([.column(RelationalColumnDrag(column: "Name", table: ref("dbo", "Customers")))], on: .end(group: orders.builder.root.id))
        check("sqlserver table: a column from another table isn't taken", orders.builder.root.items.count == conditionsBefore && orders.builderNote != nil)
        orders.run()
        _ = await waitFor(30) { !orders.isRunning }
        check("sqlserver table: the builder's columns are the page's, with the key that finds the rows",
              ordersGrid.columns.map(\.name) == ["OrderedAt", "OrderID"] && orders.editing == .full, ordersGrid.columns.map(\.name).joined(separator: ", "))
        orders.editBuilder { builder in
            builder.sort.append(RelationalSortColumn(column: ""))
            builder.columns.append(RelationalSelectColumn(column: ""))
        }
        check("sqlserver table: a sort row or column without a column yet is left out",
              orders.orderBy == "CustomerID" && orders.currentQuery.columns == ["OrderedAt"], orders.orderBy)
        if let newSort = orders.builder.sort.last, let newColumn = orders.builder.columns.last {
            orders.editBuilder { $0.updateSort(newSort.id) { $0.column = "OrderedAt" } }
            orders.editBuilder { $0.updateSort(newSort.id) { $0.ascending = false } }
            orders.editBuilder { $0.updateColumn(newColumn.id) { $0.column = "Status" } }
        }
        orders.run()
        _ = await waitFor(30) { !orders.isRunning }
        check("sqlserver table: a sort row or column added empty takes the column chosen for it",
              orders.orderBy == "CustomerID, OrderedAt DESC" && ordersGrid.columns.map(\.name) == ["OrderedAt", "Status", "OrderID"],
              orders.orderBy + " / " + ordersGrid.columns.map(\.name).joined(separator: ", "))
        orders.clearFilter()

        // MARK: Open Query in Console
        await runTable(orders, where: "Status = N'paid'", orderBy: "OrderID")
        let tabCount = workspace.tabs.count
        check("sqlserver table: the query, as SQL to run elsewhere, is the whole SELECT",
              orders.querySQL == "SELECT * FROM [dbo].[Orders] WHERE Status = N'paid' ORDER BY OrderID;", orders.querySQL ?? "none")
        orders.openInConsole()
        check("sqlserver table: Open Query in Console opens a console on the table's database with it", workspace.tabs.count == tabCount + 1
              && workspace.selectedTab?.console?.database == "pugshop" && workspace.selectedTab?.console?.script == orders.querySQL)
        if let console = workspace.selectedTab { workspace.closeTab(console.id) }

        // MARK: Closing with changes asks first
        await runTable(orders)
        workspace.selectedTabID = workspace.tab(of: orders)?.id
        ordersGrid.setValue("Self-test: closing", row: 0, column: note)
        if let ordersTab = workspace.tab(of: orders) {
            workspace.closeTab(ordersTab.id)
            let asked = await waitFor(3) { window.attachedSheet != nil }
            check("sqlserver table: closing a tab with changes asks first", asked && workspace.tabs.contains { $0.id == ordersTab.id })
            await answerSheet(of: window, with: .alertThirdButtonReturn)
            check("sqlserver table: …and Cancel keeps the tab and its changes", workspace.tabs.contains { $0.id == ordersTab.id } && orders.hasChanges)
            check("sqlserver table: closing the window with changes asks first", !controller.windowShouldClose(window) && window.attachedSheet != nil)
            await answerSheet(of: window, with: .alertSecondButtonReturn)
            var disconnected = false
            controller.confirmDiscardingTableChanges(of: connection.id) { disconnected = true }
            check("sqlserver table: so does disconnecting", !disconnected && window.attachedSheet != nil)
            await answerSheet(of: window, with: .alertSecondButtonReturn)
            check("sqlserver table: …and Cancel keeps the window, the connection and the changes", !disconnected && orders.hasChanges && window.isVisible)
            orders.revert()
            workspace.closeTab(ordersTab.id)
            check("sqlserver table: without changes it closes at once", !workspace.tabs.contains { $0.id == ordersTab.id })
        }

        // MARK: What can't be changed, and how
        let view = workspace.openTable(ref("dbo", "ActiveCustomers"), in: connection)
        view.startIfNeeded()
        _ = await tableLoaded(view)
        check("sqlserver table: a view's rows can't be edited", view.details != nil && !view.editing.allowsChanges && !view.grid.isEditable
              && view.editing.reason?.contains("Views") == true, "\(view.editing)")
        let history = workspace.openTable(ref("sales", "InvoicesHistory"), in: connection)
        history.startIfNeeded()
        _ = await waitFor(30) { history.details != nil }
        check("sqlserver table: a temporal table's history is the server's to write", !history.editing.allowsChanges
              && history.editing.reason?.contains("history") == true, "\(history.editing)")
        let prices = workspace.openTable(SampleSQLServerTable.ref("Prices"), in: connection)
        prices.startIfNeeded()
        if await tableLoaded(prices) {
            let priceGrid = prices.grid
            let validFrom = priceGrid.columnIndex(named: "ValidFrom") ?? 0
            let newPrice = priceGrid.addRow()
            priceGrid.setValue("1", row: newPrice, column: priceGrid.columnIndex(named: "ProductID") ?? 0)
            priceGrid.setValue("26.5000", row: newPrice, column: priceGrid.columnIndex(named: "Price") ?? 0)
            let pricePreview = (try? prices.previewSQL()) ?? ""
            check("sqlserver table: GENERATED ALWAYS columns can't be typed into, and new rows leave them to the server",
                  !priceGrid.canEdit(row: 0, column: validFrom) && !priceGrid.canEdit(row: newPrice, column: validFrom)
                      && priceGrid.canEdit(row: 0, column: priceGrid.columnIndex(named: "Price") ?? 0)
                      && pricePreview.contains("INSERT INTO [dbo].[Prices] ([ProductID], [Price]) OUTPUT inserted.* VALUES (1, 26.5000);"), pricePreview)
            prices.revert()
        }
        let visits = workspace.openTable(SampleSQLServerTable.ref("StoreVisits"), in: connection)
        visits.startIfNeeded()
        if await tableLoaded(visits) {
            let visitGrid = visits.grid
            let notes = visitGrid.columnIndex(named: "Notes") ?? 0
            let label = visitGrid.columnIndex(named: "Label") ?? 0
            let optimistic = if case .optimistic = visits.editing { true } else { false }
            check("sqlserver table: a table without a key is changed by finding each row by every value it had, and says so",
                  optimistic && visits.editing.reason?.contains("no primary key") == true && visitGrid.isEditable && visitGrid.allowsDeletingRows
                      && !visitGrid.canEdit(row: 0, column: label), "\(visits.editing)")
            visitGrid.setValue("Liked the raincoats.", row: 1, column: notes)
            let visitPreview = (try? visits.previewSQL()) ?? ""
            check("sqlserver table: …its UPDATE finds the row by all its values, and fails unless it changes exactly one row",
                  visitPreview.contains("UPDATE [dbo].[StoreVisits] SET [Notes] = N'Liked the raincoats.' OUTPUT inserted.* WHERE [VisitedOn] = N'2026-03-02' AND [Visitor] = N'Sam Ortiz' AND [Pets] = 1 AND [Notes] IS NULL AND [Label] = N'Sam Ortiz (1)';")
                      && visitPreview.contains("wasn’t found exactly as it was read"), visitPreview)
            let saved = await visits.submit()
            check("sqlserver table: …and the change goes in", saved && visitGrid.value(row: 1, column: notes) == "Liked the raincoats." && !visits.hasChanges,
                  visits.notice?.text ?? "")
            visits.editBuilder { $0.columns = [RelationalSelectColumn(column: "Visitor")] }
            visits.run()
            _ = await waitFor(30) { !visits.isRunning }
            let insertOnly = if case .insertOnly = visits.editing { true } else { false }
            check("sqlserver table: …unless the page shows only some of its columns: rows can then only be added",
                  insertOnly && !visitGrid.allowsDeletingRows && visitGrid.columns.map(\.name) == ["Visitor"], "\(visits.editing)")
            visits.clearFilter()
        }

        // MARK: Read-only and production connections
        let readOnly = SampleSQLServer.connection("Self-Test Read-Only Tables", isReadOnly: true)
        let production = SampleSQLServer.connection("Self-Test Production Tables", environment: .production)
        try? await app.library.save(readOnly, secrets: nil)
        try? await app.library.save(production, secrets: nil)
        let readOnlyOpen = workspace.connect(readOnly)
        let productionOpen = workspace.connect(production)
        _ = await waitFor(30) { readOnlyOpen.session != nil && productionOpen.session != nil }
        let locked = workspace.openTable(ref("dbo", "Products"), in: readOnlyOpen)
        locked.startIfNeeded()
        _ = await tableLoaded(locked)
        check("sqlserver table: a read-only connection's tables can't be changed, and say why",
              !locked.editing.allowsChanges && !locked.grid.isEditable && locked.editing.reason?.contains("read-only") == true, "\(locked.editing)")
        let guarded = workspace.openTable(ref("dbo", "Products"), in: productionOpen)
        guarded.startIfNeeded()
        if await tableLoaded(guarded) {
            let productName = guarded.grid.columnIndex(named: "Name") ?? 0
            guarded.grid.setValue("Pug Harness, Deluxe", row: 0, column: productName)
            recorder.clear()
            let declining = Task { await guarded.submit() }
            let asked = await answerSheet(of: window, with: .alertSecondButtonReturn)
            let declined = await declining.value
            check("sqlserver table: on a production connection, Submit asks first, and Cancel sends nothing",
                  asked && !declined && guarded.hasChanges && !recorder.sentSQL.contains { $0.hasPrefix("UPDATE") })
            let accepting = Task { await guarded.submit() }
            await answerSheet(of: window, with: .alertFirstButtonReturn)
            let accepted = await accepting.value
            check("sqlserver table: …and Submit sends the changes", accepted && !guarded.hasChanges && recorder.sentSQL.contains { $0.hasPrefix("UPDATE [dbo].[Products]") })
        }
        workspace.disconnect(readOnly.id)
        workspace.disconnect(production.id)
        await app.library.delete([readOnly.id, production.id])

        // MARK: Always Encrypted columns' notes
        checkReadOnlyColumnNotes()
    }

    // MARK: On a real server

    /// The table checks against a real server, in a scratch database (`puggledb_t_table`) made for them and dropped after:
    /// the catalog's details, OFFSET/FETCH pages and counts, filters, sorts and the builder run by the server, edits
    /// stored and read back (with OUTPUT, and through a trigger), a failed submit rolled back whole, a table without a
    /// key changed by its values, foreign keys, and a view's rows read-only.
    static func checkSQLServerTable(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        guard let session = connection.session else { return }
        let database = "puggledb_t_table"
        func dropDatabase() async {
            _ = try? await session.execute("""
                IF DB_ID(N'\(database)') IS NOT NULL
                BEGIN
                    ALTER DATABASE [\(database)] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
                    DROP DATABASE [\(database)];
                END
                """, in: "master")
        }
        await dropDatabase()
        do {
            _ = try await session.execute("CREATE DATABASE [\(database)]", in: "master")
            _ = try await session.execute("""
                CREATE TABLE dbo.puggledb_t_owners (
                    OwnerID int IDENTITY(1,1) CONSTRAINT PK_puggledb_t_owners PRIMARY KEY,
                    Name nvarchar(100) NOT NULL,
                    Email nvarchar(254) NULL,
                    Joined datetime2(3) NOT NULL CONSTRAINT DF_puggledb_t_owners_Joined DEFAULT (SYSUTCDATETIME()),
                    Version rowversion NOT NULL);
                CREATE TABLE dbo.puggledb_t_pets (
                    PetID int IDENTITY(1,1) CONSTRAINT PK_puggledb_t_pets PRIMARY KEY,
                    OwnerID int NOT NULL CONSTRAINT FK_puggledb_t_pets_owners REFERENCES dbo.puggledb_t_owners (OwnerID),
                    Name nvarchar(60) NOT NULL,
                    Weight decimal(5,2) NULL,
                    Seen datetime NULL,
                    Label AS (Name + N' #' + CONVERT(nvarchar(10), PetID)));
                CREATE TABLE dbo.puggledb_t_touches (PetID int NOT NULL, TouchedAt datetime2 NOT NULL CONSTRAINT DF_puggledb_t_touches DEFAULT (SYSUTCDATETIME()));
                CREATE TABLE dbo.puggledb_t_visits (VisitedOn date NOT NULL, Visitor nvarchar(60) NOT NULL, Notes nvarchar(max) NULL);
                INSERT INTO dbo.puggledb_t_owners (Name, Email) VALUES (N'Ann', N'ann@example.com'), (N'Sam', NULL), (N'Mei', N'mei@example.com');
                INSERT INTO dbo.puggledb_t_pets (OwnerID, Name, Weight, Seen) VALUES
                    (1, N'Biscuit', 8.20, '2026-03-01T10:00:00'), (1, N'Noodle', 7.50, NULL), (2, N'Waffle', 9.10, NULL), (3, N'Bao', 6.80, NULL);
                INSERT INTO dbo.puggledb_t_visits (VisitedOn, Visitor, Notes) VALUES
                    ('2026-03-02', N'Ann', NULL), ('2026-03-02', N'Sam', NULL), ('2026-03-02', N'Sam', NULL), ('2026-03-05', N'Mei', N'Asked about beds.');
                """, in: database)
            _ = try await session.execute("""
                CREATE TRIGGER dbo.puggledb_t_pets_touch ON dbo.puggledb_t_pets AFTER UPDATE AS
                BEGIN
                    SET NOCOUNT ON;
                    INSERT INTO dbo.puggledb_t_touches (PetID) SELECT PetID FROM inserted;
                END
                """, in: database)
            _ = try await session.execute("CREATE VIEW dbo.puggledb_t_heavy_pets AS SELECT PetID, Name, Weight FROM dbo.puggledb_t_pets WHERE Weight > 8",
                                          in: database)
        } catch {
            check("sqlserver table: a scratch database is made for the table checks", false, OpenConnection.message(error))
            await dropDatabase()
            return
        }
        await checkSQLServerTableLive(controller: controller, connection: connection, session: session, database: database)
        let workspace = controller.workspace
        for tab in workspace.tabs where tab.database == database {
            tab.table?.revert()
            workspace.closeTab(tab.id)
        }
        workspace.treeSelection = .connection(connection.id)
        await dropDatabase()
        let dropped = try? await session.query("SELECT COUNT(*) FROM sys.databases WHERE name = N'\(database)'", in: "master")
        check("sqlserver table: the scratch database is gone afterwards", dropped?.rows.first?.first == "0")
    }

    /// The live checks themselves, on the scratch database’s tables.
    private static func checkSQLServerTableLive(controller: SQLServerWindowController, connection: RelationalOpenConnection, session: any RelationalSession,
                                                database: String) async {
        let workspace = controller.workspace
        func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: database, schema: "dbo", name: name) }
        func value(_ sql: String) async -> String? { (try? await session.query(sql, in: database))?.rows.first?.first ?? nil }

        // MARK: The catalog and pages
        let pets = workspace.openTable(ref("puggledb_t_pets"), in: connection)
        pets.setPageSize(50)
        pets.startIfNeeded()
        let opened = await tableLoaded(pets, seconds: 30)
        check("sqlserver table: a real table's structure comes from the catalog, and its rows from an OFFSET/FETCH page",
              opened && pets.grid.rows.count == 4 && pets.readout == "1–4 of 4", pets.runError ?? pets.readout)
        guard opened else { return }
        let grid = pets.grid
        let id = grid.columnIndex(named: "PetID") ?? 0
        let owner = grid.columnIndex(named: "OwnerID") ?? 0
        let name = grid.columnIndex(named: "Name") ?? 0
        let weight = grid.columnIndex(named: "Weight") ?? 0
        let seen = grid.columnIndex(named: "Seen") ?? 0
        let label = grid.columnIndex(named: "Label") ?? 0
        check("sqlserver table: identity and computed columns are read-only, and the foreign key is known",
              grid.columns[id].isPrimaryKey && !grid.columns[id].isEditable && !grid.columns[label].isEditable && grid.columns[weight].isEditable
                  && grid.columns[owner].foreignKey?.table.name == "puggledb_t_owners" && pets.editing == .full, "\(pets.editing)")
        pets.setPageSize(2)
        _ = await waitFor(30) { !pets.isRunning && pets.pagination.pageSize == 2 }
        pets.refresh()
        _ = await waitFor(30) { !pets.isRunning && pets.exactTotal == nil }
        pets.nextPage()
        _ = await waitFor(30) { !pets.isRunning && pets.pagination.pageIndex == 1 }
        check("sqlserver table: the next page shows the rows after it, in key order", grid.value(row: 0, column: id) == "3" && grid.rows.count == 2,
              pets.runError ?? pets.readout)
        pets.lastPage()
        _ = await waitFor(30) { !pets.isRunning && !pets.isCounting && pets.exactTotal != nil }
        check("sqlserver table: Last Page counts the rows on the server", pets.exactTotal == 4 && pets.readout == "3–4 of 4" && !pets.canGoToNext,
              pets.notice?.text ?? pets.readout)
        pets.setPageSize(50)
        _ = await waitFor(30) { !pets.isRunning && pets.grid.rows.count == 4 }

        // MARK: Filters, sorts and the builder, run by the server
        await runTable(pets, where: "Name LIKE N'B%'")
        check("sqlserver table: the server filters by the filter bar's WHERE", grid.rows.compactMap { $0.value(name) }.sorted() == ["Bao", "Biscuit"]
              && pets.readout == "1–2 of 2", pets.runError ?? pets.readout)
        await runTable(pets)
        grid.controller.sort(RelationalGridSortRequest(column: name, ascending: false, adding: false))
        _ = await waitFor(30) { !pets.isRunning && pets.ranQuery?.orderBy == "Name DESC" }
        check("sqlserver table: the server sorts by a header's column", grid.rows.compactMap { $0.value(name) } == ["Waffle", "Noodle", "Biscuit", "Bao"],
              pets.runError ?? pets.orderBy)
        pets.clearFilter()
        pets.editBuilder { builder in
            builder.add(RelationalCondition(column: "Weight", op: .between, values: ["7", "9"]))
            builder.add(RelationalCondition(column: "Name", op: .contains, values: ["o"]))
        }
        pets.run()
        _ = await waitFor(30) { !pets.isRunning }
        check("sqlserver table: the builder's conditions run on the server", grid.rows.compactMap { $0.value(name) } == ["Noodle"],
              pets.runError ?? pets.whereClause)
        let querySQL = pets.querySQL.map { String($0.dropLast()) } ?? ""
        let queried = try? await session.query(querySQL, in: database)
        check("sqlserver table: the query as SQL to run elsewhere runs as it is", queried?.rows.count == 1, querySQL)
        pets.clearFilter()
        await runTable(pets)

        // MARK: Edits stored and read back
        let owners = workspace.openTable(ref("puggledb_t_owners"), in: connection)
        owners.startIfNeeded()
        if await tableLoaded(owners, seconds: 30) {
            let ownerGrid = owners.grid
            let email = ownerGrid.columnIndex(named: "Email") ?? 0
            let version = ownerGrid.columnIndex(named: "Version") ?? 0
            let sam = ownerGrid.rows.firstIndex { $0.value(ownerGrid.columnIndex(named: "Name") ?? 0) == "Sam" } ?? 1
            let versionBefore = ownerGrid.value(row: sam, column: version)
            ownerGrid.setValue("sam@example.com", row: sam, column: email)
            let saved = await owners.submit()
            let stored = await value("SELECT Email FROM dbo.puggledb_t_owners WHERE Name = N'Sam'")
            check("sqlserver table: an edit is stored, and comes back with the new row version (OUTPUT inserted.*)",
                  saved && ownerGrid.value(row: sam, column: email) == "sam@example.com" && ownerGrid.value(row: sam, column: version) != versionBefore
                      && stored == "sam@example.com", owners.notice?.text ?? "")
        }
        let biscuit = grid.rows.firstIndex { $0.value(id) == "1" } ?? 0
        grid.setValue("8.40", row: biscuit, column: weight)
        grid.setValue("2026-04-01 09:30:00.000", row: biscuit, column: seen)
        let triggered = await pets.submit()
        let storedPet = await value("SELECT CONVERT(nvarchar(30), Seen, 121) + N' ' + CONVERT(nvarchar(10), Weight) FROM dbo.puggledb_t_pets WHERE PetID = 1")
        let touches = await value("SELECT COUNT(*) FROM dbo.puggledb_t_touches")
        check("sqlserver table: on a table with a trigger, the edit is stored and read back, datetime and decimal exactly",
              triggered && storedPet == "2026-04-01 09:30:00.000 8.40" && grid.value(row: biscuit, column: weight) == "8.40" && touches == "1",
              pets.notice?.text ?? "\(storedPet ?? "nil")")
        let added = grid.addRow()
        grid.setValue("2", row: added, column: owner)
        grid.setValue("Mochi", row: added, column: name)
        let inserted = await pets.submit()
        let newID = grid.value(row: added, column: id) ?? ""
        let petsAfterInsert = await value("SELECT COUNT(*) FROM dbo.puggledb_t_pets")
        check("sqlserver table: a new row is inserted, and comes back with its identity and computed values",
              inserted && !newID.isEmpty && grid.value(row: added, column: label) == "Mochi #\(newID)" && petsAfterInsert == "5", pets.notice?.text ?? "")
        grid.select(rows: [added])
        pets.deleteSelectedRows()
        let deleted = await pets.submit()
        let petsAfterDelete = await value("SELECT COUNT(*) FROM dbo.puggledb_t_pets")
        check("sqlserver table: a row is deleted by its key", deleted && petsAfterDelete == "4", pets.notice?.text ?? "")

        // MARK: A failed submit rolls back whole
        await runTable(pets)
        _ = try? await session.execute("DELETE FROM dbo.puggledb_t_pets WHERE PetID = 4", in: database)
        let first = grid.rows.firstIndex { $0.value(id) == "1" } ?? 0
        let gone = grid.rows.firstIndex { $0.value(id) == "4" } ?? 3
        grid.setValue("Biscuit II", row: first, column: name)
        grid.setValue("Bao II", row: gone, column: name)
        let failed = await pets.submit()
        let keptName = await value("SELECT Name FROM dbo.puggledb_t_pets WHERE PetID = 1")
        let keptTouches = await value("SELECT COUNT(*) FROM dbo.puggledb_t_touches")
        check("sqlserver table: a row deleted since it was read fails the submit, and nothing is saved, the trigger's work included",
              !failed && pets.hasChanges && pets.notice?.text.contains("wasn’t found by its key") == true && keptName == "Biscuit" && keptTouches == "1",
              pets.notice?.text ?? "")
        pets.revert()
        await runTable(pets)

        // MARK: A table without a key
        let visits = workspace.openTable(ref("puggledb_t_visits"), in: connection)
        visits.startIfNeeded()
        if await tableLoaded(visits, seconds: 30) {
            let visitGrid = visits.grid
            let notes = visitGrid.columnIndex(named: "Notes") ?? 0
            let visitor = visitGrid.columnIndex(named: "Visitor") ?? 0
            let optimistic = if case .optimistic = visits.editing { true } else { false }
            check("sqlserver table: a table without a key is changed by finding rows by their values", optimistic && visitGrid.isEditable, "\(visits.editing)")
            if let ann = visitGrid.rows.firstIndex(where: { $0.value(visitor) == "Ann" }) {
                visitGrid.setValue("Liked the raincoats.", row: ann, column: notes)
                let saved = await visits.submit()
                let storedNotes = await value("SELECT Notes FROM dbo.puggledb_t_visits WHERE Visitor = N'Ann'")
                check("sqlserver table: …a row found by all its values is changed", saved && storedNotes == "Liked the raincoats.", visits.notice?.text ?? "")
            }
            if let sam = visitGrid.rows.firstIndex(where: { $0.value(visitor) == "Sam" }) {
                visitGrid.setValue("Only one of two", row: sam, column: notes)
                let saved = await visits.submit()
                let untouched = await value("SELECT COUNT(*) FROM dbo.puggledb_t_visits WHERE Visitor = N'Sam' AND Notes IS NULL")
                check("sqlserver table: …and two rows alike aren't changed, nothing is saved",
                      !saved && visits.notice?.text.contains("more than one row matched") == true && untouched == "2", visits.notice?.text ?? "")
                visits.revert()
            }
        }

        // MARK: Foreign keys, and a view
        if let row = grid.rows.firstIndex(where: { $0.value(id) == "1" }) {
            grid.select(rows: [row], column: owner)
            pets.goToReferencedRow()
            let referenced = workspace.selectedTab?.table
            referenced?.startIfNeeded()
            _ = await waitFor(30) { referenced.map { $0.ranQuery != nil && !$0.isRunning } ?? false }
            check("sqlserver table: Go to Referenced Row opens the owner's row", referenced?.object.name == "puggledb_t_owners" && referenced?.grid.rows.count == 1,
                  referenced?.runError ?? referenced?.whereClause ?? "no tab")
            referenced?.grid.select(rows: [0])
            if let referenced, let reference = referenced.referencingRows().first {
                referenced.openReferencingRows(reference.reference)
                let referencing = workspace.selectedTab?.table
                referencing?.startIfNeeded()
                _ = await waitFor(30) { referencing.map { $0.ranQuery != nil && !$0.isRunning } ?? false }
                check("sqlserver table: Rows Referencing This opens the owner's pets", referencing?.object.name == "puggledb_t_pets"
                      && referencing?.exactTotal == 2, referencing?.runError ?? "\(referencing?.exactTotal ?? -1)")
            }
        }
        let view = workspace.openTable(ref("puggledb_t_heavy_pets"), in: connection)
        view.startIfNeeded()
        let viewOpened = await tableLoaded(view, seconds: 30)
        check("sqlserver table: a view's rows are read, and can't be changed", viewOpened && view.grid.rows.count == 2 && !view.editing.allowsChanges,
              view.runError ?? "\(view.editing)")
    }
}
#endif
