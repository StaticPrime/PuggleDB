import Testing
@testable import PuggleDBKit

/// A page shows a document nested past MongoDB's 100 levels instead of failing: reading for
/// display keeps levels 1–100 and puts an empty document in place of each value past them, at a
/// reported key path. Everything else reads as strictly as ever.
@Suite("Reading for display: nesting past the limit")
struct BSONDisplayReadTests {
    /// `levels - 1` documents `{ a: … }` around an empty document: what `nested(levels)` reads
    /// as once everything past level `levels - 1` is truncated.
    static func truncated(keeping levels: Int) -> BSONDocument {
        var document: BSONDocument = ["a": .document([:])]
        for _ in 1..<levels { document = ["a": .document(document)] }
        return document
    }

    static let pathOf101 = Array(repeating: "a", count: 100)

    /// `inner` as level `level`, under documents `{ a: … }`.
    static func wrap(_ inner: BSONDocument, asLevel level: Int) -> BSONDocument {
        var document = inner
        for _ in 1..<level { document = ["a": .document(document)] }
        return document
    }

    // Catches: the boundary off by one, so a document MongoDB stores loses its deepest level.
    @Test("A document 100 levels deep reads whole, with nothing truncated")
    func hundredLevelsReadWhole() throws {
        let read = try BSONDocument.readingForDisplay(bsonBytes: BSONNestingTests.nestedBytes(100), maxLevels: BSONNesting.maxLevels)
        #expect(read.document == BSONNestingTests.nested(100))
        #expect(read.truncatedPaths.isEmpty)
        #expect(read.replacedPaths.isEmpty)
    }

    // Catches: a page failing on a document nested too deeply, or the truncation at the wrong place.
    @Test("At 101 levels the 101st becomes an empty document, reported by its key path")
    func hundredAndFirstLevelIsTruncated() throws {
        let read = try BSONDocument.readingForDisplay(bsonBytes: BSONNestingTests.nestedBytes(101), maxLevels: BSONNesting.maxLevels)
        #expect(read.document == Self.truncated(keeping: 100))
        #expect(read.truncatedPaths == [Self.pathOf101])
    }

    // Catches: a deep document still failing the page, or crashing a 512 KB thread on the way.
    @Test("10,000 levels read on a 512 KB worker thread, truncated at the 101st")
    func veryDeepDocumentReads() async {
        await #expect(processExitsWith: .success) {
            let read = try BSONDocument.readingForDisplay(bsonBytes: BSONNestingTests.nestedBytes(10_000), maxLevels: BSONNesting.maxLevels)
            #expect(read.document == BSONDisplayReadTests.truncated(keeping: 100))
            #expect(read.truncatedPaths == [BSONDisplayReadTests.pathOf101])
        }
    }

    // Catches: a truncation that takes its siblings with it, or that misses array elements, a
    // code's scope or a second deep branch.
    @Test("Only the values past level 100 are replaced: siblings, array neighbours and every other branch stay")
    func onlyTooDeepValuesAreReplaced() throws {
        let deep: BSONValue = .document(BSONNestingTests.nested(3))
        // Level 99 holds a level-100 document and a level-100 array.
        let level99: BSONDocument = [
            "inner": .document([
                "first": deep,
                "b": .int32(1),
                "code": .javascriptWithScope(code: "x", scope: ["n": .int32(1)]),
                "s": .string("kept"),
                "second": deep,
            ]),
            "list": .array([.document(["x": .int32(1)]), .int32(5), .array([.int32(2)])]),
        ]
        let bytes = try BSONNestingTests.fixtureBytes(Self.wrap(level99, asLevel: 99))

        let read = try BSONDocument.readingForDisplay(bsonBytes: bytes, maxLevels: BSONNesting.maxLevels)

        let expected: BSONDocument = [
            "inner": .document([
                "first": .document([:]),
                "b": .int32(1),
                "code": .document([:]),
                "s": .string("kept"),
                "second": .document([:]),
            ]),
            "list": .array([.document([:]), .int32(5), .document([:])]),
        ]
        #expect(read.document == Self.wrap(expected, asLevel: 99))
        let above = Array(repeating: "a", count: 98)
        #expect(read.truncatedPaths == [
            above + ["inner", "first"], above + ["inner", "code"], above + ["inner", "second"], above + ["list", "0"], above + ["list", "2"],
        ])
    }

    // Catches: a reply's envelope counted against its documents, documents beside a deep one
    // lost, or paths MongoService can't map back to the page.
    @Test("In a cursor reply, only the document nested too deeply is truncated, and its paths map to its batch index")
    func cursorReplyMarksItsDocument() throws {
        let batch: [BSONValue] = [.document(BSONNestingTests.nested(100)), .document(BSONNestingTests.nested(101)), .document(["n": .int32(3)])]
        let bytes = try BSONNestingTests.fixtureBytes(["cursor": .document(["firstBatch": .array(batch), "id": .int64(0)]), "ok": .double(1)])

        let read = try BSONDocument.readingForDisplay(bsonBytes: bytes)

        let documents = read.document["cursor"]?.documentValue?["firstBatch"]?.arrayValue
        #expect(documents == [.document(BSONNestingTests.nested(100)), .document(Self.truncated(keeping: 100)), .document(["n": .int32(3)])])
        #expect(read.truncatedPaths == [["cursor", "firstBatch", "1"] + Self.pathOf101])
        #expect(BSONDisplayRead.pathsByBatchDocument(read.truncatedPaths) == [1: [Self.pathOf101]])
    }

    // Catches: paths from other parts of a reply mistaken for a document's, or nextBatch missed.
    @Test("Batch paths come from firstBatch or nextBatch only, relative to their document")
    func batchPathsAreRelative() {
        let paths: [[String]] = [["cursor", "nextBatch", "2", "a"], ["cursor", "firstBatch", "0"], ["cursor", "id"], ["other", "1", "x"],
                                 ["cursor", "nextBatch", "2", "b", "c"], ["cursor", "firstBatch", "x"]]
        #expect(BSONDisplayRead.pathsByBatchDocument(paths) == [2: [["a"], ["b", "c"]], 0: [[]]])
    }

    nonisolated enum Damage: String, CaseIterable, Sendable {
        /// The innermost value's type byte is one BSON doesn't have.
        case unknownType
        /// The innermost document claims more bytes than its parent holds.
        case lyingLength
        /// The innermost document has a type byte where its terminator should be.
        case missingTerminator
    }

    // Catches: damage hidden inside a truncated value, read past, or reported at another offset.
    @Test("Damage inside a truncated value fails with the error and offset a full read reports", arguments: Damage.allCases)
    func damageInsideTruncationStillFails(_ damage: Damage) throws {
        var bytes = BSONNestingTests.nestedBytes(105)
        let innermost = 7 * 104
        switch damage {
        case .unknownType: bytes[innermost + 4] = 0x77
        case .lyingLength: bytes[innermost] = 0x7F
        case .missingTerminator: bytes[innermost + 11] = 0x08
        }
        let full = try #require(throws: BSONDecodingError.self) { try BSONDocument.readingInvalidUTF8(bsonBytes: bytes, maxLevels: 1_000) }
        let display = try #require(throws: BSONDecodingError.self) {
            try BSONDocument.readingForDisplay(bsonBytes: bytes, maxLevels: BSONNesting.maxLevels)
        }
        #expect(display == full)
    }

    // Catches: U+FFFD reported at a path the page no longer has, or missed where it still shows.
    @Test("Text that isn't UTF-8 is reported where it shows, but not inside a truncated value")
    func replacedTextOnlyWhereItShows() throws {
        let level100: BSONDocument = ["s": .string("a~b"), "deep": .document(["t": .string("c~d")])]
        var bytes = try BSONNestingTests.fixtureBytes(Self.wrap(level100, asLevel: 100))
        // Only inside the two strings: a length byte can be 0x7E ("~") too.
        for marker in ["a~b", "c~d"].map({ Array($0.utf8) }) {
            let at = try #require(bytes.indices.first { Array(bytes[$0..<min($0 + 3, bytes.count)]) == marker })
            bytes[at + 1] = 0xFF
        }

        let read = try BSONDocument.readingForDisplay(bsonBytes: bytes, maxLevels: BSONNesting.maxLevels)

        let above = Array(repeating: "a", count: 99)
        #expect(read.replacedPaths == [above + ["s"]])
        #expect(read.truncatedPaths == [above + ["deep"]])
    }

    // Catches: truncation leaking into the strict reads that commands, envelopes and imports use.
    @Test("The strict reads still refuse the 101st level")
    func strictReadsUnchanged() {
        let bytes = BSONNestingTests.nestedBytes(101)
        for read in [{ _ = try BSONDocument(bsonBytes: bytes, maxLevels: BSONNesting.maxLevels) },
                     { _ = try BSONDocument.readingInvalidUTF8(bsonBytes: bytes, maxLevels: BSONNesting.maxLevels) }] as [() throws -> Void] {
            #expect(throws: BSONDecodingError("documents are nested more than 100 levels deep", offset: 700)) { try read() }
        }
    }

    // Catches: a page that loses which documents were truncated, so one could be written back.
    @Test("A page lists the documents with truncated values, and only those with paths")
    func pageMarksTruncatedDocuments() {
        let page = DocumentPage(
            documents: [[:], [:], [:]],
            window: PageWindow(skip: 0, limit: 3),
            duration: .zero,
            truncatedNesting: [2: [["a"]], 0: []]
        )
        #expect(page.documentsWithTruncatedNesting == [2])
        #expect(DocumentPage(documents: [[:]], window: PageWindow(skip: 0, limit: 1), duration: .zero).documentsWithTruncatedNesting.isEmpty)
    }
}
