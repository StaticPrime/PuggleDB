import Foundation
import PuggleDBKit

/// What SQL Server adds to the shared console: scripts read into GO batches with script commands (`SQLServerScript`),
/// messages in SQL Server's own form ("Msg 208, Level 16, State 1, Line 3", the line being the script's), Parameter
/// Info, templates and snippets, the SET options a console's session runs with, client statistics, Execute Procedure
/// and Query Code.
nonisolated extension SQLServerDialect: RelationalConsoleSupport {
    // MARK: Scripts

    func readScript(_ script: String, range: NSRange?, options: RelationalConsoleScriptOptions) throws -> RelationalConsoleScript {
        try SQLServerConsoleScripts.read(script, range: range, options: options, dialect: self)
    }

    func readBatch(at location: Int, in script: String, options: RelationalConsoleScriptOptions) throws -> RelationalConsoleScript? {
        try SQLServerConsoleScripts.batch(at: location, in: script, options: options, dialect: self)
    }

    var scriptCommandsName: String? { "script commands" }

    func batchesAroundRun(options: [RelationalSessionOption], checkingSyntax: Bool) -> (before: [String], after: [String]) {
        var session = SQLServerConsoleOptions.sessionOptions(from: options)
        if checkingSyntax { session.parseOnly = true }
        return (session.beforeRunStatements, session.afterRunStatements)
    }

    func mustRunOutsideTransaction(_ batch: String) -> Bool {
        SQLServerConsoleScripts.mustRunOutsideTransaction(batch, dialect: self)
    }

    func readOnlyRefusal(forBatch batch: String) -> (message: String, range: NSRange)? {
        SQLServerStatementSafety.check(batch: batch).map { ($0.message, $0.range) }
    }

    // MARK: Messages

    func describe(_ message: RelationalMessage, place: RelationalConsoleMessagePlace) -> (header: String?, text: String)? {
        SQLServerConsoleMessages.describe(message, place: place)
    }

    // MARK: The connection

    func processID(of connection: any RelationalConnection) -> Int? {
        (connection as? any SQLServerConnection)?.processID
    }

    func useDatabaseStatement(_ database: String, server: (any RelationalSession)?) -> String? {
        let info = (server as? any SQLServerSession)?.server ?? self.server
        guard info?.isAzureSQLDatabase != true else { return nil }
        return "USE " + TSQLConsoleText.bracketed(database)
    }

    func defaultSchemas(on connection: any RelationalConnection) async -> [String] {
        let schema = (try? await connection.query("SELECT SCHEMA_NAME()"))?.rows.first.flatMap { $0.first ?? nil }
        guard let schema, !schema.isEmpty else { return ["dbo"] }
        return schema == "dbo" ? ["dbo"] : [schema, "dbo"]
    }

    func clientCounters(of connection: any RelationalConnection) async -> RelationalClientCounters? {
        guard let connection = connection as? any SQLServerConnection else { return nil }
        let statistics = await connection.clientStatistics
        return RelationalClientCounters(
            roundTrips: statistics.roundTrips, packetsSent: statistics.packetsSent, packetsReceived: statistics.packetsReceived,
            bytesSent: statistics.bytesSent, bytesReceived: statistics.bytesReceived, selectStatements: statistics.selectStatements,
            rowsSelected: statistics.rowsSelected, changeStatements: statistics.changeStatements, rowsChanged: statistics.rowsChanged,
            transactions: statistics.transactions, serverTime: statistics.serverTime, totalTime: statistics.totalTime)
    }

    func columnOrigins(ofFirstResultOf batch: String, on connection: any RelationalConnection) async -> [RelationalColumnOrigin?]? {
        guard let result = try? await connection.query(SQLServerConsoleOptions.describeFirstResultSQL, parameters: [RelationalParameter(name: "@tsql", value: batch)]),
              !result.rows.isEmpty else { return nil }
        func value(_ row: RelationalRow, _ name: String) -> String? {
            result.columns.firstIndex { $0.name == name }.flatMap { row.indices.contains($0) ? row[$0] : nil }
        }
        return result.rows.map { row in
            guard let database = value(row, "source_database"), let schema = value(row, "source_schema"), let table = value(row, "source_table"),
                  let column = value(row, "source_column") else { return nil }
            return RelationalColumnOrigin(object: RelationalObjectRef(database: database, schema: schema, name: table), column: column)
        }
    }

    // MARK: Session options

    func sessionOptions(from data: Data?) -> [RelationalSessionOption] {
        let saved = data.flatMap { try? JSONDecoder().decode(SQLServerSessionOptions.self, from: $0) } ?? SQLServerSessionOptions()
        return SQLServerConsoleOptions.options(from: saved)
    }

    func sessionOptionsData(_ options: [RelationalSessionOption]) -> Data? {
        try? JSONEncoder().encode(SQLServerConsoleOptions.sessionOptions(from: options))
    }

    func setStatements(for options: [RelationalSessionOption]) -> [String] {
        let session = SQLServerConsoleOptions.sessionOptions(from: options)
        return session.setStatements + session.beforeRunStatements.map { $0 + "  -- around each run" }
    }

    func applySessionOptions(_ options: [RelationalSessionOption], on connection: any RelationalConnection) async throws {
        let session = SQLServerConsoleOptions.sessionOptions(from: options)
        if let connection = connection as? any SQLServerConnection {
            try await connection.apply(session)
        } else {
            _ = try await connection.execute(session.setStatements.joined(separator: "\n"))
        }
    }

    func sessionOptionsInEffect(on connection: any RelationalConnection) async throws -> [String: RelationalSessionOption.Value] {
        let result = try await connection.query(SQLServerConsoleOptions.inEffectSQL)
        guard let row = result.rows.first else { return [:] }
        return SQLServerConsoleOptions.inEffect(columns: result.columns.map(\.name), row: row)
    }

    func applicationDefaults(_ options: [RelationalSessionOption]) -> (options: [RelationalSessionOption], note: String)? {
        var changed = options
        for index in changed.indices where changed[index].id == "ARITHABORT" { changed[index].value = .flag(false) }
        return (changed, "Applications usually connect with ARITHABORT off, and SQL Server keeps a plan for each setting: a query that’s fast "
            + "here can be slow in the application. Matching the application turns ARITHABORT off.")
    }

    // MARK: Editing help

    func signatureHelp(in text: String, cursor: Int, catalog: RelationalCompletionCatalog) -> RelationalSignatureHelp? {
        guard let help = SQLServerSignatures.signatureHelp(in: text, cursor: cursor, catalog: catalog) else { return nil }
        let signature = help.signature
        var label = signature.name + (signature.isProcedure ? (signature.parameters.isEmpty ? "" : " ") : "(")
        var ranges: [NSRange] = []
        for (index, parameter) in signature.parameters.enumerated() {
            if index > 0 { label += ", " }
            ranges.append(NSRange(location: (label as NSString).length, length: (parameter.text as NSString).length))
            label += parameter.text
        }
        if !signature.isProcedure {
            label += ")"
            if let returns = signature.returns, !returns.isEmpty { label += " → " + returns }
        }
        return RelationalSignatureHelp(label: label, parameterRanges: ranges, activeParameter: help.activeParameter, summary: signature.summary)
    }

    func templateParameters(in text: String) -> [RelationalTemplateParameter] {
        SQLServerTemplates.parameters(in: text).map {
            RelationalTemplateParameter(name: $0.name, type: $0.type, defaultValue: $0.defaultValue, count: $0.ranges.count)
        }
    }

    func fillingTemplate(_ text: String, values: [String: String]) -> String {
        SQLServerTemplates.replacingParameters(in: text, values: values)
    }

    func templates(for session: (any RelationalSession)?) -> [RelationalConsoleTemplate] {
        let server = (session as? any SQLServerSession)?.server ?? self.server
        return SQLServerTemplates.builtIn.filter { $0.isAvailable(on: server) }.map {
            RelationalConsoleTemplate(id: $0.id, title: $0.title, folder: $0.folder, summary: $0.summary, text: $0.text)
        }
    }

    var snippets: [RelationalConsoleSnippet] {
        SQLServerSnippets.builtIn.map {
            RelationalConsoleSnippet(id: $0.id, title: $0.title, folder: $0.folder, shortcut: $0.shortcut, summary: $0.summary,
                                     surroundsSelection: $0.surroundsSelection)
        }
    }

    func expand(_ snippet: RelationalConsoleSnippet, selection: String, indentation: String) -> RelationalSnippetExpansion {
        guard let found = SQLServerSnippets.builtIn.first(where: { $0.id == snippet.id }) else {
            return RelationalSnippetExpansion(text: "", placeholders: [], finalRange: NSRange(location: 0, length: 0))
        }
        let expansion = found.expanded(selection: selection, indentation: indentation)
        return RelationalSnippetExpansion(text: expansion.text, placeholders: expansion.placeholders, finalRange: expansion.finalRange)
    }

    // MARK: Procedures

    func procedureParameters(of routine: RelationalRoutine, session: any RelationalSession) async throws -> [RelationalProcedureParameter] {
        try await SQLServerScripting.procedureParameters(of: .routine(routine), session: session).map {
            RelationalProcedureParameter(name: $0.name, typeName: $0.typeName, isOutput: $0.isOutput, isReadOnly: $0.isReadOnly,
                                         hasDefault: $0.hasDefault, defaultValue: $0.defaultValue,
                                         acceptsEmptyValue: SQLServerConsoleScripts.acceptsEmptyValue($0.typeName))
        }
    }

    func executeScript(for routine: RelationalRoutine, parameters: [RelationalProcedureParameter], arguments: [String: RelationalProcedureArgument]) -> String {
        SQLServerConsoleScripts.executeScript(for: routine, parameters: parameters, arguments: arguments)
    }

    // MARK: The library and Query Code

    func queryBody(_ text: String) -> QueryBody { .sqlServer(text) }

    var queryBodyKind: QueryBody.Kind { .sqlServer }

    func scriptText(of body: QueryBody) -> String? {
        if case .sqlServer(let sql) = body { sql } else { nil }
    }

    var queryCodeLanguages: [RelationalCodeLanguage] {
        SQLServerQueryCode.Language.allCases.map { RelationalCodeLanguage(id: $0.rawValue, title: $0.displayName) }
    }

    func queryCode(sql: String, parameters: [RelationalParameter], connection: SavedConnection, database: String, language: String) -> String? {
        guard let profile = connection.sqlServer, let language = SQLServerQueryCode.Language(rawValue: language) else { return nil }
        return SQLServerQueryCode.generate(sql: sql, parameters: parameters, profile: profile, database: database, language: language)
    }
}

// MARK: - Scripts

/// Reads console scripts with `SQLServerScript`: batches, notes, and its errors as the console's.
nonisolated enum SQLServerConsoleScripts {
    static func read(_ script: String, range: NSRange?, options: RelationalConsoleScriptOptions, dialect: SQLServerDialect) throws
        -> RelationalConsoleScript {
        if !options.runsScriptCommands, let refused = firstCommand(in: script, range: range, dialect: dialect) { throw refused }
        do {
            let read = try SQLServerScript(script, range: range, options: scriptOptions(options))
            return RelationalConsoleScript(batches: read.batches.map(batch), notes: read.notes.map(note))
        } catch {
            throw consoleError(error, in: script)
        }
    }

    static func batch(at location: Int, in script: String, options: RelationalConsoleScriptOptions, dialect: SQLServerDialect) throws
        -> RelationalConsoleScript? {
        if !options.runsScriptCommands, let refused = firstCommand(in: script, range: nil, dialect: dialect) { throw refused }
        let read: SQLServerScript
        do {
            read = try SQLServerScript(script, options: scriptOptions(options))
        } catch {
            throw consoleError(error, in: script)
        }
        guard let found = read.batch(at: location), let index = read.batches.firstIndex(of: found) else { return nil }
        let isLast = index == read.batches.count - 1
        let notes = read.notes.filter { $0.beforeBatch == index || (isLast && $0.beforeBatch > index) }
            .map { RelationalConsoleNote(message: $0.message, line: $0.line, beforeBatch: $0.beforeBatch > index ? 1 : 0) }
        return RelationalConsoleScript(batches: [batch(found)], notes: notes)
    }

    private static func scriptOptions(_ options: RelationalConsoleScriptOptions) -> SQLServerScriptOptions {
        SQLServerScriptOptions(variables: options.variables, readFile: options.readFile)
    }

    private static func batch(_ batch: SQLServerBatch) -> RelationalConsoleBatch {
        RelationalConsoleBatch(text: batch.text, range: batch.range, startLine: batch.startLine, repeatCount: batch.repeatCount,
                               stopsOnError: batch.stopsOnError,
                               lines: batch.lines.map { RelationalConsoleLineOrigin(file: $0.file, line: $0.line, scriptLine: $0.scriptLine) })
    }

    private static func note(_ note: SQLServerScriptNote) -> RelationalConsoleNote {
        RelationalConsoleNote(message: note.message, line: note.line, beforeBatch: note.beforeBatch)
    }

    /// The first script command in the script (or its range) while Script Commands is off, refused.
    private static func firstCommand(in script: String, range: NSRange?, dialect: SQLServerDialect) -> RelationalConsoleScriptError? {
        let text = script as NSString
        for token in dialect.tokens(in: script) where token.kind == .directive {
            if let range, NSIntersectionRange(range, token.range).length == 0, !NSLocationInRange(token.range.location, range) { continue }
            let word = text.substring(with: token.range)
            guard word.hasPrefix(":") || word.hasPrefix("!!") else { continue }
            let name = word.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? word
            return RelationalConsoleScriptError(
                message: "\(name) is a script command, and script commands are off in this console: turn on Query ▸ Script Commands to run it, or remove the line.",
                range: token.range, line: line(of: token.range.location, in: text), kind: .commandsOff)
        }
        return nil
    }

    /// The Kit's error as the console's, with what the console can do about it.
    private static func consoleError(_ error: any Error, in script: String) -> RelationalConsoleScriptError {
        guard let error = error as? SQLServerScriptError else {
            return RelationalConsoleScriptError(message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription,
                                                range: NSRange(location: 0, length: 0), line: 1)
        }
        let message = error.file.map { file in "\(file), line \(error.fileLine ?? 1): " + error.message } ?? error.message
        return RelationalConsoleScriptError(message: message, range: error.range, line: error.line,
                                            kind: undefinedVariable(error, in: script).map { .undefinedVariable($0) } ?? .other)
    }

    /// The script variable a script error says has no value, if that's what it says.
    private static func undefinedVariable(_ error: SQLServerScriptError, in script: String) -> String? {
        let text = script as NSString
        if NSMaxRange(error.range) <= text.length {
            let written = text.substring(with: error.range)
            if written.hasPrefix("$("), written.hasSuffix(")"), written.count > 3 { return String(written.dropFirst(2).dropLast()) }
        }
        let prefix = "The script variable "
        guard error.message.hasPrefix(prefix), let end = error.message.range(of: " has no value") else { return nil }
        let name = error.message[error.message.index(error.message.startIndex, offsetBy: prefix.count)..<end.lowerBound]
        return name.isEmpty ? nil : String(name)
    }

    private static func line(of location: Int, in text: NSString) -> Int {
        text.substring(to: min(location, text.length)).reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
    }

    // MARK: Transactions

    /// Statements SQL Server won't run inside a transaction (databases made, changed or dropped, backups and restores,
    /// full-text catalogs and indexes, the server's configuration), and batches that begin or end a transaction
    /// themselves, which a BEGIN before them would nest.
    static func mustRunOutsideTransaction(_ batch: String, dialect: SQLServerDialect) -> Bool {
        let text = batch as NSString
        let words = dialect.tokens(in: batch).lazy.filter { $0.kind != .comment }.prefix(4).map { text.substring(with: $0.range).uppercased() }
        let leading = Array(words)
        guard let first = leading.first else { return false }
        switch first {
        case "BACKUP", "RESTORE", "RECONFIGURE", "COMMIT", "ROLLBACK":
            return true
        case "BEGIN", "SAVE":
            let second = leading.dropFirst().first ?? ""
            return second == "TRAN" || second == "TRANSACTION" || second == "DISTRIBUTED"
        case "CREATE", "ALTER", "DROP":
            let rest = leading.dropFirst()
            if rest.first == "DATABASE" || rest.first == "FULLTEXT" { return true }
            return first == "ALTER" && rest.first == "SERVER"
        default:
            return false
        }
    }

    // MARK: Execute Procedure

    /// Types whose empty value isn't one: SQL Server would turn N'' into 0 or 1900-01-01, or refuse it.
    private static let typesNeedingValues: Set<String> = [
        "bigint", "int", "smallint", "tinyint", "bit", "decimal", "numeric", "money", "smallmoney", "float", "real",
        "date", "datetime", "datetime2", "datetimeoffset", "smalldatetime", "time", "uniqueidentifier",
        "binary", "varbinary", "image", "rowversion", "timestamp", "hierarchyid", "geometry", "geography", "json", "vector",
    ]

    /// Whether an empty value is a value of the type: true for text, and for types PuggleDB doesn't know (alias types).
    static func acceptsEmptyValue(_ typeName: String) -> Bool {
        var base = typeName.lowercased()
        if let open = base.firstIndex(of: "(") { base = String(base[..<open]) }
        base = base.replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "").trimmingCharacters(in: .whitespaces)
        if base.hasPrefix("sys.") { base.removeFirst(4) }
        return !typesNeedingValues.contains(base)
    }

    static func executeScript(for routine: RelationalRoutine, parameters: [RelationalProcedureParameter], arguments: [String: RelationalProcedureArgument]) -> String {
        let kitParameters = parameters.map {
            SQLServerProcedureParameter(name: $0.name, typeName: $0.typeName, isOutput: $0.isOutput, isReadOnly: $0.isReadOnly,
                                        hasDefault: $0.hasDefault, defaultValue: $0.defaultValue)
        }
        var kitArguments: [String: SQLServerProcedureArgument] = [:]
        for (name, argument) in arguments {
            switch argument {
            case .value(let text): kitArguments[name] = .value(text)
            case .null: kitArguments[name] = .null
            case .default: kitArguments[name] = .default
            }
        }
        let procedure = RelationalObjectRef(database: routine.database, schema: routine.schema, name: routine.name)
        return SQLServerScripting.executeSQL(procedure: procedure, parameters: kitParameters, arguments: kitArguments)
    }
}

// MARK: - Messages

/// SQL Server's messages as the console shows them: an error with its number, level, state and the script's line;
/// information and PRINT output as their text.
nonisolated enum SQLServerConsoleMessages {
    static func describe(_ message: RelationalMessage, place: RelationalConsoleMessagePlace) -> (header: String?, text: String)? {
        // "Changed database context to …" and "Changed language setting to …": the header shows the database.
        if message.number == 5701 || message.number == 5703 { return nil }
        let level = message.level ?? (message.isError ? 16 : 0)
        guard level > 10 else { return (nil, message.message) }
        var header = "Msg \(message.number ?? 0), Level \(level), State \(message.state ?? 1)"
        if let procedure = message.procedure, !procedure.isEmpty {
            // A line in a procedure is the procedure's own: say so, and where the batch that called it starts.
            header += ", Procedure \(procedure)"
            if let line = message.line, line > 0 { header += ", Line \(line)" }
            header += " (called from the batch on line \(place.batchStartLine))"
        } else if let file = place.file, let fileLine = place.fileLine, let scriptLine = place.scriptLine {
            header += ", Line \(fileLine) of \(file) (included on line \(scriptLine))"
        } else if let line = place.scriptLine {
            header += ", Line \(line)"
        }
        return (header, message.message)
    }
}

// MARK: - Session options

/// SQL Server's SET options as the shared Session Options sheet lists them, both ways.
nonisolated enum SQLServerConsoleOptions {
    /// What a console's own session reads to show the options in effect.
    static let inEffectSQL = """
        SELECT @@OPTIONS AS options, @@LOCK_TIMEOUT AS lock_timeout, @@TEXTSIZE AS text_size, s.transaction_isolation_level, s.deadlock_priority
        FROM sys.dm_exec_sessions AS s
        WHERE s.session_id = @@SPID
        """

    /// Where a batch's first result set's columns come from, as SQL Server works it out without running the batch (the
    /// batch is `@tsql`).
    static let describeFirstResultSQL = """
        SELECT column_ordinal, name, source_database, source_schema, source_table, source_column
        FROM sys.dm_exec_describe_first_result_set(@tsql, NULL, 1)
        WHERE is_hidden = 0
        ORDER BY column_ordinal
        """

    /// The bits of `@@OPTIONS`, by option.
    private static let bits: [(id: String, bit: Int)] = [
        ("IMPLICIT_TRANSACTIONS", 2), ("CURSOR_CLOSE_ON_COMMIT", 4), ("ANSI_WARNINGS", 8), ("ANSI_PADDING", 16), ("ANSI_NULLS", 32),
        ("ARITHABORT", 64), ("QUOTED_IDENTIFIER", 256), ("NOCOUNT", 512), ("ANSI_NULL_DFLT_ON", 1024), ("CONCAT_NULL_YIELDS_NULL", 4096),
        ("XACT_ABORT", 16384),
    ]

    static func options(from session: SQLServerSessionOptions) -> [RelationalSessionOption] {
        let defaults = SQLServerSessionOptions()
        func flag(_ id: String, _ group: String, _ help: String, _ value: Bool, _ initial: Bool, aroundRuns: Bool = false) -> RelationalSessionOption {
            RelationalSessionOption(id: id, title: "SET " + id, group: group, help: help, value: .flag(value), defaultValue: .flag(initial),
                                    aroundRuns: aroundRuns)
        }
        func number(_ id: String, _ help: String, _ value: Int, _ initial: Int, _ range: ClosedRange<Int>) -> RelationalSessionOption {
            RelationalSessionOption(id: id, title: "SET " + id, group: "Execution", help: help, value: .number(value), defaultValue: .number(initial),
                                    numberRange: range)
        }
        let isolation = SQLServerSessionOptions.IsolationLevel.allCases.map(\.rawValue)
        let priorities = SQLServerSessionOptions.DeadlockPriority.allCases.map(\.rawValue)
        return [
            number("ROWCOUNT", "Stops each statement after this many rows; 0 lets every row through.", session.rowCount, defaults.rowCount, 0...Int(Int32.max)),
            number("TEXTSIZE", "The most bytes of a (max), text or image value the server sends.", session.textSize, defaults.textSize, -1...Int(Int32.max)),
            flag("NOCOUNT", "Execution", "Leaves out the “(n rows affected)” messages.", session.noCount, defaults.noCount),
            flag("NOEXEC", "Execution", "Compiles each run without running it. It’s sent around each run, so PuggleDB’s own queries still run.",
                 session.noExec, defaults.noExec, aroundRuns: true),
            flag("PARSEONLY", "Execution", "Checks each run’s syntax without compiling or running it, around each run.",
                 session.parseOnly, defaults.parseOnly, aroundRuns: true),
            flag("CONCAT_NULL_YIELDS_NULL", "Execution", "Joining text with NULL gives NULL.", session.concatNullYieldsNull, defaults.concatNullYieldsNull),
            flag("ARITHABORT", "Execution", "Ends a statement on an overflow or a division by zero. Applications usually run with it off.",
                 session.arithAbort, defaults.arithAbort),
            flag("STATISTICS TIME", "Execution", "Reports each statement’s compile and run times as messages.", session.statisticsTime, defaults.statisticsTime),
            flag("STATISTICS IO", "Execution", "Reports each statement’s reads, table by table, as messages.", session.statisticsIO, defaults.statisticsIO),
            RelationalSessionOption(id: "TRANSACTION ISOLATION LEVEL", title: "SET TRANSACTION ISOLATION LEVEL", group: "Execution",
                                    help: "How much a transaction sees of other sessions’ changes, and how long it holds its locks.",
                                    value: .choice(session.isolationLevel.rawValue), defaultValue: .choice(defaults.isolationLevel.rawValue), choices: isolation),
            RelationalSessionOption(id: "DEADLOCK_PRIORITY", title: "SET DEADLOCK_PRIORITY", group: "Execution",
                                    help: "Which session gives way when two deadlock: the one with the lower priority.",
                                    value: .choice(session.deadlockPriority.rawValue), defaultValue: .choice(defaults.deadlockPriority.rawValue),
                                    choices: priorities),
            number("LOCK_TIMEOUT", "Milliseconds to wait for a lock: -1 waits as long as it takes, 0 doesn’t wait.", session.lockTimeout, defaults.lockTimeout,
                   -1...Int(Int32.max)),
            number("QUERY_GOVERNOR_COST_LIMIT", "Refuses queries whose estimated cost is above this; 0 means no limit.", session.queryGovernorCostLimit,
                   defaults.queryGovernorCostLimit, 0...Int(Int32.max)),
            flag("XACT_ABORT", "Execution", "A run-time error rolls back the whole transaction. It’s sent only when on, so a server’s own default stays.",
                 session.xactAbort, defaults.xactAbort),
            flag("ANSI_NULLS", "ANSI", "Comparing with NULL using = or <> is never true.", session.ansiNulls, defaults.ansiNulls),
            flag("ANSI_NULL_DFLT_ON", "ANSI", "New columns allow NULL unless they say otherwise.", session.ansiNullDefaultOn, defaults.ansiNullDefaultOn),
            flag("ANSI_PADDING", "ANSI", "Trailing spaces and zeros are kept as stored.", session.ansiPadding, defaults.ansiPadding),
            flag("ANSI_WARNINGS", "ANSI", "Warns about NULLs left out of aggregates, and fails on values cut short.", session.ansiWarnings, defaults.ansiWarnings),
            flag("CURSOR_CLOSE_ON_COMMIT", "ANSI", "Committing a transaction closes its open cursors.", session.cursorCloseOnCommit, defaults.cursorCloseOnCommit),
            flag("IMPLICIT_TRANSACTIONS", "ANSI", "The first statement that needs one starts a transaction, open until COMMIT or ROLLBACK.",
                 session.implicitTransactions, defaults.implicitTransactions),
            flag("QUOTED_IDENTIFIER", "ANSI", "Double quotes quote names rather than text.", session.quotedIdentifier, defaults.quotedIdentifier),
        ]
    }

    static func sessionOptions(from options: [RelationalSessionOption]) -> SQLServerSessionOptions {
        var session = SQLServerSessionOptions()
        for option in options {
            switch (option.id, option.value) {
            case ("ROWCOUNT", .number(let value)): session.rowCount = value
            case ("TEXTSIZE", .number(let value)): session.textSize = value
            case ("NOCOUNT", .flag(let on)): session.noCount = on
            case ("NOEXEC", .flag(let on)): session.noExec = on
            case ("PARSEONLY", .flag(let on)): session.parseOnly = on
            case ("CONCAT_NULL_YIELDS_NULL", .flag(let on)): session.concatNullYieldsNull = on
            case ("ARITHABORT", .flag(let on)): session.arithAbort = on
            case ("STATISTICS TIME", .flag(let on)): session.statisticsTime = on
            case ("STATISTICS IO", .flag(let on)): session.statisticsIO = on
            case ("TRANSACTION ISOLATION LEVEL", .choice(let name)):
                session.isolationLevel = SQLServerSessionOptions.IsolationLevel(rawValue: name) ?? session.isolationLevel
            case ("DEADLOCK_PRIORITY", .choice(let name)):
                session.deadlockPriority = SQLServerSessionOptions.DeadlockPriority(rawValue: name) ?? session.deadlockPriority
            case ("LOCK_TIMEOUT", .number(let value)): session.lockTimeout = value
            case ("QUERY_GOVERNOR_COST_LIMIT", .number(let value)): session.queryGovernorCostLimit = value
            case ("XACT_ABORT", .flag(let on)): session.xactAbort = on
            case ("ANSI_NULLS", .flag(let on)): session.ansiNulls = on
            case ("ANSI_NULL_DFLT_ON", .flag(let on)): session.ansiNullDefaultOn = on
            case ("ANSI_PADDING", .flag(let on)): session.ansiPadding = on
            case ("ANSI_WARNINGS", .flag(let on)): session.ansiWarnings = on
            case ("CURSOR_CLOSE_ON_COMMIT", .flag(let on)): session.cursorCloseOnCommit = on
            case ("IMPLICIT_TRANSACTIONS", .flag(let on)): session.implicitTransactions = on
            case ("QUOTED_IDENTIFIER", .flag(let on)): session.quotedIdentifier = on
            default: break
            }
        }
        return session
    }

    /// The options in effect from `inEffectSQL`'s row: the flags `@@OPTIONS` holds, the lock timeout, the text size,
    /// the isolation level and the deadlock priority.
    static func inEffect(columns: [String], row: RelationalRow) -> [String: RelationalSessionOption.Value] {
        func value(_ name: String) -> Int? {
            columns.firstIndex(of: name).flatMap { row.indices.contains($0) ? row[$0] : nil }.flatMap { Int($0) }
        }
        var found: [String: RelationalSessionOption.Value] = [:]
        if let options = value("options") {
            for entry in bits { found[entry.id] = .flag(options & entry.bit != 0) }
        }
        if let timeout = value("lock_timeout") { found["LOCK_TIMEOUT"] = .number(timeout) }
        if let size = value("text_size") { found["TEXTSIZE"] = .number(size) }
        if let level = value("transaction_isolation_level") {
            let names = [1: "READ UNCOMMITTED", 2: "READ COMMITTED", 3: "REPEATABLE READ", 4: "SERIALIZABLE", 5: "SNAPSHOT"]
            if let name = names[level] { found["TRANSACTION ISOLATION LEVEL"] = .choice(name) }
        }
        if let priority = value("deadlock_priority") {
            found["DEADLOCK_PRIORITY"] = .choice(priority < 0 ? "LOW" : (priority > 0 ? "HIGH" : "NORMAL"))
        }
        return found
    }
}

// MARK: - Text

/// T-SQL text the console writes itself.
nonisolated enum TSQLConsoleText {
    /// A name in brackets, with `]` doubled: `[pugshop]`, `[odd]]name]`.
    static func bracketed(_ name: String) -> String {
        "[" + name.replacingOccurrences(of: "]", with: "]]") + "]"
    }
}
