import Foundation

/// Which statements the query history lists.
public struct RedshiftOpsHistoryFilter: Hashable, Sendable {
    /// When they started. Redshift keeps seven days.
    public enum Range: Hashable, Sendable {
        case lastHour, last24Hours, last7Days
        /// From the first time up to the second.
        case between(Date, Date)

        public var title: String {
            switch self {
            case .lastHour: "Last Hour"
            case .last24Hours: "Last 24 Hours"
            case .last7Days: "Last 7 Days"
            case .between: "Between…"
            }
        }

        /// The first start time listed, and the time it stops at (nil for now).
        public func bounds(now: Date) -> (from: Date, to: Date?) {
            switch self {
            case .lastHour: (now.addingTimeInterval(-3_600), nil)
            case .last24Hours: (now.addingTimeInterval(-86_400), nil)
            case .last7Days: (now.addingTimeInterval(-RedshiftOpsHistory.keptFor), nil)
            case .between(let from, let to): (min(from, to), max(from, to))
            }
        }
    }

    public enum Status: String, Hashable, Sendable, CaseIterable {
        case any, running, succeeded, failed, canceled

        public var title: String {
            switch self {
            case .any: "Any Status"
            case .running: "Not Done Yet"
            case .succeeded: "Succeeded"
            case .failed: "Failed"
            case .canceled: "Canceled"
            }
        }
    }

    public var range: Range
    public var status: Status
    /// A user's name, as PG_USER lists it; empty for everyone the signed-in user can see.
    public var user: String
    /// A database's name; empty for all.
    public var database: String
    public var sessionID: Int?
    /// SELECT, INSERT, UPDATE, UNLOAD, COPY, COMMAND, DDL, UTILITY, CTAS or OTHER; empty for all.
    public var queryType: String
    /// Text the statement contains, in any case; empty for any.
    public var text: String
    /// Lists Redshift's own statements too (its maintenance user, rdsdb).
    public var includesSystem: Bool
    /// The most rows read.
    public var limit: Int

    public init(range: Range = .last24Hours, status: Status = .any, user: String = "", database: String = "", sessionID: Int? = nil,
                queryType: String = "", text: String = "", includesSystem: Bool = false, limit: Int = 500) {
        self.range = range
        self.status = status
        self.user = user
        self.database = database
        self.sessionID = sessionID
        self.queryType = queryType
        self.text = text
        self.includesSystem = includesSystem
        self.limit = limit
    }
}

/// The statements users ran, from SYS_QUERY_HISTORY on both deployments: who ran each, where, how it ended, its timings
/// (queue, planning, compiling, lock waits, running and the whole), the rows it returned and whether the result cache
/// answered it. Its text is cut at 4,000 characters; SYS_QUERY_TEXT has the whole statement. A provisioned cluster's
/// STL_QUERY adds the cluster queries a statement ran as, with their WLM queue and times.
///
/// Redshift keeps seven days of it, and shows a regular user only their own statements (dg/SYS_QUERY_HISTORY.html,
/// mgmt/using-query-plan-profiler.html).
public enum RedshiftOpsHistory {
    /// How long Redshift keeps query history: seven days.
    public static let keptFor: TimeInterval = 7 * 86_400

    public static let keptForNote = "Redshift keeps seven days of query history."

    /// SYS_QUERY_HISTORY's kinds of statement.
    public static let queryTypes = ["SELECT", "INSERT", "UPDATE", "UNLOAD", "COPY", "COMMAND", "DDL", "UTILITY", "CTAS", "OTHER"]

    /// Why a filter can't be read.
    public enum FilterProblem: Error, Hashable, Sendable, LocalizedError {
        /// PG_USER lists nobody by the name.
        case unknownUser(String)

        public var errorDescription: String? {
            switch self {
            case .unknownUser(let name): "No user named “\(name)” is listed in PG_USER."
            }
        }
    }

    /// The history for a filter, the newest first, one row more than its limit (to tell that there are more).
    public static func sql(_ filter: RedshiftOpsHistoryFilter, columns: RedshiftOpsQuery.Columns = .full, viewer: RedshiftOpsViewer,
                           now: Date = Date()) throws -> String {
        var conditions: [String] = []
        let bounds = filter.range.bounds(now: now)
        conditions.append("start_time >= " + RedshiftOpsSQL.timestamp(bounds.from))
        if let to = bounds.to { conditions.append("start_time < " + RedshiftOpsSQL.timestamp(to)) }
        switch filter.status {
        case .any: break
        case .running: conditions.append("status IN (\(RedshiftOpsRunning.runningStatusList))")
        case .succeeded: conditions.append("status = " + RedshiftLiterals.string("success"))
        case .failed: conditions.append("status = " + RedshiftLiterals.string("failed"))
        case .canceled: conditions.append("status = " + RedshiftLiterals.string("canceled"))
        }
        let user = filter.user.trimmingCharacters(in: .whitespaces)
        if !user.isEmpty {
            guard let id = viewer.userID(named: user) else { throw FilterProblem.unknownUser(user) }
            conditions.append("user_id = \(id)")
        } else if !filter.includesSystem {
            conditions.append("user_id > 1")
        }
        let database = filter.database.trimmingCharacters(in: .whitespaces)
        if !database.isEmpty { conditions.append("TRIM(database_name) = " + RedshiftLiterals.string(database)) }
        if let session = filter.sessionID { conditions.append("session_id = \(session)") }
        let type = filter.queryType.trimmingCharacters(in: .whitespaces).uppercased()
        if !type.isEmpty { conditions.append("TRIM(query_type) = " + RedshiftLiterals.string(type)) }
        if !filter.text.isEmpty {
            conditions.append("query_text ILIKE " + RedshiftLiterals.likePattern(filter.text, anyBefore: true, anyAfter: true))
        }
        return "SELECT \(RedshiftOpsQuery.selectList(columns)) FROM sys_query_history WHERE " + conditions.joined(separator: " AND ")
            + " ORDER BY start_time DESC LIMIT \(max(1, filter.limit) + 1)"
    }

    /// One read of the history.
    public struct Page: Hashable, Sendable {
        public var filter: RedshiftOpsHistoryFilter
        /// The newest first.
        public var queries: [RedshiftOpsQuery]
        /// There are more than the filter's limit.
        public var hasMore: Bool
        public var viewer: RedshiftOpsViewer
        /// `.basic` when the cluster or workgroup lacks the newer columns.
        public var columns: RedshiftOpsQuery.Columns
        public var readAt: Date
        /// Why nothing could be read, in a sentence: a user the filter names that PG_USER doesn't list.
        public var problem: String

        public init(filter: RedshiftOpsHistoryFilter, queries: [RedshiftOpsQuery] = [], hasMore: Bool = false,
                    viewer: RedshiftOpsViewer = RedshiftOpsViewer(), columns: RedshiftOpsQuery.Columns = .full, readAt: Date = Date(), problem: String = "") {
            self.filter = filter
            self.queries = queries
            self.hasMore = hasMore
            self.viewer = viewer
            self.columns = columns
            self.readAt = readAt
            self.problem = problem
        }

        /// The list may hold only the signed-in user's own statements.
        public var mayBeOwnOnly: Bool {
            viewer.seesOnlyOwnRows(userIDs: queries.map(\.userID), userNames: queries.map(\.user))
        }
    }

    /// Reads the history on one pooled connection to `database` (the session's default when it's empty). `viewer`, when
    /// known from an earlier read, saves reading PG_USER again.
    public static func read(on session: any RelationalSession, filter: RedshiftOpsHistoryFilter, viewer known: RedshiftOpsViewer? = nil,
                            in database: String = "", now: Date = Date()) async throws -> Page {
        try await session.withConnection(to: RedshiftOpsSQL.database(database, on: session)) { connection in
            let viewer: RedshiftOpsViewer
            if let known {
                viewer = known
            } else {
                viewer = RedshiftOpsViewer.viewer(from: try await connection.query(RedshiftOpsViewer.sql))
            }
            let full: String
            let basic: String
            do {
                full = try sql(filter, columns: .full, viewer: viewer, now: now)
                basic = try sql(filter, columns: .basic, viewer: viewer, now: now)
            } catch {
                return Page(filter: filter, viewer: viewer, problem: RedshiftOpsSQL.sentence(error))
            }
            var columns = RedshiftOpsQuery.Columns.full
            let result: RelationalResult
            do {
                result = try await connection.query(full)
            } catch where RedshiftOpsSQL.isMissingColumn(error) {
                columns = .basic
                result = try await connection.query(basic)
            }
            var queries = RedshiftOpsQuery.records(from: result, viewer: viewer)
            let hasMore = queries.count > max(1, filter.limit)
            if hasMore { queries.removeLast(queries.count - max(1, filter.limit)) }
            return Page(filter: filter, queries: queries, hasMore: hasMore, viewer: viewer, columns: columns, readAt: Date())
        }
    }

    /// A statement's whole text: SYS_QUERY_TEXT's when the history's may have been cut (read then, so a short statement
    /// costs no query on Serverless), else the history's.
    public static func fullText(of query: RedshiftOpsQuery, on session: any RelationalSession, in database: String = "") async throws -> String {
        guard query.textMayBeCut, let id = query.queryID else { return query.text }
        let text = try await RedshiftOpsQueryText.read(queryID: id, on: session, in: database)
        return text.count >= query.text.count ? text : query.text
    }

    // MARK: A provisioned cluster's own queries

    /// A query a provisioned cluster ran for a statement, from STL_QUERY with STL_WLM_QUERY's queue and times. One
    /// statement can run as several, numbered in STL's own numbering, which SYS_QUERY_HISTORY's doesn't match.
    public struct ClusterQuery: Hashable, Sendable, Identifiable {
        /// STL_QUERY's `query`: what SVL_QUERY_SUMMARY, STL_EXPLAIN and the other STL views name it by.
        public var query: Int64
        public var processID: Int?
        public var transactionID: Int64?
        public var label: String
        public var startTime: Date?
        public var endTime: Date?
        /// Stopped by the system or canceled, or its client went away before its results came.
        public var wasAborted: Bool
        public var onConcurrencyScaling: Bool
        public var serviceClass: Int?
        public var slotCount: Int?
        /// Microseconds in WLM's queue, and running.
        public var queueTime: Int64?
        public var executionTime: Int64?
        public var priority: String
        public var text: String

        public init(query: Int64, processID: Int? = nil, transactionID: Int64? = nil, label: String = "", startTime: Date? = nil, endTime: Date? = nil,
                    wasAborted: Bool = false, onConcurrencyScaling: Bool = false, serviceClass: Int? = nil, slotCount: Int? = nil,
                    queueTime: Int64? = nil, executionTime: Int64? = nil, priority: String = "", text: String = "") {
            self.query = query
            self.processID = processID
            self.transactionID = transactionID
            self.label = label
            self.startTime = startTime
            self.endTime = endTime
            self.wasAborted = wasAborted
            self.onConcurrencyScaling = onConcurrencyScaling
            self.serviceClass = serviceClass
            self.slotCount = slotCount
            self.queueTime = queueTime
            self.executionTime = executionTime
            self.priority = priority
            self.text = text
        }

        public var id: Int64 { query }
    }

    /// Provisioned clusters: the cluster queries a statement ran as. The two numberings can't be joined, so they're found
    /// by the statement's transaction and session, within its start and end (a second either side); nil when the
    /// statement has no transaction or session.
    public static func clusterQueriesSQL(for query: RedshiftOpsQuery) -> String? {
        guard let xid = query.transactionID, let pid = query.sessionID, let start = query.startTime else { return nil }
        var conditions = ["q.xid = \(xid)", "q.pid = \(pid)", "q.starttime >= " + RedshiftOpsSQL.timestamp(start.addingTimeInterval(-1))]
        if let end = query.endTime, !query.isRunning { conditions.append("q.starttime <= " + RedshiftOpsSQL.timestamp(end.addingTimeInterval(1))) }
        return "SELECT q.query, q.pid, q.xid, q.label, DATE_PART('epoch', q.starttime) AS start_epoch, DATE_PART('epoch', q.endtime) AS end_epoch, "
            + "q.aborted, q.concurrency_scaling_status, w.service_class, w.slot_count, w.total_queue_time, w.total_exec_time, w.query_priority, "
            + "q.querytxt FROM stl_query q LEFT JOIN stl_wlm_query w ON w.userid = q.userid AND w.query = q.query WHERE "
            + conditions.joined(separator: " AND ") + " ORDER BY q.starttime, q.query"
    }

    /// The cluster queries in a result of `clusterQueriesSQL`.
    static func clusterQueries(from result: RelationalResult) -> [ClusterQuery] {
        var seen = Set<Int64>()
        return RedshiftOpsRows(result).all.compactMap { row in
            guard let query = row.int64("query"), seen.insert(query).inserted else { return nil }
            let priority = row.name("query_priority").lowercased()
            return ClusterQuery(
                query: query, processID: row.int("pid"), transactionID: row.int64("xid"), label: row.name("label"), startTime: row.date("start_epoch"),
                endTime: row.date("end_epoch"), wasAborted: (row.int("aborted") ?? 0) != 0, onConcurrencyScaling: row.int("concurrency_scaling_status") == 1,
                serviceClass: row.int("service_class"), slotCount: row.int("slot_count"), queueTime: row.int64("total_queue_time"),
                executionTime: row.int64("total_exec_time"), priority: priority == "n/a" ? "" : priority,
                text: RedshiftOpsQueryText.decoded(row.text("querytxt")))
        }
    }

    /// Reads the cluster queries a statement ran as; empty when it has none to find them by. Provisioned clusters only:
    /// Serverless has no STL views.
    public static func clusterQueries(for query: RedshiftOpsQuery, on session: any RelationalSession, in database: String = "") async throws
        -> [ClusterQuery] {
        guard let sql = clusterQueriesSQL(for: query) else { return [] }
        return clusterQueries(from: try await session.query(sql, in: RedshiftOpsSQL.database(database, on: session)))
    }
}
