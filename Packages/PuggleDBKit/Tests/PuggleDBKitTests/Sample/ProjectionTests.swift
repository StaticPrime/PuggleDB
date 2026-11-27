import Foundation
import Testing
@testable import PuggleDBKit

/// Find projections and `$project` stages give what MongoDB 8.0 gives; the expected documents are a real `mongo:8.0`
/// server's answers for the same document and projections.
@Suite("Sample server: projections")
struct ProjectionTests {
    static let document = #"""
        { _id: 1, z: 0, a: [1, { b: 2, c: 3 }, [{ b: 4, c: 5 }]], s: { x: 1, y: [1, 2, 3, 4, 5] },
          arr: [{ k: 1, v: "a" }, { k: 2, v: "b" }, { k: 2, v: "c" }], q: "str" }
        """#

    struct Case: Sendable, CustomTestStringConvertible {
        var projection: String
        var expected: String
        var testDescription: String { projection }
    }

    static let cases: [Case] = [
        Case(projection: #"{ "a.b": 1 }"#, expected: "{ _id: 1, a: [{ b: 2 }, [{ b: 4 }]] }"),
        Case(projection: #"{ "a.b": 0 }"#, expected: #"""
            { _id: 1, z: 0, a: [1, { c: 3 }, [{ c: 5 }]], s: { x: 1, y: [1, 2, 3, 4, 5] },
              arr: [{ k: 1, v: "a" }, { k: 2, v: "b" }, { k: 2, v: "c" }], q: "str" }
            """#),
        Case(projection: "{ _id: 0, q: 1 }", expected: #"{ q: "str" }"#),
        Case(projection: "{ _id: 1 }", expected: "{ _id: 1 }"),
        Case(projection: "{ _id: 0, z: 0, a: 0, s: 0, arr: 0 }", expected: #"{ q: "str" }"#),
        Case(projection: #"{ "s.y": { $slice: 2 } }"#, expected: #"""
            { _id: 1, z: 0, a: [1, { b: 2, c: 3 }, [{ b: 4, c: 5 }]], s: { x: 1, y: [1, 2] },
              arr: [{ k: 1, v: "a" }, { k: 2, v: "b" }, { k: 2, v: "c" }], q: "str" }
            """#),
        Case(projection: #"{ q: 1, "s.y": { $slice: 1 } }"#, expected: #"{ _id: 1, s: { y: [1] }, q: "str" }"#),
        Case(projection: #"{ q: 0, "s.y": { $slice: [1, 2] } }"#, expected: #"""
            { _id: 1, z: 0, a: [1, { b: 2, c: 3 }, [{ b: 4, c: 5 }]], s: { x: 1, y: [2, 3] },
              arr: [{ k: 1, v: "a" }, { k: 2, v: "b" }, { k: 2, v: "c" }] }
            """#),
        Case(projection: #"{ _id: 0, "s.y": { $slice: [-2, 1] }, z: 1 }"#, expected: "{ z: 0, s: { y: [4] } }"),
        Case(projection: "{ arr: { $elemMatch: { k: 2 } } }", expected: #"{ _id: 1, arr: [{ k: 2, v: "b" }] }"#),
        Case(projection: "{ q: 1, arr: { $elemMatch: { k: 2 } } }", expected: #"{ _id: 1, q: "str", arr: [{ k: 2, v: "b" }] }"#),
        Case(projection: "{ arr: { $elemMatch: { k: 9 } } }", expected: "{ _id: 1 }"),
        Case(projection: #"{ q: { $toUpper: "$q" } }"#, expected: #"{ _id: 1, q: "STR" }"#),
        Case(projection: #"{ q: "lit", z: 1 }"#, expected: #"{ _id: 1, z: 0, q: "lit" }"#),
        Case(projection: #"{ nw: "$s.x" }"#, expected: "{ _id: 1, nw: 1 }"),
        Case(projection: "{ s: { x: 1 } }", expected: "{ _id: 1, s: { x: 1 } }"),
        Case(projection: "{ s: { y: 0 } }", expected: #"""
            { _id: 1, z: 0, a: [1, { b: 2, c: 3 }, [{ b: 4, c: 5 }]], s: { x: 1 },
              arr: [{ k: 1, v: "a" }, { k: 2, v: "b" }, { k: 2, v: "c" }], q: "str" }
            """#),
        Case(projection: #"{ z: 1, _id: 1, q: 5 }"#, expected: #"{ _id: 1, z: 0, q: "str" }"#),
    ]

    @Test("Find projections give what MongoDB 8.0 gives", arguments: cases)
    func findProjections(_ testCase: Case) throws {
        let projection = try QueryProjection(try SampleTest.document(testCase.projection))
        let result = try projection.apply(to: try SampleTest.document(Self.document))
        #expect(result == (try SampleTest.document(testCase.expected)))
    }

    static let errorCases: [(projection: String, error: String)] = [
        (#"{ a: 1, "a.b": 1 }"#, "31249 Path collision at a.b remaining portion b"),
        (#"{ "a.b": 1, a: 1 }"#, "31250 Path collision at a"),
        ("{ q: 1, a: 0 }", "31254 Cannot do exclusion on field a in inclusion projection"),
        ("{ a: 0, q: 1 }", "31253 Cannot do inclusion on field q in exclusion projection"),
        ("{ a: true, q: false }", "31254 Cannot do exclusion on field q in inclusion projection"),
        (#"{ "s.y": { $slice: [1, -1] } }"#, "28724 First argument to $slice must be an array, but is of type: int"),
        (#"{ "arr.k": { $elemMatch: { k: 1 } } }"#, "31275 Cannot use $elemMatch projection on a nested field."),
    ]

    @Test("Invalid projections fail with MongoDB's code and message", arguments: errorCases)
    func errors(_ testCase: (projection: String, error: String)) throws {
        let specification = try SampleTest.document(testCase.projection)
        do {
            _ = try QueryProjection(specification)
            Issue.record("Expected \(testCase.error)")
        } catch {
            #expect(error.codeAndMessage == testCase.error)
        }
    }

    @Test("The positional projection returns the element the query matched, and fails without one")
    func positional() throws {
        let document = try SampleTest.document(Self.document)
        let projection = try QueryProjection(try SampleTest.document(#"{ "arr.$": 1 }"#))
        #expect(projection.usesPositionalOperator)
        let matcher = try QueryMatcher(try SampleTest.document(#"{ "arr.k": 2 }"#))
        var position: Int?
        #expect(matcher.matches(document, position: &position))
        let projected = try projection.apply(to: document, position: position, now: BSONDate(millisecondsSinceEpoch: 0))
        #expect(projected == (try SampleTest.document(#"{ _id: 1, arr: [{ k: 2, v: "b" }] }"#)))
        #expect(throws: ServerError.self) { try projection.apply(to: document) }
    }

    @Test("$project computes fields after the included ones, in the projection's order, and drops missing ones")
    func aggregationProject() throws {
        let document = try SampleTest.document(#"{ _id: 1, g: "a", v: 1, arr: [3, 1] }"#)
        let reordered = try QueryProjection(try SampleTest.document(#"{ v: "$v", g: 1, nw: "$g", _id: 1 }"#), flavor: .aggregation)
        #expect(try reordered.apply(to: document) == (try SampleTest.document(#"{ _id: 1, g: "a", v: 1, nw: "a" }"#)))
        let withoutID = try QueryProjection(try SampleTest.document(#"{ _id: 0, v: 1, nw: "$g", gone: "$missing" }"#), flavor: .aggregation)
        #expect(try withoutID.apply(to: document) == (try SampleTest.document(#"{ v: 1, nw: "a" }"#)))
        #expect(throws: ServerError.self) { try QueryProjection([:], flavor: .aggregation) }
        // Arrays nested in arrays are projected too, as mongo:8.0 does.
        let nested = try SampleTest.document("{ _id: 1, arr: [[{ b: 1, c: 2 }], { b: 3, c: 4 }] }")
        let included = try QueryProjection(try SampleTest.document(#"{ "arr.b": 1 }"#), flavor: .aggregation)
        #expect(try included.apply(to: nested) == (try SampleTest.document("{ _id: 1, arr: [[{ b: 1 }], { b: 3 }] }")))
        let excluded = try QueryProjection(try SampleTest.document(#"{ "arr.b": 0 }"#), flavor: .aggregation)
        #expect(try excluded.apply(to: nested) == (try SampleTest.document("{ _id: 1, arr: [[{ c: 2 }], { c: 4 }] }")))
        // An empty find projection returns documents whole.
        #expect(try QueryProjection([:]).apply(to: document) == document)
    }
}
