import AppKit
import PuggleDBKit
import SwiftUI

/// A table tab: where it is (connection › database › schema.table), the filter bar (WHERE and ORDER BY), and below
/// them the rows as a grid or a record at a time, with the visual query builder docked on the right.
struct PostgresTableView: View {
    let model: PostgresTableModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            PostgresTableHeader(model: model)
            Divider()
            PostgresFilterBar(model: model)
            Divider()
            // The content side of the window is at least 600 points wide: both fit side by side in it.
            HSplitView {
                PostgresTableResults(model: model)
                    .frame(minWidth: 300, maxWidth: .infinity)
                if model.showsBuilder {
                    PostgresQueryBuilderPanel(model: model)
                        .frame(minWidth: 290, idealWidth: 410, maxWidth: 540)
                }
            }
        }
        .background(Theme.surface)
    }
}

/// Where the tab is, and its own commands: Run, the visual query builder's switch, and a menu of the rest.
private struct PostgresTableHeader: View {
    let model: PostgresTableModel

    private var kindSymbol: String {
        switch model.details?.relation.kind {
        case .view?: "eye"
        case .materializedView?: "square.stack.3d.down.right"
        case .partitionedTable?: "square.split.2x2"
        case .foreignTable?: "globe"
        default: "tablecells"
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            ColorDot(color: Theme.connectionColor(model.connection.saved.color), size: 8)
            Text(model.connection.name)
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .layoutPriority(-1)
            if case .none(let reason) = model.editing, model.details != nil {
                Image(systemName: "lock.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.textTertiary)
                    .help(reason)
                    .accessibilityLabel("read-only")
            }
            Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
            Image(systemName: "cylinder").font(.system(size: 11)).foregroundStyle(Theme.accent)
            Text(model.relation.database)
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .layoutPriority(-1)
            Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
            Image(systemName: kindSymbol).font(.system(size: 11)).foregroundStyle(Theme.accent)
            Text(model.relation.schema + "." + model.relation.name)
                .font(.code(12, .semibold))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(model.details?.relation.comment ?? model.relation.qualifiedName)
            Spacer(minLength: 8)
            ViewThatFits(in: .horizontal) {
                commands(labels: true)
                commands(labels: false)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(Theme.bar)
    }

    /// Run (or Stop), the builder's switch and the menu; with `labels` off, icons only, for a narrow tab.
    private func commands(labels: Bool) -> some View {
        HStack(spacing: 6) {
            if model.isRunning {
                Button {
                    model.stop()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .labelStyle(labels ? AnyLabelStyle(.titleAndIcon) : AnyLabelStyle(.iconOnly))
                .controlSize(.small)
                .help("Stop (⌘.)")
            } else {
                Button {
                    model.run()
                } label: {
                    Label("Run", systemImage: "play.fill")
                }
                .labelStyle(labels ? AnyLabelStyle(.titleAndIcon) : AnyLabelStyle(.iconOnly))
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("Run Query (⌘↩)")
            }
            Toggle(isOn: Binding(get: { model.showsBuilder }, set: { on in
                if on != model.showsBuilder { model.toggleBuilder() }
            })) {
                Label("Visual Query Builder", systemImage: "rectangle.righthalf.inset.filled")
            }
            .labelStyle(labels ? AnyLabelStyle(.titleAndIcon) : AnyLabelStyle(.iconOnly))
            .toggleStyle(.button)
            .controlSize(.small)
            .help("Show or Hide the Visual Query Builder (⌘B)")
            Menu {
                Button("Open in Console") { model.openInConsole() }
                Button("Copy SELECT") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.currentQuery.selectSQL + ";", forType: .string)
                }
                Divider()
                Button("Count Rows") { model.countRows() }
                Button("Export Rows…") { model.export() }
                    .disabled(model.connection.session == nil)
                Button("Preview SQL…") { model.showPreview() }
                    .disabled(!model.grid.hasChanges)
                Divider()
                Button("Open Structure") { model.workspace?.openStructure(model.relation, in: model.connection) }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Open the query in a console, copy it, count or export its rows, or see the table’s structure")
        }
        .fixedSize()
    }
}

/// A label style chosen at run time.
private struct AnyLabelStyle: LabelStyle {
    private let make: (Configuration) -> AnyView

    init(_ style: some LabelStyle) {
        make = { AnyView(style.makeBody(configuration: $0)) }
    }

    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}

/// The filter bar: WHERE and ORDER BY as SQL, colored as they're typed, with what keeps them from being sent
/// underlined and said under them. Return runs.
private struct PostgresFilterBar: View {
    let model: PostgresTableModel

    private var columnNames: [String] { model.details?.columns.map(\.name) ?? [] }

    /// An example from the table's own columns: "name = 'value'", or "id = 42".
    private var wherePlaceholder: String {
        guard let columns = model.details?.columns, !columns.isEmpty else { return "a condition, such as id = 42" }
        if let text = columns.first(where: { $0.type.category == .text && !$0.isPrimaryKey }) {
            return "a condition, such as " + PostgresSQL.quoteIdentifier(text.name) + " = 'value'"
        }
        return "a condition, such as " + PostgresSQL.quoteIdentifier(columns[0].name) + " = 42"
    }

    private var orderByPlaceholder: String {
        guard let first = model.details?.columns.first else { return "columns, such as id DESC" }
        return "columns, such as " + PostgresSQL.quoteIdentifier(first.name) + " DESC"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                label("WHERE")
                PostgresSQLField(text: Binding(get: { model.whereText }, set: { model.whereText = $0 }),
                                 placeholder: wherePlaceholder,
                                 problem: model.whereProblem?.range, completions: columnNames, accessibilityLabel: "WHERE",
                                 onSubmit: { model.run() }, onEdit: { model.barEdited() })
                    .frame(minHeight: 24)
                    .fixedSize(horizontal: false, vertical: true)
                IconButton(symbol: "eraser", help: "Clear: empties WHERE and ORDER BY", size: 24, iconSize: 12,
                           isDisabled: model.whereText.isEmpty && model.orderByText.isEmpty && model.builder.isEmpty) {
                    model.clearFilter()
                }
            }
            HStack(alignment: .top, spacing: 8) {
                label("ORDER BY")
                PostgresSQLField(text: Binding(get: { model.orderByText }, set: { model.orderByText = $0 }),
                                 placeholder: orderByPlaceholder, problem: model.orderByProblem?.range, completions: columnNames,
                                 accessibilityLabel: "ORDER BY", onSubmit: { model.run() }, onEdit: { model.barEdited() })
                    .frame(minHeight: 24)
                    .fixedSize(horizontal: false, vertical: true)
                IconButton(symbol: "arrow.up.arrow.down", help: "Reverse the Sort", size: 24, iconSize: 11,
                           isDisabled: model.orderByText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                    model.reverseSort()
                }
            }
            if let problem = model.whereProblem {
                problemText("WHERE", problem)
            }
            if let problem = model.orderByProblem {
                problemText("ORDER BY", problem)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.bar)
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.code(11, .semibold))
            .foregroundStyle(Theme.textSecondary)
            .frame(width: 70, alignment: .trailing)
            .padding(.top, 5)
    }

    private func problemText(_ part: String, _ problem: PostgresFilterProblem) -> some View {
        Text("\(part): \(problem.message) Nothing is sent until it’s fixed.")
            .font(.db(11.5))
            .foregroundStyle(Theme.danger)
            .padding(.leading, 78)
            .textSelection(.enabled)
    }
}

// MARK: - Results

/// The lower part of the tab: the toolbar, what's waiting to be submitted, any message, and the rows.
private struct PostgresTableResults: View {
    let model: PostgresTableModel

    var body: some View {
        VStack(spacing: 0) {
            PostgresTableToolbar(model: model)
            Divider()
            if case .insertOnly(let reason) = model.editing {
                NoteBar(symbol: "info.circle", text: reason)
                Divider()
            }
            if model.grid.hasChanges {
                PostgresChangesBar(model: model)
                Divider()
            }
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if let problem = model.grid.editProblem {
                NoticeBar(text: problem, isError: true) { model.grid.editProblem = nil }
                Divider()
            }
            ZStack {
                switch model.view {
                case .grid:
                    PostgresResultsGrid(model: model.grid)
                case .record:
                    PostgresRecordView(model: model)
                }
                overlay
            }
            .opacity(model.isRunning && !model.grid.columns.isEmpty ? 0.5 : 1)
            .animation(.easeOut(duration: 0.12), value: model.isRunning)
        }
    }

    @ViewBuilder private var overlay: some View {
        if let error = model.runError {
            VStack(spacing: 8) {
                Image(systemName: "xmark.octagon").font(.system(size: 22)).foregroundStyle(Theme.danger)
                Text(model.details == nil ? "The Table Couldn’t Be Read" : "Query Failed").font(.db(14, .bold)).foregroundStyle(Theme.danger)
                Text(error)
                    .font(.code(11.5))
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                    .frame(maxWidth: 480)
                Button(model.details == nil ? "Try Again" : "Run Again") { model.details == nil ? model.start() : model.run() }
                    .padding(.top, 4)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.surface)
        } else if model.ranQuery != nil, model.grid.rows.isEmpty, !model.isRunning {
            VStack(spacing: 6) {
                Text("No Rows").font(.db(14, .bold)).foregroundStyle(Theme.textPrimary)
                Text(model.ranQuery?.whereClause.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                     ? "Nothing in \(model.relation.name) matches this WHERE."
                     : model.pagination.pageIndex > 0 ? "There are no rows after the last page." : "\(model.relation.name) has no rows.")
                    .font(.db(12.5))
                    .foregroundStyle(Theme.textSecondary)
                if model.editing.allowsChanges {
                    Button("Add Row") { model.addRow() }
                        .padding(.top, 6)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.surface)
        } else if model.isRunning, model.grid.columns.isEmpty {
            ProgressView(model.details == nil ? "Reading the table…" : "Reading rows…")
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.surface)
        }
    }
}

/// A plain note across the results: why rows can only be added.
private struct NoteBar: View {
    let symbol: String
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(Theme.accent)
            Text(text).font(.db(12)).foregroundStyle(Theme.textSecondary).lineLimit(3)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.selection.opacity(0.45))
    }
}

/// What's waiting to be submitted, with Preview SQL, Revert and Submit.
private struct PostgresChangesBar: View {
    let model: PostgresTableModel

    private var summary: String {
        let rows = model.grid.rows
        let edited = rows.filter { !$0.isNew && !$0.isDeleted && !$0.edited.isEmpty }.count
        let added = rows.filter(\.isNew).count
        let deleted = rows.filter(\.isDeleted).count
        var parts: [String] = []
        if edited > 0 { parts.append(edited == 1 ? "1 row changed" : "\(edited) rows changed") }
        if added > 0 { parts.append(added == 1 ? "1 new row" : "\(added) new rows") }
        if deleted > 0 { parts.append(deleted == 1 ? "1 row to delete" : "\(deleted) rows to delete") }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "pencil.circle.fill").foregroundStyle(Color(nsColor: PostgresGridStyle.editedCellNS.withAlphaComponent(1)))
            ViewThatFits(in: .horizontal) {
                Text(summary + ", not submitted yet").lineLimit(1)
                Text(summary).lineLimit(1)
                Text(model.grid.changedRowCount == 1 ? "1 change" : "\(model.grid.changedRowCount) changes").lineLimit(1)
            }
            .font(.db(12))
            .foregroundStyle(Theme.textPrimary)
            .help(summary + ", not submitted yet")
            Spacer(minLength: 8)
            if model.isSubmitting { ProgressView().controlSize(.small) }
            Button("Preview SQL…") { model.showPreview() }
                .buttonStyle(.link)
                .font(.db(12))
            Button("Revert") { model.revert() }
                .controlSize(.small)
                .help("Drop the changes that haven’t been submitted")
            Button("Submit") { Task { await model.submit() } }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(model.isSubmitting)
                .help("Send the changes to the server in one transaction (⇧⌘S)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color(nsColor: PostgresGridStyle.editedCellNS).opacity(0.5))
    }
}

/// Refresh, paging, the page size, "1–50 of ~200", Count Rows, the row commands, and the grid or record switch. When
/// the results are narrow (the builder open beside them), the row commands fold into a menu.
private struct PostgresTableToolbar: View {
    let model: PostgresTableModel

    var body: some View {
        ViewThatFits(in: .horizontal) {
            bar(compact: false)
            bar(compact: true)
            bar(compact: true, tight: true)
        }
        .frame(height: 34)
        .background(Theme.surface)
    }

    /// The bar: everything; `compact` folds the row commands into a menu; `tight` (a narrow tab) also leaves out
    /// First and Last Page and the page size.
    private func bar(compact: Bool, tight: Bool = false) -> some View {
        HStack(spacing: 4) {
            IconButton(symbol: "arrow.clockwise", help: "Refresh (⌘R)", size: 24, iconSize: 12, isDisabled: model.ranQuery == nil) {
                model.refresh()
            }
            BarDivider().padding(.horizontal, 2)
            if !tight {
                IconButton(symbol: "arrow.left.to.line", help: "First Page (⌥⌘[)", size: 24, iconSize: 11, isDisabled: !model.canGoToPrevious) {
                    model.firstPage()
                }
            }
            IconButton(symbol: "chevron.left", help: "Previous Page (⌘[)", size: 24, iconSize: 11, isDisabled: !model.canGoToPrevious) {
                model.previousPage()
            }
            IconButton(symbol: "chevron.right", help: "Next Page (⌘])", size: 24, iconSize: 11, isDisabled: !model.canGoToNext) {
                model.nextPage()
            }
            if !tight {
                IconButton(symbol: "arrow.right.to.line", help: model.exactTotal == nil ? "Last Page: counts the rows first (⌥⌘])" : "Last Page (⌥⌘])",
                           size: 24, iconSize: 11, isDisabled: !model.canGoToLast) {
                    model.lastPage()
                }
                pageSizeMenu
            }
            Text(model.readout)
                .font(.db(12))
                .monospacedDigit()
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .fixedSize()
                .padding(.leading, 4)
                .help(model.exactTotal == nil && model.estimatedTotal != nil ? "~ is the planner’s estimate: Count Rows counts them exactly" : "")
            if model.isCounting {
                ProgressView().controlSize(.mini)
            } else if model.exactTotal == nil, model.ranQuery != nil, model.runError == nil {
                Button(compact ? "Count" : "Count Rows") { model.countRows() }
                    .buttonStyle(.link)
                    .font(.db(12))
                    .fixedSize()
                    .help("Count the rows exactly")
            }
            Spacer(minLength: 8)
            if let elapsed = model.elapsed, !model.isRunning, !compact {
                Text(PagerStatus.durationText(elapsed, locale: .current))
                    .font(.code(11))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize()
                    .help("How long the page took")
            }
            if model.isRunning {
                ProgressView().controlSize(.small)
            }
            if model.editing.allowsChanges {
                BarDivider().padding(.horizontal, 2)
                if compact {
                    rowMenu
                } else {
                    rowButtons
                }
            }
            BarDivider().padding(.horizontal, 2)
            Picker("View", selection: Binding(get: { model.view }, set: { model.view = $0 })) {
                Image(systemName: "tablecells").tag(PostgresTableViewMode.grid).help("Table View (⌥⌘2)")
                Image(systemName: "list.bullet.rectangle").tag(PostgresTableViewMode.record).help("Record View (⌥⌘4)")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("Rows as a table, or one row at a time")
        }
        .padding(.horizontal, 8)
    }

    /// The page size, from a menu of sizes.
    private var pageSizeMenu: some View {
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
        .help("Rows per page")
    }

    private var hasSelection: Bool { !model.grid.selectedRows.isEmpty }

    private var rowButtons: some View {
        HStack(spacing: 2) {
            IconButton(symbol: "plus.rectangle", help: "Add Row (⌘D)", size: 24, iconSize: 12) { model.addRow() }
            IconButton(symbol: "plus.rectangle.on.rectangle", help: "Duplicate Row (⇧⌘D)", size: 24, iconSize: 12, isDisabled: !hasSelection) {
                model.duplicateSelectedRows()
            }
            IconButton(symbol: "minus.rectangle", help: model.editing == .full ? "Delete Rows (⌫)" : "Delete New Rows (⌫)", size: 24, iconSize: 12,
                       isDisabled: !hasSelection) {
                model.deleteSelectedRows()
            }
        }
    }

    private var rowMenu: some View {
        Menu {
            Button("Add Row") { model.addRow() }
            Button("Duplicate Row") { model.duplicateSelectedRows() }.disabled(!hasSelection)
            Button("Delete Rows") { model.deleteSelectedRows() }.disabled(!hasSelection)
            Divider()
            Button("Submit Changes") { Task { await model.submit() } }.disabled(!model.grid.hasChanges)
            Button("Revert Changes") { model.revert() }.disabled(!model.grid.hasChanges)
            Button("Preview SQL…") { model.showPreview() }.disabled(!model.grid.hasChanges)
        } label: {
            Image(systemName: "tablecells.badge.ellipsis")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Add, duplicate or delete rows")
    }
}
