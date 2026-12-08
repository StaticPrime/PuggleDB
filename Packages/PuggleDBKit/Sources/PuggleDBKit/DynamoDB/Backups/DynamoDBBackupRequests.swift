import Foundation

// MARK: Backups

/// An on-demand backup, as ListBackups, CreateBackup and DescribeBackup describe it.
public struct DynamoDBBackupSummary: Hashable, Sendable, Identifiable {
    /// What a backup is: one made by someone (USER), one DynamoDB made itself when a table was deleted with a backup
    /// asked for (SYSTEM), or one AWS Backup made (AWS_BACKUP), which only AWS Backup deletes.
    public enum BackupType: String, Hashable, Sendable, Codable, CaseIterable {
        case user = "USER"
        case system = "SYSTEM"
        case awsBackup = "AWS_BACKUP"

        /// What the backups tab calls it.
        public var displayName: String {
            switch self {
            case .user: "On demand"
            case .system: "Made when the table was deleted"
            case .awsBackup: "AWS Backup"
            }
        }
    }

    public var backupARN: String
    public var backupName: String
    /// The table it was made from.
    public var tableName: String
    public var tableARN: String?
    public var tableID: String?
    /// "CREATING", "AVAILABLE" or "DELETED".
    public var backupStatus: String
    /// "USER", "SYSTEM" or "AWS_BACKUP"; empty when DynamoDB didn't say.
    public var backupType: String
    public var creationDateTime: Date?
    /// When AWS Backup deletes it, for one of AWS Backup's with a cold storage rule.
    public var expiryDateTime: Date?
    /// Its size; nil while it's being made.
    public var sizeBytes: Int?

    public init(backupARN: String, backupName: String, tableName: String = "", tableARN: String? = nil, tableID: String? = nil,
                backupStatus: String = "AVAILABLE", backupType: String = "USER", creationDateTime: Date? = nil, expiryDateTime: Date? = nil,
                sizeBytes: Int? = nil) {
        self.backupARN = backupARN
        self.backupName = backupName
        self.tableName = tableName
        self.tableARN = tableARN
        self.tableID = tableID
        self.backupStatus = backupStatus
        self.backupType = backupType
        self.creationDateTime = creationDateTime
        self.expiryDateTime = expiryDateTime
        self.sizeBytes = sizeBytes
    }

    public var id: String { backupARN }

    /// Whether it can be restored from.
    public var isAvailable: Bool { backupStatus == "AVAILABLE" }

    /// Whether DeleteBackup may delete it: AWS Backup's backups are deleted in AWS Backup.
    public var isDeletable: Bool { backupType != BackupType.awsBackup.rawValue && backupStatus != "DELETED" }

    /// Its type, when DynamoDB named one PuggleDB knows.
    public var type: BackupType? { BackupType(rawValue: backupType) }

    /// A summary from ListBackups' `BackupSummaries` entry.
    init(summary json: RelationalJSONValue) {
        self.init(backupARN: json.wireMember("BackupArn")?.wireString ?? "", backupName: json.wireMember("BackupName")?.wireString ?? "",
                  tableName: json.wireMember("TableName")?.wireString ?? "", tableARN: json.wireMember("TableArn")?.wireString,
                  tableID: json.wireMember("TableId")?.wireString, backupStatus: json.wireMember("BackupStatus")?.wireString ?? "",
                  backupType: json.wireMember("BackupType")?.wireString ?? "", creationDateTime: json.wireMember("BackupCreationDateTime")?.wireDate,
                  expiryDateTime: json.wireMember("BackupExpiryDateTime")?.wireDate, sizeBytes: json.wireMember("BackupSizeBytes")?.wireInt)
    }

    /// A summary from a `BackupDetails` object, with the table it was made from.
    init(details json: RelationalJSONValue, tableName: String, tableARN: String?, tableID: String?) {
        self.init(backupARN: json.wireMember("BackupArn")?.wireString ?? "", backupName: json.wireMember("BackupName")?.wireString ?? "",
                  tableName: tableName, tableARN: tableARN, tableID: tableID, backupStatus: json.wireMember("BackupStatus")?.wireString ?? "",
                  backupType: json.wireMember("BackupType")?.wireString ?? "", creationDateTime: json.wireMember("BackupCreationDateTime")?.wireDate,
                  expiryDateTime: json.wireMember("BackupExpiryDateTime")?.wireDate, sizeBytes: json.wireMember("BackupSizeBytes")?.wireInt)
    }

    /// Whether `name` is a name DynamoDB takes for a backup: 3 to 255 letters, digits, `_`, `-` and `.`. Returns the
    /// sentence saying what's wrong, or nil.
    public static func problem(withName name: String) -> String? {
        if name.count < 3 { return "A backup’s name needs at least 3 characters." }
        if name.count > 255 { return "A backup’s name can be at most 255 characters." }
        let allowed = name.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-" || scalar == ".")
        }
        return allowed ? nil : "A backup’s name can have only letters, digits, underscores (_), hyphens (-) and periods (.)."
    }

    /// A name for a backup of `tableName` made at `date`: the table's name with the characters DynamoDB refuses
    /// replaced, then the date and time ("orders-2026-12-07-1530").
    public static func suggestedName(for tableName: String, at date: Date = Date(), calendar: Calendar = .current) -> String {
        let cleaned = String(tableName.unicodeScalars.map { scalar -> Character in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "_-.".unicodeScalars.contains(scalar)) ? Character(scalar) : "-"
        })
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let stamp = String(format: "%04d-%02d-%02d-%02d%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0, parts.hour ?? 0, parts.minute ?? 0)
        return String(cleaned.prefix(255 - stamp.count - 1)) + "-" + stamp
    }
}

/// The table a backup was made from, and what it held then, as DescribeBackup tells it.
public struct DynamoDBBackupDescription: Hashable, Sendable {
    public var backup: DynamoDBBackupSummary
    /// The table's keys.
    public var keySchema: [DynamoDBKeyElement]
    /// "PROVISIONED" or "PAY_PER_REQUEST".
    public var billingMode: String?
    public var provisionedThroughput: DynamoDBProvisionedThroughput?
    public var itemCount: Int?
    public var tableSizeBytes: Int?
    public var tableCreationDateTime: Date?
    /// The table's indexes when it was backed up.
    public var globalSecondaryIndexes: [DynamoDBIndexDescription]
    public var localSecondaryIndexes: [DynamoDBIndexDescription]
    /// Whether the table had a stream, and its view type.
    public var streamViewType: String?
    /// The time to live attribute the table had, when it was on.
    public var timeToLiveAttribute: String?
    /// "ENABLED", "ENABLING"… and "KMS" or "AES256", when the description says.
    public var encryptionStatus: String?
    public var encryptionType: String?
    public var kmsKeyARN: String?

    public init(backup: DynamoDBBackupSummary, keySchema: [DynamoDBKeyElement] = [], billingMode: String? = nil,
                provisionedThroughput: DynamoDBProvisionedThroughput? = nil, itemCount: Int? = nil, tableSizeBytes: Int? = nil,
                tableCreationDateTime: Date? = nil, globalSecondaryIndexes: [DynamoDBIndexDescription] = [],
                localSecondaryIndexes: [DynamoDBIndexDescription] = [], streamViewType: String? = nil, timeToLiveAttribute: String? = nil,
                encryptionStatus: String? = nil, encryptionType: String? = nil, kmsKeyARN: String? = nil) {
        self.backup = backup
        self.keySchema = keySchema
        self.billingMode = billingMode
        self.provisionedThroughput = provisionedThroughput
        self.itemCount = itemCount
        self.tableSizeBytes = tableSizeBytes
        self.tableCreationDateTime = tableCreationDateTime
        self.globalSecondaryIndexes = globalSecondaryIndexes
        self.localSecondaryIndexes = localSecondaryIndexes
        self.streamViewType = streamViewType
        self.timeToLiveAttribute = timeToLiveAttribute
        self.encryptionStatus = encryptionStatus
        self.encryptionType = encryptionType
        self.kmsKeyARN = kmsKeyARN
    }

    /// A description from DescribeBackup's or DeleteBackup's `BackupDescription`.
    init(_ json: RelationalJSONValue) {
        let source = json.wireMember("SourceTableDetails")
        let features = json.wireMember("SourceTableFeatureDetails")
        let backup = DynamoDBBackupSummary(details: json.wireMember("BackupDetails") ?? .object([]),
                                           tableName: source?.wireMember("TableName")?.wireString ?? "",
                                           tableARN: source?.wireMember("TableArn")?.wireString, tableID: source?.wireMember("TableId")?.wireString)
        let stream = features?.wireMember("StreamDescription")
        let ttl = features?.wireMember("TimeToLiveDescription")
        let sse = features?.wireMember("SSEDescription")
        self.init(backup: backup, keySchema: DynamoDBKeyElement.list(source?.wireMember("KeySchema")),
                  billingMode: source?.wireMember("BillingMode")?.wireString,
                  provisionedThroughput: DynamoDBProvisionedThroughput(source?.wireMember("ProvisionedThroughput")),
                  itemCount: source?.wireMember("ItemCount")?.wireInt, tableSizeBytes: source?.wireMember("TableSizeBytes")?.wireInt,
                  tableCreationDateTime: source?.wireMember("TableCreationDateTime")?.wireDate,
                  globalSecondaryIndexes: (features?.wireMember("GlobalSecondaryIndexes")?.wireArray ?? []).map(DynamoDBIndexDescription.init),
                  localSecondaryIndexes: (features?.wireMember("LocalSecondaryIndexes")?.wireArray ?? []).map(DynamoDBIndexDescription.init),
                  streamViewType: stream?.wireMember("StreamEnabled")?.wireBool == true ? stream?.wireMember("StreamViewType")?.wireString : nil,
                  timeToLiveAttribute: ["ENABLED", "ENABLING"].contains(ttl?.wireMember("TimeToLiveStatus")?.wireString ?? "")
                    ? ttl?.wireMember("AttributeName")?.wireString : nil,
                  encryptionStatus: sse?.wireMember("Status")?.wireString, encryptionType: sse?.wireMember("SSEType")?.wireString,
                  kmsKeyARN: sse?.wireMember("KMSMasterKeyArn")?.wireString)
    }
}

/// CreateBackup: an on-demand backup of a table, made at once whatever the table's size. The backup is CREATING for a
/// moment, then AVAILABLE. A table with point-in-time recovery being turned on can't be backed up until that's done
/// (ContinuousBackupsUnavailableException).
public struct DynamoDBCreateBackupRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "CreateBackup"

    public var tableName: String
    public var backupName: String

    public init(tableName: String, backupName: String) {
        self.tableName = tableName
        self.backupName = backupName
    }

    public var isWrite: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        object.set("BackupName", backupName)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBBackupSummary {
        let json = try DynamoDBWire.object(data, operation: operation)
        guard let details = json.wireMember("BackupDetails") else {
            throw DynamoDBError.unreadableReply(service: service, operation: operation, region: nil, status: 200, detail: "it has no backup.")
        }
        return DynamoDBBackupSummary(details: details, tableName: "", tableARN: nil, tableID: nil)
    }
}

/// DescribeBackup: a backup and the table it was made from.
public struct DynamoDBDescribeBackupRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "DescribeBackup"

    public var backupARN: String

    public init(backupARN: String) {
        self.backupARN = backupARN
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("BackupArn", backupARN)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBBackupDescription {
        let json = try DynamoDBWire.object(data, operation: operation)
        guard let description = json.wireMember("BackupDescription") else {
            throw DynamoDBError.unreadableReply(service: service, operation: operation, region: nil, status: 200, detail: "it has no backup.")
        }
        return DynamoDBBackupDescription(description)
    }
}

/// DeleteBackup: deletes an on-demand backup (not one of AWS Backup's). A backup being made or restored from is
/// refused with BackupInUseException.
public struct DynamoDBDeleteBackupRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "DeleteBackup"

    public var backupARN: String

    public init(backupARN: String) {
        self.backupARN = backupARN
    }

    public var isWrite: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("BackupArn", backupARN)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBBackupDescription {
        let json = try DynamoDBWire.object(data, operation: operation)
        return DynamoDBBackupDescription(json.wireMember("BackupDescription") ?? .object([]))
    }
}

/// ListBackups: a page of the region's backups, newest last, of one table or all of them; the next page starts after
/// `lastEvaluatedBackupARN`. Without a type, DynamoDB lists only USER backups, so PuggleDB asks for ALL.
public struct DynamoDBListBackupsRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "ListBackups"

    /// Only this table's backups; nil for every table's.
    public var tableName: String?
    /// 1 to 100.
    public var limit: Int?
    /// Only backups made at or after this time.
    public var createdAfter: Date?
    /// Only backups made before this time.
    public var createdBefore: Date?
    /// "USER", "SYSTEM", "AWS_BACKUP" or "ALL".
    public var backupType: String
    public var exclusiveStartBackupARN: String?

    public init(tableName: String? = nil, limit: Int? = nil, createdAfter: Date? = nil, createdBefore: Date? = nil, backupType: String = "ALL",
                exclusiveStartBackupARN: String? = nil) {
        self.tableName = tableName
        self.limit = limit
        self.createdAfter = createdAfter
        self.createdBefore = createdBefore
        self.backupType = backupType
        self.exclusiveStartBackupARN = exclusiveStartBackupARN
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        object.set("Limit", limit)
        object.set("TimeRangeLowerBound", createdAfter.map(DynamoDBBackupWire.time))
        object.set("TimeRangeUpperBound", createdBefore.map(DynamoDBBackupWire.time))
        object.set("BackupType", backupType)
        object.set("ExclusiveStartBackupArn", exclusiveStartBackupARN)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBBackupPage {
        let json = try DynamoDBWire.object(data, operation: operation)
        return DynamoDBBackupPage(backups: (json.wireMember("BackupSummaries")?.wireArray ?? []).map(DynamoDBBackupSummary.init(summary:)),
                                  lastEvaluatedBackupARN: json.wireMember("LastEvaluatedBackupArn")?.wireString)
    }
}

/// A page of ListBackups.
public struct DynamoDBBackupPage: Hashable, Sendable {
    public var backups: [DynamoDBBackupSummary]
    /// Where the next page starts; nil on the last page.
    public var lastEvaluatedBackupARN: String?

    public init(backups: [DynamoDBBackupSummary] = [], lastEvaluatedBackupARN: String? = nil) {
        self.backups = backups
        self.lastEvaluatedBackupARN = lastEvaluatedBackupARN
    }
}

// MARK: Point-in-time recovery

/// A table's continuous backups and point-in-time recovery, as DescribeContinuousBackups tells them.
public struct DynamoDBContinuousBackups: Hashable, Sendable {
    /// "ENABLED" or "DISABLED": whether DynamoDB keeps the table's changes at all (always ENABLED for a table that
    /// exists).
    public var continuousBackupsStatus: String
    /// "ENABLED", "DISABLED" or "ENABLING".
    public var pointInTimeRecoveryStatus: String
    /// How many days back a restore can go: 1 to 35.
    public var recoveryPeriodInDays: Int?
    /// The earliest time a restore can go back to.
    public var earliestRestorableDateTime: Date?
    /// The latest, usually about five minutes ago.
    public var latestRestorableDateTime: Date?

    public init(continuousBackupsStatus: String = "ENABLED", pointInTimeRecoveryStatus: String = "DISABLED", recoveryPeriodInDays: Int? = nil,
                earliestRestorableDateTime: Date? = nil, latestRestorableDateTime: Date? = nil) {
        self.continuousBackupsStatus = continuousBackupsStatus
        self.pointInTimeRecoveryStatus = pointInTimeRecoveryStatus
        self.recoveryPeriodInDays = recoveryPeriodInDays
        self.earliestRestorableDateTime = earliestRestorableDateTime
        self.latestRestorableDateTime = latestRestorableDateTime
    }

    /// The fewest and most days point-in-time recovery may keep.
    public static let recoveryPeriods = 1...35

    /// Whether point-in-time recovery is on.
    public var isEnabled: Bool { pointInTimeRecoveryStatus == "ENABLED" }

    init(_ json: RelationalJSONValue) {
        let pitr = json.wireMember("PointInTimeRecoveryDescription")
        self.init(continuousBackupsStatus: json.wireMember("ContinuousBackupsStatus")?.wireString ?? "",
                  pointInTimeRecoveryStatus: pitr?.wireMember("PointInTimeRecoveryStatus")?.wireString ?? "DISABLED",
                  recoveryPeriodInDays: pitr?.wireMember("RecoveryPeriodInDays")?.wireInt,
                  earliestRestorableDateTime: pitr?.wireMember("EarliestRestorableDateTime")?.wireDate,
                  latestRestorableDateTime: pitr?.wireMember("LatestRestorableDateTime")?.wireDate)
    }

    static func response(_ data: Data, operation: String) throws -> DynamoDBContinuousBackups {
        let json = try DynamoDBWire.object(data, operation: operation)
        guard let description = json.wireMember("ContinuousBackupsDescription") else {
            throw DynamoDBError.unreadableReply(service: .dynamoDB, operation: operation, region: nil, status: 200,
                                                detail: "it has no continuous backups description.")
        }
        return DynamoDBContinuousBackups(description)
    }
}

/// DescribeContinuousBackups: whether a table has point-in-time recovery, and the window a restore can go back to.
public struct DynamoDBDescribeContinuousBackupsRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "DescribeContinuousBackups"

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

    public static func response(from data: Data) throws -> DynamoDBContinuousBackups {
        try DynamoDBContinuousBackups.response(data, operation: operation)
    }
}

/// UpdateContinuousBackups: turns point-in-time recovery on (keeping 1 to 35 days) or off. A table that was just made
/// may not take it yet (ContinuousBackupsUnavailableException): wait until it's ACTIVE, then try again.
public struct DynamoDBUpdateContinuousBackupsRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "UpdateContinuousBackups"

    public var tableName: String
    public var isEnabled: Bool
    /// How many days to keep, 1 to 35; nil for DynamoDB's 35 (or to leave it as it is).
    public var recoveryPeriodInDays: Int?

    public init(tableName: String, isEnabled: Bool, recoveryPeriodInDays: Int? = nil) {
        self.tableName = tableName
        self.isEnabled = isEnabled
        self.recoveryPeriodInDays = recoveryPeriodInDays
    }

    public var isWrite: Bool { true }

    public var isIdempotent: Bool { true }

    public func body() throws -> Data {
        var specification = DynamoDBWireObject()
        specification.set("PointInTimeRecoveryEnabled", isEnabled)
        if isEnabled { specification.set("RecoveryPeriodInDays", recoveryPeriodInDays) }
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        object.set("PointInTimeRecoverySpecification", specification.json)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBContinuousBackups {
        try DynamoDBContinuousBackups.response(data, operation: operation)
    }
}

// MARK: Writing

/// Pieces the backup, restore, export and import requests write.
enum DynamoDBBackupWire {
    /// A time as DynamoDB's JSON protocol takes it: seconds since 1970, with milliseconds when it has them.
    static func time(_ date: Date) -> RelationalJSONValue {
        let milliseconds = (date.timeIntervalSince1970 * 1000).rounded()
        if milliseconds.truncatingRemainder(dividingBy: 1000) == 0 { return .number(String(Int64(milliseconds / 1000))) }
        return .number(String(format: "%.3f", milliseconds / 1000))
    }

    /// A key schema as requests write it.
    static func keySchema(_ keys: [DynamoDBKeyElement]) -> RelationalJSONValue {
        .array(keys.map { key in
            var object = DynamoDBWireObject()
            object.set("AttributeName", key.attributeName)
            object.set("KeyType", key.keyType.rawValue)
            return object.json
        })
    }

    /// A projection as requests write it.
    static func projection(_ projection: DynamoDBProjection) -> RelationalJSONValue {
        var object = DynamoDBWireObject()
        object.set("ProjectionType", projection.projectionType.rawValue)
        if projection.projectionType == .include {
            object.set("NonKeyAttributes", RelationalJSONValue.array(projection.nonKeyAttributes.map { .string($0) }))
        }
        return object.json
    }

    /// Provisioned read and write capacity as requests write it.
    static func throughput(read: Int, write: Int) -> RelationalJSONValue {
        var object = DynamoDBWireObject()
        object.set("ReadCapacityUnits", read)
        object.set("WriteCapacityUnits", write)
        return object.json
    }

    /// Attribute definitions as requests write them.
    static func attributeDefinitions(_ definitions: [DynamoDBAttributeDefinition]) -> RelationalJSONValue {
        .array(definitions.map { definition in
            var object = DynamoDBWireObject()
            object.set("AttributeName", definition.attributeName)
            object.set("AttributeType", definition.attributeType.rawValue)
            return object.json
        })
    }
}
