import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A change PuggleDB is about to make to a database: the statements that make it, where they run, and how. It's
/// shown as SQL before it runs (`PostgresChangeState`), and run by `run(on:)`.
nonisolated struct PostgresChange: Sendable, Equatable {
    enum Mode: Sendable, Equatable {
        /// In one transaction: every statement is applied, or none is when one fails.
        case together
        /// One statement at a time, each outside a transaction: what PostgreSQL won't run in one (CREATE and DROP
        /// DATABASE, VACUUM, CONCURRENTLY…).
        case eachOnItsOwn
    }

    /// Each statement, without its closing semicolon.
    var statements: [String]
    var mode: Mode = .together
    /// The database they run in.
    var database: String

    /// The SQL exactly as it runs: each statement with its semicolon, between BEGIN and COMMIT when several run
    /// together.
    var script: String {
        let lines = statements.map { $0 + ";" }
        if mode == .together, statements.count > 1 { return (["BEGIN;"] + lines + ["COMMIT;"]).joined(separator: "\n") }
        return lines.joined(separator: "\n")
    }

    /// What the review says about how it runs.
    var note: String {
        switch mode {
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

    /// Why a statement failed: the server's message, and which statement it was when there were several.
    struct Failure: Error, LocalizedError, Sendable {
        let message: String
        /// 1-based, when the change had several statements.
        let statement: Int?
        let count: Int

        var errorDescription: String? {
            guard let statement, count > 1 else { return message }
            return "Statement \(statement) of \(count) failed: " + message
        }
    }

    /// Runs the statements on `session`: together in a transaction (rolled back when one fails), or each on its own.
    func run(on session: any PostgresSession) async throws {
        let statements = statements.map { $0 + ";" }
        let count = statements.count
        @Sendable func failure(_ error: any Error, at index: Int) -> Failure {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return Failure(message: message, statement: index + 1, count: count)
        }
        if mode == .eachOnItsOwn || count == 1 {
            for (index, statement) in statements.enumerated() {
                do {
                    _ = try await session.execute(statement, in: database)
                } catch {
                    throw failure(error, at: index)
                }
            }
            return
        }
        try await session.withConnection(to: database) { connection in
            _ = try await connection.execute("BEGIN")
            for (index, statement) in statements.enumerated() {
                do {
                    _ = try await connection.execute(statement)
                } catch {
                    _ = try? await connection.execute("ROLLBACK")
                    throw failure(error, at: index)
                }
            }
            _ = try await connection.execute("COMMIT")
        }
    }
}

/// A choice that changes the SQL a review runs: CASCADE, RESTART IDENTITY, CONCURRENTLY…
struct PostgresChangeOption: Identifiable, Equatable {
    let id: String
    let title: String
    var help: String?
    var isOn: Bool
}

/// The Review SQL sheet's contents: what the change does, its choices, the exact SQL they make, and Run. A change
/// that can't be undone can ask for a name to be typed first (`confirmName`).
@Observable
final class PostgresChangeState: Identifiable {
    /// The review being shown, for the self-test.
    static weak var shown: PostgresChangeState?

    let id = UUID()
    let title: String
    let message: String
    let actionTitle: String
    let isDestructive: Bool
    let connection: PostgresOpenConnection
    var options: [PostgresChangeOption]
    /// The name to type before Run works (a database's, a table's), or nil.
    let confirmName: String?
    var typedName = ""
    private(set) var isRunning = false
    private(set) var problem: String?
    /// A note under the SQL: what's worth knowing before running it.
    var warning: String?
    @ObservationIgnored private let build: ([String: Bool]) -> PostgresChange
    /// After the change is made: refresh what shows it.
    @ObservationIgnored var onDone: (() -> Void)?
    @ObservationIgnored var close: () -> Void = {}

    init(title: String, message: String, actionTitle: String, isDestructive: Bool = false, connection: PostgresOpenConnection,
         options: [PostgresChangeOption] = [], confirmName: String? = nil, warning: String? = nil,
         build: @escaping ([String: Bool]) -> PostgresChange) {
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.isDestructive = isDestructive
        self.connection = connection
        self.options = options
        self.confirmName = confirmName
        self.warning = warning
        self.build = build
    }

    /// A review of statements with no choices to make.
    convenience init(title: String, message: String, actionTitle: String, isDestructive: Bool = false, connection: PostgresOpenConnection,
                     change: PostgresChange, confirmName: String? = nil, warning: String? = nil) {
        self.init(title: title, message: message, actionTitle: actionTitle, isDestructive: isDestructive, connection: connection,
                  confirmName: confirmName, warning: warning) { _ in change }
    }

    var change: PostgresChange {
        build(Dictionary(options.map { ($0.id, $0.isOn) }, uniquingKeysWith: { first, _ in first }))
    }

    func isOn(_ option: String) -> Bool { options.first { $0.id == option }?.isOn ?? false }

    var isConfirmed: Bool { confirmName.map { typedName == $0 } ?? true }

    var canRun: Bool { !isRunning && isConfirmed && !change.statements.isEmpty && connection.session != nil && !connection.isReadOnly }

    /// Runs the change; true when it was made. A failure stays on the sheet with the server's message.
    @discardableResult
    func run() async -> Bool {
        guard canRun, let session = connection.session else { return false }
        problem = nil
        isRunning = true
        defer { isRunning = false }
        do {
            try await change.run(on: session)
        } catch {
            problem = OpenConnection.message(error)
            return false
        }
        close()
        onDone?()
        return true
    }

    /// Shows the review over `window`.
    func present(over window: NSWindow?) {
        PostgresChangeState.shown = self
        PostgresSheet.present(title, over: window) { closer in
            self.close = { [weak self] in
                closer.close()
                if PostgresChangeState.shown === self { PostgresChangeState.shown = nil }
            }
            return PostgresReviewSheet(state: self)
        }
    }
}

/// Shows SwiftUI sheets over a PostgreSQL window (or on their own, without one).
@MainActor
enum PostgresSheet {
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
struct PostgresReviewSheet: View {
    @Bindable var state: PostgresChangeState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PostgresReviewPane(state: state)
                .padding(18)
            Divider()
            PostgresReviewButtons(state: state, back: nil)
                .padding(14)
        }
        .frame(width: 600)
    }
}

/// What a review shows: the change's title and what it does, its choices, the SQL, how it runs, and what went wrong.
struct PostgresReviewPane: View {
    @Bindable var state: PostgresChangeState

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
                    Text("SQL").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(state.change.script, forType: .string)
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc").font(.db(11))
                    }
                    .buttonStyle(.borderless)
                    .help("Copy the SQL")
                }
                PostgresSQLText(text: state.change.script, showsLineNumbers: false, wraps: true, fontSize: 12, accessibilityLabel: "SQL to run")
                    .frame(height: sqlHeight)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                Text(state.change.note).font(.db(11)).foregroundStyle(Theme.textSecondary)
            }
            if let warning = state.warning {
                Label(warning, systemImage: "info.circle.fill")
                    .font(.db(11.5)).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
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
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.danger)
                    Text(problem).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.danger.opacity(0.08)))
            }
        }
    }

    /// Tall enough for the statements, up to a point (then it scrolls).
    private var sqlHeight: CGFloat {
        min(max(PostgresSQLText.height(of: state.change.script, width: 564), 52), 260)
    }
}

/// A review's buttons: Back (to the form it came from), Cancel and the action.
struct PostgresReviewButtons: View {
    @Bindable var state: PostgresChangeState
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
            Button("Cancel") { state.close() }
                .keyboardShortcut(.cancelAction)
                .disabled(state.isRunning)
            Button(state.actionTitle) { Task { await state.run() } }
                .keyboardShortcut(.defaultAction)
                .tint(state.isDestructive ? Theme.danger : nil)
                .disabled(!state.canRun)
        }
    }
}
