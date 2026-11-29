import Foundation
import Testing
@testable import PuggleDBKit

/// Schema analysis, data compare and sync, and the query profiler against a real standalone (`PUGGLEDB_LIVE_URI`).
/// Each test works in a database of its own and drops it; the profiler's server-wide `slowms` and `sampleRate` are put
/// back as they were. The tests run one at a time, since two using the profiler at once would read each other's
/// operations and settings.
@Suite("Live: analysis", .enabled(if: Live.plainURI != nil), .serialized, .timeLimit(.minutes(3)))
struct LiveAnalysisTests {
    private var uri: String { Live.plainURI ?? "" }

    private func withDatabase(_ body: (any MongoSession, String) async throws -> Void) async throws {
        let session = try await Live.connect(uri) { $0.appName = "PuggleDB Live" }
        let database = Live.uniqueDatabase()
        do {
            try await body(session, database)
        } catch {
            try? await session.setProfiler(ProfilerStatus(level: 0), of: database)
            try? await session.dropDatabase(database)
            await session.disconnect()
            throw error
        }
        try await session.dropDatabase(database)
        await session.disconnect()
    }

    private func insert(_ texts: [String], into namespace: CollectionNamespace, on session: any MongoSession) async throws {
        let result = try await session.insert(try RawDocumentBatch(try AnalysisTest.documents(texts)), into: namespace, options: WriteOptions())
        #expect(result.writeErrors.isEmpty && result.inserted == texts.count)
    }

    // MARK: Profiler

    @Test("The profiler on a real server: its settings round trip, what level 2 records reads back newest first, and groups by query and by shape")
    func profiler() async throws {
        try await withDatabase { session, database in
            let original = try await session.profilerStatus(of: database)
            #expect(original.level == 0 && original.filter == nil)
            let orders = CollectionNamespace(database: database, collection: "orders")
            try await insert((1...20).map { #"{ _id: \#($0), status: "\#(["A", "B", "C"][$0 % 3])", qty: \#($0) }"# }, into: orders, on: session)
            try await session.createIndexes([["key": .document(["status": .int32(1)]), "name": .string("status_1")]], on: orders)

            let filtered = ProfilerStatus(level: 1, slowMS: original.slowMS, sampleRate: original.sampleRate, filter: ["op": .document(["$eq": .string("query")])])
            try await session.setProfiler(filtered, of: database)
            #expect(try await session.profilerStatus(of: database) == filtered)
            try await session.setProfiler(ProfilerStatus(level: 2, slowMS: original.slowMS, sampleRate: original.sampleRate), of: database)
            let status = try await session.profilerStatus(of: database)
            #expect(status.level == 2 && status.filter == nil)

            for status in ["A", "B", "A"] {
                _ = try await session.page(of: orders, spec: QuerySpec(filter: ["status": .string(status)], sort: ["qty": .int32(-1)]), window: PageWindow(skip: 0, limit: 5))
            }
            let pipeline: [BSONDocument] = [["$match": .document(["qty": .document(["$gt": .int32(5)])])], ["$group": .document(["_id": .string("$status"), "n": .document(["$sum": .int32(1)])])]]
            _ = try await session.aggregate(orders, pipeline: pipeline, limit: 10)
            _ = try await session.update([UpdateStatement(filter: ["_id": .int32(1)], update: .operators(["$set": .document(["qty": .int32(100)])]))],
                                         in: orders, options: WriteOptions())
            try await session.setProfiler(ProfilerStatus(level: 0, slowMS: original.slowMS, sampleRate: original.sampleRate), of: database)

            let operations = try await session.profiledOperations(in: database, collection: "orders")
            #expect(operations.map(\.kind) == ["update", "aggregate", "find", "find", "find"])
            #expect(zip(operations, operations.dropFirst()).allSatisfy { $0.time >= $1.time })
            let finds = operations.filter { $0.kind == "find" }
            #expect(finds.allSatisfy { $0.planSummary == "IXSCAN { status: 1 }" && $0.queryShapeHash != nil && $0.planCacheShapeHash != nil })
            #expect(finds.allSatisfy { $0.appName == "PuggleDB Live" && $0.client != nil && $0.keysExamined != nil && $0.returned != nil })
            #expect(finds.last?.query == .find(orders, QuerySpec(filter: ["status": .string("A")], sort: ["qty": .int32(-1)], limit: 5)))
            #expect(operations[1].query == .aggregate(orders, pipeline: pipeline, options: AggregateOptions()))
            #expect(operations[0].command["q"] == .document(["_id": .int32(1)]) && operations[0].query == nil)

            let exact = ProfiledQueryGroup.group(operations, by: .exact)
            // The newest find asked for "A", so its group of two comes before "B".
            #expect(exact.map(\.count) == [1, 1, 2, 1])
            let shape = ProfiledQueryGroup.group(operations, by: .shape)
            #expect(shape.map(\.count) == [1, 1, 3])
            #expect(shape.last?.command["filter"] == .document(["status": .string("?string")]))
            // Every database's entries but the profiler's own reads.
            #expect(try await session.profiledOperations(in: database).count >= operations.count)
        }
    }

    @Test("The sample server's profile replies and errors are the real server's, types and all: catches a sample that answers differently")
    func profileParity() async throws {
        try await withDatabase { session, database in
            let original = try await session.profilerStatus(of: database)
            let sample = InMemoryMongoServer()
            let commands = [
                "{ profile: 0, slowms: 100, sampleRate: 1 }", "{ profile: -1 }", "{ profile: 2 }", "{ profile: -1 }", "{ profile: 1, slowms: 50, sampleRate: 0.5 }",
                #"{ profile: 1, filter: { op: "query", millis: { $gt: 5 } } }"#, "{ profile: -1 }", #"{ profile: 1, filter: "unset" }"#, "{ profile: 3, slowms: 7 }",
                "{ profile: 1.5 }", "{ profile: -1 }", "{ profile: 0, slowms: 100, sampleRate: 1 }", #"{ profile: "x" }"#, "{ profile: null }",
                "{ profile: 0, sampleRate: 2 }", "{ profile: 0, filter: 5 }", "{ profile: 0, filter: { $bad: 1 } }", "{ profile: 0, unknownField: 1 }",
            ]
            for text in commands {
                let command = try SampleTest.document(text)
                let expected = await SampleTest.run(sample, command, on: database)
                do {
                    let reply = try await session.runCommand(command, on: database)
                    #expect(reply == expected, "\(text)")
                } catch let DatabaseError.server(error) {
                    #expect(expected["ok"] == .double(0) && error.code == expected["code"]?.exactInteger && error.codeName == expected["codeName"]?.stringValue
                        && error.message == expected["errmsg"]?.stringValue, "\(text): \(error.detail)")
                }
            }
            try await session.setProfiler(ProfilerStatus(level: 0, slowMS: original.slowMS, sampleRate: original.sampleRate), of: database)
        }
    }

    // MARK: Compare and sync

    @Test("Two collections on a real server: every kind of difference, keys of every type in the server's order, and a collation of their own")
    func compare() async throws {
        try await withDatabase { session, database in
            let source = CollectionNamespace(database: database, collection: "source")
            let target = CollectionNamespace(database: database, collection: "target")
            try await insert(DataCompareTests.source, into: source, on: session)
            try await insert(DataCompareTests.target, into: target, on: session)
            let result = try await DataCompare.run(source: source, in: session, target: target, in: session, options: CompareOptions(batchSize: 2))
            let reference = try await DataCompareTests.compare(DataCompareTests.source, DataCompareTests.target)
            #expect(result.differences == reference.differences)
            #expect(result.identical == 1 && result.different == 3 && result.onlyInSource == 1 && result.onlyInTarget == 1)

            let sourceIDs = [
                "MinKey", "null", "1", "2.5", "NumberLong(3)", #""a""#, #""b""#, "{ x: 1 }", #"ObjectId("65e1c3400000000000000001")"#, "false", "true",
                #"ISODate("2024-01-01T00:00:00Z")"#, "Timestamp(1, 1)", "MaxKey",
            ]
            let targetIDs = ["null", "1.0", "NumberLong(3)", "10", #""a""#, #""c""#, "{ x: 1 }", #"ObjectId("65e1c3400000000000000001")"#, "true",
                             #"ISODate("2024-01-01T00:00:00Z")"#, "MaxKey"]
            let mixedSource = CollectionNamespace(database: database, collection: "mixedSource")
            let mixedTarget = CollectionNamespace(database: database, collection: "mixedTarget")
            try await insert(sourceIDs.shuffled().map { "{ _id: \($0), v: 1 }" }, into: mixedSource, on: session)
            try await insert(targetIDs.shuffled().map { "{ _id: \($0), v: 1 }" }, into: mixedTarget, on: session)
            let mixed = try await DataCompare.run(source: mixedSource, in: session, target: mixedTarget, in: session, options: CompareOptions(batchSize: 3))
            #expect(mixed.identical == 9 && mixed.onlyInSource == 5 && mixed.onlyInTarget == 2)
            #expect(try mixed.differences.map { $0.key["_id"] } == ["MinKey", "2.5", "10", #""b""#, #""c""#, "false", "Timestamp(1, 1)"].map(SampleTest.value))

            // A collation sorts "a" before "B"; the comparison reads in byte order whatever the collection's collation.
            let french = CollectionNamespace(database: database, collection: "french")
            let plain = CollectionNamespace(database: database, collection: "plain")
            try await session.createCollection(french, options: ["collation": .document(["locale": .string("fr")])])
            try await insert([#"{ _id: "a" }"#, #"{ _id: "B" }"#, #"{ _id: "A" }"#, #"{ _id: "é" }"#], into: french, on: session)
            try await insert([#"{ _id: "b" }"#, #"{ _id: "A" }"#, #"{ _id: "a" }"#, #"{ _id: "é" }"#], into: plain, on: session)
            let collated = try await DataCompare.run(source: french, in: session, target: plain, in: session, options: CompareOptions(batchSize: 1))
            #expect(collated.identical == 3 && collated.onlyInSource == 1 && collated.onlyInTarget == 1)
            #expect(collated.differences.map(\.key) == [["_id": .string("B")], ["_id": .string("b")]])

            _ = try await session.runCommand(["create": .string("frenchView"), "viewOn": .string("plain"), "pipeline": .array([]),
                                              "collation": .document(["locale": .string("fr")])], on: database)
            await #expect(throws: DataCompareError("\(database).frenchView is a view with a collation of its own, so it can’t be read in the order a comparison needs. "
                + "Compare the collection it’s a view on instead.")) {
                _ = try await DataCompare.run(source: CollectionNamespace(database: database, collection: "frenchView"), in: session, target: plain, in: session)
            }
        }
    }

    @Test("Syncing on a real server: documents copied and deleted, fields copied, and what differs read back from the primary")
    func sync() async throws {
        try await withDatabase { session, database in
            let source = CollectionNamespace(database: database, collection: "source")
            let target = CollectionNamespace(database: database, collection: "target")
            try await insert(DataCompareTests.source + [#"{ _id: 8, tags: ["x"] }"#], into: source, on: session)
            try await insert(DataCompareTests.target + [#"{ _id: 8, tags: ["x", "y", "z"] }"#], into: target, on: session)
            let result = try await DataCompare.run(source: source, in: session, target: target, in: session)
            func difference(_ id: Int32) throws -> DocumentDifference {
                try #require(result.differences.first { $0.key == ["_id": .int32(id)] })
            }
            #expect(try await DataCompare.copyDocument(try difference(2), .toTarget, result: result, sourceSession: session, targetSession: session) == nil)
            #expect(try await DataCompare.copyDocument(try difference(3), .toTarget, result: result, sourceSession: session, targetSession: session) == nil)
            #expect(try await DataCompare.deleteDocument(try difference(7), from: .toTarget, result: result, sourceSession: session, targetSession: session) == nil)
            let eighth = try difference(8)
            let item = try #require(eighth.fields.last)
            #expect(try await DataCompare.copyField(item, of: eighth, .toTarget, result: result, sourceSession: session, targetSession: session) == nil)
            let fourth = try difference(4)
            let afterZip = try await DataCompare.copyField(try #require(fourth.fields.first { $0.path == "address.zip" }), of: fourth, .toSource,
                                                           result: result, sourceSession: session, targetSession: session)
            #expect(afterZip?.fields.map(\.path) == ["address.city", "extra"])

            let again = try await DataCompare.run(source: source, in: session, target: target, in: session)
            #expect(again.differences.map(\.key) == [["_id": .int32(4)], ["_id": .int32(5)]])
            #expect(again.identical == 4 && again.different == 2 && again.onlyInSource == 0 && again.onlyInTarget == 0)
        }
    }

    // MARK: Schema

    @Test("Schema analysis on a real server: first, last and random samples, and a JSON schema the server accepts as a validator for its sample")
    func schema() async throws {
        try await withDatabase { session, database in
            let orders = CollectionNamespace(database: database, collection: "orders")
            try await insert((1...100).map { #"{ _id: \#($0), name: "item \#($0)", tags: ["a", "b"], items: [{ sku: "s\#($0)", qty: \#($0 % 4) }], at: ISODate("2024-03-01T12:00:00Z") }"# },
                             into: orders, on: session)
            let first = try await SchemaAnalysis.run(orders, options: SchemaAnalysisOptions(sample: .first(10)), session: session, batchSize: 3)
            #expect(first.documentCount == 10 && AnalysisTest.type(.int32, of: "_id", in: first)?.statistics.maximum == 10)
            let last = try await SchemaAnalysis.run(orders, options: SchemaAnalysisOptions(sample: .last(10)), session: session)
            #expect(AnalysisTest.type(.int32, of: "_id", in: last)?.statistics.minimum == 91)
            let random = try await SchemaAnalysis.run(orders, options: SchemaAnalysisOptions(sample: .random(20), filter: ["_id": .document(["$lte": .int32(50)])]),
                                                      session: session)
            #expect(random.documentCount == 20 && (AnalysisTest.type(.int32, of: "_id", in: random)?.statistics.maximum ?? 99) <= 50)
            let all = try await SchemaAnalysis.run(orders, options: SchemaAnalysisOptions(sample: .all), session: session, batchSize: 30)
            #expect(all.documentCount == 100 && AnalysisTest.field("items.[].qty", in: all)?.occurrences == 100)
            #expect(AnalysisTest.type(.date, of: "at", in: all)?.statistics.byHour[12] == 100)

            let checked = CollectionNamespace(database: database, collection: "checked")
            try await session.createCollection(checked, options: ["validator": .document(all.jsonSchema())])
            let copied = try await session.page(of: orders, spec: QuerySpec(), window: PageWindow(skip: 0, limit: 100)).documents
            let accepted = try await session.insert(try RawDocumentBatch(copied), into: checked, options: WriteOptions())
            #expect(accepted.inserted == 100 && accepted.writeErrors.isEmpty)
            let refused = try await session.insert(try RawDocumentBatch([["_id": .int32(1_000), "name": .int32(5)]]), into: checked, options: WriteOptions())
            #expect(refused.writeErrors.first?.error.code == 121)
            #expect(try await AnalysisTest.count(all.fields[1].filter(present: true), on: session) == 0)
        }
    }
}
