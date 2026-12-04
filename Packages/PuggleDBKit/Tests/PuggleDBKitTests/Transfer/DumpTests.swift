import Compression
import Foundation
import Testing
@testable import PuggleDBKit

/// Dump folders: written by exports, read back, and restored, with their metadata, indexes, options and views.
@Suite("Dumps")
struct DumpTests {
    private static let validator: BSONDocument = ["n": .document(["$type": .string("int")])]

    /// A deployment with a collection of every kind: options and indexes, capped, a view, time-series, empty.
    private func source() -> InMemoryMongoServer {
        TransferTest.server([
            SampleDatabase(name: "other", collections: [SampleCollection(name: "users", documents: [["_id": .string("ada"), "admin": .bool(true)]])]),
            SampleDatabase(name: "shop", collections: [
                SampleCollection(
                    name: "orders",
                    options: ["validator": .document(Self.validator), "validationLevel": .string("moderate"), "collation": .document(["locale": .string("fr"), "strength": .int32(2)])],
                    documents: TransferTest.numbered(30) + [TransferTest.everyType],
                    indexes: [
                        ["key": .document(["n": .int32(-1)]), "name": .string("n_-1")],
                        ["key": .document(["name": .int32(1)]), "name": .string("name_1"), "unique": .bool(true), "sparse": .bool(true)],
                    ]
                ),
                SampleCollection(name: "capped", options: ["capped": .bool(true), "size": .int32(8192), "max": .int32(10)], documents: TransferTest.numbered(3)),
                SampleCollection(name: "recent", options: ["viewOn": .string("orders"), "pipeline": .array([.document(["$sort": .document(["n": .int32(-1)])])])]),
                SampleCollection(
                    name: "readings", options: ["timeseries": .document(["timeField": .string("t"), "metaField": .string("m")])],
                    documents: (1...4).map { ["_id": .int32(Int32($0)), "t": .date(BSONDate(millisecondsSinceEpoch: Int64($0) * 60_000)), "m": .int32(Int32($0 % 2)), "v": .double(Double($0))] }
                ),
                SampleCollection(name: "empty"),
                SampleCollection(name: "a/b c%", documents: [["_id": .int32(1)]]),
            ]),
        ])
    }

    private static let namespaces = [
        CollectionNamespace(database: "other", collection: "users"), CollectionNamespace(database: "shop", collection: "recent"),
        CollectionNamespace(database: "shop", collection: "orders"), CollectionNamespace(database: "shop", collection: "capped"),
        CollectionNamespace(database: "shop", collection: "readings"), CollectionNamespace(database: "shop", collection: "empty"),
        CollectionNamespace(database: "shop", collection: "a/b c%"),
    ]

    @Test("A dump of every kind of collection restores into a fresh server as it was: documents, options, indexes and the view: catches a restore that loses a validator or an index")
    func roundTrip() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = source()
        let session = try await TransferTest.session(server)
        let exported = try await ExportJob(source: .collections(Self.namespaces), format: .bsonDump, destination: .folder(folder), batchSize: 7).run(session: session)
        #expect(exported.documents == 1 + 31 + 3 + 4 + 1)
        #expect(exported.parts.count == 7)
        #expect(try TransferTest.fileNames(in: folder) == ["other", "shop"])
        #expect(try TransferTest.fileNames(in: folder.appendingPathComponent("shop")) == [
            "a%2Fb+c%25.bson", "a%2Fb+c%25.metadata.json", "capped.bson", "capped.metadata.json", "empty.bson", "empty.metadata.json", "orders.bson",
            "orders.metadata.json", "readings.bson", "readings.metadata.json", "recent.metadata.json",
        ])

        let dump = try DumpFolder.read(folder)
        #expect(dump.databases == ["other", "shop"])
        #expect(dump.collections.map(\.id.text) == ["other.users", "shop.a/b c%", "shop.capped", "shop.empty", "shop.orders", "shop.readings", "shop.recent"])
        let orders = try #require(dump.collections.first { $0.name == "orders" })
        #expect(orders.metadata?.type == "collection" && orders.metadata?.uuid?.count == 32 && orders.metadata?.collectionName == "orders")
        #expect(orders.metadata?.indexes.map { $0["name"]?.stringValue } == ["_id_", "n_-1", "name_1"])
        #expect(orders.bytes > 0)
        #expect(dump.collections.first { $0.name == "recent" }?.isView == true)
        #expect(dump.collections.first { $0.name == "recent" }?.documentsFile == nil)
        #expect(dump.collections.first { $0.name == "readings" }?.metadata?.type == "timeseries")

        let fresh = TransferTest.server()
        let log = ProgressLog()
        let items = dump.collections.map { DumpImportJob.Item(source: $0, target: CollectionNamespace(database: $0.database, collection: $0.name)) }
        var job = DumpImportJob(items: items, batchSize: 5)
        job.chunkSize = 11
        let report = try await job.run(session: try await TransferTest.session(fresh), progress: log.callback)
        #expect(report.issues.isEmpty, "\(report.issues)")
        #expect(report.documents == exported.documents)
        #expect(report.parts.map(\.name) == ["other.users", "shop.a/b c%", "shop.capped", "shop.empty", "shop.orders", "shop.readings", "shop.recent"])
        #expect(await fresh.snapshot() == server.snapshot())
        #expect(log.last?.bytes == log.last?.expectedBytes)
        #expect(log.last?.expectedBytes == dump.collections.reduce(0) { $0 + $1.bytes })
    }

    @Test("A query's dump holds its results with its collection's metadata")
    func queryDump() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await TransferTest.session(source())
        let orders = CollectionNamespace(database: "shop", collection: "orders")
        let report = try await ExportJob(source: .query(orders, QuerySpec(filter: ["n": .document(["$lte": .int32(2)])])), format: .bsonDump, destination: .folder(folder))
            .run(session: session)
        #expect(report.documents == 2 && report.parts.isEmpty)
        let dump = try DumpFolder.read(folder)
        #expect(dump.collections.map(\.id.text) == ["shop.orders"])
        #expect(dump.collections.first?.metadata?.options["validator"] == .document(Self.validator))
        let viewQuery = try await ExportJob(source: .query(CollectionNamespace(database: "shop", collection: "recent"), QuerySpec(limit: 1)), format: .bsonDump,
                                            destination: .folder(folder)).run(session: session)
        #expect(viewQuery.documents == 1)
        let view = try #require(try DumpFolder.read(folder).collections.first { $0.name == "recent" })
        #expect(view.metadata?.type == "collection" && view.documentsFile != nil)
    }

    @Test("Metadata is written as MongoDB's tools write it, and older metadata reads: catches options written when empty")
    func metadataText() throws {
        let metadata = DumpMetadata(
            options: ["capped": .bool(true), "size": .int32(4096)], indexes: [["v": .int32(2), "key": .document(["_id": .int32(1)]), "name": .string("_id_")]],
            uuid: "0123456789abcdef0123456789abcdef", collectionName: "log", type: "collection"
        )
        let text = String(decoding: metadata.json(), as: UTF8.self)
        #expect(text == #"{"options":{"capped":true,"size":{"$numberInt":"4096"}},"indexes":[{"v":{"$numberInt":"2"},"key":{"_id":{"$numberInt":"1"}},"name":"_id_"}],"uuid":"0123456789abcdef0123456789abcdef","collectionName":"log","type":"collection"}"#)
        #expect(try DumpMetadata(json: metadata.json()) == metadata)
        #expect(String(decoding: DumpMetadata(collectionName: "v", type: "view").json(), as: UTF8.self) == #"{"indexes":[],"collectionName":"v","type":"view"}"#)
        let legacy = try DumpMetadata(json: Data(#"{"options":{},"indexes":[{"v":1,"key":{"_id":1},"name":"_id_","ns":"shop.log"}]}"#.utf8))
        #expect(legacy.indexes.first?["ns"] == .string("shop.log") && legacy.type == nil && legacy.uuid == nil)
        #expect(throws: TransferError.self) { _ = try DumpMetadata(json: Data("{nope".utf8)) }
    }

    @Test("A dump folder is a folder of database folders or one database's folder; system files, notes and empty folders are left out, names unescaped")
    func readingLayouts() throws {
        let root = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let shop = root.appendingPathComponent("shop", isDirectory: true)
        try FileManager.default.createDirectory(at: shop, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("photos", isDirectory: true), withIntermediateDirectories: true)
        func write(_ name: String, _ bytes: [UInt8], in folder: URL? = nil) throws {
            try Data(bytes).write(to: (folder ?? shop).appendingPathComponent(name))
        }
        let document = try (["_id": .int32(1)] as BSONDocument).bsonBytes()
        try write("prelude.json", Array("{}".utf8), in: root)
        try write("oplog.bson", document, in: root)
        try write("a%2Fb+c.bson", document)
        try write("a%2Fb+c.metadata.json", Array(DumpMetadata(collectionName: "a/b c", type: "collection").json()))
        try write("plain.bson", document + document)
        try write("recent.metadata.json", Array(DumpMetadata(options: ["viewOn": .string("plain"), "pipeline": .array([])], collectionName: "recent", type: "view").json()))
        try write("system.users.bson", document)
        try write("notes.txt", Array("hello".utf8))
        try write(".DS_Store", [0])
        try write("readings.metadata.json", Array(DumpMetadata(options: ["timeseries": .document(["timeField": .string("t")])], type: "timeseries").json()))
        try write("system.buckets.readings.bson", document)
        let legacyViews = try (["_id": .string("shop.old"), "viewOn": .string("plain"), "pipeline": .array([])] as BSONDocument).bsonBytes()
            + (["_id": .string("shop.recent"), "viewOn": .string("other"), "pipeline": .array([])] as BSONDocument).bsonBytes()
        try write("system.views.bson", legacyViews)

        for folder in [root, shop] {
            let dump = try DumpFolder.read(folder)
            #expect(dump.url == folder)
            #expect(dump.collections.map(\.name) == ["a/b c", "old", "plain", "readings", "recent"])
            #expect(dump.collections.allSatisfy { $0.database == "shop" })
            let byName = Dictionary(uniqueKeysWithValues: dump.collections.map { ($0.name, $0) })
            #expect(byName["plain"]?.bytes == Int64(document.count * 2) && byName["plain"]?.metadata == nil)
            #expect(byName["recent"]?.isView == true && byName["recent"]?.metadata?.options["viewOn"] == .string("plain"))
            #expect(byName["old"]?.isView == true && byName["old"]?.metadata?.options["viewOn"] == .string("plain"))
            #expect(byName["readings"]?.holdsBuckets == true && byName["readings"]?.documentsFile?.lastPathComponent == "system.buckets.readings.bson")
            #expect(byName["a/b c"]?.holdsBuckets == false)
        }
        #expect(throws: TransferError("“photos” doesn’t hold a dump: there are no .bson or .metadata.json files in it or in the folders inside it.")) {
            _ = try DumpFolder.read(root.appendingPathComponent("photos"))
        }
        try write("broken.metadata.json", Array("{\"options\":".utf8))
        #expect(throws: TransferError.self) { _ = try DumpFolder.read(shop) }
    }

    @Test("A compressed dump reads and restores like a plain one; a damaged or joined one is an error: catches a gzip file read past its checksum")
    func compressedDumps() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let shop = folder.appendingPathComponent("shop", isDirectory: true)
        try FileManager.default.createDirectory(at: shop, withIntermediateDirectories: true)
        let documents = TransferTest.numbered(500)
        let bson = try documents.flatMap { try $0.bsonBytes() }
        try Data(Self.gzip(bson)).write(to: shop.appendingPathComponent("orders.bson.gz"))
        let metadata = DumpMetadata(indexes: [["v": .int32(2), "key": .document(["n": .int32(1)]), "name": .string("n_1")]], collectionName: "orders", type: "collection")
        try Data(Self.gzip(Array(metadata.json()))).write(to: shop.appendingPathComponent("orders.metadata.json.gz"))
        try Data(Self.gzip([])).write(to: shop.appendingPathComponent("empty.bson.gz"))

        let dump = try DumpFolder.read(folder)
        #expect(dump.collections.map(\.name) == ["empty", "orders"])
        #expect(dump.collections.last?.metadata == metadata)
        let server = TransferTest.server()
        let session = try await TransferTest.session(server)
        var job = DumpImportJob(items: dump.collections.map { DumpImportJob.Item(source: $0, target: CollectionNamespace(database: "restored", collection: $0.name)) })
        job.chunkSize = 13
        let report = try await job.run(session: session)
        #expect(report.documents == 500 && report.issues.isEmpty)
        #expect(try await TransferTest.documents(session, CollectionNamespace(database: "restored", collection: "orders")) == documents)
        #expect(try await session.indexes(of: CollectionNamespace(database: "restored", collection: "orders")).map(\.name) == ["_id_", "n_1"])
        #expect(try await session.collections(in: "restored").map(\.name) == ["empty", "orders"])

        var damaged = Self.gzip(bson)
        damaged[damaged.count - 6] ^= 0xFF
        try Data(damaged).write(to: shop.appendingPathComponent("orders.bson.gz"))
        let broken = try DumpFolder.read(folder)
        await #expect(throws: TransferError("“orders.bson.gz” is damaged: its checksum doesn’t match its contents.")) {
            _ = try await DumpImportJob(items: [DumpImportJob.Item(source: broken.collections[1], target: CollectionNamespace(database: "again", collection: "orders"))])
                .run(session: session)
        }
        try Data(Array(Self.gzip(bson).dropLast(20))).write(to: shop.appendingPathComponent("orders.bson.gz"))
        await #expect(throws: TransferError.self) {
            _ = try await DumpImportJob(items: [DumpImportJob.Item(source: broken.collections[1], target: CollectionNamespace(database: "again2", collection: "orders"))])
                .run(session: session)
        }
        // Gzip files joined end to end are refused rather than read in part.
        let half = bson.count / 2
        try Data(Self.gzip(Array(bson[..<half])) + Self.gzip(Array(bson[half...]))).write(to: shop.appendingPathComponent("orders.bson.gz"))
        var joined = DumpImportJob(items: [DumpImportJob.Item(source: broken.collections[1], target: CollectionNamespace(database: "again3", collection: "orders"))])
        joined.chunkSize = 13
        await #expect(throws: TransferError("“orders.bson.gz” is damaged: it holds several compressed parts, which PuggleDB can’t read.")) {
            _ = try await joined.run(session: session)
        }
    }

    /// A gzip member of `bytes`, as RFC 1952 frames DEFLATE data.
    static func gzip(_ bytes: [UInt8]) -> [UInt8] {
        let capacity = bytes.count + 1024
        var deflated = [UInt8](repeating: 0, count: capacity)
        let size = bytes.isEmpty ? 0 : compression_encode_buffer(&deflated, capacity, bytes, bytes.count, nil, COMPRESSION_ZLIB)
        let body = bytes.isEmpty ? [0x03, 0x00] : Array(deflated.prefix(size))
        var checksum = CRC32()
        checksum.update(bytes)
        func littleEndian(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        return [0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 0xFF] + body + littleEndian(checksum.value) + littleEndian(UInt32(bytes.count))
    }

    // MARK: Restoring

    /// A dump of `shop.orders` (_id 1…3, a unique index on email, the validator) and a view `shop.big` on it, in a
    /// fresh folder.
    private func smallDump() async throws -> (DumpFolder, URL) {
        let folder = try TransferTest.temporaryFolder()
        let server = TransferTest.server("shop", [
            SampleCollection(name: "orders", options: ["validator": .document(Self.validator)],
                             documents: (1...3).map { ["_id": .int32(Int32($0)), "n": .int32(Int32($0)), "email": .string("e\($0)")] },
                             indexes: [["key": .document(["email": .int32(1)]), "name": .string("email_1"), "unique": .bool(true)]]),
            SampleCollection(name: "big", options: ["viewOn": .string("orders"), "pipeline": .array([.document(["$match": .document(["n": .document(["$gt": .int32(1)])])])])]),
        ])
        let session = try await TransferTest.session(server)
        _ = try await ExportJob(source: .collections([CollectionNamespace(database: "shop", collection: "big"), CollectionNamespace(database: "shop", collection: "orders")]),
                                format: .bsonDump, destination: .folder(folder)).run(session: session)
        return (try DumpFolder.read(folder), folder)
    }

    private func items(_ dump: DumpFolder, database: String = "shop", renaming: [String: String] = [:]) -> [DumpImportJob.Item] {
        dump.collections.map { DumpImportJob.Item(source: $0, target: CollectionNamespace(database: database, collection: renaming[$0.name] ?? $0.name)) }
    }

    @Test("Restoring into what's there: insert skips existing _ids, upsert replaces them, drop first starts over: catches a restore that duplicates")
    func modes() async throws {
        let (dump, folder) = try await smallDump()
        defer { try? FileManager.default.removeItem(at: folder) }
        let orders = CollectionNamespace(database: "shop", collection: "orders")
        for mode in InsertionMode.allCases {
            let server = TransferTest.server("shop", [SampleCollection(name: "orders", documents: [
                ["_id": .int32(1), "old": .bool(true), "email": .string("x1")], ["_id": .int32(9), "email": .string("x9")],
            ])])
            let session = try await TransferTest.session(server)
            let report = try await DumpImportJob(items: items(dump), mode: mode).run(session: session)
            let stored = try await TransferTest.documents(session, orders)
            switch mode {
            case .insert:
                #expect(report.documents == 2 && report.skipped == 1)
                #expect(stored.map { $0["_id"] } == [.int32(1), .int32(2), .int32(3), .int32(9)] && stored.first?["old"] == .bool(true))
            case .upsert:
                #expect(report.documents == 3 && report.skipped == 0)
                #expect(stored.map { $0["_id"] } == [.int32(1), .int32(2), .int32(3), .int32(9)] && stored.first?["old"] == nil)
            case .dropFirst:
                #expect(report.documents == 3)
                #expect(stored.map { $0["_id"] } == [.int32(1), .int32(2), .int32(3)])
                #expect(try await session.collections(in: "shop").first { $0.name == "orders" }?.options["validator"] == .document(Self.validator))
            }
            #expect(report.parts.map(\.name) == ["shop.orders", "shop.big"])
            #expect(try await session.indexes(of: orders).map(\.name) == ["_id_", "email_1"])
        }
    }

    @Test("Without options and indexes, collections come back plain; views come back either way")
    func withoutOptionsOrIndexes() async throws {
        let (dump, folder) = try await smallDump()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await TransferTest.session(TransferTest.server())
        let report = try await DumpImportJob(items: items(dump), restoresIndexes: false, restoresOptions: false).run(session: session)
        #expect(report.documents == 3)
        let listed = try await session.collections(in: "shop")
        #expect(listed.first { $0.name == "orders" }?.options == [:])
        #expect(listed.first { $0.name == "big" }?.kind == .view)
        #expect(try await session.indexes(of: CollectionNamespace(database: "shop", collection: "orders")).map(\.name) == ["_id_"])
    }

    @Test("Documents skip the validator only when the restore made the collection with it: catches restored documents refused by their own rules")
    func validationBypass() async throws {
        let (dump, folder) = try await smallDump()
        defer { try? FileManager.default.removeItem(at: folder) }
        let fresh = RecordingHandler(server: TransferTest.server())
        _ = try await DumpImportJob(items: items(dump)).run(session: try await TransferTest.session(fresh))
        #expect(fresh.sent("insert").allSatisfy { $0["bypassDocumentValidation"] == .bool(true) })
        #expect(!fresh.sent("insert").isEmpty)

        let existing = RecordingHandler(server: TransferTest.server("shop", [SampleCollection(name: "orders", options: ["validator": .document(Self.validator)])]))
        _ = try await DumpImportJob(items: items(dump)).run(session: try await TransferTest.session(existing))
        #expect(existing.sent("insert").allSatisfy { $0["bypassDocumentValidation"] == nil })

        let plain = RecordingHandler(server: TransferTest.server())
        _ = try await DumpImportJob(items: items(dump), restoresOptions: false).run(session: try await TransferTest.session(plain))
        #expect(plain.sent("insert").allSatisfy { $0["bypassDocumentValidation"] == nil })
    }

    @Test("A user who may not bypass validation still restores, checked against the rules, with an issue saying so")
    func bypassRefused() async throws {
        let (dump, folder) = try await smallDump()
        defer { try? FileManager.default.removeItem(at: folder) }
        let handler = InterceptingHandler(server: TransferTest.server()) { command in
            guard command.keys.first == "insert", command["bypassDocumentValidation"] == .bool(true) else { return nil }
            return ["ok": .double(0), "errmsg": .string("not authorized on shop to execute command { insert: \"orders\" }"), "code": .int32(13), "codeName": .string("Unauthorized")]
        }
        let report = try await DumpImportJob(items: items(dump)).run(session: try await TransferTest.session(handler))
        #expect(report.documents == 3)
        #expect(report.issues == [TransferIssue(location: "shop.orders", message: "This user may not skip the collection’s validation rules, so its documents were checked against them.")])
    }

    @Test("Each index that fails is an issue and the others are made; an option the server doesn't know is left out: catches one bad index ending a restore")
    func indexAndOptionFailures() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let shop = folder.appendingPathComponent("shop", isDirectory: true)
        try FileManager.default.createDirectory(at: shop, withIntermediateDirectories: true)
        try Data(try (["_id": .int32(1)] as BSONDocument).bsonBytes()).write(to: shop.appendingPathComponent("orders.bson"))
        let metadata = DumpMetadata(options: ["weird": .bool(true), "uuid": .string("x")], indexes: [
            ["v": .int32(2), "key": .document(["_id": .int32(1)]), "name": .string("_id_"), "ns": .string("shop.orders")],
            ["v": .int32(2), "key": .document(["a": .string("nonsense")]), "name": .string("bad")],
            ["v": .int32(1), "key": .document(["b": .int32(1)]), "name": .string("good"), "ns": .string("shop.orders")],
        ], collectionName: "orders", type: "collection")
        try metadata.json().write(to: shop.appendingPathComponent("orders.metadata.json"))
        let handler = InterceptingHandler(server: TransferTest.server()) { command in
            guard command.keys.first == "create", command["weird"] != nil else { return nil }
            return ["ok": .double(0), "errmsg": .string("BSON field 'create.weird' is an unknown field."), "code": .int32(40415), "codeName": .string("Location40415")]
        }
        let session = try await TransferTest.session(handler)
        let report = try await DumpImportJob(items: [DumpImportJob.Item(source: try DumpFolder.read(folder).collections[0], target: CollectionNamespace(database: "shop", collection: "orders"))])
            .run(session: session)
        #expect(report.documents == 1)
        #expect(report.issues.map(\.message) == [
            "The server doesn’t know the option “weird”, so the collection was made without it.",
            "The index “bad” wasn’t made: Error in specification { key: { a: \"nonsense\" }, name: \"bad\" } :: caused by :: Unknown index plugin 'nonsense' (code 67, CannotCreateIndex)",
        ])
        let indexes = try await session.indexes(of: CollectionNamespace(database: "shop", collection: "orders"))
        #expect(indexes.map(\.name) == ["_id_", "good"])
        #expect(indexes.last?.document["ns"] == nil && indexes.last?.document["v"] == .int32(2))
    }

    @Test("Views come after collections and follow a collection restored under another name; one already there is replaced only by drop first")
    func views() async throws {
        let (dump, folder) = try await smallDump()
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = TransferTest.server()
        let session = try await TransferTest.session(server)
        let renamed = try await DumpImportJob(items: items(dump, database: "copy", renaming: ["orders": "orders2"])).run(session: session)
        #expect(renamed.parts.map(\.name) == ["copy.orders2", "copy.big"])
        let view = try #require(try await session.collections(in: "copy").first { $0.name == "big" })
        #expect(view.kind == .view && view.options["viewOn"] == .string("orders2"))
        #expect(try await session.count(of: CollectionNamespace(database: "copy", collection: "big"), spec: QuerySpec()) == 2)

        let again = try await DumpImportJob(items: items(dump, database: "copy", renaming: ["orders": "orders2"])).run(session: session)
        #expect(again.issues.isEmpty)
        let other = try await DumpImportJob(items: items(dump, database: "copy")).run(session: session)
        #expect(other.issues == [TransferIssue(location: "copy.big", message: "Something by this name is already there, so the view wasn’t restored.")])
        let replaced = try await DumpImportJob(items: items(dump, database: "copy"), mode: .dropFirst).run(session: session)
        #expect(replaced.issues.isEmpty)
        #expect(try await session.collections(in: "copy").first { $0.name == "big" }?.options["viewOn"] == .string("orders"))
    }

    @Test("Stopping at the first error ends the restore there; a stop ends it between batches, before the indexes: catches later collections restored after a failure")
    func stopping() async throws {
        let (dump, folder) = try await smallDump()
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = TransferTest.server("shop", [SampleCollection(name: "orders", documents: [["_id": .int32(7), "email": .string("e2")]],
                                                                    indexes: [["key": .document(["email": .int32(1)]), "name": .string("email_1"), "unique": .bool(true)]])])
        let session = try await TransferTest.session(server)
        let failing = try await DumpImportJob(items: items(dump), stopsAtFirstError: true).run(session: session)
        #expect(failing.documents == 1 && failing.failed == 1)
        #expect(failing.issues.first?.location == "orders.bson, document 2")
        #expect(failing.parts.map(\.name) == ["shop.orders"])
        #expect(try await session.collections(in: "shop").map(\.name) == ["orders"])

        let stop = TransferStopSignal()
        let stopping = InterceptingHandler(server: TransferTest.server()) { command in
            if command.keys.first == "insert" { stop.stop() }
            return nil
        }
        let stoppingSession = try await TransferTest.session(stopping)
        let stopped = try await DumpImportJob(items: items(dump), batchSize: 1).run(session: stoppingSession, stop: stop)
        #expect(stopped.wasStopped && stopped.documents == 1)
        #expect(try await stoppingSession.indexes(of: CollectionNamespace(database: "shop", collection: "orders")).map(\.name) == ["_id_"])
        #expect(try await stoppingSession.collections(in: "shop").map(\.name) == ["orders"])
    }

    @Test("A view where a collection is restored is an issue, and the restore goes on")
    func restoringOntoAView() async throws {
        let (dump, folder) = try await smallDump()
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = TransferTest.server("shop", [SampleCollection(name: "orders", options: ["viewOn": .string("x"), "pipeline": .array([])])])
        let report = try await DumpImportJob(items: items(dump)).run(session: try await TransferTest.session(server))
        #expect(report.documents == 0)
        #expect(report.issues == [TransferIssue(location: "shop.orders", message: "This is a view, so the dump’s documents can’t be restored into it.")])
        #expect(report.parts.map(\.name) == ["shop.orders", "shop.big"])
    }

    @Test("Two collections restored as one are refused, and a documents file that can't be read drops nothing: catches Drop First emptying a collection for a bad file")
    func refusedRestores() async throws {
        let (dump, folder) = try await smallDump()
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = TransferTest.server("shop", [SampleCollection(name: "orders", documents: TransferTest.numbered(4))])
        let session = try await TransferTest.session(server)
        let orders = try #require(dump.collections.first { $0.name == "orders" })
        let twice = [orders, orders].map { DumpImportJob.Item(source: $0, target: CollectionNamespace(database: "shop", collection: "orders")) }
        await #expect(throws: TransferError("Two collections would be restored as shop.orders. Give one of them another name.")) {
            _ = try await DumpImportJob(items: twice, mode: .dropFirst).run(session: session)
        }
        let fake = folder.appendingPathComponent("shop/fake.bson.gz")
        try Data("not gzip at all".utf8).write(to: fake)
        var broken = orders
        broken.documentsFile = fake
        await #expect(throws: TransferError("“fake.bson.gz” isn’t a gzip file.")) {
            _ = try await DumpImportJob(items: [DumpImportJob.Item(source: broken, target: CollectionNamespace(database: "shop", collection: "orders"))], mode: .dropFirst)
                .run(session: session)
        }
        #expect(try await session.count(of: CollectionNamespace(database: "shop", collection: "orders"), spec: QuerySpec()) == 4)
    }

    @Test("A compressed documents file reached through a symbolic link reads by the file's own size")
    func symbolicLinks() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let shop = folder.appendingPathComponent("shop", isDirectory: true)
        try FileManager.default.createDirectory(at: shop, withIntermediateDirectories: true)
        let original = folder.appendingPathComponent("elsewhere.gz")
        try Data(Self.gzip(try TransferTest.numbered(50).flatMap { try $0.bsonBytes() })).write(to: original)
        try FileManager.default.createSymbolicLink(at: shop.appendingPathComponent("orders.bson.gz"), withDestinationURL: original)
        let dump = try DumpFolder.read(folder)
        let report = try await DumpImportJob(items: [DumpImportJob.Item(source: dump.collections[0], target: CollectionNamespace(database: "shop", collection: "orders"))])
            .run(session: try await TransferTest.session(TransferTest.server()))
        #expect(report.documents == 50)
    }

    @Test("A read-only connection refuses a restore before anything is made")
    func readOnly() async throws {
        let (dump, folder) = try await smallDump()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await TransferTest.session(TransferTest.server(), readOnly: true)
        await #expect(throws: DatabaseError.readOnly) { _ = try await DumpImportJob(items: items(dump)).run(session: session) }
    }
}
