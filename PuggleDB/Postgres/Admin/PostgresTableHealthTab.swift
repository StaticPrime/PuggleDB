import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Table Health tab of a database: each table's live and dead rows, when it was last vacuumed and analyzed, how
/// it's read and how big it is; and Vacuum, Analyze and Reindex for the tables selected, each statement run on its own
/// (VACUUM can't run in a transaction), one table at a time, in Operations.
@Observable
final class PostgresTableHealthModel: PostgresAdminModel {
    enum Action: Hashable {
        case vacuum(full: Bool, analyze: Bool, freeze: Bool)
        case analyze
        case reindex(concurrently: Bool)

        /// "Vacuum", "Vacuum Full", "Analyze", "Reindex".
        var title: String {
            switch self {
            case .vacuum(let full, let analyze, let freeze):
                full ? "Vacuum Full" : freeze ? "Vacuum Freeze" : analyze ? "Vacuum and Analyze" : "Vacuum"
            case .analyze: "Analyze"
            case .reindex(let concurrently): concurrently ? "Reindex Concurrently" : "Reindex"
            }
        }

        var symbol: String {
            switch self {
            case .vacuum: "wind"
            case .analyze: "chart.bar.xaxis"
            case .reindex: "list.number"
            }
        }

        func sql(_ table: PGRelationRef) -> String {
            switch self {
            case .vacuum(let full, let analyze, let freeze): PGMaintenance.vacuumSQL(table, full: full, analyze: analyze, freeze: freeze)
            case .analyze: PGMaintenance.analyzeSQL(table)
            case .reindex(let concurrently): PGMaintenance.reindexSQL(.relation(table), concurrently: concurrently)
            }
        }

        /// Why it's worth a second thought, for those that lock the table.
        var warning: String? {
            switch self {
            case .vacuum(true, _, _):
                "Vacuum Full writes each table out again, giving its unused space back to the system. It locks the table against every read and write while it runs, and needs room for a copy of it."
            case .reindex(false):
                "Reindex rebuilds each table’s indexes. Writes to the table wait while it runs, and queries can’t use the index being rebuilt. Reindex Concurrently avoids that, more slowly."
            default:
                nil
            }
        }
    }

    static let tablesUnit = OperationUnit(singular: "table", plural: "tables")

    let database: String
    let connection: PostgresOpenConnection
    let session: any PostgresSession
    private(set) var tables: [PGTableStatistics] = []
    /// The schema shown; empty for every one.
    var schema: String {
        get { chosenSchema.text }
        set { chosenSchema = ScalarName(newValue) }
    }
    /// `schema` by its name's scalars: of two schemas whose names differ only in how an accent is written, choosing the
    /// other from the picker is a change, which shows its tables.
    var chosenSchema = ScalarName("")
    var search = ""
    var onlyNeedingCare = false
    var selection: Set<PGRelationRef> = []
    var sortOrder: [KeyPathComparator<PGTableStatistics>] = [KeyPathComparator(\.deadRows, order: .reverse)]
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    var notice: (text: String, isError: Bool)?
    @ObservationIgnored weak var hostWindow: NSWindow?

    init(database: String, connection: PostgresOpenConnection, session: any PostgresSession) {
        self.database = database
        self.connection = connection
        self.session = session
    }

    var isReadOnly: Bool { connection.isReadOnly }

    /// The schemas of the tables, each once, by its name's scalars.
    var schemas: [String] {
        tables.map(\.table.schema).uniqueByScalars().sorted { $0 < $1 || ($0 == $1 && $0.utf8.lexicographicallyPrecedes($1.utf8)) }
    }

    var shownTables: [PGTableStatistics] {
        let text = search.trimmingCharacters(in: .whitespaces)
        return tables.filter { table in
            if !schema.isEmpty, !ScalarName.same(table.table.schema, schema) { return false }
            if onlyNeedingCare, table.care == nil { return false }
            return text.isEmpty || table.table.name.localizedCaseInsensitiveContains(text)
        }
        .sorted(using: sortOrder)
    }

    var selectedTables: [PGRelationRef] {
        tables.map(\.table).filter(selection.contains)
    }

    var needingCareCount: Int { tables.filter { $0.care != nil }.count }

    func load() {
        isLoading = true
        let session = session
        let database = database
        Task {
            defer {
                isLoading = false
                hasLoaded = true
            }
            do {
                tables = try await PGMonitoring.tableStatistics(in: database, session: session)
                selection = selection.intersection(Set(tables.map(\.table)))
            } catch {
                notice = (PostgresAdmin.message(error), true)
            }
        }
    }

    /// Runs an action on each of the tables, one at a time, in Operations, after asking when it locks them.
    func run(_ action: Action, on refs: [PGRelationRef]) {
        guard !refs.isEmpty, !isReadOnly, let app = connection.workspace?.app else { return }
        Task {
            if let warning = action.warning {
                let what = refs.count == 1 ? "“\(refs[0].name)”" : "\(refs.count) tables"
                guard await PostgresAdmin.ask("\(action.title) \(what)?", warning, action: action.title, over: hostWindow) else { return }
            }
            start(action, on: refs, app: app)
        }
    }

    private func start(_ action: Action, on refs: [PGRelationRef], app: AppModel) {
        let session = session
        let database = database
        let statements = refs.map { (name: $0.qualifiedName, sql: action.sql($0)) }
        let title = refs.count == 1 ? "\(action.title) \(refs[0].name)" : "\(action.title) \(refs.count) tables"
        app.operations.start(title, detail: "in \(database)", symbol: action.symbol, connections: [connection.id], unit: Self.tablesUnit) { stop, progress in
            var report = TransferReport()
            let clock = ContinuousClock()
            let start = clock.now
            for (index, statement) in statements.enumerated() {
                if stop.isStopped {
                    report.wasStopped = true
                    break
                }
                progress(TransferProgress(documents: index, expectedDocuments: statements.count, item: statement.name))
                do {
                    _ = try await session.execute(statement.sql, in: database)
                    report.documents += 1
                } catch let error as PGError {
                    report.failed += 1
                    report.record(TransferIssue(location: statement.name, message: error.errorDescription ?? error.message))
                }
            }
            report.duration = start.duration(to: clock.now)
            return report
        } finished: { [weak self] _ in
            self?.load()
        }
        notice = ("\(title) runs in the background: its progress shows in Operations.", false)
    }

    func close() {}
}

extension PGTableStatistics {
    /// Dead rows as a share of all of them (0…1).
    var deadShare: Double {
        let all = liveRows + deadRows
        return all > 0 ? Double(deadRows) / Double(all) : 0
    }

    /// The latest vacuum, by hand or by autovacuum.
    var lastVacuumed: Date { [lastVacuum, lastAutovacuum].compactMap { $0 }.max() ?? .distantPast }
    var lastAnalyzed: Date { [lastAnalyze, lastAutoanalyze].compactMap { $0 }.max() ?? .distantPast }

    /// What it needs, if anything: a vacuum for a tenth or more of its rows dead, an analyze when it has never had one.
    var care: String? {
        if deadRows >= 50, deadShare >= 0.1 { return "A tenth or more of its rows are dead: a vacuum would make their space reusable." }
        if lastAnalyzed == .distantPast, liveRows > 0 { return "It has never been analyzed: the planner is guessing what’s in it." }
        return nil
    }

    var tableName: String { table.qualifiedName }
}

// MARK: The tab

struct PostgresTableHealthView: View {
    @Bindable var model: PostgresTableHealthModel

    var body: some View {
        VStack(spacing: 0) {
            PostgresToolHeader(connection: model.connection, database: model.database, tool: "Table Health") {
                Menu {
                    actionButton(.vacuum(full: false, analyze: false, freeze: false))
                    actionButton(.vacuum(full: false, analyze: true, freeze: false))
                    actionButton(.vacuum(full: false, analyze: true, freeze: true))
                    Divider()
                    actionButton(.vacuum(full: true, analyze: true, freeze: false), ellipsis: true)
                } label: {
                    Label("Vacuum", systemImage: "wind")
                } primaryAction: {
                    model.run(.vacuum(full: false, analyze: false, freeze: false), on: model.selectedTables)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(model.selectedTables.isEmpty || model.isReadOnly)
                .help("Make the selected tables’ dead rows’ space reusable")
                BarButton(title: "Analyze", symbol: "chart.bar.xaxis", help: "Gather fresh statistics on the selected tables for the planner",
                          isDisabled: model.selectedTables.isEmpty || model.isReadOnly) {
                    model.run(.analyze, on: model.selectedTables)
                }
                Menu {
                    actionButton(.reindex(concurrently: true))
                    actionButton(.reindex(concurrently: false), ellipsis: true)
                } label: {
                    Label("Reindex", systemImage: "list.number")
                } primaryAction: {
                    model.run(.reindex(concurrently: true), on: model.selectedTables)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(model.selectedTables.isEmpty || model.isReadOnly)
                .help("Rebuild the selected tables’ indexes")
                BarDivider()
                BarButton(symbol: "arrow.clockwise", help: "Read the statistics again") { model.load() }
            }
            Divider()
            PostgresToolFilterBar {
                Picker("Schema", selection: $model.chosenSchema) {
                    Text("Every schema").tag(ScalarName(""))
                    ForEach(model.schemas, id: \.scalarName) { schema in Text(schema).tag(schema.scalarName) }
                }
                .fixedSize()
                Toggle("Needing care", isOn: $model.onlyNeedingCare).help("Only tables with many dead rows, or never analyzed")
                Spacer()
                PostgresSearchField(text: $model.search, placeholder: "Search tables")
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            table
            Divider()
            PostgresStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text("\(model.tables.count) \(model.tables.count == 1 ? "table" : "tables") in \(model.database)")
                if model.needingCareCount > 0 {
                    Button {
                        model.onlyNeedingCare = true
                    } label: {
                        Label("\(model.needingCareCount) needing care", systemImage: "exclamationmark.triangle.fill")
                    }
                    .buttonStyle(.link)
                    .foregroundStyle(Theme.warning)
                }
                Spacer()
                Text("Statistics count since they were last reset; row counts are estimates.").foregroundStyle(Theme.textTertiary)
            }
        }
        .background(Theme.surface)
        .onAppear { if !model.hasLoaded && !model.isLoading { model.load() } }
    }

    private func actionButton(_ action: PostgresTableHealthModel.Action, ellipsis: Bool = false) -> some View {
        Button(action.title + (ellipsis ? "…" : "")) { model.run(action, on: model.selectedTables) }
    }

    private var table: some View {
        Table(model.shownTables, selection: $model.selection, sortOrder: $model.sortOrder) {
            TableColumn("Table", value: \.tableName) { table in
                HStack(spacing: 6) {
                    Image(systemName: table.care == nil ? "tablecells" : "exclamationmark.triangle.fill")
                        .foregroundStyle(table.care == nil ? Theme.accent : Theme.warning)
                        .frame(width: 16)
                    Text(table.table.name).font(.db(12.5, .medium)).lineLimit(1)
                    if model.schema.isEmpty, table.table.schema != "public" {
                        Text(table.table.schema).font(.db(11)).foregroundStyle(Theme.textTertiary)
                    }
                }
                .help(table.care ?? table.table.qualifiedName)
            }
            .width(min: 110, ideal: 150)
            TableColumn("Rows", value: \.liveRows) { table in
                Text(table.liveRows.formatted()).monospacedDigit()
            }
            .width(min: 50, ideal: 60)
            TableColumn("Dead Rows", value: \.deadShare) { table in
                HStack(spacing: 6) {
                    Text(table.deadRows.formatted()).monospacedDigit()
                        .foregroundStyle(table.deadShare >= 0.1 && table.deadRows >= 50 ? Theme.warning : Theme.textPrimary)
                    if table.deadRows > 0 {
                        DeadShareBar(share: table.deadShare)
                        Text(table.deadShare.formatted(.percent.precision(.fractionLength(0...1))))
                            .font(.db(10.5)).foregroundStyle(Theme.textTertiary).monospacedDigit()
                    }
                }
            }
            .width(min: 100, ideal: 140)
            TableColumn("Last Vacuum", value: \.lastVacuumed) { table in
                MaintenanceDate(manual: table.lastVacuum, automatic: table.lastAutovacuum)
            }
            .width(min: 80, ideal: 95)
            TableColumn("Last Analyze", value: \.lastAnalyzed) { table in
                MaintenanceDate(manual: table.lastAnalyze, automatic: table.lastAutoanalyze)
            }
            .width(min: 80, ideal: 95)
            TableColumn("Size", value: \.totalSize) { table in
                Text(table.totalSize.fileSize).monospacedDigit().foregroundStyle(Theme.textSecondary)
                    .help("The table with its indexes and TOAST data")
            }
            .width(min: 50, ideal: 65)
            TableColumn("Table Scans", value: \.sequentialScans) { table in
                Text(table.sequentialScans.formatted()).monospacedDigit().foregroundStyle(Theme.textSecondary)
                    .help("Sequential scans: times it was read from start to end. Many on a large table can mean a missing index.")
            }
            .width(min: 60, ideal: 80)
            TableColumn("Index Scans", value: \.indexScans) { table in
                Text(table.indexScans.formatted()).monospacedDigit().foregroundStyle(Theme.textSecondary)
            }
            .width(min: 50, ideal: 75)
            TableColumn("Changed Rows") { table in
                Text("+\(table.rowsInserted.formatted())  ~\(table.rowsUpdated.formatted())  −\(table.rowsDeleted.formatted())")
                    .monospacedDigit().foregroundStyle(Theme.textTertiary).lineLimit(1)
                    .help("Rows inserted, updated and deleted")
            }
            .width(min: 80, ideal: 120)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: PGRelationRef.self) { refs in
            let chosen = model.tables.map(\.table).filter(refs.contains)
            if !chosen.isEmpty {
                ForEach([PostgresTableHealthModel.Action.vacuum(full: false, analyze: false, freeze: false), .vacuum(full: false, analyze: true, freeze: false),
                         .analyze, .reindex(concurrently: true)], id: \.self) { action in
                    Button(action.title) { model.run(action, on: chosen) }.disabled(model.isReadOnly)
                }
                Divider()
                Button("Vacuum Full…") { model.run(.vacuum(full: true, analyze: true, freeze: false), on: chosen) }.disabled(model.isReadOnly)
                Button("Reindex…") { model.run(.reindex(concurrently: false), on: chosen) }.disabled(model.isReadOnly)
                if chosen.count == 1, let ref = chosen.first, let workspace = model.connection.workspace {
                    Divider()
                    Button("Open Rows") { workspace.openTable(ref, in: model.connection, reuse: true) }
                }
            }
        }
        .overlay {
            if model.shownTables.isEmpty && model.hasLoaded && model.notice?.isError != true {
                EmptyStateView(symbol: "stethoscope", title: model.tables.isEmpty ? "No Tables" : "No Matches",
                               message: model.tables.isEmpty ? "\(model.database) has no tables of its own." : "No table matches the search and filters.")
            }
        }
    }
}

/// A thin bar showing a share, red past a fifth.
private struct DeadShareBar: View {
    let share: Double

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(Theme.divider)
            Capsule().fill(share >= 0.2 ? Theme.danger : share >= 0.1 ? Theme.warning : Theme.accent)
                .frame(width: max(2, 40 * min(share, 1)))
        }
        .frame(width: 40, height: 5)
    }
}

/// When maintenance last ran, saying whether autovacuum did it.
private struct MaintenanceDate: View {
    let manual: Date?
    let automatic: Date?

    var body: some View {
        let latest = [manual, automatic].compactMap { $0 }.max()
        if let latest {
            HStack(spacing: 4) {
                Text(PostgresAdmin.when(latest)).foregroundStyle(Theme.textSecondary)
                if latest == automatic, manual.map({ $0 < latest }) ?? true {
                    Text("auto").font(.db(10)).foregroundStyle(Theme.textTertiary)
                }
            }
            .help(latest.formatted(date: .complete, time: .standard))
        } else {
            Text("Never").foregroundStyle(Theme.textTertiary)
        }
    }
}
