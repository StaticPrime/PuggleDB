import Foundation
import Testing
@testable import PuggleDBKit

/// `$jsonSchema` in the sample server's filters, keyword by keyword. Every expected result here is what MongoDB 8.0.38
/// returned for the same documents and schema.
@Suite("Sample server: $jsonSchema")
struct JSONSchemaTests {
    private static let values: [String] = [
        "{ _id: 1, a: 1 }", "{ _id: 2, a: NumberLong(2) }", "{ _id: 3, a: 1.5 }", #"{ _id: 4, a: NumberDecimal("2.5") }"#, #"{ _id: 5, a: "héllo" }"#,
        #"{ _id: 6, a: "hi" }"#, "{ _id: 7, a: [1, 2, 3] }", "{ _id: 8, a: [1, 1] }", "{ _id: 9, a: { x: 1 } }", "{ _id: 10, a: null }", "{ _id: 11 }",
        "{ _id: 12, a: true }", "{ _id: 13, a: [{ x: 1, y: 2 }, { y: 2, x: 1 }] }", "{ _id: 14, a: [1, 1] }", #"{ _id: 15, a: "😀😀" }"#,
        #"{ _id: 16, a: ISODate("1970-01-01T00:00:00Z") }"#, #"{ _id: 17, a: ObjectId("000000000000000000000000") }"#, "{ _id: 18, a: /re/ }",
        #"{ _id: 19, a: [1, "x"] }"#, "{ _id: 20, a: 4 }", "{ _id: 21, a: 0.30000000000000004 }", #"{ _id: 22, a: NumberDecimal("0.3") }"#,
    ]

    private static let shapes: [String] = [
        "{ _id: 1, a: NumberLong(1) }", "{ _id: 2, a: 1.5 }", "{ _id: 3, a: { x: 1, y: 2 } }", #"{ _id: 4, a: [{ x: 1 }, { x: "s" }] }"#,
        #"{ _id: 5, a: [{ x: "s" }, { x: "t" }] }"#, "{ _id: 6, a: 1.0 }", "{ _id: 7, a: [{ x: 1, y: [1, 2] }, { y: [1, 2], x: 1 }] }",
        "{ _id: 8, a: [[1, 2], [1, 2]] }", "{ _id: 9, a: [{ x: { p: 1, q: 2 } }, { x: { q: 2, p: 1 } }] }", #"{ _id: 10, a: "s", b: 1 }"#,
        #"{ _id: 11, a: BinData(6, "AAAA") }"#, "{ _id: 12, a: [1, 2], b: { c: 3 } }",
    ]

    private static func ids(_ schema: String, in documents: [String]) throws -> [Int] {
        try SampleTest.matchingIDs("{ $jsonSchema: \(schema) }", in: documents.map(SampleTest.document))
    }

    private static func except(_ excluded: Set<Int>, of count: Int = 22) -> [Int] {
        (1...count).filter { !excluded.contains($0) }
    }

    @Test("Types: bsonType's aliases and number, JSON's types, and lists of either")
    func types() throws {
        let cases: [(String, [Int])] = [
            (#"{ properties: { a: { bsonType: "number" } } }"#, [1, 2, 3, 4, 11, 20, 21, 22]),
            (#"{ properties: { a: { type: "number" } } }"#, [1, 2, 3, 4, 11, 20, 21, 22]),
            (#"{ properties: { a: { type: "string" } } }"#, [5, 6, 11, 15]),
            (#"{ properties: { a: { type: "object" } } }"#, [9, 11]),
            (#"{ properties: { a: { type: "array" } } }"#, [7, 8, 11, 13, 14, 19]),
            (#"{ properties: { a: { type: "boolean" } } }"#, [11, 12]),
            (#"{ properties: { a: { type: "null" } } }"#, [10, 11]),
            (#"{ properties: { a: { type: ["string", "null"] } } }"#, [5, 6, 10, 11, 15]),
            (#"{ properties: { a: { bsonType: ["int", "long"] } } }"#, [1, 2, 11, 20]),
            (#"{ properties: { a: { bsonType: "date" } } }"#, [11, 16]),
            (#"{ properties: { a: { bsonType: "objectId" } } }"#, [11, 17]),
            (#"{ properties: { a: { bsonType: "regex" } } }"#, [11, 18]),
            (#"{ properties: { a: { bsonType: "bool" } } }"#, [11, 12]),
            (#"{ properties: { a: { bsonType: "decimal" } } }"#, [4, 11, 22]),
            (#"{ properties: { a: { bsonType: "double" } } }"#, [3, 11, 21]),
            (#"{ bsonType: "object" }"#, Self.except([])),
            (#"{ bsonType: "array" }"#, []),
        ]
        for (schema, expected) in cases {
            #expect(try Self.ids(schema, in: Self.values) == expected, "\(schema)")
        }
    }

    @Test("Numbers: minimum and maximum with draft 4's exclusive flags, multipleOf in decimal; other kinds of values pass")
    func numbers() throws {
        let cases: [(String, [Int])] = [
            ("{ properties: { a: { minimum: 2 } } }", Self.except([1, 3, 21, 22])),
            ("{ properties: { a: { minimum: 2, exclusiveMinimum: true } } }", Self.except([1, 2, 3, 21, 22])),
            ("{ properties: { a: { maximum: 1.5, exclusiveMaximum: true } } }", Self.except([2, 3, 4, 20])),
            ("{ properties: { a: { multipleOf: 2 } } }", Self.except([1, 3, 4, 21, 22])),
            ("{ properties: { a: { multipleOf: 0.1 } } }", Self.except([])),
            (#"{ properties: { a: { multipleOf: NumberDecimal("0.1") } } }"#, Self.except([])),
        ]
        for (schema, expected) in cases {
            #expect(try Self.ids(schema, in: Self.values) == expected, "\(schema)")
        }
        #expect(try Self.ids("{ properties: { a: { minimum: NumberLong(1) } } }", in: Self.shapes) == Self.except([], of: 12))
        #expect(try Self.ids(#"{ properties: { a: { maximum: NumberDecimal("1.5") } } }"#, in: Self.shapes) == Self.except([], of: 12))
    }

    @Test("Strings: lengths in code points (an emoji is one), and pattern")
    func strings() throws {
        #expect(try Self.ids("{ properties: { a: { minLength: 3 } } }", in: Self.values) == Self.except([6, 15]))
        #expect(try Self.ids("{ properties: { a: { maxLength: 2 } } }", in: Self.values) == Self.except([5]))
        #expect(try Self.ids("{ properties: { a: { minLength: 100 } } }", in: Self.values) == Self.except([5, 6, 15]))
        #expect(try Self.ids(#"{ properties: { a: { pattern: "^h" } } }"#, in: Self.values) == Self.except([15]))
        #expect(try Self.ids("{ properties: { a: { maxLength: NumberLong(0) } } }", in: Self.shapes) == Self.except([10], of: 12))
    }

    @Test("enum and uniqueItems compare numbers by value and documents whatever their fields' order")
    func enumsAndUniqueness() throws {
        #expect(try Self.ids(#"{ properties: { a: { enum: [1, "hi"] } } }"#, in: Self.values) == [1, 6, 11])
        #expect(try Self.ids("{ properties: { a: { enum: [{ x: 1 }] } } }", in: Self.values) == [9, 11])
        #expect(try Self.ids("{ properties: { a: { enum: [[1, 1]] } } }", in: Self.values) == [8, 11, 14])
        #expect(try Self.ids("{ properties: { a: { uniqueItems: true } } }", in: Self.values) == Self.except([8, 13, 14]))
        #expect(try Self.ids("{ properties: { a: { enum: [1] } } }", in: Self.shapes) == [1, 6])
        #expect(try Self.ids("{ properties: { a: { enum: [{ y: 2, x: 1 }] } } }", in: Self.shapes) == [3])
        #expect(try Self.ids("{ properties: { a: { uniqueItems: true } } }", in: Self.shapes) == [1, 2, 3, 4, 5, 6, 10, 11, 12])
    }

    @Test("Arrays: items as one schema or a list, additionalItems, minItems and maxItems")
    func arrays() throws {
        let cases: [(String, [Int])] = [
            ("{ properties: { a: { minItems: 3 } } }", Self.except([8, 13, 14, 19])),
            ("{ properties: { a: { maxItems: 1 } } }", Self.except([7, 8, 13, 14, 19])),
            (#"{ properties: { a: { items: { bsonType: "int" } } } }"#, Self.except([13, 19])),
            (#"{ properties: { a: { items: [{ bsonType: "int" }, { bsonType: "string" }] } } }"#, Self.except([7, 8, 13, 14])),
            (#"{ properties: { a: { items: [{ bsonType: "int" }], additionalItems: false } } }"#, Self.except([7, 8, 13, 14, 19])),
            (#"{ properties: { a: { items: [{ bsonType: "int" }], additionalItems: { bsonType: "int" } } } }"#, Self.except([13, 19])),
        ]
        for (schema, expected) in cases {
            #expect(try Self.ids(schema, in: Self.values) == expected, "\(schema)")
        }
        #expect(try Self.ids(#"{ properties: { a: { items: { properties: { x: { bsonType: "int" } } } } } }"#, in: Self.shapes) == [1, 2, 3, 6, 7, 8, 10, 11, 12])
        #expect(try Self.ids("{ properties: { a: { minItems: 1.0 } } }", in: Self.shapes) == Self.except([], of: 12))
    }

    @Test("Objects: required, properties (dotted names as paths), patternProperties, additionalProperties, property counts, dependencies")
    func objects() throws {
        let cases: [(String, [Int])] = [
            ("{ minProperties: 2 }", Self.except([11])),
            ("{ maxProperties: 1 }", [11]),
            (#"{ required: ["a"] }"#, Self.except([11])),
            ("{ properties: { _id: {}, a: {} }, additionalProperties: false }", Self.except([])),
            ("{ additionalProperties: false }", []),
            (#"{ properties: { _id: {} }, additionalProperties: { bsonType: "int" } }"#, [1, 11, 20]),
            (#"{ patternProperties: { "^a$": { bsonType: "string" } } }"#, [5, 6, 11, 15]),
            (#"{ properties: { _id: {} }, patternProperties: { "^a": {} }, additionalProperties: false }"#, Self.except([])),
            (#"{ dependencies: { a: ["b"] } }"#, [11]),
            (#"{ dependencies: { a: { properties: { a: { bsonType: "int" } } } } }"#, [1, 11, 20]),
            (#"{ properties: { a: { properties: { x: { bsonType: "int" } }, required: ["x"] } } }"#, Self.except([])),
            (#"{ properties: { "a.x": { bsonType: "string" } } }"#, Self.except([9, 13])),
            (#"{ title: "t", description: "d", properties: { a: { title: "x", description: "y", bsonType: "int" } } }"#, [1, 11, 20]),
        ]
        for (schema, expected) in cases {
            #expect(try Self.ids(schema, in: Self.values) == expected, "\(schema)")
        }
        let shapeCases: [(String, [Int])] = [
            (#"{ properties: { "a.x": { bsonType: "string" } } }"#, [1, 2, 4, 5, 6, 8, 10, 11, 12]),
            (#"{ required: ["a.x"] }"#, [3, 4, 5, 7, 9]),
            (#"{ required: ["b"] }"#, [10, 12]),
            (#"{ dependencies: { a: ["b"] } }"#, [10, 12]),
            (#"{ properties: { a: { bsonType: "long" } } }"#, [1]),
            (#"{ properties: { a: { type: ["number", "string"] } } }"#, [1, 2, 6, 10]),
            ("{ properties: { a: { additionalProperties: false, properties: { x: {} } } } }", [1, 2, 4, 5, 6, 7, 8, 9, 10, 11, 12]),
            ("{ properties: { a: { encrypt: {} } } }", [11]),
        ]
        for (schema, expected) in shapeCases {
            #expect(try Self.ids(schema, in: Self.shapes) == expected, "\(schema)")
        }
    }

    @Test("Combining: allOf, anyOf, oneOf (exactly one) and not")
    func combining() throws {
        let cases: [(String, [Int])] = [
            (#"{ allOf: [{ required: ["a"] }, { properties: { a: { bsonType: "int" } } }] }"#, [1, 20]),
            (#"{ anyOf: [{ properties: { a: { bsonType: "int" } } }, { properties: { a: { bsonType: "string" } } }] }"#, [1, 5, 6, 11, 15, 20]),
            (#"{ oneOf: [{ properties: { a: { bsonType: "number" } } }, { properties: { a: { bsonType: "int" } } }] }"#, [2, 3, 4, 21, 22]),
            (#"{ not: { required: ["a"] } }"#, [11]),
        ]
        for (schema, expected) in cases {
            #expect(try Self.ids(schema, in: Self.values) == expected, "\(schema)")
        }
    }

    @Test("$jsonSchema works wherever a filter goes: inside $and, $or, $nor and $elemMatch, in count and $match, but not on a field")
    func placement() async throws {
        let documents = try Self.values.map(SampleTest.document)
        #expect(try SampleTest.matchingIDs(#"{ $nor: [{ $jsonSchema: { required: ["a"] } }] }"#, in: documents) == [11])
        // $type matches an array holding a string too, as queries do.
        #expect(try SampleTest.matchingIDs(#"{ $and: [{ $jsonSchema: { required: ["a"] } }, { a: { $type: "string" } }] }"#, in: documents) == [5, 6, 15, 19])
        #expect(try SampleTest.matchingIDs(#"{ a: { $elemMatch: { $jsonSchema: { required: ["y"] } } } }"#, in: documents) == [13])
        let server = try SampleTest.server(collections: ["c": Self.values])
        let count = try await SampleTest.run(server, #"{ count: "c", query: { $jsonSchema: { properties: { a: { bsonType: "string" } } } } }"#)
        #expect(count["n"] == .int32(4))
        let matched = try await SampleTest.run(server, #"{ aggregate: "c", pipeline: [{ $match: { $jsonSchema: { required: ["a"], properties: { a: { type: "array" } } } } }], cursor: {} }"#)
        #expect(SampleTest.batch(matched).compactMap { $0["_id"]?.exactInteger } == [7, 8, 13, 14, 19])
        #expect(throws: ServerError(code: 2, codeName: "BadValue", message: "unknown operator: $jsonSchema")) {
            try QueryMatcher(try SampleTest.document("{ a: { $jsonSchema: {} } }"))
        }
    }

    @Test("Unsupported and malformed schemas get the server's errors: catches a schema the server would refuse that the sample runs")
    func errors() throws {
        let cases: [(String, String)] = [
            (##"{ $ref: "#/x" }"##, "9 $jsonSchema keyword '$ref' is not currently supported"),
            (#"{ properties: { a: { format: "email" } } }"#, "9 $jsonSchema keyword 'format' is not currently supported"),
            ("{ properties: { a: { default: 1 } } }", "9 $jsonSchema keyword 'default' is not currently supported"),
            (#"{ $schema: "x" }"#, "9 $jsonSchema keyword '$schema' is not currently supported"),
            (#"{ id: "x" }"#, "9 $jsonSchema keyword 'id' is not currently supported"),
            ("{ definitions: {} }", "9 $jsonSchema keyword 'definitions' is not currently supported"),
            (#"{ type: "integer" }"#, "9 $jsonSchema type 'integer' is not currently supported."),
            (#"{ type: "foo" }"#, "2 Unknown type name alias: foo"),
            (#"{ type: "int" }"#, "2 Unknown type name alias: int"),
            (#"{ bsonType: "foo" }"#, "2 Unknown type name alias: foo"),
            (#"{ bsonType: "missing" }"#, "2 'missing' is not a legal type name. To query for non-existence of a field, use {$exists:false}."),
            ("{ bsonType: 2 }", "14 $jsonSchema keyword 'bsonType' must be either a string or an array of strings"),
            ("{ bsonType: [] }", "9 $jsonSchema keyword 'bsonType' must name at least one type"),
            (#"{ bsonType: ["int", "int"] }"#, "9 $jsonSchema keyword 'bsonType' has duplicate value: int"),
            (#"{ type: "string", bsonType: "string" }"#, "9 Cannot specify both $jsonSchema keywords 'type' and 'bsonType'"),
            ("{ foo: 1 }", "9 Unknown $jsonSchema keyword: foo"),
            ("{ required: [] }", "9 $jsonSchema keyword 'required' cannot be an empty array"),
            (#"{ required: "a" }"#, "14 $jsonSchema keyword 'required' must be an array, but found an element of type string"),
            (#"{ required: ["a", "a"] }"#, "9 $jsonSchema keyword 'required' array cannot contain duplicate values"),
            (#"{ minimum: "a" }"#, "14 $jsonSchema keyword 'minimum' must be a number"),
            ("{ exclusiveMinimum: true }", "9 $jsonSchema keyword 'minimum' must be a present if exclusiveMinimum is present"),
            ("{ minimum: 1, exclusiveMinimum: 1 }", "14 $jsonSchema keyword 'exclusiveMinimum' must be a boolean"),
            ("{ minLength: -1 }", "9 Expected a non-negative number in: minLength: -1"),
            ("{ minLength: 1.5 }", "9 Expected an integer: minLength: 1.5"),
            ("{ minItems: 1.5 }", "9 Expected an integer: minItems: 1.5"),
            ("{ maxProperties: -1 }", "9 Expected a non-negative number in: maxProperties: -1"),
            ("{ enum: [] }", "9 $jsonSchema keyword 'enum' cannot be an empty array"),
            ("{ enum: [1, 1] }", "9 $jsonSchema keyword 'enum' array cannot contain duplicate values."),
            ("{ enum: 5 }", "14 $jsonSchema keyword 'enum' must be an array, but found an element of type int"),
            ("{ items: 5 }", "14 $jsonSchema keyword 'items' must be an array or an object, not int"),
            ("{ items: [5] }", "14 $jsonSchema keyword 'items' requires that each element of the array is an object, but found a int"),
            ("{ items: [{}], additionalItems: 5 }", "14 $jsonSchema keyword 'additionalItems' must be either an object or a boolean, but got a int"),
            ("{ dependencies: { a: 5 } }", "14 property 'a' in $jsonSchema keyword 'dependencies' must be either an object or an array"),
            ("{ dependencies: { a: [5] } }", "14 array 'a' in $jsonSchema keyword 'dependencies' can only contain strings, but found element of type: int"),
            ("{ dependencies: { a: [] } }", "9 property 'a' in $jsonSchema keyword 'dependencies' cannot be an empty array"),
            (#"{ dependencies: { a: ["b", "b"] } }"#, "9 array 'a' in $jsonSchema keyword 'dependencies' contains duplicate element: b"),
            ("{ multipleOf: 0 }", "9 $jsonSchema keyword 'multipleOf' must have a positive value"),
            ("{ multipleOf: -2 }", "9 $jsonSchema keyword 'multipleOf' must have a positive value"),
            ("{ allOf: [] }", "2 $jsonSchema keyword 'allOf' must be a non-empty array"),
            ("{ anyOf: [5] }", "14 $jsonSchema keyword 'anyOf' must be an array of objects, but found an element of type int"),
            ("{ not: [] }", "14 $jsonSchema keyword 'not' must be an object, but found an element of type array"),
            ("{ title: 5 }", "14 $jsonSchema keyword 'title' must be of type string"),
            ("{ description: 5 }", "14 $jsonSchema keyword 'description' must be of type string"),
            ("{ properties: 5 }", "14 $jsonSchema keyword 'properties' must be an object"),
            ("{ properties: { a: 5 } }", "14 Nested schema for $jsonSchema property 'a' must be an object"),
            ("{ uniqueItems: 1 }", "14 $jsonSchema keyword 'uniqueItems' must be a boolean"),
            ("{ additionalProperties: 5 }", "14 $jsonSchema keyword 'additionalProperties' must be an object or a boolean"),
        ]
        for (schema, expected) in cases {
            let filter = try SampleTest.document("{ $jsonSchema: \(schema) }")
            do throws(ServerError) {
                _ = try QueryMatcher(filter)
                Issue.record("\(schema) was accepted")
            } catch {
                #expect(error.codeAndMessage == expected, "\(schema)")
            }
        }
        #expect(throws: ServerError(code: 14, codeName: "TypeMismatch", message: "$jsonSchema must be an object")) {
            try QueryMatcher(["$jsonSchema": .int32(5)])
        }
        let badPatternProperty = try SampleTest.document(#"{ $jsonSchema: { patternProperties: { "(": {} } } }"#)
        do throws(ServerError) {
            _ = try QueryMatcher(badPatternProperty)
            Issue.record("A bad pattern was accepted")
        } catch {
            #expect(error.code == 2)
            #expect(error.message.hasPrefix("Invalid regular expression: "))
        }
        let badPattern = try SampleTest.document(#"{ $jsonSchema: { properties: { a: { pattern: "(" } } } }"#)
        do throws(ServerError) {
            _ = try QueryMatcher(badPattern)
            Issue.record("A bad pattern was accepted")
        } catch {
            #expect(error.code == 51091)
        }
    }
}
