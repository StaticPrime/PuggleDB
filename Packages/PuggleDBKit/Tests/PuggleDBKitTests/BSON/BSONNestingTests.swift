import Testing
@testable import PuggleDBKit

/// The BSON reader and writer stop at MongoDB's 100 levels, as the shell-syntax parser does, so
/// nothing the app shows is too deep to type back (BSONNesting). A cursor reply, or a command
/// holding a document, may nest three levels more.
///
/// Exit tests, so a stack overflow fails only that test instead of the run. The reads run on the
/// exit test's own 512 KB worker thread, as MongoService's reads run off the main actor: the
/// reader is iterative, so no depth it accepts can overflow it.
@Suite("BSON nesting limit")
struct BSONNestingTests {
    enum Shape: String, Codable, Sendable, CaseIterable {
        case documents, arrays
    }

    /// `levels` levels counting the outer document: `{ a: { a: … { n: 1 } } }`, or the outer
    /// document holding nested arrays `{ a: [[… [1]]] }`. Each level starts 7 bytes after its
    /// parent: a length (4), a type byte and the name "a" or "0" with its null.
    static func nested(_ levels: Int, shape: Shape = .documents) -> BSONDocument {
        switch shape {
        case .documents:
            var document: BSONDocument = ["n": .int32(1)]
            for _ in 1..<levels { document = ["a": .document(document)] }
            return document
        case .arrays:
            var value = BSONValue.array([.int32(1)])
            for _ in 2..<levels { value = .array([value]) }
            return ["a": value]
        }
    }

    /// The bytes of `nested(levels)`, built without the writer, so no limit or recursion of its
    /// own is involved.
    static func nestedBytes(_ levels: Int) -> [UInt8] {
        func int32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        var bytes = int32(12) + [0x10, UInt8(ascii: "n"), 0] + int32(1) + [0]
        for _ in 1..<levels {
            let body = [0x03, UInt8(ascii: "a"), 0] + bytes + [0]
            bytes = int32(4 + body.count) + body
        }
        return bytes
    }

    /// Bytes for a fixture deeper than the writer's limits.
    static func fixtureBytes(_ document: BSONDocument) throws -> [UInt8] {
        try document.bsonBytes(maxLevels: 1_000)
    }

    /// Reads `bytes` as a document on its own, or with the readers' default (for replies) when
    /// `maxLevels` is nil; nil when they read.
    static func read(_ bytes: [UInt8], lenient: Bool = false, maxLevels: Int? = BSONNesting.maxLevels) -> BSONDecodingError? {
        do {
            switch (lenient, maxLevels) {
            case (true, let maxLevels?): _ = try BSONDocument.readingInvalidUTF8(bsonBytes: bytes, maxLevels: maxLevels)
            case (true, nil): _ = try BSONDocument.readingInvalidUTF8(bsonBytes: bytes)
            case (false, let maxLevels?): _ = try BSONDocument(bsonBytes: bytes, maxLevels: maxLevels)
            case (false, nil): _ = try BSONDocument(bsonBytes: bytes)
            }
            return nil
        } catch {
            return error
        }
    }

    // MARK: Reading

    // Catches: a recursive reader, which a debug build overflows on a 512 KB thread at about 80
    // levels: a deep document from the server would crash the app.
    @Test("On a 512 KB worker thread, the deepest document each limit allows reads, and one level more fails cleanly")
    func deepestReadsOnAWorkerThread() async {
        await #expect(processExitsWith: .success) {
            for (limit, maxLevels) in [(BSONNesting.maxReplyLevels, nil), (BSONNesting.maxLevels, BSONNesting.maxLevels)] as [(Int, Int?)] {
                for lenient in [false, true] {
                    #expect(BSONNestingTests.read(BSONNestingTests.nestedBytes(limit), lenient: lenient, maxLevels: maxLevels) == nil)
                    let error = BSONNestingTests.read(BSONNestingTests.nestedBytes(limit + 1), lenient: lenient, maxLevels: maxLevels)
                    #expect(error?.reason == "documents are nested more than 100 levels deep")
                    #expect(error?.offset == 7 * limit)
                }
            }
        }
    }

    // Catches: a reader limit above the parser's (a 101-level document shown, but its text refused),
    // or below MongoDB's (a stored document the app can't show).
    @Test("Read on its own, 100 levels of documents or arrays read, and the 101st fails with a clear error at its start", arguments: Shape.allCases)
    func readerStopsAtMongoDBsLimit(_ shape: Shape) async {
        await #expect(processExitsWith: .success) { [shape] in
            let readable = try BSONNestingTests.fixtureBytes(BSONNestingTests.nested(100, shape: shape))
            #expect(BSONNestingTests.read(readable) == nil)
            #expect(BSONNestingTests.read(readable, lenient: true) == nil)

            let tooDeep = try BSONNestingTests.fixtureBytes(BSONNestingTests.nested(101, shape: shape))
            let strict = try #require(BSONNestingTests.read(tooDeep))
            let lenient = try #require(BSONNestingTests.read(tooDeep, lenient: true))
            for error in [strict, lenient] {
                #expect(error.reason == "documents are nested more than 100 levels deep")
                #expect(error.offset == 7 * 100, "the 101st level starts at byte 700")
                #expect(!error.isInvalidUTF8)
            }
        }
    }

    /// A document whose code-with-scope's scope is level `levels`.
    static func withScope(at levels: Int) -> BSONDocument {
        var document: BSONDocument = ["c": .javascriptWithScope(code: "x", scope: ["n": .int32(1)])]
        for _ in 1..<(levels - 1) { document = ["a": .document(document)] }
        return document
    }

    // Catches: a scope not counted (the parser counts the scope's { … } as a level) or counted twice.
    @Test("A code-with-scope's scope counts as one level, like a subdocument")
    func scopeIsALevel() async {
        await #expect(processExitsWith: .success) {
            #expect(BSONNestingTests.read(try BSONNestingTests.fixtureBytes(BSONNestingTests.withScope(at: 100))) == nil)
            let error = BSONNestingTests.read(try BSONNestingTests.fixtureBytes(BSONNestingTests.withScope(at: 101)))
            #expect(error?.reason == "documents are nested more than 100 levels deep")
        }
    }

    // Catches: a reply refused for documents MongoDB stores (the reply's own three levels counted
    // against them), or a reply let through with a document deeper than the parser accepts.
    @Test("A cursor reply reads with documents 100 levels deep, and fails with one 101 deep")
    func cursorReplyCountsItsDocumentsLevels() async {
        await #expect(processExitsWith: .success) {
            func reply(holding levels: Int) throws -> [UInt8] {
                let document = BSONNestingTests.nested(levels)
                return try BSONNestingTests.fixtureBytes(["cursor": .document(["firstBatch": .array([.document(document)])]), "ok": .double(1)])
            }
            let readable = try reply(holding: 100)
            let tooDeep = try reply(holding: 101)
            for lenient in [false, true] {
                #expect(BSONNestingTests.read(readable, lenient: lenient, maxLevels: nil) == nil)
                let error = BSONNestingTests.read(tooDeep, lenient: lenient, maxLevels: nil)
                #expect(error?.reason == "documents are nested more than 100 levels deep")
            }
        }
    }

    // MARK: Writing

    // Catches: the writer encoding a document the server and the reader refuse, or refusing
    // one at the limit; and bytes that differ from the reader's expectations.
    @Test("Written on its own, a document 100 levels deep writes, and 101 is refused as too deep")
    func writerStopsAtMongoDBsLimit() async {
        await #expect(processExitsWith: .success) {
            let written = try BSONNestingTests.nested(100).bsonBytes(maxLevels: BSONNesting.maxLevels)
            #expect(written == BSONNestingTests.nestedBytes(100))
            #expect(throws: BSONEncodingError.nestedTooDeeply) {
                try BSONNestingTests.nested(101).bsonBytes(maxLevels: BSONNesting.maxLevels)
            }
            #expect(throws: BSONEncodingError.nestedTooDeeply) {
                try BSONNestingTests.nested(101, shape: .arrays).bsonBytes(maxLevels: BSONNesting.maxLevels)
            }
            #expect(throws: Never.self) { try BSONNestingTests.withScope(at: 100).bsonBytes(maxLevels: BSONNesting.maxLevels) }
            #expect(throws: BSONEncodingError.nestedTooDeeply) {
                try BSONNestingTests.withScope(at: 101).bsonBytes(maxLevels: BSONNesting.maxLevels)
            }
        }
    }

    // Catches: a command refused for holding a document MongoDB stores (the replaceOne statement
    // puts it three levels down), or one let through with a document deeper than that.
    @Test("By default a command may hold a 100-level document three levels down, and no deeper")
    func commandsHoldDocumentsThreeLevelsDown() async {
        await #expect(processExitsWith: .success) {
            func update(holding levels: Int) -> BSONDocument {
                ["update": .string("orders"), "updates": .array([.document(["q": .document([:]), "u": .document(BSONNestingTests.nested(levels))])])]
            }
            #expect(throws: Never.self) { try update(holding: 100).bsonBytes() }
            #expect(throws: BSONEncodingError.nestedTooDeeply) { try update(holding: 101).bsonBytes() }
        }
    }
}
