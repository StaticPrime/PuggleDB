#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI

/// The Transfer area's self-test checks: `checkSQLServerTransfer` against a real server (the SQL Server self-test, see
/// SelfTest+SQLServer.swift) and `checkSQLServerTransferOnSample` against the made-up `SampleSQLServer` (the main self-test,
/// from `checkSQLServerShell`). Check names start with "sqlserver transfer: ". Each leaves the window as it found it: its
/// tabs closed, the explorer's selection back on the connection, and on a real server nothing left but what it found
/// (objects it makes are named `puggledb_t_…`).
extension SelfTest {
    static func checkSQLServerTransfer(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        await SQLServerTransferLiveChecks(app: app, controller: controller, connection: connection).run()
    }

    static func checkSQLServerTransferOnSample(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        await SQLServerTransferSampleChecks(app: app, controller: controller, connection: connection).run()
    }

    /// Waits for an operation to end, and says how it ended.
    static func finishTransfer(_ operation: OperationsModel.Operation?, seconds: Double = 60) async -> TransferReport? {
        guard let operation else { return nil }
        _ = await waitFor(seconds) { !operation.isRunning }
        return operation.report
    }

    /// Ends whatever sheets are on a window, and waits for them to go.
    static func endTransferSheets(on window: NSWindow) async {
        var tries = 0
        while let sheet = window.attachedSheet, tries < 10 {
            window.endSheet(sheet)
            _ = await waitFor(2) { window.attachedSheet !== sheet }
            tries += 1
        }
    }

    /// The title of the sheet on a window, once one is there.
    static func transferSheetTitle(on window: NSWindow) async -> String? {
        _ = await waitFor(3) { window.attachedSheet != nil }
        return window.attachedSheet?.title
    }
}

/// The main self-test's checks of the transfer area, against the made-up server: the commands for what's selected, each
/// sheet's set-up and its checks, exports of rows and dumps and scripts written to files, the tasks each sheet saves and
/// their editors, and drag and drop. (What needs SQL written by the dialect runs against a real server, in
/// `SQLServerTransferLiveChecks`.)
@MainActor
private struct SQLServerTransferSampleChecks {
    let app: AppModel
    let controller: SQLServerWindowController
    let connection: RelationalOpenConnection

    private var workspace: RelationalWorkspaceModel { controller.workspace }
    private let customers = RelationalObjectRef(database: "pugshop", schema: "dbo", name: "Customers")
    private let orders = RelationalObjectRef(database: "pugshop", schema: "dbo", name: "Orders")
    private let products = RelationalObjectRef(database: "pugshop", schema: "dbo", name: "Products")

    init(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) {
        self.app = app
        self.controller = controller
        self.connection = connection
    }

    private func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
        SelfTest.check("sqlserver transfer: " + name, condition, detail())
    }

    private func enabled(_ action: Selector) -> Bool {
        guard let window = controller.window else { return false }
        return SelfTest.isEnabled(action, in: window)
    }

    /// The explorer's nodes the checks select: the pugshop database, its Tables folder and two tables, and a column.
    private struct Nodes {
        var database: RelationalExplorerNode
        var tables: RelationalExplorerNode
        var customers: RelationalExplorerNode
        var orders: RelationalExplorerNode
        var column: RelationalExplorerNode?
        var schema: RelationalExplorerNode?
    }

    private func loadNodes() async -> Nodes? {
        await connection.loadExplorerRoots()
        guard let databases = connection.explorerRoots?.first(where: { $0.kind == "databases" }) else { return nil }
        await connection.loadChildren(of: databases)
        guard let pugshop = connection.explorerChildren[databases.id]?.first(where: { $0.title == "pugshop" }) else { return nil }
        await connection.loadChildren(of: pugshop)
        guard let tables = connection.explorerChildren[pugshop.id]?.first(where: { $0.kind == "tables" }) else { return nil }
        await connection.loadChildren(of: tables)
        let listed = connection.explorerChildren[tables.id] ?? []
        guard let customersNode = listed.first(where: { $0.object == customers }), let ordersNode = listed.first(where: { $0.object == orders }) else { return nil }
        await connection.loadChildren(of: customersNode)
        var column: RelationalExplorerNode?
        if let columns = connection.explorerChildren[customersNode.id]?.first(where: { $0.kind == "columns" }) {
            await connection.loadChildren(of: columns)
            column = connection.explorerChildren[columns.id]?.first
        }
        var schema: RelationalExplorerNode?
        if let security = connection.explorerChildren[pugshop.id]?.first(where: { $0.kind == "databaseSecurity" }) {
            await connection.loadChildren(of: security)
            if let schemas = connection.explorerChildren[security.id]?.first(where: { $0.kind == "schemas" }) {
                await connection.loadChildren(of: schemas)
                schema = connection.explorerChildren[schemas.id]?.first { $0.title == "sales" }
            }
        }
        return Nodes(database: pugshop, tables: tables, customers: customersNode, orders: ordersNode, column: column, schema: schema)
    }

    func run() async {
        guard let window = controller.window else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB transfer self-test \(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        workspace.closeTabs { _ in true }
        await SelfTest.endTransferSheets(on: window)
        guard let nodes = await loadNodes() else {
            check("the sample's explorer has pugshop's tables to transfer", false)
            return
        }
        let readOnly = SampleSQLServer.connection("Self-Test Transfer Read-Only", color: .graphite, isReadOnly: true)
        try? await app.library.save(readOnly, secrets: ConnectionSecrets())
        let readOnlyOpen = workspace.connect(readOnly)
        _ = await SelfTest.waitFor(20) { readOnlyOpen.session != nil && readOnlyOpen.databases != nil }

        await checkCommands(nodes, readOnly: readOnlyOpen)
        await checkExport(window: window, folder: folder)
        await checkImport(window: window, folder: folder, readOnly: readOnlyOpen)
        await checkCopyAndPaste(window: window, nodes: nodes, readOnly: readOnlyOpen)
        await checkDump(window: window, folder: folder)
        await checkGenerateScripts(window: window, folder: folder)
        await checkRunScript(window: window, folder: folder, readOnly: readOnlyOpen)
        await checkTaskEditors(folder: folder, readOnly: readOnlyOpen)
        await checkDragAndDrop(window: window, nodes: nodes, folder: folder, readOnly: readOnlyOpen)

        await SelfTest.endTransferSheets(on: window)
        workspace.closeTabs { _ in true }
        workspace.disconnect(readOnly.id)
        await app.library.delete([readOnly.id])
        workspace.treeSelections = []
        workspace.treeSelection = .connection(connection.id)
    }

    // MARK: Commands

    private func checkCommands(_ nodes: Nodes, readOnly: RelationalOpenConnection) async {
        typealias Q = RelationalWindowController
        let identifiers = controller.toolbarButtons.map(\.identifier.rawValue)
        check("the toolbar has Import and Export, the area's commands", identifiers.contains("Import") && identifiers.contains("Export")
              && controller.toolbarButtons.contains { $0.action == #selector(Q.exportDocuments(_:)) })

        workspace.treeSelections = []
        workspace.treeSelection = .connection(connection.id)
        check("with the connection selected, Import, Run SQL File, Dump and Generate Scripts work on its own database",
              enabled(#selector(Q.importDocuments(_:))) && enabled(#selector(Q.restoreSQLFile(_:))) && enabled(#selector(Q.dumpToSQLFile(_:)))
                  && enabled(#selector(Q.generateScripts(_:))) && controller.importPlace?.database == "pugshop" && controller.dumpPlace?.items == .database("pugshop"))
        check("…but there are no rows to export or tables to copy", !enabled(#selector(Q.exportDocuments(_:))) && !enabled(#selector(Q.copyTables(_:))))

        workspace.treeSelection = .node(connection.id, nodes.customers)
        check("with a table selected, every transfer command works on it",
              enabled(#selector(Q.exportDocuments(_:))) && enabled(#selector(Q.importDocuments(_:))) && enabled(#selector(Q.copyTables(_:)))
                  && enabled(#selector(Q.dumpToSQLFile(_:))) && enabled(#selector(Q.generateScripts(_:))) && enabled(#selector(Q.restoreSQLFile(_:))))
        check("Import goes into the table selected", controller.importPlace?.table == "Customers" && controller.importPlace?.schema == "dbo",
              "\(String(describing: controller.importPlace?.table))")
        check("Generate Scripts starts with the table ticked", controller.generateScriptsPlace?.chosen == [.object(customers, .table)]
              && controller.generateScriptsPlace?.database == "pugshop")

        workspace.treeSelection = .node(connection.id, nodes.tables)
        let folder = controller.selectedTransferItems
        check("a Tables folder holds its database's tables", folder?.items == .folder(database: "pugshop", schema: nil, kinds: RelationalTransferItems.tableKinds)
              && folder.flatMap { $0.items.listed(for: $0.node, on: connection) }?.contains(customers) == true)
        check("…which Export, Copy Table and Dump take", enabled(#selector(Q.exportDocuments(_:))) && enabled(#selector(Q.copyTables(_:)))
              && enabled(#selector(Q.dumpToSQLFile(_:))))

        workspace.treeSelection = .node(connection.id, nodes.database)
        check("a database's tables can be exported and dumped, not copied", enabled(#selector(Q.exportDocuments(_:))) && !enabled(#selector(Q.copyTables(_:)))
              && controller.dumpPlace?.items == .database("pugshop"))
        if let column = nodes.column {
            workspace.treeSelection = .node(connection.id, column)
            check("a column holds nothing to export or copy", !enabled(#selector(Q.exportDocuments(_:))) && !enabled(#selector(Q.copyTables(_:))))
        }
        if let schema = nodes.schema {
            workspace.treeSelection = .node(connection.id, schema)
            check("a schema holds its tables", controller.selectedTransferItems?.items == .schema(database: "pugshop", name: "sales"))
        }

        workspace.treeSelection = .node(connection.id, nodes.customers)
        workspace.treeSelections = [.node(connection.id, nodes.customers), .node(connection.id, nodes.orders)]
        let item = NSMenuItem(title: "Copy Table", action: #selector(Q.copyTables(_:)), keyEquivalent: "")
        controller.updateTransferItem(item)
        check("several tables selected are taken together", controller.selectedTransferItems?.items == .objects([customers, orders])
              && item.title == "Copy 2 Tables", item.title)
        workspace.treeSelections = []

        workspace.treeSelection = .connection(readOnly.id)
        check("a read-only connection's rows export, but nothing is imported or run on it",
              !enabled(#selector(Q.importDocuments(_:))) && !enabled(#selector(Q.restoreSQLFile(_:))) && enabled(#selector(Q.dumpToSQLFile(_:)))
                  && enabled(#selector(Q.generateScripts(_:))))
        let clipboard = RelationalTableClipboard(connection: connection, tables: [customers])
        check("…and nothing is pasted into it", controller.pastePlace(for: clipboard, onto: .connection(readOnly.id)) == nil
              && controller.pastePlace(for: clipboard, onto: .node(connection.id, nodes.database))?.database == "pugshop")
        check("tables paste between SQL Server and Azure SQL Database connections, not into other kinds",
              clipboard.pastes(into: .azureSQL) && clipboard.pastes(into: .sqlServer) && !clipboard.pastes(into: .postgreSQL))

        // A table tab in front offers its rows, as its filter gives them.
        workspace.treeSelection = nil
        let table = workspace.openTable(customers, in: connection)
        check("a table tab in front exports every row of its table", controller.tabExportChoices?.choices.map(\.title) == ["Every row of Customers"]
              && controller.tabExportChoices?.choices.first?.source == .object(customers, nil))
        table.whereClause = "City = N'Austin'"
        let filtered = controller.tabExportChoices?.choices.first?.source
        check("…or with a filter, the rows it gives first, then every row", controller.tabExportChoices?.choices.count == 2
              && filtered == .object(customers, RelationalTableQuery(object: customers, whereClause: "City = N'Austin'")))
        check("Import into a table tab in front goes into its table", controller.importPlace?.table == "Customers")
        workspace.closeTabs { _ in true }
        workspace.treeSelection = .connection(connection.id)
    }

    // MARK: Export

    /// Customers' sample rows as a result's columns and rows.
    private var customerRows: (columns: [RelationalColumn], rows: [RelationalRow]) {
        let columns = ["CustomerID": "int", "Name": "nvarchar(100)", "Email": "nvarchar(254)", "City": "nvarchar(60)"]
        let ordered = ["CustomerID", "Name", "Email", "City"]
        let rows: [RelationalRow] = [["1", "Ann Lee", "ann@pugshop.example", "Portland"], ["2", "Sam Ortiz", "sam@pugshop.example", "Austin"],
                                     ["3", "Mei Chen", nil, "Seattle"]]
        return (ordered.map { RelationalColumn(name: $0, type: RelationalColumnType(name: columns[$0] ?? "", category: $0 == "CustomerID" ? .integer : .text)) }, rows)
    }

    private func checkExport(window: NSWindow, folder: URL) async {
        let (columns, rows) = customerRows
        guard let export = RelationalExportSheet.show(source: .rows(columns: columns, rows: rows, name: "Customers"), connection: connection, over: window) else {
            check("the Export sheet opens", false)
            return
        }
        check("the Export sheet opens as a sheet on the window", await SelfTest.transferSheetTitle(on: window) == "Export")
        check("it says what it exports", export.choice.title == "The 3 selected rows" && export.name == "Customers")
        _ = await SelfTest.waitFor(5) { !export.isLoadingPreview && !export.previewColumns.isEmpty }
        check("its preview is the export's CSV", export.preview.hasPrefix("CustomerID,Name,Email,City\n1,Ann Lee,ann@pugshop.example,Portland\n"),
              String(export.preview.prefix(80)))
        export.format = .json
        check("…or JSON, numbers as numbers and NULL as null", export.preview.hasPrefix("[") && export.preview.contains("\"CustomerID\": 1")
              && export.preview.contains("\"Email\": null"), String(export.preview.prefix(120)))
        export.format = .jsonLines
        check("…or JSON Lines, an object a line", export.preview.split(separator: "\n").count == 3 && export.preview.hasPrefix("{\"CustomerID\":1"),
              String(export.preview.prefix(80)))
        export.format = .tsv
        check("…or TSV", export.preview.hasPrefix("CustomerID\tName\tEmail\tCity\n"))
        export.format = .csv
        check("rows at hand can't be saved as a task (a task can't read them again)", !export.canSaveAsTask)
        check("the columns of rows at hand can be chosen for CSV", export.choosesColumns && export.columns.map(\.name) == ["CustomerID", "Name", "Email", "City"])
        if let email = export.columns.firstIndex(where: { $0.name == "Email" }) { export.columns[email].isIncluded = false }
        check("columns left out leave the preview", !export.preview.contains("Email") && export.preview.hasPrefix("CustomerID,Name,City\n"),
              String(export.preview.prefix(60)))
        export.nullStyle = .text
        let file = folder.appendingPathComponent("customers.csv")
        let report = await SelfTest.finishTransfer(export.start(to: .file(file)))
        let written = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check("the export runs in Operations and writes the file as previewed",
              report?.documents == 3 && written == "CustomerID,Name,City\n1,Ann Lee,Portland\n2,Sam Ortiz,Austin\n3,Mei Chen,Seattle\n", written)
        check("starting the export closes the sheet", await SelfTest.waitFor(3) { window.attachedSheet == nil })

        // Several choices: the sheet switches between them.
        let selected: RelationalExportSource = .rows(columns: columns, rows: Array(rows.prefix(1)), name: "Customers")
        guard let choosing = RelationalExportSheet.show([RelationalExportChoice("All three", .rows(columns: columns, rows: rows, name: "Customers")),
                                                         RelationalExportChoice(RelationalExportSheet.title(for: selected), selected)],
                                                        name: "Customers", connection: connection, over: window) else { return }
        _ = await SelfTest.waitFor(5) { !choosing.isLoadingPreview && !choosing.previewRows.isEmpty }
        check("with choices, the first is chosen", choosing.previewRows.count == 3 && choosing.choices[1].title == "The selected row")
        choosing.choiceID = choosing.choices[1].id
        choosing.sourceChanged()
        check("…and choosing another reads its rows", await SelfTest.waitFor(5) { !choosing.isLoadingPreview && choosing.previewRows.count == 1 })
        choosing.destination = .clipboard
        check("one source can go to the clipboard", choosing.canUseClipboard && !choosing.canSaveAsTask)
        choosing.closer.close()
        await SelfTest.endTransferSheets(on: window)

        // A tab that offers its rows (as consoles and tables will) is what Export… exports.
        let offer = workspace.openTool("selftest.transfer", in: connection) { SelfTestTransferOffer(connection: connection, columns: columns, rows: rows) }
        workspace.treeSelection = nil
        check("a tab that offers rows is what Export exports", controller.tabExportChoices?.name == "pets"
              && controller.tabExportChoices?.choices.count == 2 && controller.canExport)
        controller.exportDocuments(nil)
        check("…in the Export sheet, with its choices", await SelfTest.transferSheetTitle(on: window) == "Export")
        await SelfTest.endTransferSheets(on: window)
        workspace.closeTabs { $0.model === offer }
        workspace.treeSelection = .connection(connection.id)
    }

    // MARK: Import

    private func checkImport(window: NSWindow, folder: URL, readOnly: RelationalOpenConnection) async {
        let file = folder.appendingPathComponent("New Toys.csv")
        try? Data("Name,Price,InStock\nChew Toy,4.50,true\nBall,2.25,false\nRope,7.00,true\n".utf8).write(to: file)
        guard let importing = RelationalImportSheet.show(connection: connection, database: "pugshop", schema: "dbo", table: "Products", file: file,
                                                         over: window) else {
            check("the Import sheet opens", false)
            return
        }
        check("the Import sheet reads the file's columns, guesses their types and shows its first rows",
              await SelfTest.waitFor(10) { !importing.isReading && importing.columns.count == 3 && importing.rows.count == 3 }
                  && importing.columns.map(\.name) == ["Name", "Price", "InStock"] && importing.columns.allSatisfy { !$0.guessedType.isEmpty },
              importing.problem ?? importing.columns.map { "\($0.name) \($0.guessedType)" }.joined(separator: ", "))
        check("…and finds the comma it's delimited by", importing.foundDelimiter == ",")
        check("a table that's there takes the rows, each column matched to the table's by name",
              await SelfTest.waitFor(5) { !importing.tableColumns.isEmpty } && !importing.isNewTable
                  && importing.columns.map(\.mapping) == ["Name", "Price", "InStock"] && importing.setupProblem == nil,
              importing.columns.map { $0.mapping ?? "nil" }.joined(separator: ", "))
        check("SQL Server's rows go in by its bulk load unless asked otherwise", importing.method == .bulkLoad && importing.hasBulkLoad)
        importing.columns[1].mapping = "Name"
        check("two columns into one of the table's is refused", importing.setupProblem == "Two of the file’s columns go into the same column of the table.")
        importing.matchColumns()
        importing.table = "NewToys"
        check("a table that isn't there is made from the file's columns", importing.isNewTable && importing.setupProblem == nil
              && importing.createColumns.map(\.name) == ["Name", "Price", "InStock"])
        importing.columns[2].newName = "name"
        check("two of a new table's columns can't share a name", importing.setupProblem == "Two columns of the new table have the same name.")
        importing.columns[2].newName = "InStock"
        importing.columns[0].type = "nvarchar(100)"
        let job = try? importing.taskJob()
        if case .relationalImport(let task)? = job {
            check("an import saves as a task: its file, format, new table and columns", task.target == RelationalObjectRef(database: "pugshop", schema: "dbo", name: "NewToys")
                  && task.createsTable && task.createColumns.first == RelationalImportTask.Column(name: "Name", type: "nvarchar(100)") && task.method == .bulkLoad
                  && task.source.name == "New Toys.csv")
        } else {
            check("an import saves as a task: its file, format, new table and columns", false)
        }
        importing.closer.close()
        await SelfTest.endTransferSheets(on: window)

        // Names that differ only in case still match; columns the server fills in take nothing.
        let people = folder.appendingPathComponent("people.csv")
        try? Data("name,EMAIL,city\nAda,ada@pugshop.example,Lyon\n".utf8).write(to: people)
        if let matching = RelationalImportSheet.show(connection: connection, database: "pugshop", schema: "dbo", table: "Customers", file: people, over: window) {
            _ = await SelfTest.waitFor(10) { !matching.isReading && !matching.columns.isEmpty && !matching.tableColumns.isEmpty }
            check("columns match in any case, and a row version column takes no values",
                  matching.columns.map(\.mapping) == ["Name", "Email", "City"] && !matching.writableColumns.contains { $0.name == "RowVersion" },
                  matching.columns.map { $0.mapping ?? "nil" }.joined(separator: ", "))
            matching.closer.close()
            await SelfTest.endTransferSheets(on: window)
        }

        // JSON, and a SQL file, which is run rather than imported.
        let json = folder.appendingPathComponent("toys.json")
        try? Data(#"[{"name": "Ball", "price": 2.25, "tags": ["red"]}, {"name": "Rope", "price": 7, "color": "blue"}]"#.utf8).write(to: json)
        if let reading = RelationalImportSheet.show(connection: connection, database: "pugshop", schema: "dbo", table: nil, file: json, over: window) {
            _ = await SelfTest.waitFor(10) { !reading.isReading && !reading.columns.isEmpty }
            check("a JSON file's columns are its objects' keys, in the order first found", reading.kind == .json
                  && reading.columns.map(\.name) == ["name", "price", "tags", "color"] && reading.table == "toys", reading.columns.map(\.name).joined(separator: ", "))
            let script = folder.appendingPathComponent("setup.sql")
            try? Data("SELECT 1;\nGO\n".utf8).write(to: script)
            reading.open(script)
            check("a SQL file chosen in Import is run instead, in Run SQL File", await SelfTest.waitFor(5) { window.attachedSheet?.title == "Run SQL File" },
                  window.attachedSheet?.title ?? "no sheet")
            await SelfTest.endTransferSheets(on: window)
        }

        if let refused = RelationalImportSheet.show(connection: readOnly, database: "pugshop", schema: "dbo", table: "Products", file: file, over: window) {
            _ = await SelfTest.waitFor(10) { !refused.isReading && !refused.columns.isEmpty }
            check("a read-only connection's import says why it can't run", refused.setupProblem == RelationalTransferText.readOnly(readOnly) && !refused.canImport,
                  refused.setupProblem ?? "")
            refused.closer.close()
            await SelfTest.endTransferSheets(on: window)
        }
    }

    // MARK: Copy and paste

    private func checkCopyAndPaste(window: NSWindow, nodes: Nodes, readOnly: RelationalOpenConnection) async {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("PuggleDB self-test \(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let clipboard = RelationalTableClipboard(connection: connection, tables: [customers, orders])
        clipboard.write(to: pasteboard)
        check("copied tables go on the pasteboard, as tables and as their names", RelationalTableClipboard.read(from: pasteboard) == clipboard
              && pasteboard.string(forType: .string) == "dbo.Customers\ndbo.Orders" && clipboard.kind == "sqlserver")
        controller.copyTables(.folder(database: "pugshop", schema: nil, kinds: RelationalTransferItems.tableKinds), node: nodes.tables, on: connection, to: pasteboard)
        let folder = RelationalTableClipboard.read(from: pasteboard)?.tables ?? []
        check("Copy Table on a Tables folder copies the tables listed in it", folder.contains(customers) && folder.contains(products) && folder.count >= 5,
              folder.map(\.name).joined(separator: ", "))

        guard let paste = RelationalPasteTablesSheet.show(clipboard, into: connection, database: "analytics", schema: "dbo", over: window) else {
            check("the Paste Tables sheet opens", false)
            return
        }
        check("the Paste Tables sheet opens on the window", await SelfTest.transferSheetTitle(on: window) == "Paste Tables")
        _ = await SelfTest.waitFor(5) { !paste.schemaNames.isEmpty }
        check("tables pasted into another database keep their names", paste.rows.map(\.name) == ["Customers", "Orders"] && paste.setupProblem == nil
              && !paste.makesSchema && paste.title == "Paste 2 tables from Self-Test SQL Server")
        check("SQL Server copies bulk-load and keep identity values unless asked otherwise", paste.usesBulkLoad && paste.keepsIdentity && paste.copiesIndexes)
        paste.existing = .replace
        paste.batchSize = 1_000
        if case .relationalCopy(let task)? = paste.taskJob {
            check("a copy saves as a task with its options", task.targetDatabase == "analytics" && task.targetSchema == "dbo" && task.sources == [customers, orders]
                  && task.existing == .replace && task.batchSize == 1_000 && task.sourceConnectionID == connection.id)
        } else {
            check("a copy saves as a task with its options", false)
        }
        paste.schema = "puggledb_staging"
        check("a schema that isn't there is made for them", paste.makesSchema)
        paste.closer.close()
        await SelfTest.endTransferSheets(on: window)

        guard let beside = RelationalPasteTablesSheet.show(clipboard, into: connection, database: "pugshop", schema: "dbo", over: window) else { return }
        check("tables pasted beside themselves are named as copies", beside.rows.map(\.name) == ["Customers_copy", "Orders_copy"] && beside.setupProblem == nil)
        beside.rows[0].name = "customers"
        check("…and can't be pasted onto themselves", beside.setupProblem == "“customers” would be pasted onto itself. Give it another name.",
              beside.setupProblem ?? "")
        beside.rows[0].name = "Orders_copy"
        check("…nor two under one name", beside.setupProblem == "Two tables would get the same name.")
        beside.closer.close()
        await SelfTest.endTransferSheets(on: window)
    }

    // MARK: Dump

    private func checkDump(window: NSWindow, folder: URL) async {
        guard let dump = RelationalDumpSheet.show(scope: .objects([customers]), connection: connection, over: window) else {
            check("the Dump sheet opens", false)
            return
        }
        check("the Dump sheet opens on the window, on the tables asked for", await SelfTest.transferSheetTitle(on: window) == "Dump to SQL File"
              && dump.scopeKind == .tables && dump.fileName == "Customers" && dump.includesDefinitions && dump.includesRows)
        let file = folder.appendingPathComponent("Customers.sql")
        let report = await SelfTest.finishTransfer(dump.start(to: file))
        let script = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check("a table is dumped through the kind's scripting, in Operations", report?.documents == 1 && script.contains("CREATE TABLE [dbo].[Customers]"),
              String(script.prefix(80)))

        guard let whole = RelationalDumpSheet.show(scope: .database("pugshop"), connection: connection, over: window) else { return }
        whole.includesRows = false
        check("a dump can hold definitions only", whole.options.data == .none && whole.includesDefinitions && !whole.includesRows)
        whole.includesRows = true
        let databaseFile = folder.appendingPathComponent("pugshop.sql")
        let wholeReport = await SelfTest.finishTransfer(whole.start(to: databaseFile))
        let wholeScript = (try? String(contentsOf: databaseFile, encoding: .utf8)) ?? ""
        check("a database is dumped whole: its schemas, tables, views and routines", (wholeReport?.documents ?? 0) > 10
              && wholeScript.contains("CREATE TABLE [dbo].[Orders]") && wholeScript.contains("CREATE VIEW [dbo].[ActiveCustomers]"),
              "\(wholeReport?.documents ?? -1) objects")

        guard let schemas = RelationalDumpSheet.show(scope: .schemas(database: "pugshop", ["sales"]), connection: connection, over: window) else { return }
        _ = await SelfTest.waitFor(5) { !schemas.schemaNames.isEmpty }
        check("a schema's dump is named after it", schemas.fileName == "pugshop.sales" && schemas.schemaNames.contains("audit") && !schemas.schemaNames.contains("sys"))
        schemas.options.checkExistence = true
        if case .relationalDump(let task)? = try? schemas.taskJob(in: folder) {
            check("a dump saves as a task with its scope and options", task.scope == .schemas(database: "pugshop", ["sales"]) && task.options.checkExistence
                  && task.destination.name == "pugshop.sales.sql")
        } else {
            check("a dump saves as a task with its scope and options", false)
        }
        schemas.saveAsTask(in: folder, named: "Self-Test dump")
        let saved = app.tasks.library.tasks.first { $0.name == "Self-Test dump" }
        let closed = await SelfTest.waitFor(3) { window.attachedSheet == nil }
        check("Save as Task… saves it in Tasks and closes the sheet", saved != nil && saved?.job.unit == .objects && closed)
        if let saved { app.tasks.edit { $0.remove([saved.id]) } }
        await SelfTest.endTransferSheets(on: window)
    }

    // MARK: Generate Scripts

    private func checkGenerateScripts(window: NSWindow, folder: URL) async {
        guard let scripts = RelationalGenerateScriptsSheet.show(connection: connection, database: "pugshop", chosen: [.object(customers, .table)], over: window) else {
            check("the Generate Scripts sheet opens", false)
            return
        }
        check("the Generate Scripts sheet opens on the window", await SelfTest.transferSheetTitle(on: window) == "Generate Scripts")
        _ = await SelfTest.waitFor(10) { !scripts.isLoading && !scripts.items.isEmpty }
        let groups = Set(scripts.items.map(\.group))
        check("it lists the database's schemas, tables, views, synonyms, sequences and routines",
              groups == Set(RelationalGenerateScriptsState.Group.allCases) && scripts.items.contains { $0.title == "dbo.usp_PlaceOrder" }
                  && !scripts.items.contains { $0.title == "sys" }, scripts.items.map(\.title).joined(separator: ", "))
        check("it starts with what was selected ticked", scripts.scope == .chosen && scripts.targets == [.object(customers, .table)])
        scripts.search = "order"
        check("the search narrows the list", !scripts.shownItems.isEmpty && scripts.shownItems.allSatisfy { $0.title.localizedCaseInsensitiveContains("order") })
        scripts.setAllShown(true)
        check("…and All ticks what it shows", scripts.targets.contains(.object(orders, .table)) && scripts.targets.contains(.object(customers, .table)))
        scripts.search = ""
        scripts.chosen = [.object(customers, .table), .object(orders, .table)]
        scripts.next()
        check("Next goes on to the options", scripts.step == .options && scripts.presetName == "Schema Only")
        scripts.apply(.schemaAndData)
        check("a preset sets what the scripts hold", scripts.options.data == .schemaAndData && scripts.presetName == "Schema and Data")
        scripts.apply(.rerunnable)
        check("…and Re-runnable makes scripts that run again", scripts.options.data == .none && scripts.options.checkExistence && scripts.presetName == "Re-runnable")
        scripts.options.includePermissions = true
        scripts.savePreset(named: "Self-Test Preset", options: scripts.options)
        check("options can be saved as a preset of one's own", scripts.savedPresets.contains { $0.name == "Self-Test Preset" } && scripts.presetName == "Self-Test Preset")
        if let preset = scripts.savedPreset { scripts.deletePreset(preset) }
        check("…and deleted", !scripts.savedPresets.contains { $0.name == "Self-Test Preset" })
        scripts.options = RelationalScriptOptions()
        scripts.next()
        check("Next goes on to where the scripts go", scripts.step == .destination)
        scripts.destination = .console
        check("scripts of tables to one file save as a dump task, others don't", scripts.taskScope == nil)
        scripts.destination = .file
        check("…tables to one file do", scripts.taskScope == .objects([customers, orders]), "\(String(describing: scripts.taskScope))")
        scripts.destination = .console
        let tabs = workspace.tabs.count
        scripts.generate()
        let report = await SelfTest.finishTransfer(scripts.operation)
        check("scripts can go to a new console, in dependency order through the kind's scripting",
              report?.wasStopped == false && workspace.tabs.count == tabs + 1 && workspace.selectedTab?.console?.script.contains("CREATE TABLE [dbo].[Customers]") == true,
              workspace.selectedTab?.console?.script.prefix(80).description ?? "no console")
        check("…with the sheet saying where they went", scripts.step == .progress && scripts.place == .console)
        scripts.closer.close()
        await SelfTest.endTransferSheets(on: window)
        workspace.closeTabs { _ in true }

        guard let whole = RelationalGenerateScriptsSheet.show(connection: connection, database: "pugshop", over: window) else { return }
        _ = await SelfTest.waitFor(10) { !whole.isLoading && !whole.items.isEmpty }
        check("with nothing selected, the whole database is scripted", whole.scope == .database && whole.targets.count == whole.items.count
              && whole.taskScope == .database("pugshop"))
        let perObject = folder.appendingPathComponent("scripts", isDirectory: true)
        try? FileManager.default.createDirectory(at: perObject, withIntermediateDirectories: true)
        let folderReport = await SelfTest.finishTransfer(whole.start(to: .folder(perObject)))
        let files = (try? FileManager.default.contentsOfDirectory(atPath: perObject.path)) ?? []
        let customersScript = (try? String(contentsOf: perObject.appendingPathComponent("dbo.Customers.Table.sql"), encoding: .utf8)) ?? ""
        check("scripts can go to a file for each object, named after it", folderReport?.documents == whole.items.count && files.count == whole.items.count
              && files.contains("dbo.usp_PlaceOrder.StoredProcedure.sql") && files.contains("sales.Schema.sql") && customersScript.contains("CREATE TABLE [dbo].[Customers]"),
              files.sorted().joined(separator: ", "))
        whole.closer.close()
        await SelfTest.endTransferSheets(on: window)

        guard let toFile = RelationalGenerateScriptsSheet.show(connection: connection, database: "pugshop", chosen: [.object(customers, .table)], over: window) else { return }
        _ = await SelfTest.waitFor(10) { !toFile.isLoading && !toFile.items.isEmpty }
        let file = folder.appendingPathComponent("generated.sql")
        let fileReport = await SelfTest.finishTransfer(toFile.start(to: .file(file)))
        let script = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check("…or to one file", fileReport?.documents == 1 && fileReport?.output == file && script.contains("CREATE TABLE [dbo].[Customers]"))
        if let procedure = toFile.items.first(where: { $0.group == .procedures }) { toFile.setChosen(procedure, true) }
        check("a routine among the objects keeps the scripts from saving as a dump task", toFile.taskScope == nil && !toFile.canSaveAsTask)
        toFile.closer.close()
        await SelfTest.endTransferSheets(on: window)
    }

    // MARK: Run SQL File

    private func checkRunScript(window: NSWindow, folder: URL, readOnly: RelationalOpenConnection) async {
        let file = folder.appendingPathComponent("nightly.sql")
        try? Data("SELECT 1\nGO\nPRINT 'Hello from the sample server'\nGO\n".utf8).write(to: file)
        guard let run = RelationalRunScriptSheet.show(connection: connection, database: "pugshop", file: file, over: window) else {
            check("the Run SQL File sheet opens", false)
            return
        }
        check("the Run SQL File sheet opens on the window with its file", await SelfTest.transferSheetTitle(on: window) == "Run SQL File"
              && run.file == file && run.setupProblem == nil && run.runsBatches && run.fileSize != nil)
        run.createsDatabase = true
        check("a new database needs a name", run.setupProblem == "Name the new database.")
        run.newDatabase = "PugShop"
        check("…not one that's there", run.setupProblem == "There’s already a database named “PugShop”." && !run.canSaveAsTask)
        run.createsDatabase = false
        run.stopsOnError = false
        if case .relationalScript(let task)? = try? run.taskJob() {
            check("a script saves as a task, read from its file as it runs", task.database == "pugshop" && !task.stopsOnError
                  && { if case .file(let location) = task.script { location.name == "nightly.sql" } else { false } }())
        } else {
            check("a script saves as a task, read from its file as it runs", false)
        }
        run.closer.close()
        await SelfTest.endTransferSheets(on: window)
        if let refused = RelationalRunScriptSheet.show(connection: readOnly, database: "pugshop", file: file, over: window) {
            check("a read-only connection runs no script", refused.setupProblem == RelationalTransferText.readOnly(readOnly))
            refused.closer.close()
            await SelfTest.endTransferSheets(on: window)
        }
    }

    // MARK: Task editors

    private func checkTaskEditors(folder: URL, readOnly: RelationalOpenConnection) async {
        let file = folder.appendingPathComponent("rows.csv")
        try? Data("a\n1\n".utf8).write(to: file)
        guard let fileLocation = try? TaskLocation(url: file, isFolder: false),
              let outLocation = try? TaskLocation(url: folder.appendingPathComponent("out.json"), isFolder: false, bookmarksFolder: true) else {
            check("a task's files can be kept", false)
            return
        }
        let id = connection.id
        let jobs: [TaskDefinition.Job] = [
            .relationalScript(RelationalScriptTask(connectionID: id, database: "pugshop", script: .text("SELECT 1;"))),
            .relationalExport(RelationalExportTask(connectionID: id, source: .object(customers, nil), format: .csv(CSVExportOptions()), destination: outLocation)),
            .relationalImport(RelationalImportTask(connectionID: id, source: fileLocation, format: .csv(delimiter: "", hasHeader: true, nullText: ""), target: products)),
            .relationalCopy(RelationalCopyTask(sourceConnectionID: id, targetConnectionID: id, sources: [customers, orders], targetDatabase: "analytics",
                                               targetSchema: "dbo")),
            .relationalDump(RelationalDumpTask(connectionID: id, scope: .database("pugshop"), destination: outLocation)),
        ]
        let tasks = jobs.enumerated().map { TaskDefinition(name: "Self-Test SQL task \($0.offset)", job: $0.element) }
        for task in tasks { app.tasks.save(task) }
        defer { app.tasks.edit { $0.remove(Set(tasks.map(\.id))) } }
        let editors = tasks.map { RelationalTaskEditorState(task: $0, model: app.tasks) }
        check("each of the five SQL task kinds has an editor, and other tasks don't", editors.allSatisfy { $0 != nil }
              && RelationalTaskEditorState(task: TaskDefinition(name: "x", job: .redisUpload(RedisUploadTask(connectionID: id, file: fileLocation, database: 0))),
                                           model: app.tasks) == nil
              && editors.allSatisfy { editor in editor?.connections.contains { choice in choice.id == id } == true })
        guard let script = editors[0], let export = editors[1], let importing = editors[2], let copy = editors[3], let dump = editors[4] else { return }
        func savedJob(_ index: Int) -> TaskDefinition.Job? { app.tasks.library[tasks[index].id]?.job }

        script.scriptText = "SELECT 2;"
        script.singleTransaction = true
        if script.save(), case .relationalScript(let task)? = savedJob(0) {
            check("the script editor saves the script and its options", task.script == .text("SELECT 2;") && task.singleTransaction)
        } else {
            check("the script editor saves the script and its options", false, script.problem ?? "")
        }
        script.scriptText = "  "
        check("…but not an empty one", !script.save() && script.problem == "The script is empty.")

        export.whereClause = "City = N'Austin'"
        export.format = .jsonLines
        if export.save(), case .relationalExport(let task)? = savedJob(1) {
            check("the export editor saves a table's filter and the format",
                  task.source == .object(customers, RelationalTableQuery(object: customers, whereClause: "City = N'Austin'")) && task.format == .json(lines: true, pretty: false))
        } else {
            check("the export editor saves a table's filter and the format", false, export.problem ?? "")
        }
        export.exportObject = nil
        export.querySQL = "SELECT * FROM dbo.Orders"
        export.format = .sql
        check("…and checks it as the sheet does", !export.save() && export.problem == "Name the table the INSERT statements write to: a query has no table of its own.",
              export.problem ?? "")

        importing.createsTable = true
        importing.truncatesFirst = true
        importing.method = .insert
        if importing.save(), case .relationalImport(let task)? = savedJob(2) {
            check("the import editor saves its table and method", task.createsTable && !task.truncatesFirst && task.method == .insert && task.target == products)
        } else {
            check("the import editor saves its table and method", false, importing.problem ?? "")
        }
        importing.connectionID = readOnly.id
        check("…and never into a read-only connection", !importing.save() && importing.problem?.contains("read-only") == true)

        copy.targetID = readOnly.id
        check("the copy editor refuses a read-only target", !copy.save() && copy.problem?.contains("read-only") == true)
        copy.targetID = id
        copy.targetDatabase = "pugshop"
        check("…and a copy onto the tables themselves", !copy.save() && copy.problem == "“Customers” would be copied onto itself. Choose another database or schema.",
              copy.problem ?? "")
        copy.targetDatabase = "analytics"
        copy.sources = [orders]
        copy.batchSize = 50_000
        copy.keepsIdentity = false
        if copy.save(), case .relationalCopy(let task)? = savedJob(3) {
            check("…and saves its tables and options", task.sources == [orders] && task.batchSize == 50_000 && !task.keepsIdentity)
        } else {
            check("…and saves its tables and options", false, copy.problem ?? "")
        }

        dump.dumpScopeKind = .schemas
        dump.dumpSchemas = "dbo, sales"
        dump.options.includePermissions = true
        if dump.save(), case .relationalDump(let task)? = savedJob(4) {
            check("the dump editor saves its scope and options", task.scope == .schemas(database: "pugshop", ["dbo", "sales"]) && task.options.includePermissions)
        } else {
            check("the dump editor saves its scope and options", false, dump.problem ?? "")
        }
        dump.choose(folder.appendingPathComponent("again.sql"))
        check("…and its file can be chosen again", dump.location?.name == "again.sql" && dump.problem == nil)
        let state = TasksWindowState(model: app.tasks)
        state.selection = [tasks[3].id]
        check("the Tasks window edits a selected SQL task", state.selectedIsRelational)
        state.editRelationalTask()
        check("…in its editor", state.editingRelational?.kind == .copy)
        state.editingRelational = nil
    }

    // MARK: Drag and drop

    private func checkDragAndDrop(window: NSWindow, nodes: Nodes, folder: URL, readOnly: RelationalOpenConnection) async {
        let types = RelationalWindowController.transferDraggedTypes
        check("the explorer takes tables and files dropped on it", types.contains(RelationalTableClipboard.type) && types.contains(.fileURL))
        let dragged = controller.transferDragItem(for: .node(connection.id, nodes.customers))
        let draggedTables = dragged?.data(forType: RelationalTableClipboard.type).flatMap { try? JSONDecoder().decode(RelationalTableClipboard.self, from: $0) }?.tables
        check("a table drags out as a copied table", draggedTables == [customers] && dragged?.string(forType: .string) == "dbo.Customers")
        check("a Tables folder drags out as its tables, a database as nothing", (controller.transferDragItem(for: .node(connection.id, nodes.tables)) != nil)
              && controller.transferDragItem(for: .node(connection.id, nodes.database)) == nil && controller.transferDragItem(for: .connection(connection.id)) == nil)

        let tables = NSPasteboard(name: NSPasteboard.Name("PuggleDB self-test drop \(UUID().uuidString)"))
        defer { tables.releaseGlobally() }
        RelationalTableClipboard(connection: connection, tables: [customers]).write(to: tables)
        check("tables drop on a database, a Tables folder or a table of a writable connection",
              controller.canAcceptTransferDrop(on: .node(connection.id, nodes.database), pasteboard: tables)
                  && controller.canAcceptTransferDrop(on: .node(connection.id, nodes.tables), pasteboard: tables)
                  && controller.canAcceptTransferDrop(on: .node(connection.id, nodes.orders), pasteboard: tables)
                  && controller.canAcceptTransferDrop(on: .connection(connection.id), pasteboard: tables))
        check("…not on a column, nor on a read-only connection", !(nodes.column.map { controller.canAcceptTransferDrop(on: .node(connection.id, $0), pasteboard: tables) } ?? false)
              && !controller.canAcceptTransferDrop(on: .connection(readOnly.id), pasteboard: tables))
        let csv = folder.appendingPathComponent("dropped.csv")
        try? Data("Name,Price,InStock\nBone,1.00,true\n".utf8).write(to: csv)
        let files = NSPasteboard(name: NSPasteboard.Name("PuggleDB self-test files \(UUID().uuidString)"))
        defer { files.releaseGlobally() }
        files.clearContents()
        files.writeObjects([csv as NSURL])
        check("a file drops on a table, to be imported into it", controller.canAcceptTransferDrop(on: .node(connection.id, nodes.customers), pasteboard: files))
        controller.acceptTransferDrop(on: .node(connection.id, nodes.orders), pasteboard: files)
        check("…which opens Import aimed at the table", await SelfTest.transferSheetTitle(on: window) == "Import")
        await SelfTest.endTransferSheets(on: window)
        controller.acceptTransferDrop(on: .node(connection.id, nodes.database), pasteboard: tables)
        check("tables dropped on a database open Paste Tables there", await SelfTest.transferSheetTitle(on: window) == "Paste Tables")
        await SelfTest.endTransferSheets(on: window)
    }
}

/// A tab of the self-test's own that offers rows to Export, as consoles and table tabs do.
private final class SelfTestTransferOffer: RelationalTabModel, RelationalExportOffering {
    let connection: RelationalOpenConnection
    weak var hostWindow: NSWindow?
    let columns: [RelationalColumn]
    let rows: [RelationalRow]

    init(connection: RelationalOpenConnection, columns: [RelationalColumn], rows: [RelationalRow]) {
        self.connection = connection
        self.columns = columns
        self.rows = rows
    }

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { "Self-Test Rows" }
    var tabSymbol: String { "tablecells" }
    var tabIdentity: String? { "selftest.transfer" }
    var exportName: String { "pets" }

    func exportChoices() -> [RelationalExportChoice] {
        [RelationalExportChoice("The rows", .rows(columns: columns, rows: rows, name: "pets")),
         RelationalExportChoice("The first row", .rows(columns: columns, rows: Array(rows.prefix(1)), name: "pets"))]
    }

    func close() {}

    func makeView(app: AppModel) -> AnyView { AnyView(Text("Self-test rows")) }
}

/// The SQL Server self-test's checks of the transfer area, against a real server: written once the client is in.
@MainActor
private struct SQLServerTransferLiveChecks {
    let app: AppModel
    let controller: SQLServerWindowController
    let connection: RelationalOpenConnection

    func run() async {}
}
#endif
