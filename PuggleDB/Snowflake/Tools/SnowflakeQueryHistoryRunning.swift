import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Running Queries tab of a Snowflake connection: the queries running, queued or blocked now, refreshed on a visible
/// interval while the tab is in front, as the other kinds' process lists are; one is stopped with SYSTEM$CANCEL_QUERY
/// after a review.
///
/// Each refresh asks SHOW WAREHOUSES first, which needs no warehouse: when no warehouse is running or queuing anything,
/// the list is empty and nothing more is read. Otherwise it reads INFORMATION_SCHEMA.QUERY_HISTORY on the session's
/// warehouse, but only while that warehouse is running already: a refresh on its own never starts one (Refresh does,
/// when asked).
@Observable
final class SnowflakeRunningQueriesModel: SnowflakeOpsTool {
    static let identity = SnowflakeOpsToolKind.runningQueries.identity

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow? { didSet { polling.window = hostWindow } }
    let polling = SnowflakeOpsPolling(interval: 10)
    let reading = SnowflakeOpsReading()
    private(set) var records: [SnowflakeQueryRecord] = []
    /// What SHOW WAREHOUSES said at the last refresh.
    private(set) var warehouses: [SnowflakeWarehouse] = []
    /// The session's warehouse at the last refresh.
    private(set) var sessionWarehouse: SnowflakeOpsSessionWarehouse?
    /// Why the last refresh didn't read the queries (the session's warehouse would have started): Refresh reads anyway.
    private(set) var holding: String?
    /// When the queries shown were read.
    private(set) var lastRead: Date?
    var search = ""
    var selection: Set<String> = []
    var sortOrder: [KeyPathComparator<SnowflakeQueryRecord>] = []
    var notice: (text: String, isError: Bool)?

    init(connection: RelationalOpenConnection) {
        self.connection = connection
    }

    var tabTitle: String { SnowflakeOpsToolKind.runningQueries.title }
    var tabSymbol: String { SnowflakeOpsToolKind.runningQueries.symbol }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(SnowflakeRunningQueriesView(model: self)) }

    func start() {
        polling.start { [weak self] in await self?.tick(asked: false) }
    }

    func disappeared() {
        polling.suspend()
    }

    func close() {
        polling.stop()
    }

    /// Refresh (⌘R, the Refresh button): reads the queries even when the session's warehouse would start.
    func refresh() {
        Task { await tick(asked: true) }
    }

    /// The statements running or queued on the warehouses, as SHOW WAREHOUSES counts them.
    var busyCount: Int { warehouses.reduce(0) { $0 + $1.running + $1.queued } }

    func tick(asked: Bool) async {
        guard let session else {
            notice = (notConnected, true)
            return
        }
        guard let list = await reading.read(on: connection, { try await SnowflakeWarehouses.list(on: $0) }) else { return }
        polling.noteRefreshed()
        warehouses = list
        let name = await session.context.warehouse
        let own = list.first { $0.name == name } ?? list.first { $0.name.uppercased() == name.uppercased() }
        let place = SnowflakeOpsSessionWarehouse(name: name, warehouse: own)
        sessionWarehouse = place
        guard busyCount > 0 else {
            holding = nil
            setRecords([])
            return
        }
        guard !name.isEmpty else {
            reading.noteNoWarehouse()
            return
        }
        guard asked || place.isRunning else {
            holding = "Not read: the list is read on " + place.wakeSentence + ". Refresh reads it now."
            return
        }
        let database = await SnowflakeQueryHistoryModel.historyDatabase(of: connection, session: session)
        guard let found = await reading.read(on: connection, { try await SnowflakeQueryHistory.running(database: database, on: $0) }) else { return }
        holding = nil
        setRecords(found)
    }

    private func setRecords(_ found: [SnowflakeQueryRecord]) {
        records = found
        lastRead = Date()
        let ids = Set(found.map(\.queryID))
        if !selection.isSubset(of: ids) { selection = selection.intersection(ids) }
    }

    var shown: [SnowflakeQueryRecord] {
        let text = search.trimmingCharacters(in: .whitespaces)
        let found = text.isEmpty ? records : records.filter { record in
            [record.text, record.user, record.warehouse, record.queryID, record.database].contains { $0.localizedCaseInsensitiveContains(text) }
        }
        return sortOrder.isEmpty ? found : found.sorted(using: sortOrder)
    }

    var selected: SnowflakeQueryRecord? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return records.first { $0.queryID == id }
    }

    /// Why the selected query can't be cancelled from here; nil when it can.
    var cancelRefusal: String? {
        guard let selected else { return "Select a query." }
        if connection.isReadOnly { return "The connection is read-only: PuggleDB changes nothing on it." }
        return selected.isRunning ? nil : "It isn’t running any more."
    }

    /// After a cancel: what Snowflake said, and the list again.
    func cancelled(_ answer: String?) {
        notice = ((answer ?? "").isEmpty ? "Snowflake was asked to stop the query." : answer ?? "", false)
        refresh()
    }
}

struct SnowflakeRunningQueriesView: View {
    @Bindable var model: SnowflakeRunningQueriesModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), tool: SnowflakeOpsToolKind.runningQueries.title) { EmptyView() }
            Divider()
            RelationalToolFilterBar {
                RelationalSearchField(text: $model.search, placeholder: "Search queries", width: 200)
                Spacer(minLength: 0)
                BarButton(symbol: "arrow.clockwise", help: "Refresh now, on the session’s warehouse") { model.refresh() }
                BarDivider()
                BarButton(title: "Cancel Query…", symbol: "xmark.octagon", help: model.cancelRefusal ?? "Stop the selected query (SYSTEM$CANCEL_QUERY)",
                          isDisabled: model.cancelRefusal != nil) {
                    if let record = model.selected { model.windowController?.cancelSnowflakeQuery(record, on: model.connection) }
                }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if let problem = model.reading.problem {
                SnowflakeOpsProblemBar(text: problem, needsWarehouse: model.reading.needsWarehouse,
                                       useWarehouse: { model.windowController?.useSnowflakeWarehouse(nil) }) { model.refresh() }
                Divider()
            } else if let holding = model.holding {
                SnowflakeOpsInfoBar(text: holding)
                Divider()
            } else {
                SnowflakeOpsInfoBar(text: "Each refresh asks SHOW WAREHOUSES first, which needs no warehouse; while queries run, it reads them on the session’s "
                    + "warehouse, which keeps that warehouse running (and using credits) until it suspends.")
                Divider()
            }
            table
            if let record = model.selected {
                Divider()
                SnowflakeQueryDetail(record: record)
            }
            Divider()
            RelationalStatusBar {
                if model.reading.isReading { ProgressView().controlSize(.small) }
                Text(SnowflakeOpsText.count(model.records.count, "query", "queries"))
                Text("\(model.busyCount.formatted()) running or queued on the warehouses").foregroundStyle(Theme.textTertiary)
                Spacer()
                SnowflakeOpsPollingControls(polling: model.polling)
            }
        }
        .background(Theme.surface)
        .onAppear { model.start() }
        .onDisappear { model.disappeared() }
    }

    private var table: some View {
        Table(model.shown, selection: $model.selection, sortOrder: $model.sortOrder) {
            SnowflakeQueryColumns.leading()
            SnowflakeQueryColumns.trailing()
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { ids in
            if let record = model.records.first(where: { ids.contains($0.queryID) }) {
                SnowflakeQueryMenu(record: record, connection: model.connection, controller: model.windowController) {
                    model.windowController?.openSnowflakeQueryHistory(on: model.connection, session: record.sessionID)
                }
            }
        } primaryAction: { ids in
            if let record = model.records.first(where: { ids.contains($0.queryID) }) {
                model.windowController?.openSnowflakeQueryInConsole(record, on: model.connection)
            }
        }
        .overlay {
            SnowflakeOpsListOverlay(isLoading: !model.reading.hasFinished, isEmpty: model.shown.isEmpty && model.reading.problem == nil,
                                    symbol: "bolt.horizontal.circle", title: "No Running Queries",
                                    message: model.holding != nil ? "Refresh reads them on the session’s warehouse."
                                        : model.search.isEmpty ? "Nothing is running or queued." : "No running query matches the search.")
        }
    }
}
