import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// An event session's events live, in a tab of their own (Watch Live Data): read every second and a half from the
/// session's ring buffer (only the events not seen before) or from its event files (from where the last reading
/// stopped), newest last, with what each carried. It stops reading when the tab closes; the session goes on.
@Observable
final class SQLServerLiveDataTabModel: RelationalTabModel {
    /// The tab's identity: the session's scope, its database (Azure SQL Database's sessions are each database's own) and
    /// its name, each quoted (`RelationalTabIdentity`), so same-named sessions of two databases are two tabs.
    static func identity(scope: SQLServerXEScope, database: String?, name: String) -> String {
        RelationalTabIdentity.make("sqlserver.events.live", scope.rawValue, scope == .database ? database : nil, name)
    }

    /// The most events kept; older ones go.
    static let kept = 5000

    let connection: RelationalOpenConnection
    let sessionName: String
    let scope: SQLServerXEScope
    /// The database whose session it is (Azure SQL Database), whose connections read its events; nil for the server's.
    let database: String?
    let source: SQLServerXELiveReader.Source
    @ObservationIgnored weak var hostWindow: NSWindow?
    @ObservationIgnored private let reader: SQLServerXELiveReader
    private(set) var events: [SQLServerXEEvent] = []
    var selectedEventID: String?
    var filter = ""
    /// The columns the events are sorted by, the first first; none keeps the order they came in.
    var eventOrder: [KeyPathComparator<SQLServerXEEvent>] = []
    private(set) var isPaused = false
    /// The session runs (a stopped one's ring buffer is gone).
    private(set) var sessionRuns = true
    private(set) var droppedEvents: Int?
    private(set) var isTruncated = false
    /// Events left out because more than `kept` came.
    private(set) var leftOut = 0
    var notice: (text: String, isError: Bool)?
    @ObservationIgnored private var poll: Task<Void, Never>?

    init(connection: RelationalOpenConnection, sessionName: String, scope: SQLServerXEScope, database: String? = nil, source: SQLServerXELiveReader.Source) {
        self.connection = connection
        self.sessionName = sessionName
        self.scope = scope
        self.database = scope == .database ? database : nil
        self.source = source
        reader = SQLServerXELiveReader(sessionName: sessionName, scope: scope, database: self.database, source: source)
    }

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { sessionName }
    var tabSymbol: String { "dot.radiowaves.left.and.right" }
    var tabIdentity: String? { Self.identity(scope: scope, database: database, name: sessionName) }

    func refresh() { readOnce() }

    func close() {
        poll?.cancel()
        poll = nil
    }

    func makeView(app: AppModel) -> AnyView { AnyView(SQLServerLiveDataView(model: self)) }

    /// Starts reading, every second and a half, until paused or closed.
    func start() {
        guard poll == nil else { return }
        isPaused = false
        poll = Task { [weak self] in
            while !Task.isCancelled {
                await self?.read()
                try? await Task.sleep(for: .milliseconds(1500))
            }
        }
    }

    func pause() {
        poll?.cancel()
        poll = nil
        isPaused = true
    }

    func resume() { start() }

    /// Clears what's shown; the session's events from now on come in.
    func clear() {
        events = []
        leftOut = 0
        selectedEventID = nil
    }

    /// One reading now.
    func readOnce() {
        Task { await read() }
    }

    /// Reads the events since the last reading.
    func read() async {
        guard let session = connection.sqlServerSession else { return }
        do {
            let reading = try await reader.read(session: session)
            sessionRuns = reading.isRunning
            droppedEvents = reading.droppedEvents
            isTruncated = reading.isTruncated
            guard !reading.events.isEmpty else { return }
            events += reading.events
            if events.count > Self.kept {
                leftOut += events.count - Self.kept
                events.removeFirst(events.count - Self.kept)
            }
            notice = nil
        } catch {
            if connection.noteFailure(error) {
                close()
                return
            }
            notice = (SQLServerDataText.message(error), true)
        }
    }

    var shownEvents: [SQLServerXEEvent] {
        let text = filter.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return events.sorted(using: eventOrder) }
        return events.filter { event in
            event.name.localizedCaseInsensitiveContains(text) || (event.fields + event.actions).contains { $0.display.localizedCaseInsensitiveContains(text) }
        }
        .sorted(using: eventOrder)
    }

    var selected: SQLServerXEEvent? { events.first { $0.id == selectedEventID } }

    /// What an event says in a line: its statement or batch, an error’s message, the SQL text it carries, else its fields.
    static func summary(_ event: SQLServerXEEvent) -> String {
        for name in ["statement", "batch_text", "message", "sql_text", "options_text", "wait_type"] {
            if let value = event.value(name), !value.isEmpty { return SQLServerDataText.oneLine(value) }
        }
        return event.fields.prefix(4).map { "\($0.name)=\($0.display)" }.joined(separator: "  ")
    }

    /// A duration field (microseconds) in milliseconds, when the event has one.
    static func duration(_ event: SQLServerXEEvent) -> String {
        guard let text = event.fields.first(where: { $0.name == "duration" })?.value, let micro = Double(text) else { return "" }
        return SQLServerDataTime.milliseconds(micro / 1000)
    }
}

struct SQLServerLiveDataView: View {
    @Bindable var model: SQLServerLiveDataTabModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: SQLServerDataConnectionDisplay(model.connection), database: model.database,
                                 item: (symbol: "waveform.path.ecg", name: model.sessionName), tool: "Live Data") {
                BarButton(title: model.isPaused ? "Resume" : "Pause", symbol: model.isPaused ? "play.fill" : "pause.fill",
                          help: model.isPaused ? "Read the session’s events again" : "Stop reading for now") {
                    model.isPaused ? model.resume() : model.pause()
                }
                BarButton(title: "Clear", symbol: "trash", help: "Clear the events shown") { model.clear() }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if !model.sessionRuns {
                SQLServerDataBanner(text: "The session isn’t running: start it in the Extended Events tab to see its events.")
                Divider()
            }
            RelationalToolFilterBar {
                Text(sourceText).foregroundStyle(Theme.textSecondary)
                Spacer()
                RelationalSearchField(text: $model.filter, placeholder: "Filter events")
            }
            Divider()
            VSplitView {
                table.frame(minHeight: 200, idealHeight: 360)
                detail.frame(minHeight: 110, idealHeight: 180)
            }
            Divider()
            RelationalStatusBar {
                if !model.isPaused, model.sessionRuns { ProgressView().controlSize(.small) }
                Text(SQLServerDataCount.count(model.events.count, "event") + (model.leftOut > 0 ? " (\(model.leftOut.formatted()) older ones left out)" : ""))
                if let dropped = model.droppedEvents, dropped > 0 {
                    Text("The session dropped \(dropped.formatted()) under load.").foregroundStyle(Theme.warning)
                }
                if model.isTruncated { Text("The buffer was too big to read whole.").foregroundStyle(Theme.warning) }
                Spacer()
                Text("Times are this Mac’s.").foregroundStyle(Theme.textTertiary)
            }
        }
        .background(Theme.surface)
        .onAppear { model.start() }
    }

    private var sourceText: String {
        switch model.source {
        case .ringBuffer: "From its ring buffer, every 1.5 seconds"
        case .eventFile(let pattern): "From its event files (\(SQLServerServerPath.lastComponent(pattern))), every 1.5 seconds"
        }
    }

    private var table: some View {
        Table(model.shownEvents, selection: $model.selectedEventID, sortOrder: $model.eventOrder) {
            TableColumn("Time", value: \.timeOrNever) { event in Text(SQLServerDataTime.time(event.timestamp)).monospacedDigit() }
                .width(min: 70, ideal: 90)
            TableColumn("Event", value: \.name) { event in Text(event.name).lineLimit(1) }
                .width(min: 100, ideal: 150)
            TableColumn("What", value: \.summaryText) { event in Text(SQLServerLiveDataTabModel.summary(event)).font(.code(11)).lineLimit(1) }
                .width(min: 200, ideal: 420)
            TableColumn("Duration", value: \.durationOrNone) { event in Text(SQLServerLiveDataTabModel.duration(event)).monospacedDigit() }
                .width(min: 50, ideal: 80)
            TableColumn("Database", value: \.databaseText) { event in Text(event.value("database_name") ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 60, ideal: 90)
            TableColumn("Application", value: \.applicationText) { event in Text(event.value("client_app_name") ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 70, ideal: 120)
            TableColumn("Session", value: \.sessionText) { event in Text(event.value("session_id") ?? "").monospacedDigit().foregroundStyle(Theme.textSecondary) }
                .width(min: 40, ideal: 60)
        }
        .font(.db(12))
        .overlay {
            if model.shownEvents.isEmpty {
                EmptyStateView(symbol: "dot.radiowaves.left.and.right", title: model.filter.isEmpty ? "Waiting for Events" : "No Matches",
                               message: model.filter.isEmpty ? "The session’s events show here as it collects them." : "No event has “\(model.filter)” in it.")
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let event = model.selected {
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(event.package).\(event.name) at \(SQLServerDataTime.full(event.timestamp))").font(.db(12, .semibold))
                    ForEach(Array((event.fields.map { ($0, false) } + event.actions.map { ($0, true) }).enumerated()), id: \.offset) { _, item in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text((item.1 ? "\(item.0.package ?? "").": "") + item.0.name).font(.code(11)).foregroundStyle(Theme.textSecondary)
                                .frame(width: 220, alignment: .trailing)
                            Text(item.0.display).font(.code(11.5)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            EmptyStateView(symbol: "list.bullet.rectangle", title: "Select an Event", message: "Every field and global field it carried shows here.")
        }
    }
}

// MARK: What the columns sort by

/// What the events' columns show, which a click on their header sorts by, blanks first.
fileprivate extension SQLServerXEEvent {
    var timeOrNever: Date { timestamp ?? .distantPast }
    var summaryText: String { SQLServerLiveDataTabModel.summary(self) }
    var durationOrNone: Double { fields.first { $0.name == "duration" }.flatMap { Double($0.value) } ?? -1 }
    var databaseText: String { value("database_name") ?? "" }
    var applicationText: String { value("client_app_name") ?? "" }
    var sessionText: String { value("session_id") ?? "" }
}
