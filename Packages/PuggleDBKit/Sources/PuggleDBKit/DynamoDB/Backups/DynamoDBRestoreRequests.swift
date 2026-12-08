import Foundation

/// An index a restore keeps, as the restore writes it in its override lists: the index's keys and projection, and
/// its own capacity when the restored table is provisioned.
public struct DynamoDBRestoreIndex: Hashable, Sendable, Identifiable {
    public var indexName: String
    public var keySchema: [DynamoDBKeyElement]
    public var projection: DynamoDBProjection
    /// A global secondary index's provisioned capacity, for a restore to provisioned capacity.
    public var provisionedThroughput: DynamoDBProvisionedThroughput?

    public init(indexName: String, keySchema: [DynamoDBKeyElement], projection: DynamoDBProjection = DynamoDBProjection(projectionType: .all),
                provisionedThroughput: DynamoDBProvisionedThroughput? = nil) {
        self.indexName = indexName
        self.keySchema = keySchema
        self.projection = projection
        self.provisionedThroughput = provisionedThroughput
    }

    /// An index as DescribeTable or DescribeBackup describes it.
    public init(_ index: DynamoDBIndexDescription) {
        self.init(indexName: index.indexName, keySchema: index.keySchema, projection: index.projection ?? DynamoDBProjection(projectionType: .all),
                  provisionedThroughput: index.provisionedThroughput.flatMap { $0.readCapacityUnits > 0 ? $0 : nil })
    }

    public var id: String { indexName }

    func json(global: Bool, provisioned: Bool) -> RelationalJSONValue {
        var object = DynamoDBWireObject()
        object.set("IndexName", indexName)
        object.set("KeySchema", DynamoDBBackupWire.keySchema(keySchema))
        object.set("Projection", DynamoDBBackupWire.projection(projection))
        if global, provisioned {
            let throughput = provisionedThroughput ?? DynamoDBProvisionedThroughput(readCapacityUnits: 5, writeCapacityUnits: 5)
            object.set("ProvisionedThroughput", DynamoDBBackupWire.throughput(read: throughput.readCapacityUnits, write: throughput.writeCapacityUnits))
        }
        return object.json
    }
}

/// What a restore changes from the table it comes from: the billing mode and capacity, which indexes it keeps, and its
/// encryption. Left as they are, the restored table has the source's settings as they were at the backup or the time.
public struct DynamoDBRestoreOverrides: Hashable, Sendable {
    /// The table's encryption at rest.
    public enum Encryption: Hashable, Sendable {
        /// A key DynamoDB owns, at no charge.
        case ownedByDynamoDB
        /// The AWS managed key for DynamoDB (`aws/dynamodb`) in AWS KMS.
        case awsManagedKey
        /// A customer managed key in AWS KMS: its ID, ARN or alias.
        case customerManagedKey(String)
    }

    /// "PAY_PER_REQUEST" or "PROVISIONED"; nil keeps the source's.
    public var billingMode: String?
    /// The table's capacity, for a restore to provisioned capacity.
    public var provisionedThroughput: DynamoDBProvisionedThroughput?
    /// The global secondary indexes to keep; nil keeps every one.
    public var globalSecondaryIndexes: [DynamoDBRestoreIndex]?
    /// The local secondary indexes to keep; nil keeps every one.
    public var localSecondaryIndexes: [DynamoDBRestoreIndex]?
    /// The encryption; nil keeps the source's. A restore to another region needs one.
    public var encryption: Encryption?

    public init(billingMode: String? = nil, provisionedThroughput: DynamoDBProvisionedThroughput? = nil,
                globalSecondaryIndexes: [DynamoDBRestoreIndex]? = nil, localSecondaryIndexes: [DynamoDBRestoreIndex]? = nil,
                encryption: Encryption? = nil) {
        self.billingMode = billingMode
        self.provisionedThroughput = provisionedThroughput
        self.globalSecondaryIndexes = globalSecondaryIndexes
        self.localSecondaryIndexes = localSecondaryIndexes
        self.encryption = encryption
    }

    /// Whether it changes nothing.
    public var isEmpty: Bool { self == DynamoDBRestoreOverrides() }

    /// The overrides' members, as both restores write them.
    func write(into object: inout DynamoDBWireObject) {
        object.set("BillingModeOverride", billingMode)
        let provisioned = billingMode == "PROVISIONED"
        if provisioned {
            let throughput = provisionedThroughput ?? DynamoDBProvisionedThroughput(readCapacityUnits: 5, writeCapacityUnits: 5)
            object.set("ProvisionedThroughputOverride", DynamoDBBackupWire.throughput(read: throughput.readCapacityUnits,
                                                                                   write: throughput.writeCapacityUnits))
        }
        if let globalSecondaryIndexes {
            object.set("GlobalSecondaryIndexOverride", RelationalJSONValue.array(globalSecondaryIndexes.map { $0.json(global: true, provisioned: provisioned) }))
        }
        if let localSecondaryIndexes {
            object.set("LocalSecondaryIndexOverride", RelationalJSONValue.array(localSecondaryIndexes.map { $0.json(global: false, provisioned: false) }))
        }
        if let encryption {
            var sse = DynamoDBWireObject()
            switch encryption {
            case .ownedByDynamoDB:
                sse.set("Enabled", false)
            case .awsManagedKey:
                sse.set("Enabled", true)
                sse.set("SSEType", "KMS")
            case .customerManagedKey(let key):
                sse.set("Enabled", true)
                sse.set("SSEType", "KMS")
                sse.set("KMSMasterKeyId", key)
            }
            object.set("SSESpecificationOverride", sse.json)
        }
    }
}

/// RestoreTableFromBackup: a new table from an on-demand backup, in the backup's region. The new table is CREATING
/// while the items are restored (a few minutes to hours, by size), then ACTIVE. Its name mustn't be taken
/// (TableAlreadyExistsException), and a region runs at most 50 restores at once (LimitExceededException).
public struct DynamoDBRestoreTableFromBackupRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "RestoreTableFromBackup"

    public var targetTableName: String
    public var backupARN: String
    public var overrides: DynamoDBRestoreOverrides

    public init(targetTableName: String, backupARN: String, overrides: DynamoDBRestoreOverrides = DynamoDBRestoreOverrides()) {
        self.targetTableName = targetTableName
        self.backupARN = backupARN
        self.overrides = overrides
    }

    public var isWrite: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TargetTableName", targetTableName)
        object.set("BackupArn", backupARN)
        overrides.write(into: &object)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBTableDescription {
        try DynamoDBRestoreReply.table(data, operation: operation)
    }
}

/// RestoreTableToPointInTime: a new table from a table with point-in-time recovery, as it was at a time in its window
/// (or at the latest restorable time). Sent to another region's endpoint with the source's ARN, it restores there,
/// and then needs its encryption named.
public struct DynamoDBRestoreTableToPointInTimeRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "RestoreTableToPointInTime"

    /// The source table's name, in this region.
    public var sourceTableName: String?
    /// The source table's ARN: needed for a restore into another region.
    public var sourceTableARN: String?
    public var targetTableName: String
    /// The time to restore to; nil for the latest restorable time.
    public var restoreDateTime: Date?
    public var overrides: DynamoDBRestoreOverrides

    public init(sourceTableName: String? = nil, sourceTableARN: String? = nil, targetTableName: String, restoreDateTime: Date? = nil,
                overrides: DynamoDBRestoreOverrides = DynamoDBRestoreOverrides()) {
        self.sourceTableName = sourceTableName
        self.sourceTableARN = sourceTableARN
        self.targetTableName = targetTableName
        self.restoreDateTime = restoreDateTime
        self.overrides = overrides
    }

    public var isWrite: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        if let sourceTableARN {
            object.set("SourceTableArn", sourceTableARN)
        } else {
            object.set("SourceTableName", sourceTableName)
        }
        object.set("TargetTableName", targetTableName)
        if let restoreDateTime {
            object.set("RestoreDateTime", DynamoDBBackupWire.time(restoreDateTime))
        } else {
            object.set("UseLatestRestorableTime", true)
        }
        overrides.write(into: &object)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBTableDescription {
        try DynamoDBRestoreReply.table(data, operation: operation)
    }
}

/// Reading both restores' replies.
enum DynamoDBRestoreReply {
    static func table(_ data: Data, operation: String) throws -> DynamoDBTableDescription {
        let json = try DynamoDBWire.object(data, operation: operation)
        guard let table = json.wireMember("TableDescription") else {
            throw DynamoDBError.unreadableReply(service: .dynamoDB, operation: operation, region: nil, status: 200, detail: "it has no table.")
        }
        return DynamoDBTableDescription(table)
    }
}

/// A restored table's `RestoreSummary`: where it came from, when, and whether the restore is still running.
public struct DynamoDBRestoreSummary: Hashable, Sendable {
    public var sourceBackupARN: String?
    public var sourceTableARN: String?
    public var restoreDateTime: Date?
    public var isInProgress: Bool

    public init(sourceBackupARN: String? = nil, sourceTableARN: String? = nil, restoreDateTime: Date? = nil, isInProgress: Bool = false) {
        self.sourceBackupARN = sourceBackupARN
        self.sourceTableARN = sourceTableARN
        self.restoreDateTime = restoreDateTime
        self.isInProgress = isInProgress
    }

    /// The table's restore summary; nil for a table that wasn't restored.
    public init?(_ table: DynamoDBTableDescription) {
        guard let json = try? DynamoDBWire.object(table.raw, operation: DynamoDBDescribeTableRequest.operation),
              let summary = json.wireMember("RestoreSummary") else { return nil }
        self.init(sourceBackupARN: summary.wireMember("SourceBackupArn")?.wireString, sourceTableARN: summary.wireMember("SourceTableArn")?.wireString,
                  restoreDateTime: summary.wireMember("RestoreDateTime")?.wireDate,
                  isInProgress: summary.wireMember("RestoreInProgress")?.wireBool ?? false)
    }
}
