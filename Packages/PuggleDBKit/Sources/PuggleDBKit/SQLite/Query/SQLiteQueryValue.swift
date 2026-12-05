import Foundation

/// A value as SQLite's builder and row writers write it, read from its text by its column's type.
///
/// SQLite keeps each value's own storage class whatever the column's type, so the text decides as SQL literals would:
/// a number is a number in a column of numbers (INTEGER, REAL, NUMERIC and its kinds), in a BLOB column and in a column
/// without a type; true and false are 1 and 0 in a BOOLEAN column; `0x…` is a blob in a BLOB column and a column
/// without a type; JSON in a JSONB column becomes JSONB (`jsonb(…)`) when it's stored; everything else, and everything
/// in a TEXT column, is text.
enum SQLiteQueryValue: Hashable, Sendable {
    case null
    case integer(String)
    case real(String)
    case text(String)
    /// `0x` and hex digits.
    case blob(String)
    /// JSON text stored as JSONB.
    case jsonb(String)

    /// The value `text` stands for in a column of `type` (nil for one whose type isn't known). `storing` is for values
    /// written into a column; a value compared with what's stored (a row's key) is never made JSONB.
    init(_ text: String?, type: RelationalColumnType?, storing: Bool = true) {
        guard let text else {
            self = .null
            return
        }
        if let type, SQLiteValueSemantics.isJSONB(type) {
            self = SQLiteNames.hexDigits(text) != nil ? .blob(text) : storing ? .jsonb(text) : .text(text)
            return
        }
        switch type?.category ?? .other {
        case .integer, .decimal, .floatingPoint, .money:
            self = Self.number(text) ?? .text(text)
        case .boolean:
            self = SQLiteLiterals.boolean(text).map(Self.integer) ?? Self.number(text) ?? .text(text)
        case .binary, .other:
            self = Self.number(text) ?? (SQLiteNames.hexDigits(text) != nil ? .blob(text) : .text(text))
        default:
            self = .text(text)
        }
    }

    /// A number as SQLite reads it, when the text is one (`42`, `-1.5`, `1e-07`, `inf`).
    static func number(_ text: String) -> SQLiteQueryValue? {
        guard let number = SQLiteLiterals.number(text) else { return nil }
        return Int64(number) != nil ? .integer(number) : .real(number)
    }

    /// The value as a literal: `NULL`, a number bare, `'text'`, `X'00FF'`, `jsonb('{…}')`.
    var literal: String {
        switch self {
        case .null: "NULL"
        case .integer(let text), .real(let text): text
        case .text(let text): SQLiteNames.literal(text)
        case .blob(let text): SQLiteNames.blobLiteral(text) ?? SQLiteNames.literal(text)
        case .jsonb(let text): "jsonb(" + SQLiteNames.literal(text) + ")"
        }
    }

    /// Where the value goes in a statement sent with parameters: `?`, or `jsonb(?)` for JSON stored as JSONB.
    var placeholder: String {
        if case .jsonb = self { return "jsonb(?)" }
        return "?"
    }

    /// The parameter the value is sent as, typed so it's bound with its storage class.
    var parameter: RelationalParameter {
        switch self {
        case .null: RelationalParameter(value: nil)
        case .integer(let text): RelationalParameter(value: text, type: RelationalColumnType(name: "INTEGER", category: .integer))
        case .real(let text): RelationalParameter(value: text, type: RelationalColumnType(name: "REAL", category: .floatingPoint))
        case .blob(let text): RelationalParameter(value: text, type: RelationalColumnType(name: "BLOB", category: .binary))
        case .text(let text), .jsonb(let text): RelationalParameter(value: text, type: RelationalColumnType(name: "TEXT", category: .text))
        }
    }
}
