import Foundation

/// Values written as SQLite literals, by their column's type.
enum SQLiteLiterals {
    /// See `SQLiteDialect.typedLiteral(_:type:)`.
    static func literal(_ text: String?, type: RelationalColumnType) -> String {
        guard let text else { return "NULL" }
        if SQLiteValueSemantics.isJSONB(type) {
            return SQLiteNames.blobLiteral(text) ?? "jsonb(" + SQLiteNames.literal(text) + ")"
        }
        switch type.category {
        case .integer, .decimal, .floatingPoint, .money:
            return number(text) ?? SQLiteNames.literal(text)
        case .boolean:
            return boolean(text) ?? number(text) ?? SQLiteNames.literal(text)
        case .binary:
            return SQLiteNames.blobLiteral(text) ?? SQLiteNames.literal(text)
        default:
            return SQLiteNames.literal(text)
        }
    }

    /// A number as SQLite reads it, when the text is one: `42`, `-1.5`, `1e-07`; `inf` and `-inf` as `9e999` and
    /// `-9e999`.
    static func number(_ text: String) -> String? {
        if text == "inf" || text == "Infinity" { return "9e999" }
        if text == "-inf" || text == "-Infinity" { return "-9e999" }
        if Int64(text) != nil { return text }
        guard let value = Double(text), value.isFinite, !text.isEmpty,
              text.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) || ".eE+-".unicodeScalars.contains($0) }),
              text.first != "+", text.first != "." || text.count > 1 else { return nil }
        return text.hasPrefix(".") ? "0" + text : text.hasPrefix("-.") ? "-0" + text.dropFirst() : text
    }

    /// 1 or 0 for the words true and false (any case).
    static func boolean(_ text: String) -> String? {
        switch text.trimmingCharacters(in: .whitespaces).lowercased() {
        case "true": "1"
        case "false": "0"
        default: nil
        }
    }
}
