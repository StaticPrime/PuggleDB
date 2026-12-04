import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Extended Events tab of a connection (Connection ▸ Extended Events): its event sessions (the server's, or on Azure
/// SQL Database the database's), whether each runs, what it collects and where it keeps it; making and changing
/// sessions in the session sheet, starting, stopping and dropping them (each shown as T-SQL first), what a running
/// session's targets hold, and its events live in a tab of their own.
@Observable
final class SQLServerEventsTabModel: RelationalTabModel {
    /// The tab's identity: one for the server, or one per database on Azure SQL Database.
    static func identity(database: String?) -> String { "sqlserver.events" + (database.map { ":" + $0 } ?? "") }

    let connection: RelationalOpenConnection
    /// The database whose sessions show (Azure SQL Database), which everything the tab reads and runs goes to; nil for
    /// the server's.
    let database: String?
    @ObservationIgnored weak var hostWindow: NSWindow?
    @ObservationIgnored weak var controller: SQLServerWindowController?
    private(set) var sessions: [SQLServerXESession] = []
    var selectedID: String? {
        didSet { if selectedID != oldValue { targetData = nil; targetName = selected?.targets.first } }
    }
    var search = ""
    /// The columns the sessions are sorted by, the first first; none keeps the server's order.
    var sessionOrder: [KeyPathComparator<SQLServerXESession>] = []
    /// The target whose data shows.
    var targetName: String?
    private(set) var targetData: SQLServerXETargetData?
    private(set) var isReadingTarget = false
    private(set) var clock: SQLServerServerClock?
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    var notice: (text: String, isError: Bool)?
    @ObservationIgnored private var pendingSelection: String?

    init(connection: RelationalOpenConnection, database: String?, controller: SQLServerWindowController?) {
        self.connection = connection
        self.database = database
        self.controller = controller
    }

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { "Extended Events" }
    var tabSymbol: String { "waveform.path.ecg" }
    var tabIdentity: String? { Self.identity(database: database) }

    var scope: SQLServerXEScope { database == nil ? .server : .database }

    var canChange: Bool { !connection.isReadOnly }

    func refresh() { load() }

    func close() {}

    func makeView(app: AppModel) -> AnyView { AnyView(SQLServerEventsView(model: self)) }

    /// Reads the sessions.
    func load() {
        guard let session = connection.sqlServerSession else { return }
        isLoading = true
        let scope = scope
        Task {
            defer {
                isLoading = false
                hasLoaded = true
            }
            do {
                let clock = try await connection.readServerClock()
                let found = try await SQLServerXESessions.sessions(scope: scope, clock: clock, database: database, session: session)
                self.clock = clock
                sessions = found
                if let pending = pendingSelection, let match = found.first(where: { $0.name == pending }) {
                    selectedID = match.id
                    pendingSelection = nil
                } else if selectedID == nil || !found.contains(where: { $0.id == selectedID }) {
                    selectedID = found.first?.id
                }
            } catch {
                if connection.noteFailure(error) { return }
                notice = (SQLServerDataText.message(error), true)
            }
        }
    }

    /// Selects a session by name (once the list is read, when it isn't yet).
    func select(_ name: String) {
        if let match = sessions.first(where: { $0.name == name }) {
            selectedID = match.id
        } else {
            pendingSelection = name
        }
    }

    var shownSessions: [SQLServerXESession] {
        let text = search.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return sessions.sorted(using: sessionOrder) }
        return sessions.filter { $0.name.localizedCaseInsensitiveContains(text) || $0.targets.contains { $0.localizedCaseInsensitiveContains(text) } }
            .sorted(using: sessionOrder)
    }

    var selected: SQLServerXESession? { sessions.first { $0.id == selectedID } }

    /// Whether a Tools menu command can run now.
    func canPerform(_ action: Selector) -> Bool {
        switch action {
        case #selector(SQLServerWindowController.newEventSession(_:)): return canChange
        case #selector(SQLServerWindowController.startEventSession(_:)): return canChange && selected.map { !$0.isRunning } == true
        case #selector(SQLServerWindowController.stopEventSession(_:)): return canChange && selected?.isRunning == true
        case #selector(SQLServerWindowController.watchEventSession(_:)): return selected.map { $0.isRunning && $0.canBeWatched } == true
        default: return false
        }
    }

    // MARK: Commands

    /// New Session…: the session sheet, from a template or from scratch.
    func newSession() {
        guard canChange else { return }
        SQLServerSessionSheetModel.present(connection: connection, scope: scope, database: database, old: nil, isRunning: false,
                                           over: hostWindow) { [weak self] name, watch in
            self?.notice = ("The session “\(name)” was made.", false)
            self?.pendingSelection = name
            self?.load()
            if watch { self?.watch(name) }
        }
    }

    /// Edit Session…: the session sheet with the session's definition read from the server.
    func editSelected() {
        guard let session = connection.sqlServerSession, let selected else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let definition = try await SQLServerXESessions.definition(of: selected.name, scope: scope, database: database, session: session)
                SQLServerSessionSheetModel.present(connection: connection, scope: scope, database: database, old: definition, isRunning: selected.isRunning,
                                                   over: hostWindow) { [weak self] name, _ in
                    self?.notice = ("The session “\(name)” was saved.", false)
                    self?.pendingSelection = name
                    self?.load()
                }
            } catch {
                if connection.noteFailure(error) { return }
                notice = (SQLServerDataText.message(error), true)
            }
        }
    }

    /// Start Session or Stop Session.
    func setSelectedRunning(_ running: Bool) {
        guard let selected, let session = connection.sqlServerSession else { return }
        let scope = scope, database = database
        let sql = SQLServerXESessions.stateSQL(selected.name, scope: scope, start: running)
        SQLServerDataReview.present(title: (running ? "Start" : "Stop") + " the session “\(selected.name)”?",
                                    message: running ? "It starts collecting its events on the server." : "It stops collecting; what a ring buffer held goes, event files stay.",
                                    action: running ? "Start Session" : "Stop Session", destructive: !running, connection: connection,
                                    database: database ?? "master", mode: .together, over: hostWindow, build: { _ in [sql] },
                                    perform: { _ in try await SQLServerXESessions.setRunning(selected.name, scope: scope, running, database: database, session: session) },
                                    done: { [weak self] in self?.load() })
    }

    /// Drop Session….
    func dropSelected() {
        guard let selected, let session = connection.sqlServerSession else { return }
        let scope = scope, database = database
        let sql = SQLServerXESessions.dropSQL(selected.name, scope: scope)
        let warning = selected.isBuiltIn ? "SQL Server ships and uses “\(selected.name)” itself: it’s best left as it is." : nil
        SQLServerDataReview.present(title: "Drop the session “\(selected.name)”?", message: "Its definition goes; its event files stay on the server.",
                                    action: "Drop Session", destructive: true, connection: connection, database: database ?? "master", mode: .together,
                                    risk: .delete, warning: warning, over: hostWindow, build: { _ in [sql] },
                                    perform: { _ in try await SQLServerXESessions.drop(selected.name, scope: scope, database: database, session: session) },
                                    done: { [weak self] in
                                        self?.selectedID = nil
                                        self?.load()
                                    })
    }

    /// Watch Live Data: the selected session's events as they come, polled from its ring buffer or event files.
    func watchSelected() {
        guard let selected else { return }
        watch(selected.name)
    }

    /// Opens a live data tab on a session by name.
    func watch(_ name: String) {
        guard let session = connection.sqlServerSession, let workspace = connection.workspace else { return }
        let scope = scope, database = database
        Task {
            var source = SQLServerXELiveReader.Source.ringBuffer
            if let definition = try? await SQLServerXESessions.definition(of: name, scope: scope, database: database, session: session),
               !definition.targets.contains(where: { $0.name == "ring_buffer" }),
               let file = definition.targets.compactMap({ target -> String? in
                   if case .eventFile(let path, _, _) = target { return path }
                   return nil
               }).first {
                source = .eventFile(pattern: SQLServerXELiveReader.filePattern(fromFileName: file))
            }
            workspace.openTool(SQLServerLiveDataTabModel.identity(scope: scope, database: database, name: name), in: connection) {
                SQLServerLiveDataTabModel(connection: connection, sessionName: name, scope: scope, database: database, source: source)
            }
        }
    }

    /// Reads what the chosen target of the selected (running) session holds.
    func readTarget() {
        guard let selected, let target = targetName ?? selected.targets.first, let session = connection.sqlServerSession else { return }
        isReadingTarget = true
        let scope = scope, database = database
        Task {
            defer { isReadingTarget = false }
            do {
                targetData = try await SQLServerXESessions.targetData(of: selected.name, target: target, scope: scope, database: database, session: session)
            } catch {
                if connection.noteFailure(error) { return }
                notice = (SQLServerDataText.message(error), true)
            }
        }
    }

    /// Script Session: its CREATE EVENT SESSION in a new console.
    func scriptSelected() {
        guard let selected, let session = connection.sqlServerSession, let workspace = connection.workspace else { return }
        let scope = scope, database = database
        Task {
            do {
                let definition = try await SQLServerXESessions.definition(of: selected.name, scope: scope, database: database, session: session)
                workspace.openConsole(in: connection, database: database ?? "master", script: SQLServerXESessions.createSQL(definition) + "\n")
            } catch {
                if connection.noteFailure(error) { return }
                notice = (SQLServerDataText.message(error), true)
            }
        }
    }
}

// MARK: The tab

struct SQLServerEventsView: View {
    @Bindable var model: SQLServerEventsTabModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: SQLServerDataConnectionDisplay(model.connection), database: model.database, tool: "Extended Events") {
                BarButton(title: "New Session…", symbol: "plus", help: "Make a new event session", isDisabled: !model.canChange) { model.newSession() }
                BarDivider()
                BarButton(symbol: "arrow.clockwise", help: "Read the sessions again") { model.load() }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            RelationalToolFilterBar {
                if let selected = model.selected {
                    BarButton(title: selected.isRunning ? "Stop" : "Start", symbol: selected.isRunning ? "stop.fill" : "play.fill",
                              help: selected.isRunning ? "Stop the session" : "Start the session", isDisabled: !model.canChange) {
                        model.setSelectedRunning(!selected.isRunning)
                    }
                    BarButton(title: "Watch Live Data", symbol: "dot.radiowaves.left.and.right", help: "See its events as they come",
                              isDisabled: !selected.isRunning || !selected.canBeWatched) { model.watchSelected() }
                    BarButton(title: "Edit…", symbol: "slider.horizontal.3", help: "Change its events, targets and options") { model.editSelected() }
                }
                Spacer()
                RelationalSearchField(text: $model.search, placeholder: "Search sessions")
            }
            Divider()
            VSplitView {
                table.frame(minHeight: 160, idealHeight: 280)
                SQLServerEventSessionDetail(model: model).frame(minHeight: 150, idealHeight: 240)
            }
            Divider()
            RelationalStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text(SQLServerDataCount.count(model.sessions.count, "session") + ", \(model.sessions.filter(\.isRunning).count) running")
                Spacer()
                Text(model.scope == .database ? "Sessions of “\(model.database ?? "")”" : "The server’s sessions").foregroundStyle(Theme.textTertiary)
            }
        }
        .background(Theme.surface)
        .onAppear { if !model.hasLoaded && !model.isLoading { model.load() } }
    }

    private var table: some View {
        Table(model.shownSessions, selection: $model.selectedID, sortOrder: $model.sessionOrder) {
            TableColumn("Session", value: \.name) { session in
                HStack(spacing: 6) {
                    Image(systemName: "waveform.path.ecg").foregroundStyle(session.isRunning ? Theme.accent : Theme.textTertiary)
                    Text(session.name).lineLimit(1)
                    if session.isBuiltIn { RelationalBadge(text: "Built-in", color: Theme.textSecondary) }
                    if session.isPuggleDB { RelationalBadge(text: "PuggleDB’s") }
                }
            }
            .width(min: 160, ideal: 240)
            TableColumn("State", value: \.stateText) { session in
                Text(session.isRunning ? "Running" : "Stopped").foregroundStyle(session.isRunning ? Theme.success : Theme.textSecondary)
            }
            .width(min: 60, ideal: 80)
            TableColumn("Events", value: \.eventCount) { session in Text("\(session.eventCount)").monospacedDigit() }
                .width(min: 40, ideal: 60)
            TableColumn("Targets", value: \.targetsText) { session in Text(session.targets.joined(separator: ", ")).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 100, ideal: 180)
            TableColumn("Started", value: \.startedOrNever) { session in
                Text(session.started.map { SQLServerDataTime.short($0) } ?? "").foregroundStyle(Theme.textSecondary)
            }
            .width(min: 80, ideal: 120)
            TableColumn("At Startup", value: \.atStartupText) { session in Text(session.startsWithServer ? "Yes" : "").foregroundStyle(Theme.textSecondary) }
                .width(min: 50, ideal: 70)
            TableColumn("Dropped", value: \.droppedOrNone) { session in
                Text(session.droppedEvents.map { $0 == 0 ? "" : $0.formatted() } ?? "").monospacedDigit().foregroundStyle(Theme.warning)
            }
            .width(min: 50, ideal: 70)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first, let session = model.sessions.first(where: { $0.id == id }) {
                Button(session.isRunning ? "Stop Session" : "Start Session") { model.selectedID = id; model.setSelectedRunning(!session.isRunning) }
                    .disabled(!model.canChange)
                Button("Watch Live Data") { model.selectedID = id; model.watchSelected() }.disabled(!session.isRunning || !session.canBeWatched)
                Divider()
                Button("Edit Session…") { model.selectedID = id; model.editSelected() }
                Button("Script Session in a Console") { model.selectedID = id; model.scriptSelected() }
                Divider()
                Button("Drop Session…") { model.selectedID = id; model.dropSelected() }.disabled(!model.canChange)
            }
        } primaryAction: { ids in
            if let id = ids.first { model.selectedID = id; model.editSelected() }
        }
        .overlay {
            if model.shownSessions.isEmpty, model.hasLoaded, !model.isLoading {
                EmptyStateView(symbol: "waveform.path.ecg", title: model.search.isEmpty ? "No Event Sessions" : "No Matches",
                               message: model.search.isEmpty ? "Make one from a template to collect the events you need." : "No session has “\(model.search)” in it.",
                               buttonTitle: model.search.isEmpty && model.canChange ? "New Session…" : nil, action: { model.newSession() })
            }
        }
    }
}

/// The selected session's facts, and what its targets hold while it runs.
private struct SQLServerEventSessionDetail: View {
    @Bindable var model: SQLServerEventsTabModel

    var body: some View {
        if let session = model.selected {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 18) {
                    SQLServerDataFact("State", session.isRunning ? "Running" : "Stopped")
                    SQLServerDataFact("Events", "\(session.eventCount)")
                    SQLServerDataFact("Dropped events", session.droppedEvents.map { $0.formatted() } ?? "")
                    SQLServerDataFact("Dropped buffers", session.droppedBuffers.map { $0.formatted() } ?? "")
                    Spacer()
                    if session.isRunning, !session.targets.isEmpty {
                        Picker("Target", selection: $model.targetName) {
                            ForEach(session.targets, id: \.self) { target in Text(target).tag(Optional(target)) }
                        }
                        .fixedSize()
                        Button("Read Target Data") { model.readTarget() }
                        if model.isReadingTarget { ProgressView().controlSize(.small) }
                    }
                }
                if let data = model.targetData {
                    SQLServerTargetDataView(data: data)
                } else {
                    Text(session.isRunning ? "Read a target to see what it holds now." : "Start the session to collect events and read its targets.")
                        .font(.db(12)).foregroundStyle(Theme.textSecondary)
                    Spacer()
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            EmptyStateView(symbol: "waveform.path.ecg", title: "Select a Session", message: "What it collects and what its targets hold show here.")
        }
    }
}

/// What a target holds: a ring buffer's events, a histogram's buckets, an event counter's counts, an event file's file.
struct SQLServerTargetDataView: View {
    let data: SQLServerXETargetData
    /// The columns the lists are sorted by, the first first; none keeps the target's order.
    @State private var eventOrder: [KeyPathComparator<SQLServerXEEvent>] = []
    @State private var rowOrder: [KeyPathComparator<SQLServerTargetRow>] = []

    var body: some View {
        switch data {
        case .events(let events, let isTruncated, let dropped):
            VStack(alignment: .leading, spacing: 4) {
                if isTruncated || dropped > 0 {
                    Text([isTruncated ? "The buffer’s XML reached the server’s 4 MB limit, so its oldest events were left out." : nil,
                          dropped > 0 ? "\(dropped.formatted()) events were dropped." : nil].compactMap { $0 }.joined(separator: " "))
                        .font(.db(11)).foregroundStyle(Theme.warning)
                }
                Table(events.sorted(using: eventOrder), sortOrder: $eventOrder) {
                    TableColumn("Time", value: \.timeOrNever) { event in Text(SQLServerDataTime.time(event.timestamp)).monospacedDigit() }.width(min: 70, ideal: 90)
                    TableColumn("Event", value: \.name) { event in Text(event.name) }.width(min: 100, ideal: 160)
                    TableColumn("Fields", value: \.fieldsText) { event in
                        Text((event.fields + event.actions).map { "\($0.name)=\($0.display)" }.joined(separator: "  ")).font(.code(11)).lineLimit(1)
                    }
                    .width(min: 200, ideal: 500)
                }
                .font(.db(12))
            }
        case .histogram(let slots):
            Table(slots.sorted { $0.count > $1.count }.enumerated().map { SQLServerTargetRow(id: $0.offset, label: $0.element.value, count: $0.element.count) }.sorted(using: rowOrder), sortOrder: $rowOrder) {
                TableColumn("Value", value: \.label) { row in Text(row.label).font(.code(11.5)) }.width(min: 160, ideal: 360)
                TableColumn("Count", value: \.count) { row in Text(row.count.formatted()).monospacedDigit() }.width(min: 60, ideal: 90)
            }
            .font(.db(12))
        case .counts(let counts):
            Table(counts.enumerated().map { SQLServerTargetRow(id: $0.offset, label: $0.element.package + "." + $0.element.event, count: $0.element.count) }.sorted(using: rowOrder), sortOrder: $rowOrder) {
                TableColumn("Event", value: \.label) { row in Text(row.label).font(.code(11.5)) }.width(min: 160, ideal: 360)
                TableColumn("Count", value: \.count) { row in Text(row.count.formatted()).monospacedDigit() }.width(min: 60, ideal: 90)
            }
            .font(.db(12))
        case .file(let path, let logged, let dropped):
            VStack(alignment: .leading, spacing: 6) {
                SQLServerDataFact("Writing to", path ?? "")
                HStack(spacing: 18) {
                    SQLServerDataFact("Buffers written", logged.formatted())
                    SQLServerDataFact("Buffers dropped", dropped.formatted())
                }
                Text("Watch Live Data reads the file’s events as they’re written.").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                Spacer()
            }
        case .raw(let xml):
            RelationalSQLText(text: xml, syntax: SQLServerDialect(server: nil), showsLineNumbers: false, wraps: true, fontSize: 11)
        }
    }
}

/// A row of a histogram's or a counter's table.
struct SQLServerTargetRow: Identifiable {
    let id: Int
    let label: String
    let count: Int64
}

// MARK: What the columns sort by

/// What the lists' columns show, which a click on their header sorts by, blanks first.
fileprivate extension SQLServerXESession {
    var stateText: String { isRunning ? "Running" : "Stopped" }
    var targetsText: String { targets.joined(separator: ", ") }
    var startedOrNever: Date { started ?? .distantPast }
    var atStartupText: String { startsWithServer ? "Yes" : "" }
    var droppedOrNone: Int { droppedEvents ?? 0 }
}

fileprivate extension SQLServerXEEvent {
    var timeOrNever: Date { timestamp ?? .distantPast }
    var fieldsText: String { (fields + actions).map { "\($0.name)=\($0.display)" }.joined(separator: "  ") }
}
