import Foundation

// MARK: ListTables

/// ListTables: up to 100 table names a page, in order; the next page starts after `lastEvaluatedTableName`.
public struct DynamoDBListTablesRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "ListTables"

    /// The page starts after this name.
    public var exclusiveStartTableName: String?
    /// 1 to 100; nil for DynamoDB's 100.
    public var limit: Int?

    public init(exclusiveStartTableName: String? = nil, limit: Int? = nil) {
        self.exclusiveStartTableName = exclusiveStartTableName
        self.limit = limit
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("ExclusiveStartTableName", exclusiveStartTableName)
        object.set("Limit", limit)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBListTablesReply {
        let json = try DynamoDBWire.object(data, operation: operation)
        return DynamoDBListTablesReply(tableNames: json.wireMember("TableNames")?.wireStrings ?? [],
                                       lastEvaluatedTableName: json.wireMember("LastEvaluatedTableName")?.wireString)
    }
}

/// ListTables' reply.
public struct DynamoDBListTablesReply: Hashable, Sendable {
    public var tableNames: [String]
    /// Where the next page starts; nil on the last page.
    public var lastEvaluatedTableName: String?

    public init(tableNames: [String], lastEvaluatedTableName: String? = nil) {
        self.tableNames = tableNames
        self.lastEvaluatedTableName = lastEvaluatedTableName
    }
}

// MARK: DescribeTable

/// DescribeTable: a table's keys, indexes, status, settings and approximate size.
public struct DynamoDBDescribeTableRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "DescribeTable"

    /// The table's name or ARN.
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

    public static func response(from data: Data) throws -> DynamoDBTableDescription {
        let json = try DynamoDBWire.object(data, operation: operation)
        guard let table = json.wireMember("Table") else {
            throw DynamoDBError.unreadableReply(service: service, operation: operation, region: nil, status: 200, detail: "it has no table.")
        }
        return DynamoDBTableDescription(table)
    }
}

/// One attribute of a key schema: its name, and whether it's the partition key (HASH) or the sort key (RANGE).
public struct DynamoDBKeyElement: Hashable, Sendable {
    public enum KeyType: String, Hashable, Sendable, Codable {
        /// The partition key.
        case hash = "HASH"
        /// The sort key.
        case range = "RANGE"
    }

    public var attributeName: String
    public var keyType: KeyType

    public init(attributeName: String, keyType: KeyType) {
        self.attributeName = attributeName
        self.keyType = keyType
    }

    static func list(_ json: RelationalJSONValue?) -> [DynamoDBKeyElement] {
        (json?.wireArray ?? []).compactMap { entry in
            guard let name = entry.wireMember("AttributeName")?.wireString, let type = entry.wireMember("KeyType")?.wireString.flatMap(KeyType.init) else {
                return nil
            }
            return DynamoDBKeyElement(attributeName: name, keyType: type)
        }
    }
}

/// A key attribute's declared type: S, N or B.
public struct DynamoDBAttributeDefinition: Hashable, Sendable {
    public var attributeName: String
    public var attributeType: DynamoDBValueType

    public init(attributeName: String, attributeType: DynamoDBValueType) {
        self.attributeName = attributeName
        self.attributeType = attributeType
    }
}

/// Which attributes an index holds besides the keys.
public struct DynamoDBProjection: Hashable, Sendable {
    public enum ProjectionType: String, Hashable, Sendable, Codable {
        case all = "ALL"
        case keysOnly = "KEYS_ONLY"
        case include = "INCLUDE"
    }

    public var projectionType: ProjectionType
    /// With `include`, the attributes it holds.
    public var nonKeyAttributes: [String]

    public init(projectionType: ProjectionType, nonKeyAttributes: [String] = []) {
        self.projectionType = projectionType
        self.nonKeyAttributes = nonKeyAttributes
    }

    init?(_ json: RelationalJSONValue?) {
        guard let json, let type = json.wireMember("ProjectionType")?.wireString.flatMap(ProjectionType.init) else { return nil }
        self.init(projectionType: type, nonKeyAttributes: json.wireMember("NonKeyAttributes")?.wireStrings ?? [])
    }
}

/// A table's or index's provisioned read and write capacity.
public struct DynamoDBProvisionedThroughput: Hashable, Sendable {
    public var readCapacityUnits: Int
    public var writeCapacityUnits: Int
    public var numberOfDecreasesToday: Int?
    public var lastIncreaseDateTime: Date?
    public var lastDecreaseDateTime: Date?

    public init(readCapacityUnits: Int, writeCapacityUnits: Int, numberOfDecreasesToday: Int? = nil, lastIncreaseDateTime: Date? = nil,
                lastDecreaseDateTime: Date? = nil) {
        self.readCapacityUnits = readCapacityUnits
        self.writeCapacityUnits = writeCapacityUnits
        self.numberOfDecreasesToday = numberOfDecreasesToday
        self.lastIncreaseDateTime = lastIncreaseDateTime
        self.lastDecreaseDateTime = lastDecreaseDateTime
    }

    init?(_ json: RelationalJSONValue?) {
        guard let json, let read = json.wireMember("ReadCapacityUnits")?.wireInt, let write = json.wireMember("WriteCapacityUnits")?.wireInt else { return nil }
        self.init(readCapacityUnits: read, writeCapacityUnits: write, numberOfDecreasesToday: json.wireMember("NumberOfDecreasesToday")?.wireInt,
                  lastIncreaseDateTime: json.wireMember("LastIncreaseDateTime")?.wireDate,
                  lastDecreaseDateTime: json.wireMember("LastDecreaseDateTime")?.wireDate)
    }
}

/// A secondary index as DescribeTable describes it.
public struct DynamoDBIndexDescription: Hashable, Sendable {
    public var indexName: String
    public var keySchema: [DynamoDBKeyElement]
    public var projection: DynamoDBProjection?
    /// A global secondary index's status: "CREATING", "UPDATING", "DELETING", "ACTIVE"; nil for a local one.
    public var indexStatus: String?
    /// Whether a new global secondary index is still being filled from the table.
    public var isBackfilling: Bool
    /// About how many items it holds (refreshed about every six hours).
    public var itemCount: Int?
    /// About how many bytes it holds (refreshed about every six hours).
    public var indexSizeBytes: Int?
    public var indexARN: String?
    /// A global secondary index's own provisioned capacity.
    public var provisionedThroughput: DynamoDBProvisionedThroughput?

    public init(indexName: String, keySchema: [DynamoDBKeyElement], projection: DynamoDBProjection? = nil, indexStatus: String? = nil,
                isBackfilling: Bool = false, itemCount: Int? = nil, indexSizeBytes: Int? = nil, indexARN: String? = nil,
                provisionedThroughput: DynamoDBProvisionedThroughput? = nil) {
        self.indexName = indexName
        self.keySchema = keySchema
        self.projection = projection
        self.indexStatus = indexStatus
        self.isBackfilling = isBackfilling
        self.itemCount = itemCount
        self.indexSizeBytes = indexSizeBytes
        self.indexARN = indexARN
        self.provisionedThroughput = provisionedThroughput
    }

    init(_ json: RelationalJSONValue) {
        self.init(indexName: json.wireMember("IndexName")?.wireString ?? "", keySchema: DynamoDBKeyElement.list(json.wireMember("KeySchema")),
                  projection: DynamoDBProjection(json.wireMember("Projection")), indexStatus: json.wireMember("IndexStatus")?.wireString,
                  isBackfilling: json.wireMember("Backfilling")?.wireBool ?? false, itemCount: json.wireMember("ItemCount")?.wireInt,
                  indexSizeBytes: json.wireMember("IndexSizeBytes")?.wireInt, indexARN: json.wireMember("IndexArn")?.wireString,
                  provisionedThroughput: DynamoDBProvisionedThroughput(json.wireMember("ProvisionedThroughput")))
    }

    /// The partition key's attribute name.
    public var partitionKey: String? { keySchema.first { $0.keyType == .hash }?.attributeName }

    /// The sort key's attribute name; nil when the index has none.
    public var sortKey: String? { keySchema.first { $0.keyType == .range }?.attributeName }
}

/// A table as DescribeTable describes it: the parts every area reads, and the whole description as it came (`raw`,
/// DynamoDB JSON) for the settings other areas read themselves.
public struct DynamoDBTableDescription: Hashable, Sendable {
    public var tableName: String
    public var tableARN: String?
    public var tableID: String?
    /// "CREATING", "UPDATING", "DELETING", "ACTIVE", "INACCESSIBLE_ENCRYPTION_CREDENTIALS", "ARCHIVING", "ARCHIVED".
    public var tableStatus: String
    public var keySchema: [DynamoDBKeyElement]
    public var attributeDefinitions: [DynamoDBAttributeDefinition]
    public var globalSecondaryIndexes: [DynamoDBIndexDescription]
    public var localSecondaryIndexes: [DynamoDBIndexDescription]
    /// About how many items it holds (refreshed about every six hours).
    public var itemCount: Int?
    /// About how many bytes it holds (refreshed about every six hours).
    public var tableSizeBytes: Int?
    public var creationDateTime: Date?
    /// "PROVISIONED" or "PAY_PER_REQUEST"; nil when DynamoDB doesn't say (a table that's always been provisioned).
    public var billingMode: String?
    public var provisionedThroughput: DynamoDBProvisionedThroughput?
    /// The newest stream's ARN, when the table has a stream.
    public var latestStreamARN: String?
    public var deletionProtectionEnabled: Bool
    /// The description's JSON object, as it came.
    public var raw: Data

    public init(tableName: String, tableStatus: String = "ACTIVE", keySchema: [DynamoDBKeyElement] = [],
                attributeDefinitions: [DynamoDBAttributeDefinition] = [],
                globalSecondaryIndexes: [DynamoDBIndexDescription] = [], localSecondaryIndexes: [DynamoDBIndexDescription] = [], tableARN: String? = nil,
                tableID: String? = nil, itemCount: Int? = nil, tableSizeBytes: Int? = nil, creationDateTime: Date? = nil, billingMode: String? = nil,
                provisionedThroughput: DynamoDBProvisionedThroughput? = nil, latestStreamARN: String? = nil, deletionProtectionEnabled: Bool = false,
                raw: Data = Data("{}".utf8)) {
        self.tableName = tableName
        self.tableARN = tableARN
        self.tableID = tableID
        self.tableStatus = tableStatus
        self.keySchema = keySchema
        self.attributeDefinitions = attributeDefinitions
        self.globalSecondaryIndexes = globalSecondaryIndexes
        self.localSecondaryIndexes = localSecondaryIndexes
        self.itemCount = itemCount
        self.tableSizeBytes = tableSizeBytes
        self.creationDateTime = creationDateTime
        self.billingMode = billingMode
        self.provisionedThroughput = provisionedThroughput
        self.latestStreamARN = latestStreamARN
        self.deletionProtectionEnabled = deletionProtectionEnabled
        self.raw = raw
    }

    /// A description from DescribeTable's (or CreateTable's, UpdateTable's, DeleteTable's) `Table` or
    /// `TableDescription` object.
    init(_ json: RelationalJSONValue) {
        let definitions = (json.wireMember("AttributeDefinitions")?.wireArray ?? []).compactMap { entry -> DynamoDBAttributeDefinition? in
            guard let name = entry.wireMember("AttributeName")?.wireString,
                  let type = entry.wireMember("AttributeType")?.wireString.flatMap(DynamoDBValueType.init(rawValue:)) else { return nil }
            return DynamoDBAttributeDefinition(attributeName: name, attributeType: type)
        }
        self.init(tableName: json.wireMember("TableName")?.wireString ?? "", tableStatus: json.wireMember("TableStatus")?.wireString ?? "",
                  keySchema: DynamoDBKeyElement.list(json.wireMember("KeySchema")), attributeDefinitions: definitions,
                  globalSecondaryIndexes: (json.wireMember("GlobalSecondaryIndexes")?.wireArray ?? []).map(DynamoDBIndexDescription.init),
                  localSecondaryIndexes: (json.wireMember("LocalSecondaryIndexes")?.wireArray ?? []).map(DynamoDBIndexDescription.init),
                  tableARN: json.wireMember("TableArn")?.wireString, tableID: json.wireMember("TableId")?.wireString,
                  itemCount: json.wireMember("ItemCount")?.wireInt, tableSizeBytes: json.wireMember("TableSizeBytes")?.wireInt,
                  creationDateTime: json.wireMember("CreationDateTime")?.wireDate,
                  billingMode: json.wireMember("BillingModeSummary")?.wireMember("BillingMode")?.wireString,
                  provisionedThroughput: DynamoDBProvisionedThroughput(json.wireMember("ProvisionedThroughput")),
                  latestStreamARN: json.wireMember("LatestStreamArn")?.wireString,
                  deletionProtectionEnabled: json.wireMember("DeletionProtectionEnabled")?.wireBool ?? false,
                  raw: Data(RelationalJSONWriter.bytes(json, pretty: false)))
    }

    /// A description from the JSON object of one, as `raw` keeps it. Throws `DynamoDBError` for text that isn't one.
    public init(rawJSON data: Data) throws {
        self.init(try DynamoDBWire.object(data, operation: DynamoDBDescribeTableRequest.operation))
    }

    /// The partition key's attribute name.
    public var partitionKey: String? { keySchema.first { $0.keyType == .hash }?.attributeName }

    /// The sort key's attribute name; nil when the table has none.
    public var sortKey: String? { keySchema.first { $0.keyType == .range }?.attributeName }

    /// The key attributes' names: the partition key, then the sort key.
    public var keyAttributeNames: [String] { [partitionKey, sortKey].compactMap(\.self) }

    /// A key attribute's declared type.
    public func type(ofAttribute name: String) -> DynamoDBValueType? {
        attributeDefinitions.first { $0.attributeName == name }?.attributeType
    }

    /// An index by name, global or local.
    public func index(named name: String) -> DynamoDBIndexDescription? {
        (globalSecondaryIndexes + localSecondaryIndexes).first { $0.indexName == name }
    }

    /// Whether the table and every index are ACTIVE, as DynamoDB wants before most changes.
    public var isActive: Bool {
        tableStatus == "ACTIVE" && globalSecondaryIndexes.allSatisfy { ($0.indexStatus ?? "ACTIVE") == "ACTIVE" }
    }
}

// MARK: DescribeLimits

/// DescribeLimits: the account's provisioned capacity quotas in the region. DynamoDB asks that it be called at most
/// once a minute.
public struct DynamoDBDescribeLimitsRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "DescribeLimits"

    public init() {}

    public var isWrite: Bool { false }

    public func body() throws -> Data { Data("{}".utf8) }

    public static func response(from data: Data) throws -> DynamoDBLimits {
        let json = try DynamoDBWire.object(data, operation: operation)
        return DynamoDBLimits(accountMaxReadCapacityUnits: json.wireMember("AccountMaxReadCapacityUnits")?.wireInt,
                              accountMaxWriteCapacityUnits: json.wireMember("AccountMaxWriteCapacityUnits")?.wireInt,
                              tableMaxReadCapacityUnits: json.wireMember("TableMaxReadCapacityUnits")?.wireInt,
                              tableMaxWriteCapacityUnits: json.wireMember("TableMaxWriteCapacityUnits")?.wireInt)
    }
}

/// The account's provisioned capacity quotas in a region.
public struct DynamoDBLimits: Hashable, Sendable {
    public var accountMaxReadCapacityUnits: Int?
    public var accountMaxWriteCapacityUnits: Int?
    public var tableMaxReadCapacityUnits: Int?
    public var tableMaxWriteCapacityUnits: Int?

    public init(accountMaxReadCapacityUnits: Int? = nil, accountMaxWriteCapacityUnits: Int? = nil, tableMaxReadCapacityUnits: Int? = nil,
                tableMaxWriteCapacityUnits: Int? = nil) {
        self.accountMaxReadCapacityUnits = accountMaxReadCapacityUnits
        self.accountMaxWriteCapacityUnits = accountMaxWriteCapacityUnits
        self.tableMaxReadCapacityUnits = tableMaxReadCapacityUnits
        self.tableMaxWriteCapacityUnits = tableMaxWriteCapacityUnits
    }
}
