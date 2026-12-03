import Foundation

// MARK: Fragmentation

/// How thoroughly `sys.dm_db_index_physical_stats` reads an index: LIMITED reads only the pages above the leaf (fast,
/// no page density), SAMPLED reads 1% of the leaf pages of large indexes, DETAILED reads every page.
public enum SQLServerScanMode: String, Hashable, Sendable, Codable, CaseIterable {
    case limited = "LIMITED"
    case sampled = "SAMPLED"
    case detailed = "DETAILED"
}

/// When an index is worth maintaining: the long-standing rule of thumb, which the person can change. SQL Server’s own
/// guidance warns that fixed thresholds aren’t a law; they’re defaults to start from.
public struct SQLServerIndexThresholds: Hashable, Sendable, Codable {
    /// Fragmentation, in percent, above which an index is reorganized.
    public var reorganizeAbove: Double
    /// Fragmentation, in percent, above which it’s rebuilt instead.
    public var rebuildAbove: Double
    /// Indexes with fewer pages are left alone: their fragmentation doesn’t matter.
    public var minimumPageCount: Int
    /// Deleted rows, in percent of a columnstore index’s rows, above which it’s reorganized.
    public var columnstoreDeletedAbove: Double

    public init(reorganizeAbove: Double = 5, rebuildAbove: Double = 30, minimumPageCount: Int = 1000, columnstoreDeletedAbove: Double = 20) {
        self.reorganizeAbove = reorganizeAbove
        self.rebuildAbove = rebuildAbove
        self.minimumPageCount = minimumPageCount
        self.columnstoreDeletedAbove = columnstoreDeletedAbove
    }
}

/// What an index needs.
public enum SQLServerIndexAction: String, Hashable, Sendable, Codable, CaseIterable {
    case none
    case reorganize
    case rebuild
}

/// One index (or one partition of it) and how fragmented it is: a row of the Index Health list.
public struct SQLServerIndexFragmentation: Hashable, Sendable, Identifiable {
    public var table: RelationalObjectRef
    public var index: String
    public var indexID: Int
    /// “CLUSTERED”, “NONCLUSTERED”, “CLUSTERED COLUMNSTORE”, “NONCLUSTERED COLUMNSTORE”.
    public var kind: String
    public var partition: Int
    /// How many partitions the index has; with more than one, maintenance names the partition.
    public var partitionCount: Int
    /// Out-of-order pages, in percent (for a columnstore index, its deleted rows).
    public var fragmentationPercent: Double
    /// How full its pages are, in percent; nil in LIMITED mode and for columnstore indexes.
    public var pageDensityPercent: Double?
    public var pageCount: Int64
    public var recordCount: Int64?
    /// A columnstore index’s deleted rows, in percent of its rows.
    public var deletedRowsPercent: Double?
    public var isColumnstore: Bool
    public var recommendation: SQLServerIndexAction
    /// Why, in a sentence: “Fragmentation is 42%, above 30%.”
    public var reason: String

    public var id: String { "\(table.database)/\(table.schema)/\(table.name)/\(indexID)/\(partition)" }

    public init(table: RelationalObjectRef, index: String, indexID: Int, kind: String = "NONCLUSTERED", partition: Int = 1, partitionCount: Int = 1,
                fragmentationPercent: Double = 0, pageDensityPercent: Double? = nil, pageCount: Int64 = 0, recordCount: Int64? = nil,
                deletedRowsPercent: Double? = nil, isColumnstore: Bool = false, recommendation: SQLServerIndexAction = .none, reason: String = "") {
        self.table = table
        self.index = index
        self.indexID = indexID
        self.kind = kind
        self.partition = partition
        self.partitionCount = partitionCount
        self.fragmentationPercent = fragmentationPercent
        self.pageDensityPercent = pageDensityPercent
        self.pageCount = pageCount
        self.recordCount = recordCount
        self.deletedRowsPercent = deletedRowsPercent
        self.isColumnstore = isColumnstore
        self.recommendation = recommendation
        self.reason = reason
    }
}

/// How index maintenance runs.
public struct SQLServerIndexMaintenanceOptions: Hashable, Sendable, Codable {
    /// Rebuilds without blocking writes (ONLINE = ON) where the edition allows it (Enterprise and Developer, and
    /// Azure); elsewhere rebuilds run offline, and a note says so.
    public var online: Bool
    /// A rebuild that can pause and resume (RESUMABLE = ON): SQL Server 2017 and later, online only, whole indexes only.
    public var resumable: Bool
    /// Processors a rebuild may use; nil for the server’s setting.
    public var maxDegreeOfParallelism: Int?
    /// Sorts in tempdb rather than in the database.
    public var sortsInTempDB: Bool
    /// The fill factor a rebuild leaves pages at; nil keeps the index’s own. Not for a single partition.
    public var fillFactor: Int?
    /// Reorganizing compacts large values too (LOB_COMPACTION, on by default).
    public var compactsLargeValues: Bool

    public init(online: Bool = false, resumable: Bool = false, maxDegreeOfParallelism: Int? = nil, sortsInTempDB: Bool = false, fillFactor: Int? = nil,
                compactsLargeValues: Bool = true) {
        self.online = online
        self.resumable = resumable
        self.maxDegreeOfParallelism = maxDegreeOfParallelism
        self.sortsInTempDB = sortsInTempDB
        self.fillFactor = fillFactor
        self.compactsLargeValues = compactsLargeValues
    }
}

// MARK: Usage and missing indexes

/// How an index has been used since SQL Server started: reads that used it and writes that had to keep it up to date.
public struct SQLServerIndexUsage: Hashable, Sendable, Identifiable {
    public var table: RelationalObjectRef
    public var index: String
    public var indexID: Int
    public var kind: String
    public var isPrimaryKey: Bool
    public var isUnique: Bool
    /// It backs a UNIQUE constraint.
    public var isUniqueConstraint: Bool
    public var userSeeks: Int64
    public var userScans: Int64
    public var userLookups: Int64
    public var userUpdates: Int64
    public var lastSeek: Date?
    public var lastScan: Date?
    public var lastLookup: Date?
    public var lastUpdate: Date?
    public var sizeKB: Int64?

    public var id: String { "\(table.database)/\(table.schema)/\(table.name)/\(indexID)" }

    /// Seeks, scans and lookups together.
    public var reads: Int64 { userSeeks + userScans + userLookups }

    /// A nonclustered index nothing has read since SQL Server started, which isn’t a key or a constraint: it costs
    /// every write and may not be needed (counters start again at each restart).
    public var isUnused: Bool {
        reads == 0 && kind == "NONCLUSTERED" && !isPrimaryKey && !isUniqueConstraint
    }

    public init(table: RelationalObjectRef, index: String, indexID: Int, kind: String = "NONCLUSTERED", isPrimaryKey: Bool = false, isUnique: Bool = false,
                isUniqueConstraint: Bool = false, userSeeks: Int64 = 0, userScans: Int64 = 0, userLookups: Int64 = 0, userUpdates: Int64 = 0,
                lastSeek: Date? = nil, lastScan: Date? = nil, lastLookup: Date? = nil, lastUpdate: Date? = nil, sizeKB: Int64? = nil) {
        self.table = table
        self.index = index
        self.indexID = indexID
        self.kind = kind
        self.isPrimaryKey = isPrimaryKey
        self.isUnique = isUnique
        self.isUniqueConstraint = isUniqueConstraint
        self.userSeeks = userSeeks
        self.userScans = userScans
        self.userLookups = userLookups
        self.userUpdates = userUpdates
        self.lastSeek = lastSeek
        self.lastScan = lastScan
        self.lastLookup = lastLookup
        self.lastUpdate = lastUpdate
        self.sizeKB = sizeKB
    }
}

/// A database’s index usage, with when the counters started.
public struct SQLServerIndexUsageReport: Hashable, Sendable {
    /// When SQL Server started, since which the counters count; nil on Azure SQL Database, which doesn’t say.
    public var since: Date?
    public var indexes: [SQLServerIndexUsage]

    public init(since: Date? = nil, indexes: [SQLServerIndexUsage] = []) {
        self.since = since
        self.indexes = indexes
    }
}

/// An index the query optimizer wished it had, with how much it thinks the index would have helped.
public struct SQLServerMissingIndex: Hashable, Sendable, Identifiable {
    public var table: RelationalObjectRef
    /// Columns compared with `=`, then with other comparisons, then those only read (INCLUDE).
    public var equalityColumns: [String]
    public var inequalityColumns: [String]
    public var includedColumns: [String]
    public var userSeeks: Int64
    public var userScans: Int64
    /// The average cost of the queries that wanted it, and the share of it the index would save, in percent.
    public var averageQueryCost: Double
    public var averageImpact: Double
    public var lastSeek: Date?
    /// Cost × impact × uses: worth a look above 100,000.
    public var score: Double
    /// The CREATE INDEX that would make it, named after its table and columns. It’s a suggestion: compare it with the
    /// table’s indexes before running it.
    public var createStatement: String

    public var id: String { table.displayName + "/" + createStatement }

    public init(table: RelationalObjectRef, equalityColumns: [String] = [], inequalityColumns: [String] = [], includedColumns: [String] = [], userSeeks: Int64 = 0,
                userScans: Int64 = 0, averageQueryCost: Double = 0, averageImpact: Double = 0, lastSeek: Date? = nil, score: Double = 0, createStatement: String = "") {
        self.table = table
        self.equalityColumns = equalityColumns
        self.inequalityColumns = inequalityColumns
        self.includedColumns = includedColumns
        self.userSeeks = userSeeks
        self.userScans = userScans
        self.averageQueryCost = averageQueryCost
        self.averageImpact = averageImpact
        self.lastSeek = lastSeek
        self.score = score
        self.createStatement = createStatement
    }
}

// MARK: Reading and writing

/// Index health: fragmentation and the maintenance it calls for, usage, and missing indexes.
enum SQLServerIndexStatements {
    typealias Admin = SQLServerServerAdmin

    static func objectArgument(_ table: RelationalObjectRef?) -> String {
        table.map { "OBJECT_ID(\(Admin.literal(Admin.quote($0))))" } ?? "NULL"
    }

    /// Rowstore B-tree indexes’ leaf level, one row per partition, the largest first. Heaps, SQL Server’s own tables
    /// and large-value allocation units are left out.
    static func fragmentationQuery(table: RelationalObjectRef?, mode: SQLServerScanMode) -> String {
        """
        SELECT OBJECT_SCHEMA_NAME(ips.object_id) AS schema_name, OBJECT_NAME(ips.object_id) AS table_name, i.name AS index_name, ips.index_id, i.type_desc,
               ips.partition_number,
               (SELECT COUNT(*) FROM sys.partitions AS p WHERE p.object_id = ips.object_id AND p.index_id = ips.index_id) AS partition_count,
               ips.avg_fragmentation_in_percent, ips.avg_page_space_used_in_percent, ips.page_count, ips.record_count
        FROM sys.dm_db_index_physical_stats(DB_ID(), \(objectArgument(table)), NULL, NULL, '\(mode.rawValue)') AS ips
        JOIN sys.indexes AS i ON i.object_id = ips.object_id AND i.index_id = ips.index_id
        WHERE ips.index_id > 0 AND i.type IN (1, 2) AND ips.alloc_unit_type_desc = N'IN_ROW_DATA' AND (ips.index_level = 0 OR ips.index_level IS NULL)
          AND OBJECTPROPERTY(ips.object_id, 'IsMSShipped') = 0
        ORDER BY ips.page_count DESC
        """
    }

    /// Columnstore indexes’ compressed row groups, added up per partition: their rows, deleted rows and size.
    static func columnstoreQuery(table: RelationalObjectRef?) -> String {
        """
        SELECT OBJECT_SCHEMA_NAME(i.object_id) AS schema_name, OBJECT_NAME(i.object_id) AS table_name, i.name AS index_name, i.index_id, i.type_desc,
               rg.partition_number,
               (SELECT COUNT(*) FROM sys.partitions AS p WHERE p.object_id = i.object_id AND p.index_id = i.index_id) AS partition_count,
               SUM(rg.total_rows) AS total_rows, SUM(ISNULL(rg.deleted_rows, 0)) AS deleted_rows, SUM(rg.size_in_bytes) AS size_bytes
        FROM sys.dm_db_column_store_row_group_physical_stats AS rg
        JOIN sys.indexes AS i ON i.object_id = rg.object_id AND i.index_id = rg.index_id
        WHERE rg.state_desc = N'COMPRESSED' AND OBJECTPROPERTY(i.object_id, 'IsMSShipped') = 0\(table.map { " AND i.object_id = \(objectArgument($0))" } ?? "")
        GROUP BY i.object_id, i.name, i.index_id, i.type_desc, rg.partition_number
        ORDER BY size_bytes DESC
        """
    }

    static func percent(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "en_US"))) + "%"
    }

    /// What a rowstore index needs under the thresholds, and why.
    static func recommendation(fragmentation: Double, density: Double?, pages: Int64, thresholds: SQLServerIndexThresholds) -> (SQLServerIndexAction, String) {
        if pages < Int64(thresholds.minimumPageCount) {
            return (.none, "It has \(TransferText.number(Int(pages))) pages, under \(TransferText.number(thresholds.minimumPageCount)): too small for fragmentation to matter.")
        }
        let densityNote = density.map { " Its pages are \(percent($0)) full." } ?? ""
        if fragmentation > thresholds.rebuildAbove {
            return (.rebuild, "Fragmentation is \(percent(fragmentation)), above \(percent(thresholds.rebuildAbove))." + densityNote)
        }
        if fragmentation > thresholds.reorganizeAbove {
            return (.reorganize, "Fragmentation is \(percent(fragmentation)), above \(percent(thresholds.reorganizeAbove))." + densityNote)
        }
        return (.none, "Fragmentation is \(percent(fragmentation)), under \(percent(thresholds.reorganizeAbove))." + densityNote)
    }

    static func fragmentation(from row: Admin.Row, database: String, thresholds: SQLServerIndexThresholds) -> SQLServerIndexFragmentation? {
        guard let name = row.text("index_name"), let table = row.text("table_name") else { return nil }
        let fragmentation = row.double("avg_fragmentation_in_percent") ?? 0
        let density = row.double("avg_page_space_used_in_percent")
        let pages = row.int64("page_count") ?? 0
        let (action, reason) = recommendation(fragmentation: fragmentation, density: density, pages: pages, thresholds: thresholds)
        return SQLServerIndexFragmentation(
            table: RelationalObjectRef(database: database, schema: row.string("schema_name"), name: table), index: name, indexID: row.int("index_id") ?? 0,
            kind: row.trimmed("type_desc") ?? "NONCLUSTERED", partition: row.int("partition_number") ?? 1, partitionCount: row.int("partition_count") ?? 1,
            fragmentationPercent: fragmentation, pageDensityPercent: density, pageCount: pages, recordCount: row.int64("record_count"),
            recommendation: action, reason: reason)
    }

    static func columnstore(from row: Admin.Row, database: String, thresholds: SQLServerIndexThresholds) -> SQLServerIndexFragmentation? {
        guard let name = row.text("index_name"), let table = row.text("table_name") else { return nil }
        let total = row.double("total_rows") ?? 0
        let deleted = row.double("deleted_rows") ?? 0
        let share = total > 0 ? deleted / total * 100 : 0
        let pages = (row.int64("size_bytes") ?? 0) / 8192
        let action: SQLServerIndexAction = share > thresholds.columnstoreDeletedAbove ? .reorganize : .none
        let reason = action == .reorganize
            ? "\(percent(share)) of its rows are deleted, above \(percent(thresholds.columnstoreDeletedAbove)); reorganizing removes them."
            : "\(percent(share)) of its rows are deleted, under \(percent(thresholds.columnstoreDeletedAbove))."
        return SQLServerIndexFragmentation(
            table: RelationalObjectRef(database: database, schema: row.string("schema_name"), name: table), index: name, indexID: row.int("index_id") ?? 0,
            kind: row.trimmed("type_desc") ?? "CLUSTERED COLUMNSTORE", partition: row.int("partition_number") ?? 1, partitionCount: row.int("partition_count") ?? 1,
            fragmentationPercent: share, pageCount: pages, recordCount: Int64(total), deletedRowsPercent: share, isColumnstore: true, recommendation: action,
            reason: reason)
    }

    /// Online index operations: Enterprise and Developer editions, and Azure.
    static func supportsOnline(_ server: SQLServerServerInfo) -> Bool {
        server.engineEdition == .enterprise || server.engineEdition.isCloud
    }

    /// Resumable index rebuilds: SQL Server 2017 and later, and Azure.
    static func supportsResumable(_ server: SQLServerServerInfo) -> Bool {
        server.engineEdition.isCloud || server.majorVersion >= 14
    }

    /// The ALTER INDEX that does `action` to one index (or its partition, when it has several).
    static func statement(for item: SQLServerIndexFragmentation, action: SQLServerIndexAction, options: SQLServerIndexMaintenanceOptions,
                          server: SQLServerServerInfo) -> String? {
        let target = "ALTER INDEX \(Admin.quote(item.index)) ON \(Admin.quote(item.table))"
        let partition = item.partitionCount > 1 ? " PARTITION = \(item.partition)" : ""
        switch action {
        case .none:
            return nil
        case .reorganize:
            if item.isColumnstore { return "\(target) REORGANIZE\(partition) WITH (COMPRESS_ALL_ROW_GROUPS = ON)" }
            return "\(target) REORGANIZE\(partition)" + (options.compactsLargeValues ? "" : " WITH (LOB_COMPACTION = OFF)")
        case .rebuild:
            var with: [String] = []
            let online = options.online && supportsOnline(server)
            if online { with.append("ONLINE = ON") }
            if online && options.resumable && supportsResumable(server) && partition.isEmpty { with.append("RESUMABLE = ON") }
            if let maxDOP = options.maxDegreeOfParallelism, maxDOP >= 0 { with.append("MAXDOP = \(maxDOP)") }
            if options.sortsInTempDB { with.append("SORT_IN_TEMPDB = ON") }
            if let fillFactor = options.fillFactor, (1...100).contains(fillFactor), partition.isEmpty { with.append("FILLFACTOR = \(fillFactor)") }
            return "\(target) REBUILD\(partition)" + (with.isEmpty ? "" : " WITH (" + with.joined(separator: ", ") + ")")
        }
    }

    /// The statements that do what each index needs (or `action` for all of them), in the indexes’ database, one
    /// batch each; nothing for indexes that need nothing.
    static func maintenance(_ items: [SQLServerIndexFragmentation], action: SQLServerIndexAction?, options: SQLServerIndexMaintenanceOptions,
                            server: SQLServerServerInfo) -> SQLServerAdminChange {
        let batches = items.compactMap { statement(for: $0, action: action ?? $0.recommendation, options: options, server: server) }
        var notes: [String] = []
        let rebuilds = items.contains { (action ?? $0.recommendation) == .rebuild }
        if rebuilds && options.online && !supportsOnline(server) {
            notes.append("Rebuilds run offline here, blocking the table while they run: online index operations need Enterprise edition.")
        } else if rebuilds && !options.online {
            notes.append("Offline rebuilds block their table while they run.")
        }
        if rebuilds { notes.append("A rebuild also updates the index’s statistics with a full scan.") }
        return SQLServerAdminChange(batches: batches, database: items.first?.table.database, notes: notes)
    }

    // MARK: Usage

    static func usageQuery(server: SQLServerServerInfo) -> String {
        let since = server.isAzureSQLDatabase ? "SELECT CONVERT(varchar(33), NULL) AS since;" : "SELECT \(Admin.utcText(local: "sqlserver_start_time")) AS since FROM sys.dm_os_sys_info;"
        return """
            \(since)
            SELECT OBJECT_SCHEMA_NAME(i.object_id) AS schema_name, OBJECT_NAME(i.object_id) AS table_name, i.name AS index_name, i.index_id, i.type_desc,
                   CONVERT(int, i.is_primary_key) AS is_primary_key, CONVERT(int, i.is_unique) AS is_unique,
                   CONVERT(int, i.is_unique_constraint) AS is_unique_constraint, ISNULL(us.user_seeks, 0) AS user_seeks, ISNULL(us.user_scans, 0) AS user_scans,
                   ISNULL(us.user_lookups, 0) AS user_lookups, ISNULL(us.user_updates, 0) AS user_updates,
                   \(Admin.utcText(local: "us.last_user_seek")) AS last_user_seek, \(Admin.utcText(local: "us.last_user_scan")) AS last_user_scan,
                   \(Admin.utcText(local: "us.last_user_lookup")) AS last_user_lookup, \(Admin.utcText(local: "us.last_user_update")) AS last_user_update,
                   (SELECT SUM(ps.used_page_count) * 8 FROM sys.dm_db_partition_stats AS ps WHERE ps.object_id = i.object_id AND ps.index_id = i.index_id) AS size_kb
            FROM sys.indexes AS i
            JOIN sys.objects AS o ON o.object_id = i.object_id AND o.type = 'U' AND o.is_ms_shipped = 0
            LEFT JOIN sys.dm_db_index_usage_stats AS us ON us.database_id = DB_ID() AND us.object_id = i.object_id AND us.index_id = i.index_id
            WHERE i.index_id > 0 AND i.is_hypothetical = 0
            ORDER BY ISNULL(us.user_seeks, 0) + ISNULL(us.user_scans, 0) + ISNULL(us.user_lookups, 0), ISNULL(us.user_updates, 0) DESC, schema_name, table_name, index_name
            """
    }

    static func usage(from row: Admin.Row, database: String) -> SQLServerIndexUsage? {
        guard let name = row.text("index_name"), let table = row.text("table_name") else { return nil }
        return SQLServerIndexUsage(
            table: RelationalObjectRef(database: database, schema: row.string("schema_name"), name: table), index: name, indexID: row.int("index_id") ?? 0,
            kind: row.trimmed("type_desc") ?? "NONCLUSTERED", isPrimaryKey: row.flag("is_primary_key"), isUnique: row.flag("is_unique"),
            isUniqueConstraint: row.flag("is_unique_constraint"), userSeeks: row.int64("user_seeks") ?? 0, userScans: row.int64("user_scans") ?? 0,
            userLookups: row.int64("user_lookups") ?? 0, userUpdates: row.int64("user_updates") ?? 0, lastSeek: row.date("last_user_seek"),
            lastScan: row.date("last_user_scan"), lastLookup: row.date("last_user_lookup"), lastUpdate: row.date("last_user_update"),
            sizeKB: row.int64("size_kb"))
    }

    static func dropIndex(_ usage: SQLServerIndexUsage) -> SQLServerAdminChange {
        SQLServerAdminChange(batches: ["DROP INDEX \(Admin.quote(usage.index)) ON \(Admin.quote(usage.table))"], database: usage.table.database,
                             notes: ["Usage counts start again whenever SQL Server restarts, so an index used only now and then (a month-end report) can look unused.",
                                     "Script the index before dropping it, to make it again if it turns out to be needed."])
    }

    // MARK: Missing indexes

    static func missingIndexesQuery(database: String?, limit: Int) -> String {
        """
        SELECT TOP (\(max(limit, 1))) DB_NAME(d.database_id) AS database_name, OBJECT_SCHEMA_NAME(d.object_id, d.database_id) AS schema_name,
               OBJECT_NAME(d.object_id, d.database_id) AS table_name, d.equality_columns, d.inequality_columns, d.included_columns,
               s.user_seeks, s.user_scans, s.avg_total_user_cost, s.avg_user_impact, \(Admin.utcText(local: "s.last_user_seek")) AS last_user_seek,
               s.avg_total_user_cost * s.avg_user_impact * (s.user_seeks + s.user_scans) AS score
        FROM sys.dm_db_missing_index_details AS d
        JOIN sys.dm_db_missing_index_groups AS g ON g.index_handle = d.index_handle
        JOIN sys.dm_db_missing_index_group_stats AS s ON s.group_handle = g.index_group_handle
        \(database.map { "WHERE d.database_id = DB_ID(\(Admin.literal($0)))" } ?? "")
        ORDER BY score DESC
        """
    }

    /// The names in a missing-index column list, as SQL Server writes it: `[a], [b]]c]`.
    static func columnNames(_ text: String?) -> [String] {
        guard let text else { return [] }
        var names: [String] = []
        var current = String.UnicodeScalarView()
        var inside = false
        var scalars = text.unicodeScalars[...]
        while let scalar = scalars.popFirst() {
            if inside {
                if scalar == "]" {
                    if scalars.first == "]" {
                        current.append("]")
                        scalars.removeFirst()
                    } else {
                        inside = false
                        names.append(String(current))
                        current = String.UnicodeScalarView()
                    }
                } else {
                    current.append(scalar)
                }
            } else if scalar == "[" {
                inside = true
            }
        }
        return names
    }

    /// `CREATE NONCLUSTERED INDEX [IX_orders_customer_id_created] ON [dbo].[orders] ([customer_id], [created]) INCLUDE ([total])`;
    /// the name is the table’s and the key columns’, letters, digits and underscores only, at most 128 characters.
    static func createStatement(table: RelationalObjectRef, keys: [String], included: [String]) -> String {
        func clean(_ text: String) -> String {
            String(text.map { $0.isLetter || $0.isNumber || $0 == "_" ? $0 : "_" })
        }
        let name = String((["IX", clean(table.name)] + keys.map(clean)).joined(separator: "_").prefix(128))
        var statement = "CREATE NONCLUSTERED INDEX \(Admin.quote(name)) ON \(Admin.quote(table)) (" + keys.map(Admin.quote).joined(separator: ", ") + ")"
        if !included.isEmpty { statement += " INCLUDE (" + included.map(Admin.quote).joined(separator: ", ") + ")" }
        return statement
    }

    static func missingIndex(from row: Admin.Row) -> SQLServerMissingIndex? {
        guard let table = row.text("table_name") else { return nil }
        let reference = RelationalObjectRef(database: row.string("database_name"), schema: row.string("schema_name"), name: table)
        let equality = columnNames(row.text("equality_columns"))
        let inequality = columnNames(row.text("inequality_columns"))
        let included = columnNames(row.text("included_columns"))
        return SQLServerMissingIndex(
            table: reference, equalityColumns: equality, inequalityColumns: inequality, includedColumns: included, userSeeks: row.int64("user_seeks") ?? 0,
            userScans: row.int64("user_scans") ?? 0, averageQueryCost: row.double("avg_total_user_cost") ?? 0, averageImpact: row.double("avg_user_impact") ?? 0,
            lastSeek: row.date("last_user_seek"), score: row.double("score") ?? 0,
            createStatement: createStatement(table: reference, keys: equality + inequality, included: included))
    }
}
