import Foundation

/// A session signed in to the cluster or workgroup: STV_SESSIONS' row on a provisioned cluster, SYS_SESSION_HISTORY's
/// active one on Serverless (or where STV_SESSIONS can't be read).
public struct RedshiftOpsSession: Hashable, Sendable, Identifiable {
    /// The session's process ID: what PG_TERMINATE_BACKEND takes, and what SYS_QUERY_HISTORY calls `session_id`.
    public var sessionID: Int
    public var userID: Int?
    public var user: String
    public var database: String
    /// active, timed out or closed, as SYS_SESSION_HISTORY writes them; active for STV_SESSIONS' rows.
    public var status: String
    public var startTime: Date?
    /// Seconds the session may sit idle before Redshift ends it; 0 for no limit.
    public var idleTimeout: Int?

    public init(sessionID: Int, userID: Int? = nil, user: String = "", database: String = "", status: String = "active", startTime: Date? = nil,
                idleTimeout: Int? = nil) {
        self.sessionID = sessionID
        self.userID = userID
        self.user = user
        self.database = database
        self.status = status
        self.startTime = startTime
        self.idleTimeout = idleTimeout
    }

    public var id: Int { sessionID }

    /// Redshift's own (its maintenance user, rdsdb).
    public var isSystem: Bool { RedshiftOpsViewer.isSystemUser(id: userID, name: user) }
}

/// What's running on a cluster or workgroup: the statements not done yet and the sessions signed in, read on demand.
///
/// **Both deployments** read SYS_QUERY_HISTORY's rows whose status is planning, queued, running or returning, and
/// SYS_SESSION_HISTORY's active sessions. **A provisioned cluster** adds what its STV views say about the same work:
/// STV_RECENTS (the process ID CANCEL takes there), STV_INFLIGHT (the cluster's query number, the label, suspension and
/// concurrency scaling) and STV_WLM_QUERY_STATE (WLM's queue, state, slots and times), and lists sessions from
/// STV_SESSIONS. A statement STV_RECENTS lists that the history doesn't yet is listed too. The STV family doesn't exist
/// on Serverless (dg/serverless_views-monitoring.html).
///
/// **Serverless bills every query**, so nothing here reads on its own: a tool reads when it opens and when the person
/// refreshes (`RedshiftOpsRefresh`). The statements of one read go on one pooled connection, whose own session is left
/// out of the queries (it's the read itself) and named in `readerSessionID`.
public enum RedshiftOpsRunning {
    /// SYS_QUERY_HISTORY's statements not done yet, oldest first, with the columns `columns` asks for.
    public static func queriesSQL(_ columns: RedshiftOpsQuery.Columns = .full) -> String {
        "SELECT \(RedshiftOpsQuery.selectList(columns)) FROM sys_query_history WHERE status IN (\(runningStatusList)) ORDER BY start_time"
    }

    /// The statuses of statements not done yet, as SQL literals.
    static var runningStatusList: String {
        RedshiftOpsQuery.runningStatuses.map(RedshiftLiterals.string).joined(separator: ", ")
    }

    /// Provisioned clusters: the statements STV_RECENTS shows running, with STV_INFLIGHT's facts about each (one row per
    /// slice there, hence DISTINCT). A statement waiting in a WLM queue isn't in STV_INFLIGHT yet, so its query number
    /// and transaction come back NULL (dg/r_STV_RECENTS.html).
    public static var clusterStatementsSQL: String {
        "SELECT r.pid, r.userid, r.user_name, r.db_name, DATE_PART('epoch', r.starttime) AS start_epoch, r.duration, r.query AS query_text, "
            + "i.query, i.xid, i.label, i.suspended, i.concurrency_scaling_status FROM stv_recents r LEFT JOIN (SELECT DISTINCT pid, query, xid, "
            + "label, suspended, concurrency_scaling_status FROM stv_inflight) i ON i.pid = r.pid WHERE r.status = \(RedshiftLiterals.string("Running")) "
            + "ORDER BY r.starttime"
    }

    /// Both deployments: the sessions SYS_SESSION_HISTORY shows active, oldest first.
    public static var historySessionsSQL: String {
        "SELECT session_id, user_id, database_name, status, session_timeout, DATE_PART('epoch', start_time) AS start_epoch "
            + "FROM sys_session_history WHERE status = \(RedshiftLiterals.string("active")) ORDER BY start_time"
    }

    /// Provisioned clusters: the sessions STV_SESSIONS lists, oldest first. Its process column is `process`.
    public static let clusterSessionsSQL =
        "SELECT process, user_name, db_name, timeout_sec, DATE_PART('epoch', starttime) AS start_epoch FROM stv_sessions ORDER BY starttime"

    /// One read of what's running.
    public struct Snapshot: Hashable, Sendable {
        public var deployment: RedshiftDeployment
        /// Statements not done yet, the longest running first.
        public var queries: [RedshiftOpsQuery]
        public var sessions: [RedshiftOpsSession]
        public var viewer: RedshiftOpsViewer
        /// The session that read the lists: left out of the queries, kept in the sessions.
        public var readerSessionID: Int?
        public var readAt: Date
        /// What couldn't be read, a sentence each: "STV_RECENTS couldn’t be read: …".
        public var problems: [String]
        /// The sessions couldn't be read at all.
        public var sessionsFailed: Bool

        public init(deployment: RedshiftDeployment, queries: [RedshiftOpsQuery] = [], sessions: [RedshiftOpsSession] = [],
                    viewer: RedshiftOpsViewer = RedshiftOpsViewer(), readerSessionID: Int? = nil, readAt: Date = Date(), problems: [String] = [],
                    sessionsFailed: Bool = false) {
            self.deployment = deployment
            self.queries = queries
            self.sessions = sessions
            self.viewer = viewer
            self.readerSessionID = readerSessionID
            self.readAt = readAt
            self.problems = problems
            self.sessionsFailed = sessionsFailed
        }

        /// The queries may be only the signed-in user's own: say so, rather than let an empty list read as nothing
        /// running.
        public var queriesMayBeOwnOnly: Bool {
            viewer.seesOnlyOwnRows(userIDs: queries.map(\.userID), userNames: queries.map(\.user))
        }

        public var sessionsMayBeOwnOnly: Bool {
            viewer.seesOnlyOwnRows(userIDs: sessions.map(\.userID), userNames: sessions.map(\.user))
        }

        /// The statements a session is running.
        public func queries(inSession id: Int) -> [RedshiftOpsQuery] {
            queries.filter { $0.sessionID == id || $0.live?.processID == id }
        }

        public func session(_ id: Int) -> RedshiftOpsSession? {
            sessions.first { $0.sessionID == id }
        }
    }

    /// Reads what's running, on one pooled connection to `database` (the session's default when it's empty). `viewer` is
    /// who's looking, when it's known from an earlier read; it's read again when it isn't, and when a user it doesn't name
    /// shows up. Throws when the running statements can't be read at all; anything else that fails is named in the
    /// snapshot's problems.
    public static func read(on session: any RelationalSession, deployment: RedshiftDeployment, viewer known: RedshiftOpsViewer? = nil,
                            in database: String = "") async throws -> Snapshot {
        try await session.withConnection(to: RedshiftOpsSQL.database(database, on: session)) { connection in
            try await read(on: connection, deployment: deployment, viewer: known)
        }
    }

    /// Reads what's running on `connection` (see `read(on:deployment:viewer:in:)`).
    public static func read(on connection: any RelationalConnection, deployment: RedshiftDeployment,
                            viewer known: RedshiftOpsViewer? = nil) async throws -> Snapshot {
        let reader = (connection as? any RedshiftConnection).map { Int($0.processID) }
        var viewer: RedshiftOpsViewer
        if let known {
            viewer = known
        } else {
            viewer = RedshiftOpsViewer.viewer(from: try await connection.query(RedshiftOpsViewer.sql))
        }
        var problems: [String] = []

        let history = try await RedshiftOpsSQL.queryFallingBack(on: connection, full: queriesSQL(.full), basic: queriesSQL(.basic))
        var cluster: [ClusterStatement] = []
        var wlm: [RedshiftOpsWorkload.QueuedQuery] = []
        var sessions: [RedshiftOpsSession] = []
        var sessionsFailed = false

        if deployment == .provisioned {
            do {
                cluster = ClusterStatement.records(from: try await connection.query(clusterStatementsSQL))
            } catch {
                problems.append("STV_RECENTS couldn’t be read: " + RedshiftOpsSQL.sentence(error))
            }
            do {
                wlm = RedshiftOpsWorkload.QueuedQuery.records(from: try await connection.query(RedshiftOpsWorkload.queryStateSQL))
            } catch {
                problems.append("STV_WLM_QUERY_STATE couldn’t be read: " + RedshiftOpsSQL.sentence(error))
            }
            do {
                sessions = clusterSessions(from: try await connection.query(clusterSessionsSQL), viewer: viewer)
            } catch {
                problems.append("STV_SESSIONS couldn’t be read, so the sessions come from SYS_SESSION_HISTORY: " + RedshiftOpsSQL.sentence(error))
                sessionsFailed = true
            }
        }
        if deployment == .serverless || sessionsFailed {
            do {
                sessions = historySessions(from: try await connection.query(historySessionsSQL), viewer: viewer)
                sessionsFailed = false
            } catch {
                problems.append("SYS_SESSION_HISTORY couldn’t be read: " + RedshiftOpsSQL.sentence(error))
                sessionsFailed = true
            }
        }

        // A user created since the viewer was read shows up as a number: read the names again, once.
        let historyUsers = RedshiftOpsRows(history).all.compactMap { $0.int("user_id") }
        if known != nil, (historyUsers + sessions.compactMap(\.userID)).contains(where: { viewer.userNames[$0] == nil }) {
            if let fresh = try? await connection.query(RedshiftOpsViewer.sql) {
                viewer = RedshiftOpsViewer.viewer(from: fresh)
                sessions = sessions.map { session in
                    var named = session
                    if let id = session.userID, session.user.isEmpty || session.user == "user \(id)" { named.user = viewer.userName(of: id) }
                    return named
                }
            }
        }

        let queries = merge(history: RedshiftOpsQuery.records(from: history, viewer: viewer), cluster: cluster, wlm: wlm, viewer: viewer,
                            readerSessionID: reader)
        return Snapshot(deployment: deployment, queries: queries, sessions: sessions, viewer: viewer, readerSessionID: reader, readAt: Date(),
                        problems: problems, sessionsFailed: sessionsFailed)
    }

    // MARK: Putting the views together

    /// A statement STV_RECENTS shows running, with what STV_INFLIGHT says about it.
    struct ClusterStatement: Hashable, Sendable {
        var processID: Int
        var userID: Int?
        var user: String
        var database: String
        var startTime: Date?
        var text: String
        var clusterQueryID: Int64?
        var transactionID: Int64?
        var label: String
        var isSuspended: Bool
        var onConcurrencyScaling: Bool

        static func records(from result: RelationalResult) -> [ClusterStatement] {
            var seen: [Int: Int] = [:]
            var records: [ClusterStatement] = []
            for row in RedshiftOpsRows(result).all {
                guard let pid = row.int("pid"), pid > 0 else { continue }
                let statement = ClusterStatement(
                    processID: pid, userID: row.int("userid"), user: row.name("user_name"), database: row.name("db_name"),
                    startTime: row.date("start_epoch"), text: RedshiftOpsQueryText.decoded(row.text("query_text")),
                    clusterQueryID: row.int64("query"), transactionID: row.int64("xid"), label: row.name("label"),
                    isSuspended: (row.int("suspended") ?? 0) != 0, onConcurrencyScaling: row.int("concurrency_scaling_status") == 1)
                // One row per process: the join gives one per query a process has in flight; keep the latest.
                if let index = seen[pid] {
                    if (statement.clusterQueryID ?? -1) > (records[index].clusterQueryID ?? -1) { records[index] = statement }
                } else {
                    seen[pid] = records.count
                    records.append(statement)
                }
            }
            return records
        }
    }

    /// The history's running statements with what a provisioned cluster's STV views say about each, and the statements
    /// only STV_RECENTS lists; the reader's own session left out. The history and STV_RECENTS name a session by the same
    /// process ID, and WLM tracks a statement by the cluster's query number (once it runs) or its transaction.
    static func merge(history: [RedshiftOpsQuery], cluster: [ClusterStatement], wlm: [RedshiftOpsWorkload.QueuedQuery], viewer: RedshiftOpsViewer,
                      readerSessionID: Int?) -> [RedshiftOpsQuery] {
        var clusterByProcess: [Int: ClusterStatement] = [:]
        for statement in cluster where clusterByProcess[statement.processID] == nil { clusterByProcess[statement.processID] = statement }
        var wlmByQuery: [Int64: RedshiftOpsWorkload.QueuedQuery] = [:]
        var wlmByTransaction: [Int64: RedshiftOpsWorkload.QueuedQuery] = [:]
        for entry in wlm {
            if let query = entry.clusterQueryID, wlmByQuery[query] == nil || wlmByQuery[query]?.isDone == true { wlmByQuery[query] = entry }
            if let xid = entry.transactionID, wlmByTransaction[xid] == nil || wlmByTransaction[xid]?.isDone == true {
                wlmByTransaction[xid] = entry
            }
        }

        func live(_ statement: ClusterStatement?, processID: Int, transactionID: Int64?) -> RedshiftOpsQuery.Live? {
            let entry = statement?.clusterQueryID.flatMap { wlmByQuery[$0] }
                ?? (statement?.transactionID ?? transactionID).flatMap { wlmByTransaction[$0] }
            guard statement != nil || entry != nil else { return nil }
            return RedshiftOpsQuery.Live(
                processID: statement?.processID ?? processID, clusterQueryID: statement?.clusterQueryID ?? entry?.clusterQueryID,
                wlmState: entry?.state ?? "", serviceClass: entry?.serviceClass, slotCount: entry?.slotCount, queueTime: entry?.queueTime,
                executionTime: entry?.executionTime, priority: entry?.priority ?? "", label: statement?.label ?? "",
                isSuspended: statement?.isSuspended ?? false, onConcurrencyScaling: statement?.onConcurrencyScaling ?? false)
        }

        var queries: [RedshiftOpsQuery] = []
        var matched = Set<Int>()
        let historyTransactions = Set(history.compactMap(\.transactionID))
        for var query in history where query.sessionID == nil || query.sessionID != readerSessionID {
            if query.isRunning, let sessionID = query.sessionID {
                let statement = clusterByProcess[sessionID]
                    ?? cluster.first { $0.transactionID != nil && $0.transactionID == query.transactionID }
                query.live = live(statement, processID: sessionID, transactionID: query.transactionID)
                if let statement { matched.insert(statement.processID) }
            }
            queries.append(query)
        }
        for statement in cluster where !matched.contains(statement.processID) && statement.processID != readerSessionID {
            if let xid = statement.transactionID, historyTransactions.contains(xid) { continue }
            let user = statement.user.isEmpty ? viewer.userName(of: statement.userID) : statement.user
            queries.append(RedshiftOpsQuery(
                sessionID: statement.processID, transactionID: statement.transactionID, userID: statement.userID ?? viewer.userID(named: user),
                user: user, database: statement.database, status: "running", label: statement.label, text: statement.text,
                startTime: statement.startTime, live: live(statement, processID: statement.processID, transactionID: statement.transactionID)))
        }
        return queries.sorted { ($0.startTime ?? .distantFuture, $0.id) < ($1.startTime ?? .distantFuture, $1.id) }
    }

    /// The sessions in a result of `historySessionsSQL`. SYS_SESSION_HISTORY's page types `user_id` as text, so it's
    /// read as a number from either.
    static func historySessions(from result: RelationalResult, viewer: RedshiftOpsViewer) -> [RedshiftOpsSession] {
        RedshiftOpsRows(result).all.compactMap { row in
            guard let id = row.int("session_id") else { return nil }
            let userID = row.int("user_id")
            return RedshiftOpsSession(sessionID: id, userID: userID, user: viewer.userName(of: userID), database: row.name("database_name"),
                                      status: row.name("status").lowercased(), startTime: row.date("start_epoch"),
                                      idleTimeout: row.int("session_timeout"))
        }
    }

    /// The sessions in a result of `clusterSessionsSQL`, named users matched to their numbers.
    static func clusterSessions(from result: RelationalResult, viewer: RedshiftOpsViewer) -> [RedshiftOpsSession] {
        RedshiftOpsRows(result).all.compactMap { row in
            guard let id = row.int("process") else { return nil }
            let user = row.name("user_name")
            return RedshiftOpsSession(sessionID: id, userID: viewer.userID(named: user), user: user, database: row.name("db_name"),
                                      startTime: row.date("start_epoch"), idleTimeout: row.int("timeout_sec"))
        }
    }
}

/// When the operations tools read on their own: never on Serverless, which bills every query, so the person refreshes;
/// on a provisioned cluster, at an interval the person picks, only while the tool is open.
public enum RedshiftOpsRefresh {
    /// The intervals offered, in seconds; none on Serverless.
    public static func intervals(for deployment: RedshiftDeployment) -> [Int] {
        deployment == .serverless ? [] : [10, 30, 60]
    }

    /// The interval a tool starts with: none. The person turns it on.
    public static let defaultInterval: Int? = nil

    /// Said in a Serverless window's tools, which read as their tab first opens and when the person refreshes (Refresh,
    /// ⌘R, Show History), never by themselves.
    public static let serverlessNote = "Amazon Redshift Serverless bills every query, so this reads as it opens and when you refresh, never by itself."
}
