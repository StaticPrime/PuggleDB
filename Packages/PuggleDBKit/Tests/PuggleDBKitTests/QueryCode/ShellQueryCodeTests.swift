import Foundation
import Testing
@testable import PuggleDBKit

/// The MongoDB shell's statement: `use`, then `db.getCollection(…)` with the find's cursor methods or
/// the aggregation's options, in shell syntax that keeps every type in the real shell too.
@Suite("Query Code: MongoDB Shell")
struct ShellQueryCodeTests {
    @Test("A simple find is the database, then the statement")
    func simpleFind() {
        #expect(QueryCode.generate(QueryCodeFixtures.simpleFind, language: .shell) == """
            use shop
            db.getCollection("orders").find({ status: "shipped" })

            """)
    }

    @Test("A find with every option puts its filter and projection in find(…) and the rest in cursor methods on the same line, which the shell can't misread")
    func findWithEveryOption() {
        #expect(QueryCode.generate(QueryCodeFixtures.findWithEveryOption, language: .shell) == """
            use shop
            db.getCollection("orders").find(
              { status: "shipped", total: { $gte: 100.5 } },
              { orderNo: 1, total: 1 }
            ).sort({ total: -1 }).skip(20).limit(10).hint({ status: 1, total: -1 }).collation({ locale: "en", strength: 2 }).allowDiskUse(true).maxTimeMS(5000).comment("monthly report")

            """)
    }

    @Test("An aggregation is the pipeline, one stage per line, then the options document")
    func aggregateWithOptions() {
        #expect(QueryCode.generate(QueryCodeFixtures.aggregateWithOptions, language: .shell) == """
            use shop
            db.getCollection("orders").aggregate([
              { $match: { status: "shipped" } },
              { $group: { _id: "$customer", total: { $sum: "$total" } } },
              { $sort: { total: -1 } }
            ], {
              allowDiskUse: true,
              collation: { locale: "en", strength: 2 },
              hint: "status_1",
              maxTimeMS: 5000,
              comment: "top customers"
            })

            """)
    }

    static let literals = QueryCodeFixtures.literals([
        "42",
        "-2147483648",
        #"NumberLong("42")"#,
        #"NumberLong("9007199254740993")"#,
        #"NumberLong("-9223372036854775808")"#,
        "Double(42)",
        "0.1",
        "Double(-7)",
        "Double(1e300)",
        "5.0e-324",
        "-0.0",
        "NaN",
        "Infinity",
        "-Infinity",
        #"NumberDecimal("1.50")"#,
        #""shipped""#,
        #"ObjectId("66f1c0a2e4b0c9a1d2f3e4a5")"#,
        "true",
        #"ISODate("2026-09-28T14:03:11.123Z")"#,
        #"ISODate("2026-09-28T14:03:11.000Z")"#,
        "new Date(253402300800000)",
        "null",
        "/^sku/i",
        #"BSONRegExp("a.b", "ilmsux")"#,
        #"BinData(0, "AQID")"#,
        #"UUID("0e3b2a7c-91d4-4f6a-8b5e-2c1d0f9a8b7e")"#,
        #"BinData(129, "CAk=")"#,
        "Timestamp({ t: 1790604191, i: 7 })",
        "MinKey()",
        "MaxKey()",
        #"Code("x + 1")"#,
        #"Code("x + y", { y: 1 })"#,
        #"BSONSymbol("sym")"#,
        "undefined",
        #"DBPointer("shop.orders", ObjectId("66f1c0a2e4b0c9a1d2f3e4a5"))"#,
        "{ b: 1, a: 2 }",
        "{}",
        #"[1, "two", null]"#,
        "[]",
    ])

    @Test("Each BSON type is written in shell syntax that keeps its type: catches a Double typed as 5.0, which the shell sends as an Int32",
          arguments: literals)
    func literal(_ literalCase: LiteralCase) {
        #expect(ShellQueryCode.value(literalCase.value).flatText == literalCase.code)
    }

    @Test("Each value's text reads back as the same value in the app's own shell syntax: catches a form only one of the two shells understands",
          arguments: literals)
    func readsBack(_ literalCase: LiteralCase) throws {
        #expect(try ShellSyntax.parseValue(literalCase.code) == literalCase.value)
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

    @Test("Strings escape quotes, backslashes, control and invisible characters, and keep other text as it is",
          arguments: strings)
    func string(_ stringCase: StringCase) throws {
        #expect(ShellQueryCode.leafText(.string(stringCase.text)) == stringCase.code)
        #expect(try ShellSyntax.parseValue(stringCase.code) == .string(stringCase.text))
    }

    @Test("A regex is a /literal/ only where the shell sends it unchanged; otherwise BSONRegExp: catches flags or PCRE syntax a JavaScript regex drops or refuses",
          arguments: [
              (BSONRegex(pattern: "^sku-\\d+$", options: "im"), #"/^sku-\d+$/im"#),
              (BSONRegex(pattern: "(?:a|b)(?=c)(?<name>d)", options: ""), "/(?:a|b)(?=c)(?<name>d)/"),
              (BSONRegex(pattern: "a.b", options: "s"), #"BSONRegExp("a.b", "s")"#),
              (BSONRegex(pattern: "(?i)abc", options: ""), #"BSONRegExp("(?i)abc", "")"#),
              (BSONRegex(pattern: "a++", options: ""), #"BSONRegExp("a++", "")"#),
              (BSONRegex(pattern: "a/b", options: "i"), #"BSONRegExp("a/b", "i")"#),
              (BSONRegex(pattern: "", options: ""), #"BSONRegExp("", "")"#),
              (BSONRegex(pattern: "bom\u{FEFF}", options: ""), #"BSONRegExp("bom\ufeff", "")"#),
          ])
    func regex(_ regex: BSONRegex, _ expected: String) throws {
        #expect(ShellQueryCode.leafText(.regex(regex)) == expected)
        #expect(try ShellSyntax.parseValue(expected) == .regex(regex))
    }

    @Test("Field names that aren't identifiers are quoted with the same escapes as strings")
    func keys() {
        let document: BSONDocument = ["a b": .int32(1), "$gt": .int32(2), "": .int32(3), "\u{202E}x": .int32(4)]
        #expect(ShellQueryCode.document(document).flatText == #"{ "a b": 1, $gt: 2, "": 3, "\u202ex": 4 }"#)
    }

    @Test("allowDiskUse is left out of a find without a sort, which the shell refuses and which it wouldn't change")
    func allowDiskUseNeedsASort() {
        let unsorted = QueryCodeInput.find(QueryCodeFixtures.orders, QuerySpec(filter: [:], allowDiskUse: true))
        let sorted = QueryCodeInput.find(QueryCodeFixtures.orders, QuerySpec(filter: [:], sort: ["a": .int32(1)], allowDiskUse: false))
        #expect(!QueryCode.generate(unsorted, language: .shell).contains("allowDiskUse"))
        #expect(QueryCode.generate(sorted, language: .shell).contains(".sort({ a: 1 }).allowDiskUse(false)"))
    }

    @Test("A long cursor method doesn't break a filter that fits on its own: catches the filter split because the comment after it is long")
    func longChainKeepsTheFilter() {
        let input = QueryCodeInput.find(QueryCodeFixtures.orders, QuerySpec(filter: ["customer": .string("Ana")], comment: String(repeating: "long ", count: 20)))
        #expect(QueryCode.generate(input, language: .shell).contains(#"db.getCollection("orders").find({ customer: "Ana" }).comment("long"#))
    }

    @Test("The collection is named with getCollection and a quoted string, whatever its name")
    func collectionName() {
        let input = QueryCodeInput.find(CollectionNamespace(database: "shop", collection: "it's \"odd\""), QuerySpec())
        #expect(QueryCode.generate(input, language: .shell) == "use shop\ndb.getCollection(\"it's \\\"odd\\\"\").find({})\n")
    }
}
