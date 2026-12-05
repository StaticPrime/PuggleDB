import Foundation
import Testing
@testable import PuggleDBKit

@Suite("SQLite copies")
struct SQLiteCopyTests {
    private func ref(_ name: String) -> RelationalObjectRef { SQLiteCatalogFixture.ref(name) }

    private func rows(_ sql: String, _ session: any SQLiteSession) async throws -> [RelationalRow] {
        try await session.query(sql, in: "main").rows
    }

    @Test("Tables copied into an attached database keep their definitions, rows, rowids, indexes and AUTOINCREMENT's number")
    func withinConnection() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, folder in
            _ = try await session.execute("""
                INSERT INTO lines VALUES (1, 1, 'pen');
                INSERT INTO notes (rowid, body) VALUES (4, 'four'), (9, x'00ff');
                INSERT INTO odd (_rowid_, rowid, oid) VALUES (5, 'r', 'o');
                INSERT INTO docs (rowid, title, body) VALUES (3, 'Hello', 'hello world');
                INSERT INTO orders (total) VALUES (7); DELETE FROM orders WHERE total = 7;
                """, in: "main")
            let archive = try await SQLiteConnector().createDatabase(at: folder.file("archive.sqlite"))
            try await session.attach(SQLiteAttachment(schemaName: "archive", fileBookmark: archive.fileBookmark, path: archive.path))
            let names = ["customers", "orders", "lines", "notes", "odd", "docs", "big_orders"]
            let report = try await RelationalTableCopy(sources: names.map(ref), targetDatabase: "archive", targetSchema: "").run(from: session, to: session)
            #expect(report.failed == 0 && report.issues.isEmpty && !report.wasStopped && report.documents == 8)
            for (table, columns) in [("customers", "*"), ("orders", "rowid, *"), ("lines", "*"), ("notes", "rowid, typeof(body), hex(body)"),
                                     ("odd", "_rowid_, *"), ("docs", "rowid, *"), ("big_orders", "*")] {
                #expect(try await rows("SELECT \(columns) FROM archive.\(table)", session) == (try await rows("SELECT \(columns) FROM main.\(table)", session)), "\(table)")
            }
            #expect(try await rows("SELECT name, seq FROM archive.sqlite_sequence", session) == [["orders", "2"]])
            #expect(try await rows("SELECT \"table\", \"from\", on_delete FROM pragma_foreign_key_list('orders', 'archive')", session) == [["customers", "customer_id", "CASCADE"]])
            #expect(try await rows("SELECT \"table\" FROM pragma_foreign_key_list('lines', 'archive')", session) == [["orders"]])
            #expect(try await rows("SELECT wr, strict FROM pragma_table_list WHERE schema = 'archive' AND name = 'lines'", session) == [["1", "1"]])
            #expect(try await rows("SELECT name FROM archive.sqlite_schema WHERE type = 'index' AND sql IS NOT NULL", session) == [["orders_by_label"]])
            #expect(try await rows("SELECT type, sql LIKE '%People who buy%' FROM archive.sqlite_schema WHERE name IN ('big_orders', 'customers') ORDER BY name",
                                   session) == [["table", "0"], ["table", "1"]])
            #expect(try await rows("SELECT rowid FROM archive.docs WHERE docs MATCH 'world'", session) == [["3"]])

            // A duplicate in the same database: its index is named for it, and its key to a table not copied is left out.
            let duplicate = RelationalTableCopy(sources: [ref("orders")], targetDatabase: "main", targetSchema: "", renames: [ref("orders"): "orders_copy"])
            let copied = try await duplicate.run(from: session, to: session)
            #expect(copied.documents == 1 && copied.issues.isEmpty)
            #expect(try await rows("SELECT name FROM sqlite_schema WHERE type = 'index' AND tbl_name = 'orders_copy'", session) == [["orders_copy_by_label"]])
            #expect(try await rows("SELECT count(*) FROM pragma_foreign_key_list('orders_copy')", session) == [["0"]])
            await #expect(throws: TransferError("main.orders can’t be copied onto itself. Choose another name or database for the copy.")) {
                try await RelationalTableCopy(sources: [ref("orders")], targetDatabase: "main", targetSchema: "").run(from: session, to: session)
            }
        }
    }

    @Test("Rows copied to another file keep each value's type, and tables there are appended to, emptied or replaced")
    func betweenConnections() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, folder in
            _ = try await session.execute("""
                CREATE TABLE vals (i INTEGER, r REAL, t TEXT, b BLOB, n);
                INSERT INTO vals VALUES (1, 0.1 + 0.2, 'it''s', x'00ff', 5), (9223372036854775807, -1e308, '', x'', 'text'), (NULL, NULL, NULL, NULL, x'01');
                """, in: "main")
            let other = try await SQLiteConnector().open(try await SQLiteConnector().createDatabase(at: folder.file("other.sqlite")))
            do {
                var job = RelationalTableCopy(sources: [ref("customers"), ref("orders"), ref("vals")], targetDatabase: "main", targetSchema: "", batchSize: 2)
                let report = try await job.run(from: session, to: other)
                #expect(report.documents == 5 && report.failed == 0 && report.issues.isEmpty)
                let values = "SELECT typeof(i), i, typeof(r), r = 0.1 + 0.2, quote(r), typeof(t), t, typeof(b), hex(b), typeof(n), quote(n) FROM vals ORDER BY rowid"
                #expect(try await rows(values, other) == (try await rows(values, session)))
                #expect(try await rows("SELECT \"table\" FROM pragma_foreign_key_list('orders')", other) == [["customers"]])

                job.existing = .append
                let stop = TransferStopSignal()
                stop.stop()
                let stopped = try await job.run(from: session, to: other, stop: stop)
                #expect(stopped.wasStopped && stopped.documents == 0)
                // The rows' keys are there already; a table without keys takes them again.
                let appended = try await job.run(from: session, to: other)
                #expect(appended.failed == 2 && appended.documents == 3 && appended.issues.count == 2)
                for policy in [RelationalExistingTablePolicy.truncate, .replace] {
                    job.existing = policy
                    let again = try await job.run(from: session, to: other)
                    #expect(again.failed == 0 && again.documents == 5 && again.issues.isEmpty, "\(policy)")
                    #expect(try await rows("SELECT count(*) FROM vals", other) == [["3"]])
                }
            } catch {
                await other.disconnect()
                throw error
            }
            await other.disconnect()
        }
    }

    @Test("Foreign keys among the tables copied are kept, whatever their order, and rows that refer to no row are issues")
    func foreignKeys() async throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        var profile = try await SQLiteConnector().createDatabase(at: folder.file("keys.sqlite"))
        profile.enforcesForeignKeys = false
        let session = try await SQLiteConnector().open(profile)
        let target = try await SQLiteConnector().open(try await SQLiteConnector().createDatabase(at: folder.file("copy.sqlite")))
        do {
            _ = try await session.execute("""
                CREATE TABLE a (id INTEGER PRIMARY KEY, b_id INTEGER REFERENCES b (id));
                CREATE TABLE b (id INTEGER PRIMARY KEY, a_id INTEGER, FOREIGN KEY (a_id) REFERENCES a (id));
                CREATE TABLE c (id INTEGER PRIMARY KEY, a_id INTEGER REFERENCES a);
                INSERT INTO a VALUES (1, 1); INSERT INTO b VALUES (1, 1); INSERT INTO c VALUES (1, 1), (2, 99);
                """, in: "main")
            let report = try await RelationalTableCopy(sources: [ref("c"), ref("a"), ref("b")], targetDatabase: "main", targetSchema: "")
                .run(from: session, to: target)
            #expect(report.failed == 0 && report.documents == 4)
            #expect(report.issues.map(\.message) == ["Row 2 refers to no row of a."])
            #expect(try await rows("SELECT (SELECT \"table\" FROM pragma_foreign_key_list('a')), (SELECT \"table\" FROM pragma_foreign_key_list('b')), "
                                   + "(SELECT \"table\" FROM pragma_foreign_key_list('c'))", target) == [["b", "a", "a"]])

            let alone = try await RelationalTableCopy(sources: [ref("c")], targetDatabase: "main", targetSchema: "", renames: [ref("c"): "c_alone"])
                .run(from: session, to: target)
            #expect(alone.documents == 2 && alone.issues.isEmpty)
            #expect(try await rows("SELECT count(*) FROM pragma_foreign_key_list('c_alone')", target) == [["0"]])
        } catch {
            await session.disconnect()
            await target.disconnect()
            throw error
        }
        await session.disconnect()
        await target.disconnect()
    }
}
