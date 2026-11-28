import Foundation
import Testing
@testable import PuggleDBKit

/// `collMod` and `$indexStats` on the sample server, answering as MongoDB 8.0 does.
@Suite("Sample server: collMod and index usage")
struct CollModTests {
    private static func error(_ reply: BSONDocument) -> String {
        "\(reply["code"]?.exactInteger ?? 0) \(reply["codeName"]?.stringValue ?? "") \(reply["errmsg"]?.stringValue ?? "")"
    }

    private static func server() async throws -> InMemoryMongoServer {
        let server = try SampleTest.server(collections: ["c": ["{ _id: 1, a: 1 }", "{ _id: 2, a: 2 }"]])
        let created = try await SampleTest.run(server, #"""
            { createIndexes: "c", indexes: [{ key: { a: 1 }, name: "a_1", unique: true }, { key: { when: 1 }, name: "when_1", expireAfterSeconds: 60 }] }
            """#)
        #expect(SampleTest.isOK(created))
        return server
    }

    private static func indexes(_ server: InMemoryMongoServer) async throws -> [BSONDocument] {
        SampleTest.batch(try await SampleTest.run(server, #"{ listIndexes: "c" }"#))
    }

    @Test("Hiding and showing an index report what it was and is; listIndexes shows hidden in MongoDB's place, and nothing once shown")
    func hiding() async throws {
        let server = try await Self.server()
        #expect(try await SampleTest.run(server, #"{ collMod: "c", index: { name: "a_1", hidden: true } }"#)
            == ["hidden_old": .bool(false), "hidden_new": .bool(true), "ok": .double(1)])
        #expect(try await SampleTest.run(server, #"{ collMod: "c", index: { name: "a_1", hidden: true } }"#) == ["ok": .double(1)])
        #expect(try await Self.indexes(server)[1] == (try SampleTest.document(#"{ v: 2, key: { a: 1 }, name: "a_1", unique: true, hidden: true }"#)))
        #expect(try await SampleTest.run(server, #"{ collMod: "c", index: { keyPattern: { a: 1 }, hidden: false } }"#)
            == ["hidden_old": .bool(true), "hidden_new": .bool(false), "ok": .double(1)])
        #expect(try await Self.indexes(server)[1] == (try SampleTest.document(#"{ v: 2, key: { a: 1 }, name: "a_1", unique: true }"#)))
    }

    @Test("A TTL's seconds change in place, with the old and new seconds as longs; a plain index becomes a TTL one")
    func expiry() async throws {
        let server = try await Self.server()
        #expect(try await SampleTest.run(server, #"{ collMod: "c", index: { name: "when_1", expireAfterSeconds: 120 } }"#)
            == ["expireAfterSeconds_old": .int64(60), "expireAfterSeconds_new": .int64(120), "ok": .double(1)])
        #expect(try await SampleTest.run(server, #"{ collMod: "c", index: { name: "when_1", expireAfterSeconds: 30, hidden: true } }"#)
            == ["expireAfterSeconds_old": .int64(120), "expireAfterSeconds_new": .int64(30), "hidden_old": .bool(false), "hidden_new": .bool(true),
                "ok": .double(1)])
        #expect(try await Self.indexes(server)[2] == (try SampleTest.document(#"{ v: 2, key: { when: 1 }, name: "when_1", hidden: true, expireAfterSeconds: 30 }"#)))
        #expect(try await SampleTest.run(server, #"{ collMod: "c", index: { name: "a_1", expireAfterSeconds: 7.5 } }"#)
            == ["expireAfterSeconds_new": .int64(7), "ok": .double(1)])
        #expect(try await Self.indexes(server)[1]["expireAfterSeconds"] == .int32(7))
        #expect(try await SampleTest.run(server, #"{ collMod: "c", index: { name: "a_1", expireAfterSeconds: 2147483648 } }"#)["expireAfterSeconds_new"]
            == .int64(2_147_483_647))
    }

    @Test("collMod's errors are MongoDB's")
    func errors() async throws {
        let server = try await Self.server()
        _ = try await SampleTest.run(server, #"{ create: "v", viewOn: "c", pipeline: [] }"#)
        let cases: [(String, String)] = [
            (#"{ collMod: "c", index: { name: "nope", hidden: true } }"#, "27 IndexNotFound cannot find index nope for ns test.c"),
            (#"{ collMod: "c", index: { keyPattern: { zz: 1 }, hidden: true } }"#, "27 IndexNotFound cannot find index { zz: 1 } for ns test.c"),
            (#"{ collMod: "c", index: { hidden: true } }"#, "72 InvalidOptions Must specify either index name or key pattern."),
            (#"{ collMod: "c", index: { name: "a_1", keyPattern: { a: 1 }, hidden: true } }"#, "72 InvalidOptions Cannot specify both key pattern and name."),
            (#"{ collMod: "c", index: { name: "a_1" } }"#, "72 InvalidOptions no expireAfterSeconds, hidden, unique, or prepareUnique field"),
            (#"{ collMod: "c", index: { name: "_id_", hidden: true } }"#, "2 BadValue can't hide _id index"),
            (#"{ collMod: "c", index: { name: "_id_", expireAfterSeconds: 5 } }"#, "72 InvalidOptions the _id field does not support TTL indexes"),
            (#"{ collMod: "c", index: { name: "when_1", expireAfterSeconds: -5 } }"#, "72 InvalidOptions TTL index 'expireAfterSeconds' option cannot be less than 0"),
            (#"{ collMod: "c", index: { name: "when_1", expireAfterSeconds: "5" } }"#,
             "14 TypeMismatch BSON field 'collMod.index.expireAfterSeconds' is the wrong type 'string', expected types '[long, double, int, decimal']"),
            (#"{ collMod: "c", index: 5 }"#, "14 TypeMismatch BSON field 'collMod.index' is the wrong type 'int', expected type 'object'"),
            (#"{ collMod: "c", index: { name: "a_1", foo: 1 } }"#, "40415 IDLUnknownField BSON field 'collMod.index.foo' is an unknown field."),
            (#"{ collMod: "nope", index: { name: "a_1", hidden: true } }"#, "26 NamespaceNotFound ns does not exist"),
            (#"{ collMod: "nope", validator: {} }"#, "26 NamespaceNotFound ns does not exist"),
            (#"{ collMod: "c", foo: 1 }"#, "40415 IDLUnknownField BSON field 'collMod.foo' is an unknown field."),
            (#"{ collMod: "c", validationLevel: "loose" }"#, "2 BadValue Enumeration value 'loose' for field 'collMod.validationLevel' is not a valid value."),
            (#"{ collMod: "c", validationAction: "shout" }"#, "2 BadValue Enumeration value 'shout' for field 'collMod.validationAction' is not a valid value."),
            (#"{ collMod: "c", validator: 5 }"#, "14 TypeMismatch BSON field 'collMod.validator' is the wrong type 'int', expected type 'object'"),
            (#"{ collMod: "c", validator: { $foo: 1 } }"#,
             "2 BadValue Parsing of collection validator failed :: caused by :: unknown top level operator: $foo. If you have a field name that starts with a '$' symbol, consider using $getField or $setField."),
            (#"{ collMod: "v", index: { name: "a_1", hidden: true } }"#, "72 InvalidOptions option not supported on a view: index"),
            (#"{ collMod: "v", validator: {} }"#, "72 InvalidOptions option not supported on a view: validator"),
            (#"{ collMod: "c", viewOn: "x" }"#, "72 InvalidOptions option only supported on a view: viewOn"),
            (#"{ collMod: "c", viewOn: "c", pipeline: [] }"#, "72 InvalidOptions option only supported on a view: pipeline"),
            (#"{ collMod: "v", pipeline: 5 }"#, "14 TypeMismatch BSON field 'collMod.pipeline' is the wrong type 'int', expected type 'array'"),
            (#"{ collMod: "v", viewOn: 5 }"#, "14 TypeMismatch BSON field 'collMod.viewOn' is the wrong type 'int', expected type 'string'"),
        ]
        for (command, expected) in cases {
            #expect(Self.error(try await SampleTest.run(server, command)) == expected, "\(command)")
        }
        #expect(SampleTest.isOK(try await SampleTest.run(server, #"{ collMod: "c" }"#)))
    }

    @Test("Validation rules change what listCollections shows: a validator brings its level and action, {} takes it away and keeps them")
    func rules() async throws {
        let server = try await Self.server()
        func options() async throws -> BSONValue? {
            SampleTest.batch(try await SampleTest.run(server, #"{ listCollections: 1, filter: { name: "c" } }"#)).first?["options"]
        }
        #expect(try await options() == .document([:]))
        _ = try await SampleTest.run(server, #"{ collMod: "c", validator: { a: { $exists: true } } }"#)
        #expect(try await options() == .document(try SampleTest.document(#"{ validator: { a: { $exists: true } }, validationLevel: "strict", validationAction: "error" }"#)))
        _ = try await SampleTest.run(server, #"{ collMod: "c", validationLevel: "moderate", validationAction: "warn" }"#)
        _ = try await SampleTest.run(server, #"{ collMod: "c", validator: {} }"#)
        #expect(try await options() == .document(try SampleTest.document(#"{ validationLevel: "moderate", validationAction: "warn" }"#)))
    }

    @Test("A view's definition changes with collMod, and reads follow it")
    func views() async throws {
        let server = try await Self.server()
        _ = try await SampleTest.run(server, #"{ create: "v", viewOn: "c", pipeline: [{ $match: { a: 1 } }] }"#)
        #expect(SampleTest.isOK(try await SampleTest.run(server, #"{ collMod: "v", pipeline: [{ $match: { a: 2 } }] }"#)))
        #expect(SampleTest.batch(try await SampleTest.run(server, #"{ find: "v" }"#)).map { $0["_id"] } == [.int32(2)])
        let listed = SampleTest.batch(try await SampleTest.run(server, #"{ listCollections: 1, filter: { name: "v" } }"#)).first?["options"]
        #expect(listed == .document(try SampleTest.document(#"{ viewOn: "c", pipeline: [{ $match: { a: 2 } }] }"#)))
        let bad = try await SampleTest.run(server, #"{ collMod: "v", pipeline: [{ $bogus: 1 }] }"#)
        #expect(bad["code"] == .int32(40324))
    }

    @Test("$indexStats counts the operations that use each index: filters on its first field, hints, sorts; hidden ones and explain don't count")
    func usage() async throws {
        let server = try await Self.server()
        func operations() async throws -> [String: Int64] {
            let reply = try await SampleTest.run(server, #"{ aggregate: "c", pipeline: [{ $indexStats: {} }], cursor: {} }"#)
            var counts: [String: Int64] = [:]
            for entry in SampleTest.batch(reply) {
                if case .int64(let count)? = entry["accesses"]?.documentValue?["ops"], let name = entry["name"]?.stringValue { counts[name] = count }
            }
            return counts
        }
        #expect(try await operations() == ["_id_": 0, "a_1": 0, "when_1": 0])
        _ = try await SampleTest.run(server, #"{ find: "c", filter: { a: 1 } }"#)
        _ = try await SampleTest.run(server, #"{ find: "c", filter: { a: { $gt: 0 } }, hint: "a_1" }"#)
        _ = try await SampleTest.run(server, #"{ count: "c", query: { a: 1 } }"#)
        _ = try await SampleTest.run(server, #"{ aggregate: "c", pipeline: [{ $match: { a: 1 } }], cursor: {} }"#)
        _ = try await SampleTest.run(server, #"{ find: "c", filter: { b: 1 } }"#)
        _ = try await SampleTest.run(server, #"{ find: "c", filter: {}, sort: { a: 1 } }"#)
        _ = try await SampleTest.run(server, #"{ update: "c", updates: [{ q: { a: 1 }, u: { $set: { z: 1 } } }] }"#)
        _ = try await SampleTest.run(server, #"{ delete: "c", deletes: [{ q: { a: 99 }, limit: 0 }] }"#)
        _ = try await SampleTest.run(server, #"{ find: "c", filter: { _id: 1 } }"#)
        _ = try await SampleTest.run(server, #"{ distinct: "c", key: "a", query: { a: { $in: [1, 2] } } }"#)
        _ = try await SampleTest.run(server, #"{ explain: { find: "c", filter: { a: 1 } } }"#)
        // As MongoDB 8.0 counted the same operations: seven on a_1, one on _id_ (and the distinct).
        #expect(try await operations() == ["_id_": 1, "a_1": 8, "when_1": 0])
        _ = try await SampleTest.run(server, #"{ collMod: "c", index: { name: "a_1", hidden: true } }"#)
        _ = try await SampleTest.run(server, #"{ find: "c", filter: { a: 1 } }"#)
        #expect(try await operations()["a_1"] == 8)
        let hinted = try await SampleTest.run(server, #"{ find: "c", filter: { a: 1 }, hint: "a_1" }"#)
        #expect(hinted["code"] == .int32(2))
        // A new index counts from its creation.
        _ = try await SampleTest.run(server, #"{ createIndexes: "c", indexes: [{ key: { b: 1 }, name: "b_1" }] }"#)
        let entries = SampleTest.batch(try await SampleTest.run(server, #"{ aggregate: "c", pipeline: [{ $indexStats: {} }], cursor: {} }"#))
        let created = try #require(entries.first { $0["name"] == .string("b_1") })
        #expect(created["accesses"]?.documentValue?["since"] == .date(BSONDate(SampleTest.fixedDate)))
        #expect(created.keys == ["name", "key", "host", "accesses", "spec"])
    }
}
