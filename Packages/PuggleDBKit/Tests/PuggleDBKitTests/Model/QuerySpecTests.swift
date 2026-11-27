import Foundation
import Testing
@testable import PuggleDBKit

/// `QuerySpec` is the query as parsed BSON, shared by the query bar and later the query builder
/// and history. It persists its BSON as canonical Extended JSON strings, so every type and key
/// order survives.
@Suite("Query spec coding")
struct QuerySpecTests {
    static func fullSpec() throws -> QuerySpec {
        let objectID = try #require(ObjectId(hex: "507f1f77bcf86cd799439011"))
        let price = try #require(Decimal128("19.99"))
        let filter: BSONDocument = [
            "_id": .objectId(objectID),
            "total": .int64(9_007_199_254_740_993),
            "price": .decimal128(price),
            "n": .int32(1),
            "ratio": .double(0.5),
            "whole": .double(2),
            "at": .date(BSONDate(millisecondsSinceEpoch: 1_790_000_000_123)),
            "tags": .array([.string("a"), .null, .bool(true)]),
            "re": .regex(BSONRegex(pattern: "^ord", options: "i")),
            "ts": .timestamp(BSONTimestamp(seconds: 1_790_000_000, increment: 7)),
            "bin": .binary(BSONBinary(subtype: 4, data: Data(repeating: 0xAB, count: 16))),
            "nested": .document(["z": .int32(1), "a": .minKey, "m": .maxKey]),
        ]
        return QuerySpec(
            filter: filter,
            projection: ["name": .int32(1), "_id": .int32(0)],
            sort: ["b": .int32(1), "a": .int32(-1), "c": .int32(1)],
            skip: 10,
            limit: 120,
            hint: .keyPattern(["b": .int32(1), "a": .int32(-1)]),
            collation: ["locale": .string("fr"), "strength": .int32(2)],
            allowDiskUse: true,
            maxTimeMS: 5000,
            comment: "orders tab"
        )
    }

    private static func roundTrip(_ spec: QuerySpec) throws -> QuerySpec {
        try JSONDecoder().decode(QuerySpec.self, from: try JSONEncoder().encode(spec))
    }

    @Test("Every BSON type and every option survives encode and decode: catches an Int64 coming back as a Double, or a lost option")
    func roundTrip() throws {
        let spec = try Self.fullSpec()
        let decoded = try Self.roundTrip(spec)
        #expect(decoded == spec)
        #expect(decoded.filter["total"] == .int64(9_007_199_254_740_993))
        #expect(decoded.filter["price"]?.type == .decimal128)
        #expect(decoded.filter["whole"] == .double(2))
        #expect(decoded.filter["n"] == .int32(1))
    }

    @Test("Sort, projection, hint and nested documents keep their key order: catches { b: 1, a: -1 } sorting by a first")
    func keyOrder() throws {
        let decoded = try Self.roundTrip(try Self.fullSpec())
        #expect(decoded.sort?.keys == ["b", "a", "c"])
        #expect(decoded.projection?.keys == ["name", "_id"])
        #expect(decoded.filter["nested"]?.documentValue?.keys == ["z", "a", "m"])
        guard case .keyPattern(let pattern)? = decoded.hint else {
            Issue.record("Expected a key-pattern hint, got \(String(describing: decoded.hint))")
            return
        }
        #expect(pattern.keys == ["b", "a"])
    }

    @Test("BSON is stored as canonical Extended JSON strings: catches relaxed JSON that reads Int64 back as Int32")
    func storedAsCanonicalExtendedJSON() throws {
        let spec = try Self.fullSpec()
        let object = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(spec))
        let payload = try #require(object as? [String: Any])
        #expect(payload["schemaVersion"] as? Int == 1)
        #expect(payload["filter"] as? String == ExtendedJSON.canonicalString(spec.filter))
        #expect(payload["sort"] as? String == #"{"b":{"$numberInt":"1"},"a":{"$numberInt":"-1"},"c":{"$numberInt":"1"}}"#)
        let filter = try #require(payload["filter"] as? String)
        #expect(filter.contains(#"{"$numberLong":"9007199254740993"}"#))
    }

    @Test("A saved query's { $regex, $options } pairs of strings come back as documents: catches a restored $elemMatch query failing")
    func regexOptionsPairSurvivesStorage() throws {
        // Shell syntax keeps the pair as the $regex query operator, the only form $elemMatch takes.
        // Read back as a BSON regex, the saved query would fail with "$elemMatch needs an Object".
        let pair = BSONValue.document(["$regex": .string("^a"), "$options": .string("i")])
        let spec = QuerySpec(
            filter: ["tags": .document(["$elemMatch": pair]), "note": pair, "sku": .regex(BSONRegex(pattern: "^MUG", options: "i"))],
            projection: ["tags": .document(["$elemMatch": pair])],
            // The hint is read the same way, so no part of a saved query goes through the legacy rule.
            hint: .keyPattern(["$regex": .string("a"), "$options": .string("b")]),
            collation: ["locale": .string("fr")]
        )
        let decoded = try Self.roundTrip(spec)
        #expect(decoded == spec)
        // A real regex is stored as $regularExpression and still comes back as one.
        #expect(decoded.filter["sku"] == .regex(BSONRegex(pattern: "^MUG", options: "i")))
    }

    @Test("A hint by index name survives encode and decode: catches it coming back as a key pattern")
    func hintByName() throws {
        let spec = QuerySpec(hint: .indexName("status_1_createdAt_-1"))
        #expect(try Self.roundTrip(spec) == spec)
    }

    @Test("A minimal spec round-trips with nil options left nil: catches nil projection or limit coming back as {} or 0")
    func minimalSpec() throws {
        let decoded = try Self.roundTrip(QuerySpec())
        #expect(decoded == QuerySpec())
        #expect(decoded.projection == nil)
        #expect(decoded.sort == nil)
        #expect(decoded.limit == nil)
        #expect(decoded.hint == nil)
        #expect(decoded.maxTimeMS == nil)
    }

    @Test("A stored v1 payload with only some fields decodes with defaults: catches history entries failing as fields are added")
    func storedV1() throws {
        let json = #"{"schemaVersion":1,"filter":"{\"n\":{\"$numberLong\":\"5\"}}","limit":20}"#
        let decoded = try JSONDecoder().decode(QuerySpec.self, from: Data(json.utf8))
        #expect(decoded == QuerySpec(filter: ["n": .int64(5)], limit: 20))
        let empty = try JSONDecoder().decode(QuerySpec.self, from: Data(#"{"schemaVersion":1}"#.utf8))
        #expect(empty == QuerySpec())
    }

    @Test("A newer schema version throws NewerSchemaError: catches misreading a query saved by a newer version")
    func newerSchema() {
        #expect(throws: QuerySpec.NewerSchemaError(schemaVersion: 2)) {
            try JSONDecoder().decode(QuerySpec.self, from: Data(#"{"schemaVersion":2,"filter":"{}"}"#.utf8))
        }
    }

    @Test("A filter that isn't valid Extended JSON fails to decode rather than becoming {}: catches a corrupt entry matching everything")
    func invalidStoredFilterFails() {
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(QuerySpec.self, from: Data(#"{"schemaVersion":1,"filter":"{ status: shipped }"}"#.utf8))
        }
    }
}
