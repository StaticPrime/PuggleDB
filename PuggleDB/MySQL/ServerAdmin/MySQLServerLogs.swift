import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Server Logs tab of a MySQL connection: the error log (`performance_schema.error_log`, MySQL 8.0.22 and later)
/// with its priorities, the slow query log and the general query log (when the server writes them to tables), newest
/// first, searched here. When a log can't be read, the tab says why and what to change: on MySQL it offers Turn On…,
/// which turns the log on and adds TABLE to `log_output` with SET PERSIST (shown first); on Amazon Aurora and Amazon RDS
/// it names the instance's DB parameter group. On MySQL a log that's on has Turn Off…, which turns it off again with SET
/// PERSIST of its switch (shown first). Rotate… starts the slow or general log afresh, shown first: on Aurora and RDS,
/// RDS's `mysql.rds_rotate_…` procedures (which keep the earlier rows in a backup table the slow log can show), or
/// emptying the log table elsewhere. A log that's off, or written to a file now, keeps the rows it wrote to its table, which
/// show under a line saying so.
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
    /// The slow log's earlier rows, which Amazon RDS's rotation (Aurora's too) moved to `mysql.slow_log_backup`.
    var readsBackup = false { didSet { if readsBackup != oldValue { refresh() } } }
    private(set) var settings: MySQLLogSettings?
    private(set) var errorEntries: [MySQLErrorLogEntry] = []
    private(set) var slowEntries: [MySQLSlowLogEntry] = []
    private(set) var generalEntries: [MySQLGeneralLogEntry] = []
    /// The logs read so far (one that can't be read here counts: the tab says why).
    private(set) var loaded: Set<Log> = []
    let reading = MySQLServerReading()
    var notice: (text: String, isError: Bool)?
    var selectedError: MySQLErrorLogEntry.ID?
    var selectedSlow: MySQLSlowLogEntry.ID?
    var selectedGeneral: MySQLGeneralLogEntry.ID?
    /// Each log's columns its list is sorted by, from clicks on their headers; empty for the server's order.
    var errorSortOrder: [KeyPathComparator<MySQLErrorLogEntry>] = []
    var slowSortOrder: [KeyPathComparator<MySQLSlowLogEntry>] = []
    var generalSortOrder: [KeyPathComparator<MySQLGeneralLogEntry>] = []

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

    var isLoading: Bool { reading.isReading }
    var problem: String? { reading.problem }

    /// The log in front waits for an answer: it's being read, or hasn't been read yet and nothing went wrong.
    var isPending: Bool { isLoading || (!loaded.contains(log) && problem == nil) }

    /// Why the log in front can't be read here, or nil.
    var unavailableReason: String? { server.flatMap { unavailableReason(of: log, settings: settings, server: $0) } }

    /// Why a log can't be read with these settings, or nil when it can (or its settings aren't known yet).
    private func unavailableReason(of log: Log, settings: MySQLLogSettings?, server: MySQLServerInfo) -> String? {
        switch log {
        case .error: MySQLLogs.errorLogUnavailableReason(server: server)
        case .slow: settings.flatMap { MySQLLogs.slowLogUnavailableReason(settings: $0, server: server, isAmazonRDS: access.isAmazonRDS) }
        case .general: settings.flatMap { MySQLLogs.generalLogUnavailableReason(settings: $0, server: server, isAmazonRDS: access.isAmazonRDS) }
        }
    }

    /// What's over that reason: that the log is off, when it is.
    var unavailableTitle: String {
        switch log {
        case .slow where settings?.slowLogIsOn == false, .general where settings?.generalLogIsOn == false: "The \(log.rawValue) Is Off"
        default: "\(log.rawValue) Isn’t Available Here"
        }
    }

    /// A log's entries, as read.
    private enum Entries {
        /// The log can't be read here: the tab says why.
        case unavailable
        case error([MySQLErrorLogEntry])
        case slow([MySQLSlowLogEntry])
        case general([MySQLGeneralLogEntry])
    }

    private func entries(of log: Log, settings: MySQLLogSettings?, session: any MySQLSession) async throws -> Entries {
        guard unavailableReason(of: log, settings: settings, server: session.server) != nil else { return try await entries(of: log, session: session) }
        guard log != .error else { return .unavailable }
        // What it wrote to its table before; an account that may not read that is told only why the log can't be read.
        do {
            return try await entries(of: log, session: session)
        } catch DatabaseError.configuration {
            return .unavailable
        } catch let error as any RelationalServerError where !error.isTimeout {
            return .unavailable
        }
    }

    private func entries(of log: Log, session: any MySQLSession) async throws -> Entries {
        switch log {
        case .error:
            return .error(try await MySQLLogs.errorLog(limit: limit, priorities: priorities.count == Self.priorities.count ? nil : Array(priorities),
                                                       session: session))
        case .slow:
            return .slow(try await MySQLLogs.slowLog(limit: limit, fromBackup: readsBackup && isManagedByAWS, isAmazonRDS: access.isAmazonRDS, session: session))
        case .general:
            return .general(try await MySQLLogs.generalLog(limit: limit, session: session))
        }
    }

    /// Reads the logs' settings, then the log in front; whether it did.
    @discardableResult
    func load() async -> Bool {
        let log = log
        guard let (settings, entries) = await reading.read(on: connection, { session in
            access.findAmazonRDS(with: session)
            let settings = try await MySQLLogs.settings(session: session)
            return (settings, try await entries(of: log, settings: settings, session: session))
        }) else { return false }
        self.settings = settings
        switch entries {
        case .unavailable where log == .slow: slowEntries = []
        case .unavailable where log == .general: generalEntries = []
        case .unavailable: break
        case .error(let entries): errorEntries = entries
        case .slow(let entries): slowEntries = entries
        case .general(let entries): generalEntries = entries
        }
        loaded.insert(log)
        return true
    }

    /// The log in front isn't written to its table now, and the rows it wrote there before show.
    var showsKeptRows: Bool {
        guard unavailableReason != nil else { return false }
        return switch log {
        case .error: false
        case .slow: !slowEntries.isEmpty
        case .general: !generalEntries.isEmpty
        }
    }

    /// What the line over those rows says.
    var keptRowsNote: String {
        let isOff = log == .slow ? settings?.slowLogIsOn == false : settings?.generalLogIsOn == false
        return "The \(log.rawValue.lowercased()) " + (isOff ? "is off. These are the rows it wrote to its table before."
            : "isn’t written to its table now. These are the rows it wrote there before.")
    }

    /// Whether what was read of the log in front still shows (its entries, or why it can't be read here), so a reading that
    /// failed since says so in a bar over it.
    var showsEarlierReading: Bool {
        if unavailableReason != nil { return true }
        return switch log {
        case .error: !errorEntries.isEmpty
        case .slow: !slowEntries.isEmpty
        case .general: !generalEntries.isEmpty
        }
    }

    var shownErrors: [MySQLErrorLogEntry] {
        let shown = errorEntries.filter { MySQLServerText.matches(search, $0.message, $0.subsystem, $0.errorCode, $0.priority) }
        return errorSortOrder.isEmpty ? shown : shown.sorted(using: errorSortOrder)
    }

    var shownSlow: [MySQLSlowLogEntry] {
        let shown = slowEntries.filter { MySQLServerText.matches(search, $0.sql, $0.userHost, $0.database) }
        return slowSortOrder.isEmpty ? shown : shown.sorted(using: slowSortOrder)
    }

    var shownGeneral: [MySQLGeneralLogEntry] {
        let shown = generalEntries.filter { MySQLServerText.matches(search, $0.argument, $0.command, $0.userHost) }
        return generalSortOrder.isEmpty ? shown : shown.sorted(using: generalSortOrder)
    }

    /// Why the log in front can't be rotated from here; nil when it can. A log that's off, or written to a file now, can
    /// be: its table keeps the rows it wrote before.
    var rotateRefusal: String? {
        guard log != .error else { return "The error log can’t be rotated from here." }
        return editRefusal(.logs)
    }

    /// Rotate…: starts the slow or general log afresh, after showing how.
    func rotate() {
        guard let server, rotateRefusal == nil else { return }
        let slow = log == .slow
        let isAmazonRDS = access.isAmazonRDS
        let change = slow ? MySQLLogs.rotateSlowLog(server: server, isAmazonRDS: isAmazonRDS) : MySQLLogs.rotateGeneralLog(server: server, isAmazonRDS: isAmazonRDS)
        let name = slow ? "slow query log" : "general query log"
        let rotates = isManagedByAWS
        let review = MySQLServerChangeReview(
            title: rotates ? "Rotate the \(name)?" : "Empty the \(name)?",
            message: rotates ? "\(isAurora ? "Amazon Aurora" : "Amazon RDS") moves the log’s rows to its backup table and starts the log afresh."
                : "Every row the \(name) wrote to its table is deleted." + (unavailableReason == nil ? " The server keeps writing new ones." : ""),
            actionTitle: rotates ? "Rotate" : "Empty Log", isDestructive: !rotates, risk: rotates ? .edit : .bulk, connection: connection, area: .logs,
            change: change)
        review.onDone = { [weak self] _ in
            self?.notice = (rotates ? "The \(name) was rotated." : "The \(name) was emptied.", false)
            self?.refresh()
        }
        review.present(over: hostWindow)
    }

    var selectedErrorEntry: MySQLErrorLogEntry? { errorEntries.first { $0.id == selectedError } }
    var selectedSlowEntry: MySQLSlowLogEntry? { slowEntries.first { $0.id == selectedSlow } }
    var selectedGeneralEntry: MySQLGeneralLogEntry? { generalEntries.first { $0.id == selectedGeneral } }

    // MARK: Turning a log on

    /// The change that lets PuggleDB read the slow or general log in front when it can't, as the Kit writes it
    /// (`MySQLLogs.tableLogging`, the statements the tab's sentence names): SET PERSIST log_output with TABLE (and FILE
    /// kept when a log that's on writes to the file, so it carries on), then SET PERSIST for the log's own switch when
    /// it's off. Nil for the error log, for a log PuggleDB can read already, and on Amazon Aurora and Amazon RDS (whose logs
    /// are set in the instance's DB parameter group).
    var turnOnChange: MySQLServerAdminChange? {
        guard log != .error, !isManagedByAWS, unavailableReason != nil, let settings, let server else { return nil }
        let change = MySQLLogs.tableLogging(slowLog: log == .slow, generalLog: log == .general, settings: settings, server: server)
        return change.isEmpty ? nil : change
    }

    /// Whether a change to log_output keeps FILE beside TABLE (a log that's on writes to the file now, and carries on).
    static func keepsFileLogging(_ change: MySQLServerAdminChange) -> Bool {
        change.statements.contains { $0.hasPrefix("SET PERSIST log_output") && $0.contains("FILE") }
    }

    /// Why Turn On… and Turn Off… can't change the server's settings here (a read-only connection, or a privilege the
    /// server said the account lacks); nil when they can.
    var turnOnRefusal: String? { editRefusal(.variables) }

    /// Turn On…: shows how the slow or general log in front is turned on and written to a table, then does it. The
    /// change's own notes (under its statements) say that SET PERSIST keeps it after a restart, and for the general log
    /// that it should be turned off again.
    func turnOn() {
        guard let change = turnOnChange, turnOnRefusal == nil, let settings else { return }
        let log = log
        let slow = log == .slow
        let name = slow ? "slow query log" : "general query log"
        let table = slow ? "mysql.slow_log" : "mysql.general_log"
        var message = "PuggleDB reads the \(name) from the \(table) table."
        if Self.keepsFileLogging(change) {
            message += " log_output keeps FILE beside TABLE, so the log written to a file now carries on there too."
        }
        if slow {
            message += " Statements slower than long_query_time (\(MySQLServerText.duration(seconds: settings.longQueryTime)) now) are logged."
        }
        let review = MySQLServerChangeReview(title: "Turn on the \(name)?", message: message, actionTitle: "Turn On", risk: .edit, connection: connection,
                                             area: .variables, change: change)
        review.onDone = { [weak self] _ in
            guard let self else { return }
            Task {
                // What the server has now of the log the change was about, whichever log is in front by then.
                guard await self.load(), let settings = self.settings, let server = self.server else {
                    self.notice = ("The server took the change to the \(name).", false)
                    return
                }
                let reason = self.unavailableReason(of: log, settings: settings, server: server)
                self.notice = reason.map { ("The server took the change, but the \(name) still can’t be read: \($0)", true) }
                    ?? ("The \(name) is on, written to the \(table) table.", false)
            }
        }
        review.onPartlyApplied = { [weak self] in self?.refresh() }
        review.present(over: hostWindow)
    }

    // MARK: Turning a log off

    /// The change that turns the slow or general log in front off, as the Kit writes it (`MySQLLogs.loggingOff`): SET
    /// PERSIST of the log's own switch, `log_output` and the rows written so far left as they are. Nil for the error log, for
    /// a log that's off, and on Amazon Aurora and Amazon RDS (whose logs are set in the instance's DB parameter group).
    var turnOffChange: MySQLServerAdminChange? {
        guard log != .error, !isManagedByAWS, let settings, let server else { return nil }
        let change = MySQLLogs.loggingOff(slowLog: log == .slow, generalLog: log == .general, settings: settings, server: server)
        return change.isEmpty ? nil : change
    }

    /// Turn Off…: shows how the slow or general log in front is turned off, then does it. The change's notes say it
    /// stays off after a restart, and that what it wrote stays in its table.
    func turnOff() {
        guard let change = turnOffChange, turnOnRefusal == nil else { return }
        let slow = log == .slow
        let name = slow ? "slow query log" : "general query log"
        let review = MySQLServerChangeReview(title: "Turn off the \(name)?", message: "The server stops writing the \(name).", actionTitle: "Turn Off",
                                             risk: .edit, connection: connection, area: .variables, change: change)
        review.onDone = { [weak self] _ in
            guard let self else { return }
            Task {
                guard await self.load(), let settings = self.settings else {
                    self.notice = ("The server took the change to the \(name).", false)
                    return
                }
                let isOn = slow ? settings.slowLogIsOn : settings.generalLogIsOn
                self.notice = isOn ? ("The server took the change, but the \(name) is still on.", true) : ("The \(name) is off.", false)
            }
        }
        review.onPartlyApplied = { [weak self] in self?.refresh() }
        review.present(over: hostWindow)
    }
}

// MARK: The view

/// The Server Logs tab: the log chosen in the header, its filters, and its entries.
struct MySQLServerLogsView: View {
    @Bindable var model: MySQLServerLogsModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: MySQLServerConnectionDisplay(model.connection), tool: "Server Logs") {
                MySQLServerPanePicker(label: "Log", selection: $model.log)
            }
            Divider()
            RelationalToolFilterBar {
                RelationalSearchField(text: $model.search, placeholder: "Search the log", width: 140)
                if model.log == .error {
                    MySQLServerFilterToggles(title: "Priorities") {
                        ForEach(MySQLServerLogsModel.priorities, id: \.self) { priority in
                            Toggle(priority, isOn: Binding(get: { model.priorities.contains(priority) }, set: { on in
                                if on { model.priorities.insert(priority) } else if model.priorities.count > 1 { model.priorities.remove(priority) }
                            }))
                        }
                    }
                }
                if model.log == .slow, model.isManagedByAWS {
                    Toggle("Earlier rows", isOn: $model.readsBackup).help("Show the rows the last rotation moved to mysql.slow_log_backup")
                }
                Picker("Show", selection: $model.limit) {
                    ForEach(MySQLServerLogsModel.limits, id: \.self) { limit in Text("Newest \(limit.formatted())").tag(limit) }
                }
                .labelsHidden()
                .fixedSize()
                Spacer(minLength: 0)
                BarButton(symbol: "arrow.clockwise", help: "Read the log again") { model.refresh() }
                if model.log != .error {
                    BarDivider()
                    if model.turnOffChange != nil {
                        // On MySQL a log that's on can be turned off again from here.
                        BarButton(title: "Turn Off…", symbol: "stop.circle",
                                  help: model.turnOnRefusal ?? "Stop the server writing the log, now and after it restarts (SET PERSIST)",
                                  isDisabled: model.turnOnRefusal != nil) { model.turnOff() }
                    }
                    BarButton(title: model.isManagedByAWS ? "Rotate…" : "Empty Log…", symbol: model.isManagedByAWS ? "arrow.triangle.2.circlepath" : "trash",
                              help: model.rotateRefusal ?? (model.isManagedByAWS ? "Start the log afresh, keeping its rows in the backup table" : "Delete the log’s rows"),
                              isDisabled: model.rotateRefusal != nil) { model.rotate() }
                }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if let problem = model.problem, model.showsEarlierReading {
                MySQLServerRetryBar(text: problem) { model.refresh() }
                Divider()
            }
            if let reason = model.unavailableReason, !model.showsKeptRows {
                if model.turnOnChange != nil {
                    // On MySQL an administrator can turn the log on from here; otherwise the sentence says why not.
                    MySQLServerUnavailableView(symbol: "doc.text.magnifyingglass", title: model.unavailableTitle,
                                               reason: model.turnOnRefusal.map { reason + "\n\n" + $0 } ?? reason,
                                               actionTitle: model.turnOnRefusal == nil ? "Turn On…" : nil, action: { model.turnOn() })
                } else {
                    MySQLServerUnavailableView(symbol: "doc.text.magnifyingglass", title: model.unavailableTitle, reason: reason)
                }
            } else {
                if model.showsKeptRows {
                    keptRowsBar
                    Divider()
                }
                Group {
                    switch model.log {
                    case .error:
                        pane(selected: model.selectedErrorEntry?.message, placeholder: ("Select an Entry", "Its message shows here in full."),
                             label: "The entry’s message") { errorTable }
                    case .slow:
                        pane(selected: model.selectedSlowEntry?.sql, placeholder: ("Select a Statement", "It shows here in full."),
                             label: "The slow statement") { slowTable }
                    case .general:
                        pane(selected: model.selectedGeneralEntry?.argument, placeholder: ("Select an Entry", "Its statement shows here in full."),
                             label: "The entry’s statement") { generalTable }
                    }
                }
                .frame(maxHeight: .infinity)
            }
            Divider()
            RelationalStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                // A log that can't be read here has nothing to count, but for rows it wrote before.
                if model.unavailableReason == nil || model.showsKeptRows { Text(summary) }
                Spacer()
                if model.log == .slow, model.unavailableReason == nil, let settings = model.settings {
                    Text("Statements slower than \(MySQLServerText.duration(seconds: settings.longQueryTime))\(settings.logsQueriesNotUsingIndexes ? ", and those without an index" : "")")
                        .foregroundStyle(Theme.textTertiary).lineLimit(1)
                }
            }
        }
        .background(Theme.surface)
        .task { if !model.loaded.contains(model.log) { await model.load() } }
    }

    /// Why no new rows come, over the rows the log wrote before, with Turn On… where it can be.
    private var keptRowsBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill").foregroundStyle(Theme.accent).accessibilityHidden(true)
            Text(model.keptRowsNote).font(.db(12)).foregroundStyle(Theme.textPrimary).lineLimit(2).help(model.unavailableReason ?? "")
            Spacer(minLength: 8)
            if model.turnOnChange != nil {
                Button("Turn On…") { model.turnOn() }.controlSize(.small).disabled(model.turnOnRefusal != nil)
                    .help(model.turnOnRefusal ?? "Have the server write the log to its table again (SET PERSIST)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.accent.opacity(0.08))
    }

    private var summary: String {
        switch model.log {
        case .error: MySQLServerText.plural(model.shownErrors.count, "entry", "entries")
        case .slow: MySQLServerText.plural(model.shownSlow.count, "slow statement")
        case .general: MySQLServerText.plural(model.shownGeneral.count, "entry", "entries")
        }
    }

    private func overlay(isEmpty: Bool) -> some View {
        MySQLServerLoadOverlay(isLoading: model.isPending, isEmpty: isEmpty, problem: model.problem, emptySymbol: "doc.text",
                               emptyTitle: "Nothing Logged", emptyMessage: "The log has no entries that match.")
    }

    /// A log's list, over its selected entry in full.
    private func pane<Entries: View>(selected: String?, placeholder: (title: String, message: String), label: String,
                                     @ViewBuilder list: @escaping () -> Entries) -> some View {
        MySQLServerDetailSplit(placeholder: selected == nil ? placeholder : nil, detailHeight: 140, items: list) {
            MySQLServerCodeBox(text: selected ?? "", accessibilityLabel: label).padding(12)
        }
    }

    private var errorTable: some View {
        Table(model.shownErrors, selection: $model.selectedError, sortOrder: $model.errorSortOrder) {
            TableColumn("Time", value: \.loggedAt) { entry in
                Text(MySQLServerText.when(entry.time)).foregroundStyle(Theme.textSecondary).lineLimit(1).help(MySQLServerText.full(entry.time))
            }
            .width(min: 70, ideal: 80, max: 130)
            TableColumn("Priority", value: \.priority) { entry in
                Text(entry.priority).foregroundStyle(entry.isError ? Theme.danger : entry.priority == "Warning" ? Theme.warning : Theme.textSecondary)
            }
            .width(min: 50, ideal: 60, max: 75)
            TableColumn("Code", value: \.codeText) { entry in Text(entry.errorCode ?? "").font(.code(11)).foregroundStyle(Theme.textSecondary) }
                .width(min: 60, ideal: 80, max: 95)
            TableColumn("Part", value: \.partText) { entry in Text(entry.subsystem ?? "").foregroundStyle(Theme.textSecondary) }
                .width(min: 50, ideal: 58, max: 80)
            TableColumn("Message", value: \.message) { entry in Text(entry.message).lineLimit(2).help(entry.message) }
                .width(min: 160, ideal: 180)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: MySQLErrorLogEntry.ID.self) { ids in
            if let entry = model.errorEntries.first(where: { ids.contains($0.id) }) {
                Button("Copy Message") { MySQLServerText.copy(entry.message) }
            }
        }
        .copyable(model.selectedErrorEntry.map { [$0.message] } ?? [])
        .overlay { overlay(isEmpty: model.shownErrors.isEmpty) }
    }

    private var slowTable: some View {
        Table(model.shownSlow, selection: $model.selectedSlow, sortOrder: $model.slowSortOrder) {
            TableColumn("Started", value: \.startedAt) { entry in
                Text(MySQLServerText.when(entry.start)).foregroundStyle(Theme.textSecondary).lineLimit(1).help(MySQLServerText.full(entry.start))
            }
            .width(min: 56, ideal: 64, max: 130)
            TableColumn("Took", value: \.queryTime) { entry in Text(MySQLServerText.duration(seconds: entry.queryTime)).monospacedDigit() }
                .width(min: 45, ideal: 45, max: 65)
            TableColumn("Lock", value: \.lockTime) { entry in
                Text(MySQLServerText.duration(seconds: entry.lockTime)).monospacedDigit().foregroundStyle(Theme.textSecondary)
            }
            .width(min: 40, ideal: 40, max: 65)
            TableColumn("Examined", value: \.rowsExamined) { entry in Text(entry.rowsExamined.formatted()).monospacedDigit() }
                .width(min: 50, ideal: 50, max: 80)
            TableColumn("Sent", value: \.rowsSent) { entry in Text(entry.rowsSent.formatted()).monospacedDigit().foregroundStyle(Theme.textSecondary) }
                .width(min: 40, ideal: 40, max: 65)
            TableColumn("Database", value: \.databaseText) { entry in Text(entry.database ?? "").lineLimit(1) }
                .width(min: 44, ideal: 48, max: 120)
            TableColumn("Account", value: \.userHost) { entry in Text(entry.userHost).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 50, ideal: 56, max: 160)
            TableColumn("Statement", value: \.sql) { entry in
                Text(MySQLServerText.oneLine(entry.sql)).font(.code(11)).lineLimit(1).help(entry.sql)
            }
            .width(min: 90, ideal: 100)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: MySQLSlowLogEntry.ID.self) { ids in
            if let entry = model.slowEntries.first(where: { ids.contains($0.id) }) {
                Button("Copy Statement") { MySQLServerText.copy(entry.sql) }
            }
        }
        .copyable(model.selectedSlowEntry.map { [$0.sql] } ?? [])
        .overlay { overlay(isEmpty: model.shownSlow.isEmpty) }
    }

    private var generalTable: some View {
        Table(model.shownGeneral, selection: $model.selectedGeneral, sortOrder: $model.generalSortOrder) {
            TableColumn("Time", value: \.loggedAt) { entry in
                Text(MySQLServerText.when(entry.time)).foregroundStyle(Theme.textSecondary).lineLimit(1).help(MySQLServerText.full(entry.time))
            }
            .width(min: 70, ideal: 80, max: 130)
            TableColumn("Connection", value: \.connectionNumber) { entry in Text(entry.processID.map(String.init) ?? "").font(.code(11)) }
                .width(min: 50, ideal: 64, max: 85)
            TableColumn("Account", value: \.userHost) { entry in Text(entry.userHost).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 60, ideal: 70, max: 170)
            TableColumn("Command", value: \.command) { entry in Text(entry.command).lineLimit(1) }
                .width(min: 50, ideal: 58, max: 90)
            TableColumn("Statement", value: \.argument) { entry in Text(MySQLServerText.oneLine(entry.argument)).font(.code(11)).lineLimit(1).help(entry.argument) }
                .width(min: 120, ideal: 140)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: MySQLGeneralLogEntry.ID.self) { ids in
            if let entry = model.generalEntries.first(where: { ids.contains($0.id) }) {
                Button("Copy Statement") { MySQLServerText.copy(entry.argument) }
            }
        }
        .copyable(model.selectedGeneralEntry.map { [$0.argument] } ?? [])
        .overlay { overlay(isEmpty: model.shownGeneral.isEmpty) }
    }
}

/// What the logs' columns sort by where an entry may have no value.
extension MySQLErrorLogEntry {
    var loggedAt: Date { time ?? .distantPast }
    var codeText: String { errorCode ?? "" }
    var partText: String { subsystem ?? "" }
}

extension MySQLSlowLogEntry {
    var startedAt: Date { start ?? .distantPast }
    var databaseText: String { database ?? "" }
}

extension MySQLGeneralLogEntry {
    var loggedAt: Date { time ?? .distantPast }
    var connectionNumber: UInt64 { processID ?? 0 }
}
