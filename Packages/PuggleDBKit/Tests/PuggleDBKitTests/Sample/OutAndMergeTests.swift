import Foundation
import Testing
@testable import PuggleDBKit

/// The sample server's writing stages: `$out` replacing a collection, and `$merge`'s matching and modes.
@Suite("Sample server: $out and $merge")
struct OutAndMergeTests {
    private func server() throws -> InMemoryMongoServer {
        try SampleTest.server(collections: [
            "scores": ["{ _id: 1, name: \"Bean\", score: 7 }", "{ _id: 2, name: \"Mochi\", score: 9 }", "{ _id: 3, name: \"Otis\", score: 4 }"],
            "totals": ["{ _id: 1, name: \"Bean\", total: 100 }", "{ _id: 9, name: \"Old\", total: 1 }"],
        ], indexes: ["totals": [["key": .document(["name": .int32(1)]), "name": .string("name_1"), "unique": .bool(true)]]])
    }

    private func documents(_ server: InMemoryMongoServer, _ collection: String) async throws -> [BSONDocument] {
        SampleTest.batch(try await SampleTest.run(server, "{ find: \"\(collection)\", sort: { _id: 1 } }"))
    }

    private static func message(_ reply: BSONDocument) -> String {
        "\(reply["code"]?.exactInteger ?? 0) \(reply["errmsg"]?.stringValue ?? "")"
    }

    @Test("$out replaces the collection with the results and returns none: catches $out appending, or returning its results")
    func out() async throws {
        let server = try server()
        let reply = try await SampleTest.run(server, #"{ aggregate: "scores", pipeline: [{ $match: { score: { $gt: 5 } } }, { $out: "high" }], cursor: {} }"#)
        #expect(SampleTest.isOK(reply) && SampleTest.batch(reply).isEmpty)
        #expect(try await documents(server, "high").compactMap { $0["_id"]?.exactInteger } == [1, 2])
        _ = try await SampleTest.run(server, #"{ aggregate: "scores", pipeline: [{ $match: { score: 4 } }, { $out: { db: "test", coll: "high" } }], cursor: {} }"#)
        #expect(try await documents(server, "high").compactMap { $0["_id"]?.exactInteger } == [3])
    }

    @Test("$out and $merge must come last")
    func mustBeLast() async throws {
        let reply = try await SampleTest.run(try server(), #"{ aggregate: "scores", pipeline: [{ $out: "x" }, { $match: {} }], cursor: {} }"#)
        #expect(Self.message(reply) == "40601 $out can only be the final stage in the pipeline")
    }

    @Test("$merge merges matched documents and inserts the rest, by _id: catches a merge that replaces instead")
    func mergeDefaults() async throws {
        let server = try server()
        let reply = try await SampleTest.run(server, #"{ aggregate: "scores", pipeline: [{ $merge: "totals" }], cursor: {} }"#)
        #expect(SampleTest.isOK(reply))
        let totals = try await documents(server, "totals")
        #expect(totals.compactMap { $0["_id"]?.exactInteger } == [1, 2, 3, 9])
        #expect(totals.first == (try SampleTest.document(#"{ _id: 1, name: "Bean", total: 100, score: 7 }"#)))
    }

    @Test("$merge's modes: replace, keepExisting, fail, discard")
    func mergeModes() async throws {
        var server = try self.server()
        _ = try await SampleTest.run(server, #"{ aggregate: "scores", pipeline: [{ $merge: { into: "totals", whenMatched: "replace", whenNotMatched: "discard" } }], cursor: {} }"#)
        var totals = try await documents(server, "totals")
        #expect(totals.compactMap { $0["_id"]?.exactInteger } == [1, 9])
        #expect(totals.first == (try SampleTest.document(#"{ _id: 1, name: "Bean", score: 7 }"#)))

        server = try self.server()
        _ = try await SampleTest.run(server, #"{ aggregate: "scores", pipeline: [{ $merge: { into: "totals", whenMatched: "keepExisting" } }], cursor: {} }"#)
        totals = try await documents(server, "totals")
        #expect(totals.first?["total"] == .int32(100) && totals.count == 4)

        server = try self.server()
        let failed = try await SampleTest.run(server, #"{ aggregate: "scores", pipeline: [{ $merge: { into: "totals", whenMatched: "fail" } }], cursor: {} }"#)
        #expect(failed["code"]?.exactInteger == 11000)
        let unmatched = try await SampleTest.run(server, #"{ aggregate: "scores", pipeline: [{ $merge: { into: "totals", whenNotMatched: "fail" } }], cursor: {} }"#)
        #expect(Self.message(unmatched).hasPrefix("13113 "))
    }

    @Test("$merge on another field needs a unique index on it, and matches by it")
    func mergeOnField() async throws {
        let server = try server()
        let reply = try await SampleTest.run(server, #"{ aggregate: "scores", pipeline: [{ $project: { _id: 0, name: 1, score: 1 } }, { $merge: { into: "totals", on: "name" } }], cursor: {} }"#)
        #expect(SampleTest.isOK(reply))
        let bean = try await documents(server, "totals").first { $0["name"] == .string("Bean") }
        #expect(bean?["total"] == .int32(100) && bean?["score"] == .int32(7) && bean?["_id"] == .int32(1))
        let unindexed = try await SampleTest.run(server, #"{ aggregate: "scores", pipeline: [{ $merge: { into: "totals", on: "score" } }], cursor: {} }"#)
        #expect(Self.message(unindexed) == "51183 Cannot find index to verify that join fields will be unique")
    }
}
