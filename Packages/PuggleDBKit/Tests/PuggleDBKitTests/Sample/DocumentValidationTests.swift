import Foundation
import Testing
@testable import PuggleDBKit

/// The sample server enforces validators on inserts, updates and findAndModify, at each level and action. Failure
/// details are compared with what MongoDB 8.0.38 sent for the same validator and document.
@Suite("Sample server: document validation")
struct DocumentValidationTests {
    private static let schema = #"""
        { $jsonSchema: { bsonType: "object", required: ["name", "age"], properties: { name: { bsonType: "string", minLength: 2 },
          age: { bsonType: "int", minimum: 0 }, tags: { bsonType: "array", items: { bsonType: "string" } } } } }
        """#

    /// A server whose `test.c` has `validator` and the given level and action.
    private static func server(_ validator: String, level: String? = nil, action: String? = nil) async throws -> InMemoryMongoServer {
        let server = try SampleTest.server()
        var create = "{ create: \"c\", validator: \(validator)"
        if let level { create += ", validationLevel: \"\(level)\"" }
        if let action { create += ", validationAction: \"\(action)\"" }
        let reply = try await SampleTest.run(server, create + " }")
        #expect(SampleTest.isOK(reply), "\(reply)")
        return server
    }

    private static func firstError(_ reply: BSONDocument) -> BSONDocument? {
        reply["writeErrors"]?.arrayValue?.first?.documentValue
    }

    @Test("An insert that fails a $jsonSchema is a write error 121 with the rules it broke, as MongoDB words them")
    func schemaFailure() async throws {
        let server = try await Self.server(Self.schema)
        #expect(SampleTest.isOK(try await SampleTest.run(server, #"{ insert: "c", documents: [{ _id: 1, name: "Ann", age: 30 }] }"#)))
        let reply = try await SampleTest.run(server, #"{ insert: "c", documents: [{ _id: 2, name: "B", age: -1, tags: ["x", 5], extra: true }] }"#)
        #expect(reply["n"] == .int32(0))
        let error = try #require(Self.firstError(reply))
        #expect(error["code"] == .int32(121))
        #expect(error["errmsg"] == .string("Document failed validation"))
        #expect(error["errInfo"] == .document(try SampleTest.document(#"""
            { failingDocumentId: 2, details: { operatorName: "$jsonSchema", schemaRulesNotSatisfied: [{ operatorName: "properties", propertiesNotSatisfied: [
              { propertyName: "name", details: [{ operatorName: "minLength", specifiedAs: { minLength: 2 }, reason: "specified string length was not satisfied",
                consideredValue: "B" }] },
              { propertyName: "age", details: [{ operatorName: "minimum", specifiedAs: { minimum: 0 }, reason: "comparison failed", consideredValue: -1 }] },
              { propertyName: "tags", details: [{ operatorName: "items", reason: "At least one item did not match the sub-schema", itemIndex: 1,
                details: [{ operatorName: "bsonType", specifiedAs: { bsonType: "string" }, reason: "type did not match", consideredValue: 5,
                            consideredType: "int" }] }] }] }] } }
            """#)))
        let missing = try await SampleTest.run(server, #"{ insert: "c", documents: [{ _id: 3 }] }"#)
        #expect(Self.firstError(missing)?["errInfo"] == .document(try SampleTest.document(#"""
            { failingDocumentId: 3, details: { operatorName: "$jsonSchema", schemaRulesNotSatisfied: [
              { operatorName: "required", specifiedAs: { required: ["name", "age"] }, missingProperties: ["age", "name"] }] } }
            """#)))
    }

    @Test("Each keyword's failure is described as MongoDB describes it")
    func keywordDetails() throws {
        let cases: [(schema: String, document: String, rules: String)] = [
            (#"{ properties: { a: { enum: [1, 2] } } }"#, "{ _id: 1, a: 3 }",
             #"[{ operatorName: "properties", propertiesNotSatisfied: [{ propertyName: "a", details: [{ operatorName: "enum", specifiedAs: { enum: [1, 2] }, reason: "value was not found in enum", consideredValue: 3 }] }] }]"#),
            (#"{ properties: { a: { pattern: "^x" } } }"#, #"{ _id: 1, a: "y" }"#,
             #"[{ operatorName: "properties", propertiesNotSatisfied: [{ propertyName: "a", details: [{ operatorName: "pattern", specifiedAs: { pattern: "^x" }, reason: "regular expression did not match", consideredValue: "y" }] }] }]"#),
            ("{ properties: { a: { maximum: 1, exclusiveMaximum: true } } }", "{ _id: 1, a: 1 }",
             #"[{ operatorName: "properties", propertiesNotSatisfied: [{ propertyName: "a", details: [{ operatorName: "maximum", specifiedAs: { maximum: 1, exclusiveMaximum: true }, reason: "comparison failed", consideredValue: 1 }] }] }]"#),
            ("{ properties: { a: { multipleOf: 2 } } }", "{ _id: 1, a: 3 }",
             #"[{ operatorName: "properties", propertiesNotSatisfied: [{ propertyName: "a", details: [{ operatorName: "multipleOf", specifiedAs: { multipleOf: 2 }, reason: "considered value is not a multiple of the specified value", consideredValue: 3 }] }] }]"#),
            ("{ properties: { a: { minItems: 2 } } }", "{ _id: 1, a: [1] }",
             #"[{ operatorName: "properties", propertiesNotSatisfied: [{ propertyName: "a", details: [{ operatorName: "minItems", specifiedAs: { minItems: 2 }, reason: "array did not match specified length", consideredValue: [1], numberOfItems: 1 }] }] }]"#),
            ("{ properties: { a: { uniqueItems: true } } }", "{ _id: 1, a: [1, 1] }",
             #"[{ operatorName: "properties", propertiesNotSatisfied: [{ propertyName: "a", details: [{ operatorName: "uniqueItems", specifiedAs: { uniqueItems: true }, reason: "found a duplicate item", consideredValue: [1, 1], duplicatedValue: 1 }] }] }]"#),
            (#"{ properties: { a: { items: [{ bsonType: "string" }] } } }"#, "{ _id: 1, a: [1] }",
             #"[{ operatorName: "properties", propertiesNotSatisfied: [{ propertyName: "a", details: [{ operatorName: "items", details: [{ itemIndex: 0, details: [{ operatorName: "bsonType", specifiedAs: { bsonType: "string" }, reason: "type did not match", consideredValue: 1, consideredType: "int" }] }] }] }] }]"#),
            ("{ properties: { a: { items: [{}], additionalItems: false } } }", "{ _id: 1, a: [1, 2] }",
             #"[{ operatorName: "properties", propertiesNotSatisfied: [{ propertyName: "a", details: [{ operatorName: "additionalItems", specifiedAs: { additionalItems: false }, reason: "found additional items", additionalItems: [2] }] }] }]"#),
            ("{ properties: { _id: {} }, additionalProperties: false }", "{ _id: 1, a: 1, b: 2 }",
             #"[{ operatorName: "additionalProperties", specifiedAs: { additionalProperties: false }, additionalProperties: ["a", "b"] }]"#),
            (#"{ properties: { _id: {} }, additionalProperties: { bsonType: "string" } }"#, "{ _id: 1, a: 1 }",
             #"[{ operatorName: "additionalProperties", reason: "at least one additional property did not match the subschema", failingProperty: "a", details: [{ operatorName: "bsonType", specifiedAs: { bsonType: "string" }, reason: "type did not match", consideredValue: 1, consideredType: "int" }] }]"#),
            (#"{ patternProperties: { "^a": { bsonType: "string" } } }"#, "{ _id: 1, a: 1 }",
             #"[{ operatorName: "patternProperties", details: [{ propertyName: "a", regexMatched: "^a", details: [{ operatorName: "bsonType", specifiedAs: { bsonType: "string" }, reason: "type did not match", consideredValue: 1, consideredType: "int" }] }] }]"#),
            ("{ minProperties: 3 }", "{ _id: 1 }",
             #"[{ operatorName: "minProperties", specifiedAs: { minProperties: 3 }, reason: "specified number of properties was not satisfied", numberOfProperties: 1 }]"#),
            (#"{ dependencies: { a: ["b", "c"] } }"#, "{ _id: 1, a: 1 }",
             #"[{ operatorName: "dependencies", failingDependencies: [{ conditionalProperty: "a", missingProperties: ["b", "c"] }] }]"#),
            (#"{ dependencies: { a: { required: ["b"] } } }"#, "{ _id: 1, a: 1 }",
             #"[{ operatorName: "dependencies", failingDependencies: [{ conditionalProperty: "a", details: [{ operatorName: "required", specifiedAs: { required: ["b"] }, missingProperties: ["b"] }] }] }]"#),
            (#"{ allOf: [{ required: ["a"] }, { required: ["b"] }] }"#, "{ _id: 1, a: 1 }",
             #"[{ operatorName: "allOf", schemasNotSatisfied: [{ index: 1, details: [{ operatorName: "required", specifiedAs: { required: ["b"] }, missingProperties: ["b"] }] }] }]"#),
            (#"{ oneOf: [{ required: ["_id"] }, { properties: {} }] }"#, "{ _id: 1 }",
             #"[{ operatorName: "oneOf", reason: "more than one subschema matched", matchingSchemaIndexes: [0, 1] }]"#),
            (#"{ not: { required: ["_id"] } }"#, "{ _id: 1 }", #"[{ operatorName: "not", reason: "child expression matched" }]"#),
            (#"{ properties: { a: { bsonType: ["string", "bool"] } } }"#, "{ _id: 1, a: 1 }",
             #"[{ operatorName: "properties", propertiesNotSatisfied: [{ propertyName: "a", details: [{ operatorName: "bsonType", specifiedAs: { bsonType: ["string", "bool"] }, reason: "type did not match", consideredValue: 1, consideredType: "int" }] }] }]"#),
            (#"{ properties: { a: { bsonType: "object", required: ["x"], properties: { y: { bsonType: "int" } } } } }"#, #"{ _id: 1, a: { y: "s" } }"#,
             #"[{ operatorName: "properties", propertiesNotSatisfied: [{ propertyName: "a", details: [{ operatorName: "properties", propertiesNotSatisfied: [{ propertyName: "y", details: [{ operatorName: "bsonType", specifiedAs: { bsonType: "int" }, reason: "type did not match", consideredValue: "s", consideredType: "string" }] }] }, { operatorName: "required", specifiedAs: { required: ["x"] }, missingProperties: ["x"] }] }] }]"#),
            ("{ properties: { a: { encrypt: {} } } }", "{ _id: 1, a: 1 }",
             #"[{ operatorName: "properties", propertiesNotSatisfied: [{ propertyName: "a", details: [{ operatorName: "encrypt", reason: "value was not encrypted" }] }] }]"#),
            // A failing schema's title and description come along, after what names the entry.
            (#"{ properties: { a: { title: "T", description: "D", bsonType: "string" } } }"#, "{ _id: 1, a: 1 }",
             #"[{ operatorName: "properties", propertiesNotSatisfied: [{ propertyName: "a", title: "T", description: "D", details: [{ operatorName: "bsonType", specifiedAs: { bsonType: "string" }, reason: "type did not match", consideredValue: 1, consideredType: "int" }] }] }]"#),
            (#"{ properties: { a: { items: { description: "ID", bsonType: "string" } } } }"#, "{ _id: 1, a: [1] }",
             #"[{ operatorName: "properties", propertiesNotSatisfied: [{ propertyName: "a", details: [{ operatorName: "items", description: "ID", reason: "At least one item did not match the sub-schema", itemIndex: 0, details: [{ operatorName: "bsonType", specifiedAs: { bsonType: "string" }, reason: "type did not match", consideredValue: 1, consideredType: "int" }] }] }] }]"#),
            (#"{ anyOf: [{ description: "AD", required: ["x"] }, { required: ["y"] }] }"#, "{ _id: 1 }",
             #"[{ operatorName: "anyOf", schemasNotSatisfied: [{ index: 0, description: "AD", details: [{ operatorName: "required", specifiedAs: { required: ["x"] }, missingProperties: ["x"] }] }, { index: 1, details: [{ operatorName: "required", specifiedAs: { required: ["y"] }, missingProperties: ["y"] }] }] }]"#),
            (#"{ patternProperties: { "^a": { description: "PD", bsonType: "string" } } }"#, "{ _id: 1, a: 1 }",
             #"[{ operatorName: "patternProperties", details: [{ propertyName: "a", description: "PD", regexMatched: "^a", details: [{ operatorName: "bsonType", specifiedAs: { bsonType: "string" }, reason: "type did not match", consideredValue: 1, consideredType: "int" }] }] }]"#),
            (#"{ properties: { _id: {} }, additionalProperties: { description: "XD", bsonType: "string" } }"#, "{ _id: 1, a: 1 }",
             #"[{ operatorName: "additionalProperties", description: "XD", reason: "at least one additional property did not match the subschema", failingProperty: "a", details: [{ operatorName: "bsonType", specifiedAs: { bsonType: "string" }, reason: "type did not match", consideredValue: 1, consideredType: "int" }] }]"#),
        ]
        for (schema, document, rules) in cases {
            let parsed = try JSONSchema(.document(try SampleTest.document(schema)))
            let failures = parsed.failures(.document(try SampleTest.document(document)))
            #expect(BSONValue.array(failures.map(BSONValue.document)) == (try SampleTest.value(rules)), "\(schema)")
        }
    }

    @Test("A query validator's failure names the clauses it fails, each operator with MongoDB's reason")
    func queryDetails() throws {
        let cases: [(validator: String, document: String, details: String)] = [
            ("{ age: { $gte: 18 } }", "{ _id: 1, age: 10 }",
             #"{ operatorName: "$gte", specifiedAs: { age: { $gte: 18 } }, reason: "comparison failed", consideredValue: 10 }"#),
            ("{ age: { $gte: 18 } }", "{ _id: 2 }", #"{ operatorName: "$gte", specifiedAs: { age: { $gte: 18 } }, reason: "field was missing" }"#),
            (#"{ age: { $gte: 18 }, name: { $type: "string" } }"#, "{ _id: 1, age: 10, name: 5 }", #"""
             { operatorName: "$and", clausesNotSatisfied: [
               { index: 0, details: { operatorName: "$gte", specifiedAs: { age: { $gte: 18 } }, reason: "comparison failed", consideredValue: 10 } },
               { index: 1, details: { operatorName: "$type", specifiedAs: { name: { $type: "string" } }, reason: "type did not match", consideredValue: 5, consideredType: "int" } }] }
             """#),
            ("{ $and: [{ a: { $exists: true } }, { $or: [{ b: 1 }, { c: 1 }] }] }", "{ _id: 1, a: 1, b: 2 }", #"""
             { operatorName: "$and", clausesNotSatisfied: [{ index: 1, details: { operatorName: "$or", clausesNotSatisfied: [
               { index: 0, details: { operatorName: "$eq", specifiedAs: { b: 1 }, reason: "comparison failed", consideredValue: 2 } },
               { index: 1, details: { operatorName: "$eq", specifiedAs: { c: 1 }, reason: "field was missing" } }] } }] }
             """#),
            ("{ a: { $in: [1, 2] } }", "{ _id: 1, a: 3 }",
             #"{ operatorName: "$in", specifiedAs: { a: { $in: [1, 2] } }, reason: "no matching value found in array", consideredValue: 3 }"#),
            ("{ a: { $nin: [1, 2] } }", "{ _id: 1, a: 1 }",
             #"{ operatorName: "$nin", specifiedAs: { a: { $nin: [1, 2] } }, reason: "matching value found in array", consideredValue: 1 }"#),
            ("{ a: { $exists: false } }", "{ _id: 1, a: 1 }", #"{ operatorName: "$exists", specifiedAs: { a: { $exists: false } }, reason: "path does exist" }"#),
            ("{ a: { $ne: 1 } }", "{ _id: 1, a: 1 }",
             #"{ operatorName: "$ne", specifiedAs: { a: { $ne: 1 } }, reason: "comparison succeeded", consideredValue: 1 }"#),
            ("{ $nor: [{ a: 1 }, { b: 1 }] }", "{ _id: 1, a: 1 }", #"""
             { operatorName: "$nor", clausesSatisfied: [{ index: 0, details: { operatorName: "$eq", specifiedAs: { a: 1 }, reason: "comparison succeeded", consideredValue: 1 } }] }
             """#),
            ("{ a: { $not: { $gt: 1 } } }", "{ _id: 1, a: 5 }",
             #"{ operatorName: "$not", details: { operatorName: "$gt", specifiedAs: { a: { $gt: 1 } }, reason: "comparison succeeded", consideredValue: 5 } }"#),
            ("{ a: { $size: 2 } }", "{ _id: 1, a: [1] }",
             #"{ operatorName: "$size", specifiedAs: { a: { $size: 2 } }, reason: "array length was not equal to given size", consideredValue: [1] }"#),
            ("{ a: { $all: [1, 2] } }", "{ _id: 1, a: [1] }",
             #"{ operatorName: "$all", specifiedAs: { a: { $all: [1, 2] } }, reason: "array did not contain all specified values", consideredValue: [1] }"#),
            ("{ a: { $elemMatch: { $gt: 5 } } }", "{ _id: 1, a: [1] }",
             #"{ operatorName: "$elemMatch", specifiedAs: { a: { $elemMatch: { $gt: 5 } } }, reason: "array did not satisfy the child predicate", consideredValue: [1] }"#),
            ("{ a: { $mod: [2, 0] } }", "{ _id: 1, a: 3 }",
             #"{ operatorName: "$mod", specifiedAs: { a: { $mod: [2, 0] } }, reason: "$mod did not evaluate to expected remainder", consideredValue: 3 }"#),
            ("{ a: /^x/ }", #"{ _id: 1, a: "y" }"#,
             #"{ operatorName: "$regex", specifiedAs: { a: /^x/ }, reason: "regular expression did not match", consideredValue: "y" }"#),
            ("{ a: { $gt: 1, $lt: 5 } }", "{ _id: 1, a: 7 }",
             #"{ operatorName: "$and", clausesNotSatisfied: [{ index: 1, details: { operatorName: "$lt", specifiedAs: { a: { $lt: 5 } }, reason: "comparison failed", consideredValue: 7 } }] }"#),
            (#"{ $jsonSchema: { required: ["b"] }, a: 1 }"#, "{ _id: 1, a: 2 }", #"""
             { operatorName: "$and", clausesNotSatisfied: [
               { index: 0, details: { operatorName: "$jsonSchema", schemaRulesNotSatisfied: [{ operatorName: "required", specifiedAs: { required: ["b"] }, missingProperties: ["b"] }] } },
               { index: 1, details: { operatorName: "$eq", specifiedAs: { a: 1 }, reason: "comparison failed", consideredValue: 2 } }] }
             """#),
            (#"{ "a.b": { $gt: 5 } }"#, "{ _id: 1, a: { b: 1 } }",
             #"{ operatorName: "$gt", specifiedAs: { "a.b": { $gt: 5 } }, reason: "comparison failed", consideredValue: 1 }"#),
            (#"{ $jsonSchema: { title: "TopT", description: "TopD", required: ["a"] } }"#, "{ _id: 1 }",
             #"{ operatorName: "$jsonSchema", title: "TopT", description: "TopD", schemaRulesNotSatisfied: [{ operatorName: "required", specifiedAs: { required: ["a"] }, missingProperties: ["a"] }] }"#),
        ]
        for (validator, document, details) in cases {
            let computed = ValidationDetails.details(try SampleTest.document(validator), try SampleTest.document(document))
            #expect(computed == (try SampleTest.document(details)), "\(validator)")
        }
    }

    @Test("Ordered insert batches stop at the first invalid document; unordered ones go on, each failure at its index")
    func batches() async throws {
        let server = try await Self.server(Self.schema)
        let ordered = try await SampleTest.run(server, #"{ insert: "c", documents: [{ _id: 4, name: "Cat", age: 3 }, { _id: 5 }, { _id: 6, name: "Dan", age: 4 }] }"#)
        #expect(ordered["n"] == .int32(1))
        #expect(ordered["writeErrors"]?.arrayValue?.compactMap { $0.documentValue?["index"]?.exactInteger } == [1])
        let unordered = try await SampleTest.run(server, #"""
            { insert: "c", ordered: false, documents: [{ _id: 7, name: "Eve", age: 3 }, { _id: 8 }, { _id: 9, name: "Fay", age: 4 }, { _id: 10 }] }
            """#)
        #expect(unordered["n"] == .int32(2))
        #expect(unordered["writeErrors"]?.arrayValue?.compactMap { $0.documentValue?["index"]?.exactInteger } == [1, 3])
        #expect(unordered["writeErrors"]?.arrayValue?.first?.documentValue?["errInfo"]?.documentValue?["failingDocumentId"] == .int32(8))
        let stored = try await SampleTest.run(server, #"{ find: "c" }"#)
        #expect(SampleTest.batch(stored).compactMap { $0["_id"]?.exactInteger } == [4, 7, 9])
    }

    @Test("Updates, replacements, upserts and findAndModify are checked; a change that leaves a document as it was isn't")
    func updates() async throws {
        let server = try await Self.server(Self.schema)
        _ = try await SampleTest.run(server, #"{ insert: "c", documents: [{ _id: 1, name: "Ann", age: 30 }] }"#)
        let operators = try await SampleTest.run(server, #"{ update: "c", updates: [{ q: { _id: 1 }, u: { $set: { age: "old" } } }] }"#)
        #expect(operators["n"] == .int32(0))
        #expect(operators["nModified"] == .int32(0))
        #expect(Self.firstError(operators)?["code"] == .int32(121))
        let replacement = try await SampleTest.run(server, #"{ update: "c", updates: [{ q: { _id: 1 }, u: { name: "Z" } }] }"#)
        #expect(Self.firstError(replacement)?["errInfo"]?.documentValue?["details"] == .document(try SampleTest.document(#"""
            { operatorName: "$jsonSchema", schemaRulesNotSatisfied: [
              { operatorName: "properties", propertiesNotSatisfied: [{ propertyName: "name", details: [{ operatorName: "minLength", specifiedAs: { minLength: 2 },
                reason: "specified string length was not satisfied", consideredValue: "Z" }] }] },
              { operatorName: "required", specifiedAs: { required: ["name", "age"] }, missingProperties: ["age"] }] }
            """#)))
        let upsert = try await SampleTest.run(server, #"{ update: "c", updates: [{ q: { _id: 50 }, u: { $set: { x: 1 } }, upsert: true }] }"#)
        #expect(Self.firstError(upsert)?["errInfo"]?.documentValue?["failingDocumentId"] == .int32(50))
        let modify = try await SampleTest.run(server, #"{ findAndModify: "c", query: { _id: 1 }, update: { $set: { age: "x" } } }"#)
        #expect(modify["ok"] == .double(0))
        #expect(modify["code"] == .int32(121))
        #expect(modify["codeName"] == .string("DocumentValidationFailure"))
        #expect(modify["errmsg"] == .string("Plan executor error during findAndModify :: caused by :: Document failed validation"))
        #expect(modify["errInfo"]?.documentValue?["failingDocumentId"] == .int32(1))
        let modifyUpsert = try await SampleTest.run(server, #"{ findAndModify: "c", query: { _id: 60 }, update: { $set: { x: 1 } }, upsert: true }"#)
        #expect(modifyUpsert["code"] == .int32(121))
        // Valid changes go through.
        let valid = try await SampleTest.run(server, #"{ update: "c", updates: [{ q: { _id: 1 }, u: { $set: { age: 31 } } }] }"#)
        #expect(valid["nModified"] == .int32(1))
        // A document that fails already (written around the rules) may be left as it is.
        _ = try await SampleTest.run(server, #"{ insert: "c", documents: [{ _id: 5, age: 1 }], bypassDocumentValidation: true }"#)
        let unchanged = try await SampleTest.run(server, #"{ update: "c", updates: [{ q: { _id: 5 }, u: { $set: { age: 1 } } }] }"#)
        #expect(unchanged["n"] == .int32(1))
        #expect(unchanged["writeErrors"] == nil)
        let changed = try await SampleTest.run(server, #"{ update: "c", updates: [{ q: { _id: 5 }, u: { $set: { z: 1 } } }] }"#)
        #expect(Self.firstError(changed)?["code"] == .int32(121))
    }

    @Test("Moderate skips updates of documents that already fail; off and warn let everything through; bypass skips the check")
    func levelsAndActions() async throws {
        let moderate = try await Self.server(#"{ a: { $type: "int" } }"#, level: "moderate")
        _ = try await SampleTest.run(moderate, #"{ insert: "c", documents: [{ _id: 1, a: "bad" }], bypassDocumentValidation: true }"#)
        _ = try await SampleTest.run(moderate, #"{ insert: "c", documents: [{ _id: 2, a: 1 }] }"#)
        let stillBad = try await SampleTest.run(moderate, #"{ update: "c", updates: [{ q: { _id: 1 }, u: { $set: { b: 1 } } }] }"#)
        #expect(stillBad["nModified"] == .int32(1))
        let replaced = try await SampleTest.run(moderate, #"{ update: "c", updates: [{ q: { _id: 1 }, u: { a: "still bad" } }] }"#)
        #expect(replaced["nModified"] == .int32(1))
        let broken = try await SampleTest.run(moderate, #"{ update: "c", updates: [{ q: { _id: 2 }, u: { $set: { a: "x" } } }] }"#)
        #expect(Self.firstError(broken)?["errInfo"]?.documentValue?["details"] == .document(try SampleTest.document(
            #"{ operatorName: "$type", specifiedAs: { a: { $type: "int" } }, reason: "type did not match", consideredValue: "x", consideredType: "string" }"#)))
        #expect(Self.firstError(try await SampleTest.run(moderate, #"{ insert: "c", documents: [{ _id: 3, a: "x" }] }"#))?["code"] == .int32(121))
        let upsert = try await SampleTest.run(moderate, #"{ update: "c", updates: [{ q: { _id: 4 }, u: { $set: { a: "x" } }, upsert: true }] }"#)
        #expect(Self.firstError(upsert)?["code"] == .int32(121))

        for (level, action) in [("off", "error"), ("strict", "warn")] {
            let server = try await Self.server(#"{ a: { $type: "int" } }"#, level: level, action: action)
            let reply = try await SampleTest.run(server, #"{ insert: "c", documents: [{ _id: 1, a: "x" }] }"#)
            #expect(reply == ["n": .int32(1), "ok": .double(1)], "\(level) \(action)")
        }
        let strict = try await Self.server(#"{ a: { $type: "int" } }"#)
        #expect(try await SampleTest.run(strict, #"{ insert: "c", documents: [{ _id: 1, a: "x" }], bypassDocumentValidation: true }"#)["n"] == .int32(1))
        let bypassed = try await SampleTest.run(strict, #"{ update: "c", updates: [{ q: { _id: 1 }, u: { $set: { b: 1 } } }], bypassDocumentValidation: true }"#)
        #expect(bypassed["nModified"] == .int32(1))
        #expect(try await SampleTest.run(strict, #"{ delete: "c", deletes: [{ q: { _id: 1 }, limit: 1 }] }"#)["n"] == .int32(1))
    }

    @Test("Writes through the client report validation failures as write errors with the server's code")
    func throughTheClient() async throws {
        let server = try await Self.server(Self.schema)
        try await AdminTest.withSession(server) { session async throws in
            let namespace = CollectionNamespace(database: "test", collection: "c")
            let result = try await session.insert(try RawDocumentBatch([["_id": .int32(1)], ["_id": .int32(2), "name": .string("Bo"), "age": .int32(3)]]),
                                                  into: namespace, options: WriteOptions(ordered: false))
            #expect(result.inserted == 1)
            #expect(result.writeErrors.map(\.error.code) == [121])
            #expect(result.writeErrors.first?.error.message == "Document failed validation")
        }
    }

    @Test("A validator is checked when it's set, with the server's errors")
    func settingValidators() async throws {
        let server = try SampleTest.server()
        let cases: [(String, String)] = [
            (#"{ create: "x", validator: { $foo: 1 } }"#,
             "2 unknown top level operator: $foo. If you have a field name that starts with a '$' symbol, consider using $getField or $setField."),
            (#"{ create: "x", validator: {}, validationLevel: "nah" }"#, "2 Enumeration value 'nah' for field 'create.validationLevel' is not a valid value."),
            (#"{ create: "x", validator: { $jsonSchema: { type: "integer" } } }"#, "9 $jsonSchema type 'integer' is not currently supported."),
            (#"{ create: "x", validator: 5 }"#, "14 BSON field 'create.validator' is the wrong type 'int', expected type 'object'"),
            (#"{ create: "x", validationAction: "shout" }"#, "2 Enumeration value 'shout' for field 'create.validationAction' is not a valid value."),
            (#"{ create: "x", validator: { $where: "true" } }"#, "2 $where is not allowed in this context"),
            (#"{ create: "x", validator: { $or: [{ $text: { $search: "x" } }] } }"#, "2 $text is not allowed in this context"),
        ]
        for (command, expected) in cases {
            let reply = try await SampleTest.run(server, command)
            #expect("\(reply["code"]?.exactInteger ?? 0) \(reply["errmsg"]?.stringValue ?? "")" == expected)
        }
        let near = try await SampleTest.run(server, #"{ create: "x", validator: { a: { $near: [0, 0] } } }"#)
        #expect(near["code"] == .int32(5626500))
        _ = try await SampleTest.run(server, #"{ create: "c" }"#)
        let modded = try await SampleTest.run(server, #"{ collMod: "c", validator: { $where: "true" } }"#)
        #expect(modded["errmsg"] == .string("Parsing of collection validator failed :: caused by :: $where is not allowed in this context"))
        // A validator MongoDB accepts but the sample server can't run is kept, and not enforced.
        #expect(SampleTest.isOK(try await SampleTest.run(server, #"{ create: "expr", validator: { $expr: { $gt: ["$a", 5] } } }"#)))
        #expect(try await SampleTest.run(server, #"{ insert: "expr", documents: [{ a: 1 }] }"#)["n"] == .int32(1))
    }
}
