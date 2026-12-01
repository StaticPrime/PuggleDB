#if DEBUG
import AppKit
import PuggleDBKit

/// The Table area's launch options for SQL Server windows: `-DBSQLServerTable…` options that set up a table tab for a
/// screenshot. They run after `-DBConnect` has connected the window's first sample connection (`connectSampleSQLServer`),
/// with the database `-DBSQLServerDatabase` names (else the connection's own), on the table tab `-DBSQLServerTab table`
/// opened on `-DBSQLServerObject` (`dbo.Orders` unless given), opening it when there's none:
/// - `-DBSQLServerTableWhere "…"` and `-DBSQLServerTableOrderBy "…"`: the filter bar's text, run;
/// - `-DBSQLServerTablePageSize n`: rows per page;
/// - `-DBSQLServerTableBuilder YES`: the visual query builder, showing the filter bar's conditions;
/// - `-DBSQLServerTableRow n` and `-DBSQLServerTableColumn name`: the selected row (from 1), and its cell;
/// - `-DBSQLServerTableEdits YES`: changes waiting (cells edited and set to NULL, a row to delete, a new row);
/// - `-DBSQLServerTableView record`: the record view;
/// - `-DBSQLServerTableValue YES`: the selected cell in the value editor;
/// - `-DBSQLServerTablePreview YES`: Preview SQL's sheet;
/// - `-DBSQLServerTableMenu cell` (or `header`): the selected cell's context menu (or its column header's).
extension DebugLaunchOptions {
    static func applySQLServerTableOptions(in controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) async {
        let options = ["Where", "OrderBy", "PageSize", "Builder", "Row", "Column", "Edits", "View", "Value", "Preview", "Menu"].map { "DBSQLServerTable" + $0 }
        let asked = options.contains { defaults.object(forKey: $0) != nil } || defaults.string(forKey: "DBSQLServerTab")?.lowercased() == "table"
        guard asked, connection.session != nil else { return }
        let workspace = controller.workspace
        let table = workspace.selectedTab?.table ?? workspace.openTable(sampleSQLServerObject(in: database), in: connection)
        func loaded() async {
            for _ in 0..<150 where table.ranQuery == nil || table.isRunning || table.details == nil {
                if table.runError != nil { return }
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
        table.startIfNeeded()
        await loaded()
        if let size = Int(defaults.string(forKey: "DBSQLServerTablePageSize") ?? ""), size > 0 {
            table.setPageSize(size)
            await loaded()
        }
        let condition = rawArgument("DBSQLServerTableWhere")
        let orderBy = rawArgument("DBSQLServerTableOrderBy")
        if condition != nil || orderBy != nil {
            table.whereClause = condition ?? ""
            table.orderBy = orderBy ?? ""
            table.readBarIntoBuilder()
            table.run()
            try? await Task.sleep(for: .milliseconds(40))
            await loaded()
        }
        if defaults.bool(forKey: "DBSQLServerTableBuilder") {
            table.readBarIntoBuilder()
            table.showsBuilder = true
        }
        let grid = table.grid
        let column = rawArgument("DBSQLServerTableColumn").flatMap(grid.columnIndex(named:))
        if let row = Int(defaults.string(forKey: "DBSQLServerTableRow") ?? ""), grid.rows.indices.contains(row - 1) {
            grid.select(rows: [row - 1], column: column)
        }
        if defaults.bool(forKey: "DBSQLServerTableEdits"), grid.rows.count > 3 {
            let sentence = "Ring twice, please: the pug is shy."
            // The text columns a sentence fits in, the roomiest first.
            let text = grid.columns.indices.filter { grid.columns[$0].isEditable && grid.columns[$0].type.category == .text }
                .sorted { (grid.problem(with: sentence, column: $0) == nil ? 0 : 1) < (grid.problem(with: sentence, column: $1) == nil ? 0 : 1) }
            if let first = text.first {
                grid.setValue(sentence, row: 1, column: first)
            }
            if let nullable = text.last(where: { grid.columns[$0].isNullable }) {
                grid.setValue(nil, row: 2, column: nullable)
            }
            if let number = grid.columns.indices.first(where: { grid.columns[$0].isEditable && grid.columns[$0].type.category.isNumeric
                && !grid.columns[$0].isPrimaryKey && grid.columns[$0].foreignKey == nil }) {
                grid.setValue(String((Double(grid.value(row: 0, column: number) ?? "") ?? 0) + 100), row: 0, column: number)
            }
            grid.delete(rows: [3])
            let added = grid.addRow()
            if let first = text.first { grid.setValue("A new row, not submitted yet", row: added, column: first) }
            grid.select(rows: [added], column: text.first)
        }
        if rawArgument("DBSQLServerTableView") == "record" { table.view = .record }
        if defaults.bool(forKey: "DBSQLServerTableValue"), let (row, column) = grid.selectedCells.first {
            grid.openValueEditor(row: row, column: column)
        }
        if defaults.bool(forKey: "DBSQLServerTablePreview") { table.showPreview() }
        controller.window?.toolbar?.validateVisibleItems()
        if let menu = rawArgument("DBSQLServerTableMenu") {
            // After the snapshot's timer is set: the menu's tracking keeps running it.
            try? await Task.sleep(for: .milliseconds(300))
            grid.controller.showContextMenu(forHeader: menu == "header")
        }
    }
}
#endif
