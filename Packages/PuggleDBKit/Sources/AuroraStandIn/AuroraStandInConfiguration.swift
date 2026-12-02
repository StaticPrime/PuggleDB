import Foundation
import PuggleDBKit

/// Everything the Aurora stand-in pretends: the local MySQL servers behind it, the identity its TLS shows, the AWS
/// account and test keys its fake AWS endpoint takes, and the clusters it plays, with their endpoints, instances, users
/// and serverless pauses. Every value is fake and local; nothing here reaches AWS.
public struct AuroraStandInConfiguration: Codable, Sendable, Hashable {
    /// A local MySQL server the stand-in passes connections on to.
    public struct Backend: Codable, Sendable, Hashable {
        /// "127.0.0.1".
        public var host: String
        /// 13380 for the MySQL 8.0 test server, 13384 for 8.4.
        public var port: Int
        /// The account with Aurora’s master-user privileges ("admin"), which password sign-ins and the managed secret use.
        public var adminUser: String
        public var adminPassword: String
        /// The account IAM sign-ins are passed on as ("puggledb_iam"), once the stand-in has checked their tokens.
        public var iamUser: String
        public var iamPassword: String

        public init(host: String = "127.0.0.1", port: Int, adminUser: String = "admin", adminPassword: String, iamUser: String = "puggledb_iam",
                    iamPassword: String) {
            self.host = host
            self.port = port
            self.adminUser = adminUser
            self.adminPassword = adminPassword
            self.iamUser = iamUser
            self.iamPassword = iamPassword
        }
    }

    /// The identity the stand-in’s TLS shows: a PKCS #12 file holding the certificate (with every fake endpoint among
    /// its names), its key, and the test CA that issued it.
    public struct Identity: Codable, Sendable, Hashable {
        public var pkcs12Path: String
        /// "puggledb" for the test certificates.
        public var password: String

        public init(pkcs12Path: String, password: String = "puggledb") {
            self.pkcs12Path = pkcs12Path
            self.password = password
        }
    }

    /// One instance of a cluster.
    public struct Instance: Codable, Sendable, Hashable {
        /// "puggledb-test-instance-1": what `@@aurora_server_id` answers, and its endpoint’s first label.
        public var identifier: String
        /// 0 (promoted first) to 15.
        public var promotionTier: Int
        /// Whether it’s the writer when the stand-in starts.
        public var isWriter: Bool
        /// "db.serverless" or a provisioned class.
        public var instanceClass: String
        public var availabilityZone: String

        public init(identifier: String, promotionTier: Int = 1, isWriter: Bool = false, instanceClass: String = "db.serverless",
                    availabilityZone: String = "us-east-1a") {
            self.identifier = identifier
            self.promotionTier = promotionTier
            self.isWriter = isWriter
            self.instanceClass = instanceClass
            self.availabilityZone = availabilityZone
        }
    }

    /// A custom endpoint of a cluster.
    public struct CustomEndpoint: Codable, Sendable, Hashable {
        /// "puggledb-analytics": its identifier and its endpoint’s first label.
        public var name: String
        /// "READER" or "ANY".
        public var type: String
        /// The instances it reaches.
        public var members: [String]

        public init(name: String, type: String = "READER", members: [String]) {
            self.name = name
            self.type = type
            self.members = members
        }
    }

    /// One cluster the stand-in plays.
    public struct Cluster: Codable, Sendable, Hashable {
        /// "puggledb-test".
        public var identifier: String
        /// "cluster-PUGGLEDBTEST0000000001".
        public var resourceID: String
        /// "8.0.mysql_aurora.3.10.2", "8.4.mysql_aurora.8.4.12".
        public var engineVersion: String
        /// What `@@aurora_version` answers: "3.10.2", "8.4.12" (or four parts, "8.4.7.1").
        public var auroraVersion: String
        public var instances: [Instance]
        public var customEndpoints: [CustomEndpoint]
        /// The master user’s name, which is the backend’s admin account.
        public var masterUsername: String
        /// The managed master secret’s ARN, which the fake AWS Secrets Manager answers with the admin account; nil for a
        /// cluster without one.
        public var managedSecretARN: String?
        /// The database accounts that sign in with IAM tokens ("jane_iam"), passed on as the backend’s IAM account.
        public var iamUsers: [String]
        public var iamAuthenticationEnabled: Bool
        /// Serverless scaling; with a minimum of 0, `AuroraStandIn.pause(cluster:)` makes the next connection wait.
        public var serverless: AuroraServerlessScaling?
        /// The cluster’s own backend; nil for the configuration’s.
        public var backend: Backend?
        /// Whether every connection must use TLS (`require_secure_transport`); nil for the line’s default: on for the 8.4
        /// line, off for version 3.
        public var requiresSecureTransport: Bool?

        public init(identifier: String, resourceID: String, engineVersion: String, auroraVersion: String, instances: [Instance],
                    customEndpoints: [CustomEndpoint] = [], masterUsername: String = "admin", managedSecretARN: String? = nil, iamUsers: [String] = [],
                    iamAuthenticationEnabled: Bool = true, serverless: AuroraServerlessScaling? = nil, backend: Backend? = nil,
                    requiresSecureTransport: Bool? = nil) {
            self.identifier = identifier
            self.resourceID = resourceID
            self.engineVersion = engineVersion
            self.auroraVersion = auroraVersion
            self.instances = instances
            self.customEndpoints = customEndpoints
            self.masterUsername = masterUsername
            self.managedSecretARN = managedSecretARN
            self.iamUsers = iamUsers
            self.iamAuthenticationEnabled = iamAuthenticationEnabled
            self.serverless = serverless
            self.backend = backend
            self.requiresSecureTransport = requiresSecureTransport
        }

        /// Aurora’s major line: 3 (MySQL 8.0-compatible) or 8 (the 8.4 line), from the Aurora version.
        public var majorLine: Int { Int(auroraVersion.prefix { $0.isNumber }) ?? 3 }

        /// Whether connections must use TLS, as `requiresSecureTransport` or the line says.
        public var needsSecureTransport: Bool { requiresSecureTransport ?? (majorLine >= 8) }

        /// The sign-in plug-in of the master user: `caching_sha2_password` on the 8.4 line, `mysql_native_password` on
        /// version 3 (where the master user always has it).
        public var masterUserPlugin: String { majorLine >= 8 ? "caching_sha2_password" : "mysql_native_password" }

        /// Whether its instances pause when idle (serverless with a minimum of 0 ACUs).
        public var pausesWhenIdle: Bool { serverless?.pausesWhenIdle ?? false }

        /// The writer when the stand-in starts: the instance marked so, else the first.
        public var initialWriter: String { (instances.first(where: \.isWriter) ?? instances.first)?.identifier ?? identifier }

        /// The Aurora MySQL 3 test cluster, whose names the test certificate carries: two instances (the writer, and a
        /// tier-15 reader), the custom endpoint `puggledb-analytics`, a managed secret, the IAM user `jane_iam`, and
        /// serverless scaling that pauses.
        public static let puggleDBTest = Cluster(
            identifier: "puggledb-test", resourceID: "cluster-PUGGLEDBTEST0000000001", engineVersion: "8.0.mysql_aurora.3.10.2", auroraVersion: "3.10.2",
            instances: [Instance(identifier: "puggledb-test-instance-1", promotionTier: 0, isWriter: true),
                        Instance(identifier: "puggledb-test-instance-2", promotionTier: 15, availabilityZone: "us-east-1b")],
            customEndpoints: [CustomEndpoint(name: "puggledb-analytics", members: ["puggledb-test-instance-2"])],
            managedSecretARN: "arn:aws:secretsmanager:us-east-1:123456789012:secret:rds!cluster-puggledb-test-0001-PuG0x1",
            iamUsers: ["jane_iam"], serverless: AuroraServerlessScaling(minCapacity: 0, maxCapacity: 2, secondsUntilAutoPause: 300)
        )

        /// The Aurora MySQL 8.4 test cluster, whose names the test certificate carries: two instances, the IAM user
        /// `jane_iam`, and provisioned capacity (no pauses).
        public static let puggleDBTest84 = Cluster(
            identifier: "puggledb-test-84", resourceID: "cluster-PUGGLEDBTEST0000000084", engineVersion: "8.4.mysql_aurora.8.4.12", auroraVersion: "8.4.12",
            instances: [Instance(identifier: "puggledb-test-84-instance-1", promotionTier: 0, isWriter: true, instanceClass: "db.r7g.large"),
                        Instance(identifier: "puggledb-test-84-instance-2", promotionTier: 1, instanceClass: "db.r7g.large", availabilityZone: "us-east-1b")],
            iamUsers: ["jane_iam"]
        )
    }

    /// The backend for clusters without their own.
    public var backend: Backend
    public var identity: Identity
    /// "us-east-1".
    public var region: String
    /// The fake AWS account: "123456789012".
    public var accountID: String
    /// The fake access key the fake AWS endpoint and IAM tokens take.
    public var accessKeyID: String
    public var secretAccessKey: String
    public var clusters: [Cluster]
    /// What every endpoint name ends with: "c0ffee123abc.us-east-1.rds.amazonaws.com". A cluster’s writer endpoint is
    /// `<cluster>.cluster-<suffix>`, its reader `<cluster>.cluster-ro-<suffix>`, a custom endpoint
    /// `<name>.cluster-custom-<suffix>` and an instance `<instance>.<suffix>`.
    public var endpointSuffix: String
    /// How long a paused serverless instance takes to wake for a connection, in seconds (Aurora takes about 15).
    public var wakeUpDelaySeconds: Double
    /// How long a failover (or an instance’s reboot) refuses new connections, in seconds.
    public var failoverRefusalSeconds: Double
    /// How long, in seconds, a cluster’s writer endpoint still reaches the old writer, now a reader, once a failover’s
    /// refusals end, as stale DNS sends connections there (Aurora’s DNS takes about 5 seconds to catch up).
    public var staleWriterSeconds: Double
    /// The most records a page of the fake RDS API holds, whatever `MaxRecords` asks for, so tests can see `Marker`
    /// pages with few clusters (AWS’s own pages hold 20 to 100).
    public var rdsPageSize: Int
    /// Whether the fake RDS API also lists an Aurora PostgreSQL and a Neptune cluster, as AWS does without an engine
    /// filter.
    public var listsOtherEngines: Bool

    public init(backend: Backend, identity: Identity, region: String = "us-east-1", accountID: String = "123456789012",
                accessKeyID: String = "AKIAPUGGLEDBTEST0001", secretAccessKey: String = "PuggleDBTestSecretAccessKey0000000000001",
                clusters: [Cluster] = [.puggleDBTest], endpointSuffix: String = "c0ffee123abc.us-east-1.rds.amazonaws.com", wakeUpDelaySeconds: Double = 2,
                failoverRefusalSeconds: Double = 2, staleWriterSeconds: Double = 2, rdsPageSize: Int = 100, listsOtherEngines: Bool = true) {
        self.backend = backend
        self.identity = identity
        self.region = region
        self.accountID = accountID
        self.accessKeyID = accessKeyID
        self.secretAccessKey = secretAccessKey
        self.clusters = clusters
        self.endpointSuffix = endpointSuffix
        self.wakeUpDelaySeconds = wakeUpDelaySeconds
        self.failoverRefusalSeconds = failoverRefusalSeconds
        self.staleWriterSeconds = staleWriterSeconds
        self.rdsPageSize = rdsPageSize
        self.listsOtherEngines = listsOtherEngines
    }

    private enum CodingKeys: String, CodingKey {
        case backend, identity, region, accountID, accessKeyID, secretAccessKey, clusters, endpointSuffix, wakeUpDelaySeconds, failoverRefusalSeconds
        case staleWriterSeconds, rdsPageSize, listsOtherEngines
    }

    /// Reads a configuration; fields added after the first ones may be left out, and take their defaults.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        backend = try container.decode(Backend.self, forKey: .backend)
        identity = try container.decode(Identity.self, forKey: .identity)
        region = try container.decodeIfPresent(String.self, forKey: .region) ?? "us-east-1"
        accountID = try container.decodeIfPresent(String.self, forKey: .accountID) ?? "123456789012"
        accessKeyID = try container.decodeIfPresent(String.self, forKey: .accessKeyID) ?? "AKIAPUGGLEDBTEST0001"
        secretAccessKey = try container.decodeIfPresent(String.self, forKey: .secretAccessKey) ?? "PuggleDBTestSecretAccessKey0000000000001"
        clusters = try container.decodeIfPresent([Cluster].self, forKey: .clusters) ?? [.puggleDBTest]
        endpointSuffix = try container.decodeIfPresent(String.self, forKey: .endpointSuffix) ?? "c0ffee123abc.us-east-1.rds.amazonaws.com"
        wakeUpDelaySeconds = try container.decodeIfPresent(Double.self, forKey: .wakeUpDelaySeconds) ?? 2
        failoverRefusalSeconds = try container.decodeIfPresent(Double.self, forKey: .failoverRefusalSeconds) ?? 2
        staleWriterSeconds = try container.decodeIfPresent(Double.self, forKey: .staleWriterSeconds) ?? 2
        rdsPageSize = try container.decodeIfPresent(Int.self, forKey: .rdsPageSize) ?? 100
        listsOtherEngines = try container.decodeIfPresent(Bool.self, forKey: .listsOtherEngines) ?? true
    }

    /// The test keys, as the client signs with them.
    public var credentials: AWSCredentials { AWSCredentials(accessKeyID: accessKeyID, secretAccessKey: secretAccessKey) }

    /// The MySQL server a cluster’s connections go to: its own backend, else the configuration’s.
    public func backend(for cluster: Cluster) -> Backend { cluster.backend ?? backend }

    // MARK: Endpoint names

    /// "puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com".
    public func writerEndpoint(of cluster: Cluster) -> String { cluster.identifier + ".cluster-" + endpointSuffix }

    /// "puggledb-test.cluster-ro-c0ffee123abc.us-east-1.rds.amazonaws.com".
    public func readerEndpoint(of cluster: Cluster) -> String { cluster.identifier + ".cluster-ro-" + endpointSuffix }

    /// "puggledb-analytics.cluster-custom-c0ffee123abc.us-east-1.rds.amazonaws.com".
    public func endpoint(of custom: CustomEndpoint) -> String { custom.name + ".cluster-custom-" + endpointSuffix }

    /// "puggledb-test-instance-1.c0ffee123abc.us-east-1.rds.amazonaws.com".
    public func endpoint(of instance: Instance) -> String { instance.identifier + "." + endpointSuffix }

    /// Every endpoint name the stand-in answers on, each cluster’s writer, reader, custom endpoints and instances in
    /// that order.
    public var endpointNames: [String] {
        clusters.flatMap { cluster in
            [writerEndpoint(of: cluster), readerEndpoint(of: cluster)] + cluster.customEndpoints.map(endpoint(of:)) + cluster.instances.map(endpoint(of:))
        }
    }
}
