import Foundation
import Testing
@testable import PuggleDBKit

/// What a read-only connection lets through and refuses: every plain read passes, temporary tables and table variables
/// belong to the session, and anything that changes data, structure, permissions or the server is refused with a
/// sentence, EXEC included unless it’s one of SQL Server’s reading procedures.
@Suite("SQL Server read-only safety", .timeLimit(.minutes(1)))
struct SQLServerSafetyTests {
    /// Batches that only read, which a read-only connection must never refuse.
    static let reads: [String] = [
        "SELECT * FROM dbo.orders WHERE id = 1",
        "SELECT TOP (10) o.id, c.name FROM dbo.orders AS o WITH (NOLOCK) JOIN dbo.customers c ON c.id = o.customer_id ORDER BY o.id DESC",
        "WITH recent AS (SELECT * FROM orders WHERE placed > DATEADD(day, -7, SYSDATETIME())) SELECT COUNT(*) FROM recent",
        "SELECT a FROM t UNION ALL SELECT b FROM u EXCEPT SELECT c FROM v",
        "SELECT * FROM t FOR JSON PATH, ROOT('rows')",
        "SELECT name FROM sys.tables; SELECT * FROM INFORMATION_SCHEMA.COLUMNS",
        "SELECT * FROM sys.dm_exec_requests CROSS APPLY sys.dm_exec_sql_text(sql_handle)",
        "DECLARE @n int = (SELECT COUNT(*) FROM t); SET @n += 1; PRINT @n",
        "SET NOCOUNT ON; SET TRANSACTION ISOLATION LEVEL SNAPSHOT; SET STATISTICS IO, TIME ON; SET SHOWPLAN_XML ON",
        "SET IDENTITY_INSERT #t ON",
        "IF EXISTS (SELECT 1 FROM t) SELECT 'yes' ELSE SELECT 'no'",
        "WHILE @i < 10 BEGIN SET @i += 1 END",
        "BEGIN TRY SELECT 1/0 END TRY BEGIN CATCH SELECT ERROR_MESSAGE(); THROW; END CATCH",
        "BEGIN TRANSACTION; SELECT * FROM t WITH (UPDLOCK, HOLDLOCK); COMMIT",
        "BEGIN DISTRIBUTED TRANSACTION; ROLLBACK",
        "USE master; SELECT DB_NAME()",
        "WAITFOR DELAY '00:00:01'",
        "RAISERROR('Progress', 0, 1) WITH NOWAIT",
        "EXECUTE AS USER = 'reader'; SELECT USER_NAME(); REVERT",
        "DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT name FROM sys.objects; OPEN c; FETCH NEXT FROM c; CLOSE c; DEALLOCATE c",
        "CREATE TABLE #recent (id int PRIMARY KEY, total money)",
        "INSERT INTO #recent (id, total) SELECT id, total FROM dbo.orders",
        "INSERT #recent VALUES (1, 2)",
        "UPDATE #recent SET total = 0 WHERE id = 1",
        "UPDATE r SET total = 0 FROM #recent AS r JOIN dbo.orders o ON o.id = r.id",
        "DELETE FROM #recent WHERE id = 1",
        "DELETE r FROM #recent r WHERE r.total = 0",
        "MERGE INTO #recent AS t USING dbo.orders AS s ON t.id = s.id WHEN NOT MATCHED THEN INSERT (id) VALUES (s.id);",
        "TRUNCATE TABLE #recent",
        "CREATE NONCLUSTERED INDEX ix ON #recent (total)",
        "ALTER TABLE #recent ADD note nvarchar(100)",
        "DROP TABLE IF EXISTS #recent, ##shared",
        "IF OBJECT_ID('tempdb..#recent') IS NOT NULL DROP TABLE #recent",
        "SELECT * INTO #copy FROM dbo.orders",
        "DECLARE @rows TABLE (id int); INSERT @rows SELECT id FROM t; UPDATE @rows SET id = id + 1; DELETE @rows",
        "INSERT INTO @log EXEC sp_who2",
        "UPDATE #t SET a = 1 OUTPUT inserted.a INTO @changed",
        "EXEC sp_help 'dbo.orders'",
        "EXEC sys.sp_helptext @objname = N'dbo.p'",
        "EXECUTE master.dbo.sp_who 'active'",
        "EXEC @rc = sp_spaceused N'dbo.orders'",
        "EXEC sp_spaceused N'dbo.orders', 'false'",
        "EXEC sp_configure 'show advanced options'",
        "EXEC xp_readerrorlog 0, 1, N'error'",
        "sp_who2",
        "sp_helpindex 'dbo.orders'",
        "EXEC sp_executesql N'SELECT * FROM t WHERE id = @id', N'@id int', @id = 5",
        "EXEC (N'SELECT 1' + N' AS one')",
        "EXEC ('EXEC sp_who')",
        "DBCC SHOW_STATISTICS ('dbo.orders', ix_orders)",
        "DBCC CHECKDB (shop) WITH NO_INFOMSGS",
        "DBCC CHECKIDENT ('dbo.orders', NORESEED)",
        "DBCC SQLPERF(LOGSPACE)",
        "DBCC OPENTRAN",
        "RESTORE HEADERONLY FROM DISK = N'/var/opt/mssql/backup/shop.bak'",
        "RESTORE FILELISTONLY FROM DISK = N'shop.bak'",
        "SELECT * FROM OPENJSON(@json) WITH (id int '$.id')",
        "SELECT * FROM dbo.orders FOR SYSTEM_TIME AS OF '2024-01-01'",
        "SELECT * FROM t ORDER BY a OFFSET 10 ROWS FETCH NEXT 10 ROWS ONLY",
        "GET CONVERSATION GROUP @group FROM dbo.queue",
        "SELECT 'INSERT INTO t VALUES (1)' AS sql, '-- DROP TABLE t' AS comment",
        "-- UPDATE t SET a = 1\nSELECT 1 /* DELETE FROM t */",
        "done: SELECT 1; GOTO done",
        "SELECT $(column) FROM dbo.t",
    ]

    @Test("Batches that only read pass, temporary tables and table variables included: catches a plain read refused", arguments: reads)
    func readsPass(_ sql: String) {
        #expect(SQLServerStatementSafety.refusal(forBatch: sql) == nil)
        #expect(!SyntaxTesting.dialect.changesData(sql))
    }

    /// Batches that may change something, and words the refusal must name.
    static let writes: [(sql: String, names: String)] = [
        ("UPDATE dbo.orders SET total = 0", "UPDATE"),
        ("SELECT 1; DELETE FROM orders WHERE id = 1", "DELETE"),
        ("INSERT INTO dbo.orders (id) VALUES (1)", "INSERT"),
        ("INSERT dbo.orders SELECT * FROM #recent", "INSERT"),
        ("MERGE dbo.orders AS t USING #s AS s ON t.id = s.id WHEN MATCHED THEN DELETE;", "MERGE"),
        ("TRUNCATE TABLE dbo.orders", "TRUNCATE TABLE"),
        ("SELECT * INTO dbo.archive FROM dbo.orders", "SELECT … INTO"),
        ("UPDATE o SET total = 0 FROM dbo.orders AS o JOIN #recent r ON r.id = o.id", "UPDATE"),
        ("DELETE r FROM dbo.orders r", "DELETE"),
        ("UPDATE #recent SET total = 0 OUTPUT inserted.* INTO dbo.audit", "OUTPUT … INTO"),
        ("DELETE FROM @rows OUTPUT deleted.id INTO dbo.removed (id)", "OUTPUT … INTO"),
        ("WITH c AS (SELECT * FROM dbo.orders) DELETE FROM c", "DELETE"),
        ("IF 1 = 1 BEGIN SELECT 1; UPDATE t SET a = 1; END", "UPDATE"),
        ("BEGIN TRY DROP TABLE dbo.t END TRY BEGIN CATCH END CATCH", "DROP TABLE"),
        ("WHILE 1 = 1 DELETE TOP (100) FROM dbo.log", "DELETE"),
        ("CREATE TABLE dbo.t (a int)", "CREATE TABLE"),
        ("CREATE UNIQUE NONCLUSTERED INDEX ix ON dbo.t (a)", "CREATE UNIQUE NONCLUSTERED INDEX"),
        ("CREATE OR ALTER PROCEDURE dbo.p AS SELECT 1", "CREATE OR ALTER PROCEDURE"),
        ("CREATE PROCEDURE #p AS SELECT 1", "CREATE PROCEDURE"),
        ("ALTER TABLE dbo.t ADD b int", "ALTER TABLE"),
        ("ALTER DATABASE shop SET SINGLE_USER", "ALTER DATABASE"),
        ("DROP TABLE #a, dbo.b", "DROP TABLE"),
        ("DROP INDEX ix ON dbo.t", "DROP INDEX"),
        ("GRANT SELECT ON dbo.t TO pug", "GRANT"),
        ("DENY SELECT ON dbo.t TO pug", "DENY"),
        ("REVOKE SELECT ON dbo.t FROM pug", "REVOKE"),
        ("BACKUP DATABASE shop TO DISK = 'x.bak'", "BACKUP DATABASE"),
        ("BACKUP LOG shop TO DISK = 'x.trn'", "BACKUP LOG"),
        ("RESTORE DATABASE shop FROM DISK = 'x.bak'", "RESTORE DATABASE"),
        ("KILL 52", "KILL"),
        ("SHUTDOWN WITH NOWAIT", "SHUTDOWN"),
        ("CHECKPOINT", "CHECKPOINT"),
        ("RECONFIGURE", "RECONFIGURE"),
        ("UPDATE STATISTICS dbo.orders", "UPDATE STATISTICS"),
        ("BULK INSERT dbo.t FROM 'x.csv'", "BULK INSERT"),
        ("ENABLE TRIGGER tr ON dbo.t", "ENABLE TRIGGER"),
        ("DISABLE TRIGGER ALL ON DATABASE", "DISABLE TRIGGER"),
        ("SELECT NEXT VALUE FOR dbo.seq", "NEXT VALUE FOR"),
        ("DECLARE @n bigint = NEXT VALUE FOR dbo.seq", "NEXT VALUE FOR"),
        ("EXEC dbo.archive_orders", "dbo.archive_orders"),
        ("EXEC sp_rename 'dbo.t', 't2'", "sp_rename"),
        ("EXEC xp_cmdshell 'dir'", "xp_cmdshell"),
        ("EXEC sales.sp_help", "sales.sp_help"),
        ("archive_orders 30", "archive_orders"),
        ("EXEC (@sql)", "built while the batch runs"),
        ("EXEC @procedure", "built while the batch runs"),
        ("EXEC sp_executesql @sql", "built while the batch runs"),
        ("EXEC ('SELECT 1; ' + @rest)", "built while the batch runs"),
        ("EXEC sp_executesql N'UPDATE t SET a = 1'", "UPDATE"),
        ("EXEC ('DELETE FROM t')", "DELETE"),
        ("INSERT INTO #t EXEC dbo.report", "dbo.report"),
        ("EXEC sp_spaceused 'dbo.t', 'true'", "@updateusage"),
        ("EXEC sp_spaceused @objname = 'dbo.t', @updateusage = N'TRUE'", "@updateusage"),
        ("EXEC sp_configure 'max server memory (MB)', 4096", "sp_configure with a value"),
        ("EXEC sp_statistics 'orders', @accuracy = 'E'", "@accuracy"),
        ("DBCC SHRINKFILE (shop_log, 1)", "DBCC SHRINKFILE"),
        ("DBCC CHECKDB (shop, REPAIR_ALLOW_DATA_LOSS)", "REPAIR"),
        ("DBCC CHECKIDENT ('dbo.t', RESEED, 0)", "NORESEED"),
        ("DBCC FREEPROCCACHE", "DBCC FREEPROCCACHE"),
        ("DBCC SQLPERF('sys.dm_os_wait_stats', CLEAR)", "DBCC SQLPERF"),
        ("WAITFOR (RECEIVE TOP (1) * FROM dbo.queue), TIMEOUT 1000", "RECEIVE"),
        ("SEND ON CONVERSATION @h MESSAGE TYPE m (@body)", "SEND"),
        ("END CONVERSATION @h", "END CONVERSATION"),
        ("BEGIN DIALOG CONVERSATION @h FROM SERVICE a TO SERVICE 'b'", "BEGIN DIALOG CONVERSATION"),
        ("WRITETEXT t.c @ptr 'x'", "WRITETEXT"),
        ("SELECT 1\nGO\nDELETE FROM t", "DELETE"),
        ("FROBNICATE t", "FROBNICATE"),
    ]

    @Test("Batches that may change something are refused with a sentence that names the statement: catches a write let through on a read-only connection", arguments: writes)
    func writesRefused(_ example: (sql: String, names: String)) throws {
        let refusal = try #require(SQLServerStatementSafety.check(script: example.sql))
        #expect(refusal.message.hasPrefix("This connection is read-only, so it can’t run "))
        #expect(refusal.message.contains(example.names))
        #expect(SyntaxTesting.dialect.readOnlyRefusal(example.sql) == refusal.message && SyntaxTesting.dialect.changesData(example.sql))
    }

    /// PuggleDB’s own reads, written as its admin layers send them on a read-only connection.
    static let ownReads: [String] = [
        "EXEC sys.xp_readerrorlog 0, 1, N'error', NULL, NULL, NULL, N'desc'",
        "EXEC master..xp_readerrorlog 0, 1",
        "EXEC sys.sp_readerrorlog 0, 1, N'Login'",
        "EXEC sys.xp_enumerrorlogs 2",
        "EXEC sys.sp_enumerrorlogs",
        "SELECT DATEDIFF(second, SYSUTCDATETIME(), SYSDATETIME()) AS utc_offset_seconds;\nEXEC sys.xp_enumerrorlogs 1;",
        "DECLARE @folder nvarchar(4000);\nEXEC master.dbo.xp_instance_regread N'HKEY_LOCAL_MACHINE', N'Software\\Microsoft\\MSSQLServer\\MSSQLServer', N'BackupDirectory', @folder OUTPUT;\nSELECT @folder AS backup_path;",
        "EXEC master.sys.xp_instance_regread N'HKEY_LOCAL_MACHINE', N'Software\\Microsoft\\MSSQLServer\\MSSQLServer', N'AuditLevel'",
        "EXEC sys.sp_testlinkedserver N'archive'",
        "EXEC msdb.dbo.sp_help_job @job_name = N'nightly'",
        "EXEC msdb.dbo.sp_help_jobactivity",
        "EXEC msdb.dbo.sp_help_jobstep @job_name = N'nightly'",
        "EXEC msdb.dbo.sp_help_jobschedule @job_name = N'nightly'",
        "EXEC msdb.dbo.sp_help_jobsteplog @job_name = N'nightly'",
        "EXEC msdb.dbo.sp_help_jobhistory @job_name = N'nightly'",
        "EXEC msdb..sp_help_schedule",
        "EXEC msdb.dbo.sp_help_alert",
        "EXEC msdb.dbo.sp_help_operator",
        "EXEC msdb.dbo.sp_help_proxy",
        "EXEC master.sys.xp_dirtree N'/var/opt/mssql/backup', 1, 1;",
        "EXEC master.dbo.xp_fixeddrives",
        "EXEC master.dbo.xp_fileexist N'/var/opt/mssql/backup/shop.bak';",
        "RESTORE HEADERONLY FROM DISK = N'shop.bak'",
        "RESTORE FILELISTONLY FROM DISK = N'shop.bak' WITH FILE = 1",
        "RESTORE LABELONLY FROM DISK = N'shop.bak'",
        "RESTORE VERIFYONLY FROM DISK = N'shop.bak' WITH CHECKSUM",
        "DBCC SHOW_STATISTICS (N'dbo.orders', N'ix_orders') WITH HISTOGRAM",
        "DBCC SQLPERF(LOGSPACE)",
        "DBCC OPENTRAN (N'shop') WITH TABLERESULTS",
        "DBCC INPUTBUFFER(52)",
        "DBCC CHECKDB (N'shop') WITH NO_INFOMSGS, ALL_ERRORMSGS",
        "DBCC CHECKPRIMARYFILE (N'/var/opt/mssql/data/old.mdf', 3) WITH NO_INFOMSGS",
        "EXEC sys.sp_configure",
        "EXEC sys.sp_configure N'max server memory (MB)'",
    ]

    @Test("PuggleDB’s own reads pass on a read-only connection: error logs, registry settings, folders and files, linked servers, SQL Server Agent, backup headers and looking DBCC commands: catches the admin views refused on a read-only connection", arguments: ownReads)
    func ownReadsPass(_ sql: String) {
        #expect(SQLServerStatementSafety.refusal(forBatch: sql) == nil)
    }

    /// The writing forms of the same areas, and words the refusal must name.
    static let ownWrites: [(sql: String, names: String)] = [
        ("EXEC sys.sp_configure N'show advanced options', 1;", "sp_configure with a value"),
        ("EXEC sys.sp_configure @configname = N'max degree of parallelism', @configvalue = 4", "sp_configure with a value"),
        ("RECONFIGURE WITH OVERRIDE", "RECONFIGURE"),
        ("EXEC master.sys.xp_instance_regwrite N'HKEY_LOCAL_MACHINE', N'Software\\Microsoft\\MSSQLServer\\MSSQLServer', N'LoginMode', REG_DWORD, 2",
         "xp_instance_regwrite"),
        ("EXEC sys.sp_set_firewall_rule @name = N'office', @start_ip_address = '10.0.0.1', @end_ip_address = '10.0.0.9'", "sp_set_firewall_rule"),
        ("EXEC sys.sp_cycle_errorlog", "sp_cycle_errorlog"),
        ("EXEC msdb.dbo.sp_cycle_agent_errorlog", "sp_cycle_agent_errorlog"),
        ("EXEC msdb.dbo.sp_start_job @job_name = N'nightly'", "sp_start_job"),
        ("EXEC msdb..sp_update_job @job_name = N'nightly', @enabled = 0", "msdb..sp_update_job"),
        ("EXEC master..xp_cmdshell N'dir'", "master..xp_cmdshell"),
        ("KILL 57", "KILL"),
        ("BACKUP DATABASE shop TO DISK = N'shop.bak' WITH COPY_ONLY", "BACKUP DATABASE"),
        ("RESTORE DATABASE shop FROM DISK = N'shop.bak' WITH REPLACE", "RESTORE DATABASE"),
        ("RESTORE LOG shop FROM DISK = N'shop.trn' WITH NORECOVERY", "RESTORE LOG"),
        ("DBCC CHECKDB (N'shop', REPAIR_REBUILD)", "REPAIR"),
        ("DBCC CHECKTABLE (N'dbo.orders', REPAIR_ALLOW_DATA_LOSS)", "REPAIR"),
        ("DBCC SHRINKFILE (N'shop_log', 1)", "DBCC SHRINKFILE"),
        ("DBCC SQLPERF(N'sys.dm_os_wait_stats', CLEAR)", "DBCC SQLPERF"),
    ]

    @Test("The writing forms of those areas stay refused: settings changed, the registry written, logs cycled, jobs started, sessions killed, backups, restores and repairs: catches a write let through beside the reads", arguments: ownWrites)
    func ownWritesRefused(_ example: (sql: String, names: String)) throws {
        let refusal = try #require(SQLServerStatementSafety.refusal(forBatch: example.sql))
        #expect(refusal.contains(example.names))
    }

    @Test("A refusal points at the statement it refuses: catches the whole batch highlighted for one UPDATE")
    func refusalRange() throws {
        let sql = "SELECT 1;\nUPDATE t SET a = 1;\nSELECT 2;"
        let refusal = try #require(SQLServerStatementSafety.check(batch: sql))
        #expect((sql as NSString).substring(with: refusal.range) == "UPDATE t SET a = 1;")
        #expect(SQLServerStatementSafety.refusal(forBatch: sql) == "This connection is read-only, so it can’t run UPDATE.")
    }

    @Test("A batch is checked as the server reads it, where GO is just a name, and a script batch by batch: catches GO used to hide a write")
    func batchesAreBatches() {
        // The server takes this GO for SELECT 1’s column name.
        #expect(SQLServerStatementSafety.check(batch: "SELECT 1\nGO\nSELECT 2") == nil)
        #expect(SQLServerStatementSafety.check(batch: "SELECT 1\nGO\nDELETE FROM t")?.message.contains("DELETE") == true)
        #expect(SQLServerStatementSafety.check(script: "SELECT 1\nGO\nsp_who\nGO\ndbo.archive") != nil)
        #expect(SQLServerStatementSafety.check(script: "SELECT 1\nGO\nsp_who") == nil)
    }

    @Test("A procedure called by name passes only when it’s a reading one, and sp_executesql only with a reading statement: catches a remote call that writes")
    func procedureCalls() {
        #expect(SQLServerStatementSafety.refusal(forProcedure: "sp_who", parameters: []) == nil)
        #expect(SQLServerStatementSafety.refusal(forProcedure: "msdb..sp_help_schedule", parameters: []) == nil)
        #expect(SQLServerStatementSafety.refusal(forProcedure: "master.dbo.xp_instance_regread", parameters: []) == nil)
        #expect(SQLServerStatementSafety.refusal(forProcedure: "master.sys.xp_instance_regwrite", parameters: []) != nil)
        #expect(SQLServerStatementSafety.refusal(forProcedure: "[sys].[sp_help]", parameters: [SQLServerParameter(name: "@objname", typeName: "nvarchar(776)", value: "dbo.t")]) == nil)
        #expect(SQLServerStatementSafety.refusal(forProcedure: "dbo.archive", parameters: [])?.contains("dbo.archive") == true)
        #expect(SQLServerStatementSafety.refusal(forProcedure: "sp_executesql",
                                                 parameters: [SQLServerParameter(name: "@stmt", typeName: "nvarchar(max)", value: "SELECT 1")]) == nil)
        #expect(SQLServerStatementSafety.refusal(forProcedure: "sp_executesql",
                                                 parameters: [SQLServerParameter(name: "", typeName: "nvarchar(max)", value: "DROP TABLE t")])?.contains("DROP TABLE") == true)
        #expect(SQLServerStatementSafety.refusal(forProcedure: "sp_spaceused",
                                                 parameters: [SQLServerParameter(name: "", typeName: "nvarchar(776)", value: "t"),
                                                              SQLServerParameter(name: "", typeName: "varchar(5)", value: "true")]) != nil)
    }

    @Test("A procedure called by name with a dot inside its brackets is named as an EXEC of it names it: catches [shop.v2] split at its dot into two parts")
    func bracketedDotsInProcedureNames() {
        for name in ["[shop.v2].[sp_load]", "[my.db].[shop.v2].sp_load", "\"shop.v2\".[sp.load]", "[a]]b.c].sp_load"] {
            let called = SQLServerStatementSafety.refusal(forProcedure: name, parameters: [])
            let executed = SQLServerStatementSafety.check(batch: "EXEC " + name)?.message
            #expect(called != nil && called == executed, "\(name): \(called ?? "allowed") / \(executed ?? "allowed")")
        }
        #expect(SQLServerStatementSafety.refusal(forProcedure: "[shop.v2].[sp_load]", parameters: [])?.contains("shop.v2.sp_load") == true)
        // A reading procedure in a database whose name has a dot still runs.
        #expect(SQLServerStatementSafety.refusal(forProcedure: "[my.db].[sys].[sp_help]", parameters: []) == nil)
    }

    @Test("The allowlist leaves out procedures that write, even ones that look like they only show something: catches sp_monitor’s update of its own table let through")
    func allowlist() {
        let list = SQLServerStatementSafety.readOnlyProcedures
        #expect(!list.contains("sp_monitor") && !list.contains("sp_executesql") && !list.contains("sp_updatestats") && !list.contains("sp_recompile"))
        #expect(list.allSatisfy { $0 == $0.lowercased() && ($0.hasPrefix("sp_") || $0.hasPrefix("xp_")) })
    }

    @Test("SQL in EXEC strings is followed only so deep, then refused: catches a check that never ends")
    func nesting() {
        var sql = "SELECT 1"
        for _ in 0..<6 { sql = "EXEC ('" + sql.replacingOccurrences(of: "'", with: "''") + "')" }
        #expect(SQLServerStatementSafety.refusal(forBatch: sql)?.contains("nested") == true)
    }

    @Test("A large batch that only reads is checked quickly: catches a check slow enough to hold up every query on a read-only connection")
    func speed() {
        let row = "SELECT o.id, o.total, c.name FROM dbo.orders AS o JOIN dbo.customers AS c ON c.id = o.customer_id WHERE o.total > 10 AND c.name LIKE N'%pug%';\n"
        let batch = String(repeating: row, count: 8_000)
        let values = "INSERT INTO #t VALUES " + Array(repeating: "(1, N'x', 2.5)", count: 20_000).joined(separator: ", ")
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            #expect(SQLServerStatementSafety.refusal(forBatch: batch) == nil)
            #expect(SQLServerStatementSafety.refusal(forBatch: values) == nil)
        }
        #expect(elapsed < .seconds(10))
    }

    // MARK: Joined marks

    @Test("A string or a name is read whole whatever its marks are joined to: catches a DROP after a string EXEC runs, or a table whose name seems to start with #, let through on a read-only connection")
    func joinedMarks() {
        let (accent, sign) = (SQLServerJoinedMarks.accent, SQLServerJoinedMarks.sign)
        for quote in ["''", "''" + accent] {
            #expect(SQLServerStatementSafety.refusal(forBatch: "EXEC('SELECT ''x" + sign + quote + "; DROP TABLE t --')") != nil)
        }
        #expect(SQLServerStatementSafety.refusal(forBatch: "EXEC sp_executesql N'SELECT ''x" + sign + "''; DROP TABLE t --'") != nil)
        #expect(SQLServerStatementSafety.refusal(forBatch: "INSERT INTO [" + accent + "#t] (a) VALUES (1)") != nil)
        #expect(SQLServerStatementSafety.refusal(forBatch: "EXEC('SELECT ''x" + sign + "''')") == nil)
        #expect(SQLServerStatementSafety.refusal(forBatch: "INSERT INTO [#t" + accent + "] (a) VALUES (1)") == nil)
    }
}
