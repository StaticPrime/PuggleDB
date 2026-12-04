import Foundation
import Testing
@testable import PuggleDBKit

/// Text where T-SQL takes a constant or a variable but no expression (a procedure’s arguments, BACKUP’s and RESTORE’s
/// devices and options, DBCC’s arguments, EXECUTE AS, a schema collection’s text): text a literal would have to split
/// goes in a variable declared first. Where T-SQL takes only quoted text (passwords, file paths in DDL, an event
/// session’s values), it’s refused with a sentence before anything runs.
@Suite("SQL Server text where only a constant may stand", .timeLimit(.minutes(1)))
struct SQLServerConstantPlacesTests {
    /// A path one literal can’t hold: a backslash right before a line break.
    private static let path = "/var/opt/mssql/backup/shop\\\n.bak"
    /// A name one literal can’t hold.
    private static let name = "old\\\nname"
    /// The sentence’s start for text with a backslash at a line’s end.
    private static let lineEnd = "can’t end a line with a backslash: SQL Server takes "

    /// The `@textN` variables a batch declares, with their values as the server reads them.
    private static func declared(_ batch: String) -> [String: String] {
        TSQLStringReading.declared(in: batch)
    }

    // MARK: Variables

    @Test("Text one literal can’t hold goes in a variable of the type its literal would have had, numbered on from the batch’s and apart from the names it declares: catches a variable declared twice in a batch, or an nvarchar(max) a sql_variant parameter refuses")
    func variables() {
        var variables = TSQLVariables()
        #expect(variables.text("plain") == "N'plain'" && variables.declarations.isEmpty)
        #expect(variables.text(Self.path) == "@text1" && variables.declarations.hasPrefix("DECLARE @text1 nvarchar(4000) = "))
        let long = String(repeating: "x", count: 4_000) + "\\\n"
        #expect(variables.text(long) == "@text2" && variables.declarations.contains("DECLARE @text2 nvarchar(max) = "))
        #expect(Self.declared(variables.statement("SELECT 1;")) == ["@text1": Self.path, "@text2": long])
        // A batch that declared some already goes on after them, and past names it declares itself, whatever their case.
        var after = TSQLVariables(after: 2, avoiding: ["@TEXT3", "@ｔｅｘｔ4"])
        #expect(after.text(Self.path) == "@text5")
        // A script’s literal splits only at a backslash before a line break, so a NUL needs no variable there.
        var script = SQLServerScriptText.variables()
        #expect(script.text("a\u{0}b") == SQLServerScriptText.literal("a\u{0}b") && script.declarations.isEmpty)
        #expect(script.text(Self.name) == "@text1" && script.declarations.contains("= CAST(N'old\\' AS nvarchar(max)) + N'\nname';"))
    }

    // MARK: Backups and restores

    @Test("A backup’s file, name and description and its media set’s name with a backslash before a line break go in variables, which BACKUP takes: catches a backup the server refuses for an expression where it wants a constant")
    func backups() throws {
        let name = "nightly\\\r\nfull"
        let description = "Before /upgrade\\\rnow"
        var options = SQLServerBackupOptions(database: "shop", destinations: [SQLServerBackupDevice(kind: .disk, path: Self.path)], checksum: false, verify: true,
                                             media: .newMediaSet(name: "Set\\\n1", description: nil), name: name, description: description)
        let sql = SQLServerBackup.backupSQL(options)
        #expect(Self.declared(sql) == ["@text1": Self.path, "@text2": "Set\\\n1", "@text3": name, "@text4": description], "\(sql.debugDescription)")
        #expect(sql.contains("TO DISK = @text1\n") && sql.contains("MEDIANAME = @text2, NAME = @text3, DESCRIPTION = @text4"), "\(sql.debugDescription)")
        let verify = try #require(SQLServerBackup.verifySQL(options))
        #expect(Self.declared(verify) == ["@text1": Self.path] && verify.contains("RESTORE VERIFYONLY FROM DISK = @text1 WITH FILE = @position"),
                "\(verify.debugDescription)")
        // A credential’s name is quoted text only: refused before anything runs.
        options.credential = "storage\\\nkey"
        #expect(SQLServerBackup.problems(options, facts: nil, server: AdminDataTest.sql2022).contains(
            "The credential’s name \(Self.lineEnd)a backup’s credential only as quoted text, where it drops a backslash at the end of a line along with the line break."))
        // Plain text is written in place, as before.
        #expect(!SQLServerBackup.backupSQL(SQLServerBackupOptions(database: "shop", destinations: [SQLServerBackupDevice(kind: .disk, path: "/b/shop.bak")]))
            .contains("DECLARE"))
    }

    @Test("A restore’s backup file, file moves and standby file with a backslash before a line break go in variables declared at its batch’s start: catches a restore the server refuses, or connections closed by a batch that then fails to parse")
    func restores() throws {
        let set = AdminDataTest.set(.full, "full", first: 100, last: 200, finished: "2026-11-28T02:00:00", devices: [Self.path])
        let plan = SQLServerRestorePlanner.plan([set], to: .latest, tailLog: nil, timeZone: AdminDataTest.newYork, locale: AdminDataTest.posix)
        let options = SQLServerRestoreOptions(targetDatabase: "shop", recovery: .standby, standbyFile: "/var/opt/mssql/undo\\\n.dat",
                                              fileMoves: [.init(logicalName: Self.name, path: "/var/opt/mssql/data/shop\\\n.mdf")])
        let script = try SQLServerRestore.script(plan, options: options, server: AdminDataTest.sql2022, clock: AdminDataTest.newYorkClock)
        let batch = try #require(script.batches.first).sql
        #expect(Self.declared(batch) == ["@text1": Self.path, "@text2": Self.name, "@text3": "/var/opt/mssql/data/shop\\\n.mdf", "@text4": "/var/opt/mssql/undo\\\n.dat"],
                "\(batch.debugDescription)")
        #expect(batch.contains("FROM DISK = @text1") && batch.contains("MOVE @text2 TO @text3") && batch.contains("STANDBY = @text4"), "\(batch.debugDescription)")
        let lastDeclaration = try #require(batch.range(of: "DECLARE @text4"))
        let closing = try #require(batch.range(of: "IF DATABASEPROPERTYEX"))
        #expect(lastDeclaration.lowerBound < closing.lowerBound)
    }

    // MARK: DBCC

    @Test("DBCC gets a database’s, a file’s or a table’s name with a backslash before a line break through a variable: catches an integrity check, a shrink or a statistics view the server refuses")
    func dbcc() throws {
        let check = SQLServerHealthStatements.checkStatement(database: Self.name, options: SQLServerIntegrityCheckOptions())
        #expect(Self.declared(check) == ["@text1": Self.name] && check.contains("DBCC CHECKDB (@text1"), "\(check.debugDescription)")
        let shrink = SQLServerDatabaseTasks.shrinkDatabaseSQL(Self.name, freePercent: 10)
        #expect(Self.declared(shrink) == ["@text1": Self.name] && shrink.hasSuffix("\nDBCC SHRINKDATABASE (@text1, 10);"), "\(shrink.debugDescription)")
        let file = SQLServerDatabaseTasks.shrinkFileSQL(Self.name, action: .releaseUnusedSpace)
        #expect(Self.declared(file) == ["@text1": Self.name] && file.hasSuffix("\nDBCC SHRINKFILE (@text1, TRUNCATEONLY);"), "\(file.debugDescription)")
        let primary = SQLServerDatabaseTasks.primaryFileSQL(Self.path, part: 3)
        #expect(Self.declared(primary) == ["@text1": Self.path] && primary.hasSuffix("\nDBCC CHECKPRIMARYFILE (@text1, 3) WITH NO_INFOMSGS;"), "\(primary.debugDescription)")
        let statistics = SQLServerStatistics.showStatistics("HISTOGRAM", statistic: "ix", on: RelationalObjectRef(database: "shop", schema: "dbo", name: Self.name))
        #expect(Self.declared(statistics) == ["@text1": "[dbo].[old\\\nname]"] && statistics.contains("DBCC SHOW_STATISTICS (@text1, [ix]) WITH HISTOGRAM"),
                "\(statistics.debugDescription)")
        // Plain names stay literals in place.
        #expect(SQLServerDatabaseTasks.shrinkFileSQL("shop_log", action: .releaseUnusedSpace) == "DBCC SHRINKFILE (N'shop_log', TRUNCATEONLY);")
        // CREATE DATABASE … FOR ATTACH takes a file’s path only quoted: refused before anything runs.
        let attach = try #require(SQLServerDatabaseTasks.attachProblem(files: ["/var/opt/mssql/data/shop.mdf", Self.path]))
        #expect(attach.contains(Self.lineEnd + "a database file’s path only as quoted text"))
        #expect(SQLServerDatabaseTasks.attachProblem(files: ["/var/opt/mssql/data/shop.mdf"]) == nil)
    }

    // MARK: The server’s tools

    @Test("The server’s tools pass a path, log search terms, a linked server’s name, a firewall rule’s name and a principal to impersonate through variables: catches a file check, a log search or a linked server test the server refuses")
    func serverTools() async throws {
        let view = AdminDataTest.session([("sys.dm_os_file_exists", AdminDataTest.rows(["file_exists", "is_directory", "parent_exists"], [["1", "0", "1"]]))])
        _ = try await SQLServerServerFiles.check(Self.path, session: view)
        let checked = try #require(view.sentSQL.first)
        #expect(Self.declared(checked) == ["@text1": Self.path] && checked.contains("FROM sys.dm_os_file_exists(@text1)"), "\(checked.debugDescription)")
        let procedure = AdminDataTest.session([("sys.dm_os_file_exists", [AdminDataTest.error("Invalid object name.", number: 208)]),
                                               ("xp_fileexist", AdminDataTest.rows(["File Exists", "File is a Directory", "Parent Directory Exists"], [["1", "0", "1"]]))])
        _ = try await SQLServerServerFiles.check(Self.path, session: procedure)
        #expect(procedure.sentSQL.last?.hasSuffix("\nEXEC master.dbo.xp_fileexist @text1;") == true, "\(procedure.sentSQL)")
        let folder = "/var/opt/mssql/backup\\\nold"
        let listing = AdminDataTest.session([("enumerate_filesystem", [AdminDataTest.error("Denied.", number: 297)]),
                                             ("xp_dirtree", AdminDataTest.rows(["subdirectory", "depth", "file"], [["a.bak", "1", "1"]]))])
        _ = try await SQLServerServerFiles.list(folder, session: listing)
        let dirtree = try #require(listing.sentSQL.last)
        #expect(Self.declared(dirtree) == ["@text1": folder] && dirtree.hasSuffix("\nEXEC master.sys.xp_dirtree @text1, 1, 1;"), "\(dirtree.debugDescription)")
        // The error log’s search terms.
        let terms = ["/var/opt/mssql\\\nlog", "Login"]
        let page = SQLServerErrorLogReading.pageQuery(SQLServerLogQuery(search: terms), before: nil)
        #expect(Self.declared(page) == ["@text1": terms[0]] && page.contains(", @text1, N'Login', @start, @end, N'desc';"), "\(page.debugDescription)")
        let fallback = SQLServerErrorLogReading.fallbackQuery(SQLServerLogQuery(search: terms))
        #expect(Self.declared(fallback) == ["@text1": terms[0]] && fallback.contains(", @text1, N'Login';"), "\(fallback.debugDescription)")
        // A linked server’s test, Azure’s firewall rules, and the principal effective permissions are read as.
        let linked = AdminDataTest.session([("sp_testlinkedserver", [])])
        _ = try await SQLServerTopology.testLinkedServer(named: "BOX\\\nSQL", session: linked)
        let tested = try #require(linked.sentSQL.last)
        #expect(Self.declared(tested) == ["@text1": "BOX\\\nSQL"] && tested.hasSuffix("\nEXEC sys.sp_testlinkedserver @text1"), "\(tested.debugDescription)")
        let rule = SQLServerAzureStatements.setFirewallRule(name: "office\\\nwest", start: "10.0.0.1", end: "10.0.0.9", databaseLevel: false, database: nil)
        #expect(Self.declared(rule.batches[0]) == ["@text1": "office\\\nwest"]
                && rule.batches[0].hasSuffix("\nEXEC sys.sp_set_firewall_rule @name = @text1, @start_ip_address = N'10.0.0.1', @end_ip_address = N'10.0.0.9'"))
        let deleted = SQLServerAzureStatements.deleteFirewallRule(name: "office\\\nwest", databaseLevel: true, database: "shop")
        #expect(deleted.batches[0].hasSuffix("\nEXEC sys.sp_delete_database_firewall_rule @name = @text1"))
        let impersonated = try #require(SQLServerPermissionStatements.effectivePermissionsBatch(on: .server, for: .login("BOX\\\nops")))
        #expect(Self.declared(impersonated) == ["@text1": "BOX\\\nops"] && impersonated.contains("\nEXECUTE AS LOGIN = @text1;\n"), "\(impersonated.debugDescription)")
        // The catalog’s extended property statement, for its level names.
        let property = try SQLServerExtendedProperties.statement(to: "Orders", on: .schema(Self.name, in: "shop"))
        #expect(Self.declared(property) == ["@text1": Self.name] && property.contains("@level0type = N'SCHEMA', @level0name = @text1"), "\(property.debugDescription)")
    }

    // MARK: Scripts

    @Test("Scripts pass names and text with a backslash before a line break to procedures and sp_executesql through variables declared before any IF: catches a script the server refuses, or a guard that skips only the DECLARE")
    func scripts() throws {
        let rename = SQLServerDDLStatements.rename(RelationalObjectRef(database: "shop", schema: "dbo", name: Self.name), to: "new")
        #expect(rename.count == 1 && Self.declared(rename[0]) == ["@text1": "[dbo].[old\\\nname]"], "\(rename)")
        #expect(rename[0].hasSuffix("\nEXEC sys.sp_rename @objname = @text1, @newname = N'new', @objtype = N'OBJECT';"), "\(rename)")
        // An extended property’s value and level names, with the guard after the DECLAREs.
        let comment = "Files land in /drop\\\nnightly."
        let add = SQLServerScriptStatements.addProperty("MS_Description", value: comment, levels: .object(schema: "dbo", type: "TABLE", name: Self.name), checkExistence: true)
        #expect(Self.declared(add) == ["@text1": comment, "@text2": Self.name], "\(add.debugDescription)")
        #expect(add.contains("\nIF NOT EXISTS (SELECT 1 FROM sys.fn_listextendedproperty(N'MS_Description', N'SCHEMA', N'dbo', N'TABLE', @text2, NULL, NULL))\n    "
                             + "EXEC sys.sp_addextendedproperty @name = N'MS_Description', @value = @text1, @level0type = N'SCHEMA', @level0name = N'dbo', "
                             + "@level1type = N'TABLE', @level1name = @text2;"), "\(add.debugDescription)")
        let drop = SQLServerScriptStatements.setProperty("MS_Description", value: " ", levels: .object(schema: "dbo", type: "TABLE", name: Self.name))
        #expect(Self.declared(drop) == ["@text1": Self.name] && drop.hasSuffix("    EXEC sys.sp_dropextendedproperty @name = N'MS_Description', @level0type = N'SCHEMA', "
                                                                               + "@level0name = N'dbo', @level1type = N'TABLE', @level1name = @text1;"), "\(drop.debugDescription)")
        // A module made through sp_executesql when its text ends a line with a backslash, as a comment naming a folder may.
        let text = "CREATE PROCEDURE [dbo].[p] AS\n-- Reads C:\\import\\\nSELECT 1;"
        let made = SQLServerModuleScript.executed(text, unless: "OBJECT_ID(N'[dbo].[p]') IS NULL")
        #expect(Self.declared(made) == ["@text1": text] && made.hasSuffix("\nIF OBJECT_ID(N'[dbo].[p]') IS NULL\n    EXEC sys.sp_executesql @text1;"), "\(made.debugDescription)")
        // A trigger’s firing order names it once, for both orders.
        var trigger = SQLServerModuleDefinition(scope: .database, objectID: 2, schema: "", name: Self.name, typeCode: "TR",
                                                definition: "CREATE TRIGGER t ON DATABASE FOR DDL_TABLE_EVENTS AS RETURN;")
        trigger.events = [SQLServerTableDefinition.TriggerEvent(type: "DDL_TABLE_EVENTS", isFirst: true, isLast: true)]
        let state = SQLServerModuleScript.stateBatches(for: trigger, context: ScriptingTables.context())
        #expect(state.count == 1 && Self.declared(state[0]) == ["@text1": "[old\\\nname]"], "\(state)")
        #expect(state.first?.components(separatedBy: "@triggername = @text1, @order = ").count == 3, "\(state)")
        // Execute Procedure: a value goes in a variable named apart from the parameters the batch declares.
        let parameters = [SQLServerProcedureParameter(name: "@text1", typeName: "int", isOutput: true), SQLServerProcedureParameter(name: "@path", typeName: "nvarchar(400)")]
        let call = SQLServerScripting.executeSQL(procedure: RelationalObjectRef(database: "shop", schema: "dbo", name: "Load"), parameters: parameters,
                                                 arguments: ["@path": .value(Self.path)])
        #expect(Self.declared(call) == ["@text2": Self.path] && call.contains("    @path = @text2"), "\(call.debugDescription)")
        #expect(call.contains("DECLARE @text1 int;\nDECLARE @text2 nvarchar(4000) = "), "\(call.debugDescription)")
    }

    @Test("Where a script takes only quoted text (a FileTable’s directory, an external table’s location, a CLR module’s EXECUTE AS user), text one literal can’t hold is refused with a sentence: catches a script that runs but makes the object with the backslash and line break gone")
    func scriptRefusals() throws {
        var table = ScriptingTables.orders
        table.fileTableDirectory = "docs\\\nold"
        #expect(throws: SQLServerScriptingError.self) { try SQLServerTableScript.script(table, context: ScriptingTables.context()) }
        #expect(SQLServerTableScript.quotedOnlyProblem(table)?.hasSuffix(
            "\(Self.lineEnd)a FileTable’s directory only as quoted text, where it drops a backslash at the end of a line along with the line break.") == true)
        var clr = SQLServerModuleDefinition(scope: .schema, objectID: 1, schema: "dbo", name: "Slug", typeCode: "FS", definition: nil)
        clr.assembly = "Tools"
        clr.assemblyClass = "Tools.Text"
        clr.assemblyMethod = "Slug"
        clr.executeAsPrincipalID = 5
        clr.executeAs = "app\\\nuser"
        #expect(throws: SQLServerScriptingError.self) { try SQLServerModuleScript.clrText(clr) }
        clr.executeAs = "app\\user"
        #expect(try SQLServerModuleScript.clrText(clr).contains("EXECUTE AS N'app\\user'"))
    }

    // MARK: Quoted text only

    @Test("Passwords, secrets, an audit’s folder, a file’s names and path and an event session’s values one literal can’t hold are refused with a sentence before anything runs: catches a password set without its backslash, or a session the server refuses")
    func quotedOnly() async throws {
        let server = AdminDataTest.sql2022
        let login = SQLServerSecurity.loginProblems(SQLServerLoginDraft(name: "app", password: "Pug\\\nPass-1", oldPassword: "old\u{0}one"), server: server)
        #expect(login.contains("The password \(Self.lineEnd)a password only as quoted text, where it drops a backslash at the end of a line along with the line break."))
        #expect(login.contains("The old password can’t hold a NUL character: SQL Server takes a password only as quoted text, which can’t hold one."))
        #expect(SQLServerSecurity.userProblems(SQLServerUserDraft(name: "app", source: .password("Pug\\\r\nPass-1")), server: server)
            .contains { $0.hasPrefix("The password \(Self.lineEnd)") })
        #expect(SQLServerSecurity.passwordProblem("Pug\\\rPass-1", named: "The old password")?.hasPrefix("The old password \(Self.lineEnd)") == true)
        #expect(SQLServerSecurity.passwordProblem("Pug\\Pass-1") == nil)
        #expect(SQLServerSecurity.credentialProblems(identity: "BOX\\\nsvc", secret: "s\u{0}") == [
            "The identity \(Self.lineEnd)a credential’s identity only as quoted text, where it drops a backslash at the end of a line along with the line break.",
            "The secret can’t hold a NUL character: SQL Server takes a credential’s secret only as quoted text, which can’t hold one.",
        ])
        let audit = SQLServerAudit(name: "Logins", destination: .file(folder: "/var/opt/mssql/audit\\\n", maxSizeMB: nil, maxRolloverFiles: 10, maxFiles: nil,
                                                                     reservesDiskSpace: false))
        #expect(SQLServerSecurity.auditProblems(audit, server: server).contains { $0.hasPrefix("The folder \(Self.lineEnd)an audit’s folder") })
        let file = SQLServerFileProperties(fileID: 3, logicalName: "archive")
        #expect(SQLServerDatabaseSettings.fileProblems(file, newName: Self.name, server: server).contains { $0.hasPrefix("The new logical name \(Self.lineEnd)") })
        #expect(SQLServerDatabaseSettings.fileProblems(SQLServerFileProperties(fileID: 3, logicalName: Self.name), sizeMB: 100, server: server)
            .contains { $0.hasPrefix("The logical name “\(Self.name)” \(Self.lineEnd)") })
        #expect(SQLServerDatabaseSettings.newFileProblems(logicalName: "archive", path: "/var/opt/mssql/data/archive\\\n.ndf")
            == ["The path \(Self.lineEnd)a database file’s path only as quoted text, where it drops a backslash at the end of a line along with the line break."])
        // An event session’s filter value and a target’s setting.
        let event = SQLServerXEEventSpec(name: "sql_batch_completed", predicate: .and([.compare(field: "sqlserver.database_name", .equal, .text(Self.name)),
                                                                                       .compare(field: "duration", .greater, .number("10"))]))
        let session = SQLServerXESessionDefinition(name: "s", events: [event], targets: [.eventFile(path: "/var/opt/mssql/log/s\\\n.xel")])
        #expect(session.quotedOnlyProblems.count == 2, "\(session.quotedOnlyProblems)")
        #expect(session.problems(server: server).contains { $0.hasPrefix("A value in the filter of the event “sql_batch_completed” \(Self.lineEnd)") })
        #expect(session.problems(server: server).contains { $0.hasPrefix("The value of “filename” for the target “event_file” \(Self.lineEnd)") })
        // The Query Profiler refuses a text filter it can’t send before it opens anything.
        let refused = AdminDataTest.session()
        await #expect(throws: SQLServerToolsError.self) {
            _ = try await SQLServerQueryProfiler.start(.standard, filter: SQLServerQueryProfiler.Filter(textContains: "C:\\import\\\nrun"), session: refused)
        }
        #expect(refused.calls.isEmpty && refused.connections.isEmpty)
    }
}
