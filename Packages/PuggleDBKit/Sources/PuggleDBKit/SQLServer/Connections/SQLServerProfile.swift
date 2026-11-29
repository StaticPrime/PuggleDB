import Foundation

// MARK: Settings

/// How a SQL Server or Azure SQL Database connection signs in. Secrets are never here: a password or client secret is a
/// keychain item (`ConnectionSecrets`) under the profile’s ID, and a pasted access token lives only in memory.
public enum SQLServerAuthentication: Hashable, Sendable {
    /// A SQL Server login and its password (`ConnectionSecrets.password`).
    case sqlLogin(user: String)
    /// A Windows account, signed in with NTLM and its password (`ConnectionSecrets.password`). `domain` is empty when
    /// `user` is written `user@domain.example`.
    case windows(user: String, domain: String)
    /// Kerberos with the Mac’s ticket: its default one, or the one for `principal` (`alice@EXAMPLE.COM`).
    case kerberos(principal: String?)
    /// Microsoft Entra ID in the browser, where the person signs in; `loginHint` fills in the account.
    case entraInteractive(loginHint: String?)
    /// Microsoft Entra ID with a code the person enters on another device.
    case entraDeviceCode
    /// A Microsoft Entra ID service principal: its application (client) ID and its directory (tenant) ID, with its
    /// client secret in the keychain (`ConnectionSecrets.clientSecret`).
    case entraServicePrincipal(clientID: String, tenantID: String)
    /// A Microsoft Entra ID access token the person pastes for this run of the app; it’s never stored.
    case entraAccessToken

    /// What the editor and lists call it: "SQL Server Login", "Microsoft Entra ID (Browser)".
    public var displayName: String {
        switch self {
        case .sqlLogin: "SQL Server Login"
        case .windows: "Windows (NTLM)"
        case .kerberos: "Kerberos"
        case .entraInteractive: "Microsoft Entra ID (Browser)"
        case .entraDeviceCode: "Microsoft Entra ID (Device Code)"
        case .entraServicePrincipal: "Microsoft Entra ID (Service Principal)"
        case .entraAccessToken: "Microsoft Entra ID (Access Token)"
        }
    }

    /// Whether it signs in through Microsoft Entra ID.
    public var isEntra: Bool {
        switch self {
        case .entraInteractive, .entraDeviceCode, .entraServicePrincipal, .entraAccessToken: true
        case .sqlLogin, .windows, .kerberos: false
        }
    }

    /// Whether it needs the password secret.
    public var usesPassword: Bool {
        switch self {
        case .sqlLogin, .windows: true
        case .kerberos, .entraInteractive, .entraDeviceCode, .entraServicePrincipal, .entraAccessToken: false
        }
    }

    /// The account name to show, when the settings name one.
    public var userName: String? {
        switch self {
        case .sqlLogin(let user): user
        case .windows(let user, let domain): domain.isEmpty ? user : domain + "\\" + user
        case .kerberos(let principal): principal
        case .entraInteractive(let hint): hint
        case .entraServicePrincipal(let clientID, _): clientID
        case .entraDeviceCode, .entraAccessToken: nil
        }
    }
}

/// How a SQL Server connection encrypts its traffic. TLS for the sign-in alone isn’t possible here, so a connection is
/// either encrypted throughout or not at all.
public enum SQLServerEncryption: String, Hashable, Sendable, Codable, CaseIterable {
    /// Encrypted when the server can be (Encrypt=Optional): PuggleDB asks for encryption, and goes on without it only
    /// when the server has none.
    case optional
    /// Always encrypted, after the TDS 7.4 handshake (Encrypt=Mandatory, the default).
    case mandatory
    /// TLS from the first byte with TDS 8.0, and always a checked certificate (Encrypt=Strict): SQL Server 2022 and
    /// later, Azure SQL Database and Managed Instance.
    case strict
}

/// What a connection tells the server it’s for (ApplicationIntent): read-only work can be routed to a readable
/// secondary of an availability group.
public enum SQLServerApplicationIntent: String, Hashable, Sendable, Codable, CaseIterable {
    case readWrite
    case readOnly
}

/// What a connection is used for, which decides how carefully PuggleDB treats it.
public enum SQLServerEnvironment: String, Hashable, Sendable, Codable, CaseIterable {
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

/// A saved SQL Server or Azure SQL Database connection’s settings. Secrets (the password, the client secret, SSH and
/// proxy secrets) are never here: they’re keychain items (`ConnectionSecrets`) under the same `id`.
public struct SQLServerProfile: Hashable, Sendable, Codable, Identifiable {
    /// Connections of every kind share one kind of ID.
    public typealias ID = ConnectionProfile.ID

    /// The port SQL Server’s default instance listens on.
    public static let defaultPort = 1433

    public var id: ID
    public var name: String
    public var color: ConnectionColor
    /// `.sqlServer` or `.azureSQL`: the tile and logo it has. Both open in SQL Server windows (`DatabaseKind.windowKind`).
    public var kind: DatabaseKind
    /// The server’s host name or address, without `tcp:`, a port or an instance.
    public var host: String
    /// The TCP port; nil means 1433, or for a named instance the port the SQL Server Browser gives.
    public var port: Int?
    /// A named instance (`host\SQLEXPRESS`), found through the SQL Server Browser unless `port` is set.
    public var instanceName: String?
    /// The database a connection opens first; empty means the login’s default database. Azure SQL Database connects
    /// to one database at a time, so it’s usually set there.
    public var database: String
    /// Whether the explorer lists every database the login can see, or only `database`.
    public var showsAllDatabases: Bool
    /// Hides the system databases and system objects in the explorer; they’re always reachable from SQL.
    public var hidesSystemObjects: Bool
    public var authentication: SQLServerAuthentication
    public var encryption: SQLServerEncryption
    /// Accepts the server’s certificate without checking it (TrustServerCertificate). Strict encryption always checks.
    public var trustServerCertificate: Bool
    /// The name the server’s certificate must carry when it isn’t `host` (HostNameInCertificate).
    public var hostNameInCertificate: String?
    /// The server’s own certificate, pinned: the connection accepts that certificate and no other (ServerCertificate).
    public var serverCertificate: CACertificate?
    /// The certificate authority to trust (`caCertificate`, a private CA’s); the other `TLSSettings` fields don’t apply.
    public var tls: TLSSettings
    public var transport: Transport
    public var ssh: SSHSettings?
    public var proxy: ProxySettings?
    /// The name connections give themselves (`APP_NAME()`, the server’s activity list).
    public var applicationName: String
    public var applicationIntent: SQLServerApplicationIntent
    /// Tries all of the server’s addresses at once and keeps the first that answers (MultiSubnetFailover), for
    /// availability group listeners and failover cluster instances.
    public var multiSubnetFailover: Bool
    /// A database mirroring partner to try when the server can’t be reached (Failover Partner).
    public var failoverPartner: String?
    /// Seconds to wait for a connection, from connecting to signed in; nil means 15, and 0 waits as long as it takes.
    public var connectTimeoutSeconds: Int?
    /// Seconds a statement may run before it’s cancelled; nil or 0 means no limit.
    public var commandTimeoutSeconds: Int?
    /// Bytes in each TDS packet, from 512 to 32,767; nil means the server’s choice.
    public var packetSize: Int?
    public var environment: SQLServerEnvironment
    /// PuggleDB changes nothing: statements that write are refused before they’re sent, and editing is off.
    public var isReadOnly: Bool
    public var lastConnectedAt: Date?
    /// Connection string keywords PuggleDB has no field for, kept as written.
    public var extraParameters: [String: String]

    public init(id: ID = ID(UUID()), name: String = "", color: ConnectionColor = .default, kind: DatabaseKind = .sqlServer, host: String = "localhost",
                port: Int? = nil, instanceName: String? = nil, database: String = "", showsAllDatabases: Bool = true, hidesSystemObjects: Bool = true,
                authentication: SQLServerAuthentication = .sqlLogin(user: ""), encryption: SQLServerEncryption = .mandatory,
                trustServerCertificate: Bool = false, hostNameInCertificate: String? = nil, serverCertificate: CACertificate? = nil,
                tls: TLSSettings = TLSSettings(), transport: Transport = .direct, ssh: SSHSettings? = nil, proxy: ProxySettings? = nil,
                applicationName: String = "PuggleDB", applicationIntent: SQLServerApplicationIntent = .readWrite, multiSubnetFailover: Bool = false,
                failoverPartner: String? = nil, connectTimeoutSeconds: Int? = nil, commandTimeoutSeconds: Int? = nil, packetSize: Int? = nil,
                environment: SQLServerEnvironment = .unspecified, isReadOnly: Bool = false, lastConnectedAt: Date? = nil,
                extraParameters: [String: String] = [:]) {
        self.id = id
        self.name = name
        self.color = color
        self.kind = kind
        self.host = host
        self.port = port
        self.instanceName = instanceName
        self.database = database
        self.showsAllDatabases = showsAllDatabases
        self.hidesSystemObjects = hidesSystemObjects
        self.authentication = authentication
        self.encryption = encryption
        self.trustServerCertificate = trustServerCertificate
        self.hostNameInCertificate = hostNameInCertificate
        self.serverCertificate = serverCertificate
        self.tls = tls
        self.transport = transport
        self.ssh = ssh
        self.proxy = proxy
        self.applicationName = applicationName
        self.applicationIntent = applicationIntent
        self.multiSubnetFailover = multiSubnetFailover
        self.failoverPartner = failoverPartner
        self.connectTimeoutSeconds = connectTimeoutSeconds
        self.commandTimeoutSeconds = commandTimeoutSeconds
        self.packetSize = packetSize
        self.environment = environment
        self.isReadOnly = isReadOnly
        self.lastConnectedAt = lastConnectedAt
        self.extraParameters = extraParameters
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, color, kind, host, port, instanceName, database, showsAllDatabases, hidesSystemObjects, authentication, encryption
        case trustServerCertificate, hostNameInCertificate, serverCertificate, tls, transport, ssh, proxy, applicationName, applicationIntent
        case multiSubnetFailover, failoverPartner, connectTimeoutSeconds, commandTimeoutSeconds, packetSize, environment, isReadOnly
        case lastConnectedAt, extraParameters
    }

    /// Fields missing from older files decode with their defaults, so a field added later never hides a connection.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = SQLServerProfile(id: try container.decode(ID.self, forKey: .id))
        id = defaults.id
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? defaults.name
        color = try container.decodeIfPresent(ConnectionColor.self, forKey: .color) ?? defaults.color
        let kind = try container.decodeIfPresent(DatabaseKind.self, forKey: .kind) ?? defaults.kind
        self.kind = kind == .azureSQL ? .azureSQL : .sqlServer
        host = try container.decodeIfPresent(String.self, forKey: .host) ?? defaults.host
        port = try container.decodeIfPresent(Int.self, forKey: .port)
        instanceName = try container.decodeIfPresent(String.self, forKey: .instanceName)
        database = try container.decodeIfPresent(String.self, forKey: .database) ?? defaults.database
        showsAllDatabases = try container.decodeIfPresent(Bool.self, forKey: .showsAllDatabases) ?? defaults.showsAllDatabases
        hidesSystemObjects = try container.decodeIfPresent(Bool.self, forKey: .hidesSystemObjects) ?? defaults.hidesSystemObjects
        authentication = try container.decodeIfPresent(SQLServerAuthentication.self, forKey: .authentication) ?? defaults.authentication
        encryption = try container.decodeIfPresent(SQLServerEncryption.self, forKey: .encryption) ?? defaults.encryption
        trustServerCertificate = try container.decodeIfPresent(Bool.self, forKey: .trustServerCertificate) ?? defaults.trustServerCertificate
        hostNameInCertificate = try container.decodeIfPresent(String.self, forKey: .hostNameInCertificate)
        serverCertificate = try container.decodeIfPresent(CACertificate.self, forKey: .serverCertificate)
        tls = try container.decodeIfPresent(TLSSettings.self, forKey: .tls) ?? defaults.tls
        transport = try container.decodeIfPresent(Transport.self, forKey: .transport) ?? defaults.transport
        ssh = try container.decodeIfPresent(SSHSettings.self, forKey: .ssh)
        proxy = try container.decodeIfPresent(ProxySettings.self, forKey: .proxy)
        applicationName = try container.decodeIfPresent(String.self, forKey: .applicationName) ?? defaults.applicationName
        applicationIntent = try container.decodeIfPresent(SQLServerApplicationIntent.self, forKey: .applicationIntent) ?? defaults.applicationIntent
        multiSubnetFailover = try container.decodeIfPresent(Bool.self, forKey: .multiSubnetFailover) ?? defaults.multiSubnetFailover
        failoverPartner = try container.decodeIfPresent(String.self, forKey: .failoverPartner)
        connectTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .connectTimeoutSeconds)
        commandTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .commandTimeoutSeconds)
        packetSize = try container.decodeIfPresent(Int.self, forKey: .packetSize)
        environment = try container.decodeIfPresent(SQLServerEnvironment.self, forKey: .environment) ?? defaults.environment
        isReadOnly = try container.decodeIfPresent(Bool.self, forKey: .isReadOnly) ?? defaults.isReadOnly
        lastConnectedAt = try container.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
        extraParameters = try container.decodeIfPresent([String: String].self, forKey: .extraParameters) ?? defaults.extraParameters
    }

    /// The server as SQL Server writes it, for lists and titles: "db.example.com", "db.example.com,1500",
    /// "db.example.com\SQLEXPRESS" (a port wins over an instance, as it does when connecting).
    public var serverDescription: String {
        let address = host.contains(":") ? "[" + host + "]" : host
        if let port, port != Self.defaultPort || instanceName != nil { return address + "," + String(port) }
        if let instanceName, !instanceName.isEmpty { return address + "\\" + instanceName }
        return address
    }

    /// A name for a connection that has none: "db.example.com/shop", or the server alone without a database.
    public var suggestedName: String {
        let server = host.isEmpty ? kind.displayName : serverDescription
        return database.isEmpty ? server : server + "/" + database
    }

    /// Connections go through an SSH tunnel.
    public var usesSSH: Bool { transport == .ssh && ssh != nil }

    /// A copy with a new ID and " copy" added to the name, never connected.
    public func duplicate(id: ID) -> SQLServerProfile {
        var copy = self
        copy.id = id
        copy.name = name.isEmpty ? "" : name + " copy"
        copy.lastConnectedAt = nil
        return copy
    }
}

// MARK: Coding

/// Kept as `{ "kind": "sqlLogin", "user": "sa" }`, with named fields for each sign-in’s settings.
extension SQLServerAuthentication: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, user, domain, principal, loginHint, clientID, tenantID
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "sqlLogin": self = .sqlLogin(user: try container.decodeIfPresent(String.self, forKey: .user) ?? "")
        case "windows":
            self = .windows(user: try container.decodeIfPresent(String.self, forKey: .user) ?? "",
                            domain: try container.decodeIfPresent(String.self, forKey: .domain) ?? "")
        case "kerberos": self = .kerberos(principal: try container.decodeIfPresent(String.self, forKey: .principal))
        case "entraInteractive": self = .entraInteractive(loginHint: try container.decodeIfPresent(String.self, forKey: .loginHint))
        case "entraDeviceCode": self = .entraDeviceCode
        case "entraServicePrincipal":
            self = .entraServicePrincipal(clientID: try container.decodeIfPresent(String.self, forKey: .clientID) ?? "",
                                          tenantID: try container.decodeIfPresent(String.self, forKey: .tenantID) ?? "")
        case "entraAccessToken": self = .entraAccessToken
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "A sign-in this version doesn’t know: \(kind).")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .sqlLogin(let user):
            try container.encode("sqlLogin", forKey: .kind)
            try container.encode(user, forKey: .user)
        case .windows(let user, let domain):
            try container.encode("windows", forKey: .kind)
            try container.encode(user, forKey: .user)
            try container.encode(domain, forKey: .domain)
        case .kerberos(let principal):
            try container.encode("kerberos", forKey: .kind)
            try container.encodeIfPresent(principal, forKey: .principal)
        case .entraInteractive(let loginHint):
            try container.encode("entraInteractive", forKey: .kind)
            try container.encodeIfPresent(loginHint, forKey: .loginHint)
        case .entraDeviceCode:
            try container.encode("entraDeviceCode", forKey: .kind)
        case .entraServicePrincipal(let clientID, let tenantID):
            try container.encode("entraServicePrincipal", forKey: .kind)
            try container.encode(clientID, forKey: .clientID)
            try container.encode(tenantID, forKey: .tenantID)
        case .entraAccessToken:
            try container.encode("entraAccessToken", forKey: .kind)
        }
    }
}
