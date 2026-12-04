#if DEBUG
import AppKit
import PuggleDBKit

/// The Console area's self-test checks in a MySQL window: a console on a real server (its own connection and session
/// settings, Run All with DELIMITER, Run Statement at the cursor, MySQL's warnings and errors, parameters, the database
/// picker's USE, manual transactions, Stop, Explain, Query Code, Execute Procedure, completions, Parameter Info with the
/// server's own help), and offline the console support's own reading. Check names start "mysql console: ". Make only objects named `puggledb_t_…` (in a
/// scratch database of that name), and remove them; leave the window as it was found (tabs closed, the explorer's
/// selection back on the connection).
extension SelfTest {
    /// The main self-test's checks (`-DBSelfTest YES`, or `-DBSelfTestOnly mysql`), with no server: how the console
    /// support reads scripts, words messages, keeps session settings, fills templates and expands snippets, and the
    /// shared commands MySQL hides.
    static func checkMySQLConsoleOffline(app: AppModel, controller: MySQLWindowController) async {
        let dialect = MySQLDialect(server: nil)
        let script = "SELECT 1;\nDELIMITER //\nCREATE PROCEDURE p()\nBEGIN\n  SELECT 2;\nEND//\nDELIMITER ;\nSELECT 3;"
        let read = try? dialect.readScript(script, range: nil, options: RelationalConsoleScriptOptions())
        check("mysql console: a script is read a statement at a time, DELIMITER lines left out and a procedure's body kept whole",
              read?.batches.map(\.text) == ["SELECT 1", "CREATE PROCEDURE p()\nBEGIN\n  SELECT 2;\nEND", "SELECT 3"]
                  && read?.batches.map(\.startLine) == [1, 3, 8] && read?.batches[1].lines.count == 4,
              read.map { $0.batches.map { "\($0.startLine): \($0.text)" }.joined(separator: " | ") } ?? "nothing")
        do {
            _ = try dialect.readScript("SELECT 1;\nsource other.sql\n", range: nil, options: RelationalConsoleScriptOptions())
            check("mysql console: a client command PuggleDB doesn't run stops the script before anything is sent, on its line", false)
        } catch let error as RelationalConsoleScriptError {
            check("mysql console: a client command PuggleDB doesn't run stops the script before anything is sent, on its line", error.line == 2, error.message)
        } catch {
            check("mysql console: a client command PuggleDB doesn't run stops the script before anything is sent, on its line", false, "\(error)")
        }
        let error = RelationalMessage(severity: .error, code: "42S02", number: 1146, message: "Table 'pugshop.x' doesn't exist")
        let warning = RelationalMessage(severity: .warning, code: "1292", number: 1292, message: "Truncated incorrect INTEGER value: '12abc'")
        let syntax = RelationalMessage(severity: .error, code: "42000", number: 1064, message: "You have an error in your SQL syntax; … near 'SELEC 2' at line 2")
        let place = RelationalConsoleMessagePlace(batchStartLine: 4)
        check("mysql console: the server's messages read as MySQL writes them, with the script's line (a syntax error's own line counted in)",
              dialect.describe(error, place: place)?.header == "Error 1146 (42S02), Line 4" && dialect.describe(warning, place: place)?.header == "Warning 1292, Line 4"
                  && dialect.describe(syntax, place: place)?.header == "Error 1064 (42000), Line 5"
                  && dialect.describe(RelationalMessage(severity: .info, message: "Hello"), place: place)?.header == nil,
              [error, warning, syntax].compactMap { dialect.describe($0, place: place)?.header }.joined(separator: " | "))
        var refused = RelationalMessage(severity: .error, code: "HY000", number: 1419, message: "You do not have the SUPER privilege and binary logging is enabled")
        refused.hint = "PuggleDB’s advice for it."
        check("mysql console: an error the Kit has advice for shows the advice on its own line, under the server's message",
              dialect.describe(refused, place: place)?.text == refused.message + "\nHint: PuggleDB’s advice for it."
                  && dialect.describe(error, place: place)?.text == error.message, dialect.describe(refused, place: place)?.text ?? "")
        check("mysql console: structure changes and transaction statements don't get a manual commit's START TRANSACTION first; temporary tables and rows do",
              dialect.mustRunOutsideTransaction("CREATE TABLE t (id INT)") && dialect.mustRunOutsideTransaction("/* x */ ALTER TABLE t ADD c INT")
                  && dialect.mustRunOutsideTransaction("COMMIT") && dialect.mustRunOutsideTransaction("GRANT SELECT ON *.* TO u")
                  && !dialect.mustRunOutsideTransaction("CREATE TEMPORARY TABLE t (id INT)") && !dialect.mustRunOutsideTransaction("UPDATE t SET a = 1")
                  && !dialect.mustRunOutsideTransaction("ROLLBACK TO SAVEPOINT s")
                  && ["STOP REPLICA", "CHANGE REPLICATION SOURCE TO SOURCE_HOST = 'x'", "START REPLICA", "RESET REPLICA"].allSatisfy(dialect.mustRunOutsideTransaction)
                  && !dialect.mustRunOutsideTransaction("RESET PERSIST IF EXISTS max_connections"))
        let refusal = dialect.readOnlyRefusal(forBatch: "SELECT 1; DELETE FROM t")
        check("mysql console: a read-only connection's refusal names the statement and points at it", refusal?.message.contains("DELETE") == true
                  && refusal?.range.location == 10 && dialect.readOnlyRefusal(forBatch: "SELECT * FROM t; SHOW TABLES") == nil,
              refusal.map { "\($0.message) at \($0.range)" } ?? "none")
        let session = MySQLSessionOptions(isolationLevel: .readCommitted, sqlSafeUpdates: true, maxExecutionTimeMs: 5_000, sqlMode: "ANSI_QUOTES",
                                          timeZone: "+00:00")
        let kept = MySQLConsoleOptions.options(from: session, fetchesWarnings: false)
        check("mysql console: session settings go both ways, and a setting left to the server isn't sent",
              MySQLConsoleOptions.sessionOptions(from: kept) == session && !MySQLConsoleOptions.fetchesWarnings(in: kept)
                  && MySQLConsoleOptions.options(from: MySQLSessionOptions(), fetchesWarnings: true).allSatisfy { !["sql_mode", "time_zone"].contains($0.id) })
        let inEffect = MySQLConsoleOptions.inEffect(columns: ["transaction_isolation", "sql_safe_updates", "max_execution_time", "sql_mode"],
                                                    row: ["REPEATABLE-READ", "0", "0", "STRICT_TRANS_TABLES"])
        check("mysql console: what a session has in effect is read back from its variables",
              inEffect["TRANSACTION ISOLATION LEVEL"] == .choice("REPEATABLE READ") && inEffect["sql_safe_updates"] == .flag(false)
                  && inEffect["sql_mode"] == .choice("STRICT_TRANS_TABLES"), "\(inEffect)")
        let template = dialect.templates(for: nil).first { $0.id == "create-table" }
        let filled = template.map { dialect.fillingTemplate($0.text, values: ["table_name": "puggledb_t_pets"]) } ?? ""
        check("mysql console: templates have parameters to fill in, and code objects are made for whoever runs them",
              template.map { dialect.templateParameters(in: $0.text).map(\.name).starts(with: ["table_name", "key_column"]) } == true
                  && filled.hasPrefix("CREATE TABLE puggledb_t_pets (") && !filled.contains("<")
                  && dialect.templates(for: nil).filter { $0.folder == "Procedure" || $0.folder == "Event" }.allSatisfy { $0.text.contains("DEFINER = CURRENT_USER") })
        let select = dialect.snippets.first { $0.id == "select" }
        let expanded = select.map { dialect.expand($0, selection: "", indentation: "  ") }
        let surround = dialect.snippets.first { $0.id == "transaction" }.map { dialect.expand($0, selection: "DELETE FROM t;", indentation: "") }
        check("mysql console: snippets expand with their replacement points, indented as their line, around the selection",
              expanded?.placeholders.count == 4 && expanded?.text.hasPrefix("SELECT *\n  FROM table_name") == true
                  && expanded?.finalRange.location == (expanded.map { ($0.text as NSString).length }) && surround?.text == "START TRANSACTION;\nDELETE FROM t;\nCOMMIT;",
              (expanded?.text ?? "") + " / " + (surround?.text ?? ""))
        check("mysql console: Query Code writes in eight languages, and the history keeps MySQL's queries",
              dialect.queryCodeLanguages.count == 8 && dialect.queryBodyKind == .mySQL && dialect.scriptText(of: .mySQL("SELECT 1")) == "SELECT 1")
        let sqlServerOnly = [#selector(RelationalWindowController.runBatch(_:)), #selector(RelationalWindowController.checkSyntax(_:)),
                             #selector(RelationalWindowController.toggleScriptCommands(_:)), #selector(RelationalWindowController.toggleClientStatistics(_:))]
        check("mysql console: MySQL windows hide SQL Server's batches, script commands, client statistics and Check Syntax",
              sqlServerOnly.allSatisfy { MySQLWindowController.unusedSharedCommands.contains($0) && !controller.canPerform($0) })
        check("mysql console: a MySQL console’s “…” menu leaves them out too (SQL Server’s keeps them), and Check Syntax refuses on MySQL before anything is sent",
              sqlServerOnly.allSatisfy { !RelationalConsoleModel.offers($0, in: .auroraMySQL) && RelationalConsoleModel.offers($0, in: .sqlServer) }
                  && dialect.syntaxCheckRefusal?.contains("Nothing was sent") == true)
        let preferences = dialect.consolePreferences(in: app.settings)
        check("mysql console: new consoles take MySQL's settings: warnings fetched as Settings says, and Query Code's language",
              MySQLConsoleOptions.fetchesWarnings(in: preferences.sessionOptions) == app.settings.mySQL.consoleFetchesWarnings
                  && preferences.queryCodeLanguage == app.settings.mySQL.queryCodeLanguage.rawValue)
        await checkMySQLParameterInfoOffline(dialect)
        await checkMySQLStopRefusedOffline(app: app, controller: controller)
        await checkMySQLConsoleNumberOffline(app: app, controller: controller)
    }

    /// The header's number for the console's connection, on a made-up server whose connections say the server doesn't know
    /// them by the numbers they were given (as behind a proxy that numbers connections its own way), then on one whose
    /// connections say it does.
    private static func checkMySQLConsoleNumberOffline(app: AppModel, controller: MySQLWindowController) async {
        let workspace = controller.workspace
        let selectionBefore = workspace.treeSelection
        let server = MadeUpMySQLServer("Self-Test Console Number")
        server.setKeepsConnectionIDs(false)
        guard let connection = await server.connect(app: app, in: workspace) else {
            check("mysql console: a made-up MySQL server connects for the header's number", false)
            return
        }
        let console = workspace.openConsole(in: connection, database: "shop")
        quietMySQLConsole(console)
        let ready = await waitFor(10) { console.connectionState == .ready }
        let unnumbered = ready && console.processID == nil && console.processNote == MySQLDialect.unknownConnectionNumber
        server.setKeepsConnectionIDs(true)
        console.reconnect()
        let reconnected = await waitFor(10) { console.connectionState == .ready && console.processID != nil }
        let numbered = reconnected && console.processNote == nil
        check("mysql console: behind something that numbers connections its own way, the header shows no number for the console's connection, which could find another client's connection in Processes, and says why; where the server knows the connection by its number, the header shows it",
              unnumbered && numbered, "\(console.connectionState), \(console.processID.map(String.init) ?? "no number"), \(console.processNote ?? "no note")")
        workspace.closeTabs { $0.connection === connection }
        workspace.disconnect(server.saved.id)
        await app.library.delete([server.saved.id])
        workspace.treeSelection = selectionBefore
    }

    /// Stop where PuggleDB couldn't be sure KILL QUERY would stop only the console's statement (behind a proxy that numbers
    /// connections its own way, say), on a made-up server whose connection ends the statement as the Kit's client does
    /// then: closed, with the Kit's sentence. The run ends with that sentence, which says what to do instead, and never says
    /// the server stopped the statement; the console's next run connects again.
    private static func checkMySQLStopRefusedOffline(app: AppModel, controller: MySQLWindowController) async {
        let workspace = controller.workspace
        let selectionBefore = workspace.treeSelection
        let server = MadeUpMySQLServer("Self-Test Console Stop")
        let sentence = MySQLStopRefusal.renumbered.sentence(place: "db.pugshop.example:3306")
        server.respond { sql in
            guard sql == "SELECT SLEEP(30)" else { return [] }
            try await Task.sleep(for: .milliseconds(1_500))
            throw DatabaseError.connection(message: sentence)
        }
        guard let connection = await server.connect(app: app, in: workspace) else {
            check("mysql console: a made-up MySQL server connects for Stop's sentence", false)
            return
        }
        let console = workspace.openConsole(in: connection, database: "shop")
        quietMySQLConsole(console)
        await setMySQLScript(console, "SELECT SLEEP(30);")
        console.runAll()
        _ = await waitFor(5) { console.isBusy }
        let first = console.processID
        try? await Task.sleep(for: .milliseconds(300))
        console.stop()
        let ended = await waitFor(10) { !console.isBusy }
        let texts = mySQLConsoleTexts(console)
        let lost = console.connectionState == .failed(sentence)
        await setMySQLScript(console, "SELECT 1;")
        await runMySQLConsole(console) { $0.runAll() }
        check("mysql console: where PuggleDB can't be sure KILL QUERY would stop only the console's statement, Stop ends the run with the Kit's sentence saying what to do instead, never that the server stopped it, and the next run connects again",
              ended && texts.contains { $0.hasSuffix(sentence) } && !texts.contains { $0.contains("Query was canceled") } && lost
                  && console.connectionState == .ready && console.processID != nil && console.processID != first,
              texts.joined(separator: " | "))
        server.respond(nil)
        workspace.closeTabs { $0.connection === connection }
        workspace.disconnect(server.saved.id)
        await app.library.delete([server.saved.id])
        workspace.treeSelection = selectionBefore
    }

    /// Parameter Info without a server, and with one that has no help or is slow to answer.
    private static func checkMySQLParameterInfoOffline(_ dialect: MySQLDialect) async {
        let catalog = RelationalCompletionCatalog(database: "shop", routines: [
            RelationalRoutine(database: "shop", schema: "", name: "order_total", kind: .function, arguments: "wanted int unsigned, rate decimal(10,2)",
                              result: "decimal(12,2)", comment: "What an order costs."),
            RelationalRoutine(database: "shop", schema: "", name: "top_products", kind: .procedure, arguments: "IN how_many int, OUT n bigint"),
        ])
        /// Parameter Info at the end of a script, and its argument in bold.
        func info(_ script: String) -> (label: String, bold: String?, summary: String?)? {
            guard let help = dialect.signatureHelp(in: script, cursor: (script as NSString).length, catalog: catalog) else { return nil }
            return (help.label, help.activeParameter.map { (help.label as NSString).substring(with: help.parameterRanges[$0]) }, help.summary)
        }
        let function = info("SELECT order_total(1, ")
        let procedure = info("CALL top_products(5, ")
        check("mysql console: Parameter Info shows a stored routine's parameters from the catalog, the one being typed in bold, and its comment",
              function?.label == "order_total(wanted int unsigned, rate decimal(10,2)) → decimal(12,2)" && function?.bold == "rate decimal(10,2)"
                  && function?.summary == "What an order costs." && procedure?.label == "top_products(IN how_many int, OUT n bigint)" && procedure?.bold == "OUT n bigint",
              "\(function?.label ?? "none") / \(procedure?.label ?? "none")")
        check("mysql console: without a server, Parameter Info shows a built-in function's arguments from PuggleDB's own list, and nothing for what isn't a call",
              info("SELECT CONCAT('a', ")?.bold == "str2" && info("SELECT SUBSTRING(name, 2, ")?.bold == "len" && info("SELECT CAST(a AS ")?.bold == "type"
                  && info("SELECT CONCAT('a', 'b')") == nil && info("INSERT INTO orders (id, ") == nil && info("SELECT 1 WHERE a IN (1, ") == nil
                  && info("SELECT missing(") == nil, "\(info("SELECT CONCAT('a', ")?.label ?? "none")")

        let call = { (script: String) in MySQLSignatures.call(in: script, cursor: (script as NSString).length) ?? MySQLCall(name: "") }
        let silent = MySQLHelpSession { _ in RelationalResult() }
        let without = MySQLFunctionHelpCache()
        let first = await without.signatures(for: call("SELECT CONCAT("), catalog: catalog, session: silent)
        let asked = silent.sent
        let second = await without.signatures(for: call("SELECT UPPER("), catalog: catalog, session: silent)
        check("mysql console: a server whose help tables are empty is asked once, then PuggleDB's own list is all there is",
              first.map(\.text) == ["CONCAT(str1, str2, …)"] && second.map(\.text) == ["UPPER(str)"] && without.isUnavailable
                  && asked == ["HELP 'CONCAT'", "HELP 'CONCAT FUNCTION'", "HELP 'CONCAT()'", "HELP 'contents'"] && silent.sent == asked,
              silent.sent.joined(separator: " | "))
        let refusing = MySQLHelpSession { _ in throw RelationalStatementError(RelationalMessage(severity: .error, code: "42S02", number: 1146, message: "gone")) }
        let refused = MySQLFunctionHelpCache()
        let third = await refused.signatures(for: call("SELECT CONCAT("), catalog: catalog, session: refusing)
        check("mysql console: a server without its help tables is asked once too", third.map(\.text) == ["CONCAT(str1, str2, …)"] && refused.isUnavailable
                  && refusing.sent == ["HELP 'CONCAT'"], refusing.sent.joined(separator: " | "))
        let slow = MySQLHelpSession { sql in
            try await Task.sleep(for: .milliseconds(250))
            guard sql == "HELP 'CONCAT'" else { return RelationalResult() }
            let columns = ["name", "description", "example"].map { RelationalColumn(name: $0, type: RelationalColumnType(name: "text", category: .text)) }
            return RelationalResult(columns: columns, rows: [["CONCAT", "Syntax:\nCONCAT(str1,str2,...)\n\nPuts its arguments together.\n", ""]])
        }
        let patient = MySQLFunctionHelpCache()
        patient.patience = .milliseconds(40)
        let early = await patient.signatures(for: call("SELECT CONCAT("), catalog: catalog, session: slow)
        let answered = await waitFor(5) { patient.functions["CONCAT"] != nil }
        let late = await patient.signatures(for: call("SELECT concat("), catalog: catalog, session: slow)
        check("mysql console: Parameter Info doesn't wait long for a slow server, whose answer is there the next time without asking again",
              early.map(\.text) == ["CONCAT(str1, str2, …)"] && answered && late.map(\.text) == ["CONCAT(str1,str2,...)"]
                  && late.first?.summary == "Puts its arguments together." && slow.sent == ["HELP 'CONCAT'"], slow.sent.joined(separator: " | "))
        let another = MySQLHelpSession { _ in RelationalResult() }
        _ = await patient.signatures(for: call("SELECT CONCAT("), catalog: catalog, session: another)
        check("mysql console: another session on the connection is asked afresh", another.sent.first == "HELP 'CONCAT'")
    }

    /// The MySQL self-test's checks (`-DBSelfTestMySQL YES`), against a real server, on the window's connected
    /// connection (`-DBSelfTestMySQLAreas console` runs only this area's).
    static func checkMySQLConsole(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection) async {
        await ensureMySQLSample(connection)
        let workspace = controller.workspace
        let console = workspace.openConsole(in: connection, database: "pugshop")
        quietMySQLConsole(console)
        let ready = await waitFor(15) { console.connectionState == .ready && console.processID != nil }
        check("mysql console: a console opens a connection of its own, on its database, numbered by the server", ready && console.database == "pugshop",
              "\(console.connectionState)")
        guard ready, let support = connection.consoleSupport, let serverConnection = await console.readyConnection(),
              let session = connection.session else {
            closeMySQLTabs(controller, connection)
            return
        }
        let inEffect = (try? await support.sessionOptionsInEffect(on: serverConnection)) ?? [:]
        check("mysql console: its session fetches the server's warnings after each statement, and reads its settings back",
              inEffect["SHOW WARNINGS"] == .flag(true) && inEffect["sql_mode"] != nil && inEffect["TRANSACTION ISOLATION LEVEL"] != nil, "\(inEffect)")

        let script = """
            CREATE TEMPORARY TABLE puggledb_t_console (id INT PRIMARY KEY, label VARCHAR(10));
            INSERT INTO puggledb_t_console VALUES (1, 'one'), (2, 'two');
            DELIMITER //
            SELECT COUNT(*) AS n FROM puggledb_t_console//
            DELIMITER ;
            SELECT label FROM puggledb_t_console ORDER BY id;
            """
        await setMySQLScript(console, script)
        await runMySQLConsole(console) { $0.runAll() }
        check("mysql console: Run All sends each statement on its own, reading DELIMITER, and shows each result",
              console.results.count == 2 && console.results.first?.rows.first?.first == "2" && console.results.last?.rows.count == 2,
              mySQLConsoleTexts(console).joined(separator: " | "))
        let second = (script as NSString).range(of: "SELECT label")
        await setMySQLScript(console, script, selection: NSRange(location: second.location + 3, length: 0))
        await runMySQLConsole(console) { $0.runAtCursor() }
        check("mysql console: Run Statement runs only the statement at the cursor", console.results.count == 1 && console.results.first?.rows.count == 2,
              mySQLConsoleTexts(console).joined(separator: " | "))

        await setMySQLScript(console, "SELECT CAST('12abc' AS UNSIGNED) AS n;")
        await runMySQLConsole(console) { $0.runAll() }
        check("mysql console: the server's warnings show after the statement, as MySQL words them",
              console.messages.contains { $0.header == "Warning 1292, Line 1" } && console.results.first?.rows.first?.first == "12",
              mySQLConsoleTexts(console).joined(separator: " | "))
        await setMySQLScript(console, "SELECT 1;\nSELEC 2;")
        await runMySQLConsole(console) { $0.runAll() }
        check("mysql console: an error shows MySQL's number, SQLSTATE and the script's line", console.messages.contains { $0.header == "Error 1064 (42000), Line 2" },
              mySQLConsoleTexts(console).joined(separator: " | "))

        // Check Syntax sent up the window's chain anyway: MySQL would run the statement, so nothing may be sent.
        await setMySQLScript(console, "SET @puggledb_t_checked = 1;")
        await runMySQLConsole(console) { _ in
            if let window = controller.window {
                _ = (window.firstResponder ?? window).tryToPerform(#selector(RelationalWindowController.checkSyntax(_:)), with: nil)
            }
        }
        let syntaxProblem = console.problem
        await setMySQLScript(console, "SELECT @puggledb_t_checked AS checked;")
        await runMySQLConsole(console) { $0.runAll() }
        check("mysql console: Check Syntax refuses on MySQL and sends nothing, since MySQL would run the script",
              syntaxProblem != nil && syntaxProblem == support.syntaxCheckRefusal && console.results.first?.rows.first == [nil],
              (syntaxProblem ?? "no refusal") + " / " + (console.results.first?.rows.first?.first.map { $0 ?? "NULL" } ?? "no result"))

        console.parameterPrompt = { names, _ in
            var values: [String: String?] = [:]
            for name in names { values[name] = name.hasPrefix("?") ? "41" : "pug" }
            return values
        }
        await setMySQLScript(console, "SELECT ? + 1 AS answer, :name AS who;")
        await runMySQLConsole(console) { $0.runAll() }
        check("mysql console: ? and :name parameters are asked for and sent with the statement",
              console.results.first?.rows.first == ["42", "pug"], mySQLConsoleTexts(console).joined(separator: " | "))
        console.parameterPrompt = { _, _ in nil }

        controller.chooseDatabase("mysql")
        let switched = await waitFor(10) { console.database == "mysql" && !console.isBusy }
        check("mysql console: choosing a database with a console in front moves its session there with USE", switched, console.database)
        controller.chooseDatabase("pugshop")
        _ = await waitFor(10) { console.database == "pugshop" && !console.isBusy }

        console.setAutoCommit(false)
        await setMySQLScript(console, "INSERT INTO puggledb_t_console VALUES (3, 'three');")
        await runMySQLConsole(console) { $0.runAll() }
        let opened = console.transactionStatus == .inTransaction
        console.rollBack()
        let rolledBack = await waitFor(10) { console.transactionStatus == .idle && !console.isBusy }
        await setMySQLScript(console, "SELECT COUNT(*) FROM puggledb_t_console;")
        await runMySQLConsole(console) { $0.runAll() }
        check("mysql console: with manual commits a change waits in a transaction, and Roll Back undoes it",
              opened && rolledBack && console.results.first?.rows.first?.first == "2", mySQLConsoleTexts(console).joined(separator: " | "))
        await setMySQLScript(console, "INSERT INTO puggledb_t_console VALUES (3, 'three');")
        await runMySQLConsole(console) { $0.runAll() }
        await setMySQLScript(console, "SELECT * FROM puggledb_t_console;")
        await runMySQLConsole(console) { $0.explain(analyze: true) }
        let made = console.plan?.phase == .made && console.plan?.plan?.isActual == true && console.plan?.rolledBack == true
        let stillOpen = console.transactionStatus == .inTransaction
        await setMySQLScript(console, "SELECT COUNT(*) FROM puggledb_t_console;")
        await runMySQLConsole(console) { $0.runAll() }
        let kept = console.results.first?.rows.first?.first ?? nil
        console.rollBack()
        _ = await waitFor(10) { console.transactionStatus == .idle && !console.isBusy }
        check("mysql console: Explain Analyze in an open transaction runs behind a savepoint, leaving the transaction and its change as they were",
              made && stillOpen && kept == "3", "\(console.plan.map { "\($0.phase)" } ?? "no plan") \(stillOpen ? "open" : "ended") \(kept ?? "?") rows")
        console.setAutoCommit(true)

        await setMySQLScript(console, "SELECT SLEEP(30);")
        let clock = ContinuousClock()
        let started = clock.now
        console.runAll()
        _ = await waitFor(5) { console.isBusy }
        try? await Task.sleep(for: .milliseconds(500))
        console.stop()
        let stopped = await waitFor(12) { !console.isBusy }
        check("mysql console: Stop ends a running statement on the server within seconds", stopped && started.duration(to: clock.now) < .seconds(15),
              mySQLConsoleTexts(console).joined(separator: " | "))

        await setMySQLScript(console, "SELECT * FROM customers WHERE country = 'US';")
        console.explain(analyze: false)
        let estimated = await waitFor(15) { !console.isBusy && console.plan?.plan?.nodes.isEmpty == false }
        check("mysql console: Explain shows the statement's estimated plan", estimated && console.plan?.plan?.isActual == false,
              console.problem ?? "no plan")
        console.explain(analyze: true)
        let actual = await waitFor(15) { !console.isBusy && console.plan?.plan?.isActual == true }
        check("mysql console: Explain Analyze runs the statement in a transaction that's rolled back and shows what each step did",
              actual && console.plan?.plan?.nodes.contains { $0.actualRows != nil } == true && console.transactionStatus == .idle, console.problem ?? "no plan")

        await setMySQLScript(console, "SELECT name FROM customers WHERE id = ?;")
        let code = console.queryCode ?? ""
        let password = DebugLaunchOptions.rawArgument("DBMySQLPassword") ?? "\u{0}"
        check("mysql console: Query Code writes the statement as a program that connects as the connection does, never with its password",
              code.contains("pymysql") && code.contains("SELECT name FROM customers WHERE id =") && !code.contains(password), String(code.prefix(160)))

        let routines = (try? await MySQLCatalogReader(server: connection.mySQLServerInfo).routines(in: "", database: "pugshop", session: session)) ?? []
        if let procedure = routines.first(where: { $0.name == "top_products" }) {
            workspace.treeSelection = .node(connection.id, RelationalExplorerNode(id: "db:pugshop/routine:top_products", kind: "procedure", title: "top_products",
                                                                                  symbol: "gearshape", database: "pugshop", target: .routine(procedure)))
            let offered = controller.canPerform(#selector(RelationalWindowController.executeProcedure(_:)))
            let parameters = (try? await support.procedureParameters(of: procedure, session: session)) ?? []
            // The sheet's model, as Execute Procedure… shows it: Run waits for how_many's value, then runs the CALL it writes.
            let sheet = RelationalExecuteProcedureState(routine: procedure, parameters: parameters, support: support,
                                                        words: RelationalConsoleWords.words(for: connection.kind))
            let waiting = sheet.waitingFor
            if !sheet.rows.isEmpty { sheet.rows[0].text = "3" }
            let call = sheet.script
            let procedureConsole = RelationalConsoleModel.runProcedure(procedure, parameters: parameters, arguments: sheet.arguments,
                                                                         connection: connection, workspace: workspace)
            if let procedureConsole { quietMySQLConsole(procedureConsole) }
            let ran = await waitFor(15) { procedureConsole.map { !$0.isBusy && !$0.results.isEmpty } ?? false }
            check("mysql console: Execute Procedure… is there for the procedure the explorer has selected, asks for its parameter, and runs the CALL it writes in a console of its own",
                  offered && parameters.map(\.name) == ["how_many"] && waiting == ["how_many"] && sheet.waitingFor.isEmpty && call.hasSuffix("top_products`(3);")
                      && procedureConsole?.script == call && ran && procedureConsole?.results.first?.rows.count == 3,
                  "offered \(offered), waiting for \(waiting): " + call + " / " + (procedureConsole.map { mySQLConsoleTexts($0).joined(separator: " | ") } ?? "no console"))
            workspace.treeSelection = .connection(connection.id)
        } else {
            check("mysql console: Execute Procedure… is there for the procedure the explorer has selected, asks for its parameter, and runs the CALL it writes in a console of its own",
                  false, "top_products isn’t listed")
        }

        if let tab = workspace.tabs.first(where: { $0.console === console }) { workspace.selectedTabID = tab.id }
        _ = await waitFor(10) { !console.isLoadingCompletions }
        await setMySQLScript(console, "SELECT * FROM cust")
        let completions = console.completions(cursor: ("SELECT * FROM cust" as NSString).length)
        check("mysql console: completions offer the database's tables", completions.items.contains { $0.text == "customers" },
              completions.items.prefix(8).map(\.text).joined(separator: ", "))
        await checkMySQLParameterInfo(console, controller: controller, connection: connection)

        closeMySQLTabs(controller, connection)
    }

    /// Parameter Info in a console on a real server: the server's own help on its functions, stored routines from the
    /// catalog, another database's from the server, and no more asking than that.
    private static func checkMySQLParameterInfo(_ console: RelationalConsoleModel, controller: MySQLWindowController, connection: RelationalOpenConnection) async {
        let cache = MySQLFunctionHelpCache.of(connection)
        /// Types a script with the caret at its end (or before `rest`) and gives the Parameter Info shown, and its
        /// argument in bold.
        func info(_ script: String, rest: String = "") async -> (label: String, bold: String?, summary: String?)? {
            console.signatureHelp = nil
            await setMySQLScript(console, script + rest, selection: NSRange(location: (script as NSString).length, length: 0))
            console.scheduleSignatureHelp()
            _ = await waitFor(3) { console.signatureHelp != nil }
            guard let help = console.signatureHelp else { return nil }
            return (help.label, help.activeParameter.map { (help.label as NSString).substring(with: help.parameterRanges[$0]) }, help.summary)
        }
        let concat = await info("SELECT CONCAT('a', ")
        if runsMariaDB {
            // On MariaDB, Parameter Info shows functions from PuggleDB's own list: the server's help isn't read there.
            let replace = await info("SELECT REPLACE(name, 'a', ", rest: ") FROM customers")
            let nested = await info("SELECT CONCAT(UPPER(name), LEFT(city, ")
            check("mysql console: Parameter Info shows a function, a nested one too, with the argument being typed in bold",
                  concat?.label.hasPrefix("CONCAT(") == true && concat?.bold == "str2" && replace?.bold == "to" && nested?.label.hasPrefix("LEFT(") == true
                      && nested?.bold == "len",
                  [concat, replace, nested].map { "\($0?.label ?? "none") [\($0?.bold ?? "none")]" }.joined(separator: " | "))
        } else {
            check("mysql console: Parameter Info shows a function as the server's own help has it, the argument being typed in bold, with its first sentence",
                  concat?.label == "CONCAT(str1,str2,...)" && concat?.bold == "str2" && concat?.summary?.hasSuffix(".") == true && !cache.isUnavailable,
                  "\(concat?.label ?? "none") \(concat?.bold ?? "none") \(concat?.summary ?? "no summary")")
            let date = await info("SELECT DATE(")
            let replace = await info("SELECT REPLACE(name, 'a', ", rest: ") FROM customers")
            let nested = await info("SELECT CONCAT(UPPER(name), LEFT(city, ")
            let substring = await info("SELECT SUBSTRING(name FROM 2 FOR ")
            let cast = await info("SELECT CAST(loyalty_points AS ")
            check("mysql console: a function that shares its name with a type or a statement, a nested one, and the form that fits what's typed",
                  date?.label == "DATE(expr)" && replace?.label == "REPLACE(str,from_str,to_str)" && replace?.bold == "to_str" && nested?.label == "LEFT(str,len)"
                      && nested?.bold == "len" && substring?.label == "SUBSTRING(str FROM pos FOR len)" && substring?.bold == "len" && cast?.bold?.hasPrefix("type") == true,
                  [date, replace, nested, substring, cast].map { "\($0?.label ?? "none") [\($0?.bold ?? "none")]" }.joined(separator: " | "))
        }
        let tier = await info("SELECT loyalty_tier(")
        let procedure = await info("CALL top_products(")
        check("mysql console: stored functions and procedures show their parameters from the catalog, with their comments",
              tier.map { mySQLTypeText($0.label) } == "loyalty_tier(points int unsigned) → varchar(6)" && tier?.summary?.hasPrefix("Gold") == true
                  && procedure.map { mySQLTypeText($0.label) } == "top_products(IN how_many int)" && procedure.flatMap(\.bold).map(mySQLTypeText) == "IN how_many int",
              "\(tier?.label ?? "none") | \(procedure?.label ?? "none")")
        let elsewhere = await info("USE sys;\nSELECT pugshop.order_total(")
        let system = await info("SELECT sys.extract_schema_from_file_name(")
        check("mysql console: another database's routine shows its parameters, asked of the server's catalog",
              elsewhere.map { mySQLTypeText($0.label) }?.hasPrefix("order_total(wanted_order int unsigned)") == true && system?.label.hasPrefix("extract_schema_from_file_name(") == true,
              "\(elsewhere?.label ?? "none") | \(system?.label ?? "none")")
        let unread = await cache.signatures(for: MySQLSignatures.call(in: "SELECT loyalty_tier(", cursor: 20) ?? MySQLCall(name: ""),
                                            catalog: RelationalCompletionCatalog(database: "pugshop"), session: connection.session)
        check("mysql console: a routine the console's catalog hasn't read (yet) is asked of the server",
              unread.map { mySQLTypeText($0.text) } == ["loyalty_tier(points int unsigned) → varchar(6)"], unread.map(\.text).joined(separator: ", "))
        let before = cache.functions.keys.sorted()
        _ = await info("SELECT CONCAT('a', 'b', ")
        let list = await info("INSERT INTO customers (id, ")
        console.signatureHelp = nil
        await setMySQLScript(console, "SELECT CONCAT('a')", selection: NSRange(location: 18, length: 0))
        console.scheduleSignatureHelp()
        try? await Task.sleep(for: .milliseconds(400))
        // MariaDB's help has no forms of a call, so it isn't asked at all.
        let asked = runsMariaDB ? before.isEmpty && cache.isUnavailable : before.contains("CONCAT")
        check(runsMariaDB ? "mysql console: MariaDB's help isn't asked about functions, and a column list or a closed call shows nothing"
                          : "mysql console: the server is asked about a function once, and a column list or a closed call shows nothing",
              cache.functions.keys.sorted() == before && asked && list == nil && console.signatureHelp == nil, before.joined(separator: ", "))
    }

    // MARK: Shared by the MySQL areas' checks

    /// Answers every question a console can ask without showing a sheet: no parameters, nothing chosen, no.
    static func quietMySQLConsole(_ console: RelationalConsoleModel) {
        console.parameterPrompt = { _, _ in nil }
        console.variablePrompt = { _ in nil }
        console.confirmPrompt = { _, _, _ in false }
        console.filePrompt = { _, _ in nil }
        console.transactionPrompt = { .rollBack }
        console.templatePrompt = { _ in nil }
    }

    /// Puts a script in the console with the caret (or a selection) where a run will use it.
    static func setMySQLScript(_ console: RelationalConsoleModel, _ script: String, selection: NSRange = NSRange(location: 0, length: 0)) async {
        console.script = script
        _ = await waitFor(3) { console.editor.map { $0.string == script } ?? true }
        try? await Task.sleep(for: .milliseconds(40))
        console.editor?.setSelectedRange(selection)
        console.editorSelection = selection
    }

    /// Runs and waits for the run to end; false when it didn't in time.
    @discardableResult
    static func runMySQLConsole(_ console: RelationalConsoleModel, seconds: Double = 15, _ start: (RelationalConsoleModel) -> Void) async -> Bool {
        start(console)
        try? await Task.sleep(for: .milliseconds(30))
        return await waitFor(seconds) { !console.isBusy }
    }

    /// The console's messages, each its header and text.
    static func mySQLConsoleTexts(_ console: RelationalConsoleModel) -> [String] {
        console.messages.map { [$0.header, $0.text].compactMap { $0 }.joined(separator: ": ") }
    }

    /// Closes the window's tabs and puts the explorer's selection back on the connection.
    static func closeMySQLTabs(_ controller: MySQLWindowController, _ connection: RelationalOpenConnection) {
        controller.workspace.closeTabs { _ in true }
        controller.workspace.treeSelection = .connection(connection.id)
    }

    /// A scratch database for an area's checks (`puggledb_t_<area>_<8 hex>`, dated as the live tests date theirs), made
    /// before `body` and dropped after it whatever happens (its tabs closed first).
    static func withMySQLScratch(_ area: String, in controller: MySQLWindowController, on connection: RelationalOpenConnection,
                                 _ body: (_ database: String, _ session: any RelationalSession) async throws -> Void) async {
        guard let session = connection.session else {
            check("mysql \(area): the connection is connected for the scratch database's checks", false)
            return
        }
        let name = "puggledb_t_\(area)_" + String(format: "%08x", UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970)))
        do {
            _ = try await session.execute("CREATE DATABASE `\(name)`", in: "")
            await connection.refreshDatabases()
            try await body(name, session)
        } catch {
            check("mysql \(area): the scratch database's checks run to the end", false, OpenConnection.message(error))
        }
        controller.workspace.closeTabs { $0.database == name }
        _ = try? await session.execute("DROP DATABASE IF EXISTS `\(name)`", in: "")
        await connection.refreshDatabases()
    }

    /// Makes sure the server has the sample database (`pugshop`, Tools/mysql-sample.sql) the areas' checks read: when it's
    /// missing, a run may pass the file's text (`-DBMySQLSampleSQL <base64>`), loaded here statement by statement on one
    /// connection.
    static func ensureMySQLSample(_ connection: RelationalOpenConnection) async {
        guard connection.database("pugshop") == nil, let session = connection.session,
              let encoded = DebugLaunchOptions.rawArgument("DBMySQLSampleSQL"), let data = Data(base64Encoded: encoded),
              let script = String(data: data, encoding: .utf8), let statements = try? MySQLScript(script).statements else { return }
        do {
            let loader = try await session.openConnection(to: "")
            for statement in statements { _ = try await loader.execute(statement.text) }
            await loader.close()
            print("SELFTEST NOTE loaded the sample database pugshop (\(statements.count) statements)")
        } catch {
            print("SELFTEST NOTE the sample database couldn’t be loaded: \(OpenConnection.message(error))")
        }
        await connection.refreshDatabases()
    }

    /// The first value of a query's first row, on a pooled connection with no default database.
    static func mySQLValue(_ sql: String, session: any RelationalSession) async -> String? {
        (try? await session.query(sql, in: ""))?.rows.first.flatMap { $0.first ?? nil }
    }
}

/// A session for the Parameter Info checks: every statement is answered by `respond`, and kept.
private nonisolated final class MySQLHelpSession: RelationalSession, @unchecked Sendable {
    // Unchecked: `log` is only touched under `lock`.
    private let lock = NSLock()
    private var log: [String] = []
    private let respond: @Sendable (String) async throws -> RelationalResult

    init(respond: @escaping @Sendable (String) async throws -> RelationalResult) {
        self.respond = respond
    }

    /// What was sent, in order.
    var sent: [String] { lock.withLock { log } }

    let kind = DatabaseKind.mySQL
    var dialect: any RelationalDialect { MySQLDialect(server: nil) }
    let serverDescription = "MySQL 8.4.13"
    let serverVersion = "8.4.13"
    let user = "admin"
    let isReadOnly = false
    let defaultDatabase = ""

    func databases() async throws -> [RelationalDatabase] { [] }

    func execute(_ sql: String, parameters: [RelationalParameter], in database: String, options: RelationalExecuteOptions) async throws -> [RelationalResult] {
        lock.withLock { log.append(sql) }
        return [try await respond(sql)]
    }

    func withConnection<T: Sendable>(to database: String, _ body: @concurrent @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
        throw DatabaseError.connection(message: "The made-up session has no connections.")
    }

    func openConnection(to database: String) async throws -> any RelationalConnection {
        throw DatabaseError.connection(message: "The made-up session has no connections.")
    }

    func disconnect() async {}
}
#endif
