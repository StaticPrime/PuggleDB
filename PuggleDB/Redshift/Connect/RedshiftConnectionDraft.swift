import Foundation
import PuggleDBKit

/// The ways an Amazon Redshift connection signs in, as the editor's menu lists them.
enum RedshiftConnectionSignIn: String, CaseIterable, Identifiable {
    case password, secretsManager, iam, browserSSO, identityProviderToken

    var id: Self { self }

    init(_ authentication: RedshiftAuthentication) {
        switch authentication {
        case .password: self = .password
        case .secretsManager: self = .secretsManager
        case .iam: self = .iam
        case .browserSSO: self = .browserSSO
        case .identityProviderToken: self = .identityProviderToken
        }
    }

    /// Its name in the menu, as the Kit names the sign-in.
    var title: String {
        switch self {
        case .password: RedshiftAuthentication.password.displayName
        case .secretsManager: RedshiftAuthentication.secretsManager(RedshiftSecretsManagerSettings()).displayName
        case .iam: RedshiftAuthentication.iam(RedshiftIAMSettings()).displayName
        case .browserSSO: RedshiftAuthentication.browserSSO(RedshiftSSOSettings()).displayName
        case .identityProviderToken: RedshiftAuthentication.identityProviderToken(RedshiftTokenSettings()).displayName
        }
    }

    /// Whether it signs its AWS requests with the AWS tab's keys: IAM credentials and AWS Secrets Manager.
    var usesAWSKeys: Bool { self == .iam || self == .secretsManager }
}

/// Where a Redshift connection's AWS keys come from, as the AWS tab offers them.
enum RedshiftConnectionAWSKeys: String, CaseIterable, Identifiable {
    /// No AWS keys: the connection signs in without AWS, and the cluster's tools aren't offered.
    case none
    /// An access key: its ID in the settings, its secret access key and session token in the keychain.
    case accessKey
    /// `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and `AWS_SESSION_TOKEN`, read from PuggleDB's environment.
    case environment
    /// A named profile in the AWS folder (~/.aws).
    case profile

    var id: Self { self }
}

/// An Amazon Redshift connection's settings in the editor: the profile, with its numbers as typed (the port, timeouts,
/// how long IAM's credentials last), the way it signs in and each way's settings (kept while another is chosen), where
/// the AWS keys come from, and the secrets the keychain keeps: the password, the AWS secret access key and session token,
/// an identity provider's client secret, SSH's and the proxy's. A pasted token is kept only in memory
/// (`RedshiftPastedTokens`). A refresh token an identity provider gave earlier sign-ins stays while the sign-in it belongs
/// to does.
struct RedshiftConnectionDraft: Equatable {
    var profile: RedshiftProfile
    var folderID: UUID?
    var tags: [ConnectionTag] = []
    /// The Port field; empty for 5439.
    var port = ""
    /// The sign-in timeout field, in seconds; empty for the default.
    var loginTimeout = ""
    /// The statement timeout field, in seconds; empty for no limit.
    var statementTimeout = ""
    /// Seconds idle before the first TCP keepalive; empty for PuggleDB's default.
    var keepaliveIdle = ""
    /// `application_name`; empty for PuggleDB's own.
    var applicationName = ""
    var signIn: RedshiftConnectionSignIn = .password
    /// Each way of signing in's own settings, kept while another is chosen.
    var secretsManager = RedshiftSecretsManagerSettings()
    var iam = RedshiftIAMSettings()
    var sso = RedshiftSSOSettings()
    var token = RedshiftTokenSettings()
    /// The database groups IAM's credentials or a single sign-on join, separated by commas.
    var databaseGroups = ""
    /// How long IAM's or a single sign-on's temporary credentials last, in seconds; empty for 900.
    var duration = ""
    /// The port of this Mac the browser comes back to after signing in; empty for 7890.
    var listenPort = ""
    /// How long PuggleDB waits for the browser, in seconds; empty for 120.
    var responseTimeout = ""
    var awsKeys: RedshiftConnectionAWSKeys = .none
    var accessKeyID = ""
    /// The AWS profile's name; empty for "default".
    var awsProfileName = ""
    /// Settings PuggleDB has no field for, kept as written.
    var parameters: [ParameterRow] = []
    var password = ""
    var awsSecretAccessKey = ""
    var awsSessionToken = ""
    var clientSecret = ""
    /// A pasted identity provider's token, kept in memory only, never saved.
    var pastedToken = ""
    var sshPassword = ""
    var sshPrivateKey: Data?
    var sshPrivateKeyPassphrase = ""
    var proxyPassword = ""
    /// The refresh token an identity provider gave the connection's sign-ins, as read from the keychain.
    var keptTokens = ConnectionSecrets()
    /// Saved secrets not read yet, kept as they are when saving.
    var unseenSecrets: Set<SecretKind> = []
    /// Whose the kept refresh token is: the identity provider and its client when the connection was opened.
    private var tokenOwner = ""

    /// A new connection: its database left empty, for Redshift's `dev`.
    init() {
        var profile = RedshiftProfile()
        profile.database = ""
        self.init(profile: profile, folderID: nil)
    }

    /// A saved connection.
    init(saved: SavedConnection) {
        self.init(profile: saved.redshift ?? RedshiftProfile(id: saved.id, name: saved.name), folderID: saved.folderID)
        tags = saved.tags
    }

    /// A new connection from a connection string (a `redshift://` link, a JDBC or ODBC string, a `postgresql://` URI to
    /// a Redshift endpoint, an endpoint's host), with the string's password. Throws why the string can't be read.
    init(parsing text: String, library: LibraryModel) throws {
        let parsed = try RedshiftConnectionString.parse(text.trimmingCharacters(in: .whitespacesAndNewlines))
        var profile = parsed.profile
        profile.id = RedshiftProfile.ID(UUID())
        profile.color = .default
        profile.name = library.library.unusedName(profile.suggestedName)
        self.init(profile: profile, folderID: nil)
        if let secret = parsed.password { password = secret }
        choosesAWSKeysIfNeeded()
    }

    private init(profile: RedshiftProfile, folderID: UUID?) {
        self.profile = profile
        self.folderID = folderID
        load(profile)
        tokenOwner = Self.tokenOwner(of: profile.authentication)
    }

    /// Shows a profile's settings in the fields. The settings of a way of signing in it doesn't use stay as they were.
    private mutating func load(_ loaded: RedshiftProfile) {
        profile = loaded
        port = loaded.port == RedshiftProfile.defaultPort ? "" : String(loaded.port)
        loginTimeout = loaded.loginTimeoutSeconds == RedshiftProfile.defaultLoginTimeoutSeconds ? "" : String(loaded.loginTimeoutSeconds)
        statementTimeout = loaded.statementTimeoutSeconds.map(String.init) ?? ""
        keepaliveIdle = loaded.keepaliveIdleSeconds.map(String.init) ?? ""
        applicationName = loaded.applicationName ?? ""
        signIn = RedshiftConnectionSignIn(loaded.authentication)
        switch loaded.authentication {
        case .password:
            break
        case .secretsManager(let settings):
            secretsManager = settings
        case .iam(let settings):
            iam = settings
            // IAM's database user is the connection's user.
            if !settings.databaseUser.isEmpty { profile.user = settings.databaseUser }
            databaseGroups = settings.databaseGroups.joined(separator: ", ")
            duration = settings.durationSeconds == RedshiftSSOSettings.defaultDurationSeconds ? "" : String(settings.durationSeconds)
        case .browserSSO(let settings):
            sso = settings
            databaseGroups = settings.dbGroups.joined(separator: ", ")
            duration = settings.durationSeconds == RedshiftSSOSettings.defaultDurationSeconds ? "" : String(settings.durationSeconds)
            loadBrowser(port: settings.listenPort, timeout: settings.responseTimeoutSeconds)
        case .identityProviderToken(let settings):
            token = settings
            loadBrowser(port: settings.listenPort, timeout: settings.responseTimeoutSeconds)
        }
        switch loaded.aws?.credentials {
        case nil:
            awsKeys = .none
        case .accessKey(let id)?:
            awsKeys = .accessKey
            accessKeyID = id
        case .environment?:
            awsKeys = .environment
        case .profile(let name)?:
            awsKeys = .profile
            awsProfileName = name == "default" ? "" : name
        }
        parameters = loaded.extraParameters.sorted { $0.key < $1.key }.map { ParameterRow(key: $0.key, value: $0.value) }
    }

    private mutating func loadBrowser(port: Int, timeout: Int) {
        listenPort = port == RedshiftSSOSettings.defaultListenPort ? "" : String(port)
        responseTimeout = timeout == RedshiftSSOSettings.defaultResponseTimeoutSeconds ? "" : String(timeout)
    }

    // MARK: What's saved

    /// The sign-in as chosen, with its fields trimmed and its numbers read.
    var authentication: RedshiftAuthentication {
        switch signIn {
        case .password:
            return .password
        case .secretsManager:
            var settings = secretsManager
            settings.secretID = Self.trimmed(settings.secretID)
            return .secretsManager(settings)
        case .iam:
            var settings = iam
            settings.databaseUser = settings.usesIAMIdentity ? "" : Self.trimmed(profile.user)
            settings.databaseGroups = Self.list(databaseGroups)
            settings.durationSeconds = Int(duration) ?? RedshiftSSOSettings.defaultDurationSeconds
            return .iam(settings)
        case .browserSSO:
            var settings = sso
            for field in [\RedshiftSSOSettings.loginURL, \.preferredRole, \.issuerURL, \.authorizationURL, \.tokenURL, \.clientID, \.scope, \.roleARN,
                          \.roleSessionName, \.region, \.identityNamespace, \.clientDisplayName] {
                settings[keyPath: field] = Self.trimmed(settings[keyPath: field])
            }
            settings.region = settings.region.lowercased()
            settings.dbGroups = Self.list(databaseGroups)
            settings.durationSeconds = Int(duration) ?? RedshiftSSOSettings.defaultDurationSeconds
            settings.listenPort = Int(listenPort) ?? RedshiftSSOSettings.defaultListenPort
            settings.responseTimeoutSeconds = Int(responseTimeout) ?? RedshiftSSOSettings.defaultResponseTimeoutSeconds
            return .browserSSO(settings)
        case .identityProviderToken:
            var settings = token
            for field in [\RedshiftTokenSettings.providerName, \.identityNamespace, \.tenantID, \.clientID, \.scope, \.authority] {
                settings[keyPath: field] = Self.trimmed(settings[keyPath: field])
            }
            if settings.authority.isEmpty { settings.authority = RedshiftTokenSettings.defaultAuthority }
            settings.listenPort = Int(listenPort) ?? RedshiftSSOSettings.defaultListenPort
            settings.responseTimeoutSeconds = Int(responseTimeout) ?? RedshiftSSOSettings.defaultResponseTimeoutSeconds
            return .identityProviderToken(settings)
        }
    }

    /// Where the AWS keys come from, or nil for none.
    var awsSettings: RedshiftAWSSettings? {
        switch awsKeys {
        case .none: nil
        case .accessKey: RedshiftAWSSettings(credentials: .accessKey(accessKeyID: Self.trimmed(accessKeyID)))
        case .environment: RedshiftAWSSettings(credentials: .environment)
        case .profile: RedshiftAWSSettings(credentials: .profile(name: effectiveAWSProfileName))
        }
    }

    /// The AWS profile's name, "default" when none is typed.
    var effectiveAWSProfileName: String {
        let name = Self.trimmed(awsProfileName)
        return name.isEmpty ? "default" : name
    }

    /// The other settings, named, as the profile keeps them.
    var namedParameters: [String: String] {
        var named: [String: String] = [:]
        for row in parameters {
            let key = Self.trimmed(row.key)
            if !key.isEmpty { named[key] = Self.trimmed(row.value) }
        }
        return named
    }

    /// The profile to save or test: fields trimmed, numbers read, the cluster's or workgroup's name as AWS writes it, and
    /// only the deployment's own name kept.
    func makeProfile() -> RedshiftProfile {
        var made = profile
        made.name = Self.trimmed(profile.name)
        made.host = Self.trimmed(profile.host)
        made.port = Int(port) ?? RedshiftProfile.defaultPort
        made.database = Self.trimmed(profile.database)
        made.user = signIn == .iam && iam.usesIAMIdentity ? "" : Self.trimmed(profile.user)
        made.clusterIdentifier = profile.deployment == .provisioned ? Self.trimmed(profile.clusterIdentifier).lowercased() : ""
        made.workgroupName = profile.deployment == .serverless ? Self.trimmed(profile.workgroupName).lowercased() : ""
        made.region = Self.trimmed(profile.region).lowercased()
        made.accountID = Self.trimmed(profile.accountID)
        made.authentication = authentication
        let application = Self.trimmed(applicationName)
        made.applicationName = application.isEmpty ? nil : application
        made.queryGroup = Self.trimmed(profile.queryGroup)
        made.statementTimeoutSeconds = Int(statementTimeout).flatMap { $0 > 0 ? $0 : nil }
        made.keepaliveIdleSeconds = Int(keepaliveIdle)
        made.loginTimeoutSeconds = Int(loginTimeout).map { max($0, 1) } ?? RedshiftProfile.defaultLoginTimeoutSeconds
        made.aws = awsSettings
        made.extraParameters = namedParameters
        return made
    }

    /// The secrets to save and sign in with: the chosen sign-in's, the AWS keys', SSH's and the proxy's, and the refresh
    /// token an identity provider gave while it's still the same provider's and client's.
    var secrets: ConnectionSecrets {
        let ssh = profile.transport == .ssh ? profile.ssh : nil
        let chosen = authentication
        let kinds = Set(Self.secretKinds(of: chosen))
        let keys = awsKeys == .accessKey
        let tokenHolds = Self.tokenOwner(of: chosen) == tokenOwner && kinds.contains(.oauthRefreshToken)
        return ConnectionSecrets(
            password: kinds.contains(.password) && !password.isEmpty ? password : nil,
            sshPassword: ssh?.authMethod == .password && !sshPassword.isEmpty ? sshPassword : nil,
            sshPrivateKey: ssh?.authMethod == .privateKey ? sshPrivateKey : nil,
            sshPrivateKeyPassphrase: ssh?.authMethod == .privateKey && sshPrivateKey != nil && !sshPrivateKeyPassphrase.isEmpty ? sshPrivateKeyPassphrase : nil,
            proxyPassword: profile.proxy != nil && !proxyPassword.isEmpty ? proxyPassword : nil,
            awsSessionToken: keys && !awsSessionToken.isEmpty ? awsSessionToken : nil,
            clientSecret: kinds.contains(.clientSecret) && !clientSecret.isEmpty ? clientSecret : nil,
            awsSecretAccessKey: keys && !awsSecretAccessKey.isEmpty ? awsSecretAccessKey : nil,
            oauthRefreshToken: tokenHolds ? keptTokens.oauthRefreshToken : nil
        )
    }

    /// The secrets a sign-in uses or keeps: the password, an identity provider's client secret and refresh token.
    static func secretKinds(of authentication: RedshiftAuthentication) -> [SecretKind] {
        switch authentication {
        case .password: [.password]
        case .secretsManager, .iam: []
        case .browserSSO(let settings): settings.secretKinds
        case .identityProviderToken(let settings): settings.secretKinds
        }
    }

    /// Whether the chosen sign-in takes a client secret: OpenID Connect's, and Microsoft Entra ID's in the browser.
    var usesClientSecret: Bool { Self.secretKinds(of: authentication).contains(.clientSecret) }

    /// Whether the chosen sign-in is a pasted token's.
    var usesPastedToken: Bool { signIn == .identityProviderToken && token.source == .pasted }

    /// Keeps the pasted token for this run, for Test Connection and the windows to sign in with.
    func keepPastedToken() {
        guard usesPastedToken, !pastedToken.isEmpty else { return }
        RedshiftPastedTokens.setPastedToken(pastedToken, for: profile.id)
    }

    // MARK: Connection strings

    /// The `redshift://` link the settings make, which never holds a secret.
    var connectionString: String { RedshiftConnectionString.format(makeProfile()) }

    /// Fills in the settings from a connection string: the endpoint, database and user it names, its way of signing in
    /// when it names one, its session settings, its AWS keys' source when it names one, and its password. The name, color,
    /// certificate authority, SSH and proxy stay. Throws why it can't be read.
    mutating func apply(connectionString text: String) throws {
        let parsed = try RedshiftConnectionString.parse(Self.trimmed(text))
        var read = parsed.profile
        read.id = profile.id
        read.name = profile.name
        read.color = profile.color
        read.tls = profile.tls
        read.transport = profile.transport
        read.ssh = profile.ssh
        read.proxy = profile.proxy
        read.lastConnectedAt = profile.lastConnectedAt
        if read.user.isEmpty { read.user = profile.user }
        if read.aws == nil { read.aws = awsSettings }
        // The string's way of signing in when it names one, a password's when it has one, else the one chosen.
        if read.authentication == .password, parsed.password == nil { read.authentication = authentication }
        load(read)
        if let secret = parsed.password { password = secret }
        choosesAWSKeysIfNeeded()
    }

    /// An access key for a sign-in that signs its requests to AWS when the string named no AWS keys, as choosing the
    /// sign-in in the menu does.
    private mutating func choosesAWSKeysIfNeeded() {
        if signIn.usesAWSKeys, awsKeys == .none { awsKeys = .accessKey }
    }

    /// The Host field. A connection string pasted there fills in the settings it names; an endpoint pasted with its port
    /// and database (`…amazonaws.com:5439/dev`, as the console shows it) fills in those. A host that's an endpoint says
    /// whether it's a cluster's or a workgroup's.
    mutating func typeHost(_ text: String) {
        let trimmed = Self.trimmed(text)
        let lower = trimmed.lowercased()
        let isPaste = text.count > profile.host.count + 1
        if isPaste, lower.contains("://") || lower.hasPrefix("jdbc:") || (trimmed.contains("=") && trimmed.contains(";")) {
            if (try? apply(connectionString: trimmed)) != nil { return }
        }
        if isPaste, let endpoint = Self.hostPortDatabase(trimmed) {
            profile.host = endpoint.host
            if let port = endpoint.port { self.port = port == String(RedshiftProfile.defaultPort) ? "" : port }
            if let database = endpoint.database { profile.database = database }
        } else {
            profile.host = text
        }
        if let endpoint = RedshiftEndpoint(host: Self.trimmed(profile.host)) { profile.deployment = endpoint.deployment }
    }

    /// Fills in the settings from a cluster or workgroup chosen with Choose Cluster…: its endpoint's host and port (empty
    /// for Redshift's own, 5439), the deployment, and a cluster's database. A sign-in that gets its credentials from IAM
    /// (IAM credentials, or single sign-on through IAM) names the cluster or workgroup it asks them for; another keeps a
    /// name typed only for a different one from going on naming it. Nothing changes for one AWS gives no endpoint yet.
    mutating func adopt(_ choice: RedshiftConnectionClusterChoice) {
        guard let address = choice.address else { return }
        let namesTarget = signIn == .iam || (signIn == .browserSSO && sso.signsInThroughIAM)
        profile.host = address
        port = choice.port.map { $0 == RedshiftProfile.defaultPort ? "" : String($0) } ?? ""
        switch choice {
        case .cluster(let cluster):
            profile.deployment = .provisioned
            if let database = cluster.databaseName, !database.isEmpty { profile.database = database }
            profile.workgroupName = ""
            if namesTarget || !Self.trimmed(profile.clusterIdentifier).isEmpty { profile.clusterIdentifier = cluster.identifier }
        case .workgroup(let workgroup):
            profile.deployment = .serverless
            profile.clusterIdentifier = ""
            if namesTarget || !Self.trimmed(profile.workgroupName).isEmpty { profile.workgroupName = workgroup.name }
        }
    }

    /// `host:port/database`, `host:port` or `host/database` taken apart; nil when the text is none of these.
    private static func hostPortDatabase(_ text: String) -> (host: String, port: String?, database: String?)? {
        guard !text.contains(where: \.isWhitespace), !text.hasPrefix("[") else { return nil }
        var rest = Substring(text)
        var database: String?
        if let slash = rest.firstIndex(of: "/") {
            database = String(rest[rest.index(after: slash)...])
            rest = rest[..<slash]
            guard let name = database, !name.isEmpty, !name.contains("/") else { return nil }
        }
        var port: String?
        if let colon = rest.firstIndex(of: ":") {
            port = String(rest[rest.index(after: colon)...])
            rest = rest[..<colon]
            guard let digits = port, !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        }
        guard !rest.isEmpty, port != nil || database != nil else { return nil }
        return (String(rest), port, database)
    }

    // MARK: Helpers

    /// Whether the host is this Mac: localhost, 127.x.x.x or ::1. A local Redshift stand-in may go without TLS.
    var isLoopbackHost: Bool { Self.isLoopback(Self.trimmed(profile.host)) }

    static func isLoopback(_ host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return host == "localhost" || host == "::1" || (host.hasPrefix("127.") && host.split(separator: ".").count == 4)
    }

    /// Whether the sign-in gets its credentials through AWS (IAM credentials, AWS Secrets Manager, or single sign-on
    /// through IAM), which can also find the endpoint from the cluster's identifier or the workgroup's name and the Region,
    /// as `jdbc:redshift:iam://examplecluster:us-west-2/dev` does: the host may then be left empty.
    var findsEndpointThroughAWS: Bool {
        switch signIn {
        case .iam, .secretsManager: true
        case .browserSSO: sso.signsInThroughIAM
        case .password, .identityProviderToken: false
        }
    }

    /// Whether the AWS Region may come from the AWS profile when the connection names none: the sign-in's AWS keys come
    /// from a named profile, whose `region` the Kit falls back on.
    var regionMayComeFromAWSProfile: Bool { signIn.usesAWSKeys && awsKeys == .profile }

    /// Whether the host is an IP address (or this Mac), which names no cluster, workgroup or custom domain.
    var hostIsAddress: Bool {
        let host = Self.trimmed(profile.host)
        return isLoopbackHost || host.contains(":") || (!host.isEmpty && host.allSatisfy { ($0.isASCII && $0.isNumber) || $0 == "." })
    }

    private static func tokenOwner(of authentication: RedshiftAuthentication) -> String {
        switch authentication {
        case .browserSSO(let settings):
            switch settings.kind {
            case .saml: "saml"
            case .oidc: ["oidc", settings.issuerURL, settings.authorizationURL, settings.tokenURL, settings.clientID, settings.scope].joined(separator: "|")
            case .identityCenter: ["identityCenter", settings.issuerURL, settings.region].joined(separator: "|")
            }
        case .identityProviderToken(let settings):
            ["token", settings.source.rawValue, settings.authority, settings.tenantID, settings.clientID, settings.scope].joined(separator: "|")
        case .password, .secretsManager, .iam:
            ""
        }
    }

    /// Names separated by commas, trimmed, the empty ones left out.
    static func list(_ text: String) -> [String] {
        text.split(separator: ",").map { trimmed(String($0)) }.filter { !$0.isEmpty }
    }

    static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}
