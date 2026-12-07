import Foundation

/// Why a connection string didn't parse. Messages never quote the username or password;
/// they may quote a host, database or option, which can't hold credentials once
/// the user info is split off. They never quote a port: with the `@host` missing,
/// `user:password` reads as a host and port.
public enum ConnectionStringError: Error, Hashable, Sendable, LocalizedError {
    case empty
    case invalidScheme
    case missingHost
    case emptyHost
    /// The host as typed, never its port. Empty when nothing comes before the colon.
    case invalidHost(String)
    /// The host whose port isn't a valid number, without the port (which may be a password).
    case invalidPort(String)
    case unixSocketNotSupported
    case srvWithMultipleHosts
    case srvWithPort
    /// The password holds whitespace, `/` or `?` (which cut it short), or an `@` follows the hosts:
    /// cases that can be read more than one way, so nothing is guessed.
    case unescapedUserInfo
    case missingUsername
    case invalidPercentEncoding(part: String)
    case invalidDatabaseName(String)
    case incompleteOption(String)
    case invalidOptionValue(key: String, value: String, expected: String)
    case conflictingOptions(String, String)
    case unsupportedAuthMechanism(String)
    case mechanismNeedsUsername(String)
    /// MONGODB-X509 signs in with the client certificate, GSSAPI with a Kerberos ticket and MONGODB-OIDC with an identity
    /// provider, so a password in the string is a mistake.
    case mechanismTakesNoPassword(String)
    /// `authMechanismProperties` isn't a list of `NAME:value` pairs. Nothing of it is quoted: a session token cut apart
    /// could be.
    case malformedMechanismProperties
    /// A property the mechanism doesn't take (`mechanism` is its `authMechanism` value, or nil for none or automatic).
    case unsupportedMechanismProperty(name: String, mechanism: String?)
    /// A property value that isn't one the property takes, or an empty one. Only values from a fixed list are quoted.
    case invalidMechanismProperty(name: String, value: String, expected: String)
    /// `AWS_SESSION_TOKEN`: a secret, which the profile can't keep.
    case secretMechanismProperty(String)
    /// `ALLOWED_HOSTS`, which the authentication spec keeps out of connection strings.
    case mechanismPropertyNotAllowed(String)
    /// `TOKEN_RESOURCE` without the `azure` or `gcp` environment that uses it.
    case tokenResourceNeedsEnvironment
    /// The `azure` or `gcp` environment without a `TOKEN_RESOURCE`.
    case environmentNeedsTokenResource(String)
    /// A username with the `test` environment, which has none.
    case environmentTakesNoUsername(String)
    /// `directConnection=true` with a `mongodb+srv://` string, which names a whole deployment.
    case directConnectionWithSRV
    /// `directConnection=true` with more than one host.
    case directConnectionWithMultipleHosts
    /// Options that carry a secret or need an unsupported feature, which the profile can't keep.
    case unsupportedSecretOption(String)
    /// `proxyPort` or `proxyUsername` without `proxyHost`.
    case proxyOptionWithoutHost(String)
    // DNS seed lists (Initial DNS Seedlist Discovery)
    case noSRVRecords(String)
    case srvHostOutsideDomain(host: String, domain: String)
    case multipleTXTRecords
    case unsupportedTXTOption(String)
    // PostgreSQL connection strings
    /// Nothing was entered where a PostgreSQL connection string was expected.
    case emptyPostgres
    /// Neither a `postgresql://` or `postgres://` URI nor `key=value` settings.
    case notPostgres
    /// A `key='value` whose quote never closes (the key is quoted, never the value).
    case unterminatedQuote(String)
    /// `port` lists a number of ports that's neither one nor one per host.
    case portCountMismatch(ports: Int, hosts: Int)
    // Redis connection strings
    /// Nothing was entered where a Redis connection string was expected.
    case emptyRedis
    /// Neither a `redis://` or `rediss://` URI nor a `host[:port]`.
    case notRedis
    /// A database that isn't a number from 0 (`redis://host/cache`).
    case invalidRedisDatabase(String)
    // SQL Server connection strings
    /// Nothing was entered where a SQL Server connection string was expected.
    case emptySQLServer
    /// Not `key=value` settings (plain or with `Driver=`), a `jdbc:sqlserver://` string, or a `sqlserver://` or `mssql://` URL.
    case notSQLServer
    /// A quoted value whose quote never closes (the keyword is named, never the value).
    case unterminatedSQLServerQuote(String)
    /// A keyword with a value it doesn’t take: the keyword, the value (never a secret’s), and what it takes.
    case invalidSQLServerValue(keyword: String, value: String, expected: String)
    /// A setting PuggleDB can’t use on a Mac (named pipes, LocalDB, attaching a file), with why.
    case unsupportedSQLServerSetting(keyword: String, reason: String)
    // MySQL connection strings
    /// Nothing was entered where a MySQL connection string was expected.
    case emptyMySQL
    /// Not a `mysql://` URI or `key=value` settings with MySQL’s keywords.
    case notMySQL
    /// Empty, on a MariaDB connection.
    case emptyMariaDB
    /// Not a `mariadb://` or `mysql://` URI or `key=value` settings, on a MariaDB connection.
    case notMariaDB
    /// A setting with a value it doesn’t take: the setting, the value (never a secret’s), and what it takes.
    case invalidMySQLValue(key: String, value: String, expected: String)
    /// A setting PuggleDB can’t use (a Unix socket, a named pipe, a file on the Mac), with why.
    case unsupportedMySQLSetting(key: String, reason: String)
    // SQLite connection strings
    /// Nothing was entered where a SQLite connection string was expected.
    case emptySQLite
    /// Not a path, a `file:` URI, a `sqlite:` link, a `jdbc:sqlite:` string or `Data Source=` settings.
    case notSQLite
    /// A setting that names no file PuggleDB can open (an in-memory or temporary database), with why.
    case unsupportedSQLiteSetting(key: String, reason: String)
    // Snowflake connection strings
    /// Nothing was entered where a Snowflake connection string was expected.
    case emptySnowflake
    /// Not a `snowflake://` link, a `jdbc:snowflake://` string or an account's URL.
    case notSnowflake
    /// The account isn't an account identifier (empty when the string names none).
    case invalidSnowflakeAccount(String)
    // Amazon Redshift connection strings
    /// Nothing was entered where an Amazon Redshift connection string was expected.
    case emptyRedshift
    /// Not a `redshift://` link, a `jdbc:redshift://` or `jdbc:redshift:iam://` URL, ODBC or `key=value` settings, a
    /// `postgresql://` URI, or an endpoint.
    case notRedshift
    /// The string names no host, and no cluster or workgroup either.
    case missingRedshiftEndpoint
    /// An ODBC value in braces whose closing brace never comes (the keyword is named, never the value).
    case unterminatedRedshiftBrace(String)
    /// A setting PuggleDB can’t use on an Amazon Redshift connection, with why.
    case unsupportedRedshiftSetting(key: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .empty: "Enter a connection string that starts with mongodb:// or mongodb+srv://."
        case .invalidScheme: "A connection string starts with mongodb:// or mongodb+srv://."
        case .missingHost: "Add at least one host, like mongodb://localhost:27017."
        case .emptyHost: "A host is empty. Check for a stray comma."
        case .invalidHost(let host):
            host.isEmpty ? "A host is missing before the port, like localhost:27017." : "“\(host)” isn’t a valid host."
        case .invalidPort(let host):
            Self.withoutPort(host).isEmpty
                ? "The port must be a number from 1 to 65535."
                : "The port after “\(Self.withoutPort(host))” must be a number from 1 to 65535."
        case .unixSocketNotSupported: "Unix domain sockets aren’t supported. Use a host and port."
        case .srvWithMultipleHosts: "A mongodb+srv:// string takes exactly one hostname."
        case .srvWithPort: "A mongodb+srv:// hostname can’t have a port."
        case .unescapedUserInfo:
            "Part of the username or password can’t be read. Type the password in the Password field instead, or "
                + "percent-encode it (a space as %20, / as %2F, ? as %3F). An @ in a database name or option is written %40."
        case .missingUsername: "The connection string has a password but no username."
        case .invalidPercentEncoding(let part): "The \(part) has a % that isn’t followed by two hex digits."
        case .invalidDatabaseName(let name): "“\(name)” isn’t a valid database name. Database names can’t contain / \\ . \" $ or spaces."
        case .incompleteOption(let key): "The option “\(key)” needs a value, like \(key)=value."
        case let .invalidOptionValue(key, value, expected): "“\(value)” isn’t a valid value for \(key). Use \(expected)."
        case let .conflictingOptions(first, second): "\(first) and \(second) can’t be used together or with different values."
        case .unsupportedAuthMechanism(let mechanism):
            "\(mechanism) authentication isn’t supported. PuggleDB supports \(Self.supportedMechanisms)."
        case .mechanismNeedsUsername(let mechanism):
            mechanism == Authentication.Mechanism.gssapi.rawValue
                ? "GSSAPI authentication needs the Kerberos user principal as the username, like alice%40EXAMPLE.COM@host."
                : "\(mechanism) authentication needs a username."
        case .mechanismTakesNoPassword(let mechanism):
            "\(mechanism) authentication uses \(Self.credential(of: mechanism)), not a password. Remove the password from the connection string."
        case .malformedMechanismProperties:
            "authMechanismProperties takes NAME:value pairs separated by commas, like SERVICE_NAME:mongodb."
        case let .unsupportedMechanismProperty(name, mechanism?):
            "\(mechanism) authentication doesn’t take the property \(name)."
                + (Self.takenProperties(of: mechanism).map { " It takes \($0)." } ?? "")
        case let .unsupportedMechanismProperty(name, nil):
            "\(name) is a property of GSSAPI or MONGODB-OIDC authentication. Set authMechanism, or remove authMechanismProperties."
        case let .invalidMechanismProperty(name, value, expected):
            value.isEmpty ? "\(name) needs a value." : "“\(value)” isn’t a valid \(name). Use \(expected)."
        case .secretMechanismProperty(let name):
            "\(name) can’t be in a connection string. Enter the session token in the connection’s settings, which keep it in the keychain."
        case .mechanismPropertyNotAllowed(let name):
            "\(name) can’t be in a connection string. Set the allowed hosts in the connection’s settings."
        case .tokenResourceNeedsEnvironment: "TOKEN_RESOURCE goes with ENVIRONMENT:azure or ENVIRONMENT:gcp."
        case .environmentNeedsTokenResource(let environment): "ENVIRONMENT:\(environment) needs a TOKEN_RESOURCE, the token’s audience."
        case .environmentTakesNoUsername(let environment):
            "ENVIRONMENT:\(environment) doesn’t take a username. Remove it from the connection string."
        case .directConnectionWithSRV: "directConnection=true can’t be used with a mongodb+srv:// string, which names a whole deployment."
        case .directConnectionWithMultipleHosts: "directConnection=true takes exactly one host."
        case .unsupportedSecretOption(let key): "\(key) isn’t supported. Remove it; PuggleDB keeps secrets only in the keychain."
        case .proxyOptionWithoutHost(let key): "\(key) needs proxyHost, the SOCKS5 proxy’s host name."
        case .noSRVRecords(let name): "DNS has no SRV records for \(name)."
        case let .srvHostOutsideDomain(host, domain): "The DNS seed list returned \(host), which isn’t in \(domain)."
        case .multipleTXTRecords: "DNS returned more than one TXT record for the seed list."
        case .unsupportedTXTOption(let key): "The seed list’s TXT record sets \(key), which a TXT record isn’t allowed to set."
        case .emptyPostgres:
            "Enter a connection string that starts with postgresql:// or postgres://, or settings like host=db.example.com dbname=shop."
        case .notPostgres:
            "A PostgreSQL connection string starts with postgresql:// or postgres://, or lists settings like host=db.example.com dbname=shop."
        case .unterminatedQuote(let key): "The value of \(key) opens a quote (') that never closes."
        case let .portCountMismatch(ports, hosts):
            "The connection string has \(ports) ports for \(hosts) hosts. Give one port for every host, or one port for all of them."
        case .emptyRedis:
            "Enter a connection string that starts with redis:// or rediss://, or a host and port like localhost:6379."
        case .notRedis:
            "A Redis connection string starts with redis:// or rediss://, or is a host and port like localhost:6379."
        case .invalidRedisDatabase(let database):
            "“\(database)” isn’t a database number. Redis numbers its databases from 0, like redis://localhost:6379/2."
        case .emptySQLServer:
            "Enter a connection string like Server=db.example.com;Database=shop, or one that starts with sqlserver:// or mssql://."
        case .notSQLServer:
            "A SQL Server connection string lists settings like Server=db.example.com;Database=shop, or starts with sqlserver:// or mssql://."
        case .unterminatedSQLServerQuote(let keyword): "The value of \(keyword) opens a quote that never closes."
        case let .invalidSQLServerValue(keyword, value, expected): "“\(value)” isn’t a value \(keyword) takes. Use \(expected)."
        case let .unsupportedSQLServerSetting(keyword, reason): "\(keyword) isn’t supported: \(reason)"
        case .emptyMySQL:
            "Enter a connection string that starts with mysql://, like mysql://admin@db.example.com:3306/shop, or settings like Server=db.example.com;Database=shop."
        case .notMySQL:
            "A MySQL connection string starts with mysql://, like mysql://admin@db.example.com:3306/shop, or lists settings like Server=db.example.com;Database=shop."
        case .emptyMariaDB:
            "Enter a connection string that starts with mariadb://, like mariadb://admin@db.example.com:3306/shop, or settings like Server=db.example.com;Database=shop."
        case .notMariaDB:
            "A MariaDB connection string starts with mariadb:// or mysql://, like mariadb://admin@db.example.com:3306/shop, or lists settings like Server=db.example.com;Database=shop."
        case let .invalidMySQLValue(key, value, expected): "“\(value)” isn’t a value \(key) takes. Use \(expected)."
        case let .unsupportedMySQLSetting(key, reason): "\(key) isn’t supported: \(reason)"
        case .emptySQLite: "Enter the path of a SQLite database file, like ~/Documents/shop.sqlite, or a file: URI."
        case .notSQLite:
            "A SQLite connection string is a database file’s path, like ~/Documents/shop.sqlite, a file: URI, or a sqlite:, jdbc:sqlite: or Data Source= string naming the file."
        case let .unsupportedSQLiteSetting(key, reason): "\(key) isn’t supported: \(reason)"
        case .emptySnowflake:
            "Enter a connection string that starts with snowflake://, like snowflake://jsmith@myorg-myaccount/SALES?warehouse=COMPUTE_WH, or the account’s URL."
        case .notSnowflake:
            "A Snowflake connection string starts with snowflake:// or jdbc:snowflake://, like snowflake://jsmith@myorg-myaccount/SALES, or is the account’s URL, like https://myorg-myaccount.snowflakecomputing.com."
        case .invalidSnowflakeAccount(let account):
            account.isEmpty
                ? "Add the account identifier, like snowflake://jsmith@myorg-myaccount."
                : "“\(account)” isn’t a Snowflake account identifier. Use the organization and account name, like myorg-myaccount, or the account locator, like xy12345.us-east-2.aws."
        case .emptyRedshift:
            "Enter a connection string that starts with redshift:// or jdbc:redshift://, like jdbc:redshift://examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com:5439/dev, or the endpoint."
        case .notRedshift:
            "An Amazon Redshift connection string starts with redshift://, jdbc:redshift:// or jdbc:redshift:iam://, like jdbc:redshift://examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com:5439/dev, lists settings like Server=examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com;Database=dev, or is the endpoint."
        case .missingRedshiftEndpoint:
            "Add the endpoint’s host, like jdbc:redshift://examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com:5439/dev."
        case .unterminatedRedshiftBrace(let key): "The value of \(key) opens a brace ({) that never closes."
        case let .unsupportedRedshiftSetting(key, reason): "\(key) isn’t supported: \(reason)"
        }
    }

    static let supportedMechanisms = "SCRAM-SHA-1, SCRAM-SHA-256, MONGODB-X509, PLAIN, GSSAPI, MONGODB-AWS and MONGODB-OIDC"

    /// What a mechanism that takes no password signs in with.
    private static func credential(of mechanism: String) -> String {
        switch mechanism {
        case Authentication.Mechanism.gssapi.rawValue: "the Mac’s Kerberos ticket"
        case Authentication.Mechanism.oidc.rawValue: "your identity provider’s sign-in"
        default: "the client certificate"
        }
    }

    /// The properties a mechanism takes, as a list for a sentence, or nil when it takes none.
    private static func takenProperties(of mechanism: String) -> String? {
        guard let known = Authentication.Mechanism(rawValue: mechanism) else { return nil }
        let names = Authentication.propertyNames(of: known).filter { $0 != Authentication.Property.allowedHosts }
        return names.isEmpty ? nil : names.formatted(.list(type: .or))
    }

    /// `host` from `host:port` or `[ipv6]` from `[ipv6]:port`, so the message is safe even when
    /// a caller passes the whole piece: what follows the colon may be a password.
    private static func withoutPort(_ piece: String) -> String {
        if piece.hasPrefix("["), let close = piece.firstIndex(of: "]") { return String(piece[...close]) }
        return String(piece.prefix { $0 != ":" })
    }
}
