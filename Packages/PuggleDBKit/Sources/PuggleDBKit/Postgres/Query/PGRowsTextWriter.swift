import Foundation

/// Rows written out for the pasteboard.
///
/// CSV, TSV, JSON, Markdown and HTML are `RelationalRowsText`'s, with each column’s kind read from its PostgreSQL type.
/// SQL is one INSERT per row, numbers and booleans bare and the rest string literals.
enum PGRowsTextWriter {
    /// What a column's values are, for JSON, SQL and alignment.
    typealias ValueKind = RelationalRowsText.ValueKind

    static func text(columns: [PGColumn], rows: [PGRow], format: PGRowsText.Format, table: PGRelationRef?, includesHeader: Bool) -> String {
        let kinds = columns.map(kind)
        let shared: RelationalRowsText.Format
        switch format {
        case .csv: shared = .csv
        case .tsv: shared = .tsv
        case .json: shared = .json
        case .markdown: shared = .markdown
        case .html: shared = .html
        case .sqlInsert:
            let name = table?.qualifiedName ?? "my_table"
            let names = columns.map { PostgresSQL.quoteIdentifier($0.name) }.joined(separator: ", ")
            return rows.map { row in
                let values = columns.indices.map { sqlValue(cell(row, $0), kinds[$0]) }.joined(separator: ", ")
                return "INSERT INTO \(name) (\(names)) VALUES (\(values));"
            }.joined(separator: "\n")
        }
        return RelationalRowsText.text(names: columns.map(\.name), kinds: kinds, rows: rows, format: shared, includesHeader: includesHeader)
    }

    private static func cell(_ row: PGRow, _ index: Int) -> String? {
        row.indices.contains(index) ? row[index] : nil
    }

    /// A column's kind from its type: the built-in OIDs, else the type's name.
    static func kind(_ column: PGColumn) -> ValueKind {
        switch column.typeOID {
        case PGTypeOID.int2, PGTypeOID.int4, PGTypeOID.int8, PGTypeOID.oid, PGTypeOID.float4, PGTypeOID.float8, PGTypeOID.numeric: return .number
        case PGTypeOID.bool: return .boolean
        case PGTypeOID.json, PGTypeOID.jsonb: return .json
        default: break
        }
        switch PGCastTypes.castName(column.typeName.lowercased()) {
        case "smallint", "integer", "bigint", "real", "double precision", "numeric", "decimal", "oid", "int2", "int4", "int8", "float4", "float8":
            return .number
        case "boolean", "bool":
            return .boolean
        case "json", "jsonb":
            return .json
        default:
            return .text
        }
    }

    // MARK: SQL

    private static func sqlValue(_ value: String?, _ kind: ValueKind) -> String {
        guard let value else { return "NULL" }
        switch kind {
        case .number where RelationalRowsText.isJSONNumber(value): return value
        case .boolean where ["t", "true"].contains(value): return "true"
        case .boolean where ["f", "false"].contains(value): return "false"
        default: return PGValues.literal(value)
        }
    }
}
