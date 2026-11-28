import Foundation

/// The query profiler's statements, from the `pg_stat_statements` extension. Its view lives in whichever schema the
/// extension was installed in, and names its timing columns after the extension's version rather than the server's:
/// `total_time` up to 1.7 (PostgreSQL 12), `total_exec_time` from 1.8 (PostgreSQL 13), which a server upgraded without
/// `ALTER EXTENSION … UPDATE` still lacks. So both are read from the catalog.
enum PGStatementStatisticsReading {
    /// Where the extension's view is, and which timing columns it has.
    struct View: Hashable, Sendable {
        var schema: String
        /// `total_exec_time`, `mean_exec_time` and `max_exec_time` rather than `total_time`, `mean_time`, `max_time`.
        var hasExecutionTimes: Bool

        var qualifiedName: String { PostgresSQL.quoteIdentifier(schema) + ".pg_stat_statements" }
        var totalTime: String { hasExecutionTimes ? "total_exec_time" : "total_time" }
        var maxTime: String { hasExecutionTimes ? "max_exec_time" : "max_time" }
    }

    static let viewQuery = """
        SELECT n.nspname,
               EXISTS (SELECT 1 FROM pg_catalog.pg_attribute a
                       WHERE a.attrelid = c.oid AND a.attname = 'total_exec_time' AND NOT a.attisdropped) AS has_exec_time
        FROM pg_catalog.pg_extension e
        JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
        JOIN pg_catalog.pg_class c ON c.relnamespace = n.oid AND c.relname = 'pg_stat_statements' AND c.relkind = 'v'
        WHERE e.extname = 'pg_stat_statements'
        """

    /// The view in `database`, or nil when the extension isn't installed there.
    static func view(in database: String, session: any PostgresSession) async throws -> View? {
        let result = try await session.query(viewQuery, in: database)
        guard let row = PGNamedRows(result).all.first, let schema = row.text("nspname") else { return nil }
        return View(schema: schema, hasExecutionTimes: row.flag("has_exec_time"))
    }

    /// The view in `database`, or a sentence saying the extension isn't installed.
    static func requiredView(in database: String, session: any PostgresSession) async throws -> View {
        guard let view = try await view(in: database, session: session) else {
            throw DatabaseError.configuration(message: "The pg_stat_statements extension isn’t installed in \(database).")
        }
        return view
    }

    /// The server's codes for a view that can't be read: the library wasn't loaded at start
    /// (`shared_preload_libraries`), or the user may not read the view or call its function.
    static let unreadableCodes: Set<String> = ["55000", "42501"]

    static func isAvailable(in database: String, session: any PostgresSession) async throws -> Bool {
        guard let view = try await view(in: database, session: session) else { return false }
        do {
            _ = try await session.query("SELECT 1 FROM \(view.qualifiedName) LIMIT 1", in: database)
            return true
        } catch let error as PGError where unreadableCodes.contains(error.code) {
            return false
        }
    }

    /// The statements' totals, one row per query ID: the extension keeps one for each user and database that ran a
    /// statement, which are added up here, naming the database and user when there's only one. Statements of other
    /// users the server doesn't show this user have no query ID, and add up to one row, query ID 0, whose text is the
    /// server's "<insufficient privilege>".
    static func query(_ view: View, orderedBy order: PGMonitoring.StatementOrder, limit: Int) -> String {
        let total = "sum(s.\(view.totalTime))"
        let ordering = switch order {
        case .totalTime: total
        case .calls: "sum(s.calls)"
        case .meanTime: "\(total) / NULLIF(sum(s.calls), 0)"
        case .maxTime: "max(s.\(view.maxTime))"
        case .rows: "sum(s.rows)"
        }
        return """
            SELECT COALESCE(s.queryid, 0) AS queryid, min(s.query) AS query,
                   CASE WHEN count(DISTINCT s.dbid) = 1 THEN min(d.datname) END AS datname,
                   CASE WHEN count(DISTINCT s.userid) = 1 THEN min(r.rolname) END AS rolname,
                   sum(s.calls)::int8 AS calls, \(total) AS total_time, \(total) / NULLIF(sum(s.calls), 0) AS mean_time,
                   max(s.\(view.maxTime)) AS max_time, sum(s.rows)::int8 AS rows,
                   sum(s.shared_blks_hit)::int8 AS shared_blks_hit, sum(s.shared_blks_read)::int8 AS shared_blks_read
            FROM \(view.qualifiedName) s
            LEFT JOIN pg_catalog.pg_database d ON d.oid = s.dbid
            LEFT JOIN pg_catalog.pg_roles r ON r.oid = s.userid
            GROUP BY s.queryid
            ORDER BY \(ordering) DESC NULLS LAST, s.queryid
            LIMIT \(max(limit, 0))
            """
    }

    static func statistics(in database: String, orderedBy order: PGMonitoring.StatementOrder, limit: Int,
                           session: any PostgresSession) async throws -> [PGStatementStatistics] {
        let view = try await requiredView(in: database, session: session)
        let result = try await session.query(query(view, orderedBy: order, limit: limit), in: database)
        return try PGNamedRows(result).all.map { row in
            PGStatementStatistics(
                queryID: row.int64("queryid") ?? 0,
                query: try row.required("query"),
                database: row.text("datname"),
                user: row.text("rolname"),
                calls: row.int64("calls") ?? 0,
                totalTime: row.double("total_time") ?? 0,
                meanTime: row.double("mean_time") ?? 0,
                maxTime: row.double("max_time") ?? 0,
                rows: row.int64("rows") ?? 0,
                sharedBlocksHit: row.int64("shared_blks_hit") ?? 0,
                sharedBlocksRead: row.int64("shared_blks_read") ?? 0
            )
        }
    }

    static func reset(in database: String, session: any PostgresSession) async throws {
        if session.profile.isReadOnly { throw DatabaseError.readOnly }
        let view = try await requiredView(in: database, session: session)
        _ = try await session.query("SELECT \(PostgresSQL.quoteIdentifier(view.schema)).pg_stat_statements_reset()", in: database)
    }
}
