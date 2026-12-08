import Foundation
import PuggleDBKit

/// Where a DynamoDB connection's AWS keys come from, as the AWS tab offers them.
enum DynamoDBConnectionAWSKeys: String, CaseIterable, Identifiable {
    case accessKey, environment, profile, identityCenter, saml, webIdentity, localPlaceholder

    var id: Self { self }

    init(_ source: AWSKeySource) {
        switch source {
        case .accessKey: self = .accessKey
        case .environment: self = .environment
        case .profile: self = .profile
        case .identityCenter: self = .identityCenter
        case .saml: self = .saml
        case .webIdentity: self = .webIdentity
        case .localPlaceholder: self = .localPlaceholder
        }
    }

    /// Its name on the tab, as the Kit names the source.
    var title: String {
        switch self {
        case .accessKey: AWSKeySource.accessKey(accessKeyID: "").displayName
        case .environment: AWSKeySource.environment.displayName
        case .profile: AWSKeySource.profile(name: "").displayName
        case .identityCenter: AWSKeySource.identityCenter(AWSIdentityCenterSettings()).displayName
        case .saml: AWSKeySource.saml(AWSSAMLFederationSettings()).displayName
        case .webIdentity: AWSKeySource.webIdentity(AWSWebIdentitySettings()).displayName
        case .localPlaceholder: AWSKeySource.localPlaceholder(accessKeyID: "").displayName
        }
    }

    /// Whether getting keys this way asks AWS (or an identity provider): never on a DynamoDB local connection.
    var signsInToAWS: Bool {
        switch self {
        case .identityCenter, .saml, .webIdentity: true
        case .accessKey, .environment, .profile, .localPlaceholder: false
        }
    }

    /// Whether it signs in in the browser, with the browser's port and wait.
    var usesBrowser: Bool { signsInToAWS }
}

/// An Amazon DynamoDB connection's settings in the editor: where requests go (an AWS Region, DynamoDB local, a custom
/// endpoint or a DAX cluster), with its numbers as typed; where the AWS keys come from and each source's settings (kept
/// while another is chosen); the IAM role taken on with them; and the secrets the keychain keeps: the secret access key
/// and session token, an OpenID Connect client's secret, SSH's and the proxy's. A refresh token a sign-in gave stays while
/// the source it belongs to does. MFA codes and temporary keys a sign-in gets are never here.
struct DynamoDBConnectionDraft: Equatable {
    var profile: DynamoDBProfile
    var folderID: UUID?
    var tags: [ConnectionTag] = []
    var keys: DynamoDBConnectionAWSKeys = .accessKey
    var accessKeyID = ""
    /// The AWS profile's name; empty for "default".
    var awsProfileName = ""
    /// DynamoDB local's placeholder key ID; empty for "local".
    var localAccessKeyID = ""
    /// Each sign-in's own settings, kept while another is chosen.
    var identityCenter = AWSIdentityCenterSettings()
    var saml = AWSSAMLFederationSettings()
    var webIdentity = AWSWebIdentitySettings()
    /// The port of this Mac the browser comes back to after signing in; empty for 7890.
    var listenPort = ""
    /// How long PuggleDB waits for the browser, in seconds; empty for 120.
    var responseTimeout = ""
    /// How long a SAML or OpenID Connect sign-in's role session lasts, in seconds; empty for AWS's hour.
    var federationDuration = ""
    /// Whether an IAM role is taken on with the keys, and its settings.
    var takesRole = false
    var role = AWSAssumeRoleSettings()
    /// How long the role's session lasts, in seconds; empty for AWS's hour.
    var roleDuration = ""
    /// The DAX cluster's endpoint, TLS and name.
    var dax = DynamoDBDAXSettings()
    /// How long a request's try may wait, in seconds; empty for 30.
    var requestTimeout = ""
    /// How many tries a request gets; empty for 4.
    var maxAttempts = ""
    /// Settings PuggleDB has no field for, kept as written.
    var parameters: [ParameterRow] = []
    var awsSecretAccessKey = ""
    var awsSessionToken = ""
    var clientSecret = ""
    var sshPassword = ""
    var sshPrivateKey: Data?
    var sshPrivateKeyPassphrase = ""
    var proxyPassword = ""
    /// When pasted temporary keys expire, as the text they came in said; nil when it didn't.
    var pastedExpiration: Date?
    /// The refresh token the connection's sign-ins kept, as read from the keychain.
    var keptTokens = ConnectionSecrets()
    /// Saved secrets not read yet, kept as they are when saving.
    var unseenSecrets: Set<SecretKind> = []
    /// Whose the kept refresh token is: the source and where it signs in, when the connection was opened.
    private var tokenOwner = ""

    /// A new connection to Amazon DynamoDB in an AWS Region, with an access key.
    init() {
        self.init(profile: DynamoDBProfile(), folderID: nil)
    }

    /// A saved connection.
    init(saved: SavedConnection) {
        self.init(profile: saved.dynamoDB ?? DynamoDBProfile(id: saved.id, name: saved.name), folderID: saved.folderID)
        tags = saved.tags
    }

    /// A new connection from a connection string (a `dynamodb://` or `dax://` link, an endpoint's address, a table's
    /// ARN, exported AWS keys), with the keys' secrets. Throws why the text can't be read.
    init(parsing text: String, library: LibraryModel) throws {
        let parsed = try DynamoDBConnectionString.parse(text.trimmingCharacters(in: .whitespacesAndNewlines))
        var profile = parsed.profile
        profile.id = DynamoDBProfile.ID(UUID())
        profile.color = .default
        profile.name = library.library.unusedName(profile.suggestedName)
        self.init(profile: profile, folderID: nil)
        takeSecrets(of: parsed)
    }

    private init(profile: DynamoDBProfile, folderID: UUID?) {
        self.profile = profile
        self.folderID = folderID
        load(profile)
        tokenOwner = Self.tokenOwner(of: profile.aws.keys)
    }

    /// Shows a profile's settings in the fields. The settings of a source it doesn't use stay as they were.
    private mutating func load(_ loaded: DynamoDBProfile) {
        profile = loaded
        keys = DynamoDBConnectionAWSKeys(loaded.aws.keys)
        switch loaded.aws.keys {
        case .accessKey(let id):
            accessKeyID = id
        case .environment:
            break
        case .profile(let name):
            awsProfileName = name == "default" ? "" : name
        case .identityCenter(let settings):
            identityCenter = settings
            loadBrowser(port: settings.listenPort, timeout: settings.responseTimeoutSeconds)
        case .saml(let settings):
            saml = settings
            federationDuration = settings.durationSeconds.map(String.init) ?? ""
            loadBrowser(port: settings.listenPort, timeout: settings.responseTimeoutSeconds)
        case .webIdentity(let settings):
            webIdentity = settings
            federationDuration = settings.durationSeconds.map(String.init) ?? ""
            loadBrowser(port: settings.listenPort, timeout: settings.responseTimeoutSeconds)
        case .localPlaceholder(let id):
            localAccessKeyID = id == AWSKeySource.defaultLocalAccessKeyID ? "" : id
        }
        if let layer = loaded.aws.assumeRole, !layer.roleARN.trimmingCharacters(in: .whitespaces).isEmpty {
            takesRole = true
            role = layer
            roleDuration = layer.durationSeconds.map(String.init) ?? ""
        } else {
            takesRole = false
        }
        dax = loaded.dax ?? DynamoDBDAXSettings()
        requestTimeout = loaded.requestTimeoutSeconds == DynamoDBProfile.defaultRequestTimeoutSeconds ? "" : String(loaded.requestTimeoutSeconds)
        maxAttempts = loaded.maxAttempts == DynamoDBProfile.defaultMaxAttempts ? "" : String(loaded.maxAttempts)
        parameters = loaded.extraParameters.sorted { $0.key < $1.key }.map { ParameterRow(key: $0.key, value: $0.value) }
    }

    private mutating func loadBrowser(port: Int, timeout: Int) {
        listenPort = port == AWSBrowserSignInDefaults.listenPort ? "" : String(port)
        responseTimeout = timeout == AWSBrowserSignInDefaults.responseTimeoutSeconds ? "" : String(timeout)
    }

    // MARK: What's saved

    /// The source as chosen, with its fields trimmed and its numbers read.
    var keySource: AWSKeySource {
        let port = Int(listenPort) ?? AWSBrowserSignInDefaults.listenPort
        let wait = Int(responseTimeout) ?? AWSBrowserSignInDefaults.responseTimeoutSeconds
        switch keys {
        case .accessKey:
            return .accessKey(accessKeyID: Self.trimmed(accessKeyID))
        case .environment:
            return .environment
        case .profile:
            return .profile(name: effectiveAWSProfileName)
        case .identityCenter:
            var settings = identityCenter
            for field in [\AWSIdentityCenterSettings.startURL, \.region, \.accountID, \.roleName, \.clientDisplayName] {
                settings[keyPath: field] = Self.trimmed(settings[keyPath: field])
            }
            settings.region = settings.region.lowercased()
            settings.listenPort = port
            settings.responseTimeoutSeconds = wait
            return .identityCenter(settings)
        case .saml:
            var settings = saml
            settings.loginURL = Self.trimmed(settings.loginURL)
            settings.preferredRole = Self.trimmed(settings.preferredRole)
            settings.listenPath = Self.trimmed(settings.listenPath)
            settings.listenPort = port
            settings.responseTimeoutSeconds = wait
            settings.durationSeconds = Int(federationDuration)
            return .saml(settings)
        case .webIdentity:
            var settings = webIdentity
            for field in [\AWSWebIdentitySettings.issuerURL, \.authorizationURL, \.tokenURL, \.clientID, \.scope, \.roleARN, \.roleSessionName] {
                settings[keyPath: field] = Self.trimmed(settings[keyPath: field])
            }
            settings.listenPort = port
            settings.responseTimeoutSeconds = wait
            settings.durationSeconds = Int(federationDuration)
            return .webIdentity(settings)
        case .localPlaceholder:
            let id = Self.trimmed(localAccessKeyID)
            return .localPlaceholder(accessKeyID: id.isEmpty ? AWSKeySource.defaultLocalAccessKeyID : id)
        }
    }

    /// The role taken on with the keys, its fields trimmed; nil when none is.
    var assumeRole: AWSAssumeRoleSettings? {
        guard takesRole, profile.deployment != .local else { return nil }
        var layer = role
        for field in [\AWSAssumeRoleSettings.roleARN, \.externalID, \.mfaSerial, \.roleSessionName] {
            layer[keyPath: field] = Self.trimmed(layer[keyPath: field])
        }
        layer.durationSeconds = Int(roleDuration)
        return layer.roleARN.isEmpty ? nil : layer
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

    /// The profile to save or test: fields trimmed, numbers read, and only the deployment's own settings kept.
    func makeProfile() -> DynamoDBProfile {
        var made = profile
        made.name = Self.trimmed(profile.name)
        made.region = Self.trimmed(profile.region).lowercased()
        made.accountID = Self.trimmed(profile.accountID)
        made.endpointURL = [.local, .customEndpoint].contains(profile.deployment) ? Self.trimmed(profile.endpointURL) : ""
        made.streamsEndpointURL = profile.deployment == .customEndpoint ? Self.trimmed(profile.streamsEndpointURL) : ""
        if profile.deployment == .local || profile.deployment == .customEndpoint {
            made.usesFIPS = false
            made.usesDualStack = false
        }
        if profile.deployment == .dax {
            var cluster = dax
            cluster.clusterEndpoint = Self.trimmed(cluster.clusterEndpoint)
            cluster.clusterName = Self.trimmed(cluster.clusterName)
            made.dax = cluster
        } else {
            made.dax = nil
        }
        made.aws = AWSConnectionSettings(keys: keySource, assumeRole: assumeRole)
        made.requestTimeoutSeconds = Int(requestTimeout).map { max($0, 1) } ?? DynamoDBProfile.defaultRequestTimeoutSeconds
        made.maxAttempts = Int(maxAttempts).map { min(max($0, 1), 10) } ?? DynamoDBProfile.defaultMaxAttempts
        made.extraParameters = namedParameters
        return made
    }

    /// The secrets to save and sign in with: the access key's, the OpenID Connect client's, SSH's and the proxy's, and
    /// the refresh token a sign-in kept while its source still signs in at the same place.
    var secrets: ConnectionSecrets {
        let ssh = profile.transport == .ssh ? profile.ssh : nil
        let source = keySource
        let usesKey = keys == .accessKey
        let tokenHolds = Self.tokenOwner(of: source) == tokenOwner && !tokenOwner.isEmpty
        return ConnectionSecrets(
            sshPassword: ssh?.authMethod == .password && !sshPassword.isEmpty ? sshPassword : nil,
            sshPrivateKey: ssh?.authMethod == .privateKey ? sshPrivateKey : nil,
            sshPrivateKeyPassphrase: ssh?.authMethod == .privateKey && sshPrivateKey != nil && !sshPrivateKeyPassphrase.isEmpty ? sshPrivateKeyPassphrase : nil,
            proxyPassword: profile.proxy != nil && !proxyPassword.isEmpty ? proxyPassword : nil,
            awsSessionToken: usesKey && !awsSessionToken.isEmpty ? awsSessionToken : nil,
            clientSecret: keys == .webIdentity && !clientSecret.isEmpty ? clientSecret : nil,
            awsSecretAccessKey: usesKey && !awsSecretAccessKey.isEmpty ? awsSecretAccessKey : nil,
            oauthRefreshToken: tokenHolds ? keptTokens.oauthRefreshToken : nil
        )
    }

    /// What a kept refresh token belongs to: IAM Identity Center's start URL and region, an OpenID Connect client, or an
    /// AWS profile (PuggleDB's own IAM Identity Center sign-in for it); empty for a source that keeps none.
    static func tokenOwner(of source: AWSKeySource) -> String {
        switch source {
        case .identityCenter(let settings): ["identityCenter", trimmed(settings.startURL), trimmed(settings.region).lowercased()].joined(separator: "\n")
        case .webIdentity(let settings):
            ["oidc", trimmed(settings.issuerURL), trimmed(settings.tokenURL), trimmed(settings.clientID)].joined(separator: "\n")
        case .profile(let name): "profile\n" + (trimmed(name).isEmpty ? "default" : trimmed(name))
        case .accessKey, .environment, .saml, .localPlaceholder: ""
        }
    }

    // MARK: Connection strings

    /// The `dynamodb://` or `dax://` link the settings make, which never holds a secret.
    var connectionString: String { DynamoDBConnectionString.format(makeProfile()) }

    /// Fills in the settings from a connection string: where requests go, the region, the source of the keys and the
    /// role it names, and pasted keys' secrets. The name, color, TLS, SSH and proxy stay. Throws why it can't be read.
    mutating func apply(connectionString text: String) throws {
        let parsed = try DynamoDBConnectionString.parse(Self.trimmed(text))
        var read = parsed.profile
        read.id = profile.id
        read.name = profile.name
        read.color = profile.color
        read.tls = profile.tls
        read.transport = profile.transport
        read.ssh = profile.ssh
        read.proxy = profile.proxy
        read.isReadOnly = profile.isReadOnly
        read.lastConnectedAt = profile.lastConnectedAt
        // A string that names no keys (an endpoint's address, a table's ARN) keeps the ones chosen.
        if !Self.namesKeys(text) { read.aws = AWSConnectionSettings(keys: keySource, assumeRole: assumeRole) }
        load(read)
        takeSecrets(of: parsed)
    }

    /// `export AWS_…` lines (or a credential process's JSON) pasted into the access key ID field: the key, its secret and
    /// session token, and when they expire, with the region when the settings have none. Where requests go stays. False
    /// when the text isn't AWS keys.
    mutating func takePastedKeys(_ text: String) -> Bool {
        guard let parsed = try? DynamoDBConnectionString.parse(Self.trimmed(text)), parsed.secrets.awsSecretAccessKey != nil,
              case .accessKey(let id) = parsed.profile.aws.keys else { return false }
        keys = .accessKey
        accessKeyID = id
        if Self.trimmed(profile.region).isEmpty { profile.region = parsed.profile.region }
        takeSecrets(of: parsed)
        return true
    }

    /// Pasted keys' secret and session token, and when they expire.
    private mutating func takeSecrets(of parsed: DynamoDBConnectionString.Parsed) {
        if let secret = parsed.secrets.awsSecretAccessKey {
            awsSecretAccessKey = secret
            awsSessionToken = parsed.secrets.awsSessionToken ?? ""
            unseenSecrets.subtract([.awsSecretAccessKey, .awsSessionToken])
        }
        pastedExpiration = parsed.expiration
    }

    /// Whether a connection string says where the keys come from: pasted keys, or a link's `access_key_id`, `profile`,
    /// `aws_credentials` or `role_arn`.
    private static func namesKeys(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains("aws_access_key_id") || lower.contains("accesskeyid") { return true }
        return ["access_key_id=", "profile=", "aws_credentials=", "role_arn="].contains { lower.contains($0) }
    }

    /// The Endpoint field (a custom endpoint's or DynamoDB local's). A connection string pasted there fills in the
    /// settings it names.
    mutating func typeEndpoint(_ text: String) {
        let trimmed = Self.trimmed(text)
        let isPaste = text.count > profile.endpointURL.count + 1
        if isPaste, trimmed.lowercased().hasPrefix("dynamodb://") || trimmed.lowercased().hasPrefix("dax") || trimmed.hasPrefix("arn:")
            || trimmed.contains("AWS_ACCESS_KEY_ID") {
            if (try? apply(connectionString: trimmed)) != nil { return }
        }
        profile.endpointURL = text
    }

    /// The DAX cluster's endpoint field: `daxs://` or `dax://` pasted there says whether it takes TLS, and a cluster
    /// endpoint names its region.
    mutating func typeClusterEndpoint(_ text: String) {
        dax.clusterEndpoint = text
        let trimmed = Self.trimmed(text).lowercased()
        if trimmed.hasPrefix("daxs://") { dax.usesTLS = true } else if trimmed.hasPrefix("dax://") { dax.usesTLS = false }
        if profile.region.isEmpty, let parsed = try? DynamoDBConnectionString.parse(Self.trimmed(text)), parsed.profile.deployment == .dax {
            profile.region = parsed.profile.region
        }
    }

    /// Fills in the DAX cluster chosen with Choose Cluster…: its cluster endpoint, whether it takes TLS, and its name.
    mutating func adopt(_ cluster: DynamoDBDAXSettings) {
        dax = cluster
    }

    // MARK: Helpers

    static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
