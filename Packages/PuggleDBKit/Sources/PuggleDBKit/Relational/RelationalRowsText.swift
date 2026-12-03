import Foundation

/// Rows written out as text for the pasteboard or a quick export, whatever the database: CSV, TSV, JSON, Markdown or an
/// HTML table. SQL INSERTs are the dialect’s to write (`RelationalQueryWriting.insertStatements`).
///
/// CSV follows RFC 4180: commas between cells, CRLF between records, a cell in double quotes (a quote in it doubled)
/// when it holds a comma, a quote or a line break; NULL is an empty cell and an empty string `""`. TSV has tabs and
/// LF, quoting the same way the cells that hold a tab, a quote or a line break, so spreadsheets read them back. JSON is
/// an array of objects, two spaces to a level: numbers and booleans as such, JSON values as the JSON they are
/// (indented to fit), NULL as null, everything else a string. Markdown is a table with pipes escaped and line breaks as
/// `<br>`, numbers aligned right; HTML is a table with its text escaped. Both write NULL as `NULL`, and a Markdown table
/// always has its header row.
///
/// Text is escaped scalar by scalar: a combining mark joins the character before it, which would hide a quote or a pipe
/// from a search by characters, though whatever reads the text sees it.
public enum RelationalRowsText {
    /// The text formats rows can be written in.
    public enum Format: String, Hashable, Sendable, CaseIterable {
        case csv, tsv, json, markdown, html
    }

    /// What a column’s values are, for JSON and alignment.
    public enum ValueKind: Hashable, Sendable {
        /// Written bare in JSON when the text is a JSON number, and aligned right.
        case number
        /// `t`, `true` and `1` written as true, `f`, `false` and `0` as false.
        case boolean
        /// The value is JSON text, written as itself.
        case json
        case text
    }

    /// The rows in `format`, each value as its text. `includesHeader` is for CSV, TSV and HTML.
    public static func text(columns: [RelationalColumn], rows: [RelationalRow], format: Format, includesHeader: Bool = true) -> String {
        text(names: columns.map(\.name), kinds: columns.map { kind(of: $0.type.category) }, rows: rows, format: format, includesHeader: includesHeader)
    }

    /// How a category’s values are written: numbers and money as numbers, booleans, JSON, and the rest as text.
    public static func kind(of category: RelationalValueCategory) -> ValueKind {
        switch category {
        case .integer, .decimal, .floatingPoint, .money: .number
        case .boolean: .boolean
        case .json: .json
        default: .text
        }
    }

    /// The rows in `format`, for columns named `names` whose values are `kinds`.
    static func text(names: [String], kinds: [ValueKind], rows: [RelationalRow], format: Format, includesHeader: Bool) -> String {
        switch format {
        case .csv:
            var records = includesHeader ? [names.map { csvCell($0, separator: ",") }.joined(separator: ",")] : []
            records += rows.map { row in names.indices.map { csvCell(cell(row, $0), separator: ",") }.joined(separator: ",") }
            return records.joined(separator: "\r\n")
        case .tsv:
            var records = includesHeader ? [names.map { csvCell($0, separator: "\t") }.joined(separator: "\t")] : []
            records += rows.map { row in names.indices.map { csvCell(cell(row, $0), separator: "\t") }.joined(separator: "\t") }
            return records.joined(separator: "\n")
        case .json:
            return json(names: names, kinds: kinds, rows: rows)
        case .markdown:
            func line(_ cells: [String]) -> String { "| " + cells.joined(separator: " | ") + " |" }
            var lines = [line(names.map(markdownCell)), line(kinds.map { $0 == .number ? "---:" : "---" })]
            lines += rows.map { row in line(names.indices.map { cell(row, $0).map(markdownCell) ?? "NULL" }) }
            return lines.joined(separator: "\n")
        case .html:
            var lines = ["<table>"]
            if includesHeader {
                lines += ["  <thead>", "    <tr>" + names.map { "<th>" + html($0) + "</th>" }.joined() + "</tr>", "  </thead>"]
            }
            lines.append("  <tbody>")
            lines += rows.map { row in "    <tr>" + names.indices.map { "<td>" + (cell(row, $0).map(html) ?? "NULL") + "</td>" }.joined() + "</tr>" }
            lines += ["  </tbody>", "</table>"]
            return lines.joined(separator: "\n")
        }
    }

    private static func cell(_ row: RelationalRow, _ index: Int) -> String? {
        row.indices.contains(index) ? row[index] : nil
    }

    // MARK: CSV and TSV

    private static func csvCell(_ value: String?, separator: Unicode.Scalar) -> String {
        guard let value else { return "" }
        let needsQuotes = value.isEmpty || value.unicodeScalars.contains { $0 == separator || $0 == "\"" || $0 == "\r" || $0 == "\n" }
        guard needsQuotes else { return value }
        var quoted = "\"".unicodeScalars
        for scalar in value.unicodeScalars {
            if scalar == "\"" { quoted.append(scalar) }
            quoted.append(scalar)
        }
        quoted.append("\"")
        return String(quoted)
    }

    // MARK: JSON

    private static func json(names: [String], kinds: [ValueKind], rows: [RelationalRow]) -> String {
        guard !rows.isEmpty else { return "[]" }
        // Keys are the columns' names, made distinct.
        var seen: [String: Int] = [:]
        let keys = names.map { name -> String in
            let count = (seen[name] ?? 0) + 1
            seen[name] = count
            return count == 1 ? name : name + "_\(count)"
        }
        let objects = rows.map { row -> String in
            guard !names.isEmpty else { return "  {}" }
            let members = names.indices.map { index in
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
        case .boolean where ["t", "true", "1"].contains(value): return "true"
        case .boolean where ["f", "false", "0"].contains(value): return "false"
        case .json: return JSONIndenter.indented(value, level: indent) ?? jsonString(value)
        default: return jsonString(value)
        }
    }

    /// A JSON string literal for `text`, with quotes, backslashes and control characters escaped.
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

    // MARK: Markdown and HTML

    private static func markdownCell(_ text: String) -> String {
        escaped(text) { $0 == "|" ? "\\|" : nil }
    }

    private static func html(_ text: String) -> String {
        escaped(text) { scalar in
            switch scalar {
            case "&": "&amp;"
            case "<": "&lt;"
            case ">": "&gt;"
            case "\"": "&quot;"
            case "'": "&#39;"
            default: nil
            }
        }
    }

    /// The text with each scalar `escape` answers replaced, and each line break as `<br>`.
    private static func escaped(_ text: String, _ escape: (Unicode.Scalar) -> String?) -> String {
        var result = String.UnicodeScalarView()
        var previous: Unicode.Scalar?
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\n" where previous == "\r": break
            case "\r", "\n": result.append(contentsOf: "<br>".unicodeScalars)
            default:
                if let replacement = escape(scalar) { result.append(contentsOf: replacement.unicodeScalars) } else { result.append(scalar) }
            }
            previous = scalar
        }
        return String(result)
    }
}

/// JSON text indented two spaces a level, its strings and numbers kept exactly as written.
enum JSONIndenter {
    /// The JSON indented as if it started `level` levels deep (its first line isn’t indented), or nil when it isn’t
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
