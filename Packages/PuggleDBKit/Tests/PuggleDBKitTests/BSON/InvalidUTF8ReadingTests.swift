import Testing
@testable import PuggleDBKit

/// Old data can hold strings that aren't valid UTF-8. Pages show them with U+FFFD and mark their
/// documents instead of failing; every other check stays strict.
@Suite("Reading text that isn't valid UTF-8")
struct InvalidUTF8ReadingTests {
    /// The bytes of `document` with every `~` (0x7E) turned into 0xFF, which is never valid UTF-8.
    private static func bytesWithInvalidUTF8(_ document: BSONDocument) throws -> [UInt8] {
        try document.bsonBytes().map { $0 == UInt8(ascii: "~") ? 0xFF : $0 }
    }

    @Test("The strict reader refuses a bad string and says it's a UTF-8 problem: catches the lenient retry never triggering")
    func strictReaderFlagsUTF8() throws {
        let bytes = try Self.bytesWithInvalidUTF8(["s": .string("a~b")])
        let error = try #require(throws: BSONDecodingError.self) { try BSONDocument(bsonBytes: bytes) }
        #expect(error.isInvalidUTF8)
    }

    @Test("Other damage isn't reported as a UTF-8 problem: catches a lenient retry hiding a truncated reply")
    func otherErrorsAreNotUTF8() throws {
        let original: BSONDocument = ["s": .string("ab")]
        let bytes = Array(try original.bsonBytes().dropLast())
        let error = try #require(throws: BSONDecodingError.self) { try BSONDocument(bsonBytes: bytes) }
        #expect(!error.isInvalidUTF8)
        #expect(throws: BSONDecodingError.self) { _ = try BSONDocument.readingInvalidUTF8(bsonBytes: bytes) }
    }

    @Test("A bad string value shows with U+FFFD and is listed by its key path: catches a page failing on old data")
    func replacesStringValues() throws {
        let document: BSONDocument = ["ok": .string("fine"), "outer": .document(["inner": .array([.string("x"), .string("b~d")])])]
        let read = try BSONDocument.readingInvalidUTF8(bsonBytes: try Self.bytesWithInvalidUTF8(document))
        #expect(read.document["ok"] == .string("fine"))
        #expect(read.document["outer"] == .document(["inner": .array([.string("x"), .string("b\u{FFFD}d")])]))
        #expect(read.replacedPaths == [["outer", "inner", "1"]])
    }

    @Test("A bad field name shows with U+FFFD and is listed under its document: catches a name failing the whole page")
    func replacesFieldNames() throws {
        let document: BSONDocument = ["nested": .document(["k~": .int32(1)])]
        let read = try BSONDocument.readingInvalidUTF8(bsonBytes: try Self.bytesWithInvalidUTF8(document))
        #expect(read.document["nested"] == .document(["k\u{FFFD}": .int32(1)]))
        #expect(read.replacedPaths == [["nested"]])
    }

    @Test("Valid text reads the same either way, with nothing listed: catches the lenient reader changing good data")
    func validTextUnchanged() throws {
        let document: BSONDocument = ["s": .string("héllo 📦"), "n": .int64(1)]
        let read = try BSONDocument.readingInvalidUTF8(bsonBytes: try document.bsonBytes())
        #expect(read.document == document)
        #expect(read.replacedPaths.isEmpty)
    }

    @Test("A cursor batch marks exactly the documents whose text was replaced: catches marking the wrong document")
    func cursorBatchMarksDocuments() throws {
        let reply: BSONDocument = [
            "cursor": .document([
                "firstBatch": .array([.document(["n": .int32(0)]), .document(["s": .string("b~d")]), .document(["n": .int32(2)])]),
                "id": .int64(0),
            ]),
            "ok": .double(1),
        ]
        let read = try BSONDocument.readingInvalidUTF8(bsonBytes: try Self.bytesWithInvalidUTF8(reply))
        let batch = try CommandReplies.cursorBatch(read.document, replacedPaths: read.replacedPaths)
        #expect(batch.documents.count == 3)
        #expect(batch.documentsWithReplacedText == [1])
    }
}
