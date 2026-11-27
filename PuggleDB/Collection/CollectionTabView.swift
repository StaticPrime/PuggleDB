import AppKit
import PuggleDBKit
import SwiftUI

/// A collection tab: where it is (connection › database › collection), the query bar, and below it the results (or
/// the query's plan), with the visual query builder docked on the right.
struct CollectionTabView: View {
    let model: CollectionTabModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            CollectionHeader(model: model)
            Divider()
            QueryBarView(model: model)
            Divider()
            HSplitView {
                ResultsArea(model: model, app: app)
                    .frame(minWidth: 480, maxWidth: .infinity)
                if model.showsBuilder {
                    QueryBuilderPanel(model: model)
                        .frame(minWidth: 330, idealWidth: 400, maxWidth: 520)
                }
            }
        }
        .background(Theme.surface)
    }
}

/// Where the tab is, and its own commands: Run (with findOne and count), and the visual query builder's switch.
private struct CollectionHeader: View {
    let model: CollectionTabModel

    var body: some View {
        HStack(spacing: 6) {
            ColorDot(color: Theme.connectionColor(model.connection.profile.color), size: 8)
            Text(model.connection.name)
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
            if model.isReadOnly {
                Image(systemName: "lock.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.textTertiary)
                    .help("This connection is read-only")
                    .accessibilityLabel("read-only")
            }
            Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
            Image(systemName: "cylinder").font(.system(size: 11)).foregroundStyle(Theme.accent)
            Text(model.namespace.database)
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
            Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
            Image(systemName: "tablecells").font(.system(size: 11)).foregroundStyle(Theme.accent)
            Text(model.namespace.collection)
                .font(.code(12, .semibold))
                .foregroundStyle(Theme.textPrimary)
                .textSelection(.enabled)
            Spacer()
            RunButton(model: model)
            Toggle(isOn: Binding(get: { model.showsBuilder }, set: { on in
                if on, model.builder.isEmpty { model.readQueryBarIntoBuilder() }
                model.showsBuilder = on
            })) {
                Label("Visual Query Builder", systemImage: "rectangle.righthalf.inset.filled")
            }
            .toggleStyle(.button)
            .controlSize(.small)
            .help("Show or Hide the Visual Query Builder (⌘B)")
            Menu {
                Button("Save Query…") { save() }
                Button("Show Query Code") { model.lowerTab = .queryCode }
                Divider()
                Button("Open in Aggregation Editor") { openInAggregationEditor() }
                Button("Open in Shell") { openInShell() }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Save the query, see it as code, or open it in the aggregation editor or the shell")
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(Theme.bar)
    }

    private func save() {
        guard let queries = model.queries else { return }
        SaveQuerySheet.show(body: .find(model.query), target: model.target, existing: model.savedQueryID, suggestedName: model.namespace.collection,
                            queries: queries, over: model.hostWindow) { id in model.savedQueryID = id }
    }

    private func openInAggregationEditor() {
        guard case .success(let spec) = model.query.querySpec() else { return }
        model.connection.workspace?.openAggregation(model.namespace, in: model.connection, query: AggregationQuery(find: spec))
    }

    private func openInShell() {
        guard case .success(let spec) = model.query.querySpec() else { return }
        let statement = QueryCode.generate(.find(model.namespace, spec), language: .shell)
        model.connection.workspace?.openShell(in: model.connection, database: model.namespace.database, script: statement)
    }
}

/// Run, with a menu for running findOne or count instead.
private struct RunButton: View {
    let model: CollectionTabModel

    var body: some View {
        if model.isRunning {
            Button {
                model.stop()
            } label: {
                Label("Stop", systemImage: "stop.fill")
            }
            .controlSize(.small)
            .help("Stop the Query (⌘.)")
        } else {
            Menu {
                Button("Run find()") { model.run() }
                Button("Run findOne()") { model.run(limitOne: true) }
                Button("Run count()") { model.runCount() }
            } label: {
                Label("Run", systemImage: "play.fill")
            } primaryAction: {
                model.run()
            }
            .menuStyle(.button)
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .fixedSize()
            .help("Run Query (⌘↩)")
        }
    }
}

// MARK: - Results

/// The lower half of the tab: Result, Explain or Query Code, the result toolbar, and the documents in the chosen view.
/// Other tools show their results with it too (the aggregation editor's output and stage panels, the shell's result
/// tabs), some without the Result / Explain / Query Code switch.
struct ResultsArea: View {
    let model: CollectionTabModel
    let app: AppModel
    var showsLowerTabs = true

    var body: some View {
        VStack(spacing: 0) {
            if showsLowerTabs {
                HStack(spacing: 0) {
                    Picker("Show", selection: Binding(get: { model.lowerTab }, set: { model.lowerTab = $0 })) {
                        Text("Result").tag(CollectionTabModel.LowerTab.result)
                        if model.canExplain {
                            Text("Explain").tag(CollectionTabModel.LowerTab.explain)
                        }
                        if model.queryCodeInput != nil {
                            Text("Query Code").tag(CollectionTabModel.LowerTab.queryCode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .padding(.leading, 10)
                    Spacer()
                }
                .frame(height: 34)
                .background(Theme.bar)
                Divider()
            }
            switch showsLowerTabs ? model.lowerTab : .result {
            case .result:
                ResultToolbar(model: model)
                Divider()
                if let notice = model.notice {
                    NoticeBar(notice: notice) { model.notice = nil }
                    Divider()
                }
                ResultsContent(model: model, app: app)
            case .explain:
                ExplainView(model: model)
            case .queryCode:
                QueryCodeView(input: model.queryCodeInput, connection: model.connection, settings: app.settings) { code in
                    app.workspace.openShell(in: model.connection, database: model.namespace.database, script: code)
                }
            }
        }
    }
}

/// Refresh, paging, the page size, "Documents 1 to 50 of 1,234", Count, the document commands and the view menu. When
/// the results are narrow (the query builder open beside them), the document commands fold into a menu.
private struct ResultToolbar: View {
    let model: CollectionTabModel

    var body: some View {
        ViewThatFits(in: .horizontal) {
            bar(compact: false)
            bar(compact: true)
            bar(compact: true, tight: true)
        }
        .frame(height: 34)
        .background(Theme.surface)
    }

    /// The bar: everything; `compact` folds the document commands into a menu and the view menu into icons; `tight`
    /// (a narrow panel, such as an aggregation stage's) also leaves out the first and last page buttons and the page
    /// size.
    private func bar(compact: Bool, tight: Bool = false) -> some View {
        let pager = model.pager
        return HStack(spacing: 4) {
            IconButton(symbol: "arrow.clockwise", help: "Refresh (⌘R)", size: 24, iconSize: 12, isDisabled: model.spec == nil) {
                model.refresh()
            }
            BarDivider().padding(.horizontal, 2)
            if !tight {
                IconButton(symbol: "arrow.left.to.line", help: "First Page (⌥⌘[)", size: 24, iconSize: 11, isDisabled: !pager.canGoToFirst) {
                    model.firstPage()
                }
            }
            IconButton(symbol: "chevron.left", help: "Previous Page (⌘[)", size: 24, iconSize: 11, isDisabled: !pager.canGoToPrevious) {
                model.previousPage()
            }
            IconButton(symbol: "chevron.right", help: "Next Page (⌘])", size: 24, iconSize: 11, isDisabled: !pager.canGoToNext) {
                model.nextPage()
            }
            if !tight {
                IconButton(symbol: "arrow.right.to.line", help: pager.lastPageUnavailableReason ?? "Last Page (⌥⌘])", size: 24,
                           iconSize: 11, isDisabled: !pager.canGoToLast) {
                    model.lastPage()
                }
                PageSizeField(model: model)
            }
            Text(tight ? model.documentsReadout.replacingOccurrences(of: "Documents ", with: "") : model.documentsReadout)
                .font(.db(12))
                .monospacedDigit()
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .fixedSize()
                .padding(.leading, 4)
                .accessibilityLabel(model.documentsReadout)
            if model.count == nil || model.count == .unavailable {
                Button(compact ? "Count" : "Count Documents") { model.countDocuments() }
                    .buttonStyle(.link)
                    .font(.db(12))
                    .fixedSize()
                    .disabled(model.spec == nil)
            } else if model.count == .counting, model.spec != nil {
                ProgressView().controlSize(.mini)
            }
            Spacer(minLength: 8)
            if let duration = model.page?.duration, !model.isRunning, !compact {
                Text(CollectionTabModel.elapsedText(duration))
                    .font(.code(11))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize()
                    .help("How long the server took")
            }
            if model.isRunning {
                ProgressView().controlSize(.small)
            }
            if !tight {
                BarDivider().padding(.horizontal, 2)
                if compact {
                    DocumentMenu(model: model)
                } else {
                    DocumentButtons(model: model)
                }
            }
            BarDivider().padding(.horizontal, 2)
            viewPicker(compact: compact)
                .labelsHidden()
                .fixedSize()
                .help("Tree View (⌥⌘1), Table View (⌥⌘2) or JSON View (⌥⌘3)")
        }
        .padding(.horizontal, 8)
    }

    /// Tree, Table or JSON: a menu, or three icons when the bar is narrow.
    @ViewBuilder private func viewPicker(compact: Bool) -> some View {
        let selection = Binding(get: { model.view }, set: { model.view = $0 })
        if compact {
            Picker("View", selection: selection) {
                ForEach(ResultView.allCases) { view in
                    Image(systemName: view.symbol).tag(view).help("\(view.title) View")
                }
            }
            .pickerStyle(.segmented)
        } else {
            Picker("View", selection: selection) {
                ForEach(ResultView.allCases) { view in
                    Label("\(view.title) View", systemImage: view.symbol).tag(view)
                }
            }
            .pickerStyle(.menu)
        }
    }
}

/// The document commands in one menu, for a narrow result toolbar.
private struct DocumentMenu: View {
    let model: CollectionTabModel

    var body: some View {
        Menu {
            Button("Insert Document…") { model.requestInsert() }.disabled(model.isReadOnly)
            Button("View Document (JSON)…") { model.requestView() }.disabled(model.selectedDocuments.isEmpty)
            Button("Edit Document (JSON)…") { model.requestEdit() }.disabled(model.selectedDocuments.count != 1 || model.isReadOnly)
            Divider()
            Button("Delete Document…") { model.requestDelete() }.disabled(model.selectedDocuments.isEmpty || model.isReadOnly)
        } label: {
            Image(systemName: "doc.text")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Insert, view, edit or delete documents")
    }
}

/// The page size, from a menu of sizes.
private struct PageSizeField: View {
    let model: CollectionTabModel

    var body: some View {
        Menu {
            ForEach(Pagination.pageSizes, id: \.self) { size in
                Button {
                    model.setPageSize(size)
                } label: {
                    if size == model.pagination.pageSize { Label("\(size)", systemImage: "checkmark") } else { Text("\(size)") }
                }
            }
        } label: {
            Text("\(model.pagination.pageSize)").font(.db(12)).monospacedDigit()
        }
        .menuStyle(.button)
        .controlSize(.small)
        .fixedSize()
        .help("Documents per page")
    }
}

/// Add, view, edit and delete documents, from the result toolbar.
private struct DocumentButtons: View {
    let model: CollectionTabModel

    var body: some View {
        HStack(spacing: 2) {
            IconButton(symbol: "doc.badge.plus", help: "Insert Document (⌘D)", size: 24, iconSize: 12, isDisabled: model.isReadOnly) {
                model.requestInsert()
            }
            IconButton(symbol: "doc.text.magnifyingglass", help: "View Document (JSON)", size: 24, iconSize: 12,
                       isDisabled: model.selectedDocuments.isEmpty) {
                model.requestView()
            }
            IconButton(symbol: "square.and.pencil", help: "Edit Document (JSON) (⌘J)", size: 24, iconSize: 12,
                       isDisabled: model.selectedDocuments.count != 1 || model.isReadOnly) {
                model.requestEdit()
            }
            IconButton(symbol: "trash", help: "Delete Document…", size: 24, iconSize: 12,
                       isDisabled: model.selectedDocuments.isEmpty || model.isReadOnly) {
                model.requestDelete()
            }
        }
    }
}

/// A short message about the last change, or why it failed.
private struct NoticeBar: View {
    let notice: CollectionTabModel.Notice
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: notice.isError ? "xmark.octagon.fill" : "checkmark.circle.fill")
                .foregroundStyle(notice.isError ? Theme.danger : Theme.success)
            Text(notice.text)
                .font(.db(12))
                .foregroundStyle(Theme.textPrimary)
                .textSelection(.enabled)
                .lineLimit(3)
            Spacer()
            IconButton(symbol: "xmark", help: "Dismiss", size: 20, iconSize: 9, action: dismiss)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background((notice.isError ? Theme.danger : Theme.success).opacity(0.08))
    }
}

/// The documents in the chosen view, or what to say instead: running, failed, or nothing found.
private struct ResultsContent: View {
    let model: CollectionTabModel
    let app: AppModel

    var body: some View {
        ZStack {
            switch model.view {
            case .table:
                ResultsTableView(model: model, settings: app.settings)
            case .tree:
                ResultsTreeView(model: model, settings: app.settings)
            case .json:
                ResultsJSONView(model: model)
            }
            if let error = model.runError {
                VStack(spacing: 8) {
                    Image(systemName: "xmark.octagon").font(.system(size: 22)).foregroundStyle(Theme.danger)
                    Text("Query Failed").font(.db(14, .bold)).foregroundStyle(Theme.danger)
                    Text(error)
                        .font(.code(11.5))
                        .foregroundStyle(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                        .frame(maxWidth: 480)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.surface)
            } else if model.page != nil, model.documents.isEmpty, !model.isRunning {
                VStack(spacing: 6) {
                    Text("No Documents").font(.db(14, .bold)).foregroundStyle(Theme.textPrimary)
                    Text(model.spec?.filter.isEmpty == false
                         ? "Nothing in \(model.namespace.collection) matches this query."
                         : "\(model.namespace.collection) has no documents.")
                        .font(.db(12.5))
                        .foregroundStyle(Theme.textSecondary)
                    if !model.isReadOnly {
                        Button("Insert Document…") { model.requestInsert() }
                            .padding(.top, 6)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.surface)
            } else if model.page == nil, model.isRunning {
                ProgressView("Running query…")
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .opacity(model.isRunning && model.page != nil ? 0.5 : 1)
        .animation(.easeOut(duration: 0.12), value: model.isRunning)
    }
}
