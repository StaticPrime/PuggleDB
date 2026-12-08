import Foundation

/// What a wait on a table waits for.
public enum DynamoDBTableGoal: Hashable, Sendable {
    /// The table and everything in it ACTIVE: its status, every global index (made, filled and not being deleted),
    /// warm throughput, the encryption key and every replica.
    case active
    /// The table gone (DescribeTable no longer finds it), after DeleteTable.
    case gone
}

/// Where a wait on a table is, after each DescribeTable.
public struct DynamoDBTableProgress: Hashable, Sendable {
    public var tableName: String
    public var goal: DynamoDBTableGoal
    /// The table's status as last read; nil while DynamoDB doesn't find it (just made, or gone).
    public var tableStatus: String?
    /// What isn't ACTIVE yet, in words ("the table is CREATING", "the index “by-status” is filling from the table");
    /// empty once the goal is met.
    public var waitingFor: [String]
    /// How long it has waited.
    public var elapsed: TimeInterval
    /// How many times it has asked.
    public var reads: Int
    /// The table as last read.
    public var description: DynamoDBTableDescription?
    public var isDone: Bool

    /// A line for people: "The table is CREATING · 4 s", "The index “by-status” is filling from the table · 2 min",
    /// "Done after 12 s".
    public var summary: String {
        let time = Self.duration(elapsed)
        if isDone { return "Done after " + time + "." }
        guard let first = waitingFor.first else { return "Waiting · " + time }
        let more = waitingFor.count > 1 ? " (and \(waitingFor.count - 1) more)" : ""
        return first.prefix(1).uppercased() + first.dropFirst() + more + " · " + time
    }

    /// "4 s", "2 min 5 s", "1 h 3 min".
    public static func duration(_ seconds: TimeInterval) -> String {
        let whole = Int(max(0, seconds).rounded())
        if whole < 60 { return "\(whole) s" }
        if whole < 3_600 { return "\(whole / 60) min" + (whole % 60 == 0 ? "" : " \(whole % 60) s") }
        return "\(whole / 3_600) h" + ((whole % 3_600) / 60 == 0 ? "" : " \((whole % 3_600) / 60) min")
    }
}

/// Waits out a table's statuses after a change: CREATING after CreateTable, UPDATING and an index's set-up and filling
/// (backfilling) after UpdateTable, DELETING until the table is gone after DeleteTable. It reads the table with
/// DescribeTable at a pace that slows as the wait goes on (1 s at first, then up to every 10 s), hands each reading to
/// `progress`, and stops when the goal is met, when DescribeTable fails, or when its task is cancelled (which stops only
/// the waiting: DynamoDB carries on).
///
/// DescribeTable may not find a table for a moment after CreateTable (its metadata is eventually consistent): a wait
/// for ACTIVE keeps asking for `appearanceGrace` before it says the table isn't there.
public struct DynamoDBTableWaiter: Sendable {
    public let client: DynamoDBClient
    /// The waits between reads, the last one repeated.
    public var intervals: [Duration] = [.seconds(1), .seconds(1), .seconds(2), .seconds(2), .seconds(3), .seconds(5), .seconds(10)]
    /// How long a table just made may be missing from DescribeTable.
    public var appearanceGrace: TimeInterval = 30
    /// Waits between reads; tests skip them.
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    /// The time; tests set it.
    var now: @Sendable () -> Date = { Date() }

    public init(client: DynamoDBClient) {
        self.client = client
    }

    /// Waits until `goal` is met. Returns the table as last read (nil once it's gone). Throws `DynamoDBError` when
    /// DescribeTable fails (ResourceNotFoundException, for ACTIVE, once the grace is over) and `CancellationError` when
    /// the task is cancelled.
    @discardableResult
    public func wait(for tableName: String, until goal: DynamoDBTableGoal,
                     progress: @escaping @Sendable (DynamoDBTableProgress) async -> Void = { _ in }) async throws -> DynamoDBTableDescription? {
        let start = now()
        var reads = 0
        var last: DynamoDBTableDescription?
        while true {
            try Task.checkCancellation()
            reads += 1
            var report = DynamoDBTableProgress(tableName: tableName, goal: goal, tableStatus: nil, waitingFor: [], elapsed: 0, reads: reads,
                                               description: nil, isDone: false)
            do {
                let table = try await client.send(DynamoDBDescribeTableRequest(tableName: tableName))
                last = table
                report.description = table
                report.tableStatus = table.tableStatus
                switch goal {
                case .active:
                    if Self.neverActive.contains(table.tableStatus) {
                        throw DynamoDBError(code: DynamoDBError.ownPrefix + "NotBecomingActive",
                                            message: "“\(tableName)” is \(table.tableStatus), so it won’t become ACTIVE by itself.",
                                            operation: DynamoDBDescribeTableRequest.operation)
                    }
                    report.waitingFor = Self.waitingFor(table)
                    report.isDone = report.waitingFor.isEmpty
                case .gone:
                    report.waitingFor = ["the table is " + (table.tableStatus.isEmpty ? "still there" : table.tableStatus)]
                }
            } catch let error as DynamoDBError where error.isNotFound {
                switch goal {
                case .gone:
                    report.isDone = true
                    last = nil
                case .active:
                    guard now().timeIntervalSince(start) < appearanceGrace else { throw error }
                    report.waitingFor = ["DynamoDB doesn’t list the table yet"]
                }
            }
            report.elapsed = now().timeIntervalSince(start)
            await progress(report)
            if report.isDone { return last }
            try await sleep(intervals[min(reads - 1, intervals.count - 1)])
        }
    }

    /// Statuses a table doesn't leave for ACTIVE on its own: a wait for ACTIVE ends with an error on them.
    static let neverActive: Set<String> = ["DELETING", "ARCHIVING", "ARCHIVED", "INACCESSIBLE_ENCRYPTION_CREDENTIALS"]

    /// What in a table isn't ACTIVE yet, in words: the table's status, each global index being set up, filled, changed or
    /// deleted, warm throughput being raised, the encryption key being switched, and each replica not yet ACTIVE.
    public static func waitingFor(_ table: DynamoDBTableDescription) -> [String] {
        var waiting: [String] = []
        if table.tableStatus != "ACTIVE" { waiting.append("the table is " + (table.tableStatus.isEmpty ? "not ACTIVE yet" : table.tableStatus)) }
        let settings = DynamoDBTableSettings(table)
        for index in settings.indexes {
            switch index.status {
            case "ACTIVE", "": break
            case "CREATING": waiting.append("the index “\(index.name)” is " + (index.isBackfilling ? "filling from the table" : "being set up"))
            case "DELETING": waiting.append("the index “\(index.name)” is being deleted")
            default: waiting.append("the index “\(index.name)” is \(index.status)")
            }
            if index.warmThroughputStatus == "UPDATING" { waiting.append("the index “\(index.name)”’s warm throughput is being raised") }
        }
        if settings.warmThroughputStatus == "UPDATING" { waiting.append("warm throughput is being raised") }
        if let status = settings.encryption?.status, status == "UPDATING" || status == "ENABLING" { waiting.append("the encryption key is being switched") }
        for replica in settings.replicas where replica.status != "ACTIVE" {
            let progress = replica.percentProgress.map { " (\($0)%)" } ?? ""
            waiting.append("the replica in \(replica.region) is \(replica.status)" + progress)
        }
        return waiting
    }
}
