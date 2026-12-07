import Foundation

/// A provisioned Amazon Redshift cluster as AWS describes it (`DescribeClusters`, and the reply to a pause, resume,
/// resize or reboot). Values AWS leaves out are nil or empty. Statuses are kept as AWS words them, since AWS adds new
/// ones and some ("available, prep-for-resize") hold commas.
public struct RedshiftAWSCluster: Hashable, Sendable, Identifiable {
    public var id: String { identifier }

    /// `ClusterIdentifier`: "examplecluster".
    public var identifier: String
    /// `ClusterStatus`: "available", "paused", "resizing", "available, prep-for-resize", "rebooting"…
    public var status: String
    /// `ClusterAvailabilityStatus`: whether it runs queries ("Available", "Unavailable", "Maintenance", "Modifying",
    /// "Failed"); nil when AWS doesn't say.
    public var availability: String?
    /// `NodeType`: "ra3.4xlarge".
    public var nodeType: String
    /// `NumberOfNodes`: how many compute nodes it has.
    public var numberOfNodes: Int
    /// The endpoint's host, where it takes connections; nil while it's being made.
    public var address: String?
    /// The endpoint's port: 5439 unless it was made with another.
    public var port: Int?
    /// The admin user (`MasterUsername`).
    public var adminUser: String?
    /// The database it was made with (`DBName`): "dev" unless it was named.
    public var databaseName: String?
    /// When it was made.
    public var createdAt: Date?
    /// `ClusterVersion` ("1.0") and `ClusterRevisionNumber` ("11978"): the engine it runs.
    public var version: String?
    public var revision: String?
    /// The maintenance track it follows: "current" or "trailing".
    public var maintenanceTrack: String?
    /// The weekly maintenance window in UTC (`PreferredMaintenanceWindow`): "sun:23:15-mon:03:15".
    public var maintenanceWindow: String?
    /// When maintenance may begin next.
    public var nextMaintenance: Date?
    /// Periods AWS was asked to hold off maintenance in.
    public var deferredMaintenance: [DeferredMaintenance]
    /// How many days automated snapshots are kept; 0 when they're off, which also means it can't be paused.
    public var automatedSnapshotRetentionDays: Int?
    /// How many days new manual snapshots are kept by default; -1 for as long as they're there.
    public var manualSnapshotRetentionDays: Int?
    /// What changes at the next reboot or maintenance window (a resize's new node type and count, a new version).
    public var pending: PendingChanges
    /// Operations waiting to start (`PendingActions`), as AWS words them.
    public var pendingActions: [String]
    /// The resize under way (`ResizeInfo`), when there is one.
    public var resize: ResizeInfo?
    /// Data being copied to a resized cluster (`DataTransferProgress`), when there is some.
    public var dataTransfer: DataTransfer?
    /// The custom domain name its connections may use.
    public var customDomainName: String?
    /// The Availability Zone and the VPC it's in.
    public var availabilityZone: String?
    public var vpcID: String?
    public var isPubliclyAccessible: Bool
    public var isEncrypted: Bool
    public var hasEnhancedVPCRouting: Bool
    /// Whether it runs in two Availability Zones (`MultiAZ`, which AWS sends as text); nil when AWS doesn't say.
    public var isMultiAZ: Bool?
    /// Its storage, in megabytes (`TotalStorageCapacityInMegaBytes`).
    public var storageCapacityMB: Int?
    /// The node counts an elastic resize can change it to, when AWS says (`ElasticResizeNumberOfNodeOptions`).
    public var elasticResizeNodeCounts: [Int]
    /// Its nodes: the leader (or the one shared node) and the compute nodes.
    public var nodes: [Node]
    /// The IAM roles it may take on (for COPY, UNLOAD and the like), and the one it uses by default.
    public var iamRoleARNs: [String]
    public var defaultIAMRoleARN: String?
    /// The secret in AWS Secrets Manager that keeps the admin password, when Redshift manages it.
    public var adminPasswordSecretARN: String?
    /// Its namespace's ARN (`ClusterNamespaceArn`), which data sharing names.
    public var namespaceARN: String?
    /// Whether it keeps its keys in a hardware security module, which keeps it from being paused.
    public var usesHSM: Bool
    public var tags: [RedshiftAWSTag]

    /// A period AWS holds maintenance off in.
    public struct DeferredMaintenance: Hashable, Sendable {
        public var identifier: String
        public var start: Date?
        public var end: Date?

        public init(identifier: String, start: Date? = nil, end: Date? = nil) {
            self.identifier = identifier
            self.start = start
            self.end = end
        }
    }

    /// What changes when pending modifications are applied (`PendingModifiedValues`); all nil when nothing is pending.
    public struct PendingChanges: Hashable, Sendable {
        public var nodeType: String?
        public var numberOfNodes: Int?
        /// "single-node" or "multi-node".
        public var clusterType: String?
        public var version: String?
        public var maintenanceTrack: String?
        /// A new identifier for a rename that's pending.
        public var identifier: String?

        public init(nodeType: String? = nil, numberOfNodes: Int? = nil, clusterType: String? = nil, version: String? = nil,
                    maintenanceTrack: String? = nil, identifier: String? = nil) {
            self.nodeType = nodeType
            self.numberOfNodes = numberOfNodes
            self.clusterType = clusterType
            self.version = version
            self.maintenanceTrack = maintenanceTrack
            self.identifier = identifier
        }

        /// Whether anything is pending.
        public var isEmpty: Bool {
            nodeType == nil && numberOfNodes == nil && clusterType == nil && version == nil && maintenanceTrack == nil && identifier == nil
        }
    }

    /// A resize under way.
    public struct ResizeInfo: Hashable, Sendable {
        /// "ClassicResize" or "ElasticResize".
        public var type: String
        /// Whether AWS lets it be cancelled (`CancelResize`).
        public var allowsCancel: Bool

        public init(type: String, allowsCancel: Bool) {
            self.type = type
            self.allowsCancel = allowsCancel
        }
    }

    /// Data being copied to a resized cluster.
    public struct DataTransfer: Hashable, Sendable {
        /// "transferringdata" while it's being copied.
        public var status: String?
        public var totalMB: Int?
        public var transferredMB: Int?
        public var megabytesPerSecond: Double?
        public var elapsedSeconds: Int?
        public var estimatedSecondsLeft: Int?

        public init(status: String? = nil, totalMB: Int? = nil, transferredMB: Int? = nil, megabytesPerSecond: Double? = nil, elapsedSeconds: Int? = nil,
                    estimatedSecondsLeft: Int? = nil) {
            self.status = status
            self.totalMB = totalMB
            self.transferredMB = transferredMB
            self.megabytesPerSecond = megabytesPerSecond
            self.elapsedSeconds = elapsedSeconds
            self.estimatedSecondsLeft = estimatedSecondsLeft
        }
    }

    /// One node.
    public struct Node: Hashable, Sendable {
        /// "LEADER", "COMPUTE-0"…, or "SHARED" for a cluster of one node.
        public var role: String
        public var privateIPAddress: String?
        public var publicIPAddress: String?

        public init(role: String, privateIPAddress: String? = nil, publicIPAddress: String? = nil) {
            self.role = role
            self.privateIPAddress = privateIPAddress
            self.publicIPAddress = publicIPAddress
        }
    }

    /// A cluster with what's given and nothing else known, for values made without AWS.
    public init(identifier: String, status: String = "available", nodeType: String = "", numberOfNodes: Int = 1, address: String? = nil,
                port: Int? = nil) {
        self.identifier = identifier
        self.status = status
        self.nodeType = nodeType
        self.numberOfNodes = numberOfNodes
        self.address = address
        self.port = port
        deferredMaintenance = []
        pending = PendingChanges()
        pendingActions = []
        isPubliclyAccessible = false
        isEncrypted = false
        hasEnhancedVPCRouting = false
        elasticResizeNodeCounts = []
        nodes = []
        iamRoleARNs = []
        usesHSM = false
        tags = []
    }

    /// The cluster in a `<Cluster>` element; nil when it has no identifier.
    init?(_ xml: AWSXMLElement) {
        guard let identifier = xml.string("ClusterIdentifier") else { return nil }
        self.identifier = identifier
        status = xml.string("ClusterStatus") ?? ""
        availability = xml.string("ClusterAvailabilityStatus")
        nodeType = xml.string("NodeType") ?? ""
        numberOfNodes = xml.int("NumberOfNodes") ?? 0
        address = xml.child("Endpoint")?.string("Address")
        port = xml.child("Endpoint")?.int("Port")
        adminUser = xml.string("MasterUsername")
        databaseName = xml.string("DBName")
        createdAt = xml.date("ClusterCreateTime")
        version = xml.string("ClusterVersion")
        revision = xml.string("ClusterRevisionNumber")
        maintenanceTrack = xml.string("MaintenanceTrackName")
        maintenanceWindow = xml.string("PreferredMaintenanceWindow")
        nextMaintenance = xml.date("NextMaintenanceWindowStartTime")
        deferredMaintenance = xml.items("DeferredMaintenanceWindows").map { window in
            DeferredMaintenance(identifier: window.string("DeferMaintenanceIdentifier") ?? "", start: window.date("DeferMaintenanceStartTime"),
                                end: window.date("DeferMaintenanceEndTime"))
        }
        automatedSnapshotRetentionDays = xml.int("AutomatedSnapshotRetentionPeriod")
        manualSnapshotRetentionDays = xml.int("ManualSnapshotRetentionPeriod")
        let pendingValues = xml.child("PendingModifiedValues")
        pending = PendingChanges(nodeType: pendingValues?.string("NodeType"), numberOfNodes: pendingValues?.int("NumberOfNodes"),
                                 clusterType: pendingValues?.string("ClusterType"), version: pendingValues?.string("ClusterVersion"),
                                 maintenanceTrack: pendingValues?.string("MaintenanceTrackName"), identifier: pendingValues?.string("ClusterIdentifier"))
        pendingActions = xml.strings("PendingActions")
        resize = xml.child("ResizeInfo").map { ResizeInfo(type: $0.string("ResizeType") ?? "", allowsCancel: $0.bool("AllowCancelResize") ?? false) }
        dataTransfer = xml.child("DataTransferProgress").map { progress in
            DataTransfer(status: progress.string("Status"), totalMB: progress.int("TotalDataInMegaBytes"),
                         transferredMB: progress.int("DataTransferredInMegaBytes"), megabytesPerSecond: progress.double("CurrentRateInMegaBytesPerSecond"),
                         elapsedSeconds: progress.int("ElapsedTimeInSeconds"), estimatedSecondsLeft: progress.int("EstimatedTimeToCompletionInSeconds"))
        }
        customDomainName = xml.string("CustomDomainName")
        availabilityZone = xml.string("AvailabilityZone")
        vpcID = xml.string("VpcId")
        isPubliclyAccessible = xml.bool("PubliclyAccessible") ?? false
        isEncrypted = xml.bool("Encrypted") ?? false
        hasEnhancedVPCRouting = xml.bool("EnhancedVpcRouting") ?? false
        isMultiAZ = xml.string("MultiAZ").map { ["true", "enabled", "yes"].contains($0.lowercased()) }
        storageCapacityMB = xml.int("TotalStorageCapacityInMegaBytes")
        elasticResizeNodeCounts = (xml.string("ElasticResizeNumberOfNodeOptions") ?? "").split { !$0.isNumber }.compactMap { Int($0) }
        nodes = xml.items("ClusterNodes").map { node in
            Node(role: node.string("NodeRole") ?? "", privateIPAddress: node.string("PrivateIPAddress"), publicIPAddress: node.string("PublicIPAddress"))
        }
        iamRoleARNs = xml.items("IamRoles").compactMap { $0.string("IamRoleArn") }
        defaultIAMRoleARN = xml.string("DefaultIamRoleArn")
        adminPasswordSecretARN = xml.string("MasterPasswordSecretArn")
        namespaceARN = xml.string("ClusterNamespaceArn")
        usesHSM = xml.child("HsmStatus")?.string("HsmConfigurationIdentifier") != nil
        tags = RedshiftAWSTag.tags(in: xml)
    }

    // MARK: State

    /// The status in lower case, without the spaces around it.
    private var state: String { status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    /// AWS says it's paused: it takes no connections and runs nothing until it's resumed, and only its storage is billed.
    public var isPaused: Bool { state == "paused" }

    /// AWS says it's being resized, or getting ready for a resize or cleaning up after one.
    public var isResizing: Bool {
        ["resizing", "cancelling-resize", "available, prep-for-resize", "available, resize-cleanup"].contains(state)
    }

    /// Whether AWS would pause it now: it's available, keeps automated snapshots, and keeps no keys in an HSM.
    public var canPause: Bool { state == "available" && !usesHSM && automatedSnapshotRetentionDays != 0 }

    /// Whether AWS would resume it now: it's paused.
    public var canResume: Bool { isPaused }

    /// Whether AWS would resize, reboot or snapshot it now: AWS takes those only from an available cluster.
    public var isAvailable: Bool { state == "available" }

    /// A sentence when its state keeps every connection out (paused, pausing, being made or deleted); nil otherwise.
    public var connectionBlocker: String? {
        switch state {
        case "paused": "\(phrase) is paused, so it takes no connections. Resume it, then connect again."
        case "pausing": "\(phrase) is pausing, so it takes no connections. Once it’s paused, resume it to connect again."
        case "creating": "\(phrase) is still being made. Connect once it’s available."
        case "deleting", "final-snapshot": "\(phrase) is being deleted."
        default: nil
        }
    }

    /// A sentence saying why connections may fail now, as AWS describes its state; nil when it's available.
    public var unavailableSentence: String? {
        if let connectionBlocker { return connectionBlocker }
        switch state {
        case "resuming":
            return "\(phrase) is resuming. It takes connections again in a few minutes."
        case "rebooting":
            return "\(phrase) is rebooting. Connect again in a minute or two."
        case "resizing", "cancelling-resize", "available, prep-for-resize", "available, resize-cleanup":
            return "\(phrase) is being resized (AWS says “\(status)”), so connections may be refused or dropped until the resize is done."
        case "modifying", "renaming", "rotating-keys", "updating-hsm":
            return "\(phrase) is being changed (AWS says “\(status)”), so connections may be refused for a few minutes."
        case "hardware-failure":
            return "\(phrase) has a hardware failure, AWS says. AWS replaces failed nodes itself; connect again later."
        case "storage-full":
            return "\(phrase) is out of storage, AWS says. Resize it to add nodes, or delete data."
        case let other where other.hasPrefix("incompatible-"):
            return "\(phrase) has a problem AWS calls “\(status)”, so it may take no connections until that’s fixed."
        default:
            break
        }
        switch availability?.lowercased() {
        case "unavailable": return "\(phrase) isn’t taking connections now (AWS says “Unavailable”, and its status is “\(status)”)."
        case "maintenance": return "\(phrase) is being maintained, so it takes connections only now and then until that’s done."
        case "modifying": return "\(phrase) is being changed, so it takes connections only now and then until that’s done."
        case "failed": return "\(phrase) has failed, AWS says, and takes no connections."
        default: return nil
        }
    }

    /// "The Amazon Redshift cluster “examplecluster”".
    private var phrase: String { "The Amazon Redshift cluster “\(identifier)”" }
}

/// A tag on a cluster, snapshot or workgroup: a key and its value.
public struct RedshiftAWSTag: Hashable, Sendable {
    public var key: String
    public var value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }

    /// The tags in an element's `<Tags>`.
    static func tags(in xml: AWSXMLElement) -> [RedshiftAWSTag] {
        xml.items("Tags").compactMap { tag in tag.string("Key").map { RedshiftAWSTag(key: $0, value: tag.string("Value") ?? "") } }
    }
}

/// A provisioned cluster's snapshot (`DescribeClusterSnapshots`, `CreateClusterSnapshot`). Sizes and times AWS doesn't
/// know yet (it sends -1 while a snapshot is being made) are nil.
public struct RedshiftAWSClusterSnapshot: Hashable, Sendable, Identifiable {
    public var id: String { identifier }

    /// `SnapshotIdentifier`: "examplecluster-2026-12-07", or "rs:examplecluster-2026-12-07-04-31-08" for an automated one.
    public var identifier: String
    public var clusterIdentifier: String
    /// When AWS began it.
    public var createdAt: Date?
    /// "creating", "available", "final snapshot" or "failed".
    public var status: String
    /// "manual" or "automated".
    public var type: String
    public var nodeType: String?
    public var numberOfNodes: Int?
    public var databaseName: String?
    /// The whole backup's size, the part only this snapshot holds, and how much has been copied, in megabytes.
    public var totalSizeMB: Double?
    public var incrementalSizeMB: Double?
    public var progressMB: Double?
    public var megabytesPerSecond: Double?
    public var elapsedSeconds: Int?
    public var estimatedSecondsLeft: Int?
    /// How many days a manual snapshot is kept; nil for as long as it's there (AWS's -1) and for automated ones.
    public var retentionDays: Int?
    /// How many days it has left before it's deleted.
    public var remainingDays: Int?
    public var ownerAccount: String?
    /// The region it was copied from, for a copy.
    public var sourceRegion: String?
    public var isEncrypted: Bool
    /// `EngineFullVersion`: "1.0.15503".
    public var engineVersion: String?
    public var arn: String?
    public var tags: [RedshiftAWSTag]

    /// Whether someone made it (`CreateClusterSnapshot`, a copy), rather than AWS on its schedule.
    public var isManual: Bool { type.lowercased() == "manual" }

    /// A snapshot with what's given and nothing else known, for values made without AWS.
    public init(identifier: String, clusterIdentifier: String, createdAt: Date? = nil, status: String = "available", type: String = "manual") {
        self.identifier = identifier
        self.clusterIdentifier = clusterIdentifier
        self.createdAt = createdAt
        self.status = status
        self.type = type
        isEncrypted = false
        tags = []
    }

    /// The snapshot in a `<Snapshot>` element; nil when it has no identifier.
    init?(_ xml: AWSXMLElement) {
        guard let identifier = xml.string("SnapshotIdentifier") else { return nil }
        self.identifier = identifier
        clusterIdentifier = xml.string("ClusterIdentifier") ?? ""
        createdAt = xml.date("SnapshotCreateTime")
        status = xml.string("Status") ?? ""
        type = xml.string("SnapshotType") ?? ""
        nodeType = xml.string("NodeType")
        numberOfNodes = xml.int("NumberOfNodes")
        databaseName = xml.string("DBName")
        totalSizeMB = Self.known(xml.double("TotalBackupSizeInMegaBytes"))
        incrementalSizeMB = Self.known(xml.double("ActualIncrementalBackupSizeInMegaBytes"))
        progressMB = Self.known(xml.double("BackupProgressInMegaBytes"))
        megabytesPerSecond = Self.known(xml.double("CurrentBackupRateInMegaBytesPerSecond"))
        elapsedSeconds = Self.known(xml.int("ElapsedTimeInSeconds"))
        estimatedSecondsLeft = Self.known(xml.int("EstimatedSecondsToCompletion"))
        retentionDays = Self.known(xml.int("ManualSnapshotRetentionPeriod"))
        remainingDays = Self.known(xml.int("ManualSnapshotRemainingDays"))
        ownerAccount = xml.string("OwnerAccount")
        sourceRegion = xml.string("SourceRegion")
        isEncrypted = xml.bool("Encrypted") ?? false
        engineVersion = xml.string("EngineFullVersion")
        arn = xml.string("SnapshotArn")
        tags = RedshiftAWSTag.tags(in: xml)
    }

    /// A number AWS knows: nil for AWS's -1, which means it doesn't yet (or, for a retention period, forever).
    static func known<Number: Comparable & ExpressibleByIntegerLiteral>(_ value: Number?) -> Number? {
        guard let value, value >= 0 else { return nil }
        return value
    }
}

/// How a cluster's resize is going (`DescribeResize`, `CancelResize`). AWS keeps the last one's, "SUCCEEDED", until
/// the next resize.
public struct RedshiftAWSResizeProgress: Hashable, Sendable {
    /// "IN_PROGRESS", "SUCCEEDED", "FAILED", "CANCELLING" or "NONE".
    public var status: String
    /// "ClassicResize" or "ElasticResize".
    public var type: String?
    public var targetNodeType: String?
    public var targetNumberOfNodes: Int?
    /// "single-node" or "multi-node".
    public var targetClusterType: String?
    /// How much data has been copied, of how much, in megabytes, and how fast.
    public var progressMB: Int?
    public var totalMB: Int?
    public var megabytesPerSecond: Double?
    /// How far along it is, from 0 to 100, when AWS says.
    public var percentDone: Double?
    public var elapsedSeconds: Int?
    public var estimatedSecondsLeft: Int?
    /// AWS's own words about it, when it has some.
    public var message: String?
    /// The tables copied, being copied, and still to copy, in a classic resize.
    public var tablesDone: [String]
    public var tablesInProgress: [String]
    public var tablesWaiting: [String]

    /// Whether it's still going.
    public var isInProgress: Bool { ["IN_PROGRESS", "CANCELLING"].contains(status.uppercased()) }

    /// Progress with what's given and nothing else known, for values made without AWS.
    public init(status: String, type: String? = nil, targetNodeType: String? = nil, targetNumberOfNodes: Int? = nil) {
        self.status = status
        self.type = type
        self.targetNodeType = targetNodeType
        self.targetNumberOfNodes = targetNumberOfNodes
        tablesDone = []
        tablesInProgress = []
        tablesWaiting = []
    }

    /// The progress in a `DescribeResizeResult` or `CancelResizeResult`.
    init(_ xml: AWSXMLElement) {
        status = xml.string("Status") ?? ""
        type = xml.string("ResizeType")
        targetNodeType = xml.string("TargetNodeType")
        targetNumberOfNodes = xml.int("TargetNumberOfNodes")
        targetClusterType = xml.string("TargetClusterType")
        progressMB = xml.int("ProgressInMegaBytes")
        totalMB = xml.int("TotalResizeDataInMegaBytes")
        megabytesPerSecond = xml.double("AvgResizeRateInMegaBytesPerSecond")
        percentDone = xml.double("DataTransferProgressPercent")
        elapsedSeconds = xml.int("ElapsedTimeInSeconds")
        estimatedSecondsLeft = xml.int("EstimatedTimeToCompletionInSeconds")
        message = xml.string("Message")
        tablesDone = xml.strings("ImportTablesCompleted")
        tablesInProgress = xml.strings("ImportTablesInProgress")
        tablesWaiting = xml.strings("ImportTablesNotStarted")
    }
}

/// A node type and count a cluster can be resized to (`DescribeNodeConfigurationOptions` for "resize-cluster").
public struct RedshiftAWSNodeOption: Hashable, Sendable {
    public var nodeType: String
    public var numberOfNodes: Int
    /// How full its disks would be, from 0 to 100, as AWS estimates it.
    public var estimatedDiskUtilizationPercent: Double?
    /// "standard" or "high-performance".
    public var mode: String?

    public init(nodeType: String, numberOfNodes: Int, estimatedDiskUtilizationPercent: Double? = nil, mode: String? = nil) {
        self.nodeType = nodeType
        self.numberOfNodes = numberOfNodes
        self.estimatedDiskUtilizationPercent = estimatedDiskUtilizationPercent
        self.mode = mode
    }
}

/// What a resize changes a cluster to. What's nil stays as it is.
public struct RedshiftAWSResize: Hashable, Sendable {
    public var nodeType: String?
    public var numberOfNodes: Int?
    /// A classic resize (a new cluster, with the data copied over) rather than AWS's default, an elastic one.
    public var isClassic: Bool

    public init(nodeType: String? = nil, numberOfNodes: Int? = nil, isClassic: Bool = false) {
        self.nodeType = nodeType
        self.numberOfNodes = numberOfNodes
        self.isClassic = isClassic
    }
}
