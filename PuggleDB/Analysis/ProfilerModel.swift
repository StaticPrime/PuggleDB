import AppKit
import Observation
import PuggleDBKit

/// The Query Profiler tab: a database's profiler switched on or off, and the operations it recorded, grouped by query
/// (or by the query's shape), with how often each ran and how long it took.
@Observable
final class ProfilerModel {
    enum Level: Int, CaseIterable, Identifiable {
        case off = 0, slow = 1, all = 2
        var id: Self { self }
    }

    enum Window: String, CaseIterable, Identifiable {
        case hour = "The Last Hour"
        case day = "The Last Day"
        case week = "The Last Week"
        case all = "Everything Recorded"
        var id: Self { self }

        var since: Date? {
            switch self {
            case .hour: Date().addingTimeInterval(-3600)
            case .day: Date().addingTimeInterval(-86_400)
            case .week: Date().addingTimeInterval(-7 * 86_400)
            case .all: nil
            }
        }
    }

    enum Order: String, CaseIterable, Identifiable {
        case recent = "Most Recent"
        case count = "Count"
        case total = "Total Time"
        case average = "Average Time"
        case maximum = "Longest"
        var id: Self { self }
    }

    let database: String
    let connection: OpenConnection
    let session: any MongoSession
    @ObservationIgnored private let app: AppModel
    private(set) var status: ProfilerStatus?
    var level: Level = .off
    var slowMS = 100
    var grouping: ProfiledQueryGroup.Grouping = .shape
    var order: Order = .recent
    var window: Window = .day
    /// Only this collection's operations, when set.
    var collection: String?
    private(set) var operations: [ProfiledOperation] = []
    var selectedGroupID: String?
    var selectedOperationID: String?
    private(set) var isLoading = false
    var notice: (text: String, isError: Bool)?
    @ObservationIgnored weak var hostWindow: NSWindow?

    init(database: String, connection: OpenConnection, session: any MongoSession, app: AppModel, collection: String? = nil) {
        self.database = database
        self.connection = connection
        self.session = session
        self.app = app
        self.collection = collection
    }

    var isReadOnly: Bool { connection.isReadOnly }

    var groups: [ProfiledQueryGroup] {
        let groups = ProfiledQueryGroup.group(operations, by: grouping)
        switch order {
        case .recent: return groups
        case .count: return groups.sorted { $0.count > $1.count }
        case .total: return groups.sorted { $0.totalMS > $1.totalMS }
        case .average: return groups.sorted { $0.averageMS > $1.averageMS }
        case .maximum: return groups.sorted { $0.maximumMS > $1.maximumMS }
        }
    }

    var selectedGroup: ProfiledQueryGroup? { groups.first { $0.id == selectedGroupID } }

    var selectedOperation: ProfiledOperation? {
        selectedGroup?.operations.first { $0.id == selectedOperationID } ?? selectedGroup?.operations.first
    }

    var collectionNames: [String] {
        (connection.database(database)?.collections ?? []).filter { !$0.isSystem }.map(\.name)
    }

    // MARK: Loading

    func load() {
        isLoading = true
        let session = session
        let database = database
        let collection = collection
        let since = window.since
        Task {
            defer { isLoading = false }
            do {
                let status = try await session.profilerStatus(of: database)
                self.status = status
                level = Level(rawValue: status.level) ?? .off
                slowMS = status.slowMS
                operations = try await session.profiledOperations(in: database, collection: collection, since: since)
                if selectedGroup == nil { selectedGroupID = groups.first?.id }
            } catch {
                notice = (OpenConnection.message(error), true)
            }
        }
    }

    /// Switches the profiler as chosen: off, operations slower than `slowMS`, or every operation.
    func applyLevel() {
        guard !isReadOnly else { return }
        let session = session
        let database = database
        let wanted = ProfilerStatus(level: level.rawValue, slowMS: slowMS, sampleRate: status?.sampleRate ?? 1, filter: status?.filter)
        Task {
            do {
                try await session.setProfiler(wanted, of: database)
                let text = switch level {
                case .off: "The profiler is off. What it recorded can still be read here."
                case .slow: "The profiler records operations slower than \(slowMS) ms."
                case .all: "The profiler records every operation. Turn it back off when you’re done: it slows the server."
                }
                notice = (text, false)
                load()
            } catch {
                notice = (OpenConnection.message(error), true)
                load()
            }
        }
    }

    // MARK: Opening a query

    func open(_ operation: ProfiledOperation, explaining: Bool = false) {
        guard let query = operation.query else { return }
        switch query {
        case .find(let namespace, let spec):
            let model = connection.workspace?.openCollection(namespace, in: connection)
            model?.run(find: spec)
            if explaining { model?.explain() }
        case .aggregate(let namespace, let pipeline, let options):
            let model = connection.workspace?.openAggregation(namespace, in: connection,
                                                              query: AggregationQuery(stages: pipeline.map(PipelineStage.init(document:)), options: options))
            if explaining { model?.explain() } else { model?.run() }
        }
    }

    func openInShell(_ operation: ProfiledOperation) {
        guard let query = operation.query else { return }
        connection.workspace?.openShell(in: connection, database: database, script: QueryCode.generate(query, language: .shell))
    }

    func showJSON(_ operation: ProfiledOperation) {
        JSONSheet.show(title: "Profiled \(operation.operation)", document: operation.document, over: hostWindow)
    }
}
