#if DEBUG
import AppKit
import PuggleDBKit

/// The notes on the columns a table tab can't write (SQL Server's Always Encrypted columns), which also keep them from
/// being changed: each is its own column's, by name scalar by scalar, so of two columns whose names differ only in how an
/// accent is written (`é` as one scalar, and `e` with U+0301), which `String` takes for one, an encrypted one doesn't
/// make the other read-only. Without a server. Check names start with "sqlserver table: ".
extension SelfTest {
    static func checkReadOnlyColumnNotes() {
        let column = writtenTwoWays("Caf")
        var facts = RelationalTableEditingFacts()
        facts.readOnlyColumns[column.composed] = "Encrypted."
        let onlyItsOwn = facts.readOnlyColumns[column.composed] == "Encrypted." && facts.readOnlyColumns[column.decomposed] == nil
        facts.readOnlyColumns[column.decomposed] = "Encrypted too."
        let eachItsOwn = facts.readOnlyColumns[column.composed] == "Encrypted." && facts.readOnlyColumns[column.decomposed] == "Encrypted too."
        check("sqlserver table: an Always Encrypted column's note, which keeps it from being changed, is its own: another column whose name differs "
              + "from its own only in how an accent is written can still be changed, unless it's encrypted too, with a note of its own",
              onlyItsOwn && eachItsOwn, "only its own \(onlyItsOwn), each its own \(eachItsOwn)")
    }
}
#endif
