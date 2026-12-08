import AppKit
import PuggleDBKit
import SwiftUI

/// The structure tab: where the object is and its commands in the header; its sections (Columns, Keys, Indexes,
/// Constraints, Triggers, Storage, Options, and a view’s Definition), a section at a time with each section’s commands
/// beside the picker; the edits not applied yet, in a bar of their own; and what it is below.
struct RelationalStructureView: View {
    @Bindable var model: RelationalStructureModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), database: model.object.database,
                                 item: (model.symbol, model.object.displayName), tool: "Structure") {
                if model.kind.hasRows {
                    BarButton(title: "Rows", symbol: "tablecells", help: "Open its rows in a new tab") { model.openRows() }
                }
                BarButton(title: "DDL", symbol: "chevron.left.forwardslash.chevron.right", help: "Show the SQL that creates it") { model.showDDL() }
                if !model.isView {
                    BarButton(symbol: "point.3.connected.trianglepath.dotted", help: "Show the diagram of its \(model.object.schema.isEmpty ? "database" : "schema")") { model.showDiagram() }
                }
                BarDivider()
                BarButton(symbol: "arrow.clockwise", help: "Read it again") { model.load() }
            }
            Divider()
            sectionBar
            Divider()
            if !model.edits.isEmpty {
                RelationalPendingEditsBar(model: model)
                Divider()
            }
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

    /// The sections and the chosen one's commands; in a narrow tab the sections lose their counts, then become a menu, so
    /// the commands stay whole.
    private var sectionBar: some View {
        ViewThatFits(in: .horizontal) {
            sectionBar(sectionPicker(counts: true).pickerStyle(.segmented))
            sectionBar(sectionPicker(counts: false).pickerStyle(.segmented))
            sectionBar(sectionPicker(counts: true).pickerStyle(.menu))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.bar)
    }

    private func sectionBar(_ picker: some View) -> some View {
        HStack(spacing: 8) {
            picker.fixedSize()
            Spacer(minLength: 8)
            sectionCommands
        }
    }

    private func sectionPicker(counts: Bool) -> some View {
        Picker("Show", selection: $model.section) {
            ForEach(model.sections) { section in
                Text((counts ? count(section) : nil).map { "\(section.rawValue) \($0)" } ?? section.rawValue).tag(section)
            }
        }
        .labelsHidden()
        .accessibilityLabel("Section")
    }

    private func count(_ section: RelationalStructureModel.Section) -> Int? {
        guard let preview = model.preview, let details = model.details else { return nil }
        return switch section {
        case .columns: preview.columns.filter { $0.change != .dropped }.count
        case .keys: preview.keys.filter { $0.change != .dropped }.count
        case .indexes: preview.indexes.filter { $0.change != .dropped }.count
        case .constraints: preview.constraints.filter { $0.change != .dropped }.count
        case .triggers: details.triggers.count
        case .storage, .options, .definition: nil
        }
    }

    @ViewBuilder private var sectionCommands: some View {
        let cannotChange = !model.canChange || model.details == nil
        switch model.section {
        case .columns where model.isTable:
            BarButton(title: "Add Column", symbol: "plus", help: "Add a column", isDisabled: cannotChange) { model.showColumnForm(nil) }
            BarButton(symbol: "pencil", help: "Change the selected column", isDisabled: cannotChange || selectedColumn == nil
                || selectedColumn?.change == .dropped) {
                if let row = selectedColumn { model.showColumnForm(row) }
            }
            BarButton(symbol: "trash", help: "Drop the selected column", isDisabled: cannotChange || selectedColumn == nil || selectedColumn?.change == .dropped) {
                if let row = selectedColumn { model.dropColumn(row.id) }
            }
            BarDivider()
            // In MySQL windows it doesn't look like the Refresh over it.
            BarButton(symbol: model.connection.kind.windowKind == .mySQL ? "arrow.up.arrow.down" : "arrow.triangle.2.circlepath",
                      help: "Rebuild Table…: put the columns in a new order, which rebuilds the table", isDisabled: cannotChange) { model.showRebuildSheet() }
        case .keys where model.isTable:
            Menu {
                Button("Primary Key…") { model.showKeyForm(.primaryKey) }
                    .disabled(model.preview?.keys.contains { $0.kind == .primaryKey && $0.change != .dropped } ?? true)
                Button("Unique Key…") { model.showKeyForm(.unique) }
                Button("Foreign Key…") { model.showForeignKeyForm() }
            } label: {
                Label("Add", systemImage: "plus").font(.db(12))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(cannotChange)
            .help("Add a primary key, a unique key or a foreign key")
            BarButton(symbol: "trash", help: "Drop the selected key", isDisabled: cannotChange || selectedKey == nil || selectedKey?.change == .dropped) {
                if let row = selectedKey { model.dropConstraint(row.name) }
            }
        case .indexes:
            if model.showsStatistics {
                BarButton(title: "New Statistics", symbol: "plus", help: "Make statistics on columns", isDisabled: !model.canRunChanges || model.details == nil) {
                    model.showStatisticsForm()
                }
                BarButton(symbol: "arrow.clockwise.circle", help: "Update the selected statistics", isDisabled: !model.canRunChanges || model.selectedStatistic == nil) {
                    model.showUpdateStatistics(model.selectedStatistic)
                }
                BarButton(symbol: "info.circle", help: "Show the selected statistics’ properties", isDisabled: model.selectedStatistic == nil) {
                    if let name = model.selectedStatistic { model.showStatisticsProperties(name) }
                }
                BarButton(symbol: "trash", help: "Drop the selected statistics", isDisabled: !model.canRunChanges || selectedStatistic?.origin != .user) {
                    if let name = model.selectedStatistic { model.dropStatistics(name) }
                }
            } else {
                BarButton(title: "Add Index", symbol: "plus", help: "Add an index", isDisabled: cannotChange) { model.showIndexForm() }
                BarButton(symbol: "info.circle", help: "Show the selected index’s properties", isDisabled: selectedIndex?.index == nil
                    || selectedIndex?.change == .added) {
                    if let name = model.selectedIndex { model.showIndexProperties(name) }
                }
                BarButton(symbol: "trash", help: "Drop the selected index", isDisabled: cannotChange || selectedIndex == nil || selectedIndex?.change == .dropped
                    || isConstraintIndex(selectedIndex)) {
                    if let name = model.selectedIndex { model.dropIndex(name) }
                }
            }
        case .constraints where model.isTable:
            BarButton(title: "Add Check", symbol: "plus", help: "Add a check constraint", isDisabled: cannotChange) { model.showCheckForm() }
            BarButton(symbol: "trash", help: "Drop the selected constraint", isDisabled: cannotChange || selectedConstraint == nil
                || selectedConstraint?.change == .dropped || selectedConstraint?.kind == .default) {
                if let row = selectedConstraint { model.dropConstraint(row.name) }
            }
        case .triggers:
            BarButton(title: "New Trigger", symbol: "plus",
                      help: model.makesTriggersInSheet ? "Make a trigger for it" : "Start a trigger for it in a console, from a template",
                      isDisabled: model.makesTriggersInSheet ? !model.canRunChanges
                          : model.connection.session == nil || model.structureKind?.template("trigger", schema: model.object.schema, table: model.object) == nil) {
                model.newTrigger()
            }
            if let name = model.selectedTrigger, model.editsTrigger(name) {
                BarButton(symbol: "pencil", help: "Edit the selected trigger", isDisabled: !model.canRunChanges) { model.editTrigger(name) }
            }
            if model.togglesTriggers {
                BarButton(symbol: "power", help: selectedTrigger?.isEnabled == false ? "Enable the selected trigger" : "Disable the selected trigger",
                          isDisabled: !model.canRunChanges || selectedTrigger == nil
                              || model.structureKind?.triggerStatements(model.object.name, of: model.object, enable: true) == nil) {
                    if let name = model.selectedTrigger { model.toggleTrigger(name) }
                }
            }
            BarButton(symbol: "chevron.left.forwardslash.chevron.right", help: "Show the selected trigger’s SQL", isDisabled: model.selectedTrigger == nil) {
                if let name = model.selectedTrigger { model.showDDL(.trigger(model.object, name)) }
            }
            BarButton(symbol: "trash", help: "Drop the selected trigger", isDisabled: !model.canRunChanges || model.selectedTrigger == nil) {
                if let name = model.selectedTrigger { model.dropTrigger(name) }
            }
        case .options where model.isTable:
            BarButton(title: "Edit Description…", symbol: "text.bubble", help: "Describe the table", isDisabled: cannotChange) { model.editTableDescription() }
        default:
            EmptyView()
        }
    }

    private var selectedColumn: RelationalStructureColumnRow? { model.preview?.columns.first { $0.id == model.selectedColumn } }
    private var selectedKey: RelationalStructurePartRow? { model.preview?.keys.first { $0.id == model.selectedKey } }
    private var selectedIndex: RelationalStructurePartRow? { model.preview?.indexes.first { $0.id == model.selectedIndex } }
    private var selectedConstraint: RelationalStructurePartRow? { model.preview?.constraints.first { $0.id == model.selectedConstraint } }
    private var selectedTrigger: RelationalTrigger? { model.details?.triggers.first { $0.name == model.selectedTrigger } }
    private var selectedStatistic: RelationalStatisticInfo? { model.statistics?.first { $0.name == model.selectedStatistic } }

    /// Whether an index is a key’s, made and dropped with it (dropped in the Keys section).
    private func isConstraintIndex(_ row: RelationalStructurePartRow?) -> Bool {
        guard let row, let index = row.index else { return false }
        return index.constraint != nil || index.isPrimary || (model.preview?.keys.contains { $0.name == row.name } ?? false)
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        if let details = model.details, let preview = model.preview {
            switch model.section {
            case .columns: columns(preview)
            case .keys: keys(preview, details)
            case .indexes: model.showsStatistics ? AnyView(statistics) : AnyView(indexes(preview))
            case .constraints: constraints(preview)
            case .triggers: triggers(details)
            case .storage: storage
            case .options: options(preview)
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

    /// Whether the kind numbers rows with AUTO_INCREMENT columns rather than identities (MySQL): its words show for such a
    /// column, and a generated column shows its declared type.
    private var usesAutoIncrementWords: Bool {
        guard let capabilities = model.connection.dialect?.capabilities else { return false }
        return capabilities.contains(.autoIncrementColumns) && !capabilities.contains(.identityColumns)
    }

    /// The kind's word for such a column: AUTO_INCREMENT, SQLite's AUTOINCREMENT.
    private var autoIncrementWord: String {
        model.connection.kind.windowKind == .sqlite ? "AUTOINCREMENT" : "AUTO_INCREMENT"
    }

    private func columns(_ preview: RelationalStructurePreview) -> some View {
        Table(preview.columns, selection: $model.selectedColumn) {
            TableColumn("Name") { row in
                HStack(spacing: 6) {
                    if row.change == .none { columnIcon(row) } else { RelationalStructureChangeMark(change: row.change).frame(width: 14) }
                    RelationalStructureName(text: row.name, change: row.change, isStrong: row.isPrimaryKey)
                }
                .help(row.isPrimaryKey ? "Part of the primary key" : (row.original?.references.map { "References \($0.table.displayName)" } ?? ""))
            }
            .width(min: 120, ideal: 160)
            TableColumn("Type") { row in
                Text(row.draft.computedExpression.map { _ in usesAutoIncrementWords ? row.draft.type : "computed" } ?? row.draft.type).font(.code(11.5))
                    .foregroundStyle(Theme.textSecondary)
            }
            .width(min: 90, ideal: 140)
            TableColumn("Allows NULL") { row in RelationalStructureCheck(isOn: row.draft.isNullable) }
                .width(min: 60, ideal: 76, max: 90)
            TableColumn("Default") { row in
                Text(row.draft.defaultExpression ?? "").font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    .help(row.draft.defaultConstraintName.map { "Kept as the default constraint “\($0)”" } ?? "")
            }
            .width(min: 70, ideal: 130)
            TableColumn(usesAutoIncrementWords ? "Generated" : "Identity or Computed") { row in
                let text = row.draft.computedExpression ?? (usesAutoIncrementWords && row.draft.identity != nil ? autoIncrementWord : row.generation)
                Text(text).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    .help(text)
            }
            .width(min: 90, ideal: 150)
            TableColumn("Collation") { row in
                Text(row.draft.collation ?? "").font(.code(11)).foregroundStyle(Theme.textTertiary).lineLimit(1)
            }
            .width(min: 60, ideal: 110)
            TableColumn("Description") { row in
                Text(row.draft.comment ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1).help(row.draft.comment ?? "")
            }
            .width(min: 90, ideal: 180)
        }
        .font(.db(12))
        .accessibilityLabel("Columns")
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first, let row = preview.columns.first(where: { $0.id == id }) {
                if row.change == .dropped {
                    Button("Keep Column") { model.restoreColumn(row.id) }.disabled(!model.canChange)
                } else {
                    Button("Change Column…") { model.showColumnForm(row) }.disabled(!model.canChange)
                    if model.isTable, row.original != nil {
                        Button("Add Index on It…") { model.showIndexForm(column: row.name) }.disabled(!model.canChange)
                        Button("Add Foreign Key from It…") { model.showForeignKeyForm(column: row.name) }.disabled(!model.canChange)
                    }
                    Divider()
                    Button("Copy Name") { model.copy(row.name) }
                    Divider()
                    Button("Drop Column") { model.dropColumn(row.id) }.disabled(!model.canChange)
                }
            } else if model.isTable {
                Button("Add Column…") { model.showColumnForm(nil) }.disabled(!model.canChange)
            }
        } primaryAction: { ids in
            if let id = ids.first, let row = preview.columns.first(where: { $0.id == id }), model.canChange, row.change != .dropped {
                model.showColumnForm(row)
            }
        }
    }

    private func columnIcon(_ row: RelationalStructureColumnRow) -> some View {
        let symbol = row.isPrimaryKey ? "key.fill" : row.isForeignKey ? "key" : "line.3.horizontal"
        let tint: Color = row.isPrimaryKey ? Color(nsColor: Theme.objectIdNS) : row.isForeignKey ? Theme.accent : Theme.textTertiary
        return Image(systemName: symbol).foregroundStyle(tint).frame(width: 14)
    }

    private func keys(_ preview: RelationalStructurePreview, _ details: RelationalTableDetails) -> some View {
        VStack(spacing: 0) {
            if preview.keys.isEmpty {
                RelationalStructureEmpty(title: "No Keys", message: model.isTable ? "Add a primary key, a unique key or a foreign key with Add." : nil)
            } else {
                Table(preview.keys, selection: $model.selectedKey) {
                    TableColumn("Name") { row in
                        HStack(spacing: 6) {
                            if row.change == .none {
                                Image(systemName: row.kind == .primaryKey ? "key.fill" : row.kind == .foreignKey ? "arrow.up.forward.square" : "key")
                                    .foregroundStyle(row.kind == .primaryKey ? Color(nsColor: Theme.objectIdNS) : Theme.accent).frame(width: 14)
                            } else {
                                RelationalStructureChangeMark(change: row.change).frame(width: 14)
                            }
                            RelationalStructureName(text: row.name.isEmpty ? "(named by the server)" : row.name, change: row.change)
                        }
                    }
                    .width(min: 140, ideal: 200)
                    TableColumn("Kind") { row in Text(Self.kindName(row.kind)).foregroundStyle(Theme.textSecondary) }
                        .width(min: 70, ideal: 90)
                    TableColumn("Columns") { row in
                        Text(row.columns.joined(separator: ", ")).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    }
                    .width(min: 80, ideal: 140)
                    TableColumn("Points To") { row in
                        Text(row.kind == .foreignKey ? row.detail : "").font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1).help(row.detail)
                    }
                    .width(min: 120, ideal: 240)
                    TableColumn("State") { row in Text(Self.state(row.constraint)).foregroundStyle(Theme.textSecondary) }
                        .width(min: 60, ideal: 110)
                }
                .font(.db(12))
                .accessibilityLabel("Keys")
                .contextMenu(forSelectionType: String.self) { names in
                    if let name = names.first, let row = preview.keys.first(where: { $0.name == name }) {
                        if row.change == .dropped {
                            Button("Keep Key") { model.restorePart(name) }.disabled(!model.canChange)
                        } else {
                            if row.change == .none { Button("Show DDL") { model.showDDL(model.constraintTarget(name)) } }
                            if let target = row.constraint?.foreignKey {
                                Button("Open Structure of \(target.table.name)") { model.openStructure(of: target.table) }
                            }
                            Button("Copy Name") { model.copy(name) }
                            Divider()
                            Button("Drop Key") { model.dropConstraint(name) }.disabled(!model.canChange)
                        }
                    }
                } primaryAction: { names in
                    if let name = names.first, let row = preview.keys.first(where: { $0.name == name }), row.change == .none {
                        model.showDDL(model.constraintTarget(name))
                    }
                }
            }
            if !details.referencedBy.isEmpty {
                Divider()
                HStack {
                    Text("Referenced By").font(.db(12, .semibold)).foregroundStyle(Theme.textSecondary)
                    Text("Foreign keys in other tables that point here").font(.db(11.5)).foregroundStyle(Theme.textTertiary)
                    Spacer()
                    BarButton(title: "Open Structure", symbol: "list.bullet.rectangle", help: "Open the structure of the table the selected foreign key is in",
                              isDisabled: model.selectedReference == nil) {
                        if let reference = details.referencedBy.first(where: { RelationalStructureModel.referenceID($0) == model.selectedReference }) {
                            model.openStructure(of: reference.table)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Theme.bar)
                Divider()
                Table(details.referencedBy.map(ReferenceRow.init), selection: $model.selectedReference) {
                    TableColumn("Table") { row in
                        HStack(spacing: 6) {
                            Image(systemName: "tablecells").foregroundStyle(Theme.accent).frame(width: 14)
                            RelationalStructureName(text: row.reference.table.displayName)
                        }
                    }
                    .width(min: 140, ideal: 200)
                    TableColumn("Foreign Key") { row in Text(row.reference.constraint).font(.code(11.5)).foregroundStyle(Theme.textSecondary) }
                        .width(min: 140, ideal: 220)
                    TableColumn("Columns") { row in
                        Text(row.reference.columns.joined(separator: ", ") + " → " + row.reference.referencedColumns.joined(separator: ", "))
                            .font(.code(11.5)).foregroundStyle(Theme.textSecondary)
                    }
                    .width(min: 120, ideal: 240)
                }
                .font(.db(12))
                .frame(minHeight: 90, idealHeight: 130)
                .accessibilityLabel("Foreign keys in other tables that point here")
                .contextMenu(forSelectionType: String.self) { ids in
                    if let id = ids.first, let reference = details.referencedBy.first(where: { RelationalStructureModel.referenceID($0) == id }) {
                        Button("Open Structure of \(reference.table.name)") { model.openStructure(of: reference.table) }
                        Button("Copy Name") { model.copy(reference.constraint) }
                    }
                } primaryAction: { ids in
                    if let id = ids.first, let reference = details.referencedBy.first(where: { RelationalStructureModel.referenceID($0) == id }) {
                        model.openStructure(of: reference.table)
                    }
                }
            }
        }
    }

    @ViewBuilder private func indexes(_ preview: RelationalStructurePreview) -> some View {
        VStack(spacing: 0) {
            if model.structureKind?.hasStatistics == true { listPicker }
            if preview.indexes.isEmpty {
                RelationalStructureEmpty(title: "No Indexes", message: "Queries read the whole table to find rows. Add Index makes one.")
            } else {
                Table(preview.indexes, selection: $model.selectedIndex) {
                    TableColumn("Name") { row in
                        HStack(spacing: 6) {
                            if row.change == .none {
                                Image(systemName: row.index?.isValid == false ? "exclamationmark.triangle.fill" : "list.number")
                                    .foregroundStyle(row.index?.isValid == false ? Theme.warning : Theme.accent).frame(width: 14)
                            } else {
                                RelationalStructureChangeMark(change: row.change).frame(width: 14)
                            }
                            RelationalStructureName(text: row.name, change: row.change)
                        }
                        .help(row.index?.constraint.map { "Made for the key “\($0)”" } ?? "")
                    }
                    .width(min: 140, ideal: 210)
                    TableColumn("Kind") { row in
                        Text(Self.indexKind(row.index)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    }
                    .width(min: 80, ideal: 130)
                    TableColumn("Unique") { row in RelationalStructureCheck(isOn: row.index?.isUnique ?? false) }
                        .width(min: 44, ideal: 52, max: 60)
                    TableColumn("Keys and Included Columns") { row in
                        Text(row.detail).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1).help(row.detail)
                    }
                    .width(min: 120, ideal: 240)
                    TableColumn("Size") { row in Text(row.index?.size?.fileSize ?? "—").monospacedDigit().foregroundStyle(Theme.textSecondary) }
                        .width(min: 56, ideal: 70)
                    TableColumn("Reads") { row in
                        Text(row.index?.scans.map { $0.formatted() } ?? "—").monospacedDigit().foregroundStyle(Theme.textSecondary)
                            .help("Times the index was read to find rows, since the server’s statistics were last reset")
                    }
                    .width(min: 50, ideal: 64)
                    TableColumn("State") { row in
                        Text(row.index?.isValid == false ? "Disabled" : "").foregroundStyle(Theme.warning)
                    }
                    .width(min: 56, ideal: 70)
                }
                .font(.db(12))
                .accessibilityLabel("Indexes")
                .contextMenu(forSelectionType: String.self) { names in
                    if let name = names.first, let row = preview.indexes.first(where: { $0.name == name }) {
                        if row.change == .dropped {
                            Button("Keep Index") { model.restorePart(name) }.disabled(!model.canChange)
                        } else if row.change == .added {
                            Button("Drop Index") { model.dropIndex(name) }
                        } else {
                            Button("Properties…") { model.showIndexProperties(name) }
                            Button("Show DDL") { model.showDDL(.index(model.object, name)) }
                            Button("Copy Name") { model.copy(name) }
                            Divider()
                            Button("Drop Index") { model.dropIndex(name) }.disabled(!model.canChange || isConstraintIndex(row))
                        }
                    } else {
                        Button("Add Index…") { model.showIndexForm() }.disabled(!model.canChange)
                    }
                } primaryAction: { names in
                    if let name = names.first, let row = preview.indexes.first(where: { $0.name == name }), row.change == .none {
                        model.showIndexProperties(name)
                    }
                }
            }
        }
    }

    /// Indexes or statistics, in the Indexes section.
    private var listPicker: some View {
        HStack {
            SegmentedPicker("List", selection: $model.showsStatistics, options: [
                (value: false, label: "Indexes"),
                (value: true, label: "Statistics"),
            ])
            .labelsHidden()
            .layoutPriority(1)
            .controlSize(.small)
            .accessibilityLabel("Indexes or statistics")
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    @ViewBuilder private var statistics: some View {
        VStack(spacing: 0) {
            listPicker
            if let statistics = model.statistics {
                if statistics.isEmpty {
                    RelationalStructureEmpty(title: "No Statistics", message: "The server makes statistics as queries need them; New Statistics makes your own.")
                } else {
                    Table(statistics, selection: $model.selectedStatistic) {
                        TableColumn("Name") { statistic in
                            HStack(spacing: 6) {
                                Image(systemName: "chart.bar").foregroundStyle(Theme.accent).frame(width: 14)
                                RelationalStructureName(text: statistic.name)
                            }
                        }
                        .width(min: 140, ideal: 220)
                        TableColumn("Made By") { statistic in Text(statistic.origin.rawValue).foregroundStyle(Theme.textSecondary) }
                            .width(min: 60, ideal: 80)
                        TableColumn("Columns") { statistic in
                            Text(statistic.columns.joined(separator: ", ")).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                        }
                        .width(min: 90, ideal: 150)
                        TableColumn("Updated") { statistic in
                            Text(statistic.lastUpdated ?? "Never").foregroundStyle(Theme.textSecondary).lineLimit(1)
                        }
                        .width(min: 90, ideal: 150)
                        TableColumn("Rows Read") { statistic in Text(statistic.sampledText ?? "—").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                            .width(min: 90, ideal: 150)
                        TableColumn("Changes Since") { statistic in
                            Text(statistic.modifications.map { $0.formatted() } ?? "—").monospacedDigit().foregroundStyle(Theme.textSecondary)
                                .help("Changes to the leading column since the statistics were last updated")
                        }
                        .width(min: 60, ideal: 90)
                    }
                    .font(.db(12))
                    .accessibilityLabel("Statistics")
                    .contextMenu(forSelectionType: String.self) { names in
                        if let name = names.first, let statistic = statistics.first(where: { $0.name == name }) {
                            Button("Properties…") { model.showStatisticsProperties(name) }
                            Button("Update Statistics…") { model.showUpdateStatistics(name) }.disabled(!model.canRunChanges)
                            Button("Copy Name") { model.copy(name) }
                            if statistic.origin == .user {
                                Divider()
                                Button("Drop Statistics") { model.dropStatistics(name) }.disabled(!model.canRunChanges)
                            }
                        } else {
                            Button("New Statistics…") { model.showStatisticsForm() }.disabled(!model.canRunChanges)
                            Button("Update All Statistics…") { model.showUpdateStatistics(nil) }.disabled(!model.canRunChanges)
                        }
                    } primaryAction: { names in
                        if let name = names.first { model.showStatisticsProperties(name) }
                    }
                }
            } else if let error = model.statisticsError {
                RelationalStructureEmpty(title: "The statistics couldn’t be read.", message: error)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder private func constraints(_ preview: RelationalStructurePreview) -> some View {
        if preview.constraints.isEmpty {
            RelationalStructureEmpty(title: "No Constraints", message: model.isTable ? "Add a check constraint with Add Check; defaults are set on columns." : nil)
        } else {
            Table(preview.constraints, selection: $model.selectedConstraint) {
                TableColumn("Name") { row in
                    HStack(spacing: 6) {
                        if row.change == .none {
                            Image(systemName: row.kind == .default ? "equal.square" : "checkmark.shield").foregroundStyle(Theme.accent).frame(width: 14)
                        } else {
                            RelationalStructureChangeMark(change: row.change).frame(width: 14)
                        }
                        RelationalStructureName(text: row.name.isEmpty ? "(named by the server)" : row.name, change: row.change)
                    }
                }
                .width(min: 140, ideal: 220)
                TableColumn("Kind") { row in Text(Self.kindName(row.kind)).foregroundStyle(Theme.textSecondary) }
                    .width(min: 60, ideal: 80)
                TableColumn("Columns") { row in
                    Text(row.columns.joined(separator: ", ")).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
                .width(min: 70, ideal: 110)
                TableColumn("Definition") { row in
                    Text(row.detail).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1).help(row.detail)
                }
                .width(min: 160, ideal: 300)
                TableColumn("State") { row in Text(Self.state(row.constraint)).foregroundStyle(Theme.textSecondary) }
                    .width(min: 60, ideal: 110)
            }
            .font(.db(12))
            .accessibilityLabel("Constraints")
            .contextMenu(forSelectionType: String.self) { names in
                if let name = names.first, let row = preview.constraints.first(where: { $0.name == name }) {
                    if row.change == .dropped {
                        Button("Keep Constraint") { model.restorePart(name) }.disabled(!model.canChange)
                    } else {
                        if row.change == .none { Button("Show DDL") { model.showDDL(model.constraintTarget(name)) } }
                        Button("Copy Definition") { model.copy(row.detail) }
                        Button("Copy Name") { model.copy(name) }
                        if row.kind != .default {
                            Divider()
                            Button("Drop Constraint") { model.dropConstraint(name) }.disabled(!model.canChange)
                        }
                    }
                }
            } primaryAction: { names in
                if let name = names.first, let row = preview.constraints.first(where: { $0.name == name }), row.change == .none {
                    model.showDDL(model.constraintTarget(name))
                }
            }
        }
    }

    @ViewBuilder private func triggers(_ details: RelationalTableDetails) -> some View {
        if details.triggers.isEmpty {
            RelationalStructureEmpty(title: "No Triggers", message: "Nothing runs by itself when its rows change.")
        } else {
            Table(details.triggers, selection: $model.selectedTrigger) {
                TableColumn("Name") { trigger in
                    HStack(spacing: 6) {
                        Image(systemName: trigger.isEnabled ? "bolt" : "bolt.slash").foregroundStyle(trigger.isEnabled ? Theme.accent : Theme.textTertiary)
                            .frame(width: 14)
                        Text(trigger.name).font(.code(12, .medium)).foregroundStyle(trigger.isEnabled ? Theme.textPrimary : Theme.textSecondary)
                    }
                }
                .width(min: 140, ideal: 200)
                TableColumn("When") { trigger in
                    Text(([trigger.timing] + [trigger.events.joined(separator: ", ")]).filter { !$0.isEmpty }.joined(separator: " "))
                        .foregroundStyle(Theme.textSecondary)
                }
                .width(min: 90, ideal: 160)
                TableColumn("Enabled") { trigger in RelationalStructureCheck(isOn: trigger.isEnabled) }
                    .width(min: 50, ideal: 60, max: 70)
                TableColumn("Definition") { trigger in
                    Text(trigger.definition.replacingOccurrences(of: "\n", with: " ")).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                        .help(trigger.definition)
                }
                .width(min: 160, ideal: 320)
            }
            .font(.db(12))
            .accessibilityLabel("Triggers")
            .contextMenu(forSelectionType: String.self) { names in
                if let name = names.first, let trigger = details.triggers.first(where: { $0.name == name }) {
                    if model.editsTrigger(name) {
                        Button("Edit Trigger…") { model.editTrigger(name) }.disabled(!model.canRunChanges)
                    }
                    Button("Show DDL") { model.showDDL(.trigger(model.object, name)) }
                    if model.togglesTriggers {
                        Button(trigger.isEnabled ? "Disable Trigger" : "Enable Trigger") { model.toggleTrigger(name) }.disabled(!model.canRunChanges)
                    }
                    Button("Copy Name") { model.copy(name) }
                    Divider()
                    Button("Drop Trigger") { model.dropTrigger(name) }.disabled(!model.canRunChanges)
                }
            } primaryAction: { names in
                if let name = names.first { model.showDDL(.trigger(model.object, name)) }
            }
        }
    }

    @ViewBuilder private var storage: some View {
        if let settings = model.settings {
            ScrollView {
                RelationalStructureFactsList(facts: settings.storage, settings: settings.settings.filter { $0.place == .storage }, canChange: model.canRunChanges) {
                    model.change($0, to: $1)
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if let error = model.settingsError {
            RelationalStructureEmpty(title: "Its storage couldn’t be read.", message: error)
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private func options(_ preview: RelationalStructurePreview) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Description").font(.db(12, .semibold)).foregroundStyle(Theme.textSecondary)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if preview.commentChanged { RelationalStructureChangeMark(change: .altered) }
                        Text(preview.comment.flatMap { $0.isEmpty ? nil : $0 } ?? "None").font(.db(12))
                            .foregroundStyle(preview.comment == nil ? Theme.textTertiary : Theme.textPrimary).textSelection(.enabled)
                    }
                    .padding(.leading, 2)
                }
                if let settings = model.settings {
                    RelationalStructureFactsList(facts: settings.options, settings: settings.settings.filter { $0.place == .options }, canChange: model.canRunChanges) {
                        model.change($0, to: $1)
                    }
                } else if let error = model.settingsError {
                    Label(error, systemImage: "exclamationmark.triangle").font(.db(12)).foregroundStyle(Theme.warning)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func definition(_ details: RelationalTableDetails) -> some View {
        if let text = details.viewDefinition, let dialect = model.connection.dialect {
            RelationalSQLText(text: text.trimmingCharacters(in: .whitespacesAndNewlines), syntax: dialect, accessibilityLabel: "The view’s query")
        } else {
            RelationalStructureEmpty(title: "No Definition", message: "Its query can’t be read (it may be encrypted).")
        }
    }

    // MARK: Footer

    private var footer: some View {
        RelationalStatusBar {
            if model.isLoading { ProgressView().controlSize(.small) }
            Text(summary).lineLimit(1)
            Spacer()
            if let details = model.details {
                if let size = details.tableSize { Text("Table \(size.fileSize)") }
                if let size = details.indexesSize, !details.indexes.isEmpty { Text("Indexes \(size.fileSize)") }
            }
        }
    }

    private var summary: String {
        guard let details = model.details else { return model.kind.displayName }
        var parts = [RelationalDiagramData.badges(of: details.object.traits).first.map { "\($0) \(details.object.kind.displayName.lowercased())" }
                     ?? details.object.kind.displayName,
                     "\(details.columns.count) \(details.columns.count == 1 ? "column" : "columns")"]
        let rows = details.object.estimatedRows
        if rows >= 0, !model.isView { parts.append("about \(rows.formatted()) \(rows == 1 ? "row" : "rows")") }
        if let comment = details.object.comment, !comment.isEmpty { parts.append(comment) }
        return parts.joined(separator: " · ")
    }

    // MARK: Words

    static func kindName(_ kind: RelationalConstraint.Kind?) -> String {
        switch kind {
        case .primaryKey?: "Primary key"
        case .foreignKey?: "Foreign key"
        case .unique?: "Unique"
        case .check?: "Check"
        case .exclusion?: "Exclusion"
        case .notNull?: "Not null"
        case .default?: "Default"
        case nil: "Index"
        }
    }

    /// A constraint’s state when it isn’t checked or trusted: “disabled”, “not trusted”.
    static func state(_ constraint: RelationalConstraint?) -> String {
        guard let constraint else { return "" }
        if !constraint.isEnabled { return "Disabled" }
        if !constraint.isTrusted { return "Not trusted" }
        return ""
    }

    static func indexKind(_ index: RelationalIndex?) -> String {
        guard let index else { return "" }
        let method = index.method.isEmpty ? (index.isClustered ? "clustered" : "nonclustered") : index.method
        return method.prefix(1).uppercased() + method.dropFirst()
    }

    /// A foreign key pointing here, as a table row.
    struct ReferenceRow: Identifiable {
        let reference: RelationalConstraintReference
        var id: String { RelationalStructureModel.referenceID(reference) }
    }
}
