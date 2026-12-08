import AppKit
import PuggleDBKit

/// The Tables area of a DynamoDB window: making, changing and deleting tables and their global secondary indexes,
/// capacity and auto scaling, time to live, the stream, encryption keys, the table class, deletion protection, tags and
/// resource-based policies. Its commands are in the Table menu (Create Table…, Delete Table…, Indexes, Table Settings,
/// Create Index…, Delete Index…) and the explorer's context menus; a table's settings are a tab of their own
/// (`DynamoDBTableSettingsModel`).
///
/// The area joins the window through these hooks, which `DynamoDBWindowController` and its `+Explorer` gather:
/// - `dynamoDBTablesMenuItems`: items it adds to the menu bar (`MenuBuilder.Extra`: the menu and the item). Each key
///   equivalent must be the menu bar's only one.
/// - `dynamoDBTablesToolbarButtons`: toolbar buttons, each a menu command's (it's enabled when the command is).
/// - `canPerformDynamoDBTablesCommand(_:)`: whether one of its commands can run now; nil for a command that isn't its.
/// - `updateDynamoDBTablesItem(_:)`: its items' titles and checkmarks, as the window has them.
/// - `dynamoDBTablesExplorerRows(under:connection:)`, `openDynamoDBTablesNode(_:connection:)` and
///   `addDynamoDBTablesItems(for:connection:to:)`: its explorer rows, opening a row, and its context menu items.
///
/// The made-up account answers its requests in `SampleDynamoDB+Tables.swift` (`tablesAnswer`), and its offline checks
/// are `checkDynamoDBTables` in `SelfTest+DynamoDBTables.swift`.
extension DynamoDBWindowController {
    /// Table ▸ Table Settings, Create Index… and Delete Index…, after the menu's own items (Create Table… and Delete
    /// Table… are the menu bar's Add Collection… and Drop Collection…, and Indexes its own, named for DynamoDB).
    static var dynamoDBTablesMenuItems: [MenuBuilder.Extra] {
        [
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Table Settings", #selector(showDynamoDBTableSettings(_:)), symbol: "slider.horizontal.3")),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Create Index…", #selector(createDynamoDBIndex(_:)))),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Delete Index…", #selector(deleteDynamoDBIndex(_:)))),
        ]
    }

    var dynamoDBTablesToolbarButtons: [RelationalToolbarButton] { [] }

    func canPerformDynamoDBTablesCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(addCollection(_:)):
            return writableConnection != nil
        case #selector(dropCollection(_:)):
            return writableConnection != nil && !tablesToDelete.isEmpty
        case #selector(showIndexes(_:)), #selector(showDynamoDBTableSettings(_:)):
            return selectedConnection?.session != nil && selectedTable != nil
        case #selector(createDynamoDBIndex(_:)):
            return writableConnection != nil && selectedTable != nil
        case #selector(deleteDynamoDBIndex(_:)):
            return writableConnection != nil && selectedGlobalIndex != nil
        default:
            return nil
        }
    }

    func updateDynamoDBTablesItem(_ menuItem: NSMenuItem) {
        switch menuItem.action {
        case #selector(dropCollection(_:)):
            let count = tablesToDelete.count
            if count > 1 { menuItem.title = "Delete \(count) Tables…" }
        case #selector(deleteDynamoDBIndex(_:)):
            menuItem.title = selectedGlobalIndex.map { "Delete Index “\($0.index)”…" } ?? "Delete Index…"
        default:
            break
        }
    }

    func dynamoDBTablesExplorerRows(under parent: DynamoDBTreeSelection, connection: DynamoDBOpenConnection) -> [DynamoDBExplorerRow] { [] }

    /// A table opens with the Items area; the Tables area opens nothing of its own from the explorer.
    func openDynamoDBTablesNode(_ node: DynamoDBTreeSelection, connection: DynamoDBOpenConnection) -> Bool { false }

    func addDynamoDBTablesItems(for rows: [DynamoDBTreeSelection], connection: DynamoDBOpenConnection, to menu: DynamoDBExplorerMenu) {
        let writable = !connection.isReadOnly
        if rows.count > 1 {
            if writable, !menu.tables.isEmpty {
                menu.command("Delete \(menu.tables.count) Tables…", #selector(dropCollection(_:)), symbol: "trash", in: .remove)
            }
            return
        }
        guard let row = rows.first else { return }
        switch row {
        case .connection:
            if writable { menu.command("Create Table…", #selector(addCollection(_:)), symbol: "plus", in: .create) }
        case .table:
            menu.command("Table Settings", #selector(showDynamoDBTableSettings(_:)), symbol: "slider.horizontal.3", in: .inspect)
            if writable {
                menu.command("Create Index…", #selector(createDynamoDBIndex(_:)), in: .create)
                menu.command("Delete Table…", #selector(dropCollection(_:)), symbol: "trash", in: .remove)
            }
        case .index(_, let table, let index):
            menu.command("Table Settings", #selector(showDynamoDBTableSettings(_:)), symbol: "slider.horizontal.3", in: .inspect)
            let isGlobal = connection.descriptions[table]?.globalSecondaryIndexes.contains { $0.indexName == index } ?? false
            if writable, isGlobal { menu.command("Delete Index…", #selector(deleteDynamoDBIndex(_:)), symbol: "trash", in: .remove) }
        case .areaRow:
            break
        }
    }

    // MARK: What the commands act on

    /// The selected connection, when it's connected and not read-only.
    private var writableConnection: DynamoDBOpenConnection? {
        guard let connection = selectedConnection, connection.session != nil, !connection.isReadOnly else { return nil }
        return connection
    }

    /// The tables Delete Table… deletes: every table selected in the explorer (on one connection), else the one
    /// commands act on.
    var tablesToDelete: [String] {
        guard let connection = selectedConnection else { return [] }
        let rows = workspace.selectedTreeRows
        if rows.count > 1 {
            let tables = rows.compactMap { row -> String? in
                if case .table(let id, let table) = row, id == connection.id { table } else { nil }
            }
            return tables.count == rows.count ? tables : []
        }
        if let row = rows.first {
            if case .table(let id, let table) = row, id == connection.id { return [table] }
            return []
        }
        return selectedTable.map { [$0] } ?? []
    }

    /// The global index selected in the explorer.
    private var selectedGlobalIndex: (table: String, index: String)? {
        guard let selection = workspace.treeSelection, case .index(let id, let table, let index) = selection,
              let connection = workspace.connection(id),
              connection.descriptions[table]?.globalSecondaryIndexes.contains(where: { $0.indexName == index }) == true else { return nil }
        return (table, index)
    }

    // MARK: Commands

    /// Table ▸ Create Table…: the form, then the new table's settings tab, waiting for it to be ACTIVE.
    @objc func addCollection(_ sender: Any?) {
        guard let connection = writableConnection else { return }
        let state = DynamoDBCreateTableState(connection: connection)
        state.created = { [weak self] table in self?.tableCreated(table, on: connection) }
        DynamoDBCreateTableSheet.present(state, over: presentingWindow)
    }

    /// Shows a table DynamoDB is making: the explorer lists it and selects it, and its settings tab waits for it.
    func tableCreated(_ table: DynamoDBTableDescription, on connection: DynamoDBOpenConnection) {
        let model = DynamoDBTableCommands.openSettings(table.tableName, connection: connection, in: workspace)
        model.created(table)
        Task { [weak self] in
            await connection.listTables()
            guard let self, connection.tables?.contains(table.tableName) == true else { return }
            workspace.treeSelection = .table(connection.id, table: table.tableName)
            explorer.reveal(.table(connection.id, table: table.tableName))
        }
    }

    /// Table ▸ Delete Table…: the tables selected, once DynamoDB's rules allow it and the question is answered.
    @objc func dropCollection(_ sender: Any?) {
        guard let connection = writableConnection else { return }
        let tables = tablesToDelete
        guard !tables.isEmpty else { return }
        Task { await deleteTables(tables, on: connection) }
    }

    /// Deletes tables: refuses with DynamoDB's rule when one can't be deleted now (deletion protection, still being
    /// made), asks (unless `confirmed`), then shows the deletes' progress until they're gone or Stop Waiting.
    func deleteTables(_ tables: [String], on connection: DynamoDBOpenConnection, confirmed: Bool = false) async {
        let refusals = await DynamoDBTableCommands.deleteRefusals(tables, connection: connection)
        if let refusal = refusals.first {
            alert(tables.count == 1 ? "“\(tables[0])” can’t be deleted now" : "These tables can’t be deleted now",
                  refusal + (refusals.count > 1 ? " (and \(refusals.count - 1) more)" : ""))
            return
        }
        let question = DynamoDBTableCommands.deleteQuestion(tables, connection: connection)
        if !confirmed {
            guard await confirm(.bulk, on: connection, title: question.title, message: question.message,
                                action: tables.count == 1 ? "Delete Table" : "Delete Tables") else { return }
        }
        DynamoDBDeleteTablesSheet.present(DynamoDBDeleteTablesState(tables: tables, connection: connection, workspace: workspace), over: presentingWindow)
    }

    /// Table ▸ Indexes (⌥⌘I): the table's settings tab, at its indexes.
    @objc func showIndexes(_ sender: Any?) {
        guard let connection = selectedConnection, let table = selectedTable else { return }
        DynamoDBTableCommands.openSettings(table, connection: connection, in: workspace, focus: .indexes)
    }

    /// Table ▸ Table Settings.
    @objc func showDynamoDBTableSettings(_ sender: Any?) {
        guard let connection = selectedConnection, let table = selectedTable else { return }
        DynamoDBTableCommands.openSettings(table, connection: connection, in: workspace)
    }

    /// Table ▸ Create Index…: the settings tab, with the new index's form over it.
    @objc func createDynamoDBIndex(_ sender: Any?) {
        guard let connection = writableConnection, let table = selectedTable else { return }
        let model = DynamoDBTableCommands.openSettings(table, connection: connection, in: workspace, focus: .indexes)
        Task { [weak self] in
            if model.description == nil { await model.read() }
            guard let description = model.description else { return }
            DynamoDBTableChangeSheet.present(DynamoDBTableChangeState(form: .createIndex, model: model, table: description), over: self?.presentingWindow)
        }
    }

    /// Table ▸ Delete Index…: the global index selected in the explorer, once asked.
    @objc func deleteDynamoDBIndex(_ sender: Any?) {
        guard let connection = writableConnection, let selected = selectedGlobalIndex else { return }
        let model = DynamoDBTableCommands.openSettings(selected.table, connection: connection, in: workspace, focus: .indexes)
        Task { await DynamoDBTableCommands.deleteIndex(selected.index, of: model) }
    }
}
