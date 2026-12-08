import Foundation
import PuggleDBKit

/// Everything a local DynamoDB stand-in pretends: the DynamoDB local it passes requests on to, the made-up AWS accounts
/// and their test keys, the region and the replica regions, the extra host names it takes signatures for, and how strict
/// it is. Every value is fake and local; nothing here reaches AWS.
public struct DynamoDBStandInConfiguration: Codable, Sendable, Hashable {
    /// A made-up AWS account and the long-term test keys of its IAM user.
    public struct Account: Codable, Sendable, Hashable {
        /// The 12-digit account ID.
        public var id: String
        public var accessKeyID: String
        public var secretAccessKey: String

        public init(id: String, accessKeyID: String, secretAccessKey: String) {
            self.id = id
            self.accessKeyID = accessKeyID
            self.secretAccessKey = secretAccessKey
        }

        /// The test keys, as a client signs with them.
        public var credentials: AWSCredentials { AWSCredentials(accessKeyID: accessKeyID, secretAccessKey: secretAccessKey) }

        /// The IAM user the test keys belong to: "arn:aws:iam::123456789012:user/puggledb-dynamodb-tester".
        public var userARN: String { "arn:aws:iam::\(id):user/\(DynamoDBStandInConfiguration.testUserName)" }

        /// The account the live suites use.
        public static let main = Account(id: "123456789012", accessKeyID: "AKIAPUGGLEDBDDTEST01", secretAccessKey: "PuggleDBDynamoDBTestSecretAccessKey00001")
        /// A second account, for cross-account tests: its tables are apart from the first's.
        public static let extra = Account(id: "210987654321", accessKeyID: "AKIAPUGGLEDBDDXACC01", secretAccessKey: "PuggleDBDynamoDBOtherSecretAccessKey0001")
    }

    /// The identity the TLS listener shows: a PKCS #12 file holding the certificate (with every fake endpoint among its
    /// names), its key, and the test CA that issued it. A live run makes one from a test CA of its own; none is kept in the repository.
    public struct Identity: Codable, Sendable, Hashable {
        public var pkcs12Path: String
        /// "puggledb" for the test identities.
        public var password: String

        public init(pkcs12Path: String, password: String = "puggledb") {
            self.pkcs12Path = pkcs12Path
            self.password = password
        }
    }

    /// The name of the IAM user every account's test keys belong to.
    public static let testUserName = "puggledb-dynamodb-tester"
    /// The access key ID tests use with DynamoDB local itself (letters and digits only, as DynamoDB local requires).
    public static let localAccessKeyID = "PUGGLEDBLOCAL"
    /// The DynamoDB local release a live run uses (the README's Tests).
    public static let localVersion = "3.3.2"

    /// DynamoDB local: "http://127.0.0.1:16123".
    public var localURL: String
    /// The TLS listener's identity; nil runs without one.
    public var identity: Identity?
    /// The region a client is told to use; requests signed for any region are answered, each region's tables apart.
    public var region: String
    public var account: Account
    /// A second account whose keys are taken too; nil for none.
    public var extraAccount: Account?
    /// The regions replicas may be made in.
    public var replicaRegions: [String]
    /// More host names a DynamoDB request may be signed for: VPC endpoint names and other custom endpoints.
    public var endpointHosts: [String]
    /// How far a request's date may be from the stand-in's clock, in seconds.
    public var signatureWindowSeconds: Double
    /// Whether a request signed for the `Host` it was sent with is taken when that host is 127.0.0.1 or localhost (a
    /// custom endpoint that is the stand-in itself). `--strict-host` turns it off, so only AWS's own names sign.
    public var acceptsLoopbackHost: Bool
    /// Whether the DAX front runs, once the DAX area has one.
    public var dax: Bool
    /// Whether the TLS listener runs, when there's an identity: the front by AWS's own names, over HTTPS.
    public var runsTLS: Bool
    /// Whether the HTTPS proxy runs in front of the TLS listener (only with it): `CONNECT` to AWS's names only.
    public var runsProxy: Bool
    /// "user:password" the proxy asks for (407 without them); nil asks for none.
    public var proxyCredentials: String?
    /// Whether provisioned tables and indexes are held to their capacity, with burst, and on-demand ones to their
    /// maxima (`DynamoDBStandInCapacity`); off, as DynamoDB local never throttles.
    public var enforcesCapacity: Bool
    /// A JSON file of fault rules the run starts with (`DynamoDBStandInFaultRule`); nil for none.
    public var faultsFile: String?
    /// The seed of the generator fault rules with a probability draw from; nil for a random one.
    public var seed: UInt64?

    // MARK: Timings

    /// How long an on-demand backup takes to become AVAILABLE, in seconds.
    public var backupSeconds: Double
    /// How long a restore (from a backup or to a point in time) takes before its table is ACTIVE.
    public var restoreSeconds: Double
    /// How long an export to Amazon S3 takes to complete.
    public var exportSeconds: Double
    /// How long an import from Amazon S3 takes to complete.
    public var importSeconds: Double
    /// How far behind now point-in-time recovery's latest restorable time stays (AWS: about 5 minutes).
    public var pitrLagSeconds: Double
    /// How long a new replica takes to become ACTIVE.
    public var replicaSeconds: Double
    /// The shortest window an incremental export may cover (AWS: 15 minutes).
    public var incrementalExportMinimumSeconds: Double
    /// How long a new table is CREATING, in seconds; 0 makes it ACTIVE at once, as DynamoDB local does.
    public var createSeconds: Double
    /// How long a changed table is UPDATING.
    public var updateSeconds: Double
    /// How long a deleted table is DELETING.
    public var deleteSeconds: Double
    /// How long a global secondary index added to a table is CREATING (backfilling for the last two thirds), or one
    /// being deleted is DELETING.
    public var indexSeconds: Double
    /// How often ItemCount, TableSizeBytes and each index's counts are taken afresh (AWS: about every six hours); 0
    /// counts them for every description, as DynamoDB local does.
    public var itemCountRefreshSeconds: Double

    public init(localURL: String, identity: Identity? = nil, region: String = "us-east-1", account: Account = .main, extraAccount: Account? = .extra,
                replicaRegions: [String] = ["us-west-2", "eu-west-1"], endpointHosts: [String] = [], signatureWindowSeconds: Double = 900,
                acceptsLoopbackHost: Bool = true, dax: Bool = false, runsTLS: Bool = true, runsProxy: Bool = true, proxyCredentials: String? = nil,
                enforcesCapacity: Bool = false, faultsFile: String? = nil, seed: UInt64? = nil,
                backupSeconds: Double = 1, restoreSeconds: Double = 2, exportSeconds: Double = 2,
                importSeconds: Double = 2, pitrLagSeconds: Double = 300, replicaSeconds: Double = 3, incrementalExportMinimumSeconds: Double = 900,
                createSeconds: Double = 0, updateSeconds: Double = 0, deleteSeconds: Double = 0, indexSeconds: Double = 0,
                itemCountRefreshSeconds: Double = 0) {
        self.localURL = localURL
        self.identity = identity
        self.region = region
        self.account = account
        self.extraAccount = extraAccount
        self.replicaRegions = replicaRegions
        self.endpointHosts = endpointHosts
        self.signatureWindowSeconds = signatureWindowSeconds
        self.acceptsLoopbackHost = acceptsLoopbackHost
        self.dax = dax
        self.runsTLS = runsTLS
        self.runsProxy = runsProxy
        self.proxyCredentials = proxyCredentials
        self.enforcesCapacity = enforcesCapacity
        self.faultsFile = faultsFile
        self.seed = seed
        self.backupSeconds = backupSeconds
        self.restoreSeconds = restoreSeconds
        self.exportSeconds = exportSeconds
        self.importSeconds = importSeconds
        self.pitrLagSeconds = pitrLagSeconds
        self.replicaSeconds = replicaSeconds
        self.incrementalExportMinimumSeconds = incrementalExportMinimumSeconds
        self.createSeconds = createSeconds
        self.updateSeconds = updateSeconds
        self.deleteSeconds = deleteSeconds
        self.indexSeconds = indexSeconds
        self.itemCountRefreshSeconds = itemCountRefreshSeconds
    }

    /// Sets the table and index status timings to the stand-in's own (research §6.6), which `dynamodb-standin` starts
    /// from: a second to create, update or delete a table, three for an index, and counts refreshed every six hours, as
    /// AWS's are. The initializer's are 0, so a stand-in a unit test starts plays DynamoDB local's instant statuses
    /// unless the test sets them.
    public mutating func useStatusTimings() {
        createSeconds = 1
        updateSeconds = 1
        deleteSeconds = 1
        indexSeconds = 3
        itemCountRefreshSeconds = 21600
    }

    /// Every account whose long-term keys sign: the first, then the extra one.
    public var accounts: [Account] {
        [account] + (extraAccount.map { [$0] } ?? [])
    }

    /// The account whose long-term key is `accessKeyID`; nil when it's neither.
    public func account(withKey accessKeyID: String) -> Account? {
        accounts.first { $0.accessKeyID == accessKeyID }
    }
}
