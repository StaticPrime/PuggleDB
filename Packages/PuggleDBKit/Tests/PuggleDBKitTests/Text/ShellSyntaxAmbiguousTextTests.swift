import Foundation
import Testing
@testable import PuggleDBKit

/// Documents whose text can't be trusted to read back. MongoDB 5.0+ stores
/// `$`-prefixed field names, so a document can hold a literal `{ $oid: "…" }`, and its shell
/// syntax and Extended JSON read back as an ObjectId. A page marks such documents, and editing
/// must never write them back from their text.
@Suite("Documents whose text is ambiguous")
struct ShellSyntaxAmbiguousTextTests {
    struct Case: Sendable, CustomTestStringConvertible {
        var name: String
        var document: BSONDocument
        var testDescription: String { name }
    }

    private static let id = ObjectId(head: 0x66F1_C0A2_E4B0_C9A1, tail: 0xD2F3_E4A5)

    private static func repeating(_ key: String, _ first: BSONValue, _ second: BSONValue) -> BSONDocument {
        BSONDocument(elements: [BSONElement(key: key, value: first), BSONElement(key: key, value: second)])
    }

    /// Each holds a document that the parser reads as a type, or refuses, instead of as a document.
    static let ambiguousCases: [Case] = [
        Case(name: "$oid", document: ["meta": .document(["$oid": .string(id.hex)])]),
        Case(name: "$numberDecimal", document: ["price": .document(["$numberDecimal": .string("9.99")])]),
        Case(name: "$numberLong", document: ["n": .document(["$numberLong": .string("42")])]),
        Case(name: "$date", document: ["at": .document(["$date": .string("2026-09-30T12:00:00Z")])]),
        Case(
            name: "$binary",
            document: ["b": .document(["$binary": .document(["base64": .string("AQ=="), "subType": .string("00")])])]
        ),
        Case(name: "a $regex and $options pair of strings", document: ["note": .document(["$regex": .string("door"), "$options": .string("i")])]),
        Case(name: "a malformed $oid", document: ["meta": .document(["$oid": .int32(5)])]),
        Case(name: "$oid beside another field", document: ["meta": .document(["$oid": .string(id.hex), "note": .string("x")])]),
        Case(name: "inside an array", document: ["tags": .array([.string("a"), .document(["$numberInt": .string("1")])])]),
        Case(name: "deep inside", document: ["a": .document(["b": .array([.document(["c": .document(["$minKey": .int32(1)])])])])]),
        Case(name: "in a Code scope", document: ["f": .javascriptWithScope(code: "x", scope: ["x": .document(["$undefined": .bool(true)])])]),
        Case(name: "a Code scope that is a wrapper", document: ["f": .javascriptWithScope(code: "x", scope: ["$symbol": .string("s")])]),
        Case(name: "the document itself", document: ["_id": .int32(1), "$numberLong": .string("42")]),
        Case(name: "a repeated field name", document: repeating("status", .string("a"), .string("b"))),
        Case(name: "a repeated field name deep inside", document: ["a": .array([.document(repeating("x", .int32(1), .int32(1)))])]),
    ]

    @Test("A wrapper-shaped subdocument or a repeated name marks the document: catches one written back from text as another type",
          arguments: ambiguousCases)
    func ambiguousDocumentsAreFound(_ testCase: Case) {
        #expect(ShellSyntax.hasAmbiguousText(testCase.document))
    }

    @Test("Each ambiguous case really doesn't survive its text: catches a case list that marks documents for no reason",
          arguments: ambiguousCases)
    func ambiguousDocumentsDontSurviveTheirText(_ testCase: Case) {
        let fromShell = try? ShellSyntax.parseDocument(ShellSyntax.formatPretty(testCase.document))
        let fromExtendedJSON = try? ExtendedJSON.parseDocument(ExtendedJSON.canonicalString(testCase.document))
        #expect(fromShell != testCase.document || fromExtendedJSON != testCase.document)
    }

    static let unambiguousCases: [Case] = [
        Case(name: "query operators", document: ["status": .document(["$in": .array([.string("a")])]), "n": .document(["$gt": .int32(1)])]),
        Case(
            name: "$regex holding a regex, with $options",
            document: ["note": .document(["$regex": .regex(BSONRegex(pattern: "door")), "$options": .string("i")])]
        ),
        Case(name: "$regex alone", document: ["note": .document(["$regex": .string("door")])]),
        Case(name: "$type", document: ["v": .document(["$type": .string("string")])]),
        Case(name: "a DBRef", document: ["ref": .document(["$ref": .string("orders"), "$id": .objectId(id), "$db": .string("shop")])]),
        Case(name: "$-prefixed names that aren't wrappers", document: ["$key": .int32(42), "$": .string("a"), "a.b": .string("c")]),
        Case(name: "one name in two documents", document: ["a": .document(["x": .int32(1)]), "b": .document(["x": .int32(2)])]),
        Case(
            name: "names equal only after Unicode normalization",
            document: BSONDocument(elements: [BSONElement(key: "\u{E9}", value: .int32(1)), BSONElement(key: "e\u{301}", value: .int32(2))])
        ),
        Case(name: "typed values", document: [
            "_id": .objectId(id),
            "n": .int64(42),
            "price": .decimal128(Decimal128(high: 0x303C_0000_0000_0000, low: 999)),
            "at": .date(BSONDate(millisecondsSinceEpoch: 1_790_769_600_000)),
            "re": .regex(BSONRegex(pattern: "^a", options: "i")),
            "f": .javascriptWithScope(code: "x", scope: ["x": .int32(1)]),
        ]),
    ]

    @Test("Documents whose text reads back exactly aren't marked: catches marking (and so refusing to edit) ordinary documents",
          arguments: unambiguousCases)
    func unambiguousDocumentsAreNotMarked(_ testCase: Case) throws {
        #expect(!ShellSyntax.hasAmbiguousText(testCase.document))
        // And they really do read back, so leaving them unmarked is safe.
        #expect(try ShellSyntax.parseDocument(ShellSyntax.formatPretty(testCase.document)) == testCase.document)
        #expect(try ExtendedJSON.parseDocument(ExtendedJSON.canonicalString(testCase.document)) == testCase.document)
    }

    @Test("A page marks exactly the documents whose text is ambiguous: catches marking the wrong row, or none")
    func pageMarksAmbiguousDocuments() {
        let plain: BSONDocument = ["_id": .int32(1), "status": .string("shipped")]
        let wrapperShaped: BSONDocument = ["_id": .int32(2), "meta": .document(["$oid": .string(Self.id.hex)])]
        let repeated: BSONDocument = ["_id": .int32(3), "tags": .document(Self.repeating("a", .int32(1), .int32(2)))]
        let page = DocumentPage(
            documents: [plain, wrapperShaped, plain, repeated],
            window: PageWindow(skip: 0, limit: 50),
            duration: .zero
        )
        #expect(page.documentsWithAmbiguousText == [1, 3])
    }

    @Test("The marks follow the documents when they change: catches a stale mark on a page whose documents were replaced")
    func marksFollowTheDocuments() {
        let wrapperShaped: BSONDocument = ["meta": .document(["$numberDecimal": .string("1")])]
        var page = DocumentPage(documents: [["n": .int32(1)]], window: PageWindow(skip: 0, limit: 50), duration: .zero)
        #expect(page.documentsWithAmbiguousText.isEmpty)
        page.documents = [["n": .int32(1)], wrapperShaped]
        #expect(page.documentsWithAmbiguousText == [1])
        page.documents = []
        #expect(page.documentsWithAmbiguousText.isEmpty)
    }
}
