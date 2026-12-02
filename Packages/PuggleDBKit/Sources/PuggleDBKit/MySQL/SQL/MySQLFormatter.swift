import Foundation

/// Lays MySQL out to read (being written).
struct MySQLFormatter {
    /// `sql` laid out, or as it was when it can’t be laid out safely.
    static func format(_ sql: String, mode: MySQLSyntaxMode) -> String {
        sql
    }
}
