import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Processes tab of a MySQL connection: what each connection is running (`performance_schema.processlist`), on a
/// visible interval, with the selected connection's details under the list (its attributes, the statement it runs in
/// full and the last ten it ran, its transaction and locks), and Kill Query and Kill Connection, each shown as its
/// statement first: `KILL` on MySQL, `mysql.rds_kill_query` and `mysql.rds_kill` on Amazon Aurora. The window's own
/// connections (the ones it reads with and its consoles') are marked, and aren't stopped from here.
///
/// The list's statements are cut at 10,000 characters (`MySQLServerActivity.statementLength`); the details read the
/// selected one in full. An account without PROCESS sees only its own connections: the tab lists them and says what's
/// missing (`limitation`), as the details do for what they couldn't read.
@Observable
final class MySQLProcessesModel: MySQLServerTool {
    static let identity = MySQLToolKind.processes.identity()

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow? { didSet { polling.window = hostWindow } }
    let polling = MySQLServerPolling(interval: 2)
    private(set) var processes: [MySQLProcess] = []
    /// What the account couldn't read of the list, in the Kit's sentence naming the privilege that shows it (an
    /// ordinary account sees only its own connections); nil when it read everything.
    private(set) var limitation: String?
    let reading = MySQLServerReading()
    var notice: (text: String, isError: Bool)?
    var showsSleeping = true
    var showsSystem = false
    var search = ""
    /// The columns the list is sorted by, from clicks on their headers; empty for the server's order.
    var sortOrder: [KeyPathComparator<MySQLProcess>] = []
    var selection: Set<UInt64> = [] { didSet { if selection != oldValue { selectionChanged() } } }
    private(set) var details: MySQLProcessDetails?
    private(set) var detailsProblem: String?
    @ObservationIgnored private var detailsTask: Task<Void, Never>?
    /// A connection another tab asked to show (`show(_:listedBy:)`) and the server that listed it, until the list is read
    /// again.
    private(set) var pendingShow: (id: UInt64, server: String?)?
    /// The sentence `show` last put in the notice bar, taken away once a connection is shown.
    @ObservationIgnored private var showNotice: String?
    /// The server the list shown came from, as last known (`listingServer`): the selection is of a connection there.
    @ObservationIgnored private var selectionServer: String?
    /// The selected connections as they were last listed, by number: a number names the same connection only while its
    /// server runs, and for the same user and host (`MySQLServerActivity.otherConnection`).
    @ObservationIgnored private var selectedAsListed: [UInt64: MySQLProcess] = [:]

    init(connection: RelationalOpenConnection) {
        self.connection = connection
    }

    var tabTitle: String { MySQLToolKind.processes.title }
    var tabSymbol: String { MySQLToolKind.processes.symbol }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(MySQLProcessesView(model: self)) }

    func start() {
        polling.start { [weak self] in await self?.tick() }
    }

    /// The tab is hidden (another tab in front): the server isn't asked again until it shows.
    func disappeared() {
        polling.suspend()
    }

    func close() {
        polling.stop()
        detailsTask?.cancel()
    }

    func refresh() {
        Task { await tick() }
    }

    /// The connections the filters and the search let through, sorted as the headers say.
    var shown: [MySQLProcess] {
        let shown = processes.filter { process in
            (showsSleeping || !process.isSleeping) && (showsSystem || !process.isSystem)
                && MySQLServerText.matches(search, String(process.id), process.user, process.host, process.database, process.command, process.state,
                                           process.statement, process.program)
        }
        return sortOrder.isEmpty ? shown : shown.sorted(using: sortOrder)
    }

    /// The selected connection, while it's still listed.
    var selected: MySQLProcess? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return processes.first { $0.id == id }
    }

    /// How many connections wait for a lock.
    var waitingCount: Int { processes.filter(\.isWaitingForLock).count }

    /// Why the selected connection can't be stopped from here (none selected, PuggleDB's own, one of the server's
    /// threads, one Amazon RDS for MySQL can't stop, a list from before a reconnect, or a read-only connection); nil when
    /// it can.
    var killRefusal: String? {
        guard let process = selected else { return "Select a connection to stop." }
        return killRefusal(for: process)
    }

    /// Why the selected connection's statement can't be stopped from here (as `killRefusal`, or it isn't running one); nil
    /// when it can.
    var killQueryRefusal: String? {
        guard let process = selected else { return "Select a connection to stop." }
        return killQueryRefusal(for: process)
    }

    /// Why a listed connection's statement can't be stopped from here; nil when it can.
    func killQueryRefusal(for process: MySQLProcess) -> String? {
        listRefusal ?? MySQLServerActivity.killQueryRefusal(for: process, server: server)
    }

    /// Why a connection listed can't be stopped from here; nil when it can.
    func killRefusal(for process: MySQLProcess) -> String? {
        listRefusal ?? MySQLServerActivity.killRefusal(for: process, server: server)
    }

    /// Why nothing listed can be stopped from here: the connection is read-only, or the list is from before a reconnect.
    private var listRefusal: String? {
        if isReadOnly { return "The connection is read-only: PuggleDB changes nothing on it." }
        return reading.isFromBefore(connection) ? MySQLProcessKill.listFromBefore : nil
    }

    var hasLoaded: Bool { reading.hasFinished }
    var problem: String? { reading.problem }
    var isRefreshing: Bool { reading.isReading }

    /// One refresh: the list, a connection another tab asked to show, then the selected connection's details.
    func tick() async {
        guard let list = await reading.read(on: connection, { try await MySQLServerActivity.processList(session: $0) }) else { return }
        polling.noteRefreshed()
        processes = list.processes
        limitation = list.limitation
        let selectionBefore = selection
        if pendingShow != nil { showPending() } else { followSelection() }
        selectionServer = listingServer ?? selectionServer
        // A selection that changed loads its details itself.
        if selection == selectionBefore, let process = selected, let session { await loadDetails(of: process, session: session) }
    }

    /// Keeps the selection on the connections it names, as the list just read has them. A name may lead to several
    /// servers, each numbering its connections its own way, and each refresh reads the list on whichever the connection
    /// reached; a restarted server keeps its UUID but numbers its connections from the start again. So the selection is
    /// cleared rather than moved to another connection with the same number, and the notice bar says why, when the list
    /// comes from another server than the one before, or a selected number now names another connection
    /// (`MySQLServerActivity.otherConnection`: the server started again, or another user or host has it). A reconnect to
    /// the same running server keeps it.
    private func followSelection() {
        if let before = selectionServer, let now = listingServer, now != before {
            let text = selection.isEmpty
                ? "The list now comes from another of the servers the address leads to, which numbers its connections its own way."
                : "The list now comes from another of the servers the address leads to, so the selection was cleared: each server numbers its connections its own way."
            selection = []
            notice = (text, false)
            return
        }
        for id in selection.sorted() {
            guard let was = selectedAsListed[id], let now = processes.first(where: { $0.id == id }) else { continue }
            if let reason = MySQLServerActivity.otherConnection(now, than: was) {
                selection = []
                notice = (reason + " The selection was cleared.", false)
                return
            }
            selectedAsListed[id] = now
        }
    }

    /// Notes the selected connections as the list now has them, keeping the last known row of one it doesn't list.
    private func noteSelectedAsListed() {
        selectedAsListed = selectedAsListed.filter { selection.contains($0.key) }
        for process in processes where selection.contains(process.id) { selectedAsListed[process.id] = process }
    }

    /// The server the list was read from, as its rows say (`MySQLProcess.server`); nil when not known.
    var listingServer: String? { processes.lazy.compactMap(\.server).first }

    /// Selects a connection another tab listed (Locks' Show in Processes) once the list is read again, which it is at once.
    /// A name may lead to several servers, each numbering its connections its own way: when the list comes from another
    /// server than `server`, the one that listed it, the row by that number is another connection, so none is selected and
    /// the notice bar says why.
    func show(_ id: UInt64, listedBy server: String?) {
        pendingShow = (id, server)
        refresh()
    }

    /// Settles `pendingShow` against the list just read.
    private func showPending() {
        guard let request = pendingShow else { return }
        pendingShow = nil
        if let server = request.server, let listing = listingServer, listing != server {
            selection = []
            let text = "Locks listed connection \(request.id) on another of the servers the address leads to than the one this list comes from, so it isn’t "
                + "selected: each server numbers its connections its own way, and connection \(request.id) here is another one."
            notice = (text, false)
            showNotice = text
            return
        }
        selection = [request.id]
        // The connection asked for, as this list has it, even when it was selected already.
        noteSelectedAsListed()
        if let showNotice, notice?.text == showNotice { notice = nil }
        showNotice = nil
    }

    private func selectionChanged() {
        details = nil
        detailsProblem = nil
        detailsTask?.cancel()
        noteSelectedAsListed()
        guard let process = selected, let session else { return }
        detailsTask = Task { await loadDetails(of: process, session: session) }
    }

    /// Reads a connection's details on the server that listed it (`MySQLServerActivity.details(of:session:)`, given the
    /// connection as listed), which says so when it doesn't reach that server again.
    private func loadDetails(of process: MySQLProcess, session: any MySQLSession) async {
        do {
            let read = try await MySQLServerActivity.details(of: process, session: session)
            guard isSelected(process) else { return }
            details = read
            detailsProblem = nil
        } catch {
            if error is CancellationError { return }
            guard isSelected(process) else { return }
            detailsProblem = MySQLServerText.message(error)
        }
    }

    /// Whether `process` is the selected connection, by its number and the server that listed it.
    private func isSelected(_ process: MySQLProcess) -> Bool {
        guard let selected else { return false }
        return selected.id == process.id && selected.server == process.server
    }

    // MARK: Stopping

    /// Kill Query…: the selected connection's statement stops, the connection stays.
    func killQuery() {
        guard let process = selected, !reading.isFromBefore(connection) else { return }
        MySQLProcessKill.review(process, query: true, connection: connection, over: hostWindow) { [weak self] text in
            self?.notice = (text, false)
            self?.refresh()
        }
    }

    /// Kill Connection…: the selected connection closes, its transaction rolled back.
    func killConnection() {
        guard let process = selected, !reading.isFromBefore(connection) else { return }
        MySQLProcessKill.review(process, query: false, connection: connection, over: hostWindow) { [weak self] text in
            self?.notice = (text, false)
            self?.selection = []
            self?.refresh()
        }
    }

    /// Opens the selected connection's statement in a console of its own, in its database.
    func openInConsole() {
        guard let process = selected, let text = details?.currentStatement?.sql ?? process.statement, let workspace = windowController?.workspace else { return }
        workspace.openConsole(in: connection, database: process.database, script: text + (text.hasSuffix(";") ? "\n" : ";\n"))
    }
}

/// Stopping a connection or its statement, as a review of the statement it runs (`KILL`, or Amazon Aurora's
/// `mysql.rds_kill`), shared by Processes and Locks.
@MainActor
enum MySQLProcessKill {
    /// Why nothing in a list read before the connection was made anew can be stopped.
    static let listFromBefore = "PuggleDB has reconnected since it read this list, so these connections’ IDs may be others’ now. Refresh the list first."

    /// Shows the review; `done` gets the sentence to show once the server stopped it. It's of the connection as the session
    /// now lists it, so it stops nothing once the session is another.
    static func review(_ process: MySQLProcess, query: Bool, connection: RelationalOpenConnection, over window: NSWindow?,
                       done: @escaping (String) -> Void) {
        guard let session = connection.mySQLSession else { return }
        let server = session.server
        let change = query ? MySQLServerActivity.killQuery(process.id, server: server) : MySQLServerActivity.kill(process.id, server: server)
        let who = process.user.isEmpty ? "" : " (\(process.user)\(process.host.isEmpty ? "" : "@" + process.host))"
        let review = MySQLServerChangeReview(
            title: query ? "Stop connection \(process.id)’s statement?" : "Close connection \(process.id)?",
            message: query ? "The statement connection \(process.id)\(who) is running stops, and what it changed is rolled back."
                : "Connection \(process.id)\(who) closes, and any transaction it has open is rolled back.",
            actionTitle: query ? "Kill Query" : "Kill Connection", isDestructive: true, risk: .delete, connection: connection, area: nil,
            change: change, problems: [query ? MySQLServerActivity.killQueryRefusal(for: process, server: server)
                                             : MySQLServerActivity.killRefusal(for: process, server: server)].compactMap { $0 })
        review.apply = { [weak listed = session] session in
            guard session === listed else { throw DatabaseError.configuration(message: listFromBefore) }
            if query { try await MySQLServerActivity.stopQuery(process, session: session) } else { try await MySQLServerActivity.stop(process, session: session) }
            return []
        }
        review.onDone = { _ in
            done(query ? "Connection \(process.id)’s statement was stopped." : "Connection \(process.id) was closed.")
        }
        review.present(over: window)
    }
}

// MARK: The view

/// The Processes tab: the filters and Kill buttons, the list, and the selected connection's details under it.
struct MySQLProcessesView: View {
    @Bindable var model: MySQLProcessesModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: MySQLServerConnectionDisplay(model.connection), tool: "Processes") { EmptyView() }
            Divider()
            RelationalToolFilterBar {
                MySQLServerFilterToggles(title: "Show") {
                    Toggle("Sleeping", isOn: $model.showsSleeping).help("Show connections waiting for their next statement")
                    Toggle("Server’s own", isOn: $model.showsSystem).help("Show the server’s background threads")
                }
                RelationalSearchField(text: $model.search, placeholder: "Search connections", width: 150)
                Spacer(minLength: 0)
                BarButton(symbol: "arrow.clockwise", help: "Refresh now") { model.refresh() }
                BarDivider()
                BarButton(title: "Kill Query…", symbol: "stop.circle", help: model.killQueryRefusal ?? "Stop the selected connection’s statement",
                          isDisabled: model.killQueryRefusal != nil) { model.killQuery() }
                BarButton(title: "Kill Connection…", symbol: "xmark.octagon", help: model.killRefusal ?? "Close the selected connection",
                          isDisabled: model.killRefusal != nil) { model.killConnection() }
            }
            Divider()
            if let limitation = model.limitation {
                MySQLServerReadOnlyBar(text: limitation, symbol: "eye.slash")
                Divider()
            }
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if let problem = model.problem {
                MySQLServerRetryBar(text: problem) { model.refresh() }
                Divider()
            }
            MySQLServerDetailSplit(placeholder: detailPlaceholder, detailHeight: 230) {
                table
            } detail: {
                MySQLProcessDetailView(model: model)
            }
            Divider()
            RelationalStatusBar {
                if model.isRefreshing { ProgressView().controlSize(.small) }
                Text("\(model.shown.count.formatted()) of \(MySQLServerText.plural(model.processes.count, "connection"))")
                if model.waitingCount > 0 {
                    Label("\(model.waitingCount) waiting for a lock", systemImage: "hourglass").foregroundStyle(Theme.warning)
                }
                Spacer()
                MySQLServerPollingControls(polling: model.polling)
            }
        }
        .background(Theme.surface)
        .onAppear { model.start() }
        .onDisappear { model.disappeared() }
    }

    private var detailPlaceholder: (title: String, message: String)? {
        guard model.selected == nil else { return nil }
        return (model.selection.count > 1 ? "Select One Connection" : "Select a Connection", "What it’s running, its transaction and its locks show here.")
    }

    /// The list: on MariaDB, with how far each long statement is and how much memory each connection uses. (Two
    /// tables, as a column can't be left out on macOS 14.)
    @ViewBuilder
    private var tables: some View {
        if model.connection.isMariaDB {
            Table(model.shown, selection: $model.selection, sortOrder: $model.sortOrder) {
                leadingColumns
                mariaDBColumns
                statementColumn
            }
        } else {
            Table(model.shown, selection: $model.selection, sortOrder: $model.sortOrder) {
                leadingColumns
                statementColumn
            }
        }
    }

    @TableColumnBuilder<MySQLProcess, KeyPathComparator<MySQLProcess>>
    private var leadingColumns: some TableColumnContent<MySQLProcess, KeyPathComparator<MySQLProcess>> {
        TableColumn("ID", value: \.id) { process in
            HStack(spacing: 4) {
                Text(String(process.id)).font(.code(11)).foregroundStyle(Theme.textSecondary)
                if process.isOwnConnection {
                    Image(systemName: "person.crop.circle").foregroundStyle(Theme.accent).help("One of PuggleDB’s own connections, which this window uses")
                        .accessibilityLabel("One of PuggleDB’s own connections")
                }
            }
        }
        .width(min: 40, ideal: 46, max: 70)
        TableColumn("User", value: \.user) { process in Text(process.user).lineLimit(1) }
            .width(min: 44, ideal: 52, max: 110)
        TableColumn("Host", value: \.host) { process in Text(process.host).foregroundStyle(Theme.textSecondary).lineLimit(1) }
            .width(min: 46, ideal: 56, max: 140)
        TableColumn("Database", value: \.databaseText) { process in Text(process.database ?? "").lineLimit(1) }
            .width(min: 44, ideal: 50, max: 110)
        TableColumn("Command", value: \.command) { process in
            Text(process.command).foregroundStyle(process.isSleeping ? Theme.textTertiary : Theme.textPrimary).lineLimit(1)
        }
        .width(min: 44, ideal: 50, max: 90)
        TableColumn("Time", value: \.seconds) { process in
            Text(MySQLServerText.wholeSeconds(process.seconds)).monospacedDigit().foregroundStyle(Theme.textSecondary)
        }
        .width(min: 38, ideal: 44, max: 70)
        TableColumn("State", value: \.stateText) { process in
            Text(process.state ?? "").foregroundStyle(process.isWaitingForLock ? Theme.warning : Theme.textSecondary).lineLimit(1)
        }
        .width(min: 46, ideal: 54, max: 150)
    }

    @TableColumnBuilder<MySQLProcess, KeyPathComparator<MySQLProcess>>
    private var mariaDBColumns: some TableColumnContent<MySQLProcess, KeyPathComparator<MySQLProcess>> {
        TableColumn("Progress", value: \.mariaDBProgress) { process in
            Text(process.mariaDB.map(MySQLProcess.progressText) ?? "").monospacedDigit().foregroundStyle(Theme.textSecondary).lineLimit(1)
        }
        .width(min: 46, ideal: 60, max: 130)
        TableColumn("Memory", value: \.mariaDBMemory) { process in
            Text(process.mariaDB.map { MySQLProcess.bytes($0.memoryBytes) } ?? "").monospacedDigit().foregroundStyle(Theme.textSecondary).lineLimit(1)
        }
        .width(min: 46, ideal: 60, max: 90)
    }

    @TableColumnBuilder<MySQLProcess, KeyPathComparator<MySQLProcess>>
    private var statementColumn: some TableColumnContent<MySQLProcess, KeyPathComparator<MySQLProcess>> {
        TableColumn("Statement", value: \.statementText) { process in
            Text(MySQLServerText.oneLine(process.statement)).font(.code(11)).lineLimit(1).truncationMode(.tail)
                .help(process.statement ?? "")
        }
        .width(min: 90, ideal: 92)
    }

    private var table: some View {
        tables
        .font(.db(12))
        .contextMenu(forSelectionType: UInt64.self) { ids in
            if let process = model.processes.first(where: { ids.contains($0.id) }) {
                Button("Kill Query \(process.id)…") { model.selection = [process.id]; model.killQuery() }
                    .disabled(model.killQueryRefusal(for: process) != nil)
                Button("Kill Connection \(process.id)…") { model.selection = [process.id]; model.killConnection() }
                    .disabled(model.killRefusal(for: process) != nil)
                Divider()
                Button("Copy Connection ID") { MySQLServerText.copy(String(process.id)) }
                if let statement = process.statement {
                    Button("Copy Statement") { MySQLServerText.copy(statement) }
                }
            }
        }
        .overlay {
            MySQLServerLoadOverlay(isLoading: !model.hasLoaded && model.problem == nil, isEmpty: model.shown.isEmpty, problem: model.problem,
                                   emptySymbol: "bolt.horizontal", emptyTitle: "No Connections",
                                   emptyMessage: "No connection matches the search and filters.")
        }
    }
}

/// The selected connection's details: who and where, the statement it runs in full, its transaction, its locks, the
/// last statements it ran, and what its program said about itself.
private struct MySQLProcessDetailView: View {
    let model: MySQLProcessesModel

    var body: some View {
        Group {
            if let process = model.selected {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("Connection \(process.id)").font(.db(13, .semibold))
                            Text("\(process.user)@\(process.host)").font(.db(12)).foregroundStyle(Theme.textSecondary)
                            Spacer()
                            if process.statement != nil {
                                BarButton(title: "Open in Console", symbol: "terminal", help: "Open the statement in a console of its own") {
                                    model.openInConsole()
                                }
                            }
                        }
                        if let problem = model.detailsProblem {
                            MySQLServerProblemBox(text: problem, symbol: "exclamationmark.triangle.fill", color: Theme.warning)
                        }
                        // What the account couldn't read of this connection, and the privilege that shows it.
                        ForEach(model.details?.limitations ?? [], id: \.self) { limitation in
                            MySQLServerProblemBox(text: limitation, symbol: "eye.slash", color: Theme.textSecondary)
                        }
                        statement(process)
                        facts(process)
                        if let details = model.details {
                            if let transaction = details.transaction { transactionView(transaction) }
                            if !details.locks.isEmpty { locksView(details.locks) }
                            if !details.recentStatements.isEmpty { recentView(details.recentStatements) }
                            if !details.connectAttributes.isEmpty { attributesView(details.connectAttributes) }
                        }
                    }
                    .padding(12)
                }
            }
        }
        .background(Theme.canvas)
    }

    @ViewBuilder
    private func statement(_ process: MySQLProcess) -> some View {
        let full = model.details?.currentStatement?.sql
        let text = full ?? process.statement ?? ""
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                // The server keeps a sleeping connection's last statement.
                Text(process.isSleeping ? "Last statement" : "Statement").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                if full == nil, (process.statement?.count ?? 0) >= MySQLServerActivity.statementLength {
                    Text("cut at \(MySQLServerActivity.statementLength.formatted()) characters").font(.db(11)).foregroundStyle(Theme.textTertiary)
                }
                Spacer()
                if !text.isEmpty {
                    Button { MySQLServerText.copy(text) } label: { Label("Copy", systemImage: "doc.on.doc").font(.db(11)) }
                        .buttonStyle(.borderless)
                        .help("Copy the statement")
                }
            }
            MySQLServerCodeBox(text: text, placeholder: "Not running a statement.",
                               accessibilityLabel: process.isSleeping ? "The connection’s last statement" : "The connection’s statement")
                .frame(height: 70)
        }
    }

    private func facts(_ process: MySQLProcess) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 12, alignment: .leading)], alignment: .leading, spacing: 4) {
            MySQLServerFactRow(label: "Database", value: process.database ?? "", labelWidth: 110)
            MySQLServerFactRow(label: "Command", value: process.command, labelWidth: 110)
            MySQLServerFactRow(label: "State", value: process.state ?? "", labelWidth: 110)
            MySQLServerFactRow(label: "Time", value: MySQLServerText.wholeSeconds(process.seconds), labelWidth: 110)
            MySQLServerFactRow(label: "Thread", value: process.threadID.map(String.init) ?? "", labelWidth: 110)
            MySQLServerFactRow(label: "Connection type", value: process.connectionType ?? "", labelWidth: 110)
            MySQLServerFactRow(label: "Program", value: process.program ?? "", labelWidth: 110)
            if let facts = process.mariaDB {
                MySQLServerFactRow(label: "Progress", value: MySQLProcess.progressText(facts), labelWidth: 110)
                MySQLServerFactRow(label: "Memory", value: MySQLProcess.bytes(facts.memoryBytes) + ", at most " + MySQLProcess.bytes(facts.maxMemoryBytes),
                                   labelWidth: 110)
                MySQLServerFactRow(label: "Rows examined", value: facts.rowsExamined.formatted(), labelWidth: 110)
                MySQLServerFactRow(label: "Query ID", value: facts.queryID > 0 ? String(facts.queryID) : "", labelWidth: 110)
            }
        }
    }

    private func transactionView(_ transaction: MySQLTransactionInfo) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Transaction").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 12, alignment: .leading)], alignment: .leading, spacing: 4) {
                MySQLServerFactRow(label: "State", value: transaction.state, labelWidth: 110)
                MySQLServerFactRow(label: "Started", value: transaction.started.map { "\(MySQLServerText.when($0)) (\(MySQLServerText.elapsed(since: $0)) ago)" } ?? "",
                                   labelWidth: 110)
                MySQLServerFactRow(label: "Isolation", value: transaction.isolationLevel ?? "", labelWidth: 110)
                MySQLServerFactRow(label: "Rows locked", value: transaction.rowsLocked.map { $0.formatted() } ?? "", labelWidth: 110)
                MySQLServerFactRow(label: "Rows changed", value: transaction.rowsModified.map { $0.formatted() } ?? "", labelWidth: 110)
                MySQLServerFactRow(label: "Tables locked", value: transaction.tablesLocked.map { $0.formatted() } ?? "", labelWidth: 110)
            }
        }
    }

    private func locksView(_ locks: [MySQLDataLock]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Locks").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
            ForEach(locks.prefix(20)) { lock in
                HStack(spacing: 8) {
                    Image(systemName: lock.isGranted ? "lock.fill" : "hourglass").foregroundStyle(lock.isGranted ? Theme.textSecondary : Theme.warning)
                        .accessibilityLabel(lock.isGranted ? "Held" : "Waiting")
                    Text([lock.database, lock.table].compactMap { $0 }.joined(separator: ".")).font(.code(11.5))
                    Text(lock.lockMode).font(.code(11)).foregroundStyle(Theme.textSecondary)
                    if let index = lock.index { Text(index).font(.db(11)).foregroundStyle(Theme.textTertiary) }
                    if let data = lock.lockData { Text(data).font(.code(11)).foregroundStyle(Theme.textTertiary).lineLimit(1) }
                }
            }
            if locks.count > 20 {
                Text("and \(MySQLServerText.plural(locks.count - 20, "more lock"))").font(.db(11)).foregroundStyle(Theme.textTertiary)
            }
        }
    }

    private func recentView(_ statements: [MySQLStatementEvent]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Recent statements").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
            ForEach(Array(statements.enumerated()), id: \.offset) { _, event in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(event.duration.map { MySQLServerText.duration(seconds: $0) } ?? "").font(.db(11)).monospacedDigit()
                        .foregroundStyle(Theme.textSecondary).frame(width: 60, alignment: .trailing)
                    Text(MySQLServerText.oneLine(event.sql)).font(.code(11)).lineLimit(1).truncationMode(.tail).help(event.sql ?? "")
                    Spacer(minLength: 4)
                    if let examined = event.rowsExamined {
                        Text("\(examined.formatted()) examined").font(.db(11)).foregroundStyle(Theme.textTertiary)
                    }
                    if event.usedNoIndex {
                        RelationalBadge(text: "No index", color: Theme.warning)
                    }
                    if (event.errors ?? 0) > 0 {
                        RelationalBadge(text: "Error", color: Theme.danger)
                    }
                }
            }
        }
    }

    private func attributesView(_ attributes: [String: String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("What its program says").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
            ForEach(attributes.keys.sorted(), id: \.self) { key in
                MySQLServerFactRow(label: key, value: attributes[key] ?? "", isCode: true, labelWidth: 150)
            }
        }
    }
}

/// What Processes' columns sort by where a connection may have no value.
extension MySQLProcess {
    var databaseText: String { database ?? "" }
    var stateText: String { state ?? "" }
    var statementText: String { statement ?? "" }
    /// MariaDB's: how far a statement that reports progress is; those that don't sort first.
    var mariaDBProgress: Double { mariaDB.map { $0.reportsProgress ? $0.progress : -1 } ?? -1 }
    /// MariaDB's: the memory the connection uses.
    var mariaDBMemory: Int64 { mariaDB?.memoryBytes ?? 0 }

    /// "Stage 2 of 3, 45.2%", "45.2%"; empty for a statement that doesn't report its progress.
    static func progressText(_ facts: MariaDBProcessFacts) -> String {
        guard facts.reportsProgress else { return "" }
        let percent = (facts.progress / 100).formatted(.percent.precision(.fractionLength(1)))
        return facts.stageCount > 1 ? "Stage \(facts.stage) of \(facts.stageCount), \(percent)" : percent
    }

    /// Bytes of memory: "512 KB", "1.2 MB".
    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .memory)
    }
}
