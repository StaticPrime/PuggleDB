#if DEBUG
import AppKit
import PuggleDBKit

/// The self-test's checks of the tools: import, export, copies and dumps (through Operations), the Index Manager,
/// validation rules, users and roles, Server Status and GridFS. They work in collections and a database of their own
/// (`selftest_…`), dropped at the end, and close the tabs they open.
extension SelfTest {
    static func checkTools(app: AppModel, open: OpenConnection, window: NSWindow) async {
        guard let session = open.session, let workspace = open.workspace else { return }
        let tabsBefore = Set(workspace.tabs.map(\.id))
        let customers = CollectionNamespace(database: "shop", collection: "customers")
        let imported = CollectionNamespace(database: "shop", collection: "selftest_import")
        let copied = CollectionNamespace(database: "shop", collection: "selftest_copy")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB Self-Test \(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        // MARK: Export, import, copy and dump
        let vips = QuerySpec(filter: ["vip": .bool(true)])
        let vipCount = (try? await session.count(of: customers, spec: vips)) ?? -1
        let jsonURL = folder.appendingPathComponent("vips.json")
        let exported = await runJob(app, "Export vips") { stop, progress in
            try await ExportJob(source: .query(customers, vips), format: .json(JSONExportOptions()), destination: .file(jsonURL))
                .run(session: session, stop: stop, progress: progress)
        }
        check("an export writes a query's documents to a file, in Operations",
              exported.report?.documents == vipCount && vipCount > 0 && FileManager.default.fileExists(atPath: jsonURL.path), exported.status)
        let importJob = ImportJob(input: .file(jsonURL), format: .json, target: imported)
        let firstImport = await runJob(app, "Import vips") { stop, progress in try await importJob.run(session: session, stop: stop, progress: progress) }
        let importedCount = (try? await session.count(of: imported, spec: QuerySpec())) ?? -1
        check("an import reads the file into a new collection", firstImport.report?.documents == vipCount && importedCount == vipCount, firstImport.status)
        let secondImport = await runJob(app, "Import vips again") { stop, progress in try await importJob.run(session: session, stop: stop, progress: progress) }
        check("importing again skips the documents whose _id is there", secondImport.report?.skipped == vipCount && secondImport.report?.documents == 0,
              secondImport.status)
        let csvURL = folder.appendingPathComponent("vips.csv")
        let csvExport = await runJob(app, "Export CSV") { stop, progress in
            try await ExportJob(source: .collection(imported), format: .csv(CSVExportOptions(fields: ["name", "email", "vip"])), destination: .file(csvURL))
                .run(session: session, stop: stop, progress: progress)
        }
        let analysis = try? CSVImport.analyze(.file(csvURL), options: CSVImportOptions())
        check("a CSV export reads back with its columns and their types",
              csvExport.report?.documents == vipCount && analysis?.columns.map(\.name) == ["name", "email", "vip"]
                  && analysis?.columns.last?.type == .bool, analysis.map { "\($0.columns)" } ?? csvExport.status)
        let customerCount = (try? await session.count(of: customers, spec: QuerySpec())) ?? -1
        let copy = await runJob(app, "Copy customers") { stop, progress in
            try await CollectionCopy(source: .collection(customers), target: copied).run(from: session, to: session, stop: stop, progress: progress)
        }
        let copiedIndexes = (try? await session.indexes(of: copied).map(\.name)) ?? []
        check("copying a collection copies its documents and its indexes",
              copy.report?.documents == customerCount && copiedIndexes.contains("email_1"), "\(copy.status); \(copiedIndexes)")
        let dumpURL = folder.appendingPathComponent("dump", isDirectory: true)
        let orders = CollectionNamespace(database: "shop", collection: "orders")
        let dumped = await runJob(app, "Dump") { stop, progress in
            try await ExportJob(source: .collections([orders, customers]), format: .bsonDump, destination: .folder(dumpURL))
                .run(session: session, stop: stop, progress: progress)
        }
        let dump = try? DumpFolder.read(dumpURL)
        check("a dump writes a folder with each collection", dumped.report != nil && Set(dump?.collections.map(\.name) ?? []) == ["orders", "customers"],
              dumped.status)
        let restored = await runJob(app, "Restore") { stop, progress in
            let items = (dump?.collections ?? []).map { DumpImportJob.Item(source: $0, target: CollectionNamespace(database: "selftest_restore", collection: $0.name)) }
            return try await DumpImportJob(items: items).run(session: session, stop: stop, progress: progress)
        }
        let restoredOrders = (try? await session.count(of: CollectionNamespace(database: "selftest_restore", collection: "orders"), spec: QuerySpec())) ?? -1
        let ordersCount = (try? await session.count(of: orders, spec: QuerySpec())) ?? -2
        let restoredIndexes = (try? await session.indexes(of: CollectionNamespace(database: "selftest_restore", collection: "orders")).map(\.name)) ?? []
        check("a dump restores into another database, with its indexes",
              restoredOrders == ordersCount && restoredIndexes.contains("orderNumber_1"), "\(restored.status); \(restoredIndexes)")
        check("Operations lists every job, newest first", app.operations.operations.first?.title == "Restore" && app.operations.operations.count >= 7)
        await checkImportingSeveral(app: app, open: open, session: session, window: window, folder: folder)
        await checkCancellingOperations(app: app)
        PasteCollectionsSheet.show(CollectionClipboard(connection: open, namespaces: [customers]), into: open, database: "shop", app: app, over: window)
        check("Paste Collections asks where the copies go", await waitFor { window.attachedSheet != nil })
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        _ = await waitFor { window.attachedSheet == nil }

        // MARK: Indexes
        if let manager = workspace.openIndexes(copied, in: open) {
            _ = await waitFor { !manager.indexes.isEmpty }
            check("the Index Manager lists a collection's indexes", Set(manager.indexes.map(\.name)).isSuperset(of: ["_id_", "email_1"]),
                  manager.indexes.map(\.name).joined(separator: ", "))
            _ = await waitFor { manager.statistics["email_1"]?.size != nil }
            check("and their sizes", manager.statistics["email_1"]?.size != nil)
            manager.add()
            manager.editor?.definition.fields = [IndexDefinition.Field(path: "name", kind: .ascending)]
            let added = await manager.editor?.save() ?? false
            _ = await waitFor { manager.indexes.contains { $0.name == "name_1" } }
            check("an index is added from the Add Index sheet", added && manager.indexes.contains { $0.name == "name_1" }, manager.editor?.problem ?? "")
            if let index = manager.indexes.first(where: { $0.name == "name_1" }) {
                manager.setHidden(index, true)
                _ = await waitFor { manager.indexes.first { $0.name == "name_1" }?.document["hidden"] == .bool(true) }
                check("an index is hidden without rebuilding it", manager.indexes.first { $0.name == "name_1" }?.document["hidden"] == .bool(true))
                // An index named as MongoDB names it keeps that kind of name: it follows the edited fields.
                manager.edit(manager.indexes.first { $0.name == "name_1" } ?? index)
                manager.editor?.definition.fields = [IndexDefinition.Field(path: "name", kind: .descending)]
                let rebuilt = await manager.editor?.save() ?? false
                _ = await waitFor { manager.indexes.contains { $0.name == "name_-1" } }
                let edited = manager.indexes.first { $0.name == "name_-1" }
                check("editing an index's fields drops it and makes it again, keeping its other options",
                      rebuilt && edited?.keys == ["name": .int32(-1)] && edited?.document["hidden"] == .bool(true)
                          && edited?.document["collation"] == nil && !manager.indexes.contains { $0.name == "name_1" },
                      "\(manager.editor?.problem ?? "") \(manager.indexes.map { "\($0.name) \(ShellSyntax.format(.document($0.document)))" })")
            }
            manager.editor = nil
        } else {
            check("the Index Manager opens in a tab", false)
        }

        // MARK: Validation rules
        let rules = ValidationRules(validator: ["$jsonSchema": .document(["bsonType": .string("object"), "required": .array([.string("email")])])])
        do {
            try await session.setValidationRules(rules, on: copied)
            let options = try await session.collections(in: "shop").first { $0.name == copied.collection }?.options ?? [:]
            let failing = try await session.countDocumentsFailing(rules, in: copied)
            check("validation rules are saved, and the documents there pass them", ValidationRules(options: options).validator == rules.validator && failing == 0,
                  "\(failing) failing")
            let refused = try await session.insert(RawDocumentBatch([["name": .string("No Email")]]), into: copied, options: WriteOptions())
            check("a document that fails the rules is refused", refused.writeErrors.first?.error.code == 121, "\(refused)")
            let sample = try await session.aggregate(customers, pipeline: [], limit: 200)
            let schema = ValidationRules(validator: JSONSchemaGenerator.schema(for: sample))
            let schemaFailing = try await session.countDocumentsFailing(schema, in: customers)
            check("a schema made from the documents fits them", schemaFailing == 0, "\(schemaFailing) don't")
        } catch {
            check("validation rules are saved", false, OpenConnection.message(error))
        }
        ValidationRulesSheet.show(copied, connection: open, app: app, over: window)
        check("the Validation Rules sheet opens", await waitFor { window.attachedSheet != nil })
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        _ = await waitFor { window.attachedSheet == nil }

        // MARK: Users and roles
        if let users = workspace.openUsers("shop", in: open), let roles = workspace.openRoles("shop", in: open) {
            let reader = RoleDraft(role: "selftestReader", privileges: [Privilege(resource: .collection(database: "shop", collection: "orders"), actions: ["find"])])
            let roleProblem = await roles.save(reader, original: nil)
            _ = await waitFor { roles.roles.contains { $0.role == "selftestReader" } }
            check("a role is added with its privileges", roleProblem == nil && roles.roles.first { $0.role == "selftestReader" }?.privileges.first?.actions == ["find"],
                  roleProblem ?? "")
            let userProblem = await users.save(UserDraft(user: "selftest", password: "pug-secret", roles: [RoleName(role: "selftestReader", db: "shop")]), original: nil)
            _ = await waitFor { users.users.contains { $0.user == "selftest" } }
            check("a user is added with a role", userProblem == nil && users.users.first { $0.user == "selftest" }?.roles.map(\.role) == ["selftestReader"],
                  userProblem ?? "")
            try? await session.grantRoles([RoleName(role: "read", db: "shop")], toUser: "selftest", in: "shop")
            users.load()
            _ = await waitFor { users.users.first { $0.user == "selftest" }?.roles.count == 2 }
            check("roles are granted to a user", users.users.first { $0.user == "selftest" }?.roles.count == 2)
            let holders = (try? await session.users(withRole: RoleName(role: "selftestReader", db: "shop"), inAllDatabases: false)) ?? []
            check("a role lists the users it's granted to", holders.map(\.user) == ["selftest"])
            try? await session.dropUser("selftest", in: "shop")
            try? await session.dropRole("selftestReader", in: "shop")
            users.load()
            _ = await waitFor { !users.users.contains { $0.user == "selftest" } }
            check("users and roles are dropped", !users.users.contains { $0.user == "selftest" })
        } else {
            check("Manage Users and Manage Roles open in tabs", false)
        }

        // MARK: Server status
        if let status = workspace.openServerStatus(in: open) {
            status.interval = 1
            status.start()
            _ = await waitFor(8) { status.latest != nil }
            check("Server Status reads the server's status", status.latest?.version == InMemoryMongoServer.version, status.chartProblem ?? "")
            _ = await waitFor(8) { !(status.points[.operations] ?? []).isEmpty }
            check("and charts its operations per second", !(status.points[.operations] ?? []).isEmpty)
            status.filter.includesIdle = true
            await status.loadOperations()
            check("Current Operations lists what's running and the idle connections", !status.operations.isEmpty, status.operationsNotice?.text ?? "")
            status.loadInfo(.buildInfo)
            _ = await waitFor { status.infoDocuments[.buildInfo] != nil }
            check("Server Info shows the build", status.infoDocuments[.buildInfo]?["version"] == .string(InMemoryMongoServer.version))
            status.close()
        } else {
            check("Server Status opens in a tab", false)
        }
        if let statistics = try? await session.statistics(of: customers) {
            check("collection statistics count the documents and size the indexes",
                  statistics.count == Int64(customerCount) && statistics.indexSizes.contains { $0.name == "email_1" })
        } else {
            check("collection statistics are read", false)
        }

        // MARK: GridFS
        if let gridFS = workspace.openGridFS("fs", database: "shop", in: open) {
            gridFS.load()
            _ = await waitFor { gridFS.files.count == 3 }
            check("a GridFS bucket lists its files", Set(gridFS.files.map(\.filename)) == ["pug-plush-toy.png", "puggle-care-guide.txt", "harness-size-chart.csv"],
                  gridFS.files.map(\.filename).joined(separator: ", "))
            gridFS.search = GridFSSearch(field: .filename, text: "CARE")
            gridFS.applySearch()
            _ = await waitFor { gridFS.files.count == 1 }
            check("a search finds files by name, ignoring case", gridFS.files.map(\.filename) == ["puggle-care-guide.txt"])
            gridFS.clearSearch()
            let bytes = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 * 7 + 3) })
            do {
                let file = try await gridFS.bucket.upload(bytes, filename: "selftest.bin", metadata: ["contentType": .string("application/octet-stream")])
                let chunkCount = (try? await session.count(of: gridFS.bucket.chunksCollection, spec: QuerySpec(filter: ["files_id": file.id]))) ?? 0
                check("a file is uploaded in chunks", file.length == 300_000 && chunkCount == 2, "\(chunkCount) chunks")
                let back = try await gridFS.bucket.data(of: file)
                check("and reads back byte for byte", back == bytes)
                let downloaded = folder.appendingPathComponent("downloaded.bin")
                try await gridFS.bucket.download(file, to: downloaded)
                check("and downloads to a file", (try? Data(contentsOf: downloaded)) == bytes)
                try await gridFS.bucket.rename(file.id, to: "selftest-renamed.bin")
                try await gridFS.bucket.setMetadata(["contentType": .string("application/x-test"), "by": .string("self-test")], of: file.id)
                gridFS.load()
                _ = await waitFor { gridFS.files.contains { $0.filename == "selftest-renamed.bin" } }
                let renamed = gridFS.files.first { $0.filename == "selftest-renamed.bin" }
                check("a file is renamed and its metadata changed", renamed?.contentType == "application/x-test")
                try await gridFS.bucket.delete(file.id)
                let leftChunks = (try? await session.count(of: gridFS.bucket.chunksCollection, spec: QuerySpec(filter: ["files_id": file.id]))) ?? -1
                gridFS.load()
                _ = await waitFor { gridFS.files.count == 3 }
                check("deleting a file removes it and its chunks", gridFS.files.count == 3 && leftChunks == 0)
            } catch {
                check("a file is uploaded to GridFS", false, OpenConnection.message(error))
            }
        } else {
            check("a GridFS bucket opens in a tab", false)
        }

        // MARK: Cleaning up
        for namespace in [imported, copied] { try? await session.dropCollection(namespace) }
        try? await session.dropDatabase("selftest_restore")
        try? await session.dropDatabase("selftest_many")
        workspace.closeTabs { !tabsBefore.contains($0.id) }
        app.operations.clearFinished()
        await open.loadDatabases()
        await open.database("shop")?.loadCollections()
        check("the tools' tabs close", workspace.tabs.allSatisfy { tabsBefore.contains($0.id) })
    }

    /// Several files in the Import sheet at once: each keeps its own settings, two going into one collection with Drop
    /// First drop it once, and the report lists the files.
    private static func checkImportingSeveral(app: AppModel, open: OpenConnection, session: any MongoSession, window: NSWindow, folder: URL) async {
        let parts = folder.appendingPathComponent("parts.json")
        let moreParts = folder.appendingPathComponent("more parts.json")
        let people = folder.appendingPathComponent("people.csv")
        try? Data("{\"_id\": 1}\n{\"_id\": 2}\n{\"_id\": 3}\n".utf8).write(to: parts)
        try? Data("[{\"_id\": 4}, {\"_id\": 5}]".utf8).write(to: moreParts)
        try? Data("name;age\nAnn;31\nBob;42\n".utf8).write(to: people)
        let partsTarget = CollectionNamespace(database: "selftest_many", collection: "parts")
        _ = try? await session.insert(RawDocumentBatch([["_id": .int32(99)]]), into: partsTarget, options: WriteOptions())
        guard let sheet = ImportSheet.show(connection: open, database: "selftest_many", collection: nil, urls: [parts, moreParts, people], app: app, over: window)
        else {
            check("the Import sheet opens with several files", false)
            return
        }
        check("several files open in the Import sheet as a list, each named for its collection",
              sheet.isMany && sheet.fileRows.map(\.target) == ["parts", "more parts", "people"] && sheet.inputName == "parts.json",
              sheet.fileRows.map(\.target).joined(separator: ", "))
        sheet.selectFile(sheet.files[1].id)
        sheet.collection = "parts"
        sheet.selectFile(sheet.files[2].id)
        check("a file of several is read when it's shown, with its own format", await waitFor(10) { sheet.analysis?.delimiter == ";" } && sheet.kind == .csv,
              sheet.problem ?? "")
        sheet.selectFile(sheet.files[0].id)
        check("…and keeps what was chosen for it while another is shown", sheet.fileRows[1].target == "parts" && sheet.collection == "parts"
              && sheet.inputName == "parts.json")
        sheet.mode = .dropFirst
        // Shown again, the file's start is read again, and Import waits for that as it does for one file.
        check("…and the shown file's start is read before Import can start", await waitFor(10) { !sheet.isReading } && sheet.canImport,
              sheet.problem ?? sheet.manyProblem ?? "")
        let summary = ImportPlanText.summary(sheet.planItems, concurrency: sheet.concurrency)
        check("the sheet says how many go at once: the second file into parts waits for the first, which drops it",
              summary.hasPrefix("3 files, ") && summary.hasSuffix(": 2 at a time, the largest first."), summary)
        sheet.importDocuments()
        guard let operation = app.operations.operations.first, operation.title == "Import 3 files" else {
            check("an import of several files runs in Operations", false, app.operations.operations.first?.title ?? "none")
            return
        }
        _ = await waitFor(30) { !operation.isRunning }
        let stored = (try? await session.count(of: partsTarget, spec: QuerySpec())) ?? -1
        let peopleCount = (try? await session.count(of: CollectionNamespace(database: "selftest_many", collection: "people"), spec: QuerySpec())) ?? -1
        check("an import of several files runs in Operations, and Drop First drops a collection two files share once",
              operation.report?.documents == 7 && stored == 5 && peopleCount == 2, "\(operation.status); parts \(stored), people \(peopleCount)")
        check("…and its report lists the files", operation.partsTitle == "Files"
              && operation.report?.parts.map(\.name) == ["parts.json", "more parts.json", "people.csv"])
        let shown = operation.progress.parts.map { OperationPartText.status($0, unit: operation.unit) }
        check("…and Show Details lists each file with how it ended", operation.hasDetails
              && operation.progress.parts.map(\.name) == ["parts.json", "more parts.json", "people.csv"]
              && shown == ["Done: 3 documents", "Done: 2 documents", "Done: 2 documents"], shown.joined(separator: " | "))
    }

    /// Cancel in Operations: beside one file of several (one waiting never starts, one running ends there and the
    /// others go on), then the whole job.
    private static func checkCancellingOperations(app: AppModel) async {
        let items = (1...3).map { ParallelImport.Item(name: "file \($0).csv", bytes: 1_000, target: "selftest_t\($0)") }
        let operation = app.operations.start("Import 3 files", symbol: "square.and.arrow.down", partsTitle: "Files") { stop, progress in
            try await ParallelImport.run(items, concurrency: ImportConcurrency(maxRunning: 2, byteBudget: 1 << 30), stop: stop, progress: progress) {
                _, _, stop, progress in
                // A file that goes on until it's cancelled.
                var written = 0
                while !stop.isStopped {
                    try await Task.sleep(for: .milliseconds(20))
                    written += 1
                    progress(TransferProgress(documents: written, bytes: 10, expectedBytes: 1_000))
                }
                return TransferReport(documents: written, wasStopped: true)
            }
        }
        let started = await waitFor(10) { operation.progress.parts.count == 3 && operation.progress.parts[0].state == .running }
        check("an import of several in Operations shows its files, two running and one waiting",
              started && operation.progress.parts.map(\.state) == [.running, .running, .waiting(after: nil)],
              "\(operation.progress.parts.map(\.state))")
        operation.cancel(part: 2)
        operation.cancel(part: 0)
        check("…Cancel beside a running file says it's cancelling until it ends",
              OperationPartText.status(operation.progress.parts[0], unit: operation.unit, isCancelling: operation.cancelledParts.contains(0)) == "Cancelling…")
        let ended = await waitFor(10) { operation.progress.parts[0].state == .cancelled(started: true) }
        check("…and it ends there, while the other file goes on and the one cancelled before it started never does",
              ended && operation.isRunning && operation.progress.parts[1].state == .running
                  && operation.progress.parts[2].state == .cancelled(started: false), "\(operation.progress.parts.map(\.state))")
        operation.stop()
        _ = await waitFor(10) { !operation.isRunning }
        let shown = operation.progress.parts.map { OperationPartText.status($0, unit: operation.unit) }
        check("Cancel on the whole job ends the rest, keeping what was written, and every file says how it ended",
              operation.report?.wasStopped == true && operation.status.hasPrefix("Cancelled after ") && operation.status.hasSuffix("(3 of 3 cancelled)")
                  && shown.count == 3 && shown[0].hasPrefix("Cancelled after ") && shown[1].hasPrefix("Cancelled after ")
                  && shown[2] == "Cancelled before it started", "\(operation.status) | \(shown.joined(separator: " | "))")
        app.operations.remove(operation)
    }

    /// Runs a job through Operations, as the app's sheets do, and waits for it to end.
    private static func runJob(_ app: AppModel, _ title: String, _ work: @escaping OperationsModel.Work) async -> OperationsModel.Operation {
        let operation = app.operations.start(title, symbol: "gearshape", work: work)
        _ = await waitFor(30) { !operation.isRunning }
        return operation
    }
}
#endif
