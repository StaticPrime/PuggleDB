import Foundation

// MARK: Query Code

/// A MySQL statement as a program in another language, with the connection’s settings and none of its secrets: a
/// password is read from an environment variable, an IAM sign-in token is made with the language’s AWS library (where
/// that’s short), and an AWS Secrets Manager secret is read with it at run time.
public enum MySQLQueryCode {
    /// The languages, each with the library its program uses.
    public enum Language: String, Hashable, Sendable, CaseIterable, Identifiable {
        case python, javascript, go, java, csharp, php, ruby, swift

        /// The language itself, so the languages fill a picker.
        public var id: Self { self }

        /// The language’s name as menus show it: "JavaScript (Node.js)".
        public var displayName: String {
            switch self {
            case .python: "Python"
            case .javascript: "JavaScript (Node.js)"
            case .go: "Go"
            case .java: "Java"
            case .csharp: "C#"
            case .php: "PHP"
            case .ruby: "Ruby"
            case .swift: "Swift"
            }
        }

        /// The extension a file of this code takes, without the dot.
        public var fileExtension: String {
            switch self {
            case .python: "py"
            case .javascript: "js"
            case .go: "go"
            case .java: "java"
            case .csharp: "cs"
            case .php: "php"
            case .ruby: "rb"
            case .swift: "swift"
            }
        }

        /// The library the program uses: "PyMySQL", "mysql2"…
        public var libraryName: String {
            switch self {
            case .python: "PyMySQL"
            case .javascript: "mysql2"
            case .go: "Go MySQL Driver"
            case .java: "MySQL Connector/J"
            case .csharp: "MySqlConnector"
            case .php: "PDO_MYSQL"
            case .ruby: "mysql2"
            case .swift: "MySQLNIO"
            }
        }
    }

    /// The environment variable a program reads the password from.
    public static let passwordVariable = "MYSQL_PASSWORD"

    /// The file name programs give Amazon RDS’s certificate bundle, and where AWS publishes it.
    public static let amazonRDSBundleFile = "global-bundle.pem"
    public static let amazonRDSBundleURL = "https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem"

    /// A complete program that connects with the profile’s settings to `database` (the profile’s when empty, none when
    /// both are), runs `sql` (one statement, its `?` parameters given in order and sent as text, which MySQL converts as
    /// each use needs), and prints each result set’s rows, or how many rows the statement changed. What the library
    /// can’t do the connection’s way is said in a comment at the top, with what the program does instead.
    public static func generate(sql: String, parameters: [RelationalParameter], profile: MySQLProfile, database: String, language: Language) -> String {
        MySQLQueryCodePrograms.program(MySQLQueryCodeInput(sql: sql, parameters: parameters, profile: profile, database: database), language: language)
    }
}

/// What every program states: the statement, its parameters, and where and how it connects.
struct MySQLQueryCodeInput {
    /// How a program checks the server’s certificate.
    enum Verification {
        /// No TLS.
        case none
        /// TLS without checking the certificate (MySQL’s REQUIRED, and PREFERRED where a library has nothing like it).
        case encrypt
        /// The certificate must chain to a trusted CA, whatever name it holds (VERIFY_CA).
        case authority
        /// The certificate must chain to a trusted CA and name the host (VERIFY_IDENTITY).
        case identity
    }

    /// The statement, without the white space around it or a semicolon at its end.
    var sql: String
    /// A value for each `?` of the statement, in order (nil for NULL).
    var values: [String?]
    /// The host as PuggleDB connects to it: without the white space around it or an IPv6 address’s brackets, and in
    /// lower case for an IAM token, which AWS signs for the endpoint’s name as it writes it.
    var host: String
    var port: Int
    /// Empty for none.
    var database: String
    /// The sign-in, its user or secret without the white space around it, as PuggleDB signs in.
    var authentication: MySQLAuthentication
    /// The TLS mode the program connects with: the connection’s, except that IAM sign-in, which PuggleDB does only over
    /// TLS, takes Required in place of a mode that can go on without it (Disabled, Preferred).
    var tlsMode: MySQLTLSMode
    /// The connection’s own TLS mode, which `tlsMode` differs from only for IAM sign-in.
    var connectionTLSMode: MySQLTLSMode
    /// The CA certificate file a program that checks the server’s certificate names: Amazon RDS’s bundle, or the custom
    /// CA’s file; nil for the system’s CAs. A program that checks no certificate names none.
    var caFile: String?
    /// The CA file is Amazon RDS’s bundle.
    var usesAmazonRDSBundle: Bool
    /// The AWS region tokens are made and secrets read in, as its code: a secret named by its full ARN is read in the
    /// ARN’s own region, as PuggleDB reads it.
    var region: String
    /// The session settings the profile sets on every connection, as `SET SESSION` would: time zone and sql_mode.
    var sessionSettings: [(name: String, value: String)]
    var hasInitStatements: Bool
    var usesSSH: Bool
    var usesClientCertificate: Bool
    /// The connection is MariaDB’s: programs name MariaDB, read MARIADB_PASSWORD, and Java’s uses MariaDB Connector/J.
    var isMariaDB = false

    /// MariaDB Connector/J’s `sslMode` for a TLS mode: it has no preferred mode, so Preferred, like Required, uses TLS
    /// without checking the certificate (`trust`).
    static func mariaDBSSLMode(_ mode: MySQLTLSMode) -> String {
        switch mode {
        case .disabled: "disable"
        case .preferred, .required: "trust"
        case .verifyCA: "verify-ca"
        case .verifyIdentity: "verify-full"
        }
    }

    /// The server’s name, as programs’ comments give it.
    var serverName: String { isMariaDB ? "MariaDB" : "MySQL" }
    /// The environment variable the program reads the password from.
    var passwordVariable: String { isMariaDB ? "MARIADB_PASSWORD" : MySQLQueryCode.passwordVariable }

    /// The input for a statement and its parameters on a profile, in `database` (the profile’s when empty).
    init(sql: String, parameters: [RelationalParameter], profile: MySQLProfile, database: String) {
        var text = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.unicodeScalars.last == ";" { text = String(text.unicodeScalars.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        self.sql = text
        let count = MySQLQueryCodeSQL.placeholderCount(text)
        let given = parameters.map(\.value)
        values = (0..<count).map { $0 < given.count ? given[$0] : nil }
        var host = profile.host.trimmingCharacters(in: .whitespaces)
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        switch profile.authentication {
        case .password(let user):
            authentication = .password(user: user.trimmingCharacters(in: .whitespaces))
        case .awsIAM(let user):
            authentication = .awsIAM(user: user.trimmingCharacters(in: .whitespaces))
            host = host.lowercased()
        case .secretsManager(let secretID):
            authentication = .secretsManager(secretID: secretID.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        self.host = host.isEmpty ? "localhost" : host
        port = profile.effectivePort
        self.database = database.isEmpty ? profile.database : database
        tlsMode = profile.tlsMode
        isMariaDB = profile.kind == .mariaDB
        connectionTLSMode = profile.tlsMode
        if case .awsIAM = authentication, tlsMode == .disabled || tlsMode == .preferred {
            // The token goes in clear, so, as PuggleDB sends it, it goes only over TLS: a library given Preferred goes on
            // in plain text with a server that offers no TLS.
            tlsMode = .required
        }
        switch profile.certificateAuthorities {
        case .amazonRDS:
            caFile = MySQLQueryCode.amazonRDSBundleFile
            usesAmazonRDSBundle = true
        case .system:
            caFile = nil
            usesAmazonRDSBundle = false
        case .custom(let certificate):
            caFile = certificate.fileName.isEmpty ? "ca.pem" : certificate.fileName
            usesAmazonRDSBundle = false
        }
        let setting = profile.aws.map { $0.region.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
        var region = setting ?? RDSAuthToken.region(fromHost: host) ?? MySQLAWSSettings.defaultRegion
        if case .secretsManager(let secretID) = authentication, let arn = AWSARN(secretID), arn.service == "secretsmanager", !arn.region.isEmpty {
            region = arn.region
        }
        self.region = AWSRegion.named(region).code
        var settings: [(name: String, value: String)] = []
        if let zone = profile.sessionTimeZone, !zone.isEmpty { settings.append(("time_zone", zone)) }
        if let mode = profile.sqlMode, !mode.isEmpty { settings.append(("sql_mode", mode)) }
        sessionSettings = settings
        hasInitStatements = !profile.initStatements.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        usesSSH = profile.usesSSH
        usesClientCertificate = profile.tls.usesClientCertificate
    }

    /// How the program checks the server’s certificate.
    var verification: Verification {
        switch tlsMode {
        case .disabled: .none
        case .preferred, .required: .encrypt
        case .verifyCA: .authority
        case .verifyIdentity: .identity
        }
    }

    /// The user the program signs in as, when the profile names one (not for a Secrets Manager secret, which holds it).
    var user: String? { authentication.userName }

    /// `SET SESSION time_zone = '+00:00', sql_mode = '…'`: the profile’s session settings in one statement; nil without
    /// any.
    var sessionStatement: String? {
        guard !sessionSettings.isEmpty else { return nil }
        return "SET SESSION " + sessionSettings.map { $0.name + " = " + MySQLQueryText.literal($0.value) }.joined(separator: ", ")
    }

    /// The statement returns rows (SELECT, SHOW, a CALL…), so the program reads them rather than a count.
    var returnsRows: Bool { isMariaDB ? MySQLQueryCodeSQL.returnsRowsOnMariaDB(sql) : MySQLQueryCodeSQL.returnsRows(sql) }

    /// The SQL with each `?` placeholder replaced by `marker(position)` (from 0), and, with `escapingPercent`, every
    /// `%` doubled, as libraries that format the statement with `%` need.
    func sql(marking marker: (Int) -> String, escapingPercent: Bool = false) -> String {
        MySQLQueryCodeSQL.rewritten(sql, marker: marker, escapingPercent: escapingPercent)
    }
}
