import Foundation

/// How a value's text reads in a table cell (`PGValues.display`).
enum PGValueDisplay {
    static func display(_ text: String, type: PGType, limit: Int) -> String {
        switch type.category {
        case .boolean:
            if text == "t" { return "true" }
            if text == "f" { return "false" }
        case .binary:
            if text.hasPrefix("\\x") { return cut(text, limit: limit, replacingNewlines: false) }
            if let bytes = PGByteaText.bytes(text) { return PGByteaText.hex(bytes, limit: limit) }
        case .json:
            return cut(PGJSONText.oneLine(text), limit: limit, replacingNewlines: true)
        default:
            break
        }
        return cut(text, limit: limit, replacingNewlines: true)
    }

    /// The first `limit` characters (all of them when `limit` isn't positive) with "…" when there were more, each line
    /// break as "⏎".
    static func cut(_ text: String, limit: Int, replacingNewlines: Bool) -> String {
        var shown = Substring(text)
        var wasCut = false
        if limit > 0, let end = text.index(text.startIndex, offsetBy: limit, limitedBy: text.endIndex), end < text.endIndex {
            shown = text[..<end]
            wasCut = true
        }
        var result = replacingNewlines && shown.contains(where: \.isNewline)
            ? String(shown.map { $0.isNewline ? "⏎" : $0 })
            : String(shown)
        if wasCut { result += "…" }
        return result
    }
}
