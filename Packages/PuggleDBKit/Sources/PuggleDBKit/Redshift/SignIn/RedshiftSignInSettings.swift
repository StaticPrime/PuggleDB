import Foundation

// MARK: Single sign-on in the browser

/// A single sign-on in the browser: SAML or OpenID Connect federation through IAM, or IAM Identity Center. Only the
/// fields `kind` uses count; the others are kept, so switching back finds them as they were.
///
/// Secrets are never here. An OpenID Connect client's secret, when the identity provider gave it one, is
/// `ConnectionSecrets.clientSecret`. A refresh token the identity provider or IAM Identity Center gives is kept as
/// `ConnectionSecrets.oauthRefreshToken` (for IAM Identity Center, with the client registration it belongs to), and
/// skips the browser until it stops working. Access tokens, ID tokens, a role's temporary credentials and the database
/// password they get are kept only in memory, until shortly before they expire.
public struct RedshiftSSOSettings: Hashable, Sendable, Codable {
    /// The port of 127.0.0.1 the browser comes back to unless the connection says otherwise: Redshift's usual one.
    public static let defaultListenPort = 7890
    /// How long the browser may take unless the connection says otherwise, in seconds.
    public static let defaultResponseTimeoutSeconds = 120
    /// The shortest wait for the browser the connection may set, in seconds.
    public static let minimumResponseTimeoutSeconds = 10
    /// How long a temporary database password lasts unless the connection says otherwise, in seconds (900 to 3600).
    public static let defaultDurationSeconds = 900
    /// The name PuggleDB registers itself with in IAM Identity Center when the connection gives none.
    public static let defaultClientDisplayName = "PuggleDB"

    /// How a single sign-on in the browser reaches Amazon Redshift.
    public enum Kind: String, Hashable, Sendable, Codable, CaseIterable {
        /// SAML 2.0 federation through IAM: the identity provider's sign-in page posts a SAML response back to
        /// PuggleDB, AWS STS turns it into an IAM role's temporary credentials (AssumeRoleWithSAML), and those get the
        /// database user a temporary password (GetClusterCredentials, or GetCredentials for a Serverless workgroup).
        case saml
        /// OpenID Connect federation through IAM: the identity provider signs the person in with an authorization code
        /// and PKCE, AWS STS turns its ID token into an IAM role's temporary credentials (AssumeRoleWithWebIdentity),
        /// and those get the database user a temporary password.
        case oidc
        /// IAM Identity Center: PuggleDB registers itself with the instance, the person signs in with an authorization
        /// code and PKCE, and Redshift takes IAM Identity Center's access token itself.
        case identityCenter

        /// What the editor calls it: "SAML", "OpenID Connect".
        public var displayName: String {
            switch self {
            case .saml: "SAML"
            case .oidc: "OpenID Connect"
            case .identityCenter: "IAM Identity Center"
            }
        }
    }

    public var kind: Kind

    // MARK: SAML

    /// The identity provider's sign-in address for its AWS app: where the browser goes first.
    public var loginURL: String
    /// The IAM role to sign in with when the identity provider offers several, by ARN (or by name, when only one of
    /// them has it); empty asks which.
    public var preferredRole: String

    // MARK: OpenID Connect and IAM Identity Center

    /// OpenID Connect: the identity provider's issuer ("https://login.example.com"), whose discovery document
    /// (`/.well-known/openid-configuration`) names its endpoints. IAM Identity Center: the instance's issuer URL
    /// ("https://identitycenter.amazonaws.com/ssoins-…"), shown in its settings.
    public var issuerURL: String

    // MARK: OpenID Connect

    /// The authorization endpoint, when the issuer has no discovery document; empty asks the issuer.
    public var authorizationURL: String
    /// The token endpoint, when the issuer has no discovery document; empty asks the issuer.
    public var tokenURL: String
    /// The client ID the identity provider gave PuggleDB's sign-in.
    public var clientID: String
    /// The scopes asked for, separated by spaces; empty asks for `openid email profile offline_access`.
    public var scope: String
    /// The IAM role AssumeRoleWithWebIdentity assumes, by ARN.
    public var roleARN: String
    /// The role session's name; empty uses the person's email address or user name from the ID token.
    public var roleSessionName: String

    // MARK: IAM Identity Center

    /// The region of the IAM Identity Center instance: "us-east-1"; empty uses the cluster's or workgroup's.
    public var region: String
    /// IAM Identity Center's namespace in Redshift (`identity_namespace`); empty uses the one Redshift has.
    public var identityNamespace: String
    /// The name PuggleDB registers itself with in IAM Identity Center (`idc_client_display_name`); empty uses
    /// "PuggleDB".
    public var clientDisplayName: String

    // MARK: The database user (SAML and OpenID Connect)

    /// The database groups the user joins for the session; empty joins the ones the identity provider names (SAML's
    /// `DbGroups`).
    public var dbGroups: [String]
    /// Whether GetClusterCredentials creates a database user that doesn't exist yet; nil does as the identity provider
    /// says (SAML's `AutoCreate`), else doesn't.
    public var autoCreate: Bool?
    /// Whether the groups the identity provider names are lowercased.
    public var forceLowercase: Bool
    /// Whether the identity provider's database user (SAML's `DbUser`) wins over the connection's user. The identity
    /// provider can also say so itself (`AllowDbUserOverride`).
    public var prefersIdentityProviderUser: Bool
    /// How long the temporary database password lasts, in seconds: 900 to 3600.
    public var durationSeconds: Int

    // MARK: The browser

    /// The port of 127.0.0.1 the browser comes back to. SAML's identity provider posts to
    /// `http://localhost:<port>/redshift/`; OpenID Connect comes back there too; IAM Identity Center comes back to
    /// `http://127.0.0.1:<port>`.
    public var listenPort: Int
    /// How long the browser may take, in seconds: at least 10.
    public var responseTimeoutSeconds: Int

    public init(kind: Kind = .saml, loginURL: String = "", preferredRole: String = "", issuerURL: String = "", authorizationURL: String = "",
                tokenURL: String = "", clientID: String = "", scope: String = "", roleARN: String = "", roleSessionName: String = "", region: String = "",
                identityNamespace: String = "", clientDisplayName: String = "", dbGroups: [String] = [], autoCreate: Bool? = nil,
                forceLowercase: Bool = false, prefersIdentityProviderUser: Bool = false, durationSeconds: Int = Self.defaultDurationSeconds,
                listenPort: Int = Self.defaultListenPort, responseTimeoutSeconds: Int = Self.defaultResponseTimeoutSeconds) {
        self.kind = kind
        self.loginURL = loginURL
        self.preferredRole = preferredRole
        self.issuerURL = issuerURL
        self.authorizationURL = authorizationURL
        self.tokenURL = tokenURL
        self.clientID = clientID
        self.scope = scope
        self.roleARN = roleARN
        self.roleSessionName = roleSessionName
        self.region = region
        self.identityNamespace = identityNamespace
        self.clientDisplayName = clientDisplayName
        self.dbGroups = dbGroups
        self.autoCreate = autoCreate
        self.forceLowercase = forceLowercase
        self.prefersIdentityProviderUser = prefersIdentityProviderUser
        self.durationSeconds = durationSeconds
        self.listenPort = listenPort
        self.responseTimeoutSeconds = responseTimeoutSeconds
    }

    /// What the editor and lists call it: "Single Sign-On (SAML)".
    public var displayName: String { "Single Sign-On (\(kind.displayName))" }

    /// Whether the sign-in gets a temporary database password through IAM (SAML and OpenID Connect), rather than a
    /// token Redshift reads itself (IAM Identity Center).
    public var signsInThroughIAM: Bool { kind != .identityCenter }

    /// The secrets it signs in with or keeps.
    public var secretKinds: [SecretKind] {
        kind == .oidc ? [.clientSecret, .oauthRefreshToken] : kind == .identityCenter ? [.oauthRefreshToken] : []
    }

    private enum CodingKeys: String, CodingKey {
        case kind, loginURL, preferredRole, issuerURL, authorizationURL, tokenURL, clientID, scope, roleARN, roleSessionName, region,
             identityNamespace, clientDisplayName, dbGroups, autoCreate, forceLowercase, prefersIdentityProviderUser, durationSeconds, listenPort,
             responseTimeoutSeconds
    }

    /// Fields missing from older files decode with their defaults.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decodeIfPresent(Kind.self, forKey: .kind) ?? .saml
        loginURL = try container.decodeIfPresent(String.self, forKey: .loginURL) ?? ""
        preferredRole = try container.decodeIfPresent(String.self, forKey: .preferredRole) ?? ""
        issuerURL = try container.decodeIfPresent(String.self, forKey: .issuerURL) ?? ""
        authorizationURL = try container.decodeIfPresent(String.self, forKey: .authorizationURL) ?? ""
        tokenURL = try container.decodeIfPresent(String.self, forKey: .tokenURL) ?? ""
        clientID = try container.decodeIfPresent(String.self, forKey: .clientID) ?? ""
        scope = try container.decodeIfPresent(String.self, forKey: .scope) ?? ""
        roleARN = try container.decodeIfPresent(String.self, forKey: .roleARN) ?? ""
        roleSessionName = try container.decodeIfPresent(String.self, forKey: .roleSessionName) ?? ""
        region = try container.decodeIfPresent(String.self, forKey: .region) ?? ""
        identityNamespace = try container.decodeIfPresent(String.self, forKey: .identityNamespace) ?? ""
        clientDisplayName = try container.decodeIfPresent(String.self, forKey: .clientDisplayName) ?? ""
        dbGroups = try container.decodeIfPresent([String].self, forKey: .dbGroups) ?? []
        autoCreate = try container.decodeIfPresent(Bool.self, forKey: .autoCreate)
        forceLowercase = try container.decodeIfPresent(Bool.self, forKey: .forceLowercase) ?? false
        prefersIdentityProviderUser = try container.decodeIfPresent(Bool.self, forKey: .prefersIdentityProviderUser) ?? false
        durationSeconds = try container.decodeIfPresent(Int.self, forKey: .durationSeconds) ?? Self.defaultDurationSeconds
        listenPort = try container.decodeIfPresent(Int.self, forKey: .listenPort) ?? Self.defaultListenPort
        responseTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .responseTimeoutSeconds) ?? Self.defaultResponseTimeoutSeconds
    }
}

// MARK: Identity-provider tokens

/// Where an identity provider's token for Redshift's native identity provider integration comes from.
public enum RedshiftTokenSource: String, Hashable, Sendable, Codable, CaseIterable {
    /// A sign-in to Microsoft Entra ID in the browser, with an authorization code and PKCE.
    case browser
    /// A token the person pastes; PuggleDB keeps it only until it quits.
    case pasted

    /// What the editor calls it.
    public var displayName: String {
        switch self {
        case .browser: "Microsoft Entra ID in the Browser"
        case .pasted: "Pasted Token"
        }
    }
}

/// What a pasted token is, which says how Redshift reads it.
public enum RedshiftPastedTokenKind: String, Hashable, Sendable, Codable, CaseIterable {
    /// A JSON Web Token from the identity provider registered in Redshift (`CREATE IDENTITY PROVIDER … TYPE azure`).
    case identityProviderJWT
    /// An access token IAM Identity Center gave.
    case identityCenterAccessToken
    /// A JSON Web Token from an identity provider that IAM Identity Center trusts as a token issuer.
    case identityCenterJWT

    /// What the editor calls it.
    public var displayName: String {
        switch self {
        case .identityProviderJWT: "Identity Provider’s Token (JWT)"
        case .identityCenterAccessToken: "IAM Identity Center Access Token"
        case .identityCenterJWT: "Token from an IAM Identity Center Trusted Issuer"
        }
    }

    /// Whether Redshift reads it through IAM Identity Center (`idp_type` AwsIdc) rather than its own identity provider.
    public var isIdentityCenter: Bool { self != .identityProviderJWT }
}

/// An identity provider's token through Redshift's native identity provider integration: one Microsoft Entra ID gives
/// after a sign-in in the browser, or one the person pastes. Only the fields `source` uses count.
///
/// Secrets are never here. A pasted token lives only in memory (`RedshiftPastedTokens`). A client secret, when the
/// identity provider's app has one, is `ConnectionSecrets.clientSecret`; a refresh token Microsoft Entra ID gives is
/// kept as `ConnectionSecrets.oauthRefreshToken` and skips the browser until it stops working. The access token is kept
/// only in memory, until shortly before it expires.
public struct RedshiftTokenSettings: Hashable, Sendable, Codable {
    /// Where Microsoft Entra ID signs people in, unless the connection names a national cloud's address.
    public static let defaultAuthority = "https://login.microsoftonline.com"

    public var source: RedshiftTokenSource
    /// What a pasted token is.
    public var pastedKind: RedshiftPastedTokenKind
    /// The identity provider's name in Redshift, as `CREATE IDENTITY PROVIDER` made it (`provider_name`); for
    /// Microsoft Entra ID's tokens.
    public var providerName: String
    /// IAM Identity Center's namespace in Redshift (`identity_namespace`), for its tokens; empty uses the one Redshift
    /// has.
    public var identityNamespace: String

    // MARK: Microsoft Entra ID in the browser

    /// The directory (tenant) ID of the organization's Microsoft Entra ID.
    public var tenantID: String
    /// The application (client) ID of the app registered for Redshift.
    public var clientID: String
    /// The scope asked for, the app's API scope as Redshift's identity provider expects it: "api://<client ID>/…".
    public var scope: String
    /// Where Microsoft Entra ID signs people in: "https://login.microsoftonline.com", or a national cloud's address.
    public var authority: String
    /// The port of 127.0.0.1 the browser comes back to, at `http://localhost:<port>/redshift/`.
    public var listenPort: Int
    /// How long the browser may take, in seconds: at least 10.
    public var responseTimeoutSeconds: Int

    public init(source: RedshiftTokenSource = .browser, pastedKind: RedshiftPastedTokenKind = .identityProviderJWT, providerName: String = "",
                identityNamespace: String = "", tenantID: String = "", clientID: String = "", scope: String = "", authority: String = Self.defaultAuthority,
                listenPort: Int = RedshiftSSOSettings.defaultListenPort, responseTimeoutSeconds: Int = RedshiftSSOSettings.defaultResponseTimeoutSeconds) {
        self.source = source
        self.pastedKind = pastedKind
        self.providerName = providerName
        self.identityNamespace = identityNamespace
        self.tenantID = tenantID
        self.clientID = clientID
        self.scope = scope
        self.authority = authority
        self.listenPort = listenPort
        self.responseTimeoutSeconds = responseTimeoutSeconds
    }

    /// What the editor and lists call it: "Identity Provider Token (Pasted Token)".
    public var displayName: String { "Identity Provider Token (\(source.displayName))" }

    /// The secrets it signs in with or keeps; a pasted token is never one.
    public var secretKinds: [SecretKind] { source == .browser ? [.clientSecret, .oauthRefreshToken] : [] }

    private enum CodingKeys: String, CodingKey {
        case source, pastedKind, providerName, identityNamespace, tenantID, clientID, scope, authority, listenPort, responseTimeoutSeconds
    }

    /// Fields missing from older files decode with their defaults.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        source = try container.decodeIfPresent(RedshiftTokenSource.self, forKey: .source) ?? .browser
        pastedKind = try container.decodeIfPresent(RedshiftPastedTokenKind.self, forKey: .pastedKind) ?? .identityProviderJWT
        providerName = try container.decodeIfPresent(String.self, forKey: .providerName) ?? ""
        identityNamespace = try container.decodeIfPresent(String.self, forKey: .identityNamespace) ?? ""
        tenantID = try container.decodeIfPresent(String.self, forKey: .tenantID) ?? ""
        clientID = try container.decodeIfPresent(String.self, forKey: .clientID) ?? ""
        scope = try container.decodeIfPresent(String.self, forKey: .scope) ?? ""
        authority = try container.decodeIfPresent(String.self, forKey: .authority) ?? Self.defaultAuthority
        listenPort = try container.decodeIfPresent(Int.self, forKey: .listenPort) ?? RedshiftSSOSettings.defaultListenPort
        responseTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .responseTimeoutSeconds)
            ?? RedshiftSSOSettings.defaultResponseTimeoutSeconds
    }
}

/// Tokens pasted for Redshift connections, kept in memory for this run of PuggleDB and never written anywhere.
/// Connections that sign in with a pasted token send the one pasted for them; when there's none, the sign-in asks.
public enum RedshiftPastedTokens {
    /// Keeps a pasted token for a connection until PuggleDB quits; nil or an empty token forgets it.
    public static func setPastedToken(_ token: String?, for connection: ConnectionProfile.ID) {
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        pasted.withLock { tokens in
            tokens[connection] = trimmed.isEmpty ? nil : trimmed
        }
    }

    /// Whether a connection has a pasted token this run.
    public static func hasPastedToken(for connection: ConnectionProfile.ID) -> Bool {
        pasted.value[connection] != nil
    }

    /// Forgets a connection's pasted token.
    public static func forget(_ connection: ConnectionProfile.ID) {
        pasted.withLock { _ = $0.removeValue(forKey: connection) }
    }

    /// Forgets every pasted token.
    public static func forgetAll() {
        pasted.withLock { $0 = [:] }
    }

    static func pastedToken(for connection: ConnectionProfile.ID) -> String? {
        pasted.value[connection]
    }

    private static let pasted = LockedValue<[ConnectionProfile.ID: String]>([:])
}
