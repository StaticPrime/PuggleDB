import Foundation

/// SQL Server's routine maintenance as a task: integrity checks, index maintenance by fragmentation, and statistics.
/// Decodes fields missing from what was saved as their defaults.
public struct SQLServerMaintenanceTask: Hashable, Sendable {
    public var connectionID: ConnectionProfile.ID
    /// The databases it maintains; empty means every user database the login can reach.
    public var databases: [String]
    /// Checks each database's integrity (DBCC CHECKDB).
    public var checksIntegrity: Bool
    /// Checks only the physical structure (PHYSICAL_ONLY), which is much faster on big databases.
    public var physicalOnly: Bool
    /// Reorganizes or rebuilds fragmented indexes.
    public var maintainsIndexes: Bool
    /// Fragmentation, in percent, above which an index is reorganized.
    public var reorganizeAbove: Double
    /// Fragmentation, in percent, above which an index is rebuilt instead.
    public var rebuildAbove: Double
    /// Indexes with fewer pages than this are left alone: their fragmentation doesn't matter.
    public var minimumPageCount: Int
    /// Rebuilds without blocking writes (ONLINE = ON), where the edition allows it.
    public var rebuildsOnline: Bool
    /// Updates statistics.
    public var updatesStatistics: Bool
    /// Reads every row for statistics (FULLSCAN) rather than a sample.
    public var statisticsFullScan: Bool

    public init(connectionID: ConnectionProfile.ID, databases: [String] = [], checksIntegrity: Bool = true, physicalOnly: Bool = false,
                maintainsIndexes: Bool = true, reorganizeAbove: Double = 5, rebuildAbove: Double = 30, minimumPageCount: Int = 1000,
                rebuildsOnline: Bool = false, updatesStatistics: Bool = true, statisticsFullScan: Bool = false) {
        self.connectionID = connectionID
        self.databases = databases
        self.checksIntegrity = checksIntegrity
        self.physicalOnly = physicalOnly
        self.maintainsIndexes = maintainsIndexes
        self.reorganizeAbove = reorganizeAbove
        self.rebuildAbove = rebuildAbove
        self.minimumPageCount = minimumPageCount
        self.rebuildsOnline = rebuildsOnline
        self.updatesStatistics = updatesStatistics
        self.statisticsFullScan = statisticsFullScan
    }

    /// "Check integrity, maintain indexes and update statistics of shop", "… of every database".
    func summary(connectionName: (ConnectionProfile.ID) -> String?) -> String {
        let steps = [checksIntegrity ? "check integrity" : nil, maintainsIndexes ? "maintain indexes" : nil, updatesStatistics ? "update statistics" : nil]
            .compactMap { $0 }
        let list = TransferText.list(steps)
        let what = steps.isEmpty ? "Maintain" : list.prefix(1).uppercased() + list.dropFirst() + " of"
        let databases = self.databases.isEmpty ? "every database" : self.databases.count == 1 ? self.databases[0] : "\(self.databases.count) databases"
        return what + " " + databases
    }
}

extension SQLServerMaintenanceTask: Codable {
    private enum CodingKeys: String, CodingKey {
        case connectionID, databases, checksIntegrity, physicalOnly, maintainsIndexes, reorganizeAbove, rebuildAbove, minimumPageCount, rebuildsOnline
        case updatesStatistics, statisticsFullScan
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = SQLServerMaintenanceTask(connectionID: try container.decode(ConnectionProfile.ID.self, forKey: .connectionID))
        self.init(connectionID: defaults.connectionID,
                  databases: try container.decodeIfPresent([String].self, forKey: .databases) ?? defaults.databases,
                  checksIntegrity: try container.decodeIfPresent(Bool.self, forKey: .checksIntegrity) ?? defaults.checksIntegrity,
                  physicalOnly: try container.decodeIfPresent(Bool.self, forKey: .physicalOnly) ?? defaults.physicalOnly,
                  maintainsIndexes: try container.decodeIfPresent(Bool.self, forKey: .maintainsIndexes) ?? defaults.maintainsIndexes,
                  reorganizeAbove: try container.decodeIfPresent(Double.self, forKey: .reorganizeAbove) ?? defaults.reorganizeAbove,
                  rebuildAbove: try container.decodeIfPresent(Double.self, forKey: .rebuildAbove) ?? defaults.rebuildAbove,
                  minimumPageCount: try container.decodeIfPresent(Int.self, forKey: .minimumPageCount) ?? defaults.minimumPageCount,
                  rebuildsOnline: try container.decodeIfPresent(Bool.self, forKey: .rebuildsOnline) ?? defaults.rebuildsOnline,
                  updatesStatistics: try container.decodeIfPresent(Bool.self, forKey: .updatesStatistics) ?? defaults.updatesStatistics,
                  statisticsFullScan: try container.decodeIfPresent(Bool.self, forKey: .statisticsFullScan) ?? defaults.statisticsFullScan)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(connectionID, forKey: .connectionID)
        try container.encode(databases, forKey: .databases)
        try container.encode(checksIntegrity, forKey: .checksIntegrity)
        try container.encode(physicalOnly, forKey: .physicalOnly)
        try container.encode(maintainsIndexes, forKey: .maintainsIndexes)
        try container.encode(reorganizeAbove, forKey: .reorganizeAbove)
        try container.encode(rebuildAbove, forKey: .rebuildAbove)
        try container.encode(minimumPageCount, forKey: .minimumPageCount)
        try container.encode(rebuildsOnline, forKey: .rebuildsOnline)
        try container.encode(updatesStatistics, forKey: .updatesStatistics)
        try container.encode(statisticsFullScan, forKey: .statisticsFullScan)
    }
}
