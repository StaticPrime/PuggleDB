import Foundation

/// Finding, doubling and escaping the marks that end a name or a string in SQL, one Unicode scalar at a time, as the
/// servers read them.
///
/// Swift compares whole characters: a quote with a combining mark after it (or after a character that joins the next one)
/// is one character with it, and isn’t equal to the quote. Code that compares characters, or calls
/// `replacingOccurrences`, leaves such a quote as it is, and the server, which sees the quote and the mark apart, ends the
/// name or the string there and runs what follows.
public enum ScalarText {
    /// `text` with every `mark` (a quote, a bracket, a backslash) written twice.
    public static func doubling(_ mark: Unicode.Scalar, in text: String) -> String {
        rewriting(text) { $0 == mark ? String(mark) + String(mark) : nil }
    }

    /// `text` with every doubled `mark` written once; a single one stays.
    static func undoubling(_ mark: Unicode.Scalar, in text: String) -> String {
        var result = String.UnicodeScalarView()
        let scalars = Array(text.unicodeScalars)
        var index = 0
        while index < scalars.count {
            result.append(scalars[index])
            index += scalars[index] == mark && index + 1 < scalars.count && scalars[index + 1] == mark ? 2 : 1
        }
        return String(result)
    }

    /// `text` with every `mark` written as `spelling`.
    static func replacing(_ mark: Unicode.Scalar, with spelling: String, in text: String) -> String {
        rewriting(text) { $0 == mark ? spelling : nil }
    }

    /// Whether `text` holds `mark` as a scalar of its own, with or without a mark joined to it.
    public static func contains(_ mark: Unicode.Scalar, in text: String) -> Bool {
        text.unicodeScalars.contains(mark)
    }

    /// What a quoted name or text stands for: without `open` at its start and `close` at its end (each taken off only
    /// when it’s there), each doubled `close` made one.
    static func unquoted(_ written: String, open: Unicode.Scalar, close: Unicode.Scalar) -> String {
        var scalars = written.unicodeScalars[...]
        if scalars.first == open { scalars.removeFirst() }
        if scalars.last == close { scalars.removeLast() }
        return undoubling(close, in: String(scalars))
    }

    /// `text` with each scalar that `spelling` gives one for written that way, and the rest as they are.
    static func rewriting(_ text: String, _ spelling: (Unicode.Scalar) -> String?) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if let spelled = spelling(scalar) {
                result.append(contentsOf: spelled.unicodeScalars)
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }
}
