import Foundation

/// Where a connection's AWS keys come from: an access key, the environment, a named profile in the AWS folder, IAM
/// Identity Center, a SAML or OpenID Connect sign-in in the browser, or (for DynamoDB local only) a placeholder key.
/// Secrets are never here: they're keychain items (`ConnectionSecrets`) under the connection's ID.
///
/// Kept as `{ "kind": "accessKey", "accessKeyID": "AKIA…" }`, `{ "kind": "environment" }`,
/// `{ "kind": "profile", "name": "analytics" }` (exactly as `RedshiftAWSCredentialSource` keeps those three),
/// `{ "kind": "identityCenter", "identityCenter": { … } }`, `{ "kind": "saml", "saml": { … } }`,
/// `{ "kind": "oidc", "oidc": { … } }` and `{ "kind": "local", "accessKeyID": "local" }`. A kind this version doesn't
/// know reads as an empty access key, so the connection is still there to fix.
public enum AWSKeySource: Hashable, Sendable {
    /// An access key: its ID here, and its secret access key (with a session token for temporary keys) in the keychain
    /// as `ConnectionSecrets.awsSecretAccessKey` and `.awsSessionToken`.
    case accessKey(accessKeyID: String)
    /// The environment's `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and `AWS_SESSION_TOKEN`, read again each time
    /// they're needed; a Mac app sees them only when it's opened from Terminal with them set.
    case environment
    /// A named profile in the AWS folder's config and credentials files, from the folder the person allowed PuggleDB
    /// to read.
    case profile(name: String)
    /// A sign-in to IAM Identity Center in the browser, then a role's keys for an account.
    case identityCenter(AWSIdentityCenterSettings)
    /// A SAML identity provider's sign-in in the browser, then AssumeRoleWithSAML.
    case saml(AWSSAMLFederationSettings)
    /// An OpenID Connect identity provider's sign-in in the browser, then AssumeRoleWithWebIdentity.
    case webIdentity(AWSWebIdentitySettings)
    /// DynamoDB local's placeholder key: letters and digits only, which name DynamoDB local's database file. It signs
    /// with a fixed secret and never reaches AWS.
    case localPlaceholder(accessKeyID: String)

    /// The placeholder key's ID when none is given.
    public static let defaultLocalAccessKeyID = "local"

    /// What the editor calls it: "Access Key", "AWS Profile", "IAM Identity Center".
    public var displayName: String {
        switch self {
        case .accessKey: "Access Key"
        case .environment: "Environment Variables"
        case .profile: "AWS Profile"
        case .identityCenter: "IAM Identity Center"
        case .saml: "SAML Single Sign-On"
        case .webIdentity: "OpenID Connect Single Sign-On"
        case .localPlaceholder: "DynamoDB Local Placeholder Key"
        }
    }

    /// The secrets it keeps in the keychain: the secret access key and session token for an access key, the refresh
    /// token for IAM Identity Center, and the client secret and refresh token for OpenID Connect.
    public var secretKinds: [SecretKind] {
        switch self {
        case .accessKey: [.awsSecretAccessKey, .awsSessionToken]
        case .identityCenter: [.oauthRefreshToken]
        case .webIdentity: [.clientSecret, .oauthRefreshToken]
        case .environment, .profile, .saml, .localPlaceholder: []
        }
    }

    /// Whether getting keys may need the person: the browser.
    public var needsPerson: Bool {
        switch self {
        case .identityCenter, .saml, .webIdentity: true
        case .accessKey, .environment, .profile, .localPlaceholder: false
        }
    }
}

extension AWSKeySource: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, accessKeyID, name, identityCenter, saml, oidc
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decodeIfPresent(String.self, forKey: .kind) ?? ""
        switch kind {
        case "accessKey": self = .accessKey(accessKeyID: try container.decodeIfPresent(String.self, forKey: .accessKeyID) ?? "")
        case "environment": self = .environment
        case "profile": self = .profile(name: try container.decodeIfPresent(String.self, forKey: .name) ?? "")
        case "identityCenter":
            self = .identityCenter(try container.decodeIfPresent(AWSIdentityCenterSettings.self, forKey: .identityCenter) ?? AWSIdentityCenterSettings())
        case "saml": self = .saml(try container.decodeIfPresent(AWSSAMLFederationSettings.self, forKey: .saml) ?? AWSSAMLFederationSettings())
        case "oidc": self = .webIdentity(try container.decodeIfPresent(AWSWebIdentitySettings.self, forKey: .oidc) ?? AWSWebIdentitySettings())
        case "local":
            self = .localPlaceholder(accessKeyID: try container.decodeIfPresent(String.self, forKey: .accessKeyID) ?? Self.defaultLocalAccessKeyID)
        default: self = .accessKey(accessKeyID: "")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .accessKey(let accessKeyID):
            try container.encode("accessKey", forKey: .kind)
            try container.encode(accessKeyID, forKey: .accessKeyID)
        case .environment:
            try container.encode("environment", forKey: .kind)
        case .profile(let name):
            try container.encode("profile", forKey: .kind)
            try container.encode(name, forKey: .name)
        case .identityCenter(let settings):
            try container.encode("identityCenter", forKey: .kind)
            try container.encode(settings, forKey: .identityCenter)
        case .saml(let settings):
            try container.encode("saml", forKey: .kind)
            try container.encode(settings, forKey: .saml)
        case .webIdentity(let settings):
            try container.encode("oidc", forKey: .kind)
            try container.encode(settings, forKey: .oidc)
        case .localPlaceholder(let accessKeyID):
            try container.encode("local", forKey: .kind)
            try container.encode(accessKeyID, forKey: .accessKeyID)
        }
    }
}

// MARK: Browser sign-ins

/// The defaults the browser sign-ins share.
public enum AWSBrowserSignInDefaults {
    /// The port of 127.0.0.1 the browser comes back to.
    public static let listenPort = 7890
    /// How long the browser may take, in seconds.
    public static let responseTimeoutSeconds = 120
}

/// A sign-in to IAM Identity Center: its start URL (or a trusted issuer's URL) and region, then the account and role
/// whose keys PuggleDB takes. The refresh token it gets is kept as `ConnectionSecrets.oauthRefreshToken`.
public struct AWSIdentityCenterSettings: Hashable, Sendable, Codable {
    /// The AWS access portal's start URL ("https://example.awsapps.com/start") or the issuer URL.
    public var startURL: String
    /// The region IAM Identity Center is in.
    public var region: String
    /// The AWS account whose role to take on; empty to choose at sign-in.
    public var accountID: String
    /// The permission set's role; empty to choose at sign-in.
    public var roleName: String
    /// The name PuggleDB registers itself under with IAM Identity Center.
    public var clientDisplayName: String
    /// The port of 127.0.0.1 the browser comes back to.
    public var listenPort: Int
    /// How long the browser may take, in seconds.
    public var responseTimeoutSeconds: Int

    public init(startURL: String = "", region: String = "", accountID: String = "", roleName: String = "", clientDisplayName: String = "",
                listenPort: Int = AWSBrowserSignInDefaults.listenPort, responseTimeoutSeconds: Int = AWSBrowserSignInDefaults.responseTimeoutSeconds) {
        self.startURL = startURL
        self.region = region
        self.accountID = accountID
        self.roleName = roleName
        self.clientDisplayName = clientDisplayName
        self.listenPort = listenPort
        self.responseTimeoutSeconds = responseTimeoutSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case startURL, region, accountID, roleName, clientDisplayName, listenPort, responseTimeoutSeconds
    }

    /// Fields missing from older files decode with their defaults.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AWSIdentityCenterSettings()
        startURL = try container.decodeIfPresent(String.self, forKey: .startURL) ?? defaults.startURL
        region = try container.decodeIfPresent(String.self, forKey: .region) ?? defaults.region
        accountID = try container.decodeIfPresent(String.self, forKey: .accountID) ?? defaults.accountID
        roleName = try container.decodeIfPresent(String.self, forKey: .roleName) ?? defaults.roleName
        clientDisplayName = try container.decodeIfPresent(String.self, forKey: .clientDisplayName) ?? defaults.clientDisplayName
        listenPort = try container.decodeIfPresent(Int.self, forKey: .listenPort) ?? defaults.listenPort
        responseTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .responseTimeoutSeconds) ?? defaults.responseTimeoutSeconds
    }
}

/// A SAML identity provider's sign-in in the browser, whose response names the IAM roles PuggleDB may take on with
/// AssumeRoleWithSAML.
public struct AWSSAMLFederationSettings: Hashable, Sendable, Codable {
    /// The default path of 127.0.0.1 the identity provider posts its response to.
    public static let defaultListenPath = "/saml/"

    /// The identity provider's sign-in page for the AWS application.
    public var loginURL: String
    /// The role to take on when the response offers several ("arn:aws:iam::123456789012:role/Analyst"); empty to
    /// choose at sign-in.
    public var preferredRole: String
    /// The port of 127.0.0.1 the identity provider posts to.
    public var listenPort: Int
    /// The path it posts to; it must match the identity provider application's sign-on URL.
    public var listenPath: String
    /// How long the browser may take, in seconds.
    public var responseTimeoutSeconds: Int
    /// How long the role's keys last, in seconds; nil for AWS's default (an hour).
    public var durationSeconds: Int?

    public init(loginURL: String = "", preferredRole: String = "", listenPort: Int = AWSBrowserSignInDefaults.listenPort,
                listenPath: String = Self.defaultListenPath, responseTimeoutSeconds: Int = AWSBrowserSignInDefaults.responseTimeoutSeconds,
                durationSeconds: Int? = nil) {
        self.loginURL = loginURL
        self.preferredRole = preferredRole
        self.listenPort = listenPort
        self.listenPath = listenPath
        self.responseTimeoutSeconds = responseTimeoutSeconds
        self.durationSeconds = durationSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case loginURL, preferredRole, listenPort, listenPath, responseTimeoutSeconds, durationSeconds
    }

    /// Fields missing from older files decode with their defaults.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AWSSAMLFederationSettings()
        loginURL = try container.decodeIfPresent(String.self, forKey: .loginURL) ?? defaults.loginURL
        preferredRole = try container.decodeIfPresent(String.self, forKey: .preferredRole) ?? defaults.preferredRole
        listenPort = try container.decodeIfPresent(Int.self, forKey: .listenPort) ?? defaults.listenPort
        listenPath = try container.decodeIfPresent(String.self, forKey: .listenPath) ?? defaults.listenPath
        responseTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .responseTimeoutSeconds) ?? defaults.responseTimeoutSeconds
        durationSeconds = try container.decodeIfPresent(Int.self, forKey: .durationSeconds)
    }
}

/// An OpenID Connect identity provider's sign-in in the browser, whose ID token PuggleDB trades for an IAM role's keys
/// with AssumeRoleWithWebIdentity. Its client secret and refresh token are kept as `ConnectionSecrets.clientSecret` and
/// `.oauthRefreshToken`.
public struct AWSWebIdentitySettings: Hashable, Sendable, Codable {
    /// The identity provider's issuer URL, whose discovery document names the endpoints below when they're empty.
    public var issuerURL: String
    public var authorizationURL: String
    public var tokenURL: String
    public var clientID: String
    /// The scopes asked for ("openid offline_access"); empty for "openid".
    public var scope: String
    /// The IAM role to take on.
    public var roleARN: String
    /// The role session's name; empty for one PuggleDB makes.
    public var roleSessionName: String
    /// The port of 127.0.0.1 the browser comes back to.
    public var listenPort: Int
    /// How long the browser may take, in seconds.
    public var responseTimeoutSeconds: Int
    /// How long the role's keys last, in seconds; nil for AWS's default (an hour).
    public var durationSeconds: Int?

    public init(issuerURL: String = "", authorizationURL: String = "", tokenURL: String = "", clientID: String = "", scope: String = "",
                roleARN: String = "", roleSessionName: String = "", listenPort: Int = AWSBrowserSignInDefaults.listenPort,
                responseTimeoutSeconds: Int = AWSBrowserSignInDefaults.responseTimeoutSeconds, durationSeconds: Int? = nil) {
        self.issuerURL = issuerURL
        self.authorizationURL = authorizationURL
        self.tokenURL = tokenURL
        self.clientID = clientID
        self.scope = scope
        self.roleARN = roleARN
        self.roleSessionName = roleSessionName
        self.listenPort = listenPort
        self.responseTimeoutSeconds = responseTimeoutSeconds
        self.durationSeconds = durationSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case issuerURL, authorizationURL, tokenURL, clientID, scope, roleARN, roleSessionName, listenPort, responseTimeoutSeconds, durationSeconds
    }

    /// Fields missing from older files decode with their defaults.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AWSWebIdentitySettings()
        issuerURL = try container.decodeIfPresent(String.self, forKey: .issuerURL) ?? defaults.issuerURL
        authorizationURL = try container.decodeIfPresent(String.self, forKey: .authorizationURL) ?? defaults.authorizationURL
        tokenURL = try container.decodeIfPresent(String.self, forKey: .tokenURL) ?? defaults.tokenURL
        clientID = try container.decodeIfPresent(String.self, forKey: .clientID) ?? defaults.clientID
        scope = try container.decodeIfPresent(String.self, forKey: .scope) ?? defaults.scope
        roleARN = try container.decodeIfPresent(String.self, forKey: .roleARN) ?? defaults.roleARN
        roleSessionName = try container.decodeIfPresent(String.self, forKey: .roleSessionName) ?? defaults.roleSessionName
        listenPort = try container.decodeIfPresent(Int.self, forKey: .listenPort) ?? defaults.listenPort
        responseTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .responseTimeoutSeconds) ?? defaults.responseTimeoutSeconds
        durationSeconds = try container.decodeIfPresent(Int.self, forKey: .durationSeconds)
    }
}
