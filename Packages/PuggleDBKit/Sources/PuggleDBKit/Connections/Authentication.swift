/// How a profile authenticates. The password and the client certificate aren't here: they're secrets
/// (`SecretKind`).
public struct Authentication: Hashable, Sendable, Codable {
    /// The mechanisms PuggleDB can sign in with. Kerberos, AWS and OIDC aren't supported.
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

        /// The `authMechanism` value, or nil when the connection string leaves it out.
        public var connectionStringValue: String? {
            switch self {
            case .none, .automatic: nil
            case .scramSHA1, .scramSHA256, .x509, .plain: rawValue
            }
        }

        /// Whether a user name must be given. X.509 takes it from the certificate when it's left out.
        public var requiresUsername: Bool {
            switch self {
            case .none, .x509: false
            case .automatic, .scramSHA1, .scramSHA256, .plain: true
            }
        }

        /// Whether the mechanism signs in with a password (`SecretKind.password`).
        public var usesPassword: Bool {
            switch self {
            case .none, .x509: false
            case .automatic, .scramSHA1, .scramSHA256, .plain: true
            }
        }

        /// X.509 and LDAP users live outside MongoDB, in the `$external` database.
        public var usesExternalSource: Bool {
            self == .x509 || self == .plain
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

    public init(mechanism: Mechanism = .none, username: String = "", source: String? = nil) {
        self.mechanism = mechanism
        self.username = username
        self.source = source
    }

    public var requiresCredentials: Bool { mechanism != .none }

    /// The database to authenticate against: `$external` for X.509 and LDAP; otherwise the
    /// profile's `authSource`, then a DNS TXT record's, then the connection string's database,
    /// then `admin`.
    public func resolvedSource(txtAuthSource: String? = nil, defaultDatabase: String?) -> String {
        if mechanism.usesExternalSource { return Self.externalSource }
        return source ?? txtAuthSource ?? defaultDatabase ?? Self.defaultSource
    }
}
