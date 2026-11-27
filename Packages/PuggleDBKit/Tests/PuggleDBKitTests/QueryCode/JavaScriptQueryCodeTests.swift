import Foundation
import Testing
@testable import PuggleDBKit

/// Node.js on the `mongodb` package: async/await, the driver's BSON classes for exact types, and a
/// `Map` where an object literal would reorder fields.
@Suite("Query Code: JavaScript (Node.js)")
struct JavaScriptQueryCodeTests {
    private static func literal(_ value: BSONValue) -> (code: String, writer: JavaScriptQueryCode.Writer) {
        var writer = JavaScriptQueryCode.Writer()
        let code = writer.value(value).flatText
        return (code, writer)
    }

    @Test("A simple find is a complete program: require, connect, find, print each document, close")
    func simpleFind() {
        #expect(QueryCode.generate(QueryCodeFixtures.simpleFind, language: .javascript) == """
            const { MongoClient } = require("mongodb");

            async function main() {
              const client = new MongoClient("mongodb://localhost:27017");
              try {
                const collection = client.db("shop").collection("orders");
                const cursor = collection.find({ status: "shipped" });
                for await (const document of cursor) {
                  console.dir(document, { depth: null });
                }
              } finally {
                await client.close();
              }
            }

            main().catch(console.error);

            """)
    }

    @Test("A find with every option passes them in the options object the driver takes")
    func findWithEveryOption() {
        #expect(QueryCode.generate(QueryCodeFixtures.findWithEveryOption, language: .javascript) == """
            const { MongoClient } = require("mongodb");

            async function main() {
              const client = new MongoClient("mongodb://localhost:27017");
              try {
                const collection = client.db("shop").collection("orders");
                const cursor = collection.find(
                  { status: "shipped", total: { $gte: 100.5 } },
                  {
                    projection: { orderNo: 1, total: 1 },
                    sort: { total: -1 },
                    skip: 20,
                    limit: 10,
                    hint: { status: 1, total: -1 },
                    collation: { locale: "en", strength: 2 },
                    allowDiskUse: true,
                    maxTimeMS: 5000,
                    comment: "monthly report"
                  }
                );
                for await (const document of cursor) {
                  console.dir(document, { depth: null });
                }
              } finally {
                await client.close();
              }
            }

            main().catch(console.error);

            """)
    }

    @Test("An aggregation passes the pipeline and its options")
    func aggregateWithOptions() {
        #expect(QueryCode.generate(QueryCodeFixtures.aggregateWithOptions, language: .javascript) == """
            const { MongoClient } = require("mongodb");

            async function main() {
              const client = new MongoClient("mongodb://localhost:27017");
              try {
                const collection = client.db("shop").collection("orders");
                const cursor = collection.aggregate(
                  [
                    { $match: { status: "shipped" } },
                    { $group: { _id: "$customer", total: { $sum: "$total" } } },
                    { $sort: { total: -1 } }
                  ],
                  {
                    allowDiskUse: true,
                    collation: { locale: "en", strength: 2 },
                    hint: "status_1",
                    maxTimeMS: 5000,
                    comment: "top customers"
                  }
                );
                for await (const document of cursor) {
                  console.dir(document, { depth: null });
                }
              } finally {
                await client.close();
              }
            }

            main().catch(console.error);

            """)
    }

    static let literals = QueryCodeFixtures.literals([
        "42",
        "-2147483648",
        #"Long.fromString("42")"#,
        #"Long.fromString("9007199254740993")"#,
        #"Long.fromString("-9223372036854775808")"#,
        "new Double(42)",
        "0.1",
        "new Double(-7)",
        "new Double(1e300)",
        "5e-324",
        "new Double(-0)",
        "NaN",
        "Infinity",
        "-Infinity",
        #"Decimal128.fromString("1.50")"#,
        #""shipped""#,
        #"new ObjectId("66f1c0a2e4b0c9a1d2f3e4a5")"#,
        "true",
        #"new Date("2026-09-28T14:03:11.123Z")"#,
        #"new Date("2026-09-28T14:03:11.000Z")"#,
        "new Date(253402300800000)",
        "null",
        #"new BSONRegExp("^sku", "i")"#,
        #"new BSONRegExp("a.b", "ilmsux")"#,
        #"Binary.createFromBase64("AQID", 0)"#,
        #"new UUID("0e3b2a7c-91d4-4f6a-8b5e-2c1d0f9a8b7e")"#,
        #"Binary.createFromBase64("CAk=", 129)"#,
        "new Timestamp({ t: 1790604191, i: 7 })",
        "new MinKey()",
        "new MaxKey()",
        #"new Code("x + 1")"#,
        #"new Code("x + y", { y: 1 })"#,
        #"new BSONSymbol("sym")"#,
        "null",
        #"{ $ref: "shop.orders", $id: new ObjectId("66f1c0a2e4b0c9a1d2f3e4a5") }"#,
        "{ b: 1, a: 2 }",
        "{}",
        #"[1, "two", null]"#,
        "[]",
    ])

    @Test("Each BSON type keeps its type with the driver's classes: catches a whole-number Double sent as an Int32, or an Int64 rounded through a JavaScript number",
          arguments: literals)
    func literal(_ literalCase: LiteralCase) {
        #expect(Self.literal(literalCase.value).code == literalCase.code)
    }

    static let strings = QueryCodeFixtures.strings([
        #""say \"hi\"""#,
        #""C:\\temp""#,
        #""line\nbreak\ttab\rreturn""#,
        #""a\u0000b\u0001c\u007f""#,
        #""\u2028\ufeff\u202e""#,
        "\"caf\u{E9} \u{1F4E6} \u{65E5}\u{672C}\"",
        #""$x #{y} it's""#,
        #""^\\d+\\.\\d*$""#,
    ])

    @Test("Strings escape quotes, backslashes, control and invisible characters, and keep other text as it is", arguments: strings)
    func string(_ stringCase: StringCase) {
        #expect(JavaScriptQueryCode.string(stringCase.text) == stringCase.code)
    }

    @Test("The require takes exactly the classes the code uses, sorted")
    func importsWhatItUses() {
        let input = QueryCodeFixtures.find(.array([.int64(1), .objectId(QueryCodeFixtures.id), .double(2), .decimal128(QueryCodeFixtures.decimal)]))
        #expect(QueryCode.generate(input, language: .javascript).hasPrefix(
            #"const { Decimal128, Double, Long, MongoClient, ObjectId } = require("mongodb");"#
        ))
    }

    @Test("A require too long for one line lists one class per line")
    func longRequireWraps() {
        let values: [BSONValue] = [.int64(1), .double(2), .decimal128(QueryCodeFixtures.decimal), .objectId(QueryCodeFixtures.id), .minKey, .maxKey, .symbol("s")]
        let code = QueryCode.generate(QueryCodeFixtures.find(.array(values)), language: .javascript)
        #expect(code.hasPrefix("const {\n  BSONSymbol,\n  Decimal128,\n  Double,\n  Long,\n  MaxKey,\n  MinKey,\n  MongoClient,\n  ObjectId\n} = require(\"mongodb\");\n"))
    }

    @Test("A document an object literal would reorder is a Map: catches integer-like field names moved first",
          arguments: [
              (["b": .int32(1), "2": .int32(2)] as BSONDocument, #"new Map([["b", 1], ["2", 2]])"#),
              (["10": .int32(1), "2": .int32(2)] as BSONDocument, #"new Map([["10", 1], ["2", 2]])"#),
              (["2": .int32(2), "10": .int32(1)] as BSONDocument, #"{ "2": 2, "10": 1 }"#),
              (["0": .int32(1), "1": .int32(2), "b": .int32(3)] as BSONDocument, #"{ "0": 1, "1": 2, b: 3 }"#),
              (["01": .int32(1), "b": .int32(2), "4294967295": .int32(3)] as BSONDocument, #"{ "01": 1, b: 2, "4294967295": 3 }"#),
          ])
    func mapKeepsFieldOrder(_ document: BSONDocument, _ expected: String) {
        #expect(Self.literal(.document(document)).code == expected)
    }

    @Test("__proto__ is a computed name: as a plain name it would set the prototype instead of a field")
    func protoField() {
        #expect(Self.literal(.document(["__proto__": .int32(1), "class": .int32(2)])).code == #"{ ["__proto__"]: 1, class: 2 }"#)
    }

    @Test("Undefined and DBPointer, which the driver can't send, come with a comment saying what's sent instead")
    func notes() {
        let input = QueryCodeFixtures.find(.array([.undefined, .dbPointer(namespace: "shop.orders", id: QueryCodeFixtures.id)]))
        let code = QueryCode.generate(input, language: .javascript)
        #expect(code.contains("""
                const collection = client.db("shop").collection("orders");
                // The Node.js driver can't send BSON undefined, so it's written as null.
                // The Node.js driver can't send a BSON DBPointer, so it's written as a DBRef
                // document ({ $ref, $id }).
                const cursor = collection.find({
            """))
    }

    @Test("Sort directions are written 1 or -1, as the driver sends them, and a $meta sort is kept")
    func sortDirections() {
        let input = QueryCodeInput.find(QueryCodeFixtures.orders, QuerySpec(sort: [
            "a": .int64(1), "b": .double(-1), "c": .int32(1), "score": .document(["$meta": .string("textScore")]),
        ]))
        let code = QueryCode.generate(input, language: .javascript)
        #expect(code.contains(#"sort: { a: 1, b: -1, c: 1, score: { $meta: "textScore" } }"#))
        #expect(code.contains("// The Node.js driver sends sort directions as 1 or -1, so they're written that"))
        #expect(!QueryCode.generate(QueryCodeFixtures.findWithEveryOption, language: .javascript).contains("// The Node.js driver"))
    }
}
