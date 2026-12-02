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
    private(set) var loaded: Set<Pane> = []
    private(set) var problem: String?
    private(set) var isRefreshing = false
    var notice: (text: String, isError: Bool)?
    var onlyWaiting = false
    var search = ""
    var selectedWait: MySQLLockWait.ID?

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

    /// Reads what the pane in front shows.
    func tick() async {
        guard let session else {
            problem = mySQLServerNotConnected
            return
        }
        while isRefreshing { try? await Task.sleep(for: .milliseconds(20)) }
        isRefreshing = true
        let pane = pane
        defer {
            isRefreshing = false
            loaded.insert(pane)
            polling.noteRefreshed()
        }
        do {
            switch pane {
            case .waits: waits = try await MySQLInnoDB.lockWaits(session: session)
            case .dataLocks: dataLocks = try await MySQLInnoDB.locks(session: session)
            case .metadataLocks: metadataLocks = try await MySQLInnoDB.metadataLocks(session: session)
            case .transactions: transactions = try await MySQLInnoDB.transactions(session: session)
            }
            problem = nil
        } catch {
            if error is CancellationError { return }
            if connection.noteFailure(error) { return }
            problem = MySQLServerText.message(error)
        }
    }

    var shownDataLocks: [MySQLDataLock] {
        dataLocks.filter { lock in
            (!onlyWaiting || !lock.isGranted) && MySQLServerText.matches(search, lock.database, lock.table, lock.index, lock.lockMode, lock.lockType,
                                                                           lock.processID.map(String.init))
        }
    }

    var shownMetadataLocks: [MySQLMetadataLock] {
        metadataLocks.filter { lock in
            (!onlyWaiting || !lock.isGranted) && MySQLServerText.matches(search, lock.objectType, lock.database, lock.name, lock.lockType,
                                                                           lock.processID.map(String.init))
        }
    }

    var shownTransactions: [MySQLTransactionInfo] {
        transactions.filter { transaction in
            (!onlyWaiting || transaction.state == "LOCK WAIT") && MySQLServerText.matches(search, transaction.id, transaction.state, transaction.query,
                                                                                          transaction.processID.map(String.init))
        }
    }

    /// The lock wait selected, while it's still listed.
    var selected: MySQLLockWait? { waits.first { $0.id == selectedWait } }

    /// Why the selected wait's blocking connection can't be stopped from here; nil when it can.
    var killRefusal: String? {
        guard let wait = selected else { return "Select a lock wait to stop the connection blocking it." }
        guard wait.blockingProcessID != nil else { return "InnoDB didn’t say which connection holds the lock." }
        if isReadOnly { return "The connection is read-only: PuggleDB changes nothing on it." }
        return nil
    }

    /// Kill Connection… on the selected wait's blocking connection, as the process list has it now (so PuggleDB's own
    /// connections and the server's threads are refused as in Processes).
    func killBlocker() {
        guard let wait = selected, let id = wait.blockingProcessID, let session else { return }
        Task {
            do {
                guard let process = try await MySQLServerActivity.processes(session: session).first(where: { $0.id == id }) else {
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

    /// Opens Processes on a connection.
    func showProcess(_ id: UInt64?) {
        guard let id, let processes = windowController?.openProcesses(on: connection) else { return }
        processes.selection = [id]
    }
}

// MARK: The view

/// The Locks tab: its four lists, chosen in the header.
struct MySQLLocksView: View {
    @Bindable var model: MySQLLocksModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: MySQLServerConnectionDisplay(model.connection), tool: "Locks") {
                Picker("Show", selection: $model.pane) {
                    ForEach(MySQLLocksModel.Pane.allCases) { pane in Text(pane.rawValue).tag(pane) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .accessibilityLabel("Locks pane")
            }
            Divider()
            RelationalToolFilterBar {
                if model.pane != .waits {
                    Toggle(model.pane == .transactions ? "Only waiting" : "Only waited for", isOn: $model.onlyWaiting)
                        .help("Show only what’s waiting for a lock")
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
                NoticeBar(text: problem) { model.refresh() }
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

    private var summary: String {
        switch model.pane {
        case .waits: MySQLServerText.plural(model.waits.count, "lock wait")
        case .dataLocks: "\(model.shownDataLocks.count.formatted()) of \(MySQLServerText.plural(model.dataLocks.count, "data lock"))"
        case .metadataLocks: "\(model.shownMetadataLocks.count.formatted()) of \(MySQLServerText.plural(model.metadataLocks.count, "metadata lock"))"
        case .transactions: "\(model.shownTransactions.count.formatted()) of \(MySQLServerText.plural(model.transactions.count, "open transaction"))"
        }
    }

    private func overlay(isEmpty: Bool, title: String, message: String) -> some View {
        MySQLServerLoadOverlay(isLoading: !model.loaded.contains(model.pane), isEmpty: isEmpty, problem: model.problem, emptySymbol: "lock.open",
                               emptyTitle: title, emptyMessage: message)
    }

    private var waitsTable: some View {
        Table(model.waits, selection: $model.selectedWait) {
            TableColumn("Waiting") { wait in
                Text(wait.waitingProcessID.map { "Connection \($0)" } ?? wait.waitingTransactionID).font(.db(12)).foregroundStyle(Theme.warning)
            }
            .width(min: 80, ideal: 110)
            TableColumn("Waiting Statement") { wait in
                Text(MySQLServerText.oneLine(wait.waitingQuery)).font(.code(11)).lineLimit(1).help(wait.waitingQuery ?? "")
            }
            .width(min: 120, ideal: 240)
            TableColumn("Blocked By") { wait in
                Text(wait.blockingProcessID.map { "Connection \($0)" } ?? wait.blockingTransactionID).font(.db(12)).foregroundStyle(Theme.danger)
            }
            .width(min: 80, ideal: 110)
            TableColumn("Blocking Statement") { wait in
                Text(MySQLServerText.oneLine(wait.blockingQuery ?? "Not running a statement")).font(.code(11)).lineLimit(1)
                    .foregroundStyle(wait.blockingQuery == nil ? Theme.textTertiary : Theme.textPrimary).help(wait.blockingQuery ?? "")
            }
            .width(min: 120, ideal: 220)
            TableColumn("Table") { wait in
                Text([wait.database, wait.table].compactMap { $0 }.joined(separator: ".")).lineLimit(1)
            }
            .width(min: 60, ideal: 120)
            TableColumn("Index") { wait in Text(wait.index ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 50, ideal: 80)
            TableColumn("Modes") { wait in
                Text([wait.waitingLockMode, wait.blockingLockMode].compactMap { $0 }.joined(separator: " vs ")).font(.code(11))
                    .foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            .width(min: 60, ideal: 110)
            TableColumn("Waiting For") { wait in
                Text(MySQLServerText.elapsed(since: wait.waitStarted)).monospacedDigit().foregroundStyle(Theme.textSecondary)
            }
            .width(min: 50, ideal: 70)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: MySQLLockWait.ID.self) { ids in
            if let wait = model.waits.first(where: { ids.contains($0.id) }) {
                Button("Show Waiting Connection in Processes") { model.showProcess(wait.waitingProcessID) }
                    .disabled(wait.waitingProcessID == nil)
                Button("Show Blocking Connection in Processes") { model.showProcess(wait.blockingProcessID) }
                    .disabled(wait.blockingProcessID == nil)
                Divider()
                Button("Kill Blocking Connection…") { model.selectedWait = wait.id; model.killBlocker() }
                    .disabled(wait.blockingProcessID == nil || model.isReadOnly)
            }
        }
        .overlay { overlay(isEmpty: model.waits.isEmpty, title: "Nothing Waits", message: "No transaction is waiting for another’s lock.") }
    }

    private var dataLocksTable: some View {
        Table(model.shownDataLocks) {
            TableColumn("") { lock in
                Image(systemName: lock.isGranted ? "lock.fill" : "hourglass").foregroundStyle(lock.isGranted ? Theme.textSecondary : Theme.warning)
                    .help(lock.isGranted ? "Held" : "Waited for").accessibilityLabel(lock.isGranted ? "Held" : "Waited for")
            }
            .width(22)
            TableColumn("Connection") { lock in Text(lock.processID.map(String.init) ?? "").font(.code(11)) }
                .width(min: 50, ideal: 80)
            TableColumn("Transaction") { lock in Text(lock.transactionID).font(.code(11)).foregroundStyle(Theme.textSecondary) }
                .width(min: 60, ideal: 110)
            TableColumn("Table") { lock in Text([lock.database, lock.table].compactMap { $0 }.joined(separator: ".")).lineLimit(1) }
                .width(min: 80, ideal: 150)
            TableColumn("Index") { lock in Text(lock.index ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 50, ideal: 90)
            TableColumn("Type") { lock in Text(lock.lockType).foregroundStyle(Theme.textSecondary) }
                .width(min: 40, ideal: 60)
            TableColumn("Mode") { lock in Text(lock.lockMode).font(.code(11)) }
                .width(min: 60, ideal: 120)
            TableColumn("Row") { lock in Text(lock.lockData ?? "").font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 60, ideal: 140)
        }
        .font(.db(12))
        .overlay { overlay(isEmpty: model.shownDataLocks.isEmpty, title: "No Data Locks", message: "InnoDB holds no locks that match.") }
    }

    private var metadataLocksTable: some View {
        Table(model.shownMetadataLocks) {
            TableColumn("") { lock in
                Image(systemName: lock.isGranted ? "lock.fill" : "hourglass").foregroundStyle(lock.isGranted ? Theme.textSecondary : Theme.warning)
                    .help(lock.isGranted ? "Held" : "Waited for").accessibilityLabel(lock.isGranted ? "Held" : "Waited for")
            }
            .width(22)
            TableColumn("Connection") { lock in Text(lock.processID.map(String.init) ?? "").font(.code(11)) }
                .width(min: 50, ideal: 80)
            TableColumn("Object") { lock in
                Text([lock.database, lock.name].compactMap { $0 }.joined(separator: ".")).lineLimit(1)
            }
            .width(min: 80, ideal: 170)
            TableColumn("Kind") { lock in Text(lock.objectType).foregroundStyle(Theme.textSecondary) }
                .width(min: 50, ideal: 90)
            TableColumn("Lock") { lock in Text(lock.lockType).font(.code(11)) }
                .width(min: 60, ideal: 130)
            TableColumn("Held For") { lock in Text(lock.duration).foregroundStyle(Theme.textSecondary) }
                .width(min: 50, ideal: 100)
        }
        .font(.db(12))
        .overlay { overlay(isEmpty: model.shownMetadataLocks.isEmpty, title: "No Metadata Locks", message: "No metadata lock matches.") }
    }

    private var transactionsTable: some View {
        Table(model.shownTransactions) {
            TableColumn("Transaction") { transaction in Text(transaction.id).font(.code(11)) }
                .width(min: 60, ideal: 110)
            TableColumn("Connection") { transaction in Text(transaction.processID.map(String.init) ?? "").font(.code(11)) }
                .width(min: 50, ideal: 80)
            TableColumn("State") { transaction in
                Text(transaction.state).foregroundStyle(transaction.state == "LOCK WAIT" ? Theme.warning : Theme.textPrimary)
            }
            .width(min: 60, ideal: 90)
            TableColumn("Running For") { transaction in
                Text(MySQLServerText.elapsed(since: transaction.started)).monospacedDigit().foregroundStyle(Theme.textSecondary)
                    .help(MySQLServerText.full(transaction.started))
            }
            .width(min: 60, ideal: 80)
            TableColumn("Rows Locked") { transaction in Text(transaction.rowsLocked.map { $0.formatted() } ?? "").monospacedDigit() }
                .width(min: 50, ideal: 80)
            TableColumn("Rows Changed") { transaction in Text(transaction.rowsModified.map { $0.formatted() } ?? "").monospacedDigit() }
                .width(min: 50, ideal: 80)
            TableColumn("Isolation") { transaction in Text(transaction.isolationLevel ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 60, ideal: 110)
            TableColumn("Statement") { transaction in
                Text(MySQLServerText.oneLine(transaction.query)).font(.code(11)).lineLimit(1).help(transaction.query ?? "")
            }
            .width(min: 120, ideal: 260)
        }
        .font(.db(12))
        .overlay { overlay(isEmpty: model.shownTransactions.isEmpty, title: "No Open Transactions", message: "No InnoDB transaction is open.") }
    }
}
