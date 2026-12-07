import Foundation
import PuggleDBKit

/// The ways a Snowflake connection signs in, as the editor's menu lists them.
enum SnowflakeSignInMethod: String, CaseIterable, Identifiable {
    case password, mfaPush, mfaPasscode, keyPair, programmaticAccessToken, browserSSO, snowflakeOAuth, externalOAuth, oauthAccessToken

    var id: Self { self }

    init(_ authentication: SnowflakeAuthentication) {
        switch authentication {
        case .password: self = .password
        case .passwordWithMFA(.push): self = .mfaPush
        case .passwordWithMFA(.passcode): self = .mfaPasscode
        case .keyPair: self = .keyPair
        case .programmaticAccessToken: self = .programmaticAccessToken
        case .browserSSO: self = .browserSSO
        case .oauth(let settings): self = settings.provider == .external ? .externalOAuth : .snowflakeOAuth
        case .oauthAccessToken: self = .oauthAccessToken
        }
    }

    /// Its name in the menu, as the Kit names the sign-in.
    var title: String { authentication(keyFileName: nil, oauth: SnowflakeOAuthSettings()).displayName }

    /// The sign-in, with the key file's name and the OAuth client it needs.
    func authentication(keyFileName: String?, oauth: SnowflakeOAuthSettings) -> SnowflakeAuthentication {
        var settings = oauth
        switch self {
        case .password: return .password
        case .mfaPush: return .passwordWithMFA(.push)
        case .mfaPasscode: return .passwordWithMFA(.passcode)
        case .keyPair: return .keyPair(keyFileName: keyFileName)
        case .programmaticAccessToken: return .programmaticAccessToken
        case .browserSSO: return .browserSSO
        case .snowflakeOAuth:
            settings.provider = .snowflake
            return .oauth(settings)
        case .externalOAuth:
            settings.provider = .external
            return .oauth(settings)
        case .oauthAccessToken: return .oauthAccessToken
        }
    }

    /// Whether the sign-in names its user: OAuth's take the user from the token.
    var needsUser: Bool { ![.snowflakeOAuth, .externalOAuth, .oauthAccessToken].contains(self) }
}

/// A Snowflake connection's settings in the editor: the profile, with its fields as typed (port, sign-in timeout), the
/// way it signs in, and the secrets the keychain keeps (the password, the private key and its passphrase, a programmatic
/// access token, an OAuth client's secret, SSH's and the proxy's). A pasted OAuth access token is kept only in memory
/// (`SnowflakeAccessTokens`). Tokens Snowflake gave earlier sign-ins (an MFA token, a single sign-on token, an OAuth
/// refresh token) stay while the account, the user and the way of signing in do.
struct SnowflakeConnectionDraft: Equatable {
    var profile: SnowflakeProfile
    var folderID: UUID?
    var tags: [ConnectionTag] = []
    /// The Port field; empty for HTTPS's.
    var port: String
    /// The sign-in timeout field, in seconds; empty for the default.
    var loginTimeout: String
    var signIn: SnowflakeSignInMethod
    /// The OAuth client and endpoints, kept while another way of signing in is chosen.
    var oauth: SnowflakeOAuthSettings
    /// The private key file's name, for showing; its bytes are `privateKey`.
    var keyFileName: String?
    var password = ""
    var privateKey: Data?
    var privateKeyPassphrase = ""
    var programmaticAccessToken = ""
    var clientSecret = ""
    /// A pasted OAuth access token, kept in memory only, never saved.
    var accessToken = ""
    var sshPassword = ""
    var sshPrivateKey: Data?
    var sshPrivateKeyPassphrase = ""
    var proxyPassword = ""
    /// The tokens Snowflake gave the connection's sign-ins, as read from the keychain.
    var keptTokens = ConnectionSecrets()
    /// Saved secrets not read yet, kept as they are when saving.
    var unseenSecrets: Set<SecretKind> = []
    /// Whose the kept tokens are: the account, the user and the way of signing in when the connection was opened.
    private var tokenOwner: String

    /// A new connection.
    init() {
        self.init(profile: SnowflakeProfile(), folderID: nil)
    }

    /// A saved connection.
    init(saved: SavedConnection) {
        self.init(profile: saved.snowflake ?? SnowflakeProfile(id: saved.id, name: saved.name), folderID: saved.folderID)
        tags = saved.tags
    }

    /// A new connection from a connection string (a `snowflake://` or `jdbc:snowflake://` link, or an account's address),
    /// with the string's password. Throws why the string can't be read.
    init(parsing text: String, library: LibraryModel) throws {
        let parsed = try SnowflakeConnectionString.parse(text.trimmingCharacters(in: .whitespacesAndNewlines))
        var profile = parsed.profile
        profile.id = SnowflakeProfile.ID(UUID())
        profile.color = .default
        profile.name = library.library.unusedName(profile.suggestedName)
        self.init(profile: profile, folderID: nil)
        if let secret = parsed.password { password = secret }
    }

    private init(profile: SnowflakeProfile, folderID: UUID?) {
        self.profile = profile
        self.folderID = folderID
        port = profile.port == SnowflakeProfile.defaultPort ? "" : String(profile.port)
        loginTimeout = profile.loginTimeoutSeconds == SnowflakeProfile.defaultLoginTimeoutSeconds ? "" : String(profile.loginTimeoutSeconds)
        signIn = SnowflakeSignInMethod(profile.authentication)
        if case .oauth(let settings) = profile.authentication { oauth = settings } else { oauth = SnowflakeOAuthSettings() }
        if case .keyPair(let name) = profile.authentication { keyFileName = name }
        tokenOwner = Self.tokenOwner(of: profile)
    }

    /// The sign-in as chosen, with its fields trimmed.
    var authentication: SnowflakeAuthentication {
        var settings = oauth
        settings.clientID = Self.trimmed(oauth.clientID)
        settings.authorizationURL = Self.trimmed(oauth.authorizationURL)
        settings.tokenURL = Self.trimmed(oauth.tokenURL)
        settings.scope = Self.trimmed(oauth.scope)
        settings.redirectURI = Self.trimmed(oauth.redirectURI)
        return signIn.authentication(keyFileName: keyFileName, oauth: settings)
    }

    /// The profile to save or test: fields trimmed, the port and timeout read, the account as Snowflake writes it.
    func makeProfile() -> SnowflakeProfile {
        var made = profile
        made.name = Self.trimmed(profile.name)
        made.account = Self.trimmed(profile.account).lowercased()
        made.host = Self.trimmed(profile.host).lowercased()
        made.port = Int(port) ?? SnowflakeProfile.defaultPort
        made.user = Self.trimmed(profile.user)
        made.authentication = authentication
        made.role = Self.trimmed(profile.role)
        made.warehouse = Self.trimmed(profile.warehouse)
        made.database = Self.trimmed(profile.database)
        made.schema = Self.trimmed(profile.schema)
        made.queryTag = Self.trimmed(profile.queryTag)
        made.loginTimeoutSeconds = Int(loginTimeout).map { max($0, 1) } ?? SnowflakeProfile.defaultLoginTimeoutSeconds
        return made
    }

    /// The secrets to save and sign in with: the chosen sign-in's, SSH's and the proxy's, and the tokens Snowflake gave
    /// while they're still the same account's, user's and sign-in's.
    var secrets: ConnectionSecrets {
        let ssh = profile.transport == .ssh ? profile.ssh : nil
        let kinds = Set(authentication.secretKinds)
        let tokensHold = Self.tokenOwner(of: makeProfile()) == tokenOwner
        func token(_ kind: SecretKind, _ value: String?) -> String? { tokensHold && kinds.contains(kind) ? value : nil }
        return ConnectionSecrets(
            password: kinds.contains(.password) && !password.isEmpty ? password : nil,
            sshPassword: ssh?.authMethod == .password && !sshPassword.isEmpty ? sshPassword : nil,
            sshPrivateKey: ssh?.authMethod == .privateKey ? sshPrivateKey : nil,
            sshPrivateKeyPassphrase: ssh?.authMethod == .privateKey && sshPrivateKey != nil && !sshPrivateKeyPassphrase.isEmpty ? sshPrivateKeyPassphrase : nil,
            proxyPassword: profile.proxy != nil && !proxyPassword.isEmpty ? proxyPassword : nil,
            clientSecret: kinds.contains(.clientSecret) && !clientSecret.isEmpty ? clientSecret : nil,
            privateKey: kinds.contains(.privateKey) ? privateKey : nil,
            privateKeyPassphrase: kinds.contains(.privateKey) && privateKey != nil && !privateKeyPassphrase.isEmpty ? privateKeyPassphrase : nil,
            programmaticAccessToken: kinds.contains(.programmaticAccessToken) && !programmaticAccessToken.isEmpty ? programmaticAccessToken : nil,
            mfaToken: token(.mfaToken, keptTokens.mfaToken),
            idToken: token(.idToken, keptTokens.idToken),
            oauthRefreshToken: token(.oauthRefreshToken, keptTokens.oauthRefreshToken)
        )
    }

    /// Keeps the pasted OAuth access token for this run, for Test Connection and the windows to sign in with.
    func keepPastedToken() {
        guard signIn == .oauthAccessToken, !accessToken.isEmpty else { return }
        SnowflakeAccessTokens.setPastedToken(accessToken, for: profile.id)
    }

    /// The `snowflake://` link the settings make, which never holds a secret.
    var connectionString: String { SnowflakeConnectionString.format(makeProfile()) }

    /// Fills in the settings from a connection string: the account, host, user, session defaults and settings it names,
    /// its way of signing in when it names one, and its password. Throws why it can't be read.
    mutating func apply(connectionString text: String) throws {
        let parsed = try SnowflakeConnectionString.parse(text.trimmingCharacters(in: .whitespacesAndNewlines))
        let read = parsed.profile
        profile.account = read.account
        profile.host = read.host
        port = read.port == SnowflakeProfile.defaultPort ? "" : String(read.port)
        profile.usesTLS = read.usesTLS
        if !read.user.isEmpty { profile.user = read.user }
        if read.authentication != .password {
            signIn = SnowflakeSignInMethod(read.authentication)
            if case .oauth(let settings) = read.authentication { oauth = settings }
        } else if parsed.password != nil {
            signIn = .password
        }
        profile.role = read.role
        profile.warehouse = read.warehouse
        profile.database = read.database
        profile.schema = read.schema
        profile.queryTag = read.queryTag
        loginTimeout = read.loginTimeoutSeconds == SnowflakeProfile.defaultLoginTimeoutSeconds ? "" : String(read.loginTimeoutSeconds)
        profile.keepsSessionAlive = read.keepsSessionAlive
        if let secret = parsed.password { password = secret }
    }

    /// The Account field: a connection string or an account's address pasted there fills in the settings it names; an
    /// identifier is kept as typed.
    mutating func typeAccount(_ text: String) {
        let trimmed = Self.trimmed(text)
        if trimmed.contains("://") || trimmed.lowercased().hasPrefix("jdbc:"), (try? apply(connectionString: trimmed)) != nil { return }
        if !trimmed.contains("/"), trimmed.contains("."), let account = SnowflakeAccountIdentifier(host: trimmed.lowercased()) {
            profile.account = account.identifier
            return
        }
        profile.account = text
    }

    /// The account's own host, for the Host field's placeholder.
    var accountHost: String { SnowflakeAccountIdentifier(Self.trimmed(profile.account))?.host ?? "myorg-myaccount.snowflakecomputing.com" }

    private static func tokenOwner(of profile: SnowflakeProfile) -> String {
        let oauth: String
        if case .oauth(let settings) = profile.authentication { oauth = settings.clientID + "|" + settings.tokenURL } else { oauth = "" }
        return [profile.accountName, profile.effectiveHost, profile.user.uppercased(), SnowflakeSignInMethod(profile.authentication).rawValue, oauth]
            .joined(separator: "|")
    }

    static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}
