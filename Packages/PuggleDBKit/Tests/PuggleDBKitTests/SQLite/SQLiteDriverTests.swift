import Foundation
import Testing
@testable import PuggleDBKit

/// SQLite's driver on real database files in a temporary folder of the tests' own: making and opening databases,
/// statements and their results, parameters, and errors in sentences.
@Suite("SQLite driver")
struct SQLiteDriverTests {
    /// A new database in a folder of its own, open, for `body`; everything is closed and removed afterwards.
    private func withDatabase(_ body: (any SQLiteSession, SQLiteTestFolder) async throws -> Void) async throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        let profile = try await SQLiteConnector().createDatabase(at: folder.file("shop.sqlite"))
        let session = try await SQLiteConnector().open(profile)
        do {
            try await body(session, folder)
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }

    @Test("A new database is a one-page SQLite file with a bookmark, and opens read-write with main and temp")
    func createAndOpen() async throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        let url = folder.file("new.sqlite")
        let profile = try await SQLiteConnector().createDatabase(at: url)
        #expect(profile.fileBookmark != nil && profile.path == url.standardizedFileURL.path)
        let data = try Data(contentsOf: url)
        #expect(data.prefix(16) == Data("SQLite format 3\0".utf8))
        let session = try await SQLiteConnector().open(profile)
        #expect(!session.isReadOnly && session.defaultDatabase == "main" && session.sqliteVersion == SQLiteLibrary.version)
        #expect(try await session.databases().map(\.name) == ["main", "temp"])
        #expect(try await session.databases().first?.sizeBytes == 4096)
        await session.disconnect()
    }

    @Test("Statements run one by one: counts for changes, result sets with declared types and origins, the last rowid")
    func statementsAndResults() async throws {
        try await withDatabase { session, _ in
            let connection = try await session.openSQLiteConnection(to: "main")
            let results = try await connection.execute("""
                CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT NOT NULL, price NUMERIC(10,2), photo BLOB, at DATETIME);
                INSERT INTO items (name, price) VALUES ('pen', 1.5), ('ink', 12);
                UPDATE items SET price = price * 2 WHERE name = 'ink';
                SELECT id, name, price, photo, at, price + 1 AS more FROM items ORDER BY id;
                """)
            #expect(results.map(\.rowsAffected) == [2, 1, 2] && results.map(\.hasResultSet) == [false, false, true])
            #expect(results.map(\.summary).prefix(2) == ["2 rows inserted", "1 row updated"])
            let rows = try #require(results.last)
            #expect(rows.rows == [["1", "pen", "1.5", nil, nil, "2.5"], ["2", "ink", "24", nil, nil, "25"]])
            #expect(rows.columns.map(\.type.name) == ["INTEGER", "TEXT", "NUMERIC(10,2)", "BLOB", "DATETIME", ""])
            #expect(rows.columns.map(\.type.category) == [.integer, .text, .decimal, .binary, .timestamp, .floatingPoint])
            #expect(rows.columns[1].origin == RelationalColumnOrigin(object: RelationalObjectRef(database: "main", schema: "", name: "items"), column: "name"))
            #expect(rows.columns[5].origin == nil)
            #expect(await connection.lastInsertRowID == 2)
            #expect(await connection.totalChanges == 3)
            await connection.close()
        }
    }

    @Test("Parameters bind by position across statements and by name with or without their sign; a missing one is an error")
    func parameters() async throws {
        try await withDatabase { session, _ in
            let connection = try await session.openSQLiteConnection(to: "main")
            _ = try await connection.execute("CREATE TABLE t (a, b, c)")
            _ = try await connection.execute("INSERT INTO t VALUES (?, ?, :c); INSERT INTO t VALUES (?, @b, :c)", parameters: [
                RelationalParameter(value: "1", type: RelationalColumnType(name: "INTEGER", category: .integer)),
                RelationalParameter(value: "two"),
                RelationalParameter(name: "c", value: "0x00FF", type: RelationalColumnType(name: "BLOB", category: .binary)),
                RelationalParameter(value: nil),
                RelationalParameter(name: "@b", value: "2.5", type: RelationalColumnType(name: "REAL", category: .floatingPoint)),
            ])
            let rows = try await connection.execute("SELECT a, typeof(a), b, typeof(b), c FROM t ORDER BY rowid").last?.rows
            #expect(rows == [["1", "integer", "two", "text", "0x00FF"], [nil, "null", "2.5", "real", "0x00FF"]])
            await #expect(throws: RelationalStatementError.self) {
                _ = try await connection.execute("SELECT :missing")
            }
            await connection.close()
        }
    }

    @Test("Errors are sentences: a syntax error with its place, a unique constraint naming its column, a failing statement ending the run")
    func errors() async throws {
        try await withDatabase { session, _ in
            let syntax = await #expect(throws: RelationalStatementError.self) {
                _ = try await session.execute("SELECT 1;\nSELEKT 2", in: "main")
            }
            #expect(syntax?.serverMessage.message == "Near \"SELEKT\": syntax error.")
            #expect(syntax?.serverMessage.position == 11)
            _ = try await session.execute("CREATE TABLE u (email TEXT UNIQUE)", in: "main")
            let unique = await #expect(throws: RelationalStatementError.self) {
                _ = try await session.execute("INSERT INTO u VALUES ('a'); INSERT INTO u VALUES ('a'); INSERT INTO u VALUES ('b')", in: "main")
            }
            #expect(unique?.serverMessage.message == "Another row already has this value in u.email, which must be unique.")
            #expect(unique?.serverMessage.code == "SQLITE_CONSTRAINT_UNIQUE" && unique?.serverMessage.number == 2067)
            #expect(try await session.query("SELECT count(*) FROM u", in: "main").rows == [["1"]])
        }
    }

    @Test("A file that isn't a SQLite database is refused in one sentence, before SQLite opens it")
    func headerRefusal() async throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        let url = folder.file("notes.db")
        try Data("These are not the tables you are looking for.".utf8).write(to: url)
        let refusal = #expect(throws: SQLiteError.self) {
            _ = try SQLiteConnector().profile(forFileAt: url)
        }
        #expect(refusal?.reason == .notADatabase)
        #expect(refusal?.serverMessage.message == "“notes.db” isn’t a SQLite database, or it’s encrypted.")
        let opening = await #expect(throws: SQLiteError.self) {
            _ = try await SQLiteConnector().open(SQLiteProfile(path: url.path))
        }
        #expect(opening?.reason == .notADatabase)
    }

    @Test("A read-only profile opens read-only, and a write is refused in a sentence")
    func readOnly() async throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        var profile = try await SQLiteConnector().createDatabase(at: folder.file("ro.sqlite"))
        profile.isReadOnly = true
        let session = try await SQLiteConnector().open(profile)
        #expect(session.isReadOnly && session.serverDescription.hasSuffix(", read-only"))
        let refusal = await #expect(throws: RelationalStatementError.self) {
            _ = try await session.execute("CREATE TABLE t (a)", in: "main")
        }
        #expect(refusal?.serverMessage.message == "“ro.sqlite” can only be read: it was opened read-only, or the file can’t be written.")
        await session.disconnect()
    }
}
