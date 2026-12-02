import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Server Logs tab of a MySQL connection: the error log (`performance_schema.error_log`, MySQL 8.0.22 and later)
/// with its priorities, the slow query log and the general query log (when the server writes them to tables), newest
/// first, searched here. When a log can't be read, the tab says why and what to change (on Amazon Aurora, the
/// instance's DB parameter group). Rotate… starts the slow or general log afresh, shown first: Aurora's
/// `mysql.rds_rotate_…` procedures (which keep the earlier rows in a backup table the slow log can show), or emptying
/// the log table elsewhere.
@Observable
final class MySQLServerLogsModel: MySQLServerTool {
    enum Log: String, CaseIterable, Identifiable {
        case error = "Error Log"
        case slow = "Slow Query Log"
        case general = "General Query Log"
        var id: Self { self }
    }

    static let identity = MySQLToolKind.logs.identity()
    /// How many entries a reading lists.
    static let limits = [100, 500, 2_000]
    /// The error log's priorities, as the server writes them.
    static let priorities = ["System", "Error", "Warning", "Note"]

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    var log: Log = .error { didSet { if log != oldValue { refresh() } } }
    var limit = 500 { didSet { if limit != oldValue { refresh() } } }
    var search = ""
    var priorities: Set<String> = Set(priorities) { didSet { if priorities != oldValue { refresh() } } }
    /// The slow log's earlier rows, which Amazon Aurora's rotation moved to `mysql.slow_log_backup`.
    var readsBackup = false { didSet { if readsBackup != oldValue { refresh() } } }
    private(set) var settings: MySQLLogSettings?
    private(set) var errorEntries: [MySQLErrorLogEntry] = []
    private(set) var slowEntries: [MySQLSlowLogEntry] = []
    private(set) var generalEntries: [MySQLGeneralLogEntry] = []
    private(set) var loaded: Set<Log> = []
    private(set) var isLoading = false
    private(set) var problem: String?
    var notice: (text: String, isError: Bool)?
    var selectedSlow: MySQLSlowLogEntry.ID?

    init(connection: RelationalOpenConnection, log: Log = .error) {
        self.connection = connection
        self.log = log
    }

    var tabTitle: String { MySQLToolKind.logs.title }
    var tabSymbol: String { MySQLToolKind.logs.symbol }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(MySQLServerLogsView(model: self)) }

    func close() {}

    func refresh() {
        Task { await load() }
    }

    /// Why the log in front can't be read here, or nil.
    var unavailableReason: String? {
        guard let server else { return nil }
        switch log {
        case .error: return MySQLLogs.errorLogUnavailableReason(server: server)
        case .slow: return settings.flatMap { MySQLLogs.slowLogUnavailableReason(settings: $0, server: server) }
        case .general: return settings.flatMap { MySQLLogs.generalLogUnavailableReason(settings: $0, server: server) }
        }
    }

    /// Reads the logs' settings (the first time), then the log in front.
    func load() async {
        guard let session else {
            problem = mySQLServerNotConnected
            return
        }
        isLoading = true
        let log = log
        defer {
            isLoading = false
            loaded.insert(log)
        }
        do {
            if settings == nil || log != .error { settings = try await MySQLLogs.settings(session: session) }
            guard unavailableReason == nil else {
                problem = nil
                return
            }
            switch log {
            case .error:
                errorEntries = try await MySQLLogs.errorLog(limit: limit, priorities: priorities.count == Self.priorities.count ? nil : Array(priorities),
                                                            session: session)
            case .slow:
                slowEntries = try await MySQLLogs.slowLog(limit: limit, fromBackup: readsBackup && isAurora, session: session)
            case .general:
                generalEntries = try await MySQLLogs.generalLog(limit: limit, session: session)
            }
            problem = nil
        } catch {
            if error is CancellationError { return }
            if connection.noteFailure(error) { return }
            problem = MySQLServerText.message(error)
        }
    }

    var shownErrors: [MySQLErrorLogEntry] {
        errorEntries.filter { MySQLServerText.matches(search, $0.message, $0.subsystem, $0.errorCode, $0.priority) }
    }

    var shownSlow: [MySQLSlowLogEntry] {
        slowEntries.filter { MySQLServerText.matches(search, $0.sql, $0.userHost, $0.database) }
    }

    var shownGeneral: [MySQLGeneralLogEntry] {
        generalEntries.filter { MySQLServerText.matches(search, $0.argument, $0.command, $0.userHost) }
    }

    /// Why the log in front can't be rotated from here; nil when it can.
    var rotateRefusal: String? {
        guard log != .error else { return "The error log can’t be rotated from here." }
        if let reason = unavailableReason { return reason }
        return editRefusal(.logs)
    }

    /// Rotate…: starts the slow or general log afresh, after showing how.
    func rotate() {
        guard let server, rotateRefusal == nil else { return }
        let slow = log == .slow
        let change = slow ? MySQLLogs.rotateSlowLog(server: server) : MySQLLogs.rotateGeneralLog(server: server)
        let name = slow ? "slow query log" : "general query log"
        let review = MySQLServerChangeReview(
            title: isAurora ? "Rotate the \(name)?" : "Empty the \(name)?",
            message: isAurora ? "Amazon Aurora moves the log’s rows to its backup table and starts the log afresh."
                : "Every row of the \(name) table is deleted; the server keeps writing new ones.",
            actionTitle: isAurora ? "Rotate" : "Empty Log", isDestructive: !isAurora, risk: isAurora ? .edit : .bulk, connection: connection, area: .logs,
            change: change)
        review.onDone = { [weak self] _ in
            self?.notice = (self?.isAurora == true ? "The \(name) was rotated." : "The \(name) was emptied.", false)
            self?.refresh()
        }
        review.present(over: hostWindow)
    }

    var selectedSlowEntry: MySQLSlowLogEntry? { slowEntries.first { $0.id == selectedSlow } }
}

// MARK: The view

/// The Server Logs tab: the log chosen in the header, its filters, and its entries.
struct MySQLServerLogsView: View {
    @Bindable var model: MySQLServerLogsModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: MySQLServerConnectionDisplay(model.connection), tool: "Server Logs") {
                Picker("Log", selection: $model.log) {
                    ForEach(MySQLServerLogsModel.Log.allCases) { log in Text(log.rawValue).tag(log) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .accessibilityLabel("Log")
            }
            Divider()
            RelationalToolFilterBar {
                RelationalSearchField(text: $model.search, placeholder: "Search the log", width: 200)
                if model.log == .error {
                    ForEach(MySQLServerLogsModel.priorities, id: \.self) { priority in
                        Toggle(priority, isOn: Binding(get: { model.priorities.contains(priority) }, set: { on in
                            if on { model.priorities.insert(priority) } else if model.priorities.count > 1 { model.priorities.remove(priority) }
                        }))
                    }
                }
                if model.log == .slow, model.isAurora {
                    Toggle("Earlier rows", isOn: $model.readsBackup).help("Show the rows Amazon Aurora’s last rotation moved to mysql.slow_log_backup")
                }
                Picker("Show", selection: $model.limit) {
                    ForEach(MySQLServerLogsModel.limits, id: \.self) { limit in Text("Newest \(limit.formatted())").tag(limit) }
                }
                .labelsHidden()
                .fixedSize()
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Read the log again") { model.refresh() }
                if model.log != .error {
                    BarDivider()
                    BarButton(title: model.isAurora ? "Rotate…" : "Empty Log…", symbol: "arrow.triangle.2.circlepath",
                              help: model.rotateRefusal ?? (model.isAurora ? "Start the log afresh, keeping its rows in the backup table" : "Delete the log’s rows"),
                              isDisabled: model.rotateRefusal != nil) { model.rotate() }
                }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if let reason = model.unavailableReason {
                MySQLServerUnavailableView(symbol: "doc.text.magnifyingglass", title: "\(model.log.rawValue) Isn’t Available Here", reason: reason)
            } else {
                Group {
                    switch model.log {
                    case .error: errorTable
                    case .slow: slowPane
                    case .general: generalTable
                    }
                }
                .frame(maxHeight: .infinity)
            }
            Divider()
            RelationalStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text(summary)
                Spacer()
                if model.log == .slow, let settings = model.settings {
                    Text("Statements slower than \(MySQLServerText.duration(seconds: settings.longQueryTime))\(settings.logsQueriesNotUsingIndexes ? ", and those without an index" : "")")
                        .foregroundStyle(Theme.textTertiary).lineLimit(1)
                }
            }
        }
        .background(Theme.surface)
        .task { if model.loaded.isEmpty { await model.load() } }
    }

    private var summary: String {
        switch model.log {
        case .error: MySQLServerText.plural(model.shownErrors.count, "entry", "entries")
        case .slow: MySQLServerText.plural(model.shownSlow.count, "slow statement")
        case .general: MySQLServerText.plural(model.shownGeneral.count, "entry", "entries")
        }
    }

    private func overlay(isEmpty: Bool) -> some View {
        MySQLServerLoadOverlay(isLoading: !model.loaded.contains(model.log), isEmpty: isEmpty, problem: model.problem, emptySymbol: "doc.text",
                               emptyTitle: "Nothing Logged", emptyMessage: "The log has no entries that match.")
    }

    private var errorTable: some View {
        Table(model.shownErrors) {
            TableColumn("Time") { entry in
                Text(MySQLServerText.when(entry.time)).foregroundStyle(Theme.textSecondary).lineLimit(1).help(MySQLServerText.full(entry.time))
            }
            .width(min: 70, ideal: 120)
            TableColumn("Priority") { entry in
                Text(entry.priority).foregroundStyle(entry.isError ? Theme.danger : entry.priority == "Warning" ? Theme.warning : Theme.textSecondary)
            }
            .width(min: 50, ideal: 70)
            TableColumn("Code") { entry in Text(entry.errorCode ?? "").font(.code(11)).foregroundStyle(Theme.textSecondary) }
                .width(min: 60, ideal: 90)
            TableColumn("Part") { entry in Text(entry.subsystem ?? "").foregroundStyle(Theme.textSecondary) }
                .width(min: 50, ideal: 70)
            TableColumn("Message") { entry in Text(entry.message).lineLimit(2).help(entry.message) }
                .width(min: 200, ideal: 520)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: MySQLErrorLogEntry.ID.self) { ids in
            if let entry = model.errorEntries.first(where: { ids.contains($0.id) }) {
                Button("Copy Message") { MySQLServerText.copy(entry.message) }
            }
        }
        .overlay { overlay(isEmpty: model.shownErrors.isEmpty) }
    }

    private var slowPane: some View {
        VSplitView {
            Table(model.shownSlow, selection: $model.selectedSlow) {
                TableColumn("Started") { entry in
                    Text(MySQLServerText.when(entry.start)).foregroundStyle(Theme.textSecondary).lineLimit(1).help(MySQLServerText.full(entry.start))
                }
                .width(min: 70, ideal: 120)
                TableColumn("Took") { entry in Text(MySQLServerText.duration(seconds: entry.queryTime)).monospacedDigit() }
                    .width(min: 50, ideal: 70)
                TableColumn("Lock") { entry in
                    Text(MySQLServerText.duration(seconds: entry.lockTime)).monospacedDigit().foregroundStyle(Theme.textSecondary)
                }
                .width(min: 40, ideal: 60)
                TableColumn("Examined") { entry in Text(entry.rowsExamined.formatted()).monospacedDigit() }
                    .width(min: 50, ideal: 80)
                TableColumn("Sent") { entry in Text(entry.rowsSent.formatted()).monospacedDigit().foregroundStyle(Theme.textSecondary) }
                    .width(min: 40, ideal: 60)
                TableColumn("Database") { entry in Text(entry.database ?? "").lineLimit(1) }
                    .width(min: 50, ideal: 80)
                TableColumn("Account") { entry in Text(entry.userHost).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                    .width(min: 60, ideal: 130)
                TableColumn("Statement") { entry in
                    Text(MySQLServerText.oneLine(entry.sql)).font(.code(11)).lineLimit(1).help(entry.sql)
                }
                .width(min: 160, ideal: 360)
            }
            .font(.db(12))
            .contextMenu(forSelectionType: MySQLSlowLogEntry.ID.self) { ids in
                if let entry = model.slowEntries.first(where: { ids.contains($0.id) }) {
                    Button("Copy Statement") { MySQLServerText.copy(entry.sql) }
                }
            }
            .overlay { overlay(isEmpty: model.shownSlow.isEmpty) }
            .frame(minHeight: 180, idealHeight: 360)
            Group {
                if let entry = model.selectedSlowEntry {
                    MySQLServerCodeBox(text: entry.sql, accessibilityLabel: "The slow statement").padding(12)
                } else {
                    Text("Select a statement to read it in full.").font(.db(12)).foregroundStyle(Theme.textTertiary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minHeight: 90, idealHeight: 140)
            .background(Theme.canvas)
        }
    }

    private var generalTable: some View {
        Table(model.shownGeneral) {
            TableColumn("Time") { entry in
                Text(MySQLServerText.when(entry.time)).foregroundStyle(Theme.textSecondary).lineLimit(1).help(MySQLServerText.full(entry.time))
            }
            .width(min: 70, ideal: 120)
            TableColumn("Connection") { entry in Text(entry.processID.map(String.init) ?? "").font(.code(11)) }
                .width(min: 50, ideal: 70)
            TableColumn("Account") { entry in Text(entry.userHost).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 60, ideal: 130)
            TableColumn("Command") { entry in Text(entry.command).lineLimit(1) }
                .width(min: 50, ideal: 80)
            TableColumn("Statement") { entry in Text(MySQLServerText.oneLine(entry.argument)).font(.code(11)).lineLimit(1).help(entry.argument) }
                .width(min: 160, ideal: 420)
        }
        .font(.db(12))
        .overlay { overlay(isEmpty: model.shownGeneral.isEmpty) }
    }
}
