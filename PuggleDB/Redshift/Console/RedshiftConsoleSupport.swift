import Foundation
import PuggleDBKit

/// What Amazon Redshift adds to the shared console: scripts read a statement at a time (`RedshiftDialect.statements(in:)`,
/// a procedure's or function's `$$` body staying whole in its CREATE); Redshift's messages in its own words, the INFO
/// notices it sends before an error first, and the error's header with its line and, where Redshift points at a place,
/// its column along the script's line ("Error 42703, Line 3, column 15"); read-only refusals; for a manual commit, the
/// statements its BEGIN doesn't go before, a BEGIN again before a later statement once Redshift says the one before
/// ended the transaction (VACUUM, or the script's own COMMIT), and TRUNCATE refused while the console's transaction is
/// open, since it would commit it; the session options (`RedshiftConsoleOptions`); Parameter Info for Redshift's
/// functions and the catalog's; Execute Procedure…'s CALL, its arguments named as SHOW PARAMETERS (or PG_PROC_INFO)
/// gives them; templates and snippets; and saved queries as Redshift's.
///
/// Each console has a Redshift session of its own, connected to one database: choosing another database connects anew
/// (`useDatabaseStatement` is nil). Redshift has no batches, script commands, client statistics or syntax check, so
/// those shared commands are hidden in its windows (`RedshiftWindowController.unusedSharedCommands`). What consoles take
/// from Settings, Query Code's language, the Session Options sheet's entry point and connection failures are in
/// `RedshiftAppSettings.swift`.
nonisolated extension RedshiftDialect: RelationalConsoleSupport {
    // MARK: Scripts

    /// A statement to a batch, each with its lines. Redshift runs the statements of one request as one transaction block,
    /// where VACUUM, CREATE DATABASE and external tables' DDL fail, so none is sent with another.
    func readScript(_ script: String, range: NSRange?, options: RelationalConsoleScriptOptions) throws -> RelationalConsoleScript {
        let text = script as NSString
        let start = min(max(range?.location ?? 0, 0), text.length)
        let end = min(range.map(NSMaxRange) ?? text.length, text.length)
        let whole = NSRange(location: start, length: max(end - start, 0))
        let firstLine = SQLiteConsoleScripts.line(at: whole.location, in: text)
        let batches = statements(in: text.substring(with: whole)).map { statement in
            SQLiteConsoleScripts.batch(statement, offset: whole.location, firstLine: firstLine)
        }
        return RelationalConsoleScript(batches: batches, notes: [])
    }

    func readBatch(at location: Int, in script: String, options: RelationalConsoleScriptOptions) throws -> RelationalConsoleScript? {
        guard let statement = statement(at: location, in: script) else { return nil }
        return RelationalConsoleScript(batches: [SQLiteConsoleScripts.batch(statement, offset: 0, firstLine: 1)], notes: [])
    }

    /// Redshift has no script commands.
    var scriptCommandsName: String? { nil }

    /// No option is sent around a run: the session's options stay on its connection.
    func batchesAroundRun(options: [RelationalSessionOption], checkingSyntax: Bool) -> (before: [String], after: [String]) { ([], []) }

    /// Redshift reads a statement only to run it.
    var syntaxCheckRefusal: String? {
        "Redshift can’t check a script without running it, so nothing was run. To have Redshift read a statement without running it, "
            + "show its estimated plan (⇧⌘E)."
    }

    /// The statements Redshift runs only outside a transaction block (VACUUM, CREATE and DROP DATABASE, CREATE EXTERNAL
    /// TABLE, CREATE LIBRARY, COPY JOB, ALTER TABLE APPEND and ALTER COLUMN TYPE, ALTER DATABASE's isolation level),
    /// those that commit the one they're in (TRUNCATE), and those that begin or end one themselves: a manual commit's
    /// BEGIN doesn't go before them (`RedshiftDialect.mustRunOutsideTransactionBlock`, on `RedshiftDDLTransactions`).
    func mustRunOutsideTransaction(_ batch: String) -> Bool {
        mustRunOutsideTransactionBlock(batch)
    }

    /// The status is ReadyForQuery's, which Redshift sends after every statement.
    var serverReportsTransactionStatus: Bool { true }

    /// TRUNCATE, which commits the transaction it runs in (`RedshiftConsoleScripts.openTransactionRefusal(_:dialect:)`).
    func openTransactionRefusal(forBatch batch: String) -> String? {
        RedshiftConsoleScripts.openTransactionRefusal(batch, dialect: self)
    }

    /// The refusal, at the first statement refused; the whole batch when only another reading of it finds one (a
    /// statement that would hide in a string or a comment).
    func readOnlyRefusal(forBatch batch: String) -> (message: String, range: NSRange)? {
        guard let message = readOnlyRefusal(batch) else { return nil }
        let refused = statements(in: batch).first { readOnlyRefusal($0.text) != nil }
        return (message, refused?.range ?? NSRange(location: 0, length: (batch as NSString).length))
    }

    // MARK: Messages

    func describe(_ message: RelationalMessage, place: RelationalConsoleMessagePlace) -> (header: String?, text: String)? {
        RedshiftConsoleScripts.describe(message, place: place)
    }

    // MARK: The connection

    /// The session's process ID (`PG_BACKEND_PID()`), as running queries, locks and the system tables name it.
    func processID(of connection: any RelationalConnection) -> Int? {
        (connection as? any RedshiftConnection).map { Int($0.processID) }
    }

    /// A Redshift session reaches one database: a console moved to another connects to it anew.
    func useDatabaseStatement(_ database: String, server: (any RelationalSession)?) -> String? { nil }

    /// The schemas of the session's search path (`SHOW search_path`), once, as the console connects: `$user` (a schema
    /// named after the user, when there is one) is left out. `public` when Redshift doesn't say.
    func defaultSchemas(on connection: any RelationalConnection) async -> [String] {
        guard let result = try? await connection.query("SHOW search_path"), let path = result.rows.first?.first ?? nil else { return ["public"] }
        return RedshiftConsoleScripts.searchPathSchemas(path, caseSensitive: isCaseSensitiveIdentifier)
    }

    /// Redshift has no client statistics.
    func clientCounters(of connection: any RelationalConnection) async -> RelationalClientCounters? { nil }

    /// A cut value's row can't be found again for certain (`wholeValueRefusal`).
    func columnOrigins(ofFirstResultOf batch: String, on connection: any RelationalConnection) async -> [RelationalColumnOrigin?]? { nil }

    /// Redshift doesn't enforce primary keys, so a key may name several rows: Load Whole Value isn't offered, and the cut
    /// cell's menu says how to see the value whole.
    var wholeValueRefusal: String? {
        "Only the first characters were read, and Redshift doesn’t enforce primary keys, so the row this value comes from can’t be "
            + "found again for certain. To see it whole, choose Kept whole in Settings ▸ Results, then run the query again."
    }

    // MARK: Session options

    /// Each option's SET or RESET, a statement at a time (`RedshiftConsoleOptions.statements(for:)`).
    func applySessionOptions(_ options: [RelationalSessionOption], on connection: any RelationalConnection) async throws {
        for statement in RedshiftConsoleOptions.statements(for: options) {
            _ = try await connection.execute(statement)
        }
    }

    /// The query group, the time limit and the result cache, as SHOW gives them; while a transaction is open, only the
    /// SHOWs that worked on the connection before are sent (`RedshiftConsoleOptions.inEffect`).
    func sessionOptionsInEffect(on connection: any RelationalConnection) async throws -> [String: RelationalSessionOption.Value] {
        await RedshiftConsoleOptions.inEffect(on: connection)
    }

    // MARK: Editing help

    /// Parameter Info for Redshift's own functions and the catalog's functions and procedures (`RedshiftSQLSignatures`).
    func signatureHelp(in text: String, cursor: Int, catalog: RelationalCompletionCatalog) -> RelationalSignatureHelp? {
        parameterInfo(in: text, cursor: cursor, catalog: catalog).map {
            RelationalSignatureHelp(label: $0.label, parameterRanges: $0.parameterRanges, activeParameter: $0.activeParameter, summary: $0.summary)
        }
    }

    /// Template parameters are written `<name, type, default>`, as every SQL kind's templates write them.
    func templateParameters(in text: String) -> [RelationalTemplateParameter] {
        SQLServerTemplates.parameters(in: text).map {
            RelationalTemplateParameter(name: $0.name, type: $0.type, defaultValue: $0.defaultValue, count: $0.ranges.count)
        }
    }

    func fillingTemplate(_ text: String, values: [String: String]) -> String {
        SQLServerTemplates.replacingParameters(in: text, values: values)
    }

    /// Every template works on a provisioned cluster and a Serverless workgroup alike.
    func templates(for session: (any RelationalSession)?) -> [RelationalConsoleTemplate] {
        RedshiftConsoleTemplates.builtIn
    }

    var snippets: [RelationalConsoleSnippet] {
        RedshiftConsoleTemplates.snippets.map {
            RelationalConsoleSnippet(id: $0.id, title: $0.title, folder: $0.folder, shortcut: $0.shortcut, summary: $0.summary,
                                     surroundsSelection: $0.surroundsSelection)
        }
    }

    func expand(_ snippet: RelationalConsoleSnippet, selection: String, indentation: String) -> RelationalSnippetExpansion {
        guard let found = RedshiftConsoleTemplates.snippets.first(where: { $0.id == snippet.id }) else {
            return RelationalSnippetExpansion(text: "", placeholders: [], finalRange: NSRange(location: 0, length: 0))
        }
        return MySQLConsoleSnippets.expand(found.body, selection: selection, indentation: indentation)
    }

    // MARK: Procedures

    /// The arguments a CALL passes, an INOUT one marked as coming back and an OUT one, which a CALL doesn't pass, left
    /// out; OUT and INOUT values come back in the CALL's row. SHOW PROCEDURES lists only the types of the IN and INOUT
    /// ones, so their names and modes are read here with SHOW PARAMETERS, or PG_PROC_INFO where Redshift refuses it
    /// (`RedshiftCatalogReader.parameters(of:session:)`): one query, which a Serverless workgroup bills, sent only when
    /// Execute Procedure… asks. Arguments that declare their names already, or none at all, need no read. When the read
    /// is refused or lists other arguments, each is named by its place (`$1`, `$2`…), from the procedure's arguments as
    /// the catalog writes them (`RedshiftConsoleScripts.procedureParameters(_:)`).
    func procedureParameters(of routine: RelationalRoutine, session: any RelationalSession) async throws -> [RelationalProcedureParameter] {
        let listed = RedshiftConsoleScripts.procedureParameters(routine.arguments)
        guard !listed.isEmpty, listed.allSatisfy({ $0.name.hasPrefix("$") }) else { return listed }
        var typed = routine
        typed.arguments = listed.map(\.typeName).joined(separator: ", ")
        guard let read = try? await RedshiftCatalogReader.parameters(of: typed, session: session).items.filter({ $0.mode != .out }),
              read.count == listed.count else {
            return listed
        }
        return zip(read, listed).map { parameter, place in
            RelationalProcedureParameter(name: parameter.name ?? "$\(parameter.position)", typeName: parameter.type?.name ?? place.typeName,
                                         isOutput: parameter.mode == .inOut, outputMode: parameter.mode == .inOut ? "INOUT" : nil,
                                         acceptsEmptyValue: place.acceptsEmptyValue)
        }
    }

    /// `CALL schema.name(…);`, each value written as its type's literal (`RedshiftLiterals.typed`); an INOUT argument
    /// left empty, whose type has no empty value, is NULL.
    func executeScript(for routine: RelationalRoutine, parameters: [RelationalProcedureParameter], arguments: [String: RelationalProcedureArgument]) -> String {
        let values = parameters.map { parameter -> String in
            switch arguments[parameter.name] {
            case .value(let text)?:
                text.isEmpty && !parameter.acceptsEmptyValue ? "NULL" : typedLiteral(text, type: RelationalColumnType(name: parameter.typeName))
            default:
                "NULL"
            }
        }
        let name = qualifiedName(RelationalObjectRef(database: routine.database, schema: routine.schema, name: routine.name))
        return "CALL " + name + "(" + values.joined(separator: ", ") + ");"
    }

    // MARK: The library and Query Code

    func queryBody(_ text: String) -> QueryBody { .redshift(text) }

    var queryBodyKind: QueryBody.Kind { .redshift }

    func scriptText(of body: QueryBody) -> String? {
        if case .redshift(let sql) = body { sql } else { nil }
    }

    /// Query Code's languages (`RedshiftQueryCodeSupport`).
    var queryCodeLanguages: [RelationalCodeLanguage] { RedshiftQueryCodeSupport.languages }

    func queryCode(sql: String, parameters: [RelationalParameter], connection: SavedConnection, database: String, language: String) -> String? {
        RedshiftQueryCodeSupport.code(sql: sql, parameters: parameters, connection: connection, database: database, language: language)
    }
}

// MARK: - Words

extension RelationalConsoleWords {
    /// Redshift's: every statement runs on its own, in the console's own session, which Redshift numbers by its process.
    static let redshift = RelationalConsoleWords(
        unit: "statement", units: "statements", session: "Process",
        sessionHelp: "Redshift’s process ID for the console’s session (PG_BACKEND_PID()), as running queries and locks name it",
        templateParameter: "<table_name, , orders>",
        procedureValues: "Values are written as each argument’s type needs, in the order the procedure takes them. "
            + "INOUT and OUT arguments come back as a row after the call.",
        procedureScript: "The CALL it runs", planMenu: "Plan",
        planHelp: "Show the Estimated Plan of the Selection or the Statement at the Cursor (⇧⌘E), or Its Actual Plan (⌥⇧⌘E)",
        noPlan: "Show the estimated plan of the selection or the statement at the cursor (⇧⌘E), or its actual plan (⌥⇧⌘E), to see how Redshift runs it.",
        noPlanYet: "Show a statement’s estimated plan (⇧⌘E), or run it for its actual plan (⌥⇧⌘E), to see how Redshift runs it.",
        estimatedPlan: "Estimated Plan", actualPlan: "Actual Plan")
}

// MARK: - Scripts

/// What Redshift's messages say, the session's search path, and the arguments a procedure takes.
nonisolated enum RedshiftConsoleScripts {
    /// Redshift's own words: an INFO or NOTICE (a procedure's RAISE INFO, or what Redshift explains before an error, such
    /// as each leader-node function it can't run on a table) is its text alone, so it reads beside the error that
    /// follows it; a warning or an error has a header with its SQLSTATE and the script's line ("Error 42P01, Line 3"),
    /// with the column when the error points at a character of a statement sent as the script has it ("Line 3, column
    /// 15", as PuggleDB's PostgreSQL console gives them), and the procedure it came from. Redshift's detail follows its
    /// message, and its hint follows that. Where in a stored procedure an error was raised (its context, a line for each
    /// level, innermost first) comes last, after "Where: ", the levels apart by " ← ", as PuggleDB's PostgreSQL console
    /// shows it; a notice or a warning leaves it out, so a RAISE INFO reads as what it says.
    static func describe(_ message: RelationalMessage, place: RelationalConsoleMessagePlace) -> (header: String?, text: String)? {
        var text = message.message
        if let detail = message.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty, !text.contains(detail) {
            text += "\n" + detail
        }
        if let hint = message.hint?.trimmingCharacters(in: .whitespacesAndNewlines), !hint.isEmpty {
            text += "\nHint: " + hint
        }
        let kind: String
        switch message.severity {
        case .info, .notice: return (nil, text)
        case .warning: kind = "Warning"
        case .error: kind = "Error"
        }
        if message.severity == .error, let context = message.context?.trimmingCharacters(in: .whitespacesAndNewlines), !context.isEmpty {
            text += "\nWhere: " + context.replacingOccurrences(of: "\n", with: " ← ")
        }
        var header = message.code.isEmpty ? kind : kind + " " + message.code
        header += ", Line \(place.scriptLine ?? place.batchStartLine)"
        if place.scriptLine != nil, let column = place.scriptColumn { header += ", column \(column)" }
        if let procedure = message.procedure?.trimmingCharacters(in: .whitespaces), !procedure.isEmpty {
            header += ", in " + procedure
        }
        return (header, text)
    }

    /// Why a manual commit's open transaction keeps a TRUNCATE from being sent: Redshift commits the transaction a TRUNCATE
    /// runs in (dg/r_TRUNCATE.html), and with it the changes the person meant to commit or roll back themselves. DELETE
    /// FROM empties the table inside the transaction instead. Nil for other statements: those Redshift runs only outside
    /// a transaction block (VACUUM, CREATE DATABASE…) get its own refusal, 25001.
    static func openTransactionRefusal(_ batch: String, dialect: RedshiftDialect) -> String? {
        let text = batch as NSString
        var words = dialect.tokens(in: batch).filter { $0.kind != .comment && text.substring(with: $0.range) != ";" }[...]
        guard let first = words.first, text.substring(with: first.range).uppercased() == "TRUNCATE", RedshiftDDLTransactions.commitsOnItsOwn(batch),
              !RedshiftDDLTransactions.runsAlone(batch) else { return nil }
        words = words.dropFirst()
        if let table = words.first, text.substring(with: table.range).uppercased() == "TABLE" { words = words.dropFirst() }
        let delete = if let start = words.first, let end = words.last {
            "DELETE FROM " + text.substring(with: NSRange(location: start.range.location, length: NSMaxRange(end.range) - start.range.location))
        } else {
            "DELETE FROM"
        }
        return "TRUNCATE commits the transaction it runs in, so it would commit this console’s open transaction and every change in it. "
            + "Commit or roll back first, or use \(delete) to empty the table inside the transaction."
    }

    /// The schemas of a search path as SHOW gives it (`$user, public`, `sales, "Mixed Case"`): `$user` left out, a quoted
    /// name as written, a bare one folded to lower case unless the session keeps names' case.
    static func searchPathSchemas(_ path: String, caseSensitive: Bool = false) -> [String] {
        topLevelParts(of: path).compactMap { part in
            let name: String
            if part.count >= 2, part.hasPrefix("\""), part.hasSuffix("\"") {
                name = String(part.dropFirst().dropLast()).replacingOccurrences(of: "\"\"", with: "\"")
            } else {
                name = caseSensitive ? part : part.lowercased()
            }
            return name.isEmpty || name == "$user" ? nil : name
        }
    }

    /// The arguments a CALL passes, from the procedure's arguments as the catalog writes them: a type alone, as SHOW
    /// PROCEDURES lists them ("character varying, timestamp without time zone"), or `[name] [mode] type` or
    /// `[mode] [name] type` (mode IN, OUT or INOUT), apart at the top level's commas. An unnamed argument is named by
    /// its place, as its body names it: `$1`, `$2`…
    static func procedureParameters(_ arguments: String) -> [RelationalProcedureParameter] {
        var parameters: [RelationalProcedureParameter] = []
        for (index, declaration) in topLevelParts(of: arguments).enumerated() {
            var words = declarationWords(declaration)
            var mode = "IN"
            if let place = words.prefix(2).firstIndex(where: { ["IN", "OUT", "INOUT"].contains($0.uppercased()) }), words.count > place + 1 {
                mode = words[place].uppercased()
                words.remove(at: place)
            }
            guard !words.isEmpty, mode != "OUT" else { continue }
            var name = "$\(index + 1)"
            if words.count > 1, !startsTypeName(words) {
                name = unquoted(words.removeFirst())
            }
            let type = words.joined(separator: " ")
            parameters.append(RelationalProcedureParameter(name: name, typeName: type, isOutput: mode == "INOUT", outputMode: mode == "INOUT" ? "INOUT" : nil,
                                                           acceptsEmptyValue: acceptsEmptyValue(type)))
        }
        return parameters
    }

    // MARK: Reading

    /// The parts of a list between its top level's commas (outside parentheses and quotes), trimmed, empty ones left out.
    static func topLevelParts(of list: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var depth = 0
        var quote: Character?
        for character in list {
            if let open = quote {
                if character == open { quote = nil }
            } else {
                switch character {
                case "\"", "'": quote = character
                case "(": depth += 1
                case ")": depth = max(depth - 1, 0)
                case "," where depth == 0:
                    parts.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
                    current = ""
                    continue
                default: break
                }
            }
            current.append(character)
        }
        parts.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
        return parts.filter { !$0.isEmpty }
    }

    /// A declaration's words: apart at spaces outside quotes and parentheses, so `"order id" numeric(10, 2)` is two.
    private static func declarationWords(_ declaration: String) -> [String] {
        var words: [String] = []
        var current = ""
        var depth = 0
        var quoted = false
        for character in declaration {
            if character == "\"" { quoted.toggle() }
            if !quoted {
                if character == "(" { depth += 1 }
                if character == ")" { depth = max(depth - 1, 0) }
                if character.isWhitespace, depth == 0 {
                    if !current.isEmpty { words.append(current) }
                    current = ""
                    continue
                }
            }
            current.append(character)
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    /// Whether the words are a type alone whose name is several words ("double precision", "character varying(20)",
    /// "timestamp without time zone"), rather than a name and a type.
    private static func startsTypeName(_ words: [String]) -> Bool {
        let first = words[0].lowercased()
        let second = words[1].lowercased()
        switch first {
        case "double": return second == "precision"
        case "character", "char", "national", "nchar": return second.hasPrefix("varying") || second.hasPrefix("character")
        case "timestamp", "time": return second == "with" || second == "without"
        case "binary": return second.hasPrefix("varying")
        default: return false
        }
    }

    /// A quoted name as written, `""` read as `"`; a bare one as it is.
    private static func unquoted(_ word: String) -> String {
        guard word.count >= 2, word.hasPrefix("\""), word.hasSuffix("\"") else { return word }
        return String(word.dropFirst().dropLast()).replacingOccurrences(of: "\"\"", with: "\"")
    }

    /// Whether an empty value is one of the type's: an empty string is, for the character types; for a number, a date or
    /// a Boolean it isn't, so the sheet waits for a value or NULL.
    private static func acceptsEmptyValue(_ type: String) -> Bool {
        let name = type.lowercased()
        return ["char", "character", "varchar", "character varying", "nchar", "nvarchar", "text", "bpchar", "national character"]
            .contains { name == $0 || name.hasPrefix($0 + "(") || name.hasPrefix($0 + " (") || name.hasPrefix($0 + " varying") }
    }
}

// MARK: - Templates and snippets

/// A snippet a Redshift console inserts: its body with `${n:default}` points to fill in and `$SELECTION` for what was
/// selected.
nonisolated struct RedshiftConsoleSnippet: Sendable {
    let id: String
    let title: String
    let folder: String
    let shortcut: String
    let summary: String
    let surroundsSelection: Bool
    let body: String
}

/// Redshift's templates (New Console from Template) and snippets, in Redshift's SQL: tables with their distribution and
/// sort keys, views that bind late, materialized views, procedures, SQL functions, COPY and UNLOAD with the cluster's
/// default IAM role, VACUUM and ANALYZE, external schemas, read access, and SUPER arrays as rows.
nonisolated enum RedshiftConsoleTemplates {
    static let builtIn: [RelationalConsoleTemplate] = [
        RelationalConsoleTemplate(id: "redshift.table", title: "Create Table", folder: "Tables",
                                  summary: "A table spread across the slices by a key column and kept in the order rows arrive, numbered by an IDENTITY column.",
                                  text: "CREATE TABLE <table_name, , orders> (\n    id BIGINT IDENTITY(1, 1),\n    <key_column, , customer_id> INTEGER NOT NULL,\n"
                                      + "    created_at TIMESTAMP DEFAULT GETDATE()\n)\nDISTSTYLE KEY\nDISTKEY (<key_column, , customer_id>)\nSORTKEY (created_at);\n"),
        RelationalConsoleTemplate(id: "redshift.table.as", title: "Create Table As", folder: "Tables",
                                  summary: "A table made from a query’s rows, with how it’s spread across the slices left to Redshift.",
                                  text: "CREATE TABLE <table_name, , open_orders>\nDISTSTYLE AUTO\nAS\nSELECT *\nFROM <source_table, , orders>\n"
                                      + "WHERE <condition, , status = 'open'>;\n"),
        RelationalConsoleTemplate(id: "redshift.table.temp", title: "Create Temporary Table", folder: "Tables",
                                  summary: "A table for this session only, with another table’s columns and keys.",
                                  text: "CREATE TEMP TABLE <table_name, , staging_orders> (LIKE <source_table, , orders>);\n"),
        RelationalConsoleTemplate(id: "redshift.view", title: "Create View", folder: "Views", summary: "A query saved under a name.",
                                  text: "CREATE VIEW <view_name, , open_orders> AS\nSELECT *\nFROM <table_name, , orders>\nWHERE <condition, , status = 'open'>;\n"),
        RelationalConsoleTemplate(id: "redshift.view.late", title: "Create Late-Binding View", folder: "Views",
                                  summary: "A view that isn’t bound to its tables, so they can be dropped and made again under it, and that can read external tables.",
                                  text: "CREATE VIEW <view_name, , recent_events> AS\nSELECT *\nFROM <table_name, , spectrum.events>\nWITH NO SCHEMA BINDING;\n"),
        RelationalConsoleTemplate(id: "redshift.view.materialized", title: "Create Materialized View", folder: "Views",
                                  summary: "A query’s rows kept as a table, which Redshift refreshes as its tables change.",
                                  text: "CREATE MATERIALIZED VIEW <view_name, , daily_sales>\nAUTO REFRESH YES\nAS\n"
                                      + "SELECT <group_column, , sale_date>, SUM(<amount_column, , amount>) AS total\nFROM <table_name, , sales>\n"
                                      + "GROUP BY <group_column, , sale_date>;\n"),
        RelationalConsoleTemplate(id: "redshift.procedure", title: "Create Procedure", folder: "Procedures",
                                  summary: "A stored procedure in PL/pgSQL, whose RAISE INFO messages show in the console’s messages.",
                                  text: "CREATE OR REPLACE PROCEDURE <procedure_name, , sp_refresh_totals>(<parameter_name, , since> DATE)\nAS $$\nDECLARE\n"
                                      + "    total_rows INTEGER;\nBEGIN\n    DELETE FROM <target_table, , daily_totals> WHERE sale_date >= <parameter_name, , since>;\n"
                                      + "    INSERT INTO <target_table, , daily_totals>\n    SELECT sale_date, SUM(amount)\n    FROM <source_table, , sales>\n"
                                      + "    WHERE sale_date >= <parameter_name, , since>\n    GROUP BY sale_date;\n"
                                      + "    SELECT INTO total_rows COUNT(*) FROM <target_table, , daily_totals> WHERE sale_date >= <parameter_name, , since>;\n"
                                      + "    RAISE INFO 'Refreshed % days', total_rows;\nEND;\n$$ LANGUAGE plpgsql;\n"),
        RelationalConsoleTemplate(id: "redshift.function", title: "Create SQL Function", folder: "Functions",
                                  summary: "A scalar function written as a SELECT, its arguments named by their places: $1, $2…",
                                  text: "CREATE OR REPLACE FUNCTION <function_name, , f_with_tax>(FLOAT, FLOAT)\nRETURNS FLOAT\nSTABLE\nAS $$\n    SELECT $1 * (1 + $2)\n"
                                      + "$$ LANGUAGE sql;\n"),
        RelationalConsoleTemplate(id: "redshift.copy", title: "Load Files from Amazon S3", folder: "Loading and Unloading",
                                  summary: "COPY: rows loaded from the files under a prefix in Amazon S3, with the cluster’s default IAM role.",
                                  text: "COPY <table_name, , orders>\nFROM 's3://<bucket, , my-bucket>/<prefix, , orders/>'\nIAM_ROLE default\n"
                                      + "FORMAT AS <file_format, , PARQUET>;\n"),
        RelationalConsoleTemplate(id: "redshift.unload", title: "Unload to Amazon S3", folder: "Loading and Unloading",
                                  summary: "UNLOAD: a query’s rows written to files under a prefix in Amazon S3, with the cluster’s default IAM role.",
                                  text: "UNLOAD ('SELECT * FROM <table_name, , orders>')\nTO 's3://<bucket, , my-bucket>/<prefix, , exports/orders_>'\nIAM_ROLE default\n"
                                      + "FORMAT AS PARQUET;\n"),
        RelationalConsoleTemplate(id: "redshift.maintenance", title: "Vacuum and Analyze", folder: "Maintenance",
                                  summary: "A table sorted, its deleted rows’ space taken back, and its statistics brought up to date; each runs on its own.",
                                  text: "VACUUM <table_name, , orders>;\nANALYZE <table_name, , orders>;\n"),
        RelationalConsoleTemplate(id: "redshift.external.schema", title: "Create External Schema", folder: "External Data",
                                  summary: "A schema whose tables are files in Amazon S3, described in the AWS Glue Data Catalog.",
                                  text: "CREATE EXTERNAL SCHEMA <schema_name, , spectrum>\nFROM DATA CATALOG\nDATABASE '<catalog_database, , spectrumdb>'\nIAM_ROLE default\n"
                                      + "CREATE EXTERNAL DATABASE IF NOT EXISTS;\n"),
        RelationalConsoleTemplate(id: "redshift.grant.read", title: "Grant Read Access", folder: "Access",
                                  summary: "Reading a schema’s tables, those there now and those made later, for a group, a user or a role (ROLE name).",
                                  text: "GRANT USAGE ON SCHEMA <schema_name, , sales> TO <grantee, , GROUP readers>;\n"
                                      + "GRANT SELECT ON ALL TABLES IN SCHEMA <schema_name, , sales> TO <grantee, , GROUP readers>;\n"
                                      + "ALTER DEFAULT PRIVILEGES IN SCHEMA <schema_name, , sales> GRANT SELECT ON TABLES TO <grantee, , GROUP readers>;\n"),
        RelationalConsoleTemplate(id: "redshift.super.unnest", title: "Rows from a SUPER Array", folder: "Semi-Structured Data",
                                  summary: "A SUPER column’s array elements as rows, each beside its row’s columns.",
                                  text: "SELECT o.<key_column, , id>, item\nFROM <table_name, , orders> AS o, o.<super_column, , items> AS item;\n"),
    ]

    static let snippets: [RedshiftConsoleSnippet] = [
        RedshiftConsoleSnippet(id: "select", title: "SELECT", folder: "Queries", shortcut: "sel", summary: "Rows from a table, filtered and limited.",
                               surroundsSelection: false, body: "SELECT ${1:*}\nFROM ${2:table_name}\nWHERE ${3:condition}\nLIMIT ${4:100};$0"),
        RedshiftConsoleSnippet(id: "cte", title: "WITH … SELECT", folder: "Queries", shortcut: "cte", summary: "A named query used by the query after it.",
                               surroundsSelection: false, body: "WITH ${1:named} AS (\n    ${2:SELECT 1}\n)\nSELECT *\nFROM ${1:named};$0"),
        RedshiftConsoleSnippet(id: "insert", title: "INSERT", folder: "Changes", shortcut: "ins", summary: "A row added to a table.",
                               surroundsSelection: false, body: "INSERT INTO ${1:table_name} (${2:columns})\nVALUES (${3:values});$0"),
        RedshiftConsoleSnippet(id: "update", title: "UPDATE", folder: "Changes", shortcut: "upd", summary: "Rows changed in a table.",
                               surroundsSelection: false, body: "UPDATE ${1:table_name}\nSET ${2:column} = ${3:value}\nWHERE ${4:condition};$0"),
        RedshiftConsoleSnippet(id: "delete", title: "DELETE", folder: "Changes", shortcut: "del", summary: "Rows deleted from a table.",
                               surroundsSelection: false, body: "DELETE FROM ${1:table_name}\nWHERE ${2:condition};$0"),
        RedshiftConsoleSnippet(id: "merge", title: "MERGE", folder: "Changes", shortcut: "mer",
                               summary: "Rows changed where their key is there already, and added where it isn’t.", surroundsSelection: false,
                               body: "MERGE INTO ${1:table_name}\nUSING ${2:source_table} AS source\nON ${1:table_name}.${3:id} = source.${3:id}\n"
                                   + "WHEN MATCHED THEN UPDATE SET ${4:column} = source.${4:column}\n"
                                   + "WHEN NOT MATCHED THEN INSERT (${3:id}, ${4:column}) VALUES (source.${3:id}, source.${4:column});$0"),
        RedshiftConsoleSnippet(id: "case", title: "CASE", folder: "Expressions", shortcut: "case", summary: "A value chosen by conditions.",
                               surroundsSelection: false, body: "CASE\n    WHEN ${1:condition} THEN ${2:value}\n    ELSE ${3:other_value}\nEND$0"),
        RedshiftConsoleSnippet(id: "transaction", title: "Transaction", folder: "Transactions", shortcut: "tran",
                               summary: "The selection run in a transaction, committed at the end.", surroundsSelection: true, body: "BEGIN;\n$SELECTION\nCOMMIT;$0"),
        RedshiftConsoleSnippet(id: "copy", title: "COPY from Amazon S3", folder: "Loading and Unloading", shortcut: "copy",
                               summary: "Rows loaded from files in Amazon S3, with the cluster’s default IAM role.", surroundsSelection: false,
                               body: "COPY ${1:table_name}\nFROM 's3://${2:bucket}/${3:prefix}'\nIAM_ROLE default\nFORMAT AS ${4:PARQUET};$0"),
    ]
}
