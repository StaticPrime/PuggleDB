import Foundation
import Testing
@testable import PuggleDBKit

/// Parse errors as the query bar shows them: the text echoed with a caret under the
/// problem, then the message and column. A wrong position puts the caret under the wrong text.
/// Errors positioned at the very end of the text are in `ShellSyntaxEndOfTextErrorTests`.
@Suite("Shell syntax parse errors")
struct ShellSyntaxParserErrorTests {
    struct ErrorCase: Sendable, CustomTestStringConvertible {
        var text: String
        var messageFragment: String
        var column: Int
        var testDescription: String { text.replacingOccurrences(of: "\n", with: "\\n") }
    }

    struct PositionCase: Sendable, CustomTestStringConvertible {
        var name: String
        var text: String
        /// The text the error's UTF-16 offset should point at.
        var problem: String
        var line: Int
        var column: Int
        var utf16Offset: Int
        var testDescription: String { name }
    }

    @Test("An unquoted string value names the fix and points at the value, as in the design mockup: catches a caret under the wrong word")
    func unquotedStringValue() throws {
        let error = try #require(throws: ShellSyntaxError.self) { try ShellSyntax.parseDocument("{ status: shipped }") }
        #expect(error.message == #"string values need quotes, like "shipped""#)
        #expect(error.line == 1)
        #expect(error.column == 11)
        #expect(error.utf16Offset == 10)
    }

    static let multiLineCases: [PositionCase] = [
        PositionCase(
            name: "third line", text: "{\n  status: \"shipped\",\n  total: nope\n}",
            problem: "nope", line: 3, column: 10, utf16Offset: 32
        ),
        PositionCase(
            name: "after a comment line", text: "// open orders\n{ status: open }",
            problem: "open", line: 2, column: 11, utf16Offset: 25
        ),
    ]

    @Test("Multi-line text reports the line, and the column within that line: catches columns counted from the start of the text",
          arguments: multiLineCases)
    func multiLinePositions(_ testCase: PositionCase) throws {
        try expectError(at: testCase)
    }

    static let characterCases: [PositionCase] = [
        PositionCase(
            name: "precomposed é", text: "{ name: \"Jos\u{E9}\", status: shipped }",
            problem: "shipped", line: 1, column: 25, utf16Offset: 24
        ),
        PositionCase(
            name: "e plus a combining accent", text: "{ name: \"Jose\u{301}\", status: shipped }",
            problem: "shipped", line: 1, column: 25, utf16Offset: 25
        ),
        PositionCase(
            name: "emoji outside the BMP", text: "{ note: \"\u{1F4E6}\", status: shipped }",
            problem: "shipped", line: 1, column: 22, utf16Offset: 22
        ),
        PositionCase(
            name: "flag of two regional indicators", text: "{ note: \"\u{1F1EE}\u{1F1F9}\", status: shipped }",
            problem: "shipped", line: 1, column: 22, utf16Offset: 24
        ),
    ]

    @Test("Columns count characters and utf16Offset counts UTF-16 units: catches a caret shifted right after an accent or emoji",
          arguments: characterCases)
    func columnsCountCharacters(_ testCase: PositionCase) throws {
        try expectError(at: testCase)
    }

    @Test("Windows (CRLF) line endings count as line breaks: catches pasted text reporting line 1 and a column past the line's end")
    func crlfLineEndings() throws {
        try expectError(at: PositionCase(
            name: "CRLF", text: "{\r\n  total: nope\r\n}", problem: "nope", line: 2, column: 10, utf16Offset: 12
        ))
    }

    static let errorCases: [ErrorCase] = [
        ErrorCase(text: #"{ note: "left at the door }"#, messageFragment: "missing its closing quote", column: 9),
        ErrorCase(text: "{ note: \"left at\nthe door\" }", messageFragment: "can't continue onto the next line", column: 9),
        ErrorCase(text: "{ a: Foo() }", messageFragment: "unknown function Foo()", column: 6),
        ErrorCase(text: #"{ _id: ObjectId("xyz") }"#, messageFragment: "24 hex digits", column: 8),
        ErrorCase(text: "{ n: NumberInt(3000000000) }", messageFragment: "2,147,483,647", column: 6),
        ErrorCase(text: #"{ at: ISODate("not a date") }"#, messageFragment: #"not "not a date""#, column: 7),
        ErrorCase(text: "{ sku: /^MUG/g }", messageFragment: "the g flag", column: 14),
        ErrorCase(text: #"{ tags: ["a", "b" }"#, messageFragment: "expected , or ]", column: 19),
        ErrorCase(text: "{ a: 1 b: 2 }", messageFragment: "expected , or }", column: 8),
        ErrorCase(text: #"{ status "shipped" }"#, messageFragment: "expected : after the field name status", column: 10),
        ErrorCase(text: "{ a: ) }", messageFragment: #"unexpected ")""#, column: 6),
        ErrorCase(text: "{ a: 1 } x", messageFragment: "after the end", column: 10),
        ErrorCase(text: "{ a: 1 }, { b: 2 }", messageFragment: "after the end", column: 9),
        // A repeated name is refused at its second use: the server would AND the two, the shell keeps the last.
        ErrorCase(text: #"{ status: "a", status: "b" }"#, messageFragment: "status appears twice", column: 16),
        ErrorCase(text: #"{ a: { b: 1, "b": 2 } }"#, messageFragment: "b appears twice", column: 14),
        // A bare name that runs into a character it can't hold is quoted whole, never cut short.
        ErrorCase(text: "{ customer.name: 1 }", messageFragment: #"needs quotes, like "customer.name""#, column: 3),
        ErrorCase(text: "{ order-no: 1 }", messageFragment: #"needs quotes, like "order-no""#, column: 3),
        ErrorCase(text: "{ 1a: 1 }", messageFragment: #"needs quotes, like "1a""#, column: 3),
        ErrorCase(text: "{ a\u{1F4E6}b: 1 }", messageFragment: "needs quotes, like \"a\u{1F4E6}b\"", column: 3),
        ErrorCase(text: "{ status: zo\u{E9} }", messageFragment: "like \"zo\u{E9}\"", column: 11),
    ]

    @Test("Each kind of mistake gets its own message and a caret at its start: catches a generic message or a caret on the wrong token",
          arguments: errorCases)
    func mistakesArePinpointed(_ testCase: ErrorCase) throws {
        let error = try #require(throws: ShellSyntaxError.self) { try ShellSyntax.parseDocument(testCase.text) }
        #expect(error.message.contains(testCase.messageFragment), "message: \(error.message)")
        #expect(error.line == 1)
        #expect(error.column == testCase.column)
        // Everything before these problems is ASCII on the first line, so the offset is the column minus one.
        #expect(error.utf16Offset == testCase.column - 1)
    }

    @Test("A repeated field name is refused by name, quoted when it isn't an identifier: catches the server ANDing both values")
    func repeatedNamesAreRefused() throws {
        let bare = try #require(throws: ShellSyntaxError.self) { try ShellSyntax.parseDocument(#"{ status: "a", status: "b" }"#) }
        #expect(bare.message == "status appears twice")
        let quoted = try #require(throws: ShellSyntaxError.self) { try ShellSyntax.parseDocument(#"{ "a b": 1, 'a b': 2 }"#) }
        #expect(quoted.message == #""a b" appears twice"#)
    }

    @Test("A name with punctuation is reported whole, with the fix: catches \"expected : after the field name customer\"")
    func nameWithPunctuationIsReportedWhole() throws {
        let error = try #require(throws: ShellSyntaxError.self) { try ShellSyntax.parseDocument("{ customer.name: 1 }") }
        #expect(error.message == #"this field name needs quotes, like "customer.name""#)
    }

    @Test("A filter that isn't a document is rejected at column 1: catches 42 or ObjectId(…) being sent to the server as a filter",
          arguments: [#"ObjectId("66f1c0a2e4b0c9a1d2f3e4a5")"#, "42", "[{ a: 1 }]", #"{ $oid: "66f1c0a2e4b0c9a1d2f3e4a5" }"#])
    func topLevelNonDocumentIsRejected(_ text: String) throws {
        let error = try #require(throws: ShellSyntaxError.self) { try ShellSyntax.parseDocument(text) }
        #expect(error.message.contains("expected a document"), "message: \(error.message)")
        #expect(error.line == 1)
        #expect(error.column == 1)
    }

    /// An unquoted value and the word its error should quote: the whole word up to the
    /// punctuation or space that ends it, as unquoted field names are quoted.
    struct UnquotedWordCase: Sendable, CustomTestStringConvertible {
        var text: String
        var word: String
        var column: Int
        var testDescription: String { text }
    }

    static let unquotedWordCases: [UnquotedWordCase] = [
        UnquotedWordCase(text: "{ status: in-progress }", word: "in-progress", column: 11),
        UnquotedWordCase(text: "{ status: in-progress, n: 1 }", word: "in-progress", column: 11),
        UnquotedWordCase(text: "{ host: db.example.net }", word: "db.example.net", column: 9),
        UnquotedWordCase(text: "{ tags: [red-ish] }", word: "red-ish", column: 10),
        UnquotedWordCase(text: "{ status: shipped}", word: "shipped", column: 11),
        UnquotedWordCase(text: "{ status: shipped// note\n}", word: "shipped", column: 11),
        UnquotedWordCase(text: "{ a: b+c }", word: "b+c", column: 6),
    ]

    // Catches: `{ status: in-progress }` suggesting "in" (the word cut at the first character an
    // identifier can't hold), or an unquoted word ever being read as a string.
    @Test("An unquoted value's error quotes the whole word and points at its start", arguments: unquotedWordCases)
    func unquotedValueQuotesTheWholeWord(_ testCase: UnquotedWordCase) throws {
        let error = try #require(throws: ShellSyntaxError.self) { try ShellSyntax.parseDocument(testCase.text) }
        #expect(error.message == "string values need quotes, like \"\(testCase.word)\"")
        #expect(error.column == testCase.column)
    }

    // Catches: a missing line number for errors deep in pasted text, or a description shown as a
    // sentence with no final period.
    @Test("The error description adds the line only past line 1, and ends with a period")
    func errorDescriptionNamesTheLineWhenNeeded() throws {
        let oneLine = try #require(throws: ShellSyntaxError.self) { try ShellSyntax.parseDocument("{ status: shipped }") }
        #expect(oneLine.errorDescription == #"Column 11: string values need quotes, like "shipped"."#)

        let multiLine = try #require(throws: ShellSyntaxError.self) {
            try ShellSyntax.parseDocument("{\n  status: \"shipped\",\n  total: nope\n}")
        }
        #expect(multiLine.errorDescription == #"Line 3, column 10: string values need quotes, like "nope"."#)
    }

    // MARK: Helpers

    private func expectError(at testCase: PositionCase, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let error = try #require(throws: ShellSyntaxError.self, sourceLocation: sourceLocation) {
            try ShellSyntax.parseDocument(testCase.text)
        }
        #expect(error.line == testCase.line, sourceLocation: sourceLocation)
        #expect(error.column == testCase.column, sourceLocation: sourceLocation)
        #expect(error.utf16Offset == testCase.utf16Offset, sourceLocation: sourceLocation)
        let pointedAt = Self.text(of: testCase.text, fromUTF16Offset: error.utf16Offset)
        #expect(pointedAt?.hasPrefix(testCase.problem) == true, "utf16Offset points at \(pointedAt ?? "nothing")", sourceLocation: sourceLocation)
    }

    /// The text from a UTF-16 offset to the end, as a field selection would start; nil when out of range.
    private static func text(of text: String, fromUTF16Offset offset: Int) -> String? {
        let units = Array(text.utf16)
        guard (0...units.count).contains(offset) else { return nil }
        return String(decoding: units[offset...], as: UTF16.self)
    }
}
