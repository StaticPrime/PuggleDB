import Foundation
import Testing
@testable import PuggleDBKit

/// Validation rules, setting them, counting the documents that fail them, and validators made from documents.
@Suite("Validation rules", .timeLimit(.minutes(1)))
struct ValidationRulesTests {
    private static let people = CollectionNamespace(database: "shop", collection: "people")

    @Test("Rules read from listCollections options, with the server's defaults when absent, and write as one collMod")
    func rules() throws {
        let read = ValidationRules(options: try SampleTest.document(#"{ validator: { age: { $gte: 0 } }, validationLevel: "moderate", validationAction: "warn" }"#))
        #expect(read == ValidationRules(validator: ["age": .document(["$gte": .int32(0)])], level: .moderate, action: .warn))
        #expect(ValidationRules(options: [:]) == ValidationRules(validator: [:], level: .strict, action: .error))
        // A level or action from a later server reads as the closest, and goes back as it was until another is chosen.
        var later = ValidationRules(options: ["validationLevel": .string("loose"), "validationAction": .string("errorAndLog")])
        #expect(later.level == .strict && later.action == .error)
        #expect(later.collMod("c")["validationLevel"] == .string("loose"))
        #expect(later.collMod("c")["validationAction"] == .string("errorAndLog"))
        later.validator = ["a": .int32(1)]
        #expect(later.collMod("c")["validationAction"] == .string("errorAndLog"))
        later.action = .warn
        later.level = .moderate
        #expect(later.collMod("c")["validationAction"] == .string("warn"))
        #expect(later.collMod("c")["validationLevel"] == .string("moderate"))
        #expect(read.collMod("people") == (try SampleTest.document(
            #"{ collMod: "people", validator: { age: { $gte: 0 } }, validationLevel: "moderate", validationAction: "warn" }"#)))
        #expect(ValidationRules().collMod("people")["validator"] == .document([:]))
        #expect(read.failingFilter == ["$nor": .array([.document(["age": .document(["$gte": .int32(0)])])])])
    }

    @Test("The template is a $jsonSchema with a required field and two properties typed with bsonType, which a server accepts")
    func template() throws {
        let schema = try #require(ValidationRules.template["$jsonSchema"]?.documentValue)
        #expect(schema["required"] == .array([.string("name")]))
        let properties = try #require(schema["properties"]?.documentValue)
        #expect(properties.count == 2)
        #expect(properties.allSatisfy { $0.value.documentValue?["bsonType"] != nil })
        let matcher = try QueryMatcher(ValidationRules.template)
        #expect(matcher.matches(["_id": .int32(1), "name": .string("Ann"), "createdAt": .date(BSONDate(millisecondsSinceEpoch: 0))]))
        #expect(!matcher.matches(["_id": .int32(1), "createdAt": .date(BSONDate(millisecondsSinceEpoch: 0))]))
        #expect(!matcher.matches(["_id": .int32(1), "name": .int32(5)]))
    }

    @Test("Setting rules through a session changes what listCollections shows and what writes may do; failing documents are counted")
    func settingRules() async throws {
        let server = try SampleTest.server("shop", collections: ["people": ["{ _id: 1, name: \"Ann\" }", "{ _id: 2, name: 5 }", "{ _id: 3 }"]])
        try await AdminTest.withSession(server) { session async throws in
            let rules = ValidationRules(validator: ["$jsonSchema": .document(["required": .array([.string("name")]),
                                                                              "properties": .document(["name": .document(["bsonType": .string("string")])])])])
            #expect(try await session.countDocumentsFailing(rules, in: Self.people) == 2)
            #expect(try await session.countDocumentsFailing(ValidationRules(), in: Self.people) == 0)
            try await session.setValidationRules(rules, on: Self.people)
            let options = try #require(try await session.collections(in: "shop").first { $0.name == "people" }?.options)
            #expect(ValidationRules(options: options) == rules)
            let refused = try await session.insert(try RawDocumentBatch([["_id": .int32(4)]]), into: Self.people, options: WriteOptions())
            #expect(refused.writeErrors.map(\.error.code) == [121])
            try await session.setValidationRules(ValidationRules(), on: Self.people)
            let cleared = try #require(try await session.collections(in: "shop").first { $0.name == "people" }?.options)
            #expect(cleared["validator"] == nil)
            #expect(try await session.insert(try RawDocumentBatch([["_id": .int32(4)]]), into: Self.people, options: WriteOptions()).inserted == 1)
        }
        try await AdminTest.withSession(server, readOnly: true) { session async throws in
            await #expect(throws: DatabaseError.readOnly) { try await session.setValidationRules(ValidationRules(), on: Self.people) }
        }
    }

    // MARK: Schemas from documents

    private static let sample: [String] = [
        #"{ _id: ObjectId("650000000000000000000001"), name: "Ann", age: 31, tags: ["a", "b"], address: { city: "Oslo", zip: "0150" }, items: [{ sku: "A1", qty: 2 }] }"#,
        #"{ _id: ObjectId("650000000000000000000002"), name: "Bo", age: NumberLong(40), tags: [], address: { city: "Rome" }, items: [{ sku: "B2" }, { sku: "C3", qty: 1.5 }], note: null }"#,
        #"{ _id: ObjectId("650000000000000000000003"), name: "Cy", age: 2.5, address: "unknown", items: [], mixed: [1, "x", { y: true }] }"#,
    ]

    @Test("A schema from documents types every field, nests documents and arrays of them, and requires what every document has")
    func generatedSchema() throws {
        let documents = try Self.sample.map(SampleTest.document)
        let schema = JSONSchemaGenerator.schema(for: documents)
        let expected = try SampleTest.document(#"""
            { $jsonSchema: {
                bsonType: "object",
                required: ["_id", "name", "age", "address", "items"],
                properties: {
                  _id: { bsonType: "objectId" },
                  name: { bsonType: "string" },
                  age: { bsonType: ["int", "long", "double"] },
                  tags: { bsonType: "array", items: { bsonType: "string" } },
                  address: { bsonType: ["object", "string"], required: ["city"], properties: { city: { bsonType: "string" }, zip: { bsonType: "string" } } },
                  items: { bsonType: "array", items: { bsonType: "object", required: ["sku"],
                           properties: { sku: { bsonType: "string" }, qty: { bsonType: ["int", "double"] } } } },
                  note: { bsonType: "null" },
                  mixed: { bsonType: "array", items: { bsonType: ["int", "string", "object"], required: ["y"], properties: { y: { bsonType: "bool" } } } }
                } } }
            """#)
        #expect(schema == expected)
        // The schema accepts the documents it came from.
        let matcher = try QueryMatcher(schema)
        #expect(documents.allSatisfy { matcher.matches($0) })
        #expect(!matcher.matches(["_id": .objectId(ObjectId(head: 1, tail: 1)), "name": .int32(1), "age": .int32(1), "address": .string("x"), "items": .array([])]))
    }

    @Test("A schema of no documents, or of empty ones, is just an object; required is never empty, which the server refuses")
    func emptySchemas() {
        #expect(JSONSchemaGenerator.schema(for: []) == ["$jsonSchema": .document(["bsonType": .string("object")])])
        #expect(JSONSchemaGenerator.schema(for: [[:], [:]]) == ["$jsonSchema": .document(["bsonType": .string("object")])])
        let sometimes = JSONSchemaGenerator.schema(for: [["a": .int32(1)], ["b": .int32(2)]])
        #expect(sometimes["$jsonSchema"]?.documentValue?["required"] == nil)
        #expect(sometimes["$jsonSchema"]?.documentValue?["properties"]?.documentValue?.keys == ["a", "b"])
    }

    @Test("Every BSON type gets MongoDB's alias name")
    func typeAliases() throws {
        let document = try SampleTest.document(#"""
            { d: 1.5, s: "x", o: {}, a: [], b: BinData(0, "AQID"), oid: ObjectId("650000000000000000000001"), t: true, date: ISODate("2026-01-01"),
              n: null, r: /x/, js: Code("f()"), i: 1, ts: Timestamp(1, 1), l: NumberLong(1), dec: NumberDecimal("1"), min: MinKey, max: MaxKey }
            """#)
        let properties = try #require(JSONSchemaGenerator.schema(for: [document])["$jsonSchema"]?.documentValue?["properties"]?.documentValue)
        #expect(properties.map { $0.value.documentValue?["bsonType"]?.stringValue ?? "" } == [
            "double", "string", "object", "array", "binData", "objectId", "bool", "date", "null", "regex", "javascript", "int", "timestamp", "long",
            "decimal", "minKey", "maxKey",
        ])
        // The schema validates its own sample on the sample server, types the server knows included.
        #expect(try QueryMatcher(JSONSchemaGenerator.schema(for: [document])).matches(document))
    }
}
