#if DEBUG
import AppKit
import PuggleDBKit

/// The shared grid's edits of a value written two ways (`é`, and `e` with U+0301), which `String` takes for one: every
/// server stores what's written, so a value typed into a cell, set in the value editor, or put in a cell that differs
/// from the one there only in how an accent is written is a change that's kept and sent, and putting back the value as
/// it was read is none. Every kind's table tab edits its rows in this grid. The grid is made here, without a server or a
/// window. Check names start with "grid: ".
extension SelfTest {
    static func checkGridValuesWrittenTwoWays() {
        let value = writtenTwoWays("Caf")
        var column = RelationalGridColumn(column: RelationalColumn(name: "note", type: RelationalColumnType(name: "text", category: .text)))
        column.isEditable = true
        let grid = RelationalResultsGridModel()
        grid.show(columns: [column], rows: [[value.composed]])
        grid.isEditable = true

        // Typed into the cell, then put in it: kept, as it's written.
        let typed = grid.controller.typedValue(value.decomposed, row: 0, column: 0)
        grid.setValue(value.decomposed, row: 0, column: 0)
        check("grid: a value typed into a cell that differs from the one there only in how an accent is written is a change, kept as it's typed",
              typed.map { valueBytes($0) } == valueBytes(value.decomposed) && grid.rows[0].edited == [0] && grid.hasChanges
                  && valueBytes(grid.value(row: 0, column: 0)) == valueBytes(value.decomposed),
              "typed \(typed.map { valueBytes($0).count } ?? -1) bytes; edited \(grid.rows[0].edited.sorted()); "
                  + "cell \(valueBytes(grid.value(row: 0, column: 0)).count) bytes")

        // Back as it was read.
        let typedBack = grid.controller.typedValue(value.composed, row: 0, column: 0)
        grid.setValue(value.composed, row: 0, column: 0)
        let typedAgain = grid.controller.typedValue(value.composed, row: 0, column: 0)
        check("grid: putting back a value as it was read, scalar by scalar, leaves nothing to send, and typing it once more changes nothing",
              typedBack.map { valueBytes($0) } == valueBytes(value.composed) && grid.rows[0].edited.isEmpty && !grid.hasChanges
                  && valueBytes(grid.value(row: 0, column: 0)) == valueBytes(value.composed) && typedAgain == nil,
              "edited \(grid.rows[0].edited.sorted()); typed again \(typedAgain == nil ? "nothing" : "a change")")

        // The value editor: the value retyped, and left as it was.
        var committed: [String?] = []
        let retyped = RelationalValueEditorState(column: column, value: value.composed, isDefault: false, canSetDefault: false, values: grid.values,
                                                 commit: { edit in if case .value(let text) = edit { committed.append(text) } })
        retyped.text = value.decomposed
        retyped.commit()
        let untouched = RelationalValueEditorState(column: column, value: value.composed, isDefault: false, canSetDefault: false, values: grid.values,
                                                   commit: { edit in if case .value(let text) = edit { committed.append(text) } })
        untouched.commit()
        check("grid: the value editor sets a value that differs from the cell's only in how an accent is written, as it's written, and nothing when "
              + "the value is left as it was",
              committed.map { valueBytes($0) } == [valueBytes(value.decomposed)], "\(committed.map { valueBytes($0).count }) bytes set")
    }

    /// A value's UTF-8 bytes (none for NULL), to tell apart two values that `==` takes for one.
    private static func valueBytes(_ value: String?) -> [UInt8] { Array((value ?? "").utf8) }
}
#endif
