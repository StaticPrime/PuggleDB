import Foundation

// MARK: Statistics

/// A statistics object and how stale it is: a row of the Statistics list.
public struct SQLServerStatisticsHealth: Hashable, Sendable, Identifiable {
    public var table: RelationalObjectRef
    public var name: String
    public var statsID: Int
    /// Made by SQL Server for a query (`_WA_Sys_…`), or by someone, or for an index (neither).
    public var isAutoCreated: Bool
    public var isUserCreated: Bool
    /// Left alone by automatic updates (NORECOMPUTE).
    public var noRecompute: Bool
    /// Filtered statistics, with their filter.
    public var filter: String?
    public var isIncremental: Bool
    public var lastUpdated: Date?
    /// Rows when it was last updated, and how many of them it read.
    public var rows: Int64?
    public var rowsSampled: Int64?
    /// Histogram steps.
    public var steps: Int?
    /// Changes to its leading column since it was last updated.
    public var modifications: Int64?
    /// The sample a later update keeps using (PERSIST_SAMPLE_PERCENT), in percent.
    public var persistedSamplePercent: Double?
    public var columns: [String]

    public var id: String { "\(table.database)/\(table.schema)/\(table.name)/\(statsID)" }

    /// Changes since the last update, as a share of the rows it had then (0…); nil when it was never updated.
    public var modificationRatio: Double? {
        guard let modifications, let rows, rows > 0 else { return nil }
        return Double(modifications) / Double(rows)
    }

    /// The share of rows the last update read, 0–100.
    public var samplePercent: Double? {
        guard let rows, let rowsSampled, rows > 0 else { return nil }
        return Double(rowsSampled) / Double(rows) * 100
    }

    public init(table: RelationalObjectRef, name: String, statsID: Int, isAutoCreated: Bool = false, isUserCreated: Bool = false, noRecompute: Bool = false,
                filter: String? = nil, isIncremental: Bool = false, lastUpdated: Date? = nil, rows: Int64? = nil, rowsSampled: Int64? = nil, steps: Int? = nil,
                modifications: Int64? = nil, persistedSamplePercent: Double? = nil, columns: [String] = []) {
        self.table = table
        self.name = name
        self.statsID = statsID
        self.isAutoCreated = isAutoCreated
        self.isUserCreated = isUserCreated
        self.noRecompute = noRecompute
        self.filter = filter
        self.isIncremental = isIncremental
        self.lastUpdated = lastUpdated
        self.rows = rows
        self.rowsSampled = rowsSampled
        self.steps = steps
        self.modifications = modifications
        self.persistedSamplePercent = persistedSamplePercent
        self.columns = columns
    }
}

/// How much of a table UPDATE STATISTICS reads.
public enum SQLServerStatisticsSample: Hashable, Sendable, Codable {
    /// SQL Server’s own sample size.
    case serverDefault
    /// Every row.
    case fullScan
    /// A share of the rows, 0–100.
    case percent(Double)
    case rows(Int64)
    /// The sample each statistics object last used.
    case resample
}

// MARK: Integrity

/// How DBCC CHECKDB checks a database.
public struct SQLServerIntegrityCheckOptions: Hashable, Sendable, Codable {
    /// Only the physical structure (PHYSICAL_ONLY): much faster on big databases, and it still finds torn pages and
    /// checksum failures.
    public var physicalOnly: Bool
    /// Also checks that values are valid for their types (DATA_PURITY); not with `physicalOnly`.
    public var dataPurity: Bool
    /// Also checks indexed views, XML and spatial indexes logically (EXTENDED_LOGICAL_CHECKS).
    public var extendedLogicalChecks: Bool
    /// Skips nonclustered indexes (NOINDEX).
    public var skipsNonclusteredIndexes: Bool
    /// Takes locks instead of a snapshot (TABLOCK): faster, but blocks writes.
    public var tableLock: Bool
    public var maxDegreeOfParallelism: Int?

    public init(physicalOnly: Bool = false, dataPurity: Bool = false, extendedLogicalChecks: Bool = false, skipsNonclusteredIndexes: Bool = false,
                tableLock: Bool = false, maxDegreeOfParallelism: Int? = nil) {
        self.physicalOnly = physicalOnly
        self.dataPurity = dataPurity
        self.extendedLogicalChecks = extendedLogicalChecks
        self.skipsNonclusteredIndexes = skipsNonclusteredIndexes
        self.tableLock = tableLock
        self.maxDegreeOfParallelism = maxDegreeOfParallelism
    }
}

/// What an integrity check found.
public struct SQLServerIntegrityCheckResult: Hashable, Sendable {
    public var database: String
    public var allocationErrors: Int
    public var consistencyErrors: Int
    /// The least repair that fixes what was found (“repair_allow_data_loss”, “repair_rebuild”); nil when nothing was.
    public var repairLevel: String?
    /// The errors DBCC CHECKDB reported, each object’s problem; the summary isn’t among them.
    public var errors: [RelationalMessage]
    /// Everything else it said.
    public var messages: [RelationalMessage]
    public var elapsed: Duration

    public init(database: String, allocationErrors: Int = 0, consistencyErrors: Int = 0, repairLevel: String? = nil, errors: [RelationalMessage] = [],
                messages: [RelationalMessage] = [], elapsed: Duration = .zero) {
        self.database = database
        self.allocationErrors = allocationErrors
        self.consistencyErrors = consistencyErrors
        self.repairLevel = repairLevel
        self.errors = errors
        self.messages = messages
        self.elapsed = elapsed
    }

    /// The check found damage.
    public var foundProblems: Bool { allocationErrors > 0 || consistencyErrors > 0 || !errors.isEmpty }

    /// The outcome in a sentence: “DBCC CHECKDB found no problems in shop.”, “DBCC CHECKDB found 0 allocation errors
    /// and 2 consistency errors in shop; REPAIR_ALLOW_DATA_LOSS is the least repair that fixes them.”
    public var summary: String {
        guard foundProblems else { return "DBCC CHECKDB found no problems in \(database)." }
        var text = "DBCC CHECKDB found \(allocationErrors) allocation error\(allocationErrors == 1 ? "" : "s") and \(consistencyErrors) consistency error\(consistencyErrors == 1 ? "" : "s") in \(database)"
        if allocationErrors == 0, consistencyErrors == 0 { text = "DBCC CHECKDB reported \(errors.count) error\(errors.count == 1 ? "" : "s") in \(database)" }
        if let repairLevel { text += "; \(repairLevel.uppercased()) is the least repair that fixes them" }
        return text + "."
    }
}

/// When a database last passed an integrity check.
public struct SQLServerIntegrityCheckRecord: Hashable, Sendable, Identifiable {
    public var database: String
    /// When DBCC CHECKDB last finished without finding damage; nil when it never has.
    public var lastGoodCheck: Date?

    public var id: String { database }

    public init(database: String, lastGoodCheck: Date? = nil) {
        self.database = database
        self.lastGoodCheck = lastGoodCheck
    }
}

// MARK: Reading and writing

/// Statistics and integrity checks: their queries and statements, and how DBCC CHECKDB’s messages read.
enum SQLServerHealthStatements {
    typealias Admin = SQLServerServerAdmin

    static func statisticsQuery(table: RelationalObjectRef?) -> String {
        let columns = Admin.jsonNames("c.name", from: """
            sys.stats_columns AS sc JOIN sys.columns AS c ON c.object_id = sc.object_id AND c.column_id = sc.column_id \
            WHERE sc.object_id = s.object_id AND sc.stats_id = s.stats_id
            """, orderBy: "sc.stats_column_id")
        return """
            SELECT OBJECT_SCHEMA_NAME(s.object_id) AS schema_name, OBJECT_NAME(s.object_id) AS table_name, s.name AS stats_name, s.stats_id,
                   CONVERT(int, s.auto_created) AS auto_created, CONVERT(int, s.user_created) AS user_created, CONVERT(int, s.no_recompute) AS no_recompute,
                   s.filter_definition, CONVERT(int, s.is_incremental) AS is_incremental, \(Admin.utcText(local: "sp.last_updated")) AS last_updated,
                   sp.rows, sp.rows_sampled, sp.steps, sp.modification_counter, sp.persisted_sample_percent, \(columns) AS columns
            FROM sys.stats AS s
            JOIN sys.objects AS o ON o.object_id = s.object_id AND o.type IN ('U', 'V') AND o.is_ms_shipped = 0
            OUTER APPLY sys.dm_db_stats_properties(s.object_id, s.stats_id) AS sp
            \(table.map { "WHERE s.object_id = \(SQLServerIndexStatements.objectArgument($0))" } ?? "")
            ORDER BY sp.modification_counter DESC, schema_name, table_name, stats_name
            """
    }

    static func statistics(from row: Admin.Row, database: String) -> SQLServerStatisticsHealth? {
        guard let name = row.text("stats_name"), let table = row.text("table_name") else { return nil }
        return SQLServerStatisticsHealth(
            table: RelationalObjectRef(database: database, schema: row.string("schema_name"), name: table), name: name, statsID: row.int("stats_id") ?? 0,
            isAutoCreated: row.flag("auto_created"), isUserCreated: row.flag("user_created"), noRecompute: row.flag("no_recompute"),
            filter: row.text("filter_definition"), isIncremental: row.flag("is_incremental"), lastUpdated: row.date("last_updated"), rows: row.int64("rows"),
            rowsSampled: row.int64("rows_sampled"), steps: row.int("steps"), modifications: row.int64("modification_counter"),
            persistedSamplePercent: row.double("persisted_sample_percent"), columns: row.names("columns"))
    }

    static func updateStatistics(table: RelationalObjectRef, statistics: String?, sample: SQLServerStatisticsSample, persistSamplePercent: Bool,
                                 noRecompute: Bool) -> SQLServerAdminChange {
        var statement = "UPDATE STATISTICS \(Admin.quote(table))"
        if let statistics, !statistics.isEmpty { statement += " " + Admin.quote(statistics) }
        var options: [String] = []
        switch sample {
        case .serverDefault: break
        case .fullScan: options.append("FULLSCAN")
        case .percent(let percent): options.append("SAMPLE \(Admin.decimal(min(max(percent, 0), 100))) PERCENT")
        case .rows(let rows): options.append("SAMPLE \(max(rows, 0)) ROWS")
        case .resample: options.append("RESAMPLE")
        }
        switch sample {
        case .fullScan, .percent, .rows: if persistSamplePercent { options.append("PERSIST_SAMPLE_PERCENT = ON") }
        case .serverDefault, .resample: break
        }
        if noRecompute { options.append("NORECOMPUTE") }
        if !options.isEmpty { statement += " WITH " + options.joined(separator: ", ") }
        var notes: [String] = []
        if noRecompute { notes.append("NORECOMPUTE stops automatic updates of these statistics until they’re updated without it.") }
        return SQLServerAdminChange(batches: [statement], database: table.database, notes: notes)
    }

    // MARK: Integrity

    /// `DBCC CHECKDB (N'shop') WITH …`; DBCC takes only constants and variables, so a name one literal can’t hold is set in
    /// a variable first.
    static func checkStatement(database: String, options: SQLServerIntegrityCheckOptions) -> String {
        var variables = TSQLVariables()
        var target = variables.text(database)
        if options.skipsNonclusteredIndexes { target += ", NOINDEX" }
        var with = ["NO_INFOMSGS", "ALL_ERRORMSGS"]
        if options.physicalOnly {
            with.append("PHYSICAL_ONLY")
        } else if options.dataPurity {
            with.append("DATA_PURITY")
        }
        if options.extendedLogicalChecks && !options.physicalOnly { with.append("EXTENDED_LOGICAL_CHECKS") }
        if options.tableLock { with.append("TABLOCK") }
        if let maxDOP = options.maxDegreeOfParallelism, maxDOP >= 0 { with.append("MAXDOP = \(maxDOP)") }
        return variables.statement("DBCC CHECKDB (\(target)) WITH " + with.joined(separator: ", "))
    }

    /// DBCC CHECKDB’s summary (8989) and minimum repair level (8958) read out of its messages; every other error is a
    /// problem it found.
    static func result(database: String, messages: [RelationalMessage], elapsed: Duration) -> SQLServerIntegrityCheckResult {
        var result = SQLServerIntegrityCheckResult(database: database, elapsed: elapsed)
        for message in messages {
            let text = message.message
            if message.number == 8989 || text.contains("CHECKDB found") {
                let numbers = text.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
                if numbers.count >= 2 {
                    result.allocationErrors = numbers[0]
                    result.consistencyErrors = numbers[1]
                }
            } else if message.number == 8958 || text.contains("minimum repair level") {
                result.repairLevel = text.split(separator: " ").first.map(String.init)
            } else if message.isError {
                result.errors.append(message)
            } else {
                result.messages.append(message)
            }
        }
        return result
    }

    static let lastGoodChecksQuery = """
        SELECT d.name, \(Admin.utcText(local: "CONVERT(datetime, DATABASEPROPERTYEX(d.name, 'LastGoodCheckDbTime'))")) AS last_good
        FROM sys.databases AS d
        WHERE d.state = 0 AND d.name <> N'tempdb'
        ORDER BY d.name
        """

    /// SQL Server writes “never” as 1900-01-01.
    static func lastGood(_ date: Date?) -> Date? {
        guard let date, date.timeIntervalSince1970 > -2_208_988_800 + 86_400 * 366 else { return nil }
        return date
    }
}

/// Health: index fragmentation and the maintenance it calls for, index usage, missing indexes, statistics, and
/// integrity checks. Reads run in the database they’re about; changes come back as `SQLServerAdminChange`s.
public enum SQLServerHealth {
    typealias Admin = SQLServerServerAdmin

    // MARK: Indexes

    /// Every rowstore index’s fragmentation in a database (or one table), one row per partition, the largest first,
    /// with what it needs under `thresholds`; then columnstore indexes, judged by their deleted rows. LIMITED is fast
    /// and leaves page density out; SAMPLED and DETAILED read more and say how full pages are.
    public static func indexFragmentation(in database: String, table: RelationalObjectRef? = nil, mode: SQLServerScanMode = .limited,
                                          thresholds: SQLServerIndexThresholds = SQLServerIndexThresholds(),
                                          session: any SQLServerSession) async throws -> [SQLServerIndexFragmentation] {
        let refusal = Admin.stateRefusal("Reading index fragmentation", server: session.server)
        let rows = try await Admin.rows(SQLServerIndexStatements.fragmentationQuery(table: table, mode: mode), in: database, session: session, refusal: refusal)
        var list = rows.compactMap { SQLServerIndexStatements.fragmentation(from: $0, database: database, thresholds: thresholds) }
        let columnstore = try await Admin.rows(SQLServerIndexStatements.columnstoreQuery(table: table), in: database, session: session, refusal: refusal)
        list += columnstore.compactMap { SQLServerIndexStatements.columnstore(from: $0, database: database, thresholds: thresholds) }
        return list
    }

    /// Whether this server rebuilds indexes online (Enterprise and Developer editions, and Azure).
    public static func supportsOnlineIndexOperations(server: SQLServerServerInfo) -> Bool {
        SQLServerIndexStatements.supportsOnline(server)
    }

    /// The ALTER INDEX statements that give each index what it needs (or `action`, for all of them): REORGANIZE (with
    /// COMPRESS_ALL_ROW_GROUPS for columnstore), or REBUILD with the options this server allows, naming the partition
    /// of a partitioned index. Indexes that need nothing are left out.
    public static func indexMaintenance(_ indexes: [SQLServerIndexFragmentation], action: SQLServerIndexAction? = nil,
                                        options: SQLServerIndexMaintenanceOptions = SQLServerIndexMaintenanceOptions(),
                                        server: SQLServerServerInfo) -> SQLServerAdminChange {
        SQLServerIndexStatements.maintenance(indexes, action: action, options: options, server: server)
    }

    /// How each index in a database has been used since SQL Server started, the least-read first (with the most writes
    /// first among them), so unused indexes that cost writes come first.
    public static func indexUsage(in database: String, session: any SQLServerSession) async throws -> SQLServerIndexUsageReport {
        let sets = try await Admin.resultSets(SQLServerIndexStatements.usageQuery(server: session.server), in: database, session: session,
                                              refusal: Admin.stateRefusal("Reading index usage", server: session.server))
        return SQLServerIndexUsageReport(since: sets.first?.first?.date("since"),
                                         indexes: (sets.dropFirst().first ?? []).compactMap { SQLServerIndexStatements.usage(from: $0, database: database) })
    }

    /// DROP INDEX for an index, with notes on why to be careful.
    public static func dropIndex(_ index: SQLServerIndexUsage) -> SQLServerAdminChange {
        SQLServerIndexStatements.dropIndex(index)
    }

    /// The indexes the query optimizer wished it had, the most promising first, in one database or (nil) across the
    /// server, each with a named CREATE INDEX to consider. The server forgets them when it restarts.
    public static func missingIndexes(in database: String? = nil, limit: Int = 50, session: any SQLServerSession) async throws -> [SQLServerMissingIndex] {
        let rows = try await Admin.rows(SQLServerIndexStatements.missingIndexesQuery(database: database, limit: limit),
                                        in: database ?? session.defaultDatabase, session: session,
                                        refusal: Admin.stateRefusal("Reading missing indexes", server: session.server))
        return rows.compactMap(SQLServerIndexStatements.missingIndex(from:))
    }

    /// A missing index’s CREATE INDEX as a change to show and run, in its database.
    public static func createIndex(_ index: SQLServerMissingIndex) -> SQLServerAdminChange {
        SQLServerAdminChange(batches: [index.createStatement], database: index.table.database,
                             notes: ["This is the query optimizer’s suggestion: check it against the table’s indexes first, since a similar one may do."])
    }

    // MARK: Statistics

    /// Every statistics object in a database (or one table), the most changed since its last update first.
    public static func statistics(in database: String, table: RelationalObjectRef? = nil, session: any SQLServerSession) async throws -> [SQLServerStatisticsHealth] {
        let rows = try await Admin.rows(SQLServerHealthStatements.statisticsQuery(table: table), in: database, session: session)
        return rows.compactMap { SQLServerHealthStatements.statistics(from: $0, database: database) }
    }

    /// UPDATE STATISTICS for a table (or one of its statistics objects), with the sample chosen.
    public static func updateStatistics(of table: RelationalObjectRef, statistics: String? = nil, sample: SQLServerStatisticsSample = .serverDefault,
                                        persistSamplePercent: Bool = false, noRecompute: Bool = false) -> SQLServerAdminChange {
        SQLServerHealthStatements.updateStatistics(table: table, statistics: statistics, sample: sample, persistSamplePercent: persistSamplePercent,
                                                   noRecompute: noRecompute)
    }

    /// `sp_updatestats`: updates every statistics object in a database that has changed since its last update.
    public static func updateAllStatistics(in database: String) -> SQLServerAdminChange {
        SQLServerAdminChange(batches: ["EXEC sys.sp_updatestats"], database: database)
    }

    // MARK: Integrity

    /// `DBCC CHECKDB (N'shop') WITH NO_INFOMSGS, ALL_ERRORMSGS, …` as a change to show.
    public static func integrityCheck(of database: String, options: SQLServerIntegrityCheckOptions = SQLServerIntegrityCheckOptions()) -> SQLServerAdminChange {
        SQLServerAdminChange(batches: [SQLServerHealthStatements.checkStatement(database: database, options: options)], database: database,
                             notes: options.tableLock ? ["TABLOCK blocks writes to each table while it’s checked."] : [])
    }

    /// Runs DBCC CHECKDB and reads what it found: the summary’s allocation and consistency errors, the least repair
    /// level, and each error. Damage found is the result, not a thrown error; the run throws only when it couldn’t run
    /// (a permission it lacks, a lost connection). It can take hours on a big database: the time limit is generous.
    public static func checkIntegrity(of database: String, options: SQLServerIntegrityCheckOptions = SQLServerIntegrityCheckOptions(),
                                      session: any SQLServerSession) async throws -> SQLServerIntegrityCheckResult {
        let statement = SQLServerHealthStatements.checkStatement(database: database, options: options)
        let start = ContinuousClock.now
        let messages = try await session.withConnection(to: database) { connection in
            var messages: [RelationalMessage] = []
            for try await event in connection.run(statement, parameters: [], options: RelationalExecuteOptions(timeout: SQLServerAdminChange.timeout)) {
                if case .message(let message) = event { messages.append(message) }
            }
            // Stopped between its events, a run ends without an error, as if it had found no more.
            try Task.checkCancellation()
            return messages
        }
        if messages.contains(where: { $0.isError && Admin.permissionErrors.contains($0.number ?? 0) }) {
            throw DatabaseError.configuration(message: Admin.refusal("Checking \(database)’s integrity", needs: "db_owner (or sysadmin)"))
        }
        return SQLServerHealthStatements.result(database: database, messages: messages, elapsed: ContinuousClock.now - start)
    }

    /// When each online database last passed DBCC CHECKDB (`DATABASEPROPERTYEX(…, 'LastGoodCheckDbTime')`), nil for
    /// never. The error log has each check’s line too (`SQLServerErrorLog`, searching “DBCC CHECKDB”).
    public static func lastGoodIntegrityChecks(session: any SQLServerSession) async throws -> [SQLServerIntegrityCheckRecord] {
        let rows = try await Admin.rows(SQLServerHealthStatements.lastGoodChecksQuery, in: session.defaultDatabase, session: session)
        return rows.compactMap { row in
            row.text("name").map { SQLServerIntegrityCheckRecord(database: $0, lastGoodCheck: SQLServerHealthStatements.lastGood(row.date("last_good"))) }
        }
    }
}
