#if DEBUG
import AppKit
import PuggleDBKit

/// A value cut short in a Snowflake console's results, offline on the made-up account (SelfTest+Snowflake.swift's window)
/// and live on the stand-in (SelfTest+SnowflakeLive.swift's Settings checks): Snowflake's results don't say which table
/// column a value comes from, so its row can't be found again. Load Whole Value isn't offered, and the cut cell's menu says
/// how to see the value whole instead.
extension SelfTest {
    /// Checks the menu of `result`'s first value, cut short, in `console`, a console of a signed-in Snowflake connection.
    static func checkSnowflakeCutValue(in console: RelationalConsoleModel, result: RelationalConsoleResult, place: String) {
        result.grid.select(rows: IndexSet(integer: 0), column: 0)
        let items = console.cellMenuItems(for: result)
        let cut = items.first { $0.title.hasPrefix("Cut at ") }
        // The batch's first result, of a signed-in connection: what Load Whole Value is offered for, but for Snowflake's refusal.
        check("\(place): a Snowflake console doesn’t offer to load a cut value whole, which it can’t find again, and its menu says how to see it whole",
              result.grid.isTruncated(row: 0, column: 0) && result.number == 1 && console.connection.session != nil
                  && !console.canLoadWholeValue(in: result, column: 0) && !items.contains { $0.title == "Load Whole Value" } && cut?.isEnabled == false
                  && cut?.toolTip?.contains("choose Kept whole in Settings ▸ Results") == true,
              items.map { "\($0.title) [\($0.toolTip ?? "")]" }.joined(separator: " | "))
    }

    /// Offline: a result as a run on the made-up account makes it, its value cut, in a console there.
    static func checkSnowflakeCutValueOffline(_ controller: SnowflakeWindowController, open: RelationalOpenConnection) {
        let workspace = controller.workspace
        let console = workspace.openConsole(in: open, database: "SHOP")
        defer { workspace.closeTabs { $0.console === console } }
        let result = RelationalConsoleResult(batch: 1, number: 1, batchText: "SELECT NOTE FROM SHOP.NOTES;",
                                             columns: [RelationalColumn(name: "NOTE", type: RelationalColumnType(name: "VARCHAR(16777216)", category: .text))],
                                             dialect: open.dialect, unit: "statement")
        result.add(RelationalRowBatch(rows: [[String(repeating: "pug ", count: 256)]], truncatedCells: [RelationalCellIndex(row: 0, column: 0)]), keeping: true)
        result.finish(rowCount: 1, summary: "")
        checkSnowflakeCutValue(in: console, result: result, place: "snowflake console")
    }
}
#endif
