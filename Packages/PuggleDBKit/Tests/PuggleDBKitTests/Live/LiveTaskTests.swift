import Foundation
import Testing
@testable import PuggleDBKit

/// Export and copy tasks against a real standalone (`PUGGLEDB_LIVE_URI`), run as the app runs them: by connection
/// IDs the runner turns into sessions. Each test works in databases of its own and drops them.
@Suite("Live: tasks", .enabled(if: Live.plainURI != nil), .timeLimit(.minutes(3)))
struct LiveTaskTests {
    private var uri: String { Live.plainURI ?? "" }

    /// Runs `body` with `count` sessions (each a connection of its own) and fresh database names, then drops the
    /// databases and disconnects.
    private func withSessions(_ count: Int, databases: Int, _ body: ([any MongoSession], [String]) async throws -> Void) async throws {
        var sessions: [any MongoSession] = []
        for _ in 0..<count { sessions.append(try await Live.connect(uri) { $0.appName = "PuggleDB Live" }) }
        let names = (0..<databases).map { _ in Live.uniqueDatabase() }
        do {
            try await body(sessions, names)
        } catch {
            for name in names { try? await sessions[0].dropDatabase(name) }
            for session in sessions { await session.disconnect() }
            throw error
        }
        for name in names { try await sessions[0].dropDatabase(name) }
        for session in sessions { await session.disconnect() }
    }

    /// A runner that gives each connection ID its session.
    private func runner(_ sessions: [ConnectionProfile.ID: any MongoSession]) -> TaskRunner {
        TaskRunner(sessions: { id in
            guard let session = sessions[id] else { throw TaskRunner.MissingConnection(id) }
            return session
        }, calendar: TaskTest.newYork, now: { TaskTest.runTime })
    }

    private func insert(_ documents: [BSONDocument], into namespace: CollectionNamespace, on session: any MongoSession) async throws {
        let result = try await session.insert(try RawDocumentBatch(documents), into: namespace, options: WriteOptions())
        #expect(result.writeErrors.isEmpty)
    }

    @Test("A query export task writes a dated file of its results from a real server, and the run says what it wrote")
    func exportTask() async throws {
        try await withSessions(1, databases: 1) { sessions, databases in
            let orders = CollectionNamespace(database: databases[0], collection: "orders")
            try await insert(TransferTest.numbered(120), into: orders, on: sessions[0])
            let folder = try TransferTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let id = ConnectionProfile.ID(UUID())
            let export = TaskDefinition(name: "Late orders", job: .export(ExportTask(
                connectionID: id, source: .query(orders, QueryText(filter: "{ n: { $gt: 100 } }", sort: "{ n: 1 }")), format: .json(JSONExportOptions(flavor: .canonical)),
                destination: try TaskTest.location(folder.appendingPathComponent("orders.json"), bookmarksFolder: true), datesFileNames: true
            )))
            let log = ProgressLog()
            let run = await runner([id: sessions[0]]).run(export, scheduled: true, progress: log.callback)
            #expect(run.outcome == .succeeded)
            #expect(run.documents == 20 && run.failed == 0 && run.issues.isEmpty)
            let file = folder.appendingPathComponent("orders 2026-11-28 03.00.json")
            #expect(run.outputPath.map { URL(fileURLWithPath: $0).lastPathComponent } == file.lastPathComponent)
            #expect(try ImportPreview.read(.file(file), format: .json, limit: 1_000).documents == TransferTest.numbered(20, from: 101))
            #expect(log.all.first?.expectedDocuments == 20 && log.last?.documents == 20)
        }
    }

    @Test("A copy task copies collections between two connections to a real server, with a rename, the indexes and the options: catches a rename or a validator lost on the way")
    func copyTask() async throws {
        try await withSessions(2, databases: 2) { sessions, databases in
            let (source, target) = (databases[0], databases[1])
            let validator: BSONDocument = ["n": .document(["$type": .string("int")])]
            _ = try await sessions[0].runCommand(["create": .string("orders"), "validator": .document(validator)], on: source)
            try await insert(TransferTest.numbered(300), into: CollectionNamespace(database: source, collection: "orders"), on: sessions[0])
            try await sessions[0].createIndexes([["key": .document(["name": .int32(1)]), "name": .string("name_1"), "unique": .bool(true)]],
                                                on: CollectionNamespace(database: source, collection: "orders"))
            try await insert([["_id": .int32(1), "name": .string("Ada")]], into: CollectionNamespace(database: source, collection: "people"), on: sessions[0])

            let (from, to) = (ConnectionProfile.ID(UUID()), ConnectionProfile.ID(UUID()))
            let copy = TaskDefinition(name: "Archive", job: .copy(CopyTask(
                sourceConnectionID: from, targetConnectionID: to,
                sources: [CollectionNamespace(database: source, collection: "orders"), CollectionNamespace(database: source, collection: "people")],
                targetDatabase: target, renames: [CollectionNamespace(database: source, collection: "orders"): "orders_2026"]
            )))
            let run = await runner([from: sessions[0], to: sessions[1]]).run(copy, scheduled: false)
            #expect(run.outcome == .succeeded)
            #expect(run.documents == 301 && run.issues.isEmpty && !run.wasScheduled)

            let copied = CollectionNamespace(database: target, collection: "orders_2026")
            let collections = try await sessions[1].collections(in: target).filter { !$0.isSystem }
            #expect(collections.map(\.name).sorted() == ["orders_2026", "people"])
            #expect(collections.first { $0.name == "orders_2026" }?.options["validator"] == .document(validator))
            #expect(try await sessions[1].indexes(of: copied).map(\.name).sorted() == ["_id_", "name_1"])
            #expect(try await sessions[1].count(of: copied, spec: QuerySpec()) == 300)

            // Again, appending: every _id is there, so all are skipped.
            let again = await runner([from: sessions[0], to: sessions[1]]).run(copy, scheduled: true)
            #expect(again.outcome == .succeeded && again.documents == 0 && again.skipped == 301)
        }
    }
}
