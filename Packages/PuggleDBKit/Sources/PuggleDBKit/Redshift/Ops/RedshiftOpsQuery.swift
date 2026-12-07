import Foundation

/// A query as Redshift's query history lists it (SYS_QUERY_HISTORY, one row per statement a user sent, on provisioned
/// clusters and Serverless alike), with what a provisioned cluster adds about one still running (`live`). A statement
/// only STV_RECENTS lists comes with what that view says, and no history number.
///
/// Times are microseconds, as Redshift counts them. The history keeps the first 4,000 characters of a statement
/// (`text`); SYS_QUERY_TEXT has the rest (`RedshiftOpsHistory.fullText`). Its query numbers aren't STL_QUERY's: one
/// statement can run as several child queries there, and the two can't be joined (dg/SYS_QUERY_HISTORY.html).
public struct RedshiftOpsQuery: Hashable, Sendable, Identifiable {
    /// SYS_QUERY_HISTORY's `query_id`; nil for a statement only STV_RECENTS lists.
    public var queryID: Int64?
    /// The session running it (`session_id`, STV_RECENTS' `pid`): what CANCEL and PG_TERMINATE_BACKEND take.
    public var sessionID: Int?
    public var transactionID: Int64?
    public var userID: Int?
    /// The user's name, from PG_USER (or STV_RECENTS); "user 123" when it isn't listed.
    public var user: String
    public var database: String
    /// SELECT, INSERT, UPDATE, UNLOAD, COPY, COMMAND, DDL, UTILITY, CTAS or OTHER.
    public var queryType: String
    /// planning, queued, running, returning, success, failed or canceled, as Redshift writes them.
    public var status: String
    /// The label `SET query_group` gave it; empty for none.
    public var label: String
    public var text: String
    /// The history kept only the statement's first 4,000 characters, or may have: SYS_QUERY_TEXT has the rest.
    public var textMayBeCut: Bool
    public var startTime: Date?
    public var endTime: Date?
    /// Microseconds, as SYS_QUERY_HISTORY counts them.
    public var elapsed: Int64?
    public var queueTime: Int64?
    public var executionTime: Int64?
    public var compileTime: Int64?
    public var planningTime: Int64?
    public var lockWaitTime: Int64?
    public var returnedRows: Int64?
    public var returnedBytes: Int64?
    /// Whether the result cache answered it, so it didn't run.
    public var usedResultCache: Bool?
    /// The query whose cached result answered it; nil when none did.
    public var resultCacheSourceQueryID: Int64?
    public var errorMessage: String
    /// The WLM queue it ran in (provisioned clusters; -1 on Serverless).
    public var serviceClassID: Int?
    public var serviceClassName: String
    /// lowest, low, normal, high or highest (provisioned clusters with automatic WLM).
    public var priority: String
    public var shortQueryAccelerated: Bool?
    /// primary, secondary or primary-scale: the main cluster or a concurrency-scaling one (provisioned clusters).
    public var computeType: String
    /// The usage limits it reached (Serverless's RPU-hour limits and the like); empty for none.
    public var usageLimit: String
    /// What a provisioned cluster's STV views say about it while it runs; nil elsewhere.
    public var live: Live?

    /// What a provisioned cluster's STV views say about a statement while it runs.
    public struct Live: Hashable, Sendable {
        /// STV_RECENTS' `pid`: the number AWS documents for CANCEL on a provisioned cluster.
        public var processID: Int
        /// STV_INFLIGHT's query number (a child query's, in STL's numbering); nil while it waits in a queue.
        public var clusterQueryID: Int64?
        /// STV_WLM_QUERY_STATE's state: Queued, QueuedWaiting, Running, Returning, Evicting…; empty when WLM doesn't
        /// track it.
        public var wlmState: String
        public var serviceClass: Int?
        public var slotCount: Int?
        /// Microseconds in the queue and running, as WLM counts them now.
        public var queueTime: Int64?
        public var executionTime: Int64?
        public var priority: String
        /// The label STV_INFLIGHT shows (the query group, cut at 15 characters).
        public var label: String
        public var isSuspended: Bool
        /// Runs on a concurrency-scaling cluster.
        public var onConcurrencyScaling: Bool

        public init(processID: Int, clusterQueryID: Int64? = nil, wlmState: String = "", serviceClass: Int? = nil, slotCount: Int? = nil,
                    queueTime: Int64? = nil, executionTime: Int64? = nil, priority: String = "", label: String = "", isSuspended: Bool = false,
                    onConcurrencyScaling: Bool = false) {
            self.processID = processID
            self.clusterQueryID = clusterQueryID
            self.wlmState = wlmState
            self.serviceClass = serviceClass
            self.slotCount = slotCount
            self.queueTime = queueTime
            self.executionTime = executionTime
            self.priority = priority
            self.label = label
            self.isSuspended = isSuspended
            self.onConcurrencyScaling = onConcurrencyScaling
        }
    }

    public init(queryID: Int64? = nil, sessionID: Int? = nil, transactionID: Int64? = nil, userID: Int? = nil, user: String = "", database: String = "",
                queryType: String = "", status: String = "success", label: String = "", text: String = "", textMayBeCut: Bool = false,
                startTime: Date? = nil, endTime: Date? = nil,
                elapsed: Int64? = nil, queueTime: Int64? = nil, executionTime: Int64? = nil, compileTime: Int64? = nil, planningTime: Int64? = nil,
                lockWaitTime: Int64? = nil, returnedRows: Int64? = nil, returnedBytes: Int64? = nil, usedResultCache: Bool? = nil,
                resultCacheSourceQueryID: Int64? = nil, errorMessage: String = "", serviceClassID: Int? = nil, serviceClassName: String = "",
                priority: String = "", shortQueryAccelerated: Bool? = nil, computeType: String = "", usageLimit: String = "", live: Live? = nil) {
        self.queryID = queryID
        self.sessionID = sessionID
        self.transactionID = transactionID
        self.userID = userID
        self.user = user
        self.database = database
        self.queryType = queryType
        self.status = status
        self.label = label
        self.text = text
        self.textMayBeCut = textMayBeCut
        self.startTime = startTime
        self.endTime = endTime
        self.elapsed = elapsed
        self.queueTime = queueTime
        self.executionTime = executionTime
        self.compileTime = compileTime
        self.planningTime = planningTime
        self.lockWaitTime = lockWaitTime
        self.returnedRows = returnedRows
        self.returnedBytes = returnedBytes
        self.usedResultCache = usedResultCache
        self.resultCacheSourceQueryID = resultCacheSourceQueryID
        self.errorMessage = errorMessage
        self.serviceClassID = serviceClassID
        self.serviceClassName = serviceClassName
        self.priority = priority
        self.shortQueryAccelerated = shortQueryAccelerated
        self.computeType = computeType
        self.usageLimit = usageLimit
        self.live = live
    }

    /// "q4711" for a history row, "p1073840810" for one only STV_RECENTS lists.
    public var id: String { queryID.map { "q\($0)" } ?? "p\(sessionID ?? live?.processID ?? 0)" }

    /// SYS_QUERY_HISTORY's words for a statement not done yet.
    public static let runningStatuses = ["planning", "queued", "running", "returning"]

    /// Not done yet: planning, queued, running or returning its rows.
    public var isRunning: Bool { Self.runningStatuses.contains(status) }

    public var hasFailed: Bool { status == "failed" }

    public var wasCanceled: Bool { status == "canceled" || status == "cancelled" }

    /// Redshift's own (its maintenance user, rdsdb).
    public var isSystem: Bool { RedshiftOpsViewer.isSystemUser(id: userID, name: user) }

    /// What it's doing, in words: WLM's state while a provisioned cluster tracks it ("Queued", "Running", "Returning
    /// rows", "Restarting"), else the history's status ("Planning", "Succeeded", "Failed", "Canceled").
    public var statusTitle: String {
        if isRunning, let state = live?.wlmState, !state.isEmpty {
            switch state.lowercased() {
            case "queued", "queuedwaiting", "classified": return "Queued"
            case "running": return "Running"
            case "returning": return "Returning rows"
            case "evicting", "evicted": return "Restarting"
            default: return state
            }
        }
        switch status {
        case "planning": return "Planning"
        case "queued": return "Queued"
        case "running": return live?.isSuspended == true ? "Suspended" : "Running"
        case "returning": return "Returning rows"
        case "success": return "Succeeded"
        case "failed": return "Failed"
        case "canceled", "cancelled": return "Canceled"
        default: return status.isEmpty ? "" : status.prefix(1).uppercased() + status.dropFirst()
        }
    }

    /// How long it ran, or has run so far: from its start to `now` while it runs (Redshift may fill in its elapsed time
    /// only once it's done), else its elapsed time, else from its start to its end. Seconds.
    public func elapsedSeconds(now: Date = Date()) -> Double? {
        let recorded = elapsed.map { Double($0) / 1_000_000 }
        if isRunning, let startTime {
            return max(now.timeIntervalSince(startTime), recorded ?? 0, 0)
        }
        if let recorded, recorded > 0 { return recorded }
        guard let startTime, let endTime, endTime >= startTime else { return recorded }
        return endTime.timeIntervalSince(startTime)
    }

    /// Seconds in the queue: WLM's count while a provisioned cluster tracks it, else the history's.
    public var queueSeconds: Double? {
        (live?.queueTime ?? queueTime).map { Double($0) / 1_000_000 }
    }

    /// The statement on one line, its runs of white space as single spaces.
    public var oneLineText: String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

// MARK: Reading the history's rows

extension RedshiftOpsQuery {
    /// Which of SYS_QUERY_HISTORY's columns a reader asks for: all it shows, or only those every cluster and workgroup
    /// has had since the view came (AWS's own examples' columns), for one not yet patched to have the newer ones
    /// (dg/cm_chap_system-tables.html notes that patches keep adding columns).
    public enum Columns: Hashable, Sendable {
        case full, basic
    }

    /// The select list for SYS_QUERY_HISTORY: times as seconds since 1970 (`start_epoch`, `end_epoch`).
    static func selectList(_ columns: Columns) -> String {
        var list = ["query_id", "session_id", "transaction_id", "user_id", "database_name", "query_type", "status", "query_label",
                    "DATE_PART('epoch', start_time) AS start_epoch", "DATE_PART('epoch', end_time) AS end_epoch", "elapsed_time", "queue_time",
                    "execution_time", "returned_rows", "result_cache_hit", "error_message"]
        if columns == .full {
            list += ["compile_time", "planning_time", "lock_wait_time", "returned_bytes", "result_cache_query_id", "service_class_id",
                     "service_class_name", "query_priority", "short_query_accelerated", "compute_type", "usage_limit"]
        }
        return (list + ["query_text"]).joined(separator: ", ")
    }

    /// The names of the columns a select list of `columns` gives, in order.
    public static func columnNames(_ columns: Columns = .full) -> [String] {
        selectList(columns).components(separatedBy: ", ").map { item in
            item.components(separatedBy: " AS ").last ?? item
        }
    }

    /// The length in bytes from which the history's text may have been cut at 4,000.
    static let textCutLength = 3_900

    /// The queries in a result of a select list from `selectList`, users named from `viewer`.
    static func records(from result: RelationalResult, viewer: RedshiftOpsViewer) -> [RedshiftOpsQuery] {
        RedshiftOpsRows(result).all.compactMap { row in
            guard let queryID = row.int64("query_id") else { return nil }
            let userID = row.int("user_id")
            let start = row.date("start_epoch")
            // A statement still running may carry no end yet, or one before its start.
            let end = row.date("end_epoch").flatMap { end in start.map { end >= $0 } ?? true ? end : nil }
            let cacheSource = row.int64("result_cache_query_id")
            // CHAR(4000) holds at most 4,000 bytes; a text near that length may have been cut (blanks at the cut are trimmed).
            let rawText = row.text("query_text")
            return RedshiftOpsQuery(
                queryID: queryID, sessionID: row.int("session_id"), transactionID: row.int64("transaction_id"), userID: userID,
                user: viewer.userName(of: userID), database: row.name("database_name"), queryType: row.name("query_type").uppercased(),
                status: row.name("status").lowercased(), label: row.name("query_label"),
                text: RedshiftOpsQueryText.decoded(rawText), textMayBeCut: rawText.utf8.count >= textCutLength, startTime: start, endTime: end,
                elapsed: row.int64("elapsed_time"),
                queueTime: row.int64("queue_time"), executionTime: row.int64("execution_time"), compileTime: row.int64("compile_time"),
                planningTime: row.int64("planning_time"), lockWaitTime: row.int64("lock_wait_time"), returnedRows: row.int64("returned_rows"),
                returnedBytes: row.int64("returned_bytes"), usedResultCache: row.flag("result_cache_hit"),
                resultCacheSourceQueryID: cacheSource.flatMap { $0 > 0 ? $0 : nil }, errorMessage: row.text("error_message"),
                serviceClassID: row.int("service_class_id"), serviceClassName: row.name("service_class_name"),
                priority: row.name("query_priority").lowercased(), shortQueryAccelerated: row.flag("short_query_accelerated"),
                computeType: row.name("compute_type"), usageLimit: row.name("usage_limit"))
        }
    }
}
