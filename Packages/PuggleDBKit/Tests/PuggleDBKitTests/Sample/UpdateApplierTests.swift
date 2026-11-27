import Foundation
import Testing
@testable import PuggleDBKit

/// Updates change documents as MongoDB 8.0 changes them; expected documents and errors are a real `mongo:8.0`
/// server's answers for the same document and update.
@Suite("Sample server: updates")
struct UpdateApplierTests {
    struct Case: Sendable, CustomTestStringConvertible {
        var document: String
        var update: String
        var query: String = "{}"
        /// The updated document, or "<code> <message>" for an error.
        var expected: String
        var testDescription: String { update }
    }

    static let cases: [Case] = [
        Case(document: "{ _id: 1 }", update: #"{ $set: { z: 1, a: 1, "m.10": 1, "m.9": 1, "m.b": 2 } }"#,
             expected: #"{ _id: 1, a: 1, m: { "9": 1, "10": 1, b: 2 }, z: 1 }"#),
        Case(document: "{ _id: 1, b: 1 }", update: "{ $set: { a: 1 }, $inc: { c: 1 } }", expected: "{ _id: 1, b: 1, a: 1, c: 1 }"),
        Case(document: "{ _id: 1, a: [1, 2] }", update: #"{ $set: { "a.5": 9 } }"#, expected: "{ _id: 1, a: [1, 2, null, null, null, 9] }"),
        Case(document: "{ _id: 1, a: [1, 2] }", update: #"{ $set: { "a.x": 9 } }"#, expected: "28 Cannot create field 'x' in element {a: [ 1, 2 ]}"),
        Case(document: "{ _id: 1, a: 5 }", update: #"{ $set: { "a.x": 9 } }"#, expected: "28 Cannot create field 'x' in element {a: 5}"),
        Case(document: "{ _id: 1, a: { b: 1 } }", update: #"{ $set: { a: 1, "a.b": 2 } }"#,
             expected: "40 Updating the path 'a.b' would create a conflict at 'a'"),
        Case(document: "{ _id: 1, a: 1 }", update: "{ $set: { a: 2 }, $inc: { a: 1 } }",
             expected: "40 Updating the path 'a' would create a conflict at 'a'"),
        Case(document: "{ _id: 1 }", update: "{ $set: { _id: 2 } }",
             expected: "66 Performing an update on the path '_id' would modify the immutable field '_id'"),
        Case(document: "{ _id: 1 }", update: "{ $set: { _id: 1 } }", expected: "{ _id: 1 }"),
        Case(document: "{ _id: 1 }", update: "{ $unset: { _id: 1 } }",
             expected: "66 Performing an update on the path '_id' would modify the immutable field '_id'"),
        Case(document: "{ _id: 1, a: [1, 2, 3] }", update: #"{ $unset: { "a.1": 1 } }"#, expected: "{ _id: 1, a: [1, null, 3] }"),
        Case(document: "{ _id: 1, a: 1, b: 2 }", update: #"{ $unset: { b: "", c: "" } }"#, expected: "{ _id: 1, a: 1 }"),
        Case(document: #"{ _id: 1, a: "x" }"#, update: "{ $inc: { a: 1 } }",
             expected: "14 Cannot apply $inc to a value of non-numeric type. {_id: 1} has the field 'a' of non-numeric type string"),
        Case(document: "{ _id: 1, a: 1 }", update: #"{ $inc: { a: "x" } }"#, expected: #"14 Cannot increment with non-numeric argument: {a: "x"}"#),
        Case(document: "{ _id: 1, a: NumberInt(2147483647) }", update: "{ $inc: { a: NumberInt(1) } }",
             expected: "{ _id: 1, a: NumberLong(2147483648) }"),
        Case(document: "{ _id: 1, a: NumberLong(9223372036854775807) }", update: "{ $inc: { a: NumberLong(1) } }",
             expected: "2 Failed to apply $inc operations to current value ((NumberLong)9223372036854775807) for document {_id: 1}"),
        Case(document: "{ _id: 1, a: 1 }", update: "{ $inc: { a: 0.5, b: NumberLong(4) } }", expected: "{ _id: 1, a: 1.5, b: NumberLong(4) }"),
        Case(document: #"{ _id: 1, a: NumberDecimal("1.50") }"#, update: #"{ $inc: { a: NumberDecimal("2.50") } }"#,
             expected: #"{ _id: 1, a: NumberDecimal("4.00") }"#),
        Case(document: "{ _id: 1, a: NumberInt(2) }", update: "{ $mul: { a: 2.5, b: NumberLong(3) } }", expected: "{ _id: 1, a: 5.0, b: NumberLong(0) }"),
        Case(document: "{ _id: 1, a: 1, b: 2, c: 3 }", update: #"{ $rename: { a: "z", b: "c" } }"#, expected: "{ _id: 1, c: 2, z: 1 }"),
        Case(document: "{ _id: 1, a: 1 }", update: "{ $rename: { a: 5 } }", expected: "2 The 'to' field for $rename must be a string: a: 5"),
        Case(document: "{ _id: 1, a: { b: 1 } }", update: #"{ $rename: { "a.b": "a" } }"#,
             expected: #"2 The source and target field for $rename must not be on the same path: a.b: "a""#),
        Case(document: "{ _id: 1, a: [1] }", update: "{ $push: { a: { $each: [5, 3, 4], $position: 0, $sort: 1, $slice: 3 } } }",
             expected: "{ _id: 1, a: [1, 3, 4] }"),
        Case(document: "{ _id: 1, a: [{ s: 3 }, { s: 1 }] }", update: "{ $push: { a: { $each: [{ s: 2 }], $sort: { s: -1 } } } }",
             expected: "{ _id: 1, a: [{ s: 3 }, { s: 2 }, { s: 1 }] }"),
        Case(document: "{ _id: 1 }", update: "{ $push: { a: 1 } }", expected: "{ _id: 1, a: [1] }"),
        Case(document: "{ _id: 1, a: 5 }", update: "{ $push: { a: 1 } }",
             expected: "2 The field 'a' must be an array but is of type int in document {_id: 1}"),
        Case(document: "{ _id: 1, a: [1, 1.0, 2] }", update: "{ $addToSet: { a: { $each: [NumberLong(1), 3, 3] } } }",
             expected: "{ _id: 1, a: [1, 1.0, 2, 3] }"),
        Case(document: "{ _id: 1, a: [{ x: 1, y: 2 }, { x: 2 }, 5, { x: 1 }] }", update: "{ $pull: { a: { x: 1 } } }",
             expected: "{ _id: 1, a: [{ x: 2 }, 5] }"),
        Case(document: "{ _id: 1, a: [1, 5, 9] }", update: "{ $pull: { a: { $gte: 5 } } }", expected: "{ _id: 1, a: [1] }"),
        Case(document: #"{ _id: 1, a: ["pug", "beagle", "pug"] }"#, update: #"{ $pull: { a: "pug" } }"#, expected: #"{ _id: 1, a: ["beagle"] }"#),
        Case(document: "{ _id: 1, a: [1, 2, 1, 3] }", update: "{ $pullAll: { a: [1, 3] } }", expected: "{ _id: 1, a: [2] }"),
        Case(document: "{ _id: 1, a: [1, 2, 3] }", update: "{ $pop: { a: -1 } }", expected: "{ _id: 1, a: [2, 3] }"),
        Case(document: "{ _id: 1, a: [1, 2, 3] }", update: "{ $pop: { a: 2 } }", expected: "9 $pop expects 1 or -1, found: 2"),
        Case(document: "{ _id: 1, a: 1 }", update: "{ $pop: { a: 1 } }", expected: "14 Path 'a' contains an element of non-array type 'int'"),
        Case(document: "{ _id: 1, a: 5 }", update: "{ $min: { a: 3, b: 7 }, $max: { c: 1 } }", expected: "{ _id: 1, a: 3, b: 7, c: 1 }"),
        Case(document: "{ _id: 1, a: 5 }", update: #"{ $max: { a: "text" } }"#, expected: #"{ _id: 1, a: "text" }"#),
        Case(document: "{ _id: 1, a: 1 }", update: "{ $foo: { a: 1 } }",
             expected: "9 Unknown modifier: $foo. Expected a valid update modifier or pipeline-style update specified as an array"),
        Case(document: "{ _id: 1, a: 1 }", update: "{ $set: 5 }",
             expected: "9 Modifiers operate on fields but we found type int instead. For example: {$mod: {<field>: ...}} not {$set: 5}"),
        Case(document: "{ _id: 1, a: 1 }", update: "{ $set: { a: 1 }, b: 2 }",
             expected: "9 Unknown modifier: b. Expected a valid update modifier or pipeline-style update specified as an array"),
        Case(document: "{ _id: 1, a: 1 }", update: "{ b: 2, $set: { a: 1 } }",
             expected: "52 The dollar ($) prefixed field '$set' in '$set' is not allowed in the context of an update's replacement document. Consider using an aggregation pipeline with $replaceWith."),
        Case(document: "{ _id: 1, a: 1 }", update: "{ _id: 2, b: 1 }",
             expected: "66 After applying the update, the (immutable) field '_id' was found to have been altered to _id: 2"),
        Case(document: "{ _id: 1, a: 1 }", update: "{ b: 1, _id: 1 }", expected: "{ _id: 1, b: 1 }"),
        Case(document: "{ _id: 1, a: 1 }", update: "{ b: 1 }", expected: "{ _id: 1, b: 1 }"),
        Case(document: "{ _id: 1, a: [{ b: 1 }, { b: 2 }] }", update: #"{ $set: { "a.$.b": 9 } }"#, query: #"{ "a.b": 2 }"#,
             expected: "{ _id: 1, a: [{ b: 1 }, { b: 9 }] }"),
        Case(document: "{ _id: 1, a: [{ b: 1 }, { b: 1 }, { b: 5 }] }", update: #"{ $inc: { "a.$.b": 1 } }"#, query: #"{ "a.b": 1 }"#,
             expected: "{ _id: 1, a: [{ b: 2 }, { b: 1 }, { b: 5 }] }"),
        Case(document: "{ _id: 1, a: [5, 6] }", update: #"{ $set: { "a.$": 9 } }"#, query: "{ a: 6 }", expected: "{ _id: 1, a: [5, 9] }"),
        Case(document: "{ _id: 1, a: [{ b: 1 }, { b: 2 }] }", update: #"{ $set: { "a.$[].b": 9 } }"#,
             expected: "{ _id: 1, a: [{ b: 9 }, { b: 9 }] }"),
        Case(document: "{ _id: 1, a: [{ b: 1 }, { b: 2 }] }", update: #"{ $set: { "a.$.b": 9 } }"#,
             expected: "2 The positional operator did not find the match needed from the query."),
        // Extreme values fail or clamp instead of exhausting memory or overflowing.
        Case(document: "{ _id: 1, a: [] }", update: #"{ $set: { "a.2000000": 1 } }"#, expected: "2 can't backfill array to larger than 1500000 elements"),
        Case(document: "{ _id: 1, a: [1, 2] }", update: "{ $push: { a: { $each: [3], $slice: NumberLong(-9223372036854775808) } } }",
             expected: "{ _id: 1, a: [1, 2, 3] }"),
    ]

    private static func apply(_ testCase: Case, arrayFilters: [BSONValue]? = nil) throws -> Result<BSONDocument, ServerError> {
        let document = try SampleTest.document(testCase.document)
        let matcher = try QueryMatcher(try SampleTest.document(testCase.query))
        var position: Int?
        _ = matcher.matches(document, position: &position)
        do {
            let applier = try UpdateApplier(update: .document(try SampleTest.document(testCase.update)), arrayFilters: arrayFilters)
            return .success(try applier.apply(to: document, position: position, isInsert: false,
                                              now: BSONDate(SampleTest.fixedDate), timestamp: BSONTimestamp(seconds: 1, increment: 1)))
        } catch let error as ServerError {
            return .failure(error)
        }
    }

    @Test("Updates give what MongoDB 8.0 gives", arguments: cases)
    func updates(_ testCase: Case) throws {
        switch try Self.apply(testCase) {
        case .success(let updated):
            #expect(updated == (try SampleTest.document(testCase.expected)), "\(ShellSyntax.format(.document(updated)))")
        case .failure(let error):
            #expect(error.codeAndMessage == testCase.expected)
        }
    }

    @Test("Array filters update only the elements they match, and every filter must be used")
    func arrayFilters() throws {
        let filters: [BSONValue] = [.document(try SampleTest.document(#"{ "e.b": { $gt: 1 } }"#))]
        let updated = try Self.apply(Case(document: "{ _id: 1, a: [{ b: 1 }, { b: 2 }, { b: 3 }] }",
                                          update: #"{ $set: { "a.$[e].b": 0 } }"#, expected: ""), arrayFilters: filters)
        #expect(try updated.get() == (try SampleTest.document("{ _id: 1, a: [{ b: 1 }, { b: 0 }, { b: 0 }] }")))
        let unused = try Self.apply(Case(document: "{ _id: 1, a: 1 }", update: "{ $set: { x: 1 } }", expected: ""),
                                    arrayFilters: filters)
        guard case .failure(let error) = unused else {
            Issue.record("Expected an error")
            return
        }
        #expect(error.codeAndMessage == "9 The array filter for identifier 'e' was not used in the update { $set: { x: 1 } }")
    }

    @Test("$currentDate sets the server's time as a date or a timestamp")
    func currentDate() throws {
        let applier = try UpdateApplier(try SampleTest.document(#"{ $currentDate: { at: true, stamp: { $type: "timestamp" } } }"#))
        let updated = try applier.apply(to: ["_id": .int32(1)], position: nil, isInsert: false, now: BSONDate(SampleTest.fixedDate),
                                        timestamp: BSONTimestamp(seconds: 1_793_620_800, increment: 1))
        #expect(updated["at"] == .date(BSONDate(SampleTest.fixedDate)))
        #expect(updated["stamp"] == .timestamp(BSONTimestamp(seconds: 1_793_620_800, increment: 1)))
    }

    @Test("A pipeline update runs $set and $unset stages, and may not change _id")
    func pipelineUpdate() throws {
        let stages: BSONValue = .array([
            .document(try SampleTest.document(#"{ $set: { total: { $add: ["$price", "$tax"] }, "meta.updated": true } }"#)),
            .document(try SampleTest.document(#"{ $unset: "tax" }"#)),
        ])
        let applier = try UpdateApplier(update: stages, arrayFilters: nil)
        let updated = try applier.apply(to: try SampleTest.document("{ _id: 1, price: 10, tax: 2 }"), position: nil, isInsert: false,
                                        now: BSONDate(SampleTest.fixedDate), timestamp: BSONTimestamp(seconds: 1, increment: 1))
        #expect(updated == (try SampleTest.document("{ _id: 1, price: 10, total: 12, meta: { updated: true } }")))
        let changesID = try UpdateApplier(update: .array([.document(["$set": .document(["_id": .int32(2)])])]), arrayFilters: nil)
        #expect(throws: ServerError.self) {
            try changesID.apply(to: ["_id": .int32(1)], position: nil, isInsert: false, now: BSONDate(SampleTest.fixedDate),
                                timestamp: BSONTimestamp(seconds: 1, increment: 1))
        }
        #expect(throws: ServerError.self) { try UpdateApplier(update: .array([.document(["$group": .document(["_id": .null])])]), arrayFilters: nil) }
    }

    @Test("An upsert inserts the filter's equality fields, then applies the update with $setOnInsert")
    func upsertDocuments() throws {
        let applier = try UpdateApplier(try SampleTest.document("{ $set: { x: 1 }, $setOnInsert: { y: 2 } }"))
        let filter = try QueryMatcher(try SampleTest.document(#"{ "a.b": 5, c: { $gt: 3 }, $and: [{ d: 7 }], _id: 9, e: { $eq: "yes" } }"#))
        let document = try applier.upsertDocument(filter: filter, now: BSONDate(SampleTest.fixedDate), timestamp: BSONTimestamp(seconds: 1, increment: 1))
        #expect(document.keys.first == "_id")
        #expect(document["_id"] == .int32(9))
        #expect(document["a"] == .document(["b": .int32(5)]))
        #expect(document["c"] == nil)
        #expect(document["d"] == .int32(7))
        #expect(document["e"] == .string("yes"))
        #expect(document["x"] == .int32(1))
        #expect(document["y"] == .int32(2))
        // A replacement takes only the filter's _id.
        let replacement = try UpdateApplier(try SampleTest.document("{ z: 1 }"))
        let replaced = try replacement.upsertDocument(filter: try QueryMatcher(try SampleTest.document("{ _id: 4, a: 5 }")),
                                                      now: BSONDate(SampleTest.fixedDate), timestamp: BSONTimestamp(seconds: 1, increment: 1))
        #expect(replaced == (try SampleTest.document("{ _id: 4, z: 1 }")))
    }

    @Test("Decimal128 arithmetic is exact, with IEEE 754 exponents and 34 digits")
    func decimalArithmetic() throws {
        func decimal(_ text: String) -> DecimalNumber { DecimalNumber(Decimal128(text)!) }
        #expect((decimal("1.50") + decimal("2.50")).decimal128.description == "4.00")
        #expect((decimal("0.1") + decimal("0.2")).decimal128.description == "0.3")
        #expect((decimal("19.99") * decimal("3")).decimal128.description == "59.97")
        #expect((decimal("10") - decimal("10.00")).decimal128.description == "0.00")
        #expect(decimal("7").divided(by: decimal("2"))?.decimal128.description == "3.5")
        #expect(decimal("6").divided(by: decimal("2"))?.decimal128.description == "3")
        #expect(decimal("1").divided(by: decimal("3"))?.decimal128.description == "0.3333333333333333333333333333333333")
        #expect(decimal("2").divided(by: decimal("3"))?.decimal128.description == "0.6666666666666666666666666666666667")
        #expect(decimal("1").divided(by: decimal("0")) == nil)
        #expect((decimal("9999999999999999999999999999999999") + decimal("1")).decimal128.description == "1.000000000000000000000000000000000E+34")
        #expect((DecimalNumber(Decimal128("1.5")!) + DecimalNumber(0.1)).decimal128.description == "1.600000000000000")
        #expect((decimal("Infinity") + decimal("-Infinity")).kind == .nan)
    }
}
