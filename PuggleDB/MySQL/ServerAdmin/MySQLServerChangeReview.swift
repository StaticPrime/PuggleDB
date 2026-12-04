import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// Applies the administration's changes (`MySQLServerAdminChange`): the statements in order on one connection,
/// stopping at the first the server refuses with what was applied before it. A production connection asks again
/// before anything runs (typing its name for a bulk change); a missing privilege on the whole server turns the change's
/// area read-only (`MySQLServerAccess`).
@MainActor
@Observable
final class MySQLServerChangeRunner {
    private(set) var isRunning = false
    /// Stop was clicked: the server is stopping the statement that’s running.
    private(set) var isStopping = false
    @ObservationIgnored private var applying: Task<[RelationalMessage], any Error>?
    /// Why the last run stopped, with what was applied before it.
    var problem: String?
    /// The statements applied before the one that failed (passwords hidden), for “Applied so far”.
    private(set) var applied: [String] = []
    /// The last run was stopped: what it had applied by then isn't known.
    private(set) var wasStopped = false
    /// What the server said while applying (warnings and notes).
    private(set) var messages: [RelationalMessage] = []

    /// Applies a change; true when every statement was applied. `custom` replaces the plain apply (a kill that turns
    /// “already ended” into a sentence). `risk` nil asks nothing beyond the review (a check that only reads).
    func run(_ change: MySQLServerAdminChange, on connection: RelationalOpenConnection, area: MySQLServerAccess.Area?, risk: RelationalChangeRisk?,
             title: String, action: String, window: NSWindow?,
             apply custom: ((any MySQLSession) async throws -> [RelationalMessage])? = nil) async -> Bool {
        guard !isRunning, custom != nil || !change.isEmpty else { return false }
        guard let session = connection.mySQLSession else {
            problem = mySQLServerNotConnected
            return false
        }
        if connection.isReadOnly {
            problem = "The connection is read-only: PuggleDB changes nothing on it."
            return false
        }
        if let refusal = change.refusal {
            problem = refusal
            return false
        }
        // The review is the confirmation; a production connection asks again about every change (typing its name for
        // bulk ones), and any connection asks about a bulk one.
        if let risk, connection.isProduction || risk == .bulk,
           let controller = window?.windowController as? RelationalWindowController
            ?? connection.workspace?.hostWindow?.windowController as? RelationalWindowController {
            let message = connection.isProduction ? "“\(connection.name)” is a production connection: the change runs there as soon as you go ahead."
                : "The change runs on “\(connection.name)”."
            guard await controller.confirm(risk, on: connection, title: title, message: message, action: action) else { return false }
        }
        problem = nil
        applied = []
        wasStopped = false
        messages = []
        isRunning = true
        let applying = Task { if let custom { try await custom(session) } else { try await change.apply(session: session) } }
        self.applying = applying
        defer {
            isRunning = false
            isStopping = false
            self.applying = nil
        }
        do {
            messages = try await applying.value
            return true
        } catch let error as MySQLServerAdminChangeError {
            problem = error.errorDescription
            applied = Array(change.redactedStatements.prefix(error.failedStatement))
            MySQLServerAccess.of(connection).note(error, in: area)
            return false
        } catch {
            if error is CancellationError {
                if isStopping {
                    problem = RelationalChange.Failure.stopped(at: nil, of: change.statements.count, applied: nil, rolledBack: false)
                        + (change.statements.count > 1 ? " Any statement before it stays applied." : "")
                    wasStopped = true
                }
                return false
            }
            problem = MySQLServerText.message(error)
            connection.noteFailure(error)
            return false
        }
    }

    /// Stop: the server is asked to stop the statement that’s running, and none after it runs.
    func stop() {
        guard isRunning, !isStopping else { return }
        isStopping = true
        applying?.cancel()
    }

    /// What the server said, as one text for a notice; nil when it said nothing worth showing.
    var messageText: String? {
        let lines = messages.map(\.message).filter { !$0.isEmpty }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}

/// The SQL a change runs, as a sheet shows it: its passwords hidden (`redactedScript`), with Copy SQL for the script
/// exactly as it runs (`script`, passwords included), and its notes under it.
struct MySQLServerScriptPreview: View {
    let change: MySQLServerAdminChange
    let connection: RelationalOpenConnection
    var height: CGFloat?
    var emptyText = "Nothing to change yet."

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("SQL").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Button {
                    MySQLServerText.copy(change.script)
                } label: {
                    Label("Copy SQL", systemImage: "doc.on.doc").font(.db(11))
                }
                .buttonStyle(.borderless)
                .disabled(change.isEmpty)
                .help(change.secrets.isEmpty ? "Copy the SQL exactly as it runs" : "Copy the SQL exactly as it runs, passwords included")
            }
            Group {
                if change.isEmpty {
                    Text(emptyText).font(.db(11.5)).foregroundStyle(Theme.textTertiary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    RelationalSQLText(text: change.redactedScript, syntax: syntax, showsLineNumbers: false, wraps: true, fontSize: 11.5,
                                      accessibilityLabel: "SQL to run")
                }
            }
            .frame(height: height ?? min(max(RelationalSQLText.height(of: change.redactedScript, width: 560, fontSize: 11.5), 52), 220))
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
            if change.statements.count > 1 {
                Text("Each statement runs on its own, in order: \(connection.mySQLServerName) can’t roll these back together, so if one fails, the ones before it stay applied.")
                    .font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(change.notes, id: \.self) { note in
                Label(note, systemImage: "info.circle")
                    .font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var syntax: any RelationalSyntax { connection.dialect ?? MySQLDialect(server: nil) }
}

/// What stops a change from being applied, and what went wrong when it was: its problems (each blocks Apply), the
/// server's refusal (which replaces Apply, unless it only repeats a problem still to fix), the area's read-only sentence,
/// what applying it would also do (its warnings), and the last run's failure with the statements applied before it.
struct MySQLServerChangeStatus: View {
    let change: MySQLServerAdminChange
    let problems: [String]
    let runner: MySQLServerChangeRunner
    var areaRefusal: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !problems.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Theme.warning)
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(problems, id: \.self) { problem in
                            Text(problem).font(.db(12)).foregroundStyle(Theme.textPrimary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.warning.opacity(0.08)))
                .accessibilityElement(children: .combine)
            }
            if let refusal = change.refusal, !problems.contains(refusal) {
                MySQLServerProblemBox(text: refusal, symbol: "hand.raised.fill", color: Theme.warning)
            } else if change.refusal == nil, let areaRefusal {
                MySQLServerProblemBox(text: areaRefusal, symbol: "lock.fill", color: Theme.warning)
            }
            if change.refusal == nil {
                ForEach(change.warnings, id: \.self) { warning in
                    MySQLServerProblemBox(text: warning, symbol: "exclamationmark.triangle.fill", color: Theme.warning)
                }
            }
            if let problem = runner.problem {
                VStack(alignment: .leading, spacing: 6) {
                    MySQLServerProblemBox(text: problem)
                    if !runner.applied.isEmpty { RelationalAppliedList(statements: runner.applied) }
                }
            }
        }
    }
}

/// A change sheet's buttons: Cancel (Stop, while it runs) and the action, or only Close when the server is known to
/// refuse the change (its sentence shows above, in `MySQLServerChangeStatus`); a refusal that repeats one of the form's
/// problems keeps them, as fixing the problem lifts it.
struct MySQLServerChangeButtons: View {
    let change: MySQLServerAdminChange
    var problems: [String] = []
    let runner: MySQLServerChangeRunner
    let connection: RelationalOpenConnection
    let actionTitle: String
    var isDestructive = false
    let canApply: Bool
    let cancel: () -> Void
    let apply: () -> Void

    var body: some View {
        HStack {
            Spacer()
            if runner.isRunning { ProgressView().controlSize(.small) }
            if connection.isReadOnly {
                Label("The connection is read-only.", systemImage: "lock.fill").font(.db(11)).foregroundStyle(Theme.textSecondary)
            }
            if let refusal = change.refusal, !problems.contains(refusal) {
                Button("Close", action: cancel)
                    .keyboardShortcut(.cancelAction)
            } else {
                RelationalStopOrCancel(isRunning: runner.isRunning, isStopping: runner.isStopping, stop: { runner.stop() }, cancel: cancel)
                Button(actionTitle, action: apply)
                    .keyboardShortcut(.defaultAction)
                    .tint(isDestructive ? Theme.danger : nil)
                    .disabled(!canApply)
            }
        }
    }
}

/// A review of a change before it runs: what it does, choices that change it, what's wrong with it (each a sentence
/// that blocks Apply), the exact SQL with Copy SQL, and Apply, or the server's refusal in Apply's place. After applying,
/// `onDone` reads what the server has now.
@MainActor
@Observable
final class MySQLServerChangeReview: Identifiable {
    /// The review being shown, for the self-tests.
    static weak var shown: MySQLServerChangeReview?

    let id = UUID()
    let title: String
    let message: String
    let actionTitle: String
    let isDestructive: Bool
    /// How the connection asks again before it runs; nil for a change that only reads.
    let risk: RelationalChangeRisk?
    let connection: RelationalOpenConnection
    /// The part of the administration the change belongs to, which a privilege error turns read-only.
    let area: MySQLServerAccess.Area?
    var options: [RelationalChangeOption]
    let runner = MySQLServerChangeRunner()
    @ObservationIgnored private let build: ([String: Bool]) -> MySQLServerAdminChange
    @ObservationIgnored private let check: ([String: Bool]) -> [String]
    /// Replaces the plain apply (see `MySQLServerChangeRunner.run`).
    @ObservationIgnored var apply: ((any MySQLSession) async throws -> [RelationalMessage])?
    /// After the change is made, with what the server said.
    @ObservationIgnored var onDone: (([RelationalMessage]) -> Void)?
    /// After a failure that left some statements applied, or a stop that may have: refresh what shows them.
    @ObservationIgnored var onPartlyApplied: (() -> Void)?
    @ObservationIgnored var close: () -> Void = {}
    @ObservationIgnored weak var window: NSWindow?

    init(title: String, message: String, actionTitle: String, isDestructive: Bool = false, risk: RelationalChangeRisk? = .edit,
         connection: RelationalOpenConnection, area: MySQLServerAccess.Area?, options: [RelationalChangeOption] = [],
         problems: @escaping ([String: Bool]) -> [String] = { _ in [] }, build: @escaping ([String: Bool]) -> MySQLServerAdminChange) {
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.isDestructive = isDestructive
        self.risk = risk
        self.connection = connection
        self.area = area
        self.options = options
        self.build = build
        check = problems
    }

    /// A review of one fixed change, with no choices.
    convenience init(title: String, message: String, actionTitle: String, isDestructive: Bool = false, risk: RelationalChangeRisk? = .edit,
                     connection: RelationalOpenConnection, area: MySQLServerAccess.Area?, change: MySQLServerAdminChange, problems: [String] = []) {
        self.init(title: title, message: message, actionTitle: actionTitle, isDestructive: isDestructive, risk: risk, connection: connection,
                  area: area, problems: { _ in problems }, build: { _ in change })
    }

    private var values: [String: Bool] { Dictionary(options.map { ($0.id, $0.isOn) }, uniquingKeysWith: { first, _ in first }) }

    var change: MySQLServerAdminChange { build(values) }

    var problems: [String] { check(values) }

    func isOn(_ option: String) -> Bool { options.first { $0.id == option }?.isOn ?? false }

    /// Why the area is read-only now, if it is.
    var areaRefusal: String? { area.flatMap { MySQLServerAccess.of(connection).refusal($0) } }

    var canApply: Bool {
        let change = change
        return !runner.isRunning && problems.isEmpty && change.refusal == nil && areaRefusal == nil && (apply != nil || !change.isEmpty)
            && connection.mySQLSession != nil && !connection.isReadOnly
    }

    /// Applies the change; true when it was made. A failure stays on the sheet with the server's message and what was
    /// applied before it.
    @discardableResult
    func run() async -> Bool {
        guard canApply else { return false }
        let ok = await runner.run(change, on: connection, area: area, risk: risk, title: title, action: actionTitle, window: window, apply: apply)
        guard ok else {
            if !runner.applied.isEmpty || runner.wasStopped { onPartlyApplied?() }
            return false
        }
        let messages = runner.messages
        close()
        onDone?(messages)
        return true
    }

    /// Shows the review over `window`.
    func present(over window: NSWindow?) {
        self.window = window
        MySQLServerChangeReview.shown = self
        RelationalSheet.present(title, over: window) { closer in
            self.close = { [weak self] in
                closer.close()
                if MySQLServerChangeReview.shown === self { MySQLServerChangeReview.shown = nil }
            }
            return MySQLServerChangeReviewSheet(review: self)
        }
    }
}

/// The review's sheet.
struct MySQLServerChangeReviewSheet: View {
    @Bindable var review: MySQLServerChangeReview

    var body: some View {
        let change = review.change
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: review.isDestructive ? "exclamationmark.triangle.fill" : "doc.text.magnifyingglass")
                        .foregroundStyle(review.isDestructive ? Theme.warning : Theme.accent)
                    Text(review.title).font(.db(15, .bold)).fixedSize(horizontal: false, vertical: true)
                }
                if !review.message.isEmpty {
                    Text(review.message).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                if !review.options.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach($review.options) { $option in
                            Toggle(isOn: $option.isOn) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(option.title).font(.db(12))
                                    if let help = option.help {
                                        Text(help).font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                            .toggleStyle(.checkbox)
                            .disabled(review.runner.isRunning)
                        }
                    }
                }
                MySQLServerScriptPreview(change: change, connection: review.connection)
                MySQLServerChangeStatus(change: change, problems: review.problems, runner: review.runner, areaRefusal: review.areaRefusal)
            }
            .padding(18)
            Divider()
            MySQLServerChangeButtons(change: change, problems: review.problems, runner: review.runner, connection: review.connection, actionTitle: review.actionTitle,
                                     isDestructive: review.isDestructive, canApply: review.canApply,
                                     cancel: { review.close() }, apply: { Task { await review.run() } })
                .padding(14)
        }
        .frame(width: 620)
    }
}
