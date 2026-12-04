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

    /// The ways a kind of connection signs in, as its Sign In menu offers them: Aurora's every one; MariaDB's a password
    /// (which covers each of MariaDB's own sign-ins, as the server asks) or an IAM token, for Amazon RDS for MariaDB.
    static func choices(for kind: DatabaseKind) -> [MySQLSignInMethod] {
        kind == .mariaDB ? [.password, .awsIAM] : allCases
    }
}

/// A MySQL or Amazon Aurora MySQL connection being made or edited: its settings, plus what the form shows separately
/// (the port as typed, each sign-in's settings, the AWS keys, the other settings as rows, the tags, and the secrets). A
/// MySQL connection signs in with a password and never has AWS settings; only Aurora's has the cluster, the AWS keys and
/// the IAM and Secrets Manager sign-ins.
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
    /// The kinds of secret the keychain may hold that the form hasn't shown: every one until they're read (or when they
    /// can't be), then those typed over meanwhile. Saving leaves them there unless they're typed, and the settings that use
    /// one (a client certificate, an SSH key) stay as they were.
    var unseenSecrets: Set<SecretKind> = []
    /// The connection settings PuggleDB has no field for, as rows.
    var parameters: [ParameterRow]
    /// The cluster chosen with Choose Cluster… while editing: its endpoints to choose between, and its managed secret.
    /// Never saved (the settings keep what they need of it).
    var chosenCluster: AuroraCluster?
    /// The host the settings' cluster is for, with the AWS settings that name it: as the connection was opened, or its
    /// cluster chosen. What's typed or pasted over the host is compared with it (`followHost`).
    private var home: ClusterHome?

    /// A host, and the AWS settings with the cluster it's for.
    private struct ClusterHome: Equatable {
        var host: String
        var aws: MySQLAWSSettings
    }

    /// The settings from before a connection string (or a link) set something to look at first (`stringCautions`), until
    /// it's kept or removed; nil when there's nothing to look at.
    private(set) var beforeString: MySQLProfile?

    /// A new connection, with its kind's defaults (`MySQLProfile.init`): for Amazon Aurora MySQL, no host yet, TLS that
    /// verifies the identity against the Amazon RDS authorities and AWS settings in the default region; for MySQL, a server
    /// on this Mac (localhost), TLS whenever the server offers it, checked against the Mac's authorities once a mode
    /// verifies it, and no AWS settings.
    init(kind: DatabaseKind = .auroraMySQL) {
        var profile = MySQLProfile(id: MySQLProfile.ID(UUID()), kind: kind, host: kind == .auroraMySQL ? "" : "localhost")
        profile.authentication = .password(user: "")
        self.init(profile: profile, folderID: nil)
    }

    /// A saved connection.
    init(saved: SavedConnection) {
        self.init(profile: saved.mySQL ?? MySQLProfile(id: saved.id, name: saved.name, kind: saved.kind), folderID: saved.folderID)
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
        guard isAurora || isMariaDB else {
            // A MySQL connection signs in with a password, as its account's own user.
            signIn = .password
            user = profile.authentication.userName ?? ""
            return
        }
        // A MariaDB connection signs in with a password or an IAM token, and has no cluster.
        if isMariaDB, signIn == .secretsManager { signIn = .password }
        switch profile.aws?.credentials {
        case .accessKey(let id)?: accessKeyID = id
        case .environment?: usesEnvironmentKeys = true
        case nil: break
        }
        guard !isMariaDB else { return }
        home = profile.aws.map { ClusterHome(host: profile.host, aws: $0) }
    }

    /// A new connection of a kind from a connection string (a `mysql://` link or `key=value` settings, read by the Kit),
    /// with the string's password: the kind's defaults for its host, and what the string says over them. An Amazon
    /// Aurora MySQL one keeps Aurora's TLS (Verify Identity unless the string has an `ssl-mode`, against Amazon RDS's
    /// authorities, which no string names) and gets AWS settings for the host's region. Throws why the string can't be
    /// read.
    init(parsing text: String, kind: DatabaseKind, library: LibraryModel) throws {
        let parsed = try MySQLConnectionString.parse(text, kind: kind)
        var profile = parsed.profile
        profile.id = MySQLProfile.ID(UUID())
        profile.color = .default
        profile.name = library.library.unusedName(profile.suggestedName)
        self.init(profile: profile, folderID: nil)
        if let secret = parsed.password { password = secret }
        noteString(since: MySQLProfile(kind: kind, host: profile.host))
    }

    /// Whether it's an Amazon Aurora MySQL connection, with Aurora's cluster, AWS keys and sign-ins.
    var isAurora: Bool { profile.kind == .auroraMySQL }

    /// Whether it's a MariaDB connection: a password, or for Amazon RDS for MariaDB an IAM token with its AWS keys.
    var isMariaDB: Bool { profile.kind == .mariaDB }

    /// Whether a MariaDB connection signs in with an IAM token, and so keeps AWS settings.
    var isMariaDBWithIAM: Bool { isMariaDB && signIn == .awsIAM }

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

    /// The kind of connection pasted text (or a link) makes, or nil when it isn't one for these editors. An Amazon RDS
    /// host name on its own, as the cluster’s page in AWS shows an endpoint (`….rds.amazonaws.com`, a port after it or
    /// not), or a MySQL connection string to one, makes an Amazon Aurora MySQL connection; any other MySQL connection
    /// string (`mysql://`, `jdbc:mysql://`, or `Server=…` settings with MySQL’s own keywords) makes a MySQL one. A
    /// `mariadb://` or `jdbc:mariadb://` link makes a MariaDB connection, wherever it points.
    static func kind(ofConnectionString text: String) -> DatabaseKind? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if MySQLConnectionString.isMariaDBConnectionString(trimmed) { return .mariaDB }
        if isRDSHost(trimmed) { return .auroraMySQL }
        guard isMySQLString(trimmed) else { return nil }
        return reachesRDS(trimmed) ? .auroraMySQL : .mySQL
    }

    /// Whether text is something to make a MySQL or Amazon Aurora MySQL connection from (`kind(ofConnectionString:)`).
    static func looksLikeConnectionString(_ text: String) -> Bool {
        kind(ofConnectionString: text) != nil
    }

    /// Whether text is a MySQL connection string: a `mysql:` or `jdbc:mysql:` link (one that can't be read is still
    /// MySQL's, and its editor says why), or `key=value` settings the Kit takes for MySQL’s (a host, and a keyword only
    /// MySQL’s strings use, such as Port or SslMode), unless they name another kind’s port (PostgreSQL’s 5432, SQL Server’s
    /// 1433), one of SQL Server’s own keywords, or the user and the host as PostgreSQL’s do.
    private static func isMySQLString(_ text: String) -> Bool {
        let lowered = text.lowercased()
        if lowered.hasPrefix("mysql:") || lowered.hasPrefix("jdbc:mysql:") { return true }
        guard !lowered.contains("://"), MySQLConnectionString.looksLikeConnectionString(text) else { return false }
        // A string the Kit can't read is still MySQL's: its editor says why it can't be read.
        guard let read = try? MySQLConnectionString.parse(text).profile else { return true }
        // Host=…;Port=5433;Username=… is PostgreSQL's on a port of its own, unless it's MySQL's own port.
        let names = Set(lowered.split(separator: ";").compactMap { $0.split(separator: "=").first?.filter { $0.isLetter } })
        let isPostgres = names.contains("host") && (names.contains("username") || names.contains("searchpath")) && read.port != nil
            && names.isDisjoint(with: ["charset", "characterset", "allowpublickeyretrieval", "allowloadlocalinfile", "defaultcommandtimeout"])
        return !isPostgres && !isAnotherKinds(read)
    }

    /// Whether the MySQL tiles (and the Host field) take text: a MySQL connection string, or `Server=…` settings that could
    /// be SQL Server's too, as the commonest MySQL ones are (`Server=db;Database=shop;Uid=root;Pwd=…`), which nothing tells
    /// apart but the tile chosen: read by the Kit, with none of SQL Server's own keywords, instances or port.
    static func takes(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isMySQLString(trimmed) { return true }
        guard trimmed.contains("="), !trimmed.contains("://"), let read = try? MySQLConnectionString.parse(trimmed).profile else { return false }
        return !isAnotherKinds(read)
    }

    /// Whether `key=value` settings name another kind's port or one of SQL Server's own keywords.
    private static func isAnotherKinds(_ read: MySQLProfile) -> Bool {
        if let port = read.port, port == 5432 || port == 1433 { return true }
        return read.extraParameters.keys.contains { sqlServerKeywords.contains($0.lowercased().filter { $0.isLetter }) }
    }

    /// Keywords only SQL Server’s `key=value` strings use (lower case, letters only).
    private static let sqlServerKeywords: Set<String> = [
        "encrypt", "trustservercertificate", "integratedsecurity", "trustedconnection", "multisubnetfailover", "applicationintent",
        "failoverpartner", "hostnameincertificate", "servercertificate", "attachdbfilename", "columnencryptionsetting",
    ]

    /// Whether a MySQL connection string’s host is an Amazon RDS host name; for a string the Kit can’t read, whether it
    /// holds one.
    private static func reachesRDS(_ text: String) -> Bool {
        guard let host = try? MySQLConnectionString.parse(text).profile.host else {
            return text.lowercased().contains(".rds.amazonaws.com")
        }
        return isRDSHost(host)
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

    /// A host and the port typed after it (`host:3306`, `[::1]:3306`), or the host alone with an empty port; an IPv6
    /// address comes out of its brackets.
    static func hostAndPort(_ text: String) -> (host: String, port: String) {
        if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
            let address = String(text[text.index(after: text.startIndex)..<close]), rest = text[text.index(after: close)...]
            if rest.isEmpty { return (address, "") }
            let port = rest.dropFirst()
            return rest.first == ":" && !port.isEmpty && port.allSatisfy(\.isNumber) ? (address, String(port)) : (text, "")
        }
        // A bare IPv6 address has colons of its own: only one in brackets has a port after it.
        guard let colon = text.firstIndex(of: ":"), text.lastIndex(of: ":") == colon else { return (text, "") }
        let port = String(text[text.index(after: colon)...])
        guard !port.isEmpty, port.allSatisfy(\.isNumber) else { return (text, "") }
        return (String(text[..<colon]), port)
    }

    /// The server as typed, in its parts: a port typed after the host is the port, and an IPv6 address comes out of its
    /// brackets.
    func serverParts() -> (host: String, port: String) {
        let typed = Self.hostAndPort(profile.host.trimmingCharacters(in: .whitespaces))
        return (typed.host, typed.port.isEmpty ? port.trimmingCharacters(in: .whitespaces) : typed.port)
    }

    /// Puts a port typed after the host into its own field, and an IPv6 address out of its brackets (once the Host field is
    /// done with: typed a letter at a time, `host:3306` has a port from its first digit).
    mutating func tidyHost() {
        let parts = serverParts()
        profile.host = parts.host
        port = parts.port
    }

    /// What's typed in the Host field. What's pasted there (several characters at once) is taken at once: a connection
    /// string fills in the form, as Paste or Copy… does, and a host with its port fills in both. An Amazon RDS name sets the
    /// region it's in, and the cluster and endpoint follow the host (`followHost`).
    mutating func typeHost(_ text: String) {
        let isPasted = text.count > profile.host.count + 1
        if isPasted, Self.takes(text), (try? apply(connectionString: text)) != nil { return }
        let host = isPasted ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text
        guard host != profile.host else { return }
        profile.host = host
        if isPasted { tidyHost() }
        if let region = RDSAuthToken.region(fromHost: serverParts().host), profile.aws != nil { profile.aws?.region = region }
        followHost()
    }

    /// Keeps the settings' cluster, its managed secret and its endpoint in step with the host: one of the chosen cluster's
    /// endpoints is that cluster's; the host the cluster was for, or an endpoint named after the cluster in the same
    /// account and region, keeps it; any other Amazon RDS name may be another cluster's, so no cluster is kept (the
    /// cluster view finds its own), and Fail Over… and Reboot Instance… never act on the first one for it; and any other
    /// host (a name of your own, a tunnel's end) keeps the cluster, as the host typed.
    private mutating func followHost() {
        guard var aws = profile.aws else { return }
        let host = serverParts().host
        func take(_ identifier: String?, _ resourceID: String?, _ secretARN: String?, _ endpoint: AuroraEndpointChoice) {
            aws.clusterIdentifier = identifier
            aws.clusterResourceID = resourceID
            aws.managedSecretARN = secretARN
            aws.endpoint = endpoint
        }
        if let cluster = chosenCluster, cluster.endpointChoice(forHost: host) != .manual {
            take(cluster.identifier, cluster.resourceID.isEmpty ? nil : cluster.resourceID, cluster.masterUserSecretARN, cluster.endpointChoice(forHost: host))
        } else if let home, let endpoint = Self.endpoint(forHost: host, of: home) {
            take(home.aws.clusterIdentifier, home.aws.clusterResourceID, home.aws.managedSecretARN, endpoint)
        } else {
            take(nil, nil, nil, .manual)
        }
        profile.aws = aws
    }

    /// Which endpoint of the cluster at `home` a host is: its own, or the one it's named for; as typed for a host that
    /// isn't an Amazon RDS name, which may reach it; nil for another cluster's.
    private static func endpoint(forHost host: String, of home: ClusterHome) -> AuroraEndpointChoice? {
        if host.caseInsensitiveCompare(home.host.trimmingCharacters(in: .whitespaces)) == .orderedSame { return home.aws.endpoint }
        guard isRDSHost(host) else { return .manual }
        guard let name = AuroraText.clusterIdentifier(inEndpoint: host.lowercased()), name == home.aws.clusterIdentifier?.lowercased() else { return nil }
        // The same name in another account or region is another cluster.
        let isSame = account(ofRDSHost: home.host).map { $0 == account(ofRDSHost: host) } ?? (RDSAuthToken.region(fromHost: host) == home.aws.region)
        guard isSame else { return nil }
        return host.lowercased().split(separator: ".")[1].hasPrefix("cluster-ro-") ? .reader : .writer
    }

    /// The account's own part of an Amazon RDS host name, and its region: "c0ffee123abc.us-east-1.rds.amazonaws.com".
    private static func account(ofRDSHost host: String) -> String? {
        guard isRDSHost(host) else { return nil }
        var labels = host.lowercased().split(separator: ".").dropFirst().map(String.init)
        guard let first = labels.first else { return nil }
        labels[0] = ["cluster-custom-", "cluster-ro-", "cluster-"].first { first.hasPrefix($0) }.map { String(first.dropFirst($0.count)) } ?? first
        return labels.joined(separator: ".")
    }

    // MARK: What a string set

    /// What a connection string or a link set that's to be looked at before it's tested, saved or connected with: SQL run
    /// on connecting, a `sql_mode`, a TLS mode that checks less, local files or fetching the server's public key turned on. Empty once it's kept or removed.
    var stringCautions: [MySQLStringCaution] {
        beforeString.map { MySQLStringCaution.cautions(in: profile, since: $0) } ?? []
    }

    /// Remembers the settings from before a string, while it set something to look at. What an earlier string set and
    /// wasn't looked at yet still is.
    private mutating func noteString(since before: MySQLProfile) {
        let before = beforeString ?? before
        beforeString = MySQLStringCaution.cautions(in: profile, since: before).isEmpty ? nil : before
    }

    /// Keep These Settings: what the string set has been looked at.
    mutating func keepStringSettings() {
        beforeString = nil
    }

    /// Remove Them: what the string set to look at goes back to what it was, and the rest of the string stays.
    mutating func removeStringSettings() {
        guard let before = beforeString else { return }
        for caution in stringCautions {
            switch caution {
            case .statements: profile.initStatements = before.initStatements
            case .sqlMode: profile.sqlMode = before.sqlMode
            case .tls: profile.tlsMode = before.tlsMode
            case .localFiles: profile.allowsLocalFiles = before.allowsLocalFiles
            case .publicKey: profile.allowsPublicKeyRetrieval = before.allowsPublicKeyRetrieval
            }
        }
        beforeString = nil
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
        home = ClusterHome(host: profile.host, aws: aws)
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

    /// The cluster's managed master secret, as the chosen cluster or the saved settings know it; none once the host is
    /// another cluster's.
    var managedSecretARN: String? { profile.aws?.managedSecretARN }

    /// The cluster chosen with Choose Cluster…, while the host is one of its own.
    var currentCluster: AuroraCluster? {
        chosenCluster.flatMap { $0.identifier == profile.aws?.clusterIdentifier ? $0 : nil }
    }

    /// Chooses how the connection signs in (the Sign In menu): AWS Secrets Manager starts with the cluster's managed
    /// secret when no secret is typed yet.
    mutating func chooseSignIn(_ method: MySQLSignInMethod) {
        signIn = method
        // A MariaDB connection's IAM token is signed for the host's region (an Amazon RDS name says it).
        if isMariaDBWithIAM, profile.aws == nil {
            profile.aws = MySQLAWSSettings(region: RDSAuthToken.region(fromHost: serverParts().host) ?? MySQLAWSSettings.defaultRegion)
        }
        if method == .secretsManager, secretID.trimmingCharacters(in: .whitespaces).isEmpty, let secret = managedSecretARN { secretID = secret }
    }

    // MARK: Saving

    /// The sign-in as the settings keep it, from the chosen way's fields (always the password's for MySQL).
    var authentication: MySQLAuthentication {
        if isMariaDBWithIAM { return .awsIAM(user: iamUser.trimmingCharacters(in: .whitespaces)) }
        guard isAurora else { return .password(user: user.trimmingCharacters(in: .whitespaces)) }
        return switch signIn {
        case .password: .password(user: user.trimmingCharacters(in: .whitespaces))
        case .awsIAM: .awsIAM(user: iamUser.trimmingCharacters(in: .whitespaces))
        case .secretsManager: .secretsManager(secretID: secretID.trimmingCharacters(in: .whitespaces))
        }
    }

    /// The settings to save: the host and port as typed (the port in either field), the sign-in from its fields, the AWS
    /// keys' source (Aurora's, and a MariaDB connection's that signs in with IAM: a MySQL connection never has AWS
    /// settings), and the other settings from their rows.
    /// Empty optional fields are nil, and an empty application name is PuggleDB's.
    func makeProfile() -> MySQLProfile {
        var made = profile
        made.name = profile.name.trimmingCharacters(in: .whitespaces)
        let server = serverParts()
        made.host = server.host
        made.port = Int(server.port)
        made.database = profile.database.trimmingCharacters(in: .whitespaces)
        made.authentication = authentication
        made.tls.usesClientCertificate = clientCertificate != nil || (unseenSecrets.contains(.clientCertificate) && profile.tls.usesClientCertificate)
        if isAurora || isMariaDBWithIAM {
            var aws = made.aws ?? (isMariaDB ? MySQLAWSSettings(region: RDSAuthToken.region(fromHost: server.host) ?? MySQLAWSSettings.defaultRegion)
                                              : MySQLAWSSettings())
            aws.region = aws.region.trimmingCharacters(in: .whitespaces).lowercased()
            aws.credentials = usesEnvironmentKeys ? .environment : .accessKey(accessKeyID: accessKeyID.trimmingCharacters(in: .whitespaces))
            made.aws = aws
        } else {
            made.aws = nil
        }
        let application = profile.applicationName.trimmingCharacters(in: .whitespaces)
        made.applicationName = application.isEmpty ? "PuggleDB" : application
        made.sessionTimeZone = Self.trimmedOrNil(profile.sessionTimeZone)
        made.sqlMode = Self.trimmedOrNil(profile.sqlMode)
        made.extraParameters = Dictionary(namedParameters.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
        return made
    }

    /// The secrets the settings use, for the keychain: those a setting no longer uses are left out (and so removed).
    /// Aurora's AWS keys are kept whenever they're typed, since the cluster's actions use them whatever the sign-in; a
    /// MySQL connection has none.
    var secrets: ConnectionSecrets {
        let ssh = profile.transport == .ssh ? profile.ssh : nil
        let keys = (isAurora || isMariaDBWithIAM) && !usesEnvironmentKeys
        return ConnectionSecrets(
            password: (signIn == .password || !(isAurora || isMariaDB)) && !password.isEmpty ? password : nil,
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

    /// Fills the form from a connection string (Paste or Copy…), as the Kit reads it onto the form's settings
    /// (`MySQLConnectionString.parse(_:onto:)`): the host, port and database, the user when the string names one, and
    /// every setting the string names (the TLS mode, the timeouts, local files, the application name, the time zone,
    /// SQL mode and statements run on connecting). What it doesn't name stays as the form has it, so an Amazon Aurora
    /// MySQL connection keeps Verify Identity unless the string has an `ssl-mode`; so do the name, color, folder, tags,
    /// the kind, Aurora's AWS settings, SSH and proxy, the certificates and PuggleDB's own settings, and the password
    /// unless the string has one. The string's other settings replace the form's. What it sets that's to be looked at
    /// first is in `stringCautions`.
    mutating func apply(connectionString text: String) throws {
        let before = profile
        var base = profile
        base.authentication = authentication
        let parsed = try MySQLConnectionString.parse(text, onto: base)
        let read = parsed.profile
        profile.host = read.host
        port = read.port.map(String.init) ?? ""
        profile.database = read.database
        profile.tlsMode = read.tlsMode
        profile.connectTimeoutSeconds = read.connectTimeoutSeconds
        profile.commandTimeoutSeconds = read.commandTimeoutSeconds
        profile.allowsLocalFiles = read.allowsLocalFiles
        profile.allowsPublicKeyRetrieval = read.allowsPublicKeyRetrieval
        profile.applicationName = read.applicationName
        profile.sessionTimeZone = read.sessionTimeZone
        profile.sqlMode = read.sqlMode
        profile.initStatements = read.initStatements
        parameters = read.extraParameters.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { ParameterRow(key: $0.key, value: $0.value) }
        if case .password(let name) = read.authentication, !name.isEmpty {
            signIn = .password
            user = name
        }
        if let secret = parsed.password { password = secret }
        if let region = RDSAuthToken.region(fromHost: read.host), profile.aws != nil { profile.aws?.region = region }
        followHost()
        noteString(since: before)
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
