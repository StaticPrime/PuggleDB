import Foundation
import Testing
@testable import PuggleDBKit

/// SQLite's table tab SQL on real database files: pages found by the rowid or the key, the builder's clauses written,
/// run and read back the same, row changes submitted the way a table tab submits them (one transaction, one row each,
/// read back as stored), views changed through INSTEAD OF triggers, and INSERT statements that make the same rows.
@Suite("SQLite query writing")
struct SQLiteQueryTests {
    let dialect = SQLiteDialect()
    let reader = SQLiteCatalogReader()

    typealias Statement = (sql: String, parameters: [RelationalParameter])

    struct Miscount: Error {
        let count: Int
    }

    static let things = """
        CREATE TABLE things (id INTEGER PRIMARY KEY, name TEXT, price REAL, flag BOOLEAN, data BLOB, info JSON, extra);
        INSERT INTO things VALUES
          (1, 'Widget 50%_off', 9.5, 1, x'01', '{"a b": 1}', 7),
          (2, 'Widget 50 off', 9.5, 1, x'01', '{"a b": 1}', 7),
          (15, 'Widget 50%_off', 9.5, 0, x'01', '{"a b": 1}', 'x'),
          (4, 'Widget 50%_off', 9.5, 0, x'01', '{"c": 1}', x'00FF'),
          (5, 'Widget 50%_off', 9.5, 0, x'01', '{"a b": 2}', x'00FF');
        """

    /// Runs statements the way a table tab submits them: in one transaction on one connection, rolled back when one fails
    /// or, unless they insert, one answering with a single count didn't touch one row. Each statement's results.
    func submit(_ statements: [Statement], inserting: Bool = false, session: any SQLiteSession) async throws -> [[RelationalResult]] {
        let verbs = dialect.transactionVerbs
        return try await session.withConnection(to: "main") { connection in
            _ = try await connection.execute(verbs.begin)
            var results: [[RelationalResult]] = []
            do {
                for statement in statements {
                    let ran = try await connection.execute(statement.sql, parameters: statement.parameters)
                    if !inserting, ran.count == 1, let count = ran[0].rowsAffected, count != 1 { throw Miscount(count: count) }
                    results.append(ran)
                }
                _ = try await connection.execute(verbs.commit)
            } catch {
                _ = try? await connection.execute(verbs.rollback)
                throw error
            }
            return results
        }
    }

    func rows(_ sql: String, _ session: any SQLiteSession) async throws -> [RelationalRow] {
        try await session.query(sql, in: "main").rows
    }

    @Test("Pages read the rowid or the key, in order, with the filter bar's clauses as typed")
    func pages() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            _ = try await session.execute("INSERT INTO notes VALUES ('note 1'), ('other'), ('note 2'), ('note 3'); INSERT INTO odd VALUES ('r', 'o');"
                                          + "INSERT INTO lines VALUES (1, 1, 'pen'), (1, 2, 'cap');", in: "main")
            let notes = try await reader.details(of: SQLiteCatalogFixture.ref("notes"), session: session)
            #expect(notes.rowIdentity == ["rowid"])
            let query = RelationalTableQuery(object: SQLiteCatalogFixture.ref("notes"), whereClause: "WHERE body LIKE 'note%' -- just notes", orderBy: "")
            let page = dialect.pageSQL(query, offset: 1, limit: 2, identity: notes.rowIdentity)
            #expect(page == "SELECT rowid, * FROM main.notes WHERE body LIKE 'note%' -- just notes\nORDER BY rowid LIMIT 2 OFFSET 1")
            let read = try await session.query(page, in: "main")
            #expect(read.columns.map(\.name) == ["rowid", "body"] && read.rows == [["3", "note 2"], ["4", "note 3"]])
            #expect(dialect.countSQL(query) == "SELECT count(*) FROM main.notes WHERE body LIKE 'note%' -- just notes\n")
            #expect(try await rows(dialect.countSQL(query), session) == [["3"]])
            let sorted = RelationalTableQuery(object: SQLiteCatalogFixture.ref("notes"), whereClause: "body <> 'other';", orderBy: "ORDER BY body DESC")
            #expect(dialect.selectSQL(sorted) == "SELECT * FROM main.notes WHERE body <> 'other' ORDER BY body DESC")
            #expect(try await rows(dialect.pageSQL(sorted, offset: 0, limit: 1, identity: ["rowid"]), session) == [["4", "note 3"]])

            // A rowid read by another name keeps it; a key the columns leave out is read after them.
            let odd = try await reader.details(of: SQLiteCatalogFixture.ref("odd"), session: session)
            let oddPage = dialect.pageSQL(RelationalTableQuery(object: SQLiteCatalogFixture.ref("odd")), offset: 0, limit: 50, identity: odd.rowIdentity)
            #expect(oddPage == "SELECT _rowid_ AS _rowid_, * FROM main.odd ORDER BY _rowid_ LIMIT 50 OFFSET 0")
            let oddRead = try await session.query(oddPage, in: "main")
            #expect(oddRead.columns.map(\.name) == ["_rowid_", "rowid", "oid"] && oddRead.rows == [["1", "r", "o"]])
            let lines = try await reader.details(of: SQLiteCatalogFixture.ref("lines"), session: session)
            let linesQuery = RelationalTableQuery(object: SQLiteCatalogFixture.ref("lines"), orderBy: "item DESC", columns: ["\"item\""])
            let linesPage = dialect.pageSQL(linesQuery, offset: 0, limit: 10, identity: lines.rowIdentity)
            #expect(linesPage == "SELECT \"item\", order_id, position FROM main.lines ORDER BY item DESC, order_id, position LIMIT 10 OFFSET 0")
            #expect(try await rows(linesPage, session) == [["pen", "1", "1"], ["cap", "1", "2"]])
            #expect(dialect.pageSQL(RelationalTableQuery(object: SQLiteCatalogFixture.ref("big_orders")), offset: 0, limit: 10, identity: [])
                == "SELECT * FROM main.big_orders LIMIT 10 OFFSET 0")
        }
    }

    @Test("The builder's rows are written, run and read back the same")
    func builder() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            _ = try await session.execute(Self.things, in: "main")
            let details = try await reader.details(of: SQLiteCatalogFixture.ref("things"), session: session)
            let types = RelationalColumnTypes(details.columns.map { ($0.name, $0.type) })
            let root = RelationalConditionGroup(items: [
                .condition(RelationalCondition(column: "price", op: .greaterOrEqual, values: ["2.5"])),
                .condition(RelationalCondition(column: "name", op: .contains, values: ["50%_off"])),
                .group(RelationalConditionGroup(match: .any, items: [
                    .condition(RelationalCondition(column: "flag", op: .equals, values: ["true"])),
                    .condition(RelationalCondition(column: "extra", op: .isIn, values: ["7", "x", "0x00FF"])),
                ])),
                .group(RelationalConditionGroup(match: .none, items: [.condition(RelationalCondition(column: "id", op: .between, values: ["10", "20"]))])),
                .condition(RelationalCondition(column: "info", op: .hasKey, values: ["a b"])),
                .condition(RelationalCondition(column: "name", op: .startsWith, values: ["Wid"])),
                .condition(RelationalCondition(op: .custom, values: ["price < 100 OR price IS NULL"])),
                .condition(RelationalCondition(column: "data", op: .isNotNull)),
                .condition(RelationalCondition(column: "name", op: .equals, values: [""], isEnabled: false)),
            ])
            let written = dialect.whereClause(root, types: types)
            #expect(written == "price >= 2.5 AND name LIKE '%50\\%\\_off%' ESCAPE '\\' AND (flag = 1 OR extra IN (7, 'x', X'00FF')) AND NOT (id BETWEEN 10 AND 20) "
                + "AND json_type(info, '$.\"a b\"') IS NOT NULL AND name LIKE 'Wid%' AND (price < 100 OR price IS NULL) AND data IS NOT NULL")
            #expect(try await rows("SELECT id FROM things WHERE " + written + " ORDER BY id", session) == [["1"], ["5"]])
            #expect(dialect.whereClause(dialect.readConditions("WHERE " + written), types: types) == written)

            // Values read as values only when they're written back the same way; the rest stay as written.
            for typed in ["name = '42' AND flag = 'true' AND price = .5", "extra NOT IN (X'01', -3) OR name NOT LIKE 'a\\b%'",
                          "name LIKE '%' || lower(name) || '%' AND price NOT BETWEEN 1 AND 2", "NOT (id = 1 AND id = 2)", "NOT (flag IS TRUE OR flag IS FALSE)"] {
                #expect(dialect.whereClause(dialect.readConditions(typed), types: types) == typed, "\(typed)")
                _ = try await rows("SELECT count(*) FROM things WHERE " + typed, session)
            }
            let read = dialect.readConditions("qty = 1 /* note */")
            #expect(read.items.count == 1 && read.items[0].condition?.op == .custom && read.items[0].condition?.values == ["qty = 1 /* note */"])
            let mixed = dialect.readConditions("id > 1 AND (CASE WHEN flag THEN 1 END) = 1 OR id IN (SELECT 1)")
            #expect(mixed.match == .any && mixed.items.count == 2 && mixed.items[1].condition?.op == .custom)
            #expect(mixed.items[0].group?.items.map { $0.condition?.op } == [.greater, .custom])

            let sort = [RelationalSortColumn(column: "name", ascending: false, nullsFirst: false), RelationalSortColumn(column: "length(name)", isExpression: true),
                        RelationalSortColumn(column: "Order Total"), RelationalSortColumn(column: "NAME")]
            #expect(dialect.orderByClause(sort) == "name DESC NULLS LAST, length(name), \"Order Total\"")
            #expect(dialect.orderByClause(dialect.readSort("ORDER BY name DESC NULLS LAST, length(name), \"Order Total\"")) == dialect.orderByClause(sort))
            #expect(dialect.selectList([RelationalSelectColumn(column: "id"), RelationalSelectColumn(column: "ID"), RelationalSelectColumn(column: "a b")]) == ["id", "\"a b\""])
        }
    }

    @Test("Row changes find rows by their rowid or key, refuse generated columns, and read the rows back as stored")
    func rowChanges() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            _ = try await session.execute("CREATE TABLE prefs (id INTEGER PRIMARY KEY, settings JSONB, flag BOOLEAN, n)", in: "main")
            let orders = try await reader.details(of: SQLiteCatalogFixture.ref("orders"), session: session)
            let one = RelationalRowChanges.RowKey(values: [ScalarName("id"): "1"])

            // An UPDATE, read back with the generated column and the code the trigger set.
            let update = RelationalRowChanges(updates: [one: [ScalarName("total"): "7.5"]])
            let preview = try dialect.rowChangeStatements(update, table: orders, literals: true).map(\.sql)
            #expect(preview == ["UPDATE main.orders SET total = 7.5 WHERE id = 1", "SELECT * FROM main.orders WHERE id = 1"])
            let statements = try dialect.rowChangeStatements(update, table: orders, literals: false)
            #expect(statements.map(\.sql) == ["UPDATE main.orders SET total = ? WHERE id = ?", "SELECT * FROM main.orders WHERE id = ?"])
            let ran = try await submit(statements, session: session)
            #expect(ran[1][0].rows == [["1", "1", "7.5", "15.0", "X", "x"]])
            #expect(throws: DatabaseError.self) { try dialect.rowChangeStatements(RelationalRowChanges(updates: [one: [ScalarName("doubled"): "1"]]), table: orders, literals: false) }

            // A row that isn't there any more changes nothing.
            let gone = RelationalRowChanges(updates: [RelationalRowChanges.RowKey(values: [ScalarName("id"): "99"]): [ScalarName("total"): "1"]])
            await #expect(throws: Miscount.self) { try await submit(try dialect.rowChangeStatements(gone, table: orders, literals: false), session: session) }

            // New rows: by last_insert_rowid() in a rowid table, RETURNING in a WITHOUT ROWID one.
            let added = RelationalRowChanges(inserts: [[ScalarName("customer_id"): "1", ScalarName("total"): "3", ScalarName("code"): "zz"]],
                                             insertDefaults: [[ScalarName("code")]])
            let insert = try dialect.rowChangeStatements(added, table: orders, literals: false)
            #expect(insert.map(\.sql) == ["INSERT INTO main.orders (customer_id, total) VALUES (?, ?)", "SELECT * FROM main.orders WHERE id = last_insert_rowid()"])
            #expect(try await submit(insert, inserting: true, session: session)[1][0].rows == [["2", "1", "3.0", "6.0", nil, nil]])
            let lines = try await reader.details(of: SQLiteCatalogFixture.ref("lines"), session: session)
            let line = RelationalRowChanges(inserts: [[ScalarName("order_id"): "1", ScalarName("position"): "1", ScalarName("item"): "pen"]])
            let lineInsert = try dialect.rowChangeStatements(line, table: lines, literals: false)
            #expect(lineInsert.map(\.sql) == ["INSERT INTO main.lines (order_id, position, item) VALUES (?, ?, ?) RETURNING *"])
            #expect(try await submit(lineInsert, inserting: true, session: session)[0][0].rows == [["1", "1", "pen"]])
            let lineKey = RelationalRowChanges.RowKey(values: [ScalarName("order_id"): "1", ScalarName("position"): "1"])
            let moved = try await submit(try dialect.rowChangeStatements(RelationalRowChanges(updates: [lineKey: [ScalarName("position"): "2"]]), table: lines,
                                                                         literals: false), session: session)
            #expect(moved[1][0].rows == [["1", "2", "pen"]])

            // The rowid, by whichever name it's read: changed, read back and deleted.
            let notes = try await reader.details(of: SQLiteCatalogFixture.ref("notes"), session: session)
            let note = try await submit(try dialect.rowChangeStatements(RelationalRowChanges(inserts: [[ScalarName("body"): "hello"]]), table: notes,
                                                                        literals: false), inserting: true, session: session)
            #expect(note[1][0].columns.map(\.name) == ["rowid", "body"] && note[1][0].rows == [["1", "hello"]])
            let noteKey = RelationalRowChanges.RowKey(values: [ScalarName("rowid"): "1"])
            let renumbered = try await submit(try dialect.rowChangeStatements(RelationalRowChanges(updates: [noteKey: [ScalarName("rowid"): "7", ScalarName("body"): "bye"]]),
                                                                              table: notes, literals: false), session: session)
            #expect(renumbered[1][0].rows == [["7", "bye"]])
            let odd = try await reader.details(of: SQLiteCatalogFixture.ref("odd"), session: session)
            let oddRow = try await submit(try dialect.rowChangeStatements(RelationalRowChanges(inserts: [[ScalarName("rowid"): "r"]]), table: odd, literals: false),
                                          inserting: true, session: session)
            #expect(oddRow[1][0].columns.map(\.name) == ["_rowid_", "rowid", "oid"] && oddRow[1][0].rows == [["1", "r", nil]])
            _ = try await submit(try dialect.rowChangeStatements(RelationalRowChanges(deletes: [RelationalRowChanges.RowKey(values: [ScalarName("rowid"): "7"])]),
                                                                 table: notes, literals: false), session: session)
            #expect(try await rows("SELECT count(*) FROM notes", session) == [["0"]])

            // Values stored by their columns' types.
            let prefs = try await reader.details(of: SQLiteCatalogFixture.ref("prefs"), session: session)
            let pref = RelationalRowChanges(inserts: [[ScalarName("settings"): "{\"a\": [1, 2]}", ScalarName("flag"): "true", ScalarName("n"): "42"]])
            #expect(try dialect.rowChangeStatements(pref, table: prefs, literals: true)[0].sql
                == "INSERT INTO main.prefs (settings, flag, n) VALUES (jsonb('{\"a\": [1, 2]}'), 1, 42)")
            _ = try await submit(try dialect.rowChangeStatements(pref, table: prefs, literals: false), inserting: true, session: session)
            for (value, kind) in [("0x00FF", "blob"), ("abc", "text"), ("1.5", "real"), ("-7", "integer")] {
                let change = RelationalRowChanges(updates: [RelationalRowChanges.RowKey(values: [ScalarName("id"): "1"]): [ScalarName("n"): value]])
                _ = try await submit(try dialect.rowChangeStatements(change, table: prefs, literals: false), session: session)
                #expect(try await rows("SELECT typeof(settings), json(settings), flag, typeof(n) FROM prefs", session) == [["blob", "{\"a\":[1,2]}", "1", kind]])
            }

            // A virtual table's rows by their rowid.
            let docs = try await reader.details(of: SQLiteCatalogFixture.ref("docs"), session: session)
            _ = try await submit(try dialect.rowChangeStatements(RelationalRowChanges(inserts: [[ScalarName("title"): "Hello", ScalarName("body"): "world"]]),
                                                                 table: docs, literals: false), inserting: true, session: session)
            let docKey = RelationalRowChanges.RowKey(values: [ScalarName("rowid"): "1"])
            _ = try await submit(try dialect.rowChangeStatements(RelationalRowChanges(updates: [docKey: [ScalarName("title"): "Bye"]]), table: docs, literals: false),
                                 session: session)
            #expect(try await rows("SELECT rowid, title FROM docs WHERE docs MATCH 'bye'", session) == [["1", "Bye"]])

            // A table whose rowid has no name left and that has no key: rows can be added, not changed.
            _ = try await session.execute("CREATE TABLE named (rowid, _rowid_, oid)", in: "main")
            let named = try await reader.details(of: SQLiteCatalogFixture.ref("named"), session: session)
            #expect(named.rowIdentity.isEmpty)
            #expect(throws: DatabaseError.self) {
                try dialect.rowChangeStatements(RelationalRowChanges(deletes: [RelationalRowChanges.RowKey(values: [ScalarName("oid"): "1"])]), table: named, literals: false)
            }
            let namedRow = try await submit(try dialect.rowChangeStatements(RelationalRowChanges(inserts: [[ScalarName("oid"): "5"]]), table: named, literals: false),
                                            inserting: true, session: session)
            #expect(namedRow[0][0].rows == [[nil, nil, "5"]])
        }
    }

    @Test("A view's rows change only through its INSTEAD OF triggers, one row at a time")
    func views() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            var view = try await reader.details(of: SQLiteCatalogFixture.ref("big_orders"), session: session)
            let first = RelationalRowChanges.RowKey(values: [ScalarName("id"): "1", ScalarName("total"): "150.0"])
            #expect(throws: DatabaseError.self) { try dialect.rowChangeStatements(RelationalRowChanges(deletes: [first]), table: view, literals: false) }
            #expect(throws: DatabaseError.self) { try dialect.rowChangeStatements(RelationalRowChanges(updates: [first: [ScalarName("total"): "300"]]), table: view, literals: false) }
            let insert = try dialect.rowChangeStatements(RelationalRowChanges(inserts: [[ScalarName("total"): "500"]]), table: view, literals: false)
            #expect(insert.map(\.sql) == ["INSERT INTO main.big_orders (total) VALUES (?)"])
            _ = try await submit(insert, inserting: true, session: session)
            #expect(try await rows("SELECT id, total FROM orders ORDER BY id", session) == [["1", "150.0"], ["2", "500.0"]])

            _ = try await session.execute("CREATE TRIGGER big_orders_total INSTEAD OF UPDATE OF total ON big_orders BEGIN UPDATE orders SET total = new.total WHERE id = old.id; END;"
                                          + "CREATE TRIGGER big_orders_delete INSTEAD OF DELETE ON big_orders BEGIN DELETE FROM orders WHERE id = old.id; END;", in: "main")
            view = try await reader.details(of: SQLiteCatalogFixture.ref("big_orders"), session: session)
            #expect(throws: DatabaseError.self) { try dialect.rowChangeStatements(RelationalRowChanges(updates: [first: [ScalarName("id"): "3"]]), table: view, literals: false) }
            let update = try dialect.rowChangeStatements(RelationalRowChanges(updates: [first: [ScalarName("total"): "300"]]), table: view, literals: true)
            #expect(update.map(\.sql) == ["UPDATE main.big_orders SET total = 300 WHERE id = 1 AND total = 150.0 AND (SELECT count(*) FROM main.big_orders WHERE id = 1 AND total = 150.0) = 1;\n"
                + "SELECT * FROM main.big_orders WHERE id = 1 AND total = 300"])
            let ran = try await submit(try dialect.rowChangeStatements(RelationalRowChanges(updates: [first: [ScalarName("total"): "300"]]), table: view, literals: false),
                                       session: session)
            #expect(ran[0][1].rows == [["1", "300.0"]])
            #expect(try await rows("SELECT total FROM orders WHERE id = 1", session) == [["300.0"]])

            // Two rows with the same values: neither is changed.
            _ = try await session.execute("CREATE VIEW totals AS SELECT total FROM orders; CREATE TRIGGER totals_delete INSTEAD OF DELETE ON totals BEGIN "
                                          + "DELETE FROM orders WHERE total = old.total; END; UPDATE orders SET total = 500 WHERE id = 1;", in: "main")
            let totals = try await reader.details(of: SQLiteCatalogFixture.ref("totals"), session: session)
            let same = RelationalRowChanges.RowKey(values: [ScalarName("total"): "500.0"])
            _ = try await submit(try dialect.rowChangeStatements(RelationalRowChanges(deletes: [same]), table: totals, literals: false), session: session)
            #expect(try await rows("SELECT count(*) FROM orders", session) == [["2"]])
            _ = try await submit(try dialect.rowChangeStatements(RelationalRowChanges(deletes: [RelationalRowChanges.RowKey(values: [ScalarName("id"): "2",
                                                                                                                                   ScalarName("total"): "500.0"])]),
                                                                 table: view, literals: false), session: session)
            #expect(try await rows("SELECT id FROM orders", session) == [["1"]])
        }
    }

    @Test("INSERT statements make the same rows")
    func insertStatements() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            _ = try await session.execute(Self.things + "CREATE TABLE copied (id INTEGER PRIMARY KEY, name TEXT, price REAL, flag BOOLEAN, data BLOB, info JSON, extra);"
                                          + "INSERT INTO things VALUES (6, 'it''s', 1e300, NULL, x'', NULL, 2.5)", in: "main")
            let read = try await session.query("SELECT * FROM things ORDER BY id", in: "main")
            let statements = dialect.insertStatements(into: SQLiteCatalogFixture.ref("copied"), columns: read.columns, rows: read.rows, rowsPerStatement: 4)
            #expect(statements.count == 2 && statements[1].hasPrefix("INSERT INTO main.copied (id, name, price, flag, data, info, extra) VALUES\n  (6, 'it''s', "))
            #expect(statements[1].hasSuffix(", NULL, X'', NULL, 2.5),\n  (15, 'Widget 50%_off', 9.5, 0, X'01', '{\"a b\": 1}', 'x');"))
            _ = try await session.execute(statements.joined(separator: "\n"), in: "main")
            let compare = "SELECT id, typeof(name), name, typeof(price), price, flag, typeof(data), data, info, typeof(extra), extra FROM %@ ORDER BY id"
            #expect(try await rows(compare.replacingOccurrences(of: "%@", with: "copied"), session) == (try await rows(compare.replacingOccurrences(of: "%@", with: "things"), session)))
            #expect(dialect.insertStatements(into: SQLiteCatalogFixture.ref("copied"), columns: [], rows: [[]], rowsPerStatement: 1) == ["INSERT INTO main.copied DEFAULT VALUES;"])
            #expect(dialect.transactionVerbs == ("BEGIN", "COMMIT", "ROLLBACK"))
        }
    }
}
