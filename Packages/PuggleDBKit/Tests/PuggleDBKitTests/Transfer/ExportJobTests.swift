import Foundation
import Testing
@testable import PuggleDBKit

/// Exports against the in-memory server: to a file, a folder and text, what they send, and what a stop or a failure
/// leaves behind.
@Suite("Export jobs")
struct ExportJobTests {
    private static let orders = CollectionNamespace(database: "shop", collection: "orders")

    private func shop(_ count: Int = 25) -> InMemoryMongoServer {
        TransferTest.server("shop", [
            SampleCollection(name: "orders", documents: TransferTest.numbered(count), indexes: [["key": .document(["n": .int32(-1)]), "name": .string("n_-1")]]),
            SampleCollection(name: "people", documents: [["_id": .int32(1), "name": .string("Ada")]]),
            SampleCollection(name: "recent", options: ["viewOn": .string("orders"), "pipeline": .array([.document(["$match": .document(["n": .document(["$gt": .int32(20)])])])])]),
        ])
    }

    private func readJSON(_ url: URL) throws -> [BSONDocument] {
        try ImportPreview.read(.file(url), format: .json, limit: 100_000).documents
    }

    @Test("A collection exports to a file that reads back as its documents, with progress from its count: catches a file missing its last batch")
    func toFile() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await TransferTest.session(shop(250))
        let file = folder.appendingPathComponent("orders.json")
        let log = ProgressLog()
        let job = ExportJob(source: .collection(Self.orders), format: .json(JSONExportOptions()), destination: .file(file), batchSize: 40)
        let report = try await job.run(session: session, progress: log.callback)
        #expect(report.documents == 250)
        #expect(report.output == file)
        #expect(report.parts.isEmpty && !report.wasStopped && report.issues.isEmpty)
        #expect(try readJSON(file) == TransferTest.numbered(250))
        #expect(try TransferTest.fileNames(in: folder) == ["orders.json"])
        #expect(log.all.first?.expectedDocuments == 250)
        #expect(log.last?.documents == 250)
        #expect(log.all.allSatisfy { $0.expectedDocuments == 250 })
    }

    @Test("Several collections export to a folder, a file each, with a part each; a view exports its documents: catches a view skipped")
    func toFolder() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await TransferTest.session(shop())
        let namespaces = ["orders", "people", "recent"].map { CollectionNamespace(database: "shop", collection: $0) }
        let destination = folder.appendingPathComponent("export", isDirectory: true)
        try Data("old".utf8).write(to: folder.appendingPathComponent("people.json"))
        let job = ExportJob(source: .collections(namespaces), format: .json(JSONExportOptions(flavor: .canonical, layout: .array, pretty: true)), destination: .folder(destination))
        let report = try await job.run(session: session)
        #expect(report.output == destination)
        #expect(report.parts == [
            TransferReport.Part(name: "shop.orders", documents: 25), TransferReport.Part(name: "shop.people", documents: 1), TransferReport.Part(name: "shop.recent", documents: 5),
        ])
        #expect(try TransferTest.fileNames(in: destination) == ["orders.json", "people.json", "recent.json"])
        #expect(try readJSON(destination.appendingPathComponent("recent.json")).map { $0["_id"] } == (21...25).map { .int32(Int32($0)) })
    }

    @Test("Collections of the same name from two databases get files named for their databases: catches one file overwriting the other")
    func sameNames() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = TransferTest.server([
            SampleDatabase(name: "a", collections: [SampleCollection(name: "orders", documents: TransferTest.numbered(1))]),
            SampleDatabase(name: "b", collections: [SampleCollection(name: "orders", documents: TransferTest.numbered(2)), SampleCollection(name: "x/y", documents: [])]),
        ])
        let session = try await TransferTest.session(server)
        let namespaces = [CollectionNamespace(database: "a", collection: "orders"), CollectionNamespace(database: "b", collection: "orders"), CollectionNamespace(database: "b", collection: "x/y")]
        _ = try await ExportJob(source: .collections(namespaces), format: .csv(CSVExportOptions()), destination: .folder(folder)).run(session: session)
        #expect(try TransferTest.fileNames(in: folder) == ["a.orders.csv", "b.orders.csv", "x%2Fy.csv"])
    }

    @Test("Collections whose names differ only in case get files that don't replace each other; in a dump, where names are the collections', the second is an issue")
    func namesDifferingInCase() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = TransferTest.server("shop", [SampleCollection(name: "Users", documents: TransferTest.numbered(1)), SampleCollection(name: "users", documents: TransferTest.numbered(2))])
        let session = try await TransferTest.session(server)
        let namespaces = ["Users", "users"].map { CollectionNamespace(database: "shop", collection: $0) }
        let json = folder.appendingPathComponent("json", isDirectory: true)
        _ = try await ExportJob(source: .collections(namespaces), format: .json(JSONExportOptions()), destination: .folder(json)).run(session: session)
        #expect(try TransferTest.fileNames(in: json) == ["Users.json", "users_2.json"])
        #expect(try ImportPreview.read(.file(json.appendingPathComponent("users_2.json")), format: .json).documents.count == 2)

        let caseSensitive = (try? folder.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? false
        let dump = try await ExportJob(source: .collections(namespaces), format: .bsonDump, destination: .folder(folder.appendingPathComponent("dump"))).run(session: session)
        if caseSensitive {
            #expect(dump.documents == 3 && dump.issues.isEmpty)
        } else {
            #expect(dump.documents == 1)
            #expect(dump.issues == [TransferIssue(location: "shop.users", message: "This collection wasn’t exported: its files would replace another’s, since this Mac’s disk doesn’t tell their names apart.")])
        }
    }

    @Test("A query exports through text with its filter, sort, projection, skip and limit, and a time limit only when it sets one")
    func queries() async throws {
        let server = shop()
        let recorder = RecordingHandler(server: server)
        let session = try await TransferTest.session(recorder)
        let spec = QuerySpec(filter: ["n": .document(["$gte": .int32(5)])], projection: ["name": .int32(1)], sort: ["n": .int32(-1)], skip: 2, limit: 3,
                             hint: .indexName("n_-1"), collation: ["locale": .string("en")])
        let csv = ExportJob(source: .query(Self.orders, spec), format: .csv(CSVExportOptions()), destination: .text)
        let report = try await csv.run(session: session)
        #expect(report.text == "_id,name\n23,item 23\n22,item 22\n21,item 21\n")
        #expect(report.output == nil)
        let find = try #require(recorder.sent("find").last)
        #expect(find["filter"] == .document(spec.filter))
        #expect(find["sort"] == .document(["n": .int32(-1)]) && find["skip"] == .int32(2) && find["limit"] == .int32(3))
        #expect(find["hint"] == .string("n_-1") && find["collation"] == .document(["locale": .string("en")]) && find["projection"] != nil)
        #expect(find["maxTimeMS"] == nil)

        var timed = spec
        timed.maxTimeMS = 0
        _ = try await ExportJob(source: .query(Self.orders, timed), format: .csv(CSVExportOptions()), destination: .text).run(session: session)
        #expect(recorder.sent("find").last?["maxTimeMS"] == nil)
        timed.maxTimeMS = 5000
        _ = try await ExportJob(source: .query(Self.orders, timed), format: .csv(CSVExportOptions()), destination: .text).run(session: session)
        #expect(recorder.sent("find").last?["maxTimeMS"] == .int32(5000))
        _ = try await ExportJob(source: .collection(Self.orders), format: .csv(CSVExportOptions()), destination: .text).run(session: session)
        #expect(recorder.sent("find").last?["maxTimeMS"] == nil)
    }

    @Test("An aggregation exports its results with its options; one that writes is refused before anything runs")
    func aggregations() async throws {
        let recorder = RecordingHandler(server: shop())
        let session = try await TransferTest.session(recorder)
        let pipeline: [BSONDocument] = [["$match": .document(["n": .document(["$lte": .int32(2)])])], ["$project": .document(["_id": .int32(0), "n": .int32(1)])]]
        let job = ExportJob(source: .aggregation(Self.orders, pipeline: pipeline, options: AggregateOptions(allowDiskUse: true, comment: "export")),
                            format: .json(JSONExportOptions(layout: .array)), destination: .text)
        #expect(try await job.run(session: session).text == "[{\"n\":1},{\"n\":2}]\n")
        let aggregate = try #require(recorder.sent("aggregate").last)
        #expect(aggregate["allowDiskUse"] == .bool(true) && aggregate["comment"] == .string("export") && aggregate["maxTimeMS"] == nil)

        let writing = ExportJob(source: .aggregation(Self.orders, pipeline: [["$out": .string("copy")]], options: AggregateOptions()), format: .json(JSONExportOptions()), destination: .text)
        #expect(writing.problem == "A pipeline that writes ($out or $merge) can’t be exported. Remove its last stage to export its results.")
        let before = recorder.sent("aggregate").count
        await #expect(throws: TransferError(writing.problem ?? "")) { _ = try await writing.run(session: session) }
        #expect(recorder.sent("aggregate").count == before)
    }

    @Test("Documents at hand export to a file named for them in a folder")
    func documentsAtHand() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await TransferTest.session(shop())
        let documents = [TransferTest.everyType]
        let report = try await ExportJob(source: .documents(documents, name: "selection"), format: .json(JSONExportOptions(flavor: .canonical)), destination: .folder(folder))
            .run(session: session)
        #expect(report.documents == 1)
        #expect(try readJSON(folder.appendingPathComponent("selection.json")) == documents)
    }

    @Test("A stopped export leaves no file, and an existing one as it was: catches a half-written file in place")
    func stopping() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let stop = TransferStopSignal()
        let handler = InterceptingHandler(server: shop(300)) { command in
            if command.keys.first == "getMore" { stop.stop() }
            return nil
        }
        let session = try await TransferTest.session(handler)
        let file = folder.appendingPathComponent("orders.json")
        try Data("old".utf8).write(to: file)
        let report = try await ExportJob(source: .collection(Self.orders), format: .json(JSONExportOptions()), destination: .file(file), batchSize: 50)
            .run(session: session, stop: stop)
        #expect(report.wasStopped)
        #expect(report.output == nil && report.documents == 0)
        #expect(try String(contentsOf: file, encoding: .utf8) == "old")
        #expect(try TransferTest.fileNames(in: folder) == ["orders.json"])

        let text = try await ExportJob(source: .collection(Self.orders), format: .json(JSONExportOptions()), destination: .text, batchSize: 50).run(session: session, stop: stop)
        #expect(text.wasStopped && text.text == nil)
    }

    @Test("A failed export throws and leaves no file: catches a temporary file left behind")
    func failing() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let handler = InterceptingHandler(server: shop(300)) { command in
            command.keys.first == "getMore" ? ["ok": .double(0), "errmsg": .string("disk on fire"), "code": .int32(8)] : nil
        }
        let session = try await TransferTest.session(handler)
        let file = folder.appendingPathComponent("orders.csv")
        await #expect(throws: DatabaseError.self) {
            _ = try await ExportJob(source: .collection(Self.orders), format: .csv(CSVExportOptions()), destination: .file(file), batchSize: 50).run(session: session)
        }
        #expect(try TransferTest.fileNames(in: folder).isEmpty)
    }

    @Test("A CSV export without columns takes them from the first 1,000 documents, across batches: catches columns from the first batch only")
    func csvColumnsFromTheStart() async throws {
        var documents = TransferTest.numbered(1500)
        documents[300]["late"] = .bool(true)
        documents[1200]["tooLate"] = .bool(true)
        let session = try await TransferTest.session(TransferTest.server("shop", [SampleCollection(name: "orders", documents: documents)]))
        let report = try await ExportJob(source: .collection(Self.orders), format: .csv(CSVExportOptions()), destination: .text, batchSize: 100).run(session: session)
        let lines = try #require(report.text?.split(separator: "\n"))
        #expect(lines.first == "_id,n,name,late")
        #expect(lines.count == 1501)
        #expect(lines[301] == "301,301,item 301,true")
        #expect(lines[1201] == "1201,1201,item 1201,")
    }

    @Test("Mismatched settings are explained before the export runs", arguments: [
        (ExportJob(source: .collection(ExportJobTests.orders), format: .bsonDump, destination: .file(URL(fileURLWithPath: "/tmp/x"))), "A dump goes to a folder, not a file."),
        (ExportJob(source: .collection(ExportJobTests.orders), format: .bsonDump, destination: .text), "A dump goes to a folder; it can’t be copied as text."),
        (ExportJob(source: .collections([ExportJobTests.orders, CollectionNamespace(database: "shop", collection: "b")]), format: .json(JSONExportOptions()), destination: .file(URL(fileURLWithPath: "/tmp/x"))),
         "Several collections go to a folder, a file for each."),
        (ExportJob(source: .collections([ExportJobTests.orders, CollectionNamespace(database: "shop", collection: "b")]), format: .csv(CSVExportOptions()), destination: .text),
         "Several collections can’t be copied as text. Export them to a folder."),
        (ExportJob(source: .documents([], name: "x"), format: .bsonDump, destination: .folder(URL(fileURLWithPath: "/tmp/x"))),
         "Selected documents can’t be dumped: a dump holds collections, or a query’s or an aggregation’s results. Export them as JSON or CSV instead."),
        (ExportJob(source: .collections([]), format: .json(JSONExportOptions()), destination: .folder(URL(fileURLWithPath: "/tmp/x"))), "Choose at least one collection to export."),
        (ExportJob(source: .collection(ExportJobTests.orders), format: .csv(CSVExportOptions(delimiter: "")), destination: .text), "The CSV delimiter can’t be empty."),
        (ExportJob(source: .collection(ExportJobTests.orders), format: .csv(CSVExportOptions(delimiter: "\"")), destination: .text), "The CSV delimiter can’t hold a quote or a line break."),
    ])
    func problems(job: ExportJob, expected: String) {
        #expect(job.problem == expected)
    }

    @Test("Settings that work have no problem")
    func noProblems() {
        let folder = URL(fileURLWithPath: "/tmp/x")
        #expect(ExportJob(source: .collections([Self.orders]), format: .json(JSONExportOptions()), destination: .file(folder)).problem == nil)
        #expect(ExportJob(source: .collections([Self.orders, Self.orders]), format: .csv(CSVExportOptions()), destination: .text).problem == nil)
        #expect(ExportJob(source: .query(Self.orders, QuerySpec()), format: .bsonDump, destination: .folder(folder)).problem == nil)
        #expect(ExportJob(source: .documents([], name: "x"), format: .csv(CSVExportOptions(delimiter: "||")), destination: .text).problem == nil)
    }

    @Test("A file where the export's folder should be, or a folder where its file should be, is an error in a sentence")
    func blockedDestinations() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await TransferTest.session(shop())
        let blocker = folder.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        await #expect(throws: TransferError("“blocker” is a file, so the export can’t make a folder there.")) {
            _ = try await ExportJob(source: .collection(Self.orders), format: .bsonDump, destination: .folder(blocker)).run(session: session)
        }
        let directory = folder.appendingPathComponent("orders.json", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        await #expect(throws: TransferError("“orders.json” is a folder, so the export can’t replace it with a file.")) {
            _ = try await ExportJob(source: .collection(Self.orders), format: .json(JSONExportOptions()), destination: .file(directory)).run(session: session)
        }
    }

    @Test("The preview shows how the file starts; a dump's shows shell syntax")
    func previews() {
        let documents: [BSONDocument] = [["_id": .int32(1), "at": .date(BSONDate(millisecondsSinceEpoch: 0))]]
        #expect(ExportPreview.text(for: documents, format: .json(JSONExportOptions())) == "{\"_id\":1,\"at\":{\"$date\":\"1970-01-01T00:00:00.000Z\"}}\n")
        #expect(ExportPreview.text(for: documents, format: .csv(CSVExportOptions(delimiter: ";"))) == "_id;at\n1;1970-01-01T00:00:00.000Z\n")
        #expect(ExportPreview.text(for: documents, format: .bsonDump) == "{\n  _id: 1,\n  at: ISODate(\"1970-01-01T00:00:00.000Z\")\n}")
    }
}
