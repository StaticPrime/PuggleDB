import Foundation
import PuggleDBKit

/// Everything a local Redshift stand-in pretends: the PostgreSQL server behind it, the identity its TLS shows, the AWS
/// account, region and test keys, the clusters and workgroups it plays, the database users it seeds, and how its fronts
/// behave where Redshift's own behavior isn't known yet. Every value is fake and local; nothing here reaches AWS.
public struct RedshiftStandInConfiguration: Codable, Sendable, Hashable {
    /// The PostgreSQL server behind the fronts, and its superuser.
    public struct Backend: Codable, Sendable, Hashable {
        /// "127.0.0.1".
        public var host: String
        public var port: Int
        /// The superuser the stand-in sets the server up as ("postgres").
        public var user: String
        public var password: String

        public init(host: String = "127.0.0.1", port: Int = 5432, user: String = "postgres", password: String) {
            self.host = host
            self.port = port
            self.user = user
            self.password = password
        }

        /// The backend from a `postgresql://user:password@host:port/database` URL (`rs-run.sh`'s
        /// `PUGGLEDB_LIVE_REDSHIFT_BACKEND`); nil for anything else.
        public init?(url text: String) {
            guard let components = URLComponents(string: text), ["postgresql", "postgres"].contains(components.scheme?.lowercased() ?? ""),
                  let host = components.host, !host.isEmpty else { return nil }
            self.init(host: host, port: components.port ?? 5432, user: components.user ?? "postgres", password: components.password ?? "")
        }
    }

    /// The identity the fronts' TLS shows: a PKCS #12 file holding the certificate (with every fake endpoint among its
    /// names), its key, and the test CA that issued it. `rs-run.sh` makes one at run time; none is kept in the repository.
    public struct Identity: Codable, Sendable, Hashable {
        public var pkcs12Path: String
        /// "puggledb" for the test identities.
        public var password: String

        public init(pkcs12Path: String, password: String = "puggledb") {
            self.pkcs12Path = pkcs12Path
            self.password = password
        }
    }

    /// A provisioned cluster the stand-in plays.
    public struct Cluster: Codable, Sendable, Hashable {
        /// "puggledb-test": its identifier and its endpoint's first label.
        public var identifier: String
        /// Whether it's paused when the stand-in starts.
        public var isPaused: Bool
        public var nodeType: String
        public var numberOfNodes: Int
        /// The master user ("puggle_admin").
        public var masterUser: String

        public init(identifier: String, isPaused: Bool = false, nodeType: String = "rg.large", numberOfNodes: Int = 1, masterUser: String = "puggle_admin") {
            self.identifier = identifier
            self.isPaused = isPaused
            self.nodeType = nodeType
            self.numberOfNodes = numberOfNodes
            self.masterUser = masterUser
        }

        /// The cluster the live suites sign in to: a single rg.large node, available.
        public static let puggleDBTest = Cluster(identifier: "puggledb-test")
        /// A paused cluster, for what PuggleDB does when a cluster takes no connections.
        public static let puggleDBPaused = Cluster(identifier: "puggledb-paused", isPaused: true)
    }

    /// A Serverless workgroup the stand-in plays, with its namespace.
    public struct Workgroup: Codable, Sendable, Hashable {
        /// "puggledb-wg": its name and its endpoint's first label.
        public var name: String
        /// "puggledb-ns".
        public var namespace: String
        /// RPUs: 4, or a multiple of 8 up to 512.
        public var baseCapacity: Int
        public var maxCapacity: Int
        /// The namespace's admin user ("puggle_admin").
        public var adminUser: String

        public init(name: String, namespace: String, baseCapacity: Int = 4, maxCapacity: Int = 8, adminUser: String = "puggle_admin") {
            self.name = name
            self.namespace = namespace
            self.baseCapacity = baseCapacity
            self.maxCapacity = maxCapacity
            self.adminUser = adminUser
        }

        /// The workgroup the live suites sign in to: 4 RPUs at base, 8 at most.
        public static let puggleDBWorkgroup = Workgroup(name: "puggledb-wg", namespace: "puggledb-ns")
    }

    /// A database user the stand-in seeds, the same on every cluster and workgroup (they share one PostgreSQL server).
    public struct User: Codable, Sendable, Hashable {
        /// How the user's password is kept, which decides how Redshift asks for it.
        public enum PasswordForm: String, Codable, Sendable, Hashable {
            /// MD5 of the password and the user name: asked for with code 5.
            case md5
            /// SHA-256 of the password and a salt (`sha256|…`): asked for with the digest exchange, code 13.
            case sha256
            /// PASSWORD DISABLE: only temporary credentials sign in.
            case disabled
        }

        public var name: String
        /// The password the tests sign in with; empty for a disabled one.
        public var password: String
        public var passwordForm: PasswordForm
        /// CREATEUSER: a superuser.
        public var isSuperuser: Bool
        /// The groups the user is in.
        public var groups: [String]

        public init(name: String, password: String, passwordForm: PasswordForm = .md5, isSuperuser: Bool = false, groups: [String] = []) {
            self.name = name
            self.password = password
            self.passwordForm = passwordForm
            self.isSuperuser = isSuperuser
            self.groups = groups
        }

        /// The master user of every cluster and the admin user of every namespace.
        public static let admin = User(name: "puggle_admin", password: "Puggle-Admin-1", isSuperuser: true)
        /// An ordinary user with an MD5 password: the one `PUGGLEDB_LIVE_REDSHIFT` signs in as.
        public static let puggle = User(name: "puggle", password: "Puggle-Test-1", groups: ["puggle_readers"])
        /// A user whose password is kept as SHA-256, signed in with the digest exchange.
        public static let sha256 = User(name: "puggle_sha", password: "Puggle-Sha-1", passwordForm: .sha256)
        /// A user without grants beyond what everyone has.
        public static let limited = User(name: "puggle_limited", password: "Puggle-Limited-1")
        /// The database user IAM credentials are for (`DbUser`); its own password is disabled.
        public static let iam = User(name: "puggle_iam", password: "", passwordForm: .disabled)
    }

    /// An identity provider made with CREATE IDENTITY PROVIDER, for sign-ins with an identity provider's token.
    public struct IdentityProvider: Codable, Sendable, Hashable {
        /// "puggle_entra": what `provider_name` names in a startup.
        public var name: String
        /// "azure" or "awsidc", as CREATE IDENTITY PROVIDER's TYPE says.
        public var type: String
        /// "aad": the prefix of its users' and roles' names (`aad:alice@example.com`).
        public var namespace: String

        public init(name: String, type: String, namespace: String) {
            self.name = name
            self.type = type
            self.namespace = namespace
        }

        public static let entra = IdentityProvider(name: "puggle_entra", type: "azure", namespace: "aad")
        public static let identityCenter = IdentityProvider(name: "puggle_idc", type: "awsidc", namespace: "awsidc")
    }

    /// Which ParameterStatus messages the fronts send after a sign-in.
    public enum ParameterStatusProfile: String, Codable, Sendable, Hashable, CaseIterable {
        /// PostgreSQL 8.0's set with Redshift's values (`server_version` 8.0.2, `UNICODE`), `server_protocol_version` when
        /// the client asked for a level, and `datashare_enabled` and `external_database` off.
        case standard
        /// Only `server_version`, `client_encoding` and `DateStyle`, to show a client copes without the rest.
        case minimal
    }

    /// How a front asks for a temporary password from IAM: which of Redshift's requests it uses isn't known yet, so
    /// tests try both.
    public enum TemporaryPasswordRequest: String, Codable, Sendable, Hashable, CaseIterable {
        /// Code 5, MD5 with a salt.
        case md5
        /// Code 3, the password itself (over TLS).
        case cleartext
    }

    /// What a paused cluster's endpoint does with a connection: what Redshift does isn't known yet.
    public enum PausedConnect: String, Codable, Sendable, Hashable, CaseIterable {
        /// Closes it at once.
        case refuse
        /// Takes it and never answers.
        case silent
        /// Leaves the endpoint's name out of the host map, so the name can't be looked up.
        case unmapped
    }

    // MARK: The account

    public var region: String
    /// The 12-digit account ID: Serverless endpoints' second label.
    public var account: String
    /// Provisioned endpoints' second label ("c0ffee123abc").
    public var clusterHash: String
    /// The test keys the fake AWS endpoint takes.
    public var accessKeyID: String
    public var secretAccessKey: String
    /// The release `version()` reports ("1.0.12103").
    public var build: String

    // MARK: What it plays

    public var clusters: [Cluster]
    public var workgroups: [Workgroup]
    public var users: [User]
    /// Groups (CREATE GROUP) the users can be in.
    public var groups: [String]
    /// Roles (CREATE ROLE).
    public var roles: [String]
    public var identityProviders: [IdentityProvider]
    /// The IAM roles COPY, UNLOAD, SAML federation and OpenID Connect federation may name.
    public var iamRoles: [String]
    /// The IAM SAML provider SAML federation names.
    public var samlProvider: String

    // MARK: The fronts

    public var backend: Backend
    /// Nil: the fronts refuse TLS (answering `N`), and with `requiresTLS` every connection fails.
    public var identity: Identity?
    /// Whether a connection without TLS is refused, as it is on clusters and workgroups made since January 2025.
    public var requiresTLS: Bool
    public var parameterStatus: ParameterStatusProfile
    /// The highest `client_protocol_version` the fronts agree to (0 to 3).
    public var maxProtocolLevel: Int
    public var temporaryPasswordRequest: TemporaryPasswordRequest
    public var pausedConnect: PausedConnect
    /// How long a cluster or workgroup takes for each state change (pausing, resuming, rebooting…), in seconds.
    public var stateDelaySeconds: Double
    /// How long a session may sit idle before the front ends it; nil for Redshift's own: 4 hours on a provisioned
    /// cluster, 1 hour on Serverless. A user's SESSION TIMEOUT wins.
    public var idleSessionSeconds: Double?
    /// How long a session may sit idle in an open transaction before the front ends it: 6 hours on Redshift.
    public var idleTransactionSeconds: Double
    /// What a session ended for sitting idle is told (FATAL 57P05); nil for PostgreSQL's sentence, since Redshift's isn't
    /// known.
    public var idleSessionMessage: String?
    /// What a session ended for sitting idle in an open transaction is told (FATAL 25P03); nil for PostgreSQL's sentence.
    public var idleTransactionMessage: String?
    /// The most sessions an endpoint takes at once: 2,000 on Redshift.
    public var maxConnections: Int

    public init(backend: Backend, identity: Identity?, region: String = "us-east-1", account: String = "123456789012",
                clusterHash: String = "c0ffee123abc", accessKeyID: String = "AKIAPUGGLEDBRSTEST01",
                secretAccessKey: String = "PuggleDBRedshiftTestSecretAccessKey00001", build: String = "1.0.12103",
                clusters: [Cluster] = [.puggleDBTest, .puggleDBPaused], workgroups: [Workgroup] = [.puggleDBWorkgroup],
                users: [User] = [.admin, .puggle, .sha256, .limited, .iam], groups: [String] = ["puggle_readers"],
                roles: [String] = ["puggle_analyst"], identityProviders: [IdentityProvider] = [.entra, .identityCenter],
                iamRoles: [String] = ["arn:aws:iam::123456789012:role/puggledb-copy", "arn:aws:iam::123456789012:role/puggledb-saml",
                                     "arn:aws:iam::123456789012:role/puggledb-oidc"],
                samlProvider: String = "arn:aws:iam::123456789012:saml-provider/puggledb-idp", requiresTLS: Bool = true,
                parameterStatus: ParameterStatusProfile = .standard, maxProtocolLevel: Int = 3, temporaryPasswordRequest: TemporaryPasswordRequest = .md5,
                pausedConnect: PausedConnect = .refuse, stateDelaySeconds: Double = 2, idleSessionSeconds: Double? = nil,
                idleTransactionSeconds: Double = 6 * 3600, maxConnections: Int = 2000, idleSessionMessage: String? = nil,
                idleTransactionMessage: String? = nil) {
        self.backend = backend
        self.identity = identity
        self.region = region
        self.account = account
        self.clusterHash = clusterHash
        self.accessKeyID = accessKeyID
        self.secretAccessKey = secretAccessKey
        self.build = build
        self.clusters = clusters
        self.workgroups = workgroups
        self.users = users
        self.groups = groups
        self.roles = roles
        self.identityProviders = identityProviders
        self.iamRoles = iamRoles
        self.samlProvider = samlProvider
        self.requiresTLS = requiresTLS
        self.parameterStatus = parameterStatus
        self.maxProtocolLevel = maxProtocolLevel
        self.temporaryPasswordRequest = temporaryPasswordRequest
        self.pausedConnect = pausedConnect
        self.stateDelaySeconds = stateDelaySeconds
        self.idleSessionSeconds = idleSessionSeconds
        self.idleTransactionSeconds = idleTransactionSeconds
        self.maxConnections = maxConnections
        self.idleSessionMessage = idleSessionMessage
        self.idleTransactionMessage = idleTransactionMessage
    }

    // MARK: Names

    /// "puggledb-test.c0ffee123abc.us-east-1.redshift.amazonaws.com": a provisioned cluster's endpoint.
    public func host(ofCluster identifier: String) -> String {
        "\(identifier).\(clusterHash).\(region).redshift.amazonaws.com"
    }

    /// "puggledb-wg.123456789012.us-east-1.redshift-serverless.amazonaws.com": a Serverless workgroup's endpoint.
    public func host(ofWorkgroup name: String) -> String {
        "\(name).\(account).\(region).redshift-serverless.amazonaws.com"
    }

    /// Every endpoint the fronts answer on: each cluster's, then each workgroup's.
    public var endpoints: [RedshiftStandInEndpoint] {
        clusters.map { RedshiftStandInEndpoint(host: host(ofCluster: $0.identifier), target: $0.identifier, deployment: .provisioned) }
            + workgroups.map { RedshiftStandInEndpoint(host: host(ofWorkgroup: $0.name), target: $0.name, deployment: .serverless) }
    }

    /// The test keys, as a client signs with them.
    public var credentials: AWSCredentials { AWSCredentials(accessKeyID: accessKeyID, secretAccessKey: secretAccessKey) }

    /// The seeded user named `name`.
    public func user(named name: String) -> User? {
        users.first { $0.name == name }
    }
}

/// One endpoint a front answers on: a cluster's or a workgroup's host name, at Redshift's port 5439.
public struct RedshiftStandInEndpoint: Codable, Sendable, Hashable {
    /// The endpoint's host name, which clients keep for TLS.
    public var host: String
    /// The cluster identifier or workgroup name.
    public var target: String
    public var deployment: RedshiftDeployment

    public init(host: String, target: String, deployment: RedshiftDeployment) {
        self.host = host
        self.target = target
        self.deployment = deployment
    }
}
