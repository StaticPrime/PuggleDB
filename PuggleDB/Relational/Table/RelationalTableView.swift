import AppKit
import PuggleDBKit
import SwiftUI

/// A table tab: where it is (connection › database › schema.table), the filter bar (WHERE and ORDER BY), and below them
/// the rows as a grid or a record at a time, with the visual query builder docked on the right. It reads its table the
/// first time it shows.
struct RelationalTableView: View {
    let model: RelationalTableModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalTableHeader(model: model)
            Divider()
            RelationalTableFilterBar(model: model)
            Divider()
            // The content side of the window is at least 600 points wide: both fit side by side in it.
            HSplitView {
                RelationalTableResults(model: model)
                    .frame(minWidth: 300, maxWidth: .infinity)
                if model.showsBuilder, model.dialect != nil {
                    RelationalQueryBuilderPanel(model: model)
                        .frame(minWidth: 290, idealWidth: 410, maxWidth: 540)
                }
            }
        }
        .background(Theme.surface)
        .onAppear { model.startIfNeeded() }
    }
}

/// Where the tab is, and its own commands: Run, the visual query builder’s switch, and a menu of the rest.
private struct RelationalTableHeader: View {
    let model: RelationalTableModel

    var body: some View {
        // The commands keep their words only while the whole place fits beside them; otherwise they're icons, and the
        // connection's and database's names are cut short as needed.
        ViewThatFits(in: .horizontal) {
            row(labels: true)
            row(labels: false)
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(Theme.bar)
    }

    private func row(labels: Bool) -> some View {
        HStack(spacing: 6) {
            place
            Spacer(minLength: 8)
            commands(labels: labels)
        }
    }

    /// Connection › database › schema.table, with the lock of a tab that can't change anything and a production badge.
    private var place: some View {
        HStack(spacing: 6) {
            ColorDot(color: Theme.connectionColor(model.connection.color), size: 8)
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
                    .accessibilityLabel("Read-only")
            }
            chevron
            Image(systemName: "cylinder").font(.system(size: 11)).foregroundStyle(Theme.accent)
            Text(model.object.database)
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .layoutPriority(-1)
            chevron
            Image(systemName: model.tabSymbol).font(.system(size: 11)).foregroundStyle(Theme.accent)
            Text(model.object.displayName)
                .font(.code(12, .semibold))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(model.details?.object.comment ?? model.object.displayName)
            if model.connection.isProduction {
                RelationalBadge(text: "Production", color: Theme.danger, symbol: "exclamationmark.shield.fill")
                    .help("A production server: changes are confirmed before they’re sent")
            }
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
    }

    /// Run (or Stop), the builder’s switch and the menu; with `labels` off, icons only, for a narrow tab.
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
                Button("Open Query in Console") { model.openInConsole() }
                Button("Copy SELECT") { model.copyQuery() }
                Divider()
                Button("Count Rows") { model.countRows() }
                    .disabled(model.ranQuery == nil || model.isCounting)
                Button("Export Rows…") { model.export() }
                    .disabled(!model.canExport)
                Button("Preview SQL…") { model.showPreview() }
                    .disabled(!model.grid.hasChanges)
                Divider()
                Button("Open Structure") { model.openStructure() }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Open the query in a console, copy it, count or export its rows, or see the table’s structure")
            .accessibilityLabel("More")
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

/// The filter bar: WHERE and ORDER BY as SQL, colored as they’re typed, with what keeps them from being sent
/// underlined and said under them. Return runs.
private struct RelationalTableFilterBar: View {
    let model: RelationalTableModel

    private var columnNames: [String] { model.details?.columns.map(\.name) ?? [] }

    /// An example from the table’s own columns, as the dialect writes it: `Name = N'value'`, or `OrderID = 42`.
    private var wherePlaceholder: String {
        guard let dialect = model.dialect, let columns = model.details?.columns, !columns.isEmpty else { return "a condition" }
        let text = columns.first { $0.type.category == .text && !$0.isPrimaryKey }
        let column = text ?? columns[0]
        let condition = RelationalCondition(column: column.name, op: .equals, values: [text == nil ? "42" : "value"])
        let written = dialect.whereClause(RelationalConditionGroup(items: [.condition(condition)]), types: [column.name: column.type])
        return written.isEmpty ? "a condition" : "a condition, such as " + written
    }

    private var orderByPlaceholder: String {
        guard let dialect = model.dialect, let first = model.details?.columns.first else { return "columns" }
        let written = dialect.orderByClause([RelationalSortColumn(column: first.name, ascending: false)])
        return written.isEmpty ? "columns" : "columns, such as " + written
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                label("WHERE")
                field(Binding(get: { model.whereClause }, set: { model.whereClause = $0 }), placeholder: wherePlaceholder,
                      problem: model.whereProblem?.range, name: "WHERE")
                IconButton(symbol: "eraser", help: "Clear Filter: empties WHERE and ORDER BY", size: 24, iconSize: 12,
                           isDisabled: model.whereClause.isEmpty && model.orderBy.isEmpty && model.builder.isEmpty) {
                    model.clearFilter()
                }
            }
            HStack(alignment: .top, spacing: 8) {
                label("ORDER BY")
                field(Binding(get: { model.orderBy }, set: { model.orderBy = $0 }), placeholder: orderByPlaceholder,
                      problem: model.orderByProblem?.range, name: "ORDER BY")
                IconButton(symbol: "arrow.up.arrow.down", help: "Reverse the Sort", size: 24, iconSize: 11,
                           isDisabled: model.orderBy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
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

    /// A clause’s field: the kind’s SQL, colored, once the connection’s dialect is known.
    @ViewBuilder
    private func field(_ text: Binding<String>, placeholder: String, problem: NSRange?, name: String) -> some View {
        if let dialect = model.dialect {
            RelationalSQLField(text: text, syntax: dialect, placeholder: placeholder, problem: problem, completions: columnNames,
                               accessibilityLabel: name, onSubmit: { model.run() }, onEdit: { model.barEdited() })
                .frame(minHeight: 24)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .font(.code(12))
                .disabled(true)
                .accessibilityLabel(name)
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.code(11, .semibold))
            .foregroundStyle(Theme.textSecondary)
            .frame(width: 70, alignment: .trailing)
            .padding(.top, 5)
    }

    private func problemText(_ part: String, _ problem: RelationalTableFilterProblem) -> some View {
        Text("\(part): \(problem.message) Nothing is sent until it’s fixed.")
            .font(.db(11.5))
            .foregroundStyle(Theme.danger)
            .padding(.leading, 78)
            .textSelection(.enabled)
    }
}

// MARK: - Results

/// The lower part of the tab: the toolbar, what can’t be changed and why, what’s waiting to be submitted, any message,
/// and the rows.
private struct RelationalTableResults: View {
    let model: RelationalTableModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalTableToolbar(model: model)
            Divider()
            switch model.editing {
            case .insertOnly(let reason), .optimistic(let reason):
                RelationalTableNoteBar(symbol: "info.circle", text: reason)
                Divider()
            case .full, .none:
                EmptyView()
            }
            if model.grid.hasChanges {
                RelationalTableChangesBar(model: model)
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
                    RelationalResultsGrid(model: model.grid)
                case .record:
                    RelationalRecordView(model: model)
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
                     ? "Nothing in \(model.object.name) matches this WHERE."
                     : model.pagination.pageIndex > 0 ? "There are no rows after the last page." : "\(model.object.name) has no rows.")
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

/// A plain note across the results: why rows can only be added, or how rows of a table without a key are found.
private struct RelationalTableNoteBar: View {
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

/// What’s waiting to be submitted, with Preview SQL, Revert and Submit.
private struct RelationalTableChangesBar: View {
    let model: RelationalTableModel

    var body: some View {
        let summary = model.waitingSummary
        HStack(spacing: 8) {
            Image(systemName: "pencil.circle.fill").foregroundStyle(Color(nsColor: RelationalGridStyle.editedCellNS.withAlphaComponent(1)))
                .accessibilityHidden(true)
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
                .disabled(model.isSubmitting)
                .help("Drop the changes that haven’t been submitted")
            Button("Submit") { Task { await model.submit() } }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(model.isSubmitting)
                .help("Send the changes to the server in one transaction (⇧⌘S)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color(nsColor: RelationalGridStyle.editedCellNS).opacity(0.5))
    }
}

/// Refresh, paging, the page size, “1–50 of ~200”, Count Rows, the row commands, and the grid or record switch. When
/// the results are narrow (the builder open beside them), the row commands fold into a menu.
private struct RelationalTableToolbar: View {
    let model: RelationalTableModel

    var body: some View {
        ViewThatFits(in: .horizontal) {
            bar(compact: false)
            bar(compact: true)
            bar(compact: true, tight: true)
        }
        .frame(height: 34)
        .background(Theme.surface)
    }

    /// The bar: everything; `compact` folds the row commands into a menu; `tight` (a narrow tab) also leaves out First
    /// and Last Page and the page size.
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
                .help(model.exactTotal == nil && model.estimatedTotal != nil ? "~ is the server’s estimate: Count Rows counts them exactly" : "")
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
                Image(systemName: "tablecells").tag(RelationalTableViewMode.grid).help("Table View (⌥⌘2)").accessibilityLabel("Table View")
                Image(systemName: "list.bullet.rectangle").tag(RelationalTableViewMode.record).help("Record View (⌥⌘4)").accessibilityLabel("Record View")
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
        .accessibilityLabel("Rows per page")
    }

    private var hasSelection: Bool { !model.grid.selectedRows.isEmpty }

    private var rowButtons: some View {
        HStack(spacing: 2) {
            IconButton(symbol: "plus.rectangle", help: "Add Row (⌘D)", size: 24, iconSize: 12, isDisabled: model.isSubmitting) { model.addRow() }
            IconButton(symbol: "plus.rectangle.on.rectangle", help: "Duplicate Row (⇧⌘D)", size: 24, iconSize: 12,
                       isDisabled: !hasSelection || model.isSubmitting) {
                model.duplicateSelectedRows()
            }
            IconButton(symbol: "minus.rectangle", help: model.editing.changesExistingRows ? "Delete Rows (⌫)" : "Delete New Rows (⌫)", size: 24,
                       iconSize: 12, isDisabled: !hasSelection || model.isSubmitting) {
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
            Button("Submit Changes") { Task { await model.submit() } }.disabled(!model.grid.hasChanges || model.isSubmitting)
            Button("Revert Changes") { model.revert() }.disabled(!model.grid.hasChanges || model.isSubmitting)
            Button("Preview SQL…") { model.showPreview() }.disabled(!model.grid.hasChanges)
        } label: {
            Image(systemName: "tablecells.badge.ellipsis")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Add, duplicate or delete rows")
        .accessibilityLabel("Rows")
    }
}
