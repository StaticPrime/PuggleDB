import Foundation

/// A statement's text and tokens, for making errors that say where they are and for writing an expression's SQL out as
/// a column's name.
struct SQLSource: Sendable {
    let text: String
    let units: [UInt16]
    /// Every token, comments included.
    let tokens: [SQLToken]

    init(_ text: String) {
        self.text = text
        units = Array(text.utf16)
        tokens = SQLLexer.tokens(in: text)
    }

    /// The tokens the parser reads: everything but comments.
    var significantTokens: [SQLToken] { tokens.filter { $0.kind != .comment } }

    /// The text of a UTF-16 range, as written.
    func text(of range: NSRange) -> String {
        let lower = min(max(range.location, 0), units.count)
        let upper = min(max(NSMaxRange(range), lower), units.count)
        return String(decoding: units[lower..<upper], as: UTF16.self)
    }

    /// The SQL of a range with its comments left out and each run of spaces and line breaks made one space:
    /// `COUNT( * )` stays as written, a line break between words becomes a space.
    func normalizedText(of range: NSRange) -> String {
        var result = ""
        var previousEnd: Int?
        for token in tokens where token.kind != .comment && token.range.location >= range.location && NSMaxRange(token.range) <= NSMaxRange(range) {
            if let previousEnd, token.range.location > previousEnd { result += " " }
            result += text(of: token.range)
            previousEnd = NSMaxRange(token.range)
        }
        return result
    }

    /// An error at a range: its 1-based line, and its column counted in characters, as the editor shows them.
    func error(_ message: String, at range: NSRange) -> SQLError {
        let location = min(max(range.location, 0), units.count)
        let length = min(max(range.length, 0), units.count - location)
        let (line, column) = position(of: location)
        return SQLError(message: message, range: NSRange(location: location, length: length), line: line, column: column)
    }

    /// An error for something missing, at the end of a token (or at the start of the text when there's none).
    func error(_ message: String, after token: SQLToken?) -> SQLError {
        error(message, at: NSRange(location: token.map { NSMaxRange($0.range) } ?? 0, length: 0))
    }

    /// The 1-based line and column (in characters) of a UTF-16 offset. A `\r\n` is one line break.
    func position(of offset: Int) -> (line: Int, column: Int) {
        var line = 1
        var column = 1
        var index = text.startIndex
        let target = String.Index(utf16Offset: min(offset, units.count), in: text)
        while index < target, index < text.endIndex {
            if text[index].isNewline {
                line += 1
                column = 1
            } else {
                column += 1
            }
            index = text.index(after: index)
        }
        return (line, column)
    }
}
