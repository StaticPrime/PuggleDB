import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A Database Analysis tab's state (Tools area): what a logical database's keys use, by type, namespace and time to
/// live, its biggest keys, and tips, from a sample of up to 10,000 keys on each primary.
///
/// New Report runs an analysis on the tab's database with the options chosen (a pattern, a type, the delimiter
/// namespaces are split at, the sample's size), showing each node's progress, and can be stopped. Each report is saved
/// on this Mac (`RedisToolsStorage.analysis`, the newest 5 of each connection and database), its tips go to the
/// Tips pane, and the report picker opens the earlier ones. Sections that count from the sample can be scaled up to the
/// whole database (shown with "~"); the top keys, which are real keys, never are.
@Observable
final class RedisAnalysisModel: RedisDatabaseTabModel {
    /// What the namespaces are ranked by.
    enum NamespaceOrder: String, CaseIterable, Identifiable {
        case memory, keys
        var id: Self { self }
        var title: String { self == .memory ? "By Memory" : "By Keys" }
    }

    /// What the top keys are ranked by.
    enum TopKeyOrder: String, CaseIterable, Identifiable {
        case memory, length
        var id: Self { self }
        var title: String { self == .memory ? "By Memory" : "By Length" }
    }

    /// What the time to live chart counts.
    enum ExpiryMeasure: String, CaseIterable, Identifiable {
        case memory, keys
        var id: Self { self }
        var title: String { self == .memory ? "Memory" : "Keys" }
    }

    /// The sample sizes offered, keys per primary.
    static let sampleSizes = [1_000, 10_000, 50_000, 100_000]

    let connection: RedisOpenConnection
    private(set) var database: Int
    @ObservationIgnored weak var hostWindow: NSWindow?

    // MARK: Options for the next report

    /// Only keys matching this pattern (glob-style, as `SCAN … MATCH` takes it); empty for every key.
    var pattern = ""
    /// Only keys of this type (Redis 6.0 and later); nil for every type.
    var typeFilter: RedisKeyType?
    /// What separates namespaces in key names: one of the connection's key delimiters.
    var delimiter: String
    /// The most keys sampled on each primary.
    var sampleSize = RedisAnalysis.defaultSampleSize

    // MARK: Reports

    /// The saved reports of this connection and database, newest first.
    private(set) var reports: [RedisAnalysisReportSummary] = []
    /// The report shown.
    private(set) var report: RedisAnalysisReport?
    /// Why a saved report couldn't be opened, or saved.
    var reportProblem: String?

    // MARK: Running

    /// Each node's progress, while a report is made.
    private(set) var progress: RedisAnalysisProgress?
    private(set) var isRunning = false
    /// Why the last run failed.
    var problem: String?

    // MARK: How the report shows

    var extrapolatesTypes = true
    var extrapolatesNamespaces = true
    var extrapolatesExpiry = true
    var namespaceOrder = NamespaceOrder.memory
    var topKeyOrder = TopKeyOrder.memory
    var expiryMeasure = ExpiryMeasure.memory
    /// Whether the time to live chart shows keys that never expire too, set apart. They usually dwarf the rest, so it
    /// starts without them.
    var showsNoExpiry = false
    /// A section of the report to scroll to ("types", "namespaces", "topKeys", "expiry", "freed", "tips"), once.
    var scrollTarget: String?

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let store: RedisAnalysisStore

    init(connection: RedisOpenConnection, database: Int, store: RedisAnalysisStore = RedisToolsStorage.analysis) {
        self.connection = connection
        self.database = database
        self.store = store
        delimiter = connection.profile.keyDelimiters.first { !$0.isEmpty } ?? ":"
        loadReports()
    }

    /// The delimiters the connection's key tree uses: the choices for splitting namespaces.
    var delimiters: [String] {
        var seen: [String] = []
        for delimiter in connection.profile.keyDelimiters + [delimiter] where !delimiter.isEmpty && !seen.contains(delimiter) { seen.append(delimiter) }
        return seen.isEmpty ? [":"] : seen
    }

    /// Whether a type filter can be used: `SCAN … TYPE` needs Redis 6.0.
    var canFilterByType: Bool { connection.capabilities.scanType }

    /// Whether a new report can start now.
    var canRun: Bool { !isRunning && connection.session != nil }

    // MARK: Reports

    /// Reads the saved reports again and shows `id`, else the one shown, else the newest.
    func loadReports(selecting id: UUID? = nil) {
        reports = store.summaries(for: connection.id, database: database)
        let shown = id ?? report?.id
        if let shown, reports.contains(where: { $0.id == shown }) {
            if report?.id != shown { open(shown) }
        } else {
            open(reports.first?.id)
        }
    }

    /// Shows a saved report.
    func open(_ id: UUID?) {
        guard let id, let summary = reports.first(where: { $0.id == id }) else {
            report = nil
            return
        }
        do {
            report = try store.load(summary)
            reportProblem = nil
            showFresh()
        } catch {
            report = nil
            reportProblem = OpenConnection.message(error)
        }
    }

    /// Every section starts scaled up to the whole database, as a report opens.
    private func showFresh() {
        extrapolatesTypes = true
        extrapolatesNamespaces = true
        extrapolatesExpiry = true
    }

    /// Deletes the report shown, once asked.
    func deleteReport() {
        guard let report else { return }
        let window = hostWindow
        Task {
            let date = connection.workspace?.app.settings.redisTimestamp(report.createdAt) ?? report.createdAt.formatted()
            guard await ask("Delete the report of \(date)?",
                            "The report is removed from this Mac. The database isn’t touched.", action: "Delete Report", destructive: true,
                            over: window) else { return }
            do {
                try store.delete(report.id, connection: connection.id)
                self.report = nil
                loadReports()
            } catch {
                reportProblem = "The report couldn’t be deleted: \(OpenConnection.message(error))"
            }
        }
    }

    // MARK: Running

    /// Starts a new report with the options chosen. Each node's progress shows as it goes; the report opens, is saved,
    /// and gives its tips to the Tips pane when it's done.
    func run() {
        guard canRun, let session = connection.session else { return }
        problem = nil
        let trimmed = pattern.trimmingCharacters(in: .whitespaces)
        let options = RedisAnalysisOptions(database: database, delimiter: delimiter.isEmpty ? ":" : delimiter,
                                           pattern: trimmed.isEmpty || trimmed == "*" ? nil : Data(trimmed.utf8),
                                           type: canFilterByType ? typeFilter : nil, sampleSize: sampleSize)
        isRunning = true
        progress = nil
        task = Task { [weak self] in
            do {
                let report = try await RedisAnalysis.run(options: options, session: session) { progress in
                    Task { @MainActor in
                        guard let self, self.isRunning else { return }
                        self.progress = progress
                    }
                }
                self?.finished(report)
            } catch is CancellationError {
                self?.stopped(nil)
            } catch {
                guard let self else { return }
                if self.connection.noteFailure(error) {
                    self.stopped("The connection was lost, so the analysis stopped.")
                } else {
                    self.stopped(RedisToolError.message(error))
                }
            }
        }
    }

    /// Stops the report being made; nothing is saved.
    func cancel() {
        task?.cancel()
    }

    private func finished(_ report: RedisAnalysisReport) {
        isRunning = false
        progress = nil
        task = nil
        do {
            try store.save(report)
        } catch {
            reportProblem = "The report couldn’t be saved on this Mac: \(OpenConnection.message(error))"
        }
        windowController?.workspace.inspector.tips.add(report.recommendations, to: connection)
        reports = store.summaries(for: connection.id, database: database)
        self.report = report
        showFresh()
    }

    private func stopped(_ problem: String?) {
        isRunning = false
        progress = nil
        task = nil
        self.problem = problem
    }

    // MARK: Opening keys

    /// Opens a key in the Browser of the report's database.
    func openKey(_ name: Data) {
        guard let report else { return }
        windowController?.workspace.revealKey(name, in: connection, database: report.database)
    }

    /// Lists a namespace's keys in the Browser (of one type, when given).
    func openNamespace(_ namespace: RedisAnalysisReport.Namespace, type: RedisKeyType? = nil) {
        guard let report else { return }
        let only = type ?? (namespace.types.count == 1 ? namespace.types.first?.type : nil)
        windowController?.workspace.showKeys(matching: namespace.pattern(delimiter: report.delimiter), type: only, in: connection,
                                             database: report.database)
    }

    // MARK: The tab

    func switchDatabase(to database: Int) {
        cancel()
        self.database = database
        report = nil
        loadReports()
    }

    /// Refresh: reads the saved reports again (another window may have made one).
    func refresh() {
        loadReports()
    }

    func close() {
        task?.cancel()
    }
}

// MARK: What the report shows

/// A type's part of the report, for the charts and their legend.
struct RedisAnalysisTypeSlice: Identifiable {
    /// The type, or nil for every type without a color of its own, together.
    let type: RedisKeyType?
    /// Their names, for "Other types".
    let names: [String]
    let keys: Int
    let memory: Int64

    var id: String { type?.rawValue ?? "other" }
    var title: String { type?.displayName ?? "Other types" }
    var color: Color { type.map(RedisChartColors.color(for:)) ?? RedisChartColors.other }

    /// A report's types in chart order, those without a color of their own together at the end.
    static func slices(of report: RedisAnalysisReport) -> [RedisAnalysisTypeSlice] {
        var slices: [RedisAnalysisTypeSlice] = []
        for summary in report.types.filter({ !RedisChartColors.isOther($0.type) }).sorted(by: { RedisChartColors.rank($0.type) < RedisChartColors.rank($1.type) }) {
            slices.append(RedisAnalysisTypeSlice(type: summary.type, names: [summary.type.displayName], keys: summary.keys, memory: summary.memory))
        }
        let others = report.types.filter { RedisChartColors.isOther($0.type) }
        if !others.isEmpty {
            slices.append(RedisAnalysisTypeSlice(type: nil, names: others.map(\.type.displayName), keys: others.reduce(0) { $0 + $1.keys },
                                                 memory: others.reduce(0) { $0 + $1.memory }))
        }
        return slices
    }
}
