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
