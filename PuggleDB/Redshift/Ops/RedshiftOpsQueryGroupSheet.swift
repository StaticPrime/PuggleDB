import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// Set Query Group…: a console's query group, kept as one of its session options (`query_group`, a choice whose value
/// is the label, empty for none; `RedshiftConsoleOptions`). The console sends its options at once and again each time it
/// connects, so the group lasts as long as the console does, written as `SET query_group TO '…'`, or `RESET query_group`
/// for none.
@Observable
final class RedshiftOpsQueryGroupSheet {
    /// The sheet showing now, for the self-tests.
    static weak var shown: RedshiftOpsQueryGroupSheet?

    /// The session option's ID: the setting's name.
    static let optionID = RedshiftConsoleOptions.queryGroup

    let console: RelationalConsoleModel
    let deployment: RedshiftDeployment
    /// Who's signed in, when a tool has read it: what the superuser label means depends on it.
    let viewer: RedshiftOpsViewer?
    var label: String
    private(set) var isApplying = false
    private(set) var problem: String?
    @ObservationIgnored var close: () -> Void = {}

    init(console: RelationalConsoleModel, viewer: RedshiftOpsViewer?) {
        self.console = console
        self.viewer = viewer
        deployment = RedshiftOpsTools.deployment(of: console.connection)
        label = Self.queryGroup(of: console)
    }

    // MARK: A console's query group

    /// A console's query group: what its session says is in effect, as last read, else the one it keeps; empty for none.
    static func queryGroup(of console: RelationalConsoleModel) -> String {
        if case .choice(let value)? = console.sessionOptionsInEffect[optionID] { return value }
        return RedshiftConsoleOptions.queryGroupName(in: console.sessionOptions) ?? ""
    }

    /// Why a console's query group can't be set now; nil when it can.
    static func refusal(for console: RelationalConsoleModel) -> String? {
        guard console.connection.redshiftSession != nil else { return RedshiftOpsTools.notSignedIn(console.connection) }
        guard console.support != nil else { return "This console doesn’t keep session options, so it can’t keep a query group." }
        return console.isBusy ? "The console is busy: wait for it to finish." : nil
    }

    /// The console's options with the query group set to `label` (none for an empty one), the others as they are: the
    /// console's own, else the ones it starts with.
    static func options(of console: RelationalConsoleModel, label: String) -> [RelationalSessionOption] {
        let kept = console.sessionOptions.isEmpty ? console.preferences.sessionOptions : console.sessionOptions
        return RedshiftConsoleOptions.setting(queryGroup: label.trimmingCharacters(in: .whitespaces), in: kept)
    }

    /// Shows the sheet for a console over `window`.
    static func present(for console: RelationalConsoleModel, viewer: RedshiftOpsViewer?, over window: NSWindow?) {
        guard refusal(for: console) == nil else { return }
        let sheet = RedshiftOpsQueryGroupSheet(console: console, viewer: viewer)
        shown = sheet
        RelationalSheet.present("Set Query Group", over: window) { closer in
            sheet.close = { [weak sheet] in
                closer.close()
                if RedshiftOpsQueryGroupSheet.shown === sheet { RedshiftOpsQueryGroupSheet.shown = nil }
            }
            return RedshiftOpsQueryGroupView(sheet: sheet)
        }
    }

    // MARK: Setting it

    var trimmed: String { label.trimmingCharacters(in: .whitespaces) }

    var notes: [String] { RedshiftOpsQueryGroup.notes(for: trimmed, deployment: deployment, viewer: viewer) }

    /// The statement the console sends for it.
    var statement: String { RedshiftOpsQueryGroup.statement(for: trimmed) }

    var labelProblem: String? { RedshiftOpsQueryGroup.problem(with: label) }

    var canApply: Bool { !isApplying && labelProblem == nil && Self.refusal(for: console) == nil }

    /// Sets the query group on the console; true when its session took it.
    @discardableResult
    func apply() async -> Bool {
        guard canApply else { return false }
        isApplying = true
        defer { isApplying = false }
        let options = Self.options(of: console, label: trimmed)
        await console.apply(options)
        guard console.sessionOptions == options else {
            problem = console.problem ?? "The console’s session didn’t take the query group."
            return false
        }
        problem = nil
        close()
        return true
    }
}

struct RedshiftOpsQueryGroupView: View {
    @Bindable var sheet: RedshiftOpsQueryGroupSheet

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Set Query Group").font(.db(15, .bold))
            Text("For the console in \(sheet.console.database)" + (RedshiftOpsConsoles.processID(of: sheet.console).map { ", session \($0)" } ?? "")
                + ". It lasts as long as the console, through reconnecting.")
                .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("Query group")
                TextField("Query group", text: $sheet.label, prompt: Text("None")).textFieldStyle(.roundedBorder).font(.code(12)).labelsHidden()
                    .onSubmit { Task { await sheet.apply() } }
            }
            Text(sheet.statement).font(.code(12)).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
            if let problem = sheet.labelProblem ?? sheet.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").font(.db(12)).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(sheet.notes, id: \.self) { note in
                    Text("• " + note).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Spacer()
                if sheet.isApplying { ProgressView().controlSize(.small) }
                Button("Cancel") { sheet.close() }.keyboardShortcut(.cancelAction)
                Button(sheet.trimmed.isEmpty ? "Reset" : "Set") { Task { await sheet.apply() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!sheet.canApply)
            }
        }
        .padding(18)
        .frame(width: 480)
    }
}
