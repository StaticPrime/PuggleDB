import Foundation
import Testing
@testable import PuggleDBKit

/// Text that ends before it's complete: a missing `}`, `]` or `)`, or nothing at all. That's the
/// most common state of a query bar while someone types, so the error must say where the text
/// ended rather than bring the app down.
///
/// These are exit tests: each case runs in a child process, so a crash while building the error
/// fails only that case instead of ending the whole test run.
@Suite("Shell syntax errors at the end of the text")
struct ShellSyntaxEndOfTextErrorTests {
    enum Entry: String, Codable, Sendable {
        case shellDocument
        case shellValue
        case extendedJSON
    }

    struct Case: Codable, Sendable, CustomTestStringConvertible {
        var text: String
        var entry = Entry.shellDocument
        var messageFragment: String
        var line = 1
        var column: Int

        var testDescription: String { "\(entry.rawValue): \"\(text.replacingOccurrences(of: "\n", with: "\\n"))\"" }

        func parse() throws(ShellSyntaxError) {
            switch entry {
            case .shellDocument: _ = try ShellSyntax.parseDocument(text)
            case .shellValue: _ = try ShellSyntax.parseValue(text)
            case .extendedJSON: _ = try ExtendedJSON.parseDocument(text)
            }
        }
    }

    static let cases: [Case] = [
        Case(text: #"{ status: "shipped""#, messageFragment: "missing a closing }", column: 20),
        Case(text: #"{ tags: ["a", "b""#, messageFragment: "missing a closing ]", column: 18),
        Case(text: #"{ _id: ObjectId("66f1c0a2e4b0c9a1d2f3e4a5""#, messageFragment: "missing its closing )", column: 43),
        Case(text: "{ status: ", messageFragment: "ends before a value", column: 11),
        Case(text: "{ status", messageFragment: "ends after the field name status", column: 9),
        Case(text: "{ a: 1,", messageFragment: "missing a closing }", column: 8),
        Case(text: "{ a: 1 /* note", messageFragment: "missing a closing }", column: 15),
        Case(text: "{\n  status: \"shipped\"", messageFragment: "missing a closing }", line: 2, column: 20),
        Case(text: "", messageFragment: "expected a document", column: 1),
        Case(text: "   ", messageFragment: "expected a document", column: 4),
        Case(text: "", entry: .shellValue, messageFragment: "ends before a value", column: 1),
        Case(text: #"{"status": "shipped""#, entry: .extendedJSON, messageFragment: "missing a closing }", column: 21),
    ]

    @Test("Text that ends too early is reported at its end instead of crashing: catches the app crashing on an unfinished filter",
          arguments: cases)
    func textEndingEarlyIsReportedAtTheEnd(_ testCase: Case) async {
        await #expect(processExitsWith: .success) { [testCase] in
            let error = try #require(throws: ShellSyntaxError.self) { try testCase.parse() }
            #expect(error.message.contains(testCase.messageFragment), "message: \(error.message)")
            #expect(error.line == testCase.line)
            #expect(error.column == testCase.column)
            #expect(error.utf16Offset == testCase.text.utf16.count)
        }
    }
}
