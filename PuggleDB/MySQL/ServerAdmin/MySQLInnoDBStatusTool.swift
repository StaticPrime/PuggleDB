import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The InnoDB Status tab of a MySQL connection: `SHOW ENGINE INNODB STATUS`, read when asked, as an overview of its
/// numbers (history list length, buffer pool, queries inside InnoDB, read views, the log, rows per second), each of its
/// sections as InnoDB wrote it, and the latest deadlock laid out: each transaction, what it held, what it waited for,
/// and which one InnoDB rolled back.
@Observable
final class MySQLInnoDBStatusModel: MySQLServerTool {
    /// What the tab shows: the overview, the latest deadlock, or one of InnoDB's sections by its title.
    enum Page: Hashable {
        case overview
        case deadlock
        case section(String)
    }

    static let identity = MySQLToolKind.innoDBStatus.identity()

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    private(set) var status: MySQLInnoDBStatus?
    private(set) var readAt: Date?
    private(set) var isLoading = false
    private(set) var problem: String?
    var page: Page = .overview

    init(connection: RelationalOpenConnection) {
        self.connection = connection
    }

    var tabTitle: String { MySQLToolKind.innoDBStatus.title }
    var tabSymbol: String { MySQLToolKind.innoDBStatus.symbol }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(MySQLInnoDBStatusView(model: self)) }

    func close() {}

    func refresh() {
        Task { await load() }
    }

    /// Reads InnoDB's report again.
    func load() async {
        guard let session else {
            problem = mySQLServerNotConnected
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            status = try await MySQLInnoDB.status(session: session)
            readAt = Date()
            problem = nil
            if case .section(let title) = page, status?.section(title) == nil { page = .overview }
            if page == .deadlock, status?.latestDeadlock == nil { page = .overview }
        } catch {
            if error is CancellationError { return }
            if connection.noteFailure(error) { return }
            problem = MySQLServerText.message(error)
        }
    }
}

// MARK: The view

/// The InnoDB Status tab: the pages on the left, the chosen one on the right.
struct MySQLInnoDBStatusView: View {
    @Bindable var model: MySQLInnoDBStatusModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: MySQLServerConnectionDisplay(model.connection), tool: "InnoDB Status") {
                if let text = model.status?.text {
                    BarButton(title: "Copy Report", symbol: "doc.on.doc", help: "Copy InnoDB’s whole report") { MySQLServerText.copy(text) }
                }
                BarButton(symbol: "arrow.clockwise", help: "Read InnoDB’s report again") { model.refresh() }
            }
            Divider()
            if let problem = model.problem, model.status != nil {
                NoticeBar(text: problem) { model.refresh() }
                Divider()
            }
            if let status = model.status {
                HSplitView {
                    List(selection: Binding(get: { model.page }, set: { if let page = $0 { model.page = page } })) {
                        Label("Overview", systemImage: "gauge.with.dots.needle.50percent").tag(MySQLInnoDBStatusModel.Page.overview)
                        if status.latestDeadlock != nil {
                            Label("Latest Deadlock", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(Theme.danger)
                                .tag(MySQLInnoDBStatusModel.Page.deadlock)
                        }
                        Section("Sections") {
                            ForEach(status.sections) { section in
                                Text(MySQLServerText.titleCase(section.title)).lineLimit(1).tag(MySQLInnoDBStatusModel.Page.section(section.title))
                            }
                        }
                    }
                    .listStyle(.sidebar)
                    .frame(minWidth: 170, idealWidth: 210, maxWidth: 300)
                    Group {
                        switch model.page {
                        case .overview: MySQLInnoDBOverview(status: status, isAurora: model.isAurora)
                        case .deadlock:
                            if let deadlock = status.latestDeadlock { MySQLInnoDBDeadlockView(deadlock: deadlock) }
                        case .section(let title):
                            MySQLServerCodeBox(text: status.section(title)?.body ?? "", accessibilityLabel: title)
                                .padding(12)
                        }
                    }
                    .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.canvas)
                }
            } else {
                MySQLServerLoadOverlay(isLoading: model.isLoading || model.problem == nil, isEmpty: true, problem: model.problem,
                                       emptySymbol: "internaldrive", emptyTitle: "No Report", emptyMessage: "")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.canvas)
            }
            Divider()
            RelationalStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                if let read = model.readAt {
                    Text("Read at \(read.formatted(date: .omitted, time: .standard))")
                }
                if let seconds = model.status?.averagingSeconds {
                    Text("Averages over the last \(MySQLServerText.plural(seconds, "second"))").foregroundStyle(Theme.textTertiary)
                }
                Spacer()
            }
        }
        .background(Theme.surface)
        .task { if model.status == nil { await model.load() } }
    }
}

/// InnoDB's numbers, read out of its report.
private struct MySQLInnoDBOverview: View {
    let status: MySQLInnoDBStatus
    let isAurora: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                MySQLServerSection(title: "Transactions") {
                    MySQLServerFactRow(label: "History list length", value: number(status.historyListLength),
                                       help: "Undo records waiting to be purged; a long list means old read views or long transactions hold purge back")
                    MySQLServerFactRow(label: "Active transactions", value: status.activeTransactions.formatted())
                    MySQLServerFactRow(label: "Read views open", value: number(status.readViewsOpen))
                    MySQLServerFactRow(label: "Queries inside InnoDB", value: number(status.queriesInsideInnoDB))
                    MySQLServerFactRow(label: "Queries in the queue", value: number(status.queriesInQueue))
                }
                MySQLServerSection(title: "Buffer Pool") {
                    MySQLServerFactRow(label: "Pages", value: number(status.bufferPoolPages))
                    MySQLServerFactRow(label: "Free pages", value: number(status.freeBuffers))
                    MySQLServerFactRow(label: "Data pages", value: number(status.databasePages))
                    MySQLServerFactRow(label: "Changed pages", value: number(status.modifiedPages))
                    MySQLServerFactRow(label: "Hit rate", value: status.bufferPoolHitRate.map(MySQLServerText.percent) ?? "")
                }
                MySQLServerSection(title: "Rows", subtitle: "per second") {
                    MySQLServerFactRow(label: "Read", value: rate(status.readsPerSecond))
                    MySQLServerFactRow(label: "Inserted", value: rate(status.insertsPerSecond))
                    MySQLServerFactRow(label: "Updated", value: rate(status.updatesPerSecond))
                    MySQLServerFactRow(label: "Deleted", value: rate(status.deletesPerSecond))
                }
                MySQLServerSection(title: "Log") {
                    if status.logSequenceNumber == nil && isAurora {
                        Text("Amazon Aurora keeps its own distributed log, so InnoDB doesn’t report a log sequence number or checkpoint.")
                            .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                    } else {
                        MySQLServerFactRow(label: "Log sequence number", value: status.logSequenceNumber.map(String.init) ?? "", isCode: true)
                        MySQLServerFactRow(label: "Last checkpoint", value: status.lastCheckpoint.map(String.init) ?? "", isCode: true)
                        if let lsn = status.logSequenceNumber, let checkpoint = status.lastCheckpoint, lsn >= checkpoint {
                            MySQLServerFactRow(label: "Checkpoint age", value: MySQLServerText.bytes(Int64(lsn - checkpoint)))
                        }
                    }
                }
                if let error = status.latestForeignKeyError {
                    MySQLServerSection(title: "Latest Foreign Key Error") {
                        Text(error).font(.code(11.5)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(12)
        }
    }

    private func number(_ value: Int?) -> String { value.map { $0.formatted() } ?? "" }

    private func rate(_ value: Double?) -> String { value.map(MySQLServerText.number) ?? "" }
}

/// The latest deadlock: each transaction with what it held and waited for, the one InnoDB rolled back marked.
private struct MySQLInnoDBDeadlockView: View {
    let deadlock: MySQLInnoDBDeadlock

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Latest Deadlock").font(.db(14, .semibold))
                    if let time = deadlock.timeText { Text(time).font(.db(12)).foregroundStyle(Theme.textSecondary) }
                    Spacer()
                    BarButton(title: "Copy", symbol: "doc.on.doc", help: "Copy InnoDB’s report of the deadlock") { MySQLServerText.copy(deadlock.text) }
                }
                if let victim = deadlock.victim {
                    MySQLServerProblemBox(text: "InnoDB rolled back transaction \(victim.number)\(victim.processID.map { " (connection \($0))" } ?? "") to end the deadlock; its statement failed with error 1213 and can be run again.",
                                          symbol: "arrow.uturn.backward.circle.fill", color: Theme.warning)
                }
                ForEach(deadlock.transactions) { transaction in
                    transactionCard(transaction, isVictim: transaction.number == deadlock.rolledBackTransaction)
                }
            }
            .padding(12)
        }
    }

    private func transactionCard(_ transaction: MySQLDeadlockTransaction, isVictim: Bool) -> some View {
        MySQLServerSection(title: "Transaction \(transaction.number)", subtitle: [transaction.transactionID.map { "ID \($0)" },
                                                                                   transaction.activeSeconds.map { "active \(MySQLServerText.plural($0, "second"))" },
                                                                                   transaction.state].compactMap { $0 }.joined(separator: " · ")) {
            if isVictim { RelationalBadge(text: "Rolled back", color: Theme.danger, symbol: "arrow.uturn.backward") }
            HStack(spacing: 16) {
                if let process = transaction.processID { Text("Connection \(process)").font(.db(12)) }
                if let user = transaction.user { Text("\(user)\(transaction.host.map { "@" + $0 } ?? "")").font(.db(12)).foregroundStyle(Theme.textSecondary) }
                if let locks = transaction.rowLocks { Text("\(MySQLServerText.plural(locks, "row lock"))").font(.db(12)).foregroundStyle(Theme.textSecondary) }
                if let undo = transaction.undoLogEntries { Text("\(MySQLServerText.plural(undo, "undo entry", "undo entries"))").font(.db(12)).foregroundStyle(Theme.textSecondary) }
            }
            if let query = transaction.query {
                Text(query).font(.code(11.5)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
            }
            locks("Holds", transaction.holds, symbol: "lock.fill", color: Theme.textSecondary)
            locks("Waits for", transaction.waitsFor, symbol: "hourglass", color: Theme.warning)
        }
    }

    @ViewBuilder
    private func locks(_ title: String, _ locks: [MySQLDeadlockLock], symbol: String, color: Color) -> some View {
        if !locks.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                ForEach(Array(locks.enumerated()), id: \.offset) { _, lock in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: symbol).font(.system(size: 10)).foregroundStyle(color)
                        Text([lock.table, lock.index.map { "index \($0)" }, lock.mode].compactMap { $0 }.joined(separator: " · "))
                            .font(.db(12)).lineLimit(2).help(lock.description)
                    }
                }
            }
        }
    }
}
