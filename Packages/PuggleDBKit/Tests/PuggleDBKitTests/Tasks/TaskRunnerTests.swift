import Foundation
import Testing
@testable import PuggleDBKit

/// Tasks run against in-memory servers: each kind of job (comparisons aside, which another suite runs), dated names,
/// what a run keeps, and stops and failures as outcomes.
@Suite("Task runs")
struct TaskRunnerTests {
    private static let local = TaskTest.id("local")
    private static let analytics = TaskTest.id("analytics")
    private static let orders = CollectionNamespace(database: "shop", collection: "orders")
    private static let people = CollectionNamespace(database: "shop", collection: "people")

    /// `shop.orders` of 25 numbered documents and an index, and `shop.people`.
    private func shop() -> InMemoryMongoServer {
        TransferTest.server("shop", [
            SampleCollection(name: "orders", documents: TransferTest.numbered(25), indexes: [["key": .document(["n": .int32(-1)]), "name": .string("n_-1")]]),
            SampleCollection(name: "people", documents: [["_id": .int32(1), "name": .string("Ada")], ["_id": .int32(2), "name": .string("Grace")]]),
        ])
    }

    private func task(_ job: TaskDefinition.Job) -> TaskDefinition {
        TaskDefinition(name: "Task", job: job)
    }

    private func readJSON(_ url: URL) throws -> [BSONDocument] {
        try ImportPreview.read(.file(url), format: .json, limit: 100_000).documents
    }

    // MARK: Exports

    @Test("An export task writes its collection to its file and keeps the numbers and the file's path: catches a run that reports nothing it did")
    func exportToFile() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("orders.json")
        let book = SessionBook([Self.local: try await TransferTest.session(shop())])
        let export = task(.export(ExportTask(connectionID: Self.local, source: .collection(Self.orders), format: .json(JSONExportOptions()),
                                             destination: try TaskTest.location(file, bookmarksFolder: true))))
        let log = ProgressLog()
        let run = await book.runner.run(export, scheduled: true, progress: log.callback)
        #expect(run.outcome == .succeeded)
        #expect(run.taskID == export.id && run.wasScheduled)
        #expect(run.started == TaskTest.runTime && run.finished == TaskTest.runTime)
        #expect(run.documents == 25 && run.skipped == 0 && run.failed == 0 && run.issues.isEmpty && run.output == nil)
        #expect(run.outputPath.map { URL(fileURLWithPath: $0).lastPathComponent } == "orders.json")
        #expect(try readJSON(file) == TransferTest.numbered(25))
        #expect(log.last?.documents == 25)
        #expect(book.requests == [Self.local])
    }

    @Test("Dated names give each run a file of its own, beside the chosen one and never replacing an earlier run's: catches a second run in a minute overwriting the first")
    func datedFile() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("[]".utf8).write(to: folder.appendingPathComponent("orders.json"))
        let book = SessionBook([Self.local: try await TransferTest.session(shop())])
        let destination = try TaskTest.location(folder.appendingPathComponent("orders.json"), bookmarksFolder: true)
        let export = task(.export(ExportTask(connectionID: Self.local, source: .collection(Self.orders), format: .json(JSONExportOptions()), destination: destination,
                                             datesFileNames: true)))
        let first = await book.runner.run(export, scheduled: true)
        let second = await book.runner.run(export, scheduled: false)
        #expect(first.outcome == .succeeded && second.outcome == .succeeded)
        #expect(try TransferTest.fileNames(in: folder) == ["orders 2026-11-28 03.00 2.json", "orders 2026-11-28 03.00.json", "orders.json"])
        #expect(first.outputPath.map { URL(fileURLWithPath: $0).lastPathComponent } == "orders 2026-11-28 03.00.json")
        #expect(second.outputPath.map { URL(fileURLWithPath: $0).lastPathComponent } == "orders 2026-11-28 03.00 2.json")
        #expect(try Data(contentsOf: folder.appendingPathComponent("orders.json")) == Data("[]".utf8))

        // A chosen name without an extension gets the format's, so the date isn't taken for one.
        let bare = task(.export(ExportTask(connectionID: Self.local, source: .collection(Self.people), format: .csv(CSVExportOptions()),
                                           destination: try TaskTest.location(folder.appendingPathComponent("people")), datesFileNames: true)))
        #expect(await book.runner.run(bare, scheduled: true).outcome == .succeeded)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("people 2026-11-28 03.00.csv").path))
    }

    @Test("Dated names in a folder date each collection's file, and a dump gets a dated folder of its own that restores: catches a dump's files renamed so it can't be restored")
    func datedFolders() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let book = SessionBook([Self.local: try await TransferTest.session(shop())])
        let location = try TaskTest.location(folder, isFolder: true)
        let files = task(.export(ExportTask(connectionID: Self.local, source: .collections([Self.orders, Self.people]), format: .json(JSONExportOptions()),
                                            destination: location, datesFileNames: true)))
        #expect(await book.runner.run(files, scheduled: true).documents == 27)
        #expect(await book.runner.run(files, scheduled: true).documents == 27)
        #expect(try TransferTest.fileNames(in: folder) == [
            "orders 2026-11-28 03.00 2.json", "orders 2026-11-28 03.00.json", "people 2026-11-28 03.00 2.json", "people 2026-11-28 03.00.json",
        ])

        let dumps = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: dumps) }
        let dump = task(.export(ExportTask(connectionID: Self.local, source: .collections([Self.orders, Self.people]), format: .bsonDump,
                                           destination: try TaskTest.location(dumps, isFolder: true), datesFileNames: true)))
        let first = await book.runner.run(dump, scheduled: true)
        let second = await book.runner.run(dump, scheduled: true)
        #expect(first.outcome == .succeeded && first.documents == 27)
        #expect(first.outputPath.map { URL(fileURLWithPath: $0).lastPathComponent } == "shop 2026-11-28 03.00")
        #expect(second.outputPath.map { URL(fileURLWithPath: $0).lastPathComponent } == "shop 2026-11-28 03.00 2")
        #expect(try TransferTest.fileNames(in: dumps) == ["shop 2026-11-28 03.00", "shop 2026-11-28 03.00 2"])
        let read = try DumpFolder.read(dumps.appendingPathComponent("shop 2026-11-28 03.00"))
        #expect(read.collections.map(\.id.text) == ["shop.orders", "shop.people"])

        // Undated, the folder's files are replaced run after run.
        let undated = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: undated) }
        let plain = task(.export(ExportTask(connectionID: Self.local, source: .collections([Self.orders]), format: .bsonDump,
                                            destination: try TaskTest.location(undated, isFolder: true))))
        _ = await book.runner.run(plain, scheduled: true)
        #expect(await book.runner.run(plain, scheduled: true).outcome == .succeeded)
        #expect(try TransferTest.fileNames(in: undated.appendingPathComponent("shop")) == ["orders.bson", "orders.metadata.json"])
    }

    @Test("A query task exports through the query bar's text with no time limit: catches a long export cut off by the page's time limit")
    func exportQuery() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = RecordingHandler(server: shop())
        let book = SessionBook([Self.local: try await TransferTest.session(recorder)])
        let query = QueryText(filter: "{ n: { $gt: 20 } }", projection: "{ name: 0 }", sort: "{ n: -1 }", limit: "3")
        let export = task(.export(ExportTask(connectionID: Self.local, source: .query(Self.orders, query), format: .json(JSONExportOptions()),
                                             destination: try TaskTest.location(folder.appendingPathComponent("late.json")))))
        let run = await book.runner.run(export, scheduled: true)
        #expect(run.outcome == .succeeded && run.documents == 3)
        #expect(try readJSON(folder.appendingPathComponent("late.json")) == [25, 24, 23].map { ["_id": .int32(Int32($0)), "n": .int32(Int32($0))] })
        let find = try #require(recorder.sent("find").last)
        #expect(find["maxTimeMS"] == nil && find["limit"] == .int32(3))
    }

    @Test("An aggregation task exports its pipeline's results with its options; one that writes is refused before connecting")
    func exportAggregation() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = RecordingHandler(server: shop())
        let book = SessionBook([Self.local: try await TransferTest.session(recorder)])
        let aggregation = AggregationQuery(stages: [
            PipelineStage(operatorName: "$match", body: "{ n: { $lte: 5 } }"), PipelineStage(operatorName: "$limit", body: "1", isEnabled: false),
        ], options: AggregateOptions(allowDiskUse: true))
        let export = task(.export(ExportTask(connectionID: Self.local, source: .aggregation(Self.orders, aggregation), format: .csv(CSVExportOptions(fields: ["n"])),
                                             destination: try TaskTest.location(folder.appendingPathComponent("few.csv")))))
        let run = await book.runner.run(export, scheduled: true)
        #expect(run.outcome == .succeeded && run.documents == 5)
        #expect(try String(contentsOf: folder.appendingPathComponent("few.csv"), encoding: .utf8) == "n\n1\n2\n3\n4\n5\n")
        #expect(recorder.sent("aggregate").last?["allowDiskUse"] == .bool(true))

        let writing = AggregationQuery(stages: [PipelineStage(operatorName: "$match", body: "{}"), PipelineStage(operatorName: "$out", body: "\"copy\"")])
        let refusedBook = SessionBook([Self.local: try await TransferTest.session(shop())])
        let refused = await refusedBook.runner.run(task(.export(ExportTask(connectionID: Self.local, source: .aggregation(Self.orders, writing), format: .json(JSONExportOptions()),
                                                                           destination: try TaskTest.location(folder.appendingPathComponent("out.json"))))), scheduled: true)
        #expect(refused.failure == "A pipeline that writes ($out or $merge) can’t be exported. Remove its last stage to export its results.")
        #expect(refusedBook.requests.isEmpty)
    }

    @Test("A query or a stage that doesn't read fails the run with what's wrong with it")
    func unreadableQueries() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let book = SessionBook([Self.local: try await TransferTest.session(shop())])
        let destination = try TaskTest.location(folder.appendingPathComponent("x.json"))
        let badQuery = await book.runner.run(task(.export(ExportTask(connectionID: Self.local, source: .query(Self.orders, QueryText(filter: "{ status: shipped }")),
                                                                     format: .json(JSONExportOptions()), destination: destination))), scheduled: true)
        #expect(badQuery.failure?.hasPrefix("The task’s query can’t be read. Invalid filter at column ") == true)
        let badStage = AggregationQuery(stages: [PipelineStage(operatorName: "$match", body: "{}"), PipelineStage(operatorName: "$match", body: "{ a: }")])
        let badAggregation = await book.runner.run(task(.export(ExportTask(connectionID: Self.local, source: .aggregation(Self.orders, badStage),
                                                                           format: .json(JSONExportOptions()), destination: destination))), scheduled: true)
        #expect(badAggregation.failure?.hasPrefix("Stage 2 of the task’s aggregation can’t be read: ") == true)
        #expect(badAggregation.failure?.hasSuffix(".") == true && badAggregation.failure?.hasSuffix("..") == false)
        #expect(book.requests.isEmpty)
    }

    // MARK: Imports

    @Test("An import task reads its file with the columns that were set up, not ones found again: catches chosen types lost between runs")
    func importCSV() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("customers.csv")
        try Data("id;name;joined\n1;Ada;2024-03-01\n2;Grace;2024-03-02\n".utf8).write(to: file)
        let server = TransferTest.server()
        let book = SessionBook([Self.local: try await TransferTest.session(server)])
        let columns = [CSVColumn(index: 0, name: "_id", type: .int64), CSVColumn(index: 1, name: "name"), CSVColumn(index: 2, name: "joined", isIncluded: false)]
        let customers = CollectionNamespace(database: "shop", collection: "customers")
        let importing = task(.importData(ImportTask(connectionID: Self.local, source: try TaskTest.location(file), format: .csv,
                                                    csv: CSVImportOptions(delimiter: ";", columns: columns), target: customers)))
        let run = await book.runner.run(importing, scheduled: true)
        #expect(run.outcome == .succeeded && run.documents == 2 && run.outputPath == nil)
        let session = try await TransferTest.session(server)
        #expect(try await TransferTest.documents(session, customers) == [["_id": .int64(1), "name": .string("Ada")], ["_id": .int64(2), "name": .string("Grace")]])

        // Again: the _ids are there, so the documents are skipped and counted.
        let again = await book.runner.run(importing, scheduled: true)
        #expect(again.outcome == .succeeded && again.documents == 0 && again.skipped == 2)
    }

    @Test("An import that stops at its first error fails with that document's issue, keeping what came before: catches a stopped import reported as a success")
    func importStoppingAtFirstError() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("orders.json")
        try Data("{\"_id\": 1}\n{bad\n{\"_id\": 3}\n".utf8).write(to: file)
        let book = SessionBook([Self.local: try await TransferTest.session(TransferTest.server())])
        let stopping = task(.importData(ImportTask(connectionID: Self.local, source: try TaskTest.location(file), format: .json, target: Self.orders, stopsAtFirstError: true)))
        let run = await book.runner.run(stopping, scheduled: true)
        #expect(run.documents == 1 && run.failed == 1 && run.issues.count == 1)
        #expect(run.failure == "It stopped at the first document that couldn’t be imported, at \(run.issues[0])")
        #expect(run.issues[0].hasPrefix("line 2: "))

        let going = task(.importData(ImportTask(connectionID: Self.local, source: try TaskTest.location(file), format: .json,
                                                target: CollectionNamespace(database: "shop", collection: "other"))))
        let all = await book.runner.run(going, scheduled: true)
        #expect(all.outcome == .succeeded && all.documents == 2 && all.failed == 1)
    }

    // MARK: Copies

    @Test("A copy task copies between two connections' sessions with its renames, asking for each session once: catches a rename keyed wrongly and ignored")
    func copyBetweenConnections() async throws {
        let target = TransferTest.server()
        let book = SessionBook([
            Self.local: try await TransferTest.session(shop(), host: "local.test"), Self.analytics: try await TransferTest.session(target, host: "analytics.test"),
        ])
        let copy = task(.copy(CopyTask(sourceConnectionID: Self.local, targetConnectionID: Self.analytics, sources: [Self.orders, Self.people], targetDatabase: "archive",
                                       renames: [Self.orders: "orders_2026"])))
        let log = ProgressLog()
        let run = await book.runner.run(copy, scheduled: true, progress: log.callback)
        #expect(run.outcome == .succeeded && run.documents == 27)
        #expect(book.requests == [Self.local, Self.analytics])
        let session = try await TransferTest.session(target)
        #expect(try await session.collections(in: "archive").map(\.name) == ["orders_2026", "people"])
        #expect(try await session.indexes(of: CollectionNamespace(database: "archive", collection: "orders_2026")).map(\.name) == ["_id_", "n_-1"])
        #expect(log.last?.documents == 27)
    }

    @Test("A copy within one connection asks for its session once and uses it for both sides")
    func copyWithinConnection() async throws {
        let server = shop()
        let book = SessionBook([Self.local: try await TransferTest.session(server)])
        let copy = task(.copy(CopyTask(sourceConnectionID: Self.local, targetConnectionID: Self.local, sources: [Self.orders], targetDatabase: "archive")))
        #expect(await book.runner.run(copy, scheduled: true).documents == 25)
        #expect(book.requests == [Self.local])
    }

    @Test("A deleted connection fails the run, saying which one: catches a run that hangs or crashes on a connection that's gone")
    func deletedConnections() async throws {
        let session = try await TransferTest.session(shop())
        let sources = [Self.orders]
        let noTarget = await SessionBook([Self.local: session]).runner.run(task(.copy(CopyTask(sourceConnectionID: Self.local, targetConnectionID: Self.analytics,
                                                                                               sources: sources, targetDatabase: "archive"))), scheduled: true)
        #expect(noTarget.failure == "Its target connection was deleted.")
        let noSource = await SessionBook([Self.analytics: session]).runner.run(task(.copy(CopyTask(sourceConnectionID: Self.local, targetConnectionID: Self.analytics,
                                                                                                   sources: sources, targetDatabase: "archive"))), scheduled: true)
        #expect(noSource.failure == "Its source connection was deleted.")
        let script = await SessionBook([:]).runner.run(task(.script(ScriptTask(connectionID: Self.local, database: "shop", script: "print(1)"))), scheduled: true)
        #expect(script.failure == "Its connection was deleted.")
        // A comparison fails the same way before it compares anything.
        let compare = await SessionBook([Self.analytics: session]).runner.run(task(.compare(CompareTask(sourceConnectionID: Self.local, source: Self.orders,
                                                                                                        targetConnectionID: Self.analytics, target: Self.orders))),
                                                                              scheduled: true)
        #expect(compare.failure == "Its source connection was deleted.")
    }

    @Test("A connection that can't connect fails with its own reason, and a cancelled one stops the run")
    func connectionFailures() async throws {
        let script = task(.script(ScriptTask(connectionID: Self.local, database: "shop", script: "print(1)")))
        let refused = await SessionBook([:], failing: DatabaseError.connection(message: "Couldn’t reach db.test:27017: the connection was refused.")).runner
            .run(script, scheduled: true)
        #expect(refused.failure == "Couldn’t reach db.test:27017: the connection was refused.")
        let cancelled = await SessionBook([:], failing: CancellationError()).runner.run(script, scheduled: true)
        #expect(cancelled.outcome == .stopped)
    }

    @Test("Stop ends a run as the job's own Stop does, and the run is stopped, keeping what it did")
    func stopping() async throws {
        let book = SessionBook([Self.local: try await TransferTest.session(shop()), Self.analytics: try await TransferTest.session(TransferTest.server(), host: "b.test")])
        let stop = TransferStopSignal()
        stop.stop()
        let copy = task(.copy(CopyTask(sourceConnectionID: Self.local, targetConnectionID: Self.analytics, sources: [Self.orders, Self.people], targetDatabase: "archive")))
        let run = await book.runner.run(copy, scheduled: true, stop: stop)
        #expect(run.outcome == .stopped && run.documents == 0)
    }

    @Test("A task whose file is gone fails with the sentence to choose it again, before connecting")
    func goneLocation() async throws {
        let folder = try TransferTest.temporaryFolder()
        let file = folder.appendingPathComponent("customers.csv")
        try Data("a\n1\n".utf8).write(to: file)
        let location = try TaskTest.location(file)
        try FileManager.default.removeItem(at: folder)
        let book = SessionBook([Self.local: try await TransferTest.session(shop())])
        let run = await book.runner.run(task(.importData(ImportTask(connectionID: Self.local, source: location, format: .csv, target: Self.orders))), scheduled: true)
        #expect(run.failure == "The file “customers.csv” can’t be found. Choose it again in the task.")
        #expect(book.requests.isEmpty)
    }

    // MARK: Restores

    @Test("A restore task restores every collection of its dump under its own name, or the chosen ones where they go: catches items matched to the wrong collection")
    func restoring() async throws {
        let dumps = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: dumps) }
        let dump = dumps.appendingPathComponent("dump", isDirectory: true)
        let source = try await TransferTest.session(shop())
        _ = try await ExportJob(source: .collections([Self.orders, Self.people]), format: .bsonDump, destination: .folder(dump)).run(session: source)
        let folder = try TaskTest.location(dump, isFolder: true)

        let everything = TransferTest.server()
        let book = SessionBook([Self.local: try await TransferTest.session(everything)])
        let all = await book.runner.run(task(.restore(RestoreTask(connectionID: Self.local, folder: folder))), scheduled: true)
        #expect(all.outcome == .succeeded && all.documents == 27 && all.issues.isEmpty)
        let restored = try await TransferTest.session(everything)
        #expect(try await restored.collections(in: "shop").map(\.name) == ["orders", "people"])
        #expect(try await restored.indexes(of: Self.orders).map(\.name) == ["_id_", "n_-1"])

        let chosen = TransferTest.server()
        let chosenBook = SessionBook([Self.local: try await TransferTest.session(chosen)])
        let items = [
            RestoreTask.Item(database: "shop", collection: "people", target: CollectionNamespace(database: "staff", collection: "everyone")),
            RestoreTask.Item(database: "shop", collection: "gone", target: CollectionNamespace(database: "staff", collection: "gone")),
        ]
        let some = await chosenBook.runner.run(task(.restore(RestoreTask(connectionID: Self.local, folder: folder, items: items))), scheduled: true)
        #expect(some.outcome == .succeeded && some.documents == 2)
        #expect(some.issues == ["shop.gone: The dump doesn’t hold this collection any more, so it wasn’t restored."])
        let session = try await TransferTest.session(chosen)
        #expect(try await session.databases().map(\.name).contains("shop") == false)
        #expect(try await TransferTest.documents(session, CollectionNamespace(database: "staff", collection: "everyone")).count == 2)

        let none = await chosenBook.runner.run(task(.restore(RestoreTask(connectionID: Self.local, folder: folder, items: [items[1]]))), scheduled: true)
        #expect(none.failure == "“dump” doesn’t hold any of the task’s collections any more.")
    }

    // MARK: Scripts

    private func runScript(_ script: String, allowsChanges: Bool = false, on server: InMemoryMongoServer? = nil, stop: TransferStopSignal = TransferStopSignal()) async throws -> TaskRun {
        let book = SessionBook([Self.local: try await TransferTest.session(server ?? shop())])
        return await book.runner.run(task(.script(ScriptTask(connectionID: Self.local, database: "shop", script: script, allowsChanges: allowsChanges))), scheduled: true, stop: stop)
    }

    @Test("A script task keeps what it prints and its statements' results as the shell writes them, a cursor's first page read for it: catches results left out of the output")
    func scriptOutput() async throws {
        let run = try await runScript("""
        print("Report")
        db.orders.countDocuments({ n: { $gt: 20 } })
        db.people.findOne({ _id: 1 })
        db.people.find().sort({ _id: 1 })
        db.orders.aggregate([{ $match: { n: { $lte: 2 } } }, { $project: { name: 0 } }])
        db.people.find({ _id: 99 }).toArray()
        """)
        #expect(run.outcome == .succeeded && run.documents == 0)
        #expect(run.output == """
        Report
        5
        { _id: 1, name: "Ada" }
        [{ _id: 1, name: "Ada" }, { _id: 2, name: "Grace" }]
        [{ _id: 1, n: 1 }, { _id: 2, n: 2 }]
        []
        """)
    }

    @Test("A cursor with more than a page shows its first 20 documents and says so")
    func scriptLongResults() async throws {
        let run = try await runScript("db.orders.find().sort({ n: 1 })\ndb.orders.find().sort({ n: 1 }).toArray()")
        let lines = try #require(run.output?.components(separatedBy: "\n"))
        #expect(lines.contains("Only the first 20 documents are shown."))
        #expect(lines.contains("Only the first 20 of 25 documents are shown."))
        #expect(run.output?.contains("item 20") == true && run.output?.contains("item 21") == false)
    }

    @Test("A script's error fails the run with its line, keeping what it printed before: catches a failed script recorded as a success")
    func scriptFailure() async throws {
        let run = try await runScript("print(\"before\")\nnotAFunction()\nprint(\"after\")")
        #expect(run.output == "before")
        #expect(run.failure?.hasPrefix("Line 2: ") == true && run.failure?.contains("notAFunction") == true)
        let syntax = try await runScript("print(\"fine\")\nprint(")
        #expect(syntax.output == nil && syntax.failure?.hasPrefix("Line 2: ") == true)
    }

    @Test("Without changes allowed, a statement that would delete is refused and the run fails saying what it would have done: catches a scheduled script deleting unasked")
    func scriptChangesRefused() async throws {
        let server = shop()
        let run = try await runScript("print(\"cleaning\")\ndb.orders.deleteMany({ n: { $gt: 20 } })\nprint(\"done\")", on: server)
        #expect(run.output == "cleaning")
        #expect(run.failure == "Line 2: Every document in shop.orders that matches { n: { $gt: 20 } } will be deleted. The script stopped there, since a task can’t ask “Delete documents?” and this one isn’t allowed to make changes without asking.")
        let session = try await TransferTest.session(server)
        #expect(try await session.count(of: Self.orders, spec: QuerySpec()) == 25)
        // Inserts never ask.
        let inserted = try await runScript("db.log.insertOne({ _id: 1, at: \"night\" })\nprint(\"ok\")", on: server)
        #expect(inserted.outcome == .succeeded)

        let allowed = try await runScript("db.orders.deleteMany({ n: { $gt: 20 } })\nprint(\"done\")", allowsChanges: true, on: server)
        #expect(allowed.outcome == .succeeded)
        #expect(allowed.output?.hasSuffix("done") == true)
        #expect(try await session.count(of: Self.orders, spec: QuerySpec()) == 20)
    }

    @Test("Stop interrupts a script that runs on, and the run is stopped with what it printed: catches a scheduled script that can't be stopped")
    func scriptStopped() async throws {
        let server = shop()
        let session = try await TransferTest.session(server)
        let marks = CollectionNamespace(database: "shop", collection: "marks")
        let stop = TransferStopSignal()
        // Stops once the script has printed and left its mark, however long a busy Mac takes to get it there (30 s at most).
        let stopper = Task {
            var tries = 0
            while try await session.count(of: marks, spec: QuerySpec()) == 0, tries < 600 {
                tries += 1
                try await Task.sleep(for: .milliseconds(50))
            }
            stop.stop()
        }
        let run = try await runScript("print(\"started\")\nconst mark = db.marks.insertOne({ _id: 1 })\nwhile (true) { sleep(20) }",
                                      on: server, stop: stop)
        _ = try await stopper.value
        #expect(run.outcome == .stopped && run.output == "started")
    }

    // MARK: Output and comparisons

    @Test("A script that prints a lot keeps its start and its end, saying how much was left out: catches the tasks' file growing without bound")
    func longOutput() throws {
        var output = TaskOutput()
        for line in 0..<10_000 { output.append("line \(line)") }
        let text = try #require(output.text)
        let lines = text.components(separatedBy: "\n")
        #expect(text.count <= TaskOutput.limit + 100)
        #expect(lines.first == "line 0" && lines.last == "line 9999")
        let gap = lines.first { $0.hasPrefix("… ") }
        #expect(gap?.hasSuffix(" lines left out …") == true)
        let kept = lines.count - 1
        #expect(gap == "… \(TransferText.number(10_000 - kept)) lines left out …")
        var short = TaskOutput()
        #expect(short.text == nil)
        short.append("one")
        short.append("")
        #expect(short.text == "one\n")
        // One huge line is cut short too.
        var huge = TaskOutput()
        huge.append(String(repeating: "x", count: 100_000))
        huge.append("end")
        #expect(huge.text?.count == TaskOutput.longestLine + 4 && huge.text?.hasSuffix("x…\nend") == true)
    }

    @Test("A comparison's counts read as words, with match values it couldn't pair as issues")
    func compareWords() {
        let orders = Self.orders
        var found = CompareResult(source: orders, target: orders, options: CompareOptions(), sourceCount: 4_995, targetCount: 4_992, identical: 4_980, different: 12,
                                  onlyInSource: 3, onlyInTarget: 0)
        let result = TaskJobResult(found)
        #expect(result.output == "12 different, 3 only in the source, 0 only in the target, 4,980 identical")
        #expect(result.documents == 4_995 && result.outcome == .succeeded && result.issues.isEmpty)
        found.multipleMatches = [(key: ["_id": .int32(7)], source: 2, target: 1)]
        found.wasStopped = true
        let stopped = TaskJobResult(found)
        #expect(stopped.output == "12 different, 3 only in the source, 0 only in the target, 4,980 identical, 1 matched more than once")
        #expect(stopped.issues == ["{ _id: 7 }: 2 in the source and 1 in the target have it, so they weren’t compared."])
        #expect(stopped.outcome == .stopped)
    }
}
