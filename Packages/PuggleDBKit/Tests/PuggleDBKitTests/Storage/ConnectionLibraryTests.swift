import Foundation
import Testing
@testable import PuggleDBKit

/// Saved connections: the library's folders and moves, the file on disk, and secrets kept out of it.
@Suite("Saved connections")
struct ConnectionLibraryTests {
    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDBTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("Connections.json")
    }

    private func connection(_ name: String, folder: UUID? = nil) -> SavedConnection {
        SavedConnection(mongoDB: ConnectionProfile(id: ConnectionProfile.ID(UUID()), name: name), folderID: folder)
    }

    @Test("A library saves and reads back, folders and all")
    func roundTrip() throws {
        let url = temporaryFile()
        let store = ConnectionLibraryStore(fileURL: url)
        let folder = ConnectionFolder(name: "Staging")
        var library = ConnectionLibrary(folders: [folder], connections: [connection("Local"), connection("Shop", folder: folder.id)])
        library.connections[0].mongoDB.lastConnectedAt = Date(timeIntervalSince1970: 1_800_000_000)
        try store.save(library)
        let loaded = ConnectionLibraryStore(fileURL: url).load()
        #expect(loaded.problem == nil)
        #expect(loaded.library == library)
    }

    @Test("A file that can't be read is kept aside, never overwritten: catches saved connections lost to a bad file")
    func unreadableFileKeptAside() throws {
        let url = temporaryFile()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        let result = ConnectionLibraryStore(fileURL: url).load()
        #expect(result.library.connections.isEmpty)
        #expect(result.problem != nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        let kept = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        #expect(kept.contains { $0.hasPrefix("Connections.unreadable-") })
    }

    @Test("A file from a newer version is kept aside too")
    func newerFileKeptAside() throws {
        let url = temporaryFile()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"schemaVersion": 99, "folders": [], "connections": []}"#.utf8).write(to: url)
        let result = ConnectionLibraryStore(fileURL: url).load()
        #expect(result.problem?.contains("newer version") == true)
    }

    @Test("Connections of a kind this version can't open yet (coming soon, or unknown) are kept and written back: catches a newer version's connections lost",
          arguments: ["postgresql", "someFutureKind"])
    func unknownKindsKept(_ kind: String) throws {
        let url = temporaryFile()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let json = #"{"schemaVersion": 1, "folders": [], "connections": [{"kind": "\#(kind)", "\#(kind)": {"host": "warehouse.example.com", "name": "Warehouse"}}]}"#
        try Data(json.utf8).write(to: url)
        let store = ConnectionLibraryStore(fileURL: url)
        var library = store.load().library
        #expect(library.connections.isEmpty)
        library.save(connection("Local"))
        try store.save(library)
        let written = try String(contentsOf: url, encoding: .utf8)
        #expect(written.contains("Warehouse") && written.contains("warehouse.example.com") && written.contains(kind))
        #expect(written.contains("Local"))
    }

    @Test("The file never holds a password")
    func noSecretsOnDisk() throws {
        let url = temporaryFile()
        let store = ConnectionLibraryStore(fileURL: url)
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()), name: "Shop")
        profile.auth = Authentication(mechanism: .scramSHA256, username: "pug")
        try store.save(ConnectionLibrary(connections: [SavedConnection(mongoDB: profile)]))
        let written = try String(contentsOf: url, encoding: .utf8)
        #expect(!written.lowercased().contains("password\":"))
    }

    @Test("Removing a folder moves what was in it up a level")
    func removingFolders() {
        let outer = ConnectionFolder(name: "Outer")
        let inner = ConnectionFolder(name: "Inner", parentID: outer.id)
        var library = ConnectionLibrary(folders: [outer, inner], connections: [connection("A", folder: inner.id)])
        library.removeFolder(inner.id)
        #expect(library.folders.map(\.name) == ["Outer"])
        #expect(library.connections.first?.folderID == outer.id)
        #expect(library.folder(outer.id, isInside: outer.id))
        #expect(!library.folder(nil, isInside: outer.id))
    }

    @Test("A folder's contents are its folders then its connections, each by name")
    func contents() {
        var library = ConnectionLibrary(connections: [connection("b"), connection("A"), connection("c")])
        library.folders = [ConnectionFolder(name: "Zoo"), ConnectionFolder(name: "apes")]
        let contents = library.contents(of: nil)
        #expect(contents.folders.map(\.name) == ["apes", "Zoo"])
        #expect(contents.connections.map(\.name) == ["A", "b", "c"])
    }

    @Test("New names never repeat an existing one")
    func unusedNames() {
        let library = ConnectionLibrary(connections: [connection("New Connection"), connection("New Connection 2")])
        #expect(library.unusedName("New Connection") == "New Connection 3")
        #expect(library.unusedName("Other") == "Other")
    }

    @Test("Secrets in memory: saved, read back, copied and deleted")
    func memorySecrets() async throws {
        // Through the protocol, the way the app uses a store.
        let store: any SecretStore = MemorySecretStore()
        let id = ConnectionProfile.ID(UUID())
        let copy = ConnectionProfile.ID(UUID())
        try await store.setSecrets(ConnectionSecrets(password: "pug"), for: id)
        #expect(try await store.secrets(for: id).password == "pug")
        try await store.copySecrets(from: id, to: copy)
        #expect(try await store.secrets(for: copy).password == "pug")
        try await store.deleteSecrets(for: id)
        #expect(try await store.secrets(for: id).password == nil)
    }

    @Test("Printing secrets never shows them")
    func secretsArentPrinted() {
        let secrets = ConnectionSecrets(password: "hunter2", clientCertificate: Data([1, 2, 3]), clientCertificatePassword: "p12")
        let text = "\(secrets) \(String(reflecting: secrets))"
        #expect(!text.contains("hunter2") && !text.contains("p12\""))
    }
}

/// Field paths and showing values.
@Suite("Values")
struct ValueDisplayTests {
    private let document: BSONDocument = [
        "_id": .int32(1),
        "name": .string("Pug"),
        "address": .document(["city": .string("Paris"), "zip": .string("75001")]),
        "items": .array([.document(["sku": .string("a"), "qty": .int32(2)]), .document(["sku": .string("b")])]),
    ]

    @Test("Values are found by path, through objects and arrays")
    func valueAtPath() {
        #expect(document.value(at: FieldPath(["address", "city"])) == .string("Paris"))
        #expect(document.value(at: FieldPath(dotted: "items.1.sku")) == .string("b"))
        #expect(document.value(at: FieldPath(dotted: "items.5.sku")) == nil)
        #expect(document.value(at: FieldPath(dotted: "name.first")) == nil)
    }

    @Test("Setting a value keeps the field's place; a new field goes at the end of its object")
    func settingValues() throws {
        let changed = try #require(document.setting(.string("Lyon"), at: FieldPath(dotted: "address.city")))
        #expect(changed.keys == document.keys)
        #expect(changed.value(at: FieldPath(dotted: "address.city")) == .string("Lyon"))
        let added = try #require(document.setting(.bool(true), at: FieldPath(dotted: "items.0.gift")))
        #expect(added.value(at: FieldPath(dotted: "items.0.gift")) == .bool(true))
        #expect(document.setting(.int32(1), at: FieldPath(dotted: "name.first")) == nil)
    }

    @Test("Removing and renaming fields")
    func removingAndRenaming() throws {
        let removed = try #require(document.removing(at: FieldPath(dotted: "items.0")))
        #expect(removed.value(at: FieldPath(dotted: "items"))?.arrayValue?.count == 1)
        let renamed = try #require(document.renaming("name", to: "nickname"))
        #expect(renamed.keys == ["_id", "nickname", "address", "items"])
        #expect(document.renaming("name", to: "address") == nil)
    }

    @Test("Renaming matches names byte for byte: catches \"é\" written two ways treated as one field")
    func renamingMatchesBytes() throws {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        let document: BSONDocument = [composed: .int32(1), "b": .int32(2)]
        #expect(document.renaming(decomposed, to: "c") == nil)
        let renamed = try #require(document.renaming(composed, to: decomposed))
        #expect(renamed.keys.map { Array($0.utf8) } == [Array(decomposed.utf8), Array("b".utf8)])
        #expect(renamed[decomposed] == .int32(1) && renamed[composed] == nil)
    }

    @Test("A query path leaves out array positions, so it matches inside any element")
    func queryPaths() {
        #expect(FieldPath(dotted: "items.1.sku").withoutArrayIndexes(in: document).dotted == "items.sku")
        #expect(FieldPath(dotted: "address.city").withoutArrayIndexes(in: document).dotted == "address.city")
    }

    @Test("Cells summarize objects and arrays, and keep strings bare and on one line")
    func cellText() {
        #expect(BSONValue.document(["a": .int32(1), "b": .int32(2)]).cellText() == "{ 2 fields }")
        #expect(BSONValue.array([.int32(1)]).cellText() == "[ 1 element ]")
        #expect(BSONValue.string("two\nlines").cellText() == "two lines")
        #expect(BSONValue.int64(5).cellText() == "NumberLong(5)")
        #expect(BSONValue.string(String(repeating: "x", count: 400)).cellText(limit: 10).count == 11)
    }

    @Test("Table columns are every top-level field in the order first seen, _id first")
    func tableColumns() {
        let columns = TableColumns.keys(of: [["b": .int32(1), "_id": .int32(1)], ["a": .int32(1), "b": .int32(2)]])
        #expect(columns == ["_id", "b", "a"])
    }

    @Test("New ObjectIds are unique, ordered by time, and carry their time")
    func objectIds() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let first = ObjectIdGenerator.next(date: date)
        let second = ObjectIdGenerator.next(date: date)
        #expect(first != second)
        #expect(first.creationDate == date)
        #expect(ObjectIdGenerator.next(date: date.addingTimeInterval(1)) > second)
    }

    @Test("Endpoints describe their servers")
    func endpointDescriptions() {
        #expect(Endpoint.hosts([HostAddress(host: "localhost")]).hostsDescription == "localhost:27017")
        #expect(Endpoint.hosts([HostAddress(host: "a", port: 1), HostAddress(host: "b")]).hostsDescription == "a:1 +1")
        #expect(Endpoint.srv(hostname: "cluster0.example.net").hostsDescription == "cluster0.example.net (SRV)")
    }
}
