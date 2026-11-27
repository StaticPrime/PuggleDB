import Foundation

/// Why some shell syntax or Extended JSON couldn't be parsed, and where.
///
/// `message` is a sentence fragment in plain words with no final punctuation ("string values
/// need quotes, like "shipped""), so the UI can prefix the field and end the sentence
/// ("Invalid filter at column 11: ….").
public struct ShellSyntaxError: Error, Sendable, Hashable, LocalizedError {
    public var message: String
    /// 1-based line of the problem.
    public var line: Int
    /// 1-based column, counted in characters, for the caret under the echoed text.
    public var column: Int
    /// UTF-16 offset of the problem from the start of the text, for selecting it in a field.
    public var utf16Offset: Int

    public init(message: String, line: Int, column: Int, utf16Offset: Int) {
        self.message = message
        self.line = line
        self.column = column
        self.utf16Offset = utf16Offset
    }

    public var errorDescription: String? {
        line > 1 ? "Line \(line), column \(column): \(message)." : "Column \(column): \(message)."
    }
}
