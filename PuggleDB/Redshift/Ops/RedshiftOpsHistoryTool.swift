import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Query History tab of a Redshift connection (`RedshiftOpsHistory`): the statements users ran, from
/// SYS_QUERY_HISTORY, filtered by when they started, how they ended, who ran them, where, in which session, what kind
/// they are and what they say, newest first, with their timings, rows, result cache use and errors. A statement the
/// history cut at 4,000 characters is read whole from SYS_QUERY_TEXT when asked; on a provisioned cluster the cluster
/// queries a statement ran as come from STL_QUERY when asked.
///
/// It reads as it opens, and when the person shows the history again; never by itself. Redshift keeps seven days, and
/// shows a regular user only their own statements: the tab says both.
@Observable
final class RedshiftOpsHistoryModel: RedshiftOpsTool {
    static let identity = RedshiftOpsToolKind.queryHistory.identity

    enum RangeChoice: String, CaseIterable {
        case lastHour, last24Hours, last7Days, between

        var title: String {
            switch self {
            case .lastHour: "Last Hour"
            case .last24Hours: "Last 24 Hours"
            case .last7Days: "Last 7 Days"
            case .between: "Between"
            }
        }
    }

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    let reading = RedshiftOpsReading()

    var rangeChoice = RangeChoice.last24Hours
    var from = Date().addingTimeInterval(-86_400)
    var to = Date()
    var status = RedshiftOpsHistoryFilter.Status.any
    var user = ""
    var database = ""
    var sessionID = ""
    /// SYS_QUERY_HISTORY's query type; empty for any.
    var queryType = ""
    var text = ""
    var includesSystem = false
    var limit = "500"

    private(set) var page: RedshiftOpsHistory.Page?
    var selection: Set<String> = []
    var sortOrder: [KeyPathComparator<RedshiftOpsQuery>] = []
    var notice: (text: String, isError: Bool)?
    /// Whole statements read from SYS_QUERY_TEXT, by query ID.
    private(set) var fullTexts: [Int64: String] = [:]
    /// The cluster queries each statement ran as, by query ID, once read.
    private(set) var clusterQueries: [Int64: [RedshiftOpsHistory.ClusterQuery]] = [:]
    @ObservationIgnored private var hasAppeared = false

    init(connection: RelationalOpenConnection) {
        self.connection = connection
    }

    var tabTitle: String { RedshiftOpsToolKind.queryHistory.title }
    var tabSymbol: String { RedshiftOpsToolKind.queryHistory.symbol }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(RedshiftOpsHistoryView(model: self)) }

    func close() {}

    /// Refresh (⌘R) and Show History: reads the history the filters ask for.
    func refresh() {
        Task { await read() }
    }

    /// As the tab first shows, it reads with the filters it opened with.
    func appeared() {
        guard !hasAppeared else { return }
        hasAppeared = true
        refresh()
    }

    // MARK: Filters

    var filter: RedshiftOpsHistoryFilter {
        let range: RedshiftOpsHistoryFilter.Range = switch rangeChoice {
        case .lastHour: .lastHour
        case .last24Hours: .last24Hours
        case .last7Days: .last7Days
        case .between: .between(from, to)
        }
        return RedshiftOpsHistoryFilter(
            range: range, status: status, user: user.trimmingCharacters(in: .whitespaces), database: database.trimmingCharacters(in: .whitespaces),
            sessionID: Int(sessionID.trimmingCharacters(in: .whitespaces)), queryType: queryType, text: text, includesSystem: includesSystem,
            limit: Int(limit.trimmingCharacters(in: .whitespaces)) ?? 500)
    }

    /// Why the filters can't be read with, in a sentence.
    var filterProblem: String? {
        guard let number = Int(limit.trimmingCharacters(in: .whitespaces)), (1...10_000).contains(number) else {
            return "Show 1 to 10,000 statements."
        }
        let session = sessionID.trimmingCharacters(in: .whitespaces)
        if !session.isEmpty, Int(session) == nil { return "A session ID is a number (Running Queries shows them)." }
        if rangeChoice == .between, min(from, to) < Date().addingTimeInterval(-RedshiftOpsHistory.keptFor - 3_600) {
            return RedshiftOpsHistory.keptForNote + " Choose a start within the last seven days."
        }
        return nil
    }

    /// Shows one session's statements, read at once: it was asked for.
    func showSession(_ id: Int) {
        sessionID = String(id)
        user = ""
        refresh()
    }

    /// Shows one database's statements, read at once.
    func showDatabase(_ name: String) {
        database = name
        refresh()
    }

    // MARK: Reading

    func read() async {
        guard filterProblem == nil else { return }
        let filter = filter
        let viewer = page?.viewer
        guard let found = await reading.read(on: connection, { session in
            try await RedshiftOpsHistory.read(on: session, filter: filter, viewer: viewer)
        }) else { return }
        page = found
        let ids = Set(found.queries.map(\.id))
        if !selection.isSubset(of: ids) { selection = selection.intersection(ids) }
    }

    /// Reads the selected statement's whole text from SYS_QUERY_TEXT.
    func loadFullText(of query: RedshiftOpsQuery) {
        guard let id = query.queryID, fullTexts[id] == nil else { return }
        Task {
            guard let text = await reading.read(on: connection, { session in try await RedshiftOpsHistory.fullText(of: query, on: session) }) else { return }
            fullTexts[id] = text
        }
    }

    /// The statement's text as far as it's known: whole once read, else the history's.
    func text(of query: RedshiftOpsQuery) -> String {
        query.queryID.flatMap { fullTexts[$0] } ?? query.text
    }

    /// Provisioned clusters: reads the cluster queries a statement ran as, from STL_QUERY.
    func loadClusterQueries(of query: RedshiftOpsQuery) {
        guard deployment == .provisioned, let id = query.queryID, clusterQueries[id] == nil else { return }
        Task {
            guard let found = await reading.read(on: connection, { session in try await RedshiftOpsHistory.clusterQueries(for: query, on: session) })
            else { return }
            clusterQueries[id] = found
        }
    }

    // MARK: What it shows

    var shown: [RedshiftOpsQuery] {
        let all = page?.queries ?? []
        return sortOrder.isEmpty ? all : all.sorted(using: sortOrder)
    }

    var selected: RedshiftOpsQuery? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return page?.queries.first { $0.id == id }
    }

    /// The sentences under the filters.
    var notes: [String] {
        var notes: [String] = []
        if let filterProblem { notes.append(filterProblem) }
        if let page {
            if !page.problem.isEmpty { notes.append(page.problem) }
            if page.hasMore {
                notes.append("Showing the newest \(page.filter.limit.formatted()). Narrow the filters, or show more, to see the rest.")
            }
            if page.problem.isEmpty, page.mayBeOwnOnly { notes.append(RedshiftOpsViewer.ownRowsNote(.queries)) }
        }
        notes.append(RedshiftOpsHistory.keptForNote + (deployment == .serverless ? " " + RedshiftOpsRefresh.serverlessNote : ""))
        return notes
    }
}

struct RedshiftOpsHistoryView: View {
    @Bindable var model: RedshiftOpsHistoryModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), tool: RedshiftOpsToolKind.queryHistory.title) { EmptyView() }
            Divider()
            RelationalToolFilterBar {
                Picker("Started", selection: $model.rangeChoice) {
                    ForEach(RedshiftOpsHistoryModel.RangeChoice.allCases, id: \.self) { choice in Text(choice.title).tag(choice) }
                }
                .fixedSize()
                .help("When the statements started")
                if model.rangeChoice == .between {
                    DatePicker("From", selection: $model.from, displayedComponents: [.date, .hourAndMinute]).labelsHidden().accessibilityLabel("From")
                    Text("to").foregroundStyle(Theme.textSecondary)
                    DatePicker("To", selection: $model.to, displayedComponents: [.date, .hourAndMinute]).labelsHidden().accessibilityLabel("To")
                }
                Picker("Status", selection: $model.status) {
                    ForEach(RedshiftOpsHistoryFilter.Status.allCases, id: \.self) { status in Text(status.title).tag(status) }
                }
                .labelsHidden()
                .fixedSize()
                Picker("Kind", selection: $model.queryType) {
                    Text("Any Kind").tag("")
                    ForEach(RedshiftOpsHistory.queryTypes, id: \.self) { type in Text(type).tag(type) }
                }
                .labelsHidden()
                .fixedSize()
                .help("The kind of statement, as SYS_QUERY_HISTORY calls it")
                Text("Show").foregroundStyle(Theme.textSecondary)
                TextField("Limit", text: $model.limit).textFieldStyle(.roundedBorder).frame(width: 56).accessibilityLabel("How many statements")
                Spacer(minLength: 0)
                BarButton(title: "Show History", symbol: "clock.arrow.circlepath", help: model.filterProblem ?? "Read the history the filters ask for",
                          isProminent: true, isDisabled: model.filterProblem != nil || model.reading.isReading) { model.refresh() }
            }
            Divider()
            RelationalToolFilterBar {
                field("User", text: $model.user, prompt: "Any user")
                field("Database", text: $model.database, prompt: "Any database")
                field("Session", text: $model.sessionID, prompt: "Any session")
                RelationalSearchField(text: $model.text, placeholder: "Statement contains", width: 200)
                Toggle("Redshift’s own", isOn: $model.includesSystem)
                    .help("Include the statements Redshift runs itself for the cluster’s upkeep (its rdsdb user)")
                Spacer(minLength: 0)
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            RedshiftOpsNotes(problem: model.reading.problem, notes: model.notes) { model.refresh() }
            table
            if let query = model.selected {
                Divider()
                RedshiftOpsHistoryDetail(model: model, query: query)
            }
            Divider()
            RelationalStatusBar {
                if model.reading.isReading { ProgressView().controlSize(.small) }
                Text(RedshiftOpsText.count(model.page?.queries.count ?? 0, "statement") + (model.page?.hasMore == true ? " (more not shown)" : ""))
                if let page = model.page {
                    Text("read at \(page.readAt.formatted(date: .omitted, time: .standard))").foregroundStyle(Theme.textTertiary)
                }
                Spacer()
            }
        }
        .background(Theme.surface)
        .onAppear { model.appeared() }
    }

    private func field(_ label: String, text: Binding<String>, prompt: String) -> some View {
        TextField(label, text: text, prompt: Text(prompt)).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 120).accessibilityLabel(label)
            .onSubmit { model.refresh() }
    }

    private var table: some View {
        Table(model.shown, selection: $model.selection, sortOrder: $model.sortOrder) {
            TableColumn("Started", value: \.startRank) { query in Text(RedshiftOpsText.time(query.startTime)).monospacedDigit().lineLimit(1) }
                .width(min: 90, ideal: 140, max: 190)
            TableColumn("Status", value: \.status) { query in RedshiftOpsStatusLabel(query: query) }
                .width(min: 70, ideal: 100, max: 150)
            TableColumn("Elapsed", value: \.elapsedRank) { query in
                Text(RedshiftOpsText.seconds(query.elapsedSeconds())).monospacedDigit().foregroundStyle(Theme.textSecondary)
            }
            .width(min: 50, ideal: 70, max: 100)
            TableColumn("Queued", value: \.queueRank) { query in
                Text(RedshiftOpsText.seconds(query.queueSeconds)).monospacedDigit().foregroundStyle(Theme.textSecondary)
            }
            .width(min: 50, ideal: 65, max: 100)
            TableColumn("User", value: \.user) { query in Text(query.user).lineLimit(1) }
                .width(min: 50, ideal: 100, max: 180)
            TableColumn("Database", value: \.database) { query in Text(query.database).lineLimit(1).foregroundStyle(Theme.textSecondary) }
                .width(min: 50, ideal: 90, max: 160)
            TableColumn("Kind", value: \.queryType) { query in Text(query.queryType).lineLimit(1).foregroundStyle(Theme.textSecondary) }
                .width(min: 50, ideal: 70, max: 100)
            TableColumn("Rows", value: \.rowsRank) { query in
                HStack(spacing: 3) {
                    Text(query.returnedRows.map { $0.formatted() } ?? "").monospacedDigit().foregroundStyle(Theme.textSecondary)
                    if query.usedResultCache == true {
                        Image(systemName: "bolt.fill").font(.system(size: 9)).foregroundStyle(Theme.accent).help("Answered from the result cache")
                    }
                }
            }
            .width(min: 40, ideal: 70, max: 110)
            TableColumn("Statement", value: \.text) { query in Text(query.oneLineText).font(.code(12)).lineLimit(1).help(query.text) }
                .width(min: 140, ideal: 360)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { ids in
            if let query = model.page?.queries.first(where: { ids.contains($0.id) }) {
                RedshiftOpsQueryMenu(query: query, connection: model.connection, controller: model.windowController)
            }
        } primaryAction: { ids in
            if let query = model.page?.queries.first(where: { ids.contains($0.id) }) {
                model.windowController?.openRedshiftQueryInConsole(query, on: model.connection, text: model.text(of: query))
            }
        }
        .overlay {
            RedshiftOpsListOverlay(isLoading: model.reading.isReading && model.page == nil,
                                   isEmpty: (model.page?.queries ?? []).isEmpty && !model.reading.isReading && model.reading.problem == nil,
                                   symbol: "clock.arrow.circlepath", title: emptyTitle, message: emptyMessage)
        }
    }

    private var emptyTitle: String {
        guard let page = model.page else { return "Query History" }
        if !page.problem.isEmpty { return "Nothing Read" }
        return page.mayBeOwnOnly ? "None of Your Statements" : "No Statements"
    }

    private var emptyMessage: String {
        guard let page = model.page else { return "Choose filters, then Show History." }
        if !page.problem.isEmpty { return page.problem }
        if page.mayBeOwnOnly { return "None of your own statements matches the filters. " + RedshiftOpsViewer.ownRowsNote(.queries) }
        return "No statement matches the filters."
    }
}

/// The selected history statement: its facts and text, the whole statement when the history cut it, and on a
/// provisioned cluster the cluster queries it ran as.
struct RedshiftOpsHistoryDetail: View {
    let model: RedshiftOpsHistoryModel
    let query: RedshiftOpsQuery

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            RedshiftOpsQueryDetail(query: query, deployment: model.deployment, fullText: query.queryID.flatMap { model.fullTexts[$0] }) {
                model.loadFullText(of: query)
            }
            if model.deployment == .provisioned, query.queryID != nil {
                clusterQueries
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }
        }
        .background(Theme.surface)
    }

    @ViewBuilder private var clusterQueries: some View {
        if let id = query.queryID, let found = model.clusterQueries[id] {
            VStack(alignment: .leading, spacing: 3) {
                Text(found.isEmpty ? "STL_QUERY lists no cluster query for it." : "Ran on the cluster as:")
                    .font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                ForEach(found) { cluster in
                    Text(clusterLine(cluster)).font(.db(11)).foregroundStyle(cluster.wasAborted ? Theme.danger : Theme.textSecondary).textSelection(.enabled)
                }
            }
        } else if query.transactionID != nil, query.sessionID != nil {
            Button("Show the Cluster’s Queries for It") { model.loadClusterQueries(of: query) }
                .buttonStyle(.link)
                .font(.db(11))
                .help("Reads STL_QUERY: the queries the cluster ran this statement as, with their WLM queue and times")
        }
    }

    private func clusterLine(_ cluster: RedshiftOpsHistory.ClusterQuery) -> String {
        var parts = ["query \(cluster.query)"]
        if let serviceClass = cluster.serviceClass { parts.append("service class \(serviceClass)") }
        let queued = RedshiftOpsText.micros(cluster.queueTime)
        if !queued.isEmpty, cluster.queueTime != 0 { parts.append("queued " + queued) }
        let ran = RedshiftOpsText.micros(cluster.executionTime)
        if !ran.isEmpty { parts.append("ran " + ran) }
        if cluster.wasAborted { parts.append("stopped") }
        if cluster.onConcurrencyScaling { parts.append("on a concurrency-scaling cluster") }
        return parts.joined(separator: ", ") + (cluster.text.isEmpty ? "" : ": " + RedshiftOpsText.preview(cluster.text, limit: 160))
    }
}
