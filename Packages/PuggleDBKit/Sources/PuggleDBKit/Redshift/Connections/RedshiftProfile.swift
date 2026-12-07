import Foundation

// MARK: Deployments

/// What an Amazon Redshift connection reaches: a provisioned cluster or a Serverless workgroup. Both take the same SQL;
/// they differ in how PuggleDB finds them in AWS, gets IAM credentials for them and shows their status, and Serverless
/// bills every query.
public enum RedshiftDeployment: String, Hashable, Sendable, Codable, CaseIterable {
    /// A provisioned cluster, named by its cluster identifier.
    case provisioned
    /// An Amazon Redshift Serverless workgroup, named by its workgroup name.
    case serverless

    /// What the editor calls it: "Provisioned Cluster", "Serverless Workgroup".
    public var displayName: String {
        switch self {
        case .provisioned: "Provisioned Cluster"
        case .serverless: "Serverless Workgroup"
        }
    }
}

// MARK: Signing in

/// How an Amazon Redshift connection signs in. Secrets are never here: they're keychain items (`ConnectionSecrets`)
/// under the profile's ID, and a token the person pastes or an identity provider gives lives only in memory.
///
/// Each method's settings belong to the area that signs in with them: IAM's and AWS Secrets Manager's are in
/// `Redshift/AWS/`, single sign-on's and identity-provider tokens' in `Redshift/SignIn/`. The AWS keys that IAM and AWS
/// Secrets Manager sign their calls with are the profile's AWS settings (`RedshiftProfile.aws`).
public enum RedshiftAuthentication: Hashable, Sendable {
    /// The database user's password (`ConnectionSecrets.password`), sent the way the server asks for it: MD5, the
    /// SHA-256 digest exchange, or the password itself over TLS.
    case password
    /// A user name and password kept in AWS Secrets Manager.
    case secretsManager(RedshiftSecretsManagerSettings)
    /// Temporary database credentials from IAM: GetClusterCredentials, GetClusterCredentialsWithIAM, or a Serverless
    /// workgroup's GetCredentials.
    case iam(RedshiftIAMSettings)
    /// Single sign-on in the browser: SAML or OIDC federation, or IAM Identity Center.
    case browserSSO(RedshiftSSOSettings)
    /// An identity provider's token for Redshift's native identity provider integration, from a browser sign-in to the
    /// identity provider or pasted.
    case identityProviderToken(RedshiftTokenSettings)

    /// What the editor and lists call it: "Password", "IAM Credentials".
    public var displayName: String {
        switch self {
        case .password: "Password"
        case .secretsManager: "AWS Secrets Manager"
        case .iam: "IAM Credentials"
        case .browserSSO: "Single Sign-On (Browser)"
        case .identityProviderToken: "Identity Provider Token"
        }
    }

    /// Whether it needs the password secret.
    public var usesPassword: Bool { self == .password }

    /// Whether it signs its AWS calls with the profile's AWS settings, which must then say where the AWS keys come from.
    public var usesAWSSettings: Bool {
        switch self {
        case .secretsManager, .iam: true
        case .password, .browserSSO, .identityProviderToken: false
        }
    }

    /// Whether signing in may need the person: the browser, a token to paste.
    public var needsPerson: Bool {
        switch self {
        case .browserSSO, .identityProviderToken: true
        case .password, .secretsManager, .iam: false
        }
    }

    /// The secrets it signs in with or keeps, besides the AWS settings', the SSH tunnel's and the proxy's.
    public var secretKinds: [SecretKind] {
        switch self {
        case .password: [.password]
        case .secretsManager, .iam: []
        case .browserSSO, .identityProviderToken: [.clientSecret, .oauthRefreshToken]
        }
    }
}

/// Kept as `{ "kind": "iam", "iam": { … } }`: the method's name, with its settings under the same name.
extension RedshiftAuthentication: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, secretsManager, iam, browserSSO, identityProviderToken
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "password":
            self = .password
        case "secretsManager":
            self = .secretsManager(try container.decodeIfPresent(RedshiftSecretsManagerSettings.self, forKey: .secretsManager) ?? RedshiftSecretsManagerSettings())
        case "iam":
            self = .iam(try container.decodeIfPresent(RedshiftIAMSettings.self, forKey: .iam) ?? RedshiftIAMSettings())
        case "browserSSO":
            self = .browserSSO(try container.decodeIfPresent(RedshiftSSOSettings.self, forKey: .browserSSO) ?? RedshiftSSOSettings())
        case "identityProviderToken":
            self = .identityProviderToken(try container.decodeIfPresent(RedshiftTokenSettings.self, forKey: .identityProviderToken)
                ?? RedshiftTokenSettings())
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "A sign-in this version doesn’t know: \(kind).")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .password:
            try container.encode("password", forKey: .kind)
        case .secretsManager(let settings):
            try container.encode("secretsManager", forKey: .kind)
            try container.encode(settings, forKey: .secretsManager)
        case .iam(let settings):
            try container.encode("iam", forKey: .kind)
            try container.encode(settings, forKey: .iam)
        case .browserSSO(let settings):
            try container.encode("browserSSO", forKey: .kind)
            try container.encode(settings, forKey: .browserSSO)
        case .identityProviderToken(let settings):
            try container.encode("identityProviderToken", forKey: .kind)
            try container.encode(settings, forKey: .identityProviderToken)
        }
    }
}

// MARK: The profile

/// A saved Amazon Redshift connection's settings: the cluster or workgroup, how PuggleDB reaches it and signs in, and
/// the settings its sessions start with. Secrets (the password, AWS keys, tokens, the SSH and proxy secrets) are never
/// here: they're keychain items (`ConnectionSecrets`) under the same `id`.
public struct RedshiftProfile: Hashable, Sendable, Codable, Identifiable {
    /// Connections of every kind share one kind of ID.
    public typealias ID = ConnectionProfile.ID

    /// Redshift's port, for clusters and workgroups alike.
    public static let defaultPort = 5439
    /// The database every cluster and workgroup starts with.
    public static let defaultDatabase = "dev"
    /// How long connecting and signing in may take when the profile doesn't say, in seconds, besides the time a person
    /// takes (the browser).
    public static let defaultLoginTimeoutSeconds = 30

    public var id: ID
    public var name: String
    public var color: ConnectionColor
    public var deployment: RedshiftDeployment
    /// The endpoint's host: `examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com`, a workgroup's, a custom
    /// domain name, a local stand-in.
    public var host: String
    public var port: Int
    /// The database connections open (`dev` when empty).
    public var database: String
    /// The database user. Sign-ins that get it elsewhere (IAM's database user, a token) may leave it empty.
    public var user: String
    /// The cluster's identifier, for IAM credentials and the cluster's tools; empty to read it from the host.
    public var clusterIdentifier: String
    /// The Serverless workgroup's name, for IAM credentials and the workgroup's tools; empty to read it from the host.
    public var workgroupName: String
    /// The AWS Region ("us-west-2"); empty to read it from the host.
    public var region: String
    /// The AWS account ID ("123456789012"); empty to read it from a Serverless host, or not to know it.
    public var accountID: String
    public var authentication: RedshiftAuthentication
    /// How connections use TLS (`verify-full` unless the person chooses otherwise).
    public var sslMode: PostgresSSLMode
    /// The CA certificate to trust for `verify-ca` and `verify-full`, besides the Mac's. The other `TLSSettings` fields
    /// don't apply.
    public var tls: TLSSettings
    public var transport: Transport
    public var ssh: SSHSettings?
    public var proxy: ProxySettings?
    /// `application_name`, which Redshift logs for each connection; nil means "PuggleDB" and the app's version.
    public var applicationName: String?
    /// The WLM query group statements run in (`SET query_group`); empty for none.
    public var queryGroup: String
    /// The longest a statement may run, in seconds (`statement_timeout`); nil or 0 means no limit.
    public var statementTimeoutSeconds: Int?
    /// TCP keepalives keep an idle connection open through firewalls and NAT gateways; they send no SQL, so they cost
    /// nothing on Serverless.
    public var usesKeepalives: Bool
    /// Seconds a connection is idle before the first keepalive; nil for PuggleDB's default.
    public var keepaliveIdleSeconds: Int?
    /// How long connecting and signing in may take, in seconds, besides the time a person takes.
    public var loginTimeoutSeconds: Int
    /// PuggleDB changes nothing: statements that would change something are refused before they're sent
    /// (`RedshiftDialect.readOnlyRefusal`), and editing is off. Only PuggleDB enforces it: the session and its
    /// transactions aren't read-only on the server, so the user's own privileges are what Redshift checks.
    public var isReadOnly: Bool
    /// The AWS settings that sign AWS calls: the cluster's or workgroup's tools, and IAM and AWS Secrets Manager
    /// sign-ins. Nil when the connection has none.
    public var aws: RedshiftAWSSettings?
    public var lastConnectedAt: Date?
    /// Connection string settings PuggleDB has no field for, kept as written.
    public var extraParameters: [String: String]

    public init(id: ID = ID(UUID()), name: String = "", color: ConnectionColor = .blue, deployment: RedshiftDeployment = .provisioned, host: String = "",
                port: Int = RedshiftProfile.defaultPort, database: String = RedshiftProfile.defaultDatabase, user: String = "",
                clusterIdentifier: String = "", workgroupName: String = "", region: String = "", accountID: String = "",
                authentication: RedshiftAuthentication = .password, sslMode: PostgresSSLMode = .verifyFull, tls: TLSSettings = TLSSettings(),
                transport: Transport = .direct, ssh: SSHSettings? = nil, proxy: ProxySettings? = nil, applicationName: String? = nil,
                queryGroup: String = "", statementTimeoutSeconds: Int? = nil, usesKeepalives: Bool = true, keepaliveIdleSeconds: Int? = nil,
                loginTimeoutSeconds: Int = RedshiftProfile.defaultLoginTimeoutSeconds, isReadOnly: Bool = false, aws: RedshiftAWSSettings? = nil,
                lastConnectedAt: Date? = nil, extraParameters: [String: String] = [:]) {
        self.id = id
        self.name = name
        self.color = color
        self.deployment = deployment
        self.host = host
        self.port = port
        self.database = database
        self.user = user
        self.clusterIdentifier = clusterIdentifier
        self.workgroupName = workgroupName
        self.region = region
        self.accountID = accountID
        self.authentication = authentication
        self.sslMode = sslMode
        self.tls = tls
        self.transport = transport
        self.ssh = ssh
        self.proxy = proxy
        self.applicationName = applicationName
        self.queryGroup = queryGroup
        self.statementTimeoutSeconds = statementTimeoutSeconds
        self.usesKeepalives = usesKeepalives
        self.keepaliveIdleSeconds = keepaliveIdleSeconds
        self.loginTimeoutSeconds = loginTimeoutSeconds
        self.isReadOnly = isReadOnly
        self.aws = aws
        self.lastConnectedAt = lastConnectedAt
        self.extraParameters = extraParameters
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, color, deployment, host, port, database, user, clusterIdentifier, workgroupName, region, accountID, authentication
        case sslMode, tls, transport, ssh, proxy, applicationName, queryGroup, statementTimeoutSeconds, usesKeepalives, keepaliveIdleSeconds
        case loginTimeoutSeconds, isReadOnly, aws, lastConnectedAt, extraParameters
    }

    /// Fields missing from older files decode with their defaults, so a field added later never hides a connection.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = RedshiftProfile(id: try container.decode(ID.self, forKey: .id))
        id = defaults.id
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? defaults.name
        color = try container.decodeIfPresent(ConnectionColor.self, forKey: .color) ?? defaults.color
        deployment = try container.decodeIfPresent(RedshiftDeployment.self, forKey: .deployment) ?? defaults.deployment
        host = try container.decodeIfPresent(String.self, forKey: .host) ?? defaults.host
        port = try container.decodeIfPresent(Int.self, forKey: .port) ?? defaults.port
        database = try container.decodeIfPresent(String.self, forKey: .database) ?? defaults.database
        user = try container.decodeIfPresent(String.self, forKey: .user) ?? defaults.user
        clusterIdentifier = try container.decodeIfPresent(String.self, forKey: .clusterIdentifier) ?? defaults.clusterIdentifier
        workgroupName = try container.decodeIfPresent(String.self, forKey: .workgroupName) ?? defaults.workgroupName
        region = try container.decodeIfPresent(String.self, forKey: .region) ?? defaults.region
        accountID = try container.decodeIfPresent(String.self, forKey: .accountID) ?? defaults.accountID
        authentication = try container.decodeIfPresent(RedshiftAuthentication.self, forKey: .authentication) ?? defaults.authentication
        sslMode = try container.decodeIfPresent(PostgresSSLMode.self, forKey: .sslMode) ?? defaults.sslMode
        tls = try container.decodeIfPresent(TLSSettings.self, forKey: .tls) ?? defaults.tls
        transport = try container.decodeIfPresent(Transport.self, forKey: .transport) ?? defaults.transport
        ssh = try container.decodeIfPresent(SSHSettings.self, forKey: .ssh)
        proxy = try container.decodeIfPresent(ProxySettings.self, forKey: .proxy)
        applicationName = try container.decodeIfPresent(String.self, forKey: .applicationName)
        queryGroup = try container.decodeIfPresent(String.self, forKey: .queryGroup) ?? defaults.queryGroup
        statementTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .statementTimeoutSeconds)
        usesKeepalives = try container.decodeIfPresent(Bool.self, forKey: .usesKeepalives) ?? defaults.usesKeepalives
        keepaliveIdleSeconds = try container.decodeIfPresent(Int.self, forKey: .keepaliveIdleSeconds)
        loginTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .loginTimeoutSeconds) ?? defaults.loginTimeoutSeconds
        isReadOnly = try container.decodeIfPresent(Bool.self, forKey: .isReadOnly) ?? defaults.isReadOnly
        aws = try container.decodeIfPresent(RedshiftAWSSettings.self, forKey: .aws)
        lastConnectedAt = try container.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
        extraParameters = try container.decodeIfPresent([String: String].self, forKey: .extraParameters) ?? defaults.extraParameters
    }

    // MARK: Reaching the cluster or workgroup

    /// What the host name says, when it's one of Amazon Redshift's endpoints.
    public var endpoint: RedshiftEndpoint? { RedshiftEndpoint(host: host) }

    /// The database connections open: the profile's, else `dev`.
    public var effectiveDatabase: String {
        let trimmed = database.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? Self.defaultDatabase : trimmed
    }

    /// The cluster's identifier: the profile's, else the host's; empty when neither says.
    public var effectiveClusterIdentifier: String {
        let own = clusterIdentifier.trimmingCharacters(in: .whitespaces)
        return own.isEmpty ? endpoint?.clusterIdentifier ?? "" : own
    }

    /// The workgroup's name: the profile's, else the host's; empty when neither says.
    public var effectiveWorkgroupName: String {
        let own = workgroupName.trimmingCharacters(in: .whitespaces)
        return own.isEmpty ? endpoint?.workgroupName ?? "" : own
    }

    /// The AWS Region: the profile's, else the host's; empty when neither says.
    public var effectiveRegion: String {
        let own = region.trimmingCharacters(in: .whitespaces)
        return own.isEmpty ? endpoint?.region ?? "" : own
    }

    /// The AWS account ID: the profile's, else a Serverless host's; empty when neither says.
    public var effectiveAccountID: String {
        let own = accountID.trimmingCharacters(in: .whitespaces)
        return own.isEmpty ? endpoint?.accountID ?? "" : own
    }

    /// The server for lists and titles: "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com", with the port
    /// when it isn't 5439.
    public var serverDescription: String {
        let trimmed = host.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return "" }
        let address = trimmed.contains(":") && !trimmed.hasPrefix("[") ? "[" + trimmed + "]" : trimmed
        return port == Self.defaultPort ? address : address + ":" + String(port)
    }

    /// The server for the connection list, its search and tooltips: `serverDescription`, or for a connection whose
    /// endpoint is found through AWS, the cluster's identifier or the workgroup's name, in its region when that's known
    /// ("examplecluster in us-west-2"); "" when nothing names it.
    public var listedServer: String {
        let server = serverDescription
        guard server.isEmpty else { return server }
        let named = deployment == .serverless ? effectiveWorkgroupName : effectiveClusterIdentifier
        guard !named.isEmpty else { return "" }
        let region = effectiveRegion
        return region.isEmpty ? named : named + " in " + region
    }

    /// A name for a connection that has none: the cluster's identifier or the workgroup's name (else the host), with the
    /// database after a slash when it isn't `dev`; "Amazon Redshift" without a host.
    public var suggestedName: String {
        let named = deployment == .serverless ? effectiveWorkgroupName : effectiveClusterIdentifier
        let fallback = named.isEmpty ? serverDescription : named
        let base = fallback.isEmpty ? DatabaseKind.redshift.displayName : fallback
        return effectiveDatabase == Self.defaultDatabase ? base : base + "/" + effectiveDatabase
    }

    /// Connections go through an SSH tunnel.
    public var usesSSH: Bool { transport == .ssh && ssh != nil }

    /// A copy with a new ID and " copy" added to the name, never connected.
    public func duplicate(id: ID) -> RedshiftProfile {
        var copy = self
        copy.id = id
        copy.name = name.isEmpty ? "" : name + " copy"
        copy.lastConnectedAt = nil
        return copy
    }
}
