import Foundation
import Testing
@testable import PuggleDBKit

/// SQLite as a kind of saved connection: the kind, its profile in the library file, its saved queries.
@Suite("SQLite storage")
struct SQLiteStorageTests {
    @Test("SQLite is stored as “sqlite”, can be chosen, opens in its own windows and comes last among New Connection’s kinds")
    func kind() {
        #expect(DatabaseKind(rawValue: "sqlite") == .sqlite)
        #expect(DatabaseKind.sqlite.isSupported && DatabaseKind.sqlite.windowKind == .sqlite)
        #expect(DatabaseKind.offered.last == .sqlite)
    }

    @Test("A SQLite connection survives the library file with its bookmarks, path, settings, attachments, folder and tags: catches a field lost between launches")
    func libraryRoundTrip() throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        let store = ConnectionLibraryStore(fileURL: folder.file("Connections.json"))
        let group = ConnectionFolder(name: "Local files")
        let profile = SQLiteProfile(name: "Shop", color: .green, fileBookmark: Data([1, 2, 3]), path: "/Users/pug/Data/shop.sqlite",
                                    folderBookmark: Data([4, 5]), isReadOnly: true, enforcesForeignKeys: false, busyTimeoutMilliseconds: 1500,
                                    attachments: [SQLiteAttachment(schemaName: "archive", fileBookmark: Data([6]), path: "/Users/pug/Data/archive.db",
                                                                   isReadOnly: true)],
                                    lastConnectedAt: Date(timeIntervalSince1970: 1_800_000_000))
        var saved = SavedConnection(sqlite: profile, folderID: group.id)
        saved.tags = [ConnectionTag(key: "env", value: "local")]
        let library = ConnectionLibrary(folders: [group], connections: [saved])
        try store.save(library)
        let loaded = ConnectionLibraryStore(fileURL: store.fileURL).load()
        #expect(loaded.problem == nil)
        #expect(loaded.library == library)
        #expect(loaded.library.connections.first?.kind == .sqlite)
        let written = try String(contentsOf: store.fileURL, encoding: .utf8)
        #expect(written.contains(#""kind" : "sqlite""#) && written.contains(#""sqlite" : {"#))
    }

    @Test("An entry written before a field existed reads with the defaults (foreign keys on, a 5-second busy timeout, read-write): catches a saved file hidden by a new field")
    func olderEntriesDecode() throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        let url = folder.file("Connections.json")
        let json = #"{"schemaVersion": 1, "folders": [], "connections": [{"kind": "sqlite", "sqlite": {"id": "6E1C4B52-2D6A-4F1E-9C1B-0B5C8A3F2E11", "path": "/Users/pug/shop.db"}}]}"#
        try Data(json.utf8).write(to: url)
        let loaded = ConnectionLibraryStore(fileURL: url).load()
        let profile = try #require(loaded.library.connections.first?.sqlite)
        #expect(profile.path == "/Users/pug/shop.db" && profile.name.isEmpty && profile.color == .blue)
        #expect(profile.enforcesForeignKeys && profile.busyTimeoutMilliseconds == 5000 && !profile.isReadOnly && !profile.isImmutable)
        #expect(profile.fileBookmark == nil && profile.folderBookmark == nil && profile.attachments.isEmpty && profile.lastConnectedAt == nil)
    }

    @Test("A connection without a name shows its file’s name, and its folder where other kinds show their server, with the home folder as ~")
    func names() {
        let home = SQLiteProfile.homeFolder
        let saved = SavedConnection(sqlite: SQLiteProfile(path: home + "/Data/shop.sqlite"))
        #expect(saved.displayName == "shop.sqlite")
        #expect(saved.serverDescription == "~/Data")
        let named = SavedConnection(sqlite: SQLiteProfile(name: "Archive", path: "/Volumes/Archive/old.db"))
        #expect(named.displayName == "Archive" && named.serverDescription == "/Volumes/Archive")
        #expect(SavedConnection(sqlite: SQLiteProfile()).displayName == "SQLite")
        #expect(SQLiteProfile.abbreviatingHome(home) == "~" && SQLiteProfile.abbreviatingHome(home + "x/a.db") == home + "x/a.db")
    }

    @Test("Duplicating keeps the file and its access under a new ID and name, never connected; read-only and immutable files are read-only")
    func duplicateAndReadOnly() {
        var saved = SavedConnection(sqlite: SQLiteProfile(name: "Shop", fileBookmark: Data([7]), path: "/tmp/shop.db", folderBookmark: Data([8])))
        saved.lastConnectedAt = Date()
        let id = ConnectionProfile.ID(UUID())
        let copy = saved.duplicate(id: id)
        #expect(copy.id == id && copy.name == "Shop copy" && copy.lastConnectedAt == nil && copy.folderID == saved.folderID)
        #expect(copy.sqlite?.fileBookmark == Data([7]) && copy.sqlite?.folderBookmark == Data([8]) && copy.sqlite?.path == "/tmp/shop.db")
        #expect(!saved.isReadOnly)
        #expect(SavedConnection(sqlite: SQLiteProfile(isReadOnly: true)).isReadOnly)
        #expect(SavedConnection(sqlite: SQLiteProfile(isImmutable: true)).isReadOnly)
    }

    @Test("A SQLite saved query keeps its kind and its SQL through coding")
    func savedQuery() throws {
        let body = QueryBody.sqlite("SELECT * FROM orders;\nSELECT 1;")
        let decoded = try JSONDecoder().decode(QueryBody.self, from: try JSONEncoder().encode(body))
        #expect(decoded == body)
        #expect(body.kind == .sqlite && body.kind.displayName == "SQLite Query" && body.text == "SELECT * FROM orders;\nSELECT 1;")
    }

    @Test("A profile’s connection string is its file: URI, encoded where a URI needs it, with immutable=1 or mode=ro when it opens that way")
    func formatting() {
        #expect(SQLiteConnectionString.format(SQLiteProfile(path: "/Users/pug/shop.sqlite")) == "file:///Users/pug/shop.sqlite")
        #expect(SQLiteConnectionString.format(SQLiteProfile(path: "/Users/pug/My Data/a?b#c%.db", isReadOnly: true))
                == "file:///Users/pug/My%20Data/a%3Fb%23c%25.db?mode=ro")
        #expect(SQLiteConnectionString.format(SQLiteProfile(path: "/Volumes/CD/old.db", isReadOnly: true, isImmutable: true))
                == "file:///Volumes/CD/old.db?immutable=1")
    }
}
