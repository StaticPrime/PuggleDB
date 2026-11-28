import Foundation

/// Rows written out for the pasteboard.
///
/// CSV follows RFC 4180: commas between cells, CRLF between records, a cell in double quotes (a quote in it
/// doubled) when it holds a comma, a quote or a line break; NULL is an empty cell and an empty string `""`, as
/// PostgreSQL's own CSV has them. TSV has tabs and LF, quoting the same way the cells that hold a tab, a quote or a
/// line break, so spreadsheets read them back. JSON is an array of objects, two spaces to a level: numbers and
/// booleans as such, json and jsonb values as the JSON they are (indented to fit), NULL as null, everything else a
/// string. SQL is one INSERT per row, numbers and booleans bare and the rest string literals. Markdown is a table
/// with pipes escaped and line breaks as `<br>`, numbers aligned right; HTML is a table with its text escaped. Both
/// write NULL as `NULL`, and both always have a header row (a Markdown table needs one).
enum PGRowsTextWriter {
    /// What a column's values are, for JSON, SQL and alignment.
    enum ValueKind {
        case number, boolean, json, text
    }

    static func text(columns: [PGColumn], rows: [PGRow], format: PGRowsText.Format, table: PGRelationRef?, includesHeader: Bool) -> String {
        let kinds = columns.map(kind)
        switch format {
        case .csv:
            var records = includesHeader ? [columns.map { csvCell($0.name, separator: ",") }.joined(separator: ",")] : []
            records += rows.map { row in columns.indices.map { csvCell(cell(row, $0), separator: ",") }.joined(separator: ",") }
            return records.joined(separator: "\r\n")
        case .tsv:
            var records = includesHeader ? [columns.map { csvCell($0.name, separator: "\t") }.joined(separator: "\t")] : []
            records += rows.map { row in columns.indices.map { csvCell(cell(row, $0), separator: "\t") }.joined(separator: "\t") }
            return records.joined(separator: "\n")
        case .json:
            return json(columns: columns, kinds: kinds, rows: rows)
        case .sqlInsert:
            let name = table?.qualifiedName ?? "my_table"
            let names = columns.map { PostgresSQL.quoteIdentifier($0.name) }.joined(separator: ", ")
            return rows.map { row in
                let values = columns.indices.map { sqlValue(cell(row, $0), kinds[$0]) }.joined(separator: ", ")
                return "INSERT INTO \(name) (\(names)) VALUES (\(values));"
            }.joined(separator: "\n")
        case .markdown:
            func line(_ cells: [String]) -> String { "| " + cells.joined(separator: " | ") + " |" }
            var lines = [line(columns.map { markdownCell($0.name) }), line(kinds.map { $0 == .number ? "---:" : "---" })]
            lines += rows.map { row in line(columns.indices.map { cell(row, $0).map(markdownCell) ?? "NULL" }) }
            return lines.joined(separator: "\n")
        case .html:
            var lines = ["<table>"]
            if includesHeader {
                lines += ["  <thead>", "    <tr>" + columns.map { "<th>" + html($0.name) + "</th>" }.joined() + "</tr>", "  </thead>"]
            }
            lines.append("  <tbody>")
            lines += rows.map { row in "    <tr>" + columns.indices.map { "<td>" + (cell(row, $0).map(html) ?? "NULL") + "</td>" }.joined() + "</tr>" }
            lines += ["  </tbody>", "</table>"]
            return lines.joined(separator: "\n")
        }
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

    // MARK: CSV and TSV

    private static func csvCell(_ value: String?, separator: Unicode.Scalar) -> String {
        guard let value else { return "" }
        let needsQuotes = value.isEmpty || value.unicodeScalars.contains { $0 == separator || $0 == "\"" || $0 == "\r" || $0 == "\n" }
        return needsQuotes ? "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : value
    }

    // MARK: JSON

    private static func json(columns: [PGColumn], kinds: [ValueKind], rows: [PGRow]) -> String {
        guard !rows.isEmpty else { return "[]" }
        // Keys are the columns' names, made distinct.
        var seen: [String: Int] = [:]
        let keys = columns.map { column -> String in
            let count = (seen[column.name] ?? 0) + 1
            seen[column.name] = count
            return count == 1 ? column.name : column.name + "_\(count)"
        }
        let objects = rows.map { row -> String in
            guard !columns.isEmpty else { return "  {}" }
            let members = columns.indices.map { index in
                "    " + jsonString(keys[index]) + ": " + jsonValue(cell(row, index), kinds[index], indent: 2)
            }
            return "  {\n" + members.joined(separator: ",\n") + "\n  }"
        }
        return "[\n" + objects.joined(separator: ",\n") + "\n]"
    }

    private static func jsonValue(_ value: String?, _ kind: ValueKind, indent: Int) -> String {
        guard let value else { return "null" }
        switch kind {
        case .number where isJSONNumber(value): return value
        case .boolean where ["t", "true"].contains(value): return "true"
        case .boolean where ["f", "false"].contains(value): return "false"
        case .json: return JSONIndenter.indented(value, level: indent) ?? jsonString(value)
        default: return jsonString(value)
        }
    }

    static func jsonString(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case "\u{8}": result += "\\b"
            case "\u{C}": result += "\\f"
            case let control where control.value < 0x20:
                result += String(format: "\\u%04x", control.value)
            default:
                result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }

    /// A number JSON reads as one: `-12`, `3.50`, `1e+20`; not NaN or Infinity.
    static func isJSONNumber(_ text: String) -> Bool {
        var units = Array(text.utf8)[...]
        if units.first == UInt8(ascii: "-") { units = units.dropFirst() }
        let digits = units.prefix { (48...57).contains($0) }
        guard !digits.isEmpty, digits.count == 1 || digits.first != UInt8(ascii: "0") else { return false }
        units = units.dropFirst(digits.count)
        if units.first == UInt8(ascii: ".") {
            units = units.dropFirst()
            let fraction = units.prefix { (48...57).contains($0) }.count
            guard fraction > 0 else { return false }
            units = units.dropFirst(fraction)
        }
        if let first = units.first, first == UInt8(ascii: "e") || first == UInt8(ascii: "E") {
            units = units.dropFirst()
            if let sign = units.first, sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-") { units = units.dropFirst() }
            let exponent = units.prefix { (48...57).contains($0) }.count
            guard exponent > 0 else { return false }
            units = units.dropFirst(exponent)
        }
        return units.isEmpty
    }

    // MARK: SQL, Markdown and HTML

    private static func sqlValue(_ value: String?, _ kind: ValueKind) -> String {
        guard let value else { return "NULL" }
        switch kind {
        case .number where isJSONNumber(value): return value
        case .boolean where ["t", "true"].contains(value): return "true"
        case .boolean where ["f", "false"].contains(value): return "false"
        default: return PGValues.literal(value)
        }
    }

    private static func markdownCell(_ text: String) -> String {
        text.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\r\n", with: "<br>")
            .replacingOccurrences(of: "\n", with: "<br>").replacingOccurrences(of: "\r", with: "<br>")
    }

    private static func html(_ text: String) -> String {
        var result = ""
        for character in text {
            switch character {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&#39;"
            case "\r\n", "\n", "\r": result += "<br>"
            default: result.append(character)
            }
        }
        return result
    }
}

/// JSON text indented two spaces a level, its strings and numbers kept exactly as written.
enum JSONIndenter {
    /// The JSON indented as if it started `level` levels deep (its first line isn't indented), or nil when it isn't
    /// JSON.
    static func indented(_ text: String, level: Int) -> String? {
        let units = Array(text.utf8)
        var index = 0
        var output: [UInt8] = []
        var depth = level
        var stack: [UInt8] = []
        var expectsValue = true
        func newline(_ depth: Int) {
            output.append(UInt8(ascii: "\n"))
            output.append(contentsOf: Array(repeating: UInt8(ascii: " "), count: depth * 2))
        }
        func skipSpace() {
            while index < units.count, [9, 10, 13, 32].contains(units[index]) { index += 1 }
        }
        skipSpace()
        guard index < units.count else { return nil }
        while index < units.count {
            let unit = units[index]
            switch unit {
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                guard expectsValue else { return nil }
                stack.append(unit)
                output.append(unit)
                index += 1
                skipSpace()
                let closing = unit == UInt8(ascii: "{") ? UInt8(ascii: "}") : UInt8(ascii: "]")
                if index < units.count, units[index] == closing {
                    output.append(closing)
                    stack.removeLast()
                    index += 1
                    expectsValue = false
                    skipSpace()
                    continue
                }
                depth += 1
                newline(depth)
                expectsValue = true
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                guard let open = stack.popLast(), (open == UInt8(ascii: "{")) == (unit == UInt8(ascii: "}")), !expectsValue else { return nil }
                depth -= 1
                newline(depth)
                output.append(unit)
                index += 1
                expectsValue = false
            case UInt8(ascii: ","):
                guard !expectsValue, !stack.isEmpty else { return nil }
                output.append(unit)
                newline(depth)
                index += 1
                expectsValue = true
            case UInt8(ascii: ":"):
                guard stack.last == UInt8(ascii: "{") else { return nil }
                output.append(contentsOf: Array(": ".utf8))
                index += 1
                expectsValue = true
            case UInt8(ascii: "\""):
                let start = index
                index += 1
                while index < units.count, units[index] != UInt8(ascii: "\"") {
                    index += units[index] == UInt8(ascii: "\\") ? 2 : 1
                }
                guard index < units.count else { return nil }
                index += 1
                output.append(contentsOf: units[start..<index])
                expectsValue = false
            default:
                let start = index
                while index < units.count, !Array("{}[],:\" \t\r\n".utf8).contains(units[index]) { index += 1 }
                guard index > start else { return nil }
                output.append(contentsOf: units[start..<index])
                expectsValue = false
            }
            skipSpace()
        }
        guard stack.isEmpty else { return nil }
        return String(decoding: output, as: UTF8.self)
    }
}
