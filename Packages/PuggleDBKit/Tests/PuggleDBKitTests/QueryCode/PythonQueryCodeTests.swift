import Foundation
import Testing
@testable import PuggleDBKit

/// Python on PyMongo: keyword arguments, the bson package's types for exact values, and code laid
/// out in the style Python's code formatters use.
@Suite("Query Code: Python")
struct PythonQueryCodeTests {
    private static func literal(_ value: BSONValue) -> (code: String, writer: PythonQueryCode.Writer) {
        var writer = PythonQueryCode.Writer()
        let code = writer.value(value).flatText
        return (code, writer)
    }

    @Test("A simple find is a complete program: import, connect in a with block, find, print each document")
    func simpleFind() {
        #expect(QueryCode.generate(QueryCodeFixtures.simpleFind, language: .python) == """
            from pymongo import MongoClient

            with MongoClient("mongodb://localhost:27017") as client:
                collection = client["shop"]["orders"]
                cursor = collection.find({"status": "shipped"})
                for document in cursor:
                    print(document)

            """)
    }

    @Test("A find with every option passes them as keyword arguments, a sort or hint as (field, direction) pairs")
    func findWithEveryOption() {
        #expect(QueryCode.generate(QueryCodeFixtures.findWithEveryOption, language: .python) == """
            from pymongo import MongoClient

            with MongoClient("mongodb://localhost:27017") as client:
                collection = client["shop"]["orders"]
                cursor = collection.find(
                    {"status": "shipped", "total": {"$gte": 100.5}},
                    {"orderNo": 1, "total": 1},
                    sort=[("total", -1)],
                    skip=20,
                    limit=10,
                    hint=[("status", 1), ("total", -1)],
                    collation={"locale": "en", "strength": 2},
                    allow_disk_use=True,
                    max_time_ms=5000,
                    comment="monthly report",
                )
                for document in cursor:
                    print(document)

            """)
    }

    @Test("An aggregation passes the pipeline and its options by their command names")
    func aggregateWithOptions() {
        #expect(QueryCode.generate(QueryCodeFixtures.aggregateWithOptions, language: .python) == """
            from pymongo import MongoClient

            with MongoClient("mongodb://localhost:27017") as client:
                collection = client["shop"]["orders"]
                cursor = collection.aggregate(
                    [
                        {"$match": {"status": "shipped"}},
                        {"$group": {"_id": "$customer", "total": {"$sum": "$total"}}},
                        {"$sort": {"total": -1}},
                    ],
                    allowDiskUse=True,
                    collation={"locale": "en", "strength": 2},
                    hint="status_1",
                    maxTimeMS=5000,
                    comment="top customers",
                )
                for document in cursor:
                    print(document)

            """)
    }

    static let literals = QueryCodeFixtures.literals([
        "42",
        "-2147483648",
        "Int64(42)",
        "Int64(9007199254740993)",
        "Int64(-9223372036854775808)",
        "42.0",
        "0.1",
        "-7.0",
        "1e300",
        "5e-324",
        "-0.0",
        #"float("nan")"#,
        #"float("inf")"#,
        #"float("-inf")"#,
        #"Decimal128("1.50")"#,
        #""shipped""#,
        #"ObjectId("66f1c0a2e4b0c9a1d2f3e4a5")"#,
        "True",
        "datetime(2026, 9, 28, 14, 3, 11, 123000, tzinfo=timezone.utc)",
        "datetime(2026, 9, 28, 14, 3, 11, tzinfo=timezone.utc)",
        "DatetimeMS(253402300800000)",
        "None",
        #"Regex("^sku", "i")"#,
        #"Regex("a.b", "ilmsux")"#,
        #"Binary(b64decode("AQID"), 0)"#,
        #"Binary.from_uuid(UUID("0e3b2a7c-91d4-4f6a-8b5e-2c1d0f9a8b7e"))"#,
        #"Binary(b64decode("CAk="), 129)"#,
        "Timestamp(1790604191, 7)",
        "MinKey()",
        "MaxKey()",
        #"Code("x + 1")"#,
        #"Code("x + y", {"y": 1})"#,
        #""sym""#,
        "None",
        #"DBRef("shop.orders", ObjectId("66f1c0a2e4b0c9a1d2f3e4a5"))"#,
        #"{"b": 1, "a": 2}"#,
        "{}",
        #"[1, "two", None]"#,
        "[]",
    ])

    @Test("Each BSON type keeps its type with the bson package's classes: catches an Int64 written as a plain int, which PyMongo sends as an Int32",
          arguments: literals)
    func literal(_ literalCase: LiteralCase) {
        #expect(Self.literal(literalCase.value).code == literalCase.code)
    }

    static let strings = QueryCodeFixtures.strings([
        #"'say "hi"'"#,
        #"r"C:\temp""#,
        #""line\nbreak\ttab\rreturn""#,
        #""a\x00b\x01c\x7f""#,
        #""\u2028\ufeff\u202e""#,
        "\"caf\u{E9} \u{1F4E6} \u{65E5}\u{672C}\"",
        #""$x #{y} it's""#,
        #"r"^\d+\.\d*$""#,
    ])

    @Test("Strings are quoted the way Python's formatters quote them, raw where that saves escaping backslashes, with control and invisible characters escaped",
          arguments: strings)
    func string(_ stringCase: StringCase) {
        #expect(PythonQueryCode.string(stringCase.text) == stringCase.code)
    }

    @Test("A string ending in a backslash, or holding both kinds of quote, isn't raw")
    func rawStringLimits() {
        #expect(PythonQueryCode.string("C:\\temp\\") == #""C:\\temp\\""#)
        #expect(PythonQueryCode.string("it's \"\\d\"") == #"'it\'s "\\d"'"#)
    }

    @Test("Imports are exactly what the code uses: the standard library first, then bson and pymongo, a long line in parentheses")
    func imports() {
        let short = QueryCode.generate(QueryCodeFixtures.find(.array([.binary(QueryCodeFixtures.uuid), .int64(1)])), language: .python)
        #expect(short.hasPrefix("from uuid import UUID\n\nfrom bson import Binary, Int64\nfrom pymongo import MongoClient\n\nwith"))
        let values = QueryCodeFixtures.typeValues.map(\.1)
        let long = QueryCode.generate(QueryCodeFixtures.find(.array(values)), language: .python)
        #expect(long.hasPrefix("""
            from base64 import b64decode
            from datetime import datetime, timezone
            from uuid import UUID

            from bson import (
                Binary,
                Code,
                DatetimeMS,
                DBRef,
                Decimal128,
                Int64,
                MaxKey,
                MinKey,
                ObjectId,
                Regex,
                Timestamp,
            )
            from pymongo import MongoClient

            """))
    }

    @Test("Undefined, symbols and DBPointers, which PyMongo can't send, come with a comment saying what's sent instead")
    func notes() {
        let input = QueryCodeFixtures.find(.array([.undefined, .symbol("s"), .dbPointer(namespace: "shop.orders", id: QueryCodeFixtures.id)]))
        #expect(QueryCode.generate(input, language: .python).contains("""
                collection = client["shop"]["orders"]
                # PyMongo can't send BSON undefined, so it's written as None.
                # PyMongo can't send a BSON symbol, so it's written as a string.
                # PyMongo can't send a BSON DBPointer, so it's written as a DBRef.
                cursor = collection.find(
            """))
    }

    @Test("A Double or Decimal128 sort direction, which PyMongo refuses, is written as the same integer; an Int64 or a $meta sort stays")
    func sortDirections() {
        let input = QueryCodeInput.find(QueryCodeFixtures.orders, QuerySpec(sort: [
            "a": .double(-1), "b": .decimal128(Decimal128(high: 0x3040_0000_0000_0000, low: 1)), "c": .int64(1),
            "score": .document(["$meta": .string("textScore")]),
        ]))
        let code = QueryCode.generate(input, language: .python)
        #expect(code.contains(#"sort=[("a", -1), ("b", 1), ("c", Int64(1)), ("score", {"$meta": "textScore"})],"#))
        #expect(code.contains("# PyMongo takes sort and index directions only as integers, strings or"))
    }

    @Test("An aggregation's hint key pattern is a dict, since aggregate passes it on as it is; a find's is (field, direction) pairs")
    func aggregateHintIsADict() {
        let aggregate = QueryCodeInput.aggregate(QueryCodeFixtures.orders, pipeline: [], options: AggregateOptions(hint: .keyPattern(["_id": .int32(1)])))
        let find = QueryCodeInput.find(QueryCodeFixtures.orders, QuerySpec(hint: .keyPattern(["_id": .int32(1)])))
        #expect(QueryCode.generate(aggregate, language: .python).contains(#"cursor = collection.aggregate([], hint={"_id": 1})"#))
        #expect(QueryCode.generate(find, language: .python).contains(#"cursor = collection.find({}, hint=[("_id", 1)])"#))
    }

    @Test("A call too long for its line puts its arguments together on the next line, as Python's formatters do")
    func longCallsBreakLikeFormattedCode() {
        let input = QueryCodeFixtures.find(.document([
            "first": .date(BSONDate(millisecondsSinceEpoch: 1_790_604_191_123)),
            "second": .document(["nested": .document(["deeper": .document(["deepest": .date(BSONDate(millisecondsSinceEpoch: 1_790_604_191_123))])])]),
        ]))
        let expected = [
            #"                        "deeper": {"#,
            #"                            "deepest": datetime("#,
            #"                                2026, 9, 28, 14, 3, 11, 123000, tzinfo=timezone.utc"#,
            #"                            ),"#,
            #"                        },"#,
        ].joined(separator: "\n")
        #expect(QueryCode.generate(input, language: .python).contains(expected))
    }
}
