import AppKit
import PuggleDBKit
import SwiftUI

/// What the record view works on: a table tab’s grid and the commands it offers on a field. Every SQL kind’s table
/// model conforms.
@MainActor
protocol RelationalRecordHost: AnyObject {
    var grid: RelationalResultsGridModel { get }
    /// The rows on the page that came from the server: new rows are numbered after them.
    var pageRowCount: Int { get }
    /// Back to the grid.
    func showAsTable()
    /// Sets the selected cells to NULL, saying why when one can’t be.
    func setSelectionToNull()
    /// Opens the row the focused cell’s foreign key points at.
    func goToReferencedRow()
}

/// One row at a time, its fields listed down the page: each column’s name, keys and type, and its value in full (JSON
/// laid out, NULL dimmed), tinted as the grid tints what’s waiting to be submitted. A value opens in the value editor
/// (to change it, when it can be); the arrows step through the page’s rows.
struct RelationalRecordView: View {
    let model: any RelationalRecordHost

    private var grid: RelationalResultsGridModel { model.grid }
    private var row: Int? {
        if let selected = grid.selectedRow, grid.rows.indices.contains(selected) { return selected }
        return grid.rows.isEmpty ? nil : 0
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                IconButton(symbol: "chevron.up", help: "Previous Row", size: 24, iconSize: 11, isDisabled: (row ?? 0) <= 0) { step(-1) }
                IconButton(symbol: "chevron.down", help: "Next Row", size: 24, iconSize: 11, isDisabled: (row ?? grid.rows.count) >= grid.rows.count - 1) { step(1) }
                Text(position)
                    .font(.db(12))
                    .monospacedDigit()
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.leading, 4)
                Spacer()
                Button("Show as Table") { model.showAsTable() }
                    .buttonStyle(.link)
                    .font(.db(12))
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(Theme.bar)
            Divider()
            if let row {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(grid.columns.indices, id: \.self) { column in
                            RelationalRecordField(model: model, row: row, column: column)
                            Divider()
                        }
                    }
                }
                .background(Theme.surface)
            } else {
                EmptyStateView(symbol: "list.bullet.rectangle", title: "No Row", message: "Run the query to see a row here.")
                    .background(Theme.surface)
            }
        }
    }

    private var position: String {
        guard let row else { return "" }
        let gridRow = grid.rows[row]
        let state = gridRow.isNew ? " (new)" : gridRow.isDeleted ? " (to be deleted)" : gridRow.edited.isEmpty ? "" : " (changed)"
        if gridRow.isNew { return "New row" + (grid.rows.filter(\.isNew).count > 1 ? " \(row - model.pageRowCount + 1)" : "") }
        return "Row \((grid.rowNumberOffset + row + 1).formatted()) · \(row + 1) of \(grid.rows.count) on this page" + state
    }

    private func step(_ offset: Int) {
        guard let row else { return }
        let next = row + offset
        guard grid.rows.indices.contains(next) else { return }
        grid.select(rows: [next], column: grid.focusedColumn)
    }
}

/// One field of the record: the column on the left, its value on the right.
private struct RelationalRecordField: View {
    let model: any RelationalRecordHost
    let row: Int
    let column: Int
    @State private var hovering = false

    private var grid: RelationalResultsGridModel { model.grid }

    var body: some View {
        let gridColumn = grid.columns[column]
        let gridRow = grid.rows[row]
        let isDefault = gridRow.isNew && gridRow.defaults.contains(column)
        let value = gridRow.value(column)
        let editable = grid.canEdit(row: row, column: column)
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            VStack(alignment: .trailing, spacing: 2) {
                HStack(spacing: 4) {
                    if gridColumn.isPrimaryKey {
                        Image(systemName: "key.fill").font(.system(size: 9)).foregroundStyle(Color(nsColor: RelationalGridStyle.primaryKeyNS))
                            .accessibilityLabel("Primary key")
                    }
                    if gridColumn.foreignKey != nil {
                        Image(systemName: "link").font(.system(size: 9)).foregroundStyle(Color(nsColor: RelationalGridStyle.foreignKeyNS))
                            .accessibilityLabel("Foreign key")
                    }
                    Text(gridColumn.name)
                        .font(.code(12, .semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                }
                Text(gridColumn.typeLabel)
                    .font(.code(10.5))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
            }
            .frame(width: 190, alignment: .trailing)
            .help(gridColumn.headerHelp(using: grid.dialect))
            Group {
                if isDefault {
                    Text("DEFAULT").font(.code(11.5)).foregroundStyle(Theme.textTertiary)
                } else if let value {
                    Text(text(value, type: gridColumn.type) + (gridRow.truncated.contains(column) ? "…" : ""))
                        .font(.code(12))
                        .foregroundStyle(Color(nsColor: RelationalGridStyle.color(for: gridColumn.type.category)))
                        .strikethrough(gridRow.isDeleted)
                        .textSelection(.enabled)
                } else {
                    Text("NULL").font(.code(11.5)).foregroundStyle(Color(nsColor: Theme.nullNS))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            IconButton(symbol: editable ? "pencil" : "arrow.up.left.and.arrow.down.right", help: editable ? "Edit Value…" : "View Value…", size: 22,
                       iconSize: 10) {
                grid.openValueEditor(row: row, column: column)
            }
            .opacity(hovering ? 1 : 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(gridRow.edited.contains(column) && !gridRow.isNew ? Color(nsColor: RelationalGridStyle.editedCellNS) : .clear)
        .background(gridRow.isNew ? Color(nsColor: RelationalGridStyle.newRowNS).opacity(0.08) : gridRow.isDeleted
                    ? Color(nsColor: RelationalGridStyle.deletedRowNS).opacity(0.08) : .clear)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) {
            grid.select(rows: [row], column: column)
            grid.openValueEditor(row: row, column: column)
        }
        .contextMenu {
            Button("Copy Value") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value ?? "NULL", forType: .string)
            }
            Button(editable ? "Edit Value…" : "View Value…") {
                grid.select(rows: [row], column: column)
                grid.openValueEditor(row: row, column: column)
            }
            if grid.isEditable {
                Button("Set NULL") {
                    grid.select(rows: [row], column: column)
                    model.setSelectionToNull()
                }
                .disabled(!editable || !gridColumn.isNullable)
                Button("Set DEFAULT") { grid.setDefault(row: row, column: column) }
                    .disabled(!grid.canSetDefault(row: row, column: column))
            }
            if gridColumn.foreignKey != nil {
                Divider()
                Button("Go to Referenced Row") {
                    grid.select(rows: [row], column: column)
                    model.goToReferencedRow()
                }
                .disabled(value == nil)
            }
        }
    }

    /// A value in full: JSON and XML laid out as the kind lays them out, booleans and binary as the grid shows them
    /// (cut short when it’s long), long text cut at 20,000 characters.
    private func text(_ value: String, type: RelationalColumnType) -> String {
        switch type.category {
        case .json: return grid.values.editingText(value, type: type)
        case .xml: return Self.cut(grid.values.editingText(value, type: type))
        case .boolean, .binary: return grid.values.display(value, type: type, limit: 4000)
        default: return Self.cut(value)
        }
    }

    private static func cut(_ text: String) -> String {
        text.count > 20000 ? String(text.prefix(20000)) + "…" : text
    }
}
