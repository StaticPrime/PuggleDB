import Foundation

/// The Aurora instance a connection reached, and the cluster’s topology as that instance saw it: from
/// `@@aurora_version`, `@@aurora_server_id`, `@@innodb_read_only` and `information_schema.replica_host_status`.
public struct AuroraInstanceInfo: Hashable, Sendable, Codable {
    /// `@@aurora_version` as it answers: "3.05.2", "8.4.7", or four parts on recent 8.4 patches ("8.4.7.1").
    public var auroraVersion: String
    /// Aurora’s major line: 3 (MySQL 8.0-compatible) or 8 (the 8.4 line).
    public var majorLine: Int
    /// `@@aurora_server_id`: the identifier of the instance reached ("puggledb-test-instance-1").
    public var serverID: String
    /// Whether the instance reached is the writer (`@@innodb_read_only` is 0).
    public var isWriter: Bool
    /// The cluster’s instances, the writer first, then the readers by name. A lagging reader’s own view can be stale,
    /// so the writer’s is the one to trust.
    public var topology: [AuroraReplicaStatus]
    /// When it was read.
    public var readAt: Date

    public init(auroraVersion: String, majorLine: Int? = nil, serverID: String, isWriter: Bool, topology: [AuroraReplicaStatus] = [],
                readAt: Date = Date()) {
        self.auroraVersion = auroraVersion
        self.majorLine = majorLine ?? Int(auroraVersion.prefix { $0.isNumber }) ?? 0
        self.serverID = serverID
        self.isWriter = isWriter
        self.topology = topology
        self.readAt = readAt
    }

    /// The writer, as the topology names it.
    public var writer: AuroraReplicaStatus? { topology.first { $0.isWriter } }

    /// The readers, as the topology names them.
    public var readers: [AuroraReplicaStatus] { topology.filter { !$0.isWriter } }
}

/// One instance in `information_schema.replica_host_status`.
public struct AuroraReplicaStatus: Hashable, Sendable, Codable, Identifiable {
    /// The `SESSION_ID` that marks the writer.
    public static let writerSessionID = "MASTER_SESSION_ID"

    /// `SERVER_ID`: the instance’s identifier.
    public var serverID: String
    /// `SESSION_ID`: "MASTER_SESSION_ID" for the writer, a replica’s own ID otherwise.
    public var sessionID: String
    /// Whether it’s the writer.
    public var isWriter: Bool
    /// `REPLICA_LAG_IN_MILLISECONDS`; nil when the row has none (the writer’s).
    public var replicaLagMs: Double?
    /// `CPU`: the instance’s CPU use, in percent.
    public var cpuPercent: Double?
    /// `LAST_UPDATE_TIMESTAMP` (UTC): a row not updated for minutes is stale.
    public var lastUpdate: Date?

    public init(serverID: String, sessionID: String, isWriter: Bool? = nil, replicaLagMs: Double? = nil, cpuPercent: Double? = nil,
                lastUpdate: Date? = nil) {
        self.serverID = serverID
        self.sessionID = sessionID
        self.isWriter = isWriter ?? (sessionID == Self.writerSessionID)
        self.replicaLagMs = replicaLagMs
        self.cpuPercent = cpuPercent
        self.lastUpdate = lastUpdate
    }

    /// The instance’s identifier.
    public var id: String { serverID }
}
