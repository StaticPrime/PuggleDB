import Foundation
@testable import PuggleDBKit

// Shared by the SQL Server syntax suites; add to it rather than writing another.

/// Helpers for testing T-SQL’s lexer, batches, statements and the rest of the syntax layer.
enum SyntaxTesting {
    /// The dialect the tests use, as an editor that isn’t connected has it.
    static let dialect = SQLServerDialect(server: nil)

    /// The texts of a script’s top-level statements, white space at their ends trimmed.
    static func statementTexts(_ script: String) -> [String] {
        dialect.statements(in: script).map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// The tokens of a text as (kind, text) pairs, comments and directives included.
    static func tokens(_ text: String, clientCommands: Bool = true) -> [(TSQLToken.Kind, String)] {
        let source = TSQLSource(text, clientCommands: clientCommands)
        return source.tokens.map { ($0.kind, source.text(of: $0)) }
    }

    /// The colored tokens of a text as (kind, text) pairs.
    static func colors(_ text: String) -> [(RelationalTokenKind, String)] {
        let units = Array(text.utf16)
        return dialect.tokens(in: text).map { token in
            (token.kind, String(decoding: units[token.range.location..<NSMaxRange(token.range)], as: UTF16.self))
        }
    }

    /// The kind a word gets when colored in `text` (its first occurrence).
    static func color(of word: String, in text: String) -> RelationalTokenKind? {
        colors(text).first { $0.1 == word }?.0
    }

    /// A script’s batches’ texts.
    static func batchTexts(_ script: String, options: SQLServerScriptOptions = SQLServerScriptOptions()) throws -> [String] {
        try SQLServerScript(script, options: options).batches.map(\.text)
    }

    /// The error reading a script throws, or nil.
    static func scriptError(_ script: String, options: SQLServerScriptOptions = SQLServerScriptOptions()) -> SQLServerScriptError? {
        do {
            _ = try SQLServerScript(script, options: options)
            return nil
        } catch {
            return error
        }
    }

    /// Runs a batch on a connection and returns the errors the server sent, leaving out the error numbers given.
    static func errors(running sql: String, on connection: any RelationalConnection, ignoring numbers: Set<Int> = []) async throws -> [RelationalMessage] {
        var errors: [RelationalMessage] = []
        for try await event in connection.run(sql) {
            if case .message(let message) = event, message.isError, !numbers.contains(message.number ?? -1) { errors.append(message) }
        }
        return errors
    }

    /// The UTF-16 offset of the first `marker` in `text`.
    static func offset(of marker: String, in text: String) -> Int {
        guard let range = text.range(of: marker) else { return -1 }
        return text.utf16.distance(from: text.utf16.startIndex, to: range.lowerBound.samePosition(in: text.utf16) ?? text.utf16.startIndex)
    }
}

/// Text whose marks (a bracket, a quote, a percent sign…) Swift joins to the character beside them, so comparing
/// characters misses them while the server, which reads UTF-16 units, doesn’t. A `"` or `\` before an accent inside
/// `#expect(…)`’s own text doesn’t compile, so tests build such text from these.
enum SQLServerJoinedMarks {
    /// A combining accent: it joins the character before it.
    static let accent = "\u{301}"
    /// A sign that joins the character after it.
    static let sign = "\u{600}"
    /// A letter that joins the character after it.
    static let letter = "\u{D4E}"

    /// Texts with `mark` alone and in each way Swift joins it to its neighbors (an accent after it, a sign or a letter
    /// before it), and texts that start or end with a character that joins what’s written around them.
    static func texts(with mark: String) -> [String] {
        ["x" + mark + "y", "x" + mark + accent + "y", "x" + sign + mark + "y", "x" + letter + mark + "y", mark + mark + accent, mark + accent, sign + mark,
         accent + "x", "x" + sign, accent + mark + sign]
    }

    /// A text’s scalars, for comparing exactly: `==` takes canonically equivalent texts for the same.
    static func scalars(_ text: String?) -> [UInt32]? {
        text?.unicodeScalars.map(\.value)
    }

    /// `text` with each `mark` written twice.
    static func doubling(_ mark: Unicode.Scalar, in text: String) -> String {
        text.unicodeScalars.map { $0 == mark ? String($0) + String($0) : String($0) }.joined()
    }

    /// `text` between `open` and `close` with each `close` in it doubled, as the server needs a name or a string written.
    static func written(_ text: String, open: String, close: Unicode.Scalar) -> String {
        open + doubling(close, in: text) + String(close)
    }

    /// What the server reads `[name]`, `"name"`, `'text'` or `N'text'` as, one UTF-16 unit after another; nil when it
    /// ends before `sql` does (what follows would run as SQL), or doesn’t end.
    static func serverReads(_ sql: String) -> String? {
        var units = Array(sql.utf16)[...]
        if units.first == 0x4E { units.removeFirst() }
        let close: UInt16
        switch units.popFirst() {
        case 0x5B: close = 0x5D
        case 0x22: close = 0x22
        case 0x27: close = 0x27
        default: return nil
        }
        var text: [UInt16] = []
        while let unit = units.popFirst() {
            if unit == close {
                guard units.first == close else { return units.isEmpty ? String(decoding: text, as: UTF16.self) : nil }
                units.removeFirst()
            }
            text.append(unit)
        }
        return nil
    }

    /// The text a LIKE pattern of T-SQL matches, reading `[%]`, `[_]` and `[[]` as the characters; nil when it holds a
    /// wildcard.
    static func literalLike(_ pattern: String) -> String? {
        var scalars = Array(pattern.unicodeScalars)[...]
        var text = String.UnicodeScalarView()
        while let scalar = scalars.popFirst() {
            switch scalar {
            case "%", "_":
                return nil
            case "[":
                guard let inner = scalars.popFirst(), scalars.popFirst() == "]" else { return nil }
                text.append(inner)
            default:
                text.append(scalar)
            }
        }
        return String(text)
    }
}
