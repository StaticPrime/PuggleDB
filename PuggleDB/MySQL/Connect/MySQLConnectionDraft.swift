import AppKit
import PuggleDBKit

/// How an Amazon Aurora MySQL connection signs in, as the editor's Sign In menu chooses it: one for each
/// `MySQLAuthentication` case, without the case's settings, which the draft keeps in fields of their own so that
/// switching back keeps what was typed.
enum MySQLSignInMethod: String, CaseIterable, Identifiable {
    case password, awsIAM, secretsManager

    var id: Self { self }

    init(_ authentication: MySQLAuthentication) {
        switch authentication {
        case .password: self = .password
        case .awsIAM: self = .awsIAM
        case .secretsManager: self = .secretsManager
        }
    }

    /// What the menu calls it, as the Kit names the sign-in: "Password", "AWS IAM", "AWS Secrets Manager".
    var title: String {
        switch self {
        case .password: MySQLAuthentication.password(user: "").displayName
        case .awsIAM: MySQLAuthentication.awsIAM(user: "").displayName
        case .secretsManager: MySQLAuthentication.secretsManager(secretID: "").displayName
        }
    }

    /// Whether it needs the connection's AWS keys to sign in.
    var usesAWS: Bool { self != .password }
}

/// An Amazon Aurora MySQL connection being made or edited: its settings, plus what the form shows separately (the port
/// as typed, each sign-in's settings, the AWS keys, the other settings as rows, the tags, and the secrets).
struct MySQLConnectionDraft: Equatable {
    var profile: MySQLProfile
    var folderID: UUID?
    var tags: [ConnectionTag] = []
    /// The port as typed; empty means 3306.
    var port: String
    /// How the connection signs in; each way's settings are the fields below.
    var signIn: MySQLSignInMethod
    /// The MySQL account that signs in with a password.
    var user = ""
    /// The database account that signs in with an IAM token (made `IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS'`).
    var iamUser = ""
    /// The AWS Secrets Manager secret holding the user name and password: its name or ARN.
    var secretID = ""
    /// The AWS access key ID; its secret access key and session token are keychain items.
    var accessKeyID = ""
    /// Whether the AWS keys come from the `AWS_*` environment variables (PuggleDB opened from Terminal) instead.
    var usesEnvironmentKeys = false
    /// The password (a keychain item).
    var password = ""
    var awsSecretAccessKey = ""
    var awsSessionToken = ""
    var clientCertificate: Data?
    var clientCertificateName: String?
    var clientCertificatePassword = ""
    var sshPassword = ""
    var sshPrivateKey: Data?
    var sshPrivateKeyPassphrase = ""
    var proxyPassword = ""
    /// The connection settings PuggleDB has no field for, as rows.
    var parameters: [ParameterRow]
    /// The cluster chosen with Choose Cluster… while editing: its endpoints to choose between, and its managed secret.
    /// Never saved (the settings keep what they need of it).
    var chosenCluster: AuroraCluster?

    /// A new Amazon Aurora MySQL connection: no host yet, TLS that verifies the identity against the Amazon RDS
    /// authorities, AWS settings in the default region.
    init(kind: DatabaseKind = .auroraMySQL) {
        var profile = MySQLProfile(id: MySQLProfile.ID(UUID()), kind: kind, host: "")
        profile.authentication = .password(user: "")
        self.init(profile: profile, folderID: nil)
    }

    /// A saved connection.
    init(saved: SavedConnection) {
        self.init(profile: saved.mySQL ?? MySQLProfile(id: saved.id, name: saved.name, kind: .auroraMySQL), folderID: saved.folderID)
        tags = saved.tags
    }

    private init(profile: MySQLProfile, folderID: UUID?) {
        self.profile = profile
        self.folderID = folderID
        port = profile.port.map(String.init) ?? ""
        signIn = MySQLSignInMethod(profile.authentication)
        parameters = profile.extraParameters.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { ParameterRow(key: $0.key, value: $0.value) }
        adopt(profile.authentication)
        switch profile.aws?.credentials {
        case .accessKey(let id)?: accessKeyID = id
        case .environment?: usesEnvironmentKeys = true
        case nil: break
        }
    }

    /// A new connection from a connection string (a `mysql://` link or `key=value` settings, read by the Kit), with the
    /// string's password: an Amazon Aurora MySQL connection, with AWS settings for the host's region. Throws why the
    /// string can't be read.
    init(parsing text: String, library: LibraryModel) throws {
        let parsed = try MySQLConnectionString.parse(text)
        var profile = parsed.profile
        profile.id = MySQLProfile.ID(UUID())
        profile.color = .default
        profile.kind = .auroraMySQL
        if profile.aws == nil { profile.aws = MySQLAWSSettings(region: RDSAuthToken.region(fromHost: profile.host) ?? MySQLAWSSettings.defaultRegion) }
        profile.name = library.library.unusedName(profile.suggestedName)
        self.init(profile: profile, folderID: nil)
        if let secret = parsed.password { password = secret }
    }

    /// A new connection to an Aurora endpoint's host name as pasted ("…cluster-….rds.amazonaws.com", with a port
    /// after a colon or not): its region from the name.
    init(host text: String, library: LibraryModel) {
        self.init()
        let parts = Self.hostAndPort(text)
        profile.host = parts.host
        port = parts.port
        if let region = RDSAuthToken.region(fromHost: parts.host) { profile.aws?.region = region }
        profile.name = library.library.unusedName(profile.suggestedName)
    }

    /// Fills in each sign-in's fields from the settings, and chooses the sign-in.
    private mutating func adopt(_ authentication: MySQLAuthentication) {
        signIn = MySQLSignInMethod(authentication)
        switch authentication {
        case .password(let user): self.user = user
        case .awsIAM(let user): iamUser = user
        case .secretsManager(let secretID): self.secretID = secretID
        }
    }

    // MARK: Pasted text

    /// Whether text is something to make an Amazon Aurora MySQL connection from, so a paste or a link goes to this
    /// editor: a `mysql://` (or `jdbc:mysql://`) link, or an Amazon RDS host name, as the cluster’s page in AWS shows
    /// an endpoint (`….rds.amazonaws.com`, a port after it or not), unless its port is another kind's (PostgreSQL's
    /// 5432, SQL Server's 1433). Read here rather than by the Kit, so routing a paste never depends on it.
    static func looksLikeConnectionString(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("mysql://") || lowered.hasPrefix("jdbc:mysql://") { return true }
        return isRDSHost(trimmed)
    }

    /// Whether text is an Amazon RDS host name on its own (with a port after a colon or not), as an Aurora endpoint is:
    /// `puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com:3306`. Another kind's default port (5432, 1433)
    /// says it's that kind's.
    static func isRDSHost(_ text: String) -> Bool {
        let parts = hostAndPort(text.trimmingCharacters(in: .whitespacesAndNewlines))
        let host = parts.host.lowercased()
        guard !host.isEmpty, host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." }) else { return false }
        guard host.hasSuffix(".rds.amazonaws.com") || host.hasSuffix(".rds.amazonaws.com.cn") else { return false }
        return parts.port != "5432" && parts.port != "1433"
    }

    /// A host name and the port typed after it (`host:3306`), or the host alone with an empty port.
    static func hostAndPort(_ text: String) -> (host: String, port: String) {
        // A bare IPv6 address has colons of its own: only one in brackets has a port after it.
        let colons = text.filter { $0 == ":" }.count
        guard let colon = text.lastIndex(of: ":"), colons == 1 || text.hasPrefix("[") else { return (text, "") }
        let port = String(text[text.index(after: colon)...])
        guard !port.isEmpty, port.allSatisfy(\.isNumber) else { return (text, "") }
        var host = String(text[..<colon])
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return (host, port)
    }

    /// What's typed in the Host field: an Aurora endpoint with its port (`host:3306`) fills in both, an RDS name sets the
    /// region it's in, and a host that isn't the chosen cluster's endpoint is the host as typed.
    mutating func typeHost(_ text: String) {
        var host = text
        if Self.isRDSHost(text) {
            let parts = Self.hostAndPort(text.trimmingCharacters(in: .whitespacesAndNewlines))
            host = parts.host
            if !parts.port.isEmpty { port = parts.port }
            if let region = RDSAuthToken.region(fromHost: host), profile.aws != nil { profile.aws?.region = region }
        }
        guard host != profile.host else { return }
        profile.host = host
        if profile.aws != nil {
            profile.aws?.endpoint = chosenCluster?.endpointChoice(forHost: host.trimmingCharacters(in: .whitespaces)) ?? .manual
        }
    }

    // MARK: The cluster

    /// Fills in the settings from a cluster chosen with Choose Cluster… and one of its endpoints: the host and port, the
    /// cluster and endpoint, its managed secret, the master user when no one signs in yet, and Secrets Manager's secret
    /// when that's the sign-in and none is set.
    mutating func adopt(cluster: AuroraCluster, endpoint: AuroraEndpointChoice) {
        chosenCluster = cluster
        if let address = cluster.address(for: endpoint) { profile.host = address }
        let instancePort = endpoint.instanceID.flatMap { id in cluster.instances.first { $0.id == id }?.port }
        port = (instancePort ?? cluster.port) == MySQLProfile.defaultPort ? "" : String(instancePort ?? cluster.port)
        var aws = profile.aws ?? MySQLAWSSettings()
        aws.clusterIdentifier = cluster.identifier
        aws.clusterResourceID = cluster.resourceID.isEmpty ? nil : cluster.resourceID
        aws.endpoint = endpoint
        aws.managedSecretARN = cluster.masterUserSecretARN
        if let region = RDSAuthToken.region(fromHost: profile.host) { aws.region = region }
        profile.aws = aws
        if user.trimmingCharacters(in: .whitespaces).isEmpty { user = cluster.masterUsername }
        if signIn == .secretsManager, secretID.trimmingCharacters(in: .whitespaces).isEmpty, let secret = cluster.masterUserSecretARN { secretID = secret }
        if profile.name.trimmingCharacters(in: .whitespaces).isEmpty {
            profile.name = cluster.identifier + (endpoint == .writer ? "" : " (" + Self.endpointName(endpoint) + ")")
        }
    }

    /// An endpoint's short name, for a connection's name: "reader", "analytics", "instance-2".
    static func endpointName(_ endpoint: AuroraEndpointChoice) -> String {
        switch endpoint {
        case .writer: "writer"
        case .reader: "reader"
        case .custom(let name): name
        case .instance(let id): id
        case .manual: "host"
        }
    }

    /// The cluster's managed master secret, as the chosen cluster or the saved settings know it.
    var managedSecretARN: String? { chosenCluster?.masterUserSecretARN ?? profile.aws?.managedSecretARN }

    /// Chooses how the connection signs in (the Sign In menu): AWS Secrets Manager starts with the cluster's managed
    /// secret when no secret is typed yet.
    mutating func chooseSignIn(_ method: MySQLSignInMethod) {
        signIn = method
        if method == .secretsManager, secretID.trimmingCharacters(in: .whitespaces).isEmpty, let secret = managedSecretARN { secretID = secret }
    }

    // MARK: Saving

    /// The sign-in as the settings keep it, from the chosen way's fields.
    var authentication: MySQLAuthentication {
        switch signIn {
        case .password: .password(user: user.trimmingCharacters(in: .whitespaces))
        case .awsIAM: .awsIAM(user: iamUser.trimmingCharacters(in: .whitespaces))
        case .secretsManager: .secretsManager(secretID: secretID.trimmingCharacters(in: .whitespaces))
        }
    }

    /// The settings to save: the host and port as typed, the sign-in from its fields, the AWS keys' source, and the other
    /// settings from their rows. Empty optional fields are nil, and an empty application name is PuggleDB's.
    func makeProfile() -> MySQLProfile {
        var made = profile
        made.name = profile.name.trimmingCharacters(in: .whitespaces)
        made.host = profile.host.trimmingCharacters(in: .whitespaces)
        made.port = Int(port.trimmingCharacters(in: .whitespaces))
        made.database = profile.database.trimmingCharacters(in: .whitespaces)
        made.authentication = authentication
        made.tls.usesClientCertificate = clientCertificate != nil
        if var aws = made.aws ?? (made.kind == .auroraMySQL ? MySQLAWSSettings() : nil) {
            aws.region = aws.region.trimmingCharacters(in: .whitespaces).lowercased()
            aws.credentials = usesEnvironmentKeys ? .environment : .accessKey(accessKeyID: accessKeyID.trimmingCharacters(in: .whitespaces))
            made.aws = aws
        }
        let application = profile.applicationName.trimmingCharacters(in: .whitespaces)
        made.applicationName = application.isEmpty ? "PuggleDB" : application
        made.sessionTimeZone = Self.trimmedOrNil(profile.sessionTimeZone)
        made.sqlMode = Self.trimmedOrNil(profile.sqlMode)
        made.extraParameters = Dictionary(namedParameters.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
        return made
    }

    /// The secrets the settings use, for the keychain: those a setting no longer uses are left out (and so removed).
    /// The AWS keys are kept whenever they're typed, since the cluster's actions use them whatever the sign-in.
    var secrets: ConnectionSecrets {
        let ssh = profile.transport == .ssh ? profile.ssh : nil
        let keys = !usesEnvironmentKeys
        return ConnectionSecrets(
            password: signIn == .password && !password.isEmpty ? password : nil,
            clientCertificate: clientCertificate,
            clientCertificatePassword: clientCertificate == nil || clientCertificatePassword.isEmpty ? nil : clientCertificatePassword,
            sshPassword: ssh?.authMethod == .password && !sshPassword.isEmpty ? sshPassword : nil,
            sshPrivateKey: ssh?.authMethod == .privateKey ? sshPrivateKey : nil,
            sshPrivateKeyPassphrase: ssh?.authMethod == .privateKey && sshPrivateKey != nil && !sshPrivateKeyPassphrase.isEmpty ? sshPrivateKeyPassphrase : nil,
            proxyPassword: profile.proxy != nil && !proxyPassword.isEmpty ? proxyPassword : nil,
            awsSessionToken: keys && !awsSessionToken.isEmpty ? awsSessionToken : nil,
            awsSecretAccessKey: keys && !awsSecretAccessKey.isEmpty ? awsSecretAccessKey : nil
        )
    }

    /// The other settings that have a name, trimmed, in the editor's order.
    var namedParameters: [(key: String, value: String)] {
        parameters.compactMap { row in
            let key = row.key.trimmingCharacters(in: .whitespaces)
            return key.isEmpty ? nil : (key, row.value.trimmingCharacters(in: .whitespaces))
        }
    }

    /// The connection string the settings make, without the password (the Kit writes it).
    var connectionString: String { MySQLConnectionString.format(makeProfile()) }

    /// Fills the form from a connection string (Connection String…): the host, port, database, user, TLS mode and the
    /// string's other settings. The name, color, folder, tags, the AWS settings, SSH and proxy, the certificates, and
    /// PuggleDB's own settings stay. So does the password unless the string has one.
    mutating func apply(connectionString text: String) throws {
        let parsed = try MySQLConnectionString.parse(text)
        let read = parsed.profile
        profile.host = read.host
        port = read.port.map(String.init) ?? ""
        profile.database = read.database
        profile.tlsMode = read.tlsMode
        profile.connectTimeoutSeconds = read.connectTimeoutSeconds
        profile.sessionTimeZone = read.sessionTimeZone
        profile.sqlMode = read.sqlMode
        parameters = read.extraParameters.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { ParameterRow(key: $0.key, value: $0.value) }
        if case .password(let name) = read.authentication, !name.isEmpty {
            signIn = .password
            user = name
        }
        if let secret = parsed.password { password = secret }
        if let region = RDSAuthToken.region(fromHost: read.host), profile.aws != nil { profile.aws?.region = region }
    }

    private static func trimmedOrNil(_ text: String?) -> String? {
        let trimmed = text?.trimmingCharacters(in: .whitespaces) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}

extension AuroraEndpointChoice {
    /// The instance's identifier, for an instance's own endpoint.
    var instanceID: String? {
        if case .instance(let id) = self { id } else { nil }
    }
}
