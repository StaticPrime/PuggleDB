import Foundation
import Testing
@testable import PuggleDBKit

/// SQLite's SQL in the editor: scripts split into statements (a trigger's body kept whole), the statement at the cursor,
/// parameters numbered as SQLite numbers them, what a read-only connection refuses, filter clauses, coloring, layout,
/// completions and Parameter Info; checked against a real database where SQLite has the last word.
@Suite("SQLite syntax")
struct SQLiteSyntaxTests {
    let dialect = SQLiteDialect()

    @Test("Scripts split at semicolons outside strings, names and comments, a trigger's BEGIN … END kept whole")
    func statements() async throws {
        let script = """
            -- Lead-in
            SELECT ';' AS "a;b" /* ; */;  SELECT 2
            ;
            CREATE TEMP TRIGGER t1 AFTER INSERT ON notes BEGIN
              INSERT INTO notes VALUES ('end;'); DELETE FROM notes WHERE body = 'x';
            END;
            EXPLAIN SELECT 1; CREATE TABLE "end" (begin, trigger); SELECT 'open
            """
        let found = dialect.statements(in: script)
        #expect(found.map(\.text) == [
            "SELECT ';' AS \"a;b\"", "SELECT 2",
            "CREATE TEMP TRIGGER t1 AFTER INSERT ON notes BEGIN\n  INSERT INTO notes VALUES ('end;'); DELETE FROM notes WHERE body = 'x';\nEND",
            "EXPLAIN SELECT 1", "CREATE TABLE \"end\" (begin, trigger)", "SELECT 'open",
        ])
        #expect(found.map(\.line) == [2, 2, 4, 7, 7, 7])
        #expect(try dialect.batches(in: script).map(\.startLine) == [2, 2, 4, 7, 7, 7])

        // SQLite runs each one: the trigger is made whole and does what its body says.
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            for statement in found.dropLast() { _ = try await session.execute(statement.text, in: "main") }
            _ = try await session.execute("INSERT INTO notes VALUES ('x')", in: "main")
            #expect(try await session.query("SELECT body FROM notes", in: "main").rows == [["end;"]])
        }
    }

    @Test("The statement at the cursor: inside, just after on its line, or just before with only spaces between")
    func statementAtCursor() {
        let script = "SELECT 1;  -- one\n\nSELECT 2 ;   SELECT 3"
        func text(at location: Int) -> String? { dialect.statement(at: location, in: script)?.text }
        #expect(text(at: 3) == "SELECT 1" && text(at: 9) == "SELECT 1" && text(at: 17) == "SELECT 1")
        #expect(text(at: 18) == nil && text(at: 19) == "SELECT 2" && text(at: 29) == "SELECT 2")
        #expect(text(at: 31) == "SELECT 2" && text(at: 32) == "SELECT 3" && dialect.batch(at: 32, in: script)?.startLine == 3)
        #expect(dialect.statement(at: 10, in: "SELECT 1;\n  SELECT 2")?.text == "SELECT 2")
    }

    @Test("Parameters numbered as SQLite numbers them, statement after statement, and bound by those numbers")
    func parameters() async throws {
        let sql = "SELECT ?, ?5, :a, @b, $c, :a; SELECT ?, ?2"
        #expect(dialect.parameterNames(in: sql) == ["?1", "?5", ":a", "@b", "$c", "?6", "?7"])
        let prepared = dialect.prepare(sql, values: ["?1": "1", "?5": "five", "a": "2", "@b": nil, "?6": "6", "?7": "x 7"])
        #expect(prepared.parameters.map(\.name) == [nil, nil, nil, nil, nil, nil, nil, ":a", "@b", "$c"])
        #expect(prepared.parameters.map(\.value) == ["1", nil, nil, nil, "five", "6", "x 7", "2", nil, nil])
        #expect(prepared.parameters[0].type?.category == .integer && prepared.parameters[4].type == nil)
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            let results = try await session.execute(prepared.sql, parameters: prepared.parameters, in: "main")
            #expect(results.map(\.rows) == [[["1", "five", "2", nil, nil, "2"]], [["6", "x 7"]]])
            let typed = try await session.query("SELECT typeof(?1), typeof(?2)", parameters: dialect.prepare("SELECT typeof(?1), typeof(?2)",
                                                                                                        values: ["?1": "12", "?2": "012"]).parameters, in: "main")
            #expect(typed.rows == [["integer", "text"]])
        }
    }

    @Test("What a read-only connection refuses is what SQLite refuses on one")
    func readOnly() async throws {
        let reads = ["SELECT * FROM orders", "EXPLAIN DELETE FROM orders", "EXPLAIN QUERY PLAN UPDATE orders SET total = 1",
                     "WITH c AS (SELECT 1) SELECT * FROM c", "PRAGMA user_version", "PRAGMA main.table_info(orders)", "PRAGMA foreign_keys = OFF",
                     "CREATE TEMP TABLE scratch (a); INSERT INTO temp.scratch VALUES (1); CREATE INDEX temp.scratch_a ON scratch (a); DROP TABLE temp.scratch",
                     "BEGIN; SAVEPOINT s; RELEASE s; COMMIT"]
        let writes = ["UPDATE orders SET total = 1": "UPDATE", "WITH c AS (SELECT 1) DELETE FROM notes": "DELETE",
                      "INSERT OR REPLACE INTO notes VALUES ('x')": "INSERT", "REPLACE INTO notes VALUES ('x')": "REPLACE",
                      "CREATE TABLE more (a)": "CREATE TABLE", "CREATE UNIQUE INDEX notes_body ON notes (body)": "CREATE UNIQUE INDEX",
                      "DROP VIEW IF EXISTS big_orders": "DROP VIEW", "ALTER TABLE notes RENAME TO notes2": "ALTER TABLE",
                      "PRAGMA main.user_version = 3": "PRAGMA user_version", "VACUUM": "VACUUM", "SELECT 1; ANALYZE": "ANALYZE"]
        try await SQLiteCatalogFixture.withDatabase { _, folder in
            let profile = try SQLiteConnector().profile(forFileAt: folder.file("shop.sqlite"), readOnly: true)
            let reader = try await SQLiteConnector().open(profile)
            for sql in reads {
                #expect(dialect.readOnlyRefusal(sql) == nil && !dialect.changesData(sql), "\(sql)")
                await #expect(throws: Never.self, "\(sql)") { _ = try await reader.execute(sql, in: "main") }
            }
            for (sql, verb) in writes {
                #expect(dialect.readOnlyRefusal(sql) == "This connection is read-only, so it can’t run \(verb).", "\(sql)")
                await #expect(throws: (any Error).self, "\(sql)") { _ = try await reader.execute(sql, in: "main") }
            }
            await reader.disconnect()
        }
    }

    @Test("A filter's text that can't go into a statement as it is")
    func clauseProblems() {
        #expect(dialect.clauseProblem(in: "a = ')' AND (b OR c)") == nil && dialect.clauseProblem(in: "/* note */ a") == nil)
        #expect(dialect.clauseProblem(in: "a = 'x")?.message == "This string isn’t closed.")
        #expect(dialect.clauseProblem(in: "\"a = 1")?.message == "This quoted name isn’t closed.")
        #expect(dialect.clauseProblem(in: "a = 1 /* x")?.message == "This comment isn’t closed.")
        #expect(dialect.clauseProblem(in: "a = 1 -- x")?.range == NSRange(location: 6, length: 4))
        #expect(dialect.clauseProblem(in: "a = 1; DROP TABLE t")?.message == "A semicolon would end the statement here.")
        #expect(dialect.clauseProblem(in: "(a = 1")?.message == "This parenthesis isn’t closed.")
        #expect(dialect.clauseProblem(in: "a = 1)")?.range == NSRange(location: 5, length: 1))
    }

    @Test("Tokens for coloring: keywords, names, functions, types, literals, parameters and comments")
    func tokens() {
        let sql = "SELECT count(*), CAST(\"a b\" AS INTEGER), x'0F' FROM t WHERE c = :v -- why\nCREATE TABLE u (n TEXT, real REAL)"
        let tokens = dialect.tokens(in: sql)
        let units = sql as NSString
        let kinds = Dictionary(tokens.map { (units.substring(with: $0.range), $0.kind) }, uniquingKeysWith: { first, _ in first })
        #expect(kinds["SELECT"] == .keyword && kinds["count"] == .function && kinds["\"a b\""] == .quotedIdentifier)
        #expect(kinds["INTEGER"] == .type && kinds["TEXT"] == .type && kinds["REAL"] == .type && kinds["real"] == .identifier)
        #expect(kinds["x'0F'"] == .string && kinds[":v"] == .parameter && kinds["-- why"] == .comment && kinds["t"] == .identifier)
        #expect(kinds["="] == .operator && kinds["("] == .punctuation && kinds["*"] != nil)
        #expect(tokens.map(\.range.location) == tokens.map(\.range.location).sorted())
    }

    @Test("Layout clause by clause keeps what the SQL does")
    func format() async throws {
        let sql = """
            create trigger notes_log after insert on notes begin update notes set body = upper(body) where rowid = new.rowid; end;
            select o.id, sum(l.position) as n from orders o join lines l on l.order_id = o.id where o.total > (select avg(total) from orders) \
            group by o.id order by n desc limit 5; -- top orders
            insert into notes (body) values ('a'), ('b')
            """
        let formatted = dialect.format(sql)
        #expect(formatted == """
            CREATE TRIGGER notes_log AFTER INSERT ON notes BEGIN
              UPDATE notes
              SET body = upper(body)
              WHERE rowid = new.rowid;
            END;

            SELECT o.id, sum(l.position) AS n
            FROM orders o
            JOIN lines l ON l.order_id = o.id
            WHERE o.total > (
              SELECT avg(total)
              FROM orders
            )
            GROUP BY o.id
            ORDER BY n DESC
            LIMIT 5; -- top orders

            INSERT INTO notes (body)
            VALUES ('a'), ('b')
            """)
        #expect(dialect.format("select 'open") == "select 'open")
        #expect(dialect.format("create table t (a integer primary key, b text not null default (1), unique (a, b)) strict")
            == "CREATE TABLE t (\n  a integer PRIMARY KEY,\n  b text NOT NULL DEFAULT (1),\n  UNIQUE (a, b)\n) STRICT")
        #expect(dialect.format("select cast(a as text), raise(ignore), count(*) from main.t where a in (1, 2)")
            == "SELECT CAST(a AS text), RAISE(IGNORE), count(*)\nFROM main.t\nWHERE a IN (1, 2)")
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            for statement in dialect.statements(in: formatted) { _ = try await session.execute(statement.text, in: "main") }
            #expect(try await session.query("SELECT group_concat(body, ',') FROM notes", in: "main").rows == [["A,B"]])
        }
    }

    @Test("Completions from the catalog: statement words, tables and databases, a table's columns by alias, PRAGMAs, functions")
    func completions() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            let reader = SQLiteCatalogReader()
            let objects = try await reader.allObjects(in: "main", session: session)
            let orders = SQLiteCatalogFixture.ref("orders")
            var catalog = RelationalCompletionCatalog(database: "main", databases: ["main", "temp"], objects: objects)
            func items(_ text: String, cursor: Int? = nil) -> (texts: [String], missing: [RelationalObjectRef]) {
                let found = dialect.completions(in: text, cursor: cursor ?? (text as NSString).length, catalog: catalog)
                return (found.completions.items.map(\.text), found.missingColumns)
            }
            #expect(items("").texts.contains("SELECT") && items("SELECT 1; up").texts == ["UPDATE"])
            let tables = items("SELECT * FROM ").texts
            #expect(tables.contains("orders") && tables.contains("big_orders") && tables.contains("main") && tables.contains("json_each"))
            #expect(!tables.contains("docs_data") && Set(items("SELECT * FROM main.o").texts) == ["odd", "orders"])
            #expect(items("SELECT o.cu FROM orders AS o", cursor: 11).texts.isEmpty && items("SELECT o.cu FROM orders AS o", cursor: 11).missing == [orders])
            catalog.columns[orders] = try await reader.columns(of: orders, session: session)
            #expect(items("SELECT o.cu FROM orders AS o", cursor: 11).texts == ["customer_id"])
            #expect(items("SELECT to FROM orders WHERE 1", cursor: 9).texts.contains("total"))
            #expect(items("PRAGMA table_").texts.contains("table_xinfo") && items("SELECT jsonb_ar").texts.contains("jsonb_array"))
        }
    }

    @Test("Parameter Info for the call around the cursor, repeating arguments included")
    func signatures() throws {
        let substr = try #require(SQLiteSignatures.signatureHelp(in: "SELECT upper(substr(name, 2", cursor: 27))
        #expect(substr.name == "substr" && substr.label == "substr(X, START[, LENGTH])" && substr.activeParameter == 1)
        #expect(substr.parameterRanges.map { (substr.label as NSString).substring(with: $0) } == ["X", "START", "LENGTH"])
        let pairs = try #require(SQLiteSignatures.signatureHelp(in: "SELECT json_object('a', 1, 'b', ", cursor: 32))
        #expect(pairs.activeParameter == 1 && !pairs.summary.isEmpty)
        #expect(SQLiteSignatures.signatureHelp(in: "SELECT coalesce(a, b, c, d", cursor: 26)?.activeParameter == 1)
        #expect(SQLiteSignatures.signatureHelp(in: "SELECT substr(a, 1) ", cursor: 20) == nil)
        #expect(SQLiteSignatures.signatureHelp(in: "SELECT (1, ", cursor: 11) == nil)
    }
}
