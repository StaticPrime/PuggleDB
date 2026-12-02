import Foundation

/// Rows written as MySQL INSERTs, for copying, exports, imports and table copies: one statement per group of rows, with
/// a multi-row VALUES list. Values are literals of their columns’ types that read the same in every `sql_mode`: numbers
/// bare, booleans `1` and `0`, binary values `0x…` (from `0x…` or `\x…` text), BIT values `b'…'`, spatial values
/// `ST_GeomFromText('…', srid)`, everything else a string literal (`'…'`, or `_utf8mb4 X'…'` for text holding a backslash),
/// which MySQL converts to the column’s type as it stores it.
enum MySQLInsertStatements {
    /// The INSERTs for `rows`, at most `rowsPerStatement` to a statement.
    static func statements(into table: RelationalObjectRef, columns: [RelationalColumn], rows: [RelationalRow], rowsPerStatement: Int) -> [String] {
        guard !rows.isEmpty else { return [] }
        let name = MySQLQueryText.qualified(table)
        guard !columns.isEmpty else { return rows.map { _ in "INSERT INTO \(name) () VALUES ();" } }
        let list = columns.map { MySQLQueryText.backticked($0.name) }.joined(separator: ", ")
        let kinds = columns.map { MySQLQueryText.valueKind($0.type) }
        let size = max(rowsPerStatement, 1)
        return stride(from: 0, to: rows.count, by: size).map { start in
            let lines = rows[start..<min(start + size, rows.count)].map { row in
                "    (" + kinds.indices.map { index in literal(index < row.count ? row[index] : nil, kind: kinds[index]) }.joined(separator: ", ") + ")"
            }
            return "INSERT INTO \(name) (\(list)) VALUES\n" + lines.joined(separator: ",\n") + ";"
        }
    }

    /// A value as a literal of its kind; `NULL` for nil.
    static func literal(_ value: String?, kind: MySQLQueryText.ValueKind) -> String {
        guard let value else { return "NULL" }
        return MySQLRowChangeStatements.Values.literal(value, kind: kind, comparing: false, exactText: false)
    }
}
