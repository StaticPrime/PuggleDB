import Foundation
import Testing
@testable import PuggleDBKit

/// Imports against the in-memory server: each insertion mode, duplicates and documents that don't read, stopping at
/// the first error, BSON and CSV files, and finding a file's format.
@Suite("Import jobs")
struct ImportJobTests {
    private static let target = CollectionNamespace(database: "shop", collection: "orders")

    /// A server whose `shop.orders` holds `_id` 1 and 2, and a unique index on `email`.
    private func shop() -> InMemoryMongoServer {
        TransferTest.server("shop", [SampleCollection(
            name: "orders",
            documents: [["_id": .int32(1), "v": .string("old")], ["_id": .int32(2), "v": .string("old"), "email": .string("a@x")]],
            indexes: [["key": .document(["email": .int32(1)]), "name": .string("email_1"), "unique": .bool(true), "sparse": .bool(true)]]
        )])
    }

    private let lines = """
    {"_id": 1, "v": "new"}
    {"_id": 3, "v": "new"}
    {"_id": 4, "v": "new", "email": "a@x"}
    {"_id": 5, "v": nope}
    {"v": "no id"}
    {"_id": 6, "v": "new"}
    """

    @Test("Inserting skips documents whose _id is there and fails the rest that the server or the reader refuses, each with where it was: catches a duplicate counted as a failure")
    func inserting() async throws {
        let session = try await TransferTest.session(shop())
        let report = try await ImportJob(input: .text(lines), format: .json, target: Self.target, batchSize: 2).run(session: session)
        #expect(report.documents == 3)
        #expect(report.skipped == 1)
        #expect(report.failed == 2)
        #expect(report.issues.map(\.location) == ["line 3", "line 4"])
        #expect(report.issues[0].message.contains("E11000 duplicate key error") && report.issues[0].message.contains("email_1"))
        let stored = try await TransferTest.documents(session, Self.target, sort: ["_id": .int32(1)])
        #expect(stored.compactMap { $0["_id"]?.exactInteger } == [1, 2, 3, 6])
        #expect(stored.first?["v"] == .string("old"))
        #expect(stored.count(where: { $0["v"] == .string("no id") }) == 1)
    }

    @Test("Upserting replaces the documents with the same _id and inserts the rest, those without an _id too: catches an upsert that merges fields")
    func upserting() async throws {
        let session = try await TransferTest.session(shop())
        let text = "{\"_id\": 1, \"w\": \"new\"}\n{\"_id\": {\"k\": 1, \"$x\": 2}, \"w\": \"doc id\"}\n{\"w\": \"no id\"}\n{\"_id\": 2, \"w\": \"new\"}\n"
        let report = try await ImportJob(input: .text(text), format: .json, target: Self.target, mode: .upsert).run(session: session)
        #expect(report.documents == 4 && report.failed == 0 && report.skipped == 0)
        let stored = try await TransferTest.documents(session, Self.target, sort: ["w": .int32(1)])
        #expect(stored.contains(["_id": .int32(1), "w": .string("new")]))
        #expect(stored.contains(["_id": .int32(2), "w": .string("new")]))
        #expect(stored.contains(["_id": .document(["k": .int32(1), "$x": .int32(2)]), "w": .string("doc id")]))
        #expect(stored.count == 4)
    }

    @Test("Drop first drops the collection, its indexes too, then inserts: catches documents kept from before")
    func droppingFirst() async throws {
        let session = try await TransferTest.session(shop())
        let report = try await ImportJob(input: .text(lines), format: .json, target: Self.target, mode: .dropFirst).run(session: session)
        #expect(report.documents == 5 && report.skipped == 0 && report.failed == 1)
        #expect(try await session.indexes(of: Self.target).map(\.name) == ["_id_"])
        #expect(try await session.count(of: Self.target, spec: QuerySpec()) == 5)
    }

    @Test("Stopping at the first error writes what came before it and ends with it; a skipped duplicate doesn't stop it: catches documents after the failure written")
    func stoppingAtTheFirstError() async throws {
        let session = try await TransferTest.session(shop())
        let report = try await ImportJob(input: .text(lines), format: .json, target: Self.target, stopsAtFirstError: true, batchSize: 10).run(session: session)
        #expect(report.documents == 1)
        #expect(report.skipped == 1)
        #expect(report.failed == 1)
        #expect(report.issues.map(\.location) == ["line 3"])
        #expect(!report.wasStopped)
        #expect(try await TransferTest.documents(session, Self.target).compactMap { $0["_id"]?.exactInteger } == [1, 2, 3])

        let parseFirst = try await ImportJob(input: .text("{\"_id\": 7}\n{bad\n{\"_id\": 8}\n"), format: .json, target: Self.target, stopsAtFirstError: true)
            .run(session: session)
        #expect(parseFirst.documents == 1 && parseFirst.failed == 1)
        #expect(try await session.count(of: Self.target, spec: QuerySpec(filter: ["_id": .int32(8)])) == 0)
        #expect(try await session.count(of: Self.target, spec: QuerySpec(filter: ["_id": .int32(7)])) == 1)
    }

    @Test("Stopping at the first error looks up the batch's _ids once instead of sending it again after each duplicate, and counts duplicates only up to the failure")
    func orderedDuplicates() async throws {
        let recorder = RecordingHandler(server: TransferTest.server("shop", [SampleCollection(name: "orders", documents: TransferTest.numbered(50))]))
        let session = try await TransferTest.session(recorder)
        let text = TransferTest.numbered(60).map { ExtendedJSON.canonicalString($0) }.joined(separator: "\n")
        let report = try await ImportJob(input: .text(text), format: .json, target: Self.target, stopsAtFirstError: true, batchSize: 100).run(session: session)
        #expect(report.documents == 10 && report.skipped == 50 && report.failed == 0)
        #expect(recorder.sent("insert").count == 1)

        let failing = try await TransferTest.session(shop())
        let mixed = "{\"_id\": 1}\n{\"_id\": 3}\n{\"_id\": 4, \"email\": \"a@x\"}\n{\"_id\": 2}\n{\"_id\": 5}\n"
        let stopped = try await ImportJob(input: .text(mixed), format: .json, target: Self.target, stopsAtFirstError: true).run(session: failing)
        #expect(stopped.documents == 1 && stopped.skipped == 1 && stopped.failed == 1)
        #expect(stopped.issues.map(\.location) == ["line 3"])
    }

    @Test("A file imports a few bytes at a time, with progress in bytes of the file: catches documents lost at chunk boundaries")
    func files() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("orders.json")
        let documents = TransferTest.numbered(300)
        try Data(ExportPreview.text(for: documents, format: .json(JSONExportOptions(flavor: .canonical, layout: .array, pretty: true))).utf8).write(to: file)
        let session = try await TransferTest.session(TransferTest.server())
        let log = ProgressLog()
        var job = ImportJob(input: .file(file), format: .json, target: Self.target, batchSize: 64)
        job.chunkSize = 7
        let report = try await job.run(session: session, progress: log.callback)
        #expect(report.documents == 300 && report.failed == 0)
        #expect(try await TransferTest.documents(session, Self.target) == documents)
        let size = try #require(try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber).int64Value
        #expect(log.last?.bytes == size && log.last?.expectedBytes == size)
        #expect(log.last?.documents == 300)
        #expect(log.last?.fraction == 1)
    }

    @Test("A BSON file imports its documents; a damaged one and a torn tail are issues by document number: catches a torn file imported partly without a word")
    func bsonFiles() async throws {
        var bytes: [UInt8] = []
        for document in TransferTest.numbered(3) { bytes += try document.bsonBytes() }
        bytes += [12, 0, 0, 0, 0x7E, 0x61, 0, 0, 0, 0, 0, 0]
        bytes += try TransferTest.everyType.bsonBytes()
        bytes += Array(try (["_id": .int32(9)] as BSONDocument).bsonBytes().prefix(7))
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("orders.bson")
        try Data(bytes).write(to: file)
        let session = try await TransferTest.session(TransferTest.server())
        var job = ImportJob(input: .file(file), format: .bson, target: Self.target)
        job.chunkSize = 5
        let report = try await job.run(session: session)
        #expect(report.documents == 4)
        #expect(report.failed == 2)
        #expect(report.issues.map(\.location) == ["document 4", "document 6"])
        #expect(report.issues[0].message.hasPrefix("This document doesn’t read:"))
        #expect(report.issues[1].message == "The file ends partway through this document: 7 of its 14 bytes are there.")
        let stored = try await TransferTest.documents(session, Self.target, sort: ["n": .int32(1)])
        #expect(stored.contains(TransferTest.everyType))

        let preview = try ImportPreview.read(.file(file), format: .bson, limit: 10)
        #expect(preview.documents.count == 4 && preview.issues.count == 2 && preview.summary == "BSON")
    }

    @Test("A CSV import finds its columns' types, nests dotted names, and fails rows that don't fit: catches a CSV imported as strings")
    func csv() async throws {
        let text = "_id,name,price,address.city,tags.0,tags.1\n1,Ada,9.5,Paris,a,b\n2,Grace,abc,,,\n\n,,,,,\n3,Edsger,10,Austin,x,\n"
        let session = try await TransferTest.session(TransferTest.server())
        let options = CSVImportOptions(columns: [CSVColumn(index: 2, name: "price", type: .double)])
        var job = ImportJob(input: .text(text), format: .csv, csv: options, target: Self.target, batchSize: 2)
        job.chunkSize = 4
        let report = try await job.run(session: session)
        #expect(report.documents == 2)
        #expect(report.skipped == 1)
        #expect(report.failed == 1)
        #expect(report.issues == [TransferIssue(location: "row 3", message: "“abc” in price isn’t a Double.")])
        #expect(try await TransferTest.documents(session, Self.target) == [
            ["_id": .int32(1), "name": .string("Ada"), "price": .double(9.5), "address": .document(["city": .string("Paris")]), "tags": .array([.string("a"), .string("b")])],
            ["_id": .int32(3), "name": .string("Edsger"), "price": .double(10), "address": .document(["city": .string("Austin")]), "tags": .array([.string("x")])],
        ])
    }

    @Test("The columns the person chose are the ones imported: excluded columns are left out and types kept")
    func csvChosenColumns() async throws {
        let session = try await TransferTest.session(TransferTest.server())
        let options = CSVImportOptions(delimiter: ";", columns: [
            CSVColumn(index: 0, name: "code", type: .string), CSVColumn(index: 1, name: "secret", isIncluded: false), CSVColumn(index: 2, name: "when", type: .date(.dayMonthYear)),
        ])
        let report = try await ImportJob(input: .text("a;b;c\n007;x;31/01/2024\n"), format: .csv, csv: options, target: Self.target).run(session: session)
        #expect(report.documents == 1)
        let stored = try #require(try await TransferTest.documents(session, Self.target).first)
        #expect(stored["code"] == .string("007") && stored["secret"] == nil && stored["when"] == .date(BSONDate(iso8601: "2024-01-31")!))
    }

    @Test("A stopped import ends between batches with what it wrote: catches a stop that waits for the end of the file")
    func stopping() async throws {
        let stop = TransferStopSignal()
        let handler = InterceptingHandler(server: TransferTest.server()) { command in
            if command.keys.first == "insert" { stop.stop() }
            return nil
        }
        let session = try await TransferTest.session(handler)
        let text = TransferTest.numbered(100).map { ExtendedJSON.canonicalString($0) }.joined(separator: "\n")
        let report = try await ImportJob(input: .text(text), format: .json, target: Self.target, batchSize: 10).run(session: session, stop: stop)
        #expect(report.wasStopped)
        #expect(report.documents == 10)
        #expect(try await session.count(of: Self.target, spec: QuerySpec()) == 10)
    }

    @Test("A view can't take documents, nor a time-series collection replacements; both are refused before anything is written")
    func unwritableTargets() async throws {
        let server = TransferTest.server("shop", [
            SampleCollection(name: "readings", options: ["timeseries": .document(["timeField": .string("t")])]),
            SampleCollection(name: "recent", options: ["viewOn": .string("readings"), "pipeline": .array([])]),
        ])
        let recorder = RecordingHandler(server: server)
        let session = try await TransferTest.session(recorder)
        let text = "{\"t\": {\"$date\": \"2024-03-01T00:00:00Z\"}}"
        await #expect(throws: TransferError("“recent” is a view, so documents can’t be imported into it. Choose a collection, or Drop First to replace the view.")) {
            _ = try await ImportJob(input: .text(text), format: .json, target: CollectionNamespace(database: "shop", collection: "recent")).run(session: session)
        }
        await #expect(throws: TransferError("“readings” is a time-series collection, where documents can’t be replaced one at a time. Import with Insert or Drop First instead.")) {
            _ = try await ImportJob(input: .text(text), format: .json, target: CollectionNamespace(database: "shop", collection: "readings"), mode: .upsert).run(session: session)
        }
        #expect(recorder.sent("insert").isEmpty && recorder.sent("update").isEmpty)
        let inserted = try await ImportJob(input: .text(text), format: .json, target: CollectionNamespace(database: "shop", collection: "readings")).run(session: session)
        #expect(inserted.documents == 1)
    }

    @Test("A read-only connection refuses an import before reading or writing anything")
    func readOnly() async throws {
        let session = try await TransferTest.session(shop(), readOnly: true)
        await #expect(throws: DatabaseError.readOnly) {
            _ = try await ImportJob(input: .file(URL(fileURLWithPath: "/nonexistent/file.json")), format: .json, target: Self.target).run(session: session)
        }
    }

    @Test("A file that can't be read fails before the target is dropped: catches drop first losing the collection over a typo")
    func unreadableFile() async throws {
        let session = try await TransferTest.session(shop())
        await #expect(throws: (any Error).self) {
            _ = try await ImportJob(input: .file(URL(fileURLWithPath: "/nonexistent/file.json")), format: .json, target: Self.target, mode: .dropFirst).run(session: session)
        }
        #expect(try await session.count(of: Self.target, spec: QuerySpec()) == 2)
    }

    @Test("A file's format comes from its extension, or else its first bytes")
    func detection() throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        func file(_ name: String, _ bytes: [UInt8]) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try Data(bytes).write(to: url)
            return url
        }
        let bson = try (["_id": .int32(1)] as BSONDocument).bsonBytes()
        #expect(ImportFormat.detect(try file("a.JSON", [])) == .json)
        #expect(ImportFormat.detect(try file("a.ndjson", [])) == .json)
        #expect(ImportFormat.detect(try file("a.jsonl", [])) == .json)
        #expect(ImportFormat.detect(try file("a.csv", [])) == .csv)
        #expect(ImportFormat.detect(try file("a.tsv", [])) == .csv)
        #expect(ImportFormat.detect(try file("a.bson", [])) == .bson)
        #expect(ImportFormat.detect(try file("export", Array("\u{FEFF}\n  [{\"a\": 1}]".utf8))) == .json)
        #expect(ImportFormat.detect(try file("export2", Array("{ a: 1 }".utf8))) == .json)
        #expect(ImportFormat.detect(try file("dump", bson + bson)) == .bson)
        #expect(ImportFormat.detect(try file("table", Array("name;age\nAda;36\n".utf8))) == .csv)
        #expect(ImportFormat.detect(try file("notes.txt", Array("just words\n".utf8))) == .csv)
        #expect(ImportFormat.detect(try file("notes.txt2", Array("{\"a\": 1}".utf8))) == .json)
        #expect(ImportFormat.detect(try file("mystery", Array("just words\n".utf8))) == nil)
        #expect(ImportFormat.detect(try file("empty", [])) == nil)
        #expect(ImportFormat.detect(folder.appendingPathComponent("missing")) == nil)
    }
}
