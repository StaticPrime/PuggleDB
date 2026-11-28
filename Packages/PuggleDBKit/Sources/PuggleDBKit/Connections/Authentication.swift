/// How a profile authenticates. The password and the client certificate aren't here: they're secrets
/// (`SecretKind`).
public struct Authentication: Hashable, Sendable, Codable {
    /// The mechanisms PuggleDB can sign in with.
    public enum Mechanism: String, Hashable, Sendable, Codable, CaseIterable {
        case none
        /// Negotiated with the server: SCRAM-SHA-256 when it offers it for the user, else SCRAM-SHA-1.
        case automatic
        case scramSHA1 = "SCRAM-SHA-1"
        case scramSHA256 = "SCRAM-SHA-256"
        /// The TLS client certificate is the credential; the user is the certificate's subject.
        case x509 = "MONGODB-X509"
        /// A user name and password checked by an LDAP server.
        case plain = "PLAIN"
        /// Kerberos: a ticket from the Mac's own Kerberos sign-in (`kinit`, or Ticket Viewer), for the user principal.
        case gssapi = "GSSAPI"
        /// AWS IAM credentials: the access key ID as the user name, the secret access key as the password, and a
        /// session token for temporary credentials (`SecretKind.awsSessionToken`).
        case aws = "MONGODB-AWS"
        /// OpenID Connect: signing in with the deployment's identity provider in the browser.
        case oidc = "MONGODB-OIDC"

        /// The `authMechanism` value, or nil when the connection string leaves it out.
        public var connectionStringValue: String? {
            switch self {
            case .none, .automatic: nil
            case .scramSHA1, .scramSHA256, .x509, .plain, .gssapi, .aws, .oidc: rawValue
            }
        }

        /// Whether a user name must be given. X.509 takes it from the certificate when it's left out.
        public var requiresUsername: Bool {
            switch self {
            case .none, .x509, .aws, .oidc: false
            case .automatic, .scramSHA1, .scramSHA256, .plain, .gssapi: true
            }
        }

        /// Whether the mechanism signs in with a password (`SecretKind.password`).
        public var usesPassword: Bool {
            switch self {
            case .none, .x509, .gssapi, .oidc: false
            case .automatic, .scramSHA1, .scramSHA256, .plain, .aws: true
            }
        }

        /// X.509, LDAP, Kerberos, AWS and OIDC users live outside MongoDB, in the `$external` database.
        public var usesExternalSource: Bool {
            switch self {
            case .x509, .plain, .gssapi, .aws, .oidc: true
            case .none, .automatic, .scramSHA1, .scramSHA256: false
            }
        }
    }

    public static let defaultSource = "admin"
    /// Where X.509 and LDAP users are authenticated.
    public static let externalSource = "$external"

    public var mechanism: Mechanism
    /// Kept when the mechanism is `.none`, so switching mechanisms in the editor loses nothing.
    public var username: String
    /// The auth database; nil means the default chain (`resolvedSource`).
    public var source: String?
    /// The mechanism's properties, as connection strings' `authMechanismProperties` name them, without secrets:
    /// Kerberos' `SERVICE_NAME`, `SERVICE_REALM`, `CANONICALIZE_HOST_NAME` and `SERVICE_HOST`; OIDC's `ENVIRONMENT`,
    /// `TOKEN_RESOURCE` and `ALLOWED_HOSTS`. Kept when the mechanism changes.
    public var properties: [String: String]

    public init(mechanism: Mechanism = .none, username: String = "", source: String? = nil, properties: [String: String] = [:]) {
        self.mechanism = mechanism
        self.username = username
        self.source = source
        self.properties = properties
    }

    private enum CodingKeys: String, CodingKey {
        case mechanism, username, source, properties
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mechanism = try container.decode(Mechanism.self, forKey: .mechanism)
        username = try container.decodeIfPresent(String.self, forKey: .username) ?? ""
        source = try container.decodeIfPresent(String.self, forKey: .source)
        properties = try container.decodeIfPresent([String: String].self, forKey: .properties) ?? [:]
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mechanism, forKey: .mechanism)
        try container.encode(username, forKey: .username)
        try container.encodeIfPresent(source, forKey: .source)
        if !properties.isEmpty { try container.encode(properties, forKey: .properties) }
    }

    public var requiresCredentials: Bool { mechanism != .none }

    /// The database to authenticate against: `$external` for X.509, LDAP, Kerberos, AWS and OIDC; otherwise the
    /// profile's `authSource`, then a DNS TXT record's, then the connection string's database,
    /// then `admin`.
    public func resolvedSource(txtAuthSource: String? = nil, defaultDatabase: String?) -> String {
        if mechanism.usesExternalSource { return Self.externalSource }
        return source ?? txtAuthSource ?? defaultDatabase ?? Self.defaultSource
    }
}
