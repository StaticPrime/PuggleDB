import Foundation
import Testing
@testable import PuggleDBKit

/// MariaDB as a kind of connection: a MySQL profile whose kind is `.mariaDB`, opening in MySQL windows.
@Suite("MariaDB kind")
struct MariaDBKindTests {
    @Test("MariaDB is stored as “mariadb”, named “MariaDB”, can be chosen, opens in MySQL windows and comes after Azure SQL Database in New Connection: catches a kind that can’t be picked or opens no window")
    func kind() throws {
        #expect(DatabaseKind(rawValue: "mariadb") == .mariaDB)
        #expect(DatabaseKind.mariaDB.displayName == "MariaDB" && DatabaseKind.mariaDB.isSupported && DatabaseKind.mariaDB.windowKind == .mySQL)
        let offered = DatabaseKind.offered
        let place = try #require(offered.firstIndex(of: .mariaDB))
        #expect(offered[place - 1] == .azureSQL && offered[place + 1] == .sqlServer)
    }

    @Test("A MariaDB profile keeps its kind, takes MySQL’s defaults (port 3306, Preferred TLS against the Mac’s authorities, no AWS settings) and survives coding: catches MariaDB turned into MySQL")
    func profile() throws {
        let profile = MySQLProfile(name: "Maria", kind: .mariaDB, host: "db.example.com", authentication: .password(user: "admin"))
        #expect(profile.kind == .mariaDB && profile.effectivePort == 3306 && profile.tlsMode == .preferred && profile.certificateAuthorities == .system)
        #expect(profile.aws == nil)
        let decoded = try JSONDecoder().decode(MySQLProfile.self, from: JSONEncoder().encode(profile))
        #expect(decoded == profile)
        let sparse = try JSONDecoder().decode(MySQLProfile.self, from: Data(#"{"id":"\#(profile.id)","kind":"mariadb"}"#.utf8))
        #expect(sparse.kind == .mariaDB && sparse.aws == nil && sparse.tlsMode == .preferred)
    }

    @Test("A saved MariaDB connection loads back as MariaDB, with its settings: catches the library reading it as MySQL or dropping it")
    func librarySaveAndLoad() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDBTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Connections.json")
        let profile = MySQLProfile(name: "Maria", kind: .mariaDB, host: "127.0.0.1", port: 13511, database: "pugshop", authentication: .password(user: "admin"),
                                   tlsMode: .verifyCA)
        var library = ConnectionLibrary()
        library.save(SavedConnection(mySQL: profile))
        try ConnectionLibraryStore(fileURL: url).save(library)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains(#""kind" : "mariadb""#) || text.contains(#""kind":"mariadb""#))
        let loaded = ConnectionLibraryStore(fileURL: url).load()
        #expect(loaded.problem == nil)
        let saved = try #require(loaded.library.connections.first)
        #expect(saved.kind == .mariaDB && saved.mySQL == profile)
    }
}
