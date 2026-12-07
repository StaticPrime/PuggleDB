import Foundation

/// A schema's share of the storage: its tables' sizes added up from SVV_TABLE_INFO.
public struct RedshiftHealthSchemaUse: Hashable, Sendable, Identifiable {
    public var schema: String
    /// 1 MB blocks, so MB.
    public var sizeMB: Int64
    public var tableCount: Int
    /// Every row of its tables, deleted ones not yet vacuumed away included.
    public var rows: Int64
    /// The share of the cluster's space its tables take, in percent; nil when SVV_TABLE_INFO didn't say.
    public var percentUsed: Double?

    public init(schema: String, sizeMB: Int64, tableCount: Int, rows: Int64, percentUsed: Double? = nil) {
        self.schema = schema
        self.sizeMB = sizeMB
        self.tableCount = tableCount
        self.rows = rows
        self.percentUsed = percentUsed
    }

    public var id: String { schema }
}

/// One node's storage on a provisioned cluster, from STV_NODE_STORAGE_CAPACITY.
public struct RedshiftHealthNodeStorage: Hashable, Sendable, Identifiable {
    public var node: Int
    /// 1 MB blocks in use; on RA3 nodes, those cached on the node and those kept in managed storage.
    public var usedMB: Int64
    /// 1 MB blocks the node can hold; on RA3 nodes, the cluster's managed storage quota.
    public var capacityMB: Int64?

    public init(node: Int, usedMB: Int64, capacityMB: Int64? = nil) {
        self.node = node
        self.usedMB = usedMB
        self.capacityMB = capacityMB
    }

    public var id: Int { node }

    /// The share of its capacity in use, in percent.
    public var percentUsed: Double? {
        guard let capacityMB, capacityMB > 0 else { return nil }
        return Double(usedMB) * 100 / Double(capacityMB)
    }
}

/// A cluster's storage: its nodes' used blocks and capacity added up.
public struct RedshiftHealthClusterStorage: Hashable, Sendable {
    public var usedMB: Int64
    /// Nil when no node gave one.
    public var capacityMB: Int64?
    public var nodes: [RedshiftHealthNodeStorage]

    public init(nodes: [RedshiftHealthNodeStorage]) {
        self.nodes = nodes
        usedMB = nodes.reduce(0) { $0 + $1.usedMB }
        let capacities = nodes.compactMap(\.capacityMB)
        capacityMB = capacities.isEmpty ? nil : capacities.reduce(0, +)
    }

    /// The share of the capacity in use, in percent.
    public var percentUsed: Double? {
        guard let capacityMB, capacityMB > 0 else { return nil }
        return Double(usedMB) * 100 / Double(capacityMB)
    }

    /// "1.2 TB of 4 TB used (30%)", "1.2 TB used".
    public var sentence: String {
        let used = RedshiftHealthText.megabytes(usedMB)
        guard let capacityMB, let percent = percentUsed else { return "\(used) used" }
        return "\(used) of \(RedshiftHealthText.megabytes(capacityMB)) used (\(RedshiftHealthText.percent(percent)))"
    }
}

/// A day of a Serverless workgroup's use, from SYS_SERVERLESS_USAGE: the compute it was billed for and the storage it
/// kept.
public struct RedshiftHealthServerlessDay: Hashable, Sendable, Identifiable {
    /// The day's start, in UTC.
    public var day: Date
    /// RPU-seconds billed.
    public var chargedSeconds: Double
    /// RPU-seconds used; Redshift advises adding these up over time rather than reading them a minute at a time.
    public var computeSeconds: Double?
    /// The day's average managed storage, in MB.
    public var averageStorageMB: Int64?
    /// The day's most managed storage, in MB.
    public var peakStorageMB: Int64?

    public init(day: Date, chargedSeconds: Double, computeSeconds: Double? = nil, averageStorageMB: Int64? = nil, peakStorageMB: Int64? = nil) {
        self.day = day
        self.chargedSeconds = chargedSeconds
        self.computeSeconds = computeSeconds
        self.averageStorageMB = averageStorageMB
        self.peakStorageMB = peakStorageMB
    }

    public var id: Date { day }

    /// RPU-hours billed: what the bill multiplies by the price of an RPU-hour.
    public var chargedRPUHours: Double { chargedSeconds / 3_600 }
}

/// A Serverless workgroup's managed storage at the end of the latest minute SYS_SERVERLESS_USAGE has.
public struct RedshiftHealthServerlessStorage: Hashable, Sendable {
    public var storageMB: Int64
    public var asOf: Date?

    public init(storageMB: Int64, asOf: Date? = nil) {
        self.storageMB = storageMB
        self.asOf = asOf
    }
}

/// Storage use: table and schema sizes from SVV_TABLE_INFO, each node's storage on a provisioned cluster
/// (STV_NODE_STORAGE_CAPACITY), and a Serverless workgroup's storage and billed compute (SYS_SERVERLESS_USAGE). Every
/// view here shows everything only to superusers.
///
/// On Serverless every query is billed, so these are read only when the person asks.
public enum RedshiftHealthStorage {
    /// The schemas' sizes, biggest first, added up from Table Health's rows (no query of their own).
    public static func schemas(of tables: [RedshiftHealthTable]) -> [RedshiftHealthSchemaUse] {
        var bySchema: [String: RedshiftHealthSchemaUse] = [:]
        for table in tables {
            var use = bySchema[table.schema] ?? RedshiftHealthSchemaUse(schema: table.schema, sizeMB: 0, tableCount: 0, rows: 0)
            use.sizeMB += table.sizeMB ?? 0
            use.tableCount += 1
            use.rows += table.rows ?? 0
            if let percent = table.percentUsed { use.percentUsed = (use.percentUsed ?? 0) + percent }
            bySchema[table.schema] = use
        }
        return bySchema.values.sorted { $0.sizeMB != $1.sizeMB ? $0.sizeMB > $1.sizeMB : $0.schema < $1.schema }
    }

    /// The tables' sizes added up, in MB.
    public static func totalMB(of tables: [RedshiftHealthTable]) -> Int64 {
        tables.reduce(0) { $0 + ($1.sizeMB ?? 0) }
    }

    /// Each node's used blocks and capacity. Provisioned clusters only.
    public static let nodesSQL = "SELECT node, used, capacity FROM stv_node_storage_capacity ORDER BY node"

    public static func nodes(from result: RelationalResult) -> [RedshiftHealthNodeStorage] {
        RedshiftHealthRows(result).rows.compactMap { row in
            guard let node = row.int("node") else { return nil }
            return RedshiftHealthNodeStorage(node: node, usedMB: row.int64("used") ?? 0, capacityMB: row.int64("capacity"))
        }
    }

    public static func cluster(in database: String, on session: any RelationalSession) async throws -> RedshiftHealthClusterStorage {
        RedshiftHealthClusterStorage(nodes: nodes(from: try await session.query(nodesSQL, in: database)))
    }

    /// A Serverless workgroup's use a day at a time, newest first: RPU-seconds billed and used, and its average and
    /// largest storage. Serverless only; Redshift keeps 7 days of it.
    public static let serverlessDaysSQL = """
        SELECT DATE_TRUNC('day', start_time) AS day, SUM(charged_seconds) AS charged_seconds, SUM(compute_seconds) AS compute_seconds, \
        AVG(data_storage) AS average_storage, MAX(data_storage) AS peak_storage
        FROM sys_serverless_usage
        GROUP BY 1
        ORDER BY 1 DESC
        """

    /// The latest minute's storage. Serverless only.
    public static let serverlessStorageSQL = "SELECT end_time, data_storage FROM sys_serverless_usage ORDER BY end_time DESC LIMIT 1"

    public static func days(from result: RelationalResult) -> [RedshiftHealthServerlessDay] {
        RedshiftHealthRows(result).rows.compactMap { row in
            guard let day = row.date("day") else { return nil }
            return RedshiftHealthServerlessDay(day: day, chargedSeconds: row.double("charged_seconds") ?? 0, computeSeconds: row.double("compute_seconds"),
                                               averageStorageMB: row.int64("average_storage"), peakStorageMB: row.int64("peak_storage"))
        }
    }

    public static func latestStorage(from result: RelationalResult) -> RedshiftHealthServerlessStorage? {
        guard let row = RedshiftHealthRows(result).rows.first, let storage = row.int64("data_storage") else { return nil }
        return RedshiftHealthServerlessStorage(storageMB: storage, asOf: row.date("end_time"))
    }

    /// A Serverless workgroup's days and latest storage, in two queries.
    public static func serverless(in database: String, on session: any RelationalSession) async throws
        -> (days: [RedshiftHealthServerlessDay], storage: RedshiftHealthServerlessStorage?) {
        let days = days(from: try await session.query(serverlessDaysSQL, in: database))
        let storage = latestStorage(from: try await session.query(serverlessStorageSQL, in: database))
        return (days, storage)
    }

    /// What a provisioned cluster's storage counts.
    public static let clusterNote = "On RA3 nodes, used storage counts the blocks cached on the nodes and those kept in Redshift managed storage, "
        + "and the capacity is the cluster’s managed storage quota."

    /// What a Serverless workgroup's use leaves out.
    public static let serverlessNote = "Redshift Serverless keeps 7 days of usage, a minute at a time, and bills storage by use, so there’s no "
        + "capacity to show. Billed RPU-hours count only finished transactions."

    /// What table sizes leave out.
    public static let tablesNote = "Table sizes come from SVV_TABLE_INFO, which covers the connected database and leaves out empty tables."
}
