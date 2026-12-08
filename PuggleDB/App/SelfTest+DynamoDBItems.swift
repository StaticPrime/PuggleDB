#if DEBUG
import AppKit
import PuggleDBKit

/// The Items area's offline checks, on the made-up account: a table's tab (Scan and Query, an index, consistent reads,
/// the pages, parallel scans, Count Items), the builder and the text in step both ways, the views, the item editor,
/// pending changes sent as a transaction and in batches (with ConditionalCheckFailed and unprocessed writes), the
/// capacity each request used, a table still being created and an index still being built, read-only connections, saved
/// requests, and the menus.
extension SelfTest {
    /// Checks the area in a DynamoDB window on the made-up account (`SampleDynamoDB`), as part of
    /// `-DBSelfTestOnly dynamodb` (SelfTest+DynamoDB.swift) when `-DBSelfTestDynamoDBAreas` names "items" or isn't
    /// given. Check names start "dynamodb items".
    static func checkDynamoDBItems(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        SampleDynamoDB.account.reset()
        guard let model = await checkItemsOpening(controller, open: open) else { return }
        await checkItemsReading(model)
        await checkItemsBuilder(model)
        await checkItemsPaging(model)
        await checkItemsViews(model)
        await checkItemsEditing(model)
        await checkItemsSubmitting(model)
        await checkItemsSaved(controller, open: open, model: model)
        await checkItemsNotReady(controller, open: open, model: model)
        checkItemsMenus(controller, open: open, model: model)
        await checkItemsQueryCode(controller, model: model)
        await checkItemsReadOnly(controller)
        for tab in controller.workspace.tabs where tab.model is DynamoDBTableTabModel { controller.workspace.removeTab(tab.id) }
        controller.workspace.treeSelection = .connection(open.id)
        SampleDynamoDB.account.reset()
    }

    // MARK: Helpers

    /// Waits for the tab's read to finish.
    private static func settled(_ model: DynamoDBTableTabModel, _ seconds: Double = 10) async -> Bool {
        await waitFor(seconds) { model.description != nil && !model.isRunning && (model.page != nil || model.runError != nil) }
    }

    private static func run(_ model: DynamoDBTableTabModel) async -> Bool {
        model.run()
        return await settled(model)
    }

    /// The row of the order a customer placed at a time.
    private static func row(_ model: DynamoDBTableTabModel, _ customer: String, _ date: String) -> DynamoDBItemRow? {
        model.rows.first { $0.item["customerId"] == .string(customer) && $0.item["orderDate"] == .string(date) }
    }

    /// The made-up account's copy of an order, in DynamoDB JSON.
    private static func stored(_ customer: String, _ date: String) -> [String: Any]? {
        SampleDynamoDB.account.items(of: "orders").first {
            ($0["customerId"] as? [String: Any])?["S"] as? String == customer && ($0["orderDate"] as? [String: Any])?["S"] as? String == date
        }
    }

    private static func storedString(_ item: [String: Any]?, _ name: String) -> String? {
        (item?[name] as? [String: Any])?["S"] as? String
    }

    private static func dates(_ model: DynamoDBTableTabModel) -> [String] {
        model.rows.compactMap { if case .string(let date)? = $0.item["orderDate"] { date } else { nil } }
    }

    private static func scanAll(_ model: DynamoDBTableTabModel) async -> Bool {
        model.setIndex(nil)
        model.setOperation(.scan)
        model.clearRequest()
        model.segments = 1
        model.setPageSize(50)
        return await settled(model)
    }

    // MARK: Opening

    private static func checkItemsOpening(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async -> DynamoDBTableTabModel? {
        let workspace = controller.workspace
        workspace.treeSelection = .table(open.id, table: "orders")
        SampleDynamoDB.account.clearSent()
        let opened = controller.openExplorerNode(.table(open.id, table: "orders"), connection: open)
        guard let model = controller.frontItemsTab else {
            check("dynamodb items: double-clicking a table opens its tab", false, "\(opened) \(workspace.tabs.map(\.title))")
            return nil
        }
        let read = await settled(model)
        let sent = SampleDynamoDB.account.sent
        check("dynamodb items: double-clicking a table opens its tab, which describes the table and scans its first page of items",
              opened && read && model.tabTitle == "orders" && model.request.operation == .scan && model.rows.count == 6
                  && sent.contains(DynamoDBService.dynamoDB.target("Scan")) && model.request.limit == 50 && model.runError == nil,
              "\(model.rows.count) \(sent) \(model.runError ?? "")")
        let again = controller.openExplorerNode(.table(open.id, table: "orders"), connection: open)
        check("dynamodb items: opening the table again brings its tab forward rather than opening another",
              again && controller.frontItemsTab === model && workspace.models(DynamoDBTableTabModel.self, in: open).count == 1,
              "\(workspace.tabs.map(\.title))")
        let big = row(model, "c-103", "2026-05-31T19:45:00Z")?.item["total"]
        check("dynamodb items: numbers keep their exact text, all 38 digits of them",
              big == .number(DynamoDBNumber("12345678901234567890.12345678901234567")!)
                  && big.map { DynamoDBValueText.cell($0, limit: 200) } == "12345678901234567890.12345678901234567",
              "\(String(describing: big))")
        check("dynamodb items: the tab says how much read capacity the Scan used",
              model.lastCapacity?.hasPrefix("Scan: ") == true && model.lastCapacity?.hasSuffix(" RCU") == true && !model.capacityLog.isEmpty,
              model.lastCapacity ?? "none")
        return model
    }

    // MARK: Reading

    private static func checkItemsReading(_ model: DynamoDBTableTabModel) async {
        // A Query by the partition key, then with a sort key test, then descending.
        model.setOperation(.query)
        model.changeBuilder { $0.partitionValues["customerId"] = "c-100" }
        let keyText = model.request.keyConditionExpression
        let queried = await run(model)
        check("dynamodb items: a Query by the partition key typed in the builder writes the key condition as text and reads that customer’s orders",
              queried && keyText == "#customerId = :customerId" && model.request.names["#customerId"] == "customerId"
                  && model.request.values.contains("c-100") && dates(model) == ["2026-05-02T10:15:00Z", "2026-05-20T08:01:00Z"],
              "\(keyText) \(model.request.values) \(dates(model)) \(model.runError ?? "")")
        model.changeBuilder { $0.sortKeys["orderDate"] = DynamoDBSortKeyDraft(test: .beginsWith, value: "2026-05-2") }
        let sortText = model.request.keyConditionExpression
        let sorted = await run(model)
        check("dynamodb items: …a sort key test (begins with) narrows it",
              sorted && sortText == "#customerId = :customerId AND begins_with(#orderDate, :orderDate)" && dates(model) == ["2026-05-20T08:01:00Z"],
              "\(sortText) \(dates(model))")
        model.changeBuilder { $0.sortKeys["orderDate"] = DynamoDBSortKeyDraft() }
        model.setDescending(true)
        let descending = await run(model)
        check("dynamodb items: …and Descending reads the sort key from the end",
              descending && !model.request.scanIndexForward && dates(model) == ["2026-05-20T08:01:00Z", "2026-05-02T10:15:00Z"], "\(dates(model))")
        model.setDescending(false)

        // An index.
        model.setIndex("status-index")
        let indexRefusesConsistency = !model.target.allowsConsistentRead && !model.request.consistentRead
        model.changeBuilder { $0.partitionValues["status"] = "PENDING" }
        let indexed = await run(model)
        check("dynamodb items: a Query of the global index status-index reads its key, and the index refuses consistent reads",
              indexed && indexRefusesConsistency && model.request.keyConditionExpression == "#status = :status"
                  && Set(model.rows.compactMap { $0.item["status"] }) == [.string("PENDING")] && model.rows.count == 2,
              "\(model.request.keyConditionExpression) \(model.rows.count) \(model.runError ?? "")")
        model.request.consistentRead = true
        let refused = await run(model)
        check("dynamodb items: a consistent read of a global index sent anyway comes back with DynamoDB’s words",
              refused && model.runError?.contains("Consistent reads are not supported on global secondary indexes") == true, model.runError ?? "")
        model.request.consistentRead = false
        model.setConsistentRead(true)
        check("dynamodb items: …and the tab won’t ask for one", !model.request.consistentRead)

        // A parallel scan, Count Items.
        _ = await scanAll(model)
        model.segments = 4
        SampleDynamoDB.account.clearSent()
        let parallel = await run(model)
        let scans = SampleDynamoDB.account.sent.filter { $0 == DynamoDBService.dynamoDB.target("Scan") }.count
        check("dynamodb items: a parallel scan reads four segments at once and shows every item",
              parallel && model.rows.count == 6 && scans == 4 && model.runError == nil, "\(model.rows.count) \(scans) \(model.runError ?? "")")
        model.segments = 1
        model.countItems()
        let counted = await waitFor(10) { if case .counted? = model.count { true } else { false } }
        check("dynamodb items: Count Items reads every page with Select COUNT and adds them up",
              counted && model.count == .counted(6, scanned: 6) && model.capacityLog.contains { $0.operation == "Scan (count)" },
              "\(String(describing: model.count))")
    }

    // MARK: The builder

    private static func checkItemsBuilder(_ model: DynamoDBTableTabModel) async {
        _ = await scanAll(model)
        // Text into the builder.
        model.request.filterExpression = "#status = :status AND (#total > :total OR attribute_exists(#gift))"
        model.request.names = ["#status": "status", "#total": "total", "#gift": "gift"]
        model.request.values = #"{":status": {"S": "SHIPPED"}, ":total": {"N": "20"}}"#
        model.textChanged()
        let items = model.builder.filter.items
        let first = items.first?.condition
        let group = items.count > 1 ? items[1].group : nil
        check("dynamodb items: a filter typed as text shows in the builder: a row for each comparison, a group for the OR",
              model.builderProblem == nil && model.builder.filter.match == .all && first?.path == "status" && first?.op == .equal
                  && first?.values == ["SHIPPED"] && group?.match == .any && group?.items.count == 2
                  && group?.items.first?.condition?.op == .greater && group?.items.last?.condition?.op == .exists,
              "\(model.builderProblem ?? "") \(items.count) \(String(describing: first))")
        let filtered = await run(model)
        check("dynamodb items: …and runs as typed", filtered && model.rows.count == 2 && model.runError == nil, "\(model.rows.count) \(model.runError ?? "")")

        // The builder into text.
        if let groupID = group?.id {
            model.changeBuilder { $0.filter.updateGroup(groupID) { $0.isEnabled = false } }
        }
        model.changeBuilder { $0.filter.add(DynamoDBFilterCondition(path: "items", op: .contains, values: ["leash"], valueType: .string)) }
        check("dynamodb items: rows added and groups switched off in the builder are written into the text",
              model.request.filterExpression == "#status = :status AND contains(#items, :items)"
                  && model.request.names == ["#status": "status", "#items": "items"] && model.request.values.contains("leash")
                  && !model.request.values.contains("\":total\""),
              "\(model.request.filterExpression) \(model.request.names)")
        let built = await run(model)
        check("dynamodb items: …and runs", built && dates(model) == ["2026-05-02T10:15:00Z"], "\(dates(model)) \(model.runError ?? "")")

        // A row that isn't finished keeps the text as it was, and says why.
        let before = model.request.filterExpression
        model.changeBuilder { $0.filter.add(DynamoDBFilterCondition(path: "total", op: .greater, values: ["lots"], valueType: .number)) }
        check("dynamodb items: a row whose value doesn’t read leaves the text as it was, and the builder says why",
              model.request.filterExpression == before && model.builderIncomplete?.isEmpty == false, model.builderIncomplete ?? "")

        // Text the builder can't show.
        model.request.filterExpression = "#status = :nowhere"
        model.textChanged()
        check("dynamodb items: text the builder can’t read says so in the builder, in DynamoDB’s words",
              model.builderProblem?.isEmpty == false, model.builderProblem ?? "")

        // Drops: an attribute dragged from the items, onto the filter, the projection and a Query's key.
        model.clearRequest()
        let drag = QueryPartDrag.dynamoDBAttribute("total", value: .number(DynamoDBNumber("42.50")!))
        let dropped = drag.dynamoDBValue
        model.drop([drag], on: .end(group: model.builder.filter.id))
        model.drop([QueryPartDrag.dynamoDBAttribute("status", value: nil)], on: .projection(nil))
        check("dynamodb items: an attribute dragged into the builder brings its value and type: a filter row, a projected attribute",
              dropped == .number(DynamoDBNumber("42.50")!) && model.request.filterExpression == "#total = :total"
                  && model.request.values.contains("42.50") && model.request.projectionExpression.contains("#status"),
              "\(model.request.filterExpression) \(model.request.values) \(model.request.projectionExpression)")
        model.clearRequest()
        model.setOperation(.query)
        model.drop([QueryPartDrag.dynamoDBAttribute("customerId", value: .string("c-101"))], on: .end(group: model.builder.filter.id))
        check("dynamodb items: …and a key attribute dropped on a Query’s filter goes into the key condition, which a filter can’t name",
              model.request.keyConditionExpression == "#customerId = :customerId" && model.request.filterExpression.isEmpty
                  && model.builder.partitionValues["customerId"] == "c-101",
              "\(model.request.keyConditionExpression) | \(model.request.filterExpression)")
        _ = await scanAll(model)
    }

    // MARK: Pages

    private static func checkItemsPaging(_ model: DynamoDBTableTabModel) async {
        _ = await scanAll(model)
        model.setPageSize(2)
        var pages: [Int] = []
        var more: [Bool] = []
        if await settled(model) {
            pages.append(model.rows.count)
            more.append(model.page?.hasMore ?? false)
            for _ in 0..<3 {
                model.nextPage()
                guard await settled(model) else { break }
                pages.append(model.rows.count)
                more.append(model.page?.hasMore ?? false)
            }
        }
        check("dynamodb items: pages of two read on from LastEvaluatedKey; the page after the last full one is empty and ends the table, as DynamoDB does",
              pages == [2, 2, 2, 0] && more == [true, true, true, false] && model.runError == nil
                  && model.itemsReadout == "No items on page 4" && !model.canGoToNext,
              "\(pages) \(more) \(model.itemsReadout) \(model.runError ?? "")")
        model.previousPage()
        _ = await settled(model)
        let back = model.pageIndex == 2 && model.rows.count == 2
        model.firstPage()
        _ = await settled(model)
        check("dynamodb items: Previous Page and First Page go back to the pages read", back && model.pageIndex == 0 && model.rows.count == 2,
              "\(model.pageIndex)")

        // A filter that matches nothing on the first pages: Read On finds the next page with items.
        model.setPageSize(1)
        model.request.filterExpression = "#status = :status"
        model.request.names = ["#status": "status"]
        model.request.values = #"{":status": {"S": "CANCELLED"}}"#
        model.textChanged()
        _ = await run(model)
        let empty = model.rows.isEmpty && model.page?.hasMore == true
        model.readOnPastEmptyPages()
        _ = await settled(model)
        check("dynamodb items: an empty page with more to read is normal; Read On reads past empty pages to the items that match",
              empty && model.rows.count == 1 && model.rows.first?.item["status"] == .string("CANCELLED") && model.pageIndex > 0,
              "\(empty) \(model.rows.count) \(model.pageIndex)")
        _ = await scanAll(model)
    }

    // MARK: The views

    private static func checkItemsViews(_ model: DynamoDBTableTabModel) async {
        _ = await scanAll(model)
        let tree = DynamoDBItemsTreeController(source: model)
        tree.reloadIfNeeded(revision: model.revision)
        let outline = tree.scrollView.documentView as? NSOutlineView
        let table = DynamoDBItemsTableController(source: model)
        table.reloadIfNeeded(revision: model.revision)
        let grid = table.scrollView.documentView as? NSTableView
        let titles = grid?.tableColumns.map(\.title) ?? []
        check("dynamodb items: the Tree View has a row per item; the Table View a column per attribute, the keys first",
              outline?.numberOfRows == 6 && grid?.numberOfRows == 6 && Array(titles.dropFirst().prefix(2)) == ["customerId", "orderDate"]
                  && ["status", "total", "items", "gift"].allSatisfy(titles.contains),
              "\(outline?.numberOfRows ?? -1) \(titles)")
        let json = DynamoDBItemsJSONController(source: model)
        json.reloadIfNeeded(revision: model.revision, plain: false)
        let typed = (json.scrollView.documentView as? NSTextView)?.string ?? ""
        json.reloadIfNeeded(revision: model.revision, plain: true)
        let plain = (json.scrollView.documentView as? NSTextView)?.string ?? ""
        check("dynamodb items: the JSON View shows DynamoDB JSON with the exact number text, or plain JSON",
              typed.contains("12345678901234567890.12345678901234567") && typed.contains(#""BOOL""#)
                  && plain.contains("12345678901234567890.12345678901234567") && !plain.contains(#""BOOL""#),
              String(typed.prefix(200)))
        checkItemList()
    }

    /// Items shown without a table's tab, as a PartiQL result shows them: the same views, only read.
    private static func checkItemList() {
        let keySchema = [DynamoDBKeyElement(attributeName: "orderDate", keyType: .range), DynamoDBKeyElement(attributeName: "customerId", keyType: .hash)]
        let list = DynamoDBItemList(items: [
            ["total": 5, "customerId": "c-9", "orderDate": "2026-01-02T00:00:00Z"],
            ["customerId": "c-9", "orderDate": "2026-01-01T00:00:00Z", "status": "NEW"],
            ["status": "NEW"],
        ], keySchema: keySchema)
        var viewed: [DynamoDBItemEditorRequest] = []
        list.presentViewer = { viewed.append($0) }
        let tree = DynamoDBItemsTreeController(source: list)
        tree.reloadIfNeeded(revision: list.revision)
        let table = DynamoDBItemsTableController(source: list)
        table.reloadIfNeeded(revision: list.revision)
        let json = DynamoDBItemsJSONController(source: list)
        json.reloadIfNeeded(revision: list.revision, plain: false)
        let outline = tree.scrollView.documentView as? NSOutlineView
        let grid = table.scrollView.documentView as? NSTableView
        let titles = grid?.tableColumns.map(\.title) ?? []
        let text = (json.scrollView.documentView as? NSTextView)?.string ?? ""
        check("dynamodb items: a list of items shows in the tree, the table (its key first, partition key leading) and JSON without a table’s tab",
              outline?.numberOfRows == 3 && grid?.numberOfRows == 3 && Array(titles.dropFirst().prefix(2)) == ["customerId", "orderDate"]
                  && text.contains("2026-01-02T00:00:00Z") && list.rows.map(\.id).last == "#2",
              "\(outline?.numberOfRows ?? -1) \(titles) \(list.rows.map(\.id))")

        tree.select(rowIDs: [list.rows[0].id])
        let commands = tree.commandsForSelection()
        let menu = commands.menu().items.map(\.title)
        commands.deleteDocuments(nil)
        commands.removeField(nil)
        list.requestEdit(list.rows[0])
        check("dynamodb items: …only read: its menu has View Item and Copy, nothing changes it, and opening an item shows it read-only",
              menu.contains("View Item (JSON)…") && menu.contains("Copy") && !menu.contains("Attribute") && !menu.contains("Item")
                  && !menu.contains("Paste Items") && !table.beginEditing(row: 0, column: 1)
                  && list.rows.allSatisfy { $0.state == .unchanged } && viewed.count == 1 && viewed.first?.kind == .view,
              "\(menu) \(viewed.map(\.kind))")

        let before = list.revision
        list.show([["customerId": "c-1", "orderDate": "2026-02-01T00:00:00Z"]])
        tree.reloadIfNeeded(revision: list.revision)
        check("dynamodb items: …and showing other items reloads the views, keeping the key schema",
              list.revision > before && outline?.numberOfRows == 1 && list.keyNames == ["customerId", "orderDate"] && list.selectedRowIDs.isEmpty,
              "\(outline?.numberOfRows ?? -1) \(list.keyNames) \(list.selectedRowIDs)")
    }

    // MARK: Editing

    private static func checkItemsEditing(_ model: DynamoDBTableTabModel) async {
        _ = await scanAll(model)
        var presented: [DynamoDBItemEditorRequest] = []
        model.presentEditor = { presented.append($0) }
        defer { model.presentEditor = nil }

        // A value changed, an attribute added and one removed.
        guard let pending = row(model, "c-100", "2026-05-20T08:01:00Z") else {
            check("dynamodb items: the orders are there to edit", false)
            return
        }
        model.setValue(.string("PACKED"), at: DynamoDBAttributePath("status"), in: pending)
        if let edited = model.row(pending.id) {
            model.setValue(.stringSet(["fragile", "gift-wrap"]), at: DynamoDBAttributePath("labels"), in: edited)
        }
        if let edited = model.row(pending.id) { model.removeValue(at: DynamoDBAttributePath("gift"), in: edited) }
        let edited = model.row(pending.id)
        check("dynamodb items: a value changed, a set added and an attribute removed make one pending edit of the item",
              model.changes.count == 1 && edited?.state == .edited && edited?.item["status"] == .string("PACKED")
                  && edited?.item["labels"] == .stringSet(["fragile", "gift-wrap"]) && edited?.item["gift"] == nil,
              "\(model.changes.count) \(String(describing: edited?.state))")
        if let edited { model.removeValue(at: DynamoDBAttributePath("customerId"), in: edited) }
        check("dynamodb items: a key attribute can’t be removed", model.notice?.text.contains("key attribute") == true && model.changes.count == 1,
              model.notice?.text ?? "")

        // The item editor: Add Item… starts from the keys; Duplicate Item copies.
        model.requestAdd()
        let template = presented.last
        check("dynamodb items: Add Item… opens the item editor on a new item with the table’s keys",
              template?.kind == .add && template?.item.names == ["customerId", "orderDate"], "\(String(describing: template?.item))")
        let state = DynamoDBItemEditorState(request: DynamoDBItemEditorRequest(kind: .add, item: template?.item ?? DynamoDBItem()), table: model.description)
        let emptyKey = state.problem
        state.text = #"{"customerId": {"S": "c-200"}, "orderDate": {"S": "2026-06-01T00:00:00Z"}, "tags": {"SS": []}}"#
        let emptySet = state.problem
        state.text = #"{"customerId": {"S": "c-200"}, "orderDate": {"S": "2026-06-01T00:00:00Z"}, "total": {"N": "5"}, "lines": {"L": [{"M": {"sku": {"S": "BED-02"}, "qty": {"N": "1"}}}]}}"#
        let good = state.problem
        check("dynamodb items: the item editor says what DynamoDB would refuse: an empty key, an empty set; a good item passes",
              emptyKey?.contains("empty") == true && emptySet?.lowercased().contains("empty") == true && good == nil,
              "\(emptyKey ?? "") | \(emptySet ?? "") | \(good ?? "")")
        if case .success(let item) = state.parsed, let request = template {
            model.editorFinished(request, item: item)
        }
        model.selectedRowIDs = [row(model, "c-101", "2026-04-11T16:40:00Z")?.id ?? ""]
        model.requestDuplicate()
        let duplicate = presented.last
        if var copy = duplicate?.item, let request = duplicate {
            copy = DynamoDBItem(copy.attributes.map { $0.name == "orderDate" ? DynamoDBAttribute(name: "orderDate", value: "2026-06-02T00:00:00Z") : $0 })
            model.editorFinished(request, item: copy)
        }
        let added = model.rows.filter { $0.state == .added }
        check("dynamodb items: added and duplicated items show as added rows",
              duplicate?.kind == .duplicate && added.count == 2 && model.changes.count == 3, "\(added.count) \(model.changes.count)")

        // Deleting, reverting.
        if let cancelled = row(model, "c-103", "2026-03-30T09:30:00Z") { model.deleteRows([cancelled]) }
        check("dynamodb items: a deleted item stays, marked, until the changes are submitted",
              row(model, "c-103", "2026-03-30T09:30:00Z")?.state == .deleted && model.changes.count == 4, "\(model.changes.count)")
        if let deleted = row(model, "c-103", "2026-03-30T09:30:00Z") { model.revert(deleted) }
        check("dynamodb items: Revert puts an item back as it was read", row(model, "c-103", "2026-03-30T09:30:00Z")?.state == .unchanged
              && model.changes.count == 3)
        if let cancelled = row(model, "c-103", "2026-03-30T09:30:00Z") { model.deleteRows([cancelled]) }
        check("dynamodb items: the tab has pending work, which closing asks about",
              model.pendingWork == "4 unsubmitted changes to orders", model.pendingWork ?? "")
    }

    // MARK: Submitting

    private static func checkItemsSubmitting(_ model: DynamoDBTableTabModel) async {
        // The four changes from the editing checks, as one transaction.
        model.submitMode = .transaction
        model.onlyIfUnchanged = true
        let preview = model.previewText
        check("dynamodb items: Preview Requests… shows the transaction Submit sends: an update with its guard, puts that mustn’t overwrite, a guarded delete",
              preview.hasPrefix("TransactWriteItems") && preview.contains("\"Update\"") && preview.contains("\"Put\"") && preview.contains("\"Delete\"")
                  && preview.contains("attribute_not_exists") && preview.contains("SET") && preview.contains("REMOVE"),
              String(preview.prefix(300)))
        var asked: [String] = []
        await model.submit { title, _ in
            asked.append(title)
            return true
        }
        _ = await settled(model)
        let packed = stored("c-100", "2026-05-20T08:01:00Z")
        check("dynamodb items: Submit asks before deleting, then writes every change in one transaction and reads the page again",
              asked == ["Delete 1 item from “orders”?"] && model.changes.isEmpty && storedString(packed, "status") == "PACKED"
                  && packed?["gift"] == nil && ((packed?["labels"] as? [String: Any])?["SS"] as? [String])?.sorted() == ["fragile", "gift-wrap"]
                  && stored("c-200", "2026-06-01T00:00:00Z") != nil && stored("c-101", "2026-06-02T00:00:00Z") != nil
                  && stored("c-103", "2026-03-30T09:30:00Z") == nil && model.rows.count == 7 && model.notice?.isError == false,
              "\(asked) \(model.changes.count) \(model.notice?.text ?? "") \(model.rows.count)")
        check("dynamodb items: …and says how much write capacity it used",
              model.capacityLog.last { $0.operation == "TransactWriteItems" }?.summary.hasSuffix(" WCU") == true,
              model.capacityLog.map(\.summary).joined(separator: ", "))

        // Someone else changes an item first: the transaction is canceled, and the change says why.
        guard let shipped = row(model, "c-100", "2026-05-02T10:15:00Z"), let other = row(model, "c-102", "2026-05-29T12:00:00Z") else { return }
        model.setValue(.string("DELIVERED"), at: DynamoDBAttributePath("status"), in: shipped)
        model.setValue(.string("SHIPPED"), at: DynamoDBAttributePath("status"), in: other)
        SampleDynamoDB.account.withState { state in
            guard var table = state.tables["orders"], let index = table.items.firstIndex(where: {
                ($0["customerId"] as? [String: Any])?["S"] as? String == "c-100" && ($0["orderDate"] as? [String: Any])?["S"] as? String == "2026-05-02T10:15:00Z"
            }) else { return }
            table.items[index]["status"] = ["S": "RETURNED"]
            state.tables["orders"] = table
        }
        await model.submit { _, _ in true }
        let failed = model.row(shipped.id)
        let fine = model.row(other.id)
        check("dynamodb items: when an item changed since it was read, the transaction is canceled and that item says ConditionalCheckFailed; nothing is written",
              model.changes.count == 2 && failed?.problem?.hasPrefix("ConditionalCheckFailed") == true && fine?.problem == nil
                  && model.notice?.isError == true && storedString(stored("c-102", "2026-05-29T12:00:00Z"), "status") == "PENDING",
              "\(failed?.problem ?? "none") | \(model.notice?.text ?? "")")
        model.onlyIfUnchanged = false
        await model.submit { _, _ in true }
        _ = await settled(model)
        check("dynamodb items: without Only If Unchanged, the same changes go through",
              model.changes.isEmpty && storedString(stored("c-100", "2026-05-02T10:15:00Z"), "status") == "DELIVERED"
                  && storedString(stored("c-102", "2026-05-29T12:00:00Z"), "status") == "SHIPPED",
              model.notice?.text ?? "")
        model.onlyIfUnchanged = true

        // A change DynamoDB would refuse isn't sent.
        model.addItem(["customerId": "c-300"])
        await model.submit { _, _ in true }
        check("dynamodb items: a change DynamoDB would refuse isn’t sent, and says why",
              model.changes.count == 1 && model.rows.first { $0.state == .added }?.problem == "The item needs its sort key, orderDate."
                  && model.notice?.isError == true,
              model.rows.first { $0.state == .added }?.problem ?? "")
        model.revertAll()

        // Batches, with an unprocessed write sent again.
        model.submitMode = .batch
        for day in 1...3 { model.addItem(["customerId": "c-400", "orderDate": .string("2026-07-0\(day)T00:00:00Z"), "total": 1]) }
        let batchPreview = model.previewText
        SampleDynamoDB.account.withState { $0.areaState["items.batchLeftovers"] = "1" }
        SampleDynamoDB.account.clearSent()
        await model.submit { _, _ in true }
        _ = await settled(model)
        let batches = SampleDynamoDB.account.sent.filter { $0 == DynamoDBService.dynamoDB.target("BatchWriteItem") }.count
        check("dynamodb items: in batches, the writes go in BatchWriteItem requests, and an unprocessed write is sent again",
              batchPreview.hasPrefix("BatchWriteItem") && model.changes.isEmpty && batches == 2
                  && (1...3).allSatisfy { stored("c-400", "2026-07-0\($0)T00:00:00Z") != nil } && model.notice?.text == "3 changes written in batches.",
              "\(batches) \(model.notice?.text ?? "")")
        model.submitMode = .transaction
    }

    // MARK: Saved requests

    private static func checkItemsSaved(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection, model: DynamoDBTableTabModel) async {
        let request = DynamoDBSavedRequest(tableName: "orders", indexName: "status-index", operation: .query, keyConditionExpression: "#s = :s",
                                           names: ["#s": "status"], values: #"{":s": {"S": "SHIPPED"}}"#, limit: 25)
        let target = model.queryTarget
        let query = SavedQuery(name: "Shipped orders", body: .dynamoDBRequest(request), target: target)
        let problem = controller.workspace.load(query)
        let loaded = controller.frontItemsTab
        let read = await waitFor(10) { loaded.map { $0.request.indexName == "status-index" && !$0.isRunning && $0.page != nil } ?? false }
        check("dynamodb items: a saved Query opens in its table’s tab, on its index, and runs",
              problem == nil && read && loaded === model && model.request.keyConditionExpression == "#s = :s" && model.request.limit == 25
                  && model.rows.allSatisfy { $0.item["status"] == .string("SHIPPED") } && !model.rows.isEmpty
                  && target.collection == "orders" && target.database == "us-west-2",
              "\(problem ?? "") \(model.rows.count) \(model.runError ?? "")")
        check("dynamodb items: …and the builder shows it, the key under the index’s partition key",
              model.builder.partitionValues["status"] == "SHIPPED" && model.builderProblem == nil, "\(model.builder.partitionValues)")

        // A parallel Scan saved with its segments reopens reading them all; one saved before segments were kept reads as one.
        let parallel = DynamoDBSavedRequest(tableName: "orders", operation: .scan, limit: 50, totalSegments: 4)
        SampleDynamoDB.account.clearSent()
        _ = controller.workspace.load(SavedQuery(name: "Every order, in parallel", body: .dynamoDBRequest(parallel), target: target))
        let fanned = await settled(model)
        let scans = SampleDynamoDB.account.sent.filter { $0 == DynamoDBService.dynamoDB.target("Scan") }.count
        let remembered = controller.workspace.app?.queries.history.entries(kind: .dynamoDBRequest, collection: "orders").first
        check("dynamodb items: a parallel Scan saved with its segments reopens reading every segment at once, and Query History keeps them",
              fanned && model.segments == 4 && scans == 4 && model.rows.count == SampleDynamoDB.account.items(of: "orders").count
                  && model.savedRequest.totalSegments == 4
                  && model.request.totalSegments == nil && remembered?.body == .dynamoDBRequest(model.savedRequest),
              "\(model.segments) \(scans) \(model.rows.count) \(remembered?.body.text ?? "none")")
        let older = DynamoDBSavedRequest(tableName: "orders", operation: .scan, limit: 50)
        _ = controller.workspace.load(SavedQuery(name: "Every order", body: .dynamoDBRequest(older), target: target))
        let single = await settled(model)
        check("dynamodb items: …and a Scan saved without segments reads as one", single && model.segments == 1 && model.savedRequest.totalSegments == nil,
              "\(model.segments)")
        _ = await scanAll(model)
    }

    // MARK: Not ready yet

    /// A table still being created, and an index still being built: the tab says so in a sentence and waits, rather than
    /// failing with ResourceNotFoundException, and reads once they're active.
    private static func checkItemsNotReady(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection, model: DynamoDBTableTabModel) async {
        func setStatus(_ table: String, _ status: String) {
            SampleDynamoDB.account.withState { $0.tables[table]?.description["TableStatus"] = status }
        }
        func setIndex(building: Bool) {
            SampleDynamoDB.account.withState { state in
                guard var indexes = state.tables["orders"]?.description["GlobalSecondaryIndexes"] as? [[String: Any]], !indexes.isEmpty else { return }
                indexes[0]["IndexStatus"] = building ? "CREATING" : "ACTIVE"
                indexes[0]["Backfilling"] = building
                state.tables["orders"]?.description["GlobalSecondaryIndexes"] = indexes
            }
        }

        setStatus("events", "CREATING")
        let events = controller.openItems(of: "events", on: open)
        let waiting = await waitFor(10) { events.notReady != nil }
        check("dynamodb items: a table still being created opens saying so and waits, rather than failing with ResourceNotFoundException",
              waiting && events.notReady?.hasPrefix("“events” is still being created.") == true && events.runError == nil && events.rows.isEmpty,
              "\(events.notReady ?? "") | \(events.runError ?? "")")
        setStatus("events", "ACTIVE")
        events.retryNow()
        let read = await waitFor(10) { events.notReady == nil && !events.isRunning && events.page != nil }
        check("dynamodb items: …and reads its items once it’s active (Try Again, or by itself a few seconds later)",
              read && events.rows.count == 5 && events.runError == nil, "\(events.rows.count) \(events.runError ?? "")")

        events.addItem(["deviceId": "door-9", "ts": 1])
        setStatus("events", "CREATING")
        await events.submit { _, _ in true }
        check("dynamodb items: changes sent to a table that’s being created again say so, and stay pending",
              events.notice?.text.hasPrefix("“events” is still being created.") == true && events.changes.count == 1, events.notice?.text ?? "")
        events.revertAll()

        setStatus("events", "DELETING")
        events.retryNow()
        let deleting = await waitFor(10) { events.notReady != nil }
        let kept = SampleDynamoDB.account.withState { state in state.tables.removeValue(forKey: "events") }
        events.retryNow()
        let gone = await waitFor(10) { events.notReady == nil && events.runError != nil }
        check("dynamodb items: a table being deleted says so, and once it’s gone the tab stops waiting and says so in DynamoDB’s words",
              deleting && gone && events.runError?.contains("Requested resource not found") == true,
              "\(events.notReady ?? "") | \(events.runError ?? "")")
        SampleDynamoDB.account.withState { $0.tables["events"] = kept }
        setStatus("events", "ACTIVE")
        await open.describe("events")
        for tab in controller.workspace.tabs where (tab.model as? DynamoDBTableTabModel) === events { controller.workspace.removeTab(tab.id) }
        controller.openItems(of: "orders", on: open)

        setIndex(building: true)
        model.setIndex("status-index")
        model.clearRequest()
        model.setOperation(.scan)
        model.run()
        let building = await waitFor(10) { model.notReady != nil }
        check("dynamodb items: a global index still being built says so and waits",
              building && model.notReady?.hasPrefix("The index “status-index” is still being built.") == true && model.runError == nil,
              "\(model.notReady ?? "") | \(model.runError ?? "")")
        setIndex(building: false)
        model.retryNow()
        let built = await waitFor(10) { model.notReady == nil && !model.isRunning && model.page != nil }
        check("dynamodb items: …and reads it once it’s active", built && !model.rows.isEmpty && model.runError == nil,
              "\(model.rows.count) \(model.runError ?? "")")
        _ = await scanAll(model)
    }

    // MARK: Menus

    private static func checkItemsMenus(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection, model: DynamoDBTableTabModel) {
        typealias D = DynamoDBWindowController
        let explorer = controller.explorer
        func titles(_ selection: DynamoDBTreeSelection) -> [String] {
            guard let item = explorer.treeItem(for: selection) else { return [] }
            let menu = NSMenu()
            explorer.build(menu, for: item)
            return menu.items.map(\.title)
        }
        let tableMenu = titles(.table(open.id, table: "orders"))
        let indexMenu = titles(.index(open.id, table: "orders", index: "status-index"))
        check("dynamodb items: a table’s context menu opens it and adds an item; an index’s opens a tab reading it",
              tableMenu.contains("Open Table") && tableMenu.contains("Add Item…") && indexMenu.contains("Open Index"),
              "\(tableMenu) | \(indexMenu)")
        let none = !controller.canPerform(#selector(D.submitChanges(_:))) && !controller.canPerform(#selector(D.revertChanges(_:)))
        if let first = model.rows.first { model.setValue(.string("x"), at: DynamoDBAttributePath("note"), in: first) }
        let preview = NSMenuItem(title: "Preview SQL…", action: #selector(D.previewChanges(_:)), keyEquivalent: "")
        controller.updateDynamoDBItemsItem(preview)
        check("dynamodb items: Submit Changes, Revert Changes and Preview Requests… wait for pending changes",
              none && controller.canPerform(#selector(D.submitChanges(_:))) && controller.canPerform(#selector(D.previewChanges(_:)))
                  && preview.title == "Preview Requests…",
              preview.title)
        controller.revertChanges(nil)
        check("dynamodb items: Revert Changes throws the pending changes away", model.changes.isEmpty)
        let shared = [#selector(D.runQuery(_:)), #selector(D.countDocuments(_:)), #selector(D.insertDocument(_:)), #selector(D.toggleQueryBuilder(_:)),
                      #selector(D.showTable(_:)), #selector(D.saveQuery(_:)), #selector(D.showQueryCode(_:))]
        let disabled = shared.filter { !controller.canPerform($0) }.map { "\($0)" }
        check("dynamodb items: the tab answers Run, Count Items, Add Item…, the builder, the views, Save Query… and Query Code; there’s no last page to jump to",
              disabled.isEmpty && !controller.canPerform(#selector(D.lastPage(_:))) && D.itemsViewActions.contains(#selector(ResultActions.editDocument(_:)))
                  && !D.itemsViewActions.contains(#selector(ResultActions.addFieldToSort(_:))),
              disabled.joined(separator: ", "))
    }

    // MARK: Query Code

    /// Query Code from the tab in front: its request, a parallel Scan with its segments, in a sheet over the window.
    private static func checkItemsQueryCode(_ controller: DynamoDBWindowController, model: DynamoDBTableTabModel) async {
        _ = await scanAll(model)
        model.segments = 4
        controller.showQueryCode(nil)
        let shown = await waitFor(3) { DynamoDBQueryCodeSheet.shown?.sheetParent === controller.window }
        let sheet = DynamoDBQueryCodeSheet.shown.flatMap { $0.sheetParent === controller.window ? $0 : nil }
        check("dynamodb items: Query Code shows the tab’s Scan, with its segments, as code in a sheet over the window",
              shown && sheet?.title == "Query Code" && controller.frontItemsTab === model && model.savedRequest.totalSegments == 4,
              "\(sheet?.title ?? "no sheet") \(String(describing: model.savedRequest.totalSegments))")
        if let sheet { controller.window?.endSheet(sheet) }
        model.segments = 1
    }

    // MARK: Read-only

    private static func checkItemsReadOnly(_ controller: DynamoDBWindowController) async {
        guard let app = controller.workspace.app else { return }
        let saved = SampleDynamoDB.connection("Self-Test Read-Only DynamoDB", readOnly: true)
        try? await app.library.save(saved, secrets: SampleDynamoDB.secrets)
        let open = controller.workspace.connect(saved)
        _ = await waitFor(10) { open.session != nil && open.tables != nil }
        controller.workspace.treeSelection = .table(open.id, table: "customers")
        let model = controller.openItems(of: "customers", on: open)
        _ = await settled(model)
        var presented = false
        model.presentEditor = { _ in presented = true }
        model.requestAdd()
        let refusedAdd = !presented && model.notice?.text == "This connection is read-only: items can’t be added, changed or deleted."
        if let first = model.rows.first { model.deleteRows([first]) }
        check("dynamodb items: a read-only connection’s tab reads items but refuses to add, change or delete them",
              model.rows.count == 4 && refusedAdd && model.changes.isEmpty && !model.canSubmit
                  && !controller.canPerform(#selector(DynamoDBWindowController.addItemToSelectedTable(_:)))
                  && !controller.canPerform(#selector(DynamoDBWindowController.insertDocument(_:))),
              "\(model.rows.count) \(model.notice?.text ?? "")")
        controller.workspace.disconnect(open.id)
        await app.library.delete([saved.id])
    }
}
#endif
