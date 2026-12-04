import Foundation
import Testing
@testable import PuggleDBKit

/// Dumps and restores, copies and exports against a real standalone (`PUGGLEDB_LIVE_URI`) of collections and databases
/// whose names differ only in how an accent is written: MongoDB keeps them apart, and so must each transfer. Each test
/// works in databases of its own and drops them.
@Suite("Live: transfers of names that differ only in how an accent is written", .enabled(if: Live.plainURI != nil), .timeLimit(.minutes(3)))
struct LiveEquivalentNamesTests {
    static let composed = EquivalentNames.composed
    static let decomposed = EquivalentNames.decomposed

    /// Runs `body` with a session and the databases named, then drops them.
    private func withDatabases(_ names: [String], _ body: (any MongoSession) async throws -> Void) async throws {
        let session = try await Live.connect(Live.plainURI ?? "") { $0.appName = "PuggleDB Live" }
        do {
            try await body(session)
        } catch {
            for name in names { try? await session.dropDatabase(name) }
            await session.disconnect()
            throw error
        }
        for name in names { try await session.dropDatabase(name) }
        await session.disconnect()
    }

    /// Makes a collection holding `count` documents.
    private func make(_ namespace: CollectionNamespace, count: Int, on session: any MongoSession) async throws {
        _ = try await session.runCommand(["create": .string(namespace.collection)], on: namespace.database)
        let result = try await session.insert(try RawDocumentBatch(TransferTest.numbered(count)), into: namespace, options: WriteOptions())
        #expect(result.writeErrors.isEmpty)
    }

    /// The database's collections as "name=documents" (a view as "name→its collection"), in the order of their bytes.
    private func contents(_ database: String, on session: any MongoSession) async throws -> [String] {
        var result: [String] = []
        for info in try await session.collections(in: database) where !info.isSystem {
            if info.kind == .view, case .string(let viewOn)? = info.options["viewOn"] {
                result.append(info.name + "→" + viewOn)
            } else {
                let count = try await session.count(of: CollectionNamespace(database: database, collection: info.name), spec: QuerySpec())
                result.append(info.name + "=\(count)")
            }
        }
        return result.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    /// Two collections whose names differ only in how an accent is written, with 2 and 3 documents, and a view on each.
    private func makeSource(_ database: String, on session: any MongoSession) async throws -> [CollectionNamespace] {
        let one = CollectionNamespace(database: database, collection: Self.composed)
        let other = CollectionNamespace(database: database, collection: Self.decomposed)
        try await make(one, count: 2, on: session)
        try await make(other, count: 3, on: session)
        for (view, collection) in [("on " + Self.composed, Self.composed), ("on " + Self.decomposed, Self.decomposed)] {
            _ = try await session.runCommand(["create": .string(view), "viewOn": .string(collection), "pipeline": .array([])], on: database)
        }
        return [one, other] + ["on " + Self.composed, "on " + Self.decomposed].map { CollectionNamespace(database: database, collection: $0) }
    }

    /// The source's contents: each collection with its documents, each view on its own collection.
    static var expected: [String] {
        ["e" + "\u{301}=3", "on e" + "\u{301}→e" + "\u{301}", "on \u{E9}→\u{E9}", "\u{E9}=2"].sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    @Test("A dump of two collections whose names differ only in how an accent is written, and views on them, restores each as it was: catches one left out, refused as a repeat, or a view moved onto the other")
    func dumpAndRestore() async throws {
        let (source, restored) = (Live.uniqueDatabase(), Live.uniqueDatabase())
        try await withDatabases([source, restored]) { session in
            let sources = try await makeSource(source, on: session)
            #expect(EquivalentNames.bytes(try await contents(source, on: session)) == EquivalentNames.bytes(Self.expected))
            let folder = try TransferTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let exported = try await ExportJob(source: .collections(sources), format: .bsonDump, destination: .folder(folder)).run(session: session)
            #expect(exported.issues.isEmpty && exported.documents == 5, "\(exported.documents) documents, \(exported.issues)")
            let dump = try DumpFolder.read(folder)
            let items = dump.collections.map { DumpImportJob.Item(source: $0, target: CollectionNamespace(database: restored, collection: $0.name)) }
            let report = try await DumpImportJob(items: items).run(session: session)
            #expect(report.issues.isEmpty && report.documents == 5, "\(report.documents) documents, \(report.issues)")
            #expect(EquivalentNames.bytes(try await contents(restored, on: session)) == EquivalentNames.bytes(Self.expected))
        }
    }

    @Test("Two collections whose names differ only in how an accent is written, and views on them, are each copied and exported: catches one left out, or a view moved onto the other")
    func copyAndExport() async throws {
        let (source, target) = (Live.uniqueDatabase(), Live.uniqueDatabase())
        try await withDatabases([source, target]) { session in
            let sources = try await makeSource(source, on: session)
            let pasted = try await CollectionsCopy(sources: sources, targetDatabase: target).run(from: session, to: session)
            #expect(pasted.issues.isEmpty && pasted.documents == 5, "\(pasted.documents) documents, \(pasted.issues)")
            #expect(EquivalentNames.bytes(try await contents(target, on: session)) == EquivalentNames.bytes(Self.expected))

            let folder = try TransferTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let exported = try await ExportJob(source: .collections(Array(sources.prefix(2))), format: .json(JSONExportOptions()), destination: .folder(folder)).run(session: session)
            #expect(exported.issues.isEmpty && exported.documents == 5, "\(exported.documents) documents, \(exported.issues)")
            #expect(try TransferTest.fileNames(in: folder).count == 2)
        }
    }

    /// A runner that gives each connection ID its session.
    private func runner(_ sessions: [ConnectionProfile.ID: any MongoSession]) -> TaskRunner {
        TaskRunner(sessions: { id in
            guard let session = sessions[id] else { throw TaskRunner.MissingConnection(id) }
            return session
        }, calendar: TaskTest.newYork, now: { TaskTest.runTime })
    }

    @Test("A copy task renames only the collection it gives a new name, of two whose names differ only in how an accent is written: catches both pasted under that name and the run refused")
    func copyTask() async throws {
        let (source, target) = (Live.uniqueDatabase(), Live.uniqueDatabase())
        try await withDatabases([source, target]) { session in
            let sources = Array(try await makeSource(source, on: session).prefix(2))
            let id = ConnectionProfile.ID(UUID())
            let task = TaskDefinition(name: "Copy", job: .copy(CopyTask(sourceConnectionID: id, targetConnectionID: id, sources: sources, targetDatabase: target,
                                                                        renames: [sources[0]: "renamed"])))
            let run = await runner([id: session]).run(task, scheduled: false)
            #expect(run.outcome == .succeeded && run.documents == 5, "\(run.outcome), \(run.issues)")
            let expected = [Self.decomposed + "=3", "renamed=2"].sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            #expect(EquivalentNames.bytes(try await contents(target, on: session)) == EquivalentNames.bytes(expected))
        }
    }

    @Test("Collections from two databases whose names differ only in how an accent is written are each found and copied: catches the second database's collections looked for in the first's list")
    func twoDatabases() async throws {
        let prefix = Live.uniqueDatabase()
        let (one, other, target) = (prefix + "_" + Self.composed, prefix + "_" + Self.decomposed, prefix + "_t")
        try await withDatabases([one, other, target]) { session in
            try await make(CollectionNamespace(database: one, collection: "x"), count: 1, on: session)
            try await make(CollectionNamespace(database: other, collection: "y"), count: 2, on: session)
            let sources = [CollectionNamespace(database: one, collection: "x"), CollectionNamespace(database: other, collection: "y")]
            let pasted = try await CollectionsCopy(sources: sources, targetDatabase: target).run(from: session, to: session)
            #expect(pasted.issues.isEmpty && pasted.documents == 3, "\(pasted.documents) documents, \(pasted.issues)")
            #expect(try await contents(target, on: session) == ["x=1", "y=2"])
        }
    }

    @Test("A CSV whose columns differ only in how an accent is written imports as two fields, nested ones too, and exports back as the same columns: catches a field renamed, merged or left out")
    func csvFields() async throws {
        let database = Live.uniqueDatabase()
        try await withDatabases([database]) { session in
            let namespace = CollectionNamespace(database: database, collection: "people")
            let text = ["_id", Self.composed, Self.decomposed, "a." + Self.composed, "a." + Self.decomposed].joined(separator: ",") + "\n1,2,3,4,5\n"
            let imported = try await ImportJob(input: .text(text), format: .csv, target: namespace).run(session: session)
            #expect(imported.documents == 1 && imported.issues.isEmpty, "\(imported.issues)")
            let folder = try TransferTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appendingPathComponent("people.csv")
            let exported = try await ExportJob(source: .collection(namespace), format: .csv(CSVExportOptions()), destination: .file(file)).run(session: session)
            #expect(exported.documents == 1 && exported.issues.isEmpty, "\(exported.issues)")
            let written = try String(contentsOf: file, encoding: .utf8)
            #expect(EquivalentNames.same(written, text), "\(written)")
        }
    }
}
