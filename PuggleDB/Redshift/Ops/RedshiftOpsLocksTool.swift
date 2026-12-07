import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Locks and Transactions tab of a Redshift connection (`RedshiftOpsLocks`): who waits for whom first, with how sure
/// that is; then the open transactions with their locks, and whether each one's session is running something or left
/// it open and idle; and on a provisioned cluster the table updates STV_LOCKS lists, which only a superuser sees.
/// Terminate Session… ends a transaction's session, rolling it back.
///
/// It reads as it opens and when the person refreshes, and on a provisioned cluster at an interval while it's shown if
/// the person turns that on.
@Observable
final class RedshiftOpsLocksModel: RedshiftOpsTool {
    static let identity = RedshiftOpsToolKind.locks.identity

    enum Pane: String, CaseIterable {
        case transactions, tableUpdates

        var title: String {
            switch self {
            case .transactions: "Transactions"
            case .tableUpdates: "Table Updates"
            }
        }
    }

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow? { didSet { autoRefresh.window = hostWindow } }
    let reading = RedshiftOpsReading()
    let autoRefresh: RedshiftOpsAutoRefresh
    private(set) var snapshot: RedshiftOpsLocks.Snapshot?
    var pane = Pane.transactions
    var search = ""
    var selection: Set<String> = []
    var sortOrder: [KeyPathComparator<RedshiftOpsLocks.Transaction>] = []
    var notice: (text: String, isError: Bool)?
    @ObservationIgnored private var hasAppeared = false

    init(connection: RelationalOpenConnection) {
        self.connection = connection
        autoRefresh = RedshiftOpsAutoRefresh(deployment: RedshiftOpsTools.deployment(of: connection))
    }

    var tabTitle: String { RedshiftOpsToolKind.locks.title }
    var tabSymbol: String { RedshiftOpsToolKind.locks.symbol }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(RedshiftOpsLocksView(model: self)) }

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

    func refresh() {
        Task { await read() }
    }

    func read() async {
        let deployment = deployment
        let viewer = snapshot?.viewer
        guard let found = await reading.read(on: connection, { session in
            try await RedshiftOpsLocks.read(on: session, deployment: deployment, viewer: viewer)
        }) else { return }
        snapshot = found
        let ids = Set(found.transactions.map(\.id))
        if !selection.isSubset(of: ids) { selection = selection.intersection(ids) }
    }

    // MARK: What it shows

    var transactions: [RedshiftOpsLocks.Transaction] {
        let all = snapshot?.transactions ?? []
        let text = search.trimmingCharacters(in: .whitespaces)
        let found = text.isEmpty ? all : all.filter { transaction in
            ([transaction.owner, transaction.database, String(transaction.transactionID), String(transaction.processID)]
                + transaction.locks.map(\.tableName)).contains { $0.localizedCaseInsensitiveContains(text) }
        }
        return sortOrder.isEmpty ? found : found.sorted(using: sortOrder)
    }

    var selected: RedshiftOpsLocks.Transaction? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return snapshot?.transactions.first { $0.id == id }
    }

    /// The sentences under the filters.
    var notes: [String] {
        guard let snapshot else { return deployment == .serverless ? [RedshiftOpsRefresh.serverlessNote] : [] }
        var notes = snapshot.problems
        if snapshot.transactionsMayBeOwnOnly { notes.append(RedshiftOpsViewer.ownRowsNote(.transactions)) }
        if deployment == .serverless { notes.append(RedshiftOpsRefresh.serverlessNote) }
        return notes
    }

    var terminateRefusal: String? {
        guard selected != nil else { return "Select a transaction." }
        return connection.isReadOnly ? "The connection is read-only: PuggleDB changes nothing on it." : nil
    }

    func stopped(processID: Int) {
        let refreshNote = deployment == .serverless ? " Refresh to see the locks now." : ""
        notice = (RedshiftOpsStop.success(.terminate, processID: processID) + " Its transaction was rolled back, and its locks released." + refreshNote,
                  false)
        if deployment != .serverless { refresh() }
    }
}

/// What the transactions sort by.
extension RedshiftOpsLocks.Transaction {
    var startRank: Date { startTime ?? .distantPast }
    var activityRank: Int {
        switch activity {
        case .idle: 0
        case .running: 1
        case .unknown: 2
        }
    }
}

struct RedshiftOpsLocksView: View {
    @Bindable var model: RedshiftOpsLocksModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), tool: RedshiftOpsToolKind.locks.title) {
                Picker("Show", selection: $model.pane) {
                    ForEach(RedshiftOpsLocksModel.Pane.allCases, id: \.self) { pane in Text(pane.title).tag(pane) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            Divider()
            RelationalToolFilterBar {
                RelationalSearchField(text: $model.search, placeholder: "Search transactions", width: 200)
                Spacer(minLength: 0)
                BarButton(title: "Terminate Session…", symbol: "power", help: model.terminateRefusal ?? "End the transaction’s session, rolling it back",
                          isDisabled: model.terminateRefusal != nil) {
                    if let transaction = model.selected {
                        model.windowController?.terminateRedshiftSession(transaction.processID, on: model.connection)
                    }
                }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            RedshiftOpsNotes(problem: model.reading.problem, notes: model.notes) { model.refresh() }
            if let waits = model.snapshot?.waits, !waits.isEmpty {
                RedshiftOpsWaitsList(waits: waits) { transaction in
                    model.pane = .transactions
                    model.selection = [transaction.id]
                }
                Divider()
            }
            switch model.pane {
            case .transactions:
                transactionsTable
                if let transaction = model.selected {
                    Divider()
                    RedshiftOpsTransactionDetail(transaction: transaction)
                }
            case .tableUpdates:
                tableUpdates
            }
            Divider()
            RelationalStatusBar {
                if model.reading.isReading { ProgressView().controlSize(.small) }
                Text(RedshiftOpsText.count(model.snapshot?.transactions.count ?? 0, "open transaction") + ", "
                    + RedshiftOpsText.count(model.snapshot?.waits.count ?? 0, "waiting", "waiting"))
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

    private var transactionsTable: some View {
        let blocking = Set(model.snapshot?.blockingTransactions.map(\.id) ?? [])
        return Table(model.transactions, selection: $model.selection, sortOrder: $model.sortOrder) {
            TableColumn("Transaction", value: \.transactionID) { transaction in
                HStack(spacing: 4) {
                    Text(String(transaction.transactionID)).font(.code(11.5))
                    if blocking.contains(transaction.id) { RelationalBadge(text: "Blocking", color: Theme.danger) }
                    if transaction.isWaiting { RelationalBadge(text: "Waiting", color: Theme.warning) }
                }
            }
            .width(min: 90, ideal: 170, max: 240)
            TableColumn("Session", value: \.processID) { transaction in Text(String(transaction.processID)).font(.code(11.5)).foregroundStyle(Theme.textSecondary) }
                .width(min: 70, ideal: 100, max: 140)
            TableColumn("Owner", value: \.owner) { transaction in Text(transaction.owner).lineLimit(1) }
                .width(min: 60, ideal: 100, max: 180)
            TableColumn("Database", value: \.database) { transaction in Text(transaction.database).lineLimit(1).foregroundStyle(Theme.textSecondary) }
                .width(min: 50, ideal: 80, max: 150)
            TableColumn("Open For", value: \.startRank) { transaction in
                Text(RedshiftOpsText.seconds(transaction.startTime.map { max(Date().timeIntervalSince($0), 0) }))
                    .monospacedDigit().foregroundStyle(Theme.textSecondary).help(RedshiftOpsText.time(transaction.startTime))
            }
            .width(min: 60, ideal: 80, max: 120)
            TableColumn("Doing", value: \.activityRank) { transaction in RedshiftOpsActivityLabel(activity: transaction.activity) }
                .width(min: 120, ideal: 260)
            TableColumn("Tables") { transaction in
                Text(transaction.locks.filter(\.isTable).map { "\($0.tableName) (\($0.modeTitle)\($0.isGranted ? "" : ", waiting"))" }.joined(separator: ", "))
                    .lineLimit(1).foregroundStyle(Theme.textSecondary)
            }
            .width(min: 120, ideal: 300)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { ids in
            if let transaction = model.snapshot?.transactions.first(where: { ids.contains($0.id) }) {
                Button("Show This Session’s Queries") { model.windowController?.openRedshiftQueryHistory(on: model.connection, session: transaction.processID) }
                Button("Copy Transaction ID") { RedshiftOpsText.copy(String(transaction.transactionID)) }
                Divider()
                Button("Terminate Session…") { model.windowController?.terminateRedshiftSession(transaction.processID, on: model.connection) }
                    .disabled(model.connection.isReadOnly)
            }
        }
        .overlay {
            RedshiftOpsListOverlay(isLoading: !model.reading.hasFinished, isEmpty: model.transactions.isEmpty && model.reading.problem == nil,
                                   symbol: "lock.open", title: emptyTitle, message: emptyMessage)
        }
    }

    private var emptyTitle: String {
        if !model.search.isEmpty { return "No Matching Transactions" }
        return model.snapshot?.transactionsMayBeOwnOnly == true ? "None of Your Transactions Is Open" : "No Open Transactions"
    }

    private var emptyMessage: String {
        if !model.search.isEmpty { return "No open transaction matches the search." }
        if model.snapshot?.transactionsMayBeOwnOnly == true { return RedshiftOpsViewer.ownRowsNote(.transactions) }
        return "No session has a transaction open, so nothing holds a lock."
    }

    @ViewBuilder private var tableUpdates: some View {
        if let snapshot = model.snapshot, snapshot.tableLocksVisibility != .shown {
            RedshiftOpsInfoBar(text: snapshot.tableLocksVisibility.note, symbol: "lock.shield")
            Spacer(minLength: 0)
        } else {
            Table(model.snapshot?.tableLocks ?? []) {
                TableColumn("Table") { lock in Text(lock.tableName).font(.code(12)).lineLimit(1) }
                    .width(min: 120, ideal: 220)
                TableColumn("Lock") { lock in Text(lock.status).lineLimit(1) }
                    .width(min: 100, ideal: 150)
                TableColumn("Transaction") { lock in Text(lock.ownerTransactionID.map(String.init) ?? "").font(.code(11.5)) }
                    .width(min: 70, ideal: 100)
                TableColumn("Session") { lock in Text(lock.ownerProcessID.map(String.init) ?? "").font(.code(11.5)).foregroundStyle(Theme.textSecondary) }
                    .width(min: 70, ideal: 100)
                TableColumn("Last Update") { lock in Text(RedshiftOpsText.time(lock.lastUpdate)).monospacedDigit() }
                    .width(min: 90, ideal: 130)
                TableColumn("Last Commit") { lock in Text(RedshiftOpsText.time(lock.lastCommit)).monospacedDigit().foregroundStyle(Theme.textSecondary) }
                    .width(min: 90, ideal: 130)
            }
            .font(.db(12))
            .overlay {
                RedshiftOpsListOverlay(isLoading: !model.reading.hasFinished, isEmpty: (model.snapshot?.tableLocks ?? []).isEmpty && model.reading.problem == nil,
                                       symbol: "tablecells", title: "No Table Updates", message: "STV_LOCKS lists no table being updated.")
            }
        }
    }
}

/// Who waits for whom: each waiting transaction, the lock it wants, and the transactions holding that table, with how
/// sure it is that each one blocks it.
struct RedshiftOpsWaitsList: View {
    let waits: [RedshiftOpsLocks.Wait]
    let select: (RedshiftOpsLocks.Transaction) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(waits) { wait in
                    VStack(alignment: .leading, spacing: 2) {
                        Button { select(wait.waiter) } label: {
                            Label(waiting(wait), systemImage: "hourglass").font(.db(12)).foregroundStyle(Theme.textPrimary)
                        }
                        .buttonStyle(.plain)
                        if wait.holders.isEmpty {
                            Text(wait.lock.isTable ? "No other open transaction holds a lock on it." : "Redshift doesn’t say which transaction it waits for.")
                                .font(.db(11)).foregroundStyle(Theme.textTertiary).padding(.leading, 20)
                        }
                        ForEach(wait.holders, id: \.transaction.id) { holder in
                            Button { select(holder.transaction) } label: {
                                HStack(spacing: 6) {
                                    Text(holding(holder)).font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                                    RelationalBadge(text: confidence(holder.confidence), color: holder.confidence == .certain ? Theme.danger
                                        : holder.confidence == .likely ? Theme.warning : Theme.textSecondary)
                                }
                            }
                            .buttonStyle(.plain)
                            .padding(.leading, 20)
                            .help(help(holder.confidence))
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .frame(maxHeight: 150)
        .background(Theme.warning.opacity(0.05))
    }

    private func waiting(_ wait: RedshiftOpsLocks.Wait) -> String {
        let who = "Transaction \(wait.waiter.transactionID)" + (wait.waiter.owner.isEmpty ? "" : " (\(wait.waiter.owner), session \(wait.waiter.processID))")
        let what = wait.lock.isTable ? "\(wait.lock.modeTitle) on \(wait.lock.tableName)" : "another transaction to end"
        return "\(who) waits for \(what)"
    }

    private func holding(_ holder: RedshiftOpsLocks.Holder) -> String {
        let transaction = holder.transaction
        let activity = switch transaction.activity {
        case .idle: ", idle"
        case .running: ", running a statement"
        case .unknown: ""
        }
        return "held by \(transaction.transactionID) (\(transaction.owner), session \(transaction.processID)\(activity)) with "
            + RedshiftOpsLocks.modeTitle(holder.mode)
    }

    private func confidence(_ confidence: RedshiftOpsLocks.Confidence) -> String {
        switch confidence {
        case .certain: "Blocks it"
        case .likely: "Likely blocks it"
        case .possible: "May block it"
        }
    }

    private func help(_ confidence: RedshiftOpsLocks.Confidence) -> String {
        switch confidence {
        case .certain: "An Access Exclusive lock conflicts with every other lock on the table."
        case .likely: "These lock modes conflict in the usual table of lock modes. Redshift doesn’t publish its own."
        case .possible: "These lock modes don’t conflict in the usual table of lock modes, but nothing else holds the table."
        }
    }
}

/// What a transaction's session is doing, in words.
struct RedshiftOpsActivityLabel: View {
    let activity: RedshiftOpsLocks.Activity

    var body: some View {
        switch activity {
        case .running(let text):
            Text(RedshiftOpsText.preview(text, limit: 200)).font(.code(12)).lineLimit(1).help(text)
        case .idle:
            Label("Idle, left open", systemImage: "moon.zzz").foregroundStyle(Theme.warning).lineLimit(1)
                .help("Its session is running nothing: the transaction holds its locks until the session commits, rolls back or ends.")
        case .unknown:
            Text("Not shown to you").foregroundStyle(Theme.textTertiary).lineLimit(1)
                .help("Redshift shows another user’s statements only to a superuser, so whether this session is running something isn’t known.")
        }
    }
}

/// The selected transaction's locks.
struct RedshiftOpsTransactionDetail: View {
    let transaction: RedshiftOpsLocks.Transaction

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Transaction \(transaction.transactionID) in session \(transaction.processID), \(transaction.owner) in \(transaction.database), "
                + "open since \(RedshiftOpsText.time(transaction.startTime))")
                .font(.db(11)).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
            ForEach(Array(transaction.locks.enumerated()), id: \.offset) { _, lock in
                HStack(spacing: 6) {
                    Image(systemName: lock.isGranted ? "lock.fill" : "hourglass").foregroundStyle(lock.isGranted ? Theme.textSecondary : Theme.warning)
                    Text(lock.isTable ? lock.tableName : "Its own transaction ID").font(.db(12))
                    Text(lock.modeTitle).font(.db(11)).foregroundStyle(Theme.textSecondary)
                    if !lock.isGranted { RelationalBadge(text: "Waiting", color: Theme.warning) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.surface)
    }
}
