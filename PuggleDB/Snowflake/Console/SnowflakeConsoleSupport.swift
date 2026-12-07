import Foundation
import PuggleDBKit

/// What Snowflake adds to the shared console: scripts read a statement at a time (`SnowflakeDialect.statements(in:)`, a
/// Snowflake Scripting block and a `$$` body being one), Snowflake's errors in its own words ("Error 002003 (42S02), Line
/// 3"; "No active warehouse" with what to do), read-only refusals, Parameter Info for Snowflake's functions, CALL for a
/// procedure, templates and snippets, and saved queries as Snowflake's.
///
/// Each console has a Snowflake session of its own, whose warehouse, role, database and schema the toolbar's pickers
/// change with USE. Snowflake has no batches, script commands, client statistics or syntax check, so those shared commands
/// are hidden in its windows (`SnowflakeWindowController.unusedSharedCommands`).
nonisolated extension SnowflakeDialect: RelationalConsoleSupport {
    // MARK: Scripts

    func readScript(_ script: String, range: NSRange?, options: RelationalConsoleScriptOptions) throws -> RelationalConsoleScript {
        let text = script as NSString
        let whole = range ?? NSRange(location: 0, length: text.length)
        let part = text.substring(with: whole)
        let startLine = SQLiteConsoleScripts.line(at: whole.location, in: text)
        let batches = statements(in: part).map { statement in
            SQLiteConsoleScripts.batch(statement, offset: whole.location, firstLine: startLine)
        }
        return RelationalConsoleScript(batches: batches, notes: [])
    }

    func readBatch(at location: Int, in script: String, options: RelationalConsoleScriptOptions) throws -> RelationalConsoleScript? {
        guard let statement = statement(at: location, in: script) else { return nil }
        return RelationalConsoleScript(batches: [SQLiteConsoleScripts.batch(statement, offset: 0, firstLine: 1)], notes: [])
    }

    /// Snowflake has no script commands.
    var scriptCommandsName: String? { nil }

    func batchesAroundRun(options: [RelationalSessionOption], checkingSyntax: Bool) -> (before: [String], after: [String]) { ([], []) }

    var syntaxCheckRefusal: String? {
        "Snowflake has no Check Syntax: nothing was run. Use Run Statement or Run All to run the script."
    }

    /// Statements that begin or end a transaction: a console's open transaction doesn't go before them.
    func mustRunOutsideTransaction(_ batch: String) -> Bool {
        let text = batch as NSString
        let first = tokens(in: batch).lazy.filter { $0.kind != .comment }.first.map { text.substring(with: $0.range).uppercased() }
        return ["BEGIN", "START", "COMMIT", "ROLLBACK"].contains(first ?? "")
    }

    func readOnlyRefusal(forBatch batch: String) -> (message: String, range: NSRange)? {
        readOnlyRefusal(batch).map { ($0, NSRange(location: 0, length: (batch as NSString).length)) }
    }

    // MARK: Messages

    func describe(_ message: RelationalMessage, place: RelationalConsoleMessagePlace) -> (header: String?, text: String)? {
        SnowflakeConsoleScripts.describe(message, place: place)
    }

    // MARK: The connection

    func processID(of connection: any RelationalConnection) -> Int? { nil }

    func useDatabaseStatement(_ database: String, server: (any RelationalSession)?) -> String? {
        "USE DATABASE " + quoteIdentifier(database)
    }

    /// The console's own schema, where Snowflake looks for unqualified names.
    func defaultSchemas(on connection: any RelationalConnection) async -> [String] {
        let schema = await (connection as? any SnowflakeConnection)?.context.schema ?? ""
        return [schema.isEmpty ? "PUBLIC" : schema]
    }

    func clientCounters(of connection: any RelationalConnection) async -> RelationalClientCounters? { nil }

    /// Snowflake's result columns don't say which table they come from.
    func columnOrigins(ofFirstResultOf batch: String, on connection: any RelationalConnection) async -> [RelationalColumnOrigin?]? { nil }

    /// So a cut value's row can't be found again: Load Whole Value isn't offered, and the cut cell's menu says how to see it whole.
    var wholeValueRefusal: String? {
        "Only the first characters were read, and Snowflake’s results don’t say which table column a value comes from, so it can’t be "
            + "read again. To see it whole, choose Kept whole in Settings ▸ Results, then run the query again."
    }

    // MARK: Session options

    /// A session's settings are ALTER SESSION's, run in a console.
    func applySessionOptions(_ options: [RelationalSessionOption], on connection: any RelationalConnection) async throws {}

    func sessionOptionsInEffect(on connection: any RelationalConnection) async throws -> [String: RelationalSessionOption.Value] { [:] }

    // MARK: Editing help

    /// Parameter Info for Snowflake's own functions (`SnowflakeSignatures`).
    func signatureHelp(in text: String, cursor: Int, catalog: RelationalCompletionCatalog) -> RelationalSignatureHelp? {
        SnowflakeSignatures.signatureHelp(in: text, cursor: cursor).map {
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

    func templates(for session: (any RelationalSession)?) -> [RelationalConsoleTemplate] {
        SnowflakeConsoleTemplates.builtIn
    }

    var snippets: [RelationalConsoleSnippet] {
        SnowflakeConsoleTemplates.snippets.map {
            RelationalConsoleSnippet(id: $0.id, title: $0.title, folder: $0.folder, shortcut: $0.shortcut, summary: $0.summary,
                                     surroundsSelection: $0.surroundsSelection)
        }
    }

    func expand(_ snippet: RelationalConsoleSnippet, selection: String, indentation: String) -> RelationalSnippetExpansion {
        guard let found = SnowflakeConsoleTemplates.snippets.first(where: { $0.id == snippet.id }) else {
            return RelationalSnippetExpansion(text: "", placeholders: [], finalRange: NSRange(location: 0, length: 0))
        }
        return MySQLConsoleSnippets.expand(found.body, selection: selection, indentation: indentation)
    }

    // MARK: Procedures

    /// A procedure's arguments by their types, as SHOW PROCEDURES lists them (Snowflake names them only in the
    /// procedure's body): ARG1, ARG2…
    func procedureParameters(of routine: RelationalRoutine, session: any RelationalSession) async throws -> [RelationalProcedureParameter] {
        SnowflakeConsoleScripts.argumentTypes(routine.arguments).enumerated().map { index, type in
            RelationalProcedureParameter(name: "ARG\(index + 1)", typeName: type)
        }
    }

    /// `CALL DB.SCHEMA.NAME(…);`, each value written as its type's literal.
    func executeScript(for routine: RelationalRoutine, parameters: [RelationalProcedureParameter], arguments: [String: RelationalProcedureArgument]) -> String {
        let values = parameters.map { parameter -> String in
            switch arguments[parameter.name] {
            case .value(let text)?: typedLiteral(text, type: RelationalColumnType(name: parameter.typeName))
            default: "NULL"
            }
        }
        let name = qualifiedName(RelationalObjectRef(database: routine.database, schema: routine.schema, name: routine.name))
        return "CALL " + name + "(" + values.joined(separator: ", ") + ");"
    }

    // MARK: The library and Query Code

    func queryBody(_ text: String) -> QueryBody { .snowflake(text) }

    var queryBodyKind: QueryBody.Kind { .snowflake }

    func scriptText(of body: QueryBody) -> String? {
        if case .snowflake(let sql) = body { sql } else { nil }
    }

    /// Query Code's languages, each with Snowflake's own driver (`SnowflakeQueryCodeSupport`).
    var queryCodeLanguages: [RelationalCodeLanguage] { SnowflakeQueryCodeSupport.languages }

    func queryCode(sql: String, parameters: [RelationalParameter], connection: SavedConnection, database: String, language: String) -> String? {
        SnowflakeQueryCodeSupport.code(sql: sql, parameters: parameters, connection: connection, database: database, language: language)
    }
}

// MARK: - Words

extension RelationalConsoleWords {
    /// Snowflake's: every statement runs on its own, in the console's own Snowflake session.
    static let snowflake = RelationalConsoleWords(
        unit: "statement", units: "statements", session: "Session", sessionHelp: "The console’s own Snowflake session",
        templateParameter: "<table_name, , ORDERS>",
        procedureValues: "Values are written as each argument’s type needs, in the order the procedure takes them.",
        procedureScript: "The CALL it runs", planMenu: "Plan",
        planHelp: "Show the Estimated Plan of the Selection or the Statement at the Cursor (⇧⌘E), or Its Actual Plan (⌥⇧⌘E)",
        noPlan: "Show the estimated plan of the selection or the statement at the cursor (⇧⌘E), or its actual plan (⌥⇧⌘E), to see how Snowflake runs it.",
        noPlanYet: "Show a statement’s estimated plan (⇧⌘E), or run it for its actual plan (⌥⇧⌘E), to see how Snowflake runs it.",
        estimatedPlan: "Estimated Plan", actualPlan: "Actual Plan")
}

// MARK: - Scripts

/// What Snowflake's messages mean, and what its procedures take.
nonisolated enum SnowflakeConsoleScripts {
    /// "Error 002003 (42S02), Line 3" over Snowflake's sentence; the line is the statement's first, since Snowflake's
    /// messages name their own line. "No active warehouse" (000606) says what to do.
    static func describe(_ message: RelationalMessage, place: RelationalConsoleMessagePlace) -> (header: String?, text: String)? {
        var text = message.message
        if SnowflakeWords.isNoWarehouse(message) {
            text = SnowflakeWords.noWarehouse
        } else if let detail = message.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty, !text.contains(detail) {
            text += "\n" + detail
        }
        guard let number = message.number else { return (nil, text) }
        let kind = switch message.severity {
        case .error: "Error"
        case .warning: "Warning"
        default: "Note"
        }
        var header = "\(kind) \(SnowflakeError.codeText(number))"
        if !message.code.isEmpty { header += " (\(message.code))" }
        header += ", Line \(place.scriptLine ?? place.batchStartLine)"
        return (header, text)
    }

    /// The types in SHOW PROCEDURES' arguments ("NUMBER, VARCHAR(10)"), split at the top level's commas.
    static func argumentTypes(_ arguments: String) -> [String] {
        var types: [String] = []
        var depth = 0
        var current = ""
        for character in arguments {
            switch character {
            case "(": depth += 1
            case ")": depth -= 1
            case "," where depth == 0:
                types.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
                continue
            default: break
            }
            current.append(character)
        }
        let last = current.trimmingCharacters(in: .whitespaces)
        if !last.isEmpty { types.append(last) }
        return types
    }
}

/// A snippet a Snowflake console inserts: its body with `${n:default}` points to fill in and `$SELECTION` for what was
/// selected.
nonisolated struct SnowflakeConsoleSnippet: Sendable {
    let id: String
    let title: String
    let folder: String
    let shortcut: String
    let summary: String
    let surroundsSelection: Bool
    let body: String
}

/// Snowflake's templates (New Console from Template) and snippets, in Snowflake's SQL.
nonisolated enum SnowflakeConsoleTemplates {
    static let builtIn: [RelationalConsoleTemplate] = [
        RelationalConsoleTemplate(id: "snowflake.table", title: "Create Table", folder: "Tables", summary: "A table with a primary key, which PuggleDB edits rows by.",
                                  text: "CREATE TABLE <table_name, , ORDERS> (\n    ID NUMBER(38,0) AUTOINCREMENT PRIMARY KEY,\n"
                                      + "    <column_name, , NAME> VARCHAR NOT NULL,\n    CREATED_AT TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()\n);\n"),
        RelationalConsoleTemplate(id: "snowflake.table.transient", title: "Create Transient Table", folder: "Tables",
                                  summary: "A table without Fail-safe, for data that can be made again.",
                                  text: "CREATE TRANSIENT TABLE <table_name, , STAGING_ORDERS> (\n    <column_name, , ID> NUMBER,\n    PAYLOAD VARIANT\n);\n"),
        RelationalConsoleTemplate(id: "snowflake.table.clustered", title: "Create Clustered Table", folder: "Tables",
                                  summary: "A large table kept in the order of its clustering key.",
                                  text: "CREATE TABLE <table_name, , EVENTS> (\n    EVENT_DATE DATE,\n    <column_name, , KIND> VARCHAR\n)\nCLUSTER BY (<cluster_key, , EVENT_DATE>);\n"),
        RelationalConsoleTemplate(id: "snowflake.view", title: "Create View", folder: "Views", summary: "A query saved under a name.",
                                  text: "CREATE VIEW <view_name, , OPEN_ORDERS> AS\nSELECT *\nFROM <table_name, , ORDERS>\nWHERE <condition, , STATUS = 'open'>;\n"),
        RelationalConsoleTemplate(id: "snowflake.view.secure", title: "Create Secure View", folder: "Views",
                                  summary: "A view whose definition only its owner sees.",
                                  text: "CREATE SECURE VIEW <view_name, , CUSTOMER_TOTALS> AS\nSELECT <columns, , CUSTOMER_ID, SUM(TOTAL) AS TOTAL>\n"
                                      + "FROM <table_name, , ORDERS>\nGROUP BY <group_by, , CUSTOMER_ID>;\n"),
        RelationalConsoleTemplate(id: "snowflake.sequence", title: "Create Sequence", folder: "Sequences", summary: "Numbers given out in order.",
                                  text: "CREATE SEQUENCE <sequence_name, , ORDER_NUMBERS> START = <start, , 1> INCREMENT = <increment, , 1>;\n"),
        RelationalConsoleTemplate(id: "snowflake.merge", title: "Merge Rows", folder: "Changes", summary: "Rows added, or changed when their key is there already.",
                                  text: "MERGE INTO <table_name, , ORDERS> AS target\nUSING <source, , STAGING_ORDERS> AS source\n"
                                      + "ON target.<key_column, , ID> = source.<key_column, , ID>\nWHEN MATCHED THEN UPDATE SET <assignments, , STATUS = source.STATUS>\n"
                                      + "WHEN NOT MATCHED THEN INSERT (<columns, , ID, STATUS>) VALUES (<values, , source.ID, source.STATUS>);\n"),
        RelationalConsoleTemplate(id: "snowflake.timetravel", title: "Rows as They Were", folder: "Time Travel",
                                  summary: "A table’s rows at an earlier moment, within its Time Travel period.",
                                  text: "SELECT *\nFROM <table_name, , ORDERS>\nAT(OFFSET => -<seconds, , 3600>);\n"),
        RelationalConsoleTemplate(id: "snowflake.flatten", title: "Rows from an Array", folder: "Semi-Structured Data",
                                  summary: "An array’s elements as rows (LATERAL FLATTEN).",
                                  text: "SELECT t.<key_column, , ID>, f.value\nFROM <table_name, , ORDERS> t,\nLATERAL FLATTEN(input => t.<column_name, , PAYLOAD>:<path, , items>) f;\n"),
        RelationalConsoleTemplate(id: "snowflake.block", title: "Snowflake Scripting Block", folder: "Scripting",
                                  summary: "Statements with variables, run as one.",
                                  text: "DECLARE\n    <variable, , total> NUMBER DEFAULT 0;\nBEGIN\n    SELECT COUNT(*) INTO :<variable, , total> FROM <table_name, , ORDERS>;\n"
                                      + "    RETURN <variable, , total>;\nEND;\n"),
    ]

    static let snippets: [SnowflakeConsoleSnippet] = [
        SnowflakeConsoleSnippet(id: "select", title: "SELECT", folder: "Queries", shortcut: "sel", summary: "Rows from a table, filtered and limited.",
                                surroundsSelection: false, body: "SELECT ${1:*}\nFROM ${2:table_name}\nWHERE ${3:condition}\nLIMIT ${4:100};$0"),
        SnowflakeConsoleSnippet(id: "insert", title: "INSERT", folder: "Changes", shortcut: "ins", summary: "A row added to a table.",
                                surroundsSelection: false, body: "INSERT INTO ${1:table_name} (${2:columns})\nVALUES (${3:values});$0"),
        SnowflakeConsoleSnippet(id: "update", title: "UPDATE", folder: "Changes", shortcut: "upd", summary: "Rows changed in a table.",
                                surroundsSelection: false, body: "UPDATE ${1:table_name}\nSET ${2:column} = ${3:value}\nWHERE ${4:condition};$0"),
        SnowflakeConsoleSnippet(id: "delete", title: "DELETE", folder: "Changes", shortcut: "del", summary: "Rows deleted from a table.",
                                surroundsSelection: false, body: "DELETE FROM ${1:table_name}\nWHERE ${2:condition};$0"),
        SnowflakeConsoleSnippet(id: "transaction", title: "Transaction", folder: "Changes", shortcut: "tran", summary: "The selection in a transaction.",
                                surroundsSelection: true, body: "BEGIN;\n$SELECTION$0\nCOMMIT;"),
        SnowflakeConsoleSnippet(id: "usewarehouse", title: "USE WAREHOUSE", folder: "Session", shortcut: "usew", summary: "The warehouse statements run on.",
                                surroundsSelection: false, body: "USE WAREHOUSE ${1:warehouse_name};$0"),
    ]
}
