import Foundation
import PuggleDBKit

/// What MySQL adds to the shared console: scripts read one statement at a time with `DELIMITER` (`MySQLScript`), the
/// server's errors, warnings and notes in MySQL's own words ("Error 1146 (42S02), Line 3"), read-only refusals
/// (`MySQLStatementSafety`), the statements a manual commit's START TRANSACTION doesn't go before, nor while LOCK TABLES
/// holds table locks it would release, `USE` for the database chooser, the session settings a console runs with
/// (isolation level, safe updates, time limits, checks, `sql_mode`, time zone, and whether warnings are fetched after
/// each statement), Parameter Info (`MySQLParameterInfo`: stored routines' parameters, and the server's own help on its
/// functions), templates and snippets, Execute Procedure (`CALL` with user variables for OUT parameters) and Query Code
/// (`MySQLQueryCode`).
///
/// MySQL has no script commands (`DELIMITER` always works), no batches (every statement is sent on its own), no syntax
/// check without running, and no client statistics: those shared commands are hidden in MySQL windows
/// (`mySQLConsoleUnusedCommands`).
nonisolated extension MySQLDialect: RelationalConsoleSupport {
    // MARK: Scripts

    func readScript(_ script: String, range: NSRange?, options: RelationalConsoleScriptOptions) throws -> RelationalConsoleScript {
        do {
            let read = try MySQLScript(script, range: range, options: scriptOptions)
            return RelationalConsoleScript(batches: read.statements.map(MySQLConsoleScripts.batch), notes: [])
        } catch {
            throw MySQLConsoleScripts.consoleError(error)
        }
    }

    func readBatch(at location: Int, in script: String, options: RelationalConsoleScriptOptions) throws -> RelationalConsoleScript? {
        let read: MySQLScript
        do {
            read = try MySQLScript(script, options: scriptOptions)
        } catch {
            throw MySQLConsoleScripts.consoleError(error)
        }
        guard let statement = read.statement(at: location, in: script) else { return nil }
        return RelationalConsoleScript(batches: [MySQLConsoleScripts.batch(statement)], notes: [])
    }

    /// `DELIMITER` always works, so there's nothing to turn on.
    var scriptCommandsName: String? { nil }

    func batchesAroundRun(options: [RelationalSessionOption], checkingSyntax: Bool) -> (before: [String], after: [String]) { ([], []) }

    /// MySQL can't check a statement without running it, so Check Syntax would run the script for real: it refuses
    /// before anything is sent.
    var syntaxCheckRefusal: String? {
        "MySQL can’t check a statement without running it, so a MySQL console has no Check Syntax. Nothing was sent: use Run Statement or Run All to run the script."
    }

    func mustRunOutsideTransaction(_ batch: String) -> Bool {
        MySQLConsoleScripts.mustRunOutsideTransaction(batch, dialect: self)
    }

    /// The status is the server's status flags on its replies (SERVER_STATUS_IN_TRANS), read from the server again after
    /// an error inside a transaction: a START TRANSACTION is never sent while the server has one open, which it would commit.
    var serverReportsTransactionStatus: Bool { true }

    /// LOCK TABLES and the statements that let its locks go (`MySQLConsoleScripts.tableLocks(after:dialect:)`): a START
    /// TRANSACTION would release them.
    func tableLocks(after batch: String) -> RelationalTableLocks? {
        MySQLConsoleScripts.tableLocks(after: batch, dialect: self)
    }

    /// Explain Analyze begins a transaction (`explainScript(for:analyze:)`), which would release the table locks; Explain
    /// begins none.
    func tableLocksPlanRefusal(forBatch batch: String, analyze: Bool) -> String? {
        explainScript(for: batch, analyze: analyze).first == "START TRANSACTION" ? MySQLConsoleScripts.tableLocksPlanRefusal : nil
    }

    func readOnlyRefusal(forBatch batch: String) -> (message: String, range: NSRange)? {
        MySQLStatementSafety.check(batch, sqlMode: server?.sqlMode ?? "").map { ($0.message, $0.range) }
    }

    // MARK: Messages

    func describe(_ message: RelationalMessage, place: RelationalConsoleMessagePlace) -> (header: String?, text: String)? {
        MySQLConsoleMessages.describe(message, place: place)
    }

    // MARK: The connection

    /// The number the connection's greeting gave, which is the server's (`CONNECTION_ID()`) only where the server keeps it.
    func processID(of connection: any RelationalConnection) -> Int? {
        guard let connection = connection as? any MySQLConnection, connection.keepsConnectionID else { return nil }
        return Int(connection.connectionID)
    }

    func processNote(of connection: any RelationalConnection) -> String? {
        guard let connection = connection as? any MySQLConnection, !connection.keepsConnectionID else { return nil }
        return Self.unknownConnectionNumber
    }

    /// Why a console behind something that numbers connections its own way shows no number for its connection.
    static let unknownConnectionNumber = "PuggleDB can’t be sure which number the server knows this console’s connection by: something in between, "
        + "such as a proxy, may number connections its own way, and the server may know the console by another number from one statement to the "
        + "next. A number shown here could find another client’s connection in Processes, so none is shown."

    func useDatabaseStatement(_ database: String, server: (any RelationalSession)?) -> String? {
        "USE " + quoteIdentifier(database)
    }

    /// MySQL has no schemas inside a database: names are looked for in the database itself (the catalog's one schema,
    /// named "").
    func defaultSchemas(on connection: any RelationalConnection) async -> [String] { [""] }

    func clientCounters(of connection: any RelationalConnection) async -> RelationalClientCounters? { nil }

    /// MySQL's result columns say where they come from themselves (`RelationalColumn.origin`), so there's nothing more
    /// to ask.
    func columnOrigins(ofFirstResultOf batch: String, on connection: any RelationalConnection) async -> [RelationalColumnOrigin?]? { nil }

    // MARK: Session options

    func applySessionOptions(_ options: [RelationalSessionOption], on connection: any RelationalConnection) async throws {
        var session = MySQLConsoleOptions.sessionOptions(from: options)
        // MariaDB has no max_execution_time: its time limit is max_statement_time, in seconds, set after the rest.
        let mariaDBTimeLimit = server?.isMariaDB == true ? session.maxExecutionTimeMs : nil
        if server?.isMariaDB == true { session.maxExecutionTimeMs = nil }
        if let connection = connection as? any MySQLConnection {
            try await connection.apply(session)
            await connection.setFetchesWarnings(MySQLConsoleOptions.fetchesWarnings(in: options))
        } else {
            for statement in session.setStatements { _ = try await connection.execute(statement) }
        }
        if let mariaDBTimeLimit { _ = try await connection.execute(MySQLConsoleOptions.mariaDBTimeLimit(mariaDBTimeLimit)) }
    }

    func sessionOptionsInEffect(on connection: any RelationalConnection) async throws -> [String: RelationalSessionOption.Value] {
        let result = try await connection.query(MySQLConsoleOptions.inEffectSQL(server: server))
        var found = result.rows.first.map { MySQLConsoleOptions.inEffect(columns: result.columns.map(\.name), row: $0) } ?? [:]
        if let connection = connection as? any MySQLConnection {
            found[MySQLConsoleOptions.warnings] = .flag(await connection.fetchesWarnings)
        }
        return found
    }

    // MARK: Editing help

    /// Parameter Info from what the console knows by itself (`MySQLParameterInfo`).
    func signatureHelp(in text: String, cursor: Int, catalog: RelationalCompletionCatalog) -> RelationalSignatureHelp? {
        MySQLParameterInfo.help(in: text, cursor: cursor, catalog: catalog, sqlMode: server?.sqlMode ?? "")
    }

    /// Parameter Info with the server's own help on its functions, and other databases' routines from its catalog.
    @MainActor
    func signatureHelp(in text: String, cursor: Int, catalog: RelationalCompletionCatalog, connection: RelationalOpenConnection) async
        -> RelationalSignatureHelp? {
        await MySQLParameterInfo.help(in: text, cursor: cursor, catalog: catalog, sqlMode: server?.sqlMode ?? "", connection: connection)
    }

    /// Template parameters are written `<name, type, default>`, as the catalog's scripts and every SQL kind's templates
    /// write them (the syntax is read by the same reader as SQL Server's).
    func templateParameters(in text: String) -> [RelationalTemplateParameter] {
        SQLServerTemplates.parameters(in: text).map {
            RelationalTemplateParameter(name: $0.name, type: $0.type, defaultValue: $0.defaultValue, count: $0.ranges.count)
        }
    }

    func fillingTemplate(_ text: String, values: [String: String]) -> String {
        SQLServerTemplates.replacingParameters(in: text, values: values)
    }

    func templates(for session: (any RelationalSession)?) -> [RelationalConsoleTemplate] {
        let server = (session as? any MySQLSession)?.server ?? self.server
        return MySQLConsoleTemplates.builtIn(server: server).map {
            RelationalConsoleTemplate(id: $0.id, title: $0.title, folder: $0.folder, summary: $0.summary, text: $0.text)
        }
    }

    var snippets: [RelationalConsoleSnippet] {
        MySQLConsoleSnippets.builtIn.map {
            RelationalConsoleSnippet(id: $0.id, title: $0.title, folder: $0.folder, shortcut: $0.shortcut, summary: $0.summary,
                                     surroundsSelection: $0.surroundsSelection)
        }
    }

    func expand(_ snippet: RelationalConsoleSnippet, selection: String, indentation: String) -> RelationalSnippetExpansion {
        guard let found = MySQLConsoleSnippets.builtIn.first(where: { $0.id == snippet.id }) else {
            return RelationalSnippetExpansion(text: "", placeholders: [], finalRange: NSRange(location: 0, length: 0))
        }
        return MySQLConsoleSnippets.expand(found.body, selection: selection, indentation: indentation)
    }

    // MARK: Procedures

    func procedureParameters(of routine: RelationalRoutine, session: any RelationalSession) async throws -> [RelationalProcedureParameter] {
        try await MySQLCatalogReader(server: server).parameters(of: routine, session: session).filter { !$0.isReturnValue }.map { parameter in
            RelationalProcedureParameter(name: parameter.name ?? "p\(parameter.position)", typeName: parameter.type, isOutput: parameter.isOutput,
                                         outputMode: parameter.isOutput ? parameter.mode : nil,
                                         acceptsEmptyValue: MySQLConsoleScripts.acceptsEmptyValue(parameter.type))
        }
    }

    /// `CALL` with the values written for their types; OUT and INOUT parameters go through user variables, set first
    /// and selected after the call (MySQL ignores what an OUT parameter is given).
    func executeScript(for routine: RelationalRoutine, parameters: [RelationalProcedureParameter], arguments: [String: RelationalProcedureArgument]) -> String {
        let kitParameters = parameters.enumerated().map { index, parameter in
            MySQLRoutineParameter(position: index + 1, mode: parameter.isOutput ? "INOUT" : "IN", name: parameter.name, type: parameter.typeName)
        }
        var values: [String: String?] = [:]
        for parameter in parameters {
            if case .value(let text) = arguments[parameter.name] { values[parameter.name] = .some(text) } else { values[parameter.name] = .some(nil) }
        }
        let info = MySQLRoutineInfo(routine: routine, parameters: kitParameters)
        return MySQLScripting.callStatements(info, values: values, server: server).map { $0 + ";" }.joined(separator: "\n")
    }

    // MARK: The library and Query Code

    func queryBody(_ text: String) -> QueryBody { .mySQL(text) }

    var queryBodyKind: QueryBody.Kind { .mySQL }

    func scriptText(of body: QueryBody) -> String? {
        if case .mySQL(let sql) = body { sql } else { nil }
    }

    var queryCodeLanguages: [RelationalCodeLanguage] {
        MySQLQueryCode.Language.allCases.map { RelationalCodeLanguage(id: $0.rawValue, title: $0.displayName) }
    }

    func queryCode(sql: String, parameters: [RelationalParameter], connection: SavedConnection, database: String, language: String) -> String? {
        guard let profile = connection.mySQL, let language = MySQLQueryCode.Language(rawValue: language) else { return nil }
        return MySQLQueryCode.generate(sql: sql, parameters: parameters, profile: profile, database: database, language: language)
    }
}

// MARK: - Words

extension RelationalConsoleWords {
    /// MySQL's, Amazon Aurora MySQL's too: every statement is sent on its own, and the server numbers connections.
    static let mySQL = RelationalConsoleWords(
        unit: "statement", units: "statements", session: "Connection", sessionHelp: "The server’s number for the console’s connection (CONNECTION_ID())",
        templateParameter: "<table_name, , orders>",
        procedureValues: "Values are written as each parameter’s type needs. What OUT and INOUT parameters hold after the call shows with its results.",
        procedureScript: "The statements it runs", planMenu: "Explain",
        planHelp: "Explain the Selection, or the Statement at the Cursor (⇧⌘E), or Run It and Measure Each Step (Explain Analyze, ⌥⇧⌘E)",
        noPlan: "Explain the selection or the statement at the cursor (⇧⌘E), or run it and measure each step (Explain Analyze, ⌥⇧⌘E).",
        noPlanYet: "Explain a statement (⇧⌘E), or run it and measure each step (Explain Analyze, ⌥⇧⌘E), to see how the server runs it.",
        estimatedPlan: "Explain", actualPlan: "Explain Analyze")
}

// MARK: - Scripts

/// Reads console scripts with `MySQLScript`: one batch per statement, its delimiter left off, and its errors as the
/// console's.
nonisolated enum MySQLConsoleScripts {
    /// A statement as the console's batch: sent once, its lines the script's own.
    static func batch(_ statement: MySQLScriptStatement) -> RelationalConsoleBatch {
        let lineCount = statement.text.reduce(1) { $1 == "\n" || $1 == "\r\n" ? $0 + 1 : $0 }
        let lines = (0..<lineCount).map { RelationalConsoleLineOrigin(file: nil, line: statement.startLine + $0, scriptLine: statement.startLine + $0) }
        return RelationalConsoleBatch(text: statement.text, range: statement.range, startLine: statement.startLine, repeatCount: 1, stopsOnError: false,
                                      lines: lines)
    }

    /// The Kit's error (a client command PuggleDB doesn't run, a DELIMITER without a delimiter) as the console's.
    static func consoleError(_ error: any Error) -> RelationalConsoleScriptError {
        guard let error = error as? MySQLScriptError else {
            return RelationalConsoleScriptError(message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription,
                                                range: NSRange(location: 0, length: 0), line: 1)
        }
        return RelationalConsoleScriptError(message: error.message, range: error.range, line: error.line)
    }

    /// Statements MySQL commits around by itself (structure changes, accounts, locking tables, the maintenance and
    /// replication statements) and those that begin or end a transaction: a manual commit's START TRANSACTION doesn't go
    /// before them, since it would be committed at once. Temporary tables and RESET PERSIST don't commit.
    static func mustRunOutsideTransaction(_ batch: String, dialect: MySQLDialect) -> Bool {
        let text = batch as NSString
        let leading = Array(dialect.tokens(in: batch).lazy.filter { $0.kind != .comment }.prefix(3).map { text.substring(with: $0.range).uppercased() })
        guard let first = leading.first else { return false }
        let second = leading.count > 1 ? leading[1] : ""
        switch first {
        case "CREATE", "DROP":
            return second != "TEMPORARY"
        case "ALTER", "RENAME", "TRUNCATE", "GRANT", "REVOKE", "LOCK", "UNLOCK", "START", "STOP", "CHANGE", "BEGIN", "COMMIT", "ANALYZE", "OPTIMIZE",
             "REPAIR", "FLUSH", "INSTALL", "UNINSTALL", "XA", "CACHE":
            return true
        case "RESET":
            return second != "PERSIST"
        case "ROLLBACK":
            return !leading.contains("TO")
        case "CHECK":
            return second == "TABLE"
        case "LOAD":
            return second == "INDEX"
        case "SET":
            return second == "PASSWORD" || second == "AUTOCOMMIT" || second == "DEFAULT"
        default:
            return false
        }
    }

    /// What a statement does to its session's table locks, read with the dialect's tokens, so comments, strings and a
    /// compound statement's body don't count. LOCK TABLE or LOCK TABLES takes them, and so does FLUSH TABLES with a list of
    /// tables WITH READ LOCK or FOR EXPORT, whose locks are like LOCK TABLES … READ; UNLOCK TABLE or UNLOCK TABLES lets them
    /// go, and so does the START TRANSACTION or BEGIN [WORK] of a script, since beginning a transaction releases them, on
    /// MySQL (the 8.4 manual's "LOCK TABLES and UNLOCK TABLES Statements" and "FLUSH Statement") and on MariaDB (its "LOCK
    /// TABLES": "starting a transaction always releases all table locks acquired with LOCK TABLES"). FLUSH TABLES WITH READ
    /// LOCK without tables takes the global read lock instead, which START TRANSACTION doesn't release, so it changes
    /// nothing; nor does MariaDB's BEGIN NOT ATOMIC, which begins a compound statement.
    static func tableLocks(after batch: String, dialect: MySQLDialect) -> RelationalTableLocks? {
        // Most statements hold none of the words that matter, and aren't read further.
        guard ["LOCK", "EXPORT", "START", "BEGIN"].contains(where: { batch.range(of: $0, options: .caseInsensitive) != nil }) else { return nil }
        let text = batch as NSString
        var words = dialect.tokens(in: batch).filter { $0.kind != .comment }.map { text.substring(with: $0.range).uppercased() }
        while words.last == ";" { words.removeLast() }
        guard let first = words.first else { return nil }
        let second = words.count > 1 ? words[1] : ""
        switch first {
        case "LOCK":
            return second == "TABLE" || second == "TABLES" ? .taken(note: tableLocksNote(takenBy: "LOCK TABLES")) : nil
        case "UNLOCK":
            return second == "TABLE" || second == "TABLES" ? .released : nil
        case "START":
            return second == "TRANSACTION" ? .released : nil
        case "BEGIN":
            return words.count == 1 || words == ["BEGIN", "WORK"] ? .released : nil
        case "FLUSH":
            var index = 1
            if index < words.count, words[index] == "NO_WRITE_TO_BINLOG" || words[index] == "LOCAL" { index += 1 }
            guard index + 1 < words.count, words[index] == "TABLE" || words[index] == "TABLES", words[index + 1] != "WITH", words[index + 1] != "FOR" else {
                return nil
            }
            if words.suffix(3).elementsEqual(["WITH", "READ", "LOCK"]) { return .taken(note: tableLocksNote(takenBy: "FLUSH TABLES … WITH READ LOCK")) }
            if words.suffix(2).elementsEqual(["FOR", "EXPORT"]) { return .taken(note: tableLocksNote(takenBy: "FLUSH TABLES … FOR EXPORT")) }
            return nil
        default:
            return nil
        }
    }

    /// What a manual commit's run says, once, when it sends no START TRANSACTION because `statement` took table locks.
    static func tableLocksNote(takenBy statement: String) -> String {
        "\(statement) holds table locks that a START TRANSACTION would release, so the statements after it run without a transaction until UNLOCK TABLES."
    }

    /// Why Explain Analyze isn't made while the session holds table locks and has no transaction open.
    static let tableLocksPlanRefusal = "Explain Analyze runs the statement in a transaction that’s rolled back, and its START TRANSACTION would release the "
        + "table locks this session holds. Use Explain, which doesn’t run the statement, or UNLOCK TABLES first."

    /// Types whose empty value isn't one: MySQL would refuse '' for a number or a date in strict mode, or store 0.
    private static let typesNeedingValues: Set<String> = [
        "tinyint", "smallint", "mediumint", "int", "integer", "bigint", "decimal", "numeric", "float", "double", "real", "bit", "bool", "boolean",
        "date", "datetime", "timestamp", "time", "year", "json", "geometry", "point", "linestring", "polygon", "multipoint", "multilinestring",
        "multipolygon", "geometrycollection", "geomcollection",
    ]

    /// Whether an empty value is a value of the type: true for text and binary, false for numbers, dates, JSON and
    /// spatial values.
    static func acceptsEmptyValue(_ typeName: String) -> Bool {
        let base = typeName.lowercased().prefix { $0.isLetter }
        return !typesNeedingValues.contains(String(base))
    }
}

// MARK: - Messages

/// MySQL's messages as the console shows them: errors, warnings and notes with their number (and an error's SQLSTATE)
/// and the script's line of the statement, then PuggleDB's advice on a line of its own ("Hint: …", as the sheets and
/// PostgreSQL's console show theirs) where the Kit has some (a privilege the account lacks, the binary log refusing a
/// function, local files turned off); the client's own notes as their text.
nonisolated enum MySQLConsoleMessages {
    static func describe(_ message: RelationalMessage, place: RelationalConsoleMessagePlace) -> (header: String?, text: String)? {
        var text = message.message
        if let hint = message.hint?.trimmingCharacters(in: .whitespacesAndNewlines), !hint.isEmpty, !text.contains(hint) { text += "\nHint: " + hint }
        guard let number = message.number else { return (nil, text) }
        let kind = switch message.severity {
        case .error: "Error"
        case .warning: "Warning"
        default: "Note"
        }
        var header = "\(kind) \(number)"
        if message.isError, !message.code.isEmpty, message.code != String(number) { header += " (\(message.code))" }
        let line = statementLine(of: message).map { place.batchStartLine + $0 - 1 } ?? place.scriptLine ?? place.batchStartLine
        header += ", Line \(line)"
        return (header, text)
    }

    /// The line a syntax error points at in its statement ("… near 'FRM t' at line 2"), from 1.
    static func statementLine(of message: RelationalMessage) -> Int? {
        guard message.number == 1064, let range = message.message.range(of: " at line ", options: .backwards) else { return nil }
        let digits = message.message[range.upperBound...].prefix { $0.isNumber }
        return Int(digits).flatMap { $0 > 0 ? $0 : nil }
    }
}

// MARK: - Session options

/// MySQL's session settings as the shared console keeps them, both ways, and what's in effect on a session. A setting
/// left to the server (no isolation level, no time limit, no `sql_mode` or time zone of the console's own) isn't in the
/// list, so it's never sent.
nonisolated enum MySQLConsoleOptions {
    static let warnings = "SHOW WARNINGS"
    static let isolationLevel = "TRANSACTION ISOLATION LEVEL"
    static let safeUpdates = "sql_safe_updates"
    static let maxExecutionTime = "max_execution_time"
    static let foreignKeyChecks = "foreign_key_checks"
    static let uniqueChecks = "unique_checks"
    static let sqlMode = "sql_mode"
    static let timeZone = "time_zone"

    /// What a console's own connection reads to show the settings in effect.
    static let inEffectSQL = """
        SELECT @@SESSION.transaction_isolation AS transaction_isolation, @@SESSION.sql_safe_updates AS sql_safe_updates, \
        @@SESSION.max_execution_time AS max_execution_time, @@SESSION.foreign_key_checks AS foreign_key_checks, \
        @@SESSION.unique_checks AS unique_checks, @@SESSION.sql_mode AS sql_mode, @@SESSION.time_zone AS time_zone
        """

    /// `inEffectSQL`, or on MariaDB its own names: `tx_isolation` before 11.1, and `max_statement_time` (seconds) read
    /// as milliseconds.
    static func inEffectSQL(server: MySQLServerInfo?) -> String {
        guard let server, server.isMariaDB else { return inEffectSQL }
        return """
            SELECT @@SESSION.\(server.isAtLeast(11, 1) ? "transaction_isolation" : "tx_isolation") AS transaction_isolation, \
            @@SESSION.sql_safe_updates AS sql_safe_updates, CAST(ROUND(@@SESSION.max_statement_time * 1000) AS SIGNED) AS max_execution_time, \
            @@SESSION.foreign_key_checks AS foreign_key_checks, @@SESSION.unique_checks AS unique_checks, @@SESSION.sql_mode AS sql_mode, \
            @@SESSION.time_zone AS time_zone
            """
    }

    /// MariaDB's time limit for a session's statements, every kind of statement (0 for no limit).
    static func mariaDBTimeLimit(_ milliseconds: Int) -> String {
        MySQLSessionOptions.mariaDBTimeLimit(milliseconds)
    }

    /// The settings as the console keeps them.
    static func options(from session: MySQLSessionOptions, fetchesWarnings: Bool) -> [RelationalSessionOption] {
        var options = [RelationalSessionOption(id: warnings, value: .flag(fetchesWarnings))]
        if let level = session.isolationLevel { options.append(RelationalSessionOption(id: isolationLevel, value: .choice(level.rawValue))) }
        options.append(RelationalSessionOption(id: safeUpdates, value: .flag(session.sqlSafeUpdates)))
        if let limit = session.maxExecutionTimeMs { options.append(RelationalSessionOption(id: maxExecutionTime, value: .number(limit))) }
        options.append(RelationalSessionOption(id: foreignKeyChecks, value: .flag(session.foreignKeyChecks)))
        options.append(RelationalSessionOption(id: uniqueChecks, value: .flag(session.uniqueChecks)))
        if let mode = session.sqlMode { options.append(RelationalSessionOption(id: sqlMode, value: .choice(mode))) }
        if let zone = session.timeZone { options.append(RelationalSessionOption(id: timeZone, value: .choice(zone))) }
        return options
    }

    static func sessionOptions(from options: [RelationalSessionOption]) -> MySQLSessionOptions {
        var session = MySQLSessionOptions()
        for option in options {
            switch (option.id, option.value) {
            case (isolationLevel, .choice(let name)): session.isolationLevel = MySQLIsolationLevel(rawValue: name)
            case (safeUpdates, .flag(let on)): session.sqlSafeUpdates = on
            case (maxExecutionTime, .number(let limit)): session.maxExecutionTimeMs = limit
            case (foreignKeyChecks, .flag(let on)): session.foreignKeyChecks = on
            case (uniqueChecks, .flag(let on)): session.uniqueChecks = on
            case (sqlMode, .choice(let mode)): session.sqlMode = mode
            case (timeZone, .choice(let zone)): session.timeZone = zone
            default: break
            }
        }
        return session
    }

    /// Whether the console fetches the server's warnings after each statement (on unless the options say otherwise).
    static func fetchesWarnings(in options: [RelationalSessionOption]) -> Bool {
        guard let option = options.first(where: { $0.id == warnings }), case .flag(let on) = option.value else { return true }
        return on
    }

    /// A console's settings with what its session has in effect wherever the server says (a script's own SET statements
    /// included).
    static func merged(_ options: [RelationalSessionOption], inEffect: [String: RelationalSessionOption.Value]) -> (MySQLSessionOptions, Bool) {
        var byID = Dictionary(options.map { ($0.id, $0.value) }, uniquingKeysWith: { _, last in last })
        for (id, value) in inEffect { byID[id] = value }
        // A time limit of 0 is no limit at all.
        if byID[maxExecutionTime] == .number(0) { byID[maxExecutionTime] = nil }
        let merged = byID.map { RelationalSessionOption(id: $0.key, value: $0.value) }
        return (sessionOptions(from: merged), fetchesWarnings(in: merged))
    }

    /// The settings in effect from `inEffectSQL`'s row.
    static func inEffect(columns: [String], row: RelationalRow) -> [String: RelationalSessionOption.Value] {
        func value(_ name: String) -> String? {
            columns.firstIndex(of: name).flatMap { row.indices.contains($0) ? row[$0] : nil }
        }
        func flag(_ name: String) -> RelationalSessionOption.Value? {
            value(name).map { .flag($0 == "1" || $0.uppercased() == "ON") }
        }
        var found: [String: RelationalSessionOption.Value] = [:]
        if let level = value("transaction_isolation") {
            found[isolationLevel] = .choice(level.replacingOccurrences(of: "-", with: " ").uppercased())
        }
        found[safeUpdates] = flag("sql_safe_updates")
        if let limit = value("max_execution_time").flatMap({ Int($0) }) { found[maxExecutionTime] = .number(limit) }
        found[foreignKeyChecks] = flag("foreign_key_checks")
        found[uniqueChecks] = flag("unique_checks")
        if let mode = value("sql_mode") { found[sqlMode] = .choice(mode) }
        if let zone = value("time_zone") { found[timeZone] = .choice(zone) }
        return found
    }
}
