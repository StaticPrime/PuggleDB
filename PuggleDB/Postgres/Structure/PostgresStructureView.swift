import AppKit
import PuggleDBKit
import SwiftUI

/// The Structure tab: where the table is and its commands in the header; its columns, constraints, indexes, triggers
/// and the foreign keys pointing at it, a section at a time, with each section's own commands beside the picker; and
/// its sizes below.
struct PostgresStructureView: View {
    @Bindable var model: PostgresStructureModel

    var body: some View {
        VStack(spacing: 0) {
            PostgresObjectHeader(connection: model.connection, database: model.relation.database, item: (model.symbol, model.relation.qualifiedName),
                                 tool: "Structure") {
                if model.kind?.hasRows ?? true {
                    BarButton(title: "Rows", symbol: "tablecells", help: "Open its rows in a new tab") { model.openRows() }
                }
                BarButton(title: "DDL", symbol: "chevron.left.forwardslash.chevron.right", help: "Show the SQL that creates it") { model.showDDL() }
                BarDivider()
                BarButton(symbol: "arrow.clockwise", help: "Refresh") { model.load() }
            }
            Divider()
            sectionBar
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            content
            Divider()
            footer
        }
        .background(Theme.surface)
        .onAppear { if model.details == nil, !model.isLoading { model.load() } }
    }

    // MARK: Sections and their commands

    private var sectionBar: some View {
        HStack(spacing: 8) {
            Picker("Show", selection: $model.section) {
                ForEach(model.sections) { section in
                    Text(model.count(section).map { "\(section.rawValue) \($0)" } ?? section.rawValue).tag(section)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            Spacer(minLength: 8)
            sectionCommands
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.bar)
    }

    @ViewBuilder private var sectionCommands: some View {
        let cannotChange = !model.canChange || model.details == nil
        switch model.section {
        case .columns where model.isTable:
            BarButton(title: "Add Column", symbol: "plus", help: "Add a column", isDisabled: cannotChange) { model.addColumn() }
            BarButton(symbol: "pencil", help: "Edit the selected column", isDisabled: cannotChange || model.selectedColumn == nil) {
                if let name = model.selectedColumn { model.editColumn(name.text) }
            }
            BarButton(symbol: "trash", help: "Drop the selected column", isDisabled: cannotChange || model.selectedColumn == nil) {
                if let name = model.selectedColumn { model.dropColumn(name.text) }
            }
        case .constraints where model.isTable:
            Menu {
                Button("Foreign Key…") { model.addForeignKey() }
                Button("Check Constraint…") { model.addConstraint(.check) }
                Button("Unique Constraint…") { model.addConstraint(.unique) }
            } label: {
                Label("Add", systemImage: "plus").font(.db(12))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(cannotChange)
            .help("Add a foreign key, a check or a unique constraint")
            BarButton(symbol: "trash", help: "Drop the selected constraint", isDisabled: cannotChange || model.selectedConstraint == nil) {
                if let name = model.selectedConstraint { model.dropConstraint(name.text) }
            }
        case .indexes:
            BarButton(title: "Add Index", symbol: "plus", help: "Add an index", isDisabled: cannotChange) { model.addIndex() }
            BarButton(symbol: "trash", help: "Drop the selected index", isDisabled: cannotChange || selectedIndex?.constraint != nil || selectedIndex == nil) {
                if let name = model.selectedIndex { model.dropIndex(name.text) }
            }
        case .triggers:
            BarButton(symbol: "chevron.left.forwardslash.chevron.right", help: "Show the selected trigger’s SQL", isDisabled: model.selectedTrigger == nil) {
                if let name = model.selectedTrigger?.text { model.showDDL(.trigger(model.relation, name: name), named: name) }
            }
            BarButton(symbol: "trash", help: "Drop the selected trigger", isDisabled: cannotChange || model.selectedTrigger == nil) {
                if let name = model.selectedTrigger { model.dropTrigger(name.text) }
            }
        case .references:
            BarButton(title: "Open Structure", symbol: "list.bullet.rectangle", help: "Open the structure of the table the selected foreign key is in",
                      isDisabled: selectedReference == nil) {
                if let reference = selectedReference { model.openStructure(of: reference.table) }
            }
        default:
            EmptyView()
        }
    }

    private var selectedIndex: PGIndex? { model.details?.indexes.first { $0.id == model.selectedIndex } }

    private var selectedReference: PGConstraintReference? {
        model.details?.referencedBy.first { ReferenceRow(reference: $0).id == model.selectedReference }
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        if let details = model.details {
            switch model.section {
            case .columns: columns(details)
            case .constraints: constraints
            case .indexes: indexes(details)
            case .triggers: triggers(details)
            case .references: references(details)
            case .definition: definition(details)
            }
        } else if let error = model.loadError {
            EmptyStateView(symbol: "exclamationmark.triangle", title: "The structure couldn’t be read.", message: error, buttonTitle: "Try Again") {
                model.load()
            }
        } else {
            VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Reading the structure…").font(.db(12)).foregroundStyle(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func columns(_ details: PGTableDetails) -> some View {
        let foreignKeys = Set(details.constraints.filter { $0.kind == .foreignKey }.flatMap(\.columns))
        return Table(details.columns, selection: $model.selectedColumn) {
            TableColumn("Name") { column in
                HStack(spacing: 6) {
                    Self.columnIcon(column, isForeignKey: foreignKeys.contains(column.name) || column.references != nil)
                    Text(column.name).font(.code(12, column.isPrimaryKey ? .semibold : .medium)).foregroundStyle(Theme.textPrimary)
                }
                .help(column.isPrimaryKey ? "Part of the primary key" : (column.references.map { "References \($0.table.qualifiedName)" } ?? ""))
            }
            .width(min: 120, ideal: 150)
            TableColumn("Type") { column in
                Text(column.type.name).font(.code(11.5)).foregroundStyle(Theme.textSecondary)
            }
            .width(min: 90, ideal: 150)
            TableColumn("Not Null") { column in
                if !column.isNullable { Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.accent) }
            }
            .width(min: 50, ideal: 60, max: 70)
            TableColumn("Default") { column in
                Text(column.defaultExpression ?? "").font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    .help(column.defaultExpression ?? "")
            }
            .width(min: 80, ideal: 150)
            TableColumn("Identity or Generated") { column in
                Text(Self.generation(column)).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1).help(Self.generation(column))
            }
            .width(min: 90, ideal: 130)
            TableColumn("Comment") { column in
                Text(column.comment ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1).help(column.comment ?? "")
            }
            .width(min: 100, ideal: 180)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: ScalarName.self) { names in
            if let name = names.first?.text {
                Button("Edit Column…") { model.editColumn(name) }.disabled(!model.canChange || !model.isTable)
                Button("Add Index on It…") { model.addIndex(on: name) }.disabled(!model.canChange)
                if model.isTable {
                    Button("Add Foreign Key from It…") { model.addForeignKey(on: name) }.disabled(!model.canChange)
                }
                Divider()
                Button("Copy Name") { model.copy(name) }
                Divider()
                Button("Drop Column…") { model.dropColumn(name) }.disabled(!model.canChange || !model.isTable)
            } else if model.isTable {
                Button("Add Column…") { model.addColumn() }.disabled(!model.canChange)
            }
        } primaryAction: { names in
            if let name = names.first?.text, model.canChange, model.isTable { model.editColumn(name) }
        }
    }

    @ViewBuilder private var constraints: some View {
        if model.constraints.isEmpty {
            emptySection("No Constraints", model.isTable ? "Add a foreign key, a check or a unique constraint with Add." : nil)
        } else {
            Table(model.constraints, selection: $model.selectedConstraint) {
                TableColumn("Name") { constraint in
                    HStack(spacing: 6) {
                        Image(systemName: TreeCellView.symbol(constraint.kind))
                            .foregroundStyle(constraint.kind == .primaryKey ? Color(nsColor: Theme.objectIdNS) : Theme.accent)
                            .frame(width: 14)
                        Text(constraint.name).font(.code(12, .medium)).foregroundStyle(Theme.textPrimary)
                    }
                }
                .width(min: 140, ideal: 200)
                TableColumn("Kind") { constraint in
                    Text(Self.kindName(constraint.kind)).foregroundStyle(Theme.textSecondary)
                }
                .width(min: 70, ideal: 100)
                TableColumn("Columns") { constraint in
                    Text(constraint.columns.joined(separator: ", ")).font(.code(11.5)).foregroundStyle(Theme.textSecondary)
                }
                .width(min: 80, ideal: 120)
                TableColumn("Definition") { constraint in
                    Text(constraint.definition).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1).help(constraint.definition)
                }
                .width(min: 160, ideal: 300)
                TableColumn("Notes") { constraint in
                    Text(Self.notes(constraint)).foregroundStyle(Theme.textSecondary)
                }
                .width(min: 60, ideal: 100)
            }
            .font(.db(12))
            .contextMenu(forSelectionType: ScalarName.self) { names in
                if let id = names.first, let constraint = model.constraints.first(where: { $0.id == id }) {
                    let name = constraint.name
                    Button("Show DDL") { model.showDDL(.constraint(model.relation, name: name), named: name) }
                    Button("Copy Definition") { model.copy(constraint.definition) }
                    Button("Copy Name") { model.copy(name) }
                    Divider()
                    Button("Drop Constraint…") { model.dropConstraint(name) }.disabled(!model.canChange || !model.isTable)
                }
            } primaryAction: { names in
                if let name = names.first?.text { model.showDDL(.constraint(model.relation, name: name), named: name) }
            }
        }
    }

    @ViewBuilder private func indexes(_ details: PGTableDetails) -> some View {
        if details.indexes.isEmpty {
            emptySection("No Indexes", "Queries read the whole table to find rows. Add Index makes one.")
        } else {
            Table(details.indexes, selection: $model.selectedIndex) {
                TableColumn("Name") { index in
                    HStack(spacing: 6) {
                        Image(systemName: index.isValid ? "list.number" : "exclamationmark.triangle.fill")
                            .foregroundStyle(index.isValid ? Theme.accent : Theme.danger)
                            .frame(width: 14)
                        Text(index.name).font(.code(12, .medium)).foregroundStyle(Theme.textPrimary)
                    }
                    .help(index.constraint.map { "Made for the constraint “\($0)”" } ?? "")
                }
                .width(min: 140, ideal: 220)
                TableColumn("Method") { index in Text(index.method).foregroundStyle(Theme.textSecondary) }
                    .width(min: 50, ideal: 60, max: 80)
                TableColumn("Unique") { index in
                    if index.isUnique {
                        Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.accent)
                    }
                }
                .width(min: 44, ideal: 52, max: 60)
                TableColumn("Columns") { index in
                    Text(index.keys.joined(separator: ", ")).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                        .help(index.definition)
                }
                .width(min: 90, ideal: 170)
                TableColumn("Size") { index in Text(index.size?.fileSize ?? "—").monospacedDigit().foregroundStyle(Theme.textSecondary) }
                    .width(min: 56, ideal: 70)
                TableColumn("Scans") { index in
                    Text(index.scans.map { $0.formatted() } ?? "—").monospacedDigit().foregroundStyle(Theme.textSecondary)
                        .help("Times the index was used to find rows, since the server’s statistics were last reset")
                }
                .width(min: 50, ideal: 64)
                TableColumn("Valid") { index in
                    if index.isValid {
                        Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.success)
                    } else {
                        Text("Invalid").foregroundStyle(Theme.danger)
                            .help("An unfinished or failed CREATE INDEX CONCURRENTLY: queries don’t use it. Drop it and make it again.")
                    }
                }
                .width(min: 44, ideal: 56, max: 70)
                TableColumn("Condition") { index in
                    Text(index.predicate ?? "").font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1).help(index.predicate ?? "")
                }
                .width(min: 80, ideal: 160)
            }
            .font(.db(12))
            .contextMenu(forSelectionType: ScalarName.self) { names in
                if let id = names.first, let index = details.indexes.first(where: { $0.id == id }) {
                    let name = index.name
                    Button("Show DDL") { model.showDDL(.index(model.relation, name: name), named: name) }
                    Button("Copy Definition") { model.copy(index.definition) }
                    Button("Copy Name") { model.copy(name) }
                    Divider()
                    Button(index.constraint == nil ? "Drop Index…" : "Drop It with Its Constraint") {
                        if let constraint = index.constraint {
                            model.section = .constraints
                            model.selectedConstraint = ScalarName(constraint)
                        } else {
                            model.dropIndex(name)
                        }
                    }
                    .disabled(!model.canChange)
                } else {
                    Button("Add Index…") { model.addIndex() }.disabled(!model.canChange)
                }
            } primaryAction: { names in
                if let name = names.first?.text { model.showDDL(.index(model.relation, name: name), named: name) }
            }
        }
    }

    @ViewBuilder private func triggers(_ details: PGTableDetails) -> some View {
        if details.triggers.isEmpty {
            emptySection("No Triggers", "Nothing runs by itself when its rows change.")
        } else {
            Table(details.triggers, selection: $model.selectedTrigger) {
                TableColumn("Name") { trigger in
                    HStack(spacing: 6) {
                        Image(systemName: trigger.isEnabled ? "bolt" : "bolt.slash")
                            .foregroundStyle(trigger.isEnabled ? Theme.accent : Theme.textTertiary)
                            .frame(width: 14)
                        Text(trigger.name).font(.code(12, .medium)).foregroundStyle(trigger.isEnabled ? Theme.textPrimary : Theme.textSecondary)
                    }
                }
                .width(min: 140, ideal: 200)
                TableColumn("When") { trigger in Text(TreeCellView.timing(trigger)).foregroundStyle(Theme.textSecondary) }
                    .width(min: 80, ideal: 130)
                TableColumn("Function") { trigger in Text(trigger.function + "()").font(.code(11.5)).foregroundStyle(Theme.textSecondary) }
                    .width(min: 100, ideal: 180)
                TableColumn("Enabled") { trigger in
                    if trigger.isEnabled { Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.accent) }
                }
                .width(min: 50, ideal: 60, max: 70)
                TableColumn("Definition") { trigger in
                    Text(trigger.definition).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1).help(trigger.definition)
                }
                .width(min: 160, ideal: 260)
            }
            .font(.db(12))
            .contextMenu(forSelectionType: ScalarName.self) { names in
                if let id = names.first, let trigger = details.triggers.first(where: { $0.id == id }) {
                    let name = trigger.name
                    Button("Show DDL") { model.showDDL(.trigger(model.relation, name: name), named: name) }
                    Button("Copy Definition") { model.copy(trigger.definition) }
                    Button("Copy Name") { model.copy(name) }
                    Divider()
                    Button("Drop Trigger…") { model.dropTrigger(name) }.disabled(!model.canChange)
                }
            } primaryAction: { names in
                if let name = names.first?.text { model.showDDL(.trigger(model.relation, name: name), named: name) }
            }
        }
    }

    @ViewBuilder private func references(_ details: PGTableDetails) -> some View {
        if details.referencedBy.isEmpty {
            emptySection("Nothing Refers to It", "No foreign key in another table points at \(model.relation.name).")
        } else {
            Table(details.referencedBy.map(ReferenceRow.init), selection: $model.selectedReference) {
                TableColumn("Table") { row in
                    HStack(spacing: 6) {
                        Image(systemName: "tablecells").foregroundStyle(Theme.accent).frame(width: 14)
                        Text(row.reference.table.qualifiedName).font(.code(12, .medium)).foregroundStyle(Theme.textPrimary)
                    }
                }
                .width(min: 140, ideal: 220)
                TableColumn("Foreign Key") { row in Text(row.reference.constraint).font(.code(11.5)).foregroundStyle(Theme.textSecondary) }
                    .width(min: 140, ideal: 240)
                TableColumn("Columns") { row in
                    Text(row.reference.columns.joined(separator: ", ") + " → " + row.reference.referencedColumns.joined(separator: ", "))
                        .font(.code(11.5)).foregroundStyle(Theme.textSecondary)
                }
                .width(min: 120, ideal: 240)
            }
            .font(.db(12))
            .contextMenu(forSelectionType: ScalarName.self) { keys in
                if let key = keys.first, let row = details.referencedBy.first(where: { ReferenceRow(reference: $0).id == key }) {
                    Button("Open Structure of \(row.table.name)") { model.openStructure(of: row.table) }
                    Button("Copy Name") { model.copy(row.constraint) }
                }
            } primaryAction: { keys in
                if let key = keys.first, let row = details.referencedBy.first(where: { ReferenceRow(reference: $0).id == key }) { model.openStructure(of: row.table) }
            }
        }
    }

    @ViewBuilder private func definition(_ details: PGTableDetails) -> some View {
        if let text = details.viewDefinition {
            PostgresSQLText(text: text.trimmingCharacters(in: .whitespacesAndNewlines), accessibilityLabel: "The view’s query")
        } else {
            emptySection("No Definition", nil)
        }
    }

    private func emptySection(_ title: String, _ message: String?) -> some View {
        VStack(spacing: 6) {
            Text(title).font(.db(13, .semibold)).foregroundStyle(Theme.textSecondary)
            if let message {
                Text(message).font(.db(12)).foregroundStyle(Theme.textTertiary).multilineTextAlignment(.center).frame(maxWidth: 360)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 12) {
            if model.isLoading { ProgressView().controlSize(.small) }
            Text(summary).font(.db(11.5)).foregroundStyle(Theme.textSecondary)
            Spacer()
            if let details = model.details {
                if let size = details.tableSize { Text("Table \(size.fileSize)").font(.db(11.5)).foregroundStyle(Theme.textSecondary) }
                if let size = details.indexesSize, !details.indexes.isEmpty {
                    Text("Indexes \(size.fileSize)").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(Theme.bar)
    }

    private var summary: String {
        guard let details = model.details else { return model.kind?.displayName ?? "" }
        var parts = [details.relation.kind.displayName, "\(details.columns.count) \(details.columns.count == 1 ? "column" : "columns")"]
        let rows = details.relation.estimatedRows
        if rows >= 0, details.relation.kind == .table || details.relation.kind == .materializedView {
            parts.append("about \(rows.formatted()) \(rows == 1 ? "row" : "rows")")
        }
        if let comment = details.relation.comment, !comment.isEmpty { parts.append(comment) }
        return parts.joined(separator: " · ")
    }

    // MARK: Pieces

    static func columnIcon(_ column: PGColumnInfo, isForeignKey: Bool) -> some View {
        let symbol = column.isPrimaryKey ? "key.fill" : isForeignKey ? "key" : TreeCellView.symbol(column.type.category)
        let tint: Color = column.isPrimaryKey ? Color(nsColor: Theme.objectIdNS) : isForeignKey ? Theme.accent : Theme.textTertiary
        return Image(systemName: symbol).foregroundStyle(tint).frame(width: 14)
    }

    /// "identity, always", "generated: quantity * unit_price".
    static func generation(_ column: PGColumnInfo) -> String {
        if let expression = column.generatedExpression { return "generated: " + expression }
        switch column.identity {
        case .always: return "identity, always"
        case .byDefault: return "identity, by default"
        case .none: return ""
        }
    }

    static func kindName(_ kind: PGConstraint.Kind) -> String {
        switch kind {
        case .primaryKey: "Primary key"
        case .foreignKey: "Foreign key"
        case .unique: "Unique"
        case .check: "Check"
        case .exclusion: "Exclusion"
        case .notNull: "Not null"
        }
    }

    static func notes(_ constraint: PGConstraint) -> String {
        var notes: [String] = []
        if constraint.isDeferrable { notes.append("deferrable") }
        if !constraint.isValidated { notes.append("not valid") }
        if let action = constraint.onDelete, action != .noAction { notes.append("on delete " + action.rawValue.lowercased()) }
        return notes.joined(separator: ", ")
    }

    static func key(_ reference: PGConstraintReference) -> String {
        reference.table.qualifiedName + "/" + reference.constraint
    }

    /// A foreign key pointing here, as a table row.
    struct ReferenceRow: Identifiable {
        let reference: PGConstraintReference
        /// Its table and name, by their scalars: two foreign keys whose names differ only in how an accent is written
        /// are two rows.
        var id: ScalarName { ScalarName(PostgresStructureView.key(reference)) }
    }
}
