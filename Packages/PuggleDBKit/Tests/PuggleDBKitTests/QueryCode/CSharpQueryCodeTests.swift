import Foundation
import Testing
@testable import PuggleDBKit

/// C# on MongoDB.Driver: top-level statements, `BsonDocument` collection initializers, the options
/// in `FindOptions<BsonDocument>` or `AggregateOptions`, and the BSON library's classes for exact types.
@Suite("Query Code: C#")
struct CSharpQueryCodeTests {
    private static func literal(_ value: BSONValue) -> (code: String, writer: CSharpQueryCode.Writer) {
        var writer = CSharpQueryCode.Writer()
        let code = writer.value(value).flatText
        return (code, writer)
    }

    @Test("A simple find is a complete program: usings, a client disposed at the end, the filter, the cursor printed")
    func simpleFind() {
        #expect(QueryCode.generate(QueryCodeFixtures.simpleFind, language: .csharp) == """
            using System;
            using MongoDB.Bson;
            using MongoDB.Driver;

            using var client = new MongoClient("mongodb://localhost:27017");
            var collection = client.GetDatabase("shop").GetCollection<BsonDocument>("orders");

            var filter = new BsonDocument { { "status", "shipped" } };
            using var cursor = await collection.FindAsync(filter);
            await cursor.ForEachAsync(document => Console.WriteLine(document));

            """)
    }

    @Test("A find with every option sets them in a FindOptions initializer, braces on lines of their own when it breaks")
    func findWithEveryOption() {
        #expect(QueryCode.generate(QueryCodeFixtures.findWithEveryOption, language: .csharp) == """
            using System;
            using MongoDB.Bson;
            using MongoDB.Driver;

            using var client = new MongoClient("mongodb://localhost:27017");
            var collection = client.GetDatabase("shop").GetCollection<BsonDocument>("orders");

            var filter = new BsonDocument
            {
                { "status", "shipped" },
                { "total", new BsonDocument { { "$gte", 100.5 } } },
            };
            var options = new FindOptions<BsonDocument>
            {
                Projection = new BsonDocument { { "orderNo", 1 }, { "total", 1 } },
                Sort = new BsonDocument { { "total", -1 } },
                Skip = 20,
                Limit = 10,
                Hint = new BsonDocument { { "status", 1 }, { "total", -1 } },
                Collation = Collation.FromBsonDocument(new BsonDocument
                {
                    { "locale", "en" },
                    { "strength", 2 },
                }),
                AllowDiskUse = true,
                MaxTime = TimeSpan.FromMilliseconds(5000),
                Comment = "monthly report",
            };
            using var cursor = await collection.FindAsync(filter, options);
            await cursor.ForEachAsync(document => Console.WriteLine(document));

            """)
    }

    @Test("An aggregation is an array of stage documents and an AggregateOptions initializer")
    func aggregateWithOptions() {
        #expect(QueryCode.generate(QueryCodeFixtures.aggregateWithOptions, language: .csharp) == """
            using System;
            using MongoDB.Bson;
            using MongoDB.Driver;

            using var client = new MongoClient("mongodb://localhost:27017");
            var collection = client.GetDatabase("shop").GetCollection<BsonDocument>("orders");

            var pipeline = new BsonDocument[]
            {
                new BsonDocument { { "$match", new BsonDocument { { "status", "shipped" } } } },
                new BsonDocument
                {
                    { "$group", new BsonDocument
                        {
                            { "_id", "$customer" },
                            { "total", new BsonDocument { { "$sum", "$total" } } },
                        }
                    },
                },
                new BsonDocument { { "$sort", new BsonDocument { { "total", -1 } } } },
            };
            var options = new AggregateOptions
            {
                AllowDiskUse = true,
                Collation = Collation.FromBsonDocument(new BsonDocument
                {
                    { "locale", "en" },
                    { "strength", 2 },
                }),
                Hint = "status_1",
                MaxTime = TimeSpan.FromMilliseconds(5000),
                Comment = "top customers",
            };
            using var cursor = await collection.AggregateAsync<BsonDocument>(pipeline, options);
            await cursor.ForEachAsync(document => Console.WriteLine(document));

            """)
    }

    static let literals = QueryCodeFixtures.literals([
        "42",
        "-2147483648",
        "42L",
        "9007199254740993L",
        "-9223372036854775808L",
        "42.0",
        "0.1",
        "-7.0",
        "1e300",
        "5e-324",
        "new BsonDouble(-0.0)",
        "double.NaN",
        "double.PositiveInfinity",
        "double.NegativeInfinity",
        #"Decimal128.Parse("1.50")"#,
        #""shipped""#,
        #"ObjectId.Parse("66f1c0a2e4b0c9a1d2f3e4a5")"#,
        "true",
        "new DateTime(2026, 9, 28, 14, 3, 11, 123, DateTimeKind.Utc)",
        "new DateTime(2026, 9, 28, 14, 3, 11, DateTimeKind.Utc)",
        "new BsonDateTime(253402300800000)",
        "BsonNull.Value",
        #"new BsonRegularExpression("^sku", "i")"#,
        #"new BsonRegularExpression("a.b", "ilmsux")"#,
        #"new BsonBinaryData(Convert.FromBase64String("AQID"), BsonBinarySubType.Binary)"#,
        #"new BsonBinaryData(Guid.Parse("0e3b2a7c-91d4-4f6a-8b5e-2c1d0f9a8b7e"), GuidRepresentation.Standard)"#,
        #"new BsonBinaryData(Convert.FromBase64String("CAk="), (BsonBinarySubType)0x81)"#,
        "new BsonTimestamp(1790604191, 7)",
        "BsonMinKey.Value",
        "BsonMaxKey.Value",
        #"new BsonJavaScript("x + 1")"#,
        #"new BsonJavaScriptWithScope("x + y", new BsonDocument { { "y", 1 } })"#,
        #"BsonSymbol.Create("sym")"#,
        "BsonUndefined.Value",
        #"new BsonDocument { { "$ref", "shop.orders" }, { "$id", ObjectId.Parse("66f1c0a2e4b0c9a1d2f3e4a5") } }"#,
        #"new BsonDocument { { "b", 1 }, { "a", 2 } }"#,
        "new BsonDocument()",
        #"new BsonArray { 1, "two", BsonNull.Value }"#,
        "new BsonArray()",
    ])

    @Test("Each BSON type keeps its type: int, long and double literals, and BsonValue classes for the rest: catches -0.0, which the implicit conversion turns into 0.0",
          arguments: literals)
    func literal(_ literalCase: LiteralCase) {
        #expect(Self.literal(literalCase.value).code == literalCase.code)
    }

    static let strings = QueryCodeFixtures.strings([
        #""say \"hi\"""#,
        #"@"C:\temp""#,
        #""line\nbreak\ttab\rreturn""#,
        #""a\0b\u0001c\u007F""#,
        #""\u2028\uFEFF\u202E""#,
        "\"caf\u{E9} \u{1F4E6} \u{65E5}\u{672C}\"",
        #""$x #{y} it's""#,
        #"@"^\d+\.\d*$""#,
    ])

    @Test("Strings are verbatim where that saves escaping backslashes, otherwise escaped, with control and invisible characters as \\u",
          arguments: strings)
    func string(_ stringCase: StringCase) {
        #expect(CSharpQueryCode.string(stringCase.text) == stringCase.code)
    }

    @Test("A verbatim string doubles its quotes")
    func verbatimQuotes() {
        #expect(CSharpQueryCode.string("say \"\\d\"") == #"@"say ""\d""""#)
    }

    @Test("A document that repeats a field name allows it, which BsonDocument otherwise refuses with an exception")
    func repeatedNames() {
        let document = BSONDocument(elements: [BSONElement(key: "a", value: .int32(1)), BSONElement(key: "a", value: .int32(2))])
        #expect(Self.literal(.document(document)).code == #"new BsonDocument(allowDuplicateNames: true) { { "a", 1 }, { "a", 2 } }"#)
    }

    @Test("A DBPointer and old-binary subtype 2, which the driver can't send, come with a comment saying what's sent instead")
    func notes() {
        let input = QueryCodeFixtures.find(.array([.dbPointer(namespace: "shop.orders", id: QueryCodeFixtures.id), .binary(BSONBinary(subtype: 2, data: Data([1])))]))
        let code = QueryCode.generate(input, language: .csharp)
        #expect(code.contains("""

            // The C# driver can't send a BSON DBPointer, so it's written as a DBRef
            // document ({ $ref, $id }).
            // The C# driver writes binary subtype 2 (old binary) as subtype 0.
            var filter = new BsonDocument
            """))
        #expect(code.contains(#"new BsonBinaryData(Convert.FromBase64String("AQ=="), (BsonBinarySubType)0x02)"#))
    }

    @Test("A UUID (binary subtype 3 or 4) that isn't 16 bytes long, which BsonBinaryData refuses with an exception, is written as subtype 0 with a comment saying so")
    func uuidLengths() {
        let input = QueryCodeFixtures.find(.array([
            .binary(BSONBinary(subtype: 4, data: Data([1, 2, 3]))), .binary(BSONBinary(subtype: 3, data: Data())),
            .binary(QueryCodeFixtures.uuid), .binary(BSONBinary(subtype: 3, data: Data(repeating: 7, count: 16))),
        ]))
        let code = QueryCode.generate(input, language: .csharp)
        #expect(code.contains("""

            // The C# driver refuses a UUID (binary subtype 3 or 4) that isn't 16 bytes
            // long, so it's written as subtype 0.
            var filter = new BsonDocument
            """))
        #expect(code.contains(#"new BsonBinaryData(Convert.FromBase64String("AQID"), BsonBinarySubType.Binary)"#))
        #expect(code.contains(#"new BsonBinaryData(Convert.FromBase64String(""), BsonBinarySubType.Binary)"#))
        #expect(code.contains(#"new BsonBinaryData(Guid.Parse("0e3b2a7c-91d4-4f6a-8b5e-2c1d0f9a8b7e"), GuidRepresentation.Standard)"#))
        #expect(code.contains(#"new BsonBinaryData(Convert.FromBase64String("BwcHBwcHBwcHBwcHBwcHBw=="), BsonBinarySubType.UuidLegacy)"#))
    }

    @Test("A document or array value breaking over lines is indented under its field name, its element closing on its own line")
    func nestedInitializers() {
        let input = QueryCodeFixtures.find(.document([
            "first": .string(String(repeating: "x", count: 40)),
            "second": .array([.string(String(repeating: "y", count: 40)), .string(String(repeating: "z", count: 40))]),
        ]))
        #expect(QueryCode.generate(input, language: .csharp).contains("""
            var filter = new BsonDocument
            {
                { "value", new BsonDocument
                    {
                        { "first", "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" },
                        { "second", new BsonArray
                            {
                                "yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy",
                                "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz",
                            }
                        },
                    }
                },
            };
            """))
    }

    @Test("A timestamp past 2^31 seconds, which BsonTimestamp(int, int) can't take, is its 64-bit value")
    func largeTimestamp() {
        #expect(Self.literal(.timestamp(BSONTimestamp(seconds: 4_294_967_295, increment: 7))).code
            == "new BsonTimestamp(unchecked((long)0xFFFFFFFF00000007UL))")
    }

    @Test("An empty pipeline is an empty BsonDocument array")
    func emptyPipeline() {
        let input = QueryCodeInput.aggregate(QueryCodeFixtures.orders, pipeline: [], options: AggregateOptions())
        #expect(QueryCode.generate(input, language: .csharp).contains("""
            var pipeline = Array.Empty<BsonDocument>();
            using var cursor = await collection.AggregateAsync<BsonDocument>(pipeline);
            """))
    }
}
