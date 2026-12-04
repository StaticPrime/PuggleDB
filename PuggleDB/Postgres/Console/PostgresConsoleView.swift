import AppKit
import PuggleDBKit
import SwiftUI

/// A SQL console tab: where it runs (connection › database › schema) with its transaction and its commands, the SQL
/// editor, and below it Output, a tab for each result of the last run, the plan, and Query Code.
struct PostgresConsoleView: View {
    let model: PostgresConsoleModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            PostgresConsoleHeader(model: model, app: app)
            Divider()
            VSplitView {
                PostgresSQLEditor(model: model)
                    .frame(minHeight: 110, idealHeight: 250)
                PostgresConsoleLowerPanes(model: model, app: app)
                    .frame(minHeight: 170, maxHeight: .infinity)
            }
        }
        .background(Theme.surface)
    }
}

// MARK: - The header

/// Where the console runs and what it can do: the database and schema choosers, the transaction (auto-commit or
/// manual, where it stands, Commit and Roll Back), Run, Run All, Stop and Explain, the history and the rest.
private struct PostgresConsoleHeader: View {
    let model: PostgresConsoleModel
    let app: AppModel
    @State private var showsHistory = false

    /// How much the bar leaves out to fit, in steps: the connection's name (the window's title says it) and the
    /// tool's, then Run All's and Explain's titles, then the rest of the titles the icons stand for, and last
    /// Explain and the history (the menu bar has them: ⇧⌘E, ⌘Y) and the switch's label.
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
            chevron
            schemaMenu
            if showsPlace {
                Text("Console")
                    .font(.db(10.5, .semibold))
                    .foregroundStyle(Theme.accentText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Theme.accent.opacity(0.12)))
            }
            if model.connection.isReadOnly {
                Group {
                    if compact {
                        Image(systemName: "lock.fill")
                    } else {
                        Label("Read-Only", systemImage: "lock.fill")
                    }
                }
                .font(.db(10.5))
                .foregroundStyle(Theme.textSecondary)
                .help("This connection is read-only: statements that change data aren’t run")
            }
            connectionState
            Spacer(minLength: 8)
            transaction(compact: compact, labelsSwitch: !minimal)
            BarDivider().padding(.horizontal, 2)
            running(compact: fit.rawValue >= Fit.fewerTitles.rawValue, showsExplain: !minimal)
            BarDivider().padding(.horizontal, 2)
            if !minimal {
                IconButton(symbol: "clock.arrow.circlepath", help: "Query History (⌘Y)", size: 26, iconSize: 12) { showsHistory = true }
                    .popover(isPresented: $showsHistory, arrowEdge: .bottom) {
                        QueryHistoryList(queries: app.queries, kind: .postgreSQL, database: model.database, collection: nil, hostWindow: model.hostWindow) { entry in
                            if case .postgreSQL(let sql) = entry.body { model.script = sql }
                            showsHistory = false
                        }
                    }
            }
            moreMenu
        }
        .padding(.horizontal, 12)
    }

    private var chevron: some View {
        Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
    }

    /// The databases the connection lists (those that take connections), to open the console on.
    private var databaseMenu: some View {
        let names = (model.connection.databases ?? []).filter { $0.info?.allowsConnections != false }.map(\.name)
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
            Label(model.database, systemImage: "cylinder")
                .font(.db(12, .medium))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(model.isBusy)
        .help("The database the console’s connection is to. Another one opens a new connection to it.")
    }

    /// The schemas, to put first in the search path.
    private var schemaMenu: some View {
        Menu {
            ForEach(model.schemas, id: \.scalarName) { schema in
                Button {
                    model.setSchema(schema)
                } label: {
                    if model.currentSchema.map({ ScalarName.same($0, schema) }) == true { Label(schema, systemImage: "checkmark") } else { Text(schema) }
                }
            }
            if !model.schemas.isEmpty { Divider() }
            Button("The Connection’s Search Path") { model.setSchema(nil) }
        } label: {
            Label(model.currentSchema ?? "No Schema", systemImage: "square.3.layers.3d")
                .font(.db(12, .medium))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(model.isBusy || model.connectionState != .ready)
        .help(model.searchPathSetting.isEmpty ? "The schema a name without one is looked for in first"
              : "Search path: \(model.searchPathSetting). Choose the schema a name without one is looked for in first.")
    }

    /// Connecting, or why the console's connection failed, with a way to try again.
    @ViewBuilder private var connectionState: some View {
        switch model.connectionState {
        case .connecting:
            ProgressView().controlSize(.mini)
            Text("Connecting…").font(.db(11)).foregroundStyle(Theme.textTertiary)
        case .failed(let message):
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Theme.warning)
                .help(message)
            Button("Reconnect") { model.connect() }
                .buttonStyle(.link)
                .font(.db(11.5))
                .help(message)
        case .ready:
            EmptyView()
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
        .help(model.isAutoCommit ? "Each statement commits by itself. Turn off to run statements in a transaction, then commit or roll back."
              : "Statements run in a transaction, started before the first one, until Commit or Roll Back.")
        if !model.isAutoCommit || model.hasOpenTransaction {
            TransactionBadge(status: model.transactionStatus, compact: compact)
            BarButton(title: compact ? nil : "Commit", symbol: "checkmark.circle", help: "Commit the Transaction (⌥⌘↩)",
                      isDisabled: model.transactionStatus != .inTransaction || model.isBusy) { model.commit() }
            BarButton(title: compact ? nil : "Roll Back", symbol: "arrow.uturn.backward.circle", help: "Roll Back the Transaction (⌥⌘.)",
                      isDisabled: !model.hasOpenTransaction || model.isBusy) { model.rollBack() }
        }
    }

    /// Run and Run All, or Stop while something runs; Explain.
    @ViewBuilder private func running(compact: Bool, showsExplain: Bool) -> some View {
        if let activity = model.activity, activity != .working {
            ProgressView().controlSize(.small)
            BarButton(title: "Stop", symbol: "stop.fill", help: "Stop (⌘.)") { model.stop() }
        } else {
            BarButton(title: "Run", symbol: "play.fill", help: "Run the Statement at the Cursor, or the Selection (⌘↩)", isProminent: true,
                      isDisabled: model.isBusy) {
                model.runAtCursor()
            }
            BarButton(title: compact ? nil : "Run All", symbol: "forward.fill", help: "Run Every Statement, Stopping at the First Error (⇧⌘↩)",
                      isDisabled: model.isBusy) {
                model.runAll()
            }
        }
        if showsExplain {
            Menu {
                Button("Explain") { model.explain(analyze: false) }
                Button("Explain Analyze") { model.explain(analyze: true) }
            } label: {
                Label(compact ? "" : "Explain", systemImage: "list.bullet.indent")
                    .font(.db(12))
            } primaryAction: {
                model.explain(analyze: false)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(model.isBusy)
            .help("Explain the Statement at the Cursor (⇧⌘E), or Explain Analyze it (⌥⇧⌘E)")
        }
    }

    private var moreMenu: some View {
        Menu {
            Button("Save Query…") { save() }
            Button("Save as Task…") {
                app.tasks.saveNew(.postgresScript(PGScriptTask(connectionID: model.connection.id, database: model.database, script: .text(model.script))),
                                  suggestedName: "\(model.database) script", over: model.hostWindow)
            }
            .disabled(model.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Divider()
            Button("Format SQL") { model.formatSQL() }
            Button("Comment or Uncomment Lines") { model.toggleComment() }
            Divider()
            Button("Show Query Code") { model.pane = .queryCode }
            Button("Clear Output") { model.clearOutput() }
            Divider()
            Button("Reconnect") { model.reconnect() }
                .disabled(model.isBusy)
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Save the query or the script as a task, format it, see it as code, clear the output, or start the session over")
    }

    private func save() {
        SaveQuerySheet.show(body: .postgreSQL(model.script), target: model.target, existing: model.savedQueryID,
                            suggestedName: "\(model.database) query", queries: app.queries, over: model.hostWindow) { id in model.markSaved(as: id) }
    }
}

/// Where a transaction stands: none, open, or failed (it must be rolled back).
private struct TransactionBadge: View {
    let status: PGTransactionStatus
    let compact: Bool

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
    }

    private var help: String {
        switch status {
        case .idle: "No transaction is open: the next statement starts one."
        case .inTransaction: "A transaction is open: commit it to keep its changes, or roll it back."
        case .failed: "A statement failed, so the transaction can’t go on: roll it back."
        }
    }
}

// MARK: - Below the editor

/// Output, the last run's results, the plan and Query Code, each in a pane; what went wrong over them.
private struct PostgresConsoleLowerPanes: View {
    let model: PostgresConsoleModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if let problem = model.problem {
                NoticeBar(text: problem.message) { model.problem = nil }
                Divider()
            }
            HStack(spacing: 4) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        paneButton("Output", symbol: "text.alignleft", pane: .output)
                        ForEach(model.results) { result in
                            paneButton(result.title, symbol: "tablecells", pane: .result(result.id)) { model.closeResult(result.id) }
                        }
                    }
                    .padding(.leading, 8)
                }
                BarDivider()
                paneButton("Plan", symbol: "point.3.connected.trianglepath.dotted", pane: .plan)
                paneButton("Query Code", symbol: "chevron.left.forwardslash.chevron.right", pane: .queryCode)
                    .padding(.trailing, 8)
            }
            .frame(height: 32)
            .background(Theme.bar)
            Divider()
            switch model.pane {
            case .output:
                output
            case .result(let id):
                if let result = model.results.first(where: { $0.id == id }) {
                    PostgresConsoleResultView(result: result, model: model)
                        .id(result.id)
                } else {
                    output
                }
            case .plan:
                PostgresPlanView(model: model)
            case .queryCode:
                PostgresQueryCodeView(model: model, settings: app.settings)
            }
        }
    }

    @ViewBuilder private var output: some View {
        if model.log.isEmpty {
            EmptyStateView(symbol: "text.alignleft", title: "Output",
                           message: "Run a statement with ⌘↩, or every statement with ⇧⌘↩. What each one did shows here, with its notices; rows open in tabs of their own.")
        } else {
            PostgresConsoleOutputView(entries: model.log)
        }
    }

    private func paneButton(_ title: String, symbol: String, pane: PostgresConsoleModel.Pane, close: (() -> Void)? = nil) -> some View {
        let selected = model.pane == pane
        return HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 10))
            Text(title).font(.db(11.5, selected ? .semibold : .regular)).lineLimit(1)
            if let close {
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                }
                .buttonStyle(.plain)
                .help("Close this result")
            }
        }
        .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Theme.selection : Color.clear))
        .contentShape(Rectangle())
        .onTapGesture { model.pane = pane }
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(title)
    }
}

// MARK: - A result

/// One statement's rows: how many, Load More while there are more, Copy as…, and the grid.
private struct PostgresConsoleResultView: View {
    let result: PostgresConsoleResult
    let model: PostgresConsoleModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(result.rowsReadout)
                    .font(.db(12))
                    .monospacedDigit()
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize()
                if !result.commandTag.isEmpty, !result.hasMore {
                    Text(result.commandTag).font(.code(11)).foregroundStyle(Theme.textTertiary).fixedSize()
                }
                if result.hasMore {
                    if result.source != nil {
                        Button("Load More") { model.loadMore(result) }
                            .controlSize(.small)
                            .disabled(model.isBusy)
                            .help("Run the statement again for the next \(model.pageSize.formatted()) rows")
                        if result.isLoadingMore { ProgressView().controlSize(.small) }
                    } else {
                        Text("The statement changes data, so it isn’t run again for more rows.")
                            .font(.db(11.5))
                            .foregroundStyle(Theme.textTertiary)
                            .lineLimit(1)
                    }
                }
                if let error = result.loadError {
                    Label(error, systemImage: "xmark.octagon.fill")
                        .font(.db(11.5))
                        .foregroundStyle(Theme.danger)
                        .lineLimit(1)
                        .help(error)
                }
                Spacer(minLength: 8)
                Menu {
                    ForEach(PostgresConsoleResultView.formats, id: \.0) { format, title in
                        Button("Copy as \(title)") { copy(format) }
                    }
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                        .font(.db(12))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(result.rows.isEmpty)
                .help("Copy the selected rows, or every row shown, as CSV, TSV, JSON, SQL INSERTs or Markdown")
                Button {
                    model.export(result)
                } label: {
                    Label("Export…", systemImage: "square.and.arrow.up")
                        .font(.db(12))
                }
                .buttonStyle(.borderless)
                .fixedSize()
                .disabled(result.rows.isEmpty || model.connection.session == nil)
                .help("Export the rows to a file or the clipboard as CSV, TSV, JSON or SQL INSERTs: every row of the statement, "
                      + "the rows fetched or the selected ones")
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(Theme.surface)
            Divider()
            if result.columns.isEmpty {
                EmptyStateView(symbol: "tablecells", title: "No Columns", message: "The statement returned rows without columns.")
            } else {
                PostgresResultsGrid(model: result.grid)
            }
        }
        .onAppear {
            // The table the rows come from, for copied INSERTs, once the catalog knows it.
            result.grid.relation = model.relation(of: result)
            result.grid.hostWindow = model.hostWindow
        }
    }

    static let formats: [(PGRowsText.Format, String)] = [(.csv, "CSV"), (.tsv, "TSV"), (.json, "JSON"), (.sqlInsert, "SQL INSERT"), (.markdown, "Markdown")]

    private func copy(_ format: PGRowsText.Format) {
        result.grid.relation = model.relation(of: result)
        let text = result.text(format)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
