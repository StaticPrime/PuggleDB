import Foundation
import Testing
@testable import PuggleDBKit

/// How a Redshift script splits into statements and batches, and how its parameters are found and sent.
@Suite("Redshift SQL statements")
struct RedshiftSQLStatementTests {
    let dialect = RedshiftDialect()

    @Test("Statements split at semicolons outside strings, quoted names, comments and bodies, with their lines: catches a split inside 'it\\'s; x'")
    func splitting() {
        let script = "SELECT ';' AS a, \"x;y\" FROM t; -- one; two\nSELECT 'it\\'s; still' /* ; */;\n\n\nSELECT $$;$$; ;  SELECT 4"
        let statements = dialect.statements(in: script)
        #expect(statements.map(\.text) == ["SELECT ';' AS a, \"x;y\" FROM t", "SELECT 'it\\'s; still'", "SELECT $$;$$", "SELECT 4"])
        #expect(statements.map(\.line) == [1, 2, 5, 5])
        #expect(statements.map(\.range.location) == [0, 43, 76, 93])
        #expect(dialect.statements(in: "  -- only a comment\n/* and another */ ;;").isEmpty)
        // An unclosed parenthesis doesn't hold the next statement.
        #expect(dialect.statements(in: "SELECT (1; SELECT 2").map(\.text) == ["SELECT (1", "SELECT 2"])
        // Nested comments stay one comment.
        #expect(dialect.statements(in: "SELECT 1 /* a /* b; */ c; */; SELECT 2").map(\.text) == ["SELECT 1", "SELECT 2"])
        #expect(dialect.statements(in: "SELECT 1\r\nFROM t;\rSELECT 2").map(\.line) == [1, 3])
    }

    @Test("A procedure's $$ body stays whole in its CREATE PROCEDURE, with its semicolons, quotes and backslashes: catches a procedure cut at its first semicolon")
    func procedures() {
        let script = #"""
            CREATE OR REPLACE PROCEDURE public.sp_load(batch_id int, INOUT total int)
            AS $$
            DECLARE
              n int;
            BEGIN
              INSERT INTO log VALUES (batch_id, 'it''s; done');
              SELECT INTO n count(*) FROM log WHERE note = 'a\'b; c';
              total := n;
              RAISE INFO 'Loaded %; done', n;
            END;
            $$ LANGUAGE plpgsql;
            CALL public.sp_load(1, 0);
            """#
        let statements = dialect.statements(in: script)
        #expect(statements.count == 2)
        #expect(statements.first?.text.hasPrefix("CREATE OR REPLACE PROCEDURE") == true)
        #expect(statements.first?.text.hasSuffix("END;\n$$ LANGUAGE plpgsql") == true)
        #expect(statements.last?.text == "CALL public.sp_load(1, 0)" && statements.last?.line == 12)
        // A tag of its own, holding $$, and a body in quotes.
        let tagged = """
            CREATE PROCEDURE p() AS $body$ BEGIN RAISE INFO '$$;'; END; $body$ LANGUAGE plpgsql;
            CREATE PROCEDURE q() AS ' BEGIN RAISE INFO ''x;''; END; ' LANGUAGE plpgsql;
            SELECT 3
            """
        #expect(dialect.statements(in: tagged).map(\.line) == [1, 2, 3])
        // Tags are compared with their case.
        #expect(dialect.statements(in: "SELECT $Tag$ a $tag$; b $Tag$; SELECT 2").map(\.text) == ["SELECT $Tag$ a $tag$; b $Tag$", "SELECT 2"])
    }

    @Test("A function's body, in $$ or in quotes, stays whole in its CREATE FUNCTION, and its $1 aren't the script's parameters")
    func functions() {
        let script = """
            CREATE FUNCTION f_add(int, int) RETURNS int STABLE AS $$
              SELECT $1 + $2;
            $$ LANGUAGE sql;
            CREATE OR REPLACE FUNCTION f_py(x float) RETURNS float IMMUTABLE AS $py$
              return x * 2  # a $$ and a ; inside
            $py$ LANGUAGE plpythonu;
            CREATE FUNCTION f_concat(varchar, varchar) RETURNS varchar IMMUTABLE AS 'SELECT $1 || ''; '' || $2' LANGUAGE sql;
            SELECT f_add(1, 2), f_concat('a', 'b');
            """
        let statements = dialect.statements(in: script)
        #expect(statements.map(\.line) == [1, 4, 7, 8])
        #expect(statements[0].text.hasSuffix("$$ LANGUAGE sql") && statements[1].text.hasSuffix("$py$ LANGUAGE plpythonu"))
        #expect(dialect.parameterNames(in: script).isEmpty)
    }

    @Test("The statement at the cursor: inside it or at its semicolon, just after it on its line, just before it; none on a line between")
    func statementAtCursor() {
        let script = "SELECT 1; SELECT 2; -- two\n\nSELECT 3"
        #expect(dialect.statement(at: 3, in: script)?.text == "SELECT 1")
        #expect(dialect.statement(at: 9, in: script)?.text == "SELECT 1")
        #expect(dialect.statement(at: 10, in: script)?.text == "SELECT 2")
        #expect(dialect.statement(at: 25, in: script)?.text == "SELECT 2")
        #expect(dialect.statement(at: 27, in: script) == nil)
        #expect(dialect.statement(at: 28, in: script)?.text == "SELECT 3")
        #expect(dialect.statement(at: 36, in: script)?.text == "SELECT 3")
        // Without a semicolon, the next line's statement is the same statement.
        #expect(dialect.statement(at: 3, in: "SELECT 2\n\nSELECT 3")?.text == "SELECT 2\n\nSELECT 3")
        // Inside a procedure's body, the whole CREATE.
        let procedure = "CREATE PROCEDURE p() AS $$ BEGIN NULL; END; $$ LANGUAGE plpgsql; SELECT 1"
        #expect(dialect.statement(at: 36, in: procedure)?.text == "CREATE PROCEDURE p() AS $$ BEGIN NULL; END; $$ LANGUAGE plpgsql")
        #expect(dialect.batch(at: 36, in: procedure)?.text == "CREATE PROCEDURE p() AS $$ BEGIN NULL; END; $$ LANGUAGE plpgsql")
        #expect(dialect.batch(at: 70, in: procedure)?.text == "SELECT 1")
    }

    @Test("A dump runs one statement to a batch, each with its line, a procedure's and a function's body whole: catches a dump sent as one request")
    func dumpBatches() throws {
        let dump = #"""
            -- Dump of database shop
            SET search_path TO sales;
            CREATE SCHEMA IF NOT EXISTS sales;
            CREATE TABLE sales.orders (
              id bigint IDENTITY(1,1),
              note varchar(256) ENCODE lzo,
              placed timestamp
            ) DISTSTYLE KEY DISTKEY (id) COMPOUND SORTKEY (placed);
            INSERT INTO sales.orders (note, placed) VALUES
              (\#(RedshiftLiterals.string("it's; fine")), '2024-01-01 00:00:00'),
              (\#(RedshiftLiterals.string(#"C:\temp\; dir"#)), '2024-01-02 00:00:00'),
              (\#(RedshiftLiterals.string(#"ends with \"#)), NULL);
            CREATE OR REPLACE PROCEDURE sales.sp_touch(n int)
            AS $$
            BEGIN
              UPDATE sales.orders SET note = note || ';' WHERE id = n;
            END;
            $$ LANGUAGE plpgsql;
            CREATE FUNCTION sales.f_twice(int) RETURNS int IMMUTABLE AS $$
              SELECT $1 * 2;
            $$ LANGUAGE sql;
            COMMENT ON TABLE sales.orders IS 'Orders; one to a row';
            GRANT SELECT ON sales.orders TO GROUP readers;
            VACUUM sales.orders;
            """#
        let batches = try dialect.batches(in: dump)
        #expect(batches.map { $0.text.split(separator: " ").prefix(2).joined(separator: " ") } == [
            "SET search_path", "CREATE SCHEMA", "CREATE TABLE", "INSERT INTO", "CREATE OR", "CREATE FUNCTION", "COMMENT ON", "GRANT SELECT", "VACUUM sales.orders",
        ])
        #expect(batches.map(\.startLine) == [2, 3, 4, 9, 13, 19, 22, 23, 24])
        #expect(batches.allSatisfy { $0.repeatCount == 1 && !$0.text.hasSuffix(";") })
        #expect(batches.map(\.text) == dialect.statements(in: dump).map(\.text))
        #expect(batches[3].text.hasSuffix(#"('ends with \\', NULL)"#))
        #expect(batches[4].text.hasSuffix("END;\n$$ LANGUAGE plpgsql") && batches[5].text.hasSuffix("$$ LANGUAGE sql"))
        // Each batch's range is its text in the dump.
        #expect(batches.allSatisfy { (dump as NSString).substring(with: $0.range) == $0.text })
        // Only VACUUM must run outside a transaction block.
        #expect(batches.map { dialect.mustRunOutsideTransactionBlock($0.text) } == [false, false, false, false, false, false, false, false, true])
        // Statements that each fail inside a request of several get batches of their own.
        let maintenance = try dialect.batches(in: "CREATE DATABASE reports; VACUUM; DROP TABLE IF EXISTS spectrum.events; CREATE EXTERNAL SCHEMA s FROM DATA CATALOG DATABASE 'd' IAM_ROLE default")
        #expect(maintenance.count == 4)
    }

    @Test("Parameters: $1 up to the highest, then each :name once; none in strings, bodies, comments, casts or a PREPARE")
    func parameterNames() {
        let sql = "SELECT * FROM t WHERE a = $2 AND b = :name AND c = :Name AND d = $1 AND e = 'x:y $3' AND f::int = 1 -- :c $4\nAND g = $$ :d $5 $$"
        #expect(dialect.parameterNames(in: sql) == ["$1", "$2", ":name"])
        #expect(dialect.parameterNames(in: "SELECT $3") == ["$1", "$2", "$3"])
        #expect(dialect.parameterNames(in: "PREPARE p (int) AS SELECT $1; EXECUTE p(:id)") == [":id"])
        #expect(dialect.parameterNames(in: "SELECT a FROM t WHERE x = 1").isEmpty)
    }

    @Test("Prepared: :name written as the number after the highest $n, the same name the same number, values looked up by name")
    func prepare() {
        let prepared = dialect.prepare("SELECT $2, :name, :NAME, $1, :other, :missing, ':name'",
                                       values: ["$1": "1", "2": "two", ":name": "N", "OTHER": "o", ":unused": "u"])
        #expect(prepared.sql == "SELECT $2, $3, $3, $1, $4, $5, ':name'")
        #expect(prepared.parameters.map(\.value) == ["1", "two", "N", "o", nil])
        #expect(prepared.parameters.map(\.name) == [nil, nil, ":name", ":other", ":missing"])
        // A value given as NULL stays NULL.
        #expect(dialect.prepare("SELECT :a", values: [":a": String?.none]).parameters.map(\.value) == [nil])
        let none = dialect.prepare("SELECT 'it\\'s'", values: [:])
        #expect(none.sql == "SELECT 'it\\'s'" && none.parameters.isEmpty)
    }
}
