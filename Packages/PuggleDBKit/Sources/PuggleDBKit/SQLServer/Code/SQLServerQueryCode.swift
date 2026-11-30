import Foundation

// MARK: Query Code

/// A T-SQL batch as a program in another language, with the connection’s settings and none of its secrets: a password,
/// client secret or access token is read from an environment variable.
public enum SQLServerQueryCode {
    /// The languages, each with the library its program uses.
    public enum Language: String, Hashable, Sendable, CaseIterable, Identifiable {
        case python, javascript, java, csharp, go, ruby, php, rust

        /// The language itself, so the languages fill a picker.
        public var id: Self { self }

        /// The language’s name as menus show it: "JavaScript (Node.js)".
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

        /// The library the program uses: "pyodbc", "mssql (tedious)"…
        public var libraryName: String {
            switch self {
            case .python: "pyodbc"
            case .javascript: "mssql (tedious)"
            case .java: "Microsoft JDBC Driver for SQL Server"
            case .csharp: "Microsoft.Data.SqlClient"
            case .go: "go-mssqldb"
            case .ruby: "TinyTDS"
            case .php: "PDO_SQLSRV"
            case .rust: "Tiberius"
            }
        }
    }

    /// The environment variable a program reads a SQL Server or Windows password from.
    public static let passwordVariable = "MSSQL_PASSWORD"
    /// The environment variable a program reads a Microsoft Entra ID service principal’s client secret from.
    public static let clientSecretVariable = "MSSQL_CLIENT_SECRET"
    /// The environment variable a program reads a Microsoft Entra ID access token from.
    public static let accessTokenVariable = "MSSQL_ACCESS_TOKEN"
    /// The environment variable a program reads the login from when its library can’t sign in the connection’s way.
    public static let userVariable = "MSSQL_USER"

    /// A complete program that connects with the profile’s settings to `database` (the profile’s when empty), runs `sql`
    /// as one batch with the parameters it uses (`@name`, sent as Unicode text that SQL Server converts as it needs),
    /// and prints each result set’s rows, or what each statement changed. A sign-in the library can’t make is said so in
    /// a comment at the top, which also says what the program does instead.
    public static func generate(sql: String, parameters: [RelationalParameter], profile: SQLServerProfile, database: String, language: Language) -> String {
        SQLServerQueryCodePrograms.program(SQLServerQueryCodeInput(sql: sql, parameters: parameters, profile: profile, database: database), language: language)
    }
}

/// What every program states: the batch, its parameters, and where and how it connects.
struct SQLServerQueryCodeInput {
    /// The batch, without the white space around it.
    var sql: String
    /// The parameters the batch uses, in order of first use, named with their `@`.
    var parameters: [(name: String, value: String?)]
    /// Where the server is: the profile’s host, port (nil without one) and named instance.
    var host: String
    var port: Int?
    var instance: String?
    /// Empty for the login’s default database.
    var database: String
    /// How it signs in and encrypts, and the profile’s other settings a program carries.
    var authentication: SQLServerAuthentication
    var encryption: SQLServerEncryption
    var trustServerCertificate: Bool
    var hostNameInCertificate: String?
    var readOnlyIntent: Bool
    var multiSubnetFailover: Bool
    var isAzureSQLDatabase: Bool

    /// The input for a batch and its parameters on a profile, in `database` (the profile’s when empty).
    init(sql: String, parameters: [RelationalParameter], profile: SQLServerProfile, database: String) {
        self.sql = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        self.parameters = SQLServerQueryCodeSQL.used(self.sql, given: parameters)
        host = profile.host.isEmpty ? "localhost" : profile.host
        port = profile.port
        instance = profile.instanceName.flatMap { $0.isEmpty ? nil : $0 }
        self.database = database.isEmpty ? profile.database : database
        authentication = profile.authentication
        encryption = profile.encryption
        trustServerCertificate = profile.trustServerCertificate && profile.encryption != .strict
        hostNameInCertificate = profile.hostNameInCertificate.flatMap { $0.isEmpty ? nil : $0 }
        readOnlyIntent = profile.applicationIntent == .readOnly
        multiSubnetFailover = profile.multiSubnetFailover
        isAzureSQLDatabase = profile.kind == .azureSQL
    }

    /// The port to connect to: the profile’s, else 1433 unless an instance is found through the SQL Server Browser.
    var connectPort: Int? {
        port ?? (instance == nil ? SQLServerProfile.defaultPort : nil)
    }

    /// The server as SQL Server’s own connection strings write it: `host,port`, `host\instance`, or the host; an IPv6
    /// address in brackets.
    var serverText: String {
        let address = host.contains(":") ? "[" + host + "]" : host
        if let port { return address + "," + String(port) }
        if let instance { return address + "\\" + instance }
        return address
    }

    /// The parameters’ names, with their `@`.
    var parameterNames: [String] { parameters.map(\.name) }

    /// A parameter’s value by name.
    func value(of name: String) -> String? {
        parameters.first { $0.name == name }?.value ?? nil
    }

    /// The Microsoft Entra ID scope access tokens for SQL Server are asked for.
    static let entraScope = "https://database.windows.net/.default"
}
