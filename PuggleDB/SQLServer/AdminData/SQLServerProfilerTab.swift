import AppKit
import Observation
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// The Query Profiler tab of a connection (Connection ▸ Query Profiler, where PostgreSQL's profiler is): what clients send
/// the server, as it runs, through an Extended Events session of PuggleDB's own (`puggledb_profiler_…`) read every second
/// on a connection of its own, whose statements it leaves out. Standard collects logins, batches and procedure calls as
/// they finish (with their duration, CPU and reads); T-SQL what clients send as it starts. Filters narrow it on the
/// server. Stopping drops the session, and so does closing the tab, the window or PuggleDB; a session a crash left behind
/// is dropped the next time the connection opens the profiler.
@Observable
final class SQLServerProfilerTabModel: RelationalTabModel {
    enum State: Equatable {
        case stopped
        case starting
        case running
        /// Not reading, its session kept.
        case paused
    }

    static let identity = "sqlserver.profiler"

    /// The most events kept; older ones go.
    static let kept = 10_000

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    @ObservationIgnored weak var controller: SQLServerWindowController?
    var kind: SQLServerQueryProfiler.Kind = .standard
    var filterDatabase = ""
    var filterApplication = ""
    var filterLogin = ""
    var filterMinimumMS = ""
    var filterText = ""
    private(set) var state: State = .stopped
    private(set) var events: [SQLServerProfilerEvent] = []
    var selectedEventID: String?
    var search = ""
    /// The columns the statements are sorted by, the first first; none keeps the order they came in.
    var eventOrder: [KeyPathComparator<SQLServerProfilerEvent>] = []
    private(set) var droppedEvents: Int?
    private(set) var isTruncated = false
    private(set) var leftOut = 0
    /// The profiler's session's name while it runs.
    private(set) var sessionName: String?
    var notice: (text: String, isError: Bool)?
    @ObservationIgnored private var profiler: SQLServerQueryProfiler?
    @ObservationIgnored private var poll: Task<Void, Never>?

    init(connection: RelationalOpenConnection, controller: SQLServerWindowController?) {
        self.connection = connection
        self.controller = controller
    }

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { "Query Profiler" }
    var tabSymbol: String { "stopwatch" }
    var tabIdentity: String? { Self.identity }

    func refresh() {}

    /// The tab closes: the profiler's session is dropped.
    func close() { stop() }

    func makeView(app: AppModel) -> AnyView { AnyView(SQLServerProfilerView(model: self)) }

    /// The filter as set: every condition given must hold.
    var filter: SQLServerQueryProfiler.Filter {
        func text(_ value: String) -> String? {
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : trimmed
        }
        return SQLServerQueryProfiler.Filter(database: text(filterDatabase), application: text(filterApplication), login: text(filterLogin),
                                             minimumDurationMS: Int(filterMinimumMS.trimmingCharacters(in: .whitespaces)), textContains: text(filterText))
    }

    /// The session the profiler makes as set, for its preview.
    var previewSQL: String {
        let scope = SQLServerXEScope.default(for: connection.sqlServerInfo ?? SQLServerServerInfoBlank.server)
        let name = sessionName ?? SQLServerQueryProfiler.namePrefix + "<session>_<login time>"
        return SQLServerXESessions.createSQL(SQLServerQueryProfiler.definition(kind, filter: filter, name: name, scope: scope, excludingSession: nil))
            + "\n" + SQLServerXESessions.stateSQL(name, scope: scope, start: true)
    }

    /// Drops the profiler sessions a crash left behind on this connection, once per connection.
    func cleanUpLeftoversOnce() async {
        guard !connection.adminData.hasCleanedUpProfilers, let session = connection.sqlServerSession else { return }
        connection.adminData.hasCleanedUpProfilers = true
        if let dropped = try? await SQLServerQueryProfiler.cleanUpLeftovers(session: session), !dropped.isEmpty {
            notice = ("PuggleDB dropped \(SQLServerDataCount.count(dropped.count, "Query Profiler session")) left behind on the server: \(dropped.joined(separator: ", ")).", false)
        }
    }

    // MARK: Running

    /// Whether a Tools menu command can run now.
    func canPerform(_ action: Selector) -> Bool {
        switch action {
        case #selector(SQLServerWindowController.startProfiler(_:)): return (state == .stopped || state == .paused) && !connection.isReadOnly
        case #selector(SQLServerWindowController.pauseProfiler(_:)): return state == .running
        case #selector(SQLServerWindowController.stopProfiler(_:)): return state == .running || state == .paused
        case #selector(SQLServerWindowController.clearProfiler(_:)): return !events.isEmpty
        case #selector(SQLServerWindowController.saveProfilerLog(_:)): return !events.isEmpty
        default: return false
        }
    }

    /// Start (or Resume): makes and starts the profiler's session on a connection of its own, then reads it every
    /// second.
    func start() {
        if state == .paused, profiler != nil {
            state = .running
            startPolling()
            return
        }
        guard state == .stopped, !connection.isReadOnly, let session = connection.sqlServerSession else { return }
        state = .starting
        notice = nil
        let kind = kind
        let filter = filter
        Task {
            await cleanUpLeftoversOnce()
            do {
                let started = try await SQLServerQueryProfiler.start(kind, filter: filter, session: session)
                guard state == .starting else {
                    await started.stop()
                    return
                }
                profiler = started
                sessionName = started.sessionName
                state = .running
                startPolling()
            } catch {
                state = .stopped
                if connection.noteFailure(error) { return }
                notice = (SQLServerDataText.message(error), true)
            }
        }
    }

    private func startPolling() {
        poll?.cancel()
        poll = Task { [weak self] in
            while !Task.isCancelled {
                await self?.read()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Reads the events since the last reading.
    func read() async {
        guard state == .running, let profiler else { return }
        do {
            let reading = try await profiler.read()
            guard state == .running else { return }
            droppedEvents = reading.droppedEvents
            isTruncated = reading.isTruncated
            if !reading.isRunning {
                notice = ("The profiler’s session stopped on the server (someone stopped or dropped it).", true)
                stop()
                return
            }
            guard !reading.events.isEmpty else { return }
            events += reading.events
            if events.count > Self.kept {
                leftOut += events.count - Self.kept
                events.removeFirst(events.count - Self.kept)
            }
        } catch {
            if connection.noteFailure(error) {
                stop()
                return
            }
            notice = (SQLServerDataText.message(error), true)
        }
    }

    /// Pause: stops reading, keeping the session (its ring buffer keeps the newest events meanwhile).
    func pause() {
        guard state == .running else { return }
        poll?.cancel()
        poll = nil
        state = .paused
    }

    /// Stop: drops the session and closes its connection. The events shown stay.
    func stop() {
        poll?.cancel()
        poll = nil
        let running = profiler
        profiler = nil
        sessionName = nil
        state = .stopped
        if let running { Task { await running.stop() } }
    }

    func clear() {
        events = []
        leftOut = 0
        selectedEventID = nil
    }

    // MARK: Events

    var shownEvents: [SQLServerProfilerEvent] {
        let text = search.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return events.sorted(using: eventOrder) }
        return events.filter { event in
            [event.text, event.application, event.login, event.database, event.eventClass].contains { ($0 ?? "").localizedCaseInsensitiveContains(text) }
        }
        .sorted(using: eventOrder)
    }

    var selected: SQLServerProfilerEvent? { events.first { $0.id == selectedEventID } }

    /// Opens an event's text in a console on its database.
    func openInConsole(_ event: SQLServerProfilerEvent) {
        guard let text = event.text, let workspace = connection.workspace else { return }
        workspace.openConsole(in: connection, database: event.database ?? connection.initialDatabase, script: text)
    }

    /// Save Profiler Log…: the events shown as CSV.
    func saveLog() {
        let rows = shownEvents
        guard !rows.isEmpty else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Query Profiler.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.canCreateDirectories = true
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try Self.csv(rows).write(to: url, atomically: true, encoding: .utf8)
                self?.notice = ("Saved \(SQLServerDataCount.count(rows.count, "event")) to “\(url.lastPathComponent)”.", false)
            } catch {
                self?.notice = (SQLServerDataText.message(error), true)
            }
        }
        if let window = hostWindow { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    /// The events as CSV, with a first row naming the columns; times in UTC, as ISO 8601.
    static func csv(_ events: [SQLServerProfilerEvent]) -> String {
        func field(_ text: String?) -> String {
            // Scalar by scalar, as it’s read back: a mark joined to a quote doesn’t keep it from ending the field.
            let scalars = (text ?? "").unicodeScalars
            guard scalars.contains(where: { $0 == "," || $0 == "\"" || Character($0).isNewline }) else { return String(scalars) }
            return "\"" + scalars.map { $0 == "\"" ? "\"\"" : String($0) }.joined() + "\""
        }
        let header = "Time,Event,Text,Application,Login,Host,Session,Database,Duration (ms),CPU (ms),Reads,Writes,Rows,Result"
        let format = ISO8601DateFormatter()
        let lines = events.map { event in
            [event.timestamp.map(format.string(from:)), event.eventClass, event.text, event.application, event.login, event.host, event.sessionID.map(String.init),
             event.database, event.durationMS.map { String($0) }, event.cpuMS.map { String($0) }, event.logicalReads.map(String.init), event.writes.map(String.init),
             event.rowCount.map(String.init), event.result].map(field).joined(separator: ",")
        }
        return ([header] + lines).joined(separator: "\n") + "\n"
    }

    var statusText: String {
        switch state {
        case .stopped: events.isEmpty ? "Stopped" : "Stopped: " + SQLServerDataCount.count(events.count, "event")
        case .starting: "Starting…"
        case .running: "Profiling: " + SQLServerDataCount.count(events.count, "event")
        case .paused: "Paused: " + SQLServerDataCount.count(events.count, "event")
        }
    }
}

// MARK: The tab

struct SQLServerProfilerView: View {
    @Bindable var model: SQLServerProfilerTabModel
    @State private var showsSQL = false

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: SQLServerDataConnectionDisplay(model.connection), tool: "Query Profiler") {
                switch model.state {
                case .stopped:
                    BarButton(title: "Start", symbol: "play.fill", help: "Make PuggleDB’s event session and start reading it", isProminent: true,
                              isDisabled: model.connection.isReadOnly) { model.start() }
                case .starting:
                    ProgressView().controlSize(.small)
                case .running:
                    BarButton(title: "Pause", symbol: "pause.fill", help: "Stop reading for now, keeping the session") { model.pause() }
                    BarButton(title: "Stop", symbol: "stop.fill", help: "Drop the profiler’s session") { model.stop() }
                case .paused:
                    BarButton(title: "Resume", symbol: "play.fill", help: "Read the session again", isProminent: true) { model.start() }
                    BarButton(title: "Stop", symbol: "stop.fill", help: "Drop the profiler’s session") { model.stop() }
                }
                BarDivider()
                BarButton(symbol: "trash", help: "Clear the events shown", isDisabled: model.events.isEmpty) { model.clear() }
                BarButton(symbol: "square.and.arrow.down", help: "Save the events shown as CSV", isDisabled: model.events.isEmpty) { model.saveLog() }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            RelationalToolFilterBar {
                Picker("Collect", selection: $model.kind) {
                    ForEach(SQLServerQueryProfiler.Kind.allCases, id: \.self) { kind in Text(kind.title).tag(kind) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("Standard: logins, batches and procedure calls as they finish, with their cost. T-SQL: what clients send, as it starts.")
                filterField("Database", $model.filterDatabase, width: 90)
                filterField("Application", $model.filterApplication, width: 110)
                filterField("Login", $model.filterLogin, width: 80)
                filterField("At least (ms)", $model.filterMinimumMS, width: 80)
                filterField("Text holds", $model.filterText, width: 110)
                Spacer()
                Button(showsSQL ? "Hide T-SQL" : "Show T-SQL") { showsSQL.toggle() }
                    .buttonStyle(.borderless)
                    .font(.db(11.5))
            }
            .disabled(model.state != .stopped)
            Divider()
            if showsSQL {
                SQLServerDataSQLBox(sql: model.previewSQL, syntax: model.connection.dataSyntax,
                                    note: "The session runs on the server while the profiler does; Stop, closing the tab or quitting drops it.",
                                    width: 900, maximumHeight: 140)
                    .padding(10)
                Divider()
            }
            VSplitView {
                table.frame(minHeight: 200, idealHeight: 380)
                detail.frame(minHeight: 110, idealHeight: 170)
            }
            Divider()
            RelationalStatusBar {
                if model.state == .running { ProgressView().controlSize(.small) }
                Text(model.statusText)
                if model.leftOut > 0 { Text("(\(model.leftOut.formatted()) older ones left out)").foregroundStyle(Theme.textTertiary) }
                if let dropped = model.droppedEvents, dropped > 0 { Text("The server dropped \(dropped.formatted()) under load.").foregroundStyle(Theme.warning) }
                Spacer()
                RelationalSearchField(text: $model.search, placeholder: "Search events", width: 160)
            }
        }
        .background(Theme.surface)
        .task { await model.cleanUpLeftoversOnce() }
    }

    private func filterField(_ label: String, _ text: Binding<String>, width: CGFloat) -> some View {
        TextField(label, text: text)
            .textFieldStyle(.roundedBorder)
            .font(.db(11.5))
            .frame(width: width)
            .accessibilityLabel(label)
            .help(label)
    }

    private var table: some View {
        Table(model.shownEvents, selection: $model.selectedEventID, sortOrder: $model.eventOrder) {
            TableColumn("Event", value: \.eventClass) { event in Text(event.eventClass).lineLimit(1) }
                .width(min: 80, ideal: 120)
            TableColumn("Text", value: \.oneLineText) { event in Text(SQLServerDataText.oneLine(event.text ?? "")).font(.code(11)).lineLimit(1) }
                .width(min: 200, ideal: 380)
            TableColumn("Application", value: \.applicationText) { event in Text(event.application ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 70, ideal: 120)
            TableColumn("Login", value: \.loginText) { event in Text(event.login ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 50, ideal: 80)
            TableColumn("Database", value: \.databaseText) { event in Text(event.database ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 60, ideal: 90)
            TableColumn("Session", value: \.sessionOrNone) { event in Text(event.sessionID.map(String.init) ?? "").monospacedDigit().foregroundStyle(Theme.textSecondary) }
                .width(min: 40, ideal: 55)
            TableColumn("Duration", value: \.durationOrNone) { event in Text(event.durationMS.map(SQLServerDataTime.milliseconds) ?? "").monospacedDigit() }
                .width(min: 50, ideal: 75)
            TableColumn("CPU", value: \.cpuOrNone) { event in Text(event.cpuMS.map(SQLServerDataTime.milliseconds) ?? "").monospacedDigit() }
                .width(min: 40, ideal: 65)
            TableColumn("Reads", value: \.readsOrNone) { event in Text(event.logicalReads.map { $0.formatted() } ?? "").monospacedDigit() }
                .width(min: 40, ideal: 60)
            TableColumn("Time", value: \.timeOrNever) { event in Text(SQLServerDataTime.time(event.started ?? event.timestamp)).monospacedDigit().foregroundStyle(Theme.textSecondary) }
                .width(min: 60, ideal: 85)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first, let event = model.events.first(where: { $0.id == id }), event.text != nil {
                Button("Open in a Console") { model.openInConsole(event) }
                Button("Copy the Text") { SQLServerDataText.copy(event.text ?? "") }
            }
        } primaryAction: { ids in
            if let id = ids.first, let event = model.events.first(where: { $0.id == id }) { model.openInConsole(event) }
        }
        .overlay {
            if model.shownEvents.isEmpty {
                EmptyStateView(symbol: "stopwatch", title: model.state == .stopped ? "Not Profiling" : "Waiting for Statements",
                               message: model.state == .stopped
                                   ? "Start to see what clients send the server, as it runs. PuggleDB makes an event session of its own for it, and drops it when it stops."
                                   : "Statements show here as the server runs them.")
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let event = model.selected {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 18) {
                    SQLServerDataFact("Event", event.eventClass)
                    SQLServerDataFact("Started", SQLServerDataTime.time(event.started ?? event.timestamp))
                    SQLServerDataFact("Duration", event.durationMS.map(SQLServerDataTime.milliseconds) ?? "")
                    SQLServerDataFact("CPU", event.cpuMS.map(SQLServerDataTime.milliseconds) ?? "")
                    SQLServerDataFact("Reads", event.logicalReads.map { $0.formatted() } ?? "")
                    SQLServerDataFact("Writes", event.writes.map { $0.formatted() } ?? "")
                    SQLServerDataFact("Rows", event.rowCount.map { $0.formatted() } ?? "")
                    SQLServerDataFact("Host", event.host ?? "")
                    Spacer()
                    Button("Copy") { SQLServerDataText.copy(event.text ?? "") }.disabled(event.text == nil)
                    Button("Open in Console") { model.openInConsole(event) }.disabled(event.text == nil)
                }
                .font(.db(12))
                RelationalSQLText(text: event.text ?? "", syntax: model.connection.dataSyntax, showsLineNumbers: false, wraps: true, fontSize: 11.5)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
            }
            .padding(10)
        } else {
            EmptyStateView(symbol: "stopwatch", title: "Select an Event", message: "Its whole text and its numbers show here.")
        }
    }
}

// MARK: What the columns sort by

/// What the statements' columns show, which a click on their header sorts by, blanks first.
fileprivate extension SQLServerProfilerEvent {
    var oneLineText: String { SQLServerDataText.oneLine(text ?? "") }
    var applicationText: String { application ?? "" }
    var loginText: String { login ?? "" }
    var databaseText: String { database ?? "" }
    var sessionOrNone: Int { sessionID ?? -1 }
    var durationOrNone: Double { durationMS ?? -1 }
    var cpuOrNone: Double { cpuMS ?? -1 }
    var readsOrNone: Int64 { logicalReads ?? -1 }
    var timeOrNever: Date { started ?? timestamp ?? .distantPast }
}
