import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Locks tab of a MySQL connection: who waits on whom (InnoDB's lock waits, both sides' connections and
/// statements), the data locks InnoDB holds and waits for, the metadata locks on tables and other objects, and the
/// open transactions, on a visible interval. A lock wait's blocking connection can be stopped (Kill Connection…,
/// shown as its statement first). The lock tables need the Performance Schema; open transactions lag InnoDB by up to
/// a tenth of a second.
@Observable
final class MySQLLocksModel: MySQLServerTool {
    enum Pane: String, CaseIterable, Identifiable {
        case waits = "Lock Waits"
        case dataLocks = "Data Locks"
        case metadataLocks = "Metadata Locks"
        case transactions = "Transactions"
        var id: Self { self }
    }

    static let identity = MySQLToolKind.locks.identity()

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow? { didSet { polling.window = hostWindow } }
    let polling = MySQLServerPolling(interval: 5)
    var pane: Pane = .waits { didSet { if pane != oldValue { refresh() } } }
    private(set) var waits: [MySQLLockWait] = []
    private(set) var dataLocks: [MySQLDataLock] = []
    private(set) var metadataLocks: [MySQLMetadataLock] = []
    private(set) var transactions: [MySQLTransactionInfo] = []
    /// The panes read so far.
    private(set) var loaded: Set<Pane> = []
    let reading = MySQLServerReading()
    /// The session the panes were read with.
    @ObservationIgnored private weak var listSession: (any MySQLSession)?
    var notice: (text: String, isError: Bool)?
    var onlyWaiting = false
    var search = ""
    var selectedWait: MySQLLockWait.ID?
    /// Each pane's columns its list is sorted by, from clicks on their headers; empty for the server's order.
    var waitsSortOrder: [KeyPathComparator<MySQLLockWait>] = []
    var dataLocksSortOrder: [KeyPathComparator<MySQLDataLock>] = []
    var metadataLocksSortOrder: [KeyPathComparator<MySQLMetadataLock>] = []
    var transactionsSortOrder: [KeyPathComparator<MySQLTransactionInfo>] = []

    init(connection: RelationalOpenConnection, pane: Pane = .waits) {
        self.connection = connection
        self.pane = pane
    }

    var tabTitle: String { MySQLToolKind.locks.title }
    var tabSymbol: String { MySQLToolKind.locks.symbol }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(MySQLLocksView(model: self)) }

    func start() {
        polling.start { [weak self] in await self?.tick() }
    }

    /// The tab is hidden (another tab in front): the server isn't asked again until it shows.
    func disappeared() {
        polling.suspend()
    }

    func close() {
        polling.stop()
    }

    func refresh() {
        Task { await tick() }
    }

    var problem: String? { reading.problem }
    var isRefreshing: Bool { reading.isReading }

    /// What a pane shows, as read.
    private enum Contents {
        case waits([MySQLLockWait])
        case dataLocks([MySQLDataLock])
        case metadataLocks([MySQLMetadataLock])
        case transactions([MySQLTransactionInfo])
    }

    /// Reads what the pane in front shows.
    func tick() async {
        let pane = pane
        let read = await reading.read(on: connection) { session -> Contents in
            switch pane {
            case .waits: .waits(try await MySQLInnoDB.lockWaits(session: session))
            case .dataLocks: .dataLocks(try await MySQLInnoDB.locks(session: session))
            case .metadataLocks: .metadataLocks(try await MySQLInnoDB.metadataLocks(session: session))
            case .transactions: .transactions(try await MySQLInnoDB.transactions(session: session))
            }
        }
        guard let read else { return }
        polling.noteRefreshed()
        // What the other panes read with a session before this one (a reconnect, perhaps to another instance) goes.
        if let session, session !== listSession {
            (waits, dataLocks, metadataLocks, transactions) = ([], [], [], [])
            loaded = []
            listSession = session
        }
        switch read {
        case .waits(let waits): self.waits = waits
        case .dataLocks(let locks): dataLocks = locks
        case .metadataLocks(let locks): metadataLocks = locks
        case .transactions(let transactions): self.transactions = transactions
        }
        loaded.insert(pane)
    }

    /// The lock waits, sorted as the headers say.
    var shownWaits: [MySQLLockWait] {
        waitsSortOrder.isEmpty ? waits : waits.sorted(using: waitsSortOrder)
    }

    var shownDataLocks: [MySQLDataLock] {
        let shown = dataLocks.filter { lock in
            (!onlyWaiting || !lock.isGranted) && MySQLServerText.matches(search, lock.database, lock.table, lock.index, lock.lockMode, lock.lockType,
                                                                           lock.processID.map(String.init))
        }
        return dataLocksSortOrder.isEmpty ? shown : shown.sorted(using: dataLocksSortOrder)
    }

    var shownMetadataLocks: [MySQLMetadataLock] {
        let shown = metadataLocks.filter { lock in
            (!onlyWaiting || !lock.isGranted) && MySQLServerText.matches(search, lock.objectType, lock.database, lock.name, lock.lockType,
                                                                           lock.processID.map(String.init))
        }
        return metadataLocksSortOrder.isEmpty ? shown : shown.sorted(using: metadataLocksSortOrder)
    }

    var shownTransactions: [MySQLTransactionInfo] {
        let shown = transactions.filter { transaction in
            (!onlyWaiting || transaction.state == "LOCK WAIT") && MySQLServerText.matches(search, transaction.id, transaction.state, transaction.query,
                                                                                          transaction.processID.map(String.init))
        }
        return transactionsSortOrder.isEmpty ? shown : shown.sorted(using: transactionsSortOrder)
    }

    /// The lock wait selected, while it's still listed.
    var selected: MySQLLockWait? { waits.first { $0.id == selectedWait } }

    /// Why the selected wait's blocking connection can't be stopped from here; nil when it can.
    var killRefusal: String? {
        guard let wait = selected else { return "Select a lock wait to stop the connection blocking it." }
        return killRefusal(for: wait)
    }

    /// Why a listed wait's blocking connection can't be stopped from here; nil when it can.
    func killRefusal(for wait: MySQLLockWait) -> String? {
        guard wait.blockingProcessID != nil else { return "InnoDB didn’t say which connection holds the lock." }
        if isReadOnly { return "The connection is read-only: PuggleDB changes nothing on it." }
        return reading.isFromBefore(connection) ? MySQLProcessKill.listFromBefore : nil
    }

    /// Kill Connection… on the selected wait's blocking connection, as the server that listed the wait lists it now (so
    /// PuggleDB's own connections and the server's threads are refused as in Processes, and it's stopped only on that
    /// server, as Processes' kills are).
    func killBlocker() {
        guard let wait = selected, killRefusal(for: wait) == nil, let id = wait.blockingProcessID, let session else { return }
        Task {
            do {
                guard let process = try await MySQLServerActivity.blockingProcess(of: wait, session: session) else {
                    notice = ("Connection \(id) has already ended.", false)
                    refresh()
                    return
                }
                MySQLProcessKill.review(process, query: false, connection: connection, over: hostWindow) { text in
                    self.notice = (text, false)
                    self.refresh()
                }
            } catch {
                if error is CancellationError { return }
                notice = (MySQLServerText.message(error), true)
            }
        }
    }

    /// Opens Processes on a connection a wait names, selected there only if Processes lists it from `server`, the server
    /// that listed the wait (a name may lead to several, each numbering its connections its own way); otherwise Processes
    /// says so.
    func showProcess(_ id: UInt64?, listedBy server: String?) {
        guard let id, let processes = windowController?.openProcesses(on: connection) else { return }
        processes.show(id, listedBy: server)
    }
}

// MARK: The view

/// The Locks tab: its four lists, chosen in the header.
struct MySQLLocksView: View {
    @Bindable var model: MySQLLocksModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: MySQLServerConnectionDisplay(model.connection), tool: "Locks") {
                MySQLServerPanePicker(label: "Locks pane", selection: $model.pane)
            }
            Divider()
            RelationalToolFilterBar {
                if model.pane != .waits {
                    Toggle("Only waiting", isOn: $model.onlyWaiting)
                        .help(model.pane == .transactions ? "Show only transactions that wait for a lock" : "Show only locks a connection waits for")
                    RelationalSearchField(text: $model.search, placeholder: "Search", width: 180)
                }
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Refresh now") { model.refresh() }
                if model.pane == .waits {
                    BarDivider()
                    BarButton(title: "Kill Blocking Connection…", symbol: "xmark.octagon", help: model.killRefusal ?? "Close the connection holding the lock",
                              isDisabled: model.killRefusal != nil) { model.killBlocker() }
                }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if let problem = model.problem {
                MySQLServerRetryBar(text: problem) { model.refresh() }
                Divider()
            }
            if model.pane == .dataLocks, model.connection.isMariaDB {
                // MariaDB lists InnoDB's locks only while they're in a wait (INNODB_LOCKS).
                MySQLServerReadOnlyBar(text: Self.mariaDBDataLocksNote, symbol: "info.circle")
                Divider()
            }
            Group {
                switch model.pane {
                case .waits: waitsTable
                case .dataLocks: dataLocksTable
                case .metadataLocks: metadataLocksTable
                case .transactions: transactionsTable
                }
            }
            .frame(maxHeight: .infinity)
            Divider()
            RelationalStatusBar {
                if model.isRefreshing { ProgressView().controlSize(.small) }
                Text(summary)
                Spacer()
                MySQLServerPollingControls(polling: model.polling)
            }
        }
        .background(Theme.surface)
        .onAppear { model.start() }
        .onDisappear { model.disappeared() }
    }

    /// What MariaDB's Data Locks list: only the locks in a wait.
    static let mariaDBDataLocksNote = "MariaDB lists InnoDB’s row and table locks only while a connection waits for one: the lock it waits for and those in its way."

    private var summary: String {
        switch model.pane {
        case .waits: MySQLServerText.plural(model.waits.count, "lock wait")
        case .dataLocks: "\(model.shownDataLocks.count.formatted()) of \(MySQLServerText.plural(model.dataLocks.count, "data lock"))"
        case .metadataLocks: "\(model.shownMetadataLocks.count.formatted()) of \(MySQLServerText.plural(model.metadataLocks.count, "metadata lock"))"
        case .transactions: "\(model.shownTransactions.count.formatted()) of \(MySQLServerText.plural(model.transactions.count, "open transaction"))"
        }
    }

    private func overlay(isEmpty: Bool, title: String, message: String) -> some View {
        MySQLServerLoadOverlay(isLoading: !model.loaded.contains(model.pane) && model.problem == nil, isEmpty: isEmpty, problem: model.problem, emptySymbol: "lock.open",
                               emptyTitle: title, emptyMessage: message)
    }

    private var waitsTable: some View {
        Table(model.shownWaits, selection: $model.selectedWait, sortOrder: $model.waitsSortOrder) {
            TableColumn("Waiting", value: \.waitingConnection) { wait in
                Text(wait.waitingProcessID.map { "Connection \($0)" } ?? wait.waitingTransactionID).font(.db(12)).foregroundStyle(Theme.warning)
            }
            .width(min: 56, ideal: 66, max: 115)
            TableColumn("Waiting Statement", value: \.waitingStatement) { wait in
                Text(MySQLServerText.oneLine(wait.waitingQuery)).font(.code(11)).lineLimit(1).help(wait.waitingQuery ?? "")
            }
            .width(min: 56, ideal: 62)
            TableColumn("Blocked By", value: \.blockingConnection) { wait in
                Text(wait.blockingProcessID.map { "Connection \($0)" } ?? wait.blockingTransactionID).font(.db(12)).foregroundStyle(Theme.danger)
            }
            .width(min: 56, ideal: 66, max: 115)
            TableColumn("Blocking Statement", value: \.blockingStatement) { wait in
                Text(MySQLServerText.oneLine(wait.blockingQuery ?? "Not running a statement")).font(.code(11)).lineLimit(1)
                    .foregroundStyle(wait.blockingQuery == nil ? Theme.textTertiary : Theme.textPrimary).help(wait.blockingQuery ?? "")
            }
            .width(min: 56, ideal: 62)
            TableColumn("Table", value: \.tableText) { wait in
                Text([wait.database, wait.table].compactMap { $0 }.joined(separator: ".")).lineLimit(1)
            }
            .width(min: 46, ideal: 54, max: 170)
            TableColumn("Index", value: \.indexText) { wait in Text(wait.index ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 38, ideal: 44, max: 130)
            TableColumn("Modes", value: \.modesText) { wait in
                Text([wait.waitingLockMode, wait.blockingLockMode].compactMap { $0 }.joined(separator: " vs ")).font(.code(11))
                    .foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            .width(min: 40, ideal: 46, max: 130)
            TableColumn("Waited", value: \.waitedSeconds) { wait in
                Text(MySQLServerText.elapsed(since: wait.waitStarted)).monospacedDigit().foregroundStyle(Theme.textSecondary)
            }
            .width(min: 38, ideal: 44, max: 90)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: MySQLLockWait.ID.self) { ids in
            if let wait = model.waits.first(where: { ids.contains($0.id) }) {
                Button("Show Waiting Connection in Processes") { model.showProcess(wait.waitingProcessID, listedBy: wait.server) }
                    .disabled(wait.waitingProcessID == nil)
                Button("Show Blocking Connection in Processes") { model.showProcess(wait.blockingProcessID, listedBy: wait.server) }
                    .disabled(wait.blockingProcessID == nil)
                Divider()
                Button("Kill Blocking Connection…") { model.selectedWait = wait.id; model.killBlocker() }
                    .disabled(model.killRefusal(for: wait) != nil)
            }
        }
        .overlay { overlay(isEmpty: model.waits.isEmpty, title: "Nothing Waits", message: "No transaction is waiting for another’s lock.") }
    }

    private var dataLocksTable: some View {
        Table(model.shownDataLocks, sortOrder: $model.dataLocksSortOrder) {
            TableColumn("Held", value: \.heldFirst) { lock in
                Image(systemName: lock.isGranted ? "lock.fill" : "hourglass").foregroundStyle(lock.isGranted ? Theme.textSecondary : Theme.warning)
                    .help(lock.isGranted ? "Held" : "Waited for").accessibilityLabel(lock.isGranted ? "Held" : "Waited for")
            }
            .width(38)
            TableColumn("Connection", value: \.connectionNumber) { lock in Text(lock.processID.map(String.init) ?? "").font(.code(11)) }
                .width(min: 44, ideal: 52, max: 85)
            TableColumn("Transaction", value: \.transactionNumber) { lock in Text(lock.transactionID).font(.code(11)).foregroundStyle(Theme.textSecondary) }
                .width(min: 50, ideal: 60, max: 130)
            TableColumn("Table", value: \.tableText) { lock in Text([lock.database, lock.table].compactMap { $0 }.joined(separator: ".")).lineLimit(1) }
                .width(min: 60, ideal: 76)
            TableColumn("Index", value: \.indexText) { lock in Text(lock.index ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 40, ideal: 50, max: 150)
            TableColumn("Type", value: \.lockType) { lock in Text(lock.lockType).foregroundStyle(Theme.textSecondary) }
                .width(min: 40, ideal: 44, max: 75)
            TableColumn("Mode", value: \.lockMode) { lock in Text(lock.lockMode).font(.code(11)) }
                .width(min: 50, ideal: 64, max: 160)
            TableColumn("Row", value: \.rowText) { lock in Text(lock.lockData ?? "").font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 44, ideal: 56)
        }
        .font(.db(12))
        .overlay {
            overlay(isEmpty: model.shownDataLocks.isEmpty, title: "No Data Locks",
                    message: model.connection.isMariaDB ? "No connection waits for a lock that matches." : "InnoDB holds no locks that match.")
        }
    }

    private var metadataLocksTable: some View {
        Table(model.shownMetadataLocks, sortOrder: $model.metadataLocksSortOrder) {
            TableColumn("Held", value: \.heldFirst) { lock in
                Image(systemName: lock.isGranted ? "lock.fill" : "hourglass").foregroundStyle(lock.isGranted ? Theme.textSecondary : Theme.warning)
                    .help(lock.isGranted ? "Held" : "Waited for").accessibilityLabel(lock.isGranted ? "Held" : "Waited for")
            }
            .width(38)
            TableColumn("Connection", value: \.connectionNumber) { lock in Text(lock.processID.map(String.init) ?? "").font(.code(11)) }
                .width(min: 50, ideal: 60, max: 85)
            TableColumn("Object", value: \.objectText) { lock in
                Text([lock.database, lock.name].compactMap { $0 }.joined(separator: ".")).lineLimit(1)
            }
            .width(min: 80, ideal: 120)
            TableColumn("Kind", value: \.objectType) { lock in Text(lock.objectType).foregroundStyle(Theme.textSecondary) }
                .width(min: 50, ideal: 66, max: 120)
            TableColumn("Lock", value: \.lockType) { lock in Text(lock.lockType).font(.code(11)) }
                .width(min: 60, ideal: 90, max: 190)
            TableColumn("Held For", value: \.duration) { lock in Text(lock.duration).foregroundStyle(Theme.textSecondary) }
                .width(min: 50, ideal: 74, max: 130)
        }
        .font(.db(12))
        .overlay { overlay(isEmpty: model.shownMetadataLocks.isEmpty, title: "No Metadata Locks", message: "No metadata lock matches.") }
    }

    private var transactionsTable: some View {
        Table(model.shownTransactions, sortOrder: $model.transactionsSortOrder) {
            TableColumn("Transaction", value: \.transactionNumber) { transaction in Text(transaction.id).font(.code(11)) }
                .width(min: 48, ideal: 56, max: 130)
            TableColumn("Connection", value: \.connectionNumber) { transaction in Text(transaction.processID.map(String.init) ?? "").font(.code(11)) }
                .width(min: 44, ideal: 52, max: 85)
            TableColumn("State", value: \.state) { transaction in
                Text(transaction.state).foregroundStyle(transaction.state == "LOCK WAIT" ? Theme.warning : Theme.textPrimary)
            }
            .width(min: 48, ideal: 56, max: 110)
            TableColumn("Running For", value: \.runningSeconds) { transaction in
                Text(MySQLServerText.elapsed(since: transaction.started)).monospacedDigit().foregroundStyle(Theme.textSecondary)
                    .help(MySQLServerText.full(transaction.started))
            }
            .width(min: 48, ideal: 56, max: 100)
            TableColumn("Rows Locked", value: \.lockedRows) { transaction in Text(transaction.rowsLocked.map { $0.formatted() } ?? "").monospacedDigit() }
                .width(min: 44, ideal: 54, max: 100)
            TableColumn("Rows Changed", value: \.changedRows) { transaction in Text(transaction.rowsModified.map { $0.formatted() } ?? "").monospacedDigit() }
                .width(min: 44, ideal: 56, max: 105)
            TableColumn("Isolation", value: \.isolationText) { transaction in Text(transaction.isolationLevel ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 46, ideal: 54, max: 140)
            TableColumn("Statement", value: \.statementText) { transaction in
                Text(MySQLServerText.oneLine(transaction.query)).font(.code(11)).lineLimit(1).help(transaction.query ?? "")
            }
            .width(min: 56, ideal: 60)
        }
        .font(.db(12))
        .overlay { overlay(isEmpty: model.shownTransactions.isEmpty, title: "No Open Transactions", message: "No InnoDB transaction is open.") }
    }
}

/// What the Locks panes' columns sort by where a value may be missing: numbers by value, times by how long.
extension MySQLLockWait {
    var waitingConnection: UInt64 { waitingProcessID ?? 0 }
    var waitingStatement: String { waitingQuery ?? "" }
    var blockingConnection: UInt64 { blockingProcessID ?? 0 }
    var blockingStatement: String { blockingQuery ?? "" }
    var tableText: String { [database, table].compactMap { $0 }.joined(separator: ".") }
    var indexText: String { index ?? "" }
    var modesText: String { [waitingLockMode, blockingLockMode].compactMap { $0 }.joined(separator: " vs ") }
    var waitedSeconds: TimeInterval { waitStarted.map { -$0.timeIntervalSinceNow } ?? 0 }
}

extension MySQLDataLock {
    var heldFirst: Int { isGranted ? 0 : 1 }
    var connectionNumber: UInt64 { processID ?? 0 }
    var transactionNumber: UInt64 { UInt64(transactionID) ?? 0 }
    var tableText: String { [database, table].compactMap { $0 }.joined(separator: ".") }
    var indexText: String { index ?? "" }
    var rowText: String { lockData ?? "" }
}

extension MySQLMetadataLock {
    var heldFirst: Int { isGranted ? 0 : 1 }
    var connectionNumber: UInt64 { processID ?? 0 }
    var objectText: String { [database, name].compactMap { $0 }.joined(separator: ".") }
}

extension MySQLTransactionInfo {
    var transactionNumber: UInt64 { UInt64(id) ?? 0 }
    var connectionNumber: UInt64 { processID ?? 0 }
    var runningSeconds: TimeInterval { started.map { -$0.timeIntervalSinceNow } ?? 0 }
    var lockedRows: Int { rowsLocked ?? 0 }
    var changedRows: Int { rowsModified ?? 0 }
    var isolationText: String { isolationLevel ?? "" }
    var statementText: String { query ?? "" }
}
