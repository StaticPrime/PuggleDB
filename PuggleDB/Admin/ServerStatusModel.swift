import AppKit
import Observation
import PuggleDBKit

/// The Server Status tab: live charts drawn from `serverStatus` every few seconds, the operations running now (with
/// Kill), and the server's own descriptions of itself.
@Observable
final class ServerStatusModel {
    enum Pane: String, CaseIterable, Identifiable {
        case charts = "Charts"
        case operations = "Current Operations"
        case info = "Server Info"
        var id: Self { self }
    }

    /// The charts that can be shown.
    enum Chart: String, CaseIterable, Identifiable {
        case operations = "Operations per Second"
        case connections = "Connections"
        case network = "Network Traffic"
        case requests = "Network Requests"
        case memory = "Memory"
        case queue = "Waiting for Locks"
        case clients = "Active Clients"
        case cache = "Cache"
        var id: Self { self }

        var unit: String {
            switch self {
            case .operations, .requests: "per second"
            case .connections, .queue, .clients: "now"
            case .network: "bytes per second"
            case .memory: "MiB"
            case .cache: "bytes"
            }
        }
    }

    /// One value of one line at one time.
    struct Point: Identifiable, Hashable {
        let time: Date
        let series: String
        let value: Double
        var id: String { "\(time.timeIntervalSince1970)|\(series)" }
    }

    enum Info: String, CaseIterable, Identifiable {
        case overview = "Overview"
        case serverStatus = "Server Status"
        case buildInfo = "Build Info"
        case hostInfo = "Host Info"
        case commandLine = "Command Line Options"
        case replicaSet = "Replica Set Status"
        var id: Self { self }
    }

    static let intervals: [Double] = [1, 2, 5, 10]
    /// How many samples the charts keep: ten minutes at the shortest interval.
    static let keptSamples = 600

    let connection: OpenConnection
    let session: any MongoSession
    var pane: Pane
    // Charts
    private(set) var latest: ServerStatusSample?
    private(set) var points: [Chart: [Point]] = [:]
    var interval: Double = 2 { didSet { restartPolling() } }
    var isPaused = false
    var hiddenCharts: Set<Chart> = []
    private(set) var chartProblem: String?
    @ObservationIgnored private var previous: ServerStatusSample?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    // Current operations
    private(set) var operations: [CurrentOperation] = []
    private(set) var operationsAreOwnOnly = false
    var filter = CurrentOperationFilter()
    var slowerThan = 0
    var autoRefreshesOperations = true
    var selectedOperations: Set<String> = []
    private(set) var isLoadingOperations = false
    var operationsNotice: (text: String, isError: Bool)?
    @ObservationIgnored private var operationsTask: Task<Void, Never>?
    // Info
    var info: Info = .overview
    private(set) var infoDocuments: [Info: BSONDocument] = [:]
    private(set) var infoProblems: [Info: String] = [:]
    @ObservationIgnored weak var hostWindow: NSWindow?

    init(connection: OpenConnection, session: any MongoSession, pane: Pane = .charts, namespace: String? = nil) {
        self.connection = connection
        self.session = session
        self.pane = pane
        filter.namespace = namespace
    }

    var isReadOnly: Bool { connection.isReadOnly }

    // MARK: Charts

    func start() {
        restartPolling()
        loadInfo(.buildInfo)
        loadInfo(.hostInfo)
    }

    private func restartPolling() {
        pollTask?.cancel()
        let interval = interval
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if !isPaused { await sample() }
                if pane == .operations, autoRefreshesOperations { await loadOperations() }
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    private func sample() async {
        do {
            let sample = try await session.serverStatusSample()
            chartProblem = nil
            record(sample)
        } catch is CancellationError {
        } catch {
            chartProblem = OpenConnection.message(error)
        }
    }

    /// Adds a sample's values to the charts: gauges as they are, counters as rates since the sample before.
    func record(_ sample: ServerStatusSample) {
        let time = sample.time
        var new: [Chart: [Point]] = [:]
        func add(_ chart: Chart, _ series: String, _ value: Double?) {
            guard let value else { return }
            new[chart, default: []].append(Point(time: time, series: series, value: value))
        }
        if let previous, let rates = ServerStatusRates(from: previous, to: sample) {
            add(.operations, "insert", rates.insert)
            add(.operations, "query", rates.query)
            add(.operations, "update", rates.update)
            add(.operations, "delete", rates.delete)
            add(.operations, "getmore", rates.getmore)
            add(.operations, "command", rates.command)
            add(.network, "in", rates.bytesInPerSecond)
            add(.network, "out", rates.bytesOutPerSecond)
            add(.requests, "requests", rates.requestsPerSecond)
        }
        add(.connections, "current", Double(sample.currentConnections))
        add(.connections, "active", sample.activeConnections.map(Double.init))
        add(.memory, "resident", sample.residentMemoryMB.map(Double.init))
        add(.memory, "virtual", sample.virtualMemoryMB.map(Double.init))
        add(.queue, "readers", sample.queuedReaders.map(Double.init))
        add(.queue, "writers", sample.queuedWriters.map(Double.init))
        add(.clients, "readers", sample.activeReaders.map(Double.init))
        add(.clients, "writers", sample.activeWriters.map(Double.init))
        add(.cache, "in the cache", sample.cacheBytes.map(Double.init))
        add(.cache, "size", sample.cacheMaximumBytes.map(Double.init))
        for (chart, values) in new {
            var all = points[chart, default: []] + values
            let series = Set(all.map(\.series)).count
            if all.count > Self.keptSamples * max(series, 1) { all.removeFirst(all.count - Self.keptSamples * max(series, 1)) }
            points[chart] = all
        }
        previous = sample
        latest = sample
    }

    /// The charts that have something to draw.
    var availableCharts: [Chart] {
        Chart.allCases.filter { !(points[$0] ?? []).isEmpty || ($0 == .operations && latest != nil) }
    }

    var shownCharts: [Chart] { availableCharts.filter { !hiddenCharts.contains($0) } }

    // MARK: Current operations

    func loadOperations() async {
        isLoadingOperations = true
        defer { isLoadingOperations = false }
        var filter = filter
        filter.minimumSeconds = slowerThan > 0 ? slowerThan : nil
        do {
            let report = try await session.currentOperationsReport(filter)
            operations = report.operations
            // Only the user's own because the server refused the rest (not because they asked).
            operationsAreOwnOnly = report.onlyOwn && !filter.ownOnly
            selectedOperations = selectedOperations.intersection(Set(operations.map(\.id)))
            if operationsNotice?.isError == true { operationsNotice = nil }
        } catch is CancellationError {
        } catch {
            operationsNotice = (OpenConnection.message(error), true)
        }
    }

    func refreshOperations() {
        operationsTask?.cancel()
        operationsTask = Task { await loadOperations() }
    }

    var selectedOperationEntries: [CurrentOperation] { operations.filter { selectedOperations.contains($0.id) && $0.opid != nil } }

    func killSelected() {
        let chosen = selectedOperationEntries
        guard !chosen.isEmpty, !isReadOnly else { return }
        Task {
            let title = chosen.count == 1 ? "Kill operation \(chosen[0].id)?" : "Kill \(chosen.count) operations?"
            let detail = chosen.count == 1 ? "\(chosen[0].operation) on \(chosen[0].namespace ?? "the server"). " : ""
            guard await ask(title, detail + "The server stops it at its next chance; a write may be left part-done.", action: "Kill",
                            destructive: true, over: hostWindow) else { return }
            var failures: [String] = []
            for operation in chosen {
                guard let opid = operation.opid else { continue }
                do { try await session.killOperation(opid) } catch { failures.append(OpenConnection.message(error)) }
            }
            operationsNotice = failures.isEmpty ? (chosen.count == 1 ? "Asked the server to stop the operation." : "Asked the server to stop \(chosen.count) operations.", false)
                : (failures.joined(separator: "\n"), true)
            await loadOperations()
        }
    }

    func showJSON(_ operation: CurrentOperation) {
        JSONSheet.show(title: "Operation \(operation.id)", document: operation.document, over: hostWindow)
    }

    // MARK: Info

    func loadInfo(_ which: Info) {
        guard which != .overview else { return }
        let session = session
        Task {
            do {
                let document: BSONDocument? = switch which {
                case .overview: nil
                case .serverStatus: try await session.serverStatus()
                case .buildInfo: try await session.buildInfo()
                case .hostInfo: try await session.hostInfo()
                case .commandLine: try await session.commandLineOptions()
                case .replicaSet: try await session.replicaSetStatus()
                }
                if let document {
                    infoDocuments[which] = document
                    infoProblems[which] = nil
                } else {
                    infoProblems[which] = "This server isn’t a member of a replica set."
                }
            } catch {
                infoProblems[which] = OpenConnection.message(error)
            }
        }
    }

    func close() {
        pollTask?.cancel()
        operationsTask?.cancel()
    }
}
