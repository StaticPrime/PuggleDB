import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Table Health tab of one database: its tables' sizes and free space (with Analyze…, Optimize…, Check… and
/// Checksum… for the selected ones), indexes nothing has used since the server started and indexes another one
/// already covers (with Drop Index…, shown first), tables without a primary key (which row-based replication and
/// PuggleDB's table editing need), and how far each auto-increment column has gone toward its type's largest value.
/// Fresh Statistics reads sizes on a connection of its own with `information_schema_stats_expiry = 0`, so they're
/// current rather than cached.
@Observable
final class MySQLTableHealthModel: MySQLServerTool, RelationalDatabaseTabModel {
    enum Pane: String, CaseIterable, Identifiable {
        case sizes = "Sizes"
        case indexes = "Indexes"
        case keys = "Without a Primary Key"
        case autoIncrement = "Auto-Increment"
        var id: Self { self }
    }

    let connection: RelationalOpenConnection
    let database: String
    @ObservationIgnored weak var hostWindow: NSWindow?
    var pane: Pane = .sizes { didSet { if pane != oldValue, !loaded.contains(pane) { refresh() } } }
    var fresh = false { didSet { if fresh != oldValue { refresh() } } }
    private(set) var sizes: [MySQLTableSize] = []
    private(set) var unused: [MySQLUnusedIndex] = []
    private(set) var redundant: [MySQLRedundantIndex] = []
    private(set) var indexProblem: String?
    private(set) var withoutKey: [MySQLTableWithoutPrimaryKey] = []
    private(set) var autoIncrement: [MySQLAutoIncrementUsage] = []
    /// The panes read so far.
    private(set) var loaded: Set<Pane> = []
    let reading = MySQLServerReading()
    var notice: (text: String, isError: Bool)?
    var selectedTables: Set<MySQLTableSize.ID> = []
    var selectedIndex: String?
    /// Each list's columns it's sorted by, from clicks on their headers; empty for the server's order.
    var sizesSortOrder: [KeyPathComparator<MySQLTableSize>] = []
    var keysSortOrder: [KeyPathComparator<MySQLTableWithoutPrimaryKey>] = []
    var autoIncrementSortOrder: [KeyPathComparator<MySQLAutoIncrementUsage>] = []

    var shownSizes: [MySQLTableSize] { sizesSortOrder.isEmpty ? sizes : sizes.sorted(using: sizesSortOrder) }
    var shownWithoutKey: [MySQLTableWithoutPrimaryKey] { keysSortOrder.isEmpty ? withoutKey : withoutKey.sorted(using: keysSortOrder) }
    var shownAutoIncrement: [MySQLAutoIncrementUsage] {
        autoIncrementSortOrder.isEmpty ? autoIncrement : autoIncrement.sorted(using: autoIncrementSortOrder)
    }

    init(connection: RelationalOpenConnection, database: String, pane: Pane = .sizes) {
        self.connection = connection
        self.database = database
        self.pane = pane
    }

    var tabTitle: String { MySQLToolKind.tableHealth.title }
    var tabSymbol: String { MySQLToolKind.tableHealth.symbol }
    var tabIdentity: String? { MySQLToolKind.tableHealth.identity(database: database) }

    func makeView(app: AppModel) -> AnyView { AnyView(MySQLTableHealthView(model: self)) }

    func close() {}

    func refresh() {
        Task { await load() }
    }

    var isLoading: Bool { reading.isReading }
    var problem: String? { reading.problem }

    /// The pane in front waits for an answer: it's being read, or hasn't been read yet and nothing went wrong.
    var isPending: Bool { isLoading || (!loaded.contains(pane) && problem == nil) }

    /// What a pane shows, as read.
    private enum Contents {
        case sizes([MySQLTableSize])
        /// The problem is why they couldn't be read (the sys schema is missing, say).
        case indexes(unused: [MySQLUnusedIndex], redundant: [MySQLRedundantIndex], problem: String?)
        case keys([MySQLTableWithoutPrimaryKey])
        case autoIncrement([MySQLAutoIncrementUsage])
    }

    private func contents(of pane: Pane, session: any MySQLSession) async throws -> Contents {
        switch pane {
        case .sizes:
            return .sizes(try await MySQLSchemaHealth.tableSizes(in: database, fresh: fresh, session: session))
        case .indexes:
            do {
                let unused = try await MySQLSchemaHealth.unusedIndexes(in: database, session: session)
                return .indexes(unused: unused, redundant: try await MySQLSchemaHealth.redundantIndexes(in: database, session: session), problem: nil)
            } catch let error as DatabaseError where !error.isConnectionFailure {
                // MariaDB starts with its Performance Schema off: the indexes another one covers don't need it.
                if session.server.isMariaDB, let redundant = try? await MySQLSchemaHealth.redundantIndexes(in: database, session: session) {
                    return .indexes(unused: [], redundant: redundant, problem: MySQLServerText.message(error))
                }
                return .indexes(unused: [], redundant: [], problem: MySQLServerText.message(error))
            }
        case .keys:
            return .keys(try await MySQLSchemaHealth.tablesWithoutPrimaryKey(in: database, session: session))
        case .autoIncrement:
            return .autoIncrement(try await MySQLSchemaHealth.autoIncrementUsage(in: database, fresh: fresh, session: session)
                .sorted { $0.usedPercent > $1.usedPercent })
        }
    }

    /// Reads what the pane in front shows.
    func load() async {
        let pane = pane
        guard let read = await reading.read(on: connection, { try await contents(of: pane, session: $0) }) else { return }
        switch read {
        case .sizes(let sizes): self.sizes = sizes
        case .indexes(let unused, let redundant, let problem):
            self.unused = unused
            self.redundant = redundant
            indexProblem = problem
        case .keys(let tables): withoutKey = tables
        case .autoIncrement(let usage): autoIncrement = usage
        }
        loaded.insert(pane)
    }

    /// The tables selected in Sizes, for maintenance.
    var tablesForMaintenance: [RelationalObjectRef] {
        sizes.filter { selectedTables.contains($0.id) }.map { RelationalObjectRef(database: $0.database, schema: "", name: $0.table) }
    }

    /// Analyze…, Optimize…, Check… or Checksum… on the selected tables.
    func maintain(_ operation: MySQLMaintenanceState.Operation) {
        let tables = tablesForMaintenance
        guard !tables.isEmpty else { return }
        let state = MySQLMaintenanceState(connection: connection, tables: tables, operation: operation)
        state.onDone = { [weak self] in if operation == .optimize || operation == .analyze { self?.refresh() } }
        state.present(over: hostWindow)
    }

    /// The index selected in Indexes, as (table, index, why).
    var selectedIndexItem: (table: String, index: String, reason: String)? {
        guard let id = selectedIndex else { return nil }
        if let index = unused.first(where: { "unused/" + $0.id == id }) {
            return (index.table, index.index, "Nothing has used it since the server started.")
        }
        if let index = redundant.first(where: { "redundant/" + $0.id == id }) {
            return (index.table, index.index, "\(index.dominantIndex) (\(index.dominantColumns)) already covers what it does.")
        }
        return nil
    }

    /// Why the selected index can't be dropped from here; nil when it can.
    var dropRefusal: String? {
        guard selectedIndexItem != nil else { return "Select an index." }
        return editRefusal(.maintenance)
    }

    /// Drop Index…: the selected index, after showing ALTER TABLE … DROP INDEX.
    func dropSelectedIndex() {
        guard let item = selectedIndexItem, let server, dropRefusal == nil else { return }
        let review = MySQLServerChangeReview(
            title: "Drop the index \(item.index) on \(item.table)?",
            message: item.reason + " Dropping it saves space and makes writes cheaper; queries that used it would need another.",
            actionTitle: "Drop Index", isDestructive: true, risk: .delete, connection: connection, area: .maintenance,
            change: MySQLSchemaHealth.dropIndex(item.index, table: item.table, database: database, server: server))
        review.onDone = { [weak self] _ in
            guard let self else { return }
            notice = ("The index \(item.index) on \(item.table) was dropped.", false)
            selectedIndex = nil
            windowController?.explorer.noteCatalogChange(on: connection, database: database)
            refresh()
        }
        review.present(over: hostWindow)
    }
}

// MARK: The view

/// The Table Health tab: its panes, chosen in the header.
struct MySQLTableHealthView: View {
    @Bindable var model: MySQLTableHealthModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: MySQLServerConnectionDisplay(model.connection), database: model.database, tool: "Table Health") {
                MySQLServerPanePicker(label: "Table Health pane", selection: $model.pane)
            }
            Divider()
            RelationalToolFilterBar {
                if model.pane == .sizes || model.pane == .autoIncrement {
                    Toggle("Fresh statistics", isOn: $model.fresh).help("Read the sizes as they are now, rather than the server’s cached statistics")
                }
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Read it again") { model.refresh() }
                if model.pane == .sizes {
                    BarDivider()
                    let none = model.tablesForMaintenance.isEmpty
                    let changeRefusal = none ? "Select tables." : model.isReadOnly ? "The connection is read-only." : model.access.refusal(.maintenance)
                    BarButton(title: "Analyze…", symbol: "chart.bar.doc.horizontal", help: changeRefusal ?? "Read the selected tables’ key distribution again",
                              isDisabled: changeRefusal != nil) { model.maintain(.analyze) }
                    BarButton(title: "Optimize…", symbol: "arrow.down.right.and.arrow.up.left", help: changeRefusal ?? "Rebuild the selected tables to reclaim free space",
                              isDisabled: changeRefusal != nil) { model.maintain(.optimize) }
                    BarButton(title: "Check…", symbol: "checkmark.shield", help: none ? "Select tables." : "Look for errors in the selected tables",
                              isDisabled: none) { model.maintain(.check) }
                    BarButton(title: "Checksum…", symbol: "number", help: none ? "Select tables." : "Compute the selected tables’ checksums",
                              isDisabled: none) { model.maintain(.checksum) }
                }
                if model.pane == .indexes {
                    BarDivider()
                    BarButton(title: "Drop Index…", symbol: "trash", help: model.dropRefusal ?? "Drop the selected index",
                              isDisabled: model.dropRefusal != nil) { model.dropSelectedIndex() }
                }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if let problem = model.problem {
                MySQLServerRetryBar(text: problem) { model.refresh() }
                Divider()
            }
            Group {
                switch model.pane {
                case .sizes: sizes
                case .indexes: indexes
                case .keys: keys
                case .autoIncrement: autoIncrement
                }
            }
            .frame(maxHeight: .infinity)
            Divider()
            RelationalStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text(summary)
                Spacer()
            }
        }
        .background(Theme.surface)
        .task { if !model.loaded.contains(model.pane) { await model.load() } }
    }

    private var summary: String {
        switch model.pane {
        case .sizes:
            let total = model.sizes.reduce(Int64(0)) { $0 + $1.totalBytes }
            let free = model.sizes.reduce(Int64(0)) { $0 + $1.freeBytes }
            return "\(MySQLServerText.plural(model.sizes.count, "table")), \(MySQLServerText.bytes(total)) with indexes, \(MySQLServerText.bytes(free)) free"
        case .indexes: return "\(MySQLServerText.plural(model.unused.count, "unused index", "unused indexes")), \(model.redundant.count.formatted()) covered by another"
        case .keys: return MySQLServerText.plural(model.withoutKey.count, "table") + " without a primary key"
        case .autoIncrement: return MySQLServerText.plural(model.autoIncrement.count, "auto-increment column")
        }
    }

    private func overlay(isEmpty: Bool, symbol: String, title: String, message: String) -> some View {
        MySQLServerLoadOverlay(isLoading: model.isPending, isEmpty: isEmpty, problem: model.problem, emptySymbol: symbol,
                               emptyTitle: title, emptyMessage: message)
    }

    private var sizes: some View {
        Table(model.shownSizes, selection: $model.selectedTables, sortOrder: $model.sizesSortOrder) {
            TableColumn("Table", value: \.table) { size in Text(size.table).lineLimit(1) }
                .width(min: 60, ideal: 72)
            TableColumn("Engine", value: \.engineText) { size in Text(size.engine ?? "").foregroundStyle(size.engine == "InnoDB" ? Theme.textSecondary : Theme.warning) }
                .width(min: 38, ideal: 44, max: 85)
            TableColumn("Rows", value: \.rowEstimate) { size in Text(size.estimatedRows.map { "~" + $0.formatted() } ?? "").monospacedDigit() }
                .width(min: 38, ideal: 44, max: 95)
            TableColumn("Data", value: \.dataBytes) { size in Text(MySQLServerText.bytes(size.dataBytes)).monospacedDigit() }
                .width(min: 38, ideal: 44, max: 90)
            TableColumn("Indexes", value: \.indexBytes) { size in Text(MySQLServerText.bytes(size.indexBytes)).monospacedDigit() }
                .width(min: 40, ideal: 46, max: 90)
            TableColumn("Free", value: \.freeBytes) { size in
                Text("\(MySQLServerText.bytes(size.freeBytes)) (\(MySQLServerText.percent(size.freePercent)))").monospacedDigit()
                    .foregroundStyle(size.freePercent >= 20 && size.freeBytes > 10_485_760 ? Theme.warning : Theme.textSecondary)
                    .help(size.freePercent >= 20 ? "Optimize reclaims this space" : "")
            }
            .width(min: 48, ideal: 56, max: 130)
            TableColumn("Row Format", value: \.rowFormatText) { size in Text(size.rowFormat ?? "").foregroundStyle(Theme.textSecondary) }
                .width(min: 36, ideal: 42, max: 95)
            TableColumn("Next ID", value: \.nextID) { size in Text(size.autoIncrement.map { $0.formatted() } ?? "").monospacedDigit().foregroundStyle(Theme.textSecondary) }
                .width(min: 34, ideal: 40, max: 95)
            TableColumn("Changed", value: \.changed) { size in Text(MySQLServerText.when(size.updated)).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 36, ideal: 42, max: 140)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: MySQLTableSize.ID.self) { ids in
            if !ids.isEmpty {
                Button("Analyze…") { model.selectedTables = ids; model.maintain(.analyze) }.disabled(model.isReadOnly)
                Button("Optimize…") { model.selectedTables = ids; model.maintain(.optimize) }.disabled(model.isReadOnly)
                Button("Check…") { model.selectedTables = ids; model.maintain(.check) }
                Button("Checksum…") { model.selectedTables = ids; model.maintain(.checksum) }
            }
        }
        .overlay { overlay(isEmpty: model.sizes.isEmpty, symbol: "tablecells", title: "No Tables", message: "\(model.database) has no tables.") }
    }

    private var indexes: some View {
        VStack(spacing: 0) {
            if let problem = model.indexProblem {
                MySQLServerReadOnlyBar(text: problem, symbol: "info.circle")
                Divider()
            }
            List(selection: $model.selectedIndex) {
                Section("Not used since the server started") {
                    if model.unused.isEmpty {
                        Text(model.loaded.contains(.indexes) ? "None." : model.isPending ? "Asking the server…" : "Not read.").foregroundStyle(Theme.textTertiary)
                    }
                    ForEach(model.unused) { index in
                        HStack(spacing: 8) {
                            Text(index.table).font(.code(12))
                            Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(Theme.textTertiary)
                            Text(index.index).font(.code(12, .semibold))
                            if index.isUnique { RelationalBadge(text: "Unique", color: Theme.accentText).help("It also keeps the values unique") }
                        }
                        .tag("unused/" + index.id)
                    }
                }
                Section("Covered by another index") {
                    if model.redundant.isEmpty {
                        Text(model.loaded.contains(.indexes) ? "None." : model.isPending ? "Asking the server…" : "Not read.").foregroundStyle(Theme.textTertiary)
                    }
                    ForEach(model.redundant) { index in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                Text(index.table).font(.code(12))
                                Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(Theme.textTertiary)
                                Text("\(index.index) (\(index.columns))").font(.code(12, .semibold))
                            }
                            Text("\(index.dominantIndex) (\(index.dominantColumns)) covers it\(index.hasPrefixParts ? "; it uses column prefixes, so check before dropping" : "")")
                                .font(.db(11)).foregroundStyle(Theme.textSecondary)
                        }
                        .tag("redundant/" + index.id)
                    }
                }
            }
            .listStyle(.inset)
            .font(.db(12))
        }
    }

    private var keys: some View {
        Table(model.shownWithoutKey, sortOrder: $model.keysSortOrder) {
            TableColumn("Table", value: \.table) { table in Text(table.table).lineLimit(1) }
                .width(min: 90, ideal: 130)
            TableColumn("Engine", value: \.engineText) { table in Text(table.engine ?? "").foregroundStyle(Theme.textSecondary) }
                .width(min: 50, ideal: 60, max: 100)
            TableColumn("Rows", value: \.rowEstimate) { table in Text(table.estimatedRows.map { "~" + $0.formatted() } ?? "").monospacedDigit() }
                .width(min: 50, ideal: 60, max: 110)
            TableColumn("Unique Key", value: \.uniqueKeyFirst) { table in
                Text(table.hasUniqueNotNullKey ? "A unique key on columns that can’t be empty stands in for one" : "None: InnoDB adds a hidden row ID")
                    .foregroundStyle(table.hasUniqueNotNullKey ? Theme.textSecondary : Theme.warning).lineLimit(1)
            }
            .width(min: 140, ideal: 200)
        }
        .font(.db(12))
        .overlay { overlay(isEmpty: model.withoutKey.isEmpty, symbol: "key", title: "Every Table Has a Primary Key", message: "Nothing to fix here.") }
    }

    private var autoIncrement: some View {
        Table(model.shownAutoIncrement, sortOrder: $model.autoIncrementSortOrder) {
            TableColumn("Table", value: \.table) { usage in Text(usage.table).lineLimit(1) }
                .width(min: 70, ideal: 92)
            TableColumn("Column", value: \.column) { usage in Text(usage.column).font(.code(11.5)).lineLimit(1) }
                .width(min: 50, ideal: 66, max: 190)
            TableColumn("Type", value: \.typeText) { usage in
                Text(usage.dataType + (usage.isUnsigned ? " unsigned" : "")).font(.code(11)).foregroundStyle(Theme.textSecondary)
            }
            .width(min: 50, ideal: 66, max: 140)
            TableColumn("Used", value: \.usedPercent) { usage in
                HStack(spacing: 6) {
                    ProgressView(value: min(usage.usedPercent, 100), total: 100)
                        .tint(usage.usedPercent >= 80 ? Theme.danger : usage.usedPercent >= 50 ? Theme.warning : Theme.accent)
                        .frame(width: 70)
                    Text(MySQLServerText.percent(usage.usedPercent)).monospacedDigit()
                        .foregroundStyle(usage.usedPercent >= 80 ? Theme.danger : usage.usedPercent >= 50 ? Theme.warning : Theme.textPrimary)
                }
                .accessibilityElement(children: .combine)
            }
            .width(min: 100, ideal: 118, max: 140)
            TableColumn("Next Value", value: \.nextValue) { usage in Text(usage.nextValue.formatted()).monospacedDigit() }
                .width(min: 50, ideal: 64, max: 150)
            TableColumn("Left", value: \.remaining) { usage in Text(usage.remaining.formatted()).monospacedDigit().foregroundStyle(Theme.textSecondary) }
                .width(min: 50, ideal: 70, max: 190)
        }
        .font(.db(12))
        .overlay {
            overlay(isEmpty: model.autoIncrement.isEmpty, symbol: "number", title: "No Auto-Increment Columns", message: "\(model.database) has no auto-increment columns.")
        }
    }
}

/// What Table Health's columns sort by where a table may have no value.
extension MySQLTableSize {
    var engineText: String { engine ?? "" }
    var rowEstimate: Int64 { estimatedRows ?? 0 }
    var rowFormatText: String { rowFormat ?? "" }
    var nextID: UInt64 { autoIncrement ?? 0 }
    var changed: Date { updated ?? .distantPast }
}

extension MySQLTableWithoutPrimaryKey {
    var engineText: String { engine ?? "" }
    var rowEstimate: Int64 { estimatedRows ?? 0 }
    var uniqueKeyFirst: Int { hasUniqueNotNullKey ? 0 : 1 }
}

extension MySQLAutoIncrementUsage {
    var typeText: String { dataType + (isUnsigned ? " unsigned" : "") }
}
