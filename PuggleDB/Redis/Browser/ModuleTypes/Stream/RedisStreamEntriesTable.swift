import AppKit
import PuggleDBKit
import SwiftUI

/// The stream's entries as a grid: the entry's time over its ID, then a column per field name (a repeated name gets a
/// column for each time it repeats), values as the Format menu shows them. Selecting rows selects entries; double-click
/// or Return shows an entry in full; Delete deletes the selected entries (after asking); ⌘C copies them. The next page
/// loads as the last rows come into view.
struct RedisStreamEntriesTable: NSViewRepresentable {
    let model: RedisStreamModel
    /// Read here so the grid reloads when the entries, the format or the selection change.
    let revision: Int
    let format: RedisValueFormat
    let selection: Set<RedisStreamID>

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = RedisStreamTableView()
        table.coordinator = context.coordinator
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.allowsColumnResizing = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.style = .fullWidth
        table.rowHeight = 34
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.gridStyleMask = [.solidVerticalGridLineMask]
        table.gridColor = Theme.dividerNS
        table.backgroundColor = Theme.surfaceNS
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.openClicked(_:))
        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu
        table.setAccessibilityLabel("Entries")
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.backgroundColor = Theme.surfaceNS
        scroll.clipsToBounds = true
        context.coordinator.table = table
        context.coordinator.update()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.model = model
        context.coordinator.update()
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var model: RedisStreamModel
        weak var table: NSTableView?
        private var shownColumns: [RedisStreamColumn] = []
        private var shownRevision = -1
        private var shownFormat: RedisValueFormat?
        private var isSettingSelection = false
        static let idColumn = NSUserInterfaceItemIdentifier("entry-id")

        init(model: RedisStreamModel) {
            self.model = model
        }

        /// Brings the grid up to date with the model: its columns, its rows and the selection.
        func update() {
            guard let table else { return }
            if model.columns != shownColumns || table.tableColumns.isEmpty || shownFormat != model.context.format {
                rebuildColumns(table)
            }
            if shownRevision != model.entriesRevision || shownFormat != model.context.format {
                shownRevision = model.entriesRevision
                shownFormat = model.context.format
                table.reloadData()
            }
            let rows = IndexSet(model.entries.indices.filter { model.selection.contains(model.entries[$0].id) })
            if rows != table.selectedRowIndexes {
                isSettingSelection = true
                table.selectRowIndexes(rows, byExtendingSelection: false)
                isSettingSelection = false
            }
        }

        private func rebuildColumns(_ table: NSTableView) {
            var widths: [String: CGFloat] = [:]
            for column in table.tableColumns { widths[column.identifier.rawValue] = column.width }
            for column in table.tableColumns { table.removeTableColumn(column) }
            let id = NSTableColumn(identifier: Self.idColumn)
            id.title = "Entry ID"
            id.width = widths[Self.idColumn.rawValue] ?? 190
            id.minWidth = 120
            id.headerCell.font = .systemFont(ofSize: 11, weight: .semibold)
            table.addTableColumn(id)
            for (index, column) in model.columns.enumerated() {
                let identifier = NSUserInterfaceItemIdentifier("field-\(index)")
                let tableColumn = NSTableColumn(identifier: identifier)
                tableColumn.title = model.title(of: column)
                tableColumn.headerToolTip = tableColumn.title
                tableColumn.width = widths[identifier.rawValue] ?? 170
                tableColumn.minWidth = 60
                tableColumn.headerCell.font = .systemFont(ofSize: 11, weight: .semibold)
                table.addTableColumn(tableColumn)
            }
            shownColumns = model.columns
        }

        // MARK: Data

        func numberOfRows(in tableView: NSTableView) -> Int { model.entries.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, model.entries.indices.contains(row) else { return nil }
            if row >= model.entries.count - 20, model.nextRange != nil, !model.isLoadingMore {
                Task { await model.loadMore() }
            }
            let entry = model.entries[row]
            if tableColumn.identifier == Self.idColumn {
                let cell = tableView.makeView(withIdentifier: Self.idColumn, owner: self) as? RedisStreamIDCell ?? RedisStreamIDCell()
                cell.identifier = Self.idColumn
                cell.show(entry.id) { RedisModuleFormat.timestamp($0, in: self.model.context) }
                return cell
            }
            let cell = tableView.makeView(withIdentifier: RedisStreamValueCell.reuse, owner: self) as? RedisStreamValueCell ?? RedisStreamValueCell()
            cell.identifier = RedisStreamValueCell.reuse
            guard let index = Int(tableColumn.identifier.rawValue.dropFirst("field-".count)), model.columns.indices.contains(index),
                  let value = entry.value(for: model.columns[index]) else {
                cell.show(nil, tooltip: nil)
                return cell
            }
            let formatted = model.context.formatted(value, role: .streamValue)
            cell.show(formatted.summary(limit: 300), tooltip: formatted.failure?.message ?? formatted.summary(limit: 500))
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isSettingSelection, let table else { return }
            let ids = table.selectedRowIndexes.compactMap { model.entries.indices.contains($0) ? model.entries[$0].id : nil }
            model.selection = Set(ids)
        }

        // MARK: Actions

        @objc func openClicked(_ sender: Any?) {
            guard let table, model.entries.indices.contains(table.clickedRow) else { return }
            RedisStreamSheets.show(model.entries[table.clickedRow], of: model)
        }

        func openSelected() {
            guard let table, let row = table.selectedRowIndexes.first, model.entries.indices.contains(row) else { return }
            RedisStreamSheets.show(model.entries[row], of: model)
        }

        func deleteSelected() {
            guard model.canEdit, !model.selection.isEmpty else {
                NSSound.beep()
                return
            }
            Task { await model.deleteEntries(model.selectedEntries.map(\.id)) }
        }

        func copySelected() {
            guard !model.selection.isEmpty else { return }
            model.copy(model.selectedEntries.map(model.text(of:)).joined(separator: "\n"), saying: model.selection.count == 1 ? "the entry" : "the entries")
        }

        // MARK: The context menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table, model.entries.indices.contains(table.clickedRow) else { return }
            let row = table.clickedRow
            if !table.selectedRowIndexes.contains(row) {
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
            let entry = model.entries[row]
            let count = model.selection.count
            menu.addItem(item("Show Entry", #selector(showClicked(_:)), row))
            menu.addItem(.separator())
            menu.addItem(item("Copy Entry ID", #selector(copyID(_:)), row))
            let column = table.clickedColumn
            if column > 0, column < table.tableColumns.count,
               let index = Int(table.tableColumns[column].identifier.rawValue.dropFirst("field-".count)),
               model.columns.indices.contains(index), entry.value(for: model.columns[index]) != nil {
                let copyValue = item("Copy Value", #selector(copyValue(_:)), row)
                copyValue.tag = index
                menu.addItem(copyValue)
            }
            menu.addItem(item(count > 1 ? "Copy \(count.formatted()) Entries as JSON" : "Copy Entry as JSON", #selector(copyEntries(_:)), row))
            menu.addItem(.separator())
            let delete = item(count > 1 ? "Delete \(count.formatted()) Entries…" : "Delete Entry…", #selector(deleteClicked(_:)), row)
            delete.isEnabled = model.canEdit
            if !model.canEdit { delete.toolTip = RedisModuleText.readOnly }
            menu.addItem(delete)
        }

        private func item(_ title: String, _ action: Selector, _ row: Int) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = row
            return item
        }

        private func entry(_ sender: Any?) -> RedisStreamEntry? {
            guard let row = (sender as? NSMenuItem)?.representedObject as? Int, model.entries.indices.contains(row) else { return nil }
            return model.entries[row]
        }

        @objc func showClicked(_ sender: Any?) {
            if let entry = entry(sender) { RedisStreamSheets.show(entry, of: model) }
        }

        @objc func copyID(_ sender: Any?) {
            if let entry = entry(sender) { model.copy(entry.id.description, saying: "the entry ID") }
        }

        @objc func copyValue(_ sender: Any?) {
            guard let entry = entry(sender), let index = (sender as? NSMenuItem)?.tag, model.columns.indices.contains(index),
                  let value = entry.value(for: model.columns[index]) else { return }
            model.copy(model.context.formatted(value, role: .streamValue).copyText, saying: "the value")
        }

        @objc func copyEntries(_ sender: Any?) { copySelected() }

        @objc func deleteClicked(_ sender: Any?) { deleteSelected() }
    }
}

/// The entries' table: Delete deletes the selected entries, Return shows one, ⌘C copies them.
final class RedisStreamTableView: NSTableView {
    weak var coordinator: RedisStreamEntriesTable.Coordinator?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 51, 117: coordinator?.deleteSelected()
        case 36, 76: coordinator?.openSelected()
        default: super.keyDown(with: event)
        }
    }

    @objc func copy(_ sender: Any?) {
        coordinator?.copySelected()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return selectedRow >= 0 }
        return super.validateUserInterfaceItem(item)
    }
}

/// An entry's time (from its ID) over the ID itself.
final class RedisStreamIDCell: NSTableCellView {
    private let date = NSTextField(labelWithString: "")
    private let id = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        date.font = .systemFont(ofSize: 10.5)
        date.textColor = Theme.textSecondaryNS
        id.font = Theme.codeFont(11.5)
        id.textColor = Theme.textPrimaryNS
        for label in [date, id] {
            label.lineBreakMode = .byTruncatingTail
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
        }
        NSLayoutConstraint.activate([
            date.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            date.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            date.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            id.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            id.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            id.topAnchor.constraint(equalTo: date.bottomAnchor, constant: 1),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows an ID, its time written by `timestamp` (as Settings write Redis timestamps).
    func show(_ entryID: RedisStreamID, timestamp: (Date) -> String) {
        id.stringValue = entryID.description
        // Counter-like IDs (not times) show no date.
        if let moment = entryID.date, entryID.milliseconds >= 946_684_800_000 {
            date.stringValue = timestamp(moment)
            toolTip = "\(entryID), added \(timestamp(moment))"
        } else {
            date.stringValue = "—"
            toolTip = entryID.description
        }
    }
}

/// A field's value in an entry, on up to two lines; empty when the entry has no such field.
final class RedisStreamValueCell: NSTableCellView {
    static let reuse = NSUserInterfaceItemIdentifier("entry-value")
    private let label = NSTextField(wrappingLabelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = Theme.codeFont(11.5)
        label.textColor = Theme.textPrimaryNS
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byTruncatingTail
        label.cell?.truncatesLastVisibleLine = true
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ text: String?, tooltip: String?) {
        label.stringValue = text ?? ""
        toolTip = tooltip
    }
}
