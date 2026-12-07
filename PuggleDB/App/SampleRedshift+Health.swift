#if DEBUG
import Foundation
import os
import PuggleDBKit

/// What the made-up account answers for the Health area: table health from SVV_TABLE_INFO, alter-table recommendations,
/// VACUUM and ANALYZE with their progress, history and summaries, ANALYZE COMPRESSION's suggestions with the columns'
/// encodings, and storage use, on the cluster and the workgroup as Redshift has each: SVV_VACUUM_PROGRESS,
/// SVV_VACUUM_SUMMARY, STL_VACUUM and STV_NODE_STORAGE_CAPACITY only on the cluster, SYS_SERVERLESS_USAGE only on the
/// workgroup.
///
/// The tables' health is made up here (`healthStats`), for the made-up tables of `SampleRedshiftData.swift`: `orders`
/// is skewed, unsorted and has stale statistics, `customers` keeps deleted rows and was loaded with EXPLICIT_IDS,
/// `sales.regions` was never analyzed, and `events` is fine. A vacuum of `events` is always running, Redshift's own.
/// The VACUUMs and ANALYZEs the sessions run join the history (`healthRuns`), so what one did can be read afterwards.
///
/// Each answer matches the statements the Kit's readers send (`RedshiftHealthTables`, `RedshiftHealthVacuum`…), so other
/// areas' reads of the same views get their own answers. A VACUUM or ANALYZE of a table that isn't one of the made-up
/// ones (one another area just made) is left to the base answers.
nonisolated extension SampleRedshiftData {
    /// The answer to one of the area's statements; nil for any other.
    static func healthAnswer(to text: String, upper: String, parameters: [RelationalParameter], state: inout SampleRedshiftSessionState)
        -> [RelationalEvent]? {
        if text == RedshiftHealthAccess.sql { return healthAccess(state) }
        if upper.hasPrefix("VACUUM") { return healthVacuum(text, state: state) }
        if upper.hasPrefix("ANALYZE COMPRESSION") { return healthCompression(text, state: state) }
        if upper.hasPrefix("ANALYZE") { return healthAnalyze(text, state: state) }
        let serverless = state.deployment == .serverless
        if upper.hasPrefix(#"SELECT "DATABASE", "SCHEMA", "TABLE", TABLE_ID, DISTSTYLE"#) { return healthTables(text, upper: upper, state: state) }
        if text == RedshiftHealthRecommendations.listSQL { return healthRecommendations(state) }
        if text == RedshiftHealthVacuum.progressSQL { return serverless ? missingRelation("svv_vacuum_progress") : healthProgress() }
        if upper.hasPrefix("SELECT * FROM SYS_VACUUM_HISTORY") { return healthVacuumHistory(upper, state: state) }
        if upper.hasPrefix("SELECT * FROM SVV_VACUUM_SUMMARY") {
            return serverless ? missingRelation("svv_vacuum_summary") : healthVacuumSummary(text, upper: upper, state: state)
        }
        if upper.hasPrefix("SELECT XID, TABLE_ID, STATUS, ROWS, SORTEDROWS, BLOCKS, EVENTTIME") {
            return serverless ? missingRelation("stl_vacuum") : healthVacuumEvents(upper, state: state)
        }
        if upper.hasPrefix("SELECT * FROM SYS_ANALYZE_HISTORY") { return healthAnalyzeHistory(upper, state: state) }
        if upper.hasPrefix("SELECT COLUMN_NAME, ORDINAL_POSITION, DATA_TYPE, ENCODING, DISTKEY, SORTKEY") { return healthColumns(text, upper: upper) }
        if text == RedshiftHealthStorage.nodesSQL { return serverless ? missingRelation("stv_node_storage_capacity") : healthNodes() }
        if text == RedshiftHealthStorage.serverlessDaysSQL || text == RedshiftHealthStorage.serverlessStorageSQL {
            guard serverless else { return missingRelation("sys_serverless_usage") }
            return text == RedshiftHealthStorage.serverlessDaysSQL ? healthServerlessDays() : healthServerlessStorage()
        }
        return nil
    }

    // MARK: The tables' made-up health

    /// SVV_TABLE_INFO's facts about a made-up table, and what its ANALYZE and ANALYZE COMPRESSION go by.
    struct HealthStats: Sendable {
        let database: String
        let schema: String
        let table: String
        let id: Int64
        /// `sortkey1`: the first sort key column, `AUTO(SORTKEY)`, or nil for none.
        var sortKey: String?
        var sortKeyCount = 0
        /// The first sort key column's encoding, as SVV_TABLE_INFO writes it ("none" for RAW).
        var sortKeyEncoding: String?
        var encoded = "Y"
        /// Its rows, deleted ones not yet vacuumed included.
        let rows: Int64
        let visibleRows: Int64
        let sizeMB: Int64
        let percentUsed: Double
        var unsorted: Double?
        var sortBenefit: Double?
        let statsOff: Double
        var rowSkew: Double?
        var sortKeySkew: Double?
        let maxVarchar: Int
        let created: String
        var riskEvent: String?
        /// The share of its rows changed since its last ANALYZE: below `analyze_threshold_percent`, ANALYZE skips it.
        let changedPercent: Double
        /// Whether queries have filtered, joined or grouped on its columns (PREDICATE COLUMNS has some to analyze).
        var hasPredicateColumns = true
        /// The encoding ANALYZE COMPRESSION suggests for each column, with the share of space it saves; a column left
        /// out keeps its own, saving nothing.
        var suggestions: [String: HealthSuggestion] = [:]

        /// Rows deleted but still stored.
        var deletedRows: Int64 { rows - visibleRows }

        /// Rows not yet sorted.
        var unsortedRows: Int64 { Int64(Double(rows) * (unsorted ?? 0) / 100) }
    }

    /// An encoding ANALYZE COMPRESSION suggests for a column, and the share of space it saves ("31.47").
    struct HealthSuggestion: Sendable {
        let encoding: String
        let saving: String

        init(_ encoding: String, _ saving: String) {
            self.encoding = encoding
            self.saving = saving
        }
    }

    static let healthStats: [HealthStats] = [
        HealthStats(database: "dev", schema: "public", table: "orders", id: 108_313, sortKey: "placed_at", sortKeyCount: 2, sortKeyEncoding: "none",
                    rows: 1_250_000, visibleRows: 1_240_000, sizeMB: 640, percentUsed: 0.12, unsorted: 38, sortBenefit: 45, statsOff: 22, rowSkew: 5.3,
                    sortKeySkew: 1.4, maxVarchar: 20, created: "2026-01-04 09:20:11", changedPercent: 22,
                    suggestions: ["total": HealthSuggestion("az64", "5.20"), "status": HealthSuggestion("bytedict", "60.12")]),
        HealthStats(database: "dev", schema: "public", table: "customers", id: 108_280, sortKey: "created_at", sortKeyCount: 1, sortKeyEncoding: "none",
                    rows: 120_000, visibleRows: 100_000, sizeMB: 96, percentUsed: 0.02, unsorted: 2, sortBenefit: 0.5, statsOff: 3, rowSkew: 1.1,
                    sortKeySkew: 1, maxVarchar: 200, created: "2026-01-04 09:15:00", riskEvent: "1|81237|2026-11-30 10:12:44.0", changedPercent: 3,
                    suggestions: ["name": HealthSuggestion("zstd", "31.47"), "email": HealthSuggestion("zstd", "42.10")]),
        HealthStats(database: "dev", schema: "public", table: "events", id: 108_400, sortKey: "AUTO(SORTKEY)", encoded: "Y, AUTO(ENCODE)",
                    rows: 2_400_000, visibleRows: 2_400_000, sizeMB: 1_210, percentUsed: 0.23, statsOff: 0, rowSkew: 1.02, maxVarchar: 40,
                    created: "2026-02-01 00:00:00", changedPercent: 0, hasPredicateColumns: false, suggestions: ["kind": HealthSuggestion("bytedict", "70.00")]),
        HealthStats(database: "dev", schema: "sales", table: "regions", id: 108_500, rows: 2, visibleRows: 2, sizeMB: 10, percentUsed: 0, statsOff: 100,
                    maxVarchar: 40, created: "2026-01-10 12:00:00", changedPercent: 100, hasPredicateColumns: false,
                    suggestions: ["code": HealthSuggestion("zstd", "20.00"), "name": HealthSuggestion("zstd", "30.00")]),
        HealthStats(database: "analytics", schema: "public", table: "visits", id: 109_100, sortKey: "seen_at", sortKeyCount: 1, sortKeyEncoding: "none",
                    rows: 50_000, visibleRows: 50_000, sizeMB: 24, percentUsed: 0, unsorted: 0, sortBenefit: 0, statsOff: 0, rowSkew: 1.2, sortKeySkew: 1,
                    maxVarchar: 200, created: "2026-03-01 08:00:00", changedPercent: 0),
    ]

    /// A made-up table's health; nil for a view or a table without any.
    static func healthStats(of table: Table) -> HealthStats? {
        healthStats.first { $0.database == table.database && $0.schema == table.schema && $0.table == table.name }
    }

    // MARK: What the sessions ran

    /// A VACUUM a session ran on one table.
    struct HealthVacuumRun: Sendable {
        let stats: HealthStats
        /// SYS_VACUUM_HISTORY's `vacuum_type`: "Full", "Sort", "Delete", "Reindex", "Recluster".
        let type: String
        let start: Date
        let transactionID: Int64

        var sorts: Bool { type != "Delete" }
        var reclaims: Bool { type == "Full" || type == "Delete" }
        /// The rows it sorted.
        var sortedRows: Int64 { sorts ? stats.unsortedRows : 0 }
        /// The rows it reclaimed.
        var reclaimedRows: Int64 { reclaims ? stats.deletedRows : 0 }
        /// The space it reclaimed, in 1 MB blocks.
        var reclaimedBlocks: Int64 { reclaimedRows > 0 ? 8 : 0 }
    }

    /// An ANALYZE a session ran on one table.
    struct HealthAnalyzeRun: Sendable {
        let stats: HealthStats
        /// SYS_ANALYZE_HISTORY's `status`: "Full", "PredicateColumn", "Skipped".
        let status: String
        let start: Date
        let threshold: Double
        let transactionID: Int64
    }

    struct HealthRuns: Sendable {
        var vacuums: [HealthVacuumRun] = []
        var analyzes: [HealthAnalyzeRun] = []
        var nextTransactionID: Int64 = 90_000
    }

    /// The VACUUMs and ANALYZEs every made-up session ran, for their history.
    static let healthRuns = OSAllocatedUnfairLock(initialState: HealthRuns())

    // MARK: Who's asking

    /// pg_user's row for the session's user: whether it's a superuser.
    private static func healthAccess(_ state: SampleRedshiftSessionState) -> [RelationalEvent] {
        let found = users.first { $0.name == state.user }
        return rows([("usename", "name"), ("usesuper", "boolean")], found.map { [[$0.name, $0.isSuperuser ? "t" : "f"]] } ?? [])
    }

    // MARK: SVV_TABLE_INFO

    /// The connected database's tables with rows, biggest first, as `RedshiftHealthTables.listSQL` asks: every table, a
    /// schema's, or one table's.
    private static func healthTables(_ text: String, upper: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        let schema = healthLiteral(after: #""SCHEMA" = "#, in: text, upper: upper)
        let name = healthLiteral(after: #""TABLE" = "#, in: text, upper: upper)
        let found = healthStats.filter { stats in
            stats.database == state.database && (schema.map { $0 == stats.schema } ?? true) && (name.map { $0 == stats.table } ?? true)
        }.sorted { $0.sizeMB != $1.sizeMB ? $0.sizeMB > $1.sizeMB : ($0.schema, $0.table) < ($1.schema, $1.table) }
        let columns: [(name: String, type: String)] = [
            ("database", "text"), ("schema", "text"), ("table", "text"), ("table_id", "oid"), ("diststyle", "text"), ("sortkey1", "text"),
            ("sortkey_num", "integer"), ("sortkey1_enc", "character(32)"), ("encoded", "text"), ("tbl_rows", "numeric(38,0)"),
            ("estimated_visible_rows", "numeric(38,0)"), ("size", "bigint"), ("pct_used", "numeric(10,4)"), ("unsorted", "numeric(5,2)"),
            ("vacuum_sort_benefit", "numeric(12,2)"), ("stats_off", "numeric(5,2)"), ("skew_rows", "numeric(19,2)"), ("skew_sortkey1", "numeric(19,2)"),
            ("max_varchar", "integer"), ("create_time", "timestamp without time zone"), ("risk_event", "text"),
        ]
        return rows(columns, found.map { stats -> RelationalRow in
            let distribution = tables.first { $0.database == stats.database && $0.schema == stats.schema && $0.name == stats.table }?.distStyle
            return [stats.database, stats.schema, stats.table, String(stats.id), distribution ?? "EVEN", stats.sortKey, String(stats.sortKeyCount),
                    stats.sortKeyEncoding, stats.encoded, String(stats.rows), String(stats.visibleRows), String(stats.sizeMB),
                    healthDecimal(stats.percentUsed, places: 4), stats.unsorted.map { healthDecimal($0) }, stats.sortBenefit.map { healthDecimal($0) },
                    healthDecimal(stats.statsOff), stats.rowSkew.map { healthDecimal($0) }, stats.sortKeySkew.map { healthDecimal($0) },
                    String(stats.maxVarchar), stats.created, stats.riskEvent]
        })
    }

    // MARK: Recommendations

    /// The recommendations for the connected database's tables: `orders` to spread evenly and sort by two columns,
    /// `customers` to compress a column, and `events`, which Redshift manages, to sort by `at`.
    private static func healthRecommendations(_ state: SampleRedshiftSessionState) -> [RelationalEvent] {
        let all: [RelationalRow] = [
            ["diststyle", "dev", "108313", "1", #"ALTER TABLE "public"."orders" ALTER DISTSTYLE EVEN"#, "f"],
            ["sortkey", "dev", "108313", "-1", #"ALTER TABLE "public"."orders" ALTER COMPOUND SORTKEY ("placed_at", "customer_id")"#, "f"],
            ["encode", "dev", "108280", "2", #"ALTER TABLE "public"."customers" ALTER COLUMN "city" ENCODE zstd"#, "t"],
            ["sortkey", "dev", "108400", "-1", #"ALTER TABLE "public"."events" ALTER SORTKEY ("at")"#, "t"],
        ]
        return rows([("type", "character(30)"), ("database", "character(128)"), ("table_id", "integer"), ("group_id", "integer"),
                     ("ddl", "character varying(65535)"), ("auto_eligible", "character(1)")],
                    all.filter { $0[1] == state.database })
    }

    // MARK: VACUUM

    /// VACUUM [kind] [table] [TO n PERCENT] [BOOST] [FORCE]: refused inside a transaction block; otherwise done, and in
    /// the history.
    private static func healthVacuum(_ text: String, state: SampleRedshiftSessionState) -> [RelationalEvent]? {
        guard state.transactionStatus == .idle else { return [.message(error("25001", "VACUUM cannot run inside a transaction block"))] }
        var rest = String(text.dropFirst(6).drop { $0.isWhitespace })
        var type = "Full"
        for (words, name) in [("FULL", "Full"), ("SORT ONLY", "Sort"), ("DELETE ONLY", "Delete"), ("REINDEX", "Reindex"), ("RECLUSTER", "Recluster")]
            where upperCase(rest).hasPrefix(words) {
            type = name
            rest = String(rest.dropFirst(words.count).drop { $0.isWhitespace })
            break
        }
        let name = healthName(rest)
        var targets = healthStats.filter { $0.database == state.database }
        if !name.isEmpty, !["TO", "BOOST", "FORCE"].contains(upperCase(name)) {
            guard let table = table(named: name, state: state), let stats = healthStats(of: table) else { return nil }
            targets = [stats]
        }
        let (vacuumed, kind, now) = (targets, type, Date())
        healthRuns.withLock { runs in
            for stats in vacuumed {
                runs.nextTransactionID += 1
                runs.vacuums.append(HealthVacuumRun(stats: stats, type: kind, start: now, transactionID: runs.nextTransactionID))
            }
        }
        return [done("VACUUM")]
    }

    /// SVV_VACUUM_PROGRESS: Redshift's own vacuum of `events`, sorting.
    private static func healthProgress() -> [RelationalEvent] {
        rows([("table_name", "text"), ("status", "text"), ("time_remaining_estimate", "text")], [["events", "Sort", "3m 20s"]])
    }

    /// One row of SYS_VACUUM_HISTORY.
    private struct HealthHistoryRow {
        let stats: HealthStats
        var user = 1
        let transaction: Int64
        let type: String
        var isAutomatic = true
        let status: String
        let start: Date
        /// How long it took; nil while it runs.
        let seconds: Double?
        let rowsBefore: Int64
        var reclaimable: Int64 = 0
        var reclaimed: Int64 = 0
        var blocks: Int64 = 0
        let sortedBefore: Int64
        var sorted: Int64 = 0

        var values: RelationalRow {
            let ended = seconds != nil
            return [String(user), String(transaction), String(transaction * 10 + 7), stats.database, stats.schema, stats.table, String(stats.id), type,
                    isAutomatic ? "t" : "f", status, SampleRedshiftData.healthTimestamp(start),
                    seconds.map { SampleRedshiftData.healthTimestamp(start.addingTimeInterval($0)) }, seconds.map { String(Int64($0 * 1_000_000)) },
                    String(rowsBefore), String(stats.sizeMB + blocks), String(reclaimable), ended ? String(reclaimed) : nil, ended ? String(blocks) : nil,
                    String(sortedBefore), ended ? String(sorted) : nil]
        }
    }

    /// SYS_VACUUM_HISTORY: Redshift's vacuum of `events` that's running, earlier ones of `customers`, `orders` and
    /// `regions`, and those the sessions ran, newest first, with `WHERE table_id = n` and LIMIT.
    private static func healthVacuumHistory(_ upper: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        let stats = Dictionary(healthStats.filter { $0.database == "dev" }.map { ($0.table, $0) }, uniquingKeysWith: { first, _ in first })
        var found: [HealthHistoryRow] = []
        if let events = stats["events"] {
            found.append(HealthHistoryRow(stats: events, transaction: 81_900, type: "Sort", status: "Merge", start: Date().addingTimeInterval(-150),
                                          seconds: nil, rowsBefore: events.rows, sortedBefore: 1_900_000))
        }
        if let customers = stats["customers"] {
            found.append(HealthHistoryRow(stats: customers, transaction: 81_050, type: "Delete", status: "Complete",
                                          start: healthDate("2026-12-06 03:10:00"), seconds: 42, rowsBefore: 140_000, reclaimable: 20_000,
                                          reclaimed: 20_000, blocks: 18, sortedBefore: 135_000))
        }
        if let orders = stats["orders"] {
            found.append(HealthHistoryRow(stats: orders, user: 100, transaction: 81_100, type: "Full", isAutomatic: false, status: "Complete",
                                          start: healthDate("2026-12-05 22:00:00"), seconds: 185, rowsBefore: 1_300_000, reclaimable: 50_000,
                                          reclaimed: 50_000, blocks: 60, sortedBefore: 900_000, sorted: 350_000))
        }
        if let regions = stats["regions"] {
            found.append(HealthHistoryRow(stats: regions, transaction: 81_000, type: "Delete", status: "Skipped", start: healthDate("2026-12-04 05:00:00"),
                                          seconds: 0.3, rowsBefore: 2, sortedBefore: 2))
        }
        for run in healthRuns.withLock({ $0.vacuums }) {
            found.append(HealthHistoryRow(stats: run.stats, user: 100, transaction: run.transactionID, type: run.type, isAutomatic: false,
                                          status: "Complete", start: run.start, seconds: 1.2, rowsBefore: run.stats.rows,
                                          reclaimable: run.stats.deletedRows, reclaimed: run.reclaimedRows, blocks: run.reclaimedBlocks,
                                          sortedBefore: run.stats.rows - run.stats.unsortedRows, sorted: run.sortedRows))
        }
        found = found.filter { $0.stats.database == state.database }
        if let id = healthWholeNumber(after: "TABLE_ID = ", in: upper) { found = found.filter { $0.stats.id == id } }
        found.sort { $0.start > $1.start }
        let columns: [(name: String, type: String)] = [
            ("user_id", "integer"), ("transaction_id", "bigint"), ("query_id", "bigint"), ("database_name", "character(128)"),
            ("schema_name", "character(128)"), ("table_name", "character(136)"), ("table_id", "integer"), ("vacuum_type", "character(32)"),
            ("is_automatic", "boolean"), ("status", "character(30)"), ("start_time", "timestamp without time zone"),
            ("end_time", "timestamp without time zone"), ("duration", "bigint"), ("rows_before_vacuum", "bigint"), ("size_before_vacuum", "integer"),
            ("reclaimable_rows", "bigint"), ("reclaimed_rows", "bigint"), ("reclaimed_blocks", "bigint"), ("sortedrows_before_vacuum", "bigint"),
            ("sortedrows_after_vacuum", "bigint"),
        ]
        return rows(columns, found.prefix(number(after: " LIMIT ", in: upper) ?? found.count).map(\.values))
    }

    /// SVV_VACUUM_SUMMARY: the vacuums of `orders` and `customers`, and those the sessions ran, newest first.
    private static func healthVacuumSummary(_ text: String, upper: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        var found: [RelationalRow] = []
        for run in healthRuns.withLock({ $0.vacuums }).reversed() where run.stats.database == state.database {
            let partitions = run.sortedRows > 0 ? "4" : "0"
            found.append([run.stats.table, String(run.transactionID), partitions, run.sortedRows > 0 ? "1" : "0", "1200000", String(-run.reclaimedRows),
                          String(run.sortedRows), String(-run.reclaimedBlocks), partitions])
        }
        if state.database == "dev" {
            found += [
                ["orders", "81100", "12", "3", "185000000", "-50000", "350000", "-60", "12"],
                ["customers", "81050", "0", "0", "42000000", "-20000", "0", "-18", "0"],
            ]
        }
        if let name = healthLiteral(after: "TABLE_NAME = ", in: text, upper: upper) { found = found.filter { $0[0] == name } }
        return rows([("table_name", "text"), ("xid", "bigint"), ("sort_partitions", "bigint"), ("merge_increments", "bigint"),
                     ("elapsed_time", "bigint"), ("row_delta", "bigint"), ("sortedrow_delta", "bigint"), ("block_delta", "integer"),
                     ("max_merge_partitions", "integer")],
                    Array(found.prefix(number(after: " LIMIT ", in: upper) ?? found.count)))
    }

    /// STL_VACUUM: one table's vacuums starting, finishing or being skipped, newest first.
    private static func healthVacuumEvents(_ upper: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        var found: [RelationalRow] = state.database != "dev" ? [] : [
            ["81100", "108313", "Finished", "1250000", "1250000", "640", "2026-12-05 22:03:05", "0", "0"],
            ["81100", "108313", "Started", "1300000", "900000", "700", "2026-12-05 22:00:00", "50000", "60"],
            ["81050", "108280", "[VacuumBG] Finished", "120000", "120000", "96", "2026-12-06 03:10:42", "0", "0"],
            ["81050", "108280", "[VacuumBG] Started Delete Only", "140000", "135000", "114", "2026-12-06 03:10:00", "20000", "18"],
            ["81000", "108500", "Skipped(delete only)", "2", "2", "10", "2026-12-04 05:00:00", "0", "0"],
        ]
        for run in healthRuns.withLock({ $0.vacuums }) where run.stats.database == state.database {
            let left = String(run.stats.rows - run.reclaimedRows), blocks = String(run.stats.sizeMB)
            found.append([String(run.transactionID), String(run.stats.id), run.type == "Full" ? "Started" : "Started \(run.type) Only",
                          String(run.stats.rows), String(run.stats.rows - run.stats.unsortedRows), blocks, healthTimestamp(run.start),
                          String(run.stats.deletedRows), String(run.reclaimedBlocks)])
            found.append([String(run.transactionID), String(run.stats.id), "Finished", left, left, blocks,
                          healthTimestamp(run.start.addingTimeInterval(1.2)), "0", "0"])
        }
        if let id = healthWholeNumber(after: "TABLE_ID = ", in: upper) { found = found.filter { $0[1] == String(id) } }
        found.sort { ($0[6] ?? "") > ($1[6] ?? "") }
        return rows([("xid", "bigint"), ("table_id", "integer"), ("status", "character(30)"), ("rows", "bigint"), ("sortedrows", "bigint"),
                     ("blocks", "integer"), ("eventtime", "timestamp without time zone"), ("reclaimable_rows", "bigint"),
                     ("reclaimable_space_mb", "bigint")],
                    Array(found.prefix(number(after: " LIMIT ", in: upper) ?? found.count)))
    }

    // MARK: ANALYZE

    /// ANALYZE [VERBOSE] [table [(columns)]] [PREDICATE COLUMNS | ALL COLUMNS]: each table whose share of changed rows is
    /// below `analyze_threshold_percent` is skipped (one table alone ends with "ANALYZE SKIP"); VERBOSE reports each table
    /// analyzed; PREDICATE COLUMNS on a table queries haven't filtered by analyzes every column, and says so.
    private static func healthAnalyze(_ text: String, state: SampleRedshiftSessionState) -> [RelationalEvent]? {
        var rest = String(text.dropFirst(7).drop { $0.isWhitespace })
        var verbose = false
        if upperCase(rest).hasPrefix("VERBOSE") {
            verbose = true
            rest = String(rest.dropFirst(7).drop { $0.isWhitespace })
        }
        let predicate = upperCase(rest).hasSuffix("PREDICATE COLUMNS")
        var targets = healthStats.filter { $0.database == state.database }
        let name = healthName(rest)
        let named = !name.isEmpty && !["PREDICATE", "ALL"].contains(upperCase(name))
        if named {
            guard let table = table(named: name, state: state) else { return nil }
            targets = healthStats(of: table).map { [$0] } ?? []
        }
        let threshold = Double(setting("analyze_threshold_percent", state: state) ?? "10") ?? 10
        var events: [RelationalEvent] = []
        var skippedAll = !targets.isEmpty
        let now = Date()
        for stats in targets {
            let skips = threshold > 0 && stats.changedPercent < threshold
            if !skips {
                skippedAll = false
                if verbose { events.append(.message(healthInfo("analyzing \"\(stats.schema).\(stats.table)\""))) }
                if predicate, !stats.hasPredicateColumns {
                    events.append(.message(healthInfo("No predicate columns found for \"\(stats.table)\". Analyzing all columns.")))
                }
            }
            let status = skips ? "Skipped" : predicate && stats.hasPredicateColumns ? "PredicateColumn" : "Full"
            healthRuns.withLock { runs in
                runs.nextTransactionID += 1
                runs.analyzes.append(HealthAnalyzeRun(stats: stats, status: status, start: now, threshold: threshold, transactionID: runs.nextTransactionID))
            }
        }
        return events + [done(named && skippedAll ? "ANALYZE SKIP" : "ANALYZE")]
    }

    /// SYS_ANALYZE_HISTORY: Redshift's own ANALYZEs of `orders` and `events`, one of `customers`, and those the sessions
    /// ran, newest first, with `WHERE table_id = n` and LIMIT.
    private static func healthAnalyzeHistory(_ upper: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        var found: [(start: Date, values: RelationalRow)] = [
            (healthDate("2026-12-06 04:00:00"), ["1", "80900", "dev", "public", "orders", "108313", "t", "PredicateColumn", "2026-12-06 04:00:00",
                                                 "2026-12-06 04:00:06", "1250000", "275000", "10", "2026-12-01 04:00:00"]),
            (healthDate("2026-12-06 04:05:00"), ["1", "80905", "dev", "public", "events", "108400", "t", "Skipped", "2026-12-06 04:05:00",
                                                 "2026-12-06 04:05:00.1", "2400000", "0", "10", "2026-12-01 04:05:00"]),
            (healthDate("2026-12-02 10:00:00"), ["100", "80500", "dev", "public", "customers", "108280", "f", "Full", "2026-12-02 10:00:00",
                                                 "2026-12-02 10:00:02", "100000", "3000", "10", "2026-11-20 10:00:00"]),
        ]
        for run in healthRuns.withLock({ $0.analyzes }) {
            let seconds = run.status == "Skipped" ? 0.1 : 2.5
            let threshold = run.threshold == run.threshold.rounded() ? String(Int(run.threshold)) : String(run.threshold)
            found.append((run.start, ["100", String(run.transactionID), run.stats.database, run.stats.schema, run.stats.table, String(run.stats.id), "f",
                                      run.status, healthTimestamp(run.start), healthTimestamp(run.start.addingTimeInterval(seconds)),
                                      String(run.stats.visibleRows), String(Int64(Double(run.stats.visibleRows) * run.stats.changedPercent / 100)),
                                      threshold, nil]))
        }
        found = found.filter { $0.values[2] == state.database }
        if let id = healthWholeNumber(after: "TABLE_ID = ", in: upper) { found = found.filter { $0.values[5] == String(id) } }
        found.sort { $0.start > $1.start }
        return rows([("user_id", "integer"), ("transaction_id", "bigint"), ("database_name", "character(128)"), ("schema_name", "character(128)"),
                     ("table_name", "character(136)"), ("table_id", "integer"), ("is_automatic", "boolean"), ("status", "character(15)"),
                     ("start_time", "timestamp without time zone"), ("end_time", "timestamp without time zone"), ("rows", "double precision"),
                     ("modified_rows", "double precision"), ("analyze_threshold_percent", "integer"),
                     ("last_analyze_time", "timestamp without time zone")],
                    found.prefix(number(after: " LIMIT ", in: upper) ?? found.count).map(\.values))
    }

    // MARK: ANALYZE COMPRESSION

    /// ANALYZE COMPRESSION [table [(columns)]] [COMPROWS n]: an encoding for each column with the space it would save;
    /// sort key columns keep theirs and save nothing.
    private static func healthCompression(_ text: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        let rest = String(text.dropFirst(19).drop { $0.isWhitespace })
        let name = healthName(rest)
        var targets = tables.filter { $0.database == state.database && $0.kind == .table && healthStats(of: $0) != nil }
        var chosen: [String] = []
        if !name.isEmpty, upperCase(name) != "COMPROWS" {
            guard let table = table(named: name, state: state) else { return [.message(error("42P01", "relation \"\(relationName(name))\" does not exist"))] }
            targets = [table]
            if let open = rest.firstIndex(of: "("), let close = rest.firstIndex(of: ")"), open < close {
                chosen = rest[rest.index(after: open)..<close].split(separator: ",").map { unquote(String($0)).lowercased() }
            }
        }
        var found: [RelationalRow] = []
        for table in targets {
            let stats = healthStats(of: table)
            for column in table.columns where chosen.isEmpty || chosen.contains(column.name) {
                let suggestion = column.sortKey == 0 ? stats?.suggestions[column.name] : nil
                let own = column.encoding.isEmpty ? "raw" : column.encoding
                found.append([table.name, column.name, suggestion?.encoding ?? own, suggestion?.saving ?? "0.00"])
            }
        }
        return rows([("Table", "name"), ("Column", "name"), ("Encoding", "character varying(255)"), ("Est_reduction_pct", "numeric(5,2)")], found)
    }

    /// SVV_REDSHIFT_COLUMNS' columns of one made-up table, with their encodings ("none" for RAW) and keys.
    private static func healthColumns(_ text: String, upper: String) -> [RelationalEvent] {
        let database = healthLiteral(after: "DATABASE_NAME = ", in: text, upper: upper)
        let schema = healthLiteral(after: "SCHEMA_NAME = ", in: text, upper: upper)
        let name = healthLiteral(after: "TABLE_NAME = ", in: text, upper: upper)
        let table = tables.first { $0.database == database && $0.schema == schema && $0.name == name }
        let found: [RelationalRow] = (table?.columns ?? []).enumerated().map { index, column in
            let encoding = column.encoding.isEmpty || column.encoding == "raw" ? "none" : column.encoding
            return [column.name, String(index + 1), column.type, encoding, column.distKey ? "t" : "f", String(column.sortKey)]
        }
        return rows([("column_name", "character varying(128)"), ("ordinal_position", "integer"), ("data_type", "character varying(128)"),
                     ("encoding", "character varying(128)"), ("distkey", "boolean"), ("sortkey", "integer")], found)
    }

    // MARK: Storage

    /// STV_NODE_STORAGE_CAPACITY: the cluster's two RA3 nodes, each with its managed storage quota.
    private static func healthNodes() -> [RelationalEvent] {
        rows([("node", "integer"), ("used", "integer"), ("capacity", "integer")], [["0", "1140", "33554432"], ["1", "980", "33554432"]])
    }

    /// SYS_SERVERLESS_USAGE a day at a time: three days of the workgroup's use.
    private static func healthServerlessDays() -> [RelationalEvent] {
        rows([("day", "timestamp without time zone"), ("charged_seconds", "bigint"), ("compute_seconds", "bigint"), ("average_storage", "bigint"),
              ("peak_storage", "bigint")],
             [["2026-12-07 00:00:00", "3840", "3120", "1980", "2010"], ["2026-12-06 00:00:00", "14400", "12960", "1950", "1990"],
              ["2026-12-05 00:00:00", "9600", "8100", "1900", "1940"]])
    }

    /// SYS_SERVERLESS_USAGE's latest minute.
    private static func healthServerlessStorage() -> [RelationalEvent] {
        rows([("end_time", "timestamp without time zone"), ("data_storage", "bigint")], [["2026-12-07 02:30:00", "2010"]])
    }

    // MARK: Reading the statements

    /// Redshift's error for a system view the deployment doesn't have.
    private static func missingRelation(_ name: String) -> [RelationalEvent] {
        [.message(error("42P01", "relation \"\(name)\" does not exist"))]
    }

    /// A string literal's value after a marker (`"SCHEMA" = `) in the statement, read with Redshift's rules: a doubled
    /// quote or a backslash keeps the next character.
    static func healthLiteral(after marker: String, in text: String, upper: String) -> String? {
        guard let range = upper.range(of: marker + "'") else { return nil }
        var value = ""
        var escaped = false
        var index = range.upperBound
        while index < text.endIndex {
            let character = text[index]
            index = text.index(after: index)
            if escaped {
                value.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "'" {
                guard index < text.endIndex, text[index] == "'" else { return value }
                value.append("'")
                index = text.index(after: index)
            } else {
                value.append(character)
            }
        }
        return nil
    }

    /// The whole number after a marker ("TABLE_ID = ").
    static func healthWholeNumber(after marker: String, in upper: String) -> Int64? {
        guard let range = upper.range(of: marker) else { return nil }
        return Int64(upper[range.upperBound...].prefix { $0.isNumber })
    }

    /// A relation's name at the start of a statement's rest, quoted parts and all, up to a space or a parenthesis.
    static func healthName(_ rest: String) -> String {
        var name = ""
        var quoted = false
        for character in rest {
            if character == "\"" { quoted.toggle() }
            if !quoted, character.isWhitespace || character == "(" { break }
            name.append(character)
        }
        return name
    }

    /// An INFO notice.
    static func healthInfo(_ text: String) -> RelationalMessage {
        RelationalMessage(severity: .info, code: "00000", message: text)
    }

    /// A number as Redshift's numeric columns write it: "38.00".
    static func healthDecimal(_ value: Double, places: Int = 2) -> String {
        String(format: "%.\(places)f", value)
    }

    /// A timestamp as the system views write it, in UTC: "2026-12-07 02:30:00.000000".
    static func healthTimestamp(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .nanosecond], from: date)
        return String(format: "%04d-%02d-%02d %02d:%02d:%02d.%06d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0, parts.hour ?? 0,
                      parts.minute ?? 0, parts.second ?? 0, (parts.nanosecond ?? 0) / 1_000)
    }

    /// A UTC timestamp's date ("2026-12-06 03:10:00").
    static func healthDate(_ text: String) -> Date {
        let parts = text.split(whereSeparator: { $0 == "-" || $0 == " " || $0 == ":" }).compactMap { Int($0) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        guard parts.count == 6,
              let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: parts[3], minute: parts[4],
                                                            second: parts[5])) else { return Date(timeIntervalSince1970: 0) }
        return date
    }
}
#endif
