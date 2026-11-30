import Foundation
import Testing
@testable import PuggleDBKit

/// T-SQL’s statements where semicolons are optional, for ⌘↩: where each ends, what compound statements hold whole, and
/// which statement the cursor picks.
@Suite("SQL Server statements", .timeLimit(.minutes(1)))
struct SQLServerStatementTests {
    // MARK: Splitting

    /// Scripts and the statements they split into.
    static let splits: [(script: String, statements: [String])] = [
        ("SELECT 1 SELECT 2", ["SELECT 1", "SELECT 2"]),
        ("SELECT 1; SELECT 2;", ["SELECT 1;", "SELECT 2;"]),
        ("SELECT a FROM t\nSELECT b FROM u", ["SELECT a FROM t", "SELECT b FROM u"]),
        ("SELECT a FROM t UNION SELECT b FROM u", ["SELECT a FROM t UNION SELECT b FROM u"]),
        ("SELECT a FROM t UNION ALL SELECT b FROM u EXCEPT SELECT c FROM v", ["SELECT a FROM t UNION ALL SELECT b FROM u EXCEPT SELECT c FROM v"]),
        ("INSERT INTO t SELECT * FROM u", ["INSERT INTO t SELECT * FROM u"]),
        ("INSERT INTO t (a, b) SELECT 1, 2", ["INSERT INTO t (a, b) SELECT 1, 2"]),
        ("INSERT INTO t VALUES (1)\nSELECT * FROM t", ["INSERT INTO t VALUES (1)", "SELECT * FROM t"]),
        ("INSERT INTO t DEFAULT VALUES\nSELECT SCOPE_IDENTITY()", ["INSERT INTO t DEFAULT VALUES", "SELECT SCOPE_IDENTITY()"]),
        ("INSERT INTO #t EXEC sp_who\nSELECT * FROM #t", ["INSERT INTO #t EXEC sp_who", "SELECT * FROM #t"]),
        ("INSERT @t (a) OUTPUT inserted.a INTO @log SELECT 1", ["INSERT @t (a) OUTPUT inserted.a INTO @log SELECT 1"]),
        ("UPDATE t SET a = 1 WHERE id = 2 SELECT @@ROWCOUNT", ["UPDATE t SET a = 1 WHERE id = 2", "SELECT @@ROWCOUNT"]),
        ("UPDATE t SET a = 1\nSET NOCOUNT ON", ["UPDATE t SET a = 1", "SET NOCOUNT ON"]),
        ("UPDATE TOP (5) t WITH (ROWLOCK) SET a = 1 FROM t JOIN u ON u.id = t.id", ["UPDATE TOP (5) t WITH (ROWLOCK) SET a = 1 FROM t JOIN u ON u.id = t.id"]),
        ("DELETE FROM t WHERE a = 1 DELETE FROM u", ["DELETE FROM t WHERE a = 1", "DELETE FROM u"]),
        ("DECLARE @x int SET @x = 5 SELECT @x", ["DECLARE @x int", "SET @x = 5", "SELECT @x"]),
        ("DECLARE @x int = 1, @y varchar(10) = 'a'\nPRINT @y", ["DECLARE @x int = 1, @y varchar(10) = 'a'", "PRINT @y"]),
        ("SET NOCOUNT ON\nUPDATE t SET a = 1", ["SET NOCOUNT ON", "UPDATE t SET a = 1"]),
        ("SET NOCOUNT ON\nDELETE FROM t", ["SET NOCOUNT ON", "DELETE FROM t"]),
        ("SET IDENTITY_INSERT dbo.t ON\nINSERT INTO dbo.t (id) VALUES (1)\nSET IDENTITY_INSERT dbo.t OFF",
         ["SET IDENTITY_INSERT dbo.t ON", "INSERT INTO dbo.t (id) VALUES (1)", "SET IDENTITY_INSERT dbo.t OFF"]),
        ("SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED\nSELECT 1", ["SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED", "SELECT 1"]),
        ("SET XACT_ABORT ON BEGIN TRAN UPDATE t SET a = 1 COMMIT", ["SET XACT_ABORT ON", "BEGIN TRAN", "UPDATE t SET a = 1", "COMMIT"]),
        ("BEGIN TRANSACTION T1\nDELETE FROM t\nROLLBACK TRANSACTION T1", ["BEGIN TRANSACTION T1", "DELETE FROM t", "ROLLBACK TRANSACTION T1"]),
        ("WITH c AS (SELECT 1 AS x) SELECT * FROM c", ["WITH c AS (SELECT 1 AS x) SELECT * FROM c"]),
        ("WITH c (x, y) AS (SELECT 1, 2), d AS (SELECT * FROM c) DELETE FROM d WHERE x = 1",
         ["WITH c (x, y) AS (SELECT 1, 2), d AS (SELECT * FROM c) DELETE FROM d WHERE x = 1"]),
        ("WITH c AS (SELECT * FROM t) UPDATE c SET a = 1\nSELECT 2", ["WITH c AS (SELECT * FROM t) UPDATE c SET a = 1", "SELECT 2"]),
        ("SELECT 1\n;WITH c AS (SELECT 1 AS x) SELECT x FROM c", ["SELECT 1\n;", "WITH c AS (SELECT 1 AS x) SELECT x FROM c"]),
        ("SELECT * FROM t WITH (NOLOCK) WHERE a = 1", ["SELECT * FROM t WITH (NOLOCK) WHERE a = 1"]),
        ("SELECT TOP (5) WITH TIES * FROM t ORDER BY a", ["SELECT TOP (5) WITH TIES * FROM t ORDER BY a"]),
        ("SELECT a, COUNT(*) FROM t GROUP BY a WITH ROLLUP", ["SELECT a, COUNT(*) FROM t GROUP BY a WITH ROLLUP"]),
        ("SELECT * FROM t ORDER BY a OFFSET 10 ROWS FETCH NEXT 5 ROWS ONLY SELECT 2",
         ["SELECT * FROM t ORDER BY a OFFSET 10 ROWS FETCH NEXT 5 ROWS ONLY", "SELECT 2"]),
        ("SELECT * FROM OPENJSON(@j) WITH (a int '$.a') AS j", ["SELECT * FROM OPENJSON(@j) WITH (a int '$.a') AS j"]),
        ("SELECT CASE WHEN a = 1 THEN 'x' ELSE 'y' END AS c FROM t SELECT 2", ["SELECT CASE WHEN a = 1 THEN 'x' ELSE 'y' END AS c FROM t", "SELECT 2"]),
        ("SELECT open, close FROM prices", ["SELECT open, close FROM prices"]),
        ("SELECT p.open FROM prices AS p", ["SELECT p.open FROM prices AS p"]),
        ("SELECT a INTO #t FROM u SELECT * FROM #t", ["SELECT a INTO #t FROM u", "SELECT * FROM #t"]),
        ("MERGE INTO t USING s ON t.id = s.id WHEN MATCHED THEN UPDATE SET t.a = s.a WHEN NOT MATCHED THEN INSERT (id) VALUES (s.id) "
         + "WHEN NOT MATCHED BY SOURCE THEN DELETE;\nSELECT 1",
         ["MERGE INTO t USING s ON t.id = s.id WHEN MATCHED THEN UPDATE SET t.a = s.a WHEN NOT MATCHED THEN INSERT (id) VALUES (s.id) "
          + "WHEN NOT MATCHED BY SOURCE THEN DELETE;", "SELECT 1"]),
        ("EXEC sp_who\nSELECT 1", ["EXEC sp_who", "SELECT 1"]),
        ("EXEC dbo.p @a = 1, @b = @x OUTPUT\nSELECT @x", ["EXEC dbo.p @a = 1, @b = @x OUTPUT", "SELECT @x"]),
        ("EXECUTE AS USER = 'pug'\nSELECT USER_NAME()\nREVERT", ["EXECUTE AS USER = 'pug'", "SELECT USER_NAME()", "REVERT"]),
        ("sp_who\nSELECT 1", ["sp_who", "SELECT 1"]),
        ("GRANT SELECT, INSERT ON dbo.t TO pug WITH GRANT OPTION\nSELECT 1", ["GRANT SELECT, INSERT ON dbo.t TO pug WITH GRANT OPTION", "SELECT 1"]),
        ("REVOKE GRANT OPTION FOR SELECT ON dbo.t FROM pug CASCADE", ["REVOKE GRANT OPTION FOR SELECT ON dbo.t FROM pug CASCADE"]),
        ("GRANT CREATE TABLE, ALTER ANY SCHEMA TO pug", ["GRANT CREATE TABLE, ALTER ANY SCHEMA TO pug"]),
        ("RAISERROR('x', 16, 1) WITH NOWAIT\nPRINT 'y'", ["RAISERROR('x', 16, 1) WITH NOWAIT", "PRINT 'y'"]),
        ("CREATE TABLE t (id int PRIMARY KEY, a int NOT NULL DEFAULT 0)\nCREATE INDEX ix ON t (a) INCLUDE (id) WHERE a > 0 WITH (ONLINE = ON)",
         ["CREATE TABLE t (id int PRIMARY KEY, a int NOT NULL DEFAULT 0)", "CREATE INDEX ix ON t (a) INCLUDE (id) WHERE a > 0 WITH (ONLINE = ON)"]),
        ("CREATE SEQUENCE s START WITH 1 INCREMENT BY 1\nSELECT NEXT VALUE FOR s", ["CREATE SEQUENCE s START WITH 1 INCREMENT BY 1", "SELECT NEXT VALUE FOR s"]),
        ("ALTER TABLE t ADD CONSTRAINT fk FOREIGN KEY (a) REFERENCES u (id) ON DELETE CASCADE ON UPDATE SET NULL\nSELECT 1",
         ["ALTER TABLE t ADD CONSTRAINT fk FOREIGN KEY (a) REFERENCES u (id) ON DELETE CASCADE ON UPDATE SET NULL", "SELECT 1"]),
        ("ALTER TABLE t DROP COLUMN c\nDROP TABLE u", ["ALTER TABLE t DROP COLUMN c", "DROP TABLE u"]),
        ("ALTER TABLE t ALTER COLUMN c int NOT NULL\nALTER TABLE u ADD d int", ["ALTER TABLE t ALTER COLUMN c int NOT NULL", "ALTER TABLE u ADD d int"]),
        ("ALTER TABLE t DROP CONSTRAINT IF EXISTS ck_a", ["ALTER TABLE t DROP CONSTRAINT IF EXISTS ck_a"]),
        ("ALTER TABLE t WITH CHECK CHECK CONSTRAINT ALL", ["ALTER TABLE t WITH CHECK CHECK CONSTRAINT ALL"]),
        ("ALTER TABLE t DISABLE TRIGGER ALL\nENABLE TRIGGER tr ON u", ["ALTER TABLE t DISABLE TRIGGER ALL", "ENABLE TRIGGER tr ON u"]),
        ("ALTER DATABASE shop SET SINGLE_USER WITH ROLLBACK IMMEDIATE\nALTER DATABASE shop SET MULTI_USER",
         ["ALTER DATABASE shop SET SINGLE_USER WITH ROLLBACK IMMEDIATE", "ALTER DATABASE shop SET MULTI_USER"]),
        ("ALTER DATABASE CURRENT SET QUERY_STORE = ON\nSELECT 1", ["ALTER DATABASE CURRENT SET QUERY_STORE = ON", "SELECT 1"]),
        ("ALTER INDEX ALL ON t REBUILD WITH (ONLINE = ON)\nUPDATE STATISTICS t", ["ALTER INDEX ALL ON t REBUILD WITH (ONLINE = ON)", "UPDATE STATISTICS t"]),
        ("ALTER LOGIN pug DISABLE\nALTER ROLE r ADD MEMBER pug", ["ALTER LOGIN pug DISABLE", "ALTER ROLE r ADD MEMBER pug"]),
        ("ALTER PARTITION FUNCTION pf() MERGE RANGE (10)", ["ALTER PARTITION FUNCTION pf() MERGE RANGE (10)"]),
        ("DROP TABLE IF EXISTS #t\nCREATE TABLE #t (a int)", ["DROP TABLE IF EXISTS #t", "CREATE TABLE #t (a int)"]),
        ("DROP SECURITY POLICY IF EXISTS p", ["DROP SECURITY POLICY IF EXISTS p"]),
        ("TRUNCATE TABLE t\nDBCC CHECKIDENT ('t', RESEED, 0)", ["TRUNCATE TABLE t", "DBCC CHECKIDENT ('t', RESEED, 0)"]),
        ("BACKUP DATABASE shop TO DISK = 'x.bak' WITH INIT, COMPRESSION\nRESTORE VERIFYONLY FROM DISK = 'x.bak'",
         ["BACKUP DATABASE shop TO DISK = 'x.bak' WITH INIT, COMPRESSION", "RESTORE VERIFYONLY FROM DISK = 'x.bak'"]),
        ("RESTORE DATABASE shop FROM DISK = 'x.bak' WITH MOVE 'a' TO 'b', MOVE 'c' TO 'd', REPLACE",
         ["RESTORE DATABASE shop FROM DISK = 'x.bak' WITH MOVE 'a' TO 'b', MOVE 'c' TO 'd', REPLACE"]),
        ("WAITFOR DELAY '00:00:01'\nSELECT 1", ["WAITFOR DELAY '00:00:01'", "SELECT 1"]),
        ("USE master\nSELECT DB_NAME()", ["USE master", "SELECT DB_NAME()"]),
        ("KILL 52\nCHECKPOINT", ["KILL 52", "CHECKPOINT"]),
        ("OPEN c\nFETCH NEXT FROM c INTO @a\nCLOSE c\nDEALLOCATE c", ["OPEN c", "FETCH NEXT FROM c INTO @a", "CLOSE c", "DEALLOCATE c"]),
        ("DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT a FROM t\nOPEN c", ["DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT a FROM t", "OPEN c"]),
        ("DECLARE c CURSOR FOR SELECT a FROM t FOR UPDATE OF a\nOPEN c", ["DECLARE c CURSOR FOR SELECT a FROM t FOR UPDATE OF a", "OPEN c"]),
        ("SET @c = CURSOR FOR SELECT a FROM t\nOPEN @c", ["SET @c = CURSOR FOR SELECT a FROM t", "OPEN @c"]),
        ("THROW 50000, 'No rows.', 1\nPRINT 'x'", ["THROW 50000, 'No rows.', 1", "PRINT 'x'"]),
        ("RETURN\nSELECT 1", ["RETURN", "SELECT 1"]),
        ("GOTO done\nSELECT 1\ndone:\nPRINT 'end'", ["GOTO done", "SELECT 1", "done:", "PRINT 'end'"]),
        ("BULK INSERT dbo.t FROM 'x.csv' WITH (FIRSTROW = 2)\nSELECT 1", ["BULK INSERT dbo.t FROM 'x.csv' WITH (FIRSTROW = 2)", "SELECT 1"]),
        ("SELECT 1 -- a comment\nSELECT 2 /* another */", ["SELECT 1", "SELECT 2"]),
        ("SELECT 'SELECT 2' AS q, [select] FROM t", ["SELECT 'SELECT 2' AS q, [select] FROM t"]),
        ("SELECT * FROM t1 CROSS APPLY (SELECT TOP (1) * FROM t2 WHERE t2.id = t1.id) AS x", ["SELECT * FROM t1 CROSS APPLY (SELECT TOP (1) * FROM t2 WHERE t2.id = t1.id) AS x"]),
        ("SELECT 1 GO\nSELECT 2", ["SELECT 1 GO", "SELECT 2"]),
        ("SELECT 1\nGO\nSELECT 2\nGO 3", ["SELECT 1", "SELECT 2"]),
        ("SELECT\n1\nGO", ["SELECT\n1"]),
        ("SELECT $(column) FROM $(table)\nSELECT 2", ["SELECT $(column) FROM $(table)", "SELECT 2"]),
        ("CREATE USER pug FOR LOGIN pug WITH DEFAULT_SCHEMA = dbo\nCREATE ROLE r", ["CREATE USER pug FOR LOGIN pug WITH DEFAULT_SCHEMA = dbo", "CREATE ROLE r"]),
        ("WITH XMLNAMESPACES ('urn:x' AS x) SELECT 1 FOR XML PATH('a')", ["WITH XMLNAMESPACES ('urn:x' AS x) SELECT 1 FOR XML PATH('a')"]),
    ]

    @Test("Statements end where the next one starts, semicolons or not, and words that carry a statement on don’t split it: catches an INSERT … SELECT run as two statements", arguments: splits)
    func splitting(_ example: (script: String, statements: [String])) {
        #expect(SyntaxTesting.statementTexts(example.script) == example.statements)
    }

    // MARK: Compound statements

    @Test("IF and ELSE run whole with their statements, blocks or not: catches only the THEN part run")
    func conditionals() {
        #expect(SyntaxTesting.statementTexts("IF @x = 1 SELECT 'a' ELSE SELECT 'b'\nSELECT 'c'") == ["IF @x = 1 SELECT 'a' ELSE SELECT 'b'", "SELECT 'c'"])
        #expect(SyntaxTesting.statementTexts("IF @x = 1 SELECT 'a'; ELSE SELECT 'b';") == ["IF @x = 1 SELECT 'a'; ELSE SELECT 'b';"])
        let blocks = """
            IF EXISTS (SELECT 1 FROM t WHERE a = 1)
            BEGIN
                UPDATE t SET a = 2
                SELECT 1
            END
            ELSE
            BEGIN
                PRINT 'none'
            END
            SELECT 3
            """
        #expect(SyntaxTesting.statementTexts(blocks).count == 2)
        #expect(SyntaxTesting.statementTexts(blocks).last == "SELECT 3")
        #expect(SyntaxTesting.statementTexts("IF OBJECT_ID('t') IS NOT NULL DROP TABLE t\nCREATE TABLE t (a int)")
                == ["IF OBJECT_ID('t') IS NOT NULL DROP TABLE t", "CREATE TABLE t (a int)"])
        #expect(SyntaxTesting.statementTexts("IF @a = 1 IF @b = 2 PRINT 'x' ELSE PRINT 'y'\nPRINT 'z'") == ["IF @a = 1 IF @b = 2 PRINT 'x' ELSE PRINT 'y'", "PRINT 'z'"])
        #expect(SyntaxTesting.statementTexts("IF (SELECT COUNT(*) FROM t) > 0 THROW 50000, 'x', 1") == ["IF (SELECT COUNT(*) FROM t) > 0 THROW 50000, 'x', 1"])
        #expect(SyntaxTesting.statementTexts("IF CASE WHEN @a = 1 THEN 1 ELSE 0 END = 1 PRINT 'one'") == ["IF CASE WHEN @a = 1 THEN 1 ELSE 0 END = 1 PRINT 'one'"])
    }

    @Test("WHILE loops, TRY … CATCH and blocks hold their statements whole: catches a loop’s body run without its loop")
    func loopsAndBlocks() {
        let loop = "WHILE @i < 10 BEGIN SET @i += 1 IF @i = 5 BREAK END\nSELECT @i"
        #expect(SyntaxTesting.statementTexts(loop) == ["WHILE @i < 10 BEGIN SET @i += 1 IF @i = 5 BREAK END", "SELECT @i"])
        let tryCatch = "BEGIN TRY SELECT 1/0 END TRY BEGIN CATCH SELECT ERROR_MESSAGE() THROW END CATCH\nSELECT 2"
        #expect(SyntaxTesting.statementTexts(tryCatch) == ["BEGIN TRY SELECT 1/0 END TRY BEGIN CATCH SELECT ERROR_MESSAGE() THROW END CATCH", "SELECT 2"])
        #expect(SyntaxTesting.statementTexts("BEGIN SELECT CASE WHEN 1 = 1 THEN 1 END END SELECT 2") == ["BEGIN SELECT CASE WHEN 1 = 1 THEN 1 END END", "SELECT 2"])
        #expect(SyntaxTesting.statementTexts("BEGIN TRAN\nBEGIN\nUPDATE t SET a = 1\nEND\nCOMMIT") == ["BEGIN TRAN", "BEGIN\nUPDATE t SET a = 1\nEND", "COMMIT"])
        #expect(SyntaxTesting.statementTexts("WHILE 1 = 1 WAITFOR (RECEIVE TOP (1) * FROM q), TIMEOUT 1000") == ["WHILE 1 = 1 WAITFOR (RECEIVE TOP (1) * FROM q), TIMEOUT 1000"])
    }

    @Test("A procedure, function, trigger, view or schema runs to the end of its batch: catches a procedure created without its body")
    func modules() {
        let procedure = "CREATE PROCEDURE dbo.p @id int AS\nSET NOCOUNT ON\nSELECT * FROM t WHERE id = @id\nGO\nEXEC dbo.p 1"
        #expect(SyntaxTesting.statementTexts(procedure) == ["CREATE PROCEDURE dbo.p @id int AS\nSET NOCOUNT ON\nSELECT * FROM t WHERE id = @id", "EXEC dbo.p 1"])
        #expect(SyntaxTesting.statementTexts("CREATE OR ALTER VIEW v AS SELECT 1 AS a UNION SELECT 2") == ["CREATE OR ALTER VIEW v AS SELECT 1 AS a UNION SELECT 2"])
        #expect(SyntaxTesting.statementTexts("ALTER FUNCTION f() RETURNS int AS BEGIN RETURN 1 END") == ["ALTER FUNCTION f() RETURNS int AS BEGIN RETURN 1 END"])
        #expect(SyntaxTesting.statementTexts("CREATE TRIGGER tr ON t AFTER INSERT, UPDATE AS IF UPDATE(a) PRINT 'a'") == ["CREATE TRIGGER tr ON t AFTER INSERT, UPDATE AS IF UPDATE(a) PRINT 'a'"])
        #expect(SyntaxTesting.statementTexts("ALTER SCHEMA s TRANSFER dbo.t\nSELECT 1") == ["ALTER SCHEMA s TRANSFER dbo.t", "SELECT 1"])
        let parser = TSQLStatementParser(list: TSQLTokenList(TSQLSource("CREATE PROC p WITH EXECUTE AS OWNER AS BEGIN SELECT 1 SELECT 2 END")))
        let statement = parser.statements().first?.statements.first
        #expect(statement?.kind == .module && statement?.children.first?.kind == .block && statement?.children.first?.children.count == 2)
    }

    @Test("A trigger’s IF UPDATE(column) is a condition, not an UPDATE: catches a trigger body split at its condition")
    func updateFunction() {
        #expect(SyntaxTesting.statementTexts("IF UPDATE(price) OR UPDATE(qty) INSERT INTO log VALUES (1)") == ["IF UPDATE(price) OR UPDATE(qty) INSERT INTO log VALUES (1)"])
    }

    @Test("The live suite’s batch splits into its 23 statements here too: catches the live check running fewer, bigger pieces than it means to")
    func liveCorpus() {
        #expect(SyntaxTesting.dialect.statements(in: LiveSQLServerSyntaxTests.splitScripts[0]).count == 23)
    }

    // MARK: The cursor

    @Test("The cursor picks the statement it’s in, the one just before it on its line, or nothing between statements: catches ⌘↩ running the wrong statement")
    func cursor() {
        let script = "SELECT 1;   -- first\n\nSELECT 2\n  \nUPDATE t SET a = 1"
        func picked(_ location: Int) -> String? { SyntaxTesting.dialect.statement(at: location, in: script)?.text }
        #expect(picked(3) == "SELECT 1;")
        #expect(picked(9) == "SELECT 1;")
        #expect(picked(14) == "SELECT 1;")
        #expect(picked(21) == nil)
        #expect(picked(SyntaxTesting.offset(of: "SELECT 2", in: script) + 8) == "SELECT 2")
        #expect(picked(SyntaxTesting.offset(of: "  \nUPDATE", in: script) + 1) == nil)
        #expect(picked((script as NSString).length) == "UPDATE t SET a = 1")
        #expect(SyntaxTesting.dialect.statement(at: 0, in: "   SELECT 1")?.text == "SELECT 1")
    }

    @Test("Statements know their line in the script, across batches: catches a statement in the second batch placed at line 1")
    func lines() {
        let statements = SyntaxTesting.dialect.statements(in: "SELECT 1\nGO\n\nSELECT 2\r\nSELECT 3")
        #expect(statements.map(\.line) == [1, 4, 5])
        #expect(statements.map(\.range.location) == [0, 13, 23])
    }
}
