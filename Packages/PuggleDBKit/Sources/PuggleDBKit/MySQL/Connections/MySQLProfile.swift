import Foundation

// MARK: Settings

/// How an Amazon Aurora MySQL or MySQL connection signs in. Secrets are never here: a password is a keychain item
/// (`ConnectionSecrets.password`) under the profile’s ID, and AWS keys are the AWS settings’ (`MySQLAWSSettings`).
public enum MySQLAuthentication: Hashable, Sendable {
    /// A MySQL account and its password (`ConnectionSecrets.password`), with `caching_sha2_password` or
    /// `mysql_native_password`, whichever the account uses.
    case password(user: String)
    /// An IAM database authentication token in place of a password, made for each connection with the AWS settings’
    /// keys (Amazon Aurora and Amazon RDS). The account is made `IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS'`, and
    /// the token goes only over TLS.
    case awsIAM(user: String)
    /// The user name and password read from AWS Secrets Manager each time PuggleDB connects: the secret’s ARN or name,
    /// for Aurora usually the cluster’s managed master secret (`rds!cluster-…`).
    case secretsManager(secretID: String)

    /// What the editor and lists call it: "Password", "AWS IAM", "AWS Secrets Manager".
    public var displayName: String {
        switch self {
        case .password: "Password"
        case .awsIAM: "AWS IAM"
        case .secretsManager: "AWS Secrets Manager"
        }
    }

    /// The account to show, when the settings name one; a secret’s account is known only once it’s read.
    public var userName: String? {
        switch self {
        case .password(let user), .awsIAM(let user): user
        case .secretsManager: nil
        }
    }

    /// Whether it needs the password secret.
    public var usesPassword: Bool {
        if case .password = self { true } else { false }
    }

    /// Whether it needs AWS keys to sign in: an IAM token, or reading the secret.
    public var usesAWS: Bool {
        switch self {
        case .password: false
        case .awsIAM, .secretsManager: true
        }
    }
}

/// How a connection uses TLS, as MySQL’s `ssl-mode` option names the choices.
public enum MySQLTLSMode: String, Hashable, Sendable, Codable, CaseIterable {
    /// Never TLS.
    case disabled
    /// TLS when the server offers it, plain otherwise, without checking the certificate (MySQL’s default).
    case preferred
    /// Always TLS, without checking the certificate.
    case required
    /// Always TLS, with a certificate from a trusted authority (any host name).
    case verifyCA
    /// Always TLS, with a trusted certificate issued for the host connected to (the default for Aurora).
    case verifyIdentity

    /// What the editor calls it: "Verify Identity".
    public var displayName: String {
        switch self {
        case .disabled: "Disabled"
        case .preferred: "Preferred"
        case .required: "Required"
        case .verifyCA: "Verify CA"
        case .verifyIdentity: "Verify Identity"
        }
    }

    /// MySQL’s own spelling, for connection strings and Query Code: "VERIFY_IDENTITY".
    public var sslModeName: String {
        switch self {
        case .disabled: "DISABLED"
        case .preferred: "PREFERRED"
        case .required: "REQUIRED"
        case .verifyCA: "VERIFY_CA"
        case .verifyIdentity: "VERIFY_IDENTITY"
        }
    }

    /// Whether the connection fails rather than go on without TLS.
    public var requiresTLS: Bool { self == .required || self == .verifyCA || self == .verifyIdentity }

    /// Whether the server’s certificate must come from a trusted authority.
    public var verifiesCertificate: Bool { self == .verifyCA || self == .verifyIdentity }

    /// Whether the certificate must also name the host connected to.
    public var verifiesHostName: Bool { self == .verifyIdentity }
}

extension MySQLTLSMode: Comparable {
    /// The modes in order, from Disabled to Verify Identity: each asks for all that the ones before it do.
    public static func < (first: MySQLTLSMode, second: MySQLTLSMode) -> Bool {
        (allCases.firstIndex(of: first) ?? 0) < (allCases.firstIndex(of: second) ?? 0)
    }
}

/// Which certificate authorities a connection trusts when it checks the server’s certificate.
public enum MySQLCertificateAuthorities: Hashable, Sendable {
    /// The Amazon RDS root authorities built into PuggleDB (`AmazonRDSCertificates.roots`), the ones Aurora’s
    /// certificates chain to: the default for Aurora.
    case amazonRDS
    /// The authorities the Mac trusts.
    case system
    /// One authority copied into the profile, so the sandboxed app never needs its file again: a private CA’s, or one
    /// region’s Amazon RDS bundle.
    case custom(CACertificate)

    /// What the editor calls it: "Amazon RDS", "This Mac’s", or the certificate file’s name.
    public var displayName: String {
        switch self {
        case .amazonRDS: "Amazon RDS"
        case .system: "This Mac’s"
        case .custom(let certificate): certificate.fileName
        }
    }
}

/// What a connection is used for, which decides how carefully PuggleDB treats it.
public enum MySQLEnvironment: String, Hashable, Sendable, Codable, CaseIterable {
    case unspecified
    /// Asks less before changes.
    case development
    /// Asks more: every change is confirmed, and bulk or destructive ones are typed to confirm.
    case production

    /// What the editor calls it: "Production".
    public var displayName: String {
        switch self {
        case .unspecified: "Unspecified"
        case .development: "Development"
        case .production: "Production"
        }
    }
}

// MARK: The profile

/// A saved Amazon Aurora MySQL or MySQL connection’s settings. Secrets (the password, AWS keys, the client certificate,
/// SSH and proxy secrets) are never here: they’re keychain items (`ConnectionSecrets`) under the same `id`.
public struct MySQLProfile: Hashable, Sendable, Codable, Identifiable {
    /// Connections of every kind share one kind of ID.
    public typealias ID = ConnectionProfile.ID

    /// The port MySQL and Aurora listen on.
    public static let defaultPort = 3306
    /// Seconds a connection waits for the server when the profile doesn’t say: long enough for most serverless
    /// instances to wake up.
    public static let defaultConnectTimeoutSeconds = 30

    public var id: ID
    public var name: String
    public var color: ConnectionColor
    /// `.auroraMySQL`, `.mariaDB` or `.mySQL`: the tile and logo it has. All open in MySQL windows (`DatabaseKind.windowKind`).
    public var kind: DatabaseKind
    /// The server’s host name or address: for Aurora, the endpoint connected to (the cluster’s writer or reader
    /// endpoint, a custom endpoint, or an instance’s).
    public var host: String
    /// The TCP port; nil means 3306.
    public var port: Int?
    /// The database a connection starts in (`USE`); empty means none.
    public var database: String
    /// Whether the explorer lists every database the account can see, or only `database`.
    public var showsAllDatabases: Bool
    /// Whether the explorer lists the system databases (`mysql`, `sys`, `performance_schema`, `information_schema`);
    /// they’re always reachable from SQL.
    public var showsSystemDatabases: Bool
    public var authentication: MySQLAuthentication
    public var tlsMode: MySQLTLSMode
    /// The authorities the server’s certificate is checked against, for `verifyCA` and `verifyIdentity`.
    public var certificateAuthorities: MySQLCertificateAuthorities
    /// Whether the connection presents a client certificate (`usesClientCertificate`; the certificate is
    /// `ConnectionSecrets.clientCertificate`). The CA comes from `certificateAuthorities`; the other `TLSSettings`
    /// fields don’t apply.
    public var tls: TLSSettings
    /// The AWS settings: always there for Aurora, which needs them for the cluster list, IAM tokens, secrets and
    /// failovers; nil for a MySQL connection without AWS.
    public var aws: MySQLAWSSettings?
    public var transport: Transport
    public var ssh: SSHSettings?
    public var proxy: ProxySettings?
    /// The name connections give themselves (the `program_name` connection attribute, seen in the server’s activity).
    public var applicationName: String
    /// Seconds to wait for a connection, from connecting to signed in; nil means 30. A serverless instance that is
    /// waking up is given longer (see `MySQLConnectProgress.waitingForServer`).
    public var connectTimeoutSeconds: Int?
    /// Seconds a statement may run before it’s cancelled; nil or 0 means no limit.
    public var commandTimeoutSeconds: Int?
    /// The session’s `time_zone` ("+00:00", "UTC"); nil means the server’s.
    public var sessionTimeZone: String?
    /// The session’s `sql_mode`; nil means the server’s.
    public var sqlMode: String?
    /// Lets PuggleDB’s own imports use `LOAD DATA LOCAL INFILE`. The client only ever sends the one file PuggleDB chose
    /// for that statement; any other file the server asks for is refused.
    public var allowsLocalFiles: Bool
    /// Whether a sign-in without TLS may ask the server for its RSA public key and send the password encrypted with it, as
    /// `caching_sha2_password` and `sha256_password` accounts may need: someone able to change the traffic could send a key
    /// of their own and read the password. Nil means only when the server is on this Mac (or is the SSH server a tunnel
    /// ends on).
    public var allowsPublicKeyRetrieval: Bool?
    /// SQL run on every new connection, after the session’s settings: one statement or several.
    public var initStatements: String
    public var environment: MySQLEnvironment
    /// PuggleDB changes nothing: statements that write are refused before they’re sent, and editing is off.
    public var isReadOnly: Bool
    public var lastConnectedAt: Date?
    /// Connection string settings PuggleDB has no field for, kept as written.
    public var extraParameters: [String: String]

    /// A profile with the kind’s defaults: for Aurora, TLS that verifies the identity against the Amazon RDS
    /// authorities, and AWS settings in the host’s region (`us-east-1` when the host doesn’t name one); for MySQL,
    /// preferred TLS against the Mac’s authorities, without AWS settings.
    public init(id: ID = ID(UUID()), name: String = "", color: ConnectionColor = .default, kind: DatabaseKind = .mySQL, host: String = "localhost",
                port: Int? = nil, database: String = "", showsAllDatabases: Bool = true, showsSystemDatabases: Bool = false,
                authentication: MySQLAuthentication = .password(user: ""), tlsMode: MySQLTLSMode? = nil,
                certificateAuthorities: MySQLCertificateAuthorities? = nil, tls: TLSSettings = TLSSettings(), aws: MySQLAWSSettings? = nil,
                transport: Transport = .direct, ssh: SSHSettings? = nil, proxy: ProxySettings? = nil, applicationName: String = "PuggleDB",
                connectTimeoutSeconds: Int? = nil, commandTimeoutSeconds: Int? = nil, sessionTimeZone: String? = nil, sqlMode: String? = nil,
                allowsLocalFiles: Bool = true, allowsPublicKeyRetrieval: Bool? = nil, initStatements: String = "", environment: MySQLEnvironment = .unspecified, isReadOnly: Bool = false,
                lastConnectedAt: Date? = nil, extraParameters: [String: String] = [:]) {
        let isAurora = kind == .auroraMySQL
        self.id = id
        self.name = name
        self.color = color
        self.kind = isAurora ? .auroraMySQL : kind == .mariaDB ? .mariaDB : .mySQL
        self.host = host
        self.port = port
        self.database = database
        self.showsAllDatabases = showsAllDatabases
        self.showsSystemDatabases = showsSystemDatabases
        self.authentication = authentication
        self.tlsMode = tlsMode ?? (isAurora ? .verifyIdentity : .preferred)
        self.certificateAuthorities = certificateAuthorities ?? (isAurora ? .amazonRDS : .system)
        self.tls = tls
        self.aws = aws ?? (isAurora ? MySQLAWSSettings(region: RDSAuthToken.region(fromHost: host) ?? MySQLAWSSettings.defaultRegion) : nil)
        self.transport = transport
        self.ssh = ssh
        self.proxy = proxy
        self.applicationName = applicationName
        self.connectTimeoutSeconds = connectTimeoutSeconds
        self.commandTimeoutSeconds = commandTimeoutSeconds
        self.sessionTimeZone = sessionTimeZone
        self.sqlMode = sqlMode
        self.allowsLocalFiles = allowsLocalFiles
        self.allowsPublicKeyRetrieval = allowsPublicKeyRetrieval
        self.initStatements = initStatements
        self.environment = environment
        self.isReadOnly = isReadOnly
        self.lastConnectedAt = lastConnectedAt
        self.extraParameters = extraParameters
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, color, kind, host, port, database, showsAllDatabases, showsSystemDatabases, authentication, tlsMode, certificateAuthorities
        case tls, aws, transport, ssh, proxy, applicationName, connectTimeoutSeconds, commandTimeoutSeconds, sessionTimeZone, sqlMode
        case allowsLocalFiles, allowsPublicKeyRetrieval, initStatements, environment, isReadOnly, lastConnectedAt, extraParameters
    }

    /// Fields missing from older files decode with the kind’s defaults, so a field added later never hides a connection.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decodeIfPresent(DatabaseKind.self, forKey: .kind) ?? .mySQL
        let host = try container.decodeIfPresent(String.self, forKey: .host) ?? "localhost"
        let defaults = MySQLProfile(id: try container.decode(ID.self, forKey: .id), kind: kind, host: host)
        id = defaults.id
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? defaults.name
        color = try container.decodeIfPresent(ConnectionColor.self, forKey: .color) ?? defaults.color
        self.kind = defaults.kind
        self.host = host
        port = try container.decodeIfPresent(Int.self, forKey: .port)
        database = try container.decodeIfPresent(String.self, forKey: .database) ?? defaults.database
        showsAllDatabases = try container.decodeIfPresent(Bool.self, forKey: .showsAllDatabases) ?? defaults.showsAllDatabases
        showsSystemDatabases = try container.decodeIfPresent(Bool.self, forKey: .showsSystemDatabases) ?? defaults.showsSystemDatabases
        authentication = try container.decodeIfPresent(MySQLAuthentication.self, forKey: .authentication) ?? defaults.authentication
        tlsMode = try container.decodeIfPresent(MySQLTLSMode.self, forKey: .tlsMode) ?? defaults.tlsMode
        certificateAuthorities = try container.decodeIfPresent(MySQLCertificateAuthorities.self, forKey: .certificateAuthorities)
            ?? defaults.certificateAuthorities
        tls = try container.decodeIfPresent(TLSSettings.self, forKey: .tls) ?? defaults.tls
        aws = try container.decodeIfPresent(MySQLAWSSettings.self, forKey: .aws) ?? defaults.aws
        transport = try container.decodeIfPresent(Transport.self, forKey: .transport) ?? defaults.transport
        ssh = try container.decodeIfPresent(SSHSettings.self, forKey: .ssh)
        proxy = try container.decodeIfPresent(ProxySettings.self, forKey: .proxy)
        applicationName = try container.decodeIfPresent(String.self, forKey: .applicationName) ?? defaults.applicationName
        connectTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .connectTimeoutSeconds)
        commandTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .commandTimeoutSeconds)
        sessionTimeZone = try container.decodeIfPresent(String.self, forKey: .sessionTimeZone)
        sqlMode = try container.decodeIfPresent(String.self, forKey: .sqlMode)
        allowsLocalFiles = try container.decodeIfPresent(Bool.self, forKey: .allowsLocalFiles) ?? defaults.allowsLocalFiles
        allowsPublicKeyRetrieval = try container.decodeIfPresent(Bool.self, forKey: .allowsPublicKeyRetrieval)
        initStatements = try container.decodeIfPresent(String.self, forKey: .initStatements) ?? defaults.initStatements
        environment = try container.decodeIfPresent(MySQLEnvironment.self, forKey: .environment) ?? defaults.environment
        isReadOnly = try container.decodeIfPresent(Bool.self, forKey: .isReadOnly) ?? defaults.isReadOnly
        lastConnectedAt = try container.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
        extraParameters = try container.decodeIfPresent([String: String].self, forKey: .extraParameters) ?? defaults.extraParameters
    }

    /// The port connections use: `port`, or 3306.
    public var effectivePort: Int { port ?? Self.defaultPort }

    /// The server for lists and titles: "db.example.com", or with its port when it isn’t 3306 ("db.example.com:3307",
    /// "[::1]:3307").
    public var serverDescription: String {
        let address = host.contains(":") ? "[" + host + "]" : host
        guard let port, port != Self.defaultPort else { return address }
        return address + ":" + String(port)
    }

    /// A name for a connection that has none: the Aurora cluster’s identifier when the settings know it, else the
    /// server, with "/database" when one is set ("puggledb-test/shop").
    public var suggestedName: String {
        let server: String
        if let cluster = aws?.clusterIdentifier, !cluster.isEmpty {
            server = cluster
        } else {
            server = host.isEmpty ? kind.displayName : serverDescription
        }
        return database.isEmpty ? server : server + "/" + database
    }

    /// Connections go through an SSH tunnel.
    public var usesSSH: Bool { transport == .ssh && ssh != nil }

    /// A copy with a new ID and " copy" added to the name, never connected.
    public func duplicate(id: ID) -> MySQLProfile {
        var copy = self
        copy.id = id
        copy.name = name.isEmpty ? "" : name + " copy"
        copy.lastConnectedAt = nil
        return copy
    }
}

// MARK: Coding

/// Kept as `{ "kind": "password", "user": "admin" }`, with named fields for each sign-in’s settings.
extension MySQLAuthentication: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, user, secretID
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "password": self = .password(user: try container.decodeIfPresent(String.self, forKey: .user) ?? "")
        case "awsIAM": self = .awsIAM(user: try container.decodeIfPresent(String.self, forKey: .user) ?? "")
        case "secretsManager": self = .secretsManager(secretID: try container.decodeIfPresent(String.self, forKey: .secretID) ?? "")
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "A sign-in this version doesn’t know: \(kind).")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .password(let user):
            try container.encode("password", forKey: .kind)
            try container.encode(user, forKey: .user)
        case .awsIAM(let user):
            try container.encode("awsIAM", forKey: .kind)
            try container.encode(user, forKey: .user)
        case .secretsManager(let secretID):
            try container.encode("secretsManager", forKey: .kind)
            try container.encode(secretID, forKey: .secretID)
        }
    }
}

/// Kept as `{ "kind": "amazonRDS" }`, or `{ "kind": "custom", "certificate": { "fileName": …, "pem": … } }`.
extension MySQLCertificateAuthorities: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, certificate
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "amazonRDS": self = .amazonRDS
        case "system": self = .system
        case "custom": self = .custom(try container.decode(CACertificate.self, forKey: .certificate))
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container,
                                                   debugDescription: "Certificate authorities this version doesn’t know: \(kind).")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .amazonRDS: try container.encode("amazonRDS", forKey: .kind)
        case .system: try container.encode("system", forKey: .kind)
        case .custom(let certificate):
            try container.encode("custom", forKey: .kind)
            try container.encode(certificate, forKey: .certificate)
        }
    }
}
