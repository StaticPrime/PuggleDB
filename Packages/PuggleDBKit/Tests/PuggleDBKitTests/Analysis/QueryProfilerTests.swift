import Foundation
import Testing
@testable import PuggleDBKit

/// The query profiler from the app's side: setting and reading a database's profiler, reading what it recorded, real
/// MongoDB 8.0 entries, the queries they ran, and grouping them by query and by shape.
@Suite("Query profiler")
struct QueryProfilerTests {
    /// A clock that moves a second each time it's read, so every entry has a time of its own.
    private static func tickingConfiguration() -> InMemoryMongoServer.Configuration {
        let ticks = LockedValue(0)
        return InMemoryMongoServer.Configuration(clock: {
            let tick = ticks.withLock { count -> Int in
                count += 1
                return count
            }
            return SampleTest.fixedDate.addingTimeInterval(TimeInterval(tick))
        })
    }

    private static func profiled(_ op: String, _ command: String, millis: Int = 1, second: Int, namespace: String = "shop.orders",
                                 origin: String? = nil) throws -> ProfiledOperation {
        var document: BSONDocument = ["op": .string(op), "ns": .string(namespace), "command": .document(try SampleTest.document(command))]
        if let origin { document.append("originatingCommand", .document(try SampleTest.document(origin))) }
        document.append("millis", .integer(millis))
        document.append("ts", .date(BSONDate(SampleTest.fixedDate.addingTimeInterval(TimeInterval(second)))))
        return try #require(ProfiledOperation(document: document))
    }

    // MARK: Settings

    @Test("The profiler's settings round trip: level, slowms, sampleRate and a filter, which goes with filter: \"unset\": catches a filter left behind")
    func statusRoundTrip() async throws {
        let recorder = RecordingHandler(server: AnalysisTest.server([]))
        let session = try await TransferTest.session(recorder)
        #expect(try await session.profilerStatus(of: "shop") == ProfilerStatus(level: 0, slowMS: 100, sampleRate: 1, filter: nil))

        let filtered = ProfilerStatus(level: 1, slowMS: 20, sampleRate: 0.5, filter: ["millis": .document(["$gte": .int32(5)])])
        try await session.setProfiler(filtered, of: "shop")
        #expect(try await session.profilerStatus(of: "shop") == filtered)
        let sent = try #require(recorder.sent("profile").dropLast().last)
        #expect(sent.keys == ["profile", "slowms", "sampleRate", "filter", "maxTimeMS", "comment", "$db"])
        #expect(sent["profile"] == .int32(1) && sent["slowms"] == .int32(20) && sent["sampleRate"] == .double(0.5))

        try await session.setProfiler(ProfilerStatus(level: 0), of: "shop")
        #expect(recorder.sent("profile").last?["filter"] == .string("unset"))
        #expect(try await session.profilerStatus(of: "shop") == ProfilerStatus(level: 0))
        // slowms belongs to the server, so another database sees it too.
        try await session.setProfiler(ProfilerStatus(level: 0, slowMS: 7), of: "shop")
        #expect(try await session.profilerStatus(of: "other").slowMS == 7)
    }

    @Test("Setting the profiler is refused on a read-only connection before anything is sent; reading it isn't")
    func readOnly() async throws {
        let recorder = RecordingHandler(server: AnalysisTest.server([]))
        let session = try await TransferTest.session(recorder, readOnly: true)
        await #expect(throws: DatabaseError.readOnly) { try await session.setProfiler(ProfilerStatus(level: 2), of: "shop") }
        #expect(recorder.sent("profile").isEmpty)
        #expect(try await session.profilerStatus(of: "shop").level == 0)
        #expect(try await session.profiledOperations(in: "shop").isEmpty)
    }

    // MARK: Reading what was recorded

    @Test("Recorded operations come back newest first, for one collection, since a time, at most a limit, without the profiler's own reads")
    func readingOperations() async throws {
        let server = InMemoryMongoServer(databases: [SampleDatabase(name: "shop", collections: [
            SampleCollection(name: "orders", documents: [["_id": .int32(1), "status": .string("A")]]),
            SampleCollection(name: "items", documents: [["_id": .int32(1)]]),
        ])], configuration: Self.tickingConfiguration())
        let session = try await TransferTest.session(server)
        try await session.setProfiler(ProfilerStatus(level: 2), of: "shop")
        for status in ["A", "B", "C"] {
            _ = try await session.runCommand(["find": .string("orders"), "filter": .document(["status": .string(status)])], on: "shop")
        }
        _ = try await session.runCommand(["count": .string("items")], on: "shop")

        let all = try await session.profiledOperations(in: "shop")
        #expect(all.map(\.kind) == ["count", "find", "find", "find"])
        #expect(all.map { $0.command["filter"]?.documentValue?["status"]?.stringValue } == [nil, "C", "B", "A"])
        #expect(Set(all.map(\.id)).count == all.count)
        #expect(zip(all, all.dropFirst()).allSatisfy { $0.time > $1.time })

        let orders = try await session.profiledOperations(in: "shop", collection: "orders")
        #expect(orders.count == 3 && orders.allSatisfy { $0.namespace == "shop.orders" })
        let latest = try await session.profiledOperations(in: "shop", since: all[1].time)
        #expect(latest.map(\.id) == Array(all.prefix(2)).map(\.id))
        #expect(try await session.profiledOperations(in: "shop", limit: 1).map(\.id) == [all[0].id])
        #expect(try await session.profiledOperations(in: "shop", limit: 0).isEmpty)
        // Its own four reads were recorded, but aren't listed (the read of none asked nothing).
        #expect(try await session.profiledOperations(in: "shop", collection: "system.profile").count == 4)
    }

    // MARK: Real entries

    @Test("Real MongoDB 8.0 entries are read field by field: catches a getmore read without the query that opened its cursor")
    func realEntries() throws {
        let find = try #require(ProfiledOperation(document: try ProfiledEntryFixtures.document(ProfiledEntryFixtures.find)))
        #expect(find.operation == "query" && find.kind == "find" && find.namespace == "shop.orders")
        #expect(find.time == Date(timeIntervalSince1970: 1_795_835_427.937))
        #expect(find.durationMS == 0 && find.keysExamined == 2 && find.documentsExamined == 2 && find.returned == 2)
        #expect(find.planSummary == "IXSCAN { status: 1 }" && find.planCacheShapeHash == "7533B84C")
        #expect(find.queryShapeHash == "40362EDDA0D65B352D7D162E524EF934A5F8C97D4560E0E6A703DD7A6C8ADD69")
        #expect(find.client == "127.0.0.1" && find.appName == "orders-service" && find.user == nil && find.errorMessage == nil)
        #expect(find.command.keys == ["find", "filter", "sort", "limit", "lsid", "$db"])
        #expect(find.document["execStats"] != nil)

        let getMore = try #require(ProfiledOperation(document: try ProfiledEntryFixtures.document(ProfiledEntryFixtures.getMore)))
        #expect(getMore.operation == "getmore" && getMore.kind == "getMore" && getMore.returned == 1)
        #expect(getMore.command.keys.first == "getMore" && getMore.originatingCommand?["filter"] == .document(["qty": .document(["$gt": .int32(2)])]))
        #expect(getMore.queryShapeHash == nil && getMore.planCacheShapeHash == "1B5032CA")

        let update = try #require(ProfiledOperation(document: try ProfiledEntryFixtures.document(ProfiledEntryFixtures.update)))
        #expect(update.kind == "update" && update.command.keys == ["q", "u", "multi", "upsert"] && update.returned == nil)
        let remove = try #require(ProfiledOperation(document: try ProfiledEntryFixtures.document(ProfiledEntryFixtures.remove)))
        #expect(remove.kind == "delete" && remove.planSummary == "EXPRESS_IXSCAN { _id: 1 },EXPRESS_DELETE" && remove.planCacheShapeHash == nil)
        let insert = try #require(ProfiledOperation(document: try ProfiledEntryFixtures.document(ProfiledEntryFixtures.insert)))
        #expect(insert.kind == "insert" && insert.keysExamined == nil)
        let count = try #require(ProfiledOperation(document: try ProfiledEntryFixtures.document(ProfiledEntryFixtures.count)))
        #expect(count.operation == "command" && count.kind == "count" && count.planSummary == "COUNT_SCAN { status: 1 }")
        let failed = try #require(ProfiledOperation(document: try ProfiledEntryFixtures.document(ProfiledEntryFixtures.failedFind)))
        #expect(failed.errorMessage == "unknown operator: $bad" && failed.returned == nil)

        let ids = try [ProfiledEntryFixtures.find, ProfiledEntryFixtures.findWithCursor, ProfiledEntryFixtures.getMore, ProfiledEntryFixtures.aggregate]
            .map { try #require(ProfiledOperation(document: try ProfiledEntryFixtures.document($0))).id }
        #expect(Set(ids).count == 4 && ids[0] == find.id)
        #expect(ProfiledOperation(document: ["op": .string("query"), "ns": .string("shop.orders")]) == nil)
    }

    @Test("A find, a getmore's find and an aggregation give the query to open; other operations, none")
    func queries() throws {
        let find = try #require(ProfiledOperation(document: try ProfiledEntryFixtures.document(ProfiledEntryFixtures.find)))
        #expect(find.query == .find(AnalysisTest.namespace, QuerySpec(filter: ["status": .string("A")], sort: ["qty": .int32(-1)], limit: 5)))
        let getMore = try #require(ProfiledOperation(document: try ProfiledEntryFixtures.document(ProfiledEntryFixtures.getMore)))
        #expect(getMore.query == .find(AnalysisTest.namespace, QuerySpec(filter: ["qty": .document(["$gt": .int32(2)])])))
        let aggregate = try #require(ProfiledOperation(document: try ProfiledEntryFixtures.document(ProfiledEntryFixtures.aggregate)))
        let pipeline = try AnalysisTest.documents([#"{ $match: { status: "A" } }"#, #"{ $group: { _id: "$status", total: { $sum: "$qty" } } }"#])
        #expect(aggregate.query == .aggregate(AnalysisTest.namespace, pipeline: pipeline, options: AggregateOptions()))
        for fixture in [ProfiledEntryFixtures.update, ProfiledEntryFixtures.remove, ProfiledEntryFixtures.insert, ProfiledEntryFixtures.count] {
            #expect(ProfiledOperation(document: try ProfiledEntryFixtures.document(fixture))?.query == nil)
        }

        let everything = try Self.profiled("query", """
            { find: "orders", filter: { a: 1 }, projection: { a: 1 }, sort: { b: -1 }, skip: 5, limit: 10, hint: "a_1", collation: { locale: "fr" },
              allowDiskUse: true, batchSize: 3, maxTimeMS: 500, comment: "app", $db: "shop" }
            """, second: 1)
        #expect(everything.query == .find(AnalysisTest.namespace, QuerySpec(filter: ["a": .int32(1)], projection: ["a": .int32(1)], sort: ["b": .int32(-1)],
                                                                            skip: 5, limit: 10, hint: .indexName("a_1"), collation: ["locale": .string("fr")],
                                                                            allowDiskUse: true)))
        let options = try Self.profiled("command", #"{ aggregate: "orders", pipeline: [], hint: { a: 1 }, allowDiskUse: false, cursor: {} }"#, second: 1)
        #expect(options.query == .aggregate(AnalysisTest.namespace, pipeline: [], options: AggregateOptions(allowDiskUse: false, hint: .keyPattern(["a": .int32(1)]))))
        #expect(try Self.profiled("command", #"{ aggregate: 1, pipeline: [{ $documents: [] }], cursor: {} }"#, second: 1, namespace: "shop.$cmd.aggregate").query == nil)
    }

    // MARK: Grouping

    private static func workload() throws -> [ProfiledOperation] {
        [
            try profiled("query", #"{ find: "orders", filter: { status: "A" }, batchSize: 2, maxTimeMS: 1000, comment: "x", lsid: { id: 1 }, $db: "shop" }"#,
                         millis: 5, second: 10),
            try profiled("getmore", #"{ getMore: NumberLong(7), collection: "orders", batchSize: 2, $db: "shop" }"#, second: 12,
                         origin: #"{ find: "orders", filter: { status: "A" }, batchSize: 2, maxTimeMS: 1000, comment: "x", lsid: { id: 1 }, $db: "shop" }"#),
            try profiled("query", #"{ find: "other", filter: { status: "A" }, $db: "shop" }"#, second: 15, namespace: "shop.other"),
            try profiled("query", #"{ find: "orders", filter: { status: "A" }, comment: "y", lsid: { id: 2 }, $db: "shop" }"#, millis: 15, second: 20),
            try profiled("update", #"{ q: { _id: 1 }, u: { $set: { qty: 3 } }, multi: false, upsert: false }"#, second: 25),
            try profiled("update", #"{ q: { _id: 2 }, u: { $set: { qty: 4 } }, multi: false, upsert: false }"#, second: 26),
            try profiled("update", #"{ q: { _id: 3 }, u: { $set: { qty: 5 } }, multi: true, upsert: false }"#, second: 27),
            try profiled("query", #"{ find: "orders", filter: { status: "B" }, $db: "shop" }"#, millis: 10, second: 30),
            try profiled("query", #"{ find: "orders", filter: { status: "A" }, sort: { qty: -1 }, $db: "shop" }"#, second: 40),
            try profiled("command", #"{ aggregate: "orders", pipeline: [{ $match: { status: "A" } }, { $group: { _id: "$status", total: { $sum: "$qty" } } }], cursor: {} }"#,
                         second: 50),
            try profiled("command", #"{ aggregate: "orders", pipeline: [{ $match: { status: "Z" } }, { $group: { _id: "$status", total: { $sum: "$qty" } } }], cursor: {} }"#,
                         second: 55),
            try profiled("command", #"{ aggregate: "orders", pipeline: [{ $match: { status: "Z" } }, { $group: { _id: "$region", total: { $sum: "$qty" } } }], cursor: {} }"#,
                         second: 56),
        ]
    }

    @Test("Grouping by exact query leaves out sessions, batch sizes, time limits and comments, and nothing that changes the query")
    func exactGroups() throws {
        let groups = ProfiledQueryGroup.group(try Self.workload(), by: .exact)
        #expect(groups.count == 11)
        #expect(groups.map(\.kind) == ["aggregate", "aggregate", "aggregate", "find", "find", "update", "update", "update", "find", "find", "getMore"])
        let repeated = try #require(groups.first { $0.count == 2 })
        #expect(repeated.kind == "find" && repeated.namespace == "shop.orders")
        #expect(repeated.command == ["find": .string("orders"), "filter": .document(["status": .string("A")])])
        #expect(repeated.operations.map(\.durationMS) == [15, 5])
        #expect(repeated.totalMS == 20 && repeated.averageMS == 10 && repeated.maximumMS == 15 && repeated.minimumMS == 5)
        // A getMore groups by the find that opened its cursor, apart from the find's own entries.
        #expect(groups.last?.command == repeated.command)
    }

    @Test("Grouping by shape keeps field names, operators and field paths, with each value a placeholder of its type: catches $group fields lost as values")
    func shapeGroups() throws {
        let groups = ProfiledQueryGroup.group(try Self.workload(), by: .shape)
        #expect(groups.map(\.count) == [1, 2, 1, 3, 1, 2, 1, 1])
        #expect(groups.map(\.kind) == ["aggregate", "aggregate", "find", "find", "update", "update", "find", "getMore"])
        #expect(groups[3].command == ["find": .string("orders"), "filter": .document(["status": .string("?string")])])
        #expect(groups[3].operations.map(\.durationMS) == [10, 15, 5])
        #expect(groups[2].command == (try SampleTest.document(#"{ find: "orders", filter: { status: "?string" }, sort: { qty: "?int" } }"#)))
        #expect(groups[1].command == (try SampleTest.document(#"""
            { aggregate: "orders", pipeline: [{ $match: { status: "?string" } }, { $group: { _id: "$status", total: { $sum: "$qty" } } }] }
            """#)))
        #expect(groups[5].command == (try SampleTest.document(#"{ q: { _id: "?int" }, u: { $set: { qty: "?int" } }, multi: false, upsert: false }"#)))
        #expect(groups[6].namespace == "shop.other")
    }

    @Test("Shapes of filters, updates and stages: values become placeholders; operators, names and what a stage reads or writes stay")
    func shapes() throws {
        let filter = try SampleTest.document("""
            { a: 1, b: { $in: [1, 2] }, c: { $elemMatch: { d: "x", e: { $gt: 2 } } }, f: { $not: { $regex: "^a" } }, $or: [{ g: null }, { h: { $exists: true } }],
              i: { j: 1 }, $expr: { $gt: ["$k", 5] } }
            """)
        #expect(ProfiledQueryShapes.filter(filter) == (try SampleTest.document("""
            { a: "?int", b: { $in: "?array" }, c: { $elemMatch: { d: "?string", e: { $gt: "?int" } } }, f: { $not: { $regex: "?string" } },
              $or: [{ g: "?null" }, { h: { $exists: "?bool" } }], i: "?object", $expr: { $gt: ["$k", "?int"] } }
            """)))
        let pipeline = try AnalysisTest.documents([
            #"{ $lookup: { from: "items", localField: "sku", foreignField: "_id", as: "item" } }"#, #"{ $unwind: "$item" }"#,
            #"{ $project: { name: 1, total: { $multiply: ["$qty", 1.5] } } }"#, #"{ $sort: { total: -1 } }"#, #"{ $limit: 10 }"#,
            #"{ $facet: { cheap: [{ $match: { total: { $lt: 5 } } }] } }"#, #"{ $merge: { into: "summary", on: "_id" } }"#,
        ])
        let shaped = ProfiledQueryShapes.shape(["aggregate": .string("orders"), "pipeline": .array(pipeline.map(BSONValue.document)), "cursor": .document([:])])
        #expect(shaped == ["aggregate": .string("orders"), "pipeline": .array(try AnalysisTest.documents([
            #"{ $lookup: { from: "items", localField: "sku", foreignField: "_id", as: "item" } }"#, #"{ $unwind: "$item" }"#,
            #"{ $project: { name: "?int", total: { $multiply: ["$qty", "?double"] } } }"#, #"{ $sort: { total: "?int" } }"#, #"{ $limit: "?int" }"#,
            #"{ $facet: { cheap: [{ $match: { total: { $lt: "?int" } } }] } }"#, #"{ $merge: { into: "summary", on: "_id" } }"#,
        ]).map(BSONValue.document))])
        #expect(ProfiledQueryShapes.shape(try SampleTest.document(#"{ q: { _id: 5 }, limit: 1 }"#)) == ["q": .document(["_id": .string("?int")]), "limit": .int32(1)])
        #expect(ProfiledQueryShapes.shape(try SampleTest.document(#"{ insert: "orders", documents: [{ a: 1 }], ordered: true }"#))
            == ["insert": .string("orders"), "documents": .string("?array"), "ordered": .bool(true)])
        #expect(ProfiledQueryShapes.shape(try SampleTest.document(#"{ distinct: "orders", key: "status", query: { qty: 1 } }"#))
            == ["distinct": .string("orders"), "key": .string("status"), "query": .document(["qty": .string("?int")])])
    }

    @Test("Group IDs are the same however often and in whatever order operations are grouped, and differ by grouping: catches a selection lost on refresh")
    func stableIDs() throws {
        let workload = try Self.workload()
        let exact = ProfiledQueryGroup.group(workload, by: .exact)
        #expect(ProfiledQueryGroup.group(workload.reversed(), by: .exact).map(\.id) == exact.map(\.id))
        #expect(Set(exact.map(\.id)).count == exact.count)
        let shape = ProfiledQueryGroup.group(workload, by: .shape)
        #expect(Set(shape.map(\.id)).isDisjoint(with: exact.map(\.id)))
        #expect(ProfiledQueryGroup.group([], by: .shape).isEmpty)
    }
}
