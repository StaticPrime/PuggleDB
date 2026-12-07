import AppKit
import PuggleDBKit

/// What a SQL kind adds to the shared console, beyond what its dialect (`RelationalDialect`) says about its SQL: how a
/// script splits into the batches it sends (with its client commands, such as T-SQL's `GO` lines and script commands),
/// how the server's messages read, Parameter Info, templates and snippets, its Settings, the session's options, client
/// statistics, procedures, Query Code and the history's kind of query.
///
/// A kind's dialect conforms (SQL Server's in `SQLServer/Console/SQLServerConsoleSupport.swift`), and the console finds it
/// through its connection (`RelationalOpenConnection.consoleSupport`), so the console's model and views never name a
/// kind. Members are safe to call off the main actor, except those marked `@MainActor`: they read Settings or show a
/// sheet.
nonisolated protocol RelationalConsoleSupport: Sendable {
    // MARK: Scripts

    /// Reads `script`, or the part of it in `range` (a selection, or the statement ⌘↩ runs), into the batches a console
    /// sends, in order, with what the console should say about the script's client commands. Ranges and lines stay the
    /// script's. Throws a `RelationalConsoleScriptError` for something that can't be sent as it is.
    func readScript(_ script: String, range: NSRange?, options: RelationalConsoleScriptOptions) throws -> RelationalConsoleScript

    /// The batch whose part of the script holds `location` (its client command line included), for Run Batch; nil where
    /// there's none. Throws as `readScript` does.
    func readBatch(at location: Int, in script: String, options: RelationalConsoleScriptOptions) throws -> RelationalConsoleScript?

    /// What the kind calls the client commands a script may hold ("script commands"), for the menu and messages; nil
    /// when it has none.
    var scriptCommandsName: String? { get }

    /// The batches a run wraps the script in, each sent on its own: before it, and after it (even when it fails):
    /// options that only make sense around a run, and Check Syntax's.
    func batchesAroundRun(options: [RelationalSessionOption], checkingSyntax: Bool) -> (before: [String], after: [String])

    /// Why Check Syntax refuses on the kind's connections, when its server can't check a script without running it
    /// (nothing is sent); nil when it can. Nil unless the kind says otherwise.
    var syntaxCheckRefusal: String? { get }

    /// Whether a batch can't run inside a transaction the console opened, or begins or ends its transaction itself: a
    /// manual commit's BEGIN doesn't go before it.
    func mustRunOutsideTransaction(_ batch: String) -> Bool

    /// Whether a connection's transaction status, once a batch has run, is what the server itself last said (in its
    /// replies' own status, or a change of transaction it sent), never the client's guess from what was sent. Only then
    /// does a manual commit begin its transaction again before a later batch, or another run of a repeated one, after
    /// the batch before it ended the transaction (MySQL's CREATE TABLE commits it, and Redshift's VACUUM runs only
    /// outside one): in MySQL, a START TRANSACTION sent while one is open commits it. False unless the kind says
    /// otherwise: then the BEGIN goes only before a run's first batch.
    var serverReportsTransactionStatus: Bool { get }

    /// Why a manual commit doesn't send a batch while its transaction is open: the batch would commit that transaction by
    /// itself, and with it the changes the person hasn't committed (Redshift's TRUNCATE). Nil sends it, as for every
    /// batch unless the kind says otherwise. A batch the server refuses inside a transaction is left to the server's
    /// own refusal.
    func openTransactionRefusal(forBatch batch: String) -> String?

    /// What a batch does to its session's table locks when it runs: takes some that beginning a transaction would release
    /// (MySQL's LOCK TABLES), or lets them go; nil when it does neither, as for every batch unless the kind says otherwise.
    /// While they're held, a manual commit's begin doesn't go before a batch, and the run says why once in its messages.
    func tableLocks(after batch: String) -> RelationalTableLocks?

    /// Why a plan of `batch` isn't made while the session holds table locks (`tableLocks(after:)`) and no transaction is
    /// open: making it would begin a transaction, which would release them (MySQL's Explain Analyze). Nil makes it, as for
    /// every plan unless the kind says otherwise.
    func tableLocksPlanRefusal(forBatch batch: String, analyze: Bool) -> String?

    /// Why a read-only connection refuses a batch, with the refused statement's range in the batch; nil when it only
    /// reads.
    func readOnlyRefusal(forBatch batch: String) -> (message: String, range: NSRange)?

    // MARK: Messages

    /// How a message the server sent reads in the console's messages: a header with its number and where it happened
    /// (nil when the message is only its text), and its text; nil leaves it out (a change of database the header
    /// already shows). `place` says where in the script it happened.
    func describe(_ message: RelationalMessage, place: RelationalConsoleMessagePlace) -> (header: String?, text: String)?

    // MARK: The connection

    /// The server's number for a console's connection (SQL Server's session ID), for the header; nil when it has none.
    func processID(of connection: any RelationalConnection) -> Int?

    /// Why the header shows no number for a console's connection whose number may not be the server's (behind something
    /// that numbers connections its own way); nil when there's nothing to say.
    func processNote(of connection: any RelationalConnection) -> String?

    /// The statement that moves a connection to another database (`USE [shop]`); nil when the kind can't, and the console
    /// connects to the other database instead.
    func useDatabaseStatement(_ database: String, server: (any RelationalSession)?) -> String?

    /// The schemas a bare name is looked for in, as the console's connection resolves them, for completions.
    func defaultSchemas(on connection: any RelationalConnection) async -> [String]

    /// What the connection has sent and received so far, for Client Statistics; nil when the kind doesn't count.
    func clientCounters(of connection: any RelationalConnection) async -> RelationalClientCounters?

    /// Where each column of a batch's first result set comes from (a table's column, or nil for an expression), as the
    /// server works it out without running the batch; nil when it can't say. Load Whole Value reads a cut value again by
    /// its row's key.
    func columnOrigins(ofFirstResultOf batch: String, on connection: any RelationalConnection) async -> [RelationalColumnOrigin?]?

    /// Why Load Whole Value can never read the kind's cut values again, for the cut cell's menu; nil when it can. Nil
    /// unless the kind says otherwise.
    var wholeValueRefusal: String? { get }

    /// A connection that couldn't open, in words: what the kind's sign-in services say (their error codes) made plain.
    @MainActor func connectionFailure(_ error: any Error) -> String

    // MARK: Settings

    /// What the kind's consoles take from Settings: its Results and Queries sections.
    @MainActor func consolePreferences(in settings: AppSettings) -> RelationalConsolePreferences

    /// Keeps the language Query Code was last shown in (`RelationalCodeLanguage.id`), for new consoles.
    @MainActor func keepQueryCodeLanguage(_ language: String, in settings: AppSettings)

    // MARK: Session options

    /// Sends the options on a connection, where they stay until it closes.
    func applySessionOptions(_ options: [RelationalSessionOption], on connection: any RelationalConnection) async throws

    /// The options' values in effect on a connection, by option ID, as far as the server says.
    func sessionOptionsInEffect(on connection: any RelationalConnection) async throws -> [String: RelationalSessionOption.Value]

    /// Query ▸ Session Options…: the kind's own sheet for a console's options, showing what's in effect on its session
    /// (`inEffect`, read just before) over the console's `options` where the server says; the options to send, or nil
    /// when nothing changed.
    @MainActor func editSessionOptions(_ options: [RelationalSessionOption], inEffect: [String: RelationalSessionOption.Value],
                                       over window: NSWindow?) async -> [RelationalSessionOption]?

    // MARK: Editing help

    /// Parameter Info at `cursor`: the call being typed and the parameter the cursor is on; nil anywhere else.
    func signatureHelp(in text: String, cursor: Int, catalog: RelationalCompletionCatalog) -> RelationalSignatureHelp?

    /// Parameter Info for a console on `connection`, for kinds whose servers describe their own functions (MySQL's
    /// `HELP`): it may ask the server, on the session's pooled connections, but not wait long for it. What
    /// `signatureHelp(in:cursor:catalog:)` says, worked out off the main thread, unless the kind says otherwise.
    @MainActor func signatureHelp(in text: String, cursor: Int, catalog: RelationalCompletionCatalog, connection: RelationalOpenConnection) async
        -> RelationalSignatureHelp?

    /// The template parameters in `text` (`<name, type, default>`), one for each name in order.
    func templateParameters(in text: String) -> [RelationalTemplateParameter]

    /// `text` with each template parameter replaced by its value (by name), or its default.
    func fillingTemplate(_ text: String, values: [String: String]) -> String

    /// The kind's templates that work on the console's server.
    func templates(for session: (any RelationalSession)?) -> [RelationalConsoleTemplate]

    /// The kind's snippets.
    var snippets: [RelationalConsoleSnippet] { get }

    /// A snippet ready to insert at a place indented by `indentation`, around `selection` when it surrounds one.
    func expand(_ snippet: RelationalConsoleSnippet, selection: String, indentation: String) -> RelationalSnippetExpansion

    // MARK: Procedures

    /// A procedure's parameters, for the Execute Procedure sheet.
    func procedureParameters(of routine: RelationalRoutine, session: any RelationalSession) async throws -> [RelationalProcedureParameter]

    /// The batch that runs a procedure with the sheet's values, by parameter name, and shows its output.
    func executeScript(for routine: RelationalRoutine, parameters: [RelationalProcedureParameter], arguments: [String: RelationalProcedureArgument]) -> String

    // MARK: The library and Query Code

    /// A script as the history and saved queries keep the kind's queries.
    func queryBody(_ text: String) -> QueryBody

    /// The kind of query the history lists for the console.
    var queryBodyKind: QueryBody.Kind { get }

    /// A saved or recorded query's script, when it's the kind's.
    func scriptText(of body: QueryBody) -> String?

    /// The languages Query Code writes the statement in.
    var queryCodeLanguages: [RelationalCodeLanguage] { get }

    /// The statement at the cursor as a program in a language (`RelationalCodeLanguage.id`), connecting with the saved
    /// connection's settings (never its secrets); nil when the connection isn't the kind's.
    func queryCode(sql: String, parameters: [RelationalParameter], connection: SavedConnection, database: String, language: String) -> String?
}

nonisolated extension RelationalConsoleSupport {
    /// Check Syntax works: the server checks a script without running it.
    var syntaxCheckRefusal: String? { nil }

    /// The transaction status may be the client's own reading of what it sent: a manual commit's BEGIN goes only before
    /// a run's first batch.
    var serverReportsTransactionStatus: Bool { false }

    /// Every batch is sent, an open transaction or not.
    func openTransactionRefusal(forBatch batch: String) -> String? { nil }

    /// No batch takes table locks that beginning a transaction would release.
    func tableLocks(after batch: String) -> RelationalTableLocks? { nil }

    /// Every plan is made, table locks or not.
    func tableLocksPlanRefusal(forBatch batch: String, analyze: Bool) -> String? { nil }

    /// Load Whole Value reads a cut value again where the server says where its column comes from.
    var wholeValueRefusal: String? { nil }

    /// The number the header shows is the server's.
    func processNote(of connection: any RelationalConnection) -> String? { nil }

    /// What the kind says by itself.
    @MainActor
    func signatureHelp(in text: String, cursor: Int, catalog: RelationalCompletionCatalog, connection: RelationalOpenConnection) async
        -> RelationalSignatureHelp? {
        await Task.detached(priority: .userInitiated) { signatureHelp(in: text, cursor: cursor, catalog: catalog) }.value
    }
}

// MARK: Scripts

/// What reading a script needs from outside it.
nonisolated struct RelationalConsoleScriptOptions: Sendable {
    /// Values for script variables the script uses without setting them (the Script Variables sheet's), by name.
    var variables: [String: String] = [:]
    /// The kind's client commands run (Query ▸ Script Commands); off, a script that holds one is refused.
    var runsScriptCommands = true
    /// Reads a file a script includes, as the script names it, and returns its text; nil when files can't be included.
    var readFile: (@Sendable (String) throws -> String)?
}

/// A script read into the batches a console sends.
nonisolated struct RelationalConsoleScript: Sendable {
    var batches: [RelationalConsoleBatch]
    /// What the console says about the script's client commands, where it happens.
    var notes: [RelationalConsoleNote]
}

/// What a batch does to its session's table locks (`RelationalConsoleSupport.tableLocks(after:)`).
nonisolated enum RelationalTableLocks: Hashable, Sendable {
    /// It takes table locks that beginning a transaction would release; `note` is what a manual commit's run says, once,
    /// when it sends no begin because of them.
    case taken(note: String)
    /// It lets them go, or begins a transaction, which released them.
    case released
}

/// One batch of a script, ready to send.
nonisolated struct RelationalConsoleBatch: Hashable, Sendable {
    /// The text sent, with script variables replaced and included files in place.
    var text: String
    /// UTF-16 range of the batch's text in the script (for text from an included file, the line that included it).
    var range: NSRange
    /// The script's line its text starts on, from 1.
    var startLine: Int
    /// How many times it runs in a row (`GO 3`); 1 normally.
    var repeatCount: Int
    /// A failure in it stops the script whatever the console's choice (`:on error exit`).
    var stopsOnError: Bool
    /// Where each line of `text` comes from, from its first.
    var lines: [RelationalConsoleLineOrigin]

    /// Where a line the server names (from 1 in the batch) comes from; nil for a line the batch doesn't have.
    func origin(ofLine line: Int) -> RelationalConsoleLineOrigin? {
        lines.indices.contains(line - 1) ? lines[line - 1] : nil
    }

    /// Whether the batch's text is the script's own, character for character, so a place in it is a place in the
    /// script.
    func isVerbatim(in script: String) -> Bool {
        let text = script as NSString
        guard NSMaxRange(range) <= text.length else { return false }
        return text.substring(with: range) == self.text
    }
}

/// Where a line of a batch comes from.
nonisolated struct RelationalConsoleLineOrigin: Hashable, Sendable {
    /// The file the script included it from; nil for the script itself.
    var file: String?
    /// Its line in the file, or in the script, from 1.
    var line: Int
    /// Its line in the script: `line`, or the line that included the file.
    var scriptLine: Int
}

/// Something the console says about a script's client commands: a command it skips, where the script stops.
nonisolated struct RelationalConsoleNote: Hashable, Sendable {
    var message: String
    /// The script's line of the command.
    var line: Int
    /// The batch it comes before: an index into the batches, or their count when it comes after them all.
    var beforeBatch: Int
}

/// Why a script can't be run as it is, and where.
nonisolated struct RelationalConsoleScriptError: Error, LocalizedError, Hashable, Sendable {
    /// What's wrong, when the console can do something about it.
    enum Kind: Hashable, Sendable {
        case other
        /// A script variable has no value: the console asks for one.
        case undefinedVariable(String)
        /// An included file the person hasn't let PuggleDB read yet: the console asks for it.
        case fileNeeded(String)
        /// A client command while Script Commands is off.
        case commandsOff
    }

    var message: String
    /// UTF-16 range in the script of what's wrong.
    var range: NSRange
    /// The script's line, from 1.
    var line: Int
    var kind: Kind = .other

    var errorDescription: String? { "Line \(line): \(message)" }
}

/// Where in the script a server's message happened, for the line its header names.
nonisolated struct RelationalConsoleMessagePlace: Hashable, Sendable {
    /// The script's line the message is about; nil when the server names none, or one the batch doesn't have.
    var scriptLine: Int?
    /// The column on `scriptLine` the message is about, from 1, counting characters as the text shows them; nil when the
    /// server's message names none (only Amazon Redshift's client works one out), or the batch didn't go as the script
    /// has it (`RelationalConsoleModel.scriptColumn(_:onBatchLine:of:in:)`).
    var scriptColumn: Int?
    /// The included file and its line, when the line came from one.
    var file: String?
    var fileLine: Int?
    /// The script's line the batch starts on.
    var batchStartLine: Int
}

// MARK: Session options

/// One of a session's options as the console keeps it: the kind makes them (from Settings, or its Session Options
/// sheet), and the console hands them back to it to send, to wrap runs in, and to edit.
nonisolated struct RelationalSessionOption: Hashable, Sendable, Identifiable {
    /// An option's value.
    enum Value: Hashable, Sendable {
        case flag(Bool)
        case number(Int)
        case choice(String)
    }

    /// Its name as the server's statement writes it: "ARITHABORT", "TRANSACTION ISOLATION LEVEL".
    var id: String
    var value: Value
    /// It's sent around each run rather than kept on the connection (it would stop the console's own queries too).
    var aroundRuns = false
}

// MARK: Client statistics

/// What a connection has sent and received, counted by the client: Client Statistics' trials are the differences
/// around each run.
nonisolated struct RelationalClientCounters: Hashable, Sendable {
    var roundTrips = 0
    var packetsSent = 0
    var packetsReceived = 0
    var bytesSent = 0
    var bytesReceived = 0
    var selectStatements = 0
    var rowsSelected = 0
    var changeStatements = 0
    var rowsChanged = 0
    var transactions = 0
    /// Time spent waiting for the server's answers.
    var serverTime: Duration = .zero
    /// Time from each request's first packet to the end of its answer.
    var totalTime: Duration = .zero

    /// The counts since `earlier`, a snapshot of the same connection taken before.
    func since(_ earlier: RelationalClientCounters) -> RelationalClientCounters {
        RelationalClientCounters(
            roundTrips: roundTrips - earlier.roundTrips, packetsSent: packetsSent - earlier.packetsSent,
            packetsReceived: packetsReceived - earlier.packetsReceived, bytesSent: bytesSent - earlier.bytesSent,
            bytesReceived: bytesReceived - earlier.bytesReceived, selectStatements: selectStatements - earlier.selectStatements,
            rowsSelected: rowsSelected - earlier.rowsSelected, changeStatements: changeStatements - earlier.changeStatements,
            rowsChanged: rowsChanged - earlier.rowsChanged, transactions: transactions - earlier.transactions,
            serverTime: serverTime - earlier.serverTime, totalTime: totalTime - earlier.totalTime)
    }

    /// Time this side spent: the total less the server's.
    var clientTime: Duration { max(totalTime - serverTime, .zero) }
}

// MARK: Editing help

/// Parameter Info: the call being typed, with the parameter the cursor is on.
nonisolated struct RelationalSignatureHelp: Hashable, Sendable {
    /// The call on one line: `DATEADD(datepart, number, date) → the date’s type`.
    var label: String
    /// Each parameter's range in `label` (UTF-16), in order.
    var parameterRanges: [NSRange]
    /// The parameter the cursor is on, an index into `parameterRanges`; nil past the last.
    var activeParameter: Int?
    /// One sentence about what it does.
    var summary: String?
}

/// A template's parameter, as Specify Values lists it.
nonisolated struct RelationalTemplateParameter: Hashable, Sendable, Identifiable {
    var name: String
    /// The kind of value it takes, as the template says; may be empty.
    var type: String
    var defaultValue: String
    /// How many times the script writes it.
    var count: Int

    var id: String { name }
}

/// A script to start from, with template parameters to fill in.
nonisolated struct RelationalConsoleTemplate: Hashable, Sendable, Identifiable {
    var id: String
    var title: String
    var folder: String
    var summary: String
    var text: String
}

/// A piece of SQL to insert at the cursor, with replacement points to type over.
nonisolated struct RelationalConsoleSnippet: Hashable, Sendable, Identifiable {
    var id: String
    var title: String
    var folder: String
    /// The few letters that name it: `trycatch`.
    var shortcut: String
    var summary: String
    /// It wraps the selection rather than going in at the cursor.
    var surroundsSelection: Bool
}

/// A snippet ready to insert.
nonisolated struct RelationalSnippetExpansion: Hashable, Sendable {
    var text: String
    /// The replacement points in typing order: each one's ranges in `text` (UTF-16), the first where the person types.
    var placeholders: [[NSRange]]
    /// Where the cursor goes after the last replacement point.
    var finalRange: NSRange
}

// MARK: Procedures

/// A procedure's parameter, as the Execute Procedure sheet lists it.
nonisolated struct RelationalProcedureParameter: Hashable, Sendable, Identifiable {
    var name: String
    /// The type as the kind's SQL writes it: "int", "nvarchar(50)".
    var typeName: String
    /// Its value comes back after the call.
    var isOutput = false
    /// How the kind's SQL says so before its type (MySQL's OUT and INOUT); nil for an OUTPUT after it.
    var outputMode: String?
    /// It takes rows (a table-valued parameter), which the script leaves for the person to add.
    var isReadOnly = false
    /// The procedure declares a default, so it may be left out.
    var hasDefault = false
    /// The default as the procedure writes it.
    var defaultValue: String?
    /// An empty value is a value of its type (an empty string); for a number or a date it isn't, so the sheet waits for
    /// a value or NULL.
    var acceptsEmptyValue = true

    var id: String { name }

    /// The type as the sheet shows it, with how its value comes back: "int OUTPUT", "OUT bigint".
    var declaration: String { outputMode.map { $0 + " " + typeName } ?? typeName + (isOutput ? " OUTPUT" : "") }
}

/// What a parameter gets when a procedure runs.
nonisolated enum RelationalProcedureArgument: Hashable, Sendable {
    /// A value as typed; the script writes it as its type needs.
    case value(String)
    case null
    /// Left out, so the procedure's default applies.
    case `default`
}

// MARK: Query Code

/// A language Query Code writes in.
nonisolated struct RelationalCodeLanguage: Hashable, Sendable, Identifiable {
    var id: String
    var title: String
}

// MARK: Finding a kind's support

extension RelationalOpenConnection {
    /// What the connection's kind adds to consoles, once connected; nil for a kind without it.
    var consoleSupport: (any RelationalConsoleSupport)? { dialect as? any RelationalConsoleSupport }
}
