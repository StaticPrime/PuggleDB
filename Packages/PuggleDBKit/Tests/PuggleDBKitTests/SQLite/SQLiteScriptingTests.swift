import Foundation
import Testing
@testable import PuggleDBKit

/// SQLite's Script As, Generate Scripts and dependencies on real database files: the statements SQLite keeps written
/// back, templates, and a whole database written out and run into a new file that comes out the same, rows, rowids,
/// AUTOINCREMENT and full-text index included.
@Suite("SQLite scripting")
struct SQLiteScriptingTests {
    let dialect = SQLiteDialect()

    /// A script's pieces as they're handed over.
    actor Pieces {
        var pieces: [String] = []
        func add(_ piece: String) { pieces.append(piece) }
    }

    /// The progress a script reports.
    final class Steps: @unchecked Sendable {
        private let lock = NSLock()
        private var steps: [TransferProgress] = []
        func add(_ step: TransferProgress) { lock.withLock { steps.append(step) } }
        var all: [TransferProgress] { lock.withLock { steps } }
    }

    @Test("Script As writes the statements SQLite keeps, in their database, and templates for rows")
    func scriptAs() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, folder in
            let orders = RelationalDefinitionTarget.object(SQLiteCatalogFixture.ref("orders"), .table)
            let view = RelationalDefinitionTarget.object(SQLiteCatalogFixture.ref("big_orders"), .view)
            #expect(dialect.scriptKinds(for: orders) == [.create, .drop, .dropAndCreate, .select, .insert, .update, .delete])
            #expect(dialect.scriptKinds(for: view) == [.create, .drop, .dropAndCreate, .select])
            #expect(dialect.scriptKinds(for: .index(SQLiteCatalogFixture.ref("orders"), "orders_by_label")) == [.create, .drop, .dropAndCreate])
            #expect(dialect.scriptKinds(for: .object(SQLiteCatalogFixture.ref("sqlite_sequence"), .table)) == [.select])

            let create = try await dialect.script(.create, for: orders, options: RelationalScriptOptions(), session: session)
            #expect(create.hasPrefix("CREATE TABLE main.orders (\n  id INTEGER PRIMARY KEY AUTOINCREMENT,"))
            #expect(create.hasSuffix(");\n\nCREATE INDEX main.orders_by_label ON orders (lower(code) DESC, total) WHERE total > 0;\n\n"
                                     + "CREATE TRIGGER main.orders_touch AFTER UPDATE OF total ON orders BEGIN UPDATE orders SET code = 'x' WHERE id = new.id; END;\n"))
            let again = try await dialect.script(.dropAndCreate, for: view, options: RelationalScriptOptions(checkExistence: true), session: session)
            #expect(again.hasPrefix("DROP VIEW IF EXISTS main.big_orders;\n\nCREATE VIEW main.big_orders AS SELECT id, total FROM orders WHERE total > 100;\n\nCREATE TRIGGER main.big_orders_insert"))
            let guarded = try await dialect.script(.create, for: orders, options: RelationalScriptOptions(checkExistence: true, includeIndexes: false, includeTriggers: false),
                                                   session: session)
            #expect(guarded.hasPrefix("CREATE TABLE IF NOT EXISTS main.orders (") && !guarded.contains("INDEX"))
            #expect(try await dialect.script(.drop, for: orders, options: RelationalScriptOptions(), session: session) == "DROP TABLE main.orders;\n")
            await #expect(throws: (any Error).self) {
                _ = try await dialect.script(.create, for: .index(SQLiteCatalogFixture.ref("customers"), "sqlite_autoindex_customers_1"), options: RelationalScriptOptions(), session: session)
            }

            // Run in a new file, the statements make what SQLite kept.
            let copy = try await SQLiteConnector().open(try await SQLiteConnector().createDatabase(at: folder.file("copy.sqlite")))
            _ = try await copy.execute(create, in: "main")
            let kept = "SELECT type, name, sql FROM sqlite_schema WHERE tbl_name = 'orders' ORDER BY name"
            #expect(try await copy.query(kept, in: "main").rows == (try await session.query(kept, in: "main").rows))
            await copy.disconnect()

            #expect(try await dialect.script(.select, for: orders, options: RelationalScriptOptions(), session: session)
                == "SELECT\n  id,\n  customer_id,\n  total,\n  doubled,\n  label,\n  code\nFROM main.orders;\n")
            #expect(try await dialect.script(.insert, for: orders, options: RelationalScriptOptions(), session: session)
                == "INSERT INTO main.orders (\n  customer_id,\n  total,\n  code\n)\nVALUES (\n  <customer_id, INTEGER,>,\n  <total, REAL,>,\n  <code, TEXT,>\n);\n")
            #expect(try await dialect.script(.update, for: orders, options: RelationalScriptOptions(), session: session)
                == "UPDATE main.orders\nSET\n  customer_id = <customer_id, INTEGER,>,\n  total = <total, REAL,>,\n  code = <code, TEXT,>\nWHERE <Search Conditions,,>;\n")
            #expect(try await dialect.script(.delete, for: orders, options: RelationalScriptOptions(), session: session) == "DELETE FROM main.orders\nWHERE <Search Conditions,,>;\n")
        }
    }

    @Test("A database written out and run into a new file comes out the same, a piece at a time")
    func generateScripts() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, folder in
            _ = try await session.execute("""
                CREATE TABLE child (id INTEGER PRIMARY KEY, parent_id REFERENCES parent (id));
                CREATE TABLE parent (id INTEGER PRIMARY KEY);
                CREATE TABLE vals (i INTEGER, r REAL, t TEXT, b BLOB, n);
                INSERT INTO vals VALUES (1, 0.1, 'it''s' || char(10) || 'fine', x'00ff', NULL), (9223372036854775807, 1e308 * 10, '', x'', 'x');
                INSERT INTO parent VALUES (1); INSERT INTO child VALUES (5, 1);
                INSERT INTO lines VALUES (1, 1, 'pen'), (1, 2, NULL);
                WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n WHERE x < 2500) INSERT INTO notes (rowid, body) SELECT x * 2, 'note ' || x FROM n;
                INSERT INTO docs (rowid, title, body) VALUES (3, 'Hello', 'hello world'), (8, 'Bye', 'see you');
                INSERT INTO orders (total) VALUES (7); DELETE FROM orders WHERE total = 7;
                """, in: "main")
            let objects = try await SQLiteCatalogReader().allObjects(in: "main", session: session)
            let targets = objects.map { RelationalDefinitionTarget.object($0.ref, $0.kind) }
            let pieces = Pieces()
            let steps = Steps()
            try await dialect.scriptObjects(targets, options: RelationalScriptOptions(data: .schemaAndData), session: session,
                                            progress: { steps.add($0) }, write: { await pieces.add($0) })
            let written = await pieces.pieces
            let script = written.joined()
            #expect(written.count > 10 && script.hasPrefix("PRAGMA foreign_keys = OFF;\nBEGIN TRANSACTION;\n") && script.hasSuffix("COMMIT;\n"))
            #expect(script.components(separatedBy: "INSERT INTO notes (rowid, body) VALUES").count - 1 >= 3)
            func place(_ text: String) -> Int { script.range(of: text).map { script.distance(from: script.startIndex, to: $0.lowerBound) } ?? -1 }
            #expect(place("CREATE TABLE parent") < place("CREATE TABLE child") && place("CREATE TABLE customers") < place("CREATE TABLE orders"))
            #expect(place("INSERT INTO orders") < place("CREATE TRIGGER orders_touch") && place("CREATE TABLE docs_") == -1)
            #expect(try await dialect.scriptObjects(targets, options: RelationalScriptOptions(data: .schemaAndData), session: session, progress: { _ in }) == script)

            let copy = try await SQLiteConnector().open(try await SQLiteConnector().createDatabase(at: folder.file("copy.sqlite")))
            _ = try await copy.execute(script, in: "main")
            for sql in ["SELECT type, name, tbl_name, sql FROM sqlite_schema ORDER BY type, name", "SELECT name, seq FROM sqlite_sequence ORDER BY name",
                        "SELECT rowid, * FROM notes ORDER BY rowid", "SELECT * FROM lines", "SELECT rowid, * FROM orders", "SELECT * FROM child",
                        "SELECT typeof(i), i, typeof(r), r, typeof(t), t, typeof(b), b, typeof(n) FROM vals", "SELECT rowid, title FROM docs WHERE docs MATCH 'hello OR see'"] {
                #expect(try await copy.query(sql, in: "main").rows == (try await session.query(sql, in: "main").rows), "\(sql)")
            }
            #expect(try await copy.query("SELECT rowid FROM docs WHERE docs MATCH 'world'", in: "main").rows == [["3"]])

            // Rows only, into the tables a schema-only script made.
            let schemaOnly = try await dialect.scriptObjects(targets, options: RelationalScriptOptions(), session: session, progress: { _ in })
            let rowsOnly = try await dialect.scriptObjects(targets, options: RelationalScriptOptions(data: .dataOnly, rowsPerInsert: 400), session: session, progress: { _ in })
            #expect(!schemaOnly.contains("INSERT INTO notes") && !rowsOnly.contains("CREATE"))
            let other = try await SQLiteConnector().open(try await SQLiteConnector().createDatabase(at: folder.file("other.sqlite")))
            _ = try await other.execute(schemaOnly + rowsOnly, in: "main")
            #expect(try await other.query("SELECT count(*), sum(rowid) FROM notes", in: "main").rows == (try await session.query("SELECT count(*), sum(rowid) FROM notes", in: "main").rows))
            await other.disconnect()
            await copy.disconnect()
            #expect(steps.all.last.map { $0.documents == $0.expectedDocuments && $0.expectedDocuments ?? 0 > 0 } == true)
        }
    }

    @Test("What an object uses and what uses it")
    func dependencies() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            let orders = SQLiteCatalogFixture.ref("orders")
            let found = try await dialect.dependencies(of: .object(orders, .table), session: session)
            #expect(found.uses == [.object(SQLiteCatalogFixture.ref("customers"), .table)] && found.note != nil)
            for target: RelationalDefinitionTarget in [.index(orders, "orders_by_label"), .trigger(orders, "orders_touch"), .object(SQLiteCatalogFixture.ref("big_orders"), .view),
                                                       .object(SQLiteCatalogFixture.ref("lines"), .table), .trigger(SQLiteCatalogFixture.ref("big_orders"), "big_orders_insert")] {
                #expect(found.usedBy.contains(target), "\(target)")
            }
            let view = try await dialect.dependencies(of: .object(SQLiteCatalogFixture.ref("big_orders"), .view), session: session)
            #expect(view.uses == [.object(orders, .table)] && view.usedBy == [.trigger(SQLiteCatalogFixture.ref("big_orders"), "big_orders_insert")])
            let trigger = try await dialect.dependencies(of: .trigger(orders, "orders_touch"), session: session)
            #expect(trigger.uses == [.object(orders, .table)] && trigger.usedBy.isEmpty)
        }
    }
}
