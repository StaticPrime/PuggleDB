import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Table Health tab of a Redshift window, for the connection's database (Connection ▸ Table Health, or a table's
/// Table Health in the explorer), in five panes:
/// - Tables: SVV_TABLE_INFO's tables, biggest first, each with what's wrong with it and what to do about it, its
///   recommendations, and ANALYZE COMPRESSION's suggestions once it has run;
/// - Recommendations: SVV_ALTER_TABLE_RECOMMENDATIONS, each with its reason, whether automatic table optimization applies
///   it, and Apply…, which shows Redshift's own statement for review;
/// - Vacuum: SYS_VACUUM_HISTORY, with SVV_VACUUM_SUMMARY and STL_VACUUM on a provisioned cluster, and what's running;
/// - Analyze: SYS_ANALYZE_HISTORY;
/// - Storage: the cluster's nodes (STV_NODE_STORAGE_CAPACITY) or the workgroup's usage (SYS_SERVERLESS_USAGE), and each
///   schema's share from SVV_TABLE_INFO.
///
/// A pane is read the first time it's shown, and again on Refresh (⌘R); one that failed waits for Refresh. VACUUM,
/// ANALYZE, ANALYZE COMPRESSION and the ALTERs run in the background on a connection of their own (`RedshiftHealthJob`),
/// shown above the pane with Stop, one at a time for a table. On a provisioned cluster the panes a change touched are read
/// again when it ends, and a superuser sees a VACUUM's progress every few seconds while it runs. On Serverless, where
/// every query is billed, nothing is read without the person asking: the panes say when they may be out of date. A
/// VACUUM's outcome is read from its table's history either way, as part of the VACUUM.
@Observable
final class RedshiftHealthModel: RelationalDatabaseTabModel {
    /// What the tab shows.
    enum Pane: String, CaseIterable, Identifiable {
        case tables, recommendations, vacuum, analyze, storage

        var id: String { rawValue }

        var title: String {
            switch self {
            case .tables: "Tables"
            case .recommendations: "Recommendations"
            case .vacuum: "Vacuum"
            case .analyze: "Analyze"
            case .storage: "Storage"
            }
        }
    }

    /// The Vacuum pane's lists.
    enum VacuumList: String, CaseIterable, Identifiable {
        /// SYS_VACUUM_HISTORY: every deployment.
        case history
        /// SVV_VACUUM_SUMMARY: provisioned clusters.
        case summary
        /// STL_VACUUM for one table: provisioned clusters.
        case events

        var id: String { rawValue }

        var title: String {
            switch self {
            case .history: "History"
            case .summary: "Summary"
            case .events: "Events"
            }
        }
    }

    /// What the tab reads, each on its own.
    enum Section: Hashable, CaseIterable {
        case tables, recommendations, vacuumHistory, vacuumSummary, vacuumEvents, progress, analyzeHistory, storage
    }

    /// "redshift.health:dev".
    static func identity(database: String) -> String { "redshift.health:" + database }

    let connection: RelationalOpenConnection
    let database: String
    @ObservationIgnored weak var hostWindow: NSWindow?

    var pane = Pane.tables {
        didSet { if pane != oldValue { loadShown() } }
    }
    var vacuumList = VacuumList.history {
        didSet { if vacuumList != oldValue { loadShown() } }
    }

    // MARK: What was read

    /// The signed-in user, and whether it's a superuser: what the superuser-only views may leave out.
    private(set) var access: RedshiftHealthAccess?
    private(set) var tables: [RedshiftHealthTable]?
    private(set) var recommendations: [RedshiftHealthRecommendation]?
    private(set) var vacuumHistory: [RedshiftHealthVacuumRecord]?
    private(set) var vacuumSummaries: [RedshiftHealthVacuumSummary]?
    private(set) var vacuumEvents: [RedshiftHealthVacuumEvent]?
    /// The table whose STL_VACUUM rows `vacuumEvents` are.
    private(set) var vacuumEventsTableID: Int64?
    private(set) var progress: [RedshiftHealthVacuumProgress]?
    private(set) var analyzeHistory: [RedshiftHealthAnalyzeRecord]?
    private(set) var clusterStorage: RedshiftHealthClusterStorage?
    private(set) var serverlessDays: [RedshiftHealthServerlessDay]?
    private(set) var serverlessStorage: RedshiftHealthServerlessStorage?
    /// ANALYZE COMPRESSION's suggestions, by the table they're for.
    private(set) var compressionFindings: [RelationalObjectRef: RedshiftHealthCompressionFinding] = [:]

    /// The sections being read now.
    private(set) var loading: Set<Section> = []
    /// Why a section's last read failed, in the server's words.
    private(set) var problems: [Section: String] = [:]
    /// When each section was last read.
    private(set) var readAt: [Section: Date] = [:]
    /// Sections a change may have made out of date that Serverless doesn't read again on its own.
    private(set) var stale: Set<Section> = []

    /// What the last change did, or why it failed.
    var notice: (text: String, isError: Bool)?
    /// The maintenance running now from this tab, oldest first.
    private(set) var jobs: [RedshiftHealthJob] = []

    // MARK: Lists

    var search = ""
    var onlyProblems = false
    var tableSelection: Set<Int64> = []
    var tableSort: [KeyPathComparator<RedshiftHealthTable>] = []
    var recommendationSelection: Set<String> = []
    var recommendationSort: [KeyPathComparator<RedshiftHealthRecommendationRow>] = []
    var vacuumSelection: Set<Int> = [] {
        didSet { if vacuumList == .events, eventsTableID != vacuumEventsTableID { loadShown() } }
    }
    var vacuumSort: [KeyPathComparator<RedshiftHealthVacuumRecord>] = []
    var summarySort: [KeyPathComparator<RedshiftHealthVacuumSummary>] = []
    var eventSort: [KeyPathComparator<RedshiftHealthVacuumEvent>] = []
    var analyzeSelection: Set<Int> = []
    var analyzeSort: [KeyPathComparator<RedshiftHealthAnalyzeRecord>] = []
    var schemaSort: [KeyPathComparator<RedshiftHealthSchemaUse>] = []
    var nodeSort: [KeyPathComparator<RedshiftHealthNodeStorage>] = []
    var daySort: [KeyPathComparator<RedshiftHealthServerlessDay>] = []

    /// The table a command asked for before the list was read: selected once it is.
    @ObservationIgnored private var focus: RelationalObjectRef?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var readTasks: [UUID: Task<Void, Never>] = [:]

    init(connection: RelationalOpenConnection, database: String, pane: Pane = .tables) {
        self.connection = connection
        self.database = database
        self.pane = pane
    }

    // MARK: RelationalTabModel

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { "Table Health" }
    var tabSymbol: String { "stethoscope" }
    var tabIdentity: String? { Self.identity(database: database) }

    func makeView(app: AppModel) -> AnyView { AnyView(RedshiftHealthView(model: self)) }

    /// Refresh (⌘R): the pane shown is read again, the sections that failed included.
    func refresh() {
        loadShown(force: true)
    }

    /// While maintenance runs, closing asks first: it stops it.
    func askBeforeClosing(over window: NSWindow?, then close: @escaping () -> Void) {
        guard !jobs.isEmpty else { return close() }
        let titles = jobs.map(\.title).joined(separator: ", ")
        Task {
            if await ask("Stop what Table Health is running?",
                         "Closing Table Health stops \(titles). A VACUUM stopped partway keeps what it already did; running it again finishes the job.",
                         action: "Stop and Close", destructive: true, over: window) {
                close()
            }
        }
    }

    /// Stops the maintenance, the progress reads and the panes' reads.
    func close() {
        for job in jobs {
            job.isStopping = true
            job.task?.cancel()
        }
        pollTask?.cancel()
        pollTask = nil
        for task in readTasks.values { task.cancel() }
        readTasks = [:]
    }

    // MARK: The connection

    /// A provisioned cluster or a Serverless workgroup.
    var deployment: RedshiftDeployment { connection.redshiftProfile?.deployment ?? .provisioned }

    var isServerless: Bool { deployment == .serverless }

    /// Whether a superuser's VACUUM progress (SVV_VACUUM_PROGRESS) can be read: provisioned clusters only.
    var showsProgress: Bool { !isServerless && access?.isSuperuser == true }

    /// Writes the ALTER TABLE statements that apply new encodings; nil when this build has no writer for them.
    var alterWriter: (any RedshiftHealthAlterWriting)? { connection.dialect as? any RedshiftHealthAlterWriting }

    /// Why nothing can change from here; nil when changes can run.
    var changeRefusal: String? {
        if connection.isReadOnly { return "The connection is read-only: PuggleDB changes nothing on it, maintenance included." }
        if connection.redshiftSession == nil { return "“\(connection.name)” isn’t connected. Connect to it in the explorer first." }
        return nil
    }

    /// What Refresh says it reads.
    var refreshHelp: String {
        isServerless ? "Read this pane again. Serverless bills each read, so Table Health reads only when asked." : "Read this pane again"
    }

    // MARK: Reading

    /// The sections a pane shows.
    func sections(for pane: Pane) -> [Section] {
        switch pane {
        case .tables: return [.tables]
        case .recommendations: return [.recommendations, .tables]
        case .vacuum:
            var sections: [Section] = [.vacuumHistory]
            if showsProgress { sections.append(.progress) }
            if !isServerless {
                if vacuumList == .summary { sections.append(.vacuumSummary) }
                if vacuumList == .events, eventsTableID != nil { sections.append(.vacuumEvents) }
            }
            return sections
        case .analyze: return [.analyzeHistory]
        case .storage: return [.storage, .tables]
        }
    }

    /// The tab came forward: reads what the pane shows, unless it has been read (or failed) already.
    func appeared() {
        loadShown()
    }

    /// Reads the shown pane's sections: those never read (and not failed), or every one with `force`.
    func loadShown(force: Bool = false) {
        let id = UUID()
        readTasks[id] = Task { [weak self] in
            await self?.readShown(force: force)
            self?.readTasks[id] = nil
        }
    }

    private func readShown(force: Bool) async {
        await readAccess()
        for section in sections(for: pane) {
            let unread = readAt[section] == nil && problems[section] == nil
            let otherTable = section == .vacuumEvents && vacuumEventsTableID != eventsTableID
            guard force || unread || otherTable else { continue }
            await read(section)
        }
    }

    /// Reads who the user is, once for the connection.
    func readAccess() async {
        let cache = connection.areaState("redshiftHealth.access") { RedshiftHealthAccessCache() }
        if let known = cache.access {
            access = known
            return
        }
        guard let session = connection.redshiftSession else { return }
        if cache.reading == nil {
            let database = database
            cache.reading = Task { try? await RedshiftHealthAccess.read(in: database, on: session) }
        }
        let found = await cache.reading?.value
        cache.reading = nil
        if let found {
            cache.access = found
        }
        access = found
    }

    /// Reads one section, unless it's being read now.
    private func read(_ section: Section) async {
        guard !loading.contains(section) else { return }
        guard let session = connection.redshiftSession else {
            problems[section] = "“\(connection.name)” isn’t connected. Connect to it in the explorer, then refresh."
            return
        }
        loading.insert(section)
        defer { loading.remove(section) }
        let database = database
        do {
            switch section {
            case .tables:
                tables = try await RedshiftHealthTables.list(in: database, on: session)
                keepSelection()
            case .recommendations:
                recommendations = try await RedshiftHealthRecommendations.list(in: database, on: session)
            case .vacuumHistory:
                vacuumHistory = try await RedshiftHealthVacuum.history(in: database, on: session)
                vacuumSelection = vacuumSelection.intersection(Set((vacuumHistory ?? []).map(\.id)))
            case .vacuumSummary:
                vacuumSummaries = RedshiftHealthVacuum.summaries(from: try await session.query(RedshiftHealthVacuum.summarySQL(), in: database))
            case .vacuumEvents:
                guard let tableID = eventsTableID else { return }
                vacuumEvents = RedshiftHealthVacuum.events(from: try await session.query(RedshiftHealthVacuum.eventsSQL(tableID: tableID), in: database))
                vacuumEventsTableID = tableID
            case .progress:
                progress = try await RedshiftHealthVacuum.progress(in: database, on: session)
            case .analyzeHistory:
                analyzeHistory = try await RedshiftHealthAnalyze.history(in: database, on: session)
            case .storage:
                if isServerless {
                    let found = try await RedshiftHealthStorage.serverless(in: database, on: session)
                    serverlessDays = found.days
                    serverlessStorage = found.storage
                } else {
                    clusterStorage = try await RedshiftHealthStorage.cluster(in: database, on: session)
                }
            }
            problems[section] = nil
            readAt[section] = Date()
            stale.remove(section)
        } catch is CancellationError {
            return
        } catch {
            connection.noteFailure(error)
            problems[section] = OpenConnection.message(error)
        }
    }

    /// Keeps the tables selected that are still listed, and selects the one a command asked for before the list was read.
    private func keepSelection() {
        if let focus, let found = tableInfo(for: focus) {
            tableSelection = [found.tableID]
            self.focus = nil
            return
        }
        focus = nil
        let ids = Set((tables ?? []).map(\.tableID))
        if !tableSelection.isSubset(of: ids) { tableSelection = tableSelection.intersection(ids) }
    }

    /// The first problem among a pane's sections, in the server's words.
    func problem(in pane: Pane) -> String? {
        sections(for: pane).lazy.compactMap { self.problems[$0] }.first
    }

    /// Whether any of a pane's sections is being read.
    func isLoading(_ pane: Pane) -> Bool {
        sections(for: pane).contains(where: loading.contains)
    }

    /// What a pane says about what it may leave out, or that it may be out of date.
    func notes(for pane: Pane) -> [String] {
        var notes: [String] = []
        if sections(for: pane).contains(where: stale.contains) {
            notes.append("This may be out of date after the maintenance that ran. Serverless bills every query, so Table Health reads again only "
                + "when asked: Refresh (⌘R) to read it again.")
        }
        guard let access else { return notes }
        switch pane {
        case .tables:
            if let note = access.tablesNote { notes.append(note) }
        case .vacuum:
            if let note = access.vacuumHistoryNote { notes.append(note) }
        case .recommendations, .analyze, .storage:
            if let note = access.superuserViewsNote { notes.append(note) }
        }
        return notes
    }

    // MARK: Tables

    /// The tables shown: those matching the search (and with a problem, when only those are asked for), sorted as the
    /// list is.
    var shownTables: [RedshiftHealthTable] {
        let text = search.trimmingCharacters(in: .whitespaces)
        let found = (tables ?? []).filter { table in
            (!onlyProblems || !table.problems.isEmpty) && (text.isEmpty || table.healthTitle.localizedCaseInsensitiveContains(text))
        }
        return tableSort.isEmpty ? found : found.sorted(using: tableSort)
    }

    /// The one table selected in Tables.
    var selectedTable: RedshiftHealthTable? {
        guard tableSelection.count == 1, let id = tableSelection.first else { return nil }
        return tables?.first { $0.tableID == id }
    }

    /// SVV_TABLE_INFO's row for a table, once read.
    func tableInfo(for table: RelationalObjectRef?) -> RedshiftHealthTable? {
        guard let table else { return nil }
        return tables?.first { $0.schema == table.schema && $0.name == table.name }
    }

    /// Selects a table in Tables: now when it's listed, else once the list is read.
    func select(_ table: RelationalObjectRef) {
        if let found = tableInfo(for: table) {
            tableSelection = [found.tableID]
        } else if tables == nil {
            focus = table
        }
    }

    /// Shows a table in Tables, selected, with the search and Only Tables with Problems cleared so it's listed.
    func show(_ table: RelationalObjectRef) {
        pane = .tables
        search = ""
        onlyProblems = false
        select(table)
    }

    /// The recommendations for a table.
    func recommendations(for table: RedshiftHealthTable) -> [RedshiftHealthRecommendation] {
        (recommendations ?? []).filter { $0.tableID == table.tableID }
    }

    /// ANALYZE COMPRESSION's suggestions for a table, once it has run.
    func compressionFinding(for table: RedshiftHealthTable) -> RedshiftHealthCompressionFinding? {
        compressionFindings[table.object] ?? compressionFindings[RelationalObjectRef(database: database, schema: "", name: table.name)]
    }

    /// The whole of the tables' sizes.
    var totalMB: Int64 { RedshiftHealthStorage.totalMB(of: tables ?? []) }

    // MARK: Recommendations

    /// Each recommendation with its table's name and what it does, as its list shows them.
    var recommendationRows: [RedshiftHealthRecommendationRow] {
        (recommendations ?? []).map { recommendation in
            let known = tables?.first { $0.tableID == recommendation.tableID }
            let title = known?.healthTitle ?? recommendation.table.map { $0.schema.isEmpty ? $0.name : $0.schema + "." + $0.name }
                ?? "Table \(recommendation.tableID)"
            return RedshiftHealthRecommendationRow(recommendation: recommendation, tableTitle: title, table: known)
        }
    }

    var shownRecommendations: [RedshiftHealthRecommendationRow] {
        let text = search.trimmingCharacters(in: .whitespaces)
        let found = recommendationRows.filter { text.isEmpty || $0.tableTitle.localizedCaseInsensitiveContains(text) }
        return recommendationSort.isEmpty ? found : found.sorted(using: recommendationSort)
    }

    var selectedRecommendation: RedshiftHealthRecommendationRow? {
        guard recommendationSelection.count == 1, let id = recommendationSelection.first else { return nil }
        return recommendationRows.first { $0.id == id }
    }

    // MARK: Vacuum and Analyze

    var shownVacuumHistory: [RedshiftHealthVacuumRecord] {
        let text = search.trimmingCharacters(in: .whitespaces)
        let found = (vacuumHistory ?? []).filter { text.isEmpty || $0.tableTitle.localizedCaseInsensitiveContains(text) }
        return vacuumSort.isEmpty ? found : found.sorted(using: vacuumSort)
    }

    var selectedVacuum: RedshiftHealthVacuumRecord? {
        guard vacuumSelection.count == 1, let id = vacuumSelection.first else { return nil }
        return vacuumHistory?.first { $0.id == id }
    }

    var shownSummaries: [RedshiftHealthVacuumSummary] {
        let text = search.trimmingCharacters(in: .whitespaces)
        let found = (vacuumSummaries ?? []).filter { text.isEmpty || $0.table.localizedCaseInsensitiveContains(text) }
        return summarySort.isEmpty ? found : found.sorted(using: summarySort)
    }

    var shownEvents: [RedshiftHealthVacuumEvent] {
        eventSort.isEmpty ? vacuumEvents ?? [] : (vacuumEvents ?? []).sorted(using: eventSort)
    }

    /// The table whose STL_VACUUM rows Events shows: the vacuum selected in History's, else the table selected in Tables.
    var eventsTableID: Int64? {
        selectedVacuum?.tableID ?? selectedTable?.tableID
    }

    /// The title of the table Events shows.
    var eventsTableTitle: String? {
        guard let id = eventsTableID else { return nil }
        if let table = tables?.first(where: { $0.tableID == id }) { return table.healthTitle }
        return vacuumHistory?.first { $0.tableID == id }?.tableTitle
    }

    /// The vacuums running now, as the last read saw them: SVV_VACUUM_PROGRESS for a superuser on a cluster, else the
    /// history's rows that haven't ended.
    var runningVacuums: [RedshiftHealthRunningVacuum] {
        if showsProgress, let progress {
            return progress.filter(\.isRunning).map { RedshiftHealthRunningVacuum(table: $0.table, status: $0.status, timeRemaining: $0.timeRemaining) }
        }
        return RedshiftHealthVacuum.running(in: vacuumHistory ?? [])
    }

    var shownAnalyzeHistory: [RedshiftHealthAnalyzeRecord] {
        let text = search.trimmingCharacters(in: .whitespaces)
        let found = (analyzeHistory ?? []).filter { text.isEmpty || $0.tableTitle.localizedCaseInsensitiveContains(text) }
        return analyzeSort.isEmpty ? found : found.sorted(using: analyzeSort)
    }

    // MARK: Storage

    var shownSchemas: [RedshiftHealthSchemaUse] {
        let found = RedshiftHealthStorage.schemas(of: tables ?? [])
        return schemaSort.isEmpty ? found : found.sorted(using: schemaSort)
    }

    var shownNodes: [RedshiftHealthNodeStorage] {
        let found = clusterStorage?.nodes ?? []
        return nodeSort.isEmpty ? found : found.sorted(using: nodeSort)
    }

    var shownDays: [RedshiftHealthServerlessDay] {
        daySort.isEmpty ? serverlessDays ?? [] : (serverlessDays ?? []).sorted(using: daySort)
    }

    // MARK: Maintenance

    /// Why maintenance on `table` (nil for the whole database) can't start now: another from this tab works on it.
    func jobRefusal(for table: RelationalObjectRef?) -> String? {
        guard let busy = jobs.first(where: { job in job.table == nil || table == nil || job.table == table }) else { return nil }
        return "\(busy.title) is running from Table Health. Wait for it to finish, or stop it, first."
    }

    /// Starts maintenance in the background, on a connection of its own; throws a sentence when it can't start.
    func start(_ work: RedshiftHealthJob.Work, statements: [String], title: String) throws {
        if let refusal = changeRefusal { throw DatabaseError.invalidWrite(message: refusal) }
        if let refusal = jobRefusal(for: work.table) { throw DatabaseError.invalidWrite(message: refusal) }
        guard let session = connection.redshiftSession else { throw DatabaseError.connection(message: "“\(connection.name)” isn’t connected.") }
        let change = RedshiftHealthChange(statements: statements, locks: "")
        let job = RedshiftHealthJob(work: work, statements: statements, title: title)
        jobs.append(job)
        notice = nil
        let database = database
        job.task = Task { [weak self] in
            var runs: [RedshiftHealthStatementRun] = []
            var failure: (any Error)?
            do {
                runs = try await RedshiftHealthRunner.run(change, in: database, on: session) { message in
                    Task { @MainActor in job.status = message.message }
                }
            } catch {
                failure = error
            }
            await self?.finish(job, runs: runs, failure: failure)
        }
        updatePolling()
    }

    /// Stop: Redshift stops the statement running, and the job's connection closes.
    func stop(_ job: RedshiftHealthJob) {
        guard !job.isStopping else { return }
        job.isStopping = true
        job.status = "Stopping…"
        job.task?.cancel()
    }

    /// What a job did, once it ended: a notice saying so, and the panes it touched read again (or marked out of date
    /// on Serverless).
    private func finish(_ job: RedshiftHealthJob, runs: [RedshiftHealthStatementRun], failure: (any Error)?) async {
        if let failure {
            if job.isStopping || failure is CancellationError {
                notice = (job.stoppedSentence, false)
            } else {
                connection.noteFailure(failure)
                notice = ("\(job.title) failed: \(OpenConnection.message(failure))", true)
            }
        } else {
            switch job.work {
            case .vacuum(let options):
                job.status = "Reading what it did…"
                let outcome = await vacuumOutcome(options, startedAt: job.startedAt)
                notice = (job.title + ": " + outcome, false)
            case .analyze(let options):
                notice = (RedshiftHealthAnalyze.outcome(runs, options: options), false)
            case .compression(let options):
                notice = (keepSuggestions(RedshiftHealthCompression.suggestions(from: runs.flatMap(\.results)), for: options), false)
            case .alter(_, let done):
                notice = (done, false)
            }
        }
        jobs.removeAll { $0 === job }
        updatePolling()
        afterChange(job.work)
    }

    /// What a VACUUM did, from its table's history: the latest of the person's own rows since it started.
    private func vacuumOutcome(_ options: RedshiftHealthVacuumOptions, startedAt: Date) async -> String {
        guard let table = options.table, let session = connection.redshiftSession else {
            return RedshiftHealthVacuum.outcome(of: options, records: [], startedAt: startedAt)
        }
        let tableID = tableInfo(for: table)?.tableID
        do {
            var records = try await RedshiftHealthVacuum.history(tableID: tableID, limit: tableID == nil ? 50 : 20, in: database, on: session)
            if tableID == nil { records = records.filter { $0.schema == table.schema && $0.table == table.name } }
            return RedshiftHealthVacuum.outcome(of: options, records: records, startedAt: startedAt)
        } catch {
            connection.noteFailure(error)
            return "VACUUM finished, and PuggleDB couldn’t read what it did: \(OpenConnection.message(error))"
        }
    }

    /// Keeps ANALYZE COMPRESSION's suggestions with the tables they're for, and says what it found.
    private func keepSuggestions(_ suggestions: [RedshiftHealthEncodingSuggestion], for options: RedshiftHealthCompressionOptions) -> String {
        let now = Date()
        var byTable: [RelationalObjectRef: [RedshiftHealthEncodingSuggestion]] = [:]
        if let table = options.table {
            byTable[table] = suggestions
        } else {
            for suggestion in suggestions {
                let named = (tables ?? []).filter { $0.name == suggestion.table }
                let key = named.count == 1 ? named[0].object : RelationalObjectRef(database: database, schema: "", name: suggestion.table)
                byTable[key, default: []].append(suggestion)
            }
        }
        for (table, found) in byTable {
            compressionFindings[table] = RedshiftHealthCompressionFinding(table: table, suggestions: found, readAt: now)
        }
        let saving = suggestions.filter { ($0.reductionPercent ?? 0) > 0 }.count
        let what = options.table.map { $0.schema.isEmpty ? $0.name : $0.schema + "." + $0.name } ?? "the database’s tables"
        if suggestions.isEmpty { return "ANALYZE COMPRESSION had no suggestions for \(what)." }
        let columns = saving == 1 ? "1 column" : "\(saving) columns"
        return "ANALYZE COMPRESSION suggested encodings for \(what): \(columns) would take less space. They’re under the table in Tables."
    }

    /// After a change: the panes it touched are read again on a cluster; on Serverless they're marked out of date.
    private func afterChange(_ work: RedshiftHealthJob.Work) {
        let touched: [Section] = switch work {
        case .vacuum: [.tables, .vacuumHistory, .vacuumSummary, .vacuumEvents, .progress]
        case .analyze: [.tables, .analyzeHistory]
        case .compression: []
        case .alter: [.tables, .recommendations]
        }
        let read = touched.filter { readAt[$0] != nil || problems[$0] != nil }
        guard !read.isEmpty else { return }
        if isServerless {
            stale.formUnion(read)
            return
        }
        let id = UUID()
        readTasks[id] = Task { [weak self] in
            for section in read { await self?.read(section) }
            self?.readTasks[id] = nil
        }
    }

    /// Reads SVV_VACUUM_PROGRESS every few seconds while a VACUUM from this tab runs, for a superuser on a provisioned
    /// cluster.
    private func updatePolling() {
        let wanted = showsProgress && jobs.contains { $0.work.isVacuum }
        if wanted, pollTask == nil {
            pollTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(3))
                    guard !Task.isCancelled, let self else { return }
                    await self.readProgress()
                }
            }
        } else if !wanted {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    private func readProgress() async {
        guard let session = connection.redshiftSession, !loading.contains(.progress) else { return }
        loading.insert(.progress)
        defer { loading.remove(.progress) }
        guard let found = try? await RedshiftHealthVacuum.progress(in: database, on: session) else { return }
        progress = found
        readAt[.progress] = Date()
        for job in jobs {
            guard case .vacuum(let options) = job.work, let table = options.table,
                  let row = found.first(where: { $0.isRunning && $0.table == table.name }) else { continue }
            job.status = row.sentence
        }
    }
}

/// Who the signed-in user is, read once for a connection (`RelationalOpenConnection.areaState`).
final class RedshiftHealthAccessCache {
    var access: RedshiftHealthAccess?
    var reading: Task<RedshiftHealthAccess?, Never>?
}

/// ANALYZE COMPRESSION's suggestions for one table, and when it ran.
struct RedshiftHealthCompressionFinding: Hashable {
    /// The table; its schema is empty when a run on the whole database named a table more than one schema has.
    let table: RelationalObjectRef
    let suggestions: [RedshiftHealthEncodingSuggestion]
    let readAt: Date
}

/// A recommendation as its list shows it.
struct RedshiftHealthRecommendationRow: Identifiable, Hashable {
    let recommendation: RedshiftHealthRecommendation
    let tableTitle: String
    /// SVV_TABLE_INFO's row for its table, when it's listed.
    let table: RedshiftHealthTable?

    var id: String { recommendation.id }
    var kindTitle: String { recommendation.kind.title }
    var changeText: String { recommendation.changeSentence.isEmpty ? recommendation.ddl : recommendation.changeSentence }
    var automaticTitle: String { recommendation.isAutoEligible ? "Yes" : "No" }
    var groupRank: Int { recommendation.groupID }
}

/// What Table Health's lists sort by.
extension RedshiftHealthTable {
    /// "public.orders".
    var healthTitle: String { schema.isEmpty ? name : schema + "." + name }
    /// Worse problems first: warnings, then advice, then none.
    var problemRank: Int { (worstSeverity.map { $0 == .warning ? 2 : 1 } ?? 0) * 100 + problems.count }
    var sizeRank: Int64 { sizeMB ?? -1 }
    var rowsRank: Int64 { rows ?? -1 }
    var unsortedRank: Double { unsortedPercent ?? -1 }
    var statsOffRank: Double { statsOff ?? -1 }
    var skewRank: Double { rowSkew ?? -1 }
    var distributionTitle: String { distribution.title }
    var sortKeyTitle: String { sortKey.title }
}

extension RedshiftHealthVacuumRecord {
    var kindTitle: String { kind?.title ?? type }
    var byTitle: String { isAutomatic ? "Redshift" : "A person" }
    var startRank: Date { start ?? .distantPast }
    var durationRank: Double { duration ?? -1 }
    var reclaimedRank: Int64 { reclaimedRows ?? -1 }
    var sortedRank: Int64 { sortedRowsAdded ?? -1 }
}

extension RedshiftHealthVacuumSummary {
    var transactionRank: Int64 { transactionID ?? -1 }
    var elapsedRank: Double { elapsed ?? -1 }
    var rowDeltaRank: Int64 { rowDelta ?? 0 }
    var sortedDeltaRank: Int64 { sortedRowDelta ?? 0 }
    var blockDeltaRank: Int64 { blockDelta ?? 0 }
    var partitionsRank: Int64 { sortPartitions ?? -1 }
    var mergesRank: Int64 { mergeIncrements ?? -1 }
}

extension RedshiftHealthVacuumEvent {
    var timeRank: Date { time ?? .distantPast }
    var rowsRank: Int64 { rows ?? -1 }
    var sortedRowsRank: Int64 { sortedRows ?? -1 }
    var blocksRank: Int64 { blocks ?? -1 }
    var reclaimableRank: Int64 { reclaimableRows ?? -1 }
    var transactionRank: Int64 { transactionID ?? -1 }
}

extension RedshiftHealthAnalyzeRecord {
    var byTitle: String { isAutomatic ? "Redshift" : "A person" }
    var startRank: Date { start ?? .distantPast }
    var durationRank: Double { duration ?? -1 }
    var rowsRank: Int64 { rows ?? -1 }
    var modifiedRank: Double { modifiedPercent ?? -1 }
    var thresholdRank: Double { thresholdPercent ?? -1 }
    var lastAnalyzedRank: Date { lastAnalyzed ?? .distantPast }
}

extension RedshiftHealthSchemaUse {
    var shareRank: Double { percentUsed ?? -1 }
}

extension RedshiftHealthNodeStorage {
    var capacityRank: Int64 { capacityMB ?? -1 }
    var percentRank: Double { percentUsed ?? -1 }
}

extension RedshiftHealthServerlessDay {
    var computeRank: Double { computeSeconds ?? -1 }
    var averageRank: Int64 { averageStorageMB ?? -1 }
    var peakRank: Int64 { peakStorageMB ?? -1 }
}
