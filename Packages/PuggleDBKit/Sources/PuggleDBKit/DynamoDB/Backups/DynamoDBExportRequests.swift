import Foundation

// MARK: Exports to Amazon S3

/// What an export to Amazon S3 writes: the whole table as it was at a time, or the changes made in a window.
public enum DynamoDBExportType: String, Hashable, Sendable, Codable, CaseIterable {
    case full = "FULL_EXPORT"
    case incremental = "INCREMENTAL_EXPORT"

    public var displayName: String {
        switch self {
        case .full: "Full"
        case .incremental: "Incremental"
        }
    }
}

/// The format of an export's data files (and of an import's).
public enum DynamoDBS3DataFormat: String, Hashable, Sendable, Codable, CaseIterable {
    case dynamoDBJSON = "DYNAMODB_JSON"
    case ion = "ION"
    /// Imports only.
    case csv = "CSV"

    public var displayName: String {
        switch self {
        case .dynamoDBJSON: "DynamoDB JSON"
        case .ion: "Amazon Ion"
        case .csv: "CSV"
        }
    }
}

/// What an export to Amazon S3 is asked to do: ExportTableToPointInTime's parameters. The table needs point-in-time
/// recovery on.
public struct DynamoDBExportSettings: Hashable, Sendable {
    /// How the data files are encrypted in the bucket.
    public enum Encryption: Hashable, Sendable {
        /// Amazon S3's own keys (SSE-S3).
        case s3Managed
        /// A key in AWS KMS (SSE-KMS): its ID, ARN or alias; empty for the AWS managed key for Amazon S3.
        case kms(String)
    }

    /// Where the export goes: the bucket, and a prefix to write under (may be empty).
    public var destination: DynamoDBS3Location
    /// The account that owns the bucket, when it isn't the connection's.
    public var bucketOwner: String?
    public var encryption: Encryption?
    public var format: DynamoDBS3DataFormat
    public var type: DynamoDBExportType
    /// A full export's time; nil for now.
    public var exportTime: Date?
    /// An incremental export's window: at least 15 minutes and at most 24 hours, inside the recovery window.
    public var incrementalFrom: Date?
    public var incrementalTo: Date?
    /// An incremental export's view: "NEW_AND_OLD_IMAGES" or "NEW_IMAGE".
    public var incrementalView: String

    public init(destination: DynamoDBS3Location, bucketOwner: String? = nil, encryption: Encryption? = nil, format: DynamoDBS3DataFormat = .dynamoDBJSON,
                type: DynamoDBExportType = .full, exportTime: Date? = nil, incrementalFrom: Date? = nil, incrementalTo: Date? = nil,
                incrementalView: String = "NEW_AND_OLD_IMAGES") {
        self.destination = destination
        self.bucketOwner = bucketOwner
        self.encryption = encryption
        self.format = format
        self.type = type
        self.exportTime = exportTime
        self.incrementalFrom = incrementalFrom
        self.incrementalTo = incrementalTo
        self.incrementalView = incrementalView
    }

    /// The shortest and longest window an incremental export may cover.
    public static let incrementalWindow: ClosedRange<TimeInterval> = 15 * 60...24 * 60 * 60

    /// What's wrong with the settings before they're sent, in a sentence, or nil.
    public var problem: String? {
        if let problem = DynamoDBS3Location.problem(withBucket: destination.bucket) { return problem }
        if format == .csv { return "An export writes DynamoDB JSON or Amazon Ion." }
        if let owner = bucketOwner, !owner.isEmpty, owner.count != 12 || !owner.allSatisfy(\.isASCIIDigitCharacter) {
            return "The bucket owner is an AWS account ID of 12 digits."
        }
        guard type == .incremental else { return nil }
        guard let from = incrementalFrom, let to = incrementalTo else { return "Choose the times the incremental export starts and ends." }
        guard to > from else { return "The incremental export has to end after it starts." }
        guard Self.incrementalWindow.contains(to.timeIntervalSince(from)) else {
            return "An incremental export covers at least 15 minutes and at most 24 hours."
        }
        return nil
    }
}

extension Character {
    /// Whether it's 0 to 9.
    fileprivate var isASCIIDigitCharacter: Bool { isASCII && isNumber }
}

/// An export to Amazon S3 as DescribeExport and ExportTableToPointInTime describe it.
public struct DynamoDBExportDescription: Hashable, Sendable, Identifiable {
    public var exportARN: String
    /// "IN_PROGRESS", "COMPLETED" or "FAILED".
    public var exportStatus: String
    public var tableARN: String?
    public var tableID: String?
    public var startTime: Date?
    public var endTime: Date?
    /// The time the table was exported as of.
    public var exportTime: Date?
    public var s3Bucket: String?
    public var s3BucketOwner: String?
    public var s3Prefix: String?
    public var s3SseAlgorithm: String?
    public var s3SseKmsKeyID: String?
    /// The summary manifest's key in the bucket, once it's done: `<prefix>/AWSDynamoDB/<id>/manifest-summary.json`.
    public var exportManifest: String?
    public var exportFormat: String?
    /// "FULL_EXPORT" or "INCREMENTAL_EXPORT".
    public var exportType: String?
    public var incrementalFrom: Date?
    public var incrementalTo: Date?
    public var incrementalView: String?
    public var itemCount: Int?
    public var billedSizeBytes: Int?
    public var failureCode: String?
    public var failureMessage: String?
    public var clientToken: String?

    public init(exportARN: String, exportStatus: String = "IN_PROGRESS", tableARN: String? = nil, tableID: String? = nil, startTime: Date? = nil,
                endTime: Date? = nil, exportTime: Date? = nil, s3Bucket: String? = nil, s3BucketOwner: String? = nil, s3Prefix: String? = nil,
                s3SseAlgorithm: String? = nil, s3SseKmsKeyID: String? = nil, exportManifest: String? = nil, exportFormat: String? = nil,
                exportType: String? = nil, incrementalFrom: Date? = nil, incrementalTo: Date? = nil, incrementalView: String? = nil,
                itemCount: Int? = nil, billedSizeBytes: Int? = nil, failureCode: String? = nil, failureMessage: String? = nil, clientToken: String? = nil) {
        self.exportARN = exportARN
        self.exportStatus = exportStatus
        self.tableARN = tableARN
        self.tableID = tableID
        self.startTime = startTime
        self.endTime = endTime
        self.exportTime = exportTime
        self.s3Bucket = s3Bucket
        self.s3BucketOwner = s3BucketOwner
        self.s3Prefix = s3Prefix
        self.s3SseAlgorithm = s3SseAlgorithm
        self.s3SseKmsKeyID = s3SseKmsKeyID
        self.exportManifest = exportManifest
        self.exportFormat = exportFormat
        self.exportType = exportType
        self.incrementalFrom = incrementalFrom
        self.incrementalTo = incrementalTo
        self.incrementalView = incrementalView
        self.itemCount = itemCount
        self.billedSizeBytes = billedSizeBytes
        self.failureCode = failureCode
        self.failureMessage = failureMessage
        self.clientToken = clientToken
    }

    init(_ json: RelationalJSONValue) {
        let incremental = json.wireMember("IncrementalExportSpecification")
        self.init(exportARN: json.wireMember("ExportArn")?.wireString ?? "", exportStatus: json.wireMember("ExportStatus")?.wireString ?? "",
                  tableARN: json.wireMember("TableArn")?.wireString, tableID: json.wireMember("TableId")?.wireString,
                  startTime: json.wireMember("StartTime")?.wireDate, endTime: json.wireMember("EndTime")?.wireDate,
                  exportTime: json.wireMember("ExportTime")?.wireDate, s3Bucket: json.wireMember("S3Bucket")?.wireString,
                  s3BucketOwner: json.wireMember("S3BucketOwner")?.wireString, s3Prefix: json.wireMember("S3Prefix")?.wireString,
                  s3SseAlgorithm: json.wireMember("S3SseAlgorithm")?.wireString, s3SseKmsKeyID: json.wireMember("S3SseKmsKeyId")?.wireString,
                  exportManifest: json.wireMember("ExportManifest")?.wireString, exportFormat: json.wireMember("ExportFormat")?.wireString,
                  exportType: json.wireMember("ExportType")?.wireString, incrementalFrom: incremental?.wireMember("ExportFromTime")?.wireDate,
                  incrementalTo: incremental?.wireMember("ExportToTime")?.wireDate,
                  incrementalView: incremental?.wireMember("ExportViewType")?.wireString, itemCount: json.wireMember("ItemCount")?.wireInt,
                  billedSizeBytes: json.wireMember("BilledSizeBytes")?.wireInt, failureCode: json.wireMember("FailureCode")?.wireString,
                  failureMessage: json.wireMember("FailureMessage")?.wireString, clientToken: json.wireMember("ClientToken")?.wireString)
    }

    public var id: String { exportARN }

    /// Whether it's still running.
    public var isInProgress: Bool { exportStatus == "IN_PROGRESS" }

    /// The table's name, from its ARN.
    public var tableName: String? { tableARN.flatMap(DynamoDBExportDescription.tableName(inARN:)) }

    /// The export's ID, the last part of its ARN: "01693685827463-2d8752fd".
    public var exportID: String { exportARN.split(separator: "/").last.map(String.init) ?? exportARN }

    /// Where the summary manifest is, once the export is done; else where the export writes.
    public var manifestLocation: DynamoDBS3Location? {
        guard let bucket = s3Bucket else { return nil }
        if let exportManifest { return DynamoDBS3Location(bucket: bucket, key: exportManifest) }
        return DynamoDBS3Location(bucket: bucket, key: s3Prefix ?? "").appending("AWSDynamoDB/\(exportID)/manifest-summary.json")
    }

    /// "orders" from "arn:aws:dynamodb:us-east-1:123456789012:table/orders" (or one of its exports' or streams' ARNs).
    static func tableName(inARN arn: String) -> String? {
        guard let range = arn.range(of: ":table/") else { return nil }
        let name = arn[range.upperBound...].prefix { $0 != "/" }
        return name.isEmpty ? nil : String(name)
    }
}

/// ExportTableToPointInTime: writes a table (or the changes in a window) to Amazon S3, from its point-in-time
/// recovery and without using its capacity. The export is IN_PROGRESS for minutes or hours, then COMPLETED or FAILED.
/// The client token makes a repeated request (after a lost reply) the same export.
public struct DynamoDBExportTableRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "ExportTableToPointInTime"

    public var tableARN: String
    public var settings: DynamoDBExportSettings
    public var clientToken: String

    public init(tableARN: String, settings: DynamoDBExportSettings, clientToken: String = UUID().uuidString) {
        self.tableARN = tableARN
        self.settings = settings
        self.clientToken = clientToken
    }

    public var isWrite: Bool { true }

    public var isIdempotent: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableArn", tableARN)
        object.set("ClientToken", clientToken)
        object.set("S3Bucket", settings.destination.bucket)
        object.set("S3BucketOwner", settings.bucketOwner.flatMap { $0.isEmpty ? nil : $0 })
        object.set("S3Prefix", settings.destination.key.isEmpty ? nil : settings.destination.key)
        switch settings.encryption {
        case .s3Managed:
            object.set("S3SseAlgorithm", "AES256")
        case .kms(let key):
            object.set("S3SseAlgorithm", "KMS")
            object.set("S3SseKmsKeyId", key.isEmpty ? nil : key)
        case nil:
            break
        }
        object.set("ExportFormat", settings.format.rawValue)
        object.set("ExportType", settings.type.rawValue)
        if settings.type == .incremental {
            var window = DynamoDBWireObject()
            window.set("ExportFromTime", settings.incrementalFrom.map(DynamoDBBackupWire.time))
            window.set("ExportToTime", settings.incrementalTo.map(DynamoDBBackupWire.time))
            window.set("ExportViewType", settings.incrementalView)
            object.set("IncrementalExportSpecification", window.json)
        } else {
            object.set("ExportTime", settings.exportTime.map(DynamoDBBackupWire.time))
        }
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBExportDescription {
        try DynamoDBExportDescription.reply(data, operation: operation)
    }
}

extension DynamoDBExportDescription {
    static func reply(_ data: Data, operation: String) throws -> DynamoDBExportDescription {
        let json = try DynamoDBWire.object(data, operation: operation)
        guard let description = json.wireMember("ExportDescription") else {
            throw DynamoDBError.unreadableReply(service: .dynamoDB, operation: operation, region: nil, status: 200, detail: "it has no export.")
        }
        return DynamoDBExportDescription(description)
    }
}

/// DescribeExport: one export's status, place and counts.
public struct DynamoDBDescribeExportRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "DescribeExport"

    public var exportARN: String

    public init(exportARN: String) {
        self.exportARN = exportARN
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("ExportArn", exportARN)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBExportDescription {
        try DynamoDBExportDescription.reply(data, operation: operation)
    }
}

/// ListExports: a page of the region's exports (of one table, or all), up to 25 a page.
public struct DynamoDBListExportsRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "ListExports"

    public var tableARN: String?
    /// 1 to 25.
    public var maxResults: Int?
    public var nextToken: String?

    public init(tableARN: String? = nil, maxResults: Int? = 25, nextToken: String? = nil) {
        self.tableARN = tableARN
        self.maxResults = maxResults
        self.nextToken = nextToken
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableArn", tableARN)
        object.set("MaxResults", maxResults)
        object.set("NextToken", nextToken)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBExportPage {
        let json = try DynamoDBWire.object(data, operation: operation)
        let exports = (json.wireMember("ExportSummaries")?.wireArray ?? []).map { entry in
            DynamoDBExportDescription(exportARN: entry.wireMember("ExportArn")?.wireString ?? "",
                                      exportStatus: entry.wireMember("ExportStatus")?.wireString ?? "",
                                      exportType: entry.wireMember("ExportType")?.wireString)
        }
        return DynamoDBExportPage(exports: exports, nextToken: json.wireMember("NextToken")?.wireString)
    }
}

/// A page of ListExports: each export's ARN, status and type only (DescribeExport tells the rest).
public struct DynamoDBExportPage: Hashable, Sendable {
    public var exports: [DynamoDBExportDescription]
    public var nextToken: String?

    public init(exports: [DynamoDBExportDescription] = [], nextToken: String? = nil) {
        self.exports = exports
        self.nextToken = nextToken
    }
}

// MARK: Imports from Amazon S3

/// The table an import makes: its keys, billing and global secondary indexes (ImportTable can't make local ones).
public struct DynamoDBTableShape: Hashable, Sendable {
    public var keySchema: [DynamoDBKeyElement]
    /// The types of the key attributes of the table and its indexes.
    public var attributeDefinitions: [DynamoDBAttributeDefinition]
    public var globalSecondaryIndexes: [DynamoDBRestoreIndex]
    /// "PAY_PER_REQUEST" or "PROVISIONED".
    public var billingMode: String
    /// The table's capacity, when provisioned.
    public var provisionedThroughput: DynamoDBProvisionedThroughput?

    public init(keySchema: [DynamoDBKeyElement], attributeDefinitions: [DynamoDBAttributeDefinition], globalSecondaryIndexes: [DynamoDBRestoreIndex] = [],
                billingMode: String = "PAY_PER_REQUEST", provisionedThroughput: DynamoDBProvisionedThroughput? = nil) {
        self.keySchema = keySchema
        self.attributeDefinitions = attributeDefinitions
        self.globalSecondaryIndexes = globalSecondaryIndexes
        self.billingMode = billingMode
        self.provisionedThroughput = provisionedThroughput
    }

    /// A table's shape as DescribeTable describes it: its keys and global secondary indexes, its billing and capacity.
    /// Its local secondary indexes are left out.
    public init(_ table: DynamoDBTableDescription) {
        let provisioned = table.billingMode != "PAY_PER_REQUEST" && (table.provisionedThroughput?.readCapacityUnits ?? 0) > 0
        self.init(keySchema: table.keySchema, attributeDefinitions: table.attributeDefinitions,
                  globalSecondaryIndexes: table.globalSecondaryIndexes.map(DynamoDBRestoreIndex.init),
                  billingMode: provisioned ? "PROVISIONED" : "PAY_PER_REQUEST",
                  provisionedThroughput: provisioned ? table.provisionedThroughput : nil)
    }

    var isProvisioned: Bool { billingMode == "PROVISIONED" }

    /// Only the attribute definitions the keys of the table and the indexes kept use, as DynamoDB wants.
    var usedAttributeDefinitions: [DynamoDBAttributeDefinition] {
        let used = Set((keySchema + globalSecondaryIndexes.flatMap(\.keySchema)).map(\.attributeName))
        return attributeDefinitions.filter { used.contains($0.attributeName) }
    }

    /// ImportTable's TableCreationParameters.
    func write(into object: inout DynamoDBWireObject, tableName: String) {
        object.set("TableName", tableName)
        object.set("AttributeDefinitions", DynamoDBBackupWire.attributeDefinitions(usedAttributeDefinitions))
        object.set("KeySchema", DynamoDBBackupWire.keySchema(keySchema))
        object.set("BillingMode", billingMode)
        if isProvisioned {
            let throughput = provisionedThroughput ?? DynamoDBProvisionedThroughput(readCapacityUnits: 5, writeCapacityUnits: 5)
            object.set("ProvisionedThroughput", DynamoDBBackupWire.throughput(read: throughput.readCapacityUnits, write: throughput.writeCapacityUnits))
        }
        if !globalSecondaryIndexes.isEmpty {
            object.set("GlobalSecondaryIndexes", RelationalJSONValue.array(globalSecondaryIndexes.map { $0.json(global: true, provisioned: isProvisioned) }))
        }
    }
}

/// What an import from Amazon S3 reads and the table it makes: ImportTable's parameters.
public struct DynamoDBImportSettings: Hashable, Sendable {
    /// The objects to read: a bucket and a key prefix (every object under it is read).
    public var source: DynamoDBS3Location
    public var bucketOwner: String?
    public var format: DynamoDBS3DataFormat
    /// "NONE", "GZIP" or "ZSTD".
    public var compression: String
    /// CSV's delimiter: one of , \t : ; | and space.
    public var csvDelimiter: String?
    /// CSV's column names, for files without a header line.
    public var csvHeader: [String]?
    public var tableName: String
    public var shape: DynamoDBTableShape

    public init(source: DynamoDBS3Location, bucketOwner: String? = nil, format: DynamoDBS3DataFormat = .dynamoDBJSON, compression: String = "NONE",
                csvDelimiter: String? = nil, csvHeader: [String]? = nil, tableName: String, shape: DynamoDBTableShape) {
        self.source = source
        self.bucketOwner = bucketOwner
        self.format = format
        self.compression = compression
        self.csvDelimiter = csvDelimiter
        self.csvHeader = csvHeader
        self.tableName = tableName
        self.shape = shape
    }

    /// The compressions ImportTable reads.
    public static let compressions = ["NONE", "GZIP", "ZSTD"]
    /// The delimiters ImportTable's CSV takes.
    public static let csvDelimiters = [",", "\t", ":", ";", "|", " "]

    /// What's wrong with the settings before they're sent, in a sentence, or nil.
    public var problem: String? {
        if let problem = DynamoDBS3Location.problem(withBucket: source.bucket) { return problem }
        if tableName.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter a name for the new table." }
        if shape.keySchema.first(where: { $0.keyType == .hash }) == nil { return "Choose the new table’s partition key." }
        if let delimiter = csvDelimiter, format == .csv, !Self.csvDelimiters.contains(delimiter) {
            return "ImportTable’s CSV delimiter is a comma, a tab, a colon, a semicolon, a vertical bar or a space."
        }
        return nil
    }

    /// The import's source folder for one export's data files, which an import of an export reads:
    /// `<prefix>/AWSDynamoDB/<ExportId>/data/`.
    public static func source(of export: DynamoDBExportDescription) -> DynamoDBS3Location? {
        guard let bucket = export.s3Bucket else { return nil }
        return DynamoDBS3Location(bucket: bucket, key: export.s3Prefix ?? "").appending("AWSDynamoDB/\(export.exportID)/data/")
    }
}

/// An import from Amazon S3 as ImportTable and DescribeImport describe it.
public struct DynamoDBImportDescription: Hashable, Sendable, Identifiable {
    public var importARN: String
    /// "IN_PROGRESS", "COMPLETED", "CANCELLING", "CANCELLED" or "FAILED".
    public var importStatus: String
    public var tableARN: String?
    public var tableID: String?
    public var s3Bucket: String?
    public var s3KeyPrefix: String?
    public var inputFormat: String?
    public var inputCompressionType: String?
    public var startTime: Date?
    public var endTime: Date?
    public var processedItemCount: Int?
    public var importedItemCount: Int?
    public var processedSizeBytes: Int?
    /// Lines that couldn't be imported; Amazon CloudWatch Logs names them.
    public var errorCount: Int?
    public var cloudWatchLogGroupARN: String?
    public var failureCode: String?
    public var failureMessage: String?

    public init(importARN: String, importStatus: String = "IN_PROGRESS", tableARN: String? = nil, tableID: String? = nil, s3Bucket: String? = nil,
                s3KeyPrefix: String? = nil, inputFormat: String? = nil, inputCompressionType: String? = nil, startTime: Date? = nil, endTime: Date? = nil,
                processedItemCount: Int? = nil, importedItemCount: Int? = nil, processedSizeBytes: Int? = nil, errorCount: Int? = nil,
                cloudWatchLogGroupARN: String? = nil, failureCode: String? = nil, failureMessage: String? = nil) {
        self.importARN = importARN
        self.importStatus = importStatus
        self.tableARN = tableARN
        self.tableID = tableID
        self.s3Bucket = s3Bucket
        self.s3KeyPrefix = s3KeyPrefix
        self.inputFormat = inputFormat
        self.inputCompressionType = inputCompressionType
        self.startTime = startTime
        self.endTime = endTime
        self.processedItemCount = processedItemCount
        self.importedItemCount = importedItemCount
        self.processedSizeBytes = processedSizeBytes
        self.errorCount = errorCount
        self.cloudWatchLogGroupARN = cloudWatchLogGroupARN
        self.failureCode = failureCode
        self.failureMessage = failureMessage
    }

    init(_ json: RelationalJSONValue) {
        let source = json.wireMember("S3BucketSource")
        self.init(importARN: json.wireMember("ImportArn")?.wireString ?? "", importStatus: json.wireMember("ImportStatus")?.wireString ?? "",
                  tableARN: json.wireMember("TableArn")?.wireString, tableID: json.wireMember("TableId")?.wireString,
                  s3Bucket: source?.wireMember("S3Bucket")?.wireString, s3KeyPrefix: source?.wireMember("S3KeyPrefix")?.wireString,
                  inputFormat: json.wireMember("InputFormat")?.wireString, inputCompressionType: json.wireMember("InputCompressionType")?.wireString,
                  startTime: json.wireMember("StartTime")?.wireDate, endTime: json.wireMember("EndTime")?.wireDate,
                  processedItemCount: json.wireMember("ProcessedItemCount")?.wireInt, importedItemCount: json.wireMember("ImportedItemCount")?.wireInt,
                  processedSizeBytes: json.wireMember("ProcessedSizeBytes")?.wireInt, errorCount: json.wireMember("ErrorCount")?.wireInt,
                  cloudWatchLogGroupARN: json.wireMember("CloudWatchLogGroupArn")?.wireString, failureCode: json.wireMember("FailureCode")?.wireString,
                  failureMessage: json.wireMember("FailureMessage")?.wireString)
    }

    public var id: String { importARN }

    /// Whether it's still running.
    public var isInProgress: Bool { importStatus == "IN_PROGRESS" || importStatus == "CANCELLING" }

    /// The new table's name, from its ARN.
    public var tableName: String? { tableARN.flatMap(DynamoDBExportDescription.tableName(inARN:)) }

    static func reply(_ data: Data, operation: String) throws -> DynamoDBImportDescription {
        let json = try DynamoDBWire.object(data, operation: operation)
        guard let description = json.wireMember("ImportTableDescription") else {
            throw DynamoDBError.unreadableReply(service: .dynamoDB, operation: operation, region: nil, status: 200, detail: "it has no import.")
        }
        return DynamoDBImportDescription(description)
    }
}

/// ImportTable: a new table filled from objects in Amazon S3, without using capacity. The table is CREATING while
/// the import runs, then ACTIVE; lines that don't read are counted and logged in Amazon CloudWatch Logs, not imported.
public struct DynamoDBImportTableRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "ImportTable"

    public var settings: DynamoDBImportSettings
    public var clientToken: String

    public init(settings: DynamoDBImportSettings, clientToken: String = UUID().uuidString) {
        self.settings = settings
        self.clientToken = clientToken
    }

    public var isWrite: Bool { true }

    public var isIdempotent: Bool { true }

    public func body() throws -> Data {
        var source = DynamoDBWireObject()
        source.set("S3BucketOwner", settings.bucketOwner.flatMap { $0.isEmpty ? nil : $0 })
        source.set("S3Bucket", settings.source.bucket)
        source.set("S3KeyPrefix", settings.source.key.isEmpty ? nil : settings.source.key)
        var table = DynamoDBWireObject()
        settings.shape.write(into: &table, tableName: settings.tableName)
        var object = DynamoDBWireObject()
        object.set("ClientToken", clientToken)
        object.set("S3BucketSource", source.json)
        object.set("InputFormat", settings.format.rawValue)
        if settings.format == .csv, settings.csvDelimiter != nil || settings.csvHeader != nil {
            var csv = DynamoDBWireObject()
            csv.set("Delimiter", settings.csvDelimiter)
            if let header = settings.csvHeader, !header.isEmpty {
                csv.set("HeaderList", RelationalJSONValue.array(header.map { .string($0) }))
            }
            var options = DynamoDBWireObject()
            options.set("Csv", csv.json)
            object.set("InputFormatOptions", options.json)
        }
        object.set("InputCompressionType", settings.compression)
        object.set("TableCreationParameters", table.json)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBImportDescription {
        try DynamoDBImportDescription.reply(data, operation: operation)
    }
}

/// DescribeImport: one import's status and counts.
public struct DynamoDBDescribeImportRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "DescribeImport"

    public var importARN: String

    public init(importARN: String) {
        self.importARN = importARN
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("ImportArn", importARN)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBImportDescription {
        try DynamoDBImportDescription.reply(data, operation: operation)
    }
}

/// ListImports: a page of the region's imports in the last 90 days, up to 25 a page.
public struct DynamoDBListImportsRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "ListImports"

    public var tableARN: String?
    /// 1 to 25.
    public var pageSize: Int?
    public var nextToken: String?

    public init(tableARN: String? = nil, pageSize: Int? = 25, nextToken: String? = nil) {
        self.tableARN = tableARN
        self.pageSize = pageSize
        self.nextToken = nextToken
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableArn", tableARN)
        object.set("PageSize", pageSize)
        object.set("NextToken", nextToken)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBImportPage {
        let json = try DynamoDBWire.object(data, operation: operation)
        return DynamoDBImportPage(imports: (json.wireMember("ImportSummaryList")?.wireArray ?? []).map(DynamoDBImportDescription.init),
                                  nextToken: json.wireMember("NextToken")?.wireString)
    }
}

/// A page of ListImports.
public struct DynamoDBImportPage: Hashable, Sendable {
    public var imports: [DynamoDBImportDescription]
    public var nextToken: String?

    public init(imports: [DynamoDBImportDescription] = [], nextToken: String? = nil) {
        self.imports = imports
        self.nextToken = nextToken
    }
}
