import Foundation

/// A global table's consistency across regions: eventual (MREC, the default: a write reaches the other replicas
/// within about a second, the last writer winning) or strong (MRSC: a write reaches another region before it succeeds).
/// It's chosen when the table becomes global and never changes.
public enum DynamoDBGlobalTableConsistency: String, Hashable, Sendable {
    case eventual = "EVENTUAL"
    case strong = "STRONG"

    public var title: String {
        switch self {
        case .eventual: "Eventual (multi-Region eventual consistency)"
        case .strong: "Strong (multi-Region strong consistency)"
        }
    }
}

/// One replica of a global table (version 2019.11.21), as DescribeTable's `Replicas` describes it.
public struct DynamoDBReplica: Hashable, Sendable, Identifiable {
    public var regionName: String
    /// "CREATING", "CREATION_FAILED", "UPDATING", "DELETING", "ACTIVE", "REGION_DISABLED",
    /// "INACCESSIBLE_ENCRYPTION_CREDENTIALS", "REPLICATION_NOT_AUTHORIZED", "ARCHIVING", "ARCHIVED".
    public var status: String
    public var statusDescription: String?
    /// How far a change has come, in percent ("45").
    public var percentProgress: String?
    /// The replica's own KMS key, when it isn't the AWS owned one.
    public var kmsKeyID: String?
    /// Its own provisioned read capacity, overriding the table's.
    public var readCapacityOverride: Int?
    /// Its own on-demand maximum reads per second, overriding the table's.
    public var maxReadRequestUnitsOverride: Int?
    /// Its own table class ("STANDARD", "STANDARD_INFREQUENT_ACCESS").
    public var tableClass: String?
    /// Its global secondary indexes' own read settings.
    public var indexes: [DynamoDBReplicaIndexSettings]
    /// When DynamoDB first couldn't use its KMS key.
    public var inaccessibleSince: Date?

    public init(regionName: String, status: String = "ACTIVE", statusDescription: String? = nil, percentProgress: String? = nil, kmsKeyID: String? = nil,
                readCapacityOverride: Int? = nil, maxReadRequestUnitsOverride: Int? = nil, tableClass: String? = nil,
                indexes: [DynamoDBReplicaIndexSettings] = [], inaccessibleSince: Date? = nil) {
        self.regionName = regionName
        self.status = status
        self.statusDescription = statusDescription
        self.percentProgress = percentProgress
        self.kmsKeyID = kmsKeyID
        self.readCapacityOverride = readCapacityOverride
        self.maxReadRequestUnitsOverride = maxReadRequestUnitsOverride
        self.tableClass = tableClass
        self.indexes = indexes
        self.inaccessibleSince = inaccessibleSince
    }

    init(_ json: RelationalJSONValue) {
        self.init(regionName: json.wireText("RegionName"), status: json.wireMember("ReplicaStatus")?.wireString ?? "ACTIVE",
                  statusDescription: json.wireMember("ReplicaStatusDescription")?.wireString,
                  percentProgress: json.wireMember("ReplicaStatusPercentProgress")?.wireString,
                  kmsKeyID: json.wireMember("KMSMasterKeyId")?.wireString,
                  readCapacityOverride: json.wireMember("ProvisionedThroughputOverride")?.wireMember("ReadCapacityUnits")?.wireInt,
                  maxReadRequestUnitsOverride: json.wireMember("OnDemandThroughputOverride")?.wireMember("MaxReadRequestUnits")?.wireInt,
                  tableClass: json.wireMember("ReplicaTableClassSummary")?.wireMember("TableClass")?.wireString,
                  indexes: json.wireObjects("GlobalSecondaryIndexes").map(DynamoDBReplicaIndexSettings.init),
                  inaccessibleSince: json.wireMember("ReplicaInaccessibleDateTime")?.wireDate)
    }

    public var id: String { regionName }

    public var isActive: Bool { status == "ACTIVE" }

    /// Being made, changed or deleted: DynamoDB takes no other replica change meanwhile.
    public var isChanging: Bool { ["CREATING", "UPDATING", "DELETING", "ARCHIVING"].contains(status) }

    /// The status in words, with the progress while it changes.
    public var statusWords: String {
        let progress = percentProgress.flatMap { $0.isEmpty ? nil : " (\($0)%)" } ?? ""
        switch status {
        case "ACTIVE": return "Active"
        case "CREATING": return "Creating" + progress
        case "UPDATING": return "Updating" + progress
        case "DELETING": return "Deleting" + progress
        case "CREATION_FAILED": return "Creation failed"
        case "REGION_DISABLED": return "Region disabled"
        case "INACCESSIBLE_ENCRYPTION_CREDENTIALS": return "KMS key unusable"
        case "REPLICATION_NOT_AUTHORIZED": return "Replication not authorized"
        case "ARCHIVING": return "Archiving"
        case "ARCHIVED": return "Archived"
        default: return status
        }
    }

    /// What a troubled status means and what happens next, in AWS's terms; nil for a replica that's fine.
    public var trouble: String? {
        let described = statusDescription.flatMap { $0.isEmpty ? nil : " DynamoDB says: “\($0)”" } ?? ""
        switch status {
        case "CREATION_FAILED":
            return "DynamoDB couldn’t make this replica." + described
        case "REGION_DISABLED":
            return "Its region was disabled for the account. After 20 hours DynamoDB takes it out of the global table, keeping it as a table of its own."
                + described
        case "INACCESSIBLE_ENCRYPTION_CREDENTIALS":
            return "DynamoDB can’t use its KMS key. With eventual consistency, after 20 hours it becomes a single-region table for good; with strong "
                + "consistency its writes and strong reads fail, and after 7 days it’s archived." + described
        case "REPLICATION_NOT_AUTHORIZED":
            return "A resource-based policy denies DynamoDB’s replication role. With eventual consistency, after 20 hours it becomes a single-region "
                + "table for good; with strong consistency its writes fail, and after 7 days it can’t be reached." + described
        case "ARCHIVING", "ARCHIVED":
            return "DynamoDB archived it." + described
        default:
            return statusDescription.flatMap { $0.isEmpty ? nil : $0 }
        }
    }
}

/// A replica's own read settings for one of its global secondary indexes.
public struct DynamoDBReplicaIndexSettings: Hashable, Sendable {
    public var indexName: String
    public var readCapacityUnits: Int?
    public var maxReadRequestUnits: Int?

    public init(indexName: String, readCapacityUnits: Int? = nil, maxReadRequestUnits: Int? = nil) {
        self.indexName = indexName
        self.readCapacityUnits = readCapacityUnits
        self.maxReadRequestUnits = maxReadRequestUnits
    }

    init(_ json: RelationalJSONValue) {
        self.init(indexName: json.wireText("IndexName"),
                  readCapacityUnits: json.wireMember("ProvisionedThroughputOverride")?.wireMember("ReadCapacityUnits")?.wireInt,
                  maxReadRequestUnits: json.wireMember("OnDemandThroughputOverride")?.wireMember("MaxReadRequestUnits")?.wireInt)
    }

    var json: RelationalJSONValue {
        .members([
            ("IndexName", .string(indexName)),
            ("ProvisionedThroughputOverride", readCapacityUnits.map { .members([("ReadCapacityUnits", .number(String($0)))]) }),
            ("OnDemandThroughputOverride", maxReadRequestUnits.map { .members([("MaxReadRequestUnits", .number(String($0)))]) }),
        ])
    }
}

/// A multi-Region strong consistency global table's witness: a region that takes part in its writes without holding a
/// replica PuggleDB can read.
public struct DynamoDBGlobalTableWitness: Hashable, Sendable {
    public var regionName: String
    /// "CREATING", "DELETING" or "ACTIVE".
    public var status: String
}

/// What a table's description says about it as a global table (version 2019.11.21): its version, replicas, consistency
/// and witness. A table that isn't one has no version and no replicas.
public struct DynamoDBGlobalTableFacts: Hashable, Sendable {
    /// "2019.11.21" for a global table of the current version; nil otherwise.
    public var version: String?
    public var replicas: [DynamoDBReplica]
    /// Nil when DynamoDB doesn't say (eventual).
    public var consistency: DynamoDBGlobalTableConsistency?
    public var witnesses: [DynamoDBGlobalTableWitness]
    /// "ENABLED_WITH_OVERRIDES" (one account, the default), "ENABLED" (several accounts) or "DISABLED".
    public var settingsReplicationMode: String?

    init(table json: RelationalJSONValue) {
        version = json.wireMember("GlobalTableVersion")?.wireString
        replicas = json.wireObjects("Replicas").map(DynamoDBReplica.init)
        consistency = json.wireMember("MultiRegionConsistency")?.wireString.flatMap(DynamoDBGlobalTableConsistency.init(rawValue:))
        witnesses = json.wireObjects("GlobalTableWitnesses").map {
            DynamoDBGlobalTableWitness(regionName: $0.wireText("RegionName"), status: $0.wireMember("WitnessStatus")?.wireString ?? "ACTIVE")
        }
        settingsReplicationMode = json.wireMember("GlobalTableSettingsReplicationMode")?.wireString
    }

    public init(version: String? = nil, replicas: [DynamoDBReplica] = [], consistency: DynamoDBGlobalTableConsistency? = nil,
                witnesses: [DynamoDBGlobalTableWitness] = [], settingsReplicationMode: String? = nil) {
        self.version = version
        self.replicas = replicas
        self.consistency = consistency
        self.witnesses = witnesses
        self.settingsReplicationMode = settingsReplicationMode
    }

    /// Whether the table is a global table of the current version (it has replicas in other regions).
    public var isGlobal: Bool { version != nil || !replicas.isEmpty }

    /// Whether its replicas are in several accounts (each account manages its own).
    public var isMultiAccount: Bool { settingsReplicationMode == "ENABLED" }

    /// The replicas with the connection's own region among them, first, even when DynamoDB leaves it out of `Replicas`.
    public func replicasWithOwn(region: String, status: String) -> [DynamoDBReplica] {
        guard isGlobal else { return [] }
        var all = replicas
        if !all.contains(where: { $0.regionName == region }) { all.insert(DynamoDBReplica(regionName: region, status: status), at: 0) }
        return all.sorted { ($0.regionName == region ? 0 : 1, $0.regionName) < ($1.regionName == region ? 0 : 1, $1.regionName) }
    }
}

/// A global table of the legacy version, 2017.11.29, as DescribeGlobalTable describes it.
public struct DynamoDBLegacyGlobalTable: Hashable, Sendable {
    public var name: String
    public var arn: String?
    /// "CREATING", "ACTIVE", "DELETING" or "UPDATING".
    public var status: String
    public var created: Date?
    /// Its replicas' regions and statuses.
    public var replicationGroup: [DynamoDBReplica]

    init(_ json: RelationalJSONValue) {
        name = json.wireText("GlobalTableName")
        arn = json.wireMember("GlobalTableArn")?.wireString
        status = json.wireText("GlobalTableStatus")
        created = json.wireMember("CreationDateTime")?.wireDate
        replicationGroup = json.wireObjects("ReplicationGroup").map(DynamoDBReplica.init)
    }
}

/// What kind of table it is across regions: a table of one region, a global table of the current version (2019.11.21),
/// or one of the legacy version (2017.11.29), which PuggleDB shows but doesn't change.
public enum DynamoDBGlobalTableShape: Hashable, Sendable {
    case regional
    case current(DynamoDBGlobalTableFacts)
    case legacy(DynamoDBLegacyGlobalTable)
}

// MARK: Requests

/// DescribeGlobalTable: a global table of the legacy version (2017.11.29). A table that isn't one is refused with
/// GlobalTableNotFoundException, which is how the legacy version is told apart.
public struct DynamoDBDescribeGlobalTableRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "DescribeGlobalTable"

    public var globalTableName: String

    public init(globalTableName: String) {
        self.globalTableName = globalTableName
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("GlobalTableName", globalTableName)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBLegacyGlobalTable {
        let json = try DynamoDBWire.object(data, operation: operation)
        guard let description = json.wireMember("GlobalTableDescription") else {
            throw DynamoDBError.unreadableReply(service: service, operation: operation, region: nil, status: 200, detail: "it has no global table.")
        }
        return DynamoDBLegacyGlobalTable(description)
    }
}

/// A replica's settings for adding or changing it: its region, and the settings it overrides (each left out keeps the
/// table's). Write capacity and the on-demand maximum writes are always the table's.
public struct DynamoDBReplicaSettings: Hashable, Sendable {
    public var regionName: String
    /// A KMS key in the replica's region (key ID, ARN, alias name or alias ARN), when the table uses a customer managed
    /// key; nil for the table's kind of key.
    public var kmsMasterKeyID: String?
    /// Its own provisioned read capacity (a provisioned table).
    public var readCapacityUnits: Int?
    /// Its own on-demand maximum reads per second (an on-demand table).
    public var maxReadRequestUnits: Int?
    /// "STANDARD" or "STANDARD_INFREQUENT_ACCESS".
    public var tableClass: String?
    public var indexes: [DynamoDBReplicaIndexSettings]

    public init(regionName: String, kmsMasterKeyID: String? = nil, readCapacityUnits: Int? = nil, maxReadRequestUnits: Int? = nil,
                tableClass: String? = nil, indexes: [DynamoDBReplicaIndexSettings] = []) {
        self.regionName = regionName
        self.kmsMasterKeyID = kmsMasterKeyID
        self.readCapacityUnits = readCapacityUnits
        self.maxReadRequestUnits = maxReadRequestUnits
        self.tableClass = tableClass
        self.indexes = indexes
    }

    /// A replica's settings as it has them now, to change from.
    public init(_ replica: DynamoDBReplica) {
        self.init(regionName: replica.regionName, kmsMasterKeyID: replica.kmsKeyID, readCapacityUnits: replica.readCapacityOverride,
                  maxReadRequestUnits: replica.maxReadRequestUnitsOverride, tableClass: replica.tableClass, indexes: replica.indexes)
    }

    var json: RelationalJSONValue {
        let indexes = indexes.filter { $0.readCapacityUnits != nil || $0.maxReadRequestUnits != nil }
        return .members([
            ("RegionName", .string(regionName)),
            ("KMSMasterKeyId", kmsMasterKeyID.flatMap { $0.isEmpty ? nil : .string($0) }),
            ("ProvisionedThroughputOverride", readCapacityUnits.map { .members([("ReadCapacityUnits", .number(String($0)))]) }),
            ("OnDemandThroughputOverride", maxReadRequestUnits.map { .members([("MaxReadRequestUnits", .number(String($0)))]) }),
            ("GlobalSecondaryIndexes", indexes.isEmpty ? nil : .array(indexes.map(\.json))),
            ("TableClassOverride", tableClass.flatMap { $0.isEmpty ? nil : .string($0) }),
        ])
    }
}

/// One change to a global table's replicas.
public enum DynamoDBReplicaChange: Hashable, Sendable {
    /// Adds a replica in a region (making the table global when it's its first).
    case create(DynamoDBReplicaSettings)
    /// Changes a replica's own settings.
    case update(DynamoDBReplicaSettings)
    /// Deletes the replica in a region, with every item it holds there.
    case delete(region: String)

    public var region: String {
        switch self {
        case .create(let settings), .update(let settings): settings.regionName
        case .delete(let region): region
        }
    }

    var json: RelationalJSONValue {
        switch self {
        case .create(let settings): .members([("Create", settings.json)])
        case .update(let settings): .members([("Update", settings.json)])
        case .delete(let region): .members([("Delete", .members([("RegionName", .string(region))]))])
        }
    }
}

/// A change to a multi-Region strong consistency global table's witness.
public enum DynamoDBWitnessChange: Hashable, Sendable {
    case create(region: String)
    case delete(region: String)

    var json: RelationalJSONValue {
        switch self {
        case .create(let region): .members([("Create", .members([("RegionName", .string(region))]))])
        case .delete(let region): .members([("Delete", .members([("RegionName", .string(region))]))])
        }
    }
}

/// UpdateTable with `ReplicaUpdates`: adds, changes or deletes replicas of a global table (version 2019.11.21), with the
/// consistency when the table becomes global, and a strong consistency table's witness. The change goes on after the
/// reply: the table is UPDATING and the replicas CREATING, UPDATING or DELETING until DescribeTable says ACTIVE.
public struct DynamoDBReplicaUpdatesRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "UpdateTable"

    public var tableName: String
    public var changes: [DynamoDBReplicaChange]
    /// Only with the changes that make the table global.
    public var consistency: DynamoDBGlobalTableConsistency?
    public var witness: DynamoDBWitnessChange?

    public init(tableName: String, changes: [DynamoDBReplicaChange], consistency: DynamoDBGlobalTableConsistency? = nil,
                witness: DynamoDBWitnessChange? = nil) {
        self.tableName = tableName
        self.changes = changes
        self.consistency = consistency
        self.witness = witness
    }

    public var isWrite: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        if !changes.isEmpty { object.set("ReplicaUpdates", RelationalJSONValue.array(changes.map(\.json))) }
        object.set("MultiRegionConsistency", consistency?.rawValue)
        if let witness { object.set("GlobalTableWitnessUpdates", RelationalJSONValue.array([witness.json])) }
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBTableDescription {
        let json = try DynamoDBWire.object(data, operation: operation)
        return DynamoDBTableDescription(json.wireMember("TableDescription") ?? .object([]))
    }
}

// MARK: Reading and rules

/// A global table's replicas: what kind of table it is, the regions a replica may go to, and why a change can't be made,
/// from AWS's rules for global tables (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/V2globaltables_HowItWorks.html,
/// https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/V2globaltables_versions.html).
public enum DynamoDBGlobalTables {
    /// The current version, as DescribeTable's `GlobalTableVersion` names it.
    public static let currentVersion = "2019.11.21"
    /// The legacy version.
    public static let legacyVersion = "2017.11.29"

    /// The regions multi-Region strong consistency is offered in: a strong consistency global table has three of them
    /// (three replicas, or two and a witness).
    public static let strongConsistencyRegions: Set<String> = [
        "us-east-1", "us-east-2", "us-west-2", "ca-central-1", "eu-west-1", "eu-west-2", "eu-west-3", "eu-central-1", "eu-north-1", "eu-south-2",
        "ap-northeast-1", "ap-northeast-2", "ap-northeast-3", "ap-south-1", "ap-southeast-1",
    ]

    /// What multi-Region strong consistency allows and doesn't, one sentence each.
    public static let strongConsistencyLimits = [
        "Every write reaches another region before it succeeds, and a strongly consistent read anywhere sees the latest write.",
        "It has exactly three regions: three replicas, or two replicas and a witness, all among the regions that offer it.",
        "Replicas can’t be added, and one replica (or the witness) can’t be removed alone: removing two leaves a table of one region.",
        "Transactions (TransactWriteItems, TransactGetItems) are refused, and time to live and local secondary indexes aren’t supported.",
        "A write that races a write to the same item in another region fails with ReplicatedWriteConflictException, and can be tried again.",
        "Its consistency was chosen when it became global and can’t change.",
    ]

    /// The legacy version explained, with the way out.
    public static let legacyExplanation = "This global table uses version 2017.11.29 (Legacy). It writes two stream records per change, adds "
        + "aws:rep: attributes to items, and doesn’t keep time to live, auto scaling, indexes or encryption the same across replicas. Its replicas "
        + "can’t be changed here: update it to version 2019.11.21 in the AWS console (the table’s Global tables tab, Update version), then manage "
        + "its replicas in PuggleDB."

    /// What kind of table `table` is: a global table of the current version when its description says so; otherwise
    /// DescribeGlobalTable tells a legacy one from a table of one region. A connection that can't ask (DynamoDB local), or
    /// keys that may not, take it as a table of one region; `note` says when that was a guess.
    public static func shape(of table: DynamoDBOpsTable, client: DynamoDBClient) async throws -> (shape: DynamoDBGlobalTableShape, note: String?) {
        if table.globalTable.isGlobal { return (.current(table.globalTable), nil) }
        guard client.profile.deployment != .local else { return (.regional, nil) }
        do {
            let legacy = try await client.send(DynamoDBDescribeGlobalTableRequest(globalTableName: table.name))
            return (.legacy(legacy), nil)
        } catch let error as DynamoDBError where error.code == "GlobalTableNotFoundException" || error.code == "UnknownOperationException" {
            return (.regional, nil)
        } catch let error as DynamoDBError where AWSServiceError(code: error.code, message: error.message, status: error.status).isAccessDenied {
            return (.regional, "PuggleDB couldn’t check whether it’s a global table of version 2017.11.29: the keys may not call "
                + "dynamodb:DescribeGlobalTable.")
        }
    }

    /// The regions of the table's partition a replica could go to (not the ones it has already), by name.
    public static func regions(forReplicaOf table: DynamoDBOpsTable, strongConsistency: Bool = false) -> [AWSRegion] {
        let partition = DynamoDBPartition.of(region: table.region).id
        let taken = Set(table.globalTable.replicas.map(\.regionName) + [table.region] + table.globalTable.witnesses.map(\.regionName))
        return (AWSRegion.commercial + AWSRegion.others).filter { region in
            DynamoDBPartition.of(region: region.code).id == partition && !taken.contains(region.code)
                && (!strongConsistency || strongConsistencyRegions.contains(region.code))
        }
    }

    /// Why replicas can't be changed on this connection at all; nil when they can.
    public static func connectionRefusal(_ profile: DynamoDBProfile) -> String? {
        switch profile.deployment {
        case .local: "DynamoDB local has no other regions, so it has no global tables."
        case .customEndpoint: "A custom endpoint reaches one region, so a replica’s own region can’t be reached through it. "
            + "Its replicas are shown as DynamoDB describes them."
        case .aws, .dax: profile.isReadOnly ? "The connection is read-only: PuggleDB changes nothing on it." : nil
        }
    }

    /// Why no change can be made to the table's replicas now, whatever it is; nil when one can.
    public static func busyRefusal(_ table: DynamoDBOpsTable) -> String? {
        if table.status != "ACTIVE" {
            return "The table is \(table.status.lowercased()). DynamoDB takes no other change until it’s ACTIVE."
        }
        if let changing = table.globalTable.replicas.first(where: \.isChanging) {
            return "The replica in \(changing.regionName) is \(changing.statusWords.lowercased()). DynamoDB makes one replica change at a time."
        }
        if let index = table.indexes.first(where: { $0.status != "ACTIVE" }) {
            return "The index \(index.name) is \(index.status.lowercased()). Wait until it’s ACTIVE."
        }
        return nil
    }

    /// Why a replica can't be added now; nil when one can.
    public static func addRefusal(_ table: DynamoDBOpsTable, shape: DynamoDBGlobalTableShape, profile: DynamoDBProfile) -> String? {
        if let refusal = connectionRefusal(profile) { return refusal }
        if case .legacy = shape { return legacyExplanation }
        if let refusal = busyRefusal(table) { return refusal }
        if table.globalTable.consistency == .strong {
            return "A multi-Region strong consistency global table has its three regions for good: replicas can’t be added to it."
        }
        if table.globalTable.isMultiAccount {
            return "Its replicas are in several accounts: a replica is added by making a table in the other account with this one as its source."
        }
        if regions(forReplicaOf: table).isEmpty { return "The table has a replica in every region PuggleDB knows of its partition." }
        return nil
    }

    /// Why the replica in `region` can't be deleted now; nil when it can.
    public static func deleteRefusal(_ table: DynamoDBOpsTable, region: String, shape: DynamoDBGlobalTableShape, profile: DynamoDBProfile) -> String? {
        if let refusal = connectionRefusal(profile) { return refusal }
        if case .legacy = shape { return legacyExplanation }
        if region == table.region {
            return "This is the connection’s own region. Delete the replica from another region’s connection, or delete the table here."
        }
        if let refusal = busyRefusal(table) { return refusal }
        if table.globalTable.consistency == .strong {
            return "A multi-Region strong consistency global table can’t lose one replica alone: removing two of its regions leaves a table of one "
                + "region, which is done with both at once."
        }
        if table.globalTable.isMultiAccount {
            return "Its replicas are in several accounts: each account deletes its own replica (DeleteTable in that account)."
        }
        return nil
    }

    /// Why the replica in `region` can't be changed now; nil when it can.
    public static func updateRefusal(_ table: DynamoDBOpsTable, region: String, shape: DynamoDBGlobalTableShape, profile: DynamoDBProfile) -> String? {
        if let refusal = connectionRefusal(profile) { return refusal }
        if case .legacy = shape { return legacyExplanation }
        if let refusal = busyRefusal(table) { return refusal }
        if table.globalTable.isMultiAccount {
            return "Its replicas are in several accounts, which keep their settings the same: there are no settings of a replica’s own to change."
        }
        return nil
    }

    /// Reads the table again until it and its replicas, indexes and witness are settled (or a replica failed), at most
    /// `timeout` seconds, calling `progress` with each description. Returns the last description.
    public static func waitUntilSettled(_ tableName: String, client: DynamoDBClient, timeout: TimeInterval = 1800,
                                        progress: @Sendable (DynamoDBOpsTable) async -> Void = { _ in }) async throws -> DynamoDBOpsTable {
        let deadline = Date().addingTimeInterval(timeout)
        var wait: Duration = .milliseconds(500)
        while true {
            try Task.checkCancellation()
            let description = try await client.send(DynamoDBDescribeTableRequest(tableName: tableName))
            let table = DynamoDBOpsTable(description, connectionRegion: client.profile.effectiveRegion)
            await progress(table)
            if table.isSettled || table.globalTable.replicas.contains(where: { $0.status == "CREATION_FAILED" }) || Date() > deadline { return table }
            try await client.sleep(wait)
            wait = min(wait * 2, .seconds(10))
        }
    }
}
