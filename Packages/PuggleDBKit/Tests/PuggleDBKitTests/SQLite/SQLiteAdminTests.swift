import Foundation
import Testing
@testable import PuggleDBKit

/// SQLite's own tools on real database files: checks, the foreign key check's rows, VACUUM, ANALYZE, REINDEX, optimize,
/// checkpoints, settings read and changed, properties and sizes, and copies by the backup API and VACUUM INTO.
@Suite("SQLite tools")
struct SQLiteAdminTests {
    private func withDatabase(busyTimeout: Int = SQLiteProfile.defaultBusyTimeoutMilliseconds,
                              _ body: (any SQLiteSession, SQLiteTestFolder) async throws -> Void) async throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        var profile = try await SQLiteConnector().createDatabase(at: folder.file("tools.sqlite"))
        profile.busyTimeoutMilliseconds = busyTimeout
        let session = try await SQLiteConnector().open(profile)
        do {
            _ = try await session.execute("""
                CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT NOT NULL);
                CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers(id), note TEXT);
                CREATE INDEX orders_customer ON orders(customer_id);
                CREATE TABLE tags (name TEXT PRIMARY KEY) WITHOUT ROWID;
                CREATE TABLE readings (at TEXT, value REAL) STRICT;
                CREATE VIEW big_orders AS SELECT * FROM orders WHERE id > 10;
                CREATE TRIGGER orders_note AFTER INSERT ON orders BEGIN SELECT 1; END;
                CREATE VIRTUAL TABLE notes USING fts5(body);
                INSERT INTO customers VALUES (1, 'Ada'), (2, 'Grace');
                WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 400)
                INSERT INTO orders SELECT i, 1 + i % 2, printf('%.500c', 'x') FROM n;
                """, in: "main")
            try await body(session, folder)
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }

    @Test("Integrity and quick checks, for a database or one table, and the foreign key check with each row's values")
    func checks() async throws {
        try await withDatabase { session, _ in
            #expect(SQLiteMaintenance.statement(.integrity, schema: "main", limit: 10) == "PRAGMA \"main\".integrity_check(10)")
            #expect(SQLiteMaintenance.statement(.quick, table: "it's") == "PRAGMA \"main\".quick_check('it''s')")
            #expect(try await SQLiteMaintenance.check(.integrity, session: session).isOK)
            #expect(try await SQLiteMaintenance.check(.quick, table: "orders", session: session).isOK)

            let loose = try await session.openSQLiteConnection(to: "main")
            _ = try await loose.execute("PRAGMA foreign_keys = OFF")
            _ = try await loose.execute("INSERT INTO orders VALUES (1001, 7, 'lost'), (1002, 8, 'lost too')")
            await loose.close()
            let found = try await SQLiteMaintenance.foreignKeyCheck(session: session)
            #expect(found.problems.count == 2)
            #expect(!found.reachedLimit)
            let first = try #require(found.problems.first { $0.rowID == 1001 })
            #expect(first.table == "orders" && first.parent == "customers")
            #expect(first.columns == ["customer_id"] && first.parentColumns == ["id"])
            #expect(first.values == ["7"])
            let limited = try await SQLiteMaintenance.foreignKeyCheck(table: "orders", limit: 1, session: session)
            #expect(limited.problems.count == 1 && limited.reachedLimit)
        }
    }

    @Test("VACUUM gives free pages back; ANALYZE, REINDEX, optimize and checkpoints run; a read-only session refuses them")
    func operations() async throws {
        try await withDatabase { session, folder in
            _ = try await session.execute("DELETE FROM orders WHERE id > 50", in: "main")
            let before = try await SQLiteProperties.read(session: session)
            #expect(before.freePages > 0)
            try await SQLiteMaintenance.run(.vacuum, session: session)
            #expect(try await SQLiteProperties.read(session: session).freePages == 0)

            try await SQLiteMaintenance.run(.analyze(.table("orders")), session: session)
            #expect(try await session.query("SELECT count(*) FROM sqlite_stat1 WHERE tbl = 'orders'", in: "main").rows == [["1"]])
            try await SQLiteMaintenance.run(.analyze(.database), session: session)
            try await SQLiteMaintenance.run(.reindex(.index("orders_customer")), session: session)
            try await SQLiteMaintenance.run(.reindex(.database), session: session)
            try await SQLiteMaintenance.run(.optimize, session: session)
            #expect(SQLiteMaintenance.statement(.incrementalVacuum(pages: 10), schema: "aux") == "PRAGMA \"aux\".incremental_vacuum(10)")
            #expect(SQLiteMaintenance.statement(.analyze(.table("my table"))) == "ANALYZE \"main\".\"my table\"")
            #expect(SQLiteMaintenance.statement(.reindex(.database), schema: "aux") == "REINDEX")

            let rollback = try await SQLiteMaintenance.checkpoint(.passive, session: session)
            #expect(!rollback.isWAL)
            #expect(rollback.summary.contains("isn’t in WAL mode"))
            _ = try await session.query("PRAGMA journal_mode = WAL", in: "main")
            _ = try await session.execute("INSERT INTO customers VALUES (3, 'Edsger')", in: "main")
            let checkpoint = try await SQLiteMaintenance.checkpoint(.full, session: session)
            #expect(checkpoint.isWAL && !checkpoint.wasBlocked)
            #expect(checkpoint.logFrames > 0 && checkpoint.checkpointedFrames == checkpoint.logFrames)
            _ = try await SQLiteMaintenance.checkpoint(.truncate, session: session)
            #expect(SQLiteProperties.fileSize(folder.file("tools.sqlite").path + "-wal") == 0)

            var profile = session.profile
            profile.isReadOnly = true
            let reader = try await SQLiteConnector().open(profile)
            await #expect(throws: DatabaseError.self) { try await SQLiteMaintenance.run(.vacuum, session: reader) }
            #expect(try await SQLiteMaintenance.check(.quick, session: reader).isOK)
            await reader.disconnect()
        }
    }

    @Test("Settings read in SQLite's words, change where they live, and refuse what SQLite wouldn't do")
    func settings() async throws {
        try await withDatabase(busyTimeout: 200) { session, _ in
            let connection = try await session.openSQLiteConnection(to: "main")
            let values = await SQLiteSettings.read(on: connection, session: session)
            #expect(values[.journalMode] == "DELETE")
            #expect(values[.foreignKeys] == "ON")
            #expect(values[.encoding] == "UTF-8")
            #expect(values[.autoVacuum] == "NONE")
            #expect(values[.busyTimeout] == "200")
            #expect(values.count == SQLiteSetting.allCases.count)

            #expect(try await SQLiteSettings.change(.userVersion, to: "42", on: connection, session: session) == "42")
            #expect(try await SQLiteSettings.change(.applicationID, to: "1397836905", on: connection, session: session) == "1397836905")
            #expect(try await SQLiteProperties.read(session: session).applicationIDText == "SQLi")
            #expect(try await SQLiteSettings.change(.synchronous, to: "normal", on: connection, session: session) == "NORMAL")
            #expect(try await SQLiteSettings.change(.secureDelete, to: "fast", on: connection, session: session) == "FAST")
            #expect(try await SQLiteSettings.change(.pageSize, to: "8192", on: connection, session: session) == "8192")
            #expect(try SQLiteSettings.statements(changing: .autoVacuum, to: "INCREMENTAL", current: "NONE")
                    == ["PRAGMA \"main\".auto_vacuum = INCREMENTAL", "VACUUM \"main\""])
            #expect(try SQLiteSettings.statements(changing: .autoVacuum, to: "FULL", current: "INCREMENTAL") == ["PRAGMA \"main\".auto_vacuum = FULL"])
            #expect(try await SQLiteSettings.change(.autoVacuum, to: "INCREMENTAL", on: connection, session: session) == "INCREMENTAL")
            #expect(try await SQLiteSettings.change(.journalMode, to: "wal", on: connection, session: session) == "WAL")

            // What's kept in the file shows on a connection opened afterwards; what lasts for a connection doesn't.
            let other = try await session.openSQLiteConnection(to: "main")
            let seen = await SQLiteSettings.read(on: other, session: session)
            #expect(seen[.journalMode] == "WAL" && seen[.userVersion] == "42" && seen[.pageSize] == "8192" && seen[.autoVacuum] == "INCREMENTAL")
            #expect(seen[.synchronous] == "FULL")
            #expect(seen[.secureDelete] == "OFF")

            await #expect(throws: SQLiteSettingError.self) { _ = try await SQLiteSettings.change(.pageSize, to: "4096", on: connection, session: session) }
            await #expect(throws: SQLiteSettingError.self) { _ = try await SQLiteSettings.change(.journalMode, to: "DELETE", on: connection, session: session) }
            await other.close()
            #expect(throws: SQLiteSettingError.self) { try SQLiteSettings.statements(changing: .encoding, to: "UTF-16le") }
            #expect(throws: SQLiteSettingError.self) { try SQLiteSettings.statements(changing: .busyTimeout, to: "100") }
            #expect(throws: SQLiteSettingError.self) { try SQLiteSettings.statements(changing: .pageSize, to: "3000") }
            #expect(throws: SQLiteSettingError.self) { try SQLiteSettings.statements(changing: .userVersion, to: "4294967296") }
            #expect(throws: SQLiteSettingError.self) { try SQLiteSettings.statements(changing: .tempStore, to: "disk") }
            #expect(try SQLiteSettings.statements(changing: .foreignKeys, to: "1", schema: "aux") == ["PRAGMA foreign_keys = ON"])
            await connection.close()
        }
    }

    @Test("Properties count each kind of object and read the header; sizes come per table and index")
    func properties() async throws {
        try await withDatabase { session, folder in
            let properties = try await SQLiteProperties.read(session: session)
            #expect(properties.sqliteVersion == SQLiteLibrary.version)
            #expect(properties.compileOptions.contains("ENABLE_STMT_SCANSTATUS"))
            // SQLite keeps the path with links followed ("/private/var/…" for "/var/…").
            #expect(properties.path.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == folder.file("tools.sqlite").resolvingSymlinksInPath().path)
            #expect(properties.fileSize == properties.size)
            #expect(properties.walSize == nil)
            #expect(properties.encoding == "UTF-8" && properties.journalMode == "DELETE")
            #expect(properties.schemaVersion > 0)
            let objects = properties.objects
            #expect(objects.tables == 4 && objects.withoutRowIDTables == 1 && objects.strictTables == 1)
            #expect(objects.views == 1 && objects.triggers == 1 && objects.indexes == 1 && objects.virtualTables == 1)
            #expect(objects.shadowTables >= 4)

            let sizes = try await SQLiteProperties.sizes(session: session)
            let orders = try #require(sizes.first { $0.name == "orders" })
            #expect(!orders.isIndex && orders.table == "orders" && orders.pages > 10 && orders.payload > 400 * 500)
            let index = try #require(sizes.first { $0.name == "orders_customer" })
            #expect(index.isIndex && index.table == "orders")
            #expect(sizes.first?.name == "orders")
        }
    }

    @Test("Copies by the backup API and by VACUUM INTO replace the destination whole, clear what an older database left, and never the database itself")
    func copies() async throws {
        try await withDatabase { session, folder in
            let destination = folder.file("copy.sqlite")
            try Data("an older file".utf8).write(to: destination)
            try Data("stale log".utf8).write(to: URL(fileURLWithPath: destination.path + "-wal"))
            let shares = LockedValue<[Double]>([])
            let size = try await SQLiteBackup.copy(to: destination, method: .backup, session: session) { share in shares.withLock { $0.append(share) } }
            #expect(size > 0 && shares.value.last == 1)
            #expect(!FileManager.default.fileExists(atPath: destination.path + "-wal"))
            let copy = try await SQLiteConnector().open(try SQLiteConnector().profile(forFileAt: destination))
            #expect(try await copy.query("SELECT count(*) FROM orders", in: "main").rows == [["400"]])
            await copy.disconnect()

            _ = try await session.execute("DELETE FROM orders WHERE id > 10", in: "main")
            let compact = folder.file("compact.sqlite")
            let compactSize = try await SQLiteBackup.copy(to: compact, method: .vacuumInto, session: session)
            #expect(compactSize < size)
            let reopened = try await SQLiteConnector().open(try SQLiteConnector().profile(forFileAt: compact))
            #expect(try await reopened.query("SELECT count(*) FROM orders", in: "main").rows == [["10"]])
            #expect(try await SQLiteProperties.read(session: reopened).freePages == 0)
            await reopened.disconnect()

            await #expect(throws: SQLiteSettingError.self) {
                try await SQLiteBackup.copy(to: folder.file("tools.sqlite"), session: session)
            }
            await #expect(throws: SQLiteSettingError.self) {
                try await SQLiteBackup.copy(to: URL(fileURLWithPath: folder.file("tools.sqlite").path + "-journal"), session: session)
            }
            await #expect(throws: SQLiteSettingError.self) {
                try await SQLiteBackup.copy(to: folder.file("TOOLS.sqlite"), method: .vacuumInto, session: session)
            }
        }
    }
}
