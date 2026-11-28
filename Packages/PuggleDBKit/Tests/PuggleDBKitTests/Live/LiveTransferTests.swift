import Foundation
import Testing
@testable import PuggleDBKit

/// Imports, exports, dumps and copies against a real standalone (`PUGGLEDB_LIVE_URI`). Each test works in databases
/// of its own and drops them.
@Suite("Live: transfers", .enabled(if: Live.plainURI != nil), .timeLimit(.minutes(3)))
struct LiveTransferTests {
    private var uri: String { Live.plainURI ?? "" }

    /// Runs `body` with a session and fresh database names, then drops the databases.
    private func withDatabases(_ count: Int, _ body: (any MongoSession, [String]) async throws -> Void) async throws {
        let session = try await Live.connect(uri) { $0.appName = "PuggleDB Live" }
        let databases = (0..<count).map { _ in Live.uniqueDatabase() }
        do {
            try await body(session, databases)
        } catch {
            for database in databases { try? await session.dropDatabase(database) }
            await session.disconnect()
            throw error
        }
        for database in databases { try await session.dropDatabase(database) }
        await session.disconnect()
    }

    private func run(_ session: any MongoSession, _ database: String, _ command: BSONDocument) async throws {
        _ = try await session.runCommand(command, on: database)
    }

    private func insert(_ documents: [BSONDocument], into namespace: CollectionNamespace, on session: any MongoSession, bypassingValidation: Bool = false) async throws {
        let result = try await session.insert(try RawDocumentBatch(documents), into: namespace, options: WriteOptions(bypassDocumentValidation: bypassingValidation))
        #expect(result.writeErrors.isEmpty)
    }

    private func all(_ session: any MongoSession, _ namespace: CollectionNamespace) async throws -> [BSONDocument] {
        try await session.page(of: namespace, spec: QuerySpec(sort: ["_id": .int32(1)]), window: PageWindow(skip: 0, limit: 10_000)).documents
    }

    /// Indexes without their version, to compare a copy's with the original's.
    private func indexes(_ session: any MongoSession, _ namespace: CollectionNamespace) async throws -> [BSONDocument] {
        try await session.indexes(of: namespace).map { BSONDocument(elements: $0.document.elements.filter { $0.key != "v" }) }
    }

    /// A database holding a collection of every kind: a validator, a collation and indexes; capped; clustered;
    /// time-series; empty; a view; and a name that needs escaping in a file name.
    private func makeSource(_ database: String, on session: any MongoSession) async throws {
        try await run(session, database, ["create": .string("orders"), "validator": .document(["n": .document(["$type": .string("int")])]),
                                          "validationLevel": .string("moderate"), "collation": .document(["locale": .string("fr"), "strength": .int32(2)])])
        // The document of every type has no `n`: the validator refuses it, so the restore must bypass it too.
        try await insert(TransferTest.numbered(50) + [TransferTest.everyType], into: CollectionNamespace(database: database, collection: "orders"), on: session,
                         bypassingValidation: true)
        try await session.createIndexes([
            ["key": .document(["n": .int32(-1)]), "name": .string("n_-1")],
            ["key": .document(["name": .int32(1)]), "name": .string("name_1"), "unique": .bool(true), "partialFilterExpression": .document(["n": .document(["$gt": .int32(1)])])],
        ], on: CollectionNamespace(database: database, collection: "orders"))
        try await run(session, database, ["create": .string("log"), "capped": .bool(true), "size": .int32(65_536), "max": .int32(100)])
        try await insert(TransferTest.numbered(5), into: CollectionNamespace(database: database, collection: "log"), on: session)
        try await run(session, database, ["create": .string("clustered"), "clusteredIndex": .document(["key": .document(["_id": .int32(1)]), "unique": .bool(true)])])
        try await insert(TransferTest.numbered(3), into: CollectionNamespace(database: database, collection: "clustered"), on: session)
        try await run(session, database, ["create": .string("readings"), "timeseries": .document(["timeField": .string("t"), "metaField": .string("m"), "granularity": .string("minutes")])])
        let now = BSONDate(Date()).millisecondsSinceEpoch
        try await insert((1...20).map { ["t": .date(BSONDate(millisecondsSinceEpoch: now - Int64($0) * 60_000)), "m": .document(["sensor": .int32(Int32($0 % 3))]), "v": .double(Double($0))] },
                         into: CollectionNamespace(database: database, collection: "readings"), on: session)
        try await run(session, database, ["create": .string("empty")])
        try await run(session, database, ["create": .string("a/b c%")])
        try await insert([["_id": .int32(1)]], into: CollectionNamespace(database: database, collection: "a/b c%"), on: session)
        try await run(session, database, ["create": .string("big"), "viewOn": .string("orders"), "pipeline": .array([.document(["$match": .document(["n": .document(["$gt": .int32(40)])])])])])
    }

    @Test("A dump of every kind of collection restores into another database as it was: documents, options, indexes and the view")
    func dumpRoundTrip() async throws {
        try await withDatabases(2) { session, databases in
            let (source, restored) = (databases[0], databases[1])
            try await makeSource(source, on: session)
            let folder = try TransferTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let names = try await session.collections(in: source).filter { !$0.isSystem }.map { CollectionNamespace(database: source, collection: $0.name) }
            let exported = try await ExportJob(source: .collections(names), format: .bsonDump, destination: .folder(folder)).run(session: session)
            #expect(exported.issues.isEmpty)
            let dump = try DumpFolder.read(folder)
            #expect(dump.collections.map(\.name) == ["a/b c%", "big", "clustered", "empty", "log", "orders", "readings"])
            let items = dump.collections.map { DumpImportJob.Item(source: $0, target: CollectionNamespace(database: restored, collection: $0.name)) }
            let report = try await DumpImportJob(items: items).run(session: session)
            #expect(report.issues.isEmpty, "\(report.issues)")
            #expect(report.documents == exported.documents)

            let original = Dictionary(uniqueKeysWithValues: try await session.collections(in: source).map { ($0.name, $0) })
            for info in try await session.collections(in: restored) where !info.isSystem {
                let from = CollectionNamespace(database: source, collection: info.name)
                let to = CollectionNamespace(database: restored, collection: info.name)
                #expect(info.kind == original[info.name]?.kind, "\(info.name)")
                #expect(info.options == original[info.name]?.options, "\(info.name)")
                if info.kind == .view { continue }
                #expect(try await indexes(session, to) == indexes(session, from), "\(info.name)")
                if info.kind == .timeseries {
                    #expect(try await session.count(of: to, spec: QuerySpec()) == 20)
                } else {
                    #expect(try await all(session, to) == all(session, from), "\(info.name)")
                }
            }
            #expect(try await session.count(of: CollectionNamespace(database: restored, collection: "big"), spec: QuerySpec()) == 10)
        }
    }

    @Test("A time-series collection dumped as buckets, as MongoDB's tools dump it, restores through its buckets")
    func bucketsRestore() async throws {
        try await withDatabases(2) { session, databases in
            let (source, restored) = (databases[0], databases[1])
            try await makeSource(source, on: session)
            let folder = try TransferTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let database = folder.appendingPathComponent(source, isDirectory: true)
            try FileManager.default.createDirectory(at: database, withIntermediateDirectories: true)
            let reply = try await session.runCommand(["find": .string("system.buckets.readings"), "batchSize": .int32(1000)], on: source)
            let buckets = reply["cursor"]?.documentValue?["firstBatch"]?.arrayValue?.compactMap(\.documentValue) ?? []
            #expect(!buckets.isEmpty)
            try Data(try buckets.flatMap { try $0.bsonBytes() }).write(to: database.appendingPathComponent("system.buckets.readings.bson"))
            let info = try #require(try await session.collections(in: source).first { $0.name == "readings" })
            let metadata = DumpMetadata(options: info.options, indexes: try await session.indexes(of: CollectionNamespace(database: source, collection: "readings")).map(\.document),
                                        collectionName: "readings", type: "timeseries")
            try metadata.json().write(to: database.appendingPathComponent("readings.metadata.json"))
            let dump = try DumpFolder.read(folder)
            #expect(dump.collections.first?.holdsBuckets == true)
            let report = try await DumpImportJob(items: [DumpImportJob.Item(source: dump.collections[0], target: CollectionNamespace(database: restored, collection: "readings"))])
                .run(session: session)
            #expect(report.issues.isEmpty, "\(report.issues)")
            #expect(report.documents == buckets.count)
            let to = CollectionNamespace(database: restored, collection: "readings")
            #expect(try await session.count(of: to, spec: QuerySpec()) == 20)
            #expect(try await session.collections(in: restored).first { $0.name == "readings" }?.kind == .timeseries)
        }
    }

    @Test("A copy brings options and indexes, and documents its validator would refuse: catches a copy refused by the rules its source had")
    func copyWithValidator() async throws {
        try await withDatabases(2) { session, databases in
            let (source, target) = (databases[0], databases[1])
            let orders = CollectionNamespace(database: source, collection: "orders")
            try await insert([["_id": .int32(1), "n": .string("not an int")], ["_id": .int32(2), "n": .int32(2)]], into: orders, on: session)
            try await session.createIndexes([["key": .document(["n": .int32(1)]), "name": .string("n_1")]], on: orders)
            // The rules come after the documents, so the source holds one they'd refuse.
            try await run(session, source, ["collMod": .string("orders"), "validator": .document(["n": .document(["$type": .string("int")])]),
                                            "validationLevel": .string("strict"), "validationAction": .string("error")])
            let copy = CollectionNamespace(database: target, collection: "orders")
            let report = try await CollectionCopy(source: .collection(orders), target: copy).run(from: session, to: session)
            #expect(report.documents == 2 && report.failed == 0 && report.issues.isEmpty)
            #expect(try await all(session, copy) == all(session, orders))
            #expect(try await indexes(session, copy) == indexes(session, orders))
            #expect(try await session.collections(in: target).first?.options == session.collections(in: source).first?.options)

            let pasted = try await CollectionsCopy(sources: [orders], targetDatabase: source, renames: [orders: "orders_copy"]).run(from: session, to: session)
            #expect(pasted.documents == 2 && pasted.issues.isEmpty)
        }
    }

    @Test("A copy onto itself through another name for the server is refused before anything is dropped: catches Replace emptying the source")
    func copyOntoItselfByAnotherName() async throws {
        try await withDatabases(1) { session, databases in
            let orders = CollectionNamespace(database: databases[0], collection: "orders")
            try await insert(TransferTest.numbered(5), into: orders, on: session)
            // The same server, named the other way round from the connection string's.
            let alias = try await Live.connect(uri) { profile in
                guard case .hosts(let hosts) = profile.endpoint else { return }
                profile.endpoint = .hosts(hosts.map { host in
                    HostAddress(host: host.host == "localhost" ? "127.0.0.1" : host.host == "127.0.0.1" ? "localhost" : host.host, port: host.port)
                })
            }
            #expect(!session.mayShareDeployment(with: alias))
            await #expect(throws: TransferError("\(orders) can’t be copied onto itself. Choose another name or database for the copy.")) {
                _ = try await CollectionCopy(source: .collection(orders), target: orders, existing: .replace).run(from: session, to: alias)
            }
            await alias.disconnect()
            #expect(try await session.count(of: orders, spec: QuerySpec()) == 5)
        }
    }

    @Test("A CSV imports with its columns' types, nested fields and dates")
    func csvImport() async throws {
        try await withDatabases(1) { session, databases in
            let namespace = CollectionNamespace(database: databases[0], collection: "people")
            let text = "_id,name,age,score,joined,active,address.city,tags.0,tags.1\n1,Ada,36,9.5,03/01/2024 2:05 PM,TRUE,London,a,b\n2,\"Grace, R.\",85,10,12/09/1906,false,Arlington,x,\n"
            let report = try await ImportJob(input: .text(text), format: .csv, target: namespace).run(session: session)
            #expect(report.documents == 2 && report.issues.isEmpty)
            #expect(try await all(session, namespace) == [
                ["_id": .int32(1), "name": .string("Ada"), "age": .int32(36), "score": .double(9.5), "joined": .date(BSONDate(iso8601: "2024-03-01T14:05:00Z")!),
                 "active": .bool(true), "address": .document(["city": .string("London")]), "tags": .array([.string("a"), .string("b")])],
                ["_id": .int32(2), "name": .string("Grace, R."), "age": .int32(85), "score": .double(10), "joined": .date(BSONDate(iso8601: "1906-12-09")!),
                 "active": .bool(false), "address": .document(["city": .string("Arlington")]), "tags": .array([.string("x")])],
            ])
        }
    }

    @Test("Every BSON type exports as JSON in each flavor and imports back as it was (relaxed text turns a small Int64 into an Int32)")
    func jsonRoundTrip() async throws {
        try await withDatabases(1) { session, databases in
            let source = CollectionNamespace(database: databases[0], collection: "every")
            try await insert([TransferTest.everyType], into: source, on: session)
            for flavor in JSONExportFlavor.allCases {
                for layout in JSONExportLayout.allCases {
                    let folder = try TransferTest.temporaryFolder()
                    defer { try? FileManager.default.removeItem(at: folder) }
                    let file = folder.appendingPathComponent("every.json")
                    _ = try await ExportJob(source: .collection(source), format: .json(JSONExportOptions(flavor: flavor, layout: layout, pretty: layout == .array)), destination: .file(file))
                        .run(session: session)
                    let target = CollectionNamespace(database: databases[0], collection: "\(flavor)_\(layout)")
                    let report = try await ImportJob(input: .file(file), format: .json, target: target).run(session: session)
                    #expect(report.documents == 1 && report.issues.isEmpty, "\(flavor) \(layout): \(report.issues)")
                    let expected = flavor == .relaxed ? TransferTest.relaxedReading(TransferTest.everyType) : TransferTest.everyType
                    #expect(try await all(session, target) == [expected], "\(flavor) \(layout)")
                }
            }
        }
    }

    @Test("A BSON import keeps each document's bytes as they are, even text that isn't valid UTF-8: catches documents changed on the way in")
    func bsonBytesKept() async throws {
        try await withDatabases(1) { session, databases in
            let namespace = CollectionNamespace(database: databases[0], collection: "raw")
            // { _id: 1, s: "ab\xFFc" }: four bytes, one of them not UTF-8.
            var bytes = try (["_id": .int32(1), "s": .string("abxc")] as BSONDocument).bsonBytes()
            let x = try #require(bytes.lastIndex(of: UInt8(ascii: "x")))
            bytes[x] = 0xFF
            let report = try await ImportJob(input: .text(""), format: .bson, target: namespace).run(session: session)
            #expect(report.documents == 0)
            let folder = try TransferTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appendingPathComponent("raw.bson")
            try Data(bytes).write(to: file)
            #expect(try await ImportJob(input: .file(file), format: .bson, target: namespace).run(session: session).documents == 1)
            let reply = try await session.runCommand([
                "aggregate": .string("raw"), "pipeline": .array([.document(["$project": .document(["bytes": .document(["$strLenBytes": .string("$s")])])])]), "cursor": .document([:]),
            ], on: databases[0])
            #expect(reply["cursor"]?.documentValue?["firstBatch"]?.arrayValue?.first?.documentValue?["bytes"] == .int32(4))
        }
    }
}
