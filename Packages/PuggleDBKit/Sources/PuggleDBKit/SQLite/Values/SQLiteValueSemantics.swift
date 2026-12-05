import Foundation

/// How SQLite's values show, compare, check and edit in the shared grids and editors, from their text (see
/// `SQLiteValueModel`: INTEGER digits, REAL's shortest text, TEXT as stored, BLOB as `0x` and hex).
///
/// SQLite keeps each value's own storage class whatever the column's declared type, so a column's type only hints:
/// - A column declared JSONB shows its blobs as the JSON they hold, and edits them as that JSON (the row writer turns it
///   back into JSONB); JSON text is shown on one line and edited laid out.
/// - Values sort as SQLite sorts them: numbers by value before text (by code point, as the BINARY collation does) before
///   blobs (byte by byte); a TEXT column's values are all text. NULLs come last.
/// - Little is refused before SQLite sees it, since it stores what a column's type doesn't expect as it is: text that
///   starts like a blob in a BLOB column but isn't one, and a BOOLEAN that isn't a number, true or false.
public struct SQLiteValueSemantics: RelationalValueSemantics {
    public init() {}

    public func display(_ text: String, type: RelationalColumnType, limit: Int) -> String {
        if SQLiteValueSemantics.isJSONB(type), let json = SQLiteValueModel.bytes(ofHex: text).flatMap(SQLiteJSONB.text) {
            return Self.cut(json, limit: limit, replacingNewlines: true)
        }
        switch type.category {
        case .binary: return Self.cut(text, limit: limit, replacingNewlines: false)
        case .json: return Self.cut(RelationalJSONText.oneLine(text), limit: limit, replacingNewlines: true)
        default: return Self.cut(text, limit: limit, replacingNewlines: true)
        }
    }

    public func compare(_ lhs: String?, _ rhs: String?, type: RelationalColumnType) -> ComparisonResult {
        switch (lhs, rhs) {
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedDescending
        case (_, nil): return .orderedAscending
        case let (lhs?, rhs?):
            let affinity = SQLiteColumnTypes.affinity(of: type)
            let left = Self.sortKey(lhs, affinity: affinity, category: type.category)
            let right = Self.sortKey(rhs, affinity: affinity, category: type.category)
            return Self.compare(left, right)
        }
    }

    public func problem(with text: String, for type: RelationalColumnType) -> String? {
        if type.category == .binary, text.hasPrefix("0x") || text.hasPrefix("0X"), SQLiteValueModel.bytes(ofHex: text) == nil {
            return "“\(Self.cut(text, limit: 40, replacingNewlines: true))” isn’t a blob: write 0x and pairs of hex digits (0x00FF), or plain text."
        }
        if type.category == .boolean {
            let word = text.trimmingCharacters(in: .whitespaces).lowercased()
            guard !["true", "false"].contains(word), Int64(word) == nil else { return nil }
            return "A BOOLEAN holds 1 for true and 0 for false: write 1, 0, true or false."
        }
        return nil
    }

    public func editingText(_ text: String?, type: RelationalColumnType) -> String {
        guard let text else { return "" }
        if Self.isJSONB(type), let json = SQLiteValueModel.bytes(ofHex: text).flatMap(SQLiteJSONB.text) { return RelationalJSONText.pretty(json) }
        return type.category == .json ? RelationalJSONText.pretty(text) : text
    }

    public func bytes(of text: String, type: RelationalColumnType) -> Data? {
        SQLiteValueModel.bytes(ofHex: text).map { Data($0) }
    }

    public func text(ofBytes data: Data, type: RelationalColumnType) -> String {
        data.withUnsafeBytes { SQLiteValueModel.hex($0) }
    }

    // MARK: Helpers

    /// Whether a column is declared JSONB, so its blobs are SQLite's binary JSON.
    static func isJSONB(_ type: RelationalColumnType) -> Bool {
        type.name.uppercased().contains("JSONB")
    }

    /// The first `limit` characters (all of them when `limit` isn't positive) with "…" when there were more, each line
    /// break as "⏎" when `replacingNewlines`.
    static func cut(_ text: String, limit: Int, replacingNewlines: Bool) -> String {
        var shown = Substring(text)
        var wasCut = false
        if limit > 0, let end = text.index(text.startIndex, offsetBy: limit, limitedBy: text.endIndex), end < text.endIndex {
            shown = text[..<end]
            wasCut = true
        }
        var result = replacingNewlines && shown.contains(where: \.isNewline) ? String(shown.map { $0.isNewline ? "⏎" : $0 }) : String(shown)
        if wasCut { result += "…" }
        return result
    }

    /// A value's place in SQLite's order: its storage class as far as its text and its column tell, and what it's
    /// compared by within it.
    enum SortKey {
        case integer(Int64)
        case real(Double)
        case text(String)
        case blob(String)

        var rank: Int {
            switch self {
            case .integer, .real: 0
            case .text: 1
            case .blob: 2
            }
        }
    }

    static func sortKey(_ text: String, affinity: SQLiteValueModel.Affinity?, category: RelationalValueCategory) -> SortKey {
        if affinity == .text { return .text(text) }
        if let integer = Int64(text) { return .integer(integer) }
        if text == "inf" { return .real(.infinity) }
        if text == "-inf" { return .real(-.infinity) }
        if let real = Double(text), real.isFinite, text.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) || ".eE+-".unicodeScalars.contains($0) }) {
            return .real(real)
        }
        if category == .binary || affinity == nil || affinity == .blob || category == .other, text.hasPrefix("0x"), SQLiteValueModel.bytes(ofHex: text) != nil {
            return .blob(text.uppercased())
        }
        return .text(text)
    }

    static func compare(_ lhs: SortKey, _ rhs: SortKey) -> ComparisonResult {
        guard lhs.rank == rhs.rank else { return lhs.rank < rhs.rank ? .orderedAscending : .orderedDescending }
        func order<T: Comparable>(_ one: T, _ other: T) -> ComparisonResult { one < other ? .orderedAscending : one > other ? .orderedDescending : .orderedSame }
        switch (lhs, rhs) {
        case let (.integer(one), .integer(other)): return order(one, other)
        case let (.integer(one), .real(other)): return order(Double(one), other)
        case let (.real(one), .integer(other)): return order(one, Double(other))
        case let (.real(one), .real(other)): return order(one, other)
        case let (.text(one), .text(other)), let (.blob(one), .blob(other)):
            if one.utf8.elementsEqual(other.utf8) { return .orderedSame }
            return one.utf8.lexicographicallyPrecedes(other.utf8) ? .orderedAscending : .orderedDescending
        default: return .orderedSame
        }
    }
}
