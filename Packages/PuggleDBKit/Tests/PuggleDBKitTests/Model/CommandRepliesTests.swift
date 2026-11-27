import Testing
@testable import PuggleDBKit

/// Replies are read as pure functions. A reply missing what the app needs is an
/// `InvalidReplyError` naming the field, never a crash or a silently empty result.
@Suite("Command replies")
struct CommandRepliesTests {
    struct InvalidCase: Sendable, CustomTestStringConvertible {
        var name: String
        var reply: BSONDocument
        var field: String
        var testDescription: String { name }
    }

    // MARK: Cursors

    @Test("A first batch gives its documents in order and an Int64 cursor ID: catches a page shown out of order")
    func firstBatch() throws {
        let reply: BSONDocument = [
            "cursor": .document([
                "firstBatch": .array([.document(["n": .int32(1)]), .document(["n": .int32(2)])]),
                "id": .int64(9_000_000_000),
                "ns": .string("shop.orders"),
            ]),
            "ok": .double(1),
        ]
        let batch = try CommandReplies.cursorBatch(reply)
        #expect(batch.documents == [["n": .int32(1)], ["n": .int32(2)]])
        #expect(batch.cursorID == 9_000_000_000)
        #expect(!batch.isExhausted)
    }

    @Test("A next batch with an Int32 ID of 0 is read and marks the cursor exhausted: catches an endless getMore loop")
    func nextBatchExhausted() throws {
        let reply: BSONDocument = ["cursor": .document(["nextBatch": .array([]), "id": .int32(0)]), "ok": .int32(1)]
        let batch = try CommandReplies.cursorBatch(reply)
        #expect(batch.documents.isEmpty)
        #expect(batch.cursorID == 0)
        #expect(batch.isExhausted)
    }

    static let invalidCursorCases: [InvalidCase] = [
        InvalidCase(name: "no cursor", reply: ["ok": .double(1)], field: "cursor"),
        InvalidCase(name: "cursor isn't a document", reply: ["cursor": .int32(0)], field: "cursor"),
        InvalidCase(name: "no batch", reply: ["cursor": .document(["id": .int64(0)])], field: "cursor.firstBatch"),
        InvalidCase(name: "batch isn't an array", reply: ["cursor": .document(["firstBatch": .null, "id": .int64(0)])], field: "cursor.firstBatch"),
        InvalidCase(name: "no cursor ID", reply: ["cursor": .document(["firstBatch": .array([])])], field: "cursor.id"),
        InvalidCase(name: "cursor ID is a double", reply: ["cursor": .document(["firstBatch": .array([]), "id": .double(0)])], field: "cursor.id"),
        InvalidCase(
            name: "a batch entry isn't a document",
            reply: ["cursor": .document(["firstBatch": .array([.int32(1)]), "id": .int64(0)])],
            field: "cursor.firstBatch"
        ),
    ]

    @Test("A cursor reply missing a piece throws InvalidReplyError naming it: catches an empty page shown instead of an error",
          arguments: invalidCursorCases)
    func invalidCursor(_ testCase: InvalidCase) {
        #expect(throws: InvalidReplyError(field: testCase.field)) { try CommandReplies.cursorBatch(testCase.reply) }
    }

    // MARK: count

    @Test("count's n is read from Int32, Int64 or a whole Double, as servers and proxies vary: catches \"of many\" on a good count",
          arguments: [BSONValue.int32(1234), .int64(1234), .double(1234)])
    func count(_ n: BSONValue) throws {
        #expect(try CommandReplies.count(["n": n, "ok": .double(1)]) == 1234)
    }

    @Test("A missing, fractional, negative or non-numeric n is an invalid reply: catches a garbage total in the readout",
          arguments: [nil, BSONValue.double(12.5), .int32(-1), .string("12")])
    func invalidCount(_ n: BSONValue?) {
        var reply: BSONDocument = ["ok": .double(1)]
        if let n { reply["n"] = n }
        #expect(throws: InvalidReplyError(field: "n")) { try CommandReplies.count(reply) }
    }

    // MARK: Catalog

    @Test("Databases come back in the server's order: catches a sorted or shuffled sidebar")
    func databases() throws {
        let reply: BSONDocument = [
            "databases": .array([.document(["name": .string("shop")]), .document(["name": .string("admin")])]),
            "ok": .double(1),
        ]
        #expect(try CommandReplies.databases(reply) == [DatabaseSummary(name: "shop"), DatabaseSummary(name: "admin")])
    }

    @Test("A databases reply without the list or a name is an invalid reply: catches an empty sidebar hiding a server problem")
    func invalidDatabases() {
        #expect(throws: InvalidReplyError(field: "databases")) { try CommandReplies.databases(["ok": .double(1)]) }
        #expect(throws: InvalidReplyError(field: "databases.name")) {
            try CommandReplies.databases(["databases": .array([.document(["sizeOnDisk": .int64(1)])])])
        }
    }

    @Test("Collections drop system.* and map type to collection, view, timeseries or other: catches system.views listed")
    func collections() throws {
        let documents: [BSONDocument] = [
            ["name": .string("orders"), "type": .string("collection")],
            ["name": .string("system.views"), "type": .string("collection")],
            ["name": .string("recent_orders"), "type": .string("view")],
            ["name": .string("metrics"), "type": .string("timeseries")],
            ["name": .string("system.buckets.metrics"), "type": .string("collection")],
            ["name": .string("future"), "type": .string("vectorIndex")],
            ["name": .string("plain")],
            ["name": .string("systemic"), "type": .string("collection")],
        ]
        #expect(try CommandReplies.collections(documents) == [
            CollectionSummary(name: "orders", kind: .collection),
            CollectionSummary(name: "recent_orders", kind: .view),
            CollectionSummary(name: "metrics", kind: .timeseries),
            CollectionSummary(name: "future", kind: .other("vectorIndex")),
            CollectionSummary(name: "plain", kind: .collection),
            CollectionSummary(name: "systemic", kind: .collection),
        ])
    }

    @Test("A collection entry without a name is an invalid reply: catches a nameless row in the sidebar")
    func collectionWithoutName() {
        #expect(throws: InvalidReplyError(field: "name")) { try CommandReplies.collections([["type": .string("view")]]) }
    }

    @Test("buildInfo's version is read as the server version: catches Test Connection showing no version")
    func serverVersion() throws {
        #expect(try CommandReplies.serverVersion(["version": .string("8.2.2"), "ok": .double(1)]) == "8.2.2")
        #expect(throws: InvalidReplyError(field: "version")) { try CommandReplies.serverVersion(["ok": .double(1)]) }
    }

    @Test("An invalid reply's message names the missing field: catches an unhelpful \"invalid reply\"")
    func invalidReplyDescription() {
        #expect(InvalidReplyError(field: "cursor.id").description.contains("cursor.id"))
    }

    @Test("A namespace reads database.collection, as the window subtitle shows it: catches orders.shop")
    func namespaceDescription() {
        #expect(CollectionNamespace(database: "shop", collection: "orders").description == "shop.orders")
    }
}
