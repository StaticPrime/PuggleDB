import AppKit
import PuggleDBKit
import SwiftUI

/// A SQL console tab: where it runs (connection › database, its session) with its transaction and its commands, the
/// SQL editor with Parameter Info, and below it the last run's messages and results (or all of it as text), the
/// console's plan, its client statistics and Query Code, over a status bar that says how the run went.
struct RelationalConsoleView: View {
    let model: RelationalConsoleModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalConsoleHeader(model: model, app: app)
            Divider()
            if model.showsResults {
                VSplitView {
                    editor
                        .frame(minHeight: 110, idealHeight: 260)
                    RelationalConsoleLowerPanes(model: model, app: app)
                        .frame(minHeight: 170, maxHeight: .infinity)
                }
            } else {
                editor
            }
            Divider()
            RelationalConsoleStatusBar(model: model)
        }
        .background(Theme.surface)
    }

    private var editor: some View {
        RelationalSQLEditor(model: model)
            .overlay(alignment: .topLeading) {
                if let help = model.signatureHelp {
                    GeometryReader { proxy in
                        // Under the caret's line, or over it when there's no room below; at the bottom without one.
                        let size = proxy.size
                        let anchor = model.signatureAnchor ?? (x: 10, top: size.height - 10, bottom: size.height - 10)
                        let fitsBelow = anchor.bottom + 66 < size.height
                        let mostWidth = min(640, max(size.width - 24, 200))
                        // A long call moves left as far as it needs to fit.
                        let room = max(340, min(RelationalParameterInfo.width(of: help), mostWidth) + 8)
                        ZStack(alignment: .topLeading) {
                            Color.clear
                            RelationalParameterInfo(help: help)
                                .frame(maxWidth: mostWidth, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .alignmentGuide(.top) { $0[fitsBelow ? .top : .bottom] }
                                .offset(x: min(max(anchor.x - 12, 8), max(8, size.width - room)), y: fitsBelow ? anchor.bottom + 4 : anchor.top - 4)
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
    }
}

// MARK: - The header

/// Where the console runs and what it can do: the database chooser, the session, the transaction (auto-commit or
/// manual, where it stands, Commit and Roll Back), Run, Run All or Stop, the plans, the history and the rest.
private struct RelationalConsoleHeader: View {
    let model: RelationalConsoleModel
    let app: AppModel
    @State private var showsHistory = false

    /// How much the bar leaves out to fit: the connection's name first (the window's title says it), then titles, then
    /// the history and the plans' menu (the menu bar has them).
    private enum Fit: Int {
        case everything, noPlace, fewerTitles, compact, minimal
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            bar(.everything)
            bar(.noPlace)
            bar(.fewerTitles)
            bar(.compact)
            bar(.minimal)
        }
        .frame(height: 38)
        .background(Theme.bar)
    }

    private func bar(_ fit: Fit) -> some View {
        let showsPlace = fit == .everything
        let compact = fit.rawValue >= Fit.compact.rawValue
        let minimal = fit == .minimal
        return HStack(spacing: 6) {
            ColorDot(color: Theme.connectionColor(model.connection.saved.color), size: 8)
            if showsPlace {
                Text(model.connection.name).font(.db(12)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                chevron
            }
            databaseMenu
            if showsPlace {
                Text("Console")
                    .font(.db(10.5, .semibold))
                    .foregroundStyle(Theme.accentText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Theme.accent.opacity(0.12)))
            }
            if model.connection.isProduction {
                ProductionCapsule(text: compact ? "Prod" : "Production", help: "A production server: runs that change data ask first")
            }
            if model.connection.isReadOnly {
                Group {
                    if compact { Image(systemName: "lock.fill") } else { Label("Read-Only", systemImage: "lock.fill") }
                }
                .font(.db(10.5))
                .foregroundStyle(Theme.textSecondary)
                .help("This connection is read-only: statements that change data aren’t run")
            }
            connectionState(compact: compact)
            Spacer(minLength: 8)
            transaction(compact: compact, labelsSwitch: !minimal)
            BarDivider().padding(.horizontal, 2)
            running(compact: fit.rawValue >= Fit.fewerTitles.rawValue, showsPlans: !minimal)
            BarDivider().padding(.horizontal, 2)
            if !minimal {
                IconButton(symbol: "clock.arrow.circlepath", help: "Query History (⌘Y)", size: 26, iconSize: 12) { showsHistory = true }
                    .popover(isPresented: $showsHistory, arrowEdge: .bottom) { history }
            }
            moreMenu
        }
        .padding(.horizontal, 12)
    }

    private var chevron: some View {
        Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
    }

    /// The databases that take connections, to move the console to.
    private var databaseMenu: some View {
        let names = (model.connection.databases ?? []).filter(\.allowsConnections).map(\.name)
        return Menu {
            // By the names' scalars: of two names that differ only in how an accent is written, each is a choice.
            ForEach(names.containsByScalars(model.database) ? names : [model.database] + names, id: \.scalarName) { name in
                Button {
                    model.switchDatabase(to: name)
                } label: {
                    if ScalarName.same(name, model.database) { Label(name, systemImage: "checkmark") } else { Text(name) }
                }
            }
        } label: {
            Label(model.database.isEmpty ? "No Database" : model.database, systemImage: "cylinder")
                .font(.db(12, .medium))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(model.isBusy)
        // An Azure SQL Database or Amazon Redshift connection reaches one database: another one is a new connection.
        .help(model.connection.isAzureSQLDatabase || model.connection.kind == .redshift
              ? "The database the console works in. Another one connects anew, so the session starts over."
              : "The database the console works in. Another one moves the console’s session there (USE).")
        .accessibilityLabel("Database")
    }

    /// Connecting, the session's (or connection's) number (or that it's unknown, where it may not be the server's), or why
    /// the console's connection failed with a way to try again.
    @ViewBuilder private func connectionState(compact: Bool) -> some View {
        switch model.connectionState {
        case .connecting:
            ProgressView().controlSize(.mini)
            if !compact { Text("Connecting…").font(.db(11)).foregroundStyle(Theme.textTertiary) }
        case .failed(let message):
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Theme.warning)
                .help(message)
                .accessibilityLabel("The console isn’t connected")
            Button("Reconnect") { model.reconnect() }
                .buttonStyle(.link)
                .font(.db(11.5))
                .help(message)
        case .ready:
            if let id = model.processID, !compact {
                Text("\(model.words.session) \(id)")
                    .font(.db(11))
                    .monospacedDigit()
                    .foregroundStyle(Theme.textTertiary)
                    .help(model.words.sessionHelp)
            } else if let note = model.processNote, !compact {
                Text("\(model.words.session) number unknown")
                    .font(.db(11))
                    .foregroundStyle(Theme.textTertiary)
                    .help(note)
            }
        }
    }

    /// Auto-commit, and in manual mode (or with a transaction open) where the transaction stands, Commit and Roll Back.
    @ViewBuilder private func transaction(compact: Bool, labelsSwitch: Bool) -> some View {
        Toggle(isOn: Binding(get: { model.isAutoCommit }, set: { model.setAutoCommit($0) })) {
            if labelsSwitch { Text("Auto-commit").font(.db(11.5)).foregroundStyle(Theme.textSecondary) }
        }
        .toggleStyle(.switch)
        .controlSize(.mini)
        .fixedSize()
        .disabled(model.isBusy)
        .help(model.isAutoCommit ? "Each \(model.words.unit) commits by itself. Turn off to run \(model.words.units) in a transaction, then commit or roll back."
              : "\(model.words.units.capitalized) run in a transaction, begun before the first one, until Commit or Roll Back.")
        .accessibilityLabel("Auto-commit")
        if !model.isAutoCommit || model.hasOpenTransaction {
            RelationalTransactionBadge(status: model.transactionStatus, compact: compact, unit: model.words.unit)
            BarButton(title: compact ? nil : "Commit", symbol: "checkmark.circle", help: "Commit the Transaction (⌥⌘↩)",
                      isDisabled: model.transactionStatus != .inTransaction || model.isBusy) { model.commit() }
            BarButton(title: compact ? nil : "Roll Back", symbol: "arrow.uturn.backward.circle", help: "Roll Back the Transaction (⌥⌘.)",
                      isDisabled: !model.hasOpenTransaction || model.isBusy) { model.rollBack() }
        }
    }

    /// Run and Run All, or Stop while something runs; the plans.
    @ViewBuilder private func running(compact: Bool, showsPlans: Bool) -> some View {
        if model.isBusy, model.activity != .working {
            ProgressView().controlSize(.small)
            BarButton(title: model.isStopping ? "Stopping…" : "Stop", symbol: "stop.fill", help: "Stop (⌘.)", isDisabled: model.isStopping) { model.stop() }
        } else {
            BarButton(title: "Run", symbol: "play.fill", help: "Run the Selection, or the Statement at the Cursor (⌘↩)", isProminent: true,
                      isDisabled: model.isBusy) { model.runAtCursor() }
            BarButton(title: compact ? nil : "Run All", symbol: "forward.fill", help: "Run Every \(model.words.unit.capitalized) (⇧⌘↩)", isDisabled: model.isBusy) { model.runAll() }
        }
        if showsPlans {
            Menu {
                Button(MenuBuilder.title("Explain", in: model.connection.kind)) { model.explain(analyze: false) }
                Button(MenuBuilder.title("Explain Analyze", in: model.connection.kind)) { model.explain(analyze: true) }
            } label: {
                Label(compact ? "" : model.words.planMenu, systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.db(12))
            } primaryAction: {
                model.explain(analyze: false)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(model.isBusy)
            .help(model.words.planHelp)
            .accessibilityLabel(model.words.planMenu)
        }
    }

    private var history: some View {
        let kind = model.support?.queryBodyKind ?? .sqlServer
        return QueryHistoryList(queries: app.queries, kind: kind, database: model.database, collection: nil, hostWindow: model.hostWindow) { entry in
            if let text = model.support?.scriptText(of: entry.body) { model.script = text }
            showsHistory = false
        }
    }

    private var moreMenu: some View {
        // The commands the window's menu bar hides (a MySQL window's batches, Check Syntax, script commands and client
        // statistics) stay out of this menu too.
        let runsBatches = model.offers(#selector(RelationalWindowController.runBatch(_:)))
        let checksSyntax = model.offers(#selector(RelationalWindowController.checkSyntax(_:)))
        return Menu {
            Button("Save Query…") { save() }
            Button("Save as Task…") { model.saveAsTask() }
                .disabled(model.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Save Script As…") { model.saveScriptAs() }
            if runsBatches || checksSyntax {
                Divider()
                if runsBatches { Button("Run Batch") { model.runBatchAtCursor() }.disabled(model.isBusy) }
                if checksSyntax { Button("Check Syntax") { model.checkSyntax() }.disabled(model.isBusy) }
            }
            Divider()
            Button("Format SQL") { model.formatSQL() }
            Button("Comment or Uncomment Lines") { model.toggleComment() }
            Button("Specify Values…") { model.specifyTemplateValues() }
            Button("Insert Snippet…") { model.chooseSnippet() }
            Divider()
            if model.offers(#selector(RelationalWindowController.toggleScriptCommands(_:))) {
                Toggle("Script Commands", isOn: Binding(get: { model.usesScriptCommands }, set: { model.usesScriptCommands = $0 }))
            }
            Toggle("Keep Going After Errors", isOn: Binding(get: { model.keepsGoingAfterErrors }, set: { model.keepsGoingAfterErrors = $0 }))
            if model.offers(#selector(RelationalWindowController.toggleClientStatistics(_:))) {
                Toggle("Include Client Statistics", isOn: Binding(get: { model.includesClientStatistics }, set: { _ in model.toggleClientStatistics() }))
            }
            Button("Session Options…") { model.showSessionOptions() }.disabled(model.isBusy)
            Divider()
            Button("Show Results as Grid") { model.setLayout(.grid) }
            Button("Show Results as Text") { model.setLayout(.text) }
            Button("Show Query Code") {
                model.showsResults = true
                model.pane = .queryCode
            }
            Divider()
            Button("Reconnect") { model.reconnect() }.disabled(model.isBusy)
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(runsBatches || checksSyntax
              ? "Save the query, the script or a task; run a batch or check the syntax; templates, snippets and session options; how results show"
              : "Save the query, the script or a task; templates, snippets and session options; how results show")
        .accessibilityLabel("More")
    }

    private func save() {
        guard let support = model.support else { return }
        SaveQuerySheet.show(body: support.queryBody(model.script), target: model.target, existing: model.savedQueryID,
                            suggestedName: "\(model.database) query", queries: app.queries, over: model.hostWindow) { id in model.markSaved(as: id) }
    }
}

/// Where a transaction stands: none, open, or failed (it can only be rolled back).
struct RelationalTransactionBadge: View {
    let status: RelationalTransactionStatus
    let compact: Bool
    /// What the console sends at a time: "batch", "statement".
    let unit: String

    var body: some View {
        let (title, short, color): (String, String, Color) = switch status {
        case .idle: ("No Transaction", "None", Theme.textSecondary)
        case .inTransaction: ("In Transaction", "Open", Theme.warning)
        case .failed: ("Failed: Roll Back", "Failed", Theme.danger)
        }
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(compact ? short : title).font(.db(10.5, .semibold)).foregroundStyle(color)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.12)))
        .fixedSize()
        .help(help)
        .accessibilityElement(children: .combine)
    }

    private var help: String {
        switch status {
        case .idle: "No transaction is open: the next \(unit) starts one."
        case .inTransaction: "A transaction is open: commit it to keep its changes, or roll it back."
        case .failed: "The transaction failed, and can only be rolled back."
        }
    }
}

/// Parameter Info: the call being typed, the parameter the caret is on in bold, and what it does.
struct RelationalParameterInfo: View {
    let help: RelationalSignatureHelp

    /// How wide it is with each of its lines on one line.
    static func width(of help: RelationalSignatureHelp) -> CGFloat {
        let label = (help.label as NSString).size(withAttributes: [.font: Theme.codeFont(12)]).width
        let summary = ((help.summary ?? "") as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11)]).width
        return (max(label, summary) + 20).rounded(.up)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(attributed)
                .font(.code(12))
                .lineLimit(2)
            if let summary = help.summary, !summary.isEmpty {
                Text(summary).font(.db(11)).foregroundStyle(Theme.textSecondary).lineLimit(2)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Theme.divider))
        .shadow(color: .black.opacity(0.12), radius: 4, y: 1)
        .frame(maxWidth: 640, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Parameter Info: \(help.label)")
    }

    /// The label with the active parameter in bold and the rest dimmed.
    private var attributed: AttributedString {
        var text = AttributedString(help.label)
        text.foregroundColor = Theme.textSecondary
        guard let active = help.activeParameter, help.parameterRanges.indices.contains(active),
              let range = Range(help.parameterRanges[active], in: help.label),
              let lower = AttributedString.Index(range.lowerBound, within: text),
              let upper = AttributedString.Index(range.upperBound, within: text) else { return text }
        text[lower..<upper].font = .code(12, .bold)
        text[lower..<upper].foregroundColor = Theme.textPrimary
        return text
    }
}

// MARK: - Below the editor

/// The last run's messages and results (or all of it as text), the console's plan, its client statistics and Query
/// Code, each in a pane; what went wrong before anything was sent, and the question about a result's rows past the cap,
/// over them.
private struct RelationalConsoleLowerPanes: View {
    let model: RelationalConsoleModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if let problem = model.problem {
                NoticeBar(text: problem) { model.problem = nil }
                Divider()
            }
            if let pause = model.fetchPause {
                RelationalFetchBar(model: model, pause: pause)
                Divider()
            }
            strip
            Divider()
            content
        }
    }

    private var strip: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    if model.layout == .text {
                        paneButton("Results", symbol: "text.alignleft", pane: .text)
                    } else {
                        paneButton(messagesTitle, symbol: "text.bubble", pane: .messages, isError: model.lastRun?.outcome == .failed)
                        ForEach(model.results) { result in
                            paneButton(result.title, symbol: "tablecells", pane: .result(result.id))
                        }
                    }
                }
                .padding(.leading, 8)
            }
            BarDivider()
            paneButton("Plan", symbol: "point.3.connected.trianglepath.dotted", pane: .plan)
            if model.includesClientStatistics || !model.trials.isEmpty {
                paneButton("Client Statistics", symbol: "chart.bar.xaxis", pane: .statistics)
            }
            paneButton("Query Code", symbol: "chevron.left.forwardslash.chevron.right", pane: .queryCode)
                .padding(.trailing, 8)
        }
        .frame(height: 32)
        .background(Theme.bar)
    }

    private var messagesTitle: String {
        let errors = model.messages.filter { $0.kind == .error }.count
        return errors == 0 ? "Messages" : "Messages (\(errors))"
    }

    @ViewBuilder private var content: some View {
        switch model.pane {
        case .messages:
            messages
        case .result(let id):
            if let result = model.results.first(where: { $0.id == id }) {
                RelationalConsoleResultView(result: result, model: model)
                    .id(result.id)
            } else {
                messages
            }
        case .text:
            if model.transcript.isEmpty {
                empty
            } else {
                RelationalConsoleTranscriptView(model: model)
            }
        case .plan:
            if let document = model.plan {
                RelationalPlanPane(document: document, app: app, opensInTab: true)
            } else {
                EmptyStateView(symbol: "point.3.connected.trianglepath.dotted", title: "No Plan Yet",
                               message: model.words.noPlan, buttonTitle: MenuBuilder.title("Explain", in: model.connection.kind)) { model.explain(analyze: false) }
            }
        case .statistics:
            RelationalConsoleStatisticsView(model: model)
        case .queryCode:
            RelationalConsoleQueryCodeView(model: model)
        }
    }

    @ViewBuilder private var messages: some View {
        if model.messages.isEmpty {
            empty
        } else {
            RelationalConsoleMessagesView(model: model)
        }
    }

    private var empty: some View {
        EmptyStateView(symbol: "text.bubble", title: "Messages",
                       message: "Run the selection or the statement at the cursor with ⌘↩, "
                           + (model.offers(#selector(RelationalWindowController.runBatch(_:))) ? "the batch at the cursor with ⌃⌘↩, " : "")
                           + "or every \(model.words.unit) with ⇧⌘↩. What the server says shows here; each result set gets a tab of its own.")
    }

    private func paneButton(_ title: String, symbol: String, pane: RelationalConsoleModel.Pane, isError: Bool = false) -> some View {
        let selected = model.pane == pane
        return Button {
            model.pane = pane
        } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 10))
                Text(title).font(.db(11.5, selected ? .semibold : .regular)).lineLimit(1)
            }
            .foregroundStyle(isError ? Theme.danger : (selected ? Theme.textPrimary : Theme.textSecondary))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Theme.selection : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

/// The question a result's rows past the cap ask: fetch them all, or stop the run.
private struct RelationalFetchBar: View {
    let model: RelationalConsoleModel
    let pause: RelationalConsoleFetchPause

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "pause.circle.fill").foregroundStyle(Theme.warning)
            Text("The first \(pause.kept.formatted()) rows of \(pause.title) are here, and there are more. The server waits until you choose.")
                .font(.db(12))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button("Stop") { model.resumeFetch(fetchingAll: false) }
                .controlSize(.small)
                .help("Stop the run: the rows so far stay, and nothing after this result runs")
            Button("Fetch All") { model.resumeFetch(fetchingAll: true) }
                .controlSize(.small)
                .keyboardShortcut(.defaultAction)
                .help("Fetch every row of this result")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.warning.opacity(0.08))
    }
}

// MARK: - The status bar

/// How the run in progress or the last run went: "Executing query…" with its clock, or "Query executed successfully."
/// with how long it took and how many rows came; and where it ran.
private struct RelationalConsoleStatusBar: View {
    let model: RelationalConsoleModel

    var body: some View {
        RelationalStatusBar {
            if let started = model.runStartedAt, model.isRunning {
                ProgressView().controlSize(.mini)
                Text(model.isStopping ? "Stopping: the server may be rolling back what the \(model.words.unit) changed…"
                     : (model.activity == .checking ? "Checking the syntax…" : "Executing query…"))
                TimelineView(.periodic(from: started, by: 1)) { context in
                    Text(RelationalConsoleText.clock(.seconds(max(0, context.date.timeIntervalSince(started)))))
                        .monospacedDigit()
                }
            } else if model.activity == .explaining {
                ProgressView().controlSize(.mini)
                Text("Making the plan…")
            } else if let run = model.lastRun {
                Image(systemName: icon(run.outcome))
                    .foregroundStyle(color(run.outcome))
                    .accessibilityHidden(true)
                Text(run.sentence)
                Text(RelationalConsoleText.clock(run.elapsed)).monospacedDigit()
                Text(RelationalConsoleText.rows(run.rows)).monospacedDigit()
            } else {
                Text(model.connectionState == .ready ? "Ready" : "Not connected")
            }
            Spacer(minLength: 8)
            Text(model.database).lineLimit(1)
        }
    }

    private func icon(_ outcome: RelationalConsoleRunSummary.Outcome) -> String {
        switch outcome {
        case .succeeded: "checkmark.circle.fill"
        case .failed: "xmark.octagon.fill"
        case .stopped: "stop.circle.fill"
        }
    }

    private func color(_ outcome: RelationalConsoleRunSummary.Outcome) -> Color {
        switch outcome {
        case .succeeded: Theme.success
        case .failed: Theme.danger
        case .stopped: Theme.warning
        }
    }
}
