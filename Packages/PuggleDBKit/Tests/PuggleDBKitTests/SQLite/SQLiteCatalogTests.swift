import Foundation
import Testing
@testable import PuggleDBKit

/// A database for the catalog's and explorer's tests: tables with every kind of constraint, generated columns,
/// AUTOINCREMENT, WITHOUT ROWID and STRICT, a rowid table, a view with an INSTEAD OF trigger, an index on an expression
/// with a WHERE, and an FTS5 table with its shadow tables.
enum SQLiteCatalogFixture {
    static let schema = """
        CREATE TABLE customers ( -- People who buy
          id INTEGER PRIMARY KEY,
          email TEXT NOT NULL UNIQUE COLLATE NOCASE, -- Where receipts go
          name TEXT DEFAULT 'anon',
          CONSTRAINT email_shape CHECK (email LIKE '%@%')
        );
        CREATE TABLE orders (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          customer_id INTEGER REFERENCES customers ON DELETE CASCADE,
          total REAL CHECK (total >= 0),
          doubled REAL GENERATED ALWAYS AS (total * 2) STORED,
          label TEXT AS (upper(code)),
          code TEXT
        );
        CREATE INDEX orders_by_label ON orders (lower(code) DESC, total) WHERE total > 0;
        CREATE TABLE lines (
          order_id INTEGER NOT NULL,
          position INTEGER NOT NULL,
          item TEXT,
          PRIMARY KEY (order_id, position),
          CONSTRAINT line_order FOREIGN KEY (order_id) REFERENCES orders (id) ON UPDATE SET NULL DEFERRABLE INITIALLY DEFERRED
        ) WITHOUT ROWID, STRICT;
        CREATE TABLE notes (body TEXT);
        CREATE TABLE odd (rowid TEXT, oid TEXT);
        CREATE VIEW big_orders AS SELECT id, total FROM orders WHERE total > 100;
        CREATE TRIGGER orders_touch AFTER UPDATE OF total ON orders BEGIN UPDATE orders SET code = 'x' WHERE id = new.id; END;
        CREATE TRIGGER big_orders_insert INSTEAD OF INSERT ON big_orders BEGIN INSERT INTO orders (total) VALUES (new.total); END;
        CREATE VIRTUAL TABLE docs USING fts5(title, body);
        INSERT INTO customers (email) VALUES ('a@b.c');
        INSERT INTO orders (customer_id, total, code) VALUES (1, 150, 'abc');
        """

    /// A new database with the fixture's schema in a folder of its own, open, for `body`; closed and removed afterwards.
    static func withDatabase(_ body: (any SQLiteSession, SQLiteTestFolder) async throws -> Void) async throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        let profile = try await SQLiteConnector().createDatabase(at: folder.file("shop.sqlite"))
        let session = try await SQLiteConnector().open(profile)
        do {
            _ = try await session.execute(schema, in: "main")
            try await body(session, folder)
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }

    static func ref(_ name: String, in database: String = "main") -> RelationalObjectRef {
        RelationalObjectRef(database: database, schema: "", name: name)
    }
}

/// SQLite's catalog reader on a real database file: objects and their traits, columns from `pragma_table_xinfo` with what
/// the CREATE statement adds, constraints, indexes, triggers, views, virtual tables, rowids, definitions, counts and sizes.
@Suite("SQLite catalog")
struct SQLiteCatalogTests {
    let reader = SQLiteCatalogReader()

    @Test("Tables and views by name, with virtual, shadow and SQLite's own tables marked")
    func objects() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            let objects = try await reader.allObjects(in: "main", session: session)
            #expect(objects.map(\.ref.name) == ["big_orders", "customers", "docs", "docs_config", "docs_content", "docs_data", "docs_docsize", "docs_idx",
                                                "lines", "notes", "odd", "orders", "sqlite_sequence"])
            let byName = Dictionary(uniqueKeysWithValues: objects.map { ($0.ref.name, $0) })
            #expect(byName["big_orders"]?.kind == .view && byName["orders"]?.kind == .table)
            #expect(byName["docs"]?.traits == [.virtual] && byName["docs_data"]?.traits == [.shadow] && byName["sqlite_sequence"]?.traits == [.system])
            #expect(byName["customers"]?.comment == "People who buy" && byName["customers"]?.estimatedRows == -1)
            #expect(objects.allSatisfy { $0.ref.database == "main" && $0.ref.schema == "" })
            #expect(try await reader.schemas(in: "main", session: session).map(\.name) == [""])
            #expect(reader.folders.map(\.id) == ["tables", "views"])
        }
    }

    @Test("Row counts come from ANALYZE's statistics, sizes from dbstat, exact counts from count(*)")
    func countsAndSizes() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            _ = try await session.execute("ANALYZE", in: "main")
            let objects = try await reader.objects(in: "", database: "main", session: session)
            let orders = try #require(objects.first { $0.ref.name == "orders" })
            #expect(orders.estimatedRows == 1 && (orders.totalSize ?? 0) >= 4096 * 2)
            #expect(try await reader.exactRowCount(of: SQLiteCatalogFixture.ref("orders"), session: session, timeout: .seconds(5)) == 1)
            let details = try await reader.details(of: SQLiteCatalogFixture.ref("orders"), session: session)
            #expect(details.tableSize == 4096 && details.indexesSize == 4096 && details.object.estimatedRows == 1)
        }
    }

    @Test("Columns: types, NOT NULL, defaults, collations, comments, keys, AUTOINCREMENT and generated columns")
    func columns() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            let customers = try await reader.columns(of: SQLiteCatalogFixture.ref("customers"), session: session)
            #expect(customers.map(\.name) == ["id", "email", "name"] && customers.map(\.position) == [1, 2, 3])
            #expect(customers[0].isPrimaryKey && customers[0].identity == .none && customers[0].type == RelationalColumnType(name: "INTEGER", category: .integer, nativeID: "INTEGER"))
            #expect(!customers[1].isNullable && customers[1].collation == "NOCASE" && customers[1].comment == "Where receipts go")
            #expect(customers[2].defaultExpression == "'anon'" && customers[2].isNullable)
            let orders = try await reader.columns(of: SQLiteCatalogFixture.ref("orders"), session: session)
            #expect(orders.map(\.name) == ["id", "customer_id", "total", "doubled", "label", "code"])
            #expect(orders[0].identity == .byDefault && orders[0].isWritable)
            #expect(orders[1].references == RelationalForeignKeyTarget(table: SQLiteCatalogFixture.ref("customers"), columns: ["id"]))
            #expect(orders[3].computedExpression == "total * 2" && orders[3].isPersisted && !orders[3].isWritable)
            #expect(orders[4].computedExpression == "upper(code)" && !orders[4].isPersisted)
            let lines = try await reader.columns(of: SQLiteCatalogFixture.ref("lines"), session: session)
            #expect(lines.map(\.isPrimaryKey) == [true, true, false] && lines.map(\.type.nativeID) == ["INTEGER", "INTEGER", "TEXT"])
            let docs = try await reader.columns(of: SQLiteCatalogFixture.ref("docs"), session: session)
            #expect(docs.filter { !$0.isHidden }.map(\.name) == ["title", "body"])
            let all = try await reader.columnsByObject(in: "", database: "main", session: session)
            #expect(all[SQLiteCatalogFixture.ref("orders")]?.map(\.name) == orders.map(\.name))
            #expect(all[SQLiteCatalogFixture.ref("big_orders")]?.map(\.name) == ["id", "total"])
            #expect(all[SQLiteCatalogFixture.ref("customers")]?[1].comment == "Where receipts go")
        }
    }

    @Test("A table's details: keys, checks and foreign keys with their names, indexes with their constraints, triggers, references")
    func tableDetails() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            let customers = try await reader.details(of: SQLiteCatalogFixture.ref("customers"), session: session)
            #expect(customers.constraints.map(\.name) == ["PRIMARY KEY", "UNIQUE (email)", "email_shape"])
            #expect(customers.constraints.map(\.kind) == [.primaryKey, .unique, .check])
            #expect(customers.constraints[2].definition == "email LIKE '%@%'" && customers.constraints[2].columns == ["email"])
            #expect(customers.constraints[1].index == "sqlite_autoindex_customers_1")
            #expect(customers.indexes.map(\.name) == ["sqlite_autoindex_customers_1"] && customers.indexes[0].constraint == "UNIQUE (email)")
            #expect(customers.indexes[0].isUnique && customers.indexes[0].definition.isEmpty)
            #expect(customers.referencedBy == [RelationalConstraintReference(table: SQLiteCatalogFixture.ref("orders"),
                                                                            constraint: "FOREIGN KEY (customer_id) REFERENCES customers",
                                                                            columns: ["customer_id"], referencedColumns: ["id"])])
            #expect(customers.rowIDName == nil && customers.rowIdentity == ["id"] && customers.properties["STRICT"] == "No")
            #expect(customers.definition?.hasPrefix("CREATE TABLE customers ( -- People who buy") == true)

            let orders = try await reader.details(of: SQLiteCatalogFixture.ref("orders"), session: session)
            let key = try #require(orders.constraints.first { $0.kind == .foreignKey })
            #expect(key.name == "FOREIGN KEY (customer_id) REFERENCES customers" && key.onDelete == .cascade && key.onUpdate == RelationalConstraint.Action.noAction)
            #expect(key.foreignKey == RelationalForeignKeyTarget(table: SQLiteCatalogFixture.ref("customers"), columns: ["id"]))
            #expect(key.definition == "FOREIGN KEY (customer_id) REFERENCES customers ON DELETE CASCADE")
            #expect(orders.constraints.contains { $0.kind == .check && $0.name == "CHECK (total >= 0)" && $0.columns == ["total"] })
            let index = try #require(orders.indexes.first)
            #expect(index.name == "orders_by_label" && index.predicate == "total > 0" && !index.isUnique)
            #expect(index.keys == [RelationalIndexKey(column: "lower(code)", isDescending: true, isExpression: true), RelationalIndexKey(column: "total")])
            #expect(orders.triggers.map(\.name) == ["orders_touch"] && orders.triggers[0].timing == "AFTER" && orders.triggers[0].events == ["UPDATE OF total"])
            #expect(orders.properties["Last AUTOINCREMENT value"] == "1" && orders.properties["Rows found by"] == "rowid")

            let lines = try await reader.details(of: SQLiteCatalogFixture.ref("lines"), session: session)
            #expect(lines.properties["Rows found by"] == "Primary key (WITHOUT ROWID)" && lines.properties["STRICT"] == "Yes")
            #expect(lines.rowIDName == nil && lines.rowIdentity == ["order_id", "position"])
            let lineKey = try #require(lines.constraints.first { $0.kind == .foreignKey })
            #expect(lineKey.name == "line_order" && lineKey.isDeferrable && lineKey.onUpdate == .setNull)
            #expect(lines.indexes.map(\.name) == ["sqlite_autoindex_lines_1"] && lines.indexes[0].isPrimary && lines.indexes[0].constraint == "PRIMARY KEY")
        }
    }

    @Test("Rows are found by rowid in a table without an INTEGER PRIMARY KEY, by a name no column took")
    func rowIDs() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            let notes = try await reader.details(of: SQLiteCatalogFixture.ref("notes"), session: session)
            #expect(notes.rowIDName == "rowid" && notes.rowIdentity == ["rowid"])
            let odd = try await reader.details(of: SQLiteCatalogFixture.ref("odd"), session: session)
            #expect(odd.rowIDName == "_rowid_")
            _ = try await session.execute("CREATE TABLE descending (id INTEGER PRIMARY KEY DESC, x); CREATE TABLE typed (id INT PRIMARY KEY, x)", in: "main")
            #expect(try await reader.details(of: SQLiteCatalogFixture.ref("descending"), session: session).rowIDName == "rowid")
            #expect(try await reader.details(of: SQLiteCatalogFixture.ref("typed"), session: session).rowIDName == "rowid")
        }
    }

    @Test("Views, virtual tables and their shadow tables")
    func viewsAndVirtualTables() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            let view = try await reader.details(of: SQLiteCatalogFixture.ref("big_orders"), session: session)
            #expect(view.object.kind == .view && view.viewDefinition == "SELECT id, total FROM orders WHERE total > 100")
            #expect(view.triggers.map(\.timing) == ["INSTEAD OF"] && view.triggers[0].events == ["INSERT"] && view.columns.map(\.name) == ["id", "total"])
            let docs = try await reader.details(of: SQLiteCatalogFixture.ref("docs"), session: session)
            #expect(docs.properties["Module"] == "fts5" && docs.properties["Arguments"] == "title, body")
            #expect(docs.properties["Shadow tables"] == "docs_data, docs_idx, docs_content, docs_docsize, docs_config")
            #expect(docs.rowIDName == "rowid" && docs.constraints.isEmpty)
            let shadow = try await reader.details(of: SQLiteCatalogFixture.ref("docs_data"), session: session)
            #expect(shadow.properties["Shadow table of"] == "docs" && shadow.object.traits == [.shadow])
        }
    }

    @Test("Definitions: a table's statement with its indexes and triggers; a constraint's index says what made it")
    func definitions() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            let orders = try await reader.definition(of: .object(SQLiteCatalogFixture.ref("orders"), .table), session: session)
            #expect(orders.hasPrefix("CREATE TABLE orders (\n  id INTEGER PRIMARY KEY AUTOINCREMENT,"))
            #expect(orders.contains("\n\nCREATE INDEX orders_by_label ON orders (lower(code) DESC, total) WHERE total > 0;\n\nCREATE TRIGGER orders_touch"))
            let auto = try await reader.definition(of: .index(SQLiteCatalogFixture.ref("customers"), "sqlite_autoindex_customers_1"), session: session)
            #expect(auto == "-- “sqlite_autoindex_customers_1” is made by a PRIMARY KEY or UNIQUE constraint of “customers”.\n")
            let trigger = try await reader.definition(of: .trigger(SQLiteCatalogFixture.ref("big_orders"), "big_orders_insert"), session: session)
            #expect(trigger.hasPrefix("CREATE TRIGGER big_orders_insert INSTEAD OF INSERT") && trigger.hasSuffix("END;\n"))
            await #expect(throws: SQLiteCatalogError.self) {
                _ = try await reader.details(of: SQLiteCatalogFixture.ref("gone"), session: session)
            }
        }
    }

    @Test("temp and attached databases have catalogs of their own")
    func otherDatabases() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, folder in
            let archive = try await SQLiteConnector().createDatabase(at: folder.file("archive.sqlite"))
            try await session.attach(SQLiteAttachment(schemaName: "archive", fileBookmark: archive.fileBookmark, path: archive.path))
            _ = try await session.execute("CREATE TABLE archive.old_orders (id INTEGER PRIMARY KEY, total REAL)", in: "main")
            // A temporary table is its connection's: the pool lends the one that made it again, the last given back.
            _ = try await session.execute("CREATE TEMP TABLE scratch (x TEXT DEFAULT 'y')", in: "main")
            let temp = try await reader.allObjects(in: "temp", session: session)
            #expect(temp.map(\.ref) == [SQLiteCatalogFixture.ref("scratch", in: "temp")])
            let old = try await reader.details(of: SQLiteCatalogFixture.ref("old_orders", in: "archive"), session: session)
            #expect(old.columns.map(\.name) == ["id", "total"] && old.properties["Database"] == "archive")
            #expect(try await reader.allObjects(in: "archive", session: session).map(\.ref.name) == ["old_orders"])
        }
    }
}
