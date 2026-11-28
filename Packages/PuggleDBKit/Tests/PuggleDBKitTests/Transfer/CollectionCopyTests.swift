import Foundation
import Testing
@testable import PuggleDBKit

/// Copies between two in-memory servers (two deployments) and within one: each policy, options, indexes, views and
/// renames, stopping, and read-only targets.
@Suite("Collection copies")
struct CollectionCopyTests {
    private static let orders = CollectionNamespace(database: "shop", collection: "orders")
    private static let validator: BSONDocument = ["n": .document(["$type": .string("int")])]

    /// A source deployment: `shop.orders` with options and indexes, a capped log, a time-series collection, and a
    /// view on orders.
    private func source() -> InMemoryMongoServer {
        TransferTest.server("shop", [
            SampleCollection(
                name: "orders",
                options: ["validator": .document(Self.validator), "validationLevel": .string("strict"), "validationAction": .string("warn"),
                          "collation": .document(["locale": .string("de")])],
                documents: TransferTest.numbered(40),
                indexes: [["key": .document(["name": .int32(1)]), "name": .string("name_1"), "unique": .bool(true)]]
            ),
            SampleCollection(name: "log", options: ["capped": .bool(true), "size": .int32(100_000), "max": .int32(50)], documents: TransferTest.numbered(5)),
            SampleCollection(name: "readings", options: ["timeseries": .document(["timeField": .string("t")])],
                             documents: [["_id": .int32(1), "t": .date(BSONDate(millisecondsSinceEpoch: 0)), "v": .int32(1)]]),
            SampleCollection(name: "recent", options: ["viewOn": .string("orders"), "pipeline": .array([.document(["$match": .document(["n": .document(["$gt": .int32(35)])])])])]),
        ])
    }

    /// A target deployment whose `shop.orders` holds _id 1 (changed) and 99.
    private func target() -> InMemoryMongoServer {
        TransferTest.server("shop", [SampleCollection(name: "orders", documents: [
            ["_id": .int32(1), "changed": .bool(true), "name": .string("changed")], ["_id": .int32(99), "name": .string("other")],
        ])])
    }

    private func sessions(_ source: InMemoryMongoServer, _ target: some MongoCommandHandler, readOnlyTarget: Bool = false) async throws -> (any MongoSession, any MongoSession) {
        (try await TransferTest.session(source, host: "source.test"), try await TransferTest.session(target, host: "target.test", readOnly: readOnlyTarget))
    }

    @Test("Each policy for a target that's there: append skips its _ids, overwrite replaces them, replace starts over: catches overwrite leaving old fields")
    func policies() async throws {
        for policy in ExistingCollectionPolicy.allCases {
            let destination = target()
            let (from, to) = try await sessions(source(), destination)
            let log = ProgressLog()
            let report = try await CollectionCopy(source: .collection(Self.orders), target: Self.orders, existing: policy, batchSize: 7).run(from: from, to: to, progress: log.callback)
            let stored = try await TransferTest.documents(to, Self.orders)
            switch policy {
            case .append:
                #expect(report.documents == 39 && report.skipped == 1)
                #expect(stored.count == 41 && stored.first?["changed"] == .bool(true))
            case .overwrite:
                #expect(report.documents == 40 && report.skipped == 0)
                #expect(stored.count == 41 && stored.first == TransferTest.numbered(1).first)
            case .replace:
                #expect(report.documents == 40)
                #expect(stored == TransferTest.numbered(40))
                // Made again with the source's options.
                #expect(try await to.collections(in: "shop").first?.options["validator"] == .document(Self.validator))
            }
            #expect(try await to.indexes(of: Self.orders).map(\.name) == ["_id_", "name_1"])
            #expect(log.all.first?.expectedDocuments == 40 && log.last?.documents == 40)
            #expect(report.parts.isEmpty && report.failed == 0)
        }
    }

    @Test("A new target is made with the source's options and indexes, or without them when asked: catches a copy that drops the validator")
    func options() async throws {
        let (from, to) = try await sessions(source(), TransferTest.server())
        for name in ["orders", "log", "readings"] {
            let namespace = CollectionNamespace(database: "shop", collection: name)
            _ = try await CollectionCopy(source: .collection(namespace), target: CollectionNamespace(database: "copy", collection: name)).run(from: from, to: to)
        }
        let listed = Dictionary(uniqueKeysWithValues: try await to.collections(in: "copy").map { ($0.name, $0) })
        let original = Dictionary(uniqueKeysWithValues: try await from.collections(in: "shop").map { ($0.name, $0) })
        for name in ["orders", "log", "readings"] {
            #expect(listed[name]?.options == original[name]?.options, "\(name)")
            #expect(listed[name]?.kind == original[name]?.kind)
        }
        #expect(try await to.indexes(of: CollectionNamespace(database: "copy", collection: "orders")).map(\.name) == ["_id_", "name_1"])
        #expect(try await TransferTest.documents(to, CollectionNamespace(database: "copy", collection: "readings")).count == 1)

        _ = try await CollectionCopy(source: .collection(Self.orders), target: CollectionNamespace(database: "plain", collection: "orders"), copiesIndexes: false, copiesOptions: false)
            .run(from: from, to: to)
        #expect(try await to.collections(in: "plain").first?.options == [:])
        #expect(try await to.indexes(of: CollectionNamespace(database: "plain", collection: "orders")).map(\.name) == ["_id_"])
    }

    @Test("Copies write past the target's validation rules, and still write when the user may not bypass them: catches copied data refused by rules the source had")
    func validation() async throws {
        let recorder = RecordingHandler(server: TransferTest.server())
        let (from, to) = try await sessions(source(), recorder)
        _ = try await CollectionCopy(source: .collection(Self.orders), target: Self.orders).run(from: from, to: to)
        #expect(!recorder.sent("insert").isEmpty && recorder.sent("insert").allSatisfy { $0["bypassDocumentValidation"] == .bool(true) })

        let refusing = InterceptingHandler(server: TransferTest.server()) { command in
            guard command.keys.first == "insert", command["bypassDocumentValidation"] == .bool(true) else { return nil }
            return ["ok": .double(0), "errmsg": .string("not authorized"), "code": .int32(13), "codeName": .string("Unauthorized")]
        }
        let (_, limited) = try await sessions(source(), refusing)
        let report = try await CollectionCopy(source: .collection(Self.orders), target: Self.orders, batchSize: 10).run(from: from, to: limited)
        #expect(report.documents == 40)
        #expect(report.issues.map(\.location) == ["shop.orders"])
    }

    @Test("A view is copied as a view on the same collection and pipeline, never as documents; another collection in its place is an error")
    func views() async throws {
        let (from, to) = try await sessions(source(), TransferTest.server("shop", [SampleCollection(name: "recent", documents: [["_id": .int32(1)]])]))
        let recent = CollectionNamespace(database: "shop", collection: "recent")
        let report = try await CollectionCopy(source: .collection(recent), target: CollectionNamespace(database: "copy", collection: "recent")).run(from: from, to: to)
        #expect(report.documents == 0)
        let view = try #require(try await to.collections(in: "copy").first)
        #expect(view.kind == .view && view.options["viewOn"] == .string("orders"))
        _ = try await CollectionCopy(source: .collection(recent), target: CollectionNamespace(database: "copy", collection: "recent")).run(from: from, to: to)

        await #expect(throws: TransferError("shop.recent is already there, so the view can’t be made there. Replace it to make the view.")) {
            _ = try await CollectionCopy(source: .collection(recent), target: recent).run(from: from, to: to)
        }
        _ = try await CollectionCopy(source: .collection(recent), target: recent, existing: .replace).run(from: from, to: to)
        #expect(try await to.collections(in: "shop").first { $0.name == "recent" }?.kind == .view)
    }

    @Test("Documents can't be copied into a view, nor over a time-series collection's: both are refused before anything is written")
    func unwritableTargets() async throws {
        let destination = TransferTest.server("shop", [
            SampleCollection(name: "readings", options: ["timeseries": .document(["timeField": .string("t")])]),
            SampleCollection(name: "orders", options: ["viewOn": .string("readings"), "pipeline": .array([])]),
        ])
        let (from, to) = try await sessions(source(), destination)
        await #expect(throws: TransferError("shop.orders is a view, so documents can’t be copied into it. Replace it, or choose another name.")) {
            _ = try await CollectionCopy(source: .collection(Self.orders), target: Self.orders).run(from: from, to: to)
        }
        let readings = CollectionNamespace(database: "shop", collection: "readings")
        await #expect(throws: TransferError("“readings” is a time-series collection, where documents can’t be replaced one at a time. Append to it, or Replace it.")) {
            _ = try await CollectionCopy(source: .collection(readings), target: readings, existing: .overwrite).run(from: from, to: to)
        }
        #expect(try await CollectionCopy(source: .collection(readings), target: readings).run(from: from, to: to).documents == 1)
        // A time-series collection the copy makes has nothing to replace, so overwriting it inserts.
        let fresh = CollectionNamespace(database: "copy", collection: "readings")
        #expect(try await CollectionCopy(source: .collection(readings), target: fresh, existing: .overwrite).run(from: from, to: to).documents == 1)
    }

    @Test("A query's or an aggregation's results copy as documents alone; a pipeline that writes is refused")
    func queriesAndAggregations() async throws {
        let (from, to) = try await sessions(source(), TransferTest.server())
        let small = CollectionNamespace(database: "copy", collection: "small")
        let report = try await CollectionCopy(source: .query(Self.orders, QuerySpec(filter: ["n": .document(["$lte": .int32(3)])])), target: small).run(from: from, to: to)
        #expect(report.documents == 3)
        #expect(try await to.collections(in: "copy").first?.options == [:])
        #expect(try await to.indexes(of: small).map(\.name) == ["_id_"])

        let grouped = CollectionNamespace(database: "copy", collection: "grouped")
        _ = try await CollectionCopy(source: .aggregation(Self.orders, pipeline: [["$group": .document(["_id": .null, "total": .document(["$sum": .string("$n")])])]],
                                                          options: AggregateOptions()), target: grouped).run(from: from, to: to)
        #expect(try await TransferTest.documents(to, grouped) == [["_id": .null, "total": .int32(820)]])

        let none = CollectionNamespace(database: "copy", collection: "none")
        _ = try await CollectionCopy(source: .query(Self.orders, QuerySpec(filter: ["n": .int32(-1)])), target: none).run(from: from, to: to)
        #expect(try await to.collections(in: "copy").map(\.name).contains("none"))

        await #expect(throws: TransferError(TransferCommands.writingPipelineMessage)) {
            _ = try await CollectionCopy(source: .aggregation(Self.orders, pipeline: [["$out": .string("x")]], options: AggregateOptions()), target: grouped).run(from: from, to: to)
        }
    }

    @Test("A collection can't be copied onto itself, however it's reached; to another name on the same server it can")
    func ontoItself() async throws {
        let server = source()
        let session = try await TransferTest.session(server)
        await #expect(throws: TransferError("shop.orders can’t be copied onto itself. Choose another name or database for the copy.")) {
            _ = try await CollectionCopy(source: .collection(Self.orders), target: Self.orders, existing: .replace).run(from: session, to: session)
        }
        let second = try await TransferTest.session(server)
        await #expect(throws: TransferError.self) {
            _ = try await CollectionCopy(source: .query(Self.orders, QuerySpec()), target: Self.orders).run(from: session, to: second)
        }
        // The same server by another name is told apart by the collection's UUID and the server's process.
        let alias = try await TransferTest.session(server, host: "alias.test")
        await #expect(throws: TransferError("shop.orders can’t be copied onto itself. Choose another name or database for the copy.")) {
            _ = try await CollectionCopy(source: .query(Self.orders, QuerySpec(projection: ["n": .int32(1)])), target: Self.orders, existing: .overwrite).run(from: session, to: alias)
        }
        // A view is refused where it reads from, and Replace drops nothing before the source is read.
        let recent = CollectionNamespace(database: "shop", collection: "recent")
        await #expect(throws: TransferError("shop.recent reads from shop.orders, so it can’t be copied into it. Choose another name or database for the copy.")) {
            _ = try await CollectionCopy(source: .query(recent, QuerySpec()), target: Self.orders, existing: .replace).run(from: session, to: alias)
        }
        await #expect(throws: DatabaseError.self) {
            _ = try await CollectionCopy(source: .query(recent, QuerySpec(filter: ["$bad": .int32(1)])), target: CollectionNamespace(database: "shop", collection: "log"), existing: .replace)
                .run(from: session, to: session)
        }
        #expect(try await session.count(of: CollectionNamespace(database: "shop", collection: "log"), spec: QuerySpec()) == 5)
        #expect(try await session.count(of: Self.orders, spec: QuerySpec()) == 40)
        let duplicate = CollectionNamespace(database: "shop", collection: "orders_copy")
        #expect(try await CollectionCopy(source: .collection(Self.orders), target: duplicate).run(from: session, to: session).documents == 40)
        #expect(try await session.collections(in: "shop").first { $0.name == "orders_copy" }?.options["validator"] == .document(Self.validator))
    }

    @Test("A stop ends a copy between batches with what it wrote, before the indexes")
    func stopping() async throws {
        let stop = TransferStopSignal()
        let handler = InterceptingHandler(server: TransferTest.server()) { command in
            if command.keys.first == "insert" { stop.stop() }
            return nil
        }
        let (from, to) = try await sessions(source(), handler)
        let report = try await CollectionCopy(source: .collection(Self.orders), target: Self.orders, batchSize: 10).run(from: from, to: to, stop: stop)
        #expect(report.wasStopped && report.documents == 10)
        #expect(try await to.indexes(of: Self.orders).map(\.name) == ["_id_"])
    }

    @Test("A read-only target is refused before anything is read or written")
    func readOnly() async throws {
        let (from, to) = try await sessions(source(), TransferTest.server(), readOnlyTarget: true)
        await #expect(throws: DatabaseError.readOnly) {
            _ = try await CollectionCopy(source: .collection(Self.orders), target: Self.orders).run(from: from, to: to)
        }
        await #expect(throws: DatabaseError.readOnly) {
            _ = try await CollectionsCopy(sources: [Self.orders], targetDatabase: "shop").run(from: from, to: to)
        }
    }

    // MARK: Several collections

    @Test("Pasting collections copies them before their views, with renames, leaves out system collections, and reports each: catches a view made before its collection")
    func pasting() async throws {
        let server = source()
        let (from, to) = try await sessions(server, TransferTest.server())
        let namespaces = ["recent", "orders", "system.views", "log"].map { CollectionNamespace(database: "shop", collection: $0) }
        let log = ProgressLog()
        let report = try await CollectionsCopy(sources: namespaces, targetDatabase: "copy", renames: [Self.orders: "orders2"], batchSize: 8)
            .run(from: from, to: to, progress: log.callback)
        #expect(report.parts == [
            TransferReport.Part(name: "copy.orders2", documents: 40), TransferReport.Part(name: "copy.log", documents: 5), TransferReport.Part(name: "copy.recent"),
        ])
        #expect(report.documents == 45 && report.issues.isEmpty)
        let listed = try await to.collections(in: "copy")
        #expect(listed.map(\.name) == ["log", "orders2", "recent", "system.views"])
        #expect(listed.first { $0.name == "recent" }?.options["viewOn"] == .string("orders2"))
        #expect(try await to.count(of: CollectionNamespace(database: "copy", collection: "recent"), spec: QuerySpec()) == 5)
        #expect(log.all.first?.expectedDocuments == 45)
        #expect(log.all.contains { $0.item == "shop.orders" })
        #expect(log.last?.documents == 45)
    }

    @Test("Pasting into a collection's own database needs a new name for it, not one being pasted, and two collections can't share one: catches a paste that drops its own source")
    func pastingIntoTheSameDatabase() async throws {
        let session = try await TransferTest.session(source())
        let namespaces = [Self.orders, CollectionNamespace(database: "shop", collection: "log")]
        await #expect(throws: TransferError("“orders” and “log” can’t be pasted into “shop” under the same name. Give them a new name.")) {
            _ = try await CollectionsCopy(sources: namespaces, targetDatabase: "shop", existing: .replace).run(from: session, to: session)
        }
        #expect(try await session.count(of: Self.orders, spec: QuerySpec()) == 40)
        await #expect(throws: TransferError("Two collections would be pasted as “both”. Give one of them another name.")) {
            _ = try await CollectionsCopy(sources: namespaces, targetDatabase: "shop", renames: [Self.orders: "both", namespaces[1]: "both"]).run(from: session, to: session)
        }
        await #expect(throws: TransferError("“orders” can’t be pasted as “log”, which is being pasted too. Give it another name.")) {
            _ = try await CollectionsCopy(sources: namespaces, targetDatabase: "shop", renames: [Self.orders: "log", namespaces[1]: "log2"], existing: .replace)
                .run(from: session, to: session)
        }
        #expect(try await session.count(of: namespaces[1], spec: QuerySpec()) == 5)
        let report = try await CollectionsCopy(sources: namespaces, targetDatabase: "shop", renames: [Self.orders: "orders_copy", namespaces[1]: "log_copy"])
            .run(from: session, to: session)
        #expect(report.parts.map(\.name) == ["shop.orders_copy", "shop.log_copy"])
    }

    @Test("A collection that fails to paste is an issue and the rest are pasted; a stop ends the paste between batches")
    func pastingFailuresAndStops() async throws {
        let failing = InterceptingHandler(server: TransferTest.server()) { command in
            guard command.keys.first == "create", command["create"] == .string("log") else { return nil }
            return ["ok": .double(0), "errmsg": .string("no capped collections here"), "code": .int32(72), "codeName": .string("InvalidOptions")]
        }
        let (from, to) = try await sessions(source(), failing)
        let namespaces = [Self.orders, CollectionNamespace(database: "shop", collection: "log")]
        let report = try await CollectionsCopy(sources: namespaces, targetDatabase: "copy").run(from: from, to: to)
        #expect(report.issues == [TransferIssue(location: "shop.log", message: "no capped collections here (code 72, InvalidOptions)")])
        #expect(report.parts.map(\.name) == ["copy.orders", "copy.log"])
        #expect(report.documents == 40)

        let stop = TransferStopSignal()
        let stopping = InterceptingHandler(server: TransferTest.server()) { command in
            if command.keys.first == "insert" { stop.stop() }
            return nil
        }
        let (_, stoppingTarget) = try await sessions(source(), stopping)
        let stopped = try await CollectionsCopy(sources: namespaces, targetDatabase: "copy", batchSize: 10).run(from: from, to: stoppingTarget, stop: stop)
        #expect(stopped.wasStopped && stopped.documents == 10)
        #expect(stopped.parts.map(\.name) == ["copy.orders"])
    }
}
