import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Running Queries tab of a Redshift connection: the statements running or waiting in a queue now, and the sessions
/// signed in (`RedshiftOpsRunning`), with Cancel Query… and Terminate Session…, each after a review that says what it
/// interrupts.
///
/// It reads as it opens and when the person refreshes; on a provisioned cluster it can read again at an interval while
/// it's shown, never on Serverless, which bills every query. The session that reads the lists is left out of the
/// statements and marked in the sessions, as are the person's own consoles. A regular user may be shown only their own
/// rows: the tab says so rather than let an empty list read as nothing running.
@Observable
final class RedshiftOpsRunningModel: RedshiftOpsTool {
    static let identity = RedshiftOpsToolKind.runningQueries.identity

    enum Pane: String, CaseIterable {
        case queries, sessions

        var title: String {
            switch self {
            case .queries: "Queries"
            case .sessions: "Sessions"
            }
        }
    }

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow? { didSet { autoRefresh.window = hostWindow } }
    let reading = RedshiftOpsReading()
    let autoRefresh: RedshiftOpsAutoRefresh
    private(set) var snapshot: RedshiftOpsRunning.Snapshot?
    var pane = Pane.queries
    var search = ""
    var querySelection: Set<String> = []
    var sessionSelection: Set<Int> = []
    var querySort: [KeyPathComparator<RedshiftOpsQuery>] = []
    var sessionSort: [KeyPathComparator<RedshiftOpsSession>] = []
    var notice: (text: String, isError: Bool)?
    @ObservationIgnored private var hasAppeared = false

    init(connection: RelationalOpenConnection) {
        self.connection = connection
        autoRefresh = RedshiftOpsAutoRefresh(deployment: RedshiftOpsTools.deployment(of: connection))
    }

    var tabTitle: String { RedshiftOpsToolKind.runningQueries.title }
    var tabSymbol: String { RedshiftOpsToolKind.runningQueries.symbol }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(RedshiftOpsRunningView(model: self)) }

    /// As the tab shows: the first time, it reads; after that it reads by itself only if the person turned that on.
    func appeared() {
        if !hasAppeared {
            hasAppeared = true
            refresh()
        }
        autoRefresh.shown { [weak self] in await self?.read() }
    }

    func disappeared() {
        autoRefresh.hidden()
    }

    func close() {
        autoRefresh.stop()
    }

    /// Refresh (⌘R, the Refresh button).
    func refresh() {
        Task { await read() }
    }

    func read() async {
        let deployment = deployment
        let viewer = snapshot?.viewer
        guard let found = await reading.read(on: connection, { session in
            try await RedshiftOpsRunning.read(on: session, deployment: deployment, viewer: viewer)
        }) else { return }
        snapshot = found
        let queryIDs = Set(found.queries.map(\.id))
        if !querySelection.isSubset(of: queryIDs) { querySelection = querySelection.intersection(queryIDs) }
        let sessionIDs = Set(found.sessions.map(\.sessionID))
        if !sessionSelection.isSubset(of: sessionIDs) { sessionSelection = sessionSelection.intersection(sessionIDs) }
    }

    // MARK: What it shows

    /// The process IDs of the person's own consoles on the connection.
    var consoleProcessIDs: Set<Int> {
        guard let workspace = windowController?.workspace else { return [] }
        return RedshiftOpsConsoles.processIDs(on: connection, in: workspace)
    }

    var queries: [RedshiftOpsQuery] {
        let all = snapshot?.queries ?? []
        let text = search.trimmingCharacters(in: .whitespaces)
        let found = text.isEmpty ? all : all.filter { query in
            [query.text, query.user, query.database, query.label, query.sessionID.map(String.init) ?? "", query.queryID.map(String.init) ?? ""]
                .contains { $0.localizedCaseInsensitiveContains(text) }
        }
        return querySort.isEmpty ? found : found.sorted(using: querySort)
    }

    var sessions: [RedshiftOpsSession] {
        let all = snapshot?.sessions ?? []
        let text = search.trimmingCharacters(in: .whitespaces)
        let found = text.isEmpty ? all : all.filter { session in
            [session.user, session.database, String(session.sessionID)].contains { $0.localizedCaseInsensitiveContains(text) }
        }
        return sessionSort.isEmpty ? found : found.sorted(using: sessionSort)
    }

    var selectedQuery: RedshiftOpsQuery? {
        guard pane == .queries, querySelection.count == 1, let id = querySelection.first else { return nil }
        return snapshot?.queries.first { $0.id == id }
    }

    var selectedSession: RedshiftOpsSession? {
        guard pane == .sessions, sessionSelection.count == 1, let id = sessionSelection.first else { return nil }
        return snapshot?.session(id)
    }

    /// The session Terminate Session… ends: the selected session, or the selected statement's.
    var terminateTarget: Int? {
        if let selectedSession { return selectedSession.sessionID }
        guard let query = selectedQuery else { return nil }
        return query.sessionID ?? query.live?.processID
    }

    /// The sentences under the filters: what isn't shown to the signed-in user, what couldn't be read, what reading costs.
    var notes: [String] {
        guard let snapshot else { return deployment == .serverless ? [RedshiftOpsRefresh.serverlessNote] : [] }
        var notes = snapshot.problems
        switch pane {
        case .queries where snapshot.queriesMayBeOwnOnly: notes.append(RedshiftOpsViewer.ownRowsNote(.queries))
        case .sessions where snapshot.sessionsMayBeOwnOnly: notes.append(RedshiftOpsViewer.ownRowsNote(.sessions))
        default: break
        }
        if deployment == .serverless { notes.append(RedshiftOpsRefresh.serverlessNote) }
        return notes
    }

    /// Why the selected statement can't be canceled from here; nil when it can.
    var cancelRefusal: String? {
        guard let query = selectedQuery else { return pane == .queries ? "Select a statement." : "Select a statement in Queries." }
        if connection.isReadOnly { return "The connection is read-only: PuggleDB changes nothing on it." }
        guard query.isRunning else { return "It isn’t running any more." }
        return RedshiftOpsStop.processID(of: query, deployment: deployment) == nil ? "Redshift didn’t say which session runs it." : nil
    }

    /// Why no session can be terminated from here; nil when one can.
    var terminateRefusal: String? {
        guard let target = terminateTarget else { return "Select a session, or a statement." }
        if connection.isReadOnly { return "The connection is read-only: PuggleDB changes nothing on it." }
        return target == snapshot?.readerSessionID ? "That’s the session this list was read on." : nil
    }

    /// After a stop: what Redshift was asked, and on a provisioned cluster the lists again. On Serverless the person
    /// refreshes, as each read is billed.
    func stopped(_ action: RedshiftOpsStop.Action, processID: Int) {
        let refreshNote = deployment == .serverless ? " Refresh to see the lists now." : ""
        notice = (RedshiftOpsStop.success(action, processID: processID) + refreshNote, false)
        if deployment != .serverless { refresh() }
    }
}

/// What the lists sort by.
extension RedshiftOpsQuery {
    var startRank: Date { startTime ?? .distantPast }
    var elapsedRank: Double { elapsedSeconds() ?? 0 }
    var queueRank: Double { queueSeconds ?? 0 }
    var sessionRank: Int { sessionID ?? live?.processID ?? 0 }
    var rowsRank: Int64 { returnedRows ?? -1 }
}

extension RedshiftOpsSession {
    var startRank: Date { startTime ?? .distantPast }
}

struct RedshiftOpsRunningView: View {
    @Bindable var model: RedshiftOpsRunningModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), tool: RedshiftOpsToolKind.runningQueries.title) {
                Picker("Show", selection: $model.pane) {
                    ForEach(RedshiftOpsRunningModel.Pane.allCases, id: \.self) { pane in Text(pane.title).tag(pane) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            Divider()
            RelationalToolFilterBar {
                RelationalSearchField(text: $model.search, placeholder: model.pane == .queries ? "Search statements" : "Search sessions", width: 200)
                Spacer(minLength: 0)
                BarButton(title: "Cancel Query…", symbol: "xmark.octagon", help: model.cancelRefusal ?? "Stop the selected statement (CANCEL)",
                          isDisabled: model.cancelRefusal != nil) {
                    if let query = model.selectedQuery { model.windowController?.cancelRedshiftQuery(query, on: model.connection) }
                }
                BarButton(title: "Terminate Session…", symbol: "power", help: model.terminateRefusal ?? "End the session (PG_TERMINATE_BACKEND)",
                          isDisabled: model.terminateRefusal != nil) {
                    if let target = model.terminateTarget { model.windowController?.terminateRedshiftSession(target, on: model.connection) }
                }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            RedshiftOpsNotes(problem: model.reading.problem, notes: model.notes) { model.refresh() }
            switch model.pane {
            case .queries: queriesTable
            case .sessions: sessionsTable
            }
            if let query = model.selectedQuery {
                Divider()
                RedshiftOpsQueryDetail(query: query, deployment: model.deployment)
            }
            Divider()
            RelationalStatusBar {
                if model.reading.isReading { ProgressView().controlSize(.small) }
                Text(RedshiftOpsText.count(model.snapshot?.queries.count ?? 0, "statement") + ", "
                    + RedshiftOpsText.count(model.snapshot?.sessions.count ?? 0, "session"))
                Spacer()
                RedshiftOpsRefreshControls(autoRefresh: model.autoRefresh, readAt: model.snapshot?.readAt, isReading: model.reading.isReading) {
                    model.refresh()
                }
            }
        }
        .background(Theme.surface)
        .onAppear { model.appeared() }
        .onDisappear { model.disappeared() }
    }

    private var queriesTable: some View {
        let consoles = model.consoleProcessIDs
        return Table(model.queries, selection: $model.querySelection, sortOrder: $model.querySort) {
            TableColumn("Started", value: \.startRank) { query in Text(RedshiftOpsText.time(query.startTime)).monospacedDigit().lineLimit(1) }
                .width(min: 90, ideal: 130, max: 190)
            TableColumn("State", value: \.status) { query in RedshiftOpsStatusLabel(query: query) }
                .width(min: 70, ideal: 100, max: 150)
            TableColumn("Elapsed", value: \.elapsedRank) { query in
                Text(RedshiftOpsText.seconds(query.elapsedSeconds())).monospacedDigit().foregroundStyle(Theme.textSecondary)
            }
            .width(min: 50, ideal: 70, max: 100)
            TableColumn("Queued", value: \.queueRank) { query in
                Text(RedshiftOpsText.seconds(query.queueSeconds)).monospacedDigit().foregroundStyle(Theme.textSecondary)
            }
            .width(min: 50, ideal: 65, max: 100)
            TableColumn("User", value: \.user) { query in
                HStack(spacing: 4) {
                    Text(query.user).lineLimit(1)
                    if query.isSystem { RelationalBadge(text: "Redshift", color: Theme.textSecondary) }
                }
            }
            .width(min: 60, ideal: 110, max: 200)
            TableColumn("Database", value: \.database) { query in Text(query.database).lineLimit(1).foregroundStyle(Theme.textSecondary) }
                .width(min: 50, ideal: 90, max: 160)
            TableColumn("Session", value: \.sessionRank) { query in
                HStack(spacing: 4) {
                    Text(query.sessionID.map(String.init) ?? "").font(.code(11)).foregroundStyle(Theme.textSecondary)
                    if let id = query.sessionID, consoles.contains(id) { RelationalBadge(text: "Your console") }
                }
            }
            .width(min: 70, ideal: 120, max: 190)
            TableColumn("Statement", value: \.text) { query in Text(query.oneLineText).font(.code(12)).lineLimit(1).help(query.text) }
                .width(min: 140, ideal: 380)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { ids in
            if let query = model.snapshot?.queries.first(where: { ids.contains($0.id) }) {
                RedshiftOpsQueryMenu(query: query, connection: model.connection, controller: model.windowController)
            }
        } primaryAction: { ids in
            if let query = model.snapshot?.queries.first(where: { ids.contains($0.id) }) {
                model.windowController?.openRedshiftQueryInConsole(query, on: model.connection)
            }
        }
        .overlay {
            RedshiftOpsListOverlay(isLoading: !model.reading.hasFinished, isEmpty: model.queries.isEmpty && model.reading.problem == nil,
                                   symbol: "bolt.horizontal.circle", title: emptyQueriesTitle, message: emptyQueriesMessage)
        }
    }

    private var emptyQueriesTitle: String {
        if !model.search.isEmpty { return "No Matching Statements" }
        return model.snapshot?.queriesMayBeOwnOnly == true ? "None of Your Statements Is Running" : "Nothing Is Running"
    }

    private var emptyQueriesMessage: String {
        if !model.search.isEmpty { return "No running statement matches the search." }
        if model.snapshot?.queriesMayBeOwnOnly == true { return RedshiftOpsViewer.ownRowsNote(.queries) }
        return "No statement is running or waiting in a queue."
    }

    private var sessionsTable: some View {
        let consoles = model.consoleProcessIDs
        let reader = model.snapshot?.readerSessionID
        return Table(model.sessions, selection: $model.sessionSelection, sortOrder: $model.sessionSort) {
            TableColumn("Session", value: \.sessionID) { session in
                HStack(spacing: 4) {
                    Text(String(session.sessionID)).font(.code(11.5))
                    if session.sessionID == reader { RelationalBadge(text: "This list", color: Theme.textSecondary) }
                    if consoles.contains(session.sessionID) { RelationalBadge(text: "Your console") }
                }
            }
            .width(min: 90, ideal: 170, max: 240)
            TableColumn("User", value: \.user) { session in
                HStack(spacing: 4) {
                    Text(session.user).lineLimit(1)
                    if session.isSystem { RelationalBadge(text: "Redshift", color: Theme.textSecondary) }
                }
            }
            .width(min: 60, ideal: 110, max: 200)
            TableColumn("Database", value: \.database) { session in Text(session.database).lineLimit(1).foregroundStyle(Theme.textSecondary) }
                .width(min: 50, ideal: 90, max: 160)
            TableColumn("Signed In", value: \.startRank) { session in Text(RedshiftOpsText.time(session.startTime)).monospacedDigit().lineLimit(1) }
                .width(min: 90, ideal: 130, max: 190)
            TableColumn("Idle Timeout") { session in
                Text(session.idleTimeout.map { $0 > 0 ? RedshiftOpsText.seconds(Double($0)) : "None" } ?? "").foregroundStyle(Theme.textSecondary)
            }
            .width(min: 60, ideal: 90, max: 120)
            TableColumn("Running") { session in
                let running = model.snapshot?.queries(inSession: session.sessionID) ?? []
                Text(running.first?.oneLineText ?? "").font(.code(12)).lineLimit(1).foregroundStyle(Theme.textSecondary)
                    .help(running.first?.text ?? "Running nothing that this list shows")
            }
            .width(min: 120, ideal: 320)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: Int.self) { ids in
            if let id = ids.first {
                Button("Show This Session’s Queries") { model.windowController?.openRedshiftQueryHistory(on: model.connection, session: id) }
                Button("Copy Session ID") { RedshiftOpsText.copy(String(id)) }
                Divider()
                Button("Terminate Session…") { model.windowController?.terminateRedshiftSession(id, on: model.connection) }
                    .disabled(model.connection.isReadOnly || id == reader)
            }
        }
        .overlay {
            RedshiftOpsListOverlay(isLoading: !model.reading.hasFinished, isEmpty: model.sessions.isEmpty && model.reading.problem == nil,
                                   symbol: "person.2", title: model.search.isEmpty ? "No Sessions" : "No Matching Sessions",
                                   message: model.search.isEmpty ? "Redshift lists no session signed in." : "No session matches the search.")
        }
    }
}

/// A statement's state, colored: running, waiting in a queue, failed or done.
struct RedshiftOpsStatusLabel: View {
    let query: RedshiftOpsQuery

    var body: some View {
        let waiting = query.statusTitle == "Queued"
        Label(query.statusTitle, systemImage: waiting ? "hourglass" : query.isRunning ? "bolt.circle" : query.hasFailed ? "xmark.octagon"
            : query.wasCanceled ? "stop.circle" : "checkmark.circle")
            .foregroundStyle(query.isRunning ? (waiting ? Theme.warning : Theme.accent) : query.hasFailed ? Theme.danger : Theme.textSecondary)
            .lineLimit(1)
    }
}

/// The selected statement in full: who runs it where, what WLM says about it, its timings, its text and its error.
struct RedshiftOpsQueryDetail: View {
    let query: RedshiftOpsQuery
    let deployment: RedshiftDeployment
    /// The statement's whole text, once read from SYS_QUERY_TEXT; its first 4,000 characters until then.
    var fullText: String?
    var loadFullText: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if let id = query.queryID { Text("Query \(id)").font(.code(11)).foregroundStyle(Theme.textSecondary).textSelection(.enabled) }
                if !query.queryType.isEmpty { RelationalBadge(text: query.queryType) }
                if !query.label.isEmpty { Label(query.label, systemImage: "tag").font(.db(11)).foregroundStyle(Theme.textTertiary).help("Query group") }
                if let live = query.live, !live.wlmState.isEmpty {
                    Text("WLM: \(live.wlmState)" + (live.serviceClass.map { ", service class \($0)" } ?? ""))
                        .font(.db(11)).foregroundStyle(Theme.textTertiary)
                }
                if query.live?.onConcurrencyScaling == true { RelationalBadge(text: "Concurrency scaling", color: Theme.textSecondary) }
                Spacer(minLength: 0)
            }
            Text(facts).font(.db(11)).foregroundStyle(Theme.textSecondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if !query.errorMessage.isEmpty {
                Label(query.errorMessage, systemImage: query.wasCanceled ? "stop.circle.fill" : "xmark.octagon.fill")
                    .font(.db(12)).foregroundStyle(query.wasCanceled ? Theme.textSecondary : Theme.danger).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                Text(fullText ?? query.text).font(.code(12)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 110)
            if query.textMayBeCut, fullText == nil {
                HStack(spacing: 6) {
                    Text("Redshift’s history keeps a statement’s first 4,000 characters.").font(.db(11)).foregroundStyle(Theme.textTertiary)
                    if let loadFullText {
                        Button("Show the Whole Statement", action: loadFullText).buttonStyle(.link).font(.db(11))
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.surface)
    }

    /// "bob in dev, session 1073840810, transaction 9001 · queued 2.0 s, ran 27 s, compiled 500 ms…"
    private var facts: String {
        var who = [String]()
        if !query.user.isEmpty { who.append(query.user + (query.database.isEmpty ? "" : " in " + query.database)) }
        if let session = query.sessionID { who.append("session \(session)") }
        if let live = query.live, live.processID != query.sessionID { who.append("process \(live.processID)") }
        if let transaction = query.transactionID { who.append("transaction \(transaction)") }
        if let cluster = query.live?.clusterQueryID { who.append("cluster query \(cluster)") }
        var times = [String]()
        func add(_ title: String, _ micros: Int64?) {
            let text = RedshiftOpsText.micros(micros)
            if !text.isEmpty, micros != 0 { times.append(title + " " + text) }
        }
        add("queued", query.live?.queueTime ?? query.queueTime)
        add("planning", query.planningTime)
        add("compiling", query.compileTime)
        add("waiting for locks", query.lockWaitTime)
        add("running", query.live?.executionTime ?? query.executionTime)
        if let elapsed = query.elapsedSeconds() { times.append("in all " + RedshiftOpsText.seconds(elapsed)) }
        var results = [String]()
        if let rows = query.returnedRows { results.append(RedshiftOpsText.count(Int(clamping: rows), "row") + " returned") }
        if let bytes = query.returnedBytes, bytes > 0 { results.append(RedshiftOpsText.bytes(bytes)) }
        if query.usedResultCache == true {
            results.append("answered from the result cache" + (query.resultCacheSourceQueryID.map { " (query \($0))" } ?? ""))
        }
        if !query.serviceClassName.isEmpty || (query.serviceClassID ?? -1) >= 0 {
            results.append("queue " + (query.serviceClassName.isEmpty ? String(query.serviceClassID ?? 0) : query.serviceClassName))
        }
        if !query.priority.isEmpty, query.priority != "n/a" { results.append("priority " + query.priority) }
        if query.shortQueryAccelerated == true { results.append("short query acceleration") }
        if !query.computeType.isEmpty, query.computeType != "primary" { results.append("ran on " + query.computeType) }
        if !query.usageLimit.isEmpty { results.append("usage limit " + query.usageLimit) }
        return [who.joined(separator: ", "), times.joined(separator: ", "), results.joined(separator: ", ")].filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
}

/// A statement's context menu, in Running Queries and the history.
struct RedshiftOpsQueryMenu: View {
    let query: RedshiftOpsQuery
    let connection: RelationalOpenConnection
    let controller: RedshiftWindowController?

    var body: some View {
        Button("Open in New Console") { controller?.openRedshiftQueryInConsole(query, on: connection) }
            .disabled(query.text.isEmpty)
        if let session = query.sessionID {
            Button("Show This Session’s Queries") { controller?.openRedshiftQueryHistory(on: connection, session: session) }
        }
        Divider()
        if let id = query.queryID { Button("Copy Query ID") { RedshiftOpsText.copy(String(id)) } }
        Button("Copy Statement") { RedshiftOpsText.copy(query.text) }
        if query.isRunning {
            Divider()
            Button("Cancel Query…") { controller?.cancelRedshiftQuery(query, on: connection) }
                .disabled(connection.isReadOnly)
            if let session = query.sessionID ?? query.live?.processID {
                Button("Terminate Session…") { controller?.terminateRedshiftSession(session, on: connection) }
                    .disabled(connection.isReadOnly)
            }
        }
    }
}
