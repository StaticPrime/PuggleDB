import Foundation
@testable import PuggleDBKit

// Shared by the MySQL syntax suites; add to it rather than writing another.

/// Helpers for testing MySQL’s lexer, scripts, statements and the rest of the syntax layer.
enum MySQLSyntaxTesting {
    /// The dialect the tests use, as an editor that isn’t connected has it (MySQL’s default SQL mode).
    static let dialect = MySQLDialect(server: nil)

    /// A dialect for a server whose session has this `sql_mode`.
    static func dialect(sqlMode: String) -> MySQLDialect {
        MySQLDialect(server: MySQLServerInfo(versionString: "8.0.42", sqlMode: sqlMode))
    }

    /// The tokens of a text as (kind, text) pairs, comments, markers and directives included.
    static func tokens(_ text: String, mode: MySQLSyntaxMode = MySQLSyntaxMode()) -> [(MySQLToken.Kind, String)] {
        let split = MySQLSplit(text, mode: mode)
        return split.source.tokens.map { ($0.kind, split.source.text(of: $0)) }
    }

    /// The colored tokens of a text as (kind, text) pairs.
    static func colors(_ text: String, dialect: MySQLDialect = dialect) -> [(RelationalTokenKind, String)] {
        let units = Array(text.utf16)
        return dialect.tokens(in: text).map { token in
            (token.kind, String(decoding: units[token.range.location..<NSMaxRange(token.range)], as: UTF16.self))
        }
    }

    /// The kind a word gets when colored in `text` (its first occurrence, or its `occurrence`th from 1).
    static func color(of word: String, in text: String, occurrence: Int = 1) -> RelationalTokenKind? {
        let matches = colors(text).filter { $0.1 == word }
        return matches.count >= occurrence ? matches[occurrence - 1].0 : nil
    }

    /// The texts of a script’s statements, as the editor splits it.
    static func statementTexts(_ script: String) -> [String] {
        dialect.statements(in: script).map(\.text)
    }

    /// A script’s statements’ texts, as they’re sent.
    static func batchTexts(_ script: String, options: MySQLScriptOptions = MySQLScriptOptions()) throws -> [String] {
        try MySQLScript(script, options: options).statements.map(\.text)
    }

    /// The error reading a script throws, or nil.
    static func scriptError(_ script: String, options: MySQLScriptOptions = MySQLScriptOptions()) -> MySQLScriptError? {
        do {
            _ = try MySQLScript(script, options: options)
            return nil
        } catch {
            return error
        }
    }

    /// The UTF-16 offset of the first `marker` in `text`.
    static func offset(of marker: String, in text: String) -> Int {
        guard let range = text.range(of: marker) else { return -1 }
        return text.utf16.distance(from: text.utf16.startIndex, to: range.lowerBound.samePosition(in: text.utf16) ?? text.utf16.startIndex)
    }

    /// The text of a UTF-16 range of `text`.
    static func text(_ range: NSRange, in text: String) -> String {
        (text as NSString).substring(with: range)
    }
}
