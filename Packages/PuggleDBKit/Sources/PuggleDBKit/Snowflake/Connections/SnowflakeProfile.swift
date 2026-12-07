import Foundation

// MARK: Signing in

/// The second factor of a password sign-in with MFA.
public enum SnowflakeMFAMethod: String, Hashable, Sendable, Codable, CaseIterable {
    /// A notification the person approves on their phone; the sign-in waits for it.
    case push
    /// A passcode the person types from their authenticator app.
    case passcode
}

/// An OAuth sign-in's client and endpoints: Snowflake OAuth (a security integration in the account) or External OAuth
/// (the company's identity provider). The client secret, when the client has one, is `ConnectionSecrets.clientSecret`;
/// a refresh token the server gives is kept as `ConnectionSecrets.oauthRefreshToken`.
public struct SnowflakeOAuthSettings: Hashable, Sendable, Codable {
    public enum Provider: String, Hashable, Sendable, Codable, CaseIterable {
        /// Snowflake OAuth: the account's own authorization and token endpoints (`/oauth/authorize`,
        /// `/oauth/token-request`).
        case snowflake
        /// External OAuth: the identity provider's endpoints and scope.
        case external
    }

    public var provider: Provider
    /// The OAuth client's ID; empty for Snowflake OAuth's client for local applications, where the account offers one.
    public var clientID: String
    /// The authorization endpoint; empty for Snowflake OAuth's own (`https://<host>/oauth/authorize`).
    public var authorizationURL: String
    /// The token endpoint; empty for Snowflake OAuth's own (`https://<host>/oauth/token-request`).
    public var tokenURL: String
    /// The scope asked for; empty for Snowflake OAuth's default (`session:role:<role>` when the profile names a role).
    public var scope: String
    /// The redirect URI the client is registered with (`http://127.0.0.1:8001`); empty for a loopback address on a port
    /// PuggleDB picks.
    public var redirectURI: String

    public init(provider: Provider = .snowflake, clientID: String = "", authorizationURL: String = "", tokenURL: String = "", scope: String = "",
                redirectURI: String = "") {
        self.provider = provider
        self.clientID = clientID
        self.authorizationURL = authorizationURL
        self.tokenURL = tokenURL
        self.scope = scope
        self.redirectURI = redirectURI
    }

    private enum CodingKeys: String, CodingKey {
        case provider, clientID, authorizationURL, tokenURL, scope, redirectURI
    }

    /// Fields missing from older files decode with their defaults.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        provider = try container.decodeIfPresent(Provider.self, forKey: .provider) ?? .snowflake
        clientID = try container.decodeIfPresent(String.self, forKey: .clientID) ?? ""
        authorizationURL = try container.decodeIfPresent(String.self, forKey: .authorizationURL) ?? ""
        tokenURL = try container.decodeIfPresent(String.self, forKey: .tokenURL) ?? ""
        scope = try container.decodeIfPresent(String.self, forKey: .scope) ?? ""
        redirectURI = try container.decodeIfPresent(String.self, forKey: .redirectURI) ?? ""
    }
}

/// How a Snowflake connection signs in. Secrets are never here: they're keychain items (`ConnectionSecrets`) under the
/// profile's ID, and a pasted OAuth access token lives only in memory (`SnowflakeAccessTokens`).
public enum SnowflakeAuthentication: Hashable, Sendable {
    /// The user's password (`ConnectionSecrets.password`).
    case password
    /// The password, then a second factor: a push the person approves or a passcode they type. An MFA token the server
    /// gives, where the account allows it, is kept (`ConnectionSecrets.mfaToken`) and skips the second factor for a while.
    case passwordWithMFA(SnowflakeMFAMethod)
    /// A key pair: a token signed with the user's RSA private key (`ConnectionSecrets.privateKey`, with
    /// `.privateKeyPassphrase` when it's encrypted). `keyFileName` names the key the keychain holds, for showing.
    case keyPair(keyFileName: String?)
    /// A programmatic access token (`ConnectionSecrets.programmaticAccessToken`).
    case programmaticAccessToken
    /// Single sign-on in the browser through the company's identity provider. An ID token the server gives, where the
    /// account allows it, is kept (`ConnectionSecrets.idToken`) and skips the browser for a while.
    case browserSSO
    /// OAuth's authorization code with PKCE, in the browser.
    case oauth(SnowflakeOAuthSettings)
    /// An OAuth access token the person pastes for this run of the app; it's never stored.
    case oauthAccessToken

    /// What the editor and lists call it: "Password", "Key Pair".
    public var displayName: String {
        switch self {
        case .password: "Password"
        case .passwordWithMFA(.push): "Password and MFA (Push)"
        case .passwordWithMFA(.passcode): "Password and MFA (Passcode)"
        case .keyPair: "Key Pair"
        case .programmaticAccessToken: "Programmatic Access Token"
        case .browserSSO: "Single Sign-On (Browser)"
        case .oauth(let settings): settings.provider == .external ? "External OAuth (Browser)" : "Snowflake OAuth (Browser)"
        case .oauthAccessToken: "OAuth Access Token"
        }
    }

    /// Whether it needs the password secret.
    public var usesPassword: Bool {
        switch self {
        case .password, .passwordWithMFA: true
        case .keyPair, .programmaticAccessToken, .browserSSO, .oauth, .oauthAccessToken: false
        }
    }

    /// Whether signing in may need the person: a push to approve, a passcode, the browser.
    public var needsPerson: Bool {
        switch self {
        case .passwordWithMFA, .browserSSO, .oauth: true
        case .password, .keyPair, .programmaticAccessToken, .oauthAccessToken: false
        }
    }

    /// The secrets it signs in with or keeps, besides the SSH tunnel's and the proxy's.
    public var secretKinds: [SecretKind] {
        switch self {
        case .password: [.password]
        case .passwordWithMFA: [.password, .mfaToken]
        case .keyPair: [.privateKey, .privateKeyPassphrase]
        case .programmaticAccessToken: [.programmaticAccessToken]
        case .browserSSO: [.idToken]
        case .oauth: [.clientSecret, .oauthRefreshToken]
        case .oauthAccessToken: []
        }
    }
}

/// Kept as `{ "kind": "keyPair", "keyFileName": "rsa_key.p8" }`, with named fields for each sign-in's settings.
extension SnowflakeAuthentication: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, mfa, keyFileName, oauth
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "password": self = .password
        case "passwordWithMFA": self = .passwordWithMFA(try container.decodeIfPresent(SnowflakeMFAMethod.self, forKey: .mfa) ?? .push)
        case "keyPair": self = .keyPair(keyFileName: try container.decodeIfPresent(String.self, forKey: .keyFileName))
        case "programmaticAccessToken": self = .programmaticAccessToken
        case "browserSSO": self = .browserSSO
        case "oauth": self = .oauth(try container.decodeIfPresent(SnowflakeOAuthSettings.self, forKey: .oauth) ?? SnowflakeOAuthSettings())
        case "oauthAccessToken": self = .oauthAccessToken
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "A sign-in this version doesn’t know: \(kind).")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .password:
            try container.encode("password", forKey: .kind)
        case .passwordWithMFA(let method):
            try container.encode("passwordWithMFA", forKey: .kind)
            try container.encode(method, forKey: .mfa)
        case .keyPair(let keyFileName):
            try container.encode("keyPair", forKey: .kind)
            try container.encodeIfPresent(keyFileName, forKey: .keyFileName)
        case .programmaticAccessToken:
            try container.encode("programmaticAccessToken", forKey: .kind)
        case .browserSSO:
            try container.encode("browserSSO", forKey: .kind)
        case .oauth(let settings):
            try container.encode("oauth", forKey: .kind)
            try container.encode(settings, forKey: .oauth)
        case .oauthAccessToken:
            try container.encode("oauthAccessToken", forKey: .kind)
        }
    }
}

// MARK: The profile

/// A saved Snowflake connection's settings: the account, how PuggleDB reaches it and signs in, and the context its
/// sessions start in. Secrets (the password, the private key and its passphrase, tokens, the SSH and proxy secrets) are
/// never here: they're keychain items (`ConnectionSecrets`) under the same `id`.
public struct SnowflakeProfile: Hashable, Sendable, Codable, Identifiable {
    /// Connections of every kind share one kind of ID.
    public typealias ID = ConnectionProfile.ID

    /// HTTPS's port.
    public static let defaultPort = 443
    /// How long a sign-in may take when the profile doesn't say, in seconds, besides the time a person takes (approving
    /// a push, the browser).
    public static let defaultLoginTimeoutSeconds = 60

    public var id: ID
    public var name: String
    public var color: ConnectionColor
    /// The account identifier as Snowflake writes it: `myorg-myaccount`, or an account locator with its region and cloud
    /// (`xy12345.us-east-2.aws`). See `SnowflakeAccountIdentifier`.
    public var account: String
    /// The host to connect to in place of the account's own (`<account>.snowflakecomputing.com`): a PrivateLink host,
    /// an account in China (`….snowflakecomputing.cn`), a local stand-in. Empty for the account's own.
    public var host: String
    public var port: Int
    /// Connections use HTTPS. Plain HTTP is allowed only to a host on this Mac (127.0.0.1, ::1, localhost); it's refused
    /// for any other.
    public var usesTLS: Bool
    /// The user's login name.
    public var user: String
    public var authentication: SnowflakeAuthentication
    /// The role sessions start with; empty for the user's default role.
    public var role: String
    /// The warehouse sessions start with; empty for the user's default warehouse.
    public var warehouse: String
    /// The database sessions start in; empty for the user's default.
    public var database: String
    /// The schema sessions start in; empty for the user's default.
    public var schema: String
    public var transport: Transport
    public var ssh: SSHSettings?
    public var proxy: ProxySettings?
    /// The query tag every statement carries (`QUERY_TAG`), so the account's query history can tell PuggleDB's apart;
    /// empty for none.
    public var queryTag: String
    /// How long a sign-in may take, in seconds, besides the time a person takes.
    public var loginTimeoutSeconds: Int
    /// Sessions stay signed in while they're idle (`CLIENT_SESSION_KEEP_ALIVE`, with a heartbeat), so a window left open
    /// doesn't sign in again.
    public var keepsSessionAlive: Bool
    /// PuggleDB refuses writes before they're sent (Snowflake has no read-only session).
    public var isReadOnly: Bool
    public var lastConnectedAt: Date?

    public init(id: ID = ID(UUID()), name: String = "", color: ConnectionColor = .blue, account: String = "", host: String = "",
                port: Int = SnowflakeProfile.defaultPort, usesTLS: Bool = true, user: String = "", authentication: SnowflakeAuthentication = .password,
                role: String = "", warehouse: String = "", database: String = "", schema: String = "", transport: Transport = .direct,
                ssh: SSHSettings? = nil, proxy: ProxySettings? = nil, queryTag: String = "",
                loginTimeoutSeconds: Int = SnowflakeProfile.defaultLoginTimeoutSeconds, keepsSessionAlive: Bool = true, isReadOnly: Bool = false,
                lastConnectedAt: Date? = nil) {
        self.id = id
        self.name = name
        self.color = color
        self.account = account
        self.host = host
        self.port = port
        self.usesTLS = usesTLS
        self.user = user
        self.authentication = authentication
        self.role = role
        self.warehouse = warehouse
        self.database = database
        self.schema = schema
        self.transport = transport
        self.ssh = ssh
        self.proxy = proxy
        self.queryTag = queryTag
        self.loginTimeoutSeconds = loginTimeoutSeconds
        self.keepsSessionAlive = keepsSessionAlive
        self.isReadOnly = isReadOnly
        self.lastConnectedAt = lastConnectedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, color, account, host, port, usesTLS, user, authentication, role, warehouse, database, schema, transport, ssh, proxy
        case queryTag, loginTimeoutSeconds, keepsSessionAlive, isReadOnly, lastConnectedAt
    }

    /// Fields missing from older files decode with their defaults, so a field added later never hides a connection.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = SnowflakeProfile(id: try container.decode(ID.self, forKey: .id))
        id = defaults.id
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? defaults.name
        color = try container.decodeIfPresent(ConnectionColor.self, forKey: .color) ?? defaults.color
        account = try container.decodeIfPresent(String.self, forKey: .account) ?? defaults.account
        host = try container.decodeIfPresent(String.self, forKey: .host) ?? defaults.host
        port = try container.decodeIfPresent(Int.self, forKey: .port) ?? defaults.port
        usesTLS = try container.decodeIfPresent(Bool.self, forKey: .usesTLS) ?? defaults.usesTLS
        user = try container.decodeIfPresent(String.self, forKey: .user) ?? defaults.user
        authentication = try container.decodeIfPresent(SnowflakeAuthentication.self, forKey: .authentication) ?? defaults.authentication
        role = try container.decodeIfPresent(String.self, forKey: .role) ?? defaults.role
        warehouse = try container.decodeIfPresent(String.self, forKey: .warehouse) ?? defaults.warehouse
        database = try container.decodeIfPresent(String.self, forKey: .database) ?? defaults.database
        schema = try container.decodeIfPresent(String.self, forKey: .schema) ?? defaults.schema
        transport = try container.decodeIfPresent(Transport.self, forKey: .transport) ?? defaults.transport
        ssh = try container.decodeIfPresent(SSHSettings.self, forKey: .ssh)
        proxy = try container.decodeIfPresent(ProxySettings.self, forKey: .proxy)
        queryTag = try container.decodeIfPresent(String.self, forKey: .queryTag) ?? defaults.queryTag
        loginTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .loginTimeoutSeconds) ?? defaults.loginTimeoutSeconds
        keepsSessionAlive = try container.decodeIfPresent(Bool.self, forKey: .keepsSessionAlive) ?? defaults.keepsSessionAlive
        isReadOnly = try container.decodeIfPresent(Bool.self, forKey: .isReadOnly) ?? defaults.isReadOnly
        lastConnectedAt = try container.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
    }

    // MARK: Reaching the account

    /// The account identifier, read; nil when it's empty or isn't one.
    public var accountIdentifier: SnowflakeAccountIdentifier? {
        SnowflakeAccountIdentifier(account) ?? (host.isEmpty ? nil : SnowflakeAccountIdentifier(host: host))
    }

    /// The account's name as sign-ins give it, upper case ("MYORG-MYACCOUNT", "XY12345"); empty without an account.
    public var accountName: String { accountIdentifier?.accountName ?? "" }

    /// The host connections go to: the profile's own, else the account's; empty when there's neither.
    public var effectiveHost: String {
        let own = host.trimmingCharacters(in: .whitespaces)
        if !own.isEmpty { return own }
        return SnowflakeAccountIdentifier(account)?.host ?? ""
    }

    /// Whether the host is this Mac (127.0.0.1, ::1, localhost), the only place plain HTTP may go.
    public var isLoopbackHost: Bool { Self.isLoopback(effectiveHost) }

    /// Whether a host names this Mac: 127.0.0.0/8, ::1, localhost.
    public static func isLoopback(_ host: String) -> Bool {
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).lowercased()
        return bare == "localhost" || bare == "::1" || bare.hasPrefix("127.")
    }

    /// The address requests go to, `https://myorg-myaccount.snowflakecomputing.com`; nil without a host.
    public var baseURL: URL? {
        let host = effectiveHost
        guard !host.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = usesTLS ? "https" : "http"
        components.host = host.hasPrefix("[") ? String(host.dropFirst().dropLast()) : host
        if port != (usesTLS ? Self.defaultPort : 80) { components.port = port }
        return components.url
    }

    /// The server for lists and titles: "myorg-myaccount.snowflakecomputing.com", "127.0.0.1:16461".
    public var serverDescription: String {
        let host = effectiveHost
        guard !host.isEmpty else { return "" }
        let address = host.contains(":") && !host.hasPrefix("[") ? "[" + host + "]" : host
        return port == (usesTLS ? Self.defaultPort : 80) ? address : address + ":" + String(port)
    }

    /// A name for a connection that has none: "myorg-myaccount/SALES", the account alone without a database, or
    /// "Snowflake" without an account.
    public var suggestedName: String {
        let trimmedAccount = account.trimmingCharacters(in: .whitespaces)
        let server = SnowflakeAccountIdentifier(trimmedAccount)?.identifier ?? (trimmedAccount.isEmpty ? serverDescription : trimmedAccount)
        let base = server.isEmpty ? DatabaseKind.snowflake.displayName : server
        return database.isEmpty ? base : base + "/" + database
    }

    /// Connections go through an SSH tunnel.
    public var usesSSH: Bool { transport == .ssh && ssh != nil }

    /// A copy with a new ID and " copy" added to the name, never connected.
    public func duplicate(id: ID) -> SnowflakeProfile {
        var copy = self
        copy.id = id
        copy.name = name.isEmpty ? "" : name + " copy"
        copy.lastConnectedAt = nil
        return copy
    }
}
