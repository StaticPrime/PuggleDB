import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Query History tab of a Snowflake connection: the account's queries from INFORMATION_SCHEMA's QUERY_HISTORY table
/// functions (by user, by warehouse or by session when one is given), filtered by when they ended, their status, their
/// user and warehouse and the text they contain, newest first.
///
/// Reading the history needs a running warehouse, so it reads only when asked: Show History (or Refresh), or as the tab
/// opens while the session's warehouse is running already. Otherwise the tab says which warehouse would start.
/// A query opens in a new console, its ID copies, and its profile (GET_QUERY_OPERATOR_STATS) opens as a plan.
@Observable
final class SnowflakeQueryHistoryModel: SnowflakeOpsTool {
    static let identity = SnowflakeOpsToolKind.queryHistory.identity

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
    let reading = SnowflakeOpsReading()

    var rangeChoice: RangeChoice = .last24Hours
    var from = Date().addingTimeInterval(-86_400)
    var to = Date()
    var status: SnowflakeQueryHistoryFilter.Status = .any
    var user = ""
    var warehouse = ""
    var sessionID = ""
    var text = ""
    var limit = "100"

    private(set) var records: [SnowflakeQueryRecord] = []
    var selection: Set<String> = []
    var sortOrder: [KeyPathComparator<SnowflakeQueryRecord>] = []
    var notice: (text: String, isError: Bool)?
    /// Why the history isn't read yet (the warehouse it reads on would start): Show History reads it.
    private(set) var waiting: String?
    /// When the history shown was read, and on which warehouse.
    private(set) var lastRead: (date: Date, warehouse: String)?
    @ObservationIgnored private var hasAppeared = false

    init(connection: RelationalOpenConnection, warehouse: String = "") {
        self.connection = connection
        self.warehouse = warehouse
    }

    var tabTitle: String { SnowflakeOpsToolKind.queryHistory.title }
    var tabSymbol: String { SnowflakeOpsToolKind.queryHistory.symbol }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(SnowflakeQueryHistoryView(model: self)) }

    func close() {}

    /// Refresh (⌘R) reads the history: it's asked for.
    func refresh() {
        Task { await read() }
    }

    // MARK: Filters

    var filter: SnowflakeQueryHistoryFilter {
        var filter = SnowflakeQueryHistoryFilter()
        filter.range = switch rangeChoice {
        case .lastHour: .lastHour
        case .last24Hours: .last24Hours
        case .last7Days: .last7Days
        case .between: .between(from, to)
        }
        filter.status = status
        filter.user = user
        filter.warehouse = warehouse
        filter.session = sessionID
        filter.text = text
        filter.limit = Int(limit.trimmingCharacters(in: .whitespaces)) ?? 100
        return filter
    }

    /// Why the filters can't be read with, in a sentence.
    var filterProblem: String? {
        guard let number = Int(limit.trimmingCharacters(in: .whitespaces)), (1...SnowflakeQueryHistory.maxLimit).contains(number) else {
            return "Show 1 to \(SnowflakeQueryHistory.maxLimit.formatted()) queries."
        }
        if !sessionID.trimmingCharacters(in: .whitespaces).isEmpty, UInt64(sessionID.trimmingCharacters(in: .whitespaces)) == nil {
            return "A session ID is a number (Running Queries and the history show it)."
        }
        return filter.problem
    }

    /// A warehouse's Show Query History: the filters say that warehouse, and the history is read as when the tab opens
    /// (at once only while the session's warehouse is running); what was shown for other filters goes.
    func showWarehouse(_ name: String) {
        warehouse = name
        sessionID = ""
        guard hasAppeared else { return }
        records = []
        lastRead = nil
        selection = []
        Task { await prepare() }
    }

    /// Shows one session's queries (a query's context menu), read at once: it was asked for.
    func showSession(of record: SnowflakeQueryRecord) {
        sessionID = record.sessionID
        user = ""
        warehouse = ""
        refresh()
    }

    // MARK: Reading

    /// As the tab first shows: the history is read at once only when the session's warehouse is running already (or
    /// there's none to wake: then the tab says how to choose one).
    func appeared() {
        guard !hasAppeared else { return }
        hasAppeared = true
        Task { await prepare() }
    }

    private func prepare() async {
        guard let session else {
            reading.clearProblem()
            notice = (notConnected, true)
            return
        }
        guard let place = await reading.read(on: connection, { try await SnowflakeOpsSessionWarehouse.read(on: $0) }) else { return }
        if place.name.isEmpty {
            reading.noteNoWarehouse()
        } else if place.isRunning {
            await read(on: session)
        } else {
            waiting = "Show History reads Snowflake’s query history on " + place.wakeSentence + "."
        }
    }

    /// Show History: reads the history the filters ask for, on the session's warehouse.
    func read() async {
        guard let session else {
            notice = (notConnected, true)
            return
        }
        await read(on: session)
    }

    private func read(on session: any SnowflakeSession) async {
        guard filterProblem == nil else { return }
        let warehouse = await session.context.warehouse
        guard !warehouse.isEmpty else {
            reading.noteNoWarehouse()
            return
        }
        let filter = filter
        let database = await Self.historyDatabase(of: connection, session: session)
        guard let found = await reading.read(on: connection, { try await SnowflakeQueryHistory.read(filter, database: database, on: $0) }) else { return }
        waiting = nil
        records = found
        lastRead = (Date(), warehouse)
        let ids = Set(found.map(\.queryID))
        if !selection.isSubset(of: ids) { selection = selection.intersection(ids) }
    }

    /// The database whose INFORMATION_SCHEMA reads the history (any the role may use: the history is the account's):
    /// the session's, else the connection's own, else the first one listed.
    static func historyDatabase(of connection: RelationalOpenConnection, session: any SnowflakeSession) async -> String {
        let current = await session.context.database
        if !current.isEmpty { return current }
        if !connection.initialDatabase.isEmpty { return connection.initialDatabase }
        return connection.databases?.first { !$0.isSystem }?.name ?? connection.databases?.first?.name ?? "SNOWFLAKE"
    }

    /// The queries the sort says, newest first until a header is clicked.
    var shown: [SnowflakeQueryRecord] {
        sortOrder.isEmpty ? records : records.sorted(using: sortOrder)
    }

    var selected: SnowflakeQueryRecord? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return records.first { $0.queryID == id }
    }
}

/// What the history and running lists sort by.
extension SnowflakeQueryRecord {
    var startRank: Date { startTime ?? .distantPast }
    var elapsedRank: Double { elapsedMs ?? 0 }
    var rowsRank: Int64 { rowsProduced ?? -1 }
    var scannedRank: Int64 { bytesScanned ?? -1 }
}

struct SnowflakeQueryHistoryView: View {
    @Bindable var model: SnowflakeQueryHistoryModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), tool: SnowflakeOpsToolKind.queryHistory.title) { EmptyView() }
            Divider()
            RelationalToolFilterBar {
                Picker("Ended", selection: $model.rangeChoice) {
                    ForEach(SnowflakeQueryHistoryModel.RangeChoice.allCases, id: \.self) { choice in Text(choice.title).tag(choice) }
                }
                .fixedSize()
                .help("When the queries ended")
                if model.rangeChoice == .between {
                    DatePicker("From", selection: $model.from, displayedComponents: [.date, .hourAndMinute]).labelsHidden().accessibilityLabel("From")
                    Text("to").foregroundStyle(Theme.textSecondary)
                    DatePicker("To", selection: $model.to, displayedComponents: [.date, .hourAndMinute]).labelsHidden().accessibilityLabel("To")
                }
                Picker("Status", selection: $model.status) {
                    ForEach(SnowflakeQueryHistoryFilter.Status.allCases, id: \.self) { status in Text(status.title).tag(status) }
                }
                .labelsHidden()
                .fixedSize()
                Text("Show").foregroundStyle(Theme.textSecondary)
                TextField("Limit", text: $model.limit).textFieldStyle(.roundedBorder).frame(width: 56).accessibilityLabel("How many queries")
                Spacer(minLength: 0)
                BarButton(title: "Show History", symbol: "clock.arrow.circlepath", help: model.filterProblem ?? "Read the history on the session’s warehouse",
                          isProminent: true, isDisabled: model.filterProblem != nil || model.reading.isReading) { model.refresh() }
            }
            Divider()
            RelationalToolFilterBar {
                field("User", text: $model.user, prompt: "Any user")
                field("Warehouse", text: $model.warehouse, prompt: "Any warehouse")
                field("Session", text: $model.sessionID, prompt: "Any session")
                RelationalSearchField(text: $model.text, placeholder: "Text contains", width: 200)
                Spacer(minLength: 0)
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
            } else if let filterProblem = model.filterProblem {
                SnowflakeOpsInfoBar(text: filterProblem)
                Divider()
            } else if let waiting = model.waiting {
                SnowflakeOpsInfoBar(text: waiting)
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
                if let lastRead = model.lastRead {
                    Text("read at \(lastRead.date.formatted(date: .omitted, time: .standard)) on \(lastRead.warehouse)").foregroundStyle(Theme.textTertiary)
                }
                Spacer()
            }
        }
        .background(Theme.surface)
        .onAppear { model.appeared() }
    }

    private func field(_ label: String, text: Binding<String>, prompt: String) -> some View {
        TextField(label, text: text, prompt: Text(prompt)).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 130).accessibilityLabel(label)
            .onSubmit { model.refresh() }
    }

    private var table: some View {
        Table(model.shown, selection: $model.selection, sortOrder: $model.sortOrder) {
            SnowflakeQueryColumns.leading()
            SnowflakeQueryColumns.trailing()
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { ids in
            if let record = model.records.first(where: { ids.contains($0.queryID) }) {
                SnowflakeQueryMenu(record: record, connection: model.connection, controller: model.windowController) { model.showSession(of: record) }
            }
        } primaryAction: { ids in
            if let record = model.records.first(where: { ids.contains($0.queryID) }) {
                model.windowController?.openSnowflakeQueryInConsole(record, on: model.connection)
            }
        }
        .overlay {
            SnowflakeOpsListOverlay(isLoading: model.reading.isReading && model.records.isEmpty, isEmpty: model.records.isEmpty && !model.reading.isReading,
                                    symbol: "clock.arrow.circlepath", title: model.lastRead == nil ? "Query History" : "No Queries",
                                    message: model.lastRead == nil ? "Choose filters, then Show History." : "No query matches the filters.")
        }
    }
}

/// The selected query in full: its text, and why it failed.
struct SnowflakeQueryDetail: View {
    let record: SnowflakeQueryRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(record.queryID).font(.code(11)).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                if !record.queryType.isEmpty { RelationalBadge(text: record.queryType.replacingOccurrences(of: "_", with: " ")) }
                if !record.role.isEmpty { Text("as \(record.role)").font(.db(11)).foregroundStyle(Theme.textTertiary) }
                if !record.queryTag.isEmpty { Label(record.queryTag, systemImage: "tag").font(.db(11)).foregroundStyle(Theme.textTertiary) }
                Spacer(minLength: 0)
            }
            if record.hasFailed {
                Label("\(record.errorCode.isEmpty ? "" : record.errorCode + ": ")\(record.errorMessage)", systemImage: "xmark.octagon.fill")
                    .font(.db(12)).foregroundStyle(Theme.danger).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                Text(record.text).font(.code(12)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 110)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.surface)
    }
}

/// The columns the history and Running Queries share.
enum SnowflakeQueryColumns {
    typealias Comparator = KeyPathComparator<SnowflakeQueryRecord>

    @TableColumnBuilder<SnowflakeQueryRecord, Comparator>
    static func leading() -> some TableColumnContent<SnowflakeQueryRecord, Comparator> {
        TableColumn("Started", value: \.startRank) { record in Text(SnowflakeOpsText.time(record.startTime)).monospacedDigit().lineLimit(1) }
            .width(min: 90, ideal: 140, max: 190)
        TableColumn("Status", value: \.status) { record in
            Label(record.statusTitle, systemImage: record.isRunning ? "bolt.circle" : record.hasFailed ? "xmark.octagon" : "checkmark.circle")
                .foregroundStyle(record.isRunning ? Theme.accent : record.hasFailed ? Theme.danger : Theme.textSecondary)
                .lineLimit(1)
        }
        .width(min: 70, ideal: 100, max: 150)
        TableColumn("Elapsed", value: \.elapsedRank) { record in
            Text(SnowflakeOpsText.seconds(record.elapsedMs.map { $0 / 1000 })).monospacedDigit().foregroundStyle(Theme.textSecondary)
        }
        .width(min: 50, ideal: 70, max: 100)
        TableColumn("User", value: \.user) { record in Text(record.user).lineLimit(1) }
            .width(min: 50, ideal: 100, max: 180)
        TableColumn("Warehouse", value: \.warehouse) { record in
            Text(record.warehouse + (record.warehouseSize.isEmpty ? "" : " (\(record.warehouseSize))")).lineLimit(1).foregroundStyle(Theme.textSecondary)
        }
        .width(min: 60, ideal: 130, max: 200)
    }

    @TableColumnBuilder<SnowflakeQueryRecord, Comparator>
    static func trailing() -> some TableColumnContent<SnowflakeQueryRecord, Comparator> {
        TableColumn("Database", value: \.database) { record in Text(record.database).lineLimit(1).foregroundStyle(Theme.textSecondary) }
            .width(min: 50, ideal: 100, max: 180)
        TableColumn("Rows", value: \.rowsRank) { record in
            Text(record.rowsProduced.map { $0.formatted() } ?? "").monospacedDigit().foregroundStyle(Theme.textSecondary)
        }
        .width(min: 40, ideal: 60, max: 100)
        TableColumn("Scanned", value: \.scannedRank) { record in Text(SnowflakeOpsText.bytes(record.bytesScanned)).foregroundStyle(Theme.textSecondary) }
            .width(min: 50, ideal: 70, max: 100)
        TableColumn("Query", value: \.text) { record in Text(record.oneLineText).font(.code(12)).lineLimit(1).help(record.text) }
            .width(min: 120, ideal: 360)
        TableColumn("Query ID", value: \.queryID) { record in Text(record.queryID).font(.code(11)).foregroundStyle(Theme.textTertiary).lineLimit(1) }
            .width(min: 80, ideal: 120)
    }
}

/// A query's context menu, in the history and Running Queries.
struct SnowflakeQueryMenu: View {
    let record: SnowflakeQueryRecord
    let connection: RelationalOpenConnection
    let controller: SnowflakeWindowController?
    let showSession: () -> Void

    var body: some View {
        Button("Open in New Console") { controller?.openSnowflakeQueryInConsole(record, on: connection) }
            .disabled(record.text.isEmpty)
        Button("Show Profile") { controller?.showSnowflakeQueryProfile(record, on: connection) }
            .disabled(record.isRunning)
        Button("Show This Session’s Queries") { showSession() }
            .disabled(record.sessionID.isEmpty)
        Divider()
        Button("Copy Query ID") { SnowflakeOpsText.copy(record.queryID) }
        Button("Copy Query Text") { SnowflakeOpsText.copy(record.text) }
        if record.isRunning {
            Divider()
            Button("Cancel Query…") { controller?.cancelSnowflakeQuery(record, on: connection) }
                .disabled(connection.isReadOnly)
        }
    }
}
