import AppKit
import Charts
import Observation
import PuggleDBKit
import SwiftUI

// MARK: Error logs

/// The Error Logs tab: SQL Server's error log (or SQL Server Agent's), current or archived, newest first a page at a
/// time, searched and limited to a time range by the server itself rather than read whole first.
@Observable
final class SQLServerErrorLogModel: SQLServerAdminTool {
    static let identity = "sqlserver.errorlog"

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    var kind: SQLServerLogKind = .sqlServer { didSet { if kind != oldValue { archive = 0; loadArchives() } } }
    private(set) var archives: [SQLServerLogArchive] = []
    var archive = 0 { didSet { if archive != oldValue { search() } } }
    var searchText = ""
    var usesRange = false
    var from = Date().addingTimeInterval(-86_400)
    var to = Date()
    private(set) var entries: [SQLServerLogEntry] = []
    private(set) var next: SQLServerLogCursor?
    private(set) var isLoading = false
    private(set) var problem: String?
    private(set) var hasLoaded = false
    var notice: (text: String, isError: Bool)?
    var selectedEntry: String?
    /// The columns the log is sorted by, the first first; none keeps the newest first, as it's read.
    var entryOrder: [KeyPathComparator<SQLServerLogEntry>] = []
    /// The query the entries shown came from, for Load Older.
    @ObservationIgnored private var query = SQLServerLogQuery()
    /// Counts searches, so a read that finishes after a newer search began is dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var hasStarted = false

    init(connection: RelationalOpenConnection) {
        self.connection = connection
    }

    var tabTitle: String { "Error Logs" }
    var tabSymbol: String { "doc.text.magnifyingglass" }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(SQLServerErrorLogView(model: self)) }

    func refresh() { search() }

    func close() {}

    /// Whether SQL Server Agent's log can be read here.
    var hasAgentLog: Bool { server.map { SQLServerErrorLog.unavailableReason(.agent, server: $0) == nil } ?? false }

    /// Reads the archives and the first page, once.
    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        loadArchives()
    }

    func loadArchives() {
        guard let session else {
            problem = sqlServerNotConnected
            return
        }
        let kind = kind
        Task {
            archives = (try? await SQLServerErrorLog.archives(of: kind, session: session)) ?? [SQLServerLogArchive(number: 0)]
            search()
        }
    }

    /// Reads the first page for the search, archive and range chosen.
    func search() {
        let terms = searchText.trimmingCharacters(in: .whitespaces)
        query = SQLServerLogQuery(kind: kind, archive: archive, search: terms.isEmpty ? [] : [terms], from: usesRange ? from : nil, to: usesRange ? to : nil,
                                  pageSize: 500)
        entries = []
        next = nil
        generation += 1
        read(after: nil)
    }

    /// Load Older: the next page, from where the last one ended.
    func loadOlder() {
        guard let next else { return }
        read(after: next)
    }

    private func read(after cursor: SQLServerLogCursor?) {
        guard let session else { return }
        isLoading = true
        let query = query
        let generation = generation
        Task {
            defer { isLoading = false }
            do {
                let page = try await SQLServerErrorLog.entries(query, after: cursor, session: session)
                guard generation == self.generation else { return }
                entries += page.entries
                next = page.next
                hasLoaded = true
                problem = nil
            } catch {
                if !connection.noteFailure(error) { problem = SQLServerAdminText.message(error) }
            }
        }
    }

    var selected: SQLServerLogEntry? { entries.first { $0.id == selectedEntry } }

    /// Start a New Log…: the current log becomes the first archive.
    func cycle() {
        let review = SQLServerChangeReview(title: "Start a new \(kind == .agent ? "SQL Server Agent" : "SQL Server") error log?",
                                           message: "", actionTitle: "Start New Log", connection: connection, changes: [SQLServerErrorLog.cycle(kind)])
        review.onDone = { [weak self] _ in
            self?.notice = ("A new log was started.", false)
            self?.loadArchives()
        }
        review.present(over: hostWindow)
    }
}

/// The Error Logs tab's view.
struct SQLServerErrorLogView: View {
    @Bindable var model: SQLServerErrorLogModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: SQLServerAdminConnectionDisplay(model.connection), tool: "Error Logs") {
                if model.hasAgentLog {
                    SegmentedPicker("Log", selection: $model.kind, options: [
                        (value: SQLServerLogKind.sqlServer, label: "SQL Server"),
                        (value: SQLServerLogKind.agent, label: "SQL Server Agent"),
                    ])
                    .labelsHidden().fixedSize()
                    .accessibilityLabel("Which log")
                }
                Picker("File", selection: $model.archive) {
                    ForEach(model.archives) { archive in
                        Text(archive.displayName + (archive.date.map { " · " + SQLServerAdminText.when($0) } ?? "")).tag(archive.number)
                    }
                }
                .fixedSize()
                .help("The current log, or an archived one")
            }
            Divider()
            RelationalToolFilterBar {
                RelationalSearchField(text: $model.searchText, placeholder: "Search the log (on the server)", width: 220)
                    .onSubmit { model.search() }
                Toggle("Between", isOn: $model.usesRange)
                DatePicker("From", selection: $model.from).labelsHidden().disabled(!model.usesRange)
                Text("and").foregroundStyle(Theme.textSecondary)
                DatePicker("To", selection: $model.to).labelsHidden().disabled(!model.usesRange)
                Button("Search") { model.search() }.keyboardShortcut(.defaultAction)
                Spacer()
                BarButton(title: "Start New Log…", symbol: "doc.badge.plus", help: "Make the current log an archive and start a new one",
                          isDisabled: model.isReadOnly) { model.cycle() }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            VSplitView {
                Table(model.entries.sorted(using: model.entryOrder), selection: $model.selectedEntry, sortOrder: $model.entryOrder) {
                    TableColumn("Date", value: \.date) { entry in
                        Text(entry.date.formatted(date: .numeric, time: .standard)).monospacedDigit().foregroundStyle(Theme.textSecondary)
                    }
                    .width(min: 120, ideal: 160)
                    TableColumn("Source", value: \.source) { entry in Text(entry.source).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                        .width(min: 50, ideal: 80)
                    TableColumn("Message", value: \.message) { entry in
                        Text(entry.message).foregroundStyle(color(entry)).lineLimit(1).help(entry.message)
                    }
                }
                .font(.db(12))
                .frame(minHeight: 200, idealHeight: 420)
                .overlay {
                    SQLServerLoadOverlay(isLoading: model.isLoading && model.entries.isEmpty, isEmpty: model.entries.isEmpty, problem: model.problem,
                                         emptySymbol: "doc.text.magnifyingglass", emptyTitle: "No Entries",
                                         emptyMessage: model.searchText.isEmpty ? "The log is empty." : "No line of the log matches the search.",
                                         loadingText: "Reading the log…")
                }
                ScrollView {
                    Text(model.selected?.message ?? "Select a line to read all of it.")
                        .font(.code(11.5)).foregroundStyle(model.selected == nil ? Theme.textTertiary : Theme.textPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(minHeight: 70, idealHeight: 110)
                .background(Theme.bar)
            }
            Divider()
            RelationalStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text(SQLServerAdminText.plural(model.entries.count, "line") + ", newest first")
                Spacer()
                if model.next != nil {
                    Button("Load Older") { model.loadOlder() }.disabled(model.isLoading)
                }
            }
        }
        .background(Theme.surface)
        .onAppear { model.start() }
    }

    private func color(_ entry: SQLServerLogEntry) -> Color {
        let text = entry.message.lowercased()
        if text.hasPrefix("error:") || text.contains("failed") || text.contains("severity: 1") && text.contains("error") { return Theme.danger }
        if text.contains("warning") { return Theme.warning }
        return Theme.textPrimary
    }
}

// MARK: Reports

/// A standard report in a tab of its own: its sections as tables, with a bar or pie chart where the report suggests
/// one, and its notes.
@Observable
final class SQLServerReportModel: SQLServerAdminTool {
    let connection: RelationalOpenConnection
    let report: SQLServerReport
    /// The database a database report is about.
    let database: String?
    @ObservationIgnored weak var hostWindow: NSWindow?
    private(set) var result: SQLServerReportResult?
    private(set) var grids: [String: RelationalResultsGridModel] = [:]
    private(set) var isLoading = false
    private(set) var problem: String?

    init(connection: RelationalOpenConnection, report: SQLServerReport, database: String?) {
        self.connection = connection
        self.report = report
        self.database = database
    }

    static func identity(_ report: SQLServerReport, database: String?) -> String {
        "sqlserver.report:" + report.rawValue + (database.map { ":" + $0 } ?? "")
    }

    var tabTitle: String { report.title }
    var tabSymbol: String { "chart.bar.doc.horizontal" }
    var tabIdentity: String? { Self.identity(report, database: database) }

    func makeView(app: AppModel) -> AnyView { AnyView(SQLServerReportView(model: self)) }

    func refresh() { load() }

    func close() {}

    func load() {
        guard let session else {
            problem = sqlServerNotConnected
            return
        }
        isLoading = true
        let report = report
        let database = database
        Task {
            defer { isLoading = false }
            do {
                let result = try await SQLServerReports.run(report, database: database, session: session)
                var grids: [String: RelationalResultsGridModel] = [:]
                for section in result.sections {
                    let grid = RelationalResultsGridModel()
                    if let dialect = connection.dialect { grid.values = dialect.values }
                    grid.show(section.table.columns, rows: section.table.rows)
                    grids[section.id] = grid
                }
                self.grids = grids
                self.result = result
                problem = nil
            } catch {
                if !connection.noteFailure(error) { problem = SQLServerAdminText.message(error) }
            }
        }
    }

    /// A section's chart as points: each row's label and its values, the largest first, at most `limit`.
    static func chartPoints(_ section: SQLServerReportSection, limit: Int = 12) -> [(label: String, series: String, value: Double)] {
        guard let chart = section.chart else { return [] }
        let columns = section.table.columns.map { $0.name.lowercased() }
        guard let labelIndex = columns.firstIndex(of: chart.labelColumn.lowercased()) else { return [] }
        let valueIndexes = chart.valueColumns.compactMap { name in columns.firstIndex(of: name.lowercased()).map { (name, $0) } }
        var points: [(label: String, series: String, value: Double)] = []
        for row in section.table.rows.prefix(limit) {
            let label = row.indices.contains(labelIndex) ? row[labelIndex] ?? "—" : "—"
            for (name, index) in valueIndexes {
                guard row.indices.contains(index), let text = row[index], let value = Double(text.trimmingCharacters(in: .whitespaces)) else { continue }
                points.append((String(label.prefix(40)), name.replacingOccurrences(of: "_", with: " "), value))
            }
        }
        return points
    }
}

/// A report's view.
struct SQLServerReportView: View {
    let model: SQLServerReportModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: SQLServerAdminConnectionDisplay(model.connection), database: model.database,
                                 item: (symbol: "chart.bar.doc.horizontal", name: model.report.title), tool: "Report") {
                if let generated = model.result?.generated {
                    Text("Run at \(generated.formatted(date: .omitted, time: .standard))").font(.db(11)).foregroundStyle(Theme.textTertiary)
                }
                BarButton(symbol: "arrow.clockwise", help: "Run the report again") { model.load() }
            }
            Divider()
            if let result = model.result {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(model.report.summary).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                        ForEach(result.notes, id: \.self) { note in
                            Label(note, systemImage: "info.circle").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                        }
                        ForEach(result.sections) { section in sectionView(section) }
                        if result.sections.isEmpty {
                            EmptyStateView(symbol: "chart.bar.doc.horizontal", title: "Nothing to Report", message: "The report found nothing to show.")
                        }
                    }
                    .padding(12)
                }
                .background(Theme.canvas)
            } else {
                SQLServerLoadOverlay(isLoading: model.isLoading, isEmpty: true, problem: model.problem, emptySymbol: "chart.bar.doc.horizontal",
                                     emptyTitle: "No Report", emptyMessage: "", loadingText: "Running the report…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.surface)
        .onAppear { if model.result == nil && !model.isLoading { model.load() } }
    }

    private func sectionView(_ section: SQLServerReportSection) -> some View {
        SQLServerSection(title: section.title, subtitle: SQLServerAdminText.plural(section.table.rows.count, "row")) {
            if let note = section.note {
                Text(note).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            if let chart = section.chart {
                let points = SQLServerReportModel.chartPoints(section)
                if !points.isEmpty {
                    Group {
                        switch chart.kind {
                        case .bar:
                            Chart(points.indices, id: \.self) { index in
                                BarMark(x: .value("Value", points[index].value), y: .value("Item", points[index].label))
                                    .foregroundStyle(by: .value("Series", points[index].series))
                            }
                            .chartLegend(Set(points.map(\.series)).count > 1 ? .visible : .hidden)
                            .chartYAxis {
                                AxisMarks(position: .leading) { _ in
                                    AxisValueLabel(horizontalSpacing: 8).font(.db(11))
                                }
                            }
                            .chartXAxis {
                                AxisMarks { value in
                                    AxisGridLine()
                                    AxisValueLabel { if let number = value.as(Double.self) { Text(SQLServerAdminText.number(number)) } }
                                }
                            }
                            .frame(height: min(CGFloat(Set(points.map(\.label)).count) * 26 + 40, 340))
                        case .pie:
                            Chart(points.indices, id: \.self) { index in
                                SectorMark(angle: .value("Value", points[index].value), innerRadius: .ratio(0.55), angularInset: 1)
                                    .foregroundStyle(by: .value("Item", points[index].label))
                            }
                            .frame(height: 220)
                        }
                    }
                    .accessibilityLabel("\(section.title) chart")
                }
            }
            if let grid = model.grids[section.id], !section.table.rows.isEmpty {
                RelationalResultsGrid(model: grid)
                    .frame(height: min(CGFloat(section.table.rows.count) * 22 + 34, 320))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
            } else if section.table.rows.isEmpty {
                Text("No rows.").font(.db(11.5)).foregroundStyle(Theme.textTertiary)
            }
        }
    }
}
