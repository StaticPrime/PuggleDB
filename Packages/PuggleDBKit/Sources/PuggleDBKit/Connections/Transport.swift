/// How the app reaches the hosts. A case a version doesn't know fails to decode, so a profile saved by a newer
/// version is kept as it is instead of connecting another way.
public enum Transport: String, Hashable, Sendable, Codable {
    case direct
    /// Through an SSH tunnel: `ConnectionProfile.ssh` says to which server, and the hosts are reached from there.
    case ssh
}

/// An SSH server to reach the hosts through, and how to sign in to it. Its password, private key and the key's
/// passphrase are secrets (`SecretKind.sshPassword`, `.sshPrivateKey`, `.sshPrivateKeyPassphrase`).
public struct SSHSettings: Hashable, Sendable, Codable {
    public enum AuthMethod: String, Hashable, Sendable, Codable, CaseIterable {
        case password
        /// A private key (OpenSSH, PEM or PKCS #8), with a passphrase when it's encrypted.
        case privateKey
    }

    public static let defaultPort = 22

    public var host: String
    public var port: Int
    public var username: String
    public var authMethod: AuthMethod
    /// The private key file's name, to show which key the keychain holds (the key itself is a secret).
    public var privateKeyFileName: String?

    public init(host: String = "", port: Int = defaultPort, username: String = "", authMethod: AuthMethod = .password,
                privateKeyFileName: String? = nil) {
        self.host = host
        self.port = port
        self.username = username
        self.authMethod = authMethod
        self.privateKeyFileName = privateKeyFileName
    }
}

/// A proxy the connections go through: SOCKS5, as connection strings' `proxyHost` options describe, or an HTTP
/// proxy's CONNECT. With an SSH tunnel, the proxy carries the connection to the SSH server. Its password is a secret
/// (`SecretKind.proxyPassword`).
public struct ProxySettings: Hashable, Sendable, Codable {
    public enum Kind: String, Hashable, Sendable, Codable, CaseIterable {
        case socks5
        case httpConnect
    }

    public var kind: Kind
    public var host: String
    public var port: Int
    /// Signs in to the proxy when it isn't empty (with `SecretKind.proxyPassword`).
    public var username: String

    public init(kind: Kind = .socks5, host: String = "", port: Int = 1080, username: String = "") {
        self.kind = kind
        self.host = host
        self.port = port
        self.username = username
    }
}

/// The kinds of secret a profile can have in the keychain, keyed by (profile ID, kind).
public enum SecretKind: String, Hashable, Sendable, Codable, CaseIterable {
    /// The SCRAM or LDAP password, or for AWS sign-in the secret access key.
    case password
    /// The TLS client certificate and its private key, as a PKCS #12 (.p12) file's bytes.
    case clientCertificate
    /// The password that opens the client certificate.
    case clientCertificatePassword
    /// The SSH server's password.
    case sshPassword
    /// The SSH private key file's bytes.
    case sshPrivateKey
    /// The passphrase that opens the SSH private key.
    case sshPrivateKeyPassphrase
    /// The proxy's password.
    case proxyPassword
    /// An AWS session token, for temporary AWS credentials.
    case awsSessionToken
    /// The password Redis sentinels ask for.
    case sentinelPassword
    /// A client secret: a Microsoft Entra ID service principal’s, or a Snowflake connection’s OAuth client’s.
    case clientSecret
    /// An AWS secret access key, for an Amazon Aurora MySQL connection’s AWS settings.
    case awsSecretAccessKey
    /// The private key a key-pair sign-in signs with (a Snowflake user’s RSA key), as the key file’s bytes.
    case privateKey
    /// The passphrase that opens `privateKey` when it’s encrypted.
    case privateKeyPassphrase
    /// A programmatic access token, signed in with in place of a password (Snowflake’s).
    case programmaticAccessToken
    /// The token a server gives to skip the second factor of a password sign-in with MFA for a while (Snowflake’s MFA
    /// token), kept only when the server gives it.
    case mfaToken
    /// The token a server gives to skip the browser on the next single sign-on (Snowflake’s ID token), kept only when the
    /// server gives it.
    case idToken
    /// An OAuth refresh token, for a new access token without signing in again, kept only when the server gives it.
    case oauthRefreshToken
}
