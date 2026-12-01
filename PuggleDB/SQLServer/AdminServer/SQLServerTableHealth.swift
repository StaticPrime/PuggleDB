import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Table Health tab of a database: each index's fragmentation with what it needs under editable thresholds (and
/// why), statistics and how stale they are, indexes nothing reads, the indexes the query optimizer wished it had, and
/// integrity checks. Rebuild Indexes…, Update Statistics… and Check Integrity… show their T-SQL first; Save as Task…
/// keeps the database's maintenance as a task for the Tasks window.
@Observable
final class SQLServerTableHealthModel: SQLServerAdminTool {
    enum Pane: String, CaseIterable, Identifiable {
        case fragmentation = "Fragmentation"
        case statistics = "Statistics"
        case unused = "Unused Indexes"
        case missing = "Missing Indexes"
        case integrity = "Integrity"
        var id: Self { self }
    }

    let connection: RelationalOpenConnection
    let database: String
    @ObservationIgnored weak var hostWindow: NSWindow?
    private(set) var pane: Pane = .fragmentation
    var scanMode: SQLServerScanMode = .limited
    var thresholds = SQLServerIndexThresholds()
    var onlyNeedingWork = true
    var onlyUnused = true
    private(set) var fragmentation: [SQLServerIndexFragmentation] = []
    private(set) var statistics: [SQLServerStatisticsHealth] = []
    private(set) var usage: SQLServerIndexUsageReport?
    private(set) var missing: [SQLServerMissingIndex] = []
    private(set) var lastGoodCheck: Date??
    private(set) var checkEntries: [SQLServerLogEntry] = []
    private(set) var loaded: Set<Pane> = []
    private(set) var loading: Set<Pane> = []
    private(set) var problems: [Pane: String] = [:]
    var notice: (text: String, isError: Bool)?
    var search = ""
    var selectedIndexes: Set<String> = []
    var selectedStatistics: Set<String> = []
    var selectedUsage: Set<String> = []
    var selectedMissing: Set<String> = []

    init(connection: RelationalOpenConnection, database: String) {
        self.connection = connection
        self.database = database
    }

    static func identity(_ database: String) -> String { "sqlserver.health:" + database }

    var tabTitle: String { "Table Health" }
    var tabSymbol: String { "stethoscope" }
    var tabIdentity: String? { Self.identity(database) }

    func makeView(app: AppModel) -> AnyView { AnyView(SQLServerTableHealthView(model: self)) }

    func refresh() { load(pane) }

    func close() {}

    func show(_ pane: Pane) {
        self.pane = pane
        if !loaded.contains(pane) { load(pane) }
    }

    func load(_ pane: Pane) {
        guard let session else {
            problems[pane] = sqlServerNotConnected
            return
        }
        loading.insert(pane)
        let database = database
        let mode = scanMode
        let thresholds = thresholds
        Task {
            defer { loading.remove(pane) }
            do {
                switch pane {
                case .fragmentation:
                    fragmentation = try await SQLServerHealth.indexFragmentation(in: database, mode: mode, thresholds: thresholds, session: session)
                case .statistics:
                    statistics = try await SQLServerHealth.statistics(in: database, session: session)
                case .unused:
                    usage = try await SQLServerHealth.indexUsage(in: database, session: session)
                case .missing:
                    missing = try await SQLServerHealth.missingIndexes(in: database, session: session)
                case .integrity:
                    let records = try await SQLServerHealth.lastGoodIntegrityChecks(session: session)
                    lastGoodCheck = .some(records.first { $0.database.caseInsensitiveCompare(database) == .orderedSame }?.lastGoodCheck)
                    if let server, SQLServerErrorLog.unavailableReason(server: server) == nil {
                        checkEntries = (try? await SQLServerErrorLog.integrityCheckEntries(for: database, session: session)) ?? []
                    }
                }
                loaded.insert(pane)
                problems[pane] = nil
            } catch {
                if !connection.noteFailure(error) { problems[pane] = SQLServerAdminText.message(error) }
            }
        }
    }

    /// Reads the fragmentation again under the thresholds and scan mode as they are now.
    func rescan() {
        load(.fragmentation)
    }

    private func matches(_ texts: [String?]) -> Bool {
        let text = search.trimmingCharacters(in: .whitespaces)
        return text.isEmpty || texts.contains { $0?.localizedCaseInsensitiveContains(text) == true }
    }

    var shownFragmentation: [SQLServerIndexFragmentation] {
        fragmentation.filter { (!onlyNeedingWork || $0.recommendation != .none) && matches([$0.table.displayName, $0.index]) }
    }

    var shownStatistics: [SQLServerStatisticsHealth] {
        statistics.filter { matches([$0.table.displayName, $0.name] + $0.columns) }
    }

    var shownUsage: [SQLServerIndexUsage] {
        (usage?.indexes ?? []).filter { (!onlyUnused || $0.isUnused) && matches([$0.table.displayName, $0.index]) }
    }

    var shownMissing: [SQLServerMissingIndex] {
        missing.filter { matches([$0.table.displayName] + $0.equalityColumns + $0.inequalityColumns) }
    }

    /// The tables of what's selected in the pane in front, for Table ▸ Rebuild Indexes… and Update Statistics….
    var selectedTables: [RelationalObjectRef] {
        switch pane {
        case .fragmentation: fragmentation.filter { selectedIndexes.contains($0.id) }.map(\.table)
        case .statistics: statistics.filter { selectedStatistics.contains($0.id) }.map(\.table)
        case .unused: shownUsage.filter { selectedUsage.contains($0.id) }.map(\.table)
        case .missing: missing.filter { selectedMissing.contains($0.id) }.map(\.table)
        case .integrity: []
        }
    }

    // MARK: Actions

    /// Rebuild Indexes…: the selected indexes (or every one that needs work) reorganized or rebuilt.
    func maintainIndexes() {
        let chosen = fragmentation.filter { selectedIndexes.contains($0.id) }
        let indexes = chosen.isEmpty ? fragmentation.filter { $0.recommendation != .none } : chosen
        SQLServerHealthSheets.maintenance(of: indexes, title: chosen.isEmpty ? "Maintain every index that needs it in \(database)?"
                                            : "Maintain \(SQLServerAdminText.plural(indexes.count, "index", "indexes"))?",
                                          connection: connection, over: hostWindow) { [weak self] in
            self?.notice = ("The indexes were maintained.", false)
            self?.load(.fragmentation)
        }
    }

    /// Update Statistics…: the selected statistics (or the whole database's, with sp_updatestats).
    func updateSelectedStatistics() {
        let chosen = statistics.filter { selectedStatistics.contains($0.id) }
        if chosen.isEmpty {
            let review = SQLServerChangeReview(title: "Update every changed statistic in \(database)?",
                                               message: "sp_updatestats reads again only the statistics whose rows changed since their last update.",
                                               actionTitle: "Update Statistics", connection: connection, changes: [SQLServerHealth.updateAllStatistics(in: database)])
            review.onDone = { [weak self] _ in self?.load(.statistics) }
            review.present(over: hostWindow)
            return
        }
        SQLServerHealthSheets.updateStatistics(chosen.map { ($0.table, $0.name) }, connection: connection, over: hostWindow) { [weak self] in
            self?.notice = ("The statistics were updated.", false)
            self?.load(.statistics)
        }
    }

    func createIndex(_ index: SQLServerMissingIndex) {
        let review = SQLServerChangeReview(title: "Create the index the query optimizer suggests on \(index.table.displayName)?",
                                           message: "It speeds up the queries that wanted it, and costs every write to the table.", actionTitle: "Create Index",
                                           connection: connection, changes: [SQLServerHealth.createIndex(index)])
        review.onDone = { [weak self] _ in
            self?.notice = ("The index was created.", false)
            self?.load(.missing)
            self?.noteCatalogChange(database: index.table.database)
        }
        review.present(over: hostWindow)
    }

    func dropIndex(_ index: SQLServerIndexUsage) {
        let review = SQLServerChangeReview(title: "Drop the index “\(index.index)” on \(index.table.displayName)?",
                                           message: "Nothing has read it since SQL Server started. A report that runs once a month may still need it.",
                                           actionTitle: "Drop Index", isDestructive: true, risk: .delete, connection: connection,
                                           changes: [SQLServerHealth.dropIndex(index)])
        review.onDone = { [weak self] _ in
            self?.notice = ("The index was dropped.", false)
            self?.load(.unused)
            self?.noteCatalogChange(database: index.table.database)
        }
        review.present(over: hostWindow)
    }

    func checkIntegrity() {
        SQLServerHealthSheets.checkIntegrity(of: database, connection: connection, over: hostWindow) { [weak self] in self?.load(.integrity) }
    }

    /// Save as Task…: the database's integrity check, index maintenance (under these thresholds) and statistics, as a
    /// task the Tasks window runs and edits.
    func saveAsTask() {
        guard let app = connection.workspace?.app else { return }
        let task = SQLServerMaintenanceTask(connectionID: connection.id, databases: [database], reorganizeAbove: thresholds.reorganizeAbove,
                                            rebuildAbove: thresholds.rebuildAbove, minimumPageCount: thresholds.minimumPageCount,
                                            rebuildsOnline: server.map(SQLServerHealth.supportsOnlineIndexOperations(server:)) ?? false)
        app.tasks.saveNew(.sqlServerMaintenance(task), suggestedName: "Maintain \(database)", over: hostWindow)
    }
}

// MARK: The sheets

/// Rebuild Indexes…, Update Statistics… and Check Integrity…, from the menu bar or the Table Health tab.
@MainActor
enum SQLServerHealthSheets {
    /// Table ▸ Rebuild Indexes…: reads the table's fragmentation, then shows what each index needs.
    static func rebuildIndexes(of table: RelationalObjectRef, connection: RelationalOpenConnection, over window: NSWindow?) {
        guard let session = connection.sqlServerSession else { return }
        Task {
            do {
                let indexes = try await SQLServerHealth.indexFragmentation(in: table.database, table: table, mode: .limited, session: session)
                guard !indexes.isEmpty else {
                    tell("\(table.displayName) Has No Indexes to Maintain", "It has no rowstore or columnstore indexes.", over: window)
                    return
                }
                maintenance(of: indexes, title: "Maintain the indexes of \(table.displayName)?", connection: connection, over: window) {}
            } catch {
                tell("The Indexes Couldn’t Be Read", SQLServerAdminText.message(error), over: window)
            }
        }
    }

    /// The indexes reorganized or rebuilt as their fragmentation says (or all rebuilt), with the options this server
    /// allows.
    static func maintenance(of indexes: [SQLServerIndexFragmentation], title: String, connection: RelationalOpenConnection, over window: NSWindow?,
                            onDone: @escaping () -> Void) {
        guard let server = connection.sqlServerInfo else { return }
        let online = SQLServerHealth.supportsOnlineIndexOperations(server: server)
        var options = [RelationalChangeOption(id: "all", title: "Rebuild every one, whatever its fragmentation",
                                              help: "Otherwise each index gets what it needs: a reorganize, a rebuild, or nothing.", isOn: false)]
        if online {
            options.append(RelationalChangeOption(id: "online", title: "Rebuild online", help: "Others keep reading and writing the tables meanwhile.", isOn: true))
            options.append(RelationalChangeOption(id: "resumable", title: "Resumable", help: "A rebuild that’s stopped can carry on from where it was.", isOn: false))
        }
        options.append(RelationalChangeOption(id: "tempdb", title: "Sort in tempdb", help: "Uses tempdb’s space for the sort rather than the database’s.", isOn: false))
        let needing = indexes.filter { $0.recommendation != .none }
        let summary = needing.isEmpty ? "None of them needs work under the thresholds."
            : "\(needing.filter { $0.recommendation == .rebuild }.count) to rebuild and \(needing.filter { $0.recommendation == .reorganize }.count) to reorganize, by their fragmentation."
        let review = SQLServerChangeReview(title: title, message: summary + " Rebuilding also updates the index’s statistics with a full scan.",
                                           actionTitle: "Maintain Indexes", risk: indexes.count > 10 ? .bulk : .edit, connection: connection, options: options,
                                           problems: { chosen in
            SQLServerHealth.indexMaintenance(indexes, action: chosen["all"] == true ? .rebuild : nil, server: server).isEmpty
                ? ["None of these indexes needs work under the thresholds. Tick “Rebuild every one” to rebuild them anyway."] : []
        }) { chosen in
            let maintenance = SQLServerIndexMaintenanceOptions(online: chosen["online"] ?? false, resumable: chosen["resumable"] ?? false,
                                                               sortsInTempDB: chosen["tempdb"] ?? false)
            return [SQLServerHealth.indexMaintenance(indexes, action: chosen["all"] == true ? .rebuild : nil, options: maintenance, server: server)]
        }
        review.onDone = { _ in onDone() }
        review.present(over: window)
    }

    /// Table ▸ Update Statistics…: every statistics object of the table.
    static func updateStatistics(of table: RelationalObjectRef, connection: RelationalOpenConnection, over window: NSWindow?) {
        updateStatistics([(table, nil)], connection: connection, over: window) {}
    }

    /// UPDATE STATISTICS for each table (or one statistics object of it), with the sample chosen.
    static func updateStatistics(_ targets: [(table: RelationalObjectRef, statistics: String?)], connection: RelationalOpenConnection, over window: NSWindow?,
                                 onDone: @escaping () -> Void) {
        let options = [
            RelationalChangeOption(id: "full", title: "Read every row (FULLSCAN)", help: "Exact, and slower on big tables than SQL Server’s own sample.",
                                   isOn: false),
            RelationalChangeOption(id: "persist", title: "Keep using this sample", help: "Later automatic updates use the same sample size.", isOn: false),
        ]
        let names = targets.map { target in target.statistics.map { "\($0) on \(target.table.displayName)" } ?? target.table.displayName }
        let review = SQLServerChangeReview(title: targets.count == 1 ? "Update the statistics of \(names[0])?" : "Update \(targets.count) statistics?",
                                           message: "The query optimizer plans with them: fresh statistics give it better row counts.",
                                           actionTitle: "Update Statistics", connection: connection, options: options) { chosen in
            targets.map { target in
                SQLServerHealth.updateStatistics(of: target.table, statistics: target.statistics, sample: chosen["full"] == true ? .fullScan : .serverDefault,
                                                 persistSamplePercent: chosen["persist"] ?? false)
            }
        }
        review.onDone = { _ in onDone() }
        review.present(over: window)
    }

    /// Check Integrity…: DBCC CHECKDB with the options chosen, then what it found.
    static func checkIntegrity(of database: String, connection: RelationalOpenConnection, over window: NSWindow?, onDone: @escaping () -> Void = {}) {
        let options = [
            RelationalChangeOption(id: "physical", title: "Physical structure only (PHYSICAL_ONLY)", help: "Much faster on a big database; finds torn pages and checksum failures.",
                                   isOn: false),
            RelationalChangeOption(id: "purity", title: "Check column values too (DATA_PURITY)", help: "Finds values outside their type’s range.", isOn: false),
            RelationalChangeOption(id: "extended", title: "Extended logical checks", help: "Checks indexed views, XML and spatial indexes too; slower.", isOn: false),
            RelationalChangeOption(id: "tablock", title: "Lock tables while checking (TABLOCK)", help: "Faster, but blocks writes to each table while it’s checked.",
                                   isOn: false),
        ]
        func choices(_ chosen: [String: Bool]) -> SQLServerIntegrityCheckOptions {
            SQLServerIntegrityCheckOptions(physicalOnly: chosen["physical"] ?? false, dataPurity: chosen["purity"] ?? false,
                                           extendedLogicalChecks: chosen["extended"] ?? false, tableLock: chosen["tablock"] ?? false)
        }
        let review = SQLServerChangeReview(title: "Check the integrity of \(database)?",
                                           message: "DBCC CHECKDB reads every page of the database. It can take a long time on a big one, and changes nothing.",
                                           actionTitle: "Check Integrity", connection: connection, options: options) { chosen in
            [SQLServerHealth.integrityCheck(of: database, options: choices(chosen))]
        }
        review.apply = { [weak review] session in
            let chosen = Dictionary((review?.options ?? []).map { ($0.id, $0.isOn) }, uniquingKeysWith: { first, _ in first })
            let result = try await SQLServerHealth.checkIntegrity(of: database, options: choices(chosen), session: session)
            let details = result.errors.prefix(20).map(\.message)
            return [RelationalMessage(severity: result.foundProblems ? .error : .info, message: ([result.summary] + details).joined(separator: "\n"))]
        }
        review.onDone = { messages in
            let text = messages.first?.message ?? ""
            let damaged = messages.first?.severity == .error
            tell(damaged ? "\(database) Has Problems" : "\(database) Passed", text, over: window)
            onDone()
        }
        review.present(over: window)
    }
}

// MARK: The view

/// The Table Health tab's view.
struct SQLServerTableHealthView: View {
    @Bindable var model: SQLServerTableHealthModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: SQLServerAdminConnectionDisplay(model.connection), database: model.database, tool: "Table Health") {
                Picker("Show", selection: Binding(get: { model.pane }, set: { model.show($0) })) {
                    ForEach(SQLServerTableHealthModel.Pane.allCases) { pane in Text(pane.rawValue).tag(pane) }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                .accessibilityLabel("Table Health pane")
                BarButton(title: "Save as Task…", symbol: "checklist", help: "Keep this database’s maintenance as a task, to run now or on a schedule") {
                    model.saveAsTask()
                }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            switch model.pane {
            case .fragmentation: fragmentation
            case .statistics: statistics
            case .unused: unused
            case .missing: missing
            case .integrity: integrity
            }
        }
        .background(Theme.surface)
        .onAppear { model.show(model.pane) }
    }

    private var readOnly: Bool { model.isReadOnly }

    private func overlay(_ pane: SQLServerTableHealthModel.Pane, isEmpty: Bool, symbol: String, title: String, message: String) -> some View {
        SQLServerLoadOverlay(isLoading: model.loading.contains(pane) && !model.loaded.contains(pane), isEmpty: isEmpty, problem: model.problems[pane],
                             emptySymbol: symbol, emptyTitle: title, emptyMessage: message)
    }

    // MARK: Fragmentation

    private var fragmentation: some View {
        VStack(spacing: 0) {
            RelationalToolFilterBar {
                Toggle("Only those needing work", isOn: $model.onlyNeedingWork)
                RelationalSearchField(text: $model.search, placeholder: "Search indexes", width: 150)
                Spacer()
                BarButton(title: model.selectedIndexes.isEmpty ? "Maintain All…" : "Maintain Selected…", symbol: "wrench.and.screwdriver",
                          help: "Reorganize or rebuild the indexes, as their fragmentation says", isDisabled: readOnly || model.fragmentation.isEmpty) {
                    model.maintainIndexes()
                }
            }
            Divider()
            HStack(spacing: 10) {
                Text("Reorganize above").foregroundStyle(Theme.textSecondary)
                TextField("5", value: $model.thresholds.reorganizeAbove, format: .number).textFieldStyle(.roundedBorder).frame(width: 46)
                Text("%, rebuild above").foregroundStyle(Theme.textSecondary)
                TextField("30", value: $model.thresholds.rebuildAbove, format: .number).textFieldStyle(.roundedBorder).frame(width: 46)
                Text("%, from").foregroundStyle(Theme.textSecondary)
                TextField("1000", value: $model.thresholds.minimumPageCount, format: .number).textFieldStyle(.roundedBorder).frame(width: 64)
                Text("pages").foregroundStyle(Theme.textSecondary)
                Picker("Scan", selection: $model.scanMode) {
                    Text("Fast").tag(SQLServerScanMode.limited)
                    Text("Sampled").tag(SQLServerScanMode.sampled)
                    Text("Every page").tag(SQLServerScanMode.detailed)
                }
                .fixedSize()
                .help("Fast leaves page density out; Sampled and Every Page say how full the pages are, and read more")
                Button("Scan Again") { model.rescan() }
                Spacer()
            }
            .font(.db(12))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Theme.bar)
            Divider()
            Table(model.shownFragmentation, selection: $model.selectedIndexes) {
                TableColumn("Table") { item in Text(item.table.displayName).font(.code(11.5)).lineLimit(1) }
                    .width(min: 90, ideal: 150)
                TableColumn("Index") { item in
                    Text(item.index + (item.partitionCount > 1 ? " · partition \(item.partition)" : "")).font(.db(12, .medium)).lineLimit(1)
                }
                .width(min: 90, ideal: 160)
                TableColumn("Kind") { item in Text(item.kind.capitalized).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                    .width(min: 60, ideal: 100)
                TableColumn("Fragmentation") { item in
                    Text(item.isColumnstore ? (item.deletedRowsPercent.map { SQLServerAdminText.percent($0) + " deleted" } ?? "")
                         : SQLServerAdminText.percent(item.fragmentationPercent))
                        .monospacedDigit()
                        .foregroundStyle(item.recommendation == .rebuild ? Theme.danger : item.recommendation == .reorganize ? Theme.warning : Theme.textPrimary)
                }
                .width(min: 70, ideal: 100)
                TableColumn("Page Density") { item in
                    Text(item.pageDensityPercent.map(SQLServerAdminText.percent) ?? "—").monospacedDigit().foregroundStyle(Theme.textSecondary)
                        .help(item.pageDensityPercent == nil ? "A sampled or full scan says how full pages are" : "How full the index’s pages are")
                }
                .width(min: 60, ideal: 90)
                TableColumn("Pages") { item in Text(item.pageCount.formatted()).monospacedDigit().foregroundStyle(Theme.textSecondary) }
                    .width(min: 50, ideal: 80)
                TableColumn("Needs") { item in
                    switch item.recommendation {
                    case .rebuild: RelationalBadge(text: "Rebuild", color: Theme.danger).help(item.reason)
                    case .reorganize: RelationalBadge(text: "Reorganize", color: Theme.warning).help(item.reason)
                    case .none: Text("Nothing").foregroundStyle(Theme.textTertiary).help(item.reason)
                    }
                }
                .width(min: 70, ideal: 90)
                TableColumn("Why") { item in Text(item.reason).foregroundStyle(Theme.textSecondary).lineLimit(1).help(item.reason) }
            }
            .font(.db(12))
            .contextMenu(forSelectionType: String.self) { ids in
                if !ids.isEmpty {
                    Button(ids.count == 1 ? "Maintain the Index…" : "Maintain \(ids.count) Indexes…") {
                        model.selectedIndexes = ids
                        model.maintainIndexes()
                    }
                    .disabled(readOnly)
                }
            }
            .overlay {
                overlay(.fragmentation, isEmpty: model.shownFragmentation.isEmpty, symbol: "checkmark.seal", title: "Nothing to Do",
                        message: model.onlyNeedingWork ? "No index needs work under these thresholds." : "The database has no indexes.")
            }
            Divider()
            RelationalStatusBar {
                if model.loading.contains(.fragmentation) { ProgressView().controlSize(.small) }
                let needing = model.fragmentation.filter { $0.recommendation != .none }.count
                Text(SQLServerAdminText.plural(needing, "index", "indexes") + (needing == 1 ? " needs" : " need") + " work, of "
                     + model.fragmentation.count.formatted())
                Spacer()
                Text("Fragmentation alone is a rough guide: a rebuild’s gain often comes from its fresh statistics.").foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
            }
        }
    }

    // MARK: Statistics

    private var statistics: some View {
        VStack(spacing: 0) {
            RelationalToolFilterBar {
                RelationalSearchField(text: $model.search, placeholder: "Search statistics", width: 170)
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Read the statistics again") { model.load(.statistics) }
                BarButton(title: model.selectedStatistics.isEmpty ? "Update All Changed…" : "Update Selected…", symbol: "arrow.triangle.2.circlepath",
                          help: "Read the statistics again from the tables", isDisabled: readOnly) { model.updateSelectedStatistics() }
            }
            Divider()
            Table(model.shownStatistics, selection: $model.selectedStatistics) {
                TableColumn("Table") { item in Text(item.table.displayName).font(.code(11.5)).lineLimit(1) }
                    .width(min: 90, ideal: 150)
                TableColumn("Statistics") { item in
                    HStack(spacing: 4) {
                        Text(item.name).font(.db(12, .medium)).lineLimit(1)
                        if item.isAutoCreated { RelationalBadge(text: "Auto", color: Theme.textSecondary) }
                    }
                }
                .width(min: 100, ideal: 170)
                TableColumn("Columns") { item in Text(item.columns.joined(separator: ", ")).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                    .width(min: 70, ideal: 120)
                TableColumn("Updated") { item in Text(SQLServerAdminText.when(item.lastUpdated)).foregroundStyle(Theme.textSecondary) }
                    .width(min: 70, ideal: 110)
                TableColumn("Rows") { item in Text(item.rows.map { $0.formatted() } ?? "").monospacedDigit() }
                    .width(min: 50, ideal: 80)
                TableColumn("Sampled") { item in
                    Text(item.samplePercent.map(SQLServerAdminText.percent) ?? "").monospacedDigit().foregroundStyle(Theme.textSecondary)
                }
                .width(min: 50, ideal: 70)
                TableColumn("Changed Since") { item in
                    Text(changedText(item)).monospacedDigit()
                        .foregroundStyle((item.modificationRatio ?? 0) > 0.2 ? Theme.warning : Theme.textSecondary)
                        .help("Rows changed since the statistics were last updated")
                }
                .width(min: 70, ideal: 110)
            }
            .font(.db(12))
            .overlay {
                overlay(.statistics, isEmpty: model.shownStatistics.isEmpty, symbol: "chart.bar", title: "No Statistics",
                        message: "No statistics match the search.")
            }
        }
    }

    private func changedText(_ item: SQLServerStatisticsHealth) -> String {
        guard let changed = item.modifications else { return "" }
        guard let ratio = item.modificationRatio else { return changed.formatted() }
        return "\(changed.formatted()) (\(SQLServerAdminText.percent(ratio * 100)))"
    }

    // MARK: Unused indexes

    private var unused: some View {
        VStack(spacing: 0) {
            RelationalToolFilterBar {
                Toggle("Only unused", isOn: $model.onlyUnused).help("Only nonclustered indexes nothing has read since SQL Server started")
                RelationalSearchField(text: $model.search, placeholder: "Search indexes", width: 150)
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Read the usage again") { model.load(.unused) }
            }
            Divider()
            Table(model.shownUsage, selection: $model.selectedUsage) {
                TableColumn("Table") { item in Text(item.table.displayName).font(.code(11.5)).lineLimit(1) }
                    .width(min: 90, ideal: 150)
                TableColumn("Index") { item in Text(item.index).font(.db(12, .medium)).lineLimit(1) }
                    .width(min: 90, ideal: 170)
                TableColumn("Reads") { item in
                    Text(item.reads.formatted()).monospacedDigit().foregroundStyle(item.reads == 0 ? Theme.warning : Theme.textPrimary)
                        .help("\(item.userSeeks.formatted()) seeks, \(item.userScans.formatted()) scans, \(item.userLookups.formatted()) lookups")
                }
                .width(min: 50, ideal: 80)
                TableColumn("Writes") { item in Text(item.userUpdates.formatted()).monospacedDigit() }
                    .width(min: 50, ideal: 80)
                TableColumn("Size") { item in Text(item.sizeKB.map(SQLServerAdminText.kilobytes) ?? "").foregroundStyle(Theme.textSecondary) }
                    .width(min: 50, ideal: 80)
                TableColumn("Last Read") { item in
                    Text(SQLServerAdminText.when([item.lastSeek, item.lastScan, item.lastLookup].compactMap { $0 }.max())).foregroundStyle(Theme.textSecondary)
                }
                .width(min: 60, ideal: 110)
            }
            .font(.db(12))
            .contextMenu(forSelectionType: String.self) { ids in
                if let item = model.shownUsage.first(where: { ids.contains($0.id) }) {
                    Button("Drop Index…") { model.dropIndex(item) }.disabled(readOnly || item.isPrimaryKey || item.isUniqueConstraint)
                }
            }
            .overlay {
                overlay(.unused, isEmpty: model.shownUsage.isEmpty, symbol: "checkmark.seal", title: "Every Index Is Read",
                        message: "No nonclustered index sits unread since SQL Server started.")
            }
            Divider()
            RelationalStatusBar {
                if let since = model.usage?.since {
                    Text("Counted since SQL Server started, \(SQLServerAdminText.when(since)): an index read only now and then may still be needed.")
                        .foregroundStyle(Theme.textTertiary)
                }
                Spacer()
            }
        }
    }

    // MARK: Missing indexes

    private var missing: some View {
        VStack(spacing: 0) {
            RelationalToolFilterBar {
                RelationalSearchField(text: $model.search, placeholder: "Search tables", width: 150)
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Read the suggestions again") { model.load(.missing) }
            }
            Divider()
            Table(model.shownMissing, selection: $model.selectedMissing) {
                TableColumn("Table") { item in Text(item.table.displayName).font(.code(11.5)).lineLimit(1) }
                    .width(min: 90, ideal: 150)
                TableColumn("Equality") { item in Text(item.equalityColumns.joined(separator: ", ")).font(.code(11)).lineLimit(1) }
                    .width(min: 70, ideal: 120)
                TableColumn("Inequality") { item in Text(item.inequalityColumns.joined(separator: ", ")).font(.code(11)).lineLimit(1) }
                    .width(min: 70, ideal: 110)
                TableColumn("Included") { item in Text(item.includedColumns.joined(separator: ", ")).font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                    .width(min: 70, ideal: 120)
                TableColumn("Seeks") { item in Text(item.userSeeks.formatted()).monospacedDigit() }
                    .width(min: 50, ideal: 70)
                TableColumn("Impact") { item in Text(SQLServerAdminText.percent(item.averageImpact)).monospacedDigit() }
                    .width(min: 50, ideal: 70)
                TableColumn("Score") { item in
                    Text(SQLServerAdminText.number(item.score)).monospacedDigit().foregroundStyle(item.score > 100_000 ? Theme.accent : Theme.textSecondary)
                        .help("Cost × impact × uses: suggestions above 100,000 are worth a look")
                }
                .width(min: 60, ideal: 90)
            }
            .font(.db(12))
            .contextMenu(forSelectionType: String.self) { ids in
                if let item = model.missing.first(where: { ids.contains($0.id) }) {
                    Button("Create Index…") { model.createIndex(item) }.disabled(readOnly)
                    Button("Copy CREATE INDEX") { SQLServerAdminText.copy(item.createStatement) }
                    Button("Open in Console") {
                        model.connection.workspace?.openConsole(in: model.connection, database: item.table.database, script: item.createStatement)
                    }
                }
            } primaryAction: { ids in
                if let item = model.missing.first(where: { ids.contains($0.id) }), !readOnly { model.createIndex(item) }
            }
            .overlay {
                overlay(.missing, isEmpty: model.shownMissing.isEmpty, symbol: "lightbulb", title: "No Suggestions",
                        message: "The query optimizer hasn’t wished for an index here since SQL Server started.")
            }
            Divider()
            RelationalStatusBar {
                Text("Suggestions only: check each against the table’s indexes first, since a similar one may do.").foregroundStyle(Theme.textTertiary)
                Spacer()
            }
        }
    }

    // MARK: Integrity

    private var integrity: some View {
        VStack(spacing: 0) {
            RelationalToolFilterBar {
                if let lastGood = model.lastGoodCheck {
                    if let date = lastGood {
                        Label("Last passed DBCC CHECKDB \(SQLServerAdminText.when(date))", systemImage: "checkmark.seal.fill")
                            .foregroundStyle(Date().timeIntervalSince(date) > 7 * 86_400 ? Theme.warning : Theme.success)
                            .help(SQLServerAdminText.full(date))
                    } else {
                        Label("Never checked", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
                    }
                }
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Read the history again") { model.load(.integrity) }
                BarButton(title: "Check Integrity…", symbol: "checkmark.shield", help: "Run DBCC CHECKDB on \(model.database)") { model.checkIntegrity() }
            }
            Divider()
            Table(model.checkEntries) {
                TableColumn("When") { entry in Text(SQLServerAdminText.when(entry.date)).monospacedDigit().help(SQLServerAdminText.full(entry.date)) }
                    .width(min: 80, ideal: 130)
                TableColumn("What the error log says") { entry in
                    Text(entry.message).foregroundStyle(entry.message.contains("found 0 errors") ? Theme.textPrimary : Theme.warning).lineLimit(2)
                        .help(entry.message)
                }
            }
            .font(.db(12))
            .overlay {
                overlay(.integrity, isEmpty: model.checkEntries.isEmpty, symbol: "checkmark.shield", title: "No Checks Logged",
                        message: "The error log has no DBCC CHECKDB of \(model.database).")
            }
        }
    }
}
