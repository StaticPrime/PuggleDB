import Foundation

/// How a PostgreSQL connection uses TLS, as PostgreSQL's `sslmode` connection parameter names it.
public enum PostgresSSLMode: String, Hashable, Sendable, Codable, CaseIterable {
    /// Never TLS.
    case disable
    /// Plain first; TLS only if the server insists.
    case allow
    /// TLS when the server offers it, plain otherwise (PostgreSQL's default).
    case prefer
    /// Always TLS, without checking the certificate.
    case require
    /// Always TLS, with a certificate from a trusted authority (any host name).
    case verifyCA = "verify-ca"
    /// Always TLS, with a trusted certificate issued for the server's host name.
    case verifyFull = "verify-full"

    /// Whether the connection fails rather than go on without TLS.
    public var requiresTLS: Bool { self == .require || self == .verifyCA || self == .verifyFull }
}

/// How a PostgreSQL connection signs in. The server decides the exact method; these are what the person sets up.
public enum PostgresAuthMethod: String, Hashable, Sendable, Codable, CaseIterable {
    /// A user name and password: SCRAM-SHA-256 (with channel binding over TLS when the server offers it), MD5 or a
    /// plain password, whichever the server asks for. LDAP, RADIUS and PAM accounts sign in this way too.
    case password
    /// A user name only: the server trusts the connection (`trust`, `peer`, `ident`) or asks for nothing more.
    case none
    /// A TLS client certificate (`cert` in pg_hba.conf); the certificate is `SecretKind.clientCertificate`.
    case clientCertificate
    /// Kerberos (GSSAPI), with the Mac's ticket: its default one, or the one for the user name when that's a principal
    /// (`alice@EXAMPLE.COM`). The service is `kerberosServiceName` at each host's name.
    case kerberos
    /// An AWS IAM authentication token as the password (Amazon RDS and Aurora PostgreSQL), signed with the access key
    /// in the user name field's place (`awsAccessKeyID`) and `SecretKind.password` as its secret, or the environment's.
    case awsIAM
}

/// Which server a connection with several hosts settles on (PostgreSQL's `target_session_attrs`).
public enum PostgresTargetSession: String, Hashable, Sendable, Codable, CaseIterable {
    case any
    case readWrite = "read-write"
    case readOnly = "read-only"
    case primary
    case standby
    case preferStandby = "prefer-standby"
}

/// One PostgreSQL server address.
public struct PostgresHost: Hashable, Sendable, Codable {
    public static let defaultPort = 5432

    public var host: String
    public var port: Int

    public init(host: String, port: Int = PostgresHost.defaultPort) {
        self.host = host
        self.port = port
    }

    /// "db.example.com:5432", or with brackets for an IPv6 address.
    public var displayString: String {
        (host.contains(":") ? "[\(host)]" : host) + ":\(port)"
    }
}

/// A saved PostgreSQL connection's settings. Secrets (the password, the client certificate, SSH and proxy secrets)
/// are never here: they're keychain items (`ConnectionSecrets`) under the same `id`.
public struct PostgresProfile: Hashable, Sendable, Codable, Identifiable {
    public typealias ID = ConnectionProfile.ID

    public var id: ID
    public var name: String
    public var color: ConnectionColor
    /// The servers, tried in order (most connections have one).
    public var hosts: [PostgresHost]
    public var targetSession: PostgresTargetSession
    /// The database a connection opens first, and the one its tree starts with (`postgres` when empty).
    public var database: String
    /// Whether the tree lists every database the user can connect to, or only `database`.
    public var showsAllDatabases: Bool
    /// Hides the template databases and `postgres`'s system schemas (`pg_catalog`, `information_schema`, `pg_toast`) in
    /// the tree; they're always reachable from SQL.
    public var hidesSystemObjects: Bool
    public var username: String
    public var auth: PostgresAuthMethod
    public var sslMode: PostgresSSLMode
    /// The CA certificate (for `verify-ca` and `verify-full`) and whether a client certificate is used. The other
    /// `TLSSettings` fields don't apply.
    public var tls: TLSSettings
    public var transport: Transport
    public var ssh: SSHSettings?
    public var proxy: ProxySettings?
    /// `application_name`, shown in the server's activity. Nil means "PuggleDB" and the app's version ("PuggleDB 1.2.0").
    public var applicationName: String?
    /// Seconds to wait for each server, from connecting to signed in; nil means 15, 0 waits as long as it takes (as in
    /// PostgreSQL's own client), and less than 2 means 2.
    public var connectTimeoutSeconds: Int?
    /// `statement_timeout` for every statement, in seconds; nil or 0 means none.
    public var statementTimeoutSeconds: Int?
    /// `search_path` for new connections; nil means the server's.
    public var searchPath: String?
    /// Kerberos service name (`krbsrvname`); nil means "postgres".
    public var kerberosServiceName: String?
    /// The AWS region for IAM tokens; nil reads it from the host name (`….us-east-1.rds.amazonaws.com`).
    public var awsRegion: String?
    /// The AWS access key ID for IAM tokens (its secret is `ConnectionSecrets.password`); nil uses the environment's.
    public var awsAccessKeyID: String?
    /// PuggleDB changes nothing: transactions are read-only (`default_transaction_read_only`) and editing is off.
    public var isReadOnly: Bool
    public var lastConnectedAt: Date?
    /// Connection string parameters PuggleDB has no field for, kept as written (`keepalives_idle`, `options`…). The
    /// client uses `options` (added to the connection's own), `channel_binding` (disable, prefer or require) and
    /// `sslnegotiation=direct` (TLS from the first byte, PostgreSQL 17 and later); the others are only kept.
    public var extraParameters: [String: String]

    public init(id: ID = ID(UUID()), name: String = "", color: ConnectionColor = .blue, hosts: [PostgresHost] = [PostgresHost(host: "localhost")],
                targetSession: PostgresTargetSession = .any, database: String = "postgres", showsAllDatabases: Bool = true,
                hidesSystemObjects: Bool = true, username: String = "", auth: PostgresAuthMethod = .password, sslMode: PostgresSSLMode = .prefer,
                tls: TLSSettings = TLSSettings(), transport: Transport = .direct, ssh: SSHSettings? = nil, proxy: ProxySettings? = nil,
                applicationName: String? = nil, connectTimeoutSeconds: Int? = nil, statementTimeoutSeconds: Int? = nil, searchPath: String? = nil,
                kerberosServiceName: String? = nil, awsRegion: String? = nil, awsAccessKeyID: String? = nil, isReadOnly: Bool = false,
                lastConnectedAt: Date? = nil, extraParameters: [String: String] = [:]) {
        self.id = id
        self.name = name
        self.color = color
        self.hosts = hosts
        self.targetSession = targetSession
        self.database = database
        self.showsAllDatabases = showsAllDatabases
        self.hidesSystemObjects = hidesSystemObjects
        self.username = username
        self.auth = auth
        self.sslMode = sslMode
        self.tls = tls
        self.transport = transport
        self.ssh = ssh
        self.proxy = proxy
        self.applicationName = applicationName
        self.connectTimeoutSeconds = connectTimeoutSeconds
        self.statementTimeoutSeconds = statementTimeoutSeconds
        self.searchPath = searchPath
        self.kerberosServiceName = kerberosServiceName
        self.awsRegion = awsRegion
        self.awsAccessKeyID = awsAccessKeyID
        self.isReadOnly = isReadOnly
        self.lastConnectedAt = lastConnectedAt
        self.extraParameters = extraParameters
    }

    /// The database a connection opens first.
    public var initialDatabase: String { database.isEmpty ? "postgres" : database }

    /// "db.example.com:5432" (and "+2" for more hosts), for lists and titles.
    public var serverDescription: String {
        guard let first = hosts.first else { return "" }
        return first.displayString + (hosts.count > 1 ? " +\(hosts.count - 1)" : "")
    }

    /// A name for a connection that has none: "db.example.com/postgres".
    public var suggestedName: String {
        (hosts.first?.host ?? "PostgreSQL") + "/" + initialDatabase
    }

    public var usesSSH: Bool { transport == .ssh && ssh != nil }

    /// A copy with a new ID and " copy" added to the name, never connected.
    public func duplicate(id: ID) -> PostgresProfile {
        var copy = self
        copy.id = id
        copy.name = name.isEmpty ? "" : name + " copy"
        copy.lastConnectedAt = nil
        return copy
    }
}

/// A PostgreSQL connection's settings plus its secrets, for one connect or test. Never logged.
public struct PostgresConnectionRequest: Sendable {
    public var profile: PostgresProfile
    public var secrets: ConnectionSecrets

    public init(profile: PostgresProfile, secrets: ConnectionSecrets) {
        self.profile = profile
        self.secrets = secrets
    }
}

/// `postgresql://` and `postgres://` URIs, and PostgreSQL's `key=value` connection strings.
public enum PostgresConnectionString {
    /// Reads either form into settings (everything PuggleDB has a field for, the rest in `extraParameters`) and the
    /// password, if the string holds one. Throws `ConnectionStringError` with a sentence for a string that isn't one.
    ///
    /// A URI's user, password, hosts (`h1:5432,h2:5433`, IPv6 in brackets) and database are percent-decoded, and its
    /// query can name `host`, `port`, `user`, `password` and `dbname` again (the later one wins), as PostgreSQL reads them. Hosts
    /// without a port get 5432; a string without a host means localhost, and one without a database leaves `database`
    /// empty (so `postgres`). `options` gives up its `-c search_path=…` and whole-second `-c statement_timeout=…` to their
    /// fields and keeps the rest. Parameters that name files on the Mac (`sslrootcert`, `sslcert`, `sslkey`,
    /// `passfile`…) are kept in `extraParameters` but not used: the sandboxed app can't read them. `sslpassword` is
    /// refused, since a profile never holds a secret.
    public static func parse(_ text: String) throws -> (profile: PostgresProfile, password: String?) {
        try PGConnectionStringParser.parse(text)
    }

    /// The `postgresql://` URI for these settings, never with a password unless `password` is given. Ports other than
    /// 5432, the database when set, and parameters that differ from PostgreSQL's defaults are written; `extraParameters` come
    /// last, by name.
    public static func format(_ profile: PostgresProfile, password: String? = nil) -> String {
        PGConnectionStringFormatter.format(profile, password: password)
    }

    /// Whether `text` looks like a PostgreSQL connection string (a URI with either scheme, or `host=`/`dbname=` pairs),
    /// for pasting.
    public static func looksLikeConnectionString(_ text: String) -> Bool {
        PGConnectionStringParser.looksLikeConnectionString(text)
    }

    /// The parameters that name files on the Mac, which PuggleDB keeps in `extraParameters` but can't use.
    public static let fileParameters: Set<String> = ["sslrootcert", "sslcert", "sslkey", "sslcrl", "sslcrldir", "passfile", "servicefile", "service"]
}
