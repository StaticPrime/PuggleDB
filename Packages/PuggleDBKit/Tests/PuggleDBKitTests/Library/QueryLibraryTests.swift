import Foundation
import Testing
@testable import PuggleDBKit

/// Saved queries in folders, the query history, and their files.
@Suite("Saved queries and history")
struct QueryLibraryTests {
    private let target = QueryTarget(connectionID: ConnectionProfile.ID(UUID()), connectionName: "Pug Shop", database: "shop", collection: "orders")

    private func temporaryFile(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDBTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(name)
    }

    @Test("Saving a query with the same ID replaces it and marks it changed")
    func savingReplaces() {
        var library = QueryLibrary()
        let created = Date(timeIntervalSince1970: 1_800_000_000)
        var query = SavedQuery(name: "Big orders", body: .find(QueryText(filter: "{ total: { $gt: 100 } }")), target: target, created: created)
        library.save(query)
        query.body = .find(QueryText(filter: "{ total: { $gt: 500 } }"))
        library.save(query, now: created.addingTimeInterval(60))
        #expect(library.queries.count == 1)
        #expect(library[query.id]?.modified == created.addingTimeInterval(60))
        #expect(library[query.id]?.created == created)
    }

    @Test("Duplicates and new folders never repeat a name beside them")
    func names() {
        var library = QueryLibrary()
        let query = SavedQuery(name: "Totals", body: .script("db.orders.countDocuments()"))
        library.save(query)
        let copy = library.duplicate(query.id)
        let second = library.duplicate(query.id)
        #expect(copy?.name == "Totals copy" && second?.name == "Totals copy 2")
        #expect(library.addFolder(named: "Reports").name == "Reports")
        #expect(library.addFolder(named: "Reports").name == "Reports 2")
    }

    @Test("Removing a folder moves what was in it up a level: catches saved queries lost with their folder")
    func removingFolders() {
        var library = QueryLibrary()
        let outer = library.addFolder(named: "Outer")
        let inner = library.addFolder(named: "Inner", in: outer.id)
        let query = SavedQuery(name: "Deep", folderID: inner.id, body: .script("1"))
        library.save(query)
        library.removeFolder(inner.id)
        #expect(library[query.id]?.folderID == outer.id)
        #expect(library.folders.map(\.name) == ["Outer"])
        #expect(library.queries(within: outer.id).map(\.name) == ["Deep"])
    }

    @Test("Search looks in names, text and targets, ignoring case, within a folder and its folders")
    func searching() {
        var library = QueryLibrary()
        let folder = library.addFolder(named: "Reports")
        let sub = library.addFolder(named: "Monthly", in: folder.id)
        library.save(SavedQuery(name: "Revenue", folderID: sub.id, body: .aggregation(AggregationQuery(stages: [PipelineStage(operatorName: "$group", body: "{ _id: \"$month\" }")])), target: target))
        library.save(SavedQuery(name: "Pugs", body: .find(QueryText(filter: "{ breed: \"Pug\" }"))))
        #expect(library.search("revenue").map(\.name) == ["Revenue"])
        #expect(library.search("$MONTH").map(\.name) == ["Revenue"])
        #expect(library.search("pug shop").map(\.name) == ["Revenue"])
        #expect(library.search("", within: folder.id).map(\.name) == ["Revenue"])
        #expect(library.search("", kind: .find).map(\.name) == ["Pugs"])
    }

    @Test("History keeps the newest first, moves a repeated run to the top, and keeps at most its limit")
    func history() {
        var history = QueryHistory()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        history.record(.find(QueryText(filter: "{ a: 1 }")), target: target, at: start)
        history.record(.find(QueryText(filter: "{ b: 1 }")), target: target, at: start.addingTimeInterval(1))
        history.record(.find(QueryText(filter: "{ a: 1 }")), target: target, at: start.addingTimeInterval(2))
        #expect(history.entries.map(\.body.text) == ["{ a: 1 }", "{ b: 1 }"])
        var elsewhere = target
        elsewhere.collection = "customers"
        history.record(.find(QueryText(filter: "{ a: 1 }")), target: elsewhere, at: start.addingTimeInterval(3))
        #expect(history.entries.count == 3)
        #expect(history.entries(collection: "orders").count == 2)
        #expect(history.entries(matching: "B:").map(\.body.text) == ["{ b: 1 }"])
        for index in 0..<(QueryHistory.limit + 10) {
            history.record(.script("print(\(index))"), target: target, at: start.addingTimeInterval(Double(10 + index)))
        }
        #expect(history.entries.count == QueryHistory.limit)
        #expect(history.entries.first?.body == .script("print(\(QueryHistory.limit + 9))"))
        history.clear()
        #expect(history.entries.isEmpty)
    }

    @Test("A library saves and reads back, every kind of query included")
    func roundTrip() throws {
        let url = temporaryFile("Queries.json")
        let store = LibraryFileStore.savedQueries(at: url)
        var library = QueryLibrary()
        let folder = library.addFolder(named: "Reports")
        library.save(SavedQuery(name: "Find", folderID: folder.id, body: .find(QueryText(filter: "{ at: ISODate(\"2026-01-01T00:00:00Z\") }", sort: "{ at: -1 }", limit: "5")), target: target,
                                created: Date(timeIntervalSince1970: 1_800_000_000)))
        library.save(SavedQuery(name: "Pipeline", body: .aggregation(AggregationQuery(stages: [PipelineStage(operatorName: "$limit", body: "5", isEnabled: false, name: "Few")],
                                                                                        options: AggregateOptions(allowDiskUse: true))),
                                created: Date(timeIntervalSince1970: 1_800_000_001)))
        library.save(SavedQuery(name: "Script", body: .script("use shop\ndb.orders.find()"), created: Date(timeIntervalSince1970: 1_800_000_002)))
        try store.save(library)
        let loaded = LibraryFileStore.savedQueries(at: url).load()
        #expect(loaded.problem == nil)
        #expect(loaded.contents == library)
    }

    @Test("A history file that can't be read, or comes from a newer version, is kept aside, never overwritten")
    func unreadableFiles() throws {
        let url = temporaryFile("History.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        let result = LibraryFileStore.history(at: url).load()
        #expect(result.contents == nil && result.problem?.contains("couldn’t be read") == true)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        try Data(#"{"schemaVersion": 99, "contents": {"entries": []}}"#.utf8).write(to: url)
        #expect(LibraryFileStore.history(at: url).load().problem?.contains("newer version") == true)
        let kept = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        #expect(kept.filter { $0.hasPrefix("History.unreadable-") }.count >= 1)
    }
}
