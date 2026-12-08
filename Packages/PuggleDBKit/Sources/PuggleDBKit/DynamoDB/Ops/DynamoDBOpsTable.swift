import Foundation

/// What the Ops area reads from a table's description beyond `DynamoDBTableDescription`'s own fields: its region, its
/// capacity mode, its stream, its global table (version, replicas, consistency, witness) and its global secondary
/// indexes' state. Unknown values are kept as DynamoDB spelled them.
public struct DynamoDBOpsTable: Hashable, Sendable {
    public var name: String
    public var arn: String?
    /// "ACTIVE", "UPDATING", "CREATING"…
    public var status: String
    /// The region the description came from: the ARN's, else the connection's.
    public var region: String
    /// "PAY_PER_REQUEST" or "PROVISIONED"; nil when DynamoDB doesn't say.
    public var billingMode: String?
    /// The table's provisioned read and write capacity (0 for an on-demand table).
    public var readCapacityUnits: Int
    public var writeCapacityUnits: Int
    public var stream: DynamoDBOpsStream?
    public var globalTable: DynamoDBGlobalTableFacts
    public var indexes: [Index]
    /// "STANDARD" or "STANDARD_INFREQUENT_ACCESS"; nil when DynamoDB doesn't say (Standard).
    public var tableClass: String?
    /// How many items it holds, about (refreshed about every six hours).
    public var itemCount: Int?
    public var keySchema: [DynamoDBKeyElement]

    /// A global secondary index's state.
    public struct Index: Hashable, Sendable {
        public var name: String
        public var status: String
        public var isBackfilling: Bool
        public var readCapacityUnits: Int
        public var writeCapacityUnits: Int
        /// A local secondary index, which shares its table's capacity and metrics.
        public var isLocal: Bool
    }

    public init(_ description: DynamoDBTableDescription, connectionRegion: String) {
        let json = (try? DynamoDBWire.object(description.raw, operation: DynamoDBDescribeTableRequest.operation)) ?? .object([])
        self.init(json: json, fallbackName: description.tableName, connectionRegion: connectionRegion)
    }

    init(json: RelationalJSONValue, fallbackName: String = "", connectionRegion: String) {
        name = json.wireMember("TableName")?.wireString ?? fallbackName
        arn = json.wireMember("TableArn")?.wireString
        status = json.wireText("TableStatus")
        region = arn.flatMap(Self.region(ofARN:)) ?? connectionRegion
        billingMode = json.wireMember("BillingModeSummary")?.wireMember("BillingMode")?.wireString
        readCapacityUnits = json.wireMember("ProvisionedThroughput")?.wireMember("ReadCapacityUnits")?.wireInt ?? 0
        writeCapacityUnits = json.wireMember("ProvisionedThroughput")?.wireMember("WriteCapacityUnits")?.wireInt ?? 0
        stream = DynamoDBOpsStream(table: json)
        globalTable = DynamoDBGlobalTableFacts(table: json)
        let globals = json.wireObjects("GlobalSecondaryIndexes").map { index in
            Index(name: index.wireText("IndexName"), status: index.wireMember("IndexStatus")?.wireString ?? "ACTIVE",
                  isBackfilling: index.wireMember("Backfilling")?.wireBool ?? false,
                  readCapacityUnits: index.wireMember("ProvisionedThroughput")?.wireMember("ReadCapacityUnits")?.wireInt ?? 0,
                  writeCapacityUnits: index.wireMember("ProvisionedThroughput")?.wireMember("WriteCapacityUnits")?.wireInt ?? 0, isLocal: false)
        }
        let locals = json.wireObjects("LocalSecondaryIndexes").map { index in
            Index(name: index.wireText("IndexName"), status: "ACTIVE", isBackfilling: false, readCapacityUnits: 0, writeCapacityUnits: 0, isLocal: true)
        }
        indexes = globals + locals
        tableClass = json.wireMember("TableClassSummary")?.wireMember("TableClass")?.wireString
        itemCount = json.wireMember("ItemCount")?.wireInt
        keySchema = DynamoDBKeyElement.list(json.wireMember("KeySchema"))
    }

    /// The region an ARN names: "us-east-1" in "arn:aws:dynamodb:us-east-1:123456789012:table/orders".
    static func region(ofARN arn: String) -> String? {
        let parts = arn.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 6, parts[0] == "arn", !parts[3].isEmpty else { return nil }
        return String(parts[3])
    }

    /// Whether the table's capacity is provisioned rather than on-demand.
    public var isProvisioned: Bool {
        if let billingMode { return billingMode == "PROVISIONED" }
        return readCapacityUnits > 0 || writeCapacityUnits > 0
    }

    /// Whether a global secondary index's capacity is provisioned (an on-demand table's indexes are on-demand too).
    public func indexIsProvisioned(_ name: String) -> Bool {
        guard isProvisioned, let index = indexes.first(where: { $0.name == name && !$0.isLocal }) else { return false }
        return index.readCapacityUnits > 0 || index.writeCapacityUnits > 0
    }

    /// Whether a global secondary index is still being made and filled from the table.
    public func indexIsBuilding(_ name: String) -> Bool {
        guard let index = indexes.first(where: { $0.name == name }) else { return false }
        return index.status == "CREATING" || index.isBackfilling
    }

    /// The global secondary indexes' names, which have metrics of their own.
    public var globalIndexNames: [String] { indexes.filter { !$0.isLocal }.map(\.name) }

    /// Whether the table and its indexes are all ACTIVE, as DynamoDB wants before it takes another change.
    public var isSettled: Bool {
        status == "ACTIVE" && indexes.allSatisfy { $0.status == "ACTIVE" } && globalTable.replicas.allSatisfy { !$0.isChanging }
            && globalTable.witnesses.allSatisfy { $0.status == "ACTIVE" }
    }

    /// Whether it has a sort key.
    public var hasSortKey: Bool { keySchema.contains { $0.keyType == .range } }
}

/// A table's DynamoDB stream as its description has it.
public struct DynamoDBOpsStream: Hashable, Sendable {
    public var isEnabled: Bool
    /// "KEYS_ONLY", "NEW_IMAGE", "OLD_IMAGE" or "NEW_AND_OLD_IMAGES".
    public var viewType: String?
    /// The newest stream's ARN and label (a stream stays readable for 24 hours after it's turned off).
    public var latestARN: String?
    public var latestLabel: String?

    init?(table json: RelationalJSONValue) {
        let specification = json.wireMember("StreamSpecification")
        isEnabled = specification?.wireMember("StreamEnabled")?.wireBool ?? false
        viewType = specification?.wireMember("StreamViewType")?.wireString
        latestARN = json.wireMember("LatestStreamArn")?.wireString
        latestLabel = json.wireMember("LatestStreamLabel")?.wireString
        if !isEnabled, latestARN == nil { return nil }
    }

    public init(isEnabled: Bool, viewType: String?, latestARN: String?, latestLabel: String?) {
        self.isEnabled = isEnabled
        self.viewType = viewType
        self.latestARN = latestARN
        self.latestLabel = latestLabel
    }

    /// The view type in words: "keys only", "new and old images".
    public static func words(_ viewType: String?) -> String {
        switch viewType {
        case "KEYS_ONLY": "keys only"
        case "NEW_IMAGE": "new images"
        case "OLD_IMAGE": "old images"
        case "NEW_AND_OLD_IMAGES": "new and old images"
        case let other?: other
        case nil: "no view type"
        }
    }
}
