import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A change PuggleDB is about to make to a database, whatever its kind: the statements that make it, where they run,
/// and how. It’s shown as SQL before it runs (`RelationalChangeState`).
///
/// A kind whose scripts run as batches (T-SQL, `RelationalCapabilities.batches`) shows each statement as a batch of its
/// own, ending with a `GO` line, and runs it as one; statements a kind must run first on the same connection (T-SQL’s
/// `SET XACT_ABORT ON`) are shown and run before the transaction (`setup`).
nonisolated struct RelationalChange: Sendable, Equatable {
    /// How the statements run.
    enum Mode: Sendable, Equatable {
        /// In one transaction: every statement is applied, or none is when one fails.
        case together
        /// One statement at a time, each outside a transaction: what a database won’t run in one (PostgreSQL’s CREATE
        /// and DROP DATABASE, VACUUM, CONCURRENTLY; SQL Server’s ALTER DATABASE, BACKUP…).
        case eachOnItsOwn
    }

    /// Each statement, without its closing semicolon.
    var statements: [String]
    var mode: Mode = .together
    /// The database they run in.
    var database: String
    /// The statements that begin, commit and roll back the transaction: standard SQL’s, unless a dialect gives its own
    /// (T-SQL’s BEGIN TRANSACTION).
    var begin = "BEGIN"
    var commit = "COMMIT"
    var rollback = "ROLLBACK"
    /// Statements that run first, on the same connection and before the transaction begins, and show first in the
    /// script: T-SQL’s `SET XACT_ABORT ON`, so a failing statement rolls the whole transaction back.
    var setup: [String] = []
    /// The line that ends each batch, for kinds whose scripts run as batches (T-SQL’s `GO`): each statement is then a
    /// batch of its own, shown with the line after it. Nil for kinds whose statements just end with semicolons.
    var batchSeparator: String?
    /// Runs on a connection of its own, opened for the change and closed after it, rather than a pooled one: what
    /// `setup` sets stays with that connection.
    var usesOwnConnection = false
    /// What the review says about how it runs, in place of the words for its mode; nil for those.
    var runNote: String?

    init(statements: [String], mode: Mode = .together, database: String) {
        self.statements = statements
        self.mode = mode
        self.database = database
    }

    /// A change whose transaction is written in the dialect’s words. When the dialect’s scripts run as batches (T-SQL),
    /// each statement is a batch of its own, ending with a `GO` line, run on a connection of its own; statements that
    /// run together first set `XACT_ABORT ON`, so a failing one rolls the whole transaction back. A dialect that says how
    /// long changes wait for locks (`RelationalChangeLocking`) has them set it first, on a connection of their own. When
    /// the dialect says statements meant to run together can’t share a transaction (`RelationalStatementIsolation`),
    /// each runs on its own, and the review says why.
    init(statements: [String], mode: Mode = .together, database: String, dialect: any RelationalQueryWriting) {
        self.init(statements: statements, mode: mode, database: database)
        (begin, commit, rollback) = dialect.transactionVerbs
        if let full = dialect as? any RelationalDialect, full.capabilities.contains(.batches) {
            batchSeparator = "GO"
            usesOwnConnection = true
            if runsInTransaction { setup = ["SET XACT_ABORT ON"] }
        }
        if let locking = dialect as? any RelationalChangeLocking {
            setup = locking.changeLockSetup
            usesOwnConnection = true
        }
        if mode == .together, statements.count > 1, let isolation = dialect as? any RelationalStatementIsolation,
           let note = isolation.oneAtATimeNote(for: statements) {
            self.mode = .eachOnItsOwn
            runNote = note
        }
    }

    /// Whether the statements run inside a transaction of their own.
    var runsInTransaction: Bool { mode == .together && statements.count > 1 }

    /// The SQL exactly as it runs: the setup first, then each statement with its semicolon, inside the transaction’s
    /// statements when several run together. For a kind that runs batches, each of those is a batch of its own, ending
    /// with the batch separator’s line.
    var script: String {
        let parts = setup + (runsInTransaction ? [begin] : []) + statements + (runsInTransaction ? [commit] : [])
        guard let separator = batchSeparator else { return parts.map { $0 + ";" }.joined(separator: "\n") }
        let batches = parts.map(Self.terminated).filter { !$0.isEmpty }
        return batches.map { $0 + "\n" + separator + "\n" }.joined(separator: "\n")
    }

    /// What runs, in order, each sent on its own: the setup, the transaction’s beginning, the statements and the
    /// commit, each ending with a semicolon (a batch’s own semicolon, or a comment at its end, kept as it is).
    var sentStatements: [String] {
        let parts = setup + (runsInTransaction ? [begin] : []) + statements + (runsInTransaction ? [commit] : [])
        return batchSeparator == nil ? parts.map { $0 + ";" } : parts.map(Self.terminated).filter { !$0.isEmpty }
    }

    /// A batch as it’s sent and shown: without the white space around it, and ending with a semicolon unless it ends
    /// with one already or with a line comment, which a semicolon would join.
    static func terminated(_ statement: String) -> String {
        let text = statement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.hasSuffix(";") else { return text }
        let lastLine = text.split(separator: "\n", omittingEmptySubsequences: false).last ?? ""
        if lastLine.trimmingCharacters(in: .whitespaces).hasPrefix("--") { return text }
        return text + ";"
    }

    /// What the review says about how it runs.
    var note: String {
        if let runNote { return runNote }
        return switch mode {
        case .together where statements.count > 1:
            "The statements run in one transaction: if one fails, none of them is applied."
        case .together:
            "It runs in \(database)."
        case .eachOnItsOwn where statements.count > 1:
            "Each statement runs on its own, outside a transaction: if one fails, the ones before it stay done."
        case .eachOnItsOwn:
            "It runs on its own, outside a transaction."
        }
    }

    /// Why a statement failed: the server’s message, which statement it was when there were several, and what that
    /// left applied: nothing when the transaction was rolled back, or the statements before it when each ran on its own.
    struct Failure: Error, LocalizedError, Sendable {
        let message: String
        /// 1-based, when the change had several statements.
        let statement: Int?
        let count: Int
        /// The statements applied before the failing one, which stay applied; nil when that isn’t known.
        var applied: [String]?
        /// The statements ran in one transaction, rolled back when one failed: nothing was changed.
        var rolledBack = false
        /// The error the statement threw, so a lost connection can be told apart.
        var cause: (any Error)?

        var errorDescription: String? {
            if cause is CancellationError, let statement { return Self.stopped(at: statement, of: count, applied: applied?.count, rolledBack: rolledBack) }
            guard let statement, count > 1 else { return message }
            var text = "Statement \(statement) of \(count) failed: " + message
            if rolledBack {
                text += " The transaction was rolled back, so nothing was changed."
            } else if let applied {
                text += applied.isEmpty ? " Nothing was applied." : applied.count == 1
                    ? " The statement before it was applied, and stays applied." : " The \(applied.count) statements before it were applied, and stay applied."
            }
            return text
        }

        /// What a change that was stopped (its task was cancelled) says: where, and what that leaves.
        static func stopped(at statement: Int?, of count: Int, applied: Int?, rolledBack: Bool) -> String {
            if rolledBack { return "Stopped. The transaction was rolled back, so nothing was changed." }
            let undone = " The server undoes a statement that’s stopped part way, unless it had just finished: refresh to see."
            guard let statement, count > 1 else { return "Stopped." + undone }
            let before = switch applied {
            case nil, 0?: ""
            case 1?: " The statement before it was applied, and stays applied."
            case let applied?: " The \(applied) statements before it were applied, and stay applied."
            }
            return "Stopped at statement \(statement) of \(count)." + undone + before
        }

        /// The failure of the statement at `index` (from 0) of `count`; `applied` are the statements that stay applied
        /// (nil when that isn’t known), and `rolledBack` says the transaction undid everything.
        static func of(_ error: any Error, at index: Int, count: Int, applied: [String]? = nil, rolledBack: Bool = false) -> Failure {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return Failure(message: message, statement: index + 1, count: count, applied: applied, rolledBack: rolledBack, cause: error)
        }

        /// The failure with the kind’s advice, when a lock kept its statement from running.
        func advised(by syntax: any RelationalSyntax) -> Failure {
            Failure(message: RelationalChange.advised(message, cause, by: syntax), statement: statement, count: count, applied: applied, rolledBack: rolledBack,
                    cause: cause)
        }
    }

    /// A failure’s message, with the kind’s advice after it when a lock kept the statement from running
    /// (`RelationalChangeLocking`).
    static func advised(_ message: String, _ cause: (any Error)?, by syntax: any RelationalSyntax) -> String {
        guard let cause, let advice = (syntax as? any RelationalChangeLocking)?.changeLockAdvice(cause) else { return message }
        return message + (message.hasSuffix(".") ? " " : ". ") + advice
    }

    /// Runs the statements on a session: together in a transaction (rolled back when one fails), or each on its own; on
    /// a connection of its own when `usesOwnConnection` is set (with the setup run first), else on pooled connections.
    /// A failure says which statement failed and what stays applied.
    func run(on session: any RelationalSession) async throws {
        if usesOwnConnection {
            let connection = try await session.openConnection(to: database)
            do {
                try await run(on: connection)
            } catch {
                await connection.close()
                throw error
            }
            await connection.close()
            return
        }
        let statements = statements.map { $0 + ";" }
        let count = statements.count
        if mode == .eachOnItsOwn || count == 1 {
            for (index, statement) in statements.enumerated() {
                do {
                    _ = try await session.execute(statement, in: database)
                } catch {
                    throw Failure.of(error, at: index, count: count, applied: Array(self.statements.prefix(index)))
                }
            }
            return
        }
        let (begin, commit, rollback, setup) = (begin, commit, rollback, setup)
        try await session.withConnection(to: database) { connection in
            for statement in setup { _ = try await connection.execute(statement + ";") }
            _ = try await connection.execute(begin)
            for (index, statement) in statements.enumerated() {
                do {
                    _ = try await connection.execute(statement)
                } catch {
                    _ = try? await connection.execute(rollback)
                    throw Failure.of(error, at: index, count: count, applied: [], rolledBack: true)
                }
            }
            // A commit can fail too (SQLite's, when foreign keys whose checks waited for it fail them): it's rolled back.
            do {
                _ = try await connection.execute(commit)
            } catch {
                _ = try? await connection.execute(rollback)
                throw Failure.of(error, at: count - 1, count: count, applied: [], rolledBack: true)
            }
        }
    }

    /// Runs the change on one connection, in order: the setup, then the statements (in a transaction when they run
    /// together), each sent as it’s shown. A failure rolls the transaction back and says what stays applied.
    func run(on connection: any RelationalConnection) async throws {
        let count = statements.count
        let together = runsInTransaction
        func sent(_ statement: String) -> String { batchSeparator == nil ? statement + ";" : Self.terminated(statement) }
        for statement in setup { _ = try await connection.execute(sent(statement)) }
        if together { _ = try await connection.execute(sent(begin)) }
        for (index, statement) in statements.enumerated() {
            do {
                _ = try await connection.execute(sent(statement))
            } catch {
                if together { try? await Self.finish(sent(rollback), on: connection) }
                throw Failure.of(error, at: index, count: count, applied: together ? [] : Array(statements.prefix(index)), rolledBack: together)
            }
        }
        if together {
            do {
                try Task.checkCancellation()
                try await Self.finish(sent(commit), on: connection)
            } catch {
                try? await Self.finish(sent(rollback), on: connection)
                throw Failure.of(error, at: count - 1, count: count, applied: [], rolledBack: true)
            }
        }
    }

    /// Runs a commit or a rollback, which Stop doesn’t reach once it has begun: it ends one way or the other.
    static func finish(_ sql: String, on connection: any RelationalConnection) async throws {
        _ = try await Task { try await connection.execute(sql) }.value
    }
}

/// What a kind’s dialect adds to changes that may wait for another session’s locks: how long they wait, what to do when a
/// lock isn’t given up, and that one that’s running can be stopped from its sheet. MySQL’s has it (a change there waits
/// for every open transaction that has read the table, for a year unless told otherwise); without it changes run as they
/// come, and end by themselves.
nonisolated protocol RelationalChangeLocking: Sendable {
    /// Statements run first on a change’s own connection, so that it waits only so long for a lock.
    var changeLockSetup: [String] { get }

    /// What to do about a statement that a lock kept from running, in a sentence or two; nil when it failed otherwise.
    func changeLockAdvice(_ error: any Error) -> String?
}

/// What a kind’s dialect says about statements that can’t share a transaction: one the database runs only outside a
/// transaction block, or one that commits the transaction it’s in (Redshift’s TRUNCATE). A change of several statements
/// meant to run together then runs each on its own, and the review says why.
nonisolated protocol RelationalStatementIsolation: Sendable {
    /// What the review says when the statements can’t run together in one transaction, in a sentence or two; nil when
    /// they can.
    func oneAtATimeNote(for statements: [String]) -> String?

    /// Whether dropping these objects together runs each DROP on its own, outside a transaction: true when the database
    /// drops one of them only outside a transaction block, which its DROP statement doesn’t show (Redshift’s external
    /// tables). False unless the dialect says otherwise.
    func dropsOneAtATime(_ targets: [RelationalDefinitionTarget]) -> Bool

    /// What the review of a drop that runs each DROP on its own (`dropsOneAtATime`) says about how it runs, in place of
    /// the words for its mode: why, in a sentence, for its `statementCount` statements. Nil for those words, unless the
    /// dialect says otherwise.
    func dropOneAtATimeNote(_ targets: [RelationalDefinitionTarget], statementCount: Int) -> String?
}

nonisolated extension RelationalStatementIsolation {
    func dropsOneAtATime(_ targets: [RelationalDefinitionTarget]) -> Bool { false }

    func dropOneAtATimeNote(_ targets: [RelationalDefinitionTarget], statementCount: Int) -> String? { nil }
}

/// A choice that changes the SQL a review runs: CASCADE, RESTART IDENTITY, CONCURRENTLY, WITH (ONLINE = ON)…
struct RelationalChangeOption: Identifiable, Equatable {
    let id: String
    let title: String
    var help: String?
    var isOn: Bool
}

/// A connection a review runs its change on: every SQL kind’s open connection conforms.
@MainActor
protocol RelationalChangeRunning: RelationalConnectionDisplay {
    /// Connected, so a change can run.
    var isConnected: Bool { get }
    /// The kind’s SQL, for coloring the review.
    var changeSyntax: any RelationalSyntax { get }
    /// What the review calls the statements it shows: SQL, unless the kind’s language has a name of its own
    /// (DynamoDB’s PartiQL).
    var changeLanguage: String { get }
    /// Whether a change that’s running can be stopped (`RelationalChangeState.stop`): cancelling it has the server stop
    /// the statement that’s running. No, unless the kind says so (`RelationalChangeLocking`).
    var stopsChanges: Bool { get }
    /// Runs a change, throwing the failing statement’s error (`RelationalChange.Failure`).
    func runChange(_ change: RelationalChange) async throws
}

extension RelationalChangeRunning {
    var stopsChanges: Bool { false }
    var changeLanguage: String { "SQL" }
}

/// The Review SQL sheet’s contents: what the change does, its choices, the exact SQL they make, and Run. A change
/// that can’t be undone can ask for a name to be typed first (`confirmName`), and one that can’t keep everything it
/// should for a box to be ticked (`acknowledgment`).
@Observable
final class RelationalChangeState: Identifiable {
    /// The review being shown, for the self-tests.
    static weak var shown: RelationalChangeState?

    let id = UUID()
    let title: String
    let message: String
    let actionTitle: String
    let isDestructive: Bool
    let connection: any RelationalChangeRunning
    var options: [RelationalChangeOption]
    /// The name to type before Run works (a database’s, a table’s), or nil.
    let confirmName: String?
    var typedName = ""
    /// What the person ticks a box to accept before Run works, in a sentence: what the change can’t keep (a Redshift
    /// rebuild by someone who isn’t a superuser leaves out the grants SHOW GRANTS doesn’t list to them); nil for none.
    var acknowledgment: String?
    var isAcknowledged = false
    private(set) var isRunning = false
    /// Stop was clicked: the server is stopping the statement that’s running.
    private(set) var isStopping = false
    @ObservationIgnored private var runTask: Task<Void, any Error>?
    private(set) var problem: String?
    /// Why the last run failed, with what it left applied (`RelationalChange.Failure.applied`).
    private(set) var failure: RelationalChange.Failure?
    /// A note under the SQL: what’s worth knowing before running it.
    var warning: String?
    /// What the person should know before it runs, a sentence each (a rebuild’s list of what’s made again or lost),
    /// listed under the SQL with `notesTitle` over them: as the options are now, when they change what's worth knowing
    /// (`notesFor`).
    var notes: [String] {
        get { notesFor?(chosen) ?? fixedNotes }
        set { fixedNotes = newValue }
    }
    private var fixedNotes: [String]
    var notesTitle = "What to know"
    /// A big script (a table’s rebuild): the sheet is wider, and its SQL taller.
    var isLarge = false
    @ObservationIgnored private let build: ([String: Bool]) -> RelationalChange
    /// The notes for the options chosen, in place of the fixed ones, when an option changes them (a rename turned off).
    @ObservationIgnored private let notesFor: (([String: Bool]) -> [String])?
    /// After the change is made: refresh what shows it.
    @ObservationIgnored var onDone: (() -> Void)?
    /// After a failure that left some statements applied (they ran each on its own): refresh what shows them.
    @ObservationIgnored var onPartlyApplied: (() -> Void)?
    @ObservationIgnored var close: () -> Void = {}

    init(title: String, message: String, actionTitle: String, isDestructive: Bool = false, connection: any RelationalChangeRunning,
         options: [RelationalChangeOption] = [], confirmName: String? = nil, warning: String? = nil, notes: [String] = [],
         notesFor: (([String: Bool]) -> [String])? = nil, build: @escaping ([String: Bool]) -> RelationalChange) {
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.isDestructive = isDestructive
        self.connection = connection
        self.options = options
        self.confirmName = confirmName
        self.warning = warning
        self.fixedNotes = notes
        self.notesFor = notesFor
        self.build = build
    }

    /// A review of statements with no choices to make.
    convenience init(title: String, message: String, actionTitle: String, isDestructive: Bool = false, connection: any RelationalChangeRunning,
                     change: RelationalChange, confirmName: String? = nil, warning: String? = nil, notes: [String] = []) {
        self.init(title: title, message: message, actionTitle: actionTitle, isDestructive: isDestructive, connection: connection,
                  confirmName: confirmName, warning: warning, notes: notes) { _ in change }
    }

    /// Each option's choice, by its id.
    var chosen: [String: Bool] { Dictionary(options.map { ($0.id, $0.isOn) }, uniquingKeysWith: { first, _ in first }) }

    var change: RelationalChange { build(chosen) }

    func isOn(_ option: String) -> Bool { options.first { $0.id == option }?.isOn ?? false }

    var isConfirmed: Bool { confirmName.map { typedName == $0 } ?? true }

    var canRun: Bool {
        !isRunning && isConfirmed && (acknowledgment == nil || isAcknowledged) && !change.statements.isEmpty && connection.isConnected
            && !connection.isReadOnly
    }

    /// Runs the change; true when it was made. A failure stays on the sheet with the server’s message and what it left
    /// applied; when some statements stay applied, what shows them is refreshed (`onPartlyApplied`).
    @discardableResult
    func run() async -> Bool {
        guard canRun else { return false }
        problem = nil
        failure = nil
        isRunning = true
        let change = change
        let task = Task { try await connection.runChange(change) }
        runTask = task
        defer {
            isRunning = false
            isStopping = false
            runTask = nil
        }
        do {
            try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch {
            problem = isStopping && error is CancellationError ? "Stopped before anything ran, so nothing was changed." : OpenConnection.message(error)
            failure = error as? RelationalChange.Failure
            if let applied = failure?.applied, !applied.isEmpty { onPartlyApplied?() }
            return false
        }
        close()
        onDone?()
        return true
    }

    /// Whether the change is running and can be stopped.
    var canStop: Bool { isRunning && connection.stopsChanges }

    /// Stop: the server is asked to stop the statement that’s running, and none after it runs.
    func stop() {
        guard canStop, !isStopping else { return }
        isStopping = true
        runTask?.cancel()
    }

    /// Shows the review over `window`.
    func present(over window: NSWindow?) {
        RelationalChangeState.shown = self
        RelationalSheet.present(title, over: window) { closer in
            self.close = { [weak self] in
                closer.close()
                if RelationalChangeState.shown === self { RelationalChangeState.shown = nil }
            }
            return RelationalReviewSheet(state: self)
        }
    }
}

/// Shows SwiftUI sheets over a window (or on their own, without one).
@MainActor
enum RelationalSheet {
    static func present<Content: View>(_ title: String, over window: NSWindow?, resizable: Bool = false,
                                       content: (SheetCloser) -> Content) {
        let closer = SheetCloser()
        let host = NSHostingController(rootView: content(closer))
        host.sizingOptions = .preferredContentSize
        let sheet = NSWindow(contentViewController: host)
        sheet.title = title
        sheet.styleMask = resizable ? [.titled, .closable, .resizable] : [.titled, .closable]
        sheet.isReleasedWhenClosed = false
        closer.window = sheet
        if let window {
            window.beginSheet(sheet)
        } else {
            sheet.center()
            sheet.makeKeyAndOrderFront(nil)
        }
    }
}

/// The Review SQL sheet on its own: a drop, a rename, a truncate, maintenance.
struct RelationalReviewSheet: View {
    @Bindable var state: RelationalChangeState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            RelationalReviewPane(state: state)
                .padding(18)
            Divider()
            RelationalReviewButtons(state: state, back: nil)
                .padding(14)
        }
        .frame(width: state.isLarge ? 760 : 600)
    }
}

/// What a review shows: the change’s title and what it does, its choices, the SQL, how it runs, and what went wrong.
struct RelationalReviewPane: View {
    @Bindable var state: RelationalChangeState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: state.isDestructive ? "exclamationmark.triangle.fill" : "doc.text.magnifyingglass")
                    .foregroundStyle(state.isDestructive ? Theme.warning : Theme.accent)
                Text(state.title).font(.db(15, .bold)).fixedSize(horizontal: false, vertical: true)
            }
            if !state.message.isEmpty {
                Text(state.message).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            if !state.options.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach($state.options) { $option in
                        Toggle(isOn: $option.isOn) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(option.title).font(.db(12))
                                if let help = option.help {
                                    Text(help).font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        .toggleStyle(.checkbox)
                        .disabled(state.isRunning)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(state.connection.changeLanguage).font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(state.change.script, forType: .string)
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc").font(.db(11))
                    }
                    .buttonStyle(.borderless)
                    .help("Copy the \(state.connection.changeLanguage)")
                }
                RelationalSQLText(text: state.change.script, syntax: state.connection.changeSyntax, showsLineNumbers: false, wraps: true, fontSize: 12,
                                  accessibilityLabel: "\(state.connection.changeLanguage) to run")
                    .frame(height: sqlHeight)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                Text(state.change.note).font(.db(11)).foregroundStyle(Theme.textSecondary)
            }
            if !state.notes.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(state.notesTitle).font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                    if state.isLarge {
                        ScrollView { notesList }.frame(maxHeight: 132)
                    } else {
                        notesList
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if let warning = state.warning {
                Label(warning, systemImage: "info.circle.fill")
                    .font(.db(11.5)).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
            }
            if let acknowledgment = state.acknowledgment {
                Toggle(isOn: $state.isAcknowledged) {
                    Text(acknowledgment).font(.db(12)).fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(.checkbox)
                .disabled(state.isRunning)
            }
            if let name = state.confirmName {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Type “\(name)” to confirm.").font(.db(12))
                    TextField(name, text: $state.typedName)
                        .textFieldStyle(.roundedBorder)
                        .font(.code(12))
                        .disabled(state.isRunning)
                        .accessibilityLabel("The name, to confirm")
                }
            }
            if let problem = state.problem {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.danger)
                        Text(problem).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let applied = state.failure?.applied, !applied.isEmpty {
                        RelationalAppliedList(statements: applied)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.danger.opacity(0.08)))
            }
        }
    }

    /// The notes, a bullet each.
    private var notesList: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(state.notes.enumerated()), id: \.offset) { _, note in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("•").font(.db(11.5)).foregroundStyle(Theme.textTertiary)
                    Text(note).font(.db(11.5)).foregroundStyle(Theme.textPrimary).fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Tall enough for the statements, up to a point (then it scrolls).
    private var sqlHeight: CGFloat {
        min(max(RelationalSQLText.height(of: state.change.script, width: state.isLarge ? 724 : 564), 52), state.isLarge ? 300 : 260)
    }
}

/// What a failed change left applied: each statement that ran before the failing one, by its first line, under
/// “Applied so far”.
struct RelationalAppliedList: View {
    let statements: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Applied so far").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
            ForEach(Array(statements.enumerated()), id: \.offset) { index, statement in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(index + 1).").font(.db(11)).foregroundStyle(Theme.textTertiary).monospacedDigit()
                    Text(Self.firstLine(of: statement)).font(.code(11)).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.tail)
                        .help(statement)
                }
            }
        }
        .padding(.leading, 24)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Applied so far: \(statements.count) \(statements.count == 1 ? "statement" : "statements")")
    }

    /// A statement’s first line that isn’t empty or a comment.
    static func firstLine(of statement: String) -> String {
        let lines = statement.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        return lines.first { !$0.isEmpty && !$0.hasPrefix("--") } ?? lines.first ?? statement
    }
}

/// A change sheet’s Cancel; while its change runs, Stop, when the kind can stop it.
struct RelationalCancelButton: View {
    /// The change the sheet runs, once there is one.
    let running: RelationalChangeState?
    let cancel: () -> Void

    var body: some View {
        if let running, running.canStop {
            RelationalStopOrCancel(isRunning: true, isStopping: running.isStopping, stop: { running.stop() }, cancel: cancel)
        } else {
            Button("Cancel", action: cancel)
                .keyboardShortcut(.cancelAction)
                .disabled(running?.isRunning == true)
        }
    }
}

/// Cancel (or Close), and Stop while what the sheet runs can be stopped.
struct RelationalStopOrCancel: View {
    let isRunning: Bool
    let isStopping: Bool
    var title = "Cancel"
    let stop: () -> Void
    let cancel: () -> Void

    var body: some View {
        if isRunning {
            Button(isStopping ? "Stopping…" : "Stop", action: stop)
                .keyboardShortcut(.cancelAction)
                .disabled(isStopping)
                .help("Ask the server to stop the statement that’s running")
        } else {
            Button(title, action: cancel)
                .keyboardShortcut(.cancelAction)
        }
    }
}

/// A review’s buttons: Back (to the form it came from), Cancel (Stop, while it runs) and the action.
struct RelationalReviewButtons: View {
    @Bindable var state: RelationalChangeState
    let back: (() -> Void)?

    var body: some View {
        HStack {
            if let back {
                Button("Back", action: back).disabled(state.isRunning)
            }
            Spacer()
            if state.isRunning { ProgressView().controlSize(.small) }
            if state.connection.isReadOnly {
                Label("The connection is read-only.", systemImage: "lock.fill").font(.db(11)).foregroundStyle(Theme.textSecondary)
            }
            RelationalCancelButton(running: state) { state.close() }
            Button(state.actionTitle) { Task { await state.run() } }
                .keyboardShortcut(.defaultAction)
                .tint(state.isDestructive ? Theme.danger : nil)
                .disabled(!state.canRun)
        }
    }
}
