import Foundation
import Testing
@testable import PuggleDBKit

/// SQLite's database files: reaching them by bookmark, folder or path, what their first bytes say, write-ahead logs,
/// damaged files, the constraints SQLite checks, and testing a connection.
@Suite("SQLite files")
struct SQLiteFileTests {
    @Test("A bookmark finds its file after it's moved and renamed, and the session's profile has the new place")
    func bookmarkFollowsTheFile() async throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        let profile = try await SQLiteConnector().createDatabase(at: folder.file("before.sqlite"))
        try FileManager.default.createDirectory(at: folder.file("moved"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: folder.file("before.sqlite"), to: folder.file("moved/after.sqlite"))
        let session = try await SQLiteConnector().open(profile)
        #expect(session.fileURL.lastPathComponent == "after.sqlite")
        #expect(session.profile.path.hasSuffix("/moved/after.sqlite"))
        await session.disconnect()
    }

    @Test("Without a file bookmark, the folder's bookmark and the file's name reach it; a missing file is said in a sentence")
    func folderAndMissing() async throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        _ = try await SQLiteConnector().createDatabase(at: folder.file("kept.sqlite"))
        let folderBookmark = try SQLiteFileAccess.bookmark(folder.url)
        let session = try await SQLiteConnector().open(SQLiteProfile(path: "/nowhere/kept.sqlite", folderBookmark: folderBookmark))
        #expect(session.fileURL.lastPathComponent == "kept.sqlite")
        await session.disconnect()
        let missing = await #expect(throws: SQLiteError.self) {
            _ = try await SQLiteConnector().open(SQLiteProfile(path: folder.file("gone.sqlite").path))
        }
        #expect(missing?.reason == .fileMissing)
        #expect(missing?.serverMessage.message == "“gone.sqlite” can’t be found. It may have been moved, renamed or deleted.")
        let notAFile = await #expect(throws: SQLiteError.self) {
            _ = try await SQLiteConnector().open(SQLiteProfile(path: folder.url.path))
        }
        #expect(notAFile?.serverMessage.message == "“\(folder.url.lastPathComponent)” is a folder, not a database file.")
    }

    @Test("A database's related items get a presenter for each of SQLite's files beside it, without waiting past the limit")
    func relatedItems() async throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        let url = folder.file("related.sqlite")
        _ = try await SQLiteConnector().createDatabase(at: url)
        let clock = ContinuousClock()
        let started = clock.now
        let presenters = await SQLiteRelatedItemPresenter.present(relatedItemsOf: url, writing: true, limit: .seconds(2))
        #expect(clock.now - started < .seconds(4))
        #expect(presenters.map { $0.presentedItemURL?.lastPathComponent } == ["related.sqlite-journal", "related.sqlite-wal", "related.sqlite-shm"])
        #expect(presenters.allSatisfy { $0.primaryPresentedItemURL == url })
        SQLiteRelatedItemPresenter.dismiss(presenters)
    }

    @Test("An empty file opens as a new database, and making one replaces what was there with its journal")
    func emptyAndReplaced() async throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        let empty = folder.file("empty.db")
        try Data().write(to: empty)
        let session = try await SQLiteConnector().open(SQLiteConnector().profile(forFileAt: empty))
        _ = try await session.execute("CREATE TABLE t (a)", in: "main")
        await session.disconnect()
        #expect(try Data(contentsOf: empty).prefix(16) == Data("SQLite format 3\0".utf8))

        try Data("stale journal".utf8).write(to: folder.file("empty.db-journal"))
        _ = try await SQLiteConnector().createDatabase(at: empty)
        #expect(!FileManager.default.fileExists(atPath: folder.file("empty.db-journal").path))
        let fresh = try await SQLiteConnector().open(SQLiteProfile(path: empty.path))
        #expect(try await fresh.query("SELECT count(*) FROM sqlite_schema", in: "main").rows == [["0"]])
        await fresh.disconnect()
    }

    @Test("In a write-ahead log database, a read-only session reads beside another's open write")
    func writeAheadLog() async throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        let profile = try await SQLiteConnector().createDatabase(at: folder.file("wal.sqlite"))
        let writer = try await SQLiteConnector().open(profile)
        let console = try await writer.openSQLiteConnection(to: "main")
        #expect(try await console.execute("PRAGMA journal_mode = WAL").last?.rows == [["wal"]])
        _ = try await console.execute("CREATE TABLE t (a); INSERT INTO t VALUES (1); BEGIN; INSERT INTO t VALUES (2)")
        #expect(try SQLiteFileAccess.readHeader(of: folder.file("wal.sqlite")).isWAL)
        var readOnly = profile
        readOnly.isReadOnly = true
        let reader = try await SQLiteConnector().open(readOnly)
        #expect(try await reader.query("SELECT count(*) FROM t", in: "main").rows == [["1"]])
        _ = try await console.execute("COMMIT")
        #expect(try await reader.query("SELECT count(*) FROM t", in: "main").rows == [["2"]])
        await reader.disconnect()
        await console.close()
        await writer.disconnect()
    }

    @Test("A damaged file opens, and reading the damaged part fails in a sentence")
    func corrupt() async throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        let url = folder.file("damaged.sqlite")
        let profile = try await SQLiteConnector().createDatabase(at: url)
        let session = try await SQLiteConnector().open(profile)
        _ = try await session.execute("CREATE TABLE t (a); INSERT INTO t SELECT zeroblob(100) FROM (SELECT 1 UNION ALL SELECT 2)", in: "main")
        await session.disconnect()
        // The table's first page, page 2, made nonsense.
        let handle = try FileHandle(forUpdating: url)
        try handle.seek(toOffset: 4096)
        try handle.write(contentsOf: Data(repeating: 0xEE, count: 4096))
        try handle.close()
        let damaged = try await SQLiteConnector().open(profile)
        let error = await #expect(throws: RelationalStatementError.self) {
            _ = try await damaged.execute("SELECT * FROM t", in: "main")
        }
        #expect(error?.serverMessage.message == "“damaged.sqlite” is damaged: SQLite found part of it malformed.")
        await damaged.disconnect()
    }

    @Test("Foreign keys are checked unless the profile says not, and check constraints are named")
    func constraints() async throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        var profile = try await SQLiteConnector().createDatabase(at: folder.file("keys.sqlite"))
        let session = try await SQLiteConnector().open(profile)
        _ = try await session.execute("""
            CREATE TABLE customers (id INTEGER PRIMARY KEY);
            CREATE TABLE orders (id INTEGER PRIMARY KEY, customer INTEGER REFERENCES customers(id),
                                 total NUMERIC CONSTRAINT positive_total CHECK (total > 0), qty INTEGER CHECK (qty < 100))
            """, in: "main")
        let foreignKey = await #expect(throws: RelationalStatementError.self) {
            _ = try await session.execute("INSERT INTO orders (customer, total) VALUES (7, 1)", in: "main")
        }
        #expect(foreignKey?.serverMessage.code == "SQLITE_CONSTRAINT_FOREIGNKEY")
        #expect(foreignKey?.serverMessage.message == "The change breaks a foreign key: a row would refer to one that isn’t there, or a row others refer to would go.")
        let named = await #expect(throws: RelationalStatementError.self) {
            _ = try await session.execute("INSERT INTO orders (total) VALUES (-1)", in: "main")
        }
        #expect(named?.serverMessage.message == "The change breaks the check constraint “positive_total”.")
        let unnamed = await #expect(throws: RelationalStatementError.self) {
            _ = try await session.execute("INSERT INTO orders (total, qty) VALUES (1, 500)", in: "main")
        }
        #expect(unnamed?.serverMessage.message == "The change breaks the check constraint “qty < 100”.")
        await session.disconnect()

        profile.enforcesForeignKeys = false
        let unchecked = try await SQLiteConnector().open(profile)
        _ = try await unchecked.execute("INSERT INTO orders (customer, total) VALUES (7, 1)", in: "main")
        await unchecked.disconnect()
    }

    @Test("Testing a connection reports opening the file, SQLite's version and the databases, then closes it")
    func testConnection() async throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        let profile = try await SQLiteConnector().createDatabase(at: folder.file("tested.sqlite"))
        let steps = SQLiteTestSteps()
        let result = try await SQLiteConnector().test(SavedConnection(sqlite: profile), secrets: ConnectionSecrets()) { steps.add($0) }
        #expect(result.databases == ["main", "temp"] && result.serverDescription == "SQLite \(SQLiteLibrary.version)")
        #expect(steps.all.map(\.kind) == [.connecting, .connecting, .serverVersion, .listingDatabases, .listingDatabases])
        #expect(steps.all.map(\.outcome) == [.running, .succeeded, .succeeded, .running, .succeeded])
        #expect(steps.all[1].detail.hasPrefix("Opened “tested.sqlite” in "))

        try Data("not a database".utf8).write(to: folder.file("text.sqlite"))
        let failed = SQLiteTestSteps()
        await #expect(throws: SQLiteError.self) {
            _ = try await SQLiteConnector().test(SavedConnection(sqlite: SQLiteProfile(path: folder.file("text.sqlite").path)),
                                                 secrets: ConnectionSecrets()) { failed.add($0) }
        }
        #expect(failed.all.last?.outcome == .failed && failed.all.last?.detail == "“text.sqlite” isn’t a SQLite database, or it’s encrypted.")
    }
}

/// The steps a connection test reported, from any thread.
final class SQLiteTestSteps: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [ConnectionTestStep] = []

    func add(_ step: ConnectionTestStep) { lock.withLock { steps.append(step) } }
    var all: [ConnectionTestStep] { lock.withLock { steps } }
}
