import Foundation
import Testing
@testable import PuggleDBKit

/// The syntax layer checked against real SQL Servers: the lines servers report, how they read GO and statements without
/// semicolons, that formatted text, templates and snippets compile, that the signatures and catalog views PuggleDB
/// offers exist, that the read-only allowlist’s procedures don’t write, and that literals read back exactly.
@Suite("Live: SQL Server syntax", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct LiveSQLServerSyntaxTests {
    // MARK: Lines and batches

    @Test("A server’s error line maps back to the script’s, through GO, script command lines and included files: catches errors placed lines off")
    func errorLines() async throws {
        try await SQLServerLive.withScratchDatabase("syntax_lines") { session, database in
            let connection = try await session.openConnection(to: database)
            let text = "SELECT 1;\nGO\n-- the second batch\n:setvar missing does_not_exist\nSELECT 2;\nSELECT * FROM dbo.$(missing);\r\nGO\nPRINT 'x';\n:r extra.sql"
            let options = SQLServerScriptOptions { _ in "SELECT 3;\n\nSELECT * FROM dbo.also_missing;" }
            let script = try SQLServerScript(text, options: options)
            #expect(script.batches.count == 3)
            let second = try await SyntaxTesting.errors(running: script.batches[1].text, on: connection)
            let line = try #require(second.first?.line)
            #expect(second.first?.number == 208 && script.batches[1].scriptLine(ofLine: line) == 6)
            let third = try await SyntaxTesting.errors(running: script.batches[2].text, on: connection)
            let included = try #require(third.first?.line)
            #expect(script.batches[2].origin(ofLine: included) == SQLServerLineOrigin(file: "extra.sql", line: 3, scriptLine: 9))
            // A lone carriage return: whatever the server counts, the line it names maps to one the batch has.
            let lone = try SQLServerScript("SELECT 1;\rSELECT * FROM dbo.nope;")
            let loneErrors = try await SyntaxTesting.errors(running: lone.batches[0].text, on: connection)
            #expect(loneErrors.first?.line.flatMap { lone.batches[0].origin(ofLine: $0) } != nil)
            await connection.close()
        }
    }

    @Test("A GO inside a batch is a column’s name to the server, as the read-only check assumes: catches GO in a batch taken for a separator")
    func goInsideABatch() async throws {
        let session = try await SQLServerLive.session(database: "master")
        let result = try await session.query("SELECT 1\nGO", in: "master")
        #expect(result.columns.map(\.name) == ["GO"])
        await session.disconnect()
    }

    /// Batches whose statements, split without semicolons, must each run on their own. (The statement before a WITH
    /// keeps its semicolon: the server refuses a common table expression after one without, error 319.)
    static let splitScripts: [String] = [
        """
        CREATE TABLE dbo.t (id int NOT NULL PRIMARY KEY, a int NULL, note nvarchar(50) NULL)
        INSERT INTO dbo.t (id, a) VALUES (1, 10), (2, 20)
        INSERT INTO dbo.t (id, a) SELECT 3, 30
        UPDATE dbo.t SET a = a + 1 WHERE id = 1
        SELECT * FROM dbo.t WHERE a > 10 ORDER BY id OFFSET 0 ROWS FETCH NEXT 5 ROWS ONLY;
        WITH c AS (SELECT id, a FROM dbo.t) SELECT COUNT(*) FROM c
        MERGE INTO dbo.t AS tgt USING (SELECT 4 AS id, 40 AS a) AS src ON tgt.id = src.id WHEN MATCHED THEN UPDATE SET tgt.a = src.a WHEN NOT MATCHED THEN INSERT (id, a) VALUES (src.id, src.a);
        IF EXISTS (SELECT 1 FROM dbo.t WHERE id = 4) UPDATE dbo.t SET note = N'four' WHERE id = 4 ELSE PRINT 'none'
        WHILE (SELECT COUNT(*) FROM dbo.t) < 6 INSERT INTO dbo.t (id) SELECT MAX(id) + 1 FROM dbo.t
        BEGIN TRY SELECT 1 / 0 END TRY BEGIN CATCH PRINT ERROR_MESSAGE() END CATCH
        BEGIN TRAN
        DELETE FROM dbo.t WHERE id = 6
        COMMIT
        SET NOCOUNT ON
        SELECT id INTO #copy FROM dbo.t
        DROP TABLE #copy
        ALTER TABLE dbo.t ADD flag bit NULL
        CREATE INDEX ix_t_a ON dbo.t (a) INCLUDE (note)
        EXEC sp_help 'dbo.t'
        RAISERROR('done', 0, 1) WITH NOWAIT
        WAITFOR DELAY '00:00:00.010'
        UPDATE STATISTICS dbo.t
        SELECT CASE WHEN a > 15 THEN 'big' ELSE 'small' END AS size FROM dbo.t
        """,
    ]

    @Test("Statements split from a batch without semicolons each run on their own and leave what the whole batch leaves: catches a statement cut in two")
    func splitStatementsRun() async throws {
        for script in Self.splitScripts {
            var finals: [String] = []
            for whole in [false, true] {
                try await SQLServerLive.withScratchDatabase("syntax_split") { session, database in
                    let connection = try await session.openConnection(to: database)
                    let pieces = whole ? [script] : SyntaxTesting.dialect.statements(in: script).map(\.text)
                    #expect(whole || pieces.count == 23)
                    for piece in pieces {
                        let errors = try await SyntaxTesting.errors(running: piece, on: connection, ignoring: [8134])
                        #expect(errors.isEmpty, "\(piece) failed: \(errors.map(\.message))")
                    }
                    let state = try await connection.query("SELECT COUNT(*), SUM(a), MAX(note) FROM dbo.t")
                    finals.append(state.rows.first.map { $0.map { $0 ?? "NULL" }.joined(separator: ",") } ?? "")
                    await connection.close()
                }
            }
            #expect(finals.count == 2 && finals[0] == finals[1])
        }
    }

    // MARK: Compiling

    @Test("Formatted statements, templates and snippets compile on the server as they are: catches a layout or a template the server can’t parse")
    func compiles() async throws {
        let probe = try await SQLServerLive.session(database: "master")
        let info = probe.server
        await probe.disconnect()
        try await SQLServerLive.withScratchDatabase("syntax_parse") { session, database in
            var texts: [(String, String)] = []
            // The layouts use variables they don’t declare, and the parser refuses those even with PARSEONLY on (error
            // 137), so they’re declared first; a CREATE of a module or table must start its batch, and declares none.
            for (sql, _) in SQLServerFormatterTests.layouts {
                let formatted = SyntaxTesting.dialect.format(sql)
                texts.append(("formatted", formatted.hasPrefix("CREATE") ? formatted : "DECLARE @x int, @y int, @i int;\n" + formatted))
            }
            // USE takes effect while the batch is parsed, so a template’s database is one that exists.
            for template in SQLServerTemplates.builtIn where template.isAvailable(on: info) {
                texts.append((template.id, SQLServerTemplates.replacingParameters(in: template.text, values: ["database_name": database])))
            }
            for snippet in SQLServerSnippets.builtIn { texts.append((snippet.id, snippet.expanded().text)) }
            let connection = try await session.openConnection(to: database)
            for (name, text) in texts {
                for batch in try SQLServerScript(text).batches {
                    _ = try await SyntaxTesting.errors(running: "SET PARSEONLY ON", on: connection)
                    let errors = try await SyntaxTesting.errors(running: batch.text, on: connection)
                    _ = try await SyntaxTesting.errors(running: "SET PARSEONLY OFF", on: connection)
                    #expect(errors.isEmpty, "\(name) doesn’t parse: \(errors.map(\.message))")
                }
            }
            await connection.close()
        }
    }

    // MARK: What PuggleDB offers

    @Test("The system procedures’ parameters PuggleDB shows are the server’s, in its order: catches a parameter name Parameter Info gets wrong")
    func procedureParameters() async throws {
        let session = try await SQLServerLive.session(database: "master")
        for signature in SQLServerSignatures.systemProcedures {
            let database = TSQLVocabulary.msdbProcedures.contains(signature.name) ? "msdb" : "master"
            let result = try await session.query("""
                SELECT p.name FROM sys.all_parameters AS p JOIN sys.all_objects AS o ON o.object_id = p.object_id
                WHERE o.name = N'\(signature.name)' AND p.parameter_id > 0 ORDER BY p.parameter_id
                """, in: database)
            let serverNames = result.rows.compactMap { $0.first ?? nil }.map { $0.lowercased() }
            guard !serverNames.isEmpty else { continue }
            let named = signature.parameters.map(\.name).filter { $0.hasPrefix("@") }.map { $0.lowercased() }
            #expect(Array(serverNames.prefix(named.count)) == named, "\(signature.name): the server has \(serverNames)")
        }
        await session.disconnect()
    }

    @Test("Every catalog view and function offered after sys. exists on the server: catches a view name completions make up")
    func systemViewsExist() async throws {
        let session = try await SQLServerLive.session(database: "master")
        let result = try await session.query("SELECT LOWER(name) FROM sys.all_objects WHERE schema_id = SCHEMA_ID(N'sys')", in: "master")
        let names = Set(result.rows.compactMap { $0.first ?? nil })
        let missing = TSQLVocabulary.systemViews.map(\.name).filter { !names.contains($0) }
        #expect(missing.isEmpty, "Not on this server: \(missing)")
        await session.disconnect()
    }

    @Test("The procedures a read-only connection may run don’t change tables in their definitions: catches a reading procedure that writes")
    func allowlistDoesNotWrite() async throws {
        let session = try await SQLServerLive.session(database: "master")
        for name in SQLServerStatementSafety.readOnlyProcedures.sorted() {
            let database = name.hasPrefix("sp_help_") ? "msdb" : "master"
            let qualified = (database == "msdb" ? "dbo." : "sys.") + name
            let result = try await session.query("SELECT OBJECT_DEFINITION(OBJECT_ID(N'\(qualified)'))", in: database)
            guard let definition = result.rows.first?.first ?? nil else { continue }
            let list = TSQLTokenList(TSQLSource(definition, clientCommands: false))
            let statements = TSQLStatementParser(list: list).statements().flatMap { $0.statements.flatMap(\.simpleStatements) }
            for statement in statements where ["insert", "update", "delete", "merge", "truncate"].contains(statement.keyword) {
                guard !list.isWord(statement.positions.lowerBound + 1, "statistics") else {
                    Issue.record("\(name) updates statistics: \(list.text(statement.positions))")
                    continue
                }
                // The table written: after the keyword, TOP, INTO or FROM.
                var position = statement.positions.lowerBound + 1
                while ["top", "into", "from", "table"].contains(list.word(position) ?? "") || list.isMark(position, "(") || list.token(position)?.kind == .number
                    || list.isMark(position, ")") {
                    position += 1
                }
                let target = list.token(position).map { list.source.name($0) ?? list.source.text(of: $0) } ?? ""
                #expect(target.hasPrefix("#") || target.hasPrefix("@"), "\(name) writes \(target): \(list.text(statement.positions))")
            }
        }
        await session.disconnect()
    }

    // MARK: Literals

    @Test("String and typed literals read back exactly, whatever the session’s date format: catches a backslash before a line break lost, or March read as January")
    func literals() async throws {
        let session = try await SQLServerLive.session(database: "master")
        let connection = try await session.openConnection(to: "master")
        let long = String(repeating: "x", count: 3_000) + "\\\n" + String(repeating: "y", count: 3_000)
        for text in ["it's", "C:\\dir\\\nnext", "a\\\r\nb", "tab\there", "😀 é", long] {
            // The editor’s literals, and those of exports, filters, the catalog and the server tools.
            for literal in [SyntaxTesting.dialect.stringLiteral(text), SQLServerQueryText.unicodeLiteral(text), AdminDataSQL.literal(text)] {
                let result = try await connection.query("SELECT " + literal)
                #expect(result.rows.first?.first == text, "\(text.prefix(40).debugDescription) came back as \(String(describing: result.rows.first?.first).prefix(80))")
            }
        }
        let ascii = try await connection.query("SELECT " + SQLServerQueryText.asciiLiteral("C:\\dir\\\r\nnext"))
        #expect(ascii.rows.first?.first == "C:\\dir\\\r\nnext")
        // A procedure’s argument, which can’t be an expression, goes through a variable.
        _ = try await connection.execute("CREATE PROCEDURE #echo @text nvarchar(max) AS SELECT @text;")
        let echoed = try await connection.query(AdminDataSQL.exec("#echo", [("text", .text("C:\\dir\\\nnext"))]))
        #expect(echoed.rows.first?.first == "C:\\dir\\\nnext")
        _ = try await connection.execute("SET DATEFORMAT dmy")
        let datetime = SyntaxTesting.dialect.typedLiteral("2024-03-01 10:00:00.123", type: RelationalColumnType(name: "datetime", category: .timestamp))
        let dateOnly = SyntaxTesting.dialect.typedLiteral("2024-03-01", type: RelationalColumnType(name: "datetime", category: .timestamp))
        let months = try await connection.query("SELECT MONTH(\(datetime)), MONTH(\(dateOnly))")
        #expect(months.rows.first == ["3", "3"])
        await connection.close()
        await session.disconnect()
    }

    @Test("What PuggleDB sends where T-SQL takes only a constant or a variable parses with a variable in its place, and the text arrives whole: catches a BACKUP, RESTORE, DBCC, EXECUTE AS or schema collection the server refuses for its variable, or a comment or module saved without its backslash")
    func constantPlaces() async throws {
        let text = "C:\\dir\\\nnext"
        try await SQLServerLive.withScratchDatabase("syntax_constants") { session, database in
            let folder = session.server.hostPlatform.lowercased() == "windows" ? "C:\\data\\" : "/var/opt/mssql/data/"
            let backup = SQLServerBackupOptions(database: database, destinations: [SQLServerBackupDevice(kind: .disk, path: folder + text + ".bak")], verify: true,
                                                media: .newMediaSet(name: text, description: text), name: text, description: text)
            let set = AdminDataTest.set(.full, "full", first: 100, last: 200, finished: "2026-11-28T02:00:00", database: database, devices: [folder + text + ".bak"])
            let plan = SQLServerRestorePlanner.plan([set], to: .latest, tailLog: nil, timeZone: AdminDataTest.newYork, locale: AdminDataTest.posix)
            let restore = try SQLServerRestore.script(plan, options: SQLServerRestoreOptions(targetDatabase: database + "_copy", recovery: .standby,
                                                                                            standbyFile: folder + text + ".dat",
                                                                                            fileMoves: [.init(logicalName: text, path: folder + text + ".mdf")]),
                                                      server: session.server, clock: AdminDataTest.newYorkClock)
            let collection = "<xsd:schema xmlns:xsd=\"http://www.w3.org/2001/XMLSchema\"><!-- \(text) --></xsd:schema>"
            var batches: [(String, String)] = [
                ("BACKUP", SQLServerBackup.backupSQL(backup)),
                ("RESTORE VERIFYONLY", try #require(SQLServerBackup.verifySQL(backup))),
                ("DBCC CHECKDB", SQLServerHealthStatements.checkStatement(database: text, options: SQLServerIntegrityCheckOptions())),
                ("DBCC SHRINKDATABASE", SQLServerDatabaseTasks.shrinkDatabaseSQL(text, freePercent: 10)),
                ("DBCC SHRINKFILE", SQLServerDatabaseTasks.shrinkFileSQL(text, action: .releaseUnusedSpace)),
                ("DBCC CHECKPRIMARYFILE", SQLServerDatabaseTasks.primaryFileSQL(folder + text + ".mdf", part: 3)),
                ("DBCC SHOW_STATISTICS", SQLServerStatistics.showStatistics("HISTOGRAM", statistic: "ix", on: RelationalObjectRef(database: database, schema: "dbo", name: text))),
                ("EXECUTE AS", try #require(SQLServerPermissionStatements.effectivePermissionsBatch(on: .server, for: .login(text)))),
                ("CREATE XML SCHEMA COLLECTION", TSQLVariables.declaring { "CREATE XML SCHEMA COLLECTION [dbo].[c] AS \($0.text(collection));" }),
                ("xp_dirtree", TSQLVariables.declaring { "EXEC master.sys.xp_dirtree \($0.text(folder + text)), 1, 1;" }),
                ("sp_rename", SQLServerDDLStatements.rename(RelationalObjectRef(database: database, schema: "dbo", name: text), to: "t")[0]),
            ]
            batches += restore.batches.map { ("RESTORE", $0.sql) }
            let connection = try await session.openConnection(to: database)
            for (name, batch) in batches {
                _ = try await SyntaxTesting.errors(running: "SET PARSEONLY ON", on: connection)
                let errors = try await SyntaxTesting.errors(running: batch, on: connection)
                _ = try await SyntaxTesting.errors(running: "SET PARSEONLY OFF", on: connection)
                #expect(errors.isEmpty, "\(name) doesn’t parse: \(errors.map(\.message))")
            }
            // Run for real: a comment set through a variable, and a module made through sp_executesql, keep their text whole.
            _ = try await connection.execute("CREATE TABLE [dbo].[t] (id int);")
            _ = try await connection.execute(SQLServerScriptStatements.setProperty("MS_Description", value: text, levels: .object(schema: "dbo", type: "TABLE", name: "t")))
            let comment = try await connection.query("""
                SELECT CONVERT(nvarchar(4000), value) FROM sys.fn_listextendedproperty(N'MS_Description', N'SCHEMA', N'dbo', N'TABLE', N't', NULL, NULL);
                """)
            #expect(comment.rows.first?.first == text)
            let module = "CREATE PROCEDURE [dbo].[p] AS\n-- Reads C:\\import\\\nSELECT 1;"
            _ = try await connection.execute(SQLServerModuleScript.executed(module, unless: "OBJECT_ID(N'[dbo].[p]') IS NULL"))
            let definition = try await connection.query("SELECT OBJECT_DEFINITION(OBJECT_ID(N'[dbo].[p]'));")
            #expect(definition.rows.first?.first == module)
            await connection.close()
        }
    }
}
