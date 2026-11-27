import Testing
@testable import PuggleDBKit

/// Text nests at most MongoDB's 100 levels of documents and arrays, counting the outer document
/// (BSONNesting, shared with the BSON reader), so every document the app shows parses back.
/// Constructors and Extended JSON wrappers aren't levels, since they're single values in BSON;
/// all recursion together stops at 200, so deeply nested text such as a filter pasted from a
/// generator fails with a message instead of overflowing the stack.
///
/// These are exit tests: each runs in a child process, so a stack overflow fails only that test
/// instead of ending the whole test run. The parses run on the main actor, as the query bar's do:
/// a debug build needs several KB of stack per level, and a 512 KB worker thread overflows at
/// about 80 levels.
@Suite("Shell syntax nesting limits")
struct ShellSyntaxNestingTests {
    /// `levels` levels of `{ a: … }`, the innermost holding `{ n: <leaf> }`.
    static func nested(_ levels: Int, leaf: String = "1") -> String {
        String(repeating: "{ a: ", count: levels - 1) + "{ n: " + leaf + " }" + String(repeating: " }", count: levels - 1)
    }

    @Test("10,000 nested constructors fail cleanly with a positioned error: catches a stack overflow that crashes the app on ⌘R")
    func deeplyNestedConstructorsFailCleanly() async {
        await #expect(processExitsWith: .success) {
            let depth = 10_000
            let text = "{ n: " + String(repeating: "NumberLong(", count: depth) + "1" + String(repeating: ")", count: depth) + " }"
            let error = try #require(await ShellSyntaxNestingTests.parseOnMainActor(text))
            #expect(error.message == "NumberLong(…) is nested too deeply")
            // "{ n: " is 5 characters and each "NumberLong(" 11: with the document, the 200th
            // constructor is the 201st nested call, past the recursion limit.
            #expect(error.column == 6 + 199 * 11)
        }
    }

    // Catches: a limit above MongoDB's 100 levels (text the server would refuse), or one below it
    // that refuses a document the server stores; and a caret anywhere but the 101st {.
    @Test("A document 100 levels deep parses, and 101 or 10,000 fail with the nesting error under the 101st {")
    func documentsStopAtMongoDBsLimit() async {
        await #expect(processExitsWith: .success) {
            #expect(await ShellSyntaxNestingTests.parseOnMainActor(ShellSyntaxNestingTests.nested(100)) == nil)
            for levels in [101, 10_000] {
                let error = try #require(await ShellSyntaxNestingTests.parseOnMainActor(ShellSyntaxNestingTests.nested(levels)))
                #expect(error.message == "documents are nested too deeply")
                // Each "{ a: " is 5 characters: the caret is on the 101st {.
                #expect(error.column == 1 + 100 * 5)
            }
        }
    }

    // Catches: arrays skipping the limit, or counting differently from documents.
    @Test("Arrays share the 100-level limit: 99 inside the document parse, and the 100th [ fails under it")
    func arraysStopAtMongoDBsLimit() async {
        await #expect(processExitsWith: .success) {
            func nested(_ count: Int) -> String {
                "{ a: " + String(repeating: "[", count: count) + "1" + String(repeating: "]", count: count) + " }"
            }
            #expect(await ShellSyntaxNestingTests.parseOnMainActor(nested(99)) == nil)
            let error = try #require(await ShellSyntaxNestingTests.parseOnMainActor(nested(100)))
            #expect(error.message == "arrays are nested too deeply")
            #expect(error.column == 6 + 99)
        }
    }

    nonisolated static let constructorLeaves = [
        "NumberLong(1)", #"ObjectId("66f1c0a2e4b0c9a1d2f3e4a5")"#, "Timestamp({ t: 1, i: 2 })", #"ISODate("2026-09-30T12:00:00Z")"#,
        #"NumberDecimal("1.5")"#, #"BinData(0, "AQID")"#, #"DBPointer("db.c", ObjectId("66f1c0a2e4b0c9a1d2f3e4a5"))"#,
        #"Code("x")"#, "MinKey()", #"{ $numberLong: "1" }"#, #"{ $date: { $numberLong: "0" } }"#,
    ]

    // Catches: a 100-level document the reader shows, whose deepest value is written as a
    // constructor or wrapper, refused when its text is parsed back (the constructor counted as a
    // level).
    @Test("At the 100th level a value written as a constructor or wrapper still parses", arguments: constructorLeaves)
    func constructorsAreNotLevels(_ leaf: String) async {
        await #expect(processExitsWith: .success) { [leaf] in
            #expect(await ShellSyntaxNestingTests.parseOnMainActor(ShellSyntaxNestingTests.nested(100, leaf: leaf)) == nil)
            #expect(await ShellSyntaxNestingTests.parseOnMainActor(ShellSyntaxNestingTests.nested(101, leaf: leaf)) != nil)
        }
    }

    // Catches: a DBRef or a code's scope at the 101st level accepted, though each is a document
    // in BSON (the reader counts the scope too).
    @Test("DBRef(…) and Code(…)'s scope are levels, as the documents they make are")
    func documentConstructorsAreLevels() async {
        await #expect(processExitsWith: .success) {
            for leaf in [#"DBRef("orders", 1)"#, #"Code("x", { a: 1 })"#] {
                #expect(await ShellSyntaxNestingTests.parseOnMainActor(ShellSyntaxNestingTests.nested(99, leaf: leaf)) == nil, "\(leaf)")
                let error = try #require(await ShellSyntaxNestingTests.parseOnMainActor(ShellSyntaxNestingTests.nested(100, leaf: leaf)))
                #expect(error.message == "documents are nested too deeply", "\(leaf)")
            }
        }
    }

    @Test("Constructors and documents together stop at 200 nested levels: catches the recursion limit skipping (")
    func recursionStopsAt200() async {
        await #expect(processExitsWith: .success) {
            func constructors(_ count: Int) -> String {
                String(repeating: "NumberLong(", count: count) + "1" + String(repeating: ")", count: count)
            }
            // The document is the first level, so 199 constructors reach the limit and 200 go past it.
            #expect(await ShellSyntaxNestingTests.parseOnMainActor("{ n: " + constructors(199) + " }") == nil)
            #expect(await ShellSyntaxNestingTests.parseOnMainActor("{ n: " + constructors(200) + " }") != nil)

            // 100 documents around 100 constructors is 200; one more constructor is too deep.
            #expect(await ShellSyntaxNestingTests.parseOnMainActor(ShellSyntaxNestingTests.nested(100, leaf: constructors(100))) == nil)
            let error = try #require(await ShellSyntaxNestingTests.parseOnMainActor(ShellSyntaxNestingTests.nested(100, leaf: constructors(101))))
            #expect(error.message == "NumberLong(…) is nested too deeply")
        }
    }

    // Catches: a document the reader shows (100 levels, any value) that its shell syntax or its
    // canonical Extended JSON can't bring back unchanged.
    @Test("A 100-level document read from BSON comes back unchanged from its shell syntax and its Extended JSON")
    func deepestReadableDocumentRoundTrips() async {
        await #expect(processExitsWith: .success) {
            let leaves = try ShellSyntax.parseDocument("{ n: { " + ShellSyntaxNestingTests.constructorLeaves.enumerated()
                .map { "l\($0.offset): \($0.element)" }.joined(separator: ", ") + #", r: /a/i, s: Symbol("s"), u: undefined, f: 1.5 } }"#)
            guard case .document(let deepest)? = leaves["n"] else { Issue.record("no leaves"); return }
            var document = deepest
            for _ in 1..<100 { document = ["a": .document(document)] }
            let bytes = try document.bsonBytes()
            // On the main actor: a debug build's reader overflows a 512 KB worker thread.
            let read = try await MainActor.run { try BSONDocument(bsonBytes: bytes) }

            let shell = try await ShellSyntaxNestingTests.parseOnMainActor(ShellSyntax.format(.document(read)), as: { try ShellSyntax.parseDocument($0) })
            #expect(shell == read)
            let json = try await ShellSyntaxNestingTests.parseOnMainActor(ExtendedJSON.canonicalString(read), as: { try ExtendedJSON.parseDocument($0) })
            #expect(json == read)
        }
    }

    // Catches: a code-with-scope written as canonical Extended JSON counting its wrapper's { … }
    // as a level, so one whose scope is level 100 doesn't parse back; or one at 101 accepted.
    @Test("A code-with-scope whose scope is level 100 comes back from shell syntax and Extended JSON; at 101 both refuse it")
    func codeWithScopeRoundTrips() async {
        await #expect(processExitsWith: .success) {
            let document = BSONNestingTests.withScope(at: 100)
            let shell = try await ShellSyntaxNestingTests.parseOnMainActor(ShellSyntax.format(.document(document)), as: { try ShellSyntax.parseDocument($0) })
            #expect(shell == document)
            let json = try await ShellSyntaxNestingTests.parseOnMainActor(ExtendedJSON.canonicalString(document), as: { try ExtendedJSON.parseDocument($0) })
            #expect(json == document)

            let tooDeep = BSONNestingTests.withScope(at: 101)
            #expect(await ShellSyntaxNestingTests.parseOnMainActor(ShellSyntax.format(.document(tooDeep)))?.message == "documents are nested too deeply")
            let jsonError = await ShellSyntaxNestingTests.jsonParseErrorOnMainActor(ExtendedJSON.canonicalString(tooDeep))
            #expect(jsonError?.message == "documents are nested too deeply")
        }
    }

    /// Parses a filter on the main actor, as the query bar does; nil when it parses.
    @MainActor
    static func parseOnMainActor(_ text: String) -> ShellSyntaxError? {
        do {
            _ = try ShellSyntax.parseDocument(text)
            return nil
        } catch {
            return error
        }
    }

    /// Parses canonical Extended JSON on the main actor; nil when it parses.
    @MainActor
    static func jsonParseErrorOnMainActor(_ text: String) -> ShellSyntaxError? {
        do {
            _ = try ExtendedJSON.parseDocument(text)
            return nil
        } catch {
            return error
        }
    }

    /// Parses `text` with `parse` on the main actor.
    @MainActor
    static func parseOnMainActor(_ text: String, as parse: (String) throws -> BSONDocument) throws -> BSONDocument {
        try parse(text)
    }
}
