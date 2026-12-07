#if DEBUG
import AppKit
import os
import PuggleDBKit

/// The Console area's checks: Redshift's consoles (`RedshiftConsoleSupport.swift`): scripts read a statement at a time,
/// Redshift's messages, the statements that run outside a transaction, templates, snippets and procedures.
extension SelfTest {
    /// Checks the area in a Redshift window signed in to the made-up account (`SampleRedshift`), as part of
    /// `-DBSelfTestOnly redshift` (SelfTest+Redshift.swift). Check names start "redshift console".
    static func checkRedshiftConsole(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        guard let support = open.consoleSupport as? RedshiftDialect else {
            check("redshift console: a Redshift connection’s consoles have Redshift’s console support", false, "\(type(of: open.dialect))")
            return
        }
        checkRedshiftConsoleScripts(support)
        checkRedshiftConsoleMessages()
        checkRedshiftConsoleErrorColumns(support)
        checkRedshiftConsoleOptionRules()
        await checkRedshiftConsoleEditingHelp(support, open: open)
        await checkRedshiftConsoleRuns(controller, open: open, support: support)
        await checkRedshiftConsoleOptionReads(open, support: support)
    }

    /// Checks the area in a Redshift window signed in to the local Redshift stand-in, as part of `-DBSelfTestRedshift YES`
    /// when `-DBSelfTestRedshiftAreas` names "console" or isn't given (SelfTest+RedshiftLive.swift). Check names start
    /// "redshift live console".
    static func checkRedshiftLiveConsole(_ run: RedshiftLiveRun) async {
        guard let support = run.open.consoleSupport as? RedshiftDialect else {
            check("redshift live console: a Redshift connection’s consoles have Redshift’s console support", false, "\(type(of: run.open.dialect))")
            return
        }
        let workspace = run.controller.workspace
        let database = run.saved.redshift?.effectiveDatabase ?? "dev"
        let console = workspace.openConsole(in: run.open, database: database)
        let suffix = String(UUID().uuidString.prefix(8).lowercased())
        let table = "puggledb_t_console_" + suffix
        let note = #"it's \ fine; "quoted" $$ too"#
        let script = """
            CREATE TEMP TABLE \(table) (id int, note varchar(100));
            INSERT INTO \(table) VALUES (1, \(RedshiftLiterals.string(note)));
            SELECT note FROM \(table) WHERE id = 1;
            """
        let ran = await runRedshiftConsole(console, script)
        let value = console.results.last?.rows.first?.first ?? nil
        check("redshift live console: a script runs a statement at a time, and a value with a quote, a backslash, a semicolon and $$ comes back as it went in",
              ran && console.lastRun?.outcome == .succeeded && console.results.map(\.batchText) == ["SELECT note FROM \(table) WHERE id = 1"] && value == note,
              redshiftConsoleOutput(console))

        await checkRedshiftLiveConsoleSession(console, table: table)
        await checkRedshiftLiveConsoleNotices(console, table: table)
        await checkRedshiftLiveConsoleLiterals(console, support: support, database: database, procedure: "puggledb_p_console_" + suffix)
        await checkRedshiftLiveConsoleTransactions(console, table: table, note: note)
        await checkRedshiftLiveConsoleOptions(console)
        await checkRedshiftLiveConsoleStop(console)

        // However the checks went: the transaction ends, the table is dropped, and the tab closes without asking, which
        // ends the console's session and stops anything still running in it.
        await redshiftConsoleRollBack(console)
        console.setAutoCommit(true)
        _ = await runRedshiftConsole(console, "DROP TABLE IF EXISTS \(table);")
        if let tab = workspace.tab(of: console) { workspace.removeTab(tab.id) }
    }

    // MARK: Scripts

    /// Reading a script: a statement to a batch, a procedure's body whole, a selection, the statement at the cursor, what
    /// runs outside a transaction block, and read-only refusals.
    private static func checkRedshiftConsoleScripts(_ support: RedshiftDialect) {
        let script = #"""
            SELECT 1;
            CREATE OR REPLACE PROCEDURE public.sp_touch(n int)
            AS $$
            BEGIN
              UPDATE orders SET note = note || ';' WHERE id = n;
              RAISE INFO 'Touched %; done', n;
            END;
            $$ LANGUAGE plpgsql;
            SELECT 'it\'s; one' AS a; VACUUM orders;
            """#
        let text = script as NSString
        let options = RelationalConsoleScriptOptions()
        let whole = try? support.readScript(script, range: nil, options: options)
        let batches = whole?.batches ?? []
        let procedure = batches.count > 1 ? batches[1] : nil
        let split = batches.count == 4 && batches.map(\.startLine) == [1, 2, 9, 9] && whole?.notes.isEmpty == true
            && batches.allSatisfy { text.substring(with: $0.range) == $0.text && $0.repeatCount == 1 }
        let procedureWhole = procedure?.text.hasPrefix("CREATE OR REPLACE PROCEDURE") == true && procedure?.text.hasSuffix("END;\n$$ LANGUAGE plpgsql") == true
        let procedureLines = procedure?.lines.count == 7 && procedure?.origin(ofLine: 5)?.scriptLine == 6
        let strings = split && batches[2].text == #"SELECT 'it\'s; one' AS a"# && batches[3].text == "VACUUM orders"
        check("redshift console: a script runs a statement at a time, a procedure’s $$ body whole in its CREATE, a quote after a backslash inside its string, each with its line",
              split && procedureWhole && procedureLines && strings, batches.map { "\($0.startLine): \($0.text)" }.joined(separator: " | "))

        let create = text.range(of: "CREATE OR REPLACE")
        let selection = NSRange(location: create.location, length: NSMaxRange(text.range(of: "$$ LANGUAGE plpgsql")) - create.location)
        let selected = try? support.readScript(script, range: selection, options: options)
        let vacuum = text.range(of: "VACUUM orders")
        let tail = try? support.readScript(script, range: vacuum, options: options)
        let atBody = try? support.readBatch(at: text.range(of: "RAISE INFO").location, in: script, options: options)
        let selectedProcedure = selected?.batches.count == 1 && selected?.batches.first?.text == procedure?.text
            && selected?.batches.first?.range == procedure?.range && selected?.batches.first?.startLine == 2
        let selectedTail = tail?.batches.map(\.text) == ["VACUUM orders"] && tail?.batches.first?.range == vacuum && tail?.batches.first?.startLine == 9
        let inBody = atBody?.batches.first?.text == procedure?.text && atBody?.batches.first?.startLine == 2
        check("redshift console: a selection runs as it’s selected, from its own line, and the statement at the cursor in a procedure’s body is its whole CREATE",
              procedure != nil && selectedProcedure && selectedTail && inBody,
              "\(selected?.batches.map(\.startLine) ?? []) \(tail?.batches.map(\.text) ?? []) \(atBody?.batches.first?.text.prefix(30) ?? "none")")

        let outside = ["VACUUM orders", "VACUUM;", "TRUNCATE events", "CREATE DATABASE reports", "DROP DATABASE reports",
                       "CREATE EXTERNAL TABLE spectrum.events (id int) STORED AS PARQUET LOCATION 's3://bucket/events/'",
                       "ALTER TABLE orders APPEND FROM staging_orders", "ALTER TABLE orders ALTER COLUMN note TYPE varchar(500)",
                       "BEGIN", "START TRANSACTION", "COMMIT", "END", "ROLLBACK", "ABORT", "-- first\nVACUUM orders"]
        let inside = ["SELECT 1", "INSERT INTO orders VALUES (1)", "CREATE TABLE t (id int)", "ALTER TABLE orders ALTER DISTKEY customer_id",
                      "SELECT 'VACUUM'", "-- VACUUM\nSELECT 1", "CREATE PROCEDURE p() AS $$ BEGIN COMMIT; END; $$ LANGUAGE plpgsql"]
        let misread = outside.filter { !support.mustRunOutsideTransaction($0) } + inside.filter { support.mustRunOutsideTransaction($0) }
        check("redshift console: a manual commit’s BEGIN doesn’t go before what Redshift runs only outside a transaction block, TRUNCATE, or a transaction’s own statements",
              misread.isEmpty, misread.joined(separator: " | "))

        let batch = "SELECT 1; DELETE FROM customers WHERE id = 1"
        let refusal = support.readOnlyRefusal(forBatch: batch)
        let hidden = #"SELECT 'a\'; DELETE FROM customers; --'"#
        let atStatement = refusal?.range == (batch as NSString).range(of: "DELETE FROM customers WHERE id = 1")
        let reading = support.readOnlyRefusal(forBatch: "SELECT 1; SHOW search_path") == nil
        let hiding = support.readOnlyRefusal(forBatch: hidden)?.range == NSRange(location: 0, length: (hidden as NSString).length)
        check("redshift console: a read-only connection refuses a batch at its first statement that changes something, and one that hides in a string as another reading sees it",
              atStatement && reading && hiding,
              refusal?.message ?? "none")
    }

    // MARK: Messages

    /// Redshift's messages in its own words: an INFO notice as its text, an error's and a warning's header.
    private static func checkRedshiftConsoleMessages() {
        let placed = RelationalConsoleMessagePlace(scriptLine: 4, batchStartLine: 2)
        let unplaced = RelationalConsoleMessagePlace(batchStartLine: 7)
        let info = RedshiftConsoleScripts.describe(RelationalMessage(severity: .info, code: "00000", message: "Function \"current_schema()\" not supported."),
                                                   place: unplaced)
        let error = RedshiftConsoleScripts.describe(RelationalMessage(severity: .error, code: "42P01", message: "relation \"nowhere\" does not exist",
                                                                      hint: "Check the table’s name."), place: placed)
        let fromProcedure = RedshiftConsoleScripts.describe(RelationalMessage(severity: .error, code: "P0001", message: "Nothing to load", detail: "batch 7",
                                                                              procedure: "sp_load"), place: unplaced)
        let warning = RedshiftConsoleScripts.describe(RelationalMessage(severity: .warning, code: "25P01", message: "there is no transaction in progress"),
                                                      place: unplaced)
        let infoAlone = info != nil && info?.header == nil && info?.text == "Function \"current_schema()\" not supported."
        let errorPlaced = error?.header == "Error 42P01, Line 4" && error?.text == "relation \"nowhere\" does not exist\nHint: Check the table’s name."
        let procedureNamed = fromProcedure?.header == "Error P0001, Line 7, in sp_load" && fromProcedure?.text == "Nothing to load\nbatch 7"
        check("redshift console: an INFO notice reads as Redshift’s text alone; an error or a warning has its SQLSTATE and line, the procedure it came from, its detail and hint",
              infoAlone && errorPlaced && procedureNamed && warning?.header == "Warning 25P01, Line 7",
              [info, error, fromProcedure, warning].map { "\($0?.header ?? "nil"): \($0?.text ?? "nil")" }.joined(separator: " | "))

        let inner = #"PL/pgSQL function "sp_inner" line 4 at RAISE"#
        let outer = #"SQL statement "CALL sp_inner()""# + "\n" + #"PL/pgSQL function "sp_outer" line 2 at CALL"#
        let raised = RedshiftConsoleScripts.describe(RelationalMessage(severity: .info, code: "00000", message: #"got 7 it's \ done"#, context: inner),
                                                     place: unplaced)
        let warned = RedshiftConsoleScripts.describe(RelationalMessage(severity: .warning, code: "01000", message: "Nothing new", context: inner),
                                                     place: unplaced)
        let nested = RedshiftConsoleScripts.describe(RelationalMessage(severity: .error, code: "P0001", message: "Nothing to load", detail: "batch 7",
                                                                       context: inner + "\n" + outer), place: placed)
        let whereRaised = #"Where: PL/pgSQL function "sp_inner" line 4 at RAISE ← SQL statement "CALL sp_inner()" ← PL/pgSQL function "sp_outer" line 2 at CALL"#
        check("redshift console: a notice or a warning raised in a stored procedure reads as what it says, without where it was raised; an error ends with where, a level at a time, innermost first",
              raised?.header == nil && raised?.text == #"got 7 it's \ done"# && warned?.header == "Warning 01000, Line 7" && warned?.text == "Nothing new"
                  && nested?.header == "Error P0001, Line 4" && nested?.text == "Nothing to load\nbatch 7\n" + whereRaised,
              [raised, warned, nested].map { "\($0?.header ?? "nil"): \($0?.text ?? "nil")" }.joined(separator: " | "))

        let usual = RedshiftConsoleScripts.searchPathSchemas("$user, public")
        let quoted = RedshiftConsoleScripts.searchPathSchemas(#"sales, "Mixed ""Case""", Public"#)
        let kept = RedshiftConsoleScripts.searchPathSchemas("Sales", caseSensitive: true)
        check("redshift console: a search path’s schemas leave $user out, keep a quoted name as written, and fold a bare one unless the session keeps names’ case",
              usual == ["public"] && quoted == ["sales", #"Mixed "Case""#, "public"] && kept == ["Sales"], "\(usual) \(quoted) \(kept)")
    }

    /// An error's column, which Redshift's client works out from where in the statement the error points: the header
    /// names it after the line, in the script's own columns (a statement's first line starts where the statement does,
    /// characters counted as the text shows them), and leaves it out for a statement the script no longer holds as sent.
    private static func checkRedshiftConsoleErrorColumns(_ support: RedshiftDialect) {
        func batches(_ script: String) -> [RelationalConsoleBatch] {
            (try? support.readScript(script, range: nil, options: RelationalConsoleScriptOptions()))?.batches ?? []
        }
        let script = "SELECT 1; SELECT nme FROM customers;\nSELECT id,\n  nme\nFROM customers;"
        let accented = "SELECT 'e\u{301}'; SELECT nme FROM customers;"
        let read = batches(script), readAccented = batches(accented)
        let columns: [Int?] = read.count == 3 && readAccented.count == 2
            ? [RelationalConsoleModel.scriptColumn(8, onBatchLine: 1, of: read[1], in: script),
               RelationalConsoleModel.scriptColumn(3, onBatchLine: 2, of: read[2], in: script),
               RelationalConsoleModel.scriptColumn(8, onBatchLine: 1, of: readAccented[1], in: accented),
               RelationalConsoleModel.scriptColumn(8, onBatchLine: 1, of: read[1], in: "SELECT 2; " + script)]
            : []
        let error = RelationalMessage(severity: .error, code: "42703", message: "column \"nme\" does not exist", position: 8, line: 1, column: 8)
        let placed = RedshiftConsoleScripts.describe(error, place: RelationalConsoleMessagePlace(scriptLine: 1, scriptColumn: 18, batchStartLine: 1))
        let unplaced = RedshiftConsoleScripts.describe(error, place: RelationalConsoleMessagePlace(batchStartLine: 2))
        check("redshift console: an error that points at a character names its column after its line, as the script counts columns, past a statement before it on the line",
              columns == [18, 3, 20, nil] && placed?.header == "Error 42703, Line 1, column 18" && unplaced?.header == "Error 42703, Line 2",
              "\(columns) \(placed?.header ?? "nil") \(unplaced?.header ?? "nil")")
    }

    /// A manual commit within one run on the made-up account, whose transaction status is the server's word: BEGIN goes
    /// before a statement that may run in a transaction where the one before it left none open (after VACUUM), and only
    /// once for statements in the same transaction; and TRUNCATE, which would commit an open transaction, isn't sent,
    /// whether it's a run's first statement or a later one, nor anything after it.
    private static func checkRedshiftConsoleManualCommits(_ console: RelationalConsoleModel, recorder: SampleRedshiftRecorder) async {
        let update = "UPDATE customers SET city = 'Salem' WHERE id = 1"
        let count = "SELECT count(*) FROM customers"
        console.setAutoCommit(false)

        recorder.clear()
        _ = await runRedshiftConsole(console, "VACUUM customers;\n\(update);\n\(count);")
        let between = recorder.sentSQL
        let opened = console.lastRun?.outcome == .succeeded && console.transactionStatus == .inTransaction
        let betweenOutput = redshiftConsoleOutput(console)
        await redshiftConsoleRollBack(console)
        check("redshift console: with auto-commit off, a run’s VACUUM goes without a BEGIN, the UPDATE after it begins a transaction, and the SELECT after that stays in it",
              opened && between == ["VACUUM customers", "BEGIN", update, count], "\(between) " + betweenOutput)

        recorder.clear()
        _ = await runRedshiftConsole(console, "\(update);\n\(count);")
        let plain = recorder.sentSQL
        check("redshift console: …and a run whose first statement may run in a transaction begins one before that statement alone, as before",
              console.transactionStatus == .inTransaction && plain == ["BEGIN", update, count], "\(plain) " + redshiftConsoleOutput(console))

        // The UPDATE's transaction is still open.
        recorder.clear()
        _ = await runRedshiftConsole(console, "TRUNCATE customers;")
        let refusedFirst = recorder.sentSQL
        let refusal = console.problem ?? ""
        let shown = console.messages.contains { $0.kind == .error && $0.text == refusal }
        check("redshift console: with the transaction open, TRUNCATE isn’t sent, since Redshift would commit the transaction with it: the console says to commit or roll back first, or to use DELETE FROM",
              refusedFirst.isEmpty && shown && refusal.hasPrefix("TRUNCATE commits the transaction it runs in") && refusal.contains("use DELETE FROM customers")
                  && console.transactionStatus == .inTransaction,
              "\(refusedFirst) \(refusal)")

        recorder.clear()
        _ = await runRedshiftConsole(console, "\(count);\nTRUNCATE TABLE public.customers;\n\(count);")
        let refusedLater = recorder.sentSQL
        let noted = console.messages.contains { $0.text == "Statement 2 wasn’t sent, so the statement after it didn’t run either." }
        check("redshift console: …nor when a run reaches it after a statement in the transaction, and nothing after it runs",
              refusedLater == [count] && console.lastRun?.outcome == .failed && noted && console.problem?.contains("use DELETE FROM public.customers") == true
                  && console.transactionStatus == .inTransaction,
              "\(refusedLater) " + redshiftConsoleOutput(console))

        await redshiftConsoleRollBack(console)
        recorder.clear()
        _ = await runRedshiftConsole(console, "TRUNCATE customers;\n\(count);")
        let truncated = recorder.sentSQL
        check("redshift console: …but with no transaction open, TRUNCATE runs on its own, and the statement after it begins a transaction",
              truncated == ["TRUNCATE customers", "BEGIN", count] && console.transactionStatus == .inTransaction, "\(truncated) " + redshiftConsoleOutput(console))
        await redshiftConsoleRollBack(console)
        console.setAutoCommit(true)
    }

    // MARK: Session options

    /// The session options' rules: the statements sent, what SHOW reads back as, and which options a console keeps.
    private static func checkRedshiftConsoleOptionRules() {
        typealias Options = RedshiftConsoleOptions
        func option(_ id: String, _ value: RelationalSessionOption.Value) -> RelationalSessionOption { RelationalSessionOption(id: id, value: value) }
        let sent = Options.statements(for: [option(Options.queryGroup, .choice(#"it's \ etl"#)), option(Options.statementTimeout, .number(60_000)),
                                            option(Options.resultCache, .flag(false))])
        let cleared = Options.statements(for: [option(Options.queryGroup, .choice(""))])
        let unknown = Options.statements(for: [option("search_path", .choice("sales"))])
        check("redshift console: session options go out as Redshift’s SET, the query group a string whose quotes and backslashes are doubled, and RESET when it’s cleared",
              sent == [#"SET query_group TO 'it''s \\ etl'"#, "SET statement_timeout TO 60000", "SET enable_result_cache_for_session TO off"]
                  && cleared == ["RESET query_group"] && unknown.isEmpty,
              sent.joined(separator: "; "))

        let groups = [Options.value(of: Options.queryGroup, shown: "unset"), Options.value(of: Options.queryGroup, shown: "etl")]
        let limits = ["0", "60s", "1min", "250ms", "soon"].map { Options.value(of: Options.statementTimeout, shown: $0) }
        let caches = ["off", "on"].map { Options.value(of: Options.resultCache, shown: $0) }
        let expectedLimits: [RelationalSessionOption.Value?] = [.number(0), .number(60_000), .number(60_000), .number(250), nil]
        check("redshift console: SHOW’s answers read back as the options’ values: unset as no query group, a time limit with or without its unit, the cache on or off",
              groups == [.choice(""), .choice("etl")] && limits == expectedLimits && caches == [.flag(false), .flag(true)], "\(groups) \(limits) \(caches)")

        let defaults = RedshiftConsoleSessionValues()
        var grouped = defaults
        grouped.queryGroup = "etl"
        var limited = grouped
        limited.statementTimeout = 60_000
        var uncached = limited
        uncached.usesResultCache = false
        let shown = Options.values(of: [option(Options.queryGroup, .choice("etl"))], inEffect: [Options.statementTimeout: .number(5_000)])
        let unchanged = Options.options(choosing: defaults, shown: defaults).isEmpty
        let changed = Options.options(choosing: grouped, shown: defaults) == [option(Options.queryGroup, .choice("etl"))]
        let notDefault = Options.options(choosing: uncached, shown: limited).map(\.id) == Options.ids
        let putBack = Options.options(choosing: defaults, shown: grouped) == [option(Options.queryGroup, .choice(""))]
        let read = shown.queryGroup == "etl" && shown.statementTimeout == 5_000 && shown.usesResultCache
        check("redshift console: the options kept are those changed (one put back to its default among them) and those that aren’t Redshift’s defaults; none when nothing changed",
              unchanged && changed && notDefault && putBack && read,
              "\(Options.options(choosing: uncached, shown: limited).map(\.id)) \(shown)")

        let kept = [option(Options.statementTimeout, .number(5_000))]
        let set = Options.setting(queryGroup: "dashboard", in: kept)
        let reset = Options.setting(queryGroup: "", in: set)
        let lists = set == [option(Options.queryGroup, .choice("dashboard"))] + kept && reset == [option(Options.queryGroup, .choice(""))] + kept
        let names = [Options.queryGroupName(in: set), Options.queryGroupName(in: reset), Options.queryGroupName(in: kept)]
        check("redshift console: a tool that sets the console’s query group keeps its other options, and clearing the group sends RESET",
              lists && names == ["dashboard", "", nil] && Options.statements(for: reset) == ["RESET query_group", "SET statement_timeout TO 5000"], "\(set) \(reset)")
    }

    // MARK: Editing help

    /// Parameter Info, templates, snippets, Execute Procedure, saved queries and the console's words.
    private static func checkRedshiftConsoleEditingHelp(_ support: RedshiftDialect, open: RelationalOpenConnection) async {
        let help = support.signatureHelp(in: "SELECT DATEADD(day, 1, ", cursor: 23, catalog: RelationalCompletionCatalog())
        check("redshift console: Parameter Info shows a Redshift function’s parameters, the one being typed marked",
              help?.label.hasPrefix("DATEADD(") == true && help?.activeParameter == 2 && help?.parameterRanges.count == 3, help?.label ?? "none")

        let templates = support.templates(for: open.session)
        let statementCounts = ["redshift.maintenance": 2, "redshift.grant.read": 3]
        let unfit = templates.filter { template in
            let filled = support.fillingTemplate(template.text, values: [:])
            return support.templateParameters(in: template.text).isEmpty || !support.templateParameters(in: filled).isEmpty
                || support.statements(in: filled).count != statementCounts[template.id, default: 1]
        }
        let table = templates.first { $0.id == "redshift.table" }.map { support.templateParameters(in: $0.text) } ?? []
        let filledProcedure = templates.first { $0.id == "redshift.procedure" }.map { support.fillingTemplate($0.text, values: ["procedure_name": "sp_daily"]) } ?? ""
        let keyColumn = table.first { $0.name == "key_column" }.map { $0.count == 2 && $0.defaultValue == "customer_id" } == true
        let procedureFilled = filledProcedure.hasPrefix("CREATE OR REPLACE PROCEDURE sp_daily(since DATE)") && support.statements(in: filledProcedure).count == 1
        check("redshift console: each template fills in with its defaults and reads as the statements it holds, a procedure as one, a parameter written twice as one",
              templates.count >= 10 && unfit.isEmpty && Set(templates.map(\.id)).count == templates.count && keyColumn && procedureFilled,
              unfit.map(\.id).joined(separator: ", "))

        let snippets = support.snippets
        let select = snippets.first { $0.shortcut == "sel" }.map { support.expand($0, selection: "", indentation: "") }
        let transaction = snippets.first { $0.id == "transaction" }.map { support.expand($0, selection: "DELETE FROM t;", indentation: "    ") }
        let merge = snippets.first { $0.id == "merge" }.map { support.expand($0, selection: "", indentation: "") }
        let selectText = "SELECT *\nFROM table_name\nWHERE condition\nLIMIT 100;"
        let selectExpanded = select?.text == selectText && select?.placeholders.count == 4 && select?.placeholders.first == [NSRange(location: 7, length: 1)]
            && select?.finalRange.location == (selectText as NSString).length
        let surrounds = transaction?.text == "BEGIN;\n    DELETE FROM t;\n    COMMIT;" && snippets.first { $0.id == "transaction" }?.surroundsSelection == true
        let distinct = Set(snippets.map(\.id)).count == snippets.count && Set(snippets.map(\.shortcut)).count == snippets.count
        check("redshift console: snippets expand with points to type over (one written twice is one point), and Transaction goes around the selection",
              selectExpanded && surrounds && merge?.placeholders.first?.count == 2 && distinct,
              "\(select?.text ?? "none") | \(transaction?.text ?? "none")")

        guard let session = open.session else {
            check("redshift console: the connection has a session for Execute Procedure", false)
            return
        }
        let routine = RelationalRoutine(database: "dev", schema: "public", name: "sp_load", kind: .procedure,
                                        arguments: "batch_id integer, INOUT note character varying(256), total OUT bigint", language: "plpgsql")
        let parameters = (try? await support.procedureParameters(of: routine, session: session)) ?? []
        let call = support.executeScript(for: routine, parameters: parameters, arguments: ["batch_id": .value("7"), "note": .value(#"it's \ done"#)])
        let nulls = support.executeScript(for: routine, parameters: parameters, arguments: ["batch_id": .value(""), "note": .null])
        let unnamed = RedshiftConsoleScripts.procedureParameters(#"integer, INOUT double precision, "Order Id" IN numeric(10, 2)"#)
        let listed = RedshiftConsoleScripts.procedureParameters("character varying, timestamp without time zone, numeric")
        let passedArguments = parameters.map(\.name) == ["batch_id", "note"] && parameters.map(\.isOutput) == [false, true] && parameters.last?.outputMode == "INOUT"
            && parameters.map(\.acceptsEmptyValue) == [false, true]
        let calls = call == #"CALL public.sp_load(7, 'it''s \\ done');"# && nulls == "CALL public.sp_load(NULL, NULL);"
        let named = unnamed.map(\.name) == ["$1", "$2", "Order Id"] && unnamed.map(\.typeName) == ["integer", "double precision", "numeric(10, 2)"]
        let types = listed.map(\.name) == ["$1", "$2", "$3"] && listed.map(\.typeName) == ["character varying", "timestamp without time zone", "numeric"]
        check("redshift console: Execute Procedure passes IN and INOUT arguments as their types’ literals, an INOUT one marked as coming back, and leaves OUT ones to the CALL’s row",
              passedArguments && calls && named, "\(parameters.map(\.name)) \(call) \(unnamed.map(\.name))")
        check("redshift console: …and a procedure listed as SHOW PROCEDURES lists it, by its arguments’ types alone, has them named by their places",
              types, "\(listed.map(\.name)) \(listed.map(\.typeName))")

        let words = RelationalConsoleWords.words(for: .redshift)
        let saved = support.scriptText(of: support.queryBody("SELECT 1")) == "SELECT 1" && support.queryBodyKind == .redshift
        let spoken = words.unit == "statement" && words.session == "Process"
        let unused = support.useDatabaseStatement("analytics", server: session) == nil && support.scriptCommandsName == nil
            && support.syntaxCheckRefusal != nil && support.wholeValueRefusal != nil
        check("redshift console: a console’s query is saved as Redshift’s, consoles speak of statements and processes, and another database is connected to anew",
              saved && spoken && unused)
    }

    // MARK: Runs

    /// A console on the made-up account: statements sent one at a time, Redshift's INFO notices before its error, a manual
    /// commit around what may run in a transaction, the session options on the console's own session, and parameters.
    private static func checkRedshiftConsoleRuns(_ controller: RedshiftWindowController, open: RelationalOpenConnection, support: RedshiftDialect) async {
        let workspace = controller.workspace
        let recorder = SampleRedshift.recorder
        recorder.clear()
        let console = workspace.openConsole(in: open, database: "dev")
        let script = """
            SELECT id, name FROM customers ORDER BY id;
            CREATE OR REPLACE PROCEDURE public.sp_touch(n int)
            AS $$
            BEGIN
              RAISE INFO 'Touched %; done', n;
            END;
            $$ LANGUAGE plpgsql;
            SELECT count(*) FROM public.customers;
            """
        let ran = await runRedshiftConsole(console, script)
        let statements = support.statements(in: script).map(\.text)
        let sent = recorder.sentSQL
        let oneAtATime = statements.count == 3 && sent.filter { statements.contains($0) } == statements
        let shown = oneAtATime && console.results.map(\.batchText) == [statements[0], statements[2]] && console.results.first?.rows.count == 3
        check("redshift console: a console sends a script a statement at a time on a Redshift connection of its own, a procedure’s body whole, and shows each one’s rows",
              ran && console.lastRun?.outcome == .succeeded && shown && console.serverConnection is any RedshiftConnection,
              redshiftConsoleOutput(console) + " | sent: " + sent.joined(separator: " ; "))

        let own = console.serverConnection as? SampleRedshiftConnection
        let options = sent.filter { $0.contains("query_group") || $0.contains("statement_timeout") || $0.contains("enable_result_cache") }
        let numbered = console.processID != nil && own.map { Int($0.processID) } == console.processID
        let searched = console.defaultSchemas == ["public"] && sent.contains("SHOW search_path")
        check("redshift console: the console’s session is numbered by its process, bare names are looked for in its search path, and no session option is sent as it connects",
              numbered && searched && options.isEmpty && console.sessionOptions.isEmpty,
              "\(console.processID ?? -1) \(console.defaultSchemas) \(options)")

        _ = await runRedshiftConsole(console, "SELECT count(*) FROM customers;\nSELECT current_schema(), id FROM customers;")
        let info = console.messages.firstIndex { $0.kind == .text && $0.header == nil && $0.text == "Function \"current_schema()\" not supported." }
        let error = console.messages.firstIndex { $0.kind == .error && $0.header == "Error 0A000, Line 2" }
        check("redshift console: Redshift’s INFO notice shows as its text before the error it explains, whose header names its SQLSTATE and the statement’s line",
              console.lastRun?.outcome == .failed && info != nil && error != nil && (info ?? .max) < (error ?? .min), redshiftConsoleOutput(console))

        console.setAutoCommit(false)
        recorder.clear()
        _ = await runRedshiftConsole(console, "VACUUM customers;")
        let vacuumed = console.lastRun?.outcome == .succeeded
        let vacuumSent = recorder.sentSQL
        let update = "UPDATE customers SET city = 'Salem' WHERE id = 1"
        _ = await runRedshiftConsole(console, update + ";")
        let updateSent = recorder.sentSQL
        let began = console.transactionStatus == .inTransaction
        console.rollBack()
        let rolledBack = await waitFor(10) { !console.isBusy && console.transactionStatus == .idle }
        console.setAutoCommit(true)
        let beginIndex = updateSent.firstIndex(of: "BEGIN")
        let updateIndex = updateSent.firstIndex(of: update)
        let alone = vacuumed && vacuumSent.contains("VACUUM customers") && !vacuumSent.contains("BEGIN")
        let begunFirst = beginIndex != nil && updateIndex != nil && (beginIndex ?? .max) < (updateIndex ?? .min)
        check("redshift console: with auto-commit off, VACUUM runs without a BEGIN before it (Redshift would refuse it), and an UPDATE begins a transaction that rolls back",
              alone && began && rolledBack && begunFirst,
              "\(vacuumSent) \(updateSent) \(redshiftConsoleOutput(console))")
        await checkRedshiftConsoleManualCommits(console, recorder: recorder)

        recorder.clear()
        let grouped = RedshiftConsoleOptions.setting(queryGroup: "dashboard", in: console.sessionOptions)
        await console.apply(grouped)
        let first = console.serverConnection as? SampleRedshiftConnection
        let expected: [String: RelationalSessionOption.Value] = [RedshiftConsoleOptions.queryGroup: .choice("dashboard"),
                                                                 RedshiftConsoleOptions.statementTimeout: .number(0), RedshiftConsoleOptions.resultCache: .flag(true)]
        let setOnSession = recorder.sentSQL.contains("SET query_group TO 'dashboard'") && first?.sessionState.settings["query_group"] == "dashboard"
        check("redshift console: a query group set on a console goes out as SET query_group on its own session, which keeps exactly the options applied, and SHOW reads them back",
              console.sessionOptions == grouped && setOnSession && console.sessionOptionsInEffect == expected && console.problem == nil,
              "\(recorder.sentSQL) \(console.sessionOptionsInEffect) \(console.problem ?? "")")

        let firstProcess = console.processID
        recorder.clear()
        console.reconnect()
        let reconnected = await waitFor(10) { console.processID != nil && console.processID != firstProcess && console.connectionState == .ready }
        let second = console.serverConnection as? SampleRedshiftConnection
        check("redshift console: …a reconnected console sends its query group again",
              reconnected && recorder.sentSQL.contains("SET query_group TO 'dashboard'") && second?.sessionState.settings["query_group"] == "dashboard",
              "\(recorder.sentSQL)")

        recorder.clear()
        let cleared = RedshiftConsoleOptions.setting(queryGroup: "", in: console.sessionOptions)
        await console.apply(cleared)
        let resetOnSession = recorder.sentSQL.contains("RESET query_group") && second != nil && second?.sessionState.settings["query_group"] == nil
        check("redshift console: …and clearing the query group sends RESET query_group, after which SHOW’s unset reads back as none",
              console.sessionOptions == cleared && resetOnSession && console.sessionOptionsInEffect[RedshiftConsoleOptions.queryGroup] == .choice(""),
              "\(recorder.sentSQL) \(console.sessionOptionsInEffect)")

        recorder.clear()
        console.parameterPrompt = { names, _ in names == [":city"] ? [":city": "Portland"] : nil }
        _ = await runRedshiftConsole(console, "SELECT id, name FROM customers WHERE city = :city;")
        console.parameterPrompt = nil
        check("redshift console: a :name parameter is asked for and sent as Redshift’s $1, its value bound rather than written into the statement",
              console.lastRun?.outcome == .succeeded && recorder.sentSQL.contains("SELECT id, name FROM customers WHERE city = $1") && console.results.first?.rows.count == 2,
              "\(recorder.sentSQL) \(redshiftConsoleOutput(console))")
        workspace.closeTabs { $0.console === console }
    }

    /// Reading what's in effect where the server lacks a setting (`RedshiftConsoleMissingSettingConnection`): the others
    /// are still read; with a transaction open, only the SHOWs that worked are sent, so the transaction stays usable; a
    /// failed transaction gets none, showing what was read before it; and a connection that hasn't read them yet sends
    /// none in a transaction.
    private static func checkRedshiftConsoleOptionReads(_ open: RelationalOpenConnection, support: RedshiftDialect) async {
        guard let session = open.session, let first = try? await session.openConnection(to: "dev"), let second = try? await session.openConnection(to: "dev") else {
            check("redshift console: the made-up account opens connections to read session options on", false)
            return
        }
        let group = RedshiftConsoleOptions.queryGroup
        let timeout = RedshiftConsoleOptions.statementTimeout
        let shows = RedshiftConsoleOptions.ids.map { "SHOW " + $0 }
        let missing = RedshiftConsoleMissingSettingConnection(first)
        let read = (try? await support.sessionOptionsInEffect(on: missing)) ?? [:]
        let expected: [String: RelationalSessionOption.Value] = [group: .choice(""), timeout: .number(0)]
        check("redshift console: a setting the server refuses to SHOW is left out of what’s in effect, and the others are still read",
              read == expected && missing.sent == shows, "\(read) \(missing.sent)")

        _ = try? await missing.execute("BEGIN")
        _ = try? await missing.execute("SET query_group TO 'nightly'")
        missing.clearSent()
        let inside = (try? await support.sessionOptionsInEffect(on: missing)) ?? [:]
        let insideSent = missing.sent
        let usable = (try? await missing.query("SELECT count(*) FROM customers")) != nil
        let stillOpen = await missing.transactionStatus == .inTransaction
        _ = try? await missing.execute("ROLLBACK")
        let insideExpected: [String: RelationalSessionOption.Value] = [group: .choice("nightly"), timeout: .number(0)]
        check("redshift console: with a transaction open, only the SHOWs that worked on the connection are sent, so a refused one can’t fail the transaction",
              inside == insideExpected && insideSent == Array(shows.prefix(2)) && usable && stillOpen, "\(inside) \(insideSent) \(usable) \(stillOpen)")

        _ = try? await missing.execute("BEGIN")
        _ = try? await missing.execute("SELECT * FROM puggledb_no_such_table")
        let failed = await missing.transactionStatus == .failed
        missing.clearSent()
        let afterFailure = (try? await support.sessionOptionsInEffect(on: missing)) ?? [:]
        let failureSent = missing.sent
        _ = try? await missing.execute("ROLLBACK")
        check("redshift console: …a failed transaction gets no SHOW at all, and shows what was read before the transaction",
              failed && failureSent.isEmpty && afterFailure == expected, "\(afterFailure) \(failureSent)")

        let fresh = RedshiftConsoleMissingSettingConnection(second)
        _ = try? await fresh.execute("BEGIN")
        fresh.clearSent()
        let untried = (try? await support.sessionOptionsInEffect(on: fresh)) ?? [:]
        let freshSent = fresh.sent
        let freshUsable = (try? await fresh.query("SELECT count(*) FROM customers")) != nil
        let freshOpen = await fresh.transactionStatus == .inTransaction
        _ = try? await fresh.execute("ROLLBACK")
        check("redshift console: …and a connection that hasn’t read them yet sends no SHOW in a transaction, which stays usable",
              untried.isEmpty && freshSent.isEmpty && freshUsable && freshOpen, "\(untried) \(freshSent)")
        await first.close()
        await second.close()
    }

    // MARK: Live

    /// The console's own session on the server: numbered by its process as PG_BACKEND_PID() numbers it, its search path
    /// read, no session option sent as it connected, and an error's SQLSTATE, line and column.
    private static func checkRedshiftLiveConsoleSession(_ console: RelationalConsoleModel, table: String) async {
        let backend = await redshiftConsoleRow(console, "SELECT pg_backend_pid() AS pid;")
        let process = backend?.first.flatMap { $0 }.flatMap { Int($0) }
        check("redshift live console: the console’s session is numbered by its process, as PG_BACKEND_PID() numbers it, and bare names are looked for in its search path",
              process != nil && console.processID == process && console.defaultSchemas.contains("public"),
              "\(console.processID ?? -1) \(String(describing: backend)) \(console.defaultSchemas)")

        let timeout = await redshiftConsoleRow(console, redshiftLiveTimeoutSetting)
        check("redshift live console: a console whose session options were never changed sends none as it connects, so statement_timeout is still the server’s default",
              console.sessionOptions.isEmpty && timeout == ["0", "default"], "\(String(describing: timeout)) \(console.sessionOptions)")

        _ = await runRedshiftConsole(console, "SELECT 1;\nSELECT 2; SELECT * FROM \(table)_missing;")
        let error = console.messages.first { $0.kind == .error }
        check("redshift live console: an error names its SQLSTATE, the statement’s line, and the column the server points at, counted along the script’s line",
              error?.header == "Error 42P01, Line 2, column 25", redshiftConsoleOutput(console))
    }

    /// Redshift's notices: a leader-node function (now()) beside a table gets an INFO naming it, shown as its text before
    /// the error it explains, whose header names its SQLSTATE and the statement's line.
    private static func checkRedshiftLiveConsoleNotices(_ console: RelationalConsoleModel, table: String) async {
        _ = await runRedshiftConsole(console, "SELECT count(*) FROM \(table);\nSELECT now(), id FROM \(table);")
        let info = console.messages.firstIndex { $0.kind == .text && $0.header == nil && $0.text == "Function \"now()\" not supported." }
        let error = console.messages.firstIndex { $0.kind == .error && $0.header == "Error 0A000, Line 2" }
        check("redshift live console: a leader-node function beside a table gets Redshift’s INFO, shown as its text before the error it explains, whose header names its SQLSTATE and line",
              console.lastRun?.outcome == .failed && info != nil && error != nil && (info ?? .max) < (error ?? .min), redshiftConsoleOutput(console))
    }

    /// Literals as Redshift reads them, a backslash escaping the character after it: a quote after a backslash doesn't
    /// end a string, so a semicolon after it doesn't end the statement; a parameter's value is bound as typed; and
    /// Execute Procedure's CALL, written from the procedure's arguments as SHOW PROCEDURES lists them, passes its values
    /// whole.
    private static func checkRedshiftLiveConsoleLiterals(_ console: RelationalConsoleModel, support: RedshiftDialect, database: String, procedure: String) async {
        _ = await runRedshiftConsole(console, #"SELECT 'a\';b' AS v;"# + "\n" + #"SELECT 'c\\d' AS w;"#)
        let values = console.results.map { $0.rows.first?.first ?? nil }
        check("redshift live console: a quote after a backslash doesn’t end a string, so the semicolon after it doesn’t end the statement, and a doubled backslash is one",
              console.lastRun?.outcome == .succeeded && values == ["a';b", #"c\d"#], "\(values) " + redshiftConsoleOutput(console))

        let typed = #"it's \ bound"#
        console.parameterPrompt = { names, _ in names == [":note"] ? [":note": typed] : nil }
        _ = await runRedshiftConsole(console, "SELECT CAST(:note AS varchar(100)) AS note;")
        console.parameterPrompt = nil
        let bound = console.results.first?.rows.first?.first ?? nil
        check("redshift live console: a :name parameter’s value is bound as typed, its quote and backslash untouched",
              console.lastRun?.outcome == .succeeded && bound == typed, redshiftConsoleOutput(console))

        let create = """
            CREATE OR REPLACE PROCEDURE public.\(procedure)(n int, note varchar)
            AS $$
            BEGIN
              RAISE INFO 'got % %', n, note;
            END;
            $$ LANGUAGE plpgsql;
            """
        _ = await runRedshiftConsole(console, create)
        let created = console.lastRun?.outcome == .succeeded
        let routine = RelationalRoutine(database: database, schema: "public", name: procedure, kind: .procedure, arguments: "integer, character varying",
                                        language: "plpgsql")
        let parameters = RedshiftConsoleScripts.procedureParameters(routine.arguments)
        let call = support.executeScript(for: routine, parameters: parameters, arguments: ["$1": .value("7"), "$2": .value(#"it's \ done"#)])
        _ = await runRedshiftConsole(console, call)
        let raised = console.messages.contains { $0.kind == .text && $0.header == nil && $0.text == #"got 7 it's \ done"# }
        check("redshift live console: Execute Procedure’s CALL passes a value with a quote and a backslash whole, and the procedure’s RAISE INFO shows as its text alone, without where in the procedure it was raised",
              created && console.lastRun?.outcome == .succeeded && raised, call + " | " + redshiftConsoleOutput(console))
        _ = await runRedshiftConsole(console, "DROP PROCEDURE public.\(procedure)(int, varchar);")
    }

    /// Auto-commit off: VACUUM runs with no BEGIN before it (Redshift refuses it in a transaction block, as the stand-in's
    /// server does); an UPDATE begins a transaction that Roll Back undoes, run on its own or after a VACUUM in the same
    /// run; and TRUNCATE, which commits the transaction it runs in, runs with no BEGIN before it either, and isn't sent
    /// while a transaction is open. With auto-commit on, in a transaction the script begins itself, TRUNCATE commits it,
    /// and the console shows none open.
    private static func checkRedshiftLiveConsoleTransactions(_ console: RelationalConsoleModel, table: String, note: String) async {
        console.setAutoCommit(false)
        _ = await runRedshiftConsole(console, "VACUUM \(table);")
        let vacuumed = console.lastRun?.outcome == .succeeded && console.transactionStatus == .idle
        check("redshift live console: with auto-commit off, VACUUM runs with no BEGIN before it, which the server would refuse in a transaction block",
              vacuumed, redshiftConsoleOutput(console))

        _ = await runRedshiftConsole(console, "UPDATE \(table) SET note = 'changed' WHERE id = 1;")
        let began = console.lastRun?.outcome == .succeeded && console.transactionStatus == .inTransaction
        let updated = redshiftConsoleOutput(console)
        await redshiftConsoleRollBack(console)
        let kept = await redshiftConsoleRow(console, "SELECT note FROM \(table) WHERE id = 1;")
        await redshiftConsoleRollBack(console)
        check("redshift live console: …an UPDATE begins a transaction, which Roll Back undoes",
              began && kept == [note] && console.transactionStatus == .idle, updated + " \(String(describing: kept))")

        _ = await runRedshiftConsole(console, "VACUUM \(table);\nUPDATE \(table) SET note = 'changed again' WHERE id = 1;")
        let together = console.lastRun?.outcome == .succeeded && console.transactionStatus == .inTransaction
        let togetherOutput = redshiftConsoleOutput(console)
        await redshiftConsoleRollBack(console)
        let keptAgain = await redshiftConsoleRow(console, "SELECT note FROM \(table) WHERE id = 1;")
        await redshiftConsoleRollBack(console)
        check("redshift live console: …and in one run, an UPDATE after a VACUUM begins a transaction too, which Roll Back undoes",
              together && keptAgain == [note] && console.transactionStatus == .idle, togetherOutput + " \(String(describing: keptAgain))")

        _ = await runRedshiftConsole(console, "TRUNCATE \(table);")
        let truncated = console.lastRun?.outcome == .succeeded && console.transactionStatus == .idle
        let truncateOutput = redshiftConsoleOutput(console)
        _ = await runRedshiftConsole(console, "INSERT INTO \(table) VALUES (2, 'kept');")
        let opened = console.lastRun?.outcome == .succeeded && console.transactionStatus == .inTransaction
        _ = await runRedshiftConsole(console, "TRUNCATE \(table);")
        let refused = console.problem?.hasPrefix("TRUNCATE commits the transaction it runs in") == true && console.transactionStatus == .inTransaction
        let refusedOutput = redshiftConsoleOutput(console)
        let inserted = await redshiftConsoleRow(console, "SELECT count(*) FROM \(table);")
        await redshiftConsoleRollBack(console)
        console.setAutoCommit(true)
        let count = await redshiftConsoleRow(console, "SELECT count(*) FROM \(table);")
        check("redshift live console: …and TRUNCATE runs with no BEGIN before it either", truncated && count == ["0"],
              truncateOutput + " \(String(describing: count))")
        check("redshift live console: …but isn’t sent while a transaction is open, which it would commit: the row inserted in it stays until Roll Back undoes it",
              opened && refused && inserted == ["1"] && count == ["0"], refusedOutput + " \(String(describing: inserted)) \(String(describing: count))")

        _ = await runRedshiftConsole(console, "BEGIN;\nINSERT INTO \(table) VALUES (3, 'kept');\nTRUNCATE \(table);")
        let committed = console.lastRun?.outcome == .succeeded && console.transactionStatus == .idle
        let commitOutput = redshiftConsoleOutput(console)
        await redshiftConsoleRollBack(console)
        check("redshift live console: …and with auto-commit on, TRUNCATE in a transaction the script began itself commits it, after which the console shows no transaction open",
              committed, commitOutput)
    }

    /// Session options on the console's own session: none sent when none were changed, a reconnect included; a time
    /// limit applied goes out as SET, SHOW reads it back, and a reconnected session gets it again; and the same for the
    /// query group, a quote and a backslash in its name kept, and the result cache, the group cleared with RESET.
    private static func checkRedshiftLiveConsoleOptions(_ console: RelationalConsoleModel) async {
        let renewed = await redshiftConsoleReconnect(console)
        let untouched = await redshiftConsoleRow(console, redshiftLiveTimeoutSetting)
        check("redshift live console: a console whose session options were never changed sends none when it reconnects either",
              renewed && console.sessionOptions.isEmpty && untouched == ["0", "default"], "\(String(describing: untouched)) \(console.connectionState)")

        let limited = redshiftConsoleOptions(console.sessionOptions, setting: RedshiftConsoleOptions.statementTimeout, to: .number(45_000))
        _ = await redshiftConsoleApply(console, limited)
        let set = await redshiftConsoleRow(console, redshiftLiveTimeoutSetting)
        let shown = console.sessionOptionsInEffect[RedshiftConsoleOptions.statementTimeout]
        check("redshift live console: a time limit applied goes out as SET statement_timeout on the console’s session, which keeps exactly the options applied, and SHOW reads it back",
              console.problem == nil && console.sessionOptions == limited && set == ["45000", "session"] && shown == .number(45_000),
              "\(String(describing: set)) \(console.sessionOptionsInEffect) \(console.problem ?? "")")

        let reconnected = await redshiftConsoleReconnect(console)
        let again = await redshiftConsoleRow(console, redshiftLiveTimeoutSetting)
        check("redshift live console: …a reconnected console sends it again on its new session", reconnected && again == ["45000", "session"],
              "\(String(describing: again)) \(console.connectionState)")

        let group = #"pug's \ group"#
        let unset = await redshiftConsoleRow(console, "SHOW query_group;")
        let grouped = RedshiftConsoleOptions.setting(queryGroup: group, in: redshiftConsoleOptions(console.sessionOptions, setting: RedshiftConsoleOptions.resultCache,
                                                                                                to: .flag(false)))
        _ = await redshiftConsoleApply(console, grouped)
        let groupShown = console.sessionOptionsInEffect[RedshiftConsoleOptions.queryGroup]
        let cacheShown = console.sessionOptionsInEffect[RedshiftConsoleOptions.resultCache]
        check("redshift live console: a query group goes out as SET query_group, a quote and a backslash in its name kept, the result cache as SET enable_result_cache_for_session, and SHOW reads both back",
              unset == ["unset"] && console.problem == nil && groupShown == .choice(group) && cacheShown == .flag(false),
              "\(String(describing: unset)) \(console.sessionOptionsInEffect) \(console.problem ?? "")")

        let regrouped = await redshiftConsoleReconnect(console)
        let groupAgain = await redshiftConsoleRow(console, "SHOW query_group;")
        let cacheAgain = await redshiftConsoleRow(console, "SHOW enable_result_cache_for_session;")
        check("redshift live console: …a reconnected console sends them again", regrouped && groupAgain == [group] && cacheAgain == ["off"],
              "\(String(describing: groupAgain)) \(String(describing: cacheAgain))")

        let cleared = RedshiftConsoleOptions.setting(queryGroup: "", in: redshiftConsoleOptions(console.sessionOptions, setting: RedshiftConsoleOptions.resultCache,
                                                                                                to: .flag(true)))
        _ = await redshiftConsoleApply(console, cleared)
        check("redshift live console: …and clearing the query group sends RESET query_group, after which SHOW’s unset reads back as none",
              console.problem == nil && console.sessionOptionsInEffect[RedshiftConsoleOptions.queryGroup] == .choice("")
                  && console.sessionOptionsInEffect[RedshiftConsoleOptions.resultCache] == .flag(true),
              "\(console.sessionOptionsInEffect) \(console.problem ?? "")")
    }

    /// Stop asks the server to cancel the running statement, which ends at once as stopped, the session kept; and a time
    /// limit applied ends a statement that runs past it. The slow statement is every row of four catalogs against each
    /// other, which Redshift's leader node runs for minutes; the 45-second limit the options left in force is the
    /// backstop should Stop fail.
    private static func checkRedshiftLiveConsoleStop(_ console: RelationalConsoleModel) async {
        let slow = "SELECT count(*) FROM pg_class a, pg_class b, pg_class c, pg_class d;"
        let process = console.processID
        let clock = ContinuousClock()
        console.script = slow
        console.runAll()
        let running = await waitFor(10) { console.isBusy }
        try? await Task.sleep(for: .seconds(1))
        let asked = clock.now
        console.stop()
        let ended = await waitFor(20) { !console.isBusy }
        let took = asked.duration(to: clock.now)
        let outcome = console.lastRun?.outcome
        let stopOutput = redshiftConsoleOutput(console)
        if !ended { _ = await waitFor(60) { !console.isBusy } }
        let after = await redshiftConsoleRow(console, "SELECT pg_backend_pid() AS pid;")
        let same = process != nil && console.processID == process && after == [process.map { String($0) }]
        check("redshift live console: Stop asks the server to cancel the running statement, which ends at once as stopped, and the console’s session goes on",
              running && ended && outcome == .stopped && took < .seconds(10) && same && console.transactionStatus == .idle,
              "\(took) \(String(describing: outcome)) \(String(describing: after)) \(stopOutput)")

        _ = await redshiftConsoleApply(console, redshiftConsoleOptions(console.sessionOptions, setting: RedshiftConsoleOptions.statementTimeout, to: .number(500)))
        let started = clock.now
        _ = await runRedshiftConsole(console, slow)
        let limitTook = started.duration(to: clock.now)
        let timedOut = console.lastRun?.outcome == .failed && console.messages.contains { $0.kind == .error }
        let limitOutput = redshiftConsoleOutput(console)
        _ = await redshiftConsoleApply(console, redshiftConsoleOptions(console.sessionOptions, setting: RedshiftConsoleOptions.statementTimeout, to: .number(0)))
        let cleared = await redshiftConsoleRow(console, redshiftLiveTimeoutSetting)
        check("redshift live console: a time limit applied ends a statement that runs longer with the server’s error, and putting it back to none sends SET statement_timeout TO 0",
              timedOut && limitTook < .seconds(10) && cleared == ["0", "session"] && console.problem == nil,
              "\(limitTook) \(String(describing: cleared)) \(limitOutput)")
    }

    /// statement_timeout as the console's session has it, and where its value came from: "default" when nothing set it,
    /// "session" after a SET.
    private static let redshiftLiveTimeoutSetting = "SELECT setting, source FROM pg_settings WHERE name = 'statement_timeout';"

    // MARK: Helpers

    /// Runs a script in a console and waits for the run to end; false when it didn't in time.
    private static func runRedshiftConsole(_ console: RelationalConsoleModel, _ script: String) async -> Bool {
        console.script = script
        console.runAll()
        try? await Task.sleep(for: .milliseconds(30))
        return await waitFor(30) { !console.isBusy && console.lastRun != nil }
    }

    /// The first row of what a statement run in the console gives; nil when the run failed or gave no rows.
    private static func redshiftConsoleRow(_ console: RelationalConsoleModel, _ sql: String) async -> [String?]? {
        guard await runRedshiftConsole(console, sql), console.lastRun?.outcome == .succeeded else { return nil }
        return console.results.last?.rows.first
    }

    /// Rolls back a transaction the console has open, and waits until it's done.
    private static func redshiftConsoleRollBack(_ console: RelationalConsoleModel) async {
        guard console.hasOpenTransaction else { return }
        console.rollBack()
        _ = await waitFor(10) { !console.isBusy && console.transactionStatus == .idle }
    }

    /// Applies session options in the console, and waits until it's done; false when it wasn't in time.
    private static func redshiftConsoleApply(_ console: RelationalConsoleModel, _ options: [RelationalSessionOption]) async -> Bool {
        let applied = OSAllocatedUnfairLock(initialState: false)
        Task {
            await console.apply(options)
            applied.withLock { $0 = true }
        }
        return await waitFor(20) { applied.withLock { $0 } }
    }

    /// Reconnects the console, and waits until its new session is ready; false when it wasn't in time.
    private static func redshiftConsoleReconnect(_ console: RelationalConsoleModel) async -> Bool {
        let process = console.processID
        console.reconnect()
        return await waitFor(20) { console.processID != nil && console.processID != process && console.connectionState == .ready && !console.isBusy }
    }

    /// The options with one of them set to `value`, the others kept.
    private static func redshiftConsoleOptions(_ options: [RelationalSessionOption], setting id: String, to value: RelationalSessionOption.Value)
        -> [RelationalSessionOption] {
        options.filter { $0.id != id } + [RelationalSessionOption(id: id, value: value)]
    }

    /// A console's messages, for a check's detail.
    private static func redshiftConsoleOutput(_ console: RelationalConsoleModel) -> String {
        console.messages.map { ($0.header.map { $0 + ": " } ?? "") + $0.text }.joined(separator: " | ")
    }
}

/// A made-up Redshift connection on a server that doesn't have enable_result_cache_for_session, as another deployment or
/// release mightn't: its SHOW goes on as the SHOW of a setting the made-up account doesn't know, which gets 42704 and,
/// in a transaction, fails it. What's sent is kept for the checks.
nonisolated final class RedshiftConsoleMissingSettingConnection: RelationalConnection {
    private let inner: any RelationalConnection
    private let log = OSAllocatedUnfairLock<[String]>(initialState: [])

    init(_ inner: any RelationalConnection) {
        self.inner = inner
    }

    /// What was sent, oldest first.
    var sent: [String] { log.withLock { $0 } }

    func clearSent() {
        log.withLock { $0 = [] }
    }

    var database: String { inner.database }

    var transactionStatus: RelationalTransactionStatus {
        get async { await inner.transactionStatus }
    }

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        log.withLock { $0.append(sql) }
        let missing = sql == "SHOW " + RedshiftConsoleOptions.resultCache
        return inner.run(missing ? "SHOW puggledb_missing_setting" : sql, parameters: parameters, options: options)
    }

    func cancel() async {
        await inner.cancel()
    }

    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async {
        await inner.setMessageHandler(handler)
    }

    func close() async {
        await inner.close()
    }
}
#endif
