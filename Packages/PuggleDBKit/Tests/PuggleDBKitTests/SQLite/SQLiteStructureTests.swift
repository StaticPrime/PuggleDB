import Foundation
import Testing
@testable import PuggleDBKit

/// SQLite's structure changes on a real database file: tables made from the forms' drafts, edits made in place where
/// ALTER TABLE can, rebuilds that keep rows, rowids, AUTOINCREMENT, indexes, triggers and views, foreign keys checked
/// before a rebuild is kept, and changes refused with a sentence.
@Suite("SQLite structure")
struct SQLiteStructureTests {
    let dialect = SQLiteDialect()
    let reader = SQLiteCatalogReader()

    func details(_ name: String, _ session: any RelationalSession) async throws -> RelationalTableDetails {
        try await reader.details(of: SQLiteCatalogFixture.ref(name), session: session)
    }

    /// Runs a plan the way the structure tab does: one statement on its own, several in a transaction of their own.
    func run(_ plan: RelationalChangePlan, on session: any RelationalSession) async throws {
        if plan.statements.count == 1 {
            _ = try await session.execute(plan.statements[0] + ";", in: "main")
            return
        }
        try await session.withConnection(to: "main") { connection in
            _ = try await connection.execute("BEGIN")
            for statement in plan.statements { _ = try await connection.execute(statement + ";") }
            _ = try await connection.execute("COMMIT")
        }
    }

    func rows(_ sql: String, _ session: any RelationalSession) async throws -> [[String?]] {
        try await session.query(sql, in: "main").rows
    }

    @Test("A new table with its keys, checks, foreign keys, AUTOINCREMENT, WITHOUT ROWID and STRICT, and the other statements")
    func createTable() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            let columns = [RelationalColumnDraft(name: "id", type: "INTEGER", identity: .init()),
                           RelationalColumnDraft(name: "customer id", type: "INTEGER", isNullable: false, comment: "Who"),
                           RelationalColumnDraft(name: "price", type: "REAL", defaultExpression: "1.5 * 2", collation: nil),
                           RelationalColumnDraft(name: "code", type: "TEXT", defaultExpression: "'x'", collation: "NOCASE"),
                           RelationalColumnDraft(name: "twice", type: "REAL", computedExpression: "price * 2", isPersisted: true)]
            let constraints = [RelationalConstraintDraft(kind: .primaryKey, columns: ["id"]),
                               RelationalConstraintDraft(name: "one_code", kind: .unique, columns: ["customer id", "code"]),
                               RelationalConstraintDraft(kind: .check, expression: "price >= 0"),
                               RelationalConstraintDraft(kind: .foreignKey, columns: ["customer id"],
                                                         foreignKey: RelationalForeignKeyTarget(table: SQLiteCatalogFixture.ref("customers"), columns: ["id"]),
                                                         onDelete: .cascade, isDeferrable: true)]
            let create = dialect.createTable(SQLiteCatalogFixture.ref("sales"), columns: columns, constraints: constraints, comment: "Sales")
            #expect(create == ["""
                CREATE TABLE main.sales ( -- Sales
                  id INTEGER PRIMARY KEY AUTOINCREMENT,
                  "customer id" INTEGER NOT NULL, -- Who
                  price REAL DEFAULT (1.5 * 2),
                  code TEXT DEFAULT 'x' COLLATE NOCASE,
                  twice REAL GENERATED ALWAYS AS (price * 2) STORED,
                  CONSTRAINT one_code UNIQUE ("customer id", code),
                  CHECK (price >= 0),
                  FOREIGN KEY ("customer id") REFERENCES customers (id) ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED
                )
                """])
            _ = try await session.execute(create[0], in: "main")
            let sales = try await details("sales", session)
            #expect(sales.object.comment == "Sales" && sales.columns.map(\.name) == ["id", "customer id", "price", "code", "twice"])
            #expect(sales.columns[0].identity == .byDefault && sales.columns[1].comment == "Who" && sales.columns[3].collation == "NOCASE")
            #expect(sales.constraints.map(\.kind) == [.primaryKey, .unique, .check, .foreignKey] && sales.constraints[1].name == "one_code")
            #expect(sales.constraints[3].onDelete == .cascade && sales.constraints[3].isDeferrable)
            let keyed = dialect.createTable(SQLiteCatalogFixture.ref("pairs"), columns: [RelationalColumnDraft(name: "a", type: "INT"), RelationalColumnDraft(name: "b", type: "TEXT")],
                                            constraints: [RelationalConstraintDraft(kind: .primaryKey, columns: ["a", "b"])], comment: "", withoutRowID: true, isStrict: true)
            _ = try await session.execute(keyed[0], in: "main")
            #expect(try await details("pairs", session).properties["STRICT"] == "Yes" && keyed[0].hasSuffix(") WITHOUT ROWID, STRICT"))

            // The other statements, each as SQLite takes it.
            let sales2 = SQLiteCatalogFixture.ref("sales")
            for statement in dialect.addColumn(RelationalColumnDraft(name: "note", type: "TEXT", defaultExpression: "'-'"), to: sales2)
                + dialect.createIndex(RelationalIndexDraft(name: "sales by code", keys: [RelationalIndexKey(column: "lower(code)", isExpression: true),
                                                                                         RelationalIndexKey(column: "price", isDescending: true)], predicate: "price > 0"), on: sales2)
                + dialect.addConstraint(RelationalConstraintDraft(kind: .unique, columns: ["note"]), to: sales2)
                + dialect.dropColumn("twice", from: sales2, cascade: false) + dialect.truncate([sales2], options: [])
                + dialect.rename(sales2, kind: .table, to: "sold") {
                _ = try await session.execute(statement, in: "main")
            }
            let sold = try await details("sold", session)
            #expect(sold.indexes.map(\.name).filter { !$0.hasPrefix("sqlite_") }.sorted() == ["sales by code", "sales_note_unique"] && sold.columns.map(\.name).last == "note")
            #expect(dialect.drop(.index(SQLiteCatalogFixture.ref("sold"), "sales by code"), cascade: false) == ["DROP INDEX main.\"sales by code\""])
            #expect(dialect.drop(.object(SQLiteCatalogFixture.ref("big_orders"), .view), cascade: false) == ["DROP VIEW main.big_orders"])
            #expect(dialect.drop(.trigger(SQLiteCatalogFixture.ref("orders"), "orders_touch"), cascade: false) == ["DROP TRIGGER main.orders_touch"])
            #expect(dialect.addConstraint(RelationalConstraintDraft(kind: .check, expression: "1"), to: sales2).isEmpty && dialect.setComment("x", on: .object(sales2, .table)).isEmpty)
        }
    }

    @Test("Several tables are emptied in one transaction whose foreign keys are checked as it commits, in any order")
    func truncateSeveral() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            _ = try await session.execute("""
                CREATE TABLE owners (id INTEGER PRIMARY KEY);
                CREATE TABLE pets (id INTEGER PRIMARY KEY, owner_id INTEGER NOT NULL REFERENCES owners (id));
                CREATE TABLE tags (name TEXT);
                INSERT INTO owners VALUES (1), (2);
                INSERT INTO pets VALUES (1, 1), (2, 2);
                INSERT INTO tags VALUES ('good');
                """, in: "main")
            let owners = SQLiteCatalogFixture.ref("owners"), pets = SQLiteCatalogFixture.ref("pets"), tags = SQLiteCatalogFixture.ref("tags")
            func together(_ statements: [String]) async throws {
                try await session.withConnection(to: "main") { connection in
                    _ = try await connection.execute("BEGIN")
                    do {
                        for statement in statements { _ = try await connection.execute(statement + ";") }
                        _ = try await connection.execute("COMMIT")
                    } catch {
                        _ = try? await connection.execute("ROLLBACK")
                        throw error
                    }
                }
            }
            func counts() async throws -> [String?] {
                try await rows("SELECT (SELECT count(*) FROM owners), (SELECT count(*) FROM pets), (SELECT count(*) FROM tags)", session).first ?? []
            }

            #expect(dialect.truncate([owners], options: []) == ["DELETE FROM main.owners"])
            let both = dialect.truncate([owners, pets], options: [])
            #expect(both == ["PRAGMA defer_foreign_keys = ON", "DELETE FROM main.owners", "DELETE FROM main.pets"])
            // The table pointed at first: checked as each row goes, the keys stop it; checked as the transaction commits,
            // they don't, as the rows pointing at it are gone by then.
            await #expect(throws: (any Error).self) { try await together(Array(both.dropFirst())) }
            #expect(try await counts() == ["2", "2", "1"])
            try await together(both)
            #expect(try await counts() == ["0", "0", "1"])

            // Rows left pointing at a table emptied with another stop the commit, and nothing is changed.
            _ = try await session.execute("INSERT INTO owners VALUES (1), (2); INSERT INTO pets VALUES (1, 1), (2, 2);", in: "main")
            await #expect(throws: (any Error).self) { try await together(dialect.truncate([owners, tags], options: [])) }
            #expect(try await counts() == ["2", "2", "1"])
        }
    }

    @Test("Renames, columns SQLite can add, unused columns and indexes change in place")
    func inPlace() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            let customers = try await details("customers", session)
            let plan = dialect.plan([.renameColumn(name: "name", to: "full name"), .addColumn(RelationalColumnDraft(name: "tier", type: "TEXT", isNullable: false, defaultExpression: "'basic'")),
                                     .addIndex(RelationalIndexDraft(name: "by_tier", keys: [RelationalIndexKey(column: "tier")])),
                                     .alterColumn(name: "full name", draft: RelationalColumnDraft(name: "Full Name", type: "TEXT", defaultExpression: "'anon'"))],
                                    for: customers)
            #expect(!plan.requiresRebuild && plan.notes.isEmpty)
            #expect(plan.statements == ["ALTER TABLE main.customers RENAME COLUMN name TO \"full name\"", "ALTER TABLE main.customers ADD COLUMN tier TEXT NOT NULL DEFAULT 'basic'",
                                        "CREATE INDEX main.by_tier ON customers (tier)", "ALTER TABLE main.customers RENAME COLUMN \"full name\" TO \"Full Name\""])
            try await run(plan, on: session)
            #expect(try await rows("SELECT \"Full Name\", tier FROM customers", session) == [["anon", "basic"]])
            let after = try await details("customers", session)
            let dropping = dialect.plan([.dropIndex(name: "by_tier"), .dropColumn(name: "tier")], for: after)
            #expect(dropping.statements == ["DROP INDEX main.by_tier", "ALTER TABLE main.customers DROP COLUMN tier"] && !dropping.requiresRebuild)
            try await run(dropping, on: session)
            #expect(try await details("customers", session).columns.map(\.name) == ["id", "email", "Full Name"])
        }
    }

    @Test("A rebuild keeps rows, rowids, AUTOINCREMENT's number, indexes, triggers and the views and keys that use the table")
    func rebuild() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            _ = try await session.execute("INSERT INTO orders (customer_id, total, code) VALUES (1, 20, 'b'); INSERT INTO orders (total) VALUES (5); DELETE FROM orders WHERE total = 5;"
                                          + " INSERT INTO lines VALUES (1, 1, 'pen')", in: "main")
            let before = try await rows("SELECT rowid, id, customer_id, total, code FROM orders ORDER BY id", session)
            let orders = try await details("orders", session)
            let total = try #require(orders.columns.first { $0.name == "total" })
            var draft = SQLiteTablePlanner.draft(of: total)
            draft.type = "FLOAT"
            draft.isNullable = false
            draft.defaultExpression = "0"
            let edits: [RelationalTableEdit] = [.alterColumn(name: "total", draft: draft), .renameColumn(name: "code", to: "item_code"), .moveColumn(name: "item_code", to: 1),
                                                .addConstraint(RelationalConstraintDraft(name: "short_code", kind: .check, expression: "length(item_code) < 10")),
                                                .addColumn(RelationalColumnDraft(name: "placed", type: "TEXT", defaultExpression: "CURRENT_TIMESTAMP")),
                                                .setComment(column: nil, text: "What was bought")]
            let plan = dialect.plan(edits, for: orders)
            #expect(plan.requiresRebuild && plan.statements.count == 1 && plan.notes.count >= 3)
            let script = plan.statements[0]
            #expect(script.hasPrefix("PRAGMA foreign_keys = OFF;\nBEGIN;\nCREATE TABLE main.puggledb_rebuild_orders ( -- What was bought\n") && script.hasSuffix("COMMIT;\nPRAGMA foreign_keys = ON"))
            #expect(script.contains("ALTER TABLE main.orders RENAME COLUMN code TO item_code") && script.contains("CONSTRAINT short_code CHECK (length(code) < 10)"))
            try await run(plan, on: session)

            let after = try await details("orders", session)
            #expect(after.columns.map(\.name) == ["id", "item_code", "customer_id", "total", "doubled", "label", "placed"])
            #expect(after.columns[3].type.name == "FLOAT" && !after.columns[3].isNullable && after.object.comment == "What was bought")
            #expect(try await rows("SELECT rowid, id, customer_id, total, item_code FROM orders ORDER BY id", session) == before)
            #expect(try await rows("SELECT seq FROM sqlite_sequence WHERE name = 'orders'", session) == [["3"]])
            #expect(after.indexes.first?.definition.contains("lower(item_code)") == true && after.triggers.map(\.name) == ["orders_touch"])
            #expect(try await rows("SELECT id FROM big_orders", session) == [["1"]])
            #expect(try await rows("PRAGMA foreign_key_check", session).isEmpty)
            #expect(try await rows("PRAGMA foreign_keys", session) == [["1"]])
            _ = try await session.execute("INSERT INTO orders (total, item_code) VALUES (1, 'c')", in: "main")
            #expect(try await rows("SELECT max(id) FROM orders", session) == [["4"]])
            await #expect(throws: (any Error).self) { _ = try await session.execute("INSERT INTO orders (total, item_code) VALUES (1, 'much too long')", in: "main") }
        }
    }

    @Test("Columns that swap names, a dropped key and column, and rowids kept without an INTEGER PRIMARY KEY")
    func rebuildNamesAndKeys() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            _ = try await session.execute("UPDATE customers SET name = 'Ann'; INSERT INTO notes (rowid, body) VALUES (7, 'seven'), (9, 'nine')", in: "main")
            let customers = try await details("customers", session)
            let swap = dialect.plan([.renameColumn(name: "email", to: "contact"), .renameColumn(name: "name", to: "email"), .renameColumn(name: "contact", to: "name"),
                                     .dropIndex(name: "sqlite_autoindex_customers_1"), .dropConstraint(name: "email_shape")], for: customers)
            #expect(swap.requiresRebuild && swap.statements[0].contains("RENAME COLUMN email TO puggledb_rename_1"))
            try await run(swap, on: session)
            let after = try await details("customers", session)
            #expect(after.columns.map(\.name) == ["id", "name", "email"] && after.indexes.isEmpty && after.constraints.map(\.kind) == [.primaryKey])
            #expect(try await rows("SELECT rowid, id, name, email FROM customers", session) == [["1", "1", "a@b.c", "Ann"]])
            // The view's and the other tables' foreign keys to “customers” still name its columns.
            #expect(try await rows("PRAGMA foreign_key_check", session).isEmpty)

            let notes = try await details("notes", session)
            let added = dialect.plan([.renameColumn(name: "body", to: "old_body"), .addColumn(RelationalColumnDraft(name: "body", type: "TEXT")),
                                      .moveColumn(name: "body", to: 0)], for: notes)
            #expect(added.statements.count == 1 && added.requiresRebuild)
            try await run(added, on: session)
            #expect(try await details("notes", session).columns.map(\.name) == ["body", "old_body"])
            #expect(try await rows("SELECT rowid, old_body, body FROM notes ORDER BY rowid", session) == [["7", "seven", nil], ["9", "nine", nil]])
        }
    }

    @Test("A rebuild that would break foreign keys is rolled back with a sentence")
    func foreignKeyCheck() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            _ = try await session.execute("PRAGMA foreign_keys = OFF; INSERT INTO orders (customer_id, total) VALUES (99, 1); PRAGMA foreign_keys = ON", in: "main")
            let orders = try await details("orders", session)
            let plan = dialect.plan([.moveColumn(name: "code", to: 0)], for: orders)
            #expect(plan.statements[0].contains("pragma_foreign_key_check('orders', 'main')"))
            do {
                try await run(plan, on: session)
                Issue.record("The rebuild was kept.")
            } catch {
                #expect(error.localizedDescription.contains("Rows of “orders” would refer to rows of “customers” that aren’t there, so nothing was changed."))
            }
            #expect(try await details("orders", session).columns.map(\.name).first == "id")
            #expect(try await rows("PRAGMA foreign_keys", session) == [["1"]])
            #expect(try await rows("SELECT count(*) FROM sqlite_temp_schema", session) == [["0"]])

            // A connection that doesn't enforce foreign keys leaves them alone and doesn't check them.
            var profile = session.profile
            profile.enforcesForeignKeys = false
            let lenient = try await SQLiteConnector().open(profile)
            let lenientPlan = try await dialect.plan([.moveColumn(name: "code", to: 0)], for: orders, session: lenient)
            #expect(!lenientPlan.statements[0].contains("foreign_key") && lenientPlan.statements[0].hasPrefix("BEGIN;"))
            await lenient.disconnect()
        }
    }

    @Test("Changes SQLite can't make, or that would lose data, are refused with a sentence")
    func refusals() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            func refusal(_ edits: [RelationalTableEdit], _ table: String) async throws -> String? {
                let plan = dialect.plan(edits, for: try await details(table, session))
                return plan.statements.isEmpty ? plan.notes.first : nil
            }
            let orders = try await details("orders", session)
            let code = try #require(orders.columns.first { $0.name == "code" })
            var generated = SQLiteTablePlanner.draft(of: code)
            generated.computedExpression = "'x'"
            #expect(try await refusal([.alterColumn(name: "code", draft: generated)], "orders")?.hasPrefix("Making “code” a generated column would replace") == true)
            #expect(try await refusal([.dropColumn(name: "total")], "orders") == "The trigger “orders_touch” uses “total”, so it can’t be dropped: change or drop the trigger first.")
            #expect(try await refusal([.dropColumn(name: "id")], "orders")?.hasPrefix("“lines” refers to “id” with a foreign key") == true)
            _ = try await session.execute("CREATE TABLE gen (a INTEGER, b AS (a + 1))", in: "main")
            #expect(try await refusal([.dropColumn(name: "a")], "gen")?.hasPrefix("The generated column “b” is computed from “a”") == true)
            #expect(try await refusal([.dropConstraint(name: "PRIMARY KEY")], "lines")?.hasPrefix("A WITHOUT ROWID table needs a primary key") == true)
            #expect(try await refusal([.addColumn(RelationalColumnDraft(name: "x", type: "TEXT", identity: .init()))], "notes")?.hasPrefix("AUTOINCREMENT needs a column of type INTEGER") == true)
            #expect(try await refusal([.addColumn(RelationalColumnDraft(name: "x", type: "INTEGER", identity: .init()))], "orders")?.hasSuffix("and the table has one already.") == true)
            #expect(try await refusal([.dropColumn(name: "body")], "notes") == "“body” is the table’s only column, and a table needs one.")
            #expect(try await refusal([.addColumn(RelationalColumnDraft(name: "x", type: "TEXT"))], "docs")?.hasPrefix("“docs” is a virtual table") == true)
            #expect(try await refusal([.addColumn(RelationalColumnDraft(name: "x", type: "TEXT"))], "docs_data")?.hasPrefix("“docs_data” belongs to a virtual table") == true)
            #expect(try await refusal([.addColumn(RelationalColumnDraft(name: "x", type: "TEXT"))], "sqlite_sequence") == "SQLite keeps “sqlite_sequence” itself, so it can’t be changed.")
            #expect(try await refusal([.addConstraint(RelationalConstraintDraft(kind: .foreignKey, columns: ["body"],
                                                                                foreignKey: RelationalForeignKeyTarget(table: SQLiteCatalogFixture.ref("x", in: "temp"), columns: ["id"])))], "notes")?
                .hasPrefix("A foreign key can only refer to a table in its own database") == true)
        }
    }
}
