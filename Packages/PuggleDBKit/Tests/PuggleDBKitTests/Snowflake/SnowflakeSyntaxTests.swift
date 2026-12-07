import Foundation
import Testing
@testable import PuggleDBKit

/// Snowflake's SQL in the editor: names as Snowflake folds them, scripts split into statements (a Snowflake Scripting
/// block kept whole, BEGIN as a transaction told from BEGIN as a block), the statement at the cursor, parameters, what a
/// read-only connection refuses, and filter clauses.
@Suite("Snowflake syntax")
struct SnowflakeSyntaxTests {
    let dialect = SnowflakeDialect()

    @Test("Names stay bare when Snowflake reads them back as written, and are quoted otherwise")
    func names() {
        #expect(dialect.quoteIdentifier("ORDERS") == "ORDERS" && dialect.quoteIdentifier("A$1_B") == "A$1_B" && dialect.quoteIdentifier("_X") == "_X")
        #expect(dialect.quoteIdentifier("orders") == "\"orders\"" && dialect.quoteIdentifier("Order Lines") == "\"Order Lines\"")
        #expect(dialect.quoteIdentifier("SELECT") == "\"SELECT\"" && dialect.quoteIdentifier("1A") == "\"1A\"" && dialect.quoteIdentifier("") == "\"\"")
        #expect(dialect.quoteIdentifier("say \"hi\"") == "\"say \"\"hi\"\"\"")
        #expect(dialect.qualifiedName(RelationalObjectRef(database: "SHOP", schema: "public", name: "ORDERS")) == "SHOP.\"public\".ORDERS")
        #expect(dialect.stringLiteral("it's a \\ path") == "'it''s a \\\\ path'")
        #expect(SnowflakeNames.resolved("orders") == "ORDERS" && SnowflakeNames.resolved("\"orders\"") == "orders")
        #expect(SnowflakeNames.unquotedString("'a\\nb\\x41\\u00e9''c'") == "a\nbAé'c" && SnowflakeNames.unquotedString("$$it's$$") == "it's")
    }

    @Test("Tokens: three styles of comment, strings with backslash escapes, $$ bodies and hex, stages, binds and operators")
    func lexer() {
        let source = SnowflakeSource("SELECT 'it\\'s' || X'0A', $$a\nb$$ // note\n FROM @~/in/a.csv, @%T, @DB.S.ST/x -> y => z::INT /* c */ --d")
        #expect(source.tokens.map { "\($0.kind) \(source.text(of: $0))" } == [
            "word SELECT", "string 'it\\'s'", "operator ||", "string X'0A'", "punctuation ,", "string $$a\nb$$", "comment // note", "word FROM",
            "stage @~/in/a.csv", "punctuation ,", "stage @%T", "punctuation ,", "stage @DB.S.ST/x", "operator ->", "word y", "operator =>", "word z",
            "operator ::", "word INT", "comment /* c */", "comment --d",
        ])
        #expect(source.stringValue(source.tokens[1]) == "it's" && source.stringValue(source.tokens[3]) == "0A")
        #expect(SnowflakeSource("SELECT $$abc").tokens.last?.isUnterminated == true && SnowflakeSource("/* x").tokens.last?.isUnterminated == true)
        #expect(SnowflakeVocabulary.reserved.contains("QUALIFY") && !SnowflakeVocabulary.reserved.contains("NAME"))
    }

    @Test("Scripts split at semicolons outside strings, $$ bodies, names, comments and Snowflake Scripting blocks")
    func statements() throws {
        let script = """
            -- Lead-in
            SELECT ';' AS "a;b" /* ; */;  SELECT $$x;y$$
            ;
            CREATE OR REPLACE PROCEDURE P() RETURNS NUMBER LANGUAGE SQL AS
            DECLARE
              n NUMBER DEFAULT 0;
            BEGIN
              IF (n = 0) THEN
                n := 1;
              END IF;
              FOR i IN 1 TO 3 DO
                n := n + i;
              END FOR;
              RETURN n;
            END;
            BEGIN TRANSACTION; INSERT INTO T VALUES (1); COMMIT;
            BEGIN
              SELECT CASE WHEN 1 = 1 THEN 'a' END;
            END;
            BEGIN;
            START TRANSACTION
            """
        let found = dialect.statements(in: script)
        #expect(found.count == 9)
        guard found.count == 9 else { return }
        #expect(found[0].text == "SELECT ';' AS \"a;b\"" && found[1].text == "SELECT $$x;y$$")
        #expect(found[2].text.hasPrefix("CREATE OR REPLACE PROCEDURE P()") && found[2].text.hasSuffix("RETURN n;\nEND"))
        #expect(found[3...].map(\.text) == ["BEGIN TRANSACTION", "INSERT INTO T VALUES (1)", "COMMIT",
                                             "BEGIN\n  SELECT CASE WHEN 1 = 1 THEN 'a' END;\nEND", "BEGIN", "START TRANSACTION"])
        #expect(found.map(\.line) == [2, 2, 4, 16, 16, 16, 17, 20, 21])
        #expect(try dialect.batches(in: script).map(\.startLine) == [2, 2, 4, 16, 16, 16, 17, 20, 21])
        #expect(SnowflakeScript(script).statements.map(\.isBlock) == [false, false, false, false, false, false, true, false, false])

        // BEGIN starts a transaction when nothing, WORK, TRANSACTION or NAME follows it; a block otherwise.
        for transaction in ["BEGIN", "BEGIN;", "begin work", "BEGIN TRANSACTION NAME t1", "BEGIN NAME \"t 1\";"] {
            #expect(SnowflakeScript(transaction).statements.map(\.isBlock) == [false], "\(transaction)")
        }
        let blocks = "BEGIN RETURN 1; END; DECLARE c CURSOR FOR SELECT 1; BEGIN OPEN c; END; BEGIN BEGIN SELECT 1; END; END"
        #expect(SnowflakeScript(blocks).statements.map(\.isBlock) == [true, true, true])
        // A loop's and a CASE statement's END don't close the block early.
        let loops = "BEGIN LOOP BREAK; END LOOP; WHILE (TRUE) DO BREAK; END WHILE; CASE (1) WHEN 1 THEN RETURN 1; END CASE; END; SELECT 2"
        #expect(dialect.statements(in: loops).count == 2)
    }

    @Test("The statement at the cursor: inside, just after on its line, or just before with only spaces between")
    func statementAtCursor() {
        let script = "SELECT 1;  -- one\n\nSELECT 2 ;   SELECT 3"
        func text(at location: Int) -> String? { dialect.statement(at: location, in: script)?.text }
        #expect(text(at: 3) == "SELECT 1" && text(at: 9) == "SELECT 1" && text(at: 17) == "SELECT 1")
        #expect(text(at: 18) == nil && text(at: 19) == "SELECT 2" && text(at: 29) == "SELECT 2")
        #expect(text(at: 31) == "SELECT 2" && text(at: 32) == "SELECT 3" && dialect.batch(at: 32, in: script)?.startLine == 3)
        let block = "BEGIN\n  SELECT 1;\n  SELECT 2;\nEND;"
        #expect(dialect.statement(at: 20, in: block)?.text == "BEGIN\n  SELECT 1;\n  SELECT 2;\nEND")
    }

    @Test("Parameters: ? numbered through the script, :1 and :name as written, a block's :name a variable, a path's : not one")
    func parameters() {
        #expect(dialect.parameterNames(in: "SELECT ?, ? FROM T WHERE A = ?") == ["?1", "?2", "?3"])
        #expect(dialect.parameterNames(in: "SELECT :1, :2, :1") == [":1", ":2"])
        #expect(dialect.parameterNames(in: "SELECT * FROM T WHERE A = :name AND B = :Name AND C = ?") == [":name", "?1"])
        #expect(dialect.parameterNames(in: "SELECT * FROM T LIMIT :1") == [":1"])
        #expect(dialect.parameterNames(in: "SELECT v:name, t.c::NUMBER, $1, $total FROM T, @stage/a.csv").isEmpty)
        #expect(dialect.parameterNames(in: "BEGIN LET n := 1; RETURN :n; END").isEmpty)

        let positional = dialect.prepare("SELECT ?, ?", values: ["?1": "1", "?2": nil])
        #expect(positional.sql == "SELECT ?, ?" && positional.parameters.map(\.value) == ["1", nil])
        #expect(positional.parameters.allSatisfy { $0.type == SnowflakeColumnTypes.textBind && $0.name == nil })
        let numbered = dialect.prepare("SELECT :2, :1, :2", values: [":1": "a", "2": "b"])
        #expect(numbered.sql == "SELECT :2, :1, :2" && numbered.parameters.map(\.value) == ["a", "b"])
        let named = dialect.prepare("SELECT * FROM T WHERE A = :name AND B = :Name AND C = ?", values: [":name": "Ann", "?1": "5"])
        #expect(named.sql == "SELECT * FROM T WHERE A = ? AND B = ? AND C = ?" && named.parameters.map(\.value) == ["Ann", "Ann", "5"])
        let none = dialect.prepare("SELECT 'a?' -- :x?", values: [:])
        #expect(none.sql == "SELECT 'a?' -- :x?" && none.parameters.isEmpty)
    }

    @Test("A filter's clause is refused when it would break the statement around it")
    func clauseProblems() {
        #expect(dialect.clauseProblem(in: "A = 'x")?.message == "This string isn’t closed.")
        #expect(dialect.clauseProblem(in: "\"A = 1")?.message == "This quoted name isn’t closed.")
        #expect(dialect.clauseProblem(in: "A = 1 -- note")?.message.hasPrefix("A comment that runs to the line’s end") == true)
        #expect(dialect.clauseProblem(in: "A = 1; DROP TABLE T")?.message == "A semicolon would end the statement here.")
        #expect(dialect.clauseProblem(in: "(A = 1")?.message == "This parenthesis isn’t closed.")
        #expect(dialect.clauseProblem(in: "A = 1)")?.range == NSRange(location: 5, length: 1))
        #expect(dialect.clauseProblem(in: "A[0 = 1)")?.message == "This parenthesis doesn’t match.")
        #expect(dialect.clauseProblem(in: "A = 1 /* fine */ AND B = 'x;y' AND C:d[0] = $$z$$") == nil)
    }

    @Test("A read-only connection runs reads and the session's own settings, and refuses everything else by name")
    func readOnly() {
        let runs = ["SELECT 1", "with a as (select 1) select * from a", "SHOW TABLES", "DESCRIBE TABLE T", "DESC TABLE T", "EXPLAIN SELECT 1",
                    "LIST @S", "LS @~", "GET @S/f.csv file:///tmp/", "USE ROLE ANALYST", "USE SECONDARY ROLES ALL", "USE WAREHOUSE W",
                    "SET X = 1", "UNSET X", "ALTER SESSION SET TIMEZONE = 'UTC'", "BEGIN", "BEGIN TRANSACTION", "START TRANSACTION", "COMMIT",
                    "ROLLBACK", "SELECT SYSTEM$CLUSTERING_INFORMATION('T')", "SHOW TABLES ->> SELECT * FROM $1", "VALUES (1)",
                    "(SELECT 1) UNION (SELECT 2)", "-- only a comment"]
        for sql in runs {
            #expect(dialect.readOnlyRefusal(sql) == nil, "\(sql)")
            #expect(!dialect.changesData(sql), "\(sql)")
        }
        let refused: [(String, String)] = [
            ("INSERT INTO T VALUES (1)", "INSERT"), ("INSERT OVERWRITE INTO T SELECT 1", "INSERT OVERWRITE"), ("UPDATE T SET A = 1", "UPDATE"),
            ("DELETE FROM T", "DELETE"), ("MERGE INTO T USING S ON T.A = S.A WHEN MATCHED THEN DELETE", "MERGE"), ("TRUNCATE TABLE T", "TRUNCATE"),
            ("CREATE OR REPLACE TABLE T (A INT)", "CREATE OR REPLACE TABLE"), ("create temporary table T (A INT)", "CREATE TEMPORARY TABLE"),
            ("CREATE FILE FORMAT F TYPE = CSV", "CREATE FILE FORMAT"), ("ALTER TABLE T ADD COLUMN B INT", "ALTER TABLE"),
            ("DROP TABLE T", "DROP TABLE"), ("UNDROP TABLE T", "UNDROP TABLE"), ("CALL P()", "CALL"),
            ("EXECUTE IMMEDIATE 'SELECT 1'", "EXECUTE IMMEDIATE"), ("EXECUTE TASK T", "EXECUTE TASK"), ("PUT file:///tmp/a.csv @S", "PUT"),
            ("REMOVE @S", "REMOVE"), ("COPY INTO T FROM @S", "COPY INTO"), ("COPY INTO @S FROM T", "COPY INTO"),
            ("GRANT SELECT ON T TO ROLE R", "GRANT"), ("COMMENT ON TABLE T IS 'x'", "COMMENT"), ("BEGIN SELECT 1; END", "a Snowflake Scripting block"),
            ("DECLARE x NUMBER; BEGIN RETURN 1; END", "a Snowflake Scripting block"), ("SELECT SYSTEM$CANCEL_QUERY('01')", "SYSTEM$CANCEL_QUERY"),
            ("SELECT SEQ1.NEXTVAL", "NEXTVAL"), ("WITH a AS (SELECT 1) SELECT SYSTEM$ABORT_SESSION(1)", "SYSTEM$ABORT_SESSION"),
            ("SHOW TABLES ->> DELETE FROM T", "DELETE"), ("SELECT 1; DROP VIEW V", "DROP VIEW"), ("FROBNICATE T", "FROBNICATE"),
        ]
        for (sql, verb) in refused {
            #expect(dialect.readOnlyRefusal(sql) == "This connection is read-only, so it can’t run \(verb).", "\(sql)")
            #expect(dialect.changesData(sql), "\(sql)")
        }
    }
}
