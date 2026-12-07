import Foundation
import PuggleDBKit

/// What SQLite adds to the shared console: scripts read one statement at a time (`SQLiteDialect.statements(in:)`), SQLite's
/// errors in its own words ("Error 2067 (SQLITE_CONSTRAINT_UNIQUE), Line 3"), read-only refusals, the statements that
/// can't run inside a transaction, templates and snippets, and saved queries as SQLite's.
///
/// A SQLite database is a file on this Mac: a console's connection has no number on a server, no session options and no
/// client statistics, and SQLite has no batches, script commands or stored procedures. Those shared commands are hidden
/// in SQLite windows (`sqliteConsoleUnusedCommands`). Every connection sees every attached database, so a console moves
/// to another one without a statement: the database it's on is where its explorer and completions look first.
nonisolated extension SQLiteDialect: RelationalConsoleSupport {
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

    /// SQLite has no script commands.
    var scriptCommandsName: String? { nil }

    func batchesAroundRun(options: [RelationalSessionOption], checkingSyntax: Bool) -> (before: [String], after: [String]) { ([], []) }

    var syntaxCheckRefusal: String? {
        "A SQLite console has no Check Syntax: nothing was run. Use Run Statement or Run All to run the script."
    }

    func mustRunOutsideTransaction(_ batch: String) -> Bool {
        SQLiteConsoleScripts.mustRunOutsideTransaction(batch, dialect: self)
    }

    /// The status is SQLite's own autocommit flag (sqlite3_get_autocommit), read after each statement.
    var serverReportsTransactionStatus: Bool { true }

    func readOnlyRefusal(forBatch batch: String) -> (message: String, range: NSRange)? {
        readOnlyRefusal(batch).map { ($0, NSRange(location: 0, length: (batch as NSString).length)) }
    }

    // MARK: Messages

    func describe(_ message: RelationalMessage, place: RelationalConsoleMessagePlace) -> (header: String?, text: String)? {
        SQLiteConsoleScripts.describe(message, place: place)
    }

    // MARK: The connection

    func processID(of connection: any RelationalConnection) -> Int? { nil }

    /// Every connection sees every attached database: there's nothing to move to.
    func useDatabaseStatement(_ database: String, server: (any RelationalSession)?) -> String? { nil }

    /// SQLite has no schemas inside a database: names are looked for in the database itself (the catalog's one schema,
    /// named "").
    func defaultSchemas(on connection: any RelationalConnection) async -> [String] { [""] }

    func clientCounters(of connection: any RelationalConnection) async -> RelationalClientCounters? { nil }

    /// SQLite's result columns say which table's column they come from themselves.
    func columnOrigins(ofFirstResultOf batch: String, on connection: any RelationalConnection) async -> [RelationalColumnOrigin?]? { nil }

    // MARK: Session options

    /// A connection's settings are the connection's own (foreign keys, the busy timeout), set as it opens.
    func applySessionOptions(_ options: [RelationalSessionOption], on connection: any RelationalConnection) async throws {}

    func sessionOptionsInEffect(on connection: any RelationalConnection) async throws -> [String: RelationalSessionOption.Value] { [:] }

    // MARK: Editing help

    func signatureHelp(in text: String, cursor: Int, catalog: RelationalCompletionCatalog) -> RelationalSignatureHelp? { nil }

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
        SQLiteConsoleTemplates.builtIn
    }

    var snippets: [RelationalConsoleSnippet] {
        SQLiteConsoleTemplates.snippets.map {
            RelationalConsoleSnippet(id: $0.id, title: $0.title, folder: $0.folder, shortcut: $0.shortcut, summary: $0.summary,
                                     surroundsSelection: $0.surroundsSelection)
        }
    }

    func expand(_ snippet: RelationalConsoleSnippet, selection: String, indentation: String) -> RelationalSnippetExpansion {
        guard let found = SQLiteConsoleTemplates.snippets.first(where: { $0.id == snippet.id }) else {
            return RelationalSnippetExpansion(text: "", placeholders: [], finalRange: NSRange(location: 0, length: 0))
        }
        return MySQLConsoleSnippets.expand(found.body, selection: selection, indentation: indentation)
    }

    // MARK: Procedures

    /// SQLite has no stored procedures.
    func procedureParameters(of routine: RelationalRoutine, session: any RelationalSession) async throws -> [RelationalProcedureParameter] { [] }

    func executeScript(for routine: RelationalRoutine, parameters: [RelationalProcedureParameter], arguments: [String: RelationalProcedureArgument]) -> String {
        ""
    }

    // MARK: The library and Query Code

    func queryBody(_ text: String) -> QueryBody { .sqlite(text) }

    var queryBodyKind: QueryBody.Kind { .sqlite }

    func scriptText(of body: QueryBody) -> String? {
        if case .sqlite(let sql) = body { sql } else { nil }
    }

    var queryCodeLanguages: [RelationalCodeLanguage] { SQLiteConsoleScripts.queryCodeLanguages }

    func queryCode(sql: String, parameters: [RelationalParameter], connection: SavedConnection, database: String, language: String) -> String? {
        SQLiteConsoleScripts.queryCode(sql: sql, parameters: parameters, connection: connection, language: language)
    }
}

// MARK: - Words

extension RelationalConsoleWords {
    /// SQLite's: every statement runs on its own, on this Mac, and a plan is estimated, or measured behind a savepoint.
    static let sqlite = RelationalConsoleWords(
        unit: "statement", units: "statements", session: "Connection", sessionHelp: "The console’s own connection to the database file",
        templateParameter: "<table_name, , orders>",
        procedureValues: "SQLite has no stored procedures.", procedureScript: "The statements it runs", planMenu: "Plan",
        planHelp: "Show the Estimated Plan of the Selection or the Statement at the Cursor (⇧⌘E), or Its Actual Plan (⌥⇧⌘E)",
        noPlan: "Show the estimated plan of the selection or the statement at the cursor (⇧⌘E), or its actual plan (⌥⇧⌘E), to see which "
            + "tables SQLite scans and which indexes it uses. An actual plan runs the statement behind a savepoint that’s rolled back to. "
            + "A console’s own EXPLAIN QUERY PLAN shows here too.",
        noPlanYet: "Show a statement’s estimated plan (⇧⌘E), or run it for its actual plan (⌥⇧⌘E), to see how SQLite runs it.",
        estimatedPlan: "Estimated Plan", actualPlan: "Actual Plan")
}

// MARK: - Scripts

/// Reads console scripts a statement at a time, and says what SQLite's messages mean.
nonisolated enum SQLiteConsoleScripts {
    /// A statement as the console's batch: sent once, its lines the script's own. `offset` and `firstLine` place a
    /// statement read from part of a script in the whole script.
    static func batch(_ statement: SQLStatement, offset: Int, firstLine: Int) -> RelationalConsoleBatch {
        let startLine = firstLine + statement.line - 1
        let lineCount = statement.text.reduce(1) { $1 == "\n" || $1 == "\r\n" ? $0 + 1 : $0 }
        let lines = (0..<lineCount).map { RelationalConsoleLineOrigin(file: nil, line: startLine + $0, scriptLine: startLine + $0) }
        let range = NSRange(location: statement.range.location + offset, length: statement.range.length)
        return RelationalConsoleBatch(text: statement.text, range: range, startLine: startLine, repeatCount: 1, stopsOnError: false, lines: lines)
    }

    /// The line (from 1) a UTF-16 place in a text is on.
    static func line(at location: Int, in text: NSString) -> Int {
        guard location > 0 else { return 1 }
        var line = 1
        let prefix = text.substring(to: min(location, text.length))
        for character in prefix where character == "\n" || character == "\r\n" { line += 1 }
        return line
    }

    /// Statements SQLite refuses inside a transaction (VACUUM, ATTACH and DETACH), and those that begin or end one: a
    /// console's open transaction doesn't go before them.
    static func mustRunOutsideTransaction(_ batch: String, dialect: SQLiteDialect) -> Bool {
        let text = batch as NSString
        let leading = Array(dialect.tokens(in: batch).lazy.filter { $0.kind != .comment }.prefix(3).map { text.substring(with: $0.range).uppercased() })
        guard let first = leading.first else { return false }
        switch first {
        case "VACUUM", "ATTACH", "DETACH", "BEGIN", "COMMIT", "END", "SAVEPOINT", "RELEASE":
            return true
        case "ROLLBACK":
            return !leading.contains("TO")
        default:
            return false
        }
    }

    /// "Error 2067 (SQLITE_CONSTRAINT_UNIQUE), Line 3" over SQLite's sentence; the line is the statement's first, since
    /// SQLite names none.
    static func describe(_ message: RelationalMessage, place: RelationalConsoleMessagePlace) -> (header: String?, text: String)? {
        var text = message.message
        if let detail = message.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty, !text.contains(detail) { text += "\n" + detail }
        guard let number = message.number else { return (nil, text) }
        let kind = switch message.severity {
        case .error: "Error"
        case .warning: "Warning"
        default: "Note"
        }
        var header = "\(kind) \(number)"
        if !message.code.isEmpty { header += " (\(message.code))" }
        header += ", Line \(place.scriptLine ?? place.batchStartLine)"
        return (header, text)
    }

    /// The languages Query Code writes a SQLite query in.
    static var queryCodeLanguages: [RelationalCodeLanguage] {
        SQLiteQueryCode.Language.allCases.map { RelationalCodeLanguage(id: $0.rawValue, title: $0.displayName) }
    }

    /// A query as a program in a language, opening the connection's file (and its attached databases) its way; nil for
    /// a language Query Code doesn't write for SQLite.
    static func queryCode(sql: String, parameters: [RelationalParameter], connection: SavedConnection, language: String) -> String? {
        guard let profile = connection.sqlite, let language = SQLiteQueryCode.Language(rawValue: language) else { return nil }
        return SQLiteQueryCode.generate(sql: sql, parameters: parameters, profile: profile, language: language)
    }
}
