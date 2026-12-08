import Foundation

/// A global table's auto scaling in every replica's region at once, through DynamoDB itself
/// (DescribeTableReplicaAutoScaling, UpdateTableReplicaAutoScaling) rather than Application Auto Scaling region by
/// region. Writes replicate, so write capacity scales the same everywhere: one setting for the table's writes and one for
/// each global index's, which DynamoDB applies in every region. Reads are each replica's own. A table without replicas is
/// its own one replica.
public struct DynamoDBTableAutoScaling: Hashable, Sendable {
    /// One global secondary index in one replica's region.
    public struct Index: Hashable, Sendable {
        public var name: String
        public var status: String?
        /// Auto scaling of the index's reads there; nil when it's off.
        public var read: DynamoDBAutoScalingSetting?
        /// Auto scaling of the index's writes there; nil when it's off.
        public var write: DynamoDBAutoScalingSetting?

        public init(name: String, status: String? = nil, read: DynamoDBAutoScalingSetting? = nil, write: DynamoDBAutoScalingSetting? = nil) {
            self.name = name
            self.status = status
            self.read = read
            self.write = write
        }
    }

    /// One replica: its region, status, and the auto scaling of its table and indexes there.
    public struct Replica: Hashable, Sendable {
        public var region: String
        public var status: String?
        public var read: DynamoDBAutoScalingSetting?
        public var write: DynamoDBAutoScalingSetting?
        public var indexes: [Index]

        public init(region: String, status: String? = nil, read: DynamoDBAutoScalingSetting? = nil, write: DynamoDBAutoScalingSetting? = nil,
                    indexes: [Index] = []) {
            self.region = region
            self.status = status
            self.read = read
            self.write = write
            self.indexes = indexes
        }

        public func index(named name: String) -> Index? { indexes.first { $0.name == name } }
    }

    public var tableName: String
    public var tableStatus: String?
    public var replicas: [Replica]

    public init(tableName: String, tableStatus: String? = nil, replicas: [Replica]) {
        self.tableName = tableName
        self.tableStatus = tableStatus
        self.replicas = replicas
    }

    public func replica(in region: String) -> Replica? { replicas.first { $0.region == region } }

    /// The table's write auto scaling, which is the same in every region: the first replica's that has one.
    public var write: DynamoDBAutoScalingSetting? { replicas.lazy.compactMap(\.write).first }

    /// An index's write auto scaling, the same in every region.
    public func write(ofIndex name: String) -> DynamoDBAutoScalingSetting? { replicas.lazy.compactMap { $0.index(named: name)?.write }.first }

    /// The regions whose write auto scaling differs from the rest (made region by region elsewhere), for a warning.
    public var regionsWithOtherWrites: [String] {
        guard let first = replicas.first else { return [] }
        return replicas.dropFirst().filter { !Self.sameRange($0.write, first.write) }.map(\.region)
    }

    private static func sameRange(_ one: DynamoDBAutoScalingSetting?, _ other: DynamoDBAutoScalingSetting?) -> Bool {
        one?.minimum == other?.minimum && one?.maximum == other?.maximum && one?.targetUtilization == other?.targetUtilization
    }

    init(json: RelationalJSONValue?) {
        tableName = json?.wireMember("TableName")?.wireString ?? ""
        tableStatus = json?.wireMember("TableStatus")?.wireString
        replicas = (json?.wireMember("Replicas")?.wireArray ?? []).map { entry in
            Replica(region: entry.wireMember("RegionName")?.wireString ?? "",
                    status: entry.wireMember("ReplicaStatus")?.wireString,
                    read: Self.setting(entry.wireMember("ReplicaProvisionedReadCapacityAutoScalingSettings")),
                    write: Self.setting(entry.wireMember("ReplicaProvisionedWriteCapacityAutoScalingSettings")),
                    indexes: (entry.wireMember("GlobalSecondaryIndexes")?.wireArray ?? []).map { index in
                        Index(name: index.wireMember("IndexName")?.wireString ?? "", status: index.wireMember("IndexStatus")?.wireString,
                              read: Self.setting(index.wireMember("ProvisionedReadCapacityAutoScalingSettings")),
                              write: Self.setting(index.wireMember("ProvisionedWriteCapacityAutoScalingSettings")))
                    })
        }
    }

    /// An AutoScalingSettingsDescription: nil when it's disabled or has no range; the first target tracking policy's
    /// target and options otherwise.
    static func setting(_ json: RelationalJSONValue?) -> DynamoDBAutoScalingSetting? {
        guard let json, json.wireMember("AutoScalingDisabled")?.wireBool != true,
              let minimum = json.wireMember("MinimumUnits")?.wireInt, let maximum = json.wireMember("MaximumUnits")?.wireInt else { return nil }
        var setting = DynamoDBAutoScalingSetting(minimum: minimum, maximum: maximum)
        if let policy = (json.wireMember("ScalingPolicies")?.wireArray ?? []).first {
            let configuration = policy.wireMember("TargetTrackingScalingPolicyConfiguration")
            setting.policyName = policy.wireMember("PolicyName")?.wireString
            setting.targetUtilization = configuration?.wireMember("TargetValue")?.wireDouble ?? setting.targetUtilization
            setting.disablesScaleIn = configuration?.wireMember("DisableScaleIn")?.wireBool ?? false
            setting.scaleInCooldown = configuration?.wireMember("ScaleInCooldown")?.wireInt
            setting.scaleOutCooldown = configuration?.wireMember("ScaleOutCooldown")?.wireInt
        }
        return setting
    }
}

/// One change to a global table's auto scaling: turned on (or changed) with a range and a target, or off.
public enum DynamoDBAutoScalingUpdate: Hashable, Sendable {
    case on(DynamoDBAutoScalingSetting)
    case off

    /// An AutoScalingSettingsUpdate.
    var json: RelationalJSONValue {
        var object = DynamoDBWireObject()
        switch self {
        case .off:
            object.set("AutoScalingDisabled", true)
        case .on(let setting):
            object.set("MinimumUnits", setting.minimum)
            object.set("MaximumUnits", setting.maximum)
            object.set("AutoScalingDisabled", false)
            var configuration = DynamoDBWireObject()
            configuration.set("TargetValue", RelationalJSONValue.number(DynamoDBAutoScalingText.number(setting.targetUtilization)))
            if setting.disablesScaleIn { configuration.set("DisableScaleIn", true) }
            configuration.set("ScaleInCooldown", setting.scaleInCooldown)
            configuration.set("ScaleOutCooldown", setting.scaleOutCooldown)
            var policy = DynamoDBWireObject()
            policy.set("PolicyName", setting.policyName)
            policy.set("TargetTrackingScalingPolicyConfiguration", configuration.json)
            object.set("ScalingPolicyUpdate", policy.json)
        }
        return object.json
    }
}

/// DescribeTableReplicaAutoScaling: the table's and its global indexes' auto scaling in every replica's region.
public struct DynamoDBDescribeTableReplicaAutoScalingRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "DescribeTableReplicaAutoScaling"

    public var tableName: String

    public init(tableName: String) {
        self.tableName = tableName
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBTableAutoScaling {
        DynamoDBTableAutoScaling(json: try DynamoDBWire.object(data, operation: operation, service: service).wireMember("TableAutoScalingDescription"))
    }
}

/// UpdateTableReplicaAutoScaling: the table's writes and each global index's writes in every region, and each
/// replica's reads (and its indexes' reads) in its own. Only what's given changes. DynamoDB checks every change first.
public struct DynamoDBUpdateTableReplicaAutoScalingRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "UpdateTableReplicaAutoScaling"

    public var tableName: String
    /// The table's writes, in every region.
    public var writes: DynamoDBAutoScalingUpdate?
    /// Each global index's writes, in every region, by index.
    public var indexWrites: [String: DynamoDBAutoScalingUpdate]
    /// Each replica's reads, by region.
    public var reads: [String: DynamoDBAutoScalingUpdate]
    /// Each replica's indexes' reads, by region, then by index.
    public var indexReads: [String: [String: DynamoDBAutoScalingUpdate]]

    public init(tableName: String, writes: DynamoDBAutoScalingUpdate? = nil, indexWrites: [String: DynamoDBAutoScalingUpdate] = [:],
                reads: [String: DynamoDBAutoScalingUpdate] = [:], indexReads: [String: [String: DynamoDBAutoScalingUpdate]] = [:]) {
        self.tableName = tableName
        self.writes = writes
        self.indexWrites = indexWrites
        self.reads = reads
        self.indexReads = indexReads
    }

    public var isWrite: Bool { true }
    /// The same update twice leaves the same targets and policies.
    public var isIdempotent: Bool { true }

    /// Whether it changes nothing.
    public var isEmpty: Bool {
        writes == nil && indexWrites.isEmpty && reads.isEmpty && indexReads.values.allSatisfy(\.isEmpty)
    }

    /// Why DynamoDB wouldn't take it: nothing to change, or a range or target it refuses.
    public var problems: [String] {
        if isEmpty { return ["Nothing to change."] }
        var updates: [DynamoDBAutoScalingUpdate] = [writes].compactMap { $0 } + Array(indexWrites.values) + Array(reads.values)
        updates += indexReads.values.flatMap(\.values)
        var problems: [String] = []
        for case .on(let setting) in updates {
            for problem in setting.problems() where !problems.contains(problem) { problems.append(problem) }
        }
        return problems
    }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        object.set("ProvisionedWriteCapacityAutoScalingUpdate", writes?.json)
        if !indexWrites.isEmpty {
            object.set("GlobalSecondaryIndexUpdates", RelationalJSONValue.array(indexWrites.sorted { $0.key < $1.key }.map { name, update in
                var entry = DynamoDBWireObject()
                entry.set("IndexName", name)
                entry.set("ProvisionedWriteCapacityAutoScalingUpdate", update.json)
                return entry.json
            }))
        }
        let regions = Set(reads.keys).union(indexReads.filter { !$0.value.isEmpty }.keys).sorted()
        if !regions.isEmpty {
            object.set("ReplicaUpdates", RelationalJSONValue.array(regions.map { region in
                var entry = DynamoDBWireObject()
                entry.set("RegionName", region)
                entry.set("ReplicaProvisionedReadCapacityAutoScalingUpdate", reads[region]?.json)
                let indexes = indexReads[region] ?? [:]
                if !indexes.isEmpty {
                    entry.set("ReplicaGlobalSecondaryIndexUpdates", RelationalJSONValue.array(indexes.sorted { $0.key < $1.key }.map { name, update in
                        var index = DynamoDBWireObject()
                        index.set("IndexName", name)
                        index.set("ProvisionedReadCapacityAutoScalingUpdate", update.json)
                        return index.json
                    }))
                }
                return entry.json
            }))
        }
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBTableAutoScaling {
        DynamoDBTableAutoScaling(json: try DynamoDBWire.object(data, operation: operation, service: service).wireMember("TableAutoScalingDescription"))
    }
}
