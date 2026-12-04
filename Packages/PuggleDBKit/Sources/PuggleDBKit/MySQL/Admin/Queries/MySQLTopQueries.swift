import Foundation

/// What a list of top queries is sorted by.
public enum MySQLDigestOrder: String, Hashable, Sendable, Codable, CaseIterable {
    /// The most time spent in all, the default.
    case totalLatency
    case averageLatency
    case maximumLatency
    case count
    case rowsExamined
    /// Those that ran most often without an index.
    case noIndexUsed
    case temporaryDiskTables
    case errors
    case lastSeen

    /// The column the Performance Schema keeps it in.
    var column: String {
        switch self {
        case .totalLatency: "SUM_TIMER_WAIT"
        case .averageLatency: "AVG_TIMER_WAIT"
        case .maximumLatency: "MAX_TIMER_WAIT"
        case .count: "COUNT_STAR"
        case .rowsExamined: "SUM_ROWS_EXAMINED"
        case .noIndexUsed: "SUM_NO_INDEX_USED"
        case .temporaryDiskTables: "SUM_CREATED_TMP_DISK_TABLES"
        case .errors: "SUM_ERRORS"
        case .lastSeen: "LAST_SEEN"
        }
    }

    /// What a menu shows: “Total time”, “Rows examined”.
    public var displayName: String {
        switch self {
        case .totalLatency: "Total time"
        case .averageLatency: "Average time"
        case .maximumLatency: "Longest time"
        case .count: "Times run"
        case .rowsExamined: "Rows examined"
        case .noIndexUsed: "Runs without an index"
        case .temporaryDiskTables: "Temporary tables on disk"
        case .errors: "Errors"
        case .lastSeen: "Last run"
        }
    }
}

/// A kind of statement (its digest: the statement with its values taken out) and what it has cost since the
/// Performance Schema started counting (`events_statements_summary_by_digest`).
public struct MySQLStatementDigest: Hashable, Sendable, Identifiable {
    /// The database it ran in; nil for none.
    public var database: String?
    /// The digest’s hash; nil for the row that counts statements once the table is full.
    public var digest: String?
    /// The statement with its values as `?`.
    public var text: String?
    /// One statement as it ran, the slowest seen (MySQL 8.0.3 and later).
    public var sampleText: String?
    public var count: Int64
    /// Seconds in all, on average, at least and at most.
    public var totalLatency: Double
    public var averageLatency: Double
    public var minimumLatency: Double
    public var maximumLatency: Double
    /// The 95th and 99th percentiles, in seconds.
    public var p95Latency: Double?
    public var p99Latency: Double?
    /// Seconds waiting for table locks.
    public var lockTime: Double
    /// Processor seconds (MySQL 8.0.28 and later); nil before.
    public var cpuTime: Double?
    public var errors: Int64
    public var warnings: Int64
    public var rowsAffected: Int64
    public var rowsSent: Int64
    public var rowsExamined: Int64
    public var temporaryTables: Int64
    public var temporaryDiskTables: Int64
    /// Joins and table reads without an index (`SUM_SELECT_FULL_JOIN`, `SUM_SELECT_SCAN`), and rows sorted.
    public var fullJoins: Int64
    public var fullScans: Int64
    public var sortedRows: Int64
    /// Runs that read a table without an index, or with a poor one.
    public var noIndexUsed: Int64
    public var noGoodIndexUsed: Int64
    public var firstSeen: Date?
    public var lastSeen: Date?

    public init(database: String? = nil, digest: String? = nil, text: String? = nil, sampleText: String? = nil, count: Int64 = 0, totalLatency: Double = 0,
                averageLatency: Double = 0, minimumLatency: Double = 0, maximumLatency: Double = 0, p95Latency: Double? = nil, p99Latency: Double? = nil,
                lockTime: Double = 0, cpuTime: Double? = nil, errors: Int64 = 0, warnings: Int64 = 0, rowsAffected: Int64 = 0, rowsSent: Int64 = 0,
                rowsExamined: Int64 = 0, temporaryTables: Int64 = 0, temporaryDiskTables: Int64 = 0, fullJoins: Int64 = 0, fullScans: Int64 = 0,
                sortedRows: Int64 = 0, noIndexUsed: Int64 = 0, noGoodIndexUsed: Int64 = 0, firstSeen: Date? = nil, lastSeen: Date? = nil) {
        self.database = database
        self.digest = digest
        self.text = text
        self.sampleText = sampleText
        self.count = count
        self.totalLatency = totalLatency
        self.averageLatency = averageLatency
        self.minimumLatency = minimumLatency
        self.maximumLatency = maximumLatency
        self.p95Latency = p95Latency
        self.p99Latency = p99Latency
        self.lockTime = lockTime
        self.cpuTime = cpuTime
        self.errors = errors
        self.warnings = warnings
        self.rowsAffected = rowsAffected
        self.rowsSent = rowsSent
        self.rowsExamined = rowsExamined
        self.temporaryTables = temporaryTables
        self.temporaryDiskTables = temporaryDiskTables
        self.fullJoins = fullJoins
        self.fullScans = fullScans
        self.sortedRows = sortedRows
        self.noIndexUsed = noIndexUsed
        self.noGoodIndexUsed = noGoodIndexUsed
        self.firstSeen = firstSeen
        self.lastSeen = lastSeen
    }

    public var id: String { (database ?? "") + "/" + (digest ?? "other") }

    /// Rows examined per run: many more than are sent usually means a missing index.
    public var averageRowsExamined: Double { count > 0 ? Double(rowsExamined) / Double(count) : 0 }

    /// It read a table without an index, or with a poor one, at least once.
    public var usesNoIndex: Bool { noIndexUsed > 0 || noGoodIndexUsed > 0 }

    /// The row that counts statements once the digest table is full (`performance_schema_digests_size`).
    public var isOverflow: Bool { digest == nil }
}

/// Top queries: the statements that cost the most since the Performance Schema started counting, by digest, and
/// clearing the counts. Needs the Performance Schema with its statement digests (MySQL 8’s default, and Amazon Aurora’s
/// when performance_schema is on).
public enum MySQLTopQueries {
    typealias Admin = MySQLServerAdmin

    /// Why top queries can’t be read on this server (the Performance Schema is off), or nil when they can.
    public static func unavailableReason(server: MySQLServerInfo) -> String? {
        Admin.performanceSchemaRefusal("top queries", server: server)
    }

    /// The most costly statements, at most `limit`, by `order`, in one database or all. Unless `includesAdministration`,
    /// SHOW statements and queries of the system databases (PuggleDB’s own polling among them) are left out.
    public static func digests(orderBy order: MySQLDigestOrder = .totalLatency, limit: Int = 50, database: String? = nil, includesAdministration: Bool = false,
                               session: any MySQLSession) async throws -> [MySQLStatementDigest] {
        let server = session.server
        try Admin.require(unavailableReason(server: server))
        let rows = try await Admin.rows(digestsQuery(orderBy: order, limit: limit, database: database, includesAdministration: includesAdministration, server: server),
                                        session: session, refusal: Admin.refusal("Reading top queries", needs: "SELECT on performance_schema"))
        return rows.map(digest(from:))
    }

    /// The digest table’s columns, those a version doesn’t have as NULL (`SUM_CPU_TIME` from 8.0.28).
    static func digestsQuery(orderBy order: MySQLDigestOrder, limit: Int, database: String?, includesAdministration: Bool, server: MySQLServerInfo) -> String {
        var conditions: [String] = []
        if let database { conditions.append("SCHEMA_NAME = " + Admin.literal(database, server: server)) }
        if !includesAdministration {
            conditions.append("(DIGEST_TEXT IS NULL OR (DIGEST_TEXT NOT LIKE 'SHOW %' AND DIGEST_TEXT NOT LIKE '%`performance_schema`%' "
                + "AND DIGEST_TEXT NOT LIKE '%`information_schema`%' AND DIGEST_TEXT NOT LIKE '%`mysql` . %' AND DIGEST_TEXT NOT LIKE '%`sys` . %' "
                + "AND DIGEST_TEXT NOT LIKE 'SELECT @@%'))")
        }
        let cpu = server.isAtLeast(8, 0, 28) ? "SUM_CPU_TIME / 1e12" : "NULL"
        // MariaDB’s digest table has no sample statement or percentiles.
        let mariaDB = server.isMariaDB
        return """
            SELECT SCHEMA_NAME AS db, DIGEST AS digest, DIGEST_TEXT AS digest_text, \(mariaDB ? "NULL" : "QUERY_SAMPLE_TEXT") AS sample_text, COUNT_STAR AS count,
            SUM_TIMER_WAIT / 1e12 AS total_seconds, AVG_TIMER_WAIT / 1e12 AS average_seconds, MIN_TIMER_WAIT / 1e12 AS minimum_seconds,
            MAX_TIMER_WAIT / 1e12 AS maximum_seconds, \(mariaDB ? "NULL" : "QUANTILE_95 / 1e12") AS p95_seconds, \(mariaDB ? "NULL" : "QUANTILE_99 / 1e12") AS p99_seconds,
            SUM_LOCK_TIME / 1e12 AS lock_seconds, \(cpu) AS cpu_seconds, SUM_ERRORS AS errors, SUM_WARNINGS AS warnings,
            SUM_ROWS_AFFECTED AS rows_affected, SUM_ROWS_SENT AS rows_sent, SUM_ROWS_EXAMINED AS rows_examined,
            SUM_CREATED_TMP_TABLES AS tmp_tables, SUM_CREATED_TMP_DISK_TABLES AS tmp_disk_tables, SUM_SELECT_FULL_JOIN AS full_joins,
            SUM_SELECT_SCAN AS full_scans, SUM_SORT_ROWS AS sorted_rows, SUM_NO_INDEX_USED AS no_index, SUM_NO_GOOD_INDEX_USED AS no_good_index,
            UNIX_TIMESTAMP(FIRST_SEEN) AS first_seen, UNIX_TIMESTAMP(LAST_SEEN) AS last_seen
            FROM performance_schema.events_statements_summary_by_digest\(conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND "))
            ORDER BY \(order.column) DESC LIMIT \(max(limit, 1))
            """
    }

    /// A digest from a row of `digestsQuery`.
    static func digest(from row: Admin.Row) -> MySQLStatementDigest {
        MySQLStatementDigest(database: row.text("db"), digest: row.text("digest"), text: row.text("digest_text"), sampleText: row.text("sample_text"),
                             count: row.int64("count") ?? 0, totalLatency: row.double("total_seconds") ?? 0, averageLatency: row.double("average_seconds") ?? 0,
                             minimumLatency: row.double("minimum_seconds") ?? 0, maximumLatency: row.double("maximum_seconds") ?? 0,
                             p95Latency: row.double("p95_seconds"), p99Latency: row.double("p99_seconds"), lockTime: row.double("lock_seconds") ?? 0,
                             cpuTime: row.double("cpu_seconds"), errors: row.int64("errors") ?? 0, warnings: row.int64("warnings") ?? 0,
                             rowsAffected: row.int64("rows_affected") ?? 0, rowsSent: row.int64("rows_sent") ?? 0, rowsExamined: row.int64("rows_examined") ?? 0,
                             temporaryTables: row.int64("tmp_tables") ?? 0, temporaryDiskTables: row.int64("tmp_disk_tables") ?? 0,
                             fullJoins: row.int64("full_joins") ?? 0, fullScans: row.int64("full_scans") ?? 0, sortedRows: row.int64("sorted_rows") ?? 0,
                             noIndexUsed: row.int64("no_index") ?? 0, noGoodIndexUsed: row.int64("no_good_index") ?? 0, firstSeen: row.date("first_seen"),
                             lastSeen: row.date("last_seen"))
    }

    /// Clears the counts so the list starts again from now (`TRUNCATE TABLE
    /// performance_schema.events_statements_summary_by_digest`). Needs DROP on the Performance Schema’s tables, which a
    /// global DROP gives (Amazon Aurora’s master user has it).
    public static func reset(server: MySQLServerInfo) -> MySQLServerAdminChange {
        MySQLServerAdminChange(statements: ["TRUNCATE TABLE performance_schema.events_statements_summary_by_digest"],
                         notes: ["Every statement’s counts start again from zero, for every account; the server’s other statistics stay."],
                         refusal: unavailableReason(server: server),
                         privilegeAdvice: "Clearing top queries needs DROP on performance_schema’s tables, which this account doesn’t have.")
    }
}
