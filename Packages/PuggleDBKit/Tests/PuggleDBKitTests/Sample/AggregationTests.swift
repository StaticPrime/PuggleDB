import Foundation
import Testing
@testable import PuggleDBKit

/// Pipelines give what MongoDB 8.0 gives; expected documents and errors are a real `mongo:8.0` server's answers.
@Suite("Sample server: aggregation")
struct AggregationTests {
    static let documents = [
        #"{ _id: 1, g: "a", v: 1, arr: [3, 1] }"#,
        #"{ _id: 2, g: "b", v: 2.5, arr: [] }"#,
        #"{ _id: 3, g: "a", v: null, arr: [2] }"#,
        #"{ _id: 4, g: 1, v: "x" }"#,
        "{ _id: 5, g: 1.0, arr: null }",
        #"{ _id: 6, g: NumberLong(1), v: NumberDecimal("1.5"), arr: [[0], 9] }"#,
    ]

    private static func run(_ stages: String, on documents: [String] = AggregationTests.documents) throws -> [BSONDocument] {
        let pipeline = try SampleTest.value(stages).arrayValue?.compactMap(\.documentValue) ?? []
        return try AggregationPipeline(pipeline).run(try documents.map(SampleTest.document))
    }

    private static func expected(_ text: String) throws -> [BSONDocument] {
        try SampleTest.value(text).arrayValue?.compactMap(\.documentValue) ?? []
    }

    @Test("$group's accumulators treat equivalent numbers as one key, skip what MongoDB skips, and keep types")
    func group() throws {
        let results = try Self.run(#"""
            [{ $group: { _id: "$g", n: { $sum: 1 }, s: { $sum: "$v" }, a: { $avg: "$v" }, mn: { $min: "$v" }, mx: { $max: "$v" },
                         f: { $first: "$v" }, l: { $last: "$v" }, p: { $push: "$v" }, st: { $addToSet: "$g" }, c: { $count: {} } } },
             { $sort: { _id: 1 } }]
            """#)
        #expect(results == (try Self.expected(#"""
            [{ _id: 1, n: 3, s: NumberDecimal("1.5"), a: NumberDecimal("1.5"), mn: NumberDecimal("1.5"), mx: "x", f: "x",
               l: NumberDecimal("1.5"), p: ["x", NumberDecimal("1.5")], st: [1], c: 3 },
             { _id: "a", n: 2, s: 1, a: 1.0, mn: 1, mx: 1, f: 1, l: null, p: [1, null], st: ["a"], c: 2 },
             { _id: "b", n: 1, s: 2.5, a: 2.5, mn: 2.5, mx: 2.5, f: 2.5, l: 2.5, p: [2.5], st: ["b"], c: 1 }]
            """#)))
        // Groups come out in the order their first documents came in.
        let unsorted = try Self.run(#"[{ $group: { _id: "$g" } }]"#)
        #expect(unsorted.map { $0["_id"] } == [.string("a"), .string("b"), .int32(1)])
        // No input, no groups (not even for _id: null) and no count.
        #expect(try Self.run(#"[{ $group: { _id: null, n: { $sum: 1 } } }]"#, on: []).isEmpty)
        #expect(try Self.run(#"[{ $count: "n" }]"#, on: []).isEmpty)
        #expect(try Self.run(#"[{ $count: "n" }]"#) == [["n": .int32(6)]])
    }

    @Test("$unwind with includeArrayIndex and preserveNullAndEmptyArrays, and without them")
    func unwind() throws {
        let preserved = try Self.run(#"[{ $unwind: { path: "$arr", includeArrayIndex: "i", preserveNullAndEmptyArrays: true } }]"#)
        #expect(preserved == (try Self.expected(#"""
            [{ _id: 1, g: "a", v: 1, arr: 3, i: NumberLong(0) }, { _id: 1, g: "a", v: 1, arr: 1, i: NumberLong(1) },
             { _id: 2, g: "b", v: 2.5, i: null },
             { _id: 3, g: "a", v: null, arr: 2, i: NumberLong(0) },
             { _id: 4, g: 1, v: "x", i: null },
             { _id: 5, g: 1.0, arr: null, i: null },
             { _id: 6, g: NumberLong(1), v: NumberDecimal("1.5"), arr: [0], i: NumberLong(0) },
             { _id: 6, g: NumberLong(1), v: NumberDecimal("1.5"), arr: 9, i: NumberLong(1) }]
            """#)))
        let plain = try Self.run(#"[{ $unwind: "$arr" }, { $project: { arr: 1 } }]"#)
        #expect(plain == (try Self.expected("[{ _id: 1, arr: 3 }, { _id: 1, arr: 1 }, { _id: 3, arr: 2 }, { _id: 6, arr: [0] }, { _id: 6, arr: 9 }]")))
    }

    @Test("Expressions compute with MongoDB's types: integers stay integers, Decimal128 stays exact, null propagates")
    func expressions() throws {
        let results = try Self.run(#"""
            [{ $limit: 1 },
             { $project: { _id: 0, a: { $add: [1, NumberLong(2), 0.5] }, b: { $add: [1, NumberLong(2)] },
                           c: { $multiply: [2, NumberDecimal("1.5")] }, d: { $divide: [7, 2] }, e: { $divide: [6, 2] },
                           f: { $subtract: [5, 7] }, g: { $concat: ["x", null] }, h: { $toUpper: null }, i: { $toLower: 5 },
                           j: { $ifNull: [null, "$nope", "z"] }, k: { $cond: [{ $gt: ["$v", 0] }, "pos", "neg"] }, l: { $size: "$arr" },
                           m: { $literal: "$v" }, n: "$nope", o: { $eq: ["$nope", null] },
                           p: { $add: [ISODate("2026-01-01T00:00:00Z"), 1000] },
                           q: { $subtract: [ISODate("2026-01-02T00:00:00Z"), ISODate("2026-01-01T00:00:00Z")] },
                           r: { $add: [1, null] }, s: { $concat: [] } } }]
            """#)
        #expect(results == (try Self.expected(#"""
            [{ a: 3.5, b: NumberLong(3), c: NumberDecimal("3.0"), d: 3.5, e: 3.0, f: -2, g: null, h: "", i: "5", j: "z", k: "pos",
               l: 2, m: "$v", o: false, p: ISODate("2026-01-01T00:00:01Z"), q: NumberLong(86400000), r: null, s: "" }]
            """#)))
    }

    @Test("Decimal128 arithmetic and rounding come out as mongo:8.0 computes them")
    func decimalArithmetic() throws {
        let results = try Self.run(#"""
            [{ $limit: 1 },
             { $project: { _id: 0,
                 added: { $add: [NumberDecimal("1.5"), 0.1] }, addedHalf: { $add: [NumberDecimal("1.5"), 2.5] },
                 multiplied: { $multiply: [NumberDecimal("2"), 0.1] },
                 summed: { $sum: [2.5, NumberDecimal("1.10")] }, summedTenth: { $sum: [0.1, NumberDecimal("1.10")] },
                 averaged: { $avg: [1, 2] }, converted: { $toDecimal: 0.1 },
                 rounded: { $round: [NumberDecimal("1.15"), 1] }, roundedHundreds: { $round: [NumberDecimal("1234.5"), -2] },
                 roundedInteger: { $round: [1234, -2] }, truncated: { $trunc: [1.789, 2] },
                 ceiling: { $ceil: NumberDecimal("-1.5") }, floor: { $floor: NumberDecimal("-1.5") } } }]
            """#)
        #expect(results == (try Self.expected(#"""
            [{ added: NumberDecimal("1.600000000000000"), addedHalf: NumberDecimal("4.00000000000000"),
               multiplied: NumberDecimal("0.200000000000000"), summed: NumberDecimal("3.60"),
               summedTenth: NumberDecimal("1.200000000000000005551115123125783"), averaged: 1.5,
               converted: NumberDecimal("0.100000000000000"), rounded: NumberDecimal("1.2"), roundedHundreds: NumberDecimal("1.2E+3"),
               roundedInteger: 1200, truncated: 1.78, ceiling: NumberDecimal("-1"), floor: NumberDecimal("-2") }]
            """#)))
        // $group's $sum adds Doubles and integers apart from decimals, then joins them exactly.
        let grouped = try Self.run(#"[{ $group: { _id: null, total: { $sum: "$w" }, mean: { $avg: "$w" } } }]"#, on: [
            "{ w: 2.5 }", "{ w: NumberLong(7) }", #"{ w: NumberDecimal("1.10") }"#, "{ w: -3 }",
        ])
        #expect(grouped == (try Self.expected(#"[{ _id: null, total: NumberDecimal("7.60"), mean: NumberDecimal("1.90") }]"#)))
        let overflowing = try Self.run(#"[{ $group: { _id: null, total: { $sum: "$n" } } }]"#, on: ["{ n: 2147483647 }", "{ n: 1 }"])
        #expect(overflowing == [["_id": .null, "total": .int64(2_147_483_648)]])
    }

    @Test("More expressions: strings, arrays, dates, conversions and switches")
    func moreExpressions() throws {
        let results = try Self.run(#"""
            [{ $project: { _id: 0,
                 parts: { $split: ["pug-life-mug", "-"] }, first: { $arrayElemAt: [["a", "b", "c"], -1] },
                 sub: { $substrCP: ["Puggle", 0, 3] }, length: { $strLenCP: "Pugé" }, trimmed: { $trim: { input: "  wrinkle  " } },
                 inList: { $in: ["b", ["a", "b"]] }, sliced: { $slice: [[1, 2, 3, 4], 1, 2] }, joined: { $concatArrays: [[1], [2, 3]] },
                 year: { $year: ISODate("2026-11-02T12:34:56.789Z") }, dayOfWeek: { $dayOfWeek: ISODate("2026-11-02T12:00:00Z") },
                 dayOfYear: { $dayOfYear: ISODate("2026-11-02T12:00:00Z") },
                 formatted: { $dateToString: { date: ISODate("2026-11-02T12:34:56.789Z"), format: "%Y-%m-%d %H:%M:%S.%L" } },
                 local: { $hour: { date: ISODate("2026-11-02T12:00:00Z"), timezone: "+05:30" } },
                 text: { $toString: 2.5 }, number: { $toInt: "42" }, decimal: { $toDecimal: "19.99" }, truthy: { $toBool: 0 },
                 kind: { $type: "$nope" }, bucket: { $switch: { branches: [{ case: { $gt: [3, 5] }, then: "big" }], default: "small" } },
                 rounded: { $round: [2.5, 0] }, total: { $sum: [1, 2.5, "x"] }, mean: { $avg: [[2, 4, 6]] }, largest: { $max: [1, "a", null] },
                 merged: { $mergeObjects: [{ a: 1 }, { b: 2 }, null] } } },
             { $limit: 1 }]
            """#)
        #expect(results == (try Self.expected(#"""
            [{ parts: ["pug", "life", "mug"], first: "c", sub: "Pug", length: 4, trimmed: "wrinkle", inList: true, sliced: [2, 3],
               joined: [1, 2, 3], year: 2026, dayOfWeek: 2, dayOfYear: 306, formatted: "2026-11-02 12:34:56.789", local: 17,
               text: "2.5", number: 42, decimal: NumberDecimal("19.99"), truthy: false, kind: "missing", bucket: "small",
               rounded: 2.0, total: 3.5, mean: 4.0, largest: "a", merged: { a: 1, b: 2 } }]
            """#)))
    }

    @Test("$addFields replaces fields in place, appends new ones and reaches into embedded documents")
    func addFields() throws {
        let results = try Self.run(#"[{ $limit: 1 }, { $addFields: { v: 9, z: "$g", "n.x": 1 } }]"#)
        #expect(results == (try Self.expected(#"[{ _id: 1, g: "a", v: 9, arr: [3, 1], z: "a", n: { x: 1 } }]"#)))
        let removed = try Self.run(#"[{ $limit: 1 }, { $set: { v: "$$REMOVE" } }, { $unset: ["arr"] }]"#)
        #expect(removed == (try Self.expected(#"[{ _id: 1, g: "a" }]"#)))
    }

    @Test("$lookup matches localField against foreignField with query equality: arrays by element, null with missing")
    func lookup() throws {
        let local = try ["{ _id: 1, k: 1 }", "{ _id: 2 }", "{ _id: 3, k: null }", "{ _id: 4, k: [1, 2] }"].map(SampleTest.document)
        let foreign = try [#"{ _id: "a", f: 1 }"#, #"{ _id: "b" }"#, #"{ _id: "c", f: null }"#, #"{ _id: "d", f: [2, 3] }"#, #"{ _id: "e", f: 1.0 }"#]
            .map(SampleTest.document)
        let pipeline = try AggregationPipeline([
            try SampleTest.document(#"{ $lookup: { from: "l2", localField: "k", foreignField: "f", as: "m" } }"#),
            try SampleTest.document(#"{ $project: { m: "$m._id" } }"#),
        ])
        let context = AggregationContext(now: BSONDate(SampleTest.fixedDate), seed: 1) { name throws(ServerError) in name == "l2" ? foreign : [] }
        #expect(try pipeline.run(local, context: context) == (try Self.expected(#"""
            [{ _id: 1, m: ["a", "e"] }, { _id: 2, m: ["b", "c"] }, { _id: 3, m: ["b", "c"] }, { _id: 4, m: ["a", "d", "e"] }]
            """#)))
    }

    @Test("$facet, $sortByCount, $replaceRoot, $unionWith, $documents and $sample")
    func otherStages() throws {
        let facets = try Self.run(#"[{ $facet: { count: [{ $count: "n" }], letters: [{ $match: { g: { $type: "string" } } }, { $project: { _id: 1 } }] } }]"#)
        #expect(facets == (try Self.expected("[{ count: [{ n: 6 }], letters: [{ _id: 1 }, { _id: 2 }, { _id: 3 }] }]")))
        let counts = try Self.run(#"[{ $sortByCount: "$g" }]"#)
        #expect(counts == (try Self.expected(#"[{ _id: 1, count: 3 }, { _id: "a", count: 2 }, { _id: "b", count: 1 }]"#)))
        let roots = try Self.run(#"[{ $match: { _id: 1 } }, { $replaceRoot: { newRoot: { id: "$_id", group: "$g" } } }]"#)
        #expect(roots == (try Self.expected(#"[{ id: 1, group: "a" }]"#)))
        #expect(throws: ServerError.self) { try Self.run(#"[{ $replaceWith: "$v" }]"#) }
        let literal = try Self.run(#"[{ $documents: [{ x: 1 }, { x: 2 }] }, { $match: { x: 2 } }]"#, on: [])
        #expect(literal == [["x": .int32(2)]])
        // $sample is seeded: the same pick every time.
        let extreme = try Self.run(#"[{ $limit: 1 }, { $project: { _id: 0, s: { $slice: [[1, 2, 3], -9223372036854775807, 9223372036854775807] } } }]"#)
        #expect(extreme == [["s": .array([.int32(1), .int32(2), .int32(3)])]])
        let first = try Self.run(#"[{ $sample: { size: 3 } }]"#)
        let second = try Self.run(#"[{ $sample: { size: 3 } }]"#)
        #expect(first.count == 3)
        #expect(first == second)
        #expect(Set(first.compactMap { $0["_id"]?.exactInteger }).count == 3)
    }

    static let errorCases: [(pipeline: String, error: String)] = [
        ("[{ $foo: 1 }]", "40324 Unrecognized pipeline stage name: '$foo'"),
        ("[{ $match: {}, $limit: 1 }]", "40323 A pipeline stage specification object must contain exactly one field."),
        ("[{ $project: { a: { $foo: 1 } } }]", "31325 Invalid $project :: caused by :: Unknown expression $foo"),
        ("[{ $group: { n: { $sum: 1 } } }]", "15955 a group specification must include an _id"),
        ("[{ $group: { _id: null, n: { $bar: 1 } } }]", "15952 unknown group operator '$bar'"),
        (#"[{ $group: { _id: null, "a.b": { $sum: 1 } } }]"#, "40235 The field name 'a.b' cannot contain '.'"),
        ("[{ $limit: 0 }]", "15958 the limit must be positive"),
        ("[{ $skip: -1 }]", "5107200 invalid argument to $skip stage: Expected a non-negative number in: $skip: -1"),
        ("[{ $sort: {} }]", "15976 $sort stage must have at least one sort key"),
        ("[{ $sort: { a: 2 } }]", "15975 $sort key ordering must be 1 (for ascending) or -1 (for descending)"),
        (#"[{ $unwind: "a" }]"#, "28818 path option to $unwind stage should be prefixed with a '$': a"),
        (#"[{ $count: "" }]"#, "40157 the count field must be a non-empty string"),
        (#"[{ $count: "$x" }]"#, "40158 the count field cannot be a $-prefixed path"),
        (#"[{ $count: "a.b" }]"#, "40160 the count field cannot contain '.'"),
        ("[{ $project: {} }]", "51272 Invalid $project :: caused by :: projection specification must have at least one field"),
        (#"[{ $project: { x: "$$foo" } }]"#, "17276 Invalid $project :: caused by :: Use of undefined variable: foo"),
        ("[{ $sample: { size: -1 } }]", "28747 size argument to $sample must not be negative"),
        (#"[{ $sortByCount: "u" }]"#, "40148 the sortByCount field must be defined as a $-prefixed path or an expression inside an object"),
        (#"[{ $lookup: { from: "w2", localField: "_id", foreignField: "_id" } }]"#, "9 must specify 'as' field for a $lookup"),
        (#"[{ $out: "copy" }]"#, "2 PuggleDB's sample server can't run $out"),
        (#"[{ $match: { $where: "true" } }]"#, "2 $where is not allowed in this context"),
        (#"[{ $project: { x: { $map: { input: [], in: 1 } } } }]"#, "2 PuggleDB's sample server can't run $map"),
    ]

    @Test("Invalid and unsupported stages fail with MongoDB's code and message", arguments: errorCases)
    func errors(_ testCase: (pipeline: String, error: String)) throws {
        do {
            _ = try Self.run(testCase.pipeline)
            Issue.record("Expected \(testCase.error)")
        } catch let error as ServerError {
            #expect(error.codeAndMessage == testCase.error)
        }
    }

    @Test("Errors while evaluating carry MongoDB's codes")
    func runtimeErrors() throws {
        let cases: [(String, String)] = [
            (#"[{ $project: { x: { $divide: ["$v", 0] } } }]"#, "2 can't $divide by zero"),
            (#"[{ $project: { x: { $size: "$nope" } } }]"#, "17124 The argument to $size must be an array, but was of type: missing"),
            (#"[{ $project: { x: { $concat: ["a", "$_id"] } } }]"#, "16702 $concat only supports strings, not int"),
            (#"[{ $project: { x: { $add: ["$g", 1] } } }]"#, "14 $add only supports numeric or date types, not string"),
            (#"[{ $project: { x: { $subtract: ["$g", 1] } } }]"#, "14 can't $subtract int from string"),
            (#"[{ $project: { x: { $multiply: ["$g", 1] } } }]"#, "14 $multiply only supports numeric types, not string"),
            (#"[{ $project: { x: { $add: [ISODate("2026-01-01T00:00:00Z"), ISODate("2026-01-02T00:00:00Z")] } } }]"#,
             "16612 only one date allowed in an $add expression"),
        ]
        for (pipeline, expected) in cases {
            do {
                _ = try Self.run(pipeline)
                Issue.record("Expected \(expected)")
            } catch let error as ServerError {
                #expect(error.codeAndMessage == expected)
            }
        }
    }
}
