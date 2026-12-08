#if DEBUG
import AppKit
import PuggleDBKit

/// The DynamoDB live self-test's areas on the run's own tables in the stand-in (SelfTest+DynamoDBLive.swift): a table
/// tab's Query and Scan and its changes, the PartiQL console, export, import, copies, backups and restores, Create
/// Table and index changes, and the operations tools (metrics, stream records, replicas). What each check reads back,
/// it reads with PuggleDB's own client from DynamoDB local, not from the window. Check names start "dynamodb live".
extension SelfTest {
    // MARK: Items

    /// The run's orders in a table tab: the Scan it opens with, a Query by the partition key and with a sort key test, a
    /// Query of the global index, numbers with every digit; then changes submitted in a transaction, and a change refused
    /// because the item changed since it was read.
    static func checkDynamoDBLiveItems(_ run: DynamoDBLiveRun) async {
        let open = run.open
        let session = run.session
        func settled(_ model: DynamoDBTableTabModel) async -> Bool {
            await waitFor(15) { model.description != nil && !model.isRunning && (model.page != nil || model.runError != nil) }
        }
        func dates(_ model: DynamoDBTableTabModel) -> [String] {
            model.rows.compactMap { if case .string(let date)? = $0.item["orderDate"] { date } else { nil } }
        }
        func row(_ model: DynamoDBTableTabModel, _ customer: String, _ date: String) -> DynamoDBItemRow? {
            model.rows.first { $0.item["customerId"] == .string(customer) && $0.item["orderDate"] == .string(date) }
        }
        func key(_ customer: String, _ date: String) -> DynamoDBItem { ["customerId": .string(customer), "orderDate": .string(date)] }

        run.controller.workspace.treeSelection = .table(open.id, table: run.orders)
        let opened = run.controller.openExplorerNode(.table(open.id, table: run.orders), connection: open)
        guard opened, let model = run.controller.frontItemsTab else {
            check("dynamodb live items: double-clicking the run’s table opens its tab", false, "\(run.controller.workspace.tabs.map(\.title))")
            return
        }
        defer { run.controller.workspace.closeTabs { $0.model === model } }
        let read = await settled(model)
        let big = row(model, "c-103", "2026-05-31T19:45:00Z")?.item["total"]
        check("dynamodb live items: the table’s tab scans its first page of items from DynamoDB local, and says what the Scan used",
              read && model.runError == nil && model.request.operation == .scan && model.rows.count == 6
                  && model.lastCapacity?.hasPrefix("Scan: ") == true,
              "\(model.rows.count) \(model.runError ?? "") \(model.lastCapacity ?? "")")
        check("dynamodb live items: numbers keep all 38 digits through DynamoDB local",
              big == .number(DynamoDBNumber("12345678901234567890.12345678901234567")!), "\(String(describing: big))")

        // Queries.
        model.setOperation(.query)
        model.changeBuilder { $0.partitionValues["customerId"] = "c-100" }
        model.run()
        let queried = await settled(model)
        check("dynamodb live items: a Query by the partition key reads that customer’s orders, in sort key order",
              queried && model.runError == nil && dates(model) == ["2026-05-02T10:15:00Z", "2026-05-20T08:01:00Z"],
              "\(dates(model)) \(model.runError ?? "")")
        model.changeBuilder { $0.sortKeys["orderDate"] = DynamoDBSortKeyDraft(test: .beginsWith, value: "2026-05-2") }
        model.run()
        let narrowed = await settled(model)
        check("dynamodb live items: …a sort key test (begins with) narrows it",
              narrowed && dates(model) == ["2026-05-20T08:01:00Z"], "\(dates(model)) \(model.runError ?? "")")
        model.changeBuilder { $0.sortKeys["orderDate"] = DynamoDBSortKeyDraft() }
        model.setDescending(true)
        model.run()
        let descending = await settled(model)
        check("dynamodb live items: …and Descending reads it from the end",
              descending && dates(model) == ["2026-05-20T08:01:00Z", "2026-05-02T10:15:00Z"], "\(dates(model))")
        model.setDescending(false)
        model.setIndex("status-index")
        model.changeBuilder { $0.partitionValues["status"] = "PENDING" }
        model.run()
        let indexed = await settled(model)
        check("dynamodb live items: a Query of the global index status-index reads its key",
              indexed && model.runError == nil && model.rows.count == 2 && Set(model.rows.compactMap { $0.item["status"] }) == [.string("PENDING")],
              "\(model.rows.map(\.item)) \(model.runError ?? "")")

        // Changes, in one transaction.
        model.setIndex(nil)
        model.setOperation(.scan)
        model.clearRequest()
        model.run()
        _ = await settled(model)
        guard let pending = row(model, "c-100", "2026-05-20T08:01:00Z"), let cancelled = row(model, "c-102", "2026-05-29T12:00:00Z") else {
            check("dynamodb live items: the orders are there to change", false, "\(model.rows.map(\.item))")
            return
        }
        model.setValue(.string("PACKED"), at: DynamoDBAttributePath("status"), in: pending)
        if let edited = model.row(pending.id) { model.removeValue(at: DynamoDBAttributePath("gift"), in: edited) }
        model.addItem(["customerId": .string("c-300"), "orderDate": .string("2026-06-01T00:00:00Z"), "status": .string("PENDING"),
                       "total": .number(DynamoDBNumber("5")!)])
        model.deleteRows([cancelled])
        model.submitMode = .transaction
        model.onlyIfUnchanged = true
        var asked: [String] = []
        await model.submit { title, _ in
            asked.append(title)
            return true
        }
        _ = await settled(model)
        let packed = await dynamoDBLiveItem(run.orders, key("c-100", "2026-05-20T08:01:00Z"), on: session)
        let added = await dynamoDBLiveItem(run.orders, key("c-300", "2026-06-01T00:00:00Z"), on: session)
        let deleted = await dynamoDBLiveItem(run.orders, key("c-102", "2026-05-29T12:00:00Z"), on: session)
        check("dynamodb live items: an edit, an added item and a deleted one are written in one transaction, asked about before the delete",
              model.changes.isEmpty && asked.count == 1 && packed?["status"] == .string("PACKED") && packed?["gift"] == nil
                  && added?["total"] == .number(DynamoDBNumber("5")!) && deleted == nil && model.notice?.isError == false,
              "\(asked) \(model.changes.count) \(model.notice?.text ?? "") \(String(describing: packed))")

        // Someone else changes the item first: refused, nothing written.
        guard let shipped = row(model, "c-100", "2026-05-02T10:15:00Z") else { return }
        model.setValue(.string("DELIVERED"), at: DynamoDBAttributePath("status"), in: shipped)
        var returned = shipped.item
        returned["status"] = .string("RETURNED")
        _ = try? await session.client.send(DynamoDBPutItemRequest(tableName: run.orders, item: returned))
        await model.submit { _, _ in true }
        let failed = model.row(shipped.id)
        let kept = await dynamoDBLiveItem(run.orders, key("c-100", "2026-05-02T10:15:00Z"), on: session)
        check("dynamodb live items: when the item changed since it was read, DynamoDB refuses the change (ConditionalCheckFailed), and nothing is written",
              model.changes.count == 1 && failed?.problem?.hasPrefix("ConditionalCheckFailed") == true && model.notice?.isError == true
                  && kept?["status"] == .string("RETURNED"),
              "\(failed?.problem ?? "none") \(model.notice?.text ?? "") \(String(describing: kept?["status"]))")
        model.revertAll()
        _ = try? await session.client.send(DynamoDBPutItemRequest(tableName: run.orders, item: shipped.item))
    }

    // MARK: Console

    /// The PartiQL console on the run's table: a SELECT by the partition key, a scan's warning, ? parameters, an INSERT
    /// reviewed and run, and DynamoDB's refusal in its words.
    static func checkDynamoDBLiveConsole(_ run: DynamoDBLiveRun) async {
        let console = run.controller.openConsole(on: run.open, table: run.orders)
        defer { run.controller.workspace.closeTabs { $0.model === console } }
        func perform(_ text: String) async {
            console.script = text
            console.editorSelection = NSRange(location: 0, length: 0)
            let before = console.log.count
            console.runAtCursor()
            _ = await waitFor(15) { !console.isStarting && !console.isBusy && console.log.count > before && console.log.last?.status != .running }
        }
        let quoted = "\"\(run.orders)\""

        await perform("SELECT * FROM \(quoted) WHERE customerId = 'c-103'")
        let query = console.results.first
        let totals = query.flatMap { result in result.grid.columnIndex(named: "total").flatMap { column in
            (0..<result.grid.rows.count).compactMap { result.grid.value(row: $0, column: column) } } } ?? []
        check("dynamodb live console: a SELECT by the partition key runs with ExecuteStatement on DynamoDB local and opens its items, the keys first, every digit kept",
              query?.items.count == 2 && query?.grid.columns.prefix(2).map(\.name) == ["customerId", "orderDate"]
                  && totals.contains("12345678901234567890.12345678901234567") && console.log.last?.warnings.isEmpty == true,
              "\(query?.items.count ?? -1) \(query?.grid.columns.map(\.name) ?? []) \(String(describing: console.log.last?.status))")

        console.script = "SELECT * FROM \(quoted) WHERE total > 50"
        console.editorSelection = NSRange(location: 0, length: 0)
        let warning = console.scanWarningAtCursor ?? ""
        await perform(console.script)
        let expensive = await dynamoDBLiveItems(run.orders, on: run.session)?.filter { item in
            if case .number(let total)? = item["total"] { (Double(total.text) ?? 0) > 50 } else { false }
        }.count
        check("dynamodb live console: a SELECT without the partition key is warned about as reading the whole table, and reads what matches",
              warning.contains("customerId") && console.log.last?.warnings.count == 1 && console.results.first?.items.count == expensive,
              "\(warning) \(console.results.first?.items.count ?? -1) of \(expensive ?? -1)")

        console.parameterPrompt = { _, _ in ["?1": "'c-101'"] }
        await perform("SELECT * FROM \(quoted) WHERE customerId = ?")
        console.parameterPrompt = nil
        check("dynamodb live console: ? parameters are asked for and sent apart from the statement",
              console.results.first?.items.count == 1 && console.results.first?.items.first?["status"] == .string("DELIVERED"),
              "\(console.results.first?.items ?? [])")

        // A write, reviewed first.
        RelationalChangeState.shown = nil
        console.script = "INSERT INTO \(quoted) VALUE {'customerId': 'c-400', 'orderDate': '2026-07-01T00:00:00Z', 'status': 'PENDING', 'total': 7.5}"
        console.editorSelection = NSRange(location: 0, length: 0)
        console.runAtCursor()
        _ = await waitFor(5) { RelationalChangeState.shown != nil }
        let review = RelationalChangeState.shown
        let ran = await review?.run() ?? false
        let inserted = await dynamoDBLiveItem(run.orders, ["customerId": .string("c-400"), "orderDate": .string("2026-07-01T00:00:00Z")], on: run.session)
        check("dynamodb live console: an INSERT is reviewed first, as PartiQL, and Run writes the item to DynamoDB local",
              review?.connection.changeLanguage == "PartiQL" && ran && inserted?["total"] == .number(DynamoDBNumber("7.5")!),
              "\(review?.title ?? "no review") \(String(describing: console.log.last?.status)) \(String(describing: inserted))")

        await perform("SELECT * FROM \"puggledb-app-missing-\(run.tag)\"")
        var refusal = ""
        if case .failed(let message, _)? = console.log.last?.status { refusal = message }
        check("dynamodb live console: a statement DynamoDB refuses fails in Output with its words",
              !refusal.isEmpty, "\(String(describing: console.log.last?.status))")
    }

    // MARK: Data

    /// Export Items… to a file, Import Items… from a CSV file, Duplicate Table…, and a backup made and restored, each read
    /// back from DynamoDB local.
    static func checkDynamoDBLiveData(_ run: DynamoDBLiveRun) async {
        let open = run.open
        let window = run.window
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB self-test DynamoDB live \(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func report(_ operation: OperationsModel.Operation?, seconds: Double = 30) async -> TransferReport? {
            guard let operation else { return nil }
            _ = await waitFor(seconds) { !operation.isRunning }
            return operation.report
        }
        func failure(_ operation: OperationsModel.Operation?) -> String {
            guard let operation else { return "it didn’t start" }
            if case .failed(let message) = operation.state { return message }
            return operation.status
        }
        func closeSheets() async {
            while let sheet = window.attachedSheet {
                window.endSheet(sheet)
                _ = await waitFor(1) { window.attachedSheet !== sheet }
            }
        }
        let expected = await dynamoDBLiveItems(run.orders, on: run.session)?.count ?? -1

        // Export.
        if let state = DynamoDBExportSheet.show(connection: open, tables: [run.orders], over: window) {
            state.format = .dynamoDBJSON
            let file = folder.appendingPathComponent("orders.json")
            let operation = state.start(to: .file(file))
            let exported = await report(operation)
            let lines = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").filter { (try? DynamoDBItem(dynamoDBJSON: String($0))) != nil }
            check("dynamodb live data: Export Items… writes every item of the run’s table to a file in DynamoDB JSON",
                  exported?.documents == expected && lines.count == expected, "\(exported?.documents ?? -1) \(lines.count) of \(expected) \(failure(operation))")
        } else {
            check("dynamodb live data: Export Items… opens", false)
        }
        await closeSheets()

        // Import.
        let customers = run.table("customers")
        var made: String?
        do {
            try await makeDynamoDBLiveTable(customers, key: "customerId", on: run.session)
        } catch {
            made = DynamoDBOpenConnection.message(error)
        }
        await open.listTables()
        let csv = folder.appendingPathComponent("customers.csv")
        try? "customerId,name,visits\nc-200,Mochi,3\nc-201,Tofu,\n007,Bond,7\n".write(to: csv, atomically: true, encoding: .utf8)
        if made == nil, let state = DynamoDBImportSheet.show(connection: open, table: customers, file: csv, over: window) {
            _ = await waitFor(10) { state.table != nil && !state.isLoadingPreview && !state.preview.isEmpty }
            state.types["visits"] = .number
            let operation = state.start()
            let imported = await report(operation)
            let items = await dynamoDBLiveItems(customers, on: run.session) ?? []
            let bond = items.first { $0["customerId"] == .string("007") }
            check("dynamodb live data: Import Items… writes a CSV file’s rows to the table, a number column as numbers, the key kept a string, an empty cell left out",
                  imported?.documents == 3 && items.count == 3 && bond?["visits"] == .number(DynamoDBNumber("7")!)
                      && items.first { $0["customerId"] == .string("c-201") }?["visits"] == nil,
                  "\(imported?.documents ?? -1) \(items.count) \(failure(operation))")
        } else {
            check("dynamodb live data: Import Items… opens on a table made for it", false, made ?? "")
        }
        await closeSheets()

        // Duplicate Table….
        let copy = run.table("orders-copy")
        if let state = DynamoDBCopySheet.duplicate(run.orders, in: open, over: window) {
            state.names[run.orders] = copy
            let ready = state.check()
            let operation = state.start()
            let copied = await report(operation, seconds: 60)
            let items = await dynamoDBLiveItems(copy, on: run.session)?.count
            let described = try? await run.session.client.send(DynamoDBDescribeTableRequest(tableName: copy))
            check("dynamodb live data: Duplicate Table… makes a table with the source’s keys and index, waits until it’s ACTIVE, and copies every item",
                  ready && copied?.documents == expected && items == expected && described?.keySchema.map(\.attributeName) == ["customerId", "orderDate"]
                      && described?.globalSecondaryIndexes.map(\.indexName) == ["status-index"],
                  "\(state.problem ?? "") \(copied?.documents ?? -1) \(items ?? -1) of \(expected) \(failure(operation))")
        } else {
            check("dynamodb live data: Duplicate Table… opens", false)
        }
        await closeSheets()

        // A backup, restored to a new table.
        let tab = run.controller.openBackups(of: run.orders, on: open)
        defer { run.controller.workspace.closeTabs { $0.model === tab } }
        tab.waitIntervals = [.milliseconds(200)]
        tab.load()
        _ = await waitFor(10) { !tab.isLoading && tab.recovery != nil }
        let name = "puggledb-app-\(run.tag)"
        tab.backUp(run.orders, named: name)
        let available = await waitFor(30) { tab.activity == nil && tab.backups.contains { $0.backupName == name && $0.isAvailable } }
        let made2 = tab.backups.first { $0.backupName == name }
        check("dynamodb live data: Back Up… makes an on-demand backup of the run’s table and waits until it’s AVAILABLE",
              available && made2?.isAvailable == true, "\(tab.problem ?? "") \(tab.backups.map(\.backupName))")
        guard let made2, let restore = DynamoDBRestoreSheet.show(connection: open, from: .backup(made2), over: window) else { return }
        _ = await waitFor(10) { !restore.isReading }
        let restoredName = run.table("orders-restored")
        restore.targetName = restoredName
        DynamoDBRestoreChecklistSheet.shown = nil
        let ready = restore.check()
        let operation = restore.start()
        let restored = await report(operation, seconds: 60)
        let items = await dynamoDBLiveItems(restoredName, on: run.session)?.count
        check("dynamodb live data: Restore makes a new table from the backup, waits until it’s ACTIVE, and it holds the table’s items as they were",
              ready && restored != nil && items == expected, "\(restore.problem ?? "") \(items ?? -1) of \(expected) \(failure(operation))")
        _ = await waitFor(5) { DynamoDBRestoreChecklistSheet.shown != nil }
        DynamoDBRestoreChecklistSheet.shown?.closer.close()
        await closeSheets()
    }

    // MARK: Tables

    /// Create Table… with a sort key and a global index, waited out until ACTIVE; a global index added while DynamoDB
    /// fills it, a second one meanwhile refused, then deleted; deletion protection on and off; the table deleted.
    static func checkDynamoDBLiveTables(_ run: DynamoDBLiveRun) async {
        let open = run.open
        let controller = run.controller
        let table = run.table("pugs")
        let state = DynamoDBCreateTableState(connection: open)
        state.tableName = table
        state.partitionName = "pugId"
        state.hasSortKey = true
        state.sortName = "born"
        state.sortType = .number
        var index = DynamoDBCreateTableState.GlobalIndexRow()
        index.name = "by-name"
        index.partitionName = "name"
        state.globalIndexes = [index]
        let problems = state.problems
        state.created = { [weak controller] description in controller?.tableCreated(description, on: open) }
        await state.go()
        let model = controller.workspace.models(DynamoDBTableSettingsModel.self, in: open).first { $0.table == table }
        let active = await waitFor(30) { model?.isWaiting == false && model?.description?.tableStatus == "ACTIVE" }
        let listed = await waitFor(10) { open.tables?.contains(table) == true }
        let described = try? await run.session.client.send(DynamoDBDescribeTableRequest(tableName: table))
        check("dynamodb live tables: Create Table… makes the table in DynamoDB local with its keys and global index, waits until it’s ACTIVE, and the explorer lists it",
              problems.isEmpty && state.refusal == nil && active && listed && described?.keySchema.map(\.attributeName) == ["pugId", "born"]
                  && described?.globalSecondaryIndexes.map(\.indexName) == ["by-name"],
              "\(problems) \(state.refusal ?? "") \(active) \(listed) \(model?.note?.text ?? "")")
        guard let model, let description = model.description else { return }
        defer { controller.workspace.closeTabs { $0.model === model } }

        // A global index added, waited out; a second meanwhile refused.
        let form = DynamoDBTableChangeState(form: .createIndex, model: model, table: description)
        form.indexName = "by-weight"
        form.partitionName = "weight"
        form.partitionType = .number
        await form.go()
        let building = await waitFor(10) { model.isWaiting || model.description?.index(named: "by-weight")?.indexStatus == "CREATING" }
        let second = await model.apply(.createIndex(DynamoDBGlobalIndexDefinition(name: "by-colour", partitionKey: .init(attributeName: "colour", attributeType: .string))))
        let indexed = await waitFor(30) {
            !model.isWaiting && model.description?.index(named: "by-weight")?.indexStatus == "ACTIVE"
                && model.description?.globalSecondaryIndexes.allSatisfy { $0.indexStatus == "ACTIVE" } == true
        }
        check("dynamodb live tables: a new global index is sent as UpdateTable and waited out while DynamoDB sets it up, and a second one meanwhile is refused",
              form.refusal == nil && building && indexed && second != nil && model.description?.index(named: "by-colour") == nil,
              "\(form.refusal ?? "") \(building) \(indexed) \(second ?? "none")")

        let deleted = await model.apply(.deleteIndex("by-name"))
        let gone = await waitFor(30) { !model.isWaiting && model.description?.index(named: "by-name") == nil }
        let after = try? await run.session.client.send(DynamoDBDescribeTableRequest(tableName: table))
        check("dynamodb live tables: a global index is deleted and waited out until DynamoDB local no longer has it",
              deleted == nil && gone && after?.globalSecondaryIndexes.map(\.indexName) == ["by-weight"], "\(deleted ?? "") \(gone)")

        // Deletion protection: on in DynamoDB local, so Delete Table refuses; then off, and Delete Table goes ahead. The
        // explorer's description, which Delete Table reads, follows each change by itself.
        let protected = await model.apply(.deletionProtection(true))
        let on = await waitFor(15) {
            !model.isWaiting && model.description?.deletionProtectionEnabled == true && open.descriptions[table]?.deletionProtectionEnabled == true
        }
        let stored = try? await run.session.client.send(DynamoDBDescribeTableRequest(tableName: table))
        let refusals = await DynamoDBTableCommands.deleteRefusals([table], connection: open)
        let unprotected = await model.apply(.deletionProtection(false))
        let off = await waitFor(15) {
            !model.isWaiting && model.description?.deletionProtectionEnabled == false && open.descriptions[table]?.deletionProtectionEnabled == false
        }
        let cleared = await DynamoDBTableCommands.deleteRefusals([table], connection: open)
        check("dynamodb live tables: deletion protection turned on in DynamoDB local keeps Delete Table from the table, and turns off again; the explorer follows each change",
              protected == nil && on && stored?.deletionProtectionEnabled == true && !refusals.isEmpty && unprotected == nil && off && cleared.isEmpty,
              "\(protected ?? "") \(on) \(String(describing: stored?.deletionProtectionEnabled)) \(refusals) \(unprotected ?? "") \(off) \(cleared) "
                  + "\(String(describing: open.descriptions[table]?.deletionProtectionEnabled))")

        await controller.deleteTables([table], on: open, confirmed: true)
        let dropped = await waitFor(30) { DynamoDBDeleteTablesState.shown == nil && open.tables?.contains(table) == false }
        let left = (try? await run.session.client.send(DynamoDBListTablesRequest()))?.tableNames.contains(table)
        check("dynamodb live tables: Delete Table deletes it, and the explorer drops it", dropped && left == false,
              "\(String(describing: left)) \(run.window.attachedSheet.map { _ in "a sheet is open" } ?? "")")
        for sheet in run.window.sheets.reversed() { run.window.endSheet(sheet) }
    }

    // MARK: Ops

    /// The operations tools: the run's table's metrics from what it was sent, a table's stream records, and a replica
    /// added in another region and deleted.
    static func checkDynamoDBLiveOps(_ run: DynamoDBLiveRun) async {
        let open = run.open
        let controller = run.controller

        // Metrics.
        if let metrics = controller.openDynamoDBOps(.metrics, table: run.orders, on: open) as? DynamoDBMetricsModel {
            let mark = await dynamoDBLiveEventMark(run.line)
            await metrics.read(again: false)
            let asked = await dynamoDBLiveRequests(run.line, after: mark, service: "monitoring") { $0.contains { $0.text("action") == "GetMetricData" } }
            check("dynamodb live ops: a table’s charts come from Amazon CloudWatch’s ListMetrics and GetMetricData, as the stand-in records them from the run’s requests",
                  metrics.reading.problem == nil && metrics.drawings.map(\.id).starts(with: ["read", "write", "throttles"])
                      && asked.contains { $0.text("action") == "ListMetrics" && $0.number("status") == 200 }
                      && asked.contains { $0.text("action") == "GetMetricData" && $0.number("status") == 200 },
                  "\(metrics.reading.problem ?? "") \(metrics.drawings.map(\.id)) \(asked.map { $0.text("action") ?? "" })")
            controller.workspace.closeTabs { $0.model === metrics }
        } else {
            check("dynamodb live ops: Metrics opens a tab", false)
        }

        // Stream records.
        let events = run.table("events")
        var made: String?
        do {
            try await makeDynamoDBLiveTable(events, key: "pk", on: run.session)
        } catch {
            made = DynamoDBOpenConnection.message(error)
        }
        await open.listTables()
        guard made == nil else {
            check("dynamodb live ops: a table is made for the stream", false, made ?? "")
            return
        }
        let settings = DynamoDBTableCommands.openSettings(events, connection: open, in: controller.workspace)
        await settings.read()
        let turnedOn = await settings.apply(.stream(.newAndOldImages))
        let streaming = await waitFor(15) { !settings.isWaiting && settings.description?.latestStreamARN != nil }
        controller.workspace.closeTabs { $0.model === settings }
        for name in ["a", "b", "c"] {
            _ = try? await run.session.client.send(DynamoDBPutItemRequest(tableName: events, item: ["pk": .string(name), "n": .number(DynamoDBNumber(1))]))
        }
        _ = try? await run.session.client.send(DynamoDBPutItemRequest(tableName: events, item: ["pk": .string("b"), "n": .number(DynamoDBNumber(2))]))
        _ = try? await run.session.client.send(DynamoDBDeleteItemRequest(tableName: events, key: ["pk": .string("c")]))
        if let stream = controller.openDynamoDBOps(.stream, table: events, on: open) as? DynamoDBStreamModel {
            stream.appeared()
            let described = await waitFor(10) { stream.stream != nil }
            stream.start = .oldest
            stream.follows = false
            stream.startReading()
            let read = await waitFor(20) { !stream.isRunning && stream.records.count >= 5 }
            check("dynamodb live ops: the stream turned on in the table’s settings is read from its oldest record: three inserts, a modification and a removal",
                  turnedOn == nil && streaming && described && read && stream.records.map(\.eventName) == ["INSERT", "INSERT", "INSERT", "MODIFY", "REMOVE"],
                  "\(turnedOn ?? "") \(streaming) \(described) \(stream.records.map(\.eventName)) \(stream.reading.problem ?? "")")
            stream.stop()
            controller.workspace.closeTabs { $0.model === stream }
        } else {
            check("dynamodb live ops: Stream Records opens a tab", false)
        }

        // A replica in another region.
        guard let region = run.line.replicaRegions.first(where: { $0 != run.line.region }),
              let replicas = controller.openDynamoDBOps(.replicas, table: events, on: open) as? DynamoDBReplicasModel else {
            check("dynamodb live ops: Global Table Replicas opens on a table, with a region to add a replica in", false, "\(run.line.replicaRegions)")
            return
        }
        defer { controller.workspace.closeTabs { $0.model === replicas } }
        await replicas.read()
        let regional = replicas.shape == .regional && replicas.addRefusal == nil
        guard let opsTable = replicas.opsTable else {
            check("dynamodb live ops: the replicas tab reads the table", false)
            return
        }
        let form = DynamoDBReplicaForm(table: opsTable, change: .add)
        form.region = region
        var failure: String? = "no request"
        if let request = form.request { failure = await replicas.send(request, done: "Adding") }
        // The stand-in settles this table's replica now rather than after its delay; it acts on this table only.
        let settled = await dynamoDBLiveControl("POST settle", line: run.line, tables: [events])
        let added = await waitFor(30) {
            if !replicas.isWatching && !replicas.replicas.allSatisfy(\.isActive) { replicas.refresh() }
            return !replicas.isWatching && replicas.replicas.count == 2 && replicas.replicas.allSatisfy(\.isActive)
        }
        check("dynamodb live ops: a table of one region gets a replica in another, followed until it’s ACTIVE",
              regional && failure == nil && settled == 200 && added && replicas.replicas.map(\.regionName).contains(region),
              "\(failure ?? "") \(String(describing: settled)) \(replicas.replicas.map(\.statusWords))")
        let deleteFailure = await replicas.send(DynamoDBReplicaUpdatesRequest(tableName: events, changes: [.delete(region: region)]), done: "Deleting")
        _ = await dynamoDBLiveControl("POST settle", line: run.line, tables: [events])
        let deleted = await waitFor(30) {
            if !replicas.isWatching && replicas.shape != .regional { replicas.refresh() }
            return !replicas.isWatching && replicas.shape == .regional
        }
        check("dynamodb live ops: …and deleting the replica leaves a table of one region again",
              deleteFailure == nil && deleted && replicas.replicas.isEmpty, "\(deleteFailure ?? "") \(String(describing: replicas.shape))")
    }
}
#endif
