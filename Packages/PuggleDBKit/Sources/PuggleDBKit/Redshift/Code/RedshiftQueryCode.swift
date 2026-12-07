import Foundation

// MARK: Query Code

/// An Amazon Redshift statement as a program in another language, with the connection's settings and none of its
/// secrets. Python and Java use Redshift's own drivers, which sign in with IAM, single sign-on and identity providers'
/// tokens themselves; the other languages use their usual PostgreSQL driver, with the language's AWS SDK for IAM's
/// temporary credentials and AWS Secrets Manager. Passwords and tokens are read from environment variables, and AWS
/// keys are found where the AWS SDK looks for them.
public enum RedshiftQueryCode {
    /// The languages, each with the driver its program uses.
    public enum Language: String, Hashable, Sendable, CaseIterable, Identifiable {
        case python, javascript, java, csharp, go, ruby, php, rust

        /// The language itself, so the languages fill a picker.
        public var id: Self { self }

        /// The language's name as menus show it: "JavaScript (Node.js)".
        public var displayName: String {
            switch self {
            case .python: "Python"
            case .javascript: "JavaScript (Node.js)"
            case .java: "Java"
            case .csharp: "C#"
            case .go: "Go"
            case .ruby: "Ruby"
            case .php: "PHP"
            case .rust: "Rust"
            }
        }

        /// The extension a file of this code takes, without the dot.
        public var fileExtension: String {
            switch self {
            case .python: "py"
            case .javascript: "js"
            case .java: "java"
            case .csharp: "cs"
            case .go: "go"
            case .ruby: "rb"
            case .php: "php"
            case .rust: "rs"
            }
        }

        /// The driver the program uses, by its package or module name.
        public var libraryName: String {
            switch self {
            case .python: "redshift_connector"
            case .javascript: "pg"
            case .java: "redshift-jdbc42"
            case .csharp: "Npgsql"
            case .go: "pgx"
            case .ruby: "pg"
            case .php: "pdo_pgsql"
            case .rust: "tokio-postgres"
            }
        }

        /// Whether the driver is Redshift's own, which signs in with IAM, single sign-on and identity providers' tokens
        /// itself; the others sign in with a user name and password only.
        var isRedshiftDriver: Bool { self == .python || self == .java }
    }

    /// The environment variables programs read secrets from: none is ever written into a program.
    public enum Variable {
        public static let password = "REDSHIFT_PASSWORD"
        /// The user name, for a program that signs in with a password in place of a sign-in its driver can't do, when
        /// the connection names no user.
        public static let user = "REDSHIFT_USER"
        public static let token = "REDSHIFT_TOKEN"
    }

    /// The file name programs give Amazon Redshift's CA certificate bundle, and where AWS publishes it.
    public static let caBundleFile = "amazon-trust-ca-bundle.crt"
    public static let caBundleURL = "https://s3.amazonaws.com/redshift-downloads/amazon-trust-ca-bundle.crt"

    /// A complete program that connects to the profile's cluster or workgroup and `database` (the profile's when empty),
    /// signs in the profile's way, starts the session as the profile does (query group, statement timeout), runs the
    /// first statement of `sql` with its `$n` parameters given in order and sent as text (Redshift converts each to the
    /// type its use needs), and prints the rows it returns or how many rows it changed. What the driver can't do the
    /// connection's way is said in a comment at the top, with what the program does instead, and so is an SSH tunnel or
    /// a proxy PuggleDB goes through (the program connects directly).
    public static func generate(sql: String, parameters: [RelationalParameter], profile: RedshiftProfile, database: String, language: Language) -> String {
        RedshiftQueryCodePrograms.program(RedshiftQueryCodeInput(sql: sql, parameters: parameters, profile: profile, database: database), language: language)
    }
}

// MARK: What a program states

/// What every program states: the statement and its parameters, where it connects, how it signs in, and its TLS.
struct RedshiftQueryCodeInput {
    /// How the connection signs in, as the programs read it.
    enum SignIn: Hashable {
        /// The profile's user and the password from `REDSHIFT_PASSWORD`.
        case password
        /// The user name and password in an AWS Secrets Manager secret, by its name or ARN.
        case secretsManager(secretID: String)
        /// IAM's temporary credentials, with the AWS keys the AWS SDK finds.
        case iam(IAMRequest)
        /// SAML in the browser, then IAM's temporary credentials for the role it gives.
        case saml(RedshiftSSOSettings)
        /// OpenID Connect in the browser, an IAM role's keys for its ID token, then IAM's temporary credentials.
        case oidc(RedshiftSSOSettings)
        /// IAM Identity Center in the browser, its token sent to Redshift.
        case identityCenter(RedshiftSSOSettings)
        /// An identity provider's token sent to Redshift: from Microsoft Entra ID in the browser, or pasted.
        case identityProviderToken(RedshiftTokenSettings)

        /// What the sign-in is called in a sentence: "IAM sign-in", "Single sign-on".
        var sentenceName: String {
            switch self {
            case .password, .secretsManager: "A password sign-in"
            case .iam: "IAM sign-in"
            case .saml, .oidc, .identityCenter: "Single sign-on"
            case .identityProviderToken: "Signing in with an identity provider's token"
            }
        }

        /// Whether it sends a token or a temporary password that PuggleDB sends only over TLS.
        var needsTLS: Bool {
            switch self {
            case .password, .secretsManager: false
            case .iam, .saml, .oidc, .identityCenter, .identityProviderToken: true
            }
        }
    }

    /// Which database user IAM's temporary credentials are for.
    struct IAMRequest: Hashable {
        /// The database user by name (GetClusterCredentials); nil for the IAM identity itself
        /// (GetClusterCredentialsWithIAM, or a workgroup's GetCredentials).
        var user: String?
        var autoCreate: Bool = false
        var groups: [String] = []
    }

    /// The AWS call that gets IAM's temporary credentials, as PuggleDB makes it.
    struct IAMCall: Hashable {
        enum Action: Hashable {
            /// GetClusterCredentials, for a database user by name.
            case clusterCredentials(user: String, autoCreate: Bool, groups: [String])
            /// GetClusterCredentialsWithIAM, as the IAM identity.
            case clusterCredentialsWithIAM
            /// Redshift Serverless's GetCredentials, as the IAM identity.
            case serverlessCredentials
        }

        var action: Action
        /// The cluster's identifier for the cluster actions (`redshift-serverless-<workgroup>` for a workgroup's database
        /// user), the workgroup's name for Serverless's; empty when the connection names none.
        var name: String
        /// The custom domain name AWS is asked by when there's no name.
        var customDomain: String?
    }

    /// Where the AWS keys come from.
    enum AWSKeys: Hashable {
        /// Wherever the AWS SDK looks: the environment, the shared config and credentials files, a role.
        case sdkDefault
        /// The environment's `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and `AWS_SESSION_TOKEN`, as the connection's.
        case environment
        /// The connection's own access key, which the program reads from the same environment variables.
        case accessKey
        /// A named profile in the AWS config and credentials files.
        case profile(String)

        /// The profile the program names, if any.
        var profileName: String? {
            if case .profile(let name) = self { name } else { nil }
        }
    }

    /// The statement, without the white space around it or a semicolon at its end.
    var sql: String
    /// The value of each parameter by number, `$1` first: the highest the statement uses, each given or NULL.
    var values: [String?]
    /// How many statements the SQL holds; programs run the first.
    var statementCount: Int
    /// The parameters the statement uses that weren't given a value ("$3"): the program sends NULL for them.
    var missing: [String]
    /// The host as PuggleDB connects to it, without the white space around it or an IPv6 address's brackets. A connection
    /// without one, whose endpoint PuggleDB finds in AWS, has a placeholder here (`endpointPlaceholder`), which a program
    /// whose driver can't find the endpoint itself says to replace.
    var host: String
    /// The connection names no host: PuggleDB finds the cluster's endpoint in AWS from its identifier (DescribeClusters),
    /// or the workgroup's from its name (GetWorkgroup).
    var hasNoHost: Bool
    var port: Int
    var database: String
    /// The connection's database user; empty when the sign-in gets it elsewhere.
    var user: String
    var deployment: RedshiftDeployment
    /// The cluster's identifier or the workgroup's name, from the profile or the host; empty when neither says.
    var clusterIdentifier: String
    var workgroupName: String
    /// The AWS Region, from the profile or the host; empty when neither says.
    var region: String
    /// The host, when AWS may know the cluster or workgroup by it as a custom domain name.
    var customDomain: String?
    var signIn: SignIn
    var awsKeys: AWSKeys
    /// The TLS mode the program connects with: the connection's, except that a sign-in PuggleDB does only over TLS
    /// takes require in place of a mode that can go on without it (disable, allow, prefer).
    var sslMode: PostgresSSLMode
    /// The connection's own TLS mode, which `sslMode` differs from only for those sign-ins.
    var connectionSSLMode: PostgresSSLMode
    /// The connection's CA certificate file, trusted for verify-ca and verify-full; nil for the usual CAs.
    var caFile: String?
    var usesSSH: Bool
    var proxy: ProxySettings?
    /// The connection's own `application_name`; nil when it leaves PuggleDB's.
    var applicationName: String?
    /// The statements the connection starts each session with: its query group and statement timeout.
    var sessionStatements: [String]

    init(sql: String, parameters: [RelationalParameter], profile: RedshiftProfile, database: String) {
        let statements = RedshiftQueryCodeSQL.statements(sql)
        statementCount = statements.count
        self.sql = statements.first ?? ""
        let used = RedshiftQueryCodeSQL.placeholderNumbers(in: self.sql)
        let highest = used.max() ?? 0
        let given = parameters.map(\.value)
        values = (0..<highest).map { $0 < given.count ? given[$0] : nil }
        missing = used.filter { $0 > given.count }.map { "$\($0)" }
        var host = profile.host.trimmingCharacters(in: .whitespaces)
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        hasNoHost = host.isEmpty
        self.host = host.isEmpty ? Self.endpointPlaceholder(profile.deployment) : host
        port = profile.port > 0 ? profile.port : RedshiftProfile.defaultPort
        let database = database.trimmingCharacters(in: .whitespaces)
        self.database = database.isEmpty ? profile.effectiveDatabase : database
        user = profile.user.trimmingCharacters(in: .whitespaces)
        deployment = profile.deployment
        clusterIdentifier = profile.effectiveClusterIdentifier
        workgroupName = profile.effectiveWorkgroupName
        region = profile.effectiveRegion
        customDomain = profile.awsTarget.customDomain
        switch profile.authentication {
        case .password:
            signIn = .password
        case .secretsManager(let settings):
            signIn = .secretsManager(secretID: settings.secretID.trimmingCharacters(in: .whitespacesAndNewlines))
        case .iam(let settings):
            let named = settings.databaseUser.trimmingCharacters(in: .whitespaces)
            signIn = .iam(settings.usesIAMIdentity ? IAMRequest(user: nil)
                : IAMRequest(user: named.isEmpty ? user : named, autoCreate: settings.autoCreate, groups: Self.groups(settings.databaseGroups)))
        case .browserSSO(let settings):
            signIn = switch settings.kind {
            case .saml: .saml(settings)
            case .oidc: .oidc(settings)
            case .identityCenter: .identityCenter(settings)
            }
        case .identityProviderToken(let settings):
            signIn = .identityProviderToken(settings)
        }
        awsKeys = switch profile.aws?.credentials {
        case nil: .sdkDefault
        case .environment: .environment
        case .accessKey: .accessKey
        case .profile(let name): name.trimmingCharacters(in: .whitespaces).isEmpty ? .sdkDefault : .profile(name.trimmingCharacters(in: .whitespaces))
        }
        connectionSSLMode = profile.sslMode
        sslMode = signIn.needsTLS && !profile.sslMode.requiresTLS ? .require : profile.sslMode
        if let certificate = profile.tls.caCertificate {
            let name = certificate.fileName.trimmingCharacters(in: .whitespaces)
            caFile = name.isEmpty ? "ca.pem" : name
        } else {
            caFile = nil
        }
        usesSSH = profile.usesSSH
        proxy = profile.proxy.flatMap { $0.host.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        let applicationName = profile.applicationName?.trimmingCharacters(in: .whitespaces) ?? ""
        self.applicationName = applicationName.isEmpty ? nil : applicationName
        var session: [String] = []
        let queryGroup = profile.queryGroup.trimmingCharacters(in: .whitespaces)
        if !queryGroup.isEmpty { session.append("SET query_group TO " + RedshiftLiterals.string(queryGroup)) }
        if let seconds = profile.statementTimeoutSeconds, seconds > 0 { session.append("SET statement_timeout TO \(seconds * 1000)") }
        sessionStatements = session
    }

    /// Group names without the white space around them, empty ones left out.
    static func groups(_ names: [String]) -> [String] {
        names.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// "cluster" or "workgroup", for sentences.
    var serverNoun: String { deployment == .serverless ? "workgroup" : "cluster" }

    /// What a program writes in place of an endpoint it doesn't know: "<cluster-endpoint>", "<workgroup-endpoint>".
    static func endpointPlaceholder(_ deployment: RedshiftDeployment) -> String {
        deployment == .serverless ? "<workgroup-endpoint>" : "<cluster-endpoint>"
    }

    /// The region AWS Secrets Manager is asked in: a secret named by its full ARN in the ARN's own region, as PuggleDB
    /// reads it; else the connection's.
    func secretRegion(_ secretID: String) -> String {
        if let arn = AWSARN(secretID), arn.service == "secretsmanager", !arn.region.isEmpty { return arn.region }
        return region
    }

    /// The call that gets IAM's temporary credentials for `request` on this cluster or workgroup.
    func iamCall(_ request: IAMRequest) -> IAMCall {
        switch (deployment, request.user) {
        case (.provisioned, .some(let user)):
            return IAMCall(action: .clusterCredentials(user: user, autoCreate: request.autoCreate, groups: request.groups), name: clusterIdentifier,
                           customDomain: clusterIdentifier.isEmpty ? customDomain : nil)
        case (.provisioned, nil):
            return IAMCall(action: .clusterCredentialsWithIAM, name: clusterIdentifier, customDomain: clusterIdentifier.isEmpty ? customDomain : nil)
        case (.serverless, .some(let user)):
            // The cluster API takes a workgroup's database user as the cluster `redshift-serverless-<workgroup>`.
            return IAMCall(action: .clusterCredentials(user: user, autoCreate: request.autoCreate, groups: request.groups),
                           name: "redshift-serverless-" + workgroupName, customDomain: nil)
        case (.serverless, nil):
            return IAMCall(action: .serverlessCredentials, name: workgroupName, customDomain: workgroupName.isEmpty ? customDomain : nil)
        }
    }

    /// The IAM request a federated sign-in makes once it has the role's keys: for the connection's user when it names
    /// one, else as the IAM identity.
    func federatedRequest(_ settings: RedshiftSSOSettings) -> IAMRequest {
        user.isEmpty ? IAMRequest(user: nil) : IAMRequest(user: user, autoCreate: settings.autoCreate ?? false, groups: Self.groups(settings.dbGroups))
    }

    /// The AWS profile a program names for its AWS calls: the connection's, except for OpenID Connect, whose keys come
    /// from its ID token.
    var awsProfile: String? {
        if case .oidc = signIn { return nil }
        return awsKeys.profileName
    }

    /// The host for a URL: an IPv6 address in brackets.
    var urlHost: String { host.contains(":") ? "[" + host + "]" : host }
}
