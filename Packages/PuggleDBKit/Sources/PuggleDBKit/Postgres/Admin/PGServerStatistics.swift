import Foundation

/// The server's cumulative statistics for the Server Status charts, tables' health, and the server's settings.
enum PGServerStatistics {
    /// Two statements, run together: every database's counters added up, with the server's clock, the latest reset
    /// and `max_connections`; then client connections by state. Connections the server doesn't show this user (others'
    /// sessions, to a user without `pg_read_all_stats`) have no type or state, so a hidden process with a database
    /// counts as an "unknown" connection.
    static let sampleQuery = """
        SELECT extract(epoch FROM pg_catalog.clock_timestamp()) AS time,
               sum(xact_commit)::int8 AS commits, sum(xact_rollback)::int8 AS rollbacks,
               sum(blks_read)::int8 AS blocks_read, sum(blks_hit)::int8 AS blocks_hit,
               sum(tup_returned)::int8 AS rows_returned, sum(tup_fetched)::int8 AS rows_fetched,
               sum(tup_inserted)::int8 AS rows_inserted, sum(tup_updated)::int8 AS rows_updated,
               sum(tup_deleted)::int8 AS rows_deleted, sum(deadlocks)::int8 AS deadlocks, sum(temp_bytes)::int8 AS temp_bytes,
               extract(epoch FROM max(stats_reset)) AS stats_reset,
               pg_catalog.current_setting('max_connections')::int4 AS max_connections
        FROM pg_catalog.pg_stat_database;
        SELECT COALESCE(state, 'unknown') AS state, count(*) AS connections
        FROM pg_catalog.pg_stat_activity
        WHERE backend_type = 'client backend' OR (backend_type IS NULL AND datid IS NOT NULL)
        GROUP BY 1
        """

    static func sample(session: any PostgresSession) async throws -> PGServerSample {
        let results = try await session.execute(sampleQuery, in: session.profile.initialDatabase)
        guard let totals = results.first.flatMap({ PGNamedRows($0).all.first }) else {
            throw DatabaseError.invalidReply(InvalidReplyError(field: "pg_stat_database"))
        }
        var connections: [String: Int] = [:]
        if results.count > 1 {
            for row in PGNamedRows(results[1]).all {
                guard let state = row.text("state") else { continue }
                connections[state, default: 0] += row.int("connections") ?? 0
            }
        }
        return PGServerSample(
            time: totals.date("time") ?? Date(),
            commits: totals.int64("commits") ?? 0,
            rollbacks: totals.int64("rollbacks") ?? 0,
            blocksRead: totals.int64("blocks_read") ?? 0,
            blocksHit: totals.int64("blocks_hit") ?? 0,
            rowsReturned: totals.int64("rows_returned") ?? 0,
            rowsFetched: totals.int64("rows_fetched") ?? 0,
            rowsInserted: totals.int64("rows_inserted") ?? 0,
            rowsUpdated: totals.int64("rows_updated") ?? 0,
            rowsDeleted: totals.int64("rows_deleted") ?? 0,
            deadlocks: totals.int64("deadlocks") ?? 0,
            tempBytes: totals.int64("temp_bytes") ?? 0,
            connectionsByState: connections,
            maxConnections: totals.int("max_connections") ?? 100,
            statsReset: totals.date("stats_reset")
        )
    }

    static func rates(from earlier: PGServerSample, to later: PGServerSample) -> PGServerRates? {
        let interval = later.time.timeIntervalSince(earlier.time)
        guard interval > 0, interval.isFinite, earlier.statsReset == later.statsReset else { return nil }
        let counters: [(earlier: Int64, later: Int64)] = [
            (earlier.commits, later.commits), (earlier.rollbacks, later.rollbacks),
            (earlier.blocksRead, later.blocksRead), (earlier.blocksHit, later.blocksHit),
            (earlier.rowsReturned, later.rowsReturned), (earlier.rowsFetched, later.rowsFetched),
            (earlier.rowsInserted, later.rowsInserted), (earlier.rowsUpdated, later.rowsUpdated),
            (earlier.rowsDeleted, later.rowsDeleted), (earlier.deadlocks, later.deadlocks), (earlier.tempBytes, later.tempBytes),
        ]
        guard counters.allSatisfy({ $0.later >= $0.earlier }) else { return nil }
        func change(_ values: KeyPath<PGServerSample, Int64>...) -> Double {
            values.reduce(0) { $0 + Double(later[keyPath: $1]) - Double(earlier[keyPath: $1]) }
        }
        let hits = change(\.blocksHit)
        let asked = hits + change(\.blocksRead)
        return PGServerRates(
            transactions: change(\.commits, \.rollbacks) / interval,
            rollbacks: change(\.rollbacks) / interval,
            cacheHitRatio: asked > 0 ? hits / asked : nil,
            rowsRead: change(\.rowsReturned, \.rowsFetched) / interval,
            rowsWritten: change(\.rowsInserted, \.rowsUpdated, \.rowsDeleted) / interval,
            tempBytes: change(\.tempBytes) / interval
        )
    }

    // MARK: Tables

    static let tableStatisticsQuery = """
        SELECT s.schemaname, s.relname, s.n_live_tup, s.n_dead_tup, s.seq_scan, s.idx_scan, s.n_tup_ins, s.n_tup_upd, s.n_tup_del,
               extract(epoch FROM s.last_vacuum) AS last_vacuum, extract(epoch FROM s.last_autovacuum) AS last_autovacuum,
               extract(epoch FROM s.last_analyze) AS last_analyze, extract(epoch FROM s.last_autoanalyze) AS last_autoanalyze,
               pg_catalog.pg_total_relation_size(s.relid) AS total_size
        FROM pg_catalog.pg_stat_user_tables s
        ORDER BY s.schemaname, s.relname
        """

    static func tableStatistics(in database: String, session: any PostgresSession) async throws -> [PGTableStatistics] {
        let result = try await session.query(tableStatisticsQuery, in: database)
        return try PGNamedRows(result).all.map { row in
            PGTableStatistics(
                table: PGRelationRef(database: database, schema: try row.required("schemaname"), name: try row.required("relname")),
                liveRows: row.int64("n_live_tup") ?? 0,
                deadRows: row.int64("n_dead_tup") ?? 0,
                sequentialScans: row.int64("seq_scan") ?? 0,
                indexScans: row.int64("idx_scan") ?? 0,
                rowsInserted: row.int64("n_tup_ins") ?? 0,
                rowsUpdated: row.int64("n_tup_upd") ?? 0,
                rowsDeleted: row.int64("n_tup_del") ?? 0,
                lastVacuum: row.date("last_vacuum"),
                lastAutovacuum: row.date("last_autovacuum"),
                lastAnalyze: row.date("last_analyze"),
                lastAutoanalyze: row.date("last_autoanalyze"),
                totalSize: row.int64("total_size") ?? 0
            )
        }
    }

    // MARK: Settings

    /// In byte order, whatever the database's collation.
    static let settingsQuery = """
        SELECT name, setting, unit, category, short_desc, source, pending_restart
        FROM pg_catalog.pg_settings
        ORDER BY name COLLATE "C"
        """

    static func settings(session: any PostgresSession) async throws -> [PGSetting] {
        let result = try await session.query(settingsQuery, in: session.profile.initialDatabase)
        return try PGNamedRows(result).all.map { row in
            PGSetting(
                name: try row.required("name"),
                value: row.text("setting") ?? "",
                unit: row.text("unit"),
                category: row.text("category") ?? "",
                description: row.text("short_desc") ?? "",
                source: row.text("source") ?? "",
                pendingRestart: row.flag("pending_restart")
            )
        }
    }
}
