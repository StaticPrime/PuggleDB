import Foundation
import Testing
@testable import PuggleDBKit

/// What the query bar accepts: what people used to the MongoDB shell type, and Extended JSON
/// pasted from other tools. Constructors such as `ObjectId(…)` are in `ShellSyntaxConstructorTests`.
@Suite("Shell syntax parsing")
struct ShellSyntaxParserTests {
    private static let orderIdHex = "66f1c0a2e4b0c9a1d2f3e4a5"

    @Test("Bare keys and $ operators are field names: catches rejecting { status: { $in: [...] } }, the most common filter shape")
    func bareKeysAndOperators() throws {
        let document = try ShellSyntax.parseDocument(#"{ status: { $in: ["shipped", "delivered"] }, _id: 1, $and: [] }"#)
        #expect(document == [
            "status": .document(["$in": .array([.string("shipped"), .string("delivered")])]),
            "_id": .int32(1),
            "$and": .array([]),
        ])
    }

    @Test("Single-quoted strings read like double-quoted ones: catches rejecting 'shipped' typed as in the shell")
    func singleQuotedStrings() throws {
        let document = try ShellSyntax.parseDocument(#"{ 'status': 'shipped', note: 'it\'s "fragile"' }"#)
        #expect(document == ["status": .string("shipped"), "note": .string(#"it's "fragile""#)])
    }

    @Test("Trailing commas are allowed in documents and arrays: catches rejecting a filter after its last condition is deleted")
    func trailingCommas() throws {
        let document = try ShellSyntax.parseDocument("{ a: 1, b: [1, 2,], }")
        #expect(document == ["a": .int32(1), "b": .array([.int32(1), .int32(2)])])
    }

    @Test("Line and block comments are skipped: catches a commented-out condition reaching the server")
    func commentsAreSkipped() throws {
        let text = """
            // open orders only
            {
              status: "open", // not "closed"
              /* total: { $gt: 100 }, */
              qty: 1
            }
            """
        #expect(try ShellSyntax.parseDocument(text) == ["status": .string("open"), "qty": .int32(1)])
    }

    @Test("Field order is kept exactly as typed: catches a sort like { b: 1, a: -1 } reaching the server in another order")
    func fieldOrderIsPreserved() throws {
        let sort = try ShellSyntax.parseDocument("{ b: 1, a: -1, c: 1 }")
        #expect(sort.keys == ["b", "a", "c"])
        #expect(sort.map(\.value) == [.int32(1), .int32(-1), .int32(1)])

        let reversed = try ShellSyntax.parseDocument("{ l: 1, k: 1, j: 1, i: 1, h: 1, g: 1, f: 1, e: 1, d: 1, c: 1, b: 1, a: 1 }")
        #expect(reversed.keys == ["l", "k", "j", "i", "h", "g", "f", "e", "d", "c", "b", "a"])
    }

    @Test("Extended JSON type wrappers work inside shell syntax: catches rejecting a filter pasted as Extended JSON")
    func extendedJSONWrappersInShellSyntax() throws {
        let id = try #require(ObjectId(hex: Self.orderIdHex))
        let date = BSONValue.date(BSONDate(millisecondsSinceEpoch: 1_790_769_600_000))
        #expect(try ShellSyntax.parseDocument(#"{"_id": {"$oid": "66f1c0a2e4b0c9a1d2f3e4a5"}}"#) == ["_id": .objectId(id)])
        #expect(try ShellSyntax.parseDocument(#"{"n": {"$numberLong": "42"}}"#) == ["n": .int64(42)])
        #expect(try ShellSyntax.parseDocument(#"{"at": {"$date": "2026-09-30T12:00:00Z"}}"#) == ["at": date])
        #expect(try ShellSyntax.parseDocument(#"{"at": {"$date": {"$numberLong": "1790769600000"}}}"#) == ["at": date])
        #expect(try ShellSyntax.parseDocument(#"{ _id: { $oid: "66f1c0a2e4b0c9a1d2f3e4a5" } }"#) == ["_id": .objectId(id)])
    }

    @Test("A $regex query operator stays a document: catches { $regex: \"door\" } or { $regex: /door/, $options } being rewritten")
    func regexOperatorStaysADocument() throws {
        #expect(try ShellSyntax.parseDocument(#"{ note: { $regex: "door" } }"#) == ["note": .document(["$regex": .string("door")])])
        let withLiteral = try ShellSyntax.parseDocument(#"{ note: { $regex: /door/, $options: "i" } }"#)
        #expect(withLiteral == ["note": .document(["$regex": .regex(BSONRegex(pattern: "door")), "$options": .string("i")])])
    }

    @Test("A { $regex, $options } pair of strings stays a document, as in the shell: catches $elemMatch failing with \"needs an Object\"")
    func regexOptionsPairStaysADocument() throws {
        let pair = BSONValue.document(["$regex": .string("a"), "$options": .string("i")])
        #expect(try ShellSyntax.parseValue(#"{ $regex: "a", $options: "i" }"#) == pair)
        let filter = try ShellSyntax.parseDocument(#"{ tags: { $elemMatch: { $regex: "^a", $options: "i" } } }"#)
        #expect(filter == ["tags": .document(["$elemMatch": .document(["$regex": .string("^a"), "$options": .string("i")])])])
    }

    @Test("Extended JSON still reads the legacy { $regex, $options } pair as a regex: catches v1 exports imported as documents")
    func extendedJSONReadsTheLegacyRegexPair() throws {
        let document = try ExtendedJSON.parseDocument(#"{"note": {"$regex": "door", "$options": "i"}}"#)
        #expect(document == ["note": .regex(BSONRegex(pattern: "door", options: "i"))])
    }

    @Test("Stored Extended JSON keeps a { $regex, $options } pair of strings as a document: catches a saved query rewritten on load")
    func storedExtendedJSONKeepsTheRegexOptionsPair() throws {
        let text = #"{"tags": {"$elemMatch": {"$regex": "^a", "$options": "i"}}, "sku": {"$regularExpression": {"pattern": "^MUG", "options": "i"}}}"#
        #expect(try ExtendedJSON.parseStoredDocument(text) == [
            "tags": .document(["$elemMatch": .document(["$regex": .string("^a"), "$options": .string("i")])]),
            "sku": .regex(BSONRegex(pattern: "^MUG", options: "i")),
        ])
        // Other input, such as an import, still reads the pair as Extended JSON v1's regex.
        #expect(try ExtendedJSON.parseDocument(text)["tags"] == .document(["$elemMatch": .regex(BSONRegex(pattern: "^a", options: "i"))]))
    }

    static let unicodeNameCases: [(String, String)] = [
        ("{ pr\u{E9}nom: \"Zo\u{E9}\" }", "pr\u{E9}nom"),
        ("{ \u{540D}\u{524D}: 1 }", "\u{540D}\u{524D}"),
        ("{ Gr\u{F6}\u{DF}e_2: 1 }", "Gr\u{F6}\u{DF}e_2"),
        ("{ $pr\u{E9}c\u{E9}dent: 1 }", "$pr\u{E9}c\u{E9}dent"),
        ("{ pre\u{301}nom: 1 }", "pre\u{301}nom"),
        ("{ a\u{200C}b: 1 }", "a\u{200C}b"),
    ]

    @Test("Bare field names follow JavaScript's identifier rules, so any script works: catches { pr\u{E9}nom: \"Zo\u{E9}\" } refused",
          arguments: unicodeNameCases)
    func unicodeBareNames(text: String, name: String) throws {
        let document = try ShellSyntax.parseDocument(text)
        // Bytes, not String ==, so a name changed to another Unicode normal form still fails.
        #expect(document.keys.map { Array($0.utf8) } == [Array(name.utf8)])
    }

    @Test("Field names that differ only in Unicode normal form are different fields: catches \u{E9} and e plus U+0301 refused as a repeat")
    func namesCompareByBytes() throws {
        let document = try ShellSyntax.parseDocument("{ \"\u{E9}\": 1, \"e\u{301}\": 2 }")
        #expect(document.keys.map { Array($0.utf8) } == [Array("\u{E9}".utf8), Array("e\u{301}".utf8)])
    }

    @Test("Extended JSON keeps a repeated field name, which BSON allows: catches an import refusing or dropping one")
    func extendedJSONKeepsRepeatedNames() throws {
        let document = try ExtendedJSON.parseDocument(#"{"a": 1, "a": 2}"#)
        #expect(document == BSONDocument(elements: [BSONElement(key: "a", value: .int32(1)), BSONElement(key: "a", value: .int32(2))]))
    }

    @Test("Strict Extended JSON rejects shell-only syntax: catches an import accepting files other tools can't read",
          arguments: [
              #"{a: 1}"#,
              #"{'a': 1}"#,
              #"{"a": 'x'}"#,
              #"{"a": 1,}"#,
              #"{"a": [1,]}"#,
              #"{"a": 1} // note"#,
              #"{"a": /* note */ 1}"#,
              #"{"_id": ObjectId("66f1c0a2e4b0c9a1d2f3e4a5")}"#,
              #"{"a": /x/}"#,
          ])
    func strictJSONRejectsShellSyntax(_ text: String) throws {
        #expect(throws: ShellSyntaxError.self) { try ExtendedJSON.parseDocument(text) }
        #expect(throws: ShellSyntaxError.self) { try ExtendedJSON.parseStoredDocument(text) }
        // The same text is valid shell syntax, so the rejection is about strictness, not a typo in this test.
        _ = try ShellSyntax.parseDocument(text)
    }

    @Test("Strict Extended JSON still reads plain JSON and type wrappers: catches the strict parser rejecting valid exports")
    func strictJSONAcceptsExtendedJSON() throws {
        let id = try #require(ObjectId(hex: Self.orderIdHex))
        let document = try ExtendedJSON.parseDocument(#"{"a": 1, "b": [true, null, "x"], "_id": {"$oid": "66f1c0a2e4b0c9a1d2f3e4a5"}}"#)
        #expect(document == ["a": .int32(1), "b": .array([.bool(true), .null, .string("x")]), "_id": .objectId(id)])
    }
}
