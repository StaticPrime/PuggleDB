import AppKit
import PuggleDBKit
import SwiftUI

/// A PartiQL console tab: where it runs (connection › where it reaches) and its commands, the PartiQL editor, and below
/// it Output, a tab for each result of the last run, and Query Code.
struct DynamoDBConsoleView: View {
    let model: DynamoDBConsoleModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            DynamoDBConsoleHeader(model: model, app: app)
            Divider()
            VSplitView {
                DynamoDBPartiQLEditor(model: model)
                    .frame(minHeight: 110, idealHeight: 250)
                DynamoDBConsoleLowerPanes(model: model, app: app)
                    .frame(minHeight: 170, maxHeight: .infinity)
            }
        }
        .background(Theme.surface)
    }
}

// MARK: - The header

/// Where the console runs and what it can do: the connection and where it reaches, a warning when the statement at the
/// cursor reads a whole table, Run (with Run All, Run as Batch and Run as Transaction) or Stop, the history and the rest.
private struct DynamoDBConsoleHeader: View {
    let model: DynamoDBConsoleModel
    let app: AppModel
    @State private var showsHistory = false

    /// How much the bar leaves out to fit, in steps: the connection's name and place, then the titles the icons stand
    /// for, then the history (the menu bar has it: ⌘Y).
    private enum Fit: Int {
        case everything, noPlace, compact, minimal
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            bar(.everything)
            bar(.noPlace)
            bar(.compact)
            bar(.minimal)
        }
        .frame(height: 38)
        .background(Theme.bar)
    }

    private func bar(_ fit: Fit) -> some View {
        let showsPlace = fit == .everything
        let compact = fit.rawValue >= Fit.compact.rawValue
        return HStack(spacing: 6) {
            ColorDot(color: Theme.connectionColor(model.connection.color), size: 8)
            if showsPlace {
                Text(model.connection.name).font(.db(12)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                chevron
                Text(model.connection.place).font(.db(12, .medium)).foregroundStyle(Theme.textPrimary).lineLimit(1)
            }
            Text("PartiQL")
                .font(.db(10.5, .semibold))
                .foregroundStyle(Theme.accentText)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Theme.accent.opacity(0.12)))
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
            if model.connection.session?.usesDAX == true || model.connection.profile.deployment == .dax {
                Image(systemName: "info.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textTertiary)
                    .help("DAX doesn’t run PartiQL, so the console sends it to DynamoDB’s own endpoint in the region.")
            }
            if model.connection.session == nil {
                Text("Not connected").font(.db(11)).foregroundStyle(Theme.textTertiary)
            }
            if let warning = model.scanWarningAtCursor {
                Label(compact ? "Scan" : "Reads the whole table", systemImage: "exclamationmark.triangle.fill")
                    .font(.db(11))
                    .foregroundStyle(Theme.warning)
                    .lineLimit(1)
                    .help(warning)
                    .accessibilityLabel(warning)
            }
            Spacer(minLength: 8)
            running(compact: compact)
            BarDivider().padding(.horizontal, 2)
            if fit != .minimal {
                IconButton(symbol: "clock.arrow.circlepath", help: "Query History (⌘Y)", size: 26, iconSize: 12) { showsHistory = true }
                    .popover(isPresented: $showsHistory, arrowEdge: .bottom) {
                        QueryHistoryList(queries: app.queries, kind: .dynamoDBPartiQL, database: model.connection.place, collection: nil,
                                         hostWindow: model.hostWindow) { entry in
                            if case .dynamoDBPartiQL(let text) = entry.body { model.script = text }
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

    /// Run, with Run All, Run as Batch and Run as Transaction in its menu; or Stop while something runs.
    @ViewBuilder private func running(compact: Bool) -> some View {
        if model.isBusy {
            ProgressView().controlSize(.small)
            BarButton(title: "Stop", symbol: "stop.fill", help: "Stop (⌘.)") { model.stop() }
        } else {
            BarButton(title: "Run", symbol: "play.fill", help: "Run the Statement at the Cursor, or the Selection’s (⌘↩)", isProminent: true) {
                model.runAtCursor()
            }
            Menu {
                Button("Run All") { model.runAll() }
                Divider()
                Button("Run as Batch") { model.runAsBatch() }
                Button("Run as Transaction") { model.runAsTransaction() }
            } label: {
                Label(compact ? "" : "Run All", systemImage: "forward.fill")
                    .font(.db(12))
            } primaryAction: {
                model.runAll()
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Run every statement (⇧⌘↩), or the selection’s statements, or every one, as one batch or one transaction")
        }
    }

    private var moreMenu: some View {
        Menu {
            Button("Save Query…") { model.save() }
            Button("Save as Task…") { model.saveAsTask() }
                .disabled(model.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Divider()
            Button("Format PartiQL") { model.formatPartiQL() }
            Button("Comment or Uncomment Lines") { model.toggleComment() }
            Divider()
            Button("Show Query Code") { model.pane = .queryCode }
            Button("Clear Output") { model.clearOutput() }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Save the query or save it as a task, format it, see it as code, or clear the output")
    }
}

// MARK: - Below the editor

/// Output, the last run's results and Query Code, each in a pane; what went wrong over them.
private struct DynamoDBConsoleLowerPanes: View {
    let model: DynamoDBConsoleModel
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
                    DynamoDBConsoleResultView(result: result, model: model)
                        .id(result.id)
                } else {
                    output
                }
            case .queryCode:
                DynamoDBConsoleQueryCodeView(model: model, app: app)
            }
        }
    }

    @ViewBuilder private var output: some View {
        if model.log.isEmpty {
            EmptyStateView(symbol: "text.alignleft", title: "Output",
                           message: "Run a statement with ⌘↩, or every statement with ⇧⌘↩. What each one did shows here; items open in tabs of their own.")
        } else {
            DynamoDBConsoleOutputView(entries: model.log)
        }
    }

    private func paneButton(_ title: String, symbol: String, pane: DynamoDBConsoleModel.Pane, close: (() -> Void)? = nil) -> some View {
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

/// One statement's items: how many, Load More while there are more, the grid or the items as JSON, and Copy as….
private struct DynamoDBConsoleResultView: View {
    let result: DynamoDBConsoleResult
    let model: DynamoDBConsoleModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(result.readout)
                    .font(.db(12))
                    .monospacedDigit()
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize()
                if result.hasMore {
                    Button("Load More") { model.loadMore(result) }
                        .controlSize(.small)
                        .disabled(model.isBusy)
                        .help("Read the next page of items: the same statement, from where this page ended")
                    if result.isLoadingMore { ProgressView().controlSize(.small) }
                }
                if let error = result.loadError {
                    Label(error, systemImage: "xmark.octagon.fill")
                        .font(.db(11.5))
                        .foregroundStyle(Theme.danger)
                        .lineLimit(1)
                        .help(error)
                }
                Spacer(minLength: 8)
                Picker("Show", selection: Binding(get: { result.presentation }, set: { result.presentation = $0 })) {
                    ForEach(DynamoDBConsoleResult.Presentation.allCases) { presentation in
                        Text(presentation.rawValue).tag(presentation)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("Show the items in a grid, as a tree, as JSON, or as DynamoDB JSON with every value’s type")
                Menu {
                    ForEach(Self.formats, id: \.self) { format in
                        Button("Copy as \(format == .sqlInsert ? result.grid.insertsTitle : format.title)") { copy(format) }
                    }
                    Divider()
                    Button("Copy as DynamoDB JSON") { copyText(result.text(.dynamoDBJSON)) }
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                        .font(.db(12))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(result.items.isEmpty)
                .help("Copy the rows selected in the grid, or every item, as CSV, TSV, JSON, PartiQL INSERTs or Markdown; or every item as DynamoDB JSON")
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(Theme.surface)
            Divider()
            if result.items.isEmpty {
                EmptyStateView(symbol: "tablecells", title: "No Items",
                               message: result.hasMore ? "No item matched in the items read so far. Load More reads on." : "The statement found no items.")
            } else {
                switch result.presentation {
                case .grid:
                    DynamoDBResultsGrid(model: result.grid)
                case .tree:
                    DynamoDBItemsTreeView(source: result.list)
                case .json:
                    DynamoDBItemsJSONView(source: result.list, plain: true)
                case .dynamoDBJSON:
                    DynamoDBItemsJSONView(source: result.list, plain: false)
                }
            }
        }
        .onAppear {
            result.grid.hostWindow = model.hostWindow
            result.list.hostWindow = model.hostWindow
        }
    }

    static let formats: [RelationalCopyFormat] = [.csv, .tsv, .json, .sqlInsert, .markdown]

    private func copy(_ format: RelationalCopyFormat) {
        let grid = result.grid
        let all = IndexSet(integersIn: 0..<grid.rows.count)
        let rows = result.presentation != .grid || grid.selectedRows.isEmpty ? all : grid.selectedRows
        copyText(grid.text(rows: rows, format: format))
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
