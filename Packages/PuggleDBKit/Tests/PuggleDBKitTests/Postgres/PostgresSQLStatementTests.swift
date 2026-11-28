import Foundation
import Testing
@testable import PuggleDBKit

/// A script's statements, the one to run, their parameters, and whether they change data.
@Suite("PostgreSQL statements")
struct PostgresSQLStatementTests {
    private static func texts(_ script: String) -> [String] {
        PostgresSQL.statements(in: script).map(\.text)
    }

    @Test("Statements end at semicolons outside strings, quoted names, comments and dollar quotes")
    func splitting() {
        let script = """
        -- a comment before
        SELECT 'a;b', "c;d" FROM t; /* ; */
        SELECT $$ x; y $$, $tag$ ; $tag$;

        ;;
        SELECT 3 -- no semicolon at the end
        """
        #expect(Self.texts(script) == [#"SELECT 'a;b', "c;d" FROM t;"#, "SELECT $$ x; y $$, $tag$ ; $tag$;", "SELECT 3"])
        let statements = PostgresSQL.statements(in: script)
        #expect(statements.map(\.line) == [2, 3, 6])
        #expect(statements[0].range == (script as NSString).range(of: #"SELECT 'a;b', "c;d" FROM t;"#))
        #expect(PostgresSQL.statements(in: "  -- only a comment\n/* and another */ ").isEmpty)
    }

    @Test("A function's dollar-quoted body and a BEGIN ATOMIC … END body hold semicolons that don't end the statement")
    func functionBodies() {
        let script = """
        CREATE FUNCTION add(a integer, b integer) RETURNS integer LANGUAGE plpgsql AS $$
        BEGIN
          RETURN a + b;
        END;
        $$;
        CREATE OR REPLACE FUNCTION total(o integer) RETURNS numeric LANGUAGE sql
        BEGIN ATOMIC
          SELECT CASE WHEN o > 0 THEN 1 ELSE 0 END;
          SELECT sum(amount) FROM lines WHERE order_id = o;
        END;
        CREATE PROCEDURE p() LANGUAGE sql BEGIN ATOMIC INSERT INTO t VALUES (1); END;
        SELECT 1;
        """
        let texts = Self.texts(script)
        #expect(texts.count == 4)
        #expect(texts[1].hasPrefix("CREATE OR REPLACE FUNCTION total") && texts[1].hasSuffix("END;"))
        #expect(texts[2] == "CREATE PROCEDURE p() LANGUAGE sql BEGIN ATOMIC INSERT INTO t VALUES (1); END;")
        #expect(texts[3] == "SELECT 1;")
        // A transaction's BEGIN is a statement of its own.
        #expect(Self.texts("BEGIN; UPDATE t SET a = 1; COMMIT;") == ["BEGIN;", "UPDATE t SET a = 1;", "COMMIT;"])
    }

    @Test("A semicolon inside parentheses doesn't end the statement: a rule's actions")
    func parentheses() {
        let script = "CREATE RULE r AS ON INSERT TO t DO ALSO (INSERT INTO log VALUES (1); INSERT INTO log VALUES (2)); SELECT 1;"
        #expect(Self.texts(script) == ["CREATE RULE r AS ON INSERT TO t DO ALSO (INSERT INTO log VALUES (1); INSERT INTO log VALUES (2));", "SELECT 1;"])
    }

    @Test("COPY … FROM STDIN takes in its data lines through \\., which may hold anything")
    func copyData() {
        let script = "COPY t (a, b) FROM stdin;\n1\tit's; fine\n2\t--not a comment\n\\.\nSELECT count(*) FROM t;\n"
        let texts = Self.texts(script)
        #expect(texts == ["COPY t (a, b) FROM stdin;\n1\tit's; fine\n2\t--not a comment\n\\.", "SELECT count(*) FROM t;"])
        // Without \. the data runs to the end; COPY … TO STDOUT has none.
        #expect(Self.texts("COPY t FROM STDIN WITH (FORMAT csv);\r\na,b\r\n") == ["COPY t FROM STDIN WITH (FORMAT csv);\r\na,b\r\n"])
        #expect(Self.texts("COPY t TO STDOUT;\nSELECT 1;") == ["COPY t TO STDOUT;", "SELECT 1;"])
        #expect(Self.texts("COPY (SELECT * FROM stdin_log) TO STDOUT;\nSELECT 1;") == ["COPY (SELECT * FROM stdin_log) TO STDOUT;", "SELECT 1;"])
    }

    @Test("The statement at the cursor: the one holding it, the one just before when past its semicolon, else the first")
    func statementAtCursor() {
        let script = "SELECT 1;\n\nSELECT 2;  \n  SELECT 3"
        let text = script as NSString
        #expect(PostgresSQL.statement(at: 3, in: script)?.text == "SELECT 1;")
        #expect(PostgresSQL.statement(at: 9, in: script)?.text == "SELECT 1;")
        #expect(PostgresSQL.statement(at: 10, in: script)?.text == "SELECT 1;")
        #expect(PostgresSQL.statement(at: text.range(of: "2").location, in: script)?.text == "SELECT 2;")
        #expect(PostgresSQL.statement(at: text.range(of: "  \n").location + 1, in: script)?.text == "SELECT 2;")
        #expect(PostgresSQL.statement(at: text.length, in: script)?.text == "SELECT 3")
        #expect(PostgresSQL.statement(at: 0, in: "  SELECT 1")?.text == "SELECT 1")
        #expect(PostgresSQL.statement(at: 0, in: "-- nothing") == nil)
    }

    @Test("Parameters: the highest $n, and names in order of first use, outside strings, comments and casts")
    func parameters() {
        let found = PostgresSQL.parameters(in: #"SELECT $2, :name, $1 FROM t WHERE a = :name AND b = :'other' AND c::text = ':skip' -- :no"#)
        #expect(found.positional == 2)
        #expect(found.named == ["name", "other"])
        #expect(PostgresSQL.parameters(in: #"SELECT :"col" FROM t WHERE x = :v"#).named == ["col", "v"])
        #expect(PostgresSQL.parameters(in: "SELECT a[1:n], x::int FROM t").named.isEmpty)
        #expect(PostgresSQL.parameters(in: "SELECT $$ :inside $$").named.isEmpty)
    }

    @Test("Named parameters become $n after the statement's own, the same name the same number")
    func numbering() {
        let numbered = PostgresSQL.numberingNamedParameters("SELECT * FROM t WHERE a = :a AND b = $1 AND c = :'b' OR a = :a")
        #expect(numbered.sql == "SELECT * FROM t WHERE a = $2 AND b = $1 AND c = $3 OR a = $2")
        #expect(numbered.names == ["a", "b"])
        // A name that would run into the word before it gets a space.
        #expect(PostgresSQL.numberingNamedParameters("SELECT x:a").sql == "SELECT x $1")
        // :"name" stands for a name, so it's left for substitutingIdentifierParameters.
        let script = #"SELECT :"col" FROM t WHERE :"col" = :v"#
        let values = PostgresSQL.numberingNamedParameters(script)
        #expect(values.sql == #"SELECT :"col" FROM t WHERE :"col" = $1"#)
        #expect(values.names == ["v"])
        let named = PostgresSQL.substitutingIdentifierParameters(script, values: ["col": "Order Total"])
        #expect(named == #"SELECT "Order Total" FROM t WHERE "Order Total" = :v"#)
        #expect(PostgresSQL.substitutingIdentifierParameters(script, values: ["col": "total"]) == "SELECT total FROM t WHERE total = :v")
        #expect(PostgresSQL.substitutingIdentifierParameters(script, values: [:]) == script)
    }

    @Test("What changes data: writes, DDL, writing WITHs, EXPLAIN ANALYZE of a write, SELECT INTO, functions that change data")
    func changesData() {
        let reading = [
            "SELECT * FROM t", "  -- note\n  select 1", "(SELECT 1) UNION (SELECT 2)", "VALUES (1, 2)", "TABLE orders", "SHOW search_path",
            "EXPLAIN DELETE FROM t", "EXPLAIN (ANALYZE false) DELETE FROM t", "EXPLAIN (ANALYZE off, VERBOSE) UPDATE t SET a = 1",
            "EXPLAIN ANALYZE SELECT * FROM t", "EXPLAIN (ANALYZE, BUFFERS) SELECT 1",
            "WITH x AS (SELECT 1) SELECT * FROM x", "WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM r) SELECT * FROM r",
            "SELECT * FROM t FOR UPDATE", "SET search_path TO app", "RESET search_path", "BEGIN", "BEGIN ISOLATION LEVEL SERIALIZABLE",
            "START TRANSACTION READ ONLY", "COMMIT", "ROLLBACK", "SAVEPOINT a", "RELEASE SAVEPOINT a", "DECLARE c CURSOR FOR SELECT 1",
            "FETCH 10 FROM c", "CLOSE c", "LISTEN news", "PREPARE q AS DELETE FROM t", "DEALLOCATE q", "LOCK TABLE t",
            "COPY t TO STDOUT", "COPY (SELECT * FROM t) TO STDOUT WITH (FORMAT csv)", "SET default_transaction_read_only = on", "", "-- nothing",
            "SELECT 'nextval(x)', \"into\" FROM t", "SELECT my_schema.nextval(1)",
        ]
        for statement in reading {
            #expect(!PostgresSQL.changesData(statement), "\(statement)")
        }
        let changing = [
            "INSERT INTO t VALUES (1)", "update t set a = 1", "DELETE FROM t", "MERGE INTO t USING s ON t.id = s.id WHEN MATCHED THEN DELETE",
            "TRUNCATE t", "CREATE TABLE t (id int)", "ALTER TABLE t ADD COLUMN x int", "DROP TABLE t", "GRANT SELECT ON t TO bob",
            "COMMENT ON TABLE t IS 'x'", "VACUUM t", "ANALYZE t", "REFRESH MATERIALIZED VIEW v", "CALL p()", "DO $$ BEGIN END $$",
            "EXECUTE q", "NOTIFY news", "WITH gone AS (DELETE FROM t RETURNING *) SELECT count(*) FROM gone",
            "WITH x AS (SELECT 1), y AS MATERIALIZED (UPDATE t SET a = 1 RETURNING a) SELECT * FROM y",
            "WITH x AS (SELECT 1) INSERT INTO t SELECT * FROM x", "EXPLAIN ANALYZE DELETE FROM t", "EXPLAIN (ANALYZE, BUFFERS) UPDATE t SET a = 1",
            "EXPLAIN (FORMAT JSON, ANALYZE true) INSERT INTO t VALUES (1)", "EXPLAIN ANALYZE VERBOSE WITH d AS (DELETE FROM t RETURNING 1) SELECT 1",
            "SELECT * INTO copy FROM t", "SELECT nextval('s')", "SELECT setval('s', 1)", "SELECT pg_catalog.set_config('a', 'b', false)",
            "SELECT pg_terminate_backend(42)", "COPY t FROM STDIN", "COPY t FROM '/tmp/x.csv'", "COPY t TO '/tmp/x.csv'",
            "COPY t TO PROGRAM 'gzip > x'", "SET default_transaction_read_only = off", "SET SESSION CHARACTERISTICS AS TRANSACTION READ WRITE",
            "BEGIN READ WRITE", "START TRANSACTION ISOLATION LEVEL SERIALIZABLE, READ WRITE", "RESET transaction_read_only", "RESET ALL",
            "DISCARD ALL", "COMMIT PREPARED 'x'", "SELECT 1; DELETE FROM t", "CHECKPOINT", "REINDEX TABLE t", "CLUSTER t",
        ]
        for statement in changing {
            #expect(PostgresSQL.changesData(statement), "\(statement)")
        }
    }
}
