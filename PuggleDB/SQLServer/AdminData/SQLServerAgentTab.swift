import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The SQL Server Agent tab of a connection (Connection ▸ SQL Server Agent): its jobs as the job activity list shows
/// them (running now, how and when they last ran, when they run next), each job's sheet, starting, stopping, enabling
/// and deleting them, their history with outcome filters and durations, and (read-mostly) alerts, operators, proxies and
/// Agent's error log. Every change shows the msdb procedure calls it makes first. Times are the server's.
@Observable
final class SQLServerAgentTabModel: RelationalTabModel {
    enum Page: String, CaseIterable, Identifiable {
        case jobs = "Jobs"
        case history = "History"
        case alerts = "Alerts"
        case operators = "Operators"
        case proxies = "Proxies"
        case log = "Log"
        var id: Self { self }
    }

    /// Which runs the history shows.
    enum OutcomeFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case failed = "Failed"
        case succeeded = "Succeeded"
        case canceled = "Canceled"
        case retry = "Retried"
        case inProgress = "Running"
        var id: Self { self }

        func includes(_ outcome: SQLServerAgentRunOutcome) -> Bool {
            switch self {
            case .all: true
            case .failed: outcome == .failed
            case .succeeded: outcome == .succeeded
            case .canceled: outcome == .canceled
            case .retry: outcome == .retry
            case .inProgress: outcome == .inProgress
            }
        }
    }

    static let identity = "sqlserver.agent"

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    @ObservationIgnored weak var controller: SQLServerWindowController?
    var page: Page = .jobs {
        didSet { if page != oldValue { loadPage() } }
    }
    private(set) var status: SQLServerAgentStatus?
    private(set) var clock: SQLServerServerClock?
    private(set) var jobs: [SQLServerAgentJob] = []
    var selectedJobID: UUID?
    var jobSearch = ""
    /// The columns the lists are sorted by, the first first; none keeps the server's order.
    var jobOrder: [KeyPathComparator<SQLServerAgentJob>] = []
    var alertOrder: [KeyPathComparator<SQLServerAgentAlert>] = []
    var operatorOrder: [KeyPathComparator<SQLServerAgentOperator>] = []
    var proxyOrder: [KeyPathComparator<SQLServerAgentProxy>] = []
    var logOrder: [KeyPathComparator<SQLServerAgentLogEntry>] = []
    var refreshInterval: SQLServerDataRefresh = .off {
        didSet { restartTimer() }
    }
    private(set) var runs: [SQLServerAgentJobRun] = []
    /// The job whose history shows; nil for every job's.
    var historyJobID: UUID? {
        didSet { if historyJobID != oldValue { loadHistory() } }
    }
    var outcomeFilter: OutcomeFilter = .all
    var selectedHistoryRow: String?
    /// What steps wrote to msdb's step log table, by history row, once read.
    private(set) var stepLogs: [String: String] = [:]
    private(set) var alerts: [SQLServerAgentAlert] = []
    private(set) var operators: [SQLServerAgentOperator] = []
    private(set) var proxies: [SQLServerAgentProxy] = []
    var selectedAlert: Int?
    var selectedOperator: Int?
    var selectedProxy: Int?
    /// Why a page's list can't be read here, by page.
    private(set) var pageProblems: [Page: String] = [:]
    private(set) var logArchives: [SQLServerAgentLogArchive] = []
    var logArchive = 0 {
        didSet { if logArchive != oldValue { loadLog() } }
    }
    var logSearch = ""
    private(set) var logEntries: [SQLServerAgentLogEntry] = []
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    var notice: (text: String, isError: Bool)?
    /// A job to select once the jobs are read (from the explorer, by name).
    @ObservationIgnored private var pendingJobName: String?
    @ObservationIgnored private let timer = SQLServerDataTimer()
    @ObservationIgnored private var loadCount = 0

    init(connection: RelationalOpenConnection, controller: SQLServerWindowController?) {
        self.connection = connection
        self.controller = controller
    }

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { "SQL Server Agent" }
    var tabSymbol: String { "clock.arrow.2.circlepath" }
    var tabIdentity: String? { Self.identity }

    var zone: TimeZone { clock?.timeZone ?? .current }

    var server: SQLServerServerInfo? { connection.sqlServerInfo }

    /// The login may change jobs: the connection isn't read-only, and Agent says the login may use it.
    var canChange: Bool { !connection.isReadOnly && (status?.canUseAgent ?? true) }

    func refresh() { loadPage() }

    func close() { timer.stop() }

    func makeView(app: AppModel) -> AnyView { AnyView(SQLServerAgentView(model: self)) }

    // MARK: Loading

    /// Reads Agent's status, then the page showing.
    func load() {
        guard let session = connection.sqlServerSession else { return }
        Task {
            do {
                status = try await SQLServerAgent.status(session: session)
                clock = try await connection.readServerClock()
            } catch {
                if connection.noteFailure(error) { return }
                notice = (SQLServerDataText.message(error), true)
            }
            loadPage()
        }
    }

    /// Reads the page showing.
    func loadPage() {
        switch page {
        case .jobs: loadJobs()
        case .history:
            if jobs.isEmpty { loadJobs() }
            loadHistory()
        case .alerts, .operators, .proxies: loadLists()
        case .log: loadLog(withArchives: logArchives.isEmpty)
        }
    }

    /// Runs `body` with the session and the server's clock, counting loads so only the newest one's result shows.
    private func reading(_ body: @escaping (any SQLServerSession, SQLServerServerClock?) async throws -> Void) {
        guard let session = connection.sqlServerSession else { return }
        isLoading = true
        loadCount += 1
        let count = loadCount
        let clock = clock
        Task {
            defer {
                if count == loadCount {
                    isLoading = false
                    hasLoaded = true
                }
            }
            do {
                try await body(session, clock)
            } catch {
                guard count == loadCount else { return }
                if connection.noteFailure(error) { return }
                notice = (SQLServerDataText.message(error), true)
            }
        }
    }

    func loadJobs() {
        reading { [weak self] session, clock in
            let found = try await SQLServerAgent.jobs(clock: clock, session: session)
            guard let self else { return }
            jobs = found
            if let name = pendingJobName, let job = found.first(where: { $0.name == name }) {
                selectedJobID = job.id
                pendingJobName = nil
            }
            if let id = selectedJobID, !found.contains(where: { $0.id == id }) { selectedJobID = nil }
            if selectedJobID == nil { selectedJobID = found.first?.id }
        }
    }

    func loadHistory() {
        let job = historyJobID
        reading { [weak self] session, clock in
            let found = try await SQLServerAgent.history(of: job, runs: 100, clock: clock, session: session)
            guard let self, job == historyJobID else { return }
            runs = found
        }
    }

    func loadLists() {
        guard let server else { return }
        reading { [weak self] session, clock in
            guard let self else { return }
            switch page {
            case .alerts:
                if let reason = SQLServerAgent.alertsUnavailableReason(server: server) {
                    pageProblems[.alerts] = reason
                    alerts = []
                } else {
                    alerts = try await SQLServerAgent.alerts(clock: clock, session: session)
                }
            case .operators:
                operators = try await SQLServerAgent.operators(clock: clock, session: session)
            case .proxies:
                if let reason = SQLServerAgent.proxiesUnavailableReason(server: server) {
                    pageProblems[.proxies] = reason
                    proxies = []
                } else {
                    proxies = try await SQLServerAgent.proxies(session: session)
                }
            default:
                break
            }
        }
    }

    func loadLog(withArchives: Bool = false) {
        let archive = logArchive
        let search = logSearch.trimmingCharacters(in: .whitespaces)
        reading { [weak self] session, clock in
            if withArchives, let archives = try? await SQLServerAgent.logArchives(clock: clock, session: session) {
                self?.logArchives = archives
            }
            let entries = try await SQLServerAgent.log(archive: archive, search: search.isEmpty ? nil : search, clock: clock, session: session)
            guard let self, archive == logArchive else { return }
            logEntries = entries
        }
    }

    private func restartTimer() {
        timer.start(refreshInterval, window: { [weak self] in self?.hostWindow }) { [weak self] in self?.loadPage() }
    }

    /// Shows what an explorer node stands for: a job, the jobs, alerts, operators, proxies, or one of Agent's logs.
    func show(_ node: RelationalExplorerNode) {
        switch node.kind {
        case "job":
            page = .jobs
            if let id = node.values["job_id"].flatMap(UUID.init(uuidString:)) {
                selectedJobID = id
            } else if let job = jobs.first(where: { $0.name == node.title }) {
                selectedJobID = job.id
            } else {
                pendingJobName = node.title
            }
        case "jobs", "jobActivity", "agent": page = .jobs
        case "alerts", "alert": page = .alerts
        case "operators", "operator": page = .operators
        case "proxies", "proxy": page = .proxies
        case "agentLogs": page = .log
        case "agentLog":
            logArchive = Int(node.values["archive"] ?? "0") ?? 0
            page = .log
        default: break
        }
    }

    // MARK: Jobs

    var shownJobs: [SQLServerAgentJob] {
        let text = jobSearch.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return jobs.sorted(using: jobOrder) }
        return jobs.filter { $0.name.localizedCaseInsensitiveContains(text) || $0.category.localizedCaseInsensitiveContains(text) || $0.owner.localizedCaseInsensitiveContains(text) }
            .sorted(using: jobOrder)
    }

    var selectedJob: SQLServerAgentJob? { jobs.first { $0.id == selectedJobID } }

    /// Whether a Tools menu command can run now.
    func canPerform(_ action: Selector) -> Bool {
        switch action {
        case #selector(SQLServerWindowController.newAgentJob(_:)): return canChange
        case #selector(SQLServerWindowController.startAgentJob(_:)): return canChange && selectedJob.map { !$0.isRunning && $0.isRunnable } == true
        case #selector(SQLServerWindowController.stopAgentJob(_:)): return canChange && selectedJob?.isRunning == true
        case #selector(SQLServerWindowController.toggleAgentJob(_:)): return canChange && selectedJob != nil
        case #selector(SQLServerWindowController.showAgentJobHistory(_:)): return selectedJob != nil
        default: return false
        }
    }

    /// New Job…: the job sheet, empty.
    func newJob() {
        guard canChange else { return }
        SQLServerJobSheetModel.present(connection: connection, details: nil, over: hostWindow) { [weak self] name in
            self?.notice = ("“\(name)” was made.", false)
            self?.loadJobs()
        }
    }

    /// Edit Job…: the job sheet with the job's steps, schedules and notifications read from msdb.
    func editJob(_ id: UUID) {
        guard let session = connection.sqlServerSession else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let details = try await SQLServerAgent.job(id, clock: clock, session: session)
                SQLServerJobSheetModel.present(connection: connection, details: details, over: hostWindow) { [weak self] name in
                    self?.notice = ("“\(name)” was saved.", false)
                    self?.loadJobs()
                }
            } catch {
                if connection.noteFailure(error) { return }
                notice = (SQLServerDataText.message(error), true)
            }
        }
    }

    /// Start Job: reviewed, then queued by Agent; the list reads again as it starts.
    func startSelectedJob(atStep step: String? = nil) {
        guard let job = selectedJob, let session = connection.sqlServerSession else { return }
        SQLServerDataReview.present(title: step.map { "Start “\(job.name)” at step “\($0)”?" } ?? "Start “\(job.name)”?",
                                    message: "SQL Server Agent queues the job and runs it on the server; the list shows it running.",
                                    action: "Start Job", connection: connection, database: "msdb", mode: .together, over: hostWindow,
                                    build: { _ in [SQLServerAgentStatements.startJob(job.id, atStep: step)] },
                                    perform: { _ in try await SQLServerAgent.start(job.id, atStep: step, session: session) },
                                    done: { [weak self] in
                                        self?.notice = ("SQL Server Agent started “\(job.name)”.", false)
                                        self?.followRun()
                                    })
    }

    /// Start Job at Step…: asks which step, from the job's steps.
    func startSelectedJobAtStep() {
        guard let job = selectedJob, let session = connection.sqlServerSession else { return }
        Task {
            guard let details = try? await SQLServerAgent.job(job.id, clock: clock, session: session), !details.steps.isEmpty else { return }
            let alert = NSAlert()
            alert.messageText = "Start “\(job.name)” at which step?"
            alert.informativeText = "The steps before it are skipped."
            let menu = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 300, height: 26), pullsDown: false)
            menu.addItems(withTitles: details.steps.map { "\($0.id). \($0.name)" })
            alert.accessoryView = menu
            alert.addButton(withTitle: "Continue")
            alert.addButton(withTitle: "Cancel")
            guard await CollectionTabModel.confirm(alert, over: hostWindow) else { return }
            startSelectedJob(atStep: details.steps[menu.indexOfSelectedItem].name)
        }
    }

    /// Stop Job.
    func stopSelectedJob() {
        guard let job = selectedJob, let session = connection.sqlServerSession else { return }
        SQLServerDataReview.present(title: "Stop “\(job.name)”?", message: "The step running is cancelled, and the run ends as canceled.",
                                    action: "Stop Job", destructive: true, connection: connection, database: "msdb", mode: .together, over: hostWindow,
                                    build: { _ in [SQLServerAgentStatements.stopJob(job.id)] },
                                    perform: { _ in try await SQLServerAgent.stop(job.id, session: session) },
                                    done: { [weak self] in self?.followRun() })
    }

    /// Enable Job or Disable Job.
    func toggleSelectedJob() {
        guard let job = selectedJob, let session = connection.sqlServerSession else { return }
        let enable = !job.isEnabled
        SQLServerDataReview.present(title: (enable ? "Enable" : "Disable") + " “\(job.name)”?",
                                    message: enable ? "Its schedules run it again." : "Its schedules no longer run it; it can still be started by hand.",
                                    action: enable ? "Enable" : "Disable", connection: connection, database: "msdb", mode: .together, over: hostWindow,
                                    build: { _ in [SQLServerAgentStatements.setJobEnabled(job.id, enable)] },
                                    perform: { _ in try await SQLServerAgent.setEnabled(job.id, enable, session: session) },
                                    done: { [weak self] in self?.loadJobs() })
    }

    /// Delete Job…: the job, its steps and history, and the schedules no other job uses.
    func deleteSelectedJob() {
        guard let job = selectedJob, let session = connection.sqlServerSession else { return }
        SQLServerDataReview.present(title: "Delete “\(job.name)”?", message: "Its steps and history go too, and the schedules no other job uses. This can’t be undone.",
                                    action: "Delete Job", destructive: true, connection: connection, database: "msdb", mode: .together, risk: .delete,
                                    over: hostWindow, build: { _ in [SQLServerAgentStatements.deleteJob(job.id)] },
                                    perform: { _ in try await SQLServerAgent.delete(job.id, session: session) },
                                    done: { [weak self] in
                                        self?.notice = ("“\(job.name)” was deleted.", false)
                                        self?.selectedJobID = nil
                                        self?.loadJobs()
                                    })
    }

    /// Job History: the selected job's runs.
    func showHistoryOfSelectedJob() {
        guard let job = selectedJob else { return }
        historyJobID = job.id
        page = .history
    }

    /// Reads the jobs again a few times after a job starts or stops, to follow it.
    private func followRun() {
        Task { [weak self] in
            for delay in [1, 3, 8] {
                try? await Task.sleep(for: .seconds(delay))
                self?.loadJobs()
            }
        }
    }

    // MARK: History

    /// The history's rows: each run, with its steps' runs under it.
    var historyRows: [SQLServerAgentHistoryRow] {
        runs.filter { outcomeFilter.includes($0.outcome) }.map { run in
            SQLServerAgentHistoryRow(id: "run:\(run.id)", jobID: run.jobID, title: run.jobName, outcome: run.outcome, started: run.started, duration: run.duration,
                                     message: run.message, stepID: nil,
                                     children: run.steps.isEmpty ? nil : run.steps.map { step in
                                         SQLServerAgentHistoryRow(id: "step:\(step.id)", jobID: run.jobID, title: "\(step.stepID). \(step.stepName)", outcome: step.outcome,
                                                                  started: step.started, duration: step.duration, message: step.message, stepID: step.stepID,
                                                                  retries: step.retriesAttempted, sqlMessage: step.sqlMessageID, children: nil)
                                     })
        }
    }

    var selectedHistory: SQLServerAgentHistoryRow? {
        for row in historyRows {
            if row.id == selectedHistoryRow { return row }
            if let child = row.children?.first(where: { $0.id == selectedHistoryRow }) { return child }
        }
        return nil
    }

    /// Reads what the selected step wrote to msdb's step log table.
    func loadStepLog() {
        guard let row = selectedHistory, let step = row.stepID, let session = connection.sqlServerSession else { return }
        Task {
            let log = try? await SQLServerAgent.stepLog(job: row.jobID, step: step, session: session)
            stepLogs[row.id] = log ?? "The step wrote nothing to msdb’s step log table: tick “Log to table” in its advanced options to keep its output there."
        }
    }

    /// Forget History…: the history of the job shown (or every job), older than a number of days, or all of it.
    func purgeHistory(olderThanDays days: Int?) {
        guard let clock, let session = connection.sqlServerSession else { return }
        let date = days.map { clock.now.addingTimeInterval(-Double($0) * 86_400) }
        let sql = SQLServerAgentStatements.purgeHistory(of: historyJobID, olderThan: date, clock: clock)
        let whose = historyJobID.flatMap { id in jobs.first { $0.id == id }?.name }.map { "“\($0)”’s" } ?? "every job’s"
        SQLServerDataReview.present(title: "Forget \(whose) history" + (days.map { " older than \($0) days?" } ?? "?"),
                                    message: "msdb forgets the runs; the jobs stay as they are.", action: "Forget", destructive: true, connection: connection,
                                    database: "msdb", mode: .together, risk: .delete, over: hostWindow, build: { _ in [sql] },
                                    perform: { _ in try await SQLServerAgent.run([sql], session: session) },
                                    done: { [weak self] in self?.loadHistory() })
    }

    // MARK: Alerts, operators and the log

    /// Enables or disables the selected alert.
    func toggleSelectedAlert() {
        guard let alert = alerts.first(where: { $0.id == selectedAlert }), let session = connection.sqlServerSession else { return }
        let sql = SQLServerAgentStatements.setAlertEnabled(alert.name, !alert.isEnabled)
        SQLServerDataReview.present(title: (alert.isEnabled ? "Disable" : "Enable") + " the alert “\(alert.name)”?", message: "", action: alert.isEnabled ? "Disable" : "Enable",
                                    connection: connection, database: "msdb", mode: .together, over: hostWindow, build: { _ in [sql] },
                                    perform: { _ in try await SQLServerAgent.run([sql], session: session) }, done: { [weak self] in self?.loadLists() })
    }

    /// Enables or disables the selected operator.
    func toggleSelectedOperator() {
        guard let person = operators.first(where: { $0.id == selectedOperator }), let session = connection.sqlServerSession else { return }
        let sql = SQLServerAgentStatements.setOperatorEnabled(person.name, !person.isEnabled)
        SQLServerDataReview.present(title: (person.isEnabled ? "Disable" : "Enable") + " the operator “\(person.name)”?", message: "",
                                    action: person.isEnabled ? "Disable" : "Enable", connection: connection, database: "msdb", mode: .together,
                                    over: hostWindow, build: { _ in [sql] }, perform: { _ in try await SQLServerAgent.run([sql], session: session) },
                                    done: { [weak self] in self?.loadLists() })
    }

    /// Start a New Log…: Agent closes its error log and starts another, keeping the old one as an archive.
    func cycleLog() {
        guard let session = connection.sqlServerSession else { return }
        let sql = SQLServerAgentStatements.cycleLog()
        SQLServerDataReview.present(title: "Start a new SQL Server Agent log?", message: "The current log becomes Archive #1, and the oldest archive is deleted.",
                                    action: "Start New Log", connection: connection, database: "msdb", mode: .together, over: hostWindow,
                                    build: { _ in [sql] }, perform: { _ in try await SQLServerAgent.run([sql], session: session) },
                                    done: { [weak self] in
                                        self?.logArchive = 0
                                        self?.loadLog(withArchives: true)
                                    })
    }

    /// New Job from a Task…: one of the library's backup or maintenance tasks on this connection, made a job.
    var schedulableTasks: [TaskDefinition] {
        guard let app = connection.workspace?.app else { return [] }
        return app.tasks.library.tasks.filter { task in
            switch task.job {
            case .sqlServerBackup(let backup): backup.connectionID == connection.id
            case .sqlServerMaintenance(let maintenance): maintenance.connectionID == connection.id
            default: false
            }
        }
    }

    /// Schedules a task on the server.
    func schedule(_ task: TaskDefinition) {
        SQLServerScheduleOnServerModel.present(definition: task, app: connection.workspace?.app, over: hostWindow) { [weak self] in self?.loadJobs() }
    }
}

/// A row of the history: a job's run, or one of its steps' runs under it.
struct SQLServerAgentHistoryRow: Identifiable, Hashable {
    let id: String
    let jobID: UUID
    let title: String
    let outcome: SQLServerAgentRunOutcome
    let started: Date?
    let duration: Int
    let message: String
    /// The step's number, for a step's run.
    let stepID: Int?
    var retries = 0
    var sqlMessage: Int?
    var children: [SQLServerAgentHistoryRow]?
}

// MARK: The tab

struct SQLServerAgentView: View {
    @Bindable var model: SQLServerAgentTabModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: SQLServerDataConnectionDisplay(model.connection), tool: "SQL Server Agent") {
                if model.page == .jobs {
                    BarButton(title: "New Job…", symbol: "plus", help: "Make a new job", isDisabled: !model.canChange) { model.newJob() }
                    if !model.schedulableTasks.isEmpty {
                        Menu {
                            ForEach(model.schedulableTasks) { task in
                                Button(task.name) { model.schedule(task) }
                            }
                        } label: {
                            Label("From a Task", systemImage: "checklist")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .disabled(!model.canChange)
                        .help("Make a job that runs one of PuggleDB’s backup or maintenance tasks on the server")
                    }
                    BarDivider()
                    Menu {
                        Picker("Read the Jobs Again", selection: $model.refreshInterval) {
                            ForEach(SQLServerDataRefresh.allCases) { interval in Text(interval.title).tag(interval) }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Image(systemName: model.refreshInterval == .off ? "timer" : "timer.circle.fill")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(model.refreshInterval == .off ? "Read the jobs again every few seconds" : "Reading the jobs again \(model.refreshInterval.title.lowercased())")
                    .accessibilityLabel("Read the jobs again automatically")
                }
                BarButton(symbol: "arrow.clockwise", help: "Read again") { model.loadPage() }
            }
            Divider()
            if let problem = model.status?.problem {
                SQLServerDataBanner(text: problem)
                Divider()
            }
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            RelationalToolFilterBar {
                Picker("Page", selection: $model.page) {
                    ForEach(SQLServerAgentTabModel.Page.allCases) { page in Text(page.rawValue).tag(page) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                switch model.page {
                case .jobs:
                    RelationalSearchField(text: $model.jobSearch, placeholder: "Search jobs")
                case .history:
                    Picker("Job", selection: $model.historyJobID) {
                        Text("Every Job").tag(UUID?.none)
                        ForEach(model.jobs) { job in Text(job.name).tag(Optional(job.id)) }
                    }
                    .fixedSize()
                    Picker("Outcome", selection: $model.outcomeFilter) {
                        ForEach(SQLServerAgentTabModel.OutcomeFilter.allCases) { filter in Text(filter.rawValue).tag(filter) }
                    }
                    .fixedSize()
                case .log:
                    Picker("Log", selection: $model.logArchive) {
                        Text("Current").tag(0)
                        ForEach(model.logArchives.filter { $0.id > 0 }) { archive in
                            Text("Archive #\(archive.id)" + (archive.date.map { " (" + SQLServerDataTime.short($0, in: model.zone) + ")" } ?? "")).tag(archive.id)
                        }
                    }
                    .fixedSize()
                    RelationalSearchField(text: $model.logSearch, placeholder: "Search the log")
                        .onSubmit { model.loadLog() }
                default:
                    EmptyView()
                }
            }
            Divider()
            Group {
                switch model.page {
                case .jobs: SQLServerAgentJobsPage(model: model)
                case .history: SQLServerAgentHistoryPage(model: model)
                case .alerts: SQLServerAgentAlertsPage(model: model)
                case .operators: SQLServerAgentOperatorsPage(model: model)
                case .proxies: SQLServerAgentProxiesPage(model: model)
                case .log: SQLServerAgentLogPage(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            RelationalStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text(statusText)
                Spacer()
                Text(SQLServerDataTime.zoneNote(model.clock)).foregroundStyle(Theme.textTertiary)
            }
        }
        .background(Theme.surface)
        .onAppear { if !model.hasLoaded && !model.isLoading { model.load() } }
    }

    private var statusText: String {
        switch model.page {
        case .jobs:
            let running = model.jobs.filter(\.isRunning).count
            return SQLServerDataCount.count(model.jobs.count, "job") + (running > 0 ? ", \(running) running" : "")
        case .history: return SQLServerDataCount.count(model.runs.count, "run")
        case .alerts: return SQLServerDataCount.count(model.alerts.count, "alert")
        case .operators: return SQLServerDataCount.count(model.operators.count, "operator")
        case .proxies: return SQLServerDataCount.count(model.proxies.count, "proxy", "proxies")
        case .log: return SQLServerDataCount.count(model.logEntries.count, "line")
        }
    }
}

/// A line under a tool's header saying what stands in its way, with what to do.
struct SQLServerDataBanner: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
            Text(text).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Theme.warning.opacity(0.1))
    }
}

/// How a run ended, as an icon and its color.
enum SQLServerAgentOutcomeStyle {
    static func symbol(_ outcome: SQLServerAgentRunOutcome?) -> String {
        switch outcome {
        case .succeeded?: "checkmark.circle.fill"
        case .failed?: "xmark.octagon.fill"
        case .canceled?: "stop.circle.fill"
        case .retry?: "arrow.clockwise.circle.fill"
        case .inProgress?: "play.circle.fill"
        case .unknown?, nil: "circle.dashed"
        }
    }

    static func color(_ outcome: SQLServerAgentRunOutcome?) -> Color {
        switch outcome {
        case .succeeded?: Theme.success
        case .failed?: Theme.danger
        case .retry?: Theme.warning
        case .inProgress?: Theme.accent
        case .canceled?, .unknown?, nil: Theme.textTertiary
        }
    }
}

/// The job activity list, and the selected job's facts.
struct SQLServerAgentJobsPage: View {
    @Bindable var model: SQLServerAgentTabModel

    var body: some View {
        VSplitView {
            table.frame(minHeight: 180, idealHeight: 340)
            detail.frame(minHeight: 110, idealHeight: 150)
        }
    }

    private var table: some View {
        Table(model.shownJobs, selection: $model.selectedJobID, sortOrder: $model.jobOrder) {
            TableColumn("Name", value: \.name) { job in
                HStack(spacing: 6) {
                    Image(systemName: "clock").foregroundStyle(job.isEnabled ? Theme.accent : Theme.textTertiary).frame(width: 14)
                    Text(job.name).foregroundStyle(job.isEnabled ? Theme.textPrimary : Theme.textTertiary).lineLimit(1)
                    if !job.isEnabled { RelationalBadge(text: "Disabled", color: Theme.textSecondary) }
                }
            }
            .width(min: 140, ideal: 220)
            TableColumn("Status", value: \.statusText) { job in
                if job.isRunning {
                    Label(job.lastExecutedStep.map { "Running (after step \($0))" } ?? "Running", systemImage: "play.circle.fill")
                        .foregroundStyle(Theme.accentText).lineLimit(1)
                } else {
                    Text(job.isRunnable ? "Idle" : (job.stepCount == 0 ? "No steps" : "Not runnable")).foregroundStyle(Theme.textSecondary)
                }
            }
            .width(min: 70, ideal: 110)
            TableColumn("Last Run", value: \.lastRunOrNever) { job in
                HStack(spacing: 4) {
                    Image(systemName: SQLServerAgentOutcomeStyle.symbol(job.lastRunOutcome)).foregroundStyle(SQLServerAgentOutcomeStyle.color(job.lastRunOutcome))
                        .accessibilityLabel(job.lastRunOutcome?.displayName ?? "Never run")
                    Text(job.lastRun.map { SQLServerDataTime.short($0, in: model.zone) } ?? "Never").foregroundStyle(Theme.textSecondary)
                }
                .help(job.lastRunMessage ?? "")
            }
            .width(min: 100, ideal: 140)
            TableColumn("Took", value: \.tookOrNone) { job in Text(job.lastRunDuration.map(SQLServerDataTime.duration) ?? "").monospacedDigit().foregroundStyle(Theme.textSecondary) }
                .width(min: 40, ideal: 70)
            TableColumn("Next Run", value: \.nextRunOrNever) { job in
                Text(job.nextRun.map { SQLServerDataTime.short($0, in: model.zone) } ?? (job.isScheduled ? "" : "Not scheduled"))
                    .foregroundStyle(job.isScheduled && job.isEnabled ? Theme.textPrimary : Theme.textTertiary)
            }
            .width(min: 90, ideal: 130)
            TableColumn("Category", value: \.category) { job in Text(job.category).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 80, ideal: 150)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: UUID.self) { ids in
            if let id = ids.first, let job = model.jobs.first(where: { $0.id == id }) {
                Button("Start Job") { model.selectedJobID = id; model.startSelectedJob() }.disabled(!model.canChange || job.isRunning || !job.isRunnable)
                Button("Start Job at Step…") { model.selectedJobID = id; model.startSelectedJobAtStep() }.disabled(!model.canChange || job.isRunning || job.stepCount < 2)
                Button("Stop Job") { model.selectedJobID = id; model.stopSelectedJob() }.disabled(!model.canChange || !job.isRunning)
                Divider()
                Button("Edit Job…") { model.editJob(id) }
                Button(job.isEnabled ? "Disable Job" : "Enable Job") { model.selectedJobID = id; model.toggleSelectedJob() }.disabled(!model.canChange)
                Button("Job History") { model.selectedJobID = id; model.showHistoryOfSelectedJob() }
                Divider()
                Button("Delete Job…") { model.selectedJobID = id; model.deleteSelectedJob() }.disabled(!model.canChange)
            }
        } primaryAction: { ids in
            if let id = ids.first { model.editJob(id) }
        }
        .overlay {
            if model.shownJobs.isEmpty, model.hasLoaded, !model.isLoading {
                EmptyStateView(symbol: "clock.arrow.2.circlepath", title: model.jobSearch.isEmpty ? "No Jobs" : "No Matches",
                               message: model.jobSearch.isEmpty ? "SQL Server Agent has no jobs this login can see." : "No job has “\(model.jobSearch)” in it.",
                               buttonTitle: model.jobSearch.isEmpty && model.canChange ? "New Job…" : nil, action: { model.newJob() })
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let job = model.selectedJob {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 18) {
                    SQLServerDataFact("Owner", job.owner)
                    SQLServerDataFact("Steps", "\(job.stepCount)")
                    SQLServerDataFact("Schedules", "\(job.scheduleCount)")
                    SQLServerDataFact("Created", SQLServerDataTime.short(job.created, in: model.zone))
                    SQLServerDataFact("Changed", SQLServerDataTime.short(job.modified, in: model.zone))
                    if job.isRunning { SQLServerDataFact("Running since", SQLServerDataTime.short(job.runStarted, in: model.zone)) }
                    Spacer()
                    Button("Edit Job…") { model.editJob(job.id) }
                    Button(job.isRunning ? "Stop" : "Start") { job.isRunning ? model.stopSelectedJob() : model.startSelectedJob() }
                        .disabled(!model.canChange || (!job.isRunning && !job.isRunnable))
                }
                if !job.description.isEmpty {
                    Text(job.description).font(.db(12)).foregroundStyle(Theme.textSecondary).lineLimit(2)
                }
                if let message = job.lastRunMessage {
                    Text("Last run: " + message).font(.db(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(3).textSelection(.enabled)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            EmptyStateView(symbol: "clock", title: "Select a Job", message: "Its owner, steps, schedules and last run show here.")
        }
    }
}

// MARK: What the columns sort by

/// What the jobs' columns show, which a click on their header sorts by, blanks first.
fileprivate extension SQLServerAgentJob {
    var statusText: String {
        if isRunning { return lastExecutedStep.map { "Running (after step \($0))" } ?? "Running" }
        return isRunnable ? "Idle" : (stepCount == 0 ? "No steps" : "Not runnable")
    }
    var lastRunOrNever: Date { lastRun ?? .distantPast }
    var tookOrNone: Int { lastRunDuration ?? -1 }
    var nextRunOrNever: Date { nextRun ?? .distantPast }
}
