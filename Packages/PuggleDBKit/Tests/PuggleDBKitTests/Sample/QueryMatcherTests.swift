import Foundation
import Testing
@testable import PuggleDBKit

/// Query filters match as MongoDB 8.0 matches them. The expected `_id`s of the table-driven cases are what a real
/// `mongo:8.0` server returned for the same documents and filters.
@Suite("Sample server: query matching")
struct QueryMatcherTests {
    struct Case: Sendable, CustomTestStringConvertible {
        var filter: String
        var ids: [Int]
        var testDescription: String { filter }
    }

    /// Arrays, missing fields and nulls, the shapes where array semantics show.
    static let arrayDocuments = [
        "{ _id: 1, a: [1, 2] }",
        "{ _id: 2, a: [] }",
        "{ _id: 3, a: [{ c: 1 }] }",
        "{ _id: 4, a: [{ b: 1 }, { c: 2 }] }",
        "{ _id: 5, a: 5 }",
        "{ _id: 6, a: [[{ b: null }]] }",
        "{ _id: 7 }",
        "{ _id: 8, a: { b: null } }",
        "{ _id: 9, a: null }",
        "{ _id: 10, a: null }",
        "{ _id: 11, a: [null] }",
        "{ _id: 12, a: [{ b: [1, 2] }] }",
        "{ _id: 13, a: [[1, 2]] }",
    ]

    static let arrayCases: [Case] = [
        Case(filter: #"{ "a.b": null }"#, ids: [3, 4, 5, 7, 8, 9, 10]),
        Case(filter: #"{ "a.b": { $exists: false } }"#, ids: [1, 2, 3, 5, 6, 7, 9, 10, 11, 13]),
        Case(filter: #"{ "a.b": { $ne: null } }"#, ids: [1, 2, 6, 11, 12, 13]),
        Case(filter: "{ a: null }", ids: [7, 9, 10, 11]),
        Case(filter: "{ a: { $ne: null } }", ids: [1, 2, 3, 4, 5, 6, 8, 12, 13]),
        Case(filter: "{ a: { $exists: true } }", ids: [1, 2, 3, 4, 5, 6, 8, 9, 10, 11, 12, 13]),
        Case(filter: "{ a: { $exists: false } }", ids: [7]),
        Case(filter: #"{ "a.b": 1 }"#, ids: [4, 12]),
        Case(filter: #"{ "a.b": [1, 2] }"#, ids: [12]),
        Case(filter: "{ a: 1 }", ids: [1]),
        Case(filter: "{ a: [1, 2] }", ids: [1, 13]),
        Case(filter: #"{ "a.0": 1 }"#, ids: [1]),
        Case(filter: #"{ "a.0.b": 1 }"#, ids: [4, 12]),
        Case(filter: #"{ "a.1": 2 }"#, ids: [1]),
        Case(filter: "{ a: { $size: 2 } }", ids: [1, 4]),
        Case(filter: "{ a: { $size: 1 } }", ids: [3, 6, 11, 12, 13]),
        Case(filter: "{ a: { $size: 0 } }", ids: [2]),
        Case(filter: #"{ "a.b": { $size: 2 } }"#, ids: [12]),
        Case(filter: #"{ a: { $type: "array" } }"#, ids: [1, 2, 3, 4, 6, 11, 12, 13]),
        Case(filter: #"{ a: { $type: "number" } }"#, ids: [1, 5]),
        Case(filter: #"{ a: { $type: "null" } }"#, ids: [9, 10, 11]),
        Case(filter: "{ a: { $gte: null } }", ids: [7, 9, 10, 11]),
        Case(filter: "{ a: { $lte: null } }", ids: [7, 9, 10, 11]),
        Case(filter: "{ a: { $gt: null } }", ids: []),
        Case(filter: "{ a: { $lt: null } }", ids: []),
        Case(filter: "{ a: { $in: [null] } }", ids: [7, 9, 10, 11]),
        Case(filter: "{ a: { $nin: [null] } }", ids: [1, 2, 3, 4, 5, 6, 8, 12, 13]),
        Case(filter: "{ a: { $all: [] } }", ids: []),
        Case(filter: "{ a: { $all: [1] } }", ids: [1]),
        Case(filter: "{ a: { $all: [[1, 2]] } }", ids: [1, 13]),
        Case(filter: "{ a: { $elemMatch: { $gt: 1 } } }", ids: [1]),
        Case(filter: "{ a: { $elemMatch: { b: 1 } } }", ids: [4, 12]),
        Case(filter: "{ a: { $elemMatch: { $eq: [1, 2] } } }", ids: [13]),
        Case(filter: "{ a: { $elemMatch: {} } }", ids: [3, 4, 6, 12, 13]),
        Case(filter: "{ a: { $not: { $gt: 1 } } }", ids: [2, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13]),
        Case(filter: "{ a: { $gt: MinKey } }", ids: Array(1...13)),
        Case(filter: "{ a: { $lt: MaxKey } }", ids: Array(1...13)),
        Case(filter: "{ a: { $mod: [2, 1] } }", ids: [1, 5]),
        Case(filter: "{ a: { $eq: [[1, 2]] } }", ids: [13]),
        Case(filter: #"{ a: { $regex: "x", $options: "i", $eq: 1 } }"#, ids: []),
    ]

    @Test("Array, missing and null semantics match MongoDB 8.0's", arguments: arrayCases)
    func arraySemantics(_ testCase: Case) throws {
        let documents = try Self.arrayDocuments.map(SampleTest.document)
        #expect(try SampleTest.matchingIDs(testCase.filter, in: documents) == testCase.ids)
    }

    /// Numeric path parts: positions, and fields named with digits.
    static let positionDocuments = [
        "{ _id: 1, a: [{ b: 1 }] }",
        "{ _id: 2, a: [1] }",
        "{ _id: 3, a: [] }",
        #"{ _id: 4, a: [{ "0": 5 }] }"#,
        "{ _id: 5, a: [{ x: 1 }, { b: 2 }] }",
        #"{ _id: 6, a: { "0": { b: 1 } } }"#,
        "{ _id: 7, a: [[7, 8]] }",
        "{ _id: 8, a: [{ b: [{ c: 1 }, { c: 2 }] }] }",
    ]

    static let positionCases: [Case] = [
        Case(filter: #"{ "a.0.b": null }"#, ids: [1, 4, 5, 8]),
        Case(filter: #"{ "a.0": null }"#, ids: [1, 5, 8]),
        Case(filter: #"{ "a.0": { $exists: false } }"#, ids: [3]),
        Case(filter: #"{ "a.0": { $exists: true } }"#, ids: [1, 2, 4, 5, 6, 7, 8]),
        Case(filter: #"{ "a.0": 5 }"#, ids: [4]),
        Case(filter: #"{ "a.1.b": 2 }"#, ids: [5]),
        Case(filter: #"{ "a.1.b": null }"#, ids: [1, 4, 5, 6, 8]),
        Case(filter: #"{ "a.0.b": 1 }"#, ids: [1, 6]),
        Case(filter: #"{ "a.0": 7 }"#, ids: []),
        Case(filter: #"{ "a.0": [7, 8] }"#, ids: [7]),
        Case(filter: #"{ "a.0.1": 8 }"#, ids: [7]),
        Case(filter: #"{ "a.b.c": 2 }"#, ids: [8]),
        Case(filter: #"{ "a.b.1.c": 2 }"#, ids: [8]),
        Case(filter: #"{ "a.b.c": null }"#, ids: [1, 4, 5, 6]),
    ]

    @Test("Numeric path parts are positions and field names at once, as in MongoDB 8.0", arguments: positionCases)
    func positions(_ testCase: Case) throws {
        let documents = try Self.positionDocuments.map(SampleTest.document)
        #expect(try SampleTest.matchingIDs(testCase.filter, in: documents) == testCase.ids)
    }

    static let errorCases: [(filter: String, error: String)] = [
        (#"{ a: { $type: "missing" } }"#, "2 'missing' is not a legal type name. To query for non-existence of a field, use {$exists:false}."),
        ("{ a: { $size: 2.5 } }", "2 Failed to parse $size. Expected an integer: $size: 2.5"),
        ("{ a: { $size: -1 } }", "2 Failed to parse $size. Expected a non-negative number in: $size: -1"),
        (#"{ a: { $size: "2" } }"#, #"2 Failed to parse $size. Expected a number in: $size: "2""#),
        (#"{ a: { $type: "foo" } }"#, "2 Unknown type name alias: foo"),
        ("{ a: { $foo: 1 } }", "2 unknown operator: $foo"),
        ("{ $foo: 1 }", "2 unknown top level operator: $foo. If you have a field name that starts with a '$' symbol, consider using $getField or $setField."),
        ("{ a: { $mod: [0, 1] } }", "2 divisor cannot be 0"),
        ("{ a: { $mod: [2] } }", "2 malformed mod, not enough elements"),
        ("{ a: { $mod: [2, 1, 3] } }", "2 malformed mod, too many elements"),
        ("{ a: { $in: 5 } }", "2 $in needs an array"),
        ("{ a: { $not: 5 } }", "2 $not argument must be a regex or an object"),
        ("{ a: { $not: {} } }", "2 $not argument must be a non-empty object"),
        ("{ $and: [] }", "2 $and argument must be a non-empty array"),
        ("{ $or: [5] }", "2 $or argument's entries must be objects"),
        (#"{ a: { $options: "i" } }"#, "2 $options needs a $regex"),
        (#"{ a: { $where: "x" } }"#, "2 $where cannot be applied to a field"),
        (#"{ $where: "this.a > 1" }"#, "2 PuggleDB's sample server can't run $where"),
        (#"{ a: { $elemMatch: { $expr: { $gt: ["$b", 1] } } } }"#, "2 $expr can only be applied to the top-level document"),
        (#"{ $text: { $search: "pug" } }"#, "2 PuggleDB's sample server can't run $text"),
        ("{ loc: { $near: [0, 0] } }", "2 PuggleDB's sample server can't run $near"),
    ]

    @Test("Invalid and unsupported filters fail with MongoDB's code and message", arguments: errorCases)
    func errors(_ testCase: (filter: String, error: String)) throws {
        let filter = try SampleTest.document(testCase.filter)
        #expect(throws: ServerError.self) { try QueryMatcher(filter) }
        do {
            _ = try QueryMatcher(filter)
        } catch {
            #expect(error.codeAndMessage == testCase.error)
        }
    }

    @Test("Numbers compare by value across Int32, Int64, Double and Decimal128")
    func numericEquivalence() throws {
        let documents = try [
            "{ _id: 1, n: 1 }", "{ _id: 2, n: 1.0 }", "{ _id: 3, n: NumberLong(1) }", #"{ _id: 4, n: NumberDecimal("1.00") }"#,
            #"{ _id: 5, n: "1" }"#, "{ _id: 6, n: 2.5 }", "{ _id: 7, n: [0, 1] }",
        ].map(SampleTest.document)
        #expect(try SampleTest.matchingIDs("{ n: 1 }", in: documents) == [1, 2, 3, 4, 7])
        #expect(try SampleTest.matchingIDs("{ n: { $eq: NumberLong(1) } }", in: documents) == [1, 2, 3, 4, 7])
        #expect(try SampleTest.matchingIDs(#"{ n: { $in: [NumberDecimal("2.5"), "1"] } }"#, in: documents) == [5, 6])
        #expect(try SampleTest.matchingIDs("{ n: { $gt: 1 } }", in: documents) == [6])
        #expect(try SampleTest.matchingIDs("{ n: { $gte: 1, $lt: 2 } }", in: documents) == [1, 2, 3, 4, 7])
        // Comparisons only match values of the bound's type: the string "1" isn't greater than 0.
        #expect(try SampleTest.matchingIDs("{ n: { $gt: 0 } }", in: documents) == [1, 2, 3, 4, 6, 7])
        #expect(try SampleTest.matchingIDs(#"{ n: { $gte: "" } }"#, in: documents) == [5])
    }

    @Test("Regular expressions: literals, $regex with $options, inside $in and $not, against strings and arrays")
    func regularExpressions() throws {
        let documents = try [
            #"{ _id: 1, name: "Biscuit" }"#, #"{ _id: 2, name: "biscotti" }"#, #"{ _id: 3, name: ["Waffles", "Noodle"] }"#,
            "{ _id: 4, name: 42 }", "{ _id: 5, name: /bis/ }", "{ _id: 6 }",
        ].map(SampleTest.document)
        #expect(try SampleTest.matchingIDs("{ name: /^bis/i }", in: documents) == [1, 2])
        #expect(try SampleTest.matchingIDs(#"{ name: { $regex: "^bis", $options: "i" } }"#, in: documents) == [1, 2])
        #expect(try SampleTest.matchingIDs(#"{ name: { $regex: /dle$/ } }"#, in: documents) == [3])
        #expect(try SampleTest.matchingIDs(#"{ name: { $in: [/^W/, 42] } }"#, in: documents) == [3, 4])
        #expect(try SampleTest.matchingIDs("{ name: { $not: /^bis/i } }", in: documents) == [3, 4, 5, 6])
        // $eq with a regex compares regular expressions; a regex literal also matches the same stored regex.
        #expect(try SampleTest.matchingIDs("{ name: { $eq: /bis/ } }", in: documents) == [5])
        #expect(try SampleTest.matchingIDs("{ name: /bis/ }", in: documents) == [2, 5])
        #expect(throws: ServerError.self) { try QueryMatcher(try SampleTest.document(#"{ name: { $regex: "(" } }"#)) }
        #expect(throws: ServerError.self) { try QueryMatcher(try SampleTest.document(#"{ name: { $regex: "a", $options: "z" } }"#)) }
    }

    @Test("Embedded documents match whole and in field order; dotted paths reach inside them")
    func embeddedDocuments() throws {
        let documents = try [
            #"{ _id: 1, owner: { name: "Ava", city: "Portland" } }"#,
            #"{ _id: 2, owner: { city: "Portland", name: "Ava" } }"#,
            #"{ _id: 3, owner: { name: "Ava", city: "Portland", phone: null } }"#,
        ].map(SampleTest.document)
        #expect(try SampleTest.matchingIDs(#"{ owner: { name: "Ava", city: "Portland" } }"#, in: documents) == [1])
        #expect(try SampleTest.matchingIDs(#"{ "owner.city": "Portland", "owner.name": "Ava" }"#, in: documents) == [1, 2, 3])
        #expect(try SampleTest.matchingIDs(#"{ "owner.phone": null }"#, in: documents) == [1, 2, 3])
        #expect(try SampleTest.matchingIDs(#"{ "owner.phone": { $exists: true } }"#, in: documents) == [3])
    }

    @Test("$and, $or and $nor combine conditions; $comment is ignored")
    func logicalOperators() throws {
        let documents = try (1...6).map { try SampleTest.document("{ _id: \($0), n: \($0), even: \($0 % 2 == 0) }") }
        #expect(try SampleTest.matchingIDs("{ $or: [{ n: 1 }, { n: { $gt: 4 } }] }", in: documents) == [1, 5, 6])
        #expect(try SampleTest.matchingIDs("{ $and: [{ n: { $gt: 1 } }, { n: { $lt: 4 } }], even: true }", in: documents) == [2])
        #expect(try SampleTest.matchingIDs("{ $nor: [{ even: true }, { n: 1 }] }", in: documents) == [3, 5])
        #expect(try SampleTest.matchingIDs(#"{ n: 3, $comment: "why not" }"#, in: documents) == [3])
        #expect(try SampleTest.matchingIDs("{}", in: documents) == [1, 2, 3, 4, 5, 6])
    }

    @Test("$type accepts aliases, numbers and arrays of them")
    func typeOperator() throws {
        let documents = try [
            #"{ _id: 1, v: "text" }"#, "{ _id: 2, v: 1 }", "{ _id: 3, v: NumberLong(1) }", "{ _id: 4, v: 1.5 }",
            #"{ _id: 5, v: ISODate("2026-01-01T00:00:00Z") }"#, "{ _id: 6, v: { x: 1 } }", "{ _id: 7, v: MinKey }",
            "{ _id: 8, v: true }",
        ].map(SampleTest.document)
        #expect(try SampleTest.matchingIDs(#"{ v: { $type: "string" } }"#, in: documents) == [1])
        #expect(try SampleTest.matchingIDs("{ v: { $type: 16 } }", in: documents) == [2])
        #expect(try SampleTest.matchingIDs(#"{ v: { $type: ["long", "double"] } }"#, in: documents) == [3, 4])
        #expect(try SampleTest.matchingIDs(#"{ v: { $type: "date" } }"#, in: documents) == [5])
        #expect(try SampleTest.matchingIDs(#"{ v: { $type: "object" } }"#, in: documents) == [6])
        #expect(try SampleTest.matchingIDs("{ v: { $type: -1 } }", in: documents) == [7])
        #expect(try SampleTest.matchingIDs(#"{ v: { $type: "bool" } }"#, in: documents) == [8])
    }

    @Test("NaN equals only NaN and is never greater or less than anything")
    func notANumber() throws {
        let documents = try ["{ _id: 1, v: NaN }", "{ _id: 2, v: 1 }", "{ _id: 3, v: -1 }"].map(SampleTest.document)
        #expect(try SampleTest.matchingIDs("{ v: NaN }", in: documents) == [1])
        #expect(try SampleTest.matchingIDs("{ v: { $lt: 5 } }", in: documents) == [2, 3])
        #expect(try SampleTest.matchingIDs("{ v: { $gte: NaN } }", in: documents) == [1])
    }

    @Test("$elemMatch on documents needs one element to match every condition, unlike separate dotted conditions")
    func elemMatchVersusDottedConditions() throws {
        let documents = try [
            "{ _id: 1, items: [{ sku: 1, qty: 5 }, { sku: 2, qty: 1 }] }",
            "{ _id: 2, items: [{ sku: 1, qty: 1 }] }",
        ].map(SampleTest.document)
        #expect(try SampleTest.matchingIDs(#"{ "items.sku": 1, "items.qty": { $gt: 2 } }"#, in: documents) == [1])
        #expect(try SampleTest.matchingIDs("{ items: { $elemMatch: { sku: 2, qty: { $gt: 2 } } } }", in: documents) == [])
        #expect(try SampleTest.matchingIDs("{ items: { $elemMatch: { sku: 1, qty: { $gt: 2 } } } }", in: documents) == [1])
        #expect(try SampleTest.matchingIDs("{ items: { $all: [{ $elemMatch: { sku: 1 } }, { $elemMatch: { qty: 1 } }] } }", in: documents) == [1, 2])
    }

    @Test("The match position is the index in the first array the matching condition went through")
    func matchPosition() throws {
        let matcher = try QueryMatcher(try SampleTest.document(#"{ "grades.score": { $gt: 80 } }"#))
        var position: Int?
        let document = try SampleTest.document("{ grades: [{ score: 70 }, { score: 85 }, { score: 90 }] }")
        #expect(matcher.matches(document, position: &position))
        #expect(position == 1)
        let scalar = try QueryMatcher(try SampleTest.document("{ tags: \"b\" }"))
        position = nil
        #expect(scalar.matches(try SampleTest.document(#"{ tags: ["a", "b"] }"#), position: &position))
        #expect(position == 1)
    }
}
