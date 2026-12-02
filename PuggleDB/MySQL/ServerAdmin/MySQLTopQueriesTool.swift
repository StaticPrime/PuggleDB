import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Top Queries tab of a MySQL connection: the costliest kinds of statement since the server's statistics started
/// (the Performance Schema's digests), by total time, average or longest time, times run, rows examined, runs without
/// an index, temporary tables on disk, errors or the last run; in one database or all; with the selected statement's
/// numbers and text under the list, Open in Console, and Reset… (clearing the counts for everyone, confirmed).
/// PuggleDB's own polling and SHOW statements are left out unless asked for.
@Observable
final class MySQLTopQueriesModel: MySQLServerTool {
    static let identity = MySQLToolKind.topQueries.identity()
    /// How many statements a reading lists.
    static let limits = [25, 50, 100, 250]

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    var order: MySQLDigestOrder = .totalLatency { didSet { if order != oldValue { refresh() } } }
    /// The database the statements ran in; nil for every database.
    var database: String? { didSet { if database != oldValue { refresh() } } }
    var includesAdministration = false { didSet { if includesAdministration != oldValue { refresh() } } }
    var limit = 50 { didSet { if limit != oldValue { refresh() } } }
    var search = ""
    private(set) var digests: [MySQLStatementDigest] = []
    private(set) var hasLoaded = false
    private(set) var isLoading = false
    private(set) var problem: String?
    var notice: (text: String, isError: Bool)?
    var selection: MySQLStatementDigest.ID?

    init(connection: RelationalOpenConnection) {
        self.connection = connection
    }

    var tabTitle: String { MySQLToolKind.topQueries.title }
    var tabSymbol: String { MySQLToolKind.topQueries.symbol }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(MySQLTopQueriesView(model: self)) }

    func close() {}

    func refresh() {
        Task { await load() }
    }

    /// Why top queries can't be read here (the Performance Schema is off), or nil.
    var unavailableReason: String? { server.flatMap(MySQLTopQueries.unavailableReason(server:)) }

    /// The databases the picker offers.
    var databaseChoices: [String] { (connection.databases ?? []).filter { !$0.isSystem }.map(\.name) }

    func load() async {
        guard unavailableReason == nil else { return }
        guard let session else {
            problem = mySQLServerNotConnected
            return
        }
        isLoading = true
        defer {
            isLoading = false
            hasLoaded = true
        }
        do {
            digests = try await MySQLTopQueries.digests(orderBy: order, limit: limit, database: database, includesAdministration: includesAdministration,
                                                         session: session)
            problem = nil
        } catch {
            if error is CancellationError { return }
            if connection.noteFailure(error) { return }
            problem = MySQLServerText.message(error)
        }
    }

    var shown: [MySQLStatementDigest] {
        digests.filter { MySQLServerText.matches(search, $0.text, $0.database) }
    }

    var selected: MySQLStatementDigest? { digests.first { $0.id == selection } }

    /// Why the counts can't be cleared from here; nil when they can.
    var resetRefusal: String? { editRefusal(.topQueries) }

    /// Reset…: clears every statement's counts, for every account, after asking.
    func reset() {
        guard let server, resetRefusal == nil else { return }
        let review = MySQLServerChangeReview(
            title: "Clear the statement statistics?",
            message: "Top Queries starts again from now, for everyone who reads it; the server’s other statistics stay.",
            actionTitle: "Clear", isDestructive: true, risk: .bulk, connection: connection, area: .topQueries, change: MySQLTopQueries.reset(server: server))
        review.onDone = { [weak self] _ in
            self?.notice = ("The statement statistics were cleared.", false)
            self?.selection = nil
            self?.refresh()
        }
        review.present(over: hostWindow)
    }

    /// Opens the selected statement (its example with values, else its digest) in a console of its own.
    func openInConsole() {
        guard let digest = selected, let text = digest.sampleText ?? digest.text, let workspace = windowController?.workspace else { return }
        workspace.openConsole(in: connection, database: digest.database, script: text + (text.hasSuffix(";") ? "\n" : ";\n"))
    }
}

// MARK: The view

/// The Top Queries tab: the order and filters, the list, and the selected statement under it.
struct MySQLTopQueriesView: View {
    @Bindable var model: MySQLTopQueriesModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: MySQLServerConnectionDisplay(model.connection), tool: "Top Queries") { EmptyView() }
            Divider()
            if let reason = model.unavailableReason {
                MySQLServerUnavailableView(symbol: "chart.bar.xaxis", title: "Top Queries Aren’t Available", reason: reason)
            } else {
                content
            }
        }
        .background(Theme.surface)
        .task { if !model.hasLoaded { await model.load() } }
    }

    @ViewBuilder
    private var content: some View {
        RelationalToolFilterBar {
            Picker("By", selection: $model.order) {
                ForEach(MySQLDigestOrder.allCases, id: \.self) { order in Text(order.displayName).tag(order) }
            }
            .frame(width: 190)
            .help("What the list is ordered by")
            Picker("In", selection: $model.database) {
                Text("Every database").tag(String?.none)
                Divider()
                ForEach(model.databaseChoices, id: \.self) { name in Text(name).tag(String?.some(name)) }
            }
            .frame(width: 190)
            .help("The database the statements ran in")
            Picker("Show", selection: $model.limit) {
                ForEach(MySQLTopQueriesModel.limits, id: \.self) { limit in Text("Top \(limit)").tag(limit) }
            }
            .labelsHidden()
            .fixedSize()
            Toggle("Administration", isOn: $model.includesAdministration).fixedSize()
                .help("Include SHOW statements and queries of the system databases")
            RelationalSearchField(text: $model.search, placeholder: "Search statements", width: 140)
            Spacer()
            BarButton(symbol: "arrow.clockwise", help: "Read the statistics again") { model.refresh() }
            BarDivider()
            BarButton(title: "Reset…", symbol: "arrow.counterclockwise", help: model.resetRefusal ?? "Clear every statement’s counts, for everyone",
                      isDisabled: model.resetRefusal != nil) { model.reset() }
        }
        Divider()
        if let notice = model.notice {
            NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
            Divider()
        }
        if let problem = model.problem, !model.digests.isEmpty {
            NoticeBar(text: problem) { model.refresh() }
            Divider()
        }
        VSplitView {
            table
                .frame(minHeight: 200, idealHeight: 380)
            MySQLDigestDetailView(model: model)
                .frame(minHeight: 140, idealHeight: 200)
        }
        Divider()
        RelationalStatusBar {
            if model.isLoading { ProgressView().controlSize(.small) }
            Text("\(model.shown.count.formatted()) of \(MySQLServerText.plural(model.digests.count, "kind of statement", "kinds of statement"))")
            Spacer()
            if model.digests.contains(where: \.isOverflow) {
                Label("The server’s digest table is full: statements it couldn’t keep are counted together.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.warning).lineLimit(1)
            }
        }
    }

    private var table: some View {
        Table(model.shown, selection: $model.selection) {
            TableColumn("Statement") { digest in
                Text(digest.isOverflow ? "Statements the server couldn’t keep apart" : MySQLServerText.oneLine(digest.text))
                    .font(.code(11)).lineLimit(1).truncationMode(.tail)
                    .foregroundStyle(digest.isOverflow ? Theme.textTertiary : Theme.textPrimary).help(digest.text ?? "")
            }
            .width(min: 160, ideal: 340)
            TableColumn("Database") { digest in Text(digest.database ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 50, ideal: 80)
            TableColumn("Runs") { digest in Text(digest.count.formatted()).monospacedDigit() }
                .width(min: 40, ideal: 60)
            TableColumn("Total") { digest in Text(MySQLServerText.duration(seconds: digest.totalLatency)).monospacedDigit() }
                .width(min: 50, ideal: 70)
            TableColumn("Average") { digest in Text(MySQLServerText.duration(seconds: digest.averageLatency)).monospacedDigit() }
                .width(min: 50, ideal: 70)
            TableColumn("Longest") { digest in Text(MySQLServerText.duration(seconds: digest.maximumLatency)).monospacedDigit() }
                .width(min: 50, ideal: 70)
            TableColumn("95th") { digest in
                Text(digest.p95Latency.map { MySQLServerText.duration(seconds: $0) } ?? "").monospacedDigit().foregroundStyle(Theme.textSecondary)
            }
            .width(min: 45, ideal: 60)
            TableColumn("Rows Examined") { digest in
                Text(MySQLServerText.number(digest.averageRowsExamined)).monospacedDigit().help("On average; \(digest.rowsExamined.formatted()) in all")
            }
            .width(min: 60, ideal: 90)
            TableColumn("Flags") { digest in
                HStack(spacing: 3) {
                    if digest.usesNoIndex { RelationalBadge(text: "No index", color: Theme.warning) }
                    if digest.temporaryDiskTables > 0 { RelationalBadge(text: "Disk temp", color: Theme.warning) }
                    if digest.errors > 0 { RelationalBadge(text: "Errors", color: Theme.danger) }
                }
            }
            .width(min: 60, ideal: 150)
            TableColumn("Last Run") { digest in Text(MySQLServerText.when(digest.lastSeen)).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 60, ideal: 110)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: MySQLStatementDigest.ID.self) { ids in
            if let digest = model.digests.first(where: { ids.contains($0.id) }), let text = digest.text {
                Button("Copy Statement") { MySQLServerText.copy(text) }
                if let sample = digest.sampleText { Button("Copy Example") { MySQLServerText.copy(sample) } }
                Button("Open in Console") { model.selection = digest.id; model.openInConsole() }
            }
        }
        .overlay {
            MySQLServerLoadOverlay(isLoading: !model.hasLoaded, isEmpty: model.shown.isEmpty, problem: model.problem, emptySymbol: "chart.bar.xaxis",
                                   emptyTitle: "No Statements", emptyMessage: "No statement has run since the statistics started, or none matches the search.")
        }
    }
}

/// The selected statement: its text and an example with values, and every number the server keeps for it.
private struct MySQLDigestDetailView: View {
    let model: MySQLTopQueriesModel

    var body: some View {
        Group {
            if let digest = model.selected {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(digest.sampleText == nil ? "Statement" : "Example").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                            Spacer()
                            BarButton(title: "Open in Console", symbol: "terminal", help: "Open the statement in a console of its own",
                                      isDisabled: digest.isOverflow) { model.openInConsole() }
                        }
                        MySQLServerCodeBox(text: digest.sampleText ?? digest.text ?? "", accessibilityLabel: "The statement")
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            fact("Runs", digest.count.formatted())
                            fact("Total time", MySQLServerText.duration(seconds: digest.totalLatency))
                            fact("Average", MySQLServerText.duration(seconds: digest.averageLatency))
                            fact("Shortest", MySQLServerText.duration(seconds: digest.minimumLatency))
                            fact("Longest", MySQLServerText.duration(seconds: digest.maximumLatency))
                            fact("95th / 99th", [digest.p95Latency, digest.p99Latency].map { $0.map { MySQLServerText.duration(seconds: $0) } ?? "—" }
                                .joined(separator: " / "))
                            fact("Lock time", MySQLServerText.duration(seconds: digest.lockTime))
                            fact("Processor", digest.cpuTime.map { MySQLServerText.duration(seconds: $0) } ?? "")
                            fact("Rows examined", digest.rowsExamined.formatted())
                            fact("Rows sent", digest.rowsSent.formatted())
                            fact("Rows changed", digest.rowsAffected.formatted())
                            fact("Full scans", digest.fullScans.formatted())
                            fact("Temporary tables", "\(digest.temporaryTables.formatted()) (\(digest.temporaryDiskTables.formatted()) on disk)")
                            fact("Errors / warnings", "\(digest.errors.formatted()) / \(digest.warnings.formatted())")
                            fact("First run", MySQLServerText.when(digest.firstSeen))
                            fact("Last run", MySQLServerText.when(digest.lastSeen))
                        }
                    }
                    .frame(width: 280)
                }
                .padding(12)
            } else {
                Text("Select a statement to see its numbers.").font(.db(12)).foregroundStyle(Theme.textTertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.canvas)
    }

    private func fact(_ label: String, _ value: String) -> some View {
        MySQLServerFactRow(label: label, value: value, labelWidth: 110)
    }
}
