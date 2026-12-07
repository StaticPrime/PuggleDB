import Foundation

/// A Redshift Serverless workgroup as AWS describes it (`GetWorkgroup`, `ListWorkgroups`, `UpdateWorkgroup`): the
/// compute that runs a namespace's queries, billed for the seconds it works. It has no paused state.
public struct RedshiftAWSWorkgroup: Hashable, Sendable, Identifiable {
    public var id: String { name }

    /// `workgroupName`: "default-workgroup".
    public var name: String
    /// `workgroupId`, which its ARN and IAM policies use.
    public var workgroupID: String?
    public var arn: String?
    /// The namespace whose databases it serves.
    public var namespaceName: String
    /// "CREATING", "AVAILABLE", "MODIFYING" or "DELETING".
    public var status: String
    /// The capacity it starts queries with, and the most it scales to, in Redshift Processing Units (RPUs).
    public var baseCapacity: Int?
    public var maxCapacity: Int?
    /// The endpoint's host and port, where it takes connections.
    public var address: String?
    public var port: Int?
    /// The custom domain name its connections may use.
    public var customDomainName: String?
    public var isPubliclyAccessible: Bool
    public var hasEnhancedVPCRouting: Bool
    public var createdAt: Date?
    /// `workgroupVersion` and `patchVersion`: the engine it runs.
    public var version: String?
    public var patchVersion: String?
    /// The track it follows ("current", "trailing"), and the one it moves to next.
    public var track: String?
    public var pendingTrack: String?
    /// Its settings (`configParameters`): `datestyle`, `search_path`, `require_ssl`, query monitoring limits…
    public var configParameters: [Parameter]
    /// How AWS balances cost and speed when the price-performance target is on, from 1 (lowest cost) to 100 (highest
    /// performance); nil when it's off.
    public var pricePerformanceLevel: Int?
    public var subnetIDs: [String]
    public var securityGroupIDs: [String]

    /// One of its settings.
    public struct Parameter: Hashable, Sendable {
        public var key: String
        public var value: String

        public init(key: String, value: String) {
            self.key = key
            self.value = value
        }
    }

    /// A workgroup with what's given and nothing else known, for values made without AWS.
    public init(name: String, namespaceName: String, status: String = "AVAILABLE", baseCapacity: Int? = nil, maxCapacity: Int? = nil,
                address: String? = nil, port: Int? = nil) {
        self.name = name
        self.namespaceName = namespaceName
        self.status = status
        self.baseCapacity = baseCapacity
        self.maxCapacity = maxCapacity
        self.address = address
        self.port = port
        isPubliclyAccessible = false
        hasEnhancedVPCRouting = false
        configParameters = []
        subnetIDs = []
        securityGroupIDs = []
    }

    /// The workgroup in a reply's `workgroup` object; nil when it has no name.
    init?(_ json: AWSJSONValue) {
        guard let name = json.string("workgroupName") else { return nil }
        self.name = name
        workgroupID = json.string("workgroupId")
        arn = json.string("workgroupArn")
        namespaceName = json.string("namespaceName") ?? ""
        status = json.string("status") ?? ""
        baseCapacity = json.int("baseCapacity")
        maxCapacity = json.int("maxCapacity")
        address = json.object("endpoint")?.string("address")
        port = json.object("endpoint")?.int("port") ?? json.int("port")
        customDomainName = json.string("customDomainName")
        isPubliclyAccessible = json.bool("publiclyAccessible") ?? false
        hasEnhancedVPCRouting = json.bool("enhancedVpcRouting") ?? false
        createdAt = json.date("creationDate")
        version = json.string("workgroupVersion")
        patchVersion = json.string("patchVersion")
        track = json.string("trackName")
        pendingTrack = json.string("pendingTrackName")
        configParameters = json.array("configParameters").compactMap { parameter in
            parameter.string("parameterKey").map { Parameter(key: $0, value: parameter.string("parameterValue") ?? "") }
        }
        let target = json.object("pricePerformanceTarget")
        pricePerformanceLevel = target?.string("status")?.uppercased() == "ENABLED" ? target?.int("level") : nil
        subnetIDs = json.strings("subnetIds")
        securityGroupIDs = json.strings("securityGroupIds")
    }

    /// Whether AWS says it's available: it takes connections, and AWS takes changes to it.
    public var isAvailable: Bool { status.uppercased() == "AVAILABLE" }

    /// A sentence when its state keeps every connection out (being made or deleted); nil otherwise.
    public var connectionBlocker: String? {
        switch status.uppercased() {
        case "CREATING": "The Redshift Serverless workgroup “\(name)” is still being made. Connect once it’s available."
        case "DELETING": "The Redshift Serverless workgroup “\(name)” is being deleted."
        default: nil
        }
    }

    /// A sentence saying why connections may fail now, as AWS describes its state; nil when it's available.
    public var unavailableSentence: String? {
        if let connectionBlocker { return connectionBlocker }
        guard status.uppercased() == "MODIFYING" else { return nil }
        return "The Redshift Serverless workgroup “\(name)” is being changed, so it may refuse connections for a few minutes."
    }
}

/// A Redshift Serverless namespace as AWS describes it (`GetNamespace`, `ListNamespaces`): the databases, users and
/// settings a workgroup serves.
public struct RedshiftAWSNamespace: Hashable, Sendable, Identifiable {
    public var id: String { name }

    /// `namespaceName`: "default-namespace".
    public var name: String
    public var namespaceID: String?
    public var arn: String?
    /// "AVAILABLE", "MODIFYING" or "DELETING".
    public var status: String
    /// The first database made in it (`dbName`): "dev" unless it was named.
    public var databaseName: String?
    /// The admin user.
    public var adminUser: String?
    public var createdAt: Date?
    /// The IAM roles it may take on (for COPY, UNLOAD and the like), and the one it uses by default.
    public var iamRoleARNs: [String]
    public var defaultIAMRoleARN: String?
    /// The KMS key its data is encrypted with.
    public var kmsKeyID: String?
    /// The logs it sends to Amazon CloudWatch: "useractivitylog", "userlog", "connectionlog".
    public var logExports: [String]
    /// The secret in AWS Secrets Manager that keeps the admin password, when Redshift manages it.
    public var adminPasswordSecretARN: String?

    /// A namespace with what's given and nothing else known, for values made without AWS.
    public init(name: String, status: String = "AVAILABLE", databaseName: String? = nil, adminUser: String? = nil) {
        self.name = name
        self.status = status
        self.databaseName = databaseName
        self.adminUser = adminUser
        iamRoleARNs = []
        logExports = []
    }

    /// The namespace in a reply's `namespace` object; nil when it has no name.
    init?(_ json: AWSJSONValue) {
        guard let name = json.string("namespaceName") else { return nil }
        self.name = name
        namespaceID = json.string("namespaceId")
        arn = json.string("namespaceArn")
        status = json.string("status") ?? ""
        databaseName = json.string("dbName")
        adminUser = json.string("adminUsername")
        createdAt = json.date("creationDate")
        iamRoleARNs = json.strings("iamRoles").map(Self.roleARN)
        defaultIAMRoleARN = json.string("defaultIamRoleArn")
        kmsKeyID = json.string("kmsKeyId")
        logExports = json.strings("logExports")
        adminPasswordSecretARN = json.string("adminPasswordSecretArn")
    }

    /// The role's ARN in an `iamRoles` item, which AWS may send as the ARN alone or written out as
    /// `IamRole(applyStatus=in-sync, iamRoleArn=arn:aws:iam::123456789012:role/Analyst)`.
    static func roleARN(_ item: String) -> String {
        guard let range = item.range(of: "iamRoleArn=") else { return item }
        return String(item[range.upperBound...].prefix { $0 != "," && $0 != ")" && !$0.isWhitespace })
    }

    /// Whether AWS says it's available.
    public var isAvailable: Bool { status.uppercased() == "AVAILABLE" }
}

/// A Redshift Serverless snapshot of a namespace (`ListSnapshots`, `CreateSnapshot`). Sizes and times AWS doesn't know
/// yet are nil.
public struct RedshiftAWSServerlessSnapshot: Hashable, Sendable, Identifiable {
    public var id: String { name }

    /// `snapshotName`.
    public var name: String
    public var namespaceName: String
    /// "AVAILABLE", "CREATING", "COPYING", "CANCELLED", "FAILED" or "DELETED".
    public var status: String
    public var createdAt: Date?
    /// The whole backup's size, the part only this snapshot holds, and how much has been copied, in megabytes.
    public var totalSizeMB: Double?
    public var incrementalSizeMB: Double?
    public var progressMB: Double?
    public var megabytesPerSecond: Double?
    public var elapsedSeconds: Int?
    public var estimatedSecondsLeft: Int?
    /// How many days it's kept; nil for as long as it's there.
    public var retentionDays: Int?
    /// How many days it has left before it's deleted.
    public var remainingDays: Int?
    public var ownerAccount: String?
    public var arn: String?

    /// A snapshot with what's given and nothing else known, for values made without AWS.
    public init(name: String, namespaceName: String, status: String = "AVAILABLE", createdAt: Date? = nil) {
        self.name = name
        self.namespaceName = namespaceName
        self.status = status
        self.createdAt = createdAt
    }

    /// The snapshot in a reply's `snapshot` object; nil when it has no name.
    init?(_ json: AWSJSONValue) {
        guard let name = json.string("snapshotName") else { return nil }
        self.name = name
        namespaceName = json.string("namespaceName") ?? ""
        status = json.string("status") ?? ""
        createdAt = json.date("snapshotCreateTime")
        totalSizeMB = RedshiftAWSClusterSnapshot.known(json.double("totalBackupSizeInMegaBytes"))
        incrementalSizeMB = RedshiftAWSClusterSnapshot.known(json.double("actualIncrementalBackupSizeInMegaBytes"))
        progressMB = RedshiftAWSClusterSnapshot.known(json.double("backupProgressInMegaBytes"))
        megabytesPerSecond = RedshiftAWSClusterSnapshot.known(json.double("currentBackupRateInMegaBytesPerSecond"))
        elapsedSeconds = RedshiftAWSClusterSnapshot.known(json.int("elapsedTimeInSeconds"))
        estimatedSecondsLeft = RedshiftAWSClusterSnapshot.known(json.int("estimatedSecondsToCompletion"))
        retentionDays = RedshiftAWSClusterSnapshot.known(json.int("snapshotRetentionPeriod"))
        remainingDays = RedshiftAWSClusterSnapshot.known(json.int("snapshotRemainingDays"))
        ownerAccount = json.string("ownerAccount")
        arn = json.string("snapshotArn")
    }
}
