import Foundation
import Testing
@testable import PuggleDBKit

/// MongoDB's transfers with collections and databases whose names differ only in how an accent is written: each is its
/// own, as the server has it. (The in-memory server keeps such names as one, so copies and restores of them are
/// checked live, in `LiveEquivalentNamesTests`.)
@Suite("MongoDB transfers: names that differ only in how an accent is written", .timeLimit(.minutes(1)))
struct MongoEquivalentNamesTests {
    static let composed = EquivalentNames.composed
    static let decomposed = EquivalentNames.decomposed

    @Test("Collections and databases whose names differ only in how an accent is written are two: catches a set of collections, or a dictionary by collection, holding one")
    func namespaces() {
        let one = CollectionNamespace(database: "shop", collection: Self.composed)
        let other = CollectionNamespace(database: "shop", collection: Self.decomposed)
        #expect(one != other)
        #expect(Set([one, other, one]).count == 2)
        #expect(CollectionNamespace(database: Self.composed, collection: "x") != CollectionNamespace(database: Self.decomposed, collection: "x"))
        #expect(Dictionary([(one, 1), (other, 2)], uniquingKeysWith: { first, _ in first })[other] == 2)
    }

    @Test("An export of two collections whose names differ only in how an accent is written reads both: catches the second taken for a repeat and left out")
    func exportsBoth() {
        let sources = [Self.composed, Self.decomposed, Self.composed].map { CollectionNamespace(database: "shop", collection: $0) }
        let read = ExportSource.collections(sources).readSources.compactMap(\.namespace)
        #expect(EquivalentNames.bytes(read.map(\.collection)) == EquivalentNames.bytes([Self.composed, Self.decomposed]))
    }

    @Test("A saved copy task keeps the new names of two collections whose names differ only in how an accent is written: catches the second’s new name written over the first’s")
    func copyTaskRenames() throws {
        let sources = [Self.composed, Self.decomposed].map { CollectionNamespace(database: "shop", collection: $0) }
        let task = CopyTask(sourceConnectionID: TaskTest.id("local"), targetConnectionID: TaskTest.id("local"), sources: sources, targetDatabase: "archive",
                            renames: [sources[0]: "one", sources[1]: "other"])
        let read = try JSONDecoder().decode(CopyTask.self, from: JSONEncoder().encode(task))
        #expect(read == task)
        #expect(read.renames[sources[0]] == "one" && read.renames[sources[1]] == "other")
    }

    @Test("A copy task saved before renames were kept by collection reads its renames, and a task saved now keeps them where older versions look: catches a rename lost either way")
    func copyTaskOlderRenames() throws {
        let orders = CollectionNamespace(database: "shop", collection: "orders")
        let task = CopyTask(sourceConnectionID: TaskTest.id("local"), targetConnectionID: TaskTest.id("local"), sources: [orders], targetDatabase: "archive",
                            renames: [orders: "orders_2026"])
        var saved = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(task)) as? [String: Any])
        #expect(saved["renames"] as? [String: String] == ["shop.orders": "orders_2026"])
        saved["renamedCollections"] = nil
        let older = try JSONDecoder().decode(CopyTask.self, from: JSONSerialization.data(withJSONObject: saved))
        #expect(older == task)
    }

    @Test("A dump of two databases whose names differ only in how an accent is written lists both: catches the second database's collections shown under the first")
    func dumpDatabases() {
        let collections = [Self.composed, Self.decomposed].map {
            DumpFolder.Collection(database: $0, name: "orders", documentsFile: nil, metadata: nil, bytes: 0)
        }
        let folder = DumpFolder(url: URL(fileURLWithPath: "/dump"), collections: collections)
        #expect(EquivalentNames.bytes(folder.databases) == EquivalentNames.bytes([Self.composed, Self.decomposed]))
    }

    @Test("A dump’s collections whose names differ only in how an accent is written have IDs of their own: catches the sheet’s list taking two for one")
    func dumpCollectionIDs() {
        let collections = [Self.composed, Self.decomposed].map {
            DumpFolder.Collection(database: "shop", name: $0, documentsFile: nil, metadata: nil, bytes: 0)
        }
        #expect(collections[0].id != collections[1].id)
        #expect(Set(collections.map(\.id)).count == 2)
    }

    @Test("A CSV export has a column for each field whose name differs from another only in how an accent is written, nested ones too, each with its own value: catches the second field left out")
    func csvExportFields() {
        let inner: BSONDocument = [Self.composed: .int32(3), Self.decomposed: .int32(4)]
        let document: BSONDocument = [Self.composed: .int32(1), Self.decomposed: .int32(2), "a": .document(inner)]
        let paths = [Self.composed, Self.decomposed, "a." + Self.composed, "a." + Self.decomposed]
        #expect(EquivalentNames.bytes(FieldScan.paths(in: [document])) == EquivalentNames.bytes(paths))
        let text = ExportPreview.text(for: [document], format: .csv(CSVExportOptions()))
        #expect(EquivalentNames.same(text, paths.joined(separator: ",") + "\n1,2,3,4\n"), "\(text)")
    }

    @Test("A CSV file’s columns whose names differ only in how an accent is written import as two fields, nested ones too: catches the second renamed with _2, or put into the first")
    func csvImportFields() throws {
        let names = [Self.composed, Self.decomposed, "a." + Self.composed, "a." + Self.decomposed]
        let analysis = try CSVAnalyzer.analyze(.text(names.joined(separator: ",") + "\n1,2,3,4\n"), options: CSVImportOptions(), limit: 10, chunkSize: 64)
        #expect(EquivalentNames.bytes(analysis.columns.map(\.name)) == EquivalentNames.bytes(names))
        let document = try #require(analysis.documents.first)
        #expect(EquivalentNames.bytes(document.keys) == EquivalentNames.bytes([Self.composed, Self.decomposed, "a"]))
        #expect(document[Self.composed] == .int32(1) && document[Self.decomposed] == .int32(2))
        guard case .document(let inner)? = document["a"] else {
            Issue.record("“a” isn’t an embedded document: \(document)")
            return
        }
        #expect(EquivalentNames.bytes(inner.keys) == EquivalentNames.bytes([Self.composed, Self.decomposed]))
        #expect(inner[Self.composed] == .int32(3) && inner[Self.decomposed] == .int32(4))
    }
}
