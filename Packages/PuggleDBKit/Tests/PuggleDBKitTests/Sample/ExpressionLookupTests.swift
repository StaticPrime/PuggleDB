import Foundation
import Testing
@testable import PuggleDBKit

/// `$expr`, `$convert`, `$getField`, and `$lookup` with `let` and a pipeline: what SQL's translations use, giving what
/// MongoDB 8.0 gives.
@Suite("Sample server: $expr, $convert, $getField and pipeline $lookup")
struct ExpressionLookupTests {
    static let documents = [
        "{ _id: 1, a: 5, b: 3 }",
        "{ _id: 2, a: 1, b: 3 }",
        "{ _id: 3, a: null, b: 3 }",
        "{ _id: 4, b: 3 }",
        #"{ _id: 5, a: "x", b: 3 }"#,
    ]

    private static func run(_ stages: String, on documents: [String] = ExpressionLookupTests.documents,
                            others: [String: [String]] = [:]) throws -> [BSONDocument] {
        let pipeline = try SampleTest.value(stages).arrayValue?.compactMap(\.documentValue) ?? []
        let collections = try others.mapValues { try $0.map(SampleTest.document) }
        let context = AggregationContext(now: BSONDate(SampleTest.fixedDate), seed: 1) { name throws(ServerError) in collections[name] ?? [] }
        return try AggregationPipeline(pipeline).run(try documents.map(SampleTest.document), context: context)
    }

    private static func ids(_ documents: [BSONDocument]) -> [Int] {
        documents.compactMap { $0["_id"]?.exactInteger }
    }

    @Test("$expr compares fields with each other in MongoDB's order of types, where null and missing sort below every value")
    func expr() throws {
        let documents = try Self.documents.map(SampleTest.document)
        #expect(try SampleTest.matchingIDs(#"{ $expr: { $gt: ["$a", "$b"] } }"#, in: documents) == [1, 5])
        #expect(try SampleTest.matchingIDs(#"{ $expr: { $lt: ["$a", "$b"] } }"#, in: documents) == [2, 3, 4])
        #expect(try SampleTest.matchingIDs(#"{ $expr: { $gt: ["$a", null] } }"#, in: documents) == [1, 2, 5])
        #expect(try SampleTest.matchingIDs(#"{ $expr: { $lte: ["$a", null] } }"#, in: documents) == [3, 4])
        #expect(try SampleTest.matchingIDs(#"{ b: 3, $expr: { $eq: [{ $add: ["$a", 1] }, 6] } }"#, in: documents) == [1])
        #expect(try SampleTest.matchingIDs(#"{ $or: [{ $expr: { $eq: ["$a", 1] } }, { _id: 4 }] }"#, in: documents) == [2, 4])
        // One that can't be evaluated (adding "x") doesn't match.
        #expect(try SampleTest.matchingIDs(#"{ $expr: { $gt: [{ $add: ["$a", 1] }, 0] } }"#, in: documents) == [1, 2])
    }

    @Test("$expr in a find, and in a $match that sees the pipeline's $$NOW")
    func exprOnTheServer() async throws {
        let server = try SampleTest.server(collections: ["t": Self.documents.map { $0 }])
        let reply = try await SampleTest.run(server, #"{ find: "t", filter: { $expr: { $gt: ["$a", "$b"] } } }"#)
        #expect(SampleTest.batch(reply).compactMap { $0["_id"]?.exactInteger } == [1, 5])
        let now = try await SampleTest.run(server, #"""
            { aggregate: "t", pipeline: [{ $match: { $expr: { $eq: ["$$NOW", ISODate("2026-11-02T12:00:00Z")] } } }, { $count: "n" }], cursor: {} }
            """#)
        #expect(SampleTest.batch(now) == [["n": .int32(5)]])
    }

    @Test("$convert converts to each type, gives onNull for null and missing, and onError when it can't")
    func convert() throws {
        let results = try Self.run(#"""
            [{ $match: { _id: { $in: [1, 3, 5] } } },
             { $project: { i: { $convert: { input: "$a", to: "int", onError: "bad", onNull: "none" } },
                           s: { $convert: { input: "$b", to: "string" } }, d: { $convert: { input: "$b", to: 1 } },
                           l: { $convert: { input: "$b", to: "long" } }, m: { $convert: { input: "$b", to: "decimal" } },
                           t: { $convert: { input: "$b", to: "bool" } }, n: { $convert: { input: "$missing", to: "int" } } } }]
            """#)
        #expect(results == (try SampleTest.value(#"""
            [{ _id: 1, i: 5, s: "3", d: 3.0, l: NumberLong(3), m: NumberDecimal("3"), t: true, n: null },
             { _id: 3, i: "none", s: "3", d: 3.0, l: NumberLong(3), m: NumberDecimal("3"), t: true, n: null },
             { _id: 5, i: "bad", s: "3", d: 3.0, l: NumberLong(3), m: NumberDecimal("3"), t: true, n: null }]
            """#).arrayValue?.compactMap(\.documentValue)))
        let date = try Self.run(#"[{ $limit: 1 }, { $project: { _id: 0, d: { $convert: { input: "2024-03-01", to: "date" } } } }]"#)
        #expect(date == [["d": .date(BSONDate(iso8601: "2024-03-01")!)]])
        #expect(throws: ServerError.self) { try Self.run(#"[{ $project: { i: { $convert: { input: "$a", to: "int" } } } }]"#) }
        do {
            _ = try Self.run(#"[{ $project: { i: { $convert: { input: "$a", to: "bogus" } } } }]"#)
            Issue.record("Expected an unknown type")
        } catch let error as ServerError {
            #expect(error.codeAndMessage == "2 Unknown type name: bogus")
        }
    }

    @Test("$getField reads a field by its whole name, dots and $ included, from the document or another; a missing input, or one that isn't a document, gives nothing, and null gives null")
    func getField() throws {
        let results = try Self.run(#"""
            [{ $project: { _id: 0, d: { $getField: "a.b" }, p: { $getField: { $literal: "$p" } }, n: { $getField: { field: "c", input: "$x" } },
                           missing: { $getField: "nope" }, fromMissing: { $getField: { field: "c", input: "$none" } },
                           fromNumber: { $getField: { field: "c", input: 5 } }, fromNull: { $getField: { field: "c", input: null } },
                           named: { $getField: { field: { $concat: ["a", ".b"] }, input: "$$ROOT" } } } }]
            """#, on: [#"{ _id: 1, "a.b": 1, "$p": 2, x: { c: 3 } }"#])
        #expect(results == [["d": .int32(1), "p": .int32(2), "n": .int32(3), "fromNull": .null, "named": .int32(1)]])
        do {
            _ = try Self.run(#"[{ $project: { x: { $getField: "$a" } } }]"#, on: ["{ _id: 1, a: 5 }"])
            Issue.record("Expected a name that isn't text to fail")
        } catch let error as ServerError {
            #expect(error.codeAndMessage == "3041704 $getField requires 'field' to evaluate to type String, but got int")
        }
    }

    @Test("$lookup with let and a pipeline binds each document's values for the pipeline's $expr")
    func lookupPipeline() throws {
        let customers = ["{ _id: 10, level: 1 }", "{ _id: 11, level: 5 }", "{ _id: 12, level: 9 }"]
        let results = try Self.run(#"""
            [{ $lookup: { from: "c", let: { limit: "$a" }, pipeline: [{ $match: { $expr: { $lte: ["$level", "$$limit"] } } }, { $project: { _id: 1 } }], as: "m" } },
             { $project: { m: "$m._id" } }]
            """#, others: ["c": customers])
        #expect(results == (try SampleTest.value(#"""
            [{ _id: 1, m: [10, 11] }, { _id: 2, m: [10] }, { _id: 3, m: [] }, { _id: 4, m: [] }, { _id: 5, m: [10, 11, 12] }]
            """#).arrayValue?.compactMap(\.documentValue)))
    }

    @Test("$lookup with localField and foreignField and a pipeline runs the pipeline on the matches; with neither, on every document")
    func lookupBoth() throws {
        let others = ["c": ["{ _id: 1, k: 5, ok: true }", "{ _id: 2, k: 5, ok: false }", "{ _id: 3, k: null }", "{ _id: 4 }"]]
        let matched = try Self.run(#"""
            [{ $lookup: { from: "c", localField: "a", foreignField: "k", pipeline: [{ $match: { ok: true } }], as: "m" } }, { $project: { m: "$m._id" } }]
            """#, on: ["{ _id: 1, a: 5 }", "{ _id: 2 }"], others: others)
        #expect(matched == [["_id": .int32(1), "m": .array([.int32(1)])], ["_id": .int32(2), "m": .array([])]])
        let guarded = try Self.run(#"""
            [{ $lookup: { from: "c", localField: "a", foreignField: "k", pipeline: [{ $match: { k: { $ne: null } } }], as: "m" } }, { $project: { m: "$m._id" } }]
            """#, on: ["{ _id: 2 }"], others: others)
        #expect(guarded == [["_id": .int32(2), "m": .array([])]])
        let every = try Self.run(#"[{ $lookup: { from: "c", pipeline: [], as: "m" } }, { $project: { n: { $size: "$m" } } }]"#,
                                 on: ["{ _id: 1 }"], others: others)
        #expect(every == [["_id": .int32(1), "n": .int32(4)]])
    }

    static let errorCases: [(pipeline: String, error: String)] = [
        (#"[{ $lookup: { from: "c", pipeline: [{ $match: { $expr: "$$nope" } }], as: "m" } }]"#, "17276 Use of undefined variable: nope"),
        (#"[{ $lookup: { from: "c", let: { Bad: 1 }, pipeline: [], as: "m" } }]"#, "9 'Bad' starts with an invalid character for a user variable name"),
        (#"[{ $lookup: { from: "c", let: { "a-b": 1 }, pipeline: [], as: "m" } }]"#, "9 'a-b' contains an invalid character for a variable name: '-'"),
        (#"[{ $match: { $expr: { $foo: 1 } } }]"#, "168 Unrecognized expression '$foo'"),
        (#"[{ $lookup: { from: "c", localField: "a", pipeline: [], as: "m" } }]"#, "9 $lookup requires both or neither of 'localField' and 'foreignField' to be specified"),
        (#"[{ $lookup: { from: "c", pipeline: [{ $out: "x" }], as: "m" } }]"#, "51047 $out is not allowed within a $lookup's sub-pipeline"),
        (#"[{ $match: { a: { $elemMatch: { $expr: true } } } }]"#, "2 $expr can only be applied to the top-level document"),
    ]

    @Test("Invalid $lookup pipelines and misplaced $expr fail with MongoDB's code and message", arguments: errorCases)
    func errors(_ testCase: (pipeline: String, error: String)) throws {
        do {
            _ = try Self.run(testCase.pipeline)
            Issue.record("Expected \(testCase.error)")
        } catch let error as ServerError {
            #expect(error.codeAndMessage == testCase.error)
        }
    }
}
