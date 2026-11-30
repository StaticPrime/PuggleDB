import Foundation

/// Rows written as T-SQL INSERTs, for copying and exports: one statement per group of rows, with a multi-row VALUES of at
/// most 1,000 rows (the most a VALUES list takes). Values are literals of their columns’ types: numbers, `bit` and
/// binary values bare, `datetime` in its `YYYY-MM-DDThh:mm:ss` form, everything else `N'…'`. Row version columns are
/// left out, since the server writes them.
enum SQLServerInsertStatements {
    /// The most rows one VALUES list takes.
    static let maximumRows = 1000

    /// The INSERTs for `rows`, at most `rowsPerStatement` (and 1,000) to a statement.
    static func statements(into table: RelationalObjectRef, columns: [RelationalColumn], rows: [RelationalRow], rowsPerStatement: Int) -> [String] {
        guard !rows.isEmpty else { return [] }
        let name = SQLServerQueryText.qualified(table)
        let kept = columns.indices.filter { !SQLServerQueryText.isRowVersion(columns[$0].type) }
        guard !kept.isEmpty else { return rows.map { _ in "INSERT INTO \(name) DEFAULT VALUES;" } }
        let list = kept.map { SQLServerQueryText.bracketed(columns[$0].name) }.joined(separator: ", ")
        let size = min(max(rowsPerStatement, 1), maximumRows)
        return stride(from: 0, to: rows.count, by: size).map { start in
            let lines = rows[start..<min(start + size, rows.count)].map { row in
                "    (" + kept.map { index in
                    literal(index < row.count ? row[index] : nil, type: columns[index].type)
                }.joined(separator: ", ") + ")"
            }
            return "INSERT INTO \(name) (\(list)) VALUES\n" + lines.joined(separator: ",\n") + ";"
        }
    }

    /// A value as a literal of its type; `NULL` for nil.
    static func literal(_ value: String?, type: RelationalColumnType) -> String {
        guard let value else { return "NULL" }
        return SQLServerRowChangeStatements.Values.literal(value, type: type, comparing: false)
    }
}
