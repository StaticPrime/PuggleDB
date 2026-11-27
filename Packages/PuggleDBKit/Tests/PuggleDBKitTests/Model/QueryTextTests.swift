import Testing
@testable import PuggleDBKit

/// The query bar's five fields become a `QuerySpec` locally, or errors ready to show, so invalid
/// input never reaches the server.
@Suite("Query bar text")
struct QueryTextTests {
    private static func spec(_ text: QueryText, base: QuerySpec = QuerySpec()) throws -> QuerySpec {
        try text.querySpec(base: base).get()
    }

    private static func errors(_ text: QueryText) throws -> QueryTextError {
        let result = text.querySpec()
        let error: QueryTextError? = if case .failure(let error) = result { error } else { nil }
        return try #require(error, "Expected field errors, got \(result)")
    }

    @Test("Blank fields mean no filter, every field, natural order, no skip and no limit: catches sending {} as a projection")
    func blankFields() throws {
        let spec = try Self.spec(QueryText())
        #expect(spec == QuerySpec())
        #expect(spec.filter.isEmpty)
        #expect(spec.projection == nil)
        #expect(spec.sort == nil)
        #expect(spec.skip == 0)
        #expect(spec.limit == nil)
    }

    @Test("Whitespace-only fields count as blank: catches a stray space or newline failing the parse")
    func whitespaceFields() throws {
        let spec = try Self.spec(QueryText(filter: "  \n", projection: "\t", sort: " ", skip: "  ", limit: "\n"))
        #expect(spec == QuerySpec())
    }

    @Test("Filter, projection and sort parse as shell syntax or Extended JSON: catches rejecting either")
    func documentsParse() throws {
        let spec = try Self.spec(QueryText(
            filter: #"{ status: "shipped", total: { $gt: NumberLong(100) } }"#,
            projection: #"{"name": 1, "_id": {"$numberInt": "0"}}"#,
            sort: "{ createdAt: -1 }"
        ))
        #expect(spec.filter == ["status": .string("shipped"), "total": .document(["$gt": .int64(100)])])
        #expect(spec.projection == ["name": .int32(1), "_id": .int32(0)])
        #expect(spec.sort == ["createdAt": .int32(-1)])
    }

    @Test("Sort keeps the order the user typed: catches { b: 1, a: -1, c: 1 } sorting by a first")
    func sortOrder() throws {
        let spec = try Self.spec(QueryText(sort: "{ b: 1, a: -1, c: 1 }"))
        #expect(spec.sort?.keys == ["b", "a", "c"])
        #expect(spec.sort == ["b": .int32(1), "a": .int32(-1), "c": .int32(1)])
    }

    @Test("Skip and limit accept padded whole numbers, and limit 0 means no limit: catches Limit 0 showing nothing")
    func skipAndLimit() throws {
        let spec = try Self.spec(QueryText(skip: " 10 ", limit: "25"))
        #expect(spec.skip == 10)
        #expect(spec.limit == 25)
        #expect(try Self.spec(QueryText(limit: "0")).limit == nil)
        #expect(try Self.spec(QueryText(skip: "0")).skip == 0)
    }

    @Test("A skip that isn't a whole number, 0 or more, is an error with the field's message: catches a negative skip sent",
          arguments: ["-1", "1.5", "ten", "+5", "1e3", "5 0", "99999999999999999999"])
    func invalidSkip(_ text: String) throws {
        let error = try Self.errors(QueryText(skip: text))
        #expect(error.fields.map(\.field) == [.skip])
        #expect(error.fields.first?.summary == "Skip must be a whole number, 0 or more.")
        #expect(error.fields.first?.echo == nil)
    }

    @Test("A limit that isn't a whole number, 0 or more, is an error with the field's message: catches a negative limit sent",
          arguments: ["-1", "1.5", "ten"])
    func invalidLimit(_ text: String) throws {
        let error = try Self.errors(QueryText(limit: text))
        #expect(error.fields.map(\.field) == [.limit])
        #expect(error.fields.first?.summary == "Limit must be a whole number, 0 or more.")
    }

    // Errors at the very end of the text ("{ b") are covered by ShellSyntaxEndOfTextErrorTests,
    // which run in a child process because building that error can crash.
    @Test("Every invalid field is reported, in field order: catches showing only the first problem's outline")
    func allErrorsInFieldOrder() throws {
        let error = try Self.errors(QueryText(filter: "{ status: shipped }", projection: "{ a: }", sort: "{ b: }", skip: "-1", limit: "ten"))
        #expect(error.fields.map(\.field) == [.filter, .projection, .sort, .skip, .limit])
        #expect(error.error(for: .limit)?.summary == "Limit must be a whole number, 0 or more.")
        #expect(error.error(for: .sort)?.summary.hasPrefix("Invalid sort at column ") == true)
        #expect(error.error(for: .projection)?.summary.hasPrefix("Invalid projection at column ") == true)
    }

    @Test("An unquoted string's error names field, column and fix, with a caret under it: catches a caret under the wrong word")
    func unquotedStringInFilter() throws {
        let error = try Self.errors(QueryText(filter: "{ status: shipped }"))
        let field = try #require(error.error(for: .filter))
        #expect(field.summary == #"Invalid filter at column 11: string values need quotes, like "shipped"."#)
        let echo = try #require(field.echo)
        #expect(echo.line == "{ status: shipped }")
        #expect(echo.caretLine == String(repeating: " ", count: 10) + "^")
        #expect(field.utf16Offset == 10)
    }

    @Test("An error on a later line names the line and echoes only that line: catches a caret under the wrong line of a long filter")
    func multiLineFilterError() throws {
        let error = try Self.errors(QueryText(filter: "{\n  status: shipped\n}"))
        let field = try #require(error.error(for: .filter))
        #expect(field.summary == #"Invalid filter at line 2, column 11: string values need quotes, like "shipped"."#)
        let echo = try #require(field.echo)
        #expect(echo.line == "  status: shipped")
        #expect(echo.caretOffset == 10)
    }

    /// One invalid field each, covering the ways a summary can end: a quote, a parenthesis, a
    /// word, a list of letters. End-of-text errors are left to ShellSyntaxEndOfTextErrorTests,
    /// which parse in a child process.
    static let invalidTexts: [QueryText] = [
        QueryText(filter: "{ status: shipped }"),
        QueryText(filter: "{\n  status: shipped\n}"),
        QueryText(filter: #"{ n: NumberInt("x") }"#),
        QueryText(filter: "{ name: /ship/q }"),
        QueryText(filter: "{ n: 1 } extra"),
        QueryText(filter: "[1]"),
        QueryText(projection: "{ a: }"),
        QueryText(sort: "{ b: 1, b: -1 }"),
        QueryText(skip: "-1"),
        QueryText(limit: "ten"),
    ]

    // Catches: a summary with no final period, which the query bar runs straight into its
    // " Nothing was sent to the server.".
    @Test("Every field error's summary ends as a sentence", arguments: invalidTexts)
    func summariesEndAsSentences(_ text: QueryText) throws {
        let error = try Self.errors(text)
        for field in error.fields {
            #expect([".", "?", "!"].contains(field.summary.last), "\(field.summary)")
        }
    }

    @Test("Options the bar doesn't show come from the base spec, and the bar's fields replace the base's: catches a lost hint")
    func baseOptionsCarryOver() throws {
        let base = QuerySpec(
            filter: ["old": .int32(1)],
            skip: 99,
            limit: 5,
            hint: .indexName("status_1"),
            collation: ["locale": .string("fr")],
            allowDiskUse: true,
            maxTimeMS: 5000,
            comment: "tab 2"
        )
        let spec = try Self.spec(QueryText(filter: "{ n: 1 }"), base: base)
        #expect(spec == QuerySpec(
            filter: ["n": .int32(1)],
            hint: .indexName("status_1"),
            collation: ["locale": .string("fr")],
            allowDiskUse: true,
            maxTimeMS: 5000,
            comment: "tab 2"
        ))
    }

    @Test("A caret past the end of the text sits just after the last character, and lines clamp to the text: catches a crash")
    func echoClamps() {
        #expect(ErrorEcho(text: "{ a: ", line: 1, column: 99).caretOffset == 5)
        #expect(ErrorEcho(text: "{ a: ", line: 1, column: 0).caretOffset == 0)
        #expect(ErrorEcho(text: "{\n  a: 1", line: 9, column: 3).line == "  a: 1")
        #expect(ErrorEcho(text: "", line: 1, column: 1).caretLine == "^")
    }
}
