#if DEBUG
import AppKit
import PuggleDBKit

/// The Data area's offline checks, in a DynamoDB window on the made-up account (`SampleDynamoDB`, answered by
/// `SampleDynamoDB+Data.swift`): the menu bar's, toolbar's and explorer's items; Export Items… to a file in each
/// format; Import Items… from a CSV file with its preview; Duplicate Table… and Paste Tables…; an export saved as a task
/// and run, and the task editor; a backup made and restored to a new table with overrides, and the checklist setting
/// point-in-time recovery again; point-in-time recovery turned off and on, and a restore to a time in its window; an
/// export to Amazon S3, its manifest and records; an import of that export from Amazon S3; and a read-only connection,
/// on which none of them that write can start. Check names start "dynamodb data".
extension SelfTest {
    /// Checks the area in a DynamoDB window on the made-up account (`SampleDynamoDB`), as part of
    /// `-DBSelfTestOnly dynamodb` (SelfTest+DynamoDB.swift) when `-DBSelfTestDynamoDBAreas` names "data" or isn't
    /// given. Check names start "dynamodb data".
    static func checkDynamoDBData(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        guard let app = open.workspace?.app else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB self-test DynamoDB data \(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        checkDynamoDBDataCommands(controller, open: open)
        await checkDynamoDBDataExports(controller, open: open, folder: folder)
        await checkDynamoDBDataImport(controller, open: open, folder: folder)
        await checkDynamoDBDataCopies(controller, open: open)
        await checkDynamoDBDataTasks(controller, open: open, app: app, folder: folder)
        await checkDynamoDBDataBackups(controller, open: open)
        await checkDynamoDBDataS3(controller, open: open)
        await checkDynamoDBDataReadOnly(controller, app: app)
        controller.workspace.closeTabs { $0.model is DynamoDBBackupsTabModel || $0.model is DynamoDBS3TabModel }
        controller.workspace.treeSelection = .connection(open.id)
        await open.listTables()
    }

    /// Waits for an operation to end, and gives its report (nil when it failed or didn't end).
    private static func dynamoDBDataReport(_ operation: OperationsModel.Operation?, seconds: Double = 20) async -> TransferReport? {
        guard let operation else { return nil }
        _ = await waitFor(seconds) { !operation.isRunning }
        return operation.report
    }

    /// Why an operation didn't give a report, for a check's detail.
    private static func dynamoDBDataFailure(_ operation: OperationsModel.Operation?) -> String {
        guard let operation else { return "it didn't start" }
        if case .failed(let message) = operation.state { return message }
        return operation.isRunning ? "still running: \(operation.status)" : operation.status
    }

    /// A sheet that's still over the window, closed.
    private static func dynamoDBDataCloseSheets(_ controller: DynamoDBWindowController) async {
        guard let window = controller.window else { return }
        while let sheet = window.attachedSheet {
            window.endSheet(sheet)
            _ = await waitFor(1) { window.attachedSheet !== sheet }
        }
    }

    // MARK: Commands

    /// The menu bar's items (named as DynamoDB names them, shown in its windows only, enabled as the selection
    /// allows), the toolbar's buttons, the explorer's rows and the context menus.
    private static func checkDynamoDBDataCommands(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) {
        typealias D = DynamoDBWindowController
        func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in [item] + (item.submenu.map { $0 === NSApp.servicesMenu ? [] : items(in: $0) } ?? []) }
        }
        MenuBuilder.follow(.dynamoDB)
        defer { MenuBuilder.follow(.dynamoDB) }
        let all = NSApp.mainMenu.map(items) ?? []
        func menuItem(_ action: Selector) -> NSMenuItem? { all.first { $0.action == action } }
        let expected: [(Selector, String)] = [
            (#selector(D.importDocuments(_:)), "Import Items…"), (#selector(D.exportDocuments(_:)), "Export Items…"),
            (#selector(D.copyCollections(_:)), "Copy Table"), (#selector(D.pasteCollections(_:)), "Paste Tables…"),
            (#selector(D.duplicateCollection(_:)), "Duplicate Table…"), (#selector(D.copyDynamoDBTablesTo(_:)), "Copy Table To…"),
            (#selector(D.backUpDynamoDBTable(_:)), "Back Up Table…"), (#selector(D.showDynamoDBBackups(_:)), "Backups"),
            (#selector(D.showDynamoDBPointInTimeRecovery(_:)), "Point-in-Time Recovery…"),
            (#selector(D.exportDynamoDBTableToS3(_:)), "Export to Amazon S3…"), (#selector(D.importDynamoDBTableFromS3(_:)), "Import from Amazon S3…"),
            (#selector(D.showDynamoDBExportsAndImports(_:)), "Exports and Imports"),
        ]
        let misnamed = expected.filter { menuItem($0.0)?.title != $0.1 || menuItem($0.0)?.isHidden != false }.map { menuItem($0.0)?.title ?? "\($0.0)" }
        let ownItems = expected.dropFirst(5).compactMap { menuItem($0.0) }
        let keyed = ownItems.filter { !$0.keyEquivalent.isEmpty }.map(\.title)
        check("dynamodb data menus: the File and Table menus have Import Items…, Export Items…, the table copies, backups, point-in-time recovery and Amazon S3’s exports and imports, in DynamoDB’s words, without key equivalents of their own",
              misnamed.isEmpty && keyed.isEmpty, "\(misnamed) \(keyed)")
        MenuBuilder.follow(.mongoDB)
        let hidden = ownItems.filter { !$0.isHidden }.map(\.title)
        check("dynamodb data menus: …which other kinds’ windows don’t show", hidden.isEmpty, hidden.joined(separator: ", "))
        MenuBuilder.follow(.dynamoDB)

        // Enabled as the selection allows.
        let id = open.id
        controller.workspace.treeSelection = .table(id, table: "orders")
        let enabledForTable = ownItems.filter { controller.validateMenuItem($0) }.map(\.title)
        controller.workspace.treeSelection = .connection(id)
        let backUp = menuItem(#selector(D.backUpDynamoDBTable(_:)))
        let s3Import = menuItem(#selector(D.importDynamoDBTableFromS3(_:)))
        check("dynamodb data menus: a table selected enables every one; the connection selected leaves Back Up Table… off and Import from Amazon S3… on",
              enabledForTable.count == ownItems.count && backUp.map { !controller.validateMenuItem($0) } == true
                  && s3Import.map(controller.validateMenuItem) == true, "\(enabledForTable)")

        // The toolbar.
        let tools = controller.toolbarButtons.map(\.identifier.rawValue)
        check("dynamodb data toolbar: Import, Export and Backups are in the window’s toolbar", ["DynamoDBImport", "DynamoDBExport", "DynamoDBBackups"].allSatisfy(tools.contains),
              tools.joined(separator: ", "))

        // The explorer's rows and context menus.
        let rows = controller.dynamoDBDataExplorerRows(under: .connection(id), connection: open)
        check("dynamodb data explorer: a connection has Backups and Exports and Imports rows", rows.map(\.title) == ["Backups", "Exports and Imports"],
              "\(rows.map(\.title))")
        func titles(_ selections: [DynamoDBTreeSelection]) -> [String] {
            let menu = DynamoDBExplorerMenu(window: controller, rows: selections)
            controller.addDynamoDBDataItems(for: selections, connection: open, to: menu)
            return menu.items.map(\.title)
        }
        let tableMenu = titles([.table(id, table: "orders")])
        let severalMenu = titles([.table(id, table: "orders"), .table(id, table: "customers")])
        let connectionMenu = titles([.connection(id)])
        check("dynamodb data explorer: a table’s context menu exports, imports, copies, duplicates, backs it up and exports it to Amazon S3; several tables’ export and copy them; a connection’s pastes tables and opens its backups and Amazon S3’s exports and imports",
              ["Export Items…", "Import Items…", "Copy Table", "Copy Table To…", "Duplicate Table…", "Export to Amazon S3…", "Back Up Table…", "Backups",
               "Point-in-Time Recovery…"].allSatisfy(tableMenu.contains)
                  && severalMenu == ["Export 2 Tables…", "Copy 2 Tables", "Copy 2 Tables To…"]
                  && ["Paste Tables…", "Import from Amazon S3…", "Backups", "Exports and Imports"].allSatisfy(connectionMenu.contains),
              "\(tableMenu) | \(severalMenu) | \(connectionMenu)")
        let opened = controller.openDynamoDBDataNode(.areaRow(id, table: nil, area: D.dataArea, id: "backups"), connection: open)
        let front = controller.workspace.selectedTab?.model
        check("dynamodb data explorer: double-clicking Backups opens the connection’s Backups tab",
              opened && (front as? DynamoDBBackupsTabModel)?.table == nil && front?.tabTitle == "Backups", front?.tabTitle ?? "no tab")

        // The clipboard of copied tables, on a pasteboard of its own.
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("PuggleDB self-test DynamoDB tables"))
        DynamoDBTableClipboard(connectionID: id, connectionName: open.name, tables: ["orders", "products"]).write(to: pasteboard)
        let read = DynamoDBTableClipboard.read(from: pasteboard)
        check("dynamodb data clipboard: Copy Table puts the tables and their connection on the clipboard, and their names as text",
              read?.tables == ["orders", "products"] && read?.connectionID == id && pasteboard.string(forType: .string) == "orders\nproducts")
        pasteboard.releaseGlobally()
    }

    // MARK: Files

    /// Export Items… of a table to a file in DynamoDB JSON, plain JSON and CSV.
    private static func checkDynamoDBDataExports(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection, folder: URL) async {
        let expected = SampleDynamoDB.account.items(of: "orders").count
        var results: [String] = []
        for format in DynamoDBFileFormat.allCases {
            guard let state = DynamoDBExportSheet.show(connection: open, tables: ["orders"], over: controller.window) else {
                results.append("\(format): no sheet")
                continue
            }
            state.format = format
            if format == .plainJSON { state.layout = .array }
            let file = folder.appendingPathComponent("orders-\(format.rawValue).\(format.fileExtension)")
            let operation = state.start(to: .file(file))
            let report = await dynamoDBDataReport(operation)
            let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            let lines = text.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            let counted: Int = switch format {
            case .dynamoDBJSON: lines.filter { (try? DynamoDBItem(dynamoDBJSON: String($0))) != nil }.count
            case .plainJSON: ((try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [Any])?.count ?? -1
            case .csv: lines.count - 1
            }
            if report?.documents != expected || counted != expected {
                results.append("\(format): \(report?.documents ?? -1) reported, \(counted) read, \(dynamoDBDataFailure(operation))")
            }
            if format == .csv, !(lines.first?.hasPrefix("customerId,orderDate") ?? false) { results.append("CSV header: \(lines.first ?? "")") }
        }
        check("dynamodb data export: a table’s items export to a file in DynamoDB JSON, plain JSON and CSV (the keys first), each counted in Operations",
              results.isEmpty, results.joined(separator: "; "))
        await dynamoDBDataCloseSheets(controller)

        // A statement, and the preview.
        if let state = DynamoDBExportSheet.show(connection: open, tables: [], over: controller.window) {
            state.scope = .statement
            state.statement = "SELECT * FROM \"orders\" WHERE customerId = 'c-100'"
            state.refreshPreview(after: .zero)
            _ = await waitFor(5) { !state.isLoadingPreview && !state.preview.isEmpty }
            let file = folder.appendingPathComponent("c-100.json")
            let report = await dynamoDBDataReport(state.start(to: .file(file)))
            check("dynamodb data export: a SELECT exports what it reads, and the sheet previews its first items",
                  report?.documents == 2 && state.previewItems == 2, "\(report?.documents ?? -1) \(state.previewItems) \(state.preview.prefix(80))")
        }
        await dynamoDBDataCloseSheets(controller)

        // A table tab offers its Scan and the rows selected in it.
        let tab = controller.openItems(of: "orders", on: open)
        _ = await waitFor(10) { !tab.isRunning && !tab.rows.isEmpty }
        tab.selectedRowIDs = Array(tab.rows.prefix(2).map(\.id))
        controller.exportDocuments(nil)
        let shown = DynamoDBExportSheet.shown
        var offered = false
        if case .request(let request)? = shown?.tabSource, request.tableName == "orders", case .items(let items, "orders")? = shown?.selection {
            offered = items.count == 2 && shown?.scope == .selection
        }
        check("dynamodb data export: with a table tab in front, Export Items… offers the tab’s request and the rows selected in it, the selection chosen",
              offered, "\(String(describing: shown?.tabSource)) \(String(describing: shown?.scope)) rows \(tab.rows.count)")
        await dynamoDBDataCloseSheets(controller)
        controller.workspace.closeTabs { $0.model === tab }

        // A PartiQL console offers the SELECT at its cursor, and the export reads what it reads.
        let console = controller.openConsole(on: open, script: "SELECT * FROM \"customers\" WHERE customerId = 'c-100'")
        controller.exportDocuments(nil)
        if let state = DynamoDBExportSheet.shown, case .statement(let text)? = state.tabSource, state.scope == .tab {
            let file = folder.appendingPathComponent("console.json")
            let report = await dynamoDBDataReport(state.start(to: .file(file)))
            check("dynamodb data export: with a PartiQL console in front, Export Items… offers the SELECT at its cursor, and exports what it reads",
                  text.contains("c-100") && report?.documents == 1, "\(text) \(report?.documents ?? -1)")
        } else {
            check("dynamodb data export: with a PartiQL console in front, Export Items… offers the SELECT at its cursor, and exports what it reads",
                  false, "\(String(describing: DynamoDBExportSheet.shown?.tabSource)) \(String(describing: DynamoDBExportSheet.shown?.scope))")
        }
        await dynamoDBDataCloseSheets(controller)
        controller.workspace.closeTabs { $0.model === console }
    }

    /// Import Items… of a CSV file: the preview, the key's type, and the items written.
    private static func checkDynamoDBDataImport(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection, folder: URL) async {
        let file = folder.appendingPathComponent("more customers.csv")
        try? "customerId;name;visits\nc-200;Mochi;3\nc-201;Tofu;\n007;Bond;7\n".write(to: file, atomically: true, encoding: .utf8)
        let before = SampleDynamoDB.account.items(of: "customers").count
        guard let state = DynamoDBImportSheet.show(connection: open, table: "customers", file: file, over: controller.window) else {
            check("dynamodb data import: the Import Items sheet opens", false)
            return
        }
        _ = await waitFor(5) { state.table != nil && !state.isLoadingPreview && !state.preview.isEmpty }
        state.types["visits"] = .number
        state.refreshPreview(after: .zero)
        _ = await waitFor(5) { !state.isLoadingPreview && state.preview.contains("\"N\"") }
        check("dynamodb data import: a CSV file’s format and delimiter are found, and the preview shows its items typed, the key kept a string",
              state.format == .csv && state.foundDelimiter == ";" && state.columns == ["customerId", "name", "visits"]
                  && (state.preview.contains("\"S\" : \"007\"") || state.preview.contains("\"S\":\"007\"")),
              "\(state.format) \(state.foundDelimiter) \(state.columns) \(state.preview.prefix(160))")
        let report = await dynamoDBDataReport(state.start())
        let after = SampleDynamoDB.account.items(of: "customers")
        let bond = after.first { ($0["customerId"] as? [String: Any])?["S"] as? String == "007" }
        check("dynamodb data import: the items go in with BatchWriteItem, an empty cell left out and a number column a number",
              report?.documents == 3 && after.count == before + 3 && (bond?["visits"] as? [String: Any])?["N"] as? String == "7"
                  && after.first { ($0["customerId"] as? [String: Any])?["S"] as? String == "c-201" }?["visits"] == nil,
              "\(report?.documents ?? -1) \(after.count) vs \(before)")
        await dynamoDBDataCloseSheets(controller)
    }

    /// Duplicate Table… and Paste Tables…: a new table with the source's keys and indexes, and its items.
    private static func checkDynamoDBDataCopies(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        guard let state = DynamoDBCopySheet.duplicate("products", in: open, over: controller.window) else {
            check("dynamodb data copy: Duplicate Table… opens", false)
            return
        }
        let suggested = state.names["products"]
        state.names["products"] = "products"
        let intoItself = !state.check() && (state.problem ?? "").contains("can’t be copied into itself")
        state.names["products"] = "products-copy"
        check("dynamodb data copy: Duplicate Table… names the copy “products-copy”, and won’t copy a table into itself",
              suggested == "products-copy" && intoItself, state.problem ?? "")
        // The first batch leaves two writes unprocessed, as DynamoDB does under load: they're sent again.
        let batchesBefore = SampleDynamoDB.account.withState { state in
            state.areaState["items.batchLeftovers"] = "2"
            return state.sent.filter { $0.hasSuffix(".BatchWriteItem") }.count
        }
        let operation = state.start()
        let report = await dynamoDBDataReport(operation)
        let copied = SampleDynamoDB.account.withState { $0.tables["products-copy"] }
        let batches = SampleDynamoDB.account.withState { $0.sent.filter { $0.hasSuffix(".BatchWriteItem") }.count } - batchesBefore
        let keys = (copied?.description["KeySchema"] as? [[String: Any]])?.compactMap { $0["AttributeName"] as? String }
        check("dynamodb data copy: the copy makes the table with the source’s keys, waits until it’s ACTIVE, and copies every item, "
              + "sending unprocessed writes again",
              report?.documents == 3 && copied?.items.count == 3 && keys == ["sku"] && batches >= 2,
              "\(report?.documents ?? -1) items \(copied?.items.count ?? -1) batches \(batches) \(dynamoDBDataFailure(operation))")
        await dynamoDBDataCloseSheets(controller)

        let clipboard = DynamoDBTableClipboard(connectionID: open.id, connectionName: open.name, tables: ["events"])
        let pasted = controller.paste(clipboard, into: open)
        check("dynamodb data copy: Paste Tables… opens the copy into the connection pasted into", pasted?.title == "Paste Tables" && pasted?.tables == ["events"])
        pasted?.closer.close()
        await dynamoDBDataCloseSheets(controller)
        await open.listTables()
    }

    // MARK: Tasks

    /// An export saved as a task and run, a backup task, and the task editor.
    private static func checkDynamoDBDataTasks(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection, app: AppModel, folder: URL) async {
        guard let state = DynamoDBExportSheet.show(connection: open, tables: ["events"], over: controller.window) else { return }
        let task: DynamoDBExportTask
        do {
            task = try state.task(in: folder)
        } catch {
            check("dynamodb data tasks: an export becomes a task", false, OpenConnection.message(error))
            return
        }
        state.closer.close()
        await dynamoDBDataCloseSheets(controller)
        let definition = TaskDefinition(name: "Self-test DynamoDB export", job: .dynamoDBExport(task))
        app.tasks.save(definition)
        app.tasks.run(definition)
        _ = await waitFor(20) { app.tasks.library.lastRun(of: definition.id) != nil }
        let run = app.tasks.library.lastRun(of: definition.id)
        let written = (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.filter { $0.hasPrefix("events") } ?? []
        check("dynamodb data tasks: an export saved as a task runs on the window’s connection, writing its file, its items counted",
              run?.outcome == .succeeded && run?.documents == 5 && !written.isEmpty && app.tasks.unit(of: definition.job) == .dynamoDBItems,
              "\(String(describing: run?.outcome)) \(run?.documents ?? -1) \(written)")

        // A backup task, edited.
        let backup = TaskDefinition(name: "Self-test DynamoDB backup", job: .dynamoDBBackup(DynamoDBBackupTask(connectionID: open.id, tableNames: ["customers"])))
        app.tasks.save(backup)
        let editor = DynamoDBTaskEditorState(task: backup, model: app.tasks)
        editor?.keepsSome = true
        editor?.keepsLast = 3
        editor?.tables = "customers, events"
        let saved = editor?.save() ?? false
        var edited: DynamoDBBackupTask?
        if case .dynamoDBBackup(let job) = app.tasks.library[backup.id]?.job { edited = job }
        check("dynamodb data tasks: Edit… opens DynamoDB tasks, and changes a backup task’s tables and how many backups it keeps",
              DynamoDBTaskEditorState.isDynamoDB(backup.job) && saved && edited?.tableNames == ["customers", "events"] && edited?.keepsLast == 3,
              "\(String(describing: edited))")
        if let editor {
            editor.tables = ""
            check("dynamodb data tasks: the editor says what’s missing", editor.problems == ["Name the tables to back up."], "\(editor.problems)")
        }
        app.tasks.run(app.tasks.library[backup.id] ?? backup)
        _ = await waitFor(20) { app.tasks.library.lastRun(of: backup.id) != nil }
        let backupRun = app.tasks.library.lastRun(of: backup.id)
        check("dynamodb data tasks: a backup task backs up each table and waits until its backups are AVAILABLE",
              backupRun?.outcome == .succeeded && backupRun?.documents == 2, "\(String(describing: backupRun?.outcome)) \(backupRun?.details ?? "")")
        app.tasks.edit { $0.remove([definition.id, backup.id]) }
    }

    // MARK: Backups and restores

    /// A backup made in the Backups tab and restored with overrides; the checklist; point-in-time recovery turned off and
    /// on; a restore to a time in its window.
    private static func checkDynamoDBDataBackups(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        let tab = controller.openBackups(of: "orders", on: open)
        tab.waitIntervals = [.milliseconds(50)]
        tab.load()
        _ = await waitFor(5) { !tab.isLoading && tab.recovery != nil }
        check("dynamodb data backups: a table’s Backups tab shows its point-in-time recovery and its window",
              tab.recovery?.isEnabled == true && tab.recovery?.earliestRestorableDateTime != nil && tab.recoveryDays == 35,
              "\(String(describing: tab.recovery))")
        tab.backUp("orders", named: "bad name!")
        let refusedName = tab.problem ?? ""
        tab.backUp("orders", named: "orders-selftest")
        _ = await waitFor(10) { tab.activity == nil && tab.backups.contains { $0.backupName == "orders-selftest" && $0.isAvailable } }
        let made = tab.backups.first { $0.backupName == "orders-selftest" }
        check("dynamodb data backups: Back Up… makes an on-demand backup and waits until it’s AVAILABLE; a name DynamoDB won’t take is refused first",
              made?.isAvailable == true && tab.notice?.contains("AVAILABLE") == true && !refusedName.isEmpty, "\(String(describing: made)) \(refusedName)")
        guard let made else { return }
        tab.selection = [made.backupARN]
        tab.readDetails()
        _ = await waitFor(5) { tab.details?.backup.backupARN == made.backupARN }
        check("dynamodb data backups: a backup selected shows what DescribeBackup tells: its keys, indexes and items",
              tab.details?.itemCount == 6 && tab.details?.globalSecondaryIndexes.map(\.indexName) == ["status-index"], "\(String(describing: tab.details?.itemCount))")

        // Restore with overrides.
        guard let restore = DynamoDBRestoreSheet.show(connection: open, from: .backup(made), over: controller.window) else {
            check("dynamodb data restore: the Restore sheet opens", false)
            return
        }
        _ = await waitFor(5) { !restore.isReading && !restore.globalIndexes.isEmpty }
        let suggested = restore.targetName
        restore.billing = .provisioned
        restore.readUnits = 3
        restore.writeUnits = 2
        restore.keptLocalIndexes = []
        let overrides = restore.overrides
        check("dynamodb data restore: the sheet names the new table “orders-restored”, and a restore to provisioned capacity names each global index it keeps, with capacity",
              suggested == "orders-restored" && overrides.billingMode == "PROVISIONED"
                  && overrides.globalSecondaryIndexes?.map(\.indexName) == ["status-index"] && overrides.globalSecondaryIndexes?.first?.provisionedThroughput?.readCapacityUnits == 3
                  && overrides.localSecondaryIndexes?.isEmpty == true, "\(suggested) \(overrides)")
        restore.targetName = "orders"
        let taken = !restore.check() && (restore.problem ?? "").contains("already a table")
        restore.targetName = suggested
        DynamoDBRestoreChecklistSheet.shown = nil
        let operation = restore.start()
        let report = await dynamoDBDataReport(operation)
        let restored = SampleDynamoDB.account.withState { $0.tables["orders-restored"] }
        let billing = (restored?.description["BillingModeSummary"] as? [String: Any])?["BillingMode"] as? String
        let locals = restored?.description["LocalSecondaryIndexes"] as? [[String: Any]] ?? []
        check("dynamodb data restore: Restore makes the new table with the overrides, waits until it’s ACTIVE, and refuses a name that’s taken",
              report?.documents == 1 && restored?.items.count == 6 && billing == "PROVISIONED" && locals.isEmpty && taken
                  && report?.notes.first?.contains("ACTIVE") == true, "\(dynamoDBDataFailure(operation)) \(billing ?? "") \(locals.count)")

        // The checklist.
        _ = await waitFor(5) { DynamoDBRestoreChecklistSheet.shown != nil }
        if let checklist = DynamoDBRestoreChecklistSheet.shown {
            let recovery = checklist.checklist.entries.first { $0.setting == .pointInTimeRecovery }
            check("dynamodb data restore: once it’s ready, the checklist lists what a restore doesn’t carry, point-in-time recovery among what PuggleDB sets again",
                  checklist.table == "orders-restored" && checklist.checklist.entries.count == DynamoDBRestoreChecklist.Setting.allCases.count
                      && recovery?.canReapply == true && recovery?.needsAttention == true && checklist.chosen.contains(.pointInTimeRecovery),
                  "\(checklist.checklist.entries.map { "\($0.setting.rawValue)=\($0.source)" })")
            checklist.waitIntervals = [.milliseconds(50)]
            checklist.chosen = [.pointInTimeRecovery]
            await checklist.reapply()
            let enabled = SampleDynamoDB.account.withState { state in
                SampleDynamoDBData(state: state).recovery["orders-restored"]?["enabled"] as? Bool
            }
            check("dynamodb data restore: Set Again turns point-in-time recovery on for the restored table, and says it was set",
                  checklist.results[.pointInTimeRecovery] == .some(nil) && enabled == true && checklist.problem == nil,
                  "\(checklist.results) \(String(describing: enabled))")
            checklist.closer.close()
        } else {
            check("dynamodb data restore: the checklist opens once the table is ready", false, dynamoDBDataFailure(operation))
        }
        await dynamoDBDataCloseSheets(controller)

        // Point-in-time recovery off and on.
        tab.setRecovery(false)
        _ = await waitFor(5) { tab.activity == nil && tab.recovery?.isEnabled == false }
        let wasOff = tab.recovery?.isEnabled == false
        tab.recoveryDays = 7
        tab.setRecovery(true)
        _ = await waitFor(5) { tab.activity == nil && tab.recovery?.isEnabled == true }
        check("dynamodb data recovery: point-in-time recovery turns off, and on again with the recovery period chosen",
              wasOff && tab.recovery?.isEnabled == true && tab.recovery?.recoveryPeriodInDays == 7, "\(String(describing: tab.recovery))")

        // A restore to a time in the window.
        guard let recovery = tab.recovery, let pointInTime = DynamoDBRestoreSheet.show(connection: open, from: .pointInTime(table: "orders", recovery: recovery),
                                                                                       over: controller.window) else { return }
        _ = await waitFor(5) { !pointInTime.isReading }
        pointInTime.usesLatestTime = false
        pointInTime.time = Date.distantPast
        let outside = !pointInTime.check()
        pointInTime.time = recovery.latestRestorableDateTime ?? Date()
        let name = pointInTime.targetName
        let pitrReport = await dynamoDBDataReport(pointInTime.start())
        let made2 = SampleDynamoDB.account.withState { $0.tables[name] }
        check("dynamodb data recovery: Restore to a Point in Time… restores the table as it was at a time in its window, into “orders-restored-2”, and refuses a time outside it",
              outside && name == "orders-restored-2" && pitrReport?.documents == 1 && made2?.items.count == 6, "\(name) \(String(describing: pitrReport))")
        await dynamoDBDataCloseSheets(controller)
        DynamoDBRestoreChecklistSheet.shown?.closer.close()
        await dynamoDBDataCloseSheets(controller)
    }

    // MARK: Amazon S3

    /// An export to Amazon S3, the Exports and Imports tab, the manifest and its records, and an import of the export.
    private static func checkDynamoDBDataS3(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        // A table without point-in-time recovery can't be exported.
        if let refused = DynamoDBS3ExportSheet.show(connection: open, table: "customers", over: controller.window) {
            _ = await waitFor(5) { refused.recovery != nil }
            refused.destination = "s3://\(SampleDynamoDB.exportBucket)/selftest"
            check("dynamodb data s3: Export to Amazon S3… says a table needs point-in-time recovery",
                  !refused.check() && (refused.problem ?? "").contains("Point-in-time recovery is off"), refused.problem ?? "")
            refused.closer.close()
        }
        await dynamoDBDataCloseSheets(controller)

        guard let state = DynamoDBS3ExportSheet.show(connection: open, table: "orders", over: controller.window) else { return }
        _ = await waitFor(5) { state.recovery != nil }
        state.destination = "selftest bucket"
        let badBucket = !state.check()
        state.destination = "s3://\(SampleDynamoDB.exportBucket)/selftest"
        let operation = state.start()
        let report = await dynamoDBDataReport(operation)
        check("dynamodb data s3: Export to Amazon S3… exports the table and waits until DynamoDB says COMPLETED, counting its items; a bucket Amazon S3 won’t name is refused",
              report?.documents == 6 && badBucket && report?.notes.first?.contains("manifest-summary.json") == true,
              "\(dynamoDBDataFailure(operation)) \(report?.notes ?? [])")
        await dynamoDBDataCloseSheets(controller)

        // The Exports and Imports tab, and the manifest.
        let tab = controller.openExportsAndImports(of: nil, on: open)
        tab.load()
        _ = await waitFor(5) { !tab.isLoading && !tab.exports.isEmpty }
        tab.selectedExport = tab.exports.first?.exportARN
        tab.readDetails()
        _ = await waitFor(5) { tab.selectedExportDetails?.exportStatus == "COMPLETED" }
        let export = tab.selectedExportDetails
        check("dynamodb data s3: the Exports and Imports tab lists the export, and shows where it went and what it holds",
              tab.exports.count == 1 && export?.tableName == "orders" && export?.itemCount == 6 && export?.s3Bucket == SampleDynamoDB.exportBucket,
              "\(tab.exports.count) \(String(describing: export))")
        DynamoDBManifestSheet.shown = nil
        tab.showManifest()
        if let manifest = DynamoDBManifestSheet.shown {
            _ = await waitFor(10) { manifest.manifest != nil && !manifest.isReadingFile && !manifest.recordsText.isEmpty }
            let lines = manifest.recordsText.split(separator: "\n")
            check("dynamodb data s3: Show Manifest… reads the export’s manifests from Amazon S3, and the first records of a data file",
                  manifest.manifest?.itemCount == 6 && manifest.manifest?.files.isEmpty == false && !lines.isEmpty
                      && lines.allSatisfy { (try? DynamoDBItem(dynamoDBJSON: String($0))) != nil },
                  "\(manifest.problem ?? "") \(manifest.recordsNote ?? "") \(manifest.recordsText.prefix(120))")
            manifest.closer.close()
        } else {
            check("dynamodb data s3: Show Manifest… opens", false)
        }
        await dynamoDBDataCloseSheets(controller)

        // The export imported into a new table.
        DynamoDBS3ImportSheet.shown = nil
        tab.importSelectedExport()
        guard let importing = DynamoDBS3ImportSheet.shown else {
            check("dynamodb data s3: Import This Export… opens", false)
            return
        }
        _ = await waitFor(5) { importing.likeDescription != nil }
        await importing.listObjects()
        check("dynamodb data s3: Import This Export… reads the export’s data folder in DynamoDB JSON, GZIP-compressed, into a table like the one exported, and lists what’s there",
              importing.source.hasSuffix("/data/") && importing.compression == "GZIP" && importing.likeTable == "orders"
                  && importing.tableName == "orders-imported" && importing.objects?.isEmpty == false,
              "\(importing.source) \(importing.listProblem ?? "") \(importing.objects?.count ?? -1)")
        let imported = await dynamoDBDataReport(importing.start())
        let table = SampleDynamoDB.account.withState { $0.tables["orders-imported"] }
        check("dynamodb data s3: the import makes the table, waits until it’s ACTIVE, and counts what it imported",
              imported?.documents == 6 && table?.items.count == 6, "\(String(describing: imported))")
        await dynamoDBDataCloseSheets(controller)
        tab.kind = .imports
        tab.load()
        _ = await waitFor(5) { !tab.isLoading && !tab.imports.isEmpty }
        check("dynamodb data s3: the tab lists the import", tab.imports.first?.tableName == "orders-imported" && tab.imports.first?.importStatus == "COMPLETED",
              "\(tab.imports.map(\.importStatus))")
    }

    // MARK: Read-only

    /// A read-only connection: Back Up Table…, Import Items…, Export to and Import from Amazon S3… and Duplicate Table…
    /// are off, the Backups tab makes no backup and leaves point-in-time recovery as it is, the sheets that write don't open,
    /// the task editor won't save a backup task or a PartiQL task that makes changes, and nothing that writes is sent.
    private static func checkDynamoDBDataReadOnly(_ controller: DynamoDBWindowController, app: AppModel) async {
        typealias D = DynamoDBWindowController
        let saved = SampleDynamoDB.connection("Self-Test DynamoDB Data Read-Only", readOnly: true)
        try? await app.library.save(saved, secrets: SampleDynamoDB.secrets)
        let open = controller.workspace.connect(saved, using: SampleDynamoDB.connector)
        defer { controller.workspace.closeTabs { ($0.model as? DynamoDBBackupsTabModel)?.connection === open } }
        guard await waitFor(10, { open.session != nil && open.tables != nil }) else {
            check("dynamodb data read-only: the read-only connection lists its tables", false, "\(open.state)")
            controller.workspace.disconnect(saved.id)
            await app.library.delete([saved.id])
            return
        }
        controller.workspace.treeSelection = .table(open.id, table: "orders")
        let off = [#selector(D.importDocuments(_:)), #selector(D.backUpDynamoDBTable(_:)), #selector(D.importDynamoDBTableFromS3(_:)),
                   #selector(D.exportDynamoDBTableToS3(_:)), #selector(D.duplicateCollection(_:))].filter { controller.canPerform($0) }
        let on = [#selector(D.exportDocuments(_:)), #selector(D.showDynamoDBBackups(_:)), #selector(D.showDynamoDBPointInTimeRecovery(_:)),
                  #selector(D.showDynamoDBExportsAndImports(_:))].filter { controller.canPerform($0) }
        check("dynamodb data read-only: Back Up Table…, Import Items…, Export to and Import from Amazon S3… and Duplicate Table… are off; Export Items…, Backups, Point-in-Time Recovery… and Exports and Imports stay on",
              off.isEmpty && on.count == 4, "left on: \(off); \(on.count) of 4 on")

        let tab = controller.openBackups(of: "orders", on: open)
        _ = await waitFor(10) { !tab.isLoading && tab.recovery != nil }
        SampleDynamoDB.account.clearSent()
        tab.backUp("orders", named: "self-test-read-only")
        let backUpRefused = tab.problem == "“\(open.name)” is read-only: PuggleDB makes no backups on it." && tab.activity == nil
        let wasOn = tab.recovery?.isEnabled
        tab.setRecovery(!(wasOn ?? true))
        let recoveryRefused = tab.problem == "“\(open.name)” is read-only." && tab.activity == nil
        let importSheet = DynamoDBImportSheet.show(connection: open, table: "orders", over: controller.window)
        await dynamoDBDataCloseSheets(controller)
        let s3Sheet = DynamoDBS3ImportSheet.show(connection: open, over: controller.window)
        await dynamoDBDataCloseSheets(controller)
        let s3ExportSheet = DynamoDBS3ExportSheet.show(connection: open, table: "orders", over: controller.window)
        await dynamoDBDataCloseSheets(controller)
        var restoreSheet: DynamoDBRestoreState?
        if let recovery = tab.recovery {
            restoreSheet = DynamoDBRestoreSheet.show(connection: open, from: .pointInTime(table: "orders", recovery: recovery), over: controller.window)
            await dynamoDBDataCloseSheets(controller)
        }
        check("dynamodb data read-only: the Backups tab makes no backup and leaves point-in-time recovery as it is, and the import, Amazon S3 export and import, and restore sheets don’t open",
              backUpRefused && recoveryRefused && tab.recovery?.isEnabled == wasOn && importSheet == nil && s3Sheet == nil && s3ExportSheet == nil
                  && restoreSheet == nil,
              "\(tab.problem ?? "no problem") \(importSheet != nil) \(s3Sheet != nil) \(s3ExportSheet != nil) \(restoreSheet != nil)")

        let backupTask = TaskDefinition(name: "Self-test read-only backup", job: .dynamoDBBackup(DynamoDBBackupTask(connectionID: saved.id, tableNames: ["orders"])))
        let partiQLTask = TaskDefinition(name: "Self-test read-only PartiQL",
                                         job: .dynamoDBPartiQL(DynamoDBPartiQLTask(connectionID: saved.id, statements: "DELETE FROM \"orders\" WHERE orderId = 'o-1'",
                                                                                   allowsChanges: true)))
        let backupProblems = DynamoDBTaskEditorState(task: backupTask, model: app.tasks)?.problems ?? []
        let partiQLEditor = DynamoDBTaskEditorState(task: partiQLTask, model: app.tasks)
        let partiQLProblems = partiQLEditor?.problems ?? []
        partiQLEditor?.allowsChanges = false
        check("dynamodb data read-only: the task editor won’t save a backup task, or a PartiQL task that makes changes, on a read-only connection",
              backupProblems.contains("The connection is read-only.") && partiQLProblems.contains { $0.contains("read-only") }
                  && partiQLEditor?.problems.isEmpty == true,
              "\(backupProblems) \(partiQLProblems) \(partiQLEditor?.problems ?? [])")

        try? await Task.sleep(for: .milliseconds(300))
        let reads = ["Describe", "List", "Get", "Query", "Scan"]
        let writes = SampleDynamoDB.account.sent.filter { target in
            let operation = target.split(separator: ".").last.map(String.init) ?? target
            return !reads.contains(where: operation.hasPrefix)
        }
        check("dynamodb data read-only: nothing that writes is sent", writes.isEmpty, writes.joined(separator: ", "))
        controller.workspace.disconnect(saved.id)
        await app.library.delete([saved.id])
    }
}
#endif
