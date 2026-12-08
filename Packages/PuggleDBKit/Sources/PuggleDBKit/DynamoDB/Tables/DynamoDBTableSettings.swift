import Foundation

/// A table's settings as DescribeTable describes them, beyond what `DynamoDBTableDescription` reads for every area: its
/// billing mode and when it last switched to on-demand, its on-demand maximum and warm throughput, its stream, its
/// encryption, its class and when that last changed, each global index's own settings, its replicas, and why it was
/// archived or what it was restored from. Read from the description's `raw` JSON.
public struct DynamoDBTableSettings: Hashable, Sendable {
    /// `SSEDescription`: a KMS key encrypts the table (an AWS managed or a customer managed one; they look alike here).
    public struct Encryption: Hashable, Sendable {
        /// "ENABLED", "UPDATING" (switching keys)…
        public var status: String?
        /// "KMS".
        public var sseType: String?
        /// The key's ARN (never an alias).
        public var kmsKeyARN: String?
        /// Since when DynamoDB can't use the key; the table is archived 7 days after.
        public var inaccessibleSince: Date?
    }

    /// A global secondary index's own settings.
    public struct Index: Hashable, Sendable {
        public var name: String
        public var status: String
        public var isBackfilling: Bool
        public var provisionedThroughput: DynamoDBProvisionedThroughput?
        public var onDemandMaximum: DynamoDBOnDemandMaximum?
        public var warmThroughput: DynamoDBWarmThroughputUnits?
        /// "ACTIVE" or "UPDATING" while warm throughput is raised.
        public var warmThroughputStatus: String?
    }

    /// A global table's replica in another region.
    public struct Replica: Hashable, Sendable {
        public var region: String
        public var status: String
        public var percentProgress: String?
    }

    /// "PAY_PER_REQUEST" or "PROVISIONED"; nil when DynamoDB doesn't say (a table that was always provisioned, and every
    /// DynamoDB local table).
    public var billingModeText: String?
    /// When the table last switched to on-demand.
    public var lastSwitchToOnDemand: Date?
    public var provisionedThroughput: DynamoDBProvisionedThroughput?
    public var onDemandMaximum: DynamoDBOnDemandMaximum?
    public var warmThroughput: DynamoDBWarmThroughputUnits?
    public var warmThroughputStatus: String?
    /// The stream's view type while the stream is on.
    public var streamViewType: DynamoDBStreamViewType?
    public var latestStreamARN: String?
    /// Nil for the AWS owned key.
    public var encryption: Encryption?
    /// Nil when DynamoDB doesn't say (the Standard class).
    public var tableClass: DynamoDBTableClass?
    public var tableClassChanged: Date?
    public var deletionProtection: Bool
    public var indexes: [Index]
    public var replicas: [Replica]
    /// "2019.11.21" on a global table.
    public var globalTableVersion: String?
    public var archivalReason: String?
    public var archivalBackupARN: String?
    public var restoredFrom: String?
    public var restoreInProgress: Bool

    public init(_ table: DynamoDBTableDescription) {
        let json = (try? DynamoDBWire.object(table.raw, operation: DynamoDBDescribeTableRequest.operation)) ?? .object([])
        self.init(json: json, table: table)
    }

    init(json: RelationalJSONValue, table: DynamoDBTableDescription) {
        let billing = json.wireMember("BillingModeSummary")
        billingModeText = billing?.wireMember("BillingMode")?.wireString
        lastSwitchToOnDemand = billing?.wireMember("LastUpdateToPayPerRequestDateTime")?.wireDate
        provisionedThroughput = table.provisionedThroughput
        onDemandMaximum = DynamoDBOnDemandMaximum(json.wireMember("OnDemandThroughput"))
        let warm = json.wireMember("WarmThroughput")
        warmThroughput = warm.map { DynamoDBWarmThroughputUnits(read: $0.wireMember("ReadUnitsPerSecond")?.wireInt, write: $0.wireMember("WriteUnitsPerSecond")?.wireInt) }
        warmThroughputStatus = warm?.wireMember("Status")?.wireString
        let stream = json.wireMember("StreamSpecification")
        streamViewType = stream?.wireMember("StreamEnabled")?.wireBool == true
            ? stream?.wireMember("StreamViewType")?.wireString.flatMap(DynamoDBStreamViewType.init(rawValue:)) : nil
        latestStreamARN = table.latestStreamARN
        if let sse = json.wireMember("SSEDescription") {
            let status = sse.wireMember("Status")?.wireString
            // DISABLED is what a table back on the AWS owned key may say.
            encryption = status == "DISABLED" ? nil
                : Encryption(status: status, sseType: sse.wireMember("SSEType")?.wireString, kmsKeyARN: sse.wireMember("KMSMasterKeyArn")?.wireString,
                             inaccessibleSince: sse.wireMember("InaccessibleEncryptionDateTime")?.wireDate)
        }
        let tableClassSummary = json.wireMember("TableClassSummary")
        tableClass = tableClassSummary?.wireMember("TableClass")?.wireString.flatMap(DynamoDBTableClass.init(rawValue:))
        tableClassChanged = tableClassSummary?.wireMember("LastUpdateDateTime")?.wireDate
        deletionProtection = table.deletionProtectionEnabled
        indexes = (json.wireMember("GlobalSecondaryIndexes")?.wireArray ?? []).map { index in
            let warm = index.wireMember("WarmThroughput")
            return Index(name: index.wireMember("IndexName")?.wireString ?? "", status: index.wireMember("IndexStatus")?.wireString ?? "",
                         isBackfilling: index.wireMember("Backfilling")?.wireBool ?? false,
                         provisionedThroughput: DynamoDBProvisionedThroughput(index.wireMember("ProvisionedThroughput")),
                         onDemandMaximum: DynamoDBOnDemandMaximum(index.wireMember("OnDemandThroughput")),
                         warmThroughput: warm.map { DynamoDBWarmThroughputUnits(read: $0.wireMember("ReadUnitsPerSecond")?.wireInt,
                                                                                write: $0.wireMember("WriteUnitsPerSecond")?.wireInt) },
                         warmThroughputStatus: warm?.wireMember("Status")?.wireString)
        }
        replicas = (json.wireMember("Replicas")?.wireArray ?? []).map { replica in
            Replica(region: replica.wireMember("RegionName")?.wireString ?? "", status: replica.wireMember("ReplicaStatus")?.wireString ?? "",
                    percentProgress: replica.wireMember("ReplicaStatusPercentProgress")?.wireString)
        }
        globalTableVersion = json.wireMember("GlobalTableVersion")?.wireString
        let archival = json.wireMember("ArchivalSummary")
        archivalReason = archival?.wireMember("ArchivalReason")?.wireString
        archivalBackupARN = archival?.wireMember("ArchivalBackupArn")?.wireString
        let restore = json.wireMember("RestoreSummary")
        restoredFrom = restore?.wireMember("SourceBackupArn")?.wireString ?? restore?.wireMember("SourceTableArn")?.wireString
        restoreInProgress = restore?.wireMember("RestoreInProgress")?.wireBool ?? false
    }

    /// The billing mode: as DynamoDB says; when it doesn't (a table that was always provisioned, and DynamoDB local),
    /// on-demand for a table with no capacity units (on-demand tables report 0, provisioned ones at least 1), else
    /// provisioned.
    public var billingMode: DynamoDBBillingMode {
        if let text = billingModeText, let mode = DynamoDBBillingMode(rawValue: text) { return mode }
        guard let throughput = provisionedThroughput else { return .onDemand }
        return throughput.readCapacityUnits == 0 && throughput.writeCapacityUnits == 0 ? .onDemand : .provisioned
    }

    /// A global index's settings by name.
    public func index(_ name: String) -> Index? { indexes.first { $0.name == name } }
}
