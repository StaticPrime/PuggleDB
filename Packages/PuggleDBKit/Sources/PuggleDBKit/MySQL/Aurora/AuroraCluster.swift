import Foundation

/// An Aurora MySQL cluster as the RDS API describes it (`DescribeDBClusters`, with its instances from
/// `DescribeDBInstances` and its custom endpoints’ names from `DescribeDBClusterEndpoints`).
public struct AuroraCluster: Hashable, Sendable, Codable, Identifiable {
    /// `DBClusterIdentifier`: "puggledb-test".
    public var identifier: String
    /// `DbClusterResourceId`: "cluster-ABCDEFGHIJKL01234", which IAM policies for `rds-db:connect` name.
    public var resourceID: String
    /// `Engine`: "aurora-mysql".
    public var engine: String
    /// `EngineVersion`: "8.0.mysql_aurora.3.14.0", "8.4.mysql_aurora.8.4.12". On 8.4 it doesn’t change for patches; the
    /// server’s `@@aurora_version` says the patch.
    public var engineVersion: String
    /// `EngineMode`: "provisioned", serverless clusters included.
    public var engineMode: String
    /// `Status`: "available", "modifying", "failing-over"… A paused serverless instance still says "available".
    public var status: String
    /// `Endpoint`: the cluster (writer) endpoint.
    public var endpoint: String
    /// `ReaderEndpoint`.
    public var readerEndpoint: String?
    /// `Port`: 3306 unless the cluster was made with another.
    public var port: Int
    /// `MasterUsername`.
    public var masterUsername: String
    /// `MasterUserSecret.SecretArn`: the managed master secret, when the cluster has one.
    public var masterUserSecretARN: String?
    /// `IAMDatabaseAuthenticationEnabled`.
    public var iamAuthenticationEnabled: Bool
    /// `ServerlessV2ScalingConfiguration`, for a cluster with serverless instances.
    public var serverless: AuroraServerlessScaling?
    /// `DBClusterMembers`: the instances, with which is the writer.
    public var members: [AuroraClusterMember]
    /// The custom endpoints.
    public var customEndpoints: [AuroraEndpoint]
    /// The instances’ own details.
    public var instances: [AuroraInstance]

    public init(identifier: String, resourceID: String = "", engine: String = "aurora-mysql", engineVersion: String = "", engineMode: String = "provisioned",
                status: String = "available", endpoint: String = "", readerEndpoint: String? = nil, port: Int = MySQLProfile.defaultPort,
                masterUsername: String = "", masterUserSecretARN: String? = nil, iamAuthenticationEnabled: Bool = false,
                serverless: AuroraServerlessScaling? = nil, members: [AuroraClusterMember] = [], customEndpoints: [AuroraEndpoint] = [],
                instances: [AuroraInstance] = []) {
        self.identifier = identifier
        self.resourceID = resourceID
        self.engine = engine
        self.engineVersion = engineVersion
        self.engineMode = engineMode
        self.status = status
        self.endpoint = endpoint
        self.readerEndpoint = readerEndpoint
        self.port = port
        self.masterUsername = masterUsername
        self.masterUserSecretARN = masterUserSecretARN
        self.iamAuthenticationEnabled = iamAuthenticationEnabled
        self.serverless = serverless
        self.members = members
        self.customEndpoints = customEndpoints
        self.instances = instances
    }

    /// The cluster’s identifier.
    public var id: String { identifier }

    /// The Aurora version in the engine version: "3.14.0" in "8.0.mysql_aurora.3.14.0"; nil when it has none.
    public var auroraVersion: String? {
        guard let range = engineVersion.range(of: "mysql_aurora.") else { return nil }
        let version = engineVersion[range.upperBound...]
        return version.isEmpty ? nil : String(version)
    }

    /// The writer instance’s identifier, as the members say.
    public var writerInstanceID: String? { members.first { $0.isWriter }?.instanceID }

    /// The host name for one of the cluster’s endpoints: nil for `.manual`, and for an endpoint the cluster doesn’t
    /// have (no reader endpoint, a custom endpoint or instance it doesn’t list).
    public func address(for choice: AuroraEndpointChoice) -> String? {
        switch choice {
        case .writer: endpoint.isEmpty ? nil : endpoint
        case .reader: readerEndpoint
        case .custom(let name): customEndpoints.first { $0.name == name }?.address
        case .instance(let id): instances.first { $0.id == id }?.endpoint
        case .manual: nil
        }
    }

    /// Which of the cluster’s endpoints a host name is (any case); `.manual` when it’s none of them.
    public func endpointChoice(forHost host: String) -> AuroraEndpointChoice {
        let host = host.lowercased()
        if host == endpoint.lowercased() { return .writer }
        if let readerEndpoint, host == readerEndpoint.lowercased() { return .reader }
        if let custom = customEndpoints.first(where: { $0.address.lowercased() == host }) { return .custom(name: custom.name) }
        if let instance = instances.first(where: { $0.endpoint?.lowercased() == host }) { return .instance(id: instance.id) }
        return .manual
    }
}

/// A cluster’s serverless capacity (`ServerlessV2ScalingConfiguration`), in Aurora capacity units (about 2 GiB each).
public struct AuroraServerlessScaling: Hashable, Sendable, Codable {
    /// `MinCapacity`: 0 lets idle instances pause.
    public var minCapacity: Double
    /// `MaxCapacity`.
    public var maxCapacity: Double
    /// `SecondsUntilAutoPause` (300 to 86,400): how long an instance waits without connections before it pauses; nil
    /// unless `minCapacity` is 0.
    public var secondsUntilAutoPause: Int?

    public init(minCapacity: Double, maxCapacity: Double, secondsUntilAutoPause: Int? = nil) {
        self.minCapacity = minCapacity
        self.maxCapacity = maxCapacity
        self.secondsUntilAutoPause = secondsUntilAutoPause
    }

    /// Whether idle instances pause, so the first connection after a while waits for one to wake up.
    public var pausesWhenIdle: Bool { minCapacity == 0 }
}

/// One instance in a cluster’s `DBClusterMembers`.
public struct AuroraClusterMember: Hashable, Sendable, Codable, Identifiable {
    /// `DBInstanceIdentifier`.
    public var instanceID: String
    /// `IsClusterWriter`.
    public var isWriter: Bool
    /// `PromotionTier`: 0 (promoted first) to 15. Tiers 0 and 1 also pause and wake with the writer.
    public var promotionTier: Int

    public init(instanceID: String, isWriter: Bool, promotionTier: Int = 1) {
        self.instanceID = instanceID
        self.isWriter = isWriter
        self.promotionTier = promotionTier
    }

    /// The instance’s identifier.
    public var id: String { instanceID }
}

/// A custom endpoint of a cluster (`DBClusterEndpoint` with type CUSTOM).
public struct AuroraEndpoint: Hashable, Sendable, Codable, Identifiable {
    /// `DBClusterEndpointIdentifier`: "puggledb-analytics".
    public var name: String
    /// `Endpoint`: "puggledb-analytics.cluster-custom-c0ffee123abc.us-east-1.rds.amazonaws.com".
    public var address: String
    /// `CustomEndpointType`: "READER" (readers only) or "ANY".
    public var type: String
    /// `Status`: "available", "creating", "modifying", "deleting", "inactive".
    public var status: String

    public init(name: String, address: String, type: String = "ANY", status: String = "available") {
        self.name = name
        self.address = address
        self.type = type
        self.status = status
    }

    /// The endpoint’s name.
    public var id: String { name }

    /// Whether it reaches only readers.
    public var isReaderOnly: Bool { type.uppercased() == "READER" }
}

/// An instance of a cluster, as `DescribeDBInstances` describes it.
public struct AuroraInstance: Hashable, Sendable, Codable, Identifiable {
    /// `DBInstanceIdentifier`: "puggledb-test-instance-1", what `@@aurora_server_id` answers on it.
    public var id: String
    /// `DBInstanceClass`: "db.serverless", "db.r7g.large".
    public var instanceClass: String
    /// `DBInstanceStatus`: "available", "rebooting"… A paused serverless instance still says "available".
    public var status: String
    /// `Endpoint.Address`: the instance’s own endpoint.
    public var endpoint: String?
    /// `Endpoint.Port`.
    public var port: Int?
    /// `AvailabilityZone`.
    public var availabilityZone: String?
    /// `PubliclyAccessible`: whether it can be reached from outside its VPC.
    public var publiclyAccessible: Bool

    public init(id: String, instanceClass: String = "db.serverless", status: String = "available", endpoint: String? = nil, port: Int? = nil,
                availabilityZone: String? = nil, publiclyAccessible: Bool = false) {
        self.id = id
        self.instanceClass = instanceClass
        self.status = status
        self.endpoint = endpoint
        self.port = port
        self.availabilityZone = availabilityZone
        self.publiclyAccessible = publiclyAccessible
    }

    /// Whether it’s a serverless instance (`db.serverless`), which can pause when idle.
    public var isServerless: Bool { instanceClass == "db.serverless" }
}
