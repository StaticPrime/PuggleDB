import Foundation

/// Amazon Redshift's connection strings, in every form they come in:
///
/// - PuggleDB's `redshift://` links, which Copy URI writes:
///   `redshift://awsuser@examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com/dev?sslmode=verify-ca`;
/// - JDBC URLs, `jdbc:redshift://host:5439/dev;UID=awsuser` and `jdbc:redshift:iam://` (with an endpoint, or a cluster
///   and its region: `jdbc:redshift:iam://examplecluster:us-west-2/dev`);
/// - ODBC settings: `Driver={Amazon Redshift (x64)}; Server=…; Database=dev; UID=awsuser; Port=5439`;
/// - `postgresql://` URIs and PostgreSQL's `key=value` settings, which Redshift's endpoints take too;
/// - the endpoint the AWS console shows: `examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com:5439/dev`.
public enum RedshiftConnectionString {
    /// Reads a connection string into a new connection's settings, with the password when the string has one (never
    /// the placeholder the AWS console writes in its ODBC URL). Any host will do: an endpoint, a custom domain name,
    /// 127.0.0.1. The sign-in method comes from a link's `auth`, else `plugin_name`, else `secret_id`, else
    /// `jdbc:redshift:iam://` or `IAM=1`, else a password, with the method's settings (`DbUser`, `login_url`,
    /// `idp_tenant`, `issuer_url`…); TLS from `sslmode`, else `ssl`, else `verify-full`. Settings PuggleDB has no field
    /// for are kept in `extraParameters` under their names in lower case, unused, as are the settings of sign-in methods
    /// the connection doesn't use.
    ///
    /// Throws `ConnectionStringError` with a sentence for a string that isn't Redshift's, and for one that holds a secret
    /// PuggleDB keeps only in the keychain (an AWS secret access key or session token, a client secret, a token).
    public static func parse(_ text: String) throws -> (profile: RedshiftProfile, password: String?) {
        try RedshiftConnectionStringParser.parse(text)
    }

    /// The `redshift://` link for a profile, without secrets: the user, host, port (when it isn't 5439) and database,
    /// then the settings that differ from a new connection's, then `extraParameters` by name. Reading it back gives the
    /// same settings. SSH, the proxy and the CA certificate aren't written.
    public static func format(_ profile: RedshiftProfile) -> String {
        RedshiftConnectionStringParser.format(profile)
    }

    /// Whether `text` looks like an Amazon Redshift connection string rather than another kind's, for pasting: a
    /// `redshift://` link, a `jdbc:redshift://` or `jdbc:redshift:iam://` URL, ODBC or `key=value` settings that name
    /// Redshift's driver, one of Redshift's own settings or a Redshift endpoint, a `postgresql://` URI whose host is a
    /// Redshift endpoint, or an endpoint by itself.
    public static func looksLikeConnectionString(_ text: String) -> Bool {
        RedshiftConnectionStringParser.looksLikeConnectionString(text)
    }
}

/// Reads and writes Amazon Redshift's connection strings. Every form becomes settings applied in order to a new
/// connection (`RedshiftSettingsReader`).
enum RedshiftConnectionStringParser {
    static let scheme = "redshift://"
    static let jdbcScheme = "jdbc:redshift://"
    static let jdbcIAMScheme = "jdbc:redshift:iam://"
    static let postgresSchemes = ["postgresql://", "postgres://"]

    // MARK: Reading

    static func parse(_ text: String) throws(ConnectionStringError) -> (profile: RedshiftProfile, password: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw .emptyRedshift }
        var reader = RedshiftSettingsReader()
        if let rest = trimmed.droppingPrefix(caseInsensitive: jdbcIAMScheme) {
            reader.signsInWithIAM = true
            try readJDBC(rest, iam: true, into: &reader)
        } else if let rest = trimmed.droppingPrefix(caseInsensitive: jdbcScheme) {
            try readJDBC(rest, iam: false, into: &reader)
        } else if let rest = trimmed.droppingPrefix(caseInsensitive: scheme)
                    ?? postgresSchemes.lazy.compactMap({ trimmed.droppingPrefix(caseInsensitive: $0) }).first {
            try readURI(rest, into: &reader)
        } else if trimmed.contains("://") {
            throw .notRedshift
        } else if trimmed.contains("=") {
            for setting in try keywordSettings(trimmed) {
                try reader.apply(key: setting.key, value: setting.value)
            }
        } else if let endpoint = bareEndpoint(trimmed) {
            reader.profile.host = endpoint.host
            if let port = endpoint.port { reader.profile.port = port }
            if let database = endpoint.database, !database.isEmpty { reader.profile.database = database }
        } else {
            throw .notRedshift
        }
        return try reader.finish()
    }

    static func looksLikeConnectionString(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if [scheme, jdbcScheme, jdbcIAMScheme].contains(where: { trimmed.droppingPrefix(caseInsensitive: $0) != nil }) { return true }
        if postgresSchemes.contains(where: { trimmed.droppingPrefix(caseInsensitive: $0) != nil }) {
            return (try? parse(trimmed))?.profile.endpoint != nil
        }
        guard !trimmed.contains("://") else { return false }
        if trimmed.contains("=") {
            guard let settings = try? keywordSettings(trimmed) else { return false }
            return settings.contains { setting in
                let name = normalized(setting.key)
                switch name {
                case "driver": return setting.value.lowercased().contains("redshift")
                case "host", "server": return RedshiftEndpoint(host: hostAndPort(setting.value).host) != nil
                default: return redshiftOnlyNames.contains(name)
                }
            }
        }
        return bareEndpoint(trimmed).flatMap { RedshiftEndpoint(host: $0.host) } != nil
    }

    /// Settings only Redshift's strings use, by `normalized` name.
    static let redshiftOnlyNames: Set<String> = [
        "clusterid", "clusteridentifier", "dbuser", "dbgroups", "autocreate", "iamduration", "groupfederation", "querygroup",
        "isserverless", "serverlessacctid", "serverlessworkgroup", "pluginname",
    ]

    /// `[user[:password]@]host[:port][/database][?name=value[&…]]`, percent-decoded: a `redshift://` link, or a
    /// `postgresql://` URI. The host ends at the first `/` or `?`, and the user info is everything before its last `@`,
    /// so an unencoded `@` or `:` in a password reads only one way; an `@` after the host could be part of a password
    /// cut short by an unencoded `/` or `?`, so it's refused.
    private static func readURI(_ rest: Substring, into reader: inout RedshiftSettingsReader) throws(ConnectionStringError) {
        let authorityEnd = rest.firstIndex { $0 == "/" || $0 == "?" } ?? rest.endIndex
        let tail = rest[authorityEnd...]
        guard !tail.contains("@") else { throw .unescapedUserInfo }
        try readAuthority(rest[..<authorityEnd], allowsClusterAndRegion: false, into: &reader)
        var query: Substring?
        if tail.first == "/" {
            let afterSlash = tail.dropFirst()
            let queryStart = afterSlash.firstIndex(of: "?")
            let database = try decoded(afterSlash[..<(queryStart ?? afterSlash.endIndex)], part: "database name")
            if !database.isEmpty { reader.profile.database = database }
            query = queryStart.map { afterSlash[afterSlash.index(after: $0)...] }
        } else if !tail.isEmpty {
            query = tail.dropFirst()
        }
        for pair in query?.split(separator: "&") ?? [] {
            try readOption(pair, into: &reader)
        }
    }

    /// What follows `jdbc:redshift://` or `jdbc:redshift:iam://`: `host[:port][/database]`, or for IAM
    /// `cluster:region[/database]`, then properties after `?` or `;`, separated by `&` or `;`.
    private static func readJDBC(_ rest: Substring, iam: Bool, into reader: inout RedshiftSettingsReader) throws(ConnectionStringError) {
        let serverEnd = rest.firstIndex { $0 == "/" || $0 == "?" || $0 == ";" } ?? rest.endIndex
        try readAuthority(rest[..<serverEnd], allowsClusterAndRegion: iam, into: &reader)
        var tail = rest[serverEnd...]
        if tail.first == "/" {
            tail = tail.dropFirst()
            let databaseEnd = tail.firstIndex { $0 == "?" || $0 == ";" } ?? tail.endIndex
            let database = try decoded(tail[..<databaseEnd], part: "database name")
            if !database.isEmpty { reader.profile.database = database }
            tail = tail[databaseEnd...]
        }
        guard !tail.isEmpty else { return }
        for pair in tail.dropFirst().split(whereSeparator: { $0 == "&" || $0 == ";" }) {
            try readOption(pair, into: &reader)
        }
    }

    /// `[user[:password]@]host[:port]` or `[ipv6][:port]`, percent-decoded; with `allowsClusterAndRegion`,
    /// `cluster:region` too, when what follows the colon is a region rather than a port. Errors quote only the host,
    /// never what follows its colon, which can be a password when the `@host` is missing.
    private static func readAuthority(_ authority: Substring, allowsClusterAndRegion: Bool,
                                      into reader: inout RedshiftSettingsReader) throws(ConnectionStringError) {
        var hostPart = authority
        if let at = authority.lastIndex(of: "@") {
            let userInfo = authority[..<at]
            hostPart = authority[authority.index(after: at)...]
            guard !userInfo.contains(where: \.isWhitespace) else { throw .unescapedUserInfo }
            let colon = userInfo.firstIndex(of: ":")
            let user = decodedLeniently(userInfo[..<(colon ?? userInfo.endIndex)])
            if !user.isEmpty { reader.profile.user = user }
            if let colon { reader.password = decodedLeniently(userInfo[userInfo.index(after: colon)...]) }
        }
        guard !hostPart.contains(",") else {
            throw .unsupportedRedshiftSetting(key: "A list of hosts", reason: "an Amazon Redshift connection reaches one endpoint.")
        }
        if hostPart.first == "[" {
            guard let close = hostPart.firstIndex(of: "]") else { throw .invalidHost(String(hostPart)) }
            let quoted = String(hostPart[...close])
            let after = hostPart[hostPart.index(after: close)...]
            guard after.isEmpty || after.first == ":" else { throw .invalidHost(quoted) }
            reader.profile.host = try decoded(hostPart[hostPart.index(after: hostPart.startIndex)..<close], part: "host")
            if !after.dropFirst().isEmpty { reader.profile.port = try port(after.dropFirst(), host: quoted) }
            return
        }
        guard let colon = hostPart.firstIndex(of: ":") else {
            reader.profile.host = try decoded(hostPart, part: "host")
            return
        }
        let name = try decoded(hostPart[..<colon], part: "host")
        let after = hostPart[hostPart.index(after: colon)...]
        if allowsClusterAndRegion, !after.isEmpty, RedshiftEndpoint.isRegion(after.lowercased()) {
            // JDBC's `jdbc:redshift:iam://examplecluster:us-west-2/dev`: no host, the cluster found by its identifier.
            try reader.apply(key: "ClusterID", value: name)
            try reader.apply(key: "Region", value: String(after))
            return
        }
        reader.profile.host = name
        if !after.isEmpty { reader.profile.port = try port(after, host: name) }
    }

    /// One `name=value` of a URI's or JDBC URL's options, both percent-decoded. A name without `=` has an empty value,
    /// which turns a switch on (`ssl`).
    private static func readOption(_ pair: Substring, into reader: inout RedshiftSettingsReader) throws(ConnectionStringError) {
        guard let equals = pair.firstIndex(of: "=") else {
            let key = try decoded(pair, part: "option name")
            guard !key.isEmpty else { return }
            try reader.apply(key: key, value: "")
            return
        }
        let key = try decoded(pair[..<equals], part: "option name")
        guard !key.isEmpty else { throw .invalidPercentEncoding(part: "option name") }
        try reader.apply(key: key, value: try decoded(pair[pair.index(after: equals)...], part: "value of \(key)"))
    }

    /// ODBC's `key=value;…`, with values in `{…}` taken whole (`}}` for a brace inside), where the first setting of a
    /// name wins; or PostgreSQL's `key=value` settings separated by spaces, quoted with `'`, where a later one wins.
    static func keywordSettings(_ text: String) throws(ConnectionStringError) -> [(key: String, value: String)] {
        guard text.contains(";") || text.contains("={") else {
            do {
                return try PGConnectionStringParser.keywordSettings(text)
            } catch .notPostgres {
                throw .notRedshift
            } catch {
                throw error
            }
        }
        var settings: [(key: String, value: String)] = []
        var seen: Set<String> = []
        var rest = Substring(text)
        while true {
            rest = rest.drop { $0 == ";" || $0.isWhitespace }
            guard !rest.isEmpty else { break }
            guard let equals = rest.firstIndex(of: "="), !rest[..<equals].contains(";") else {
                throw .incompleteOption(String(rest.prefix { $0 != ";" }).trimmingCharacters(in: .whitespaces))
            }
            let key = String(rest[..<equals]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { throw .notRedshift }
            rest = rest[rest.index(after: equals)...].drop { $0 == " " || $0 == "\t" }
            var value = ""
            if rest.first == "{" {
                var index = rest.index(after: rest.startIndex)
                var closed = false
                while index < rest.endIndex {
                    let character = rest[index]
                    let next = rest.index(after: index)
                    if character == "}" {
                        if next < rest.endIndex, rest[next] == "}" {
                            value.append("}")
                            index = rest.index(after: next)
                            continue
                        }
                        closed = true
                        rest = rest[next...]
                        break
                    }
                    value.append(character)
                    index = next
                }
                guard closed else { throw .unterminatedRedshiftBrace(key) }
                rest = rest.drop { $0 == " " || $0 == "\t" }
                guard rest.isEmpty || rest.first == ";" else { throw .unterminatedRedshiftBrace(key) }
            } else {
                let end = rest.firstIndex(of: ";") ?? rest.endIndex
                value = String(rest[..<end]).trimmingCharacters(in: .whitespaces)
                rest = rest[end...]
            }
            guard seen.insert(normalized(key)).inserted else { continue }
            settings.append((key, value))
        }
        return settings
    }

    /// The endpoint as the AWS console shows it, `host[:port][/database]`, or nil for text that isn't one.
    static func bareEndpoint(_ text: String) -> (host: String, port: Int?, database: String?)? {
        guard !text.contains(where: { $0.isWhitespace || "@?=;,\\\"'".contains($0) }) else { return nil }
        let slash = text.firstIndex(of: "/")
        let database = slash.map { String(text[text.index(after: $0)...]) }
        guard database?.contains("/") != true else { return nil }
        let (host, portText) = hostAndPort(String(text[..<(slash ?? text.endIndex)]))
        guard !host.isEmpty, MySQLConnectionString.isHost(host) else { return nil }
        guard let portText else { return (host, nil, database) }
        guard let port = Int(decimalDigits: Substring(portText)), (1...65_535).contains(port) else { return nil }
        return (host, port, database)
    }

    /// `host:port` or `[ipv6]:port` split at the port's colon, the brackets dropped; an IPv6 address without brackets,
    /// or anything else, is all host.
    static func hostAndPort(_ text: String) -> (host: String, port: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") {
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            let after = trimmed[trimmed.index(after: close)...]
            return (host, after.hasPrefix(":") ? String(after.dropFirst()) : nil)
        }
        let colons = trimmed.filter { $0 == ":" }.count
        guard colons == 1, let colon = trimmed.firstIndex(of: ":") else { return (trimmed, nil) }
        return (String(trimmed[..<colon]), String(trimmed[trimmed.index(after: colon)...]))
    }

    static func port(_ text: Substring, host: String) throws(ConnectionStringError) -> Int {
        guard let port = Int(decimalDigits: text.trimmingCharacters(in: .whitespaces)[...]), (1...65_535).contains(port) else {
            throw .invalidPort(host)
        }
        return port
    }

    private static func decoded(_ text: Substring, part: String) throws(ConnectionStringError) -> String {
        guard let decoded = PercentEncoding.decode(text) else { throw .invalidPercentEncoding(part: part) }
        return decoded
    }

    /// Percent-decoded when every `%` starts a valid escape; otherwise the part was typed unencoded (`100%sure`).
    private static func decodedLeniently(_ text: Substring) -> String {
        PercentEncoding.decode(text) ?? String(text)
    }

    /// A setting's name without case, dashes, underscores or spaces: `DbUser`, `db_user` and `DBUSER` are "dbuser".
    static func normalized(_ key: String) -> String {
        key.lowercased().filter { $0 != "_" && $0 != "-" && $0 != " " }
    }

    /// Whether a setting's name (`normalized`) says it holds a secret PuggleDB keeps only in the keychain.
    static func holdsSecret(_ name: String) -> Bool {
        guard !["tokentype", "secretid", "sslpasswordcallback"].contains(name) else { return false }
        return ["password", "passwd", "pwd", "secret", "token", "privatekey", "passphrase"].contains { name.contains($0) }
    }

    /// Whether a password is the placeholder the AWS console writes in the ODBC URL it shows
    /// (`PWD=insert_your_master_user_password_here`), which isn't a password.
    static func isPlaceholderPassword(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.hasPrefix("insert_your_") && lower.hasSuffix("_here")
    }

    // MARK: Writing

    static func format(_ profile: RedshiftProfile) -> String {
        var text = scheme
        let user = profile.user.trimmingCharacters(in: .whitespaces)
        if !user.isEmpty { text += PercentEncoding.encode(user) + "@" }
        let host = profile.host.trimmingCharacters(in: .whitespaces)
        text += host.hasPrefix("[") ? host : host.contains(":") ? "[" + host + "]" : PercentEncoding.encode(host)
        if profile.port != RedshiftProfile.defaultPort { text += ":" + String(profile.port) }
        let database = profile.database.trimmingCharacters(in: .whitespaces)
        if !database.isEmpty { text += "/" + PercentEncoding.encode(database) }
        let options = self.options(of: profile)
        if !options.isEmpty {
            text += "?" + options.map { name, value in
                PercentEncoding.encode(name) + "=" + PercentEncoding.encode(value, allowing: PercentEncoding.optionValueAllowed)
            }.joined(separator: "&")
        }
        return text
    }

    /// The link's options, in a fixed order: where the cluster or workgroup is, how the connection signs in and where
    /// its AWS keys come from, then TLS and the session's settings, then the string's other settings by name.
    private static func options(of profile: RedshiftProfile) -> [(String, String)] {
        var options: [(String, String)] = []
        if profile.deployment != RedshiftSettingsReader.deployment(host: profile.host, workgroupName: profile.workgroupName,
                                                                     accountID: profile.accountID, clusterIdentifier: profile.clusterIdentifier) {
            options.append(("is_serverless", profile.deployment == .serverless ? "true" : "false"))
        }
        if !profile.clusterIdentifier.isEmpty { options.append(("cluster_identifier", profile.clusterIdentifier)) }
        if !profile.workgroupName.isEmpty { options.append(("serverless_work_group", profile.workgroupName)) }
        if !profile.accountID.isEmpty { options.append(("serverless_acct_id", profile.accountID)) }
        if !profile.region.isEmpty { options.append(("region", profile.region)) }
        options += signInOptions(of: profile.authentication)
        switch profile.aws?.credentials {
        case .accessKey(let accessKeyID)? where !accessKeyID.isEmpty: options.append(("access_key_id", accessKeyID))
        case .environment?: options.append(("aws_credentials", "environment"))
        case .profile(let name)?: options.append(("profile", name))
        default: break
        }
        if profile.sslMode != .verifyFull { options.append(("sslmode", profile.sslMode.rawValue)) }
        if let name = profile.applicationName, !name.isEmpty { options.append(("application_name", name)) }
        if !profile.queryGroup.isEmpty { options.append(("query_group", profile.queryGroup)) }
        if let seconds = profile.statementTimeoutSeconds, seconds > 0 { options.append(("statement_timeout", "\(seconds)s")) }
        if !profile.usesKeepalives { options.append(("tcp_keepalive", "false")) }
        if let seconds = profile.keepaliveIdleSeconds { options.append(("keepalive_time", String(seconds))) }
        if profile.loginTimeoutSeconds != RedshiftProfile.defaultLoginTimeoutSeconds {
            options.append(("login_timeout", String(profile.loginTimeoutSeconds)))
        }
        if profile.isReadOnly { options.append(("read_only", "true")) }
        for key in profile.extraParameters.keys.sorted() {
            let name = normalized(key)
            guard !RedshiftSettingsReader.fieldNames.contains(name), !holdsSecret(name) else { continue }
            options.append((key, profile.extraParameters[key] ?? ""))
        }
        return options
    }

    /// `auth` and the settings the sign-in method uses, where they differ from a new connection's.
    private static func signInOptions(of authentication: RedshiftAuthentication) -> [(String, String)] {
        var options: [(String, String)] = []
        func add(_ name: String, _ value: String) {
            if !value.isEmpty { options.append((name, value)) }
        }
        switch authentication {
        case .password:
            break
        case .secretsManager(let settings):
            add("auth", "secrets-manager")
            add("secret_id", settings.secretID)
        case .iam(let settings):
            add("auth", "iam")
            add("db_user", settings.databaseUser)
            if settings.autoCreate { add("auto_create", "true") }
            add("db_groups", settings.databaseGroups.joined(separator: ","))
            if settings.durationSeconds != RedshiftIAMSettings().durationSeconds { add("iam_duration", String(settings.durationSeconds)) }
            if settings.usesIAMIdentity { add("group_federation", "true") }
        case .browserSSO(let settings):
            add("auth", RedshiftSettingsReader.authName(of: settings.kind))
            switch settings.kind {
            case .saml:
                add("login_url", settings.loginURL)
                add("preferred_role", settings.preferredRole)
            case .oidc:
                add("issuer_url", settings.issuerURL)
                add("authorization_url", settings.authorizationURL)
                add("token_url", settings.tokenURL)
                add("client_id", settings.clientID)
                add("scope", settings.scope)
                add("role_arn", settings.roleARN)
                add("role_session_name", settings.roleSessionName)
            case .identityCenter:
                add("issuer_url", settings.issuerURL)
                add("idc_region", settings.region)
                add("identity_namespace", settings.identityNamespace)
                add("idc_client_display_name", settings.clientDisplayName)
            }
            if settings.signsInThroughIAM {
                add("db_groups", settings.dbGroups.joined(separator: ","))
                if let autoCreate = settings.autoCreate { add("auto_create", autoCreate ? "true" : "false") }
                if settings.forceLowercase { add("force_lowercase", "true") }
                if settings.prefersIdentityProviderUser { add("allow_db_user_override", "true") }
                if settings.durationSeconds != RedshiftSSOSettings.defaultDurationSeconds { add("iam_duration", String(settings.durationSeconds)) }
            }
            if settings.listenPort != RedshiftSSOSettings.defaultListenPort { add("listen_port", String(settings.listenPort)) }
            if settings.responseTimeoutSeconds != RedshiftSSOSettings.defaultResponseTimeoutSeconds {
                add("idp_response_timeout", String(settings.responseTimeoutSeconds))
            }
        case .identityProviderToken(let settings):
            switch settings.source {
            case .browser:
                add("auth", "idp-browser")
                add("idp_tenant", settings.tenantID)
                add("client_id", settings.clientID)
                add("scope", settings.scope)
                add("provider_name", settings.providerName)
                if settings.authority != RedshiftTokenSettings.defaultAuthority { add("idp_authority", settings.authority) }
                if settings.listenPort != RedshiftSSOSettings.defaultListenPort { add("listen_port", String(settings.listenPort)) }
                if settings.responseTimeoutSeconds != RedshiftSSOSettings.defaultResponseTimeoutSeconds {
                    add("idp_response_timeout", String(settings.responseTimeoutSeconds))
                }
            case .pasted:
                add("auth", "idp-token")
                switch settings.pastedKind {
                case .identityProviderJWT:
                    add("provider_name", settings.providerName)
                case .identityCenterAccessToken, .identityCenterJWT:
                    add("token_type", settings.pastedKind == .identityCenterJWT ? "EXT_JWT" : "ACCESS_TOKEN")
                    add("identity_namespace", settings.identityNamespace)
                }
            }
        }
        return options
    }
}

/// A new connection's settings, filled from a string's settings in the order they were written: a later one wins,
/// but for TLS, where `sslmode` wins over `ssl` wherever it stands. The sign-in method's settings are read whatever
/// the method; the ones the method doesn't use are kept with the other settings.
struct RedshiftSettingsReader {
    var profile = RedshiftProfile()
    var password: String?
    /// `jdbc:redshift:iam://`, `IAM=1` or `iam=true`.
    var signsInWithIAM = false
    private var sslMode: PostgresSSLMode?
    private var usesSSL: Bool?
    private var deployment: RedshiftDeployment?
    /// The method a link's `auth` names.
    private var namedMethod: Method?
    /// The method `plugin_name` names.
    private var pluginMethod: Method?
    private var secretID: String?
    private var iam = RedshiftIAMSettings()
    private var sso = RedshiftSSOSettings()
    private var token = RedshiftTokenSettings()
    /// `token_type`'s kind of token.
    private var tokenKind: RedshiftPastedTokenKind?
    /// `DbUser`, which IAM's settings keep and single sign-on makes the connection's user.
    private var databaseUser: String?
    /// The sign-in settings as written, by `normalized` name, for the ones the method doesn't use.
    private var signInOptions: [(name: String, key: String, value: String)] = []
    private var awsCredentials: RedshiftAWSCredentialSource?
    private var extra: [String: String] = [:]

    /// How a connection signs in, before its settings are filled in.
    private enum Method: Equatable {
        case password
        case secretsManager
        case iam
        case singleSignOn(RedshiftSSOSettings.Kind)
        case token(RedshiftTokenSource, RedshiftPastedTokenKind?)
    }

    /// The names (`normalized`) of the settings PuggleDB has a field for or reads in its own way, which never go with
    /// the other settings when they're written.
    static let fieldNames: Set<String> = Set([
        "host", "server", "hostname", "port", "database", "dbname", "db", "user", "uid", "username", "userid", "password", "pwd",
        "sslmode", "authmech", "ssl", "applicationname", "querygroup", "statementtimeout", "logintimeout", "timeout", "connecttimeout",
        "tcpkeepalive", "keepalive", "keepalives", "keepalivetime", "keepalivesidle", "readonly", "iam", "iamauth", "clusterid",
        "clusteridentifier", "region", "awsregion", "isserverless", "serverlessacctid", "serverlessworkgroup", "auth", "pluginname",
        "credentialsprovider", "secretid", "accesskeyid", "profile", "awsprofile", "awscredentials", "driver", "dsn", "filedsn",
    ]).union(signInNames)

    /// The sign-in methods' settings, by `normalized` name.
    static let signInNames: Set<String> = [
        "dbuser", "autocreate", "dbgroups", "iamduration", "groupfederation", "forcelowercase", "allowdbuseroverride", "loginurl",
        "preferredrole", "issuerurl", "authorizationurl", "tokenurl", "clientid", "scope", "rolearn", "rolesessionname", "idcregion",
        "identitynamespace", "idcclientdisplayname", "listenport", "idpresponsetimeout", "idptenant", "providername", "idpauthority",
        "tokentype",
    ]

    mutating func apply(key: String, value: String) throws(ConnectionStringError) {
        let name = RedshiftConnectionStringParser.normalized(key)
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if Self.signInNames.contains(name) {
            try applySignIn(name: name, key: key, value: value)
            signInOptions.append((name, key, value))
            return
        }
        switch name {
        case "host", "server", "hostname":
            let (host, port) = RedshiftConnectionStringParser.hostAndPort(trimmed)
            profile.host = host
            if let port { profile.port = try RedshiftConnectionStringParser.port(port[...], host: host) }
        case "port":
            profile.port = try RedshiftConnectionStringParser.port(trimmed[...], host: profile.host)
        case "database", "dbname", "db":
            profile.database = trimmed
        case "user", "uid", "username", "userid":
            profile.user = trimmed
        case "password", "pwd":
            password = value
        case "sslmode", "authmech":
            guard let mode = PostgresSSLMode(rawValue: trimmed.lowercased()) else {
                throw .invalidOptionValue(key: key, value: value, expected: "verify-full, verify-ca, require, prefer, allow or disable")
            }
            sslMode = mode
        case "ssl":
            usesSSL = try Self.bool(trimmed, key: key)
        case "applicationname":
            profile.applicationName = trimmed.isEmpty ? nil : trimmed
        case "querygroup":
            profile.queryGroup = trimmed
        case "statementtimeout":
            guard let seconds = PGStartupOptions.wholeSeconds(trimmed) else {
                throw .invalidOptionValue(key: key, value: value, expected: "a whole number of seconds, like 30s")
            }
            profile.statementTimeoutSeconds = seconds > 0 ? seconds : nil
        case "logintimeout", "timeout", "connecttimeout":
            // 0 waits as long as it takes elsewhere; PuggleDB keeps its own limit then.
            let seconds = try Self.number(trimmed, key: key, in: 0...86_400, of: "seconds")
            profile.loginTimeoutSeconds = seconds > 0 ? seconds : RedshiftProfile.defaultLoginTimeoutSeconds
        case "tcpkeepalive", "keepalive", "keepalives":
            profile.usesKeepalives = try Self.bool(trimmed, key: key)
        case "keepalivetime", "keepalivesidle":
            profile.keepaliveIdleSeconds = try Self.number(trimmed, key: key, in: 1...86_400, of: "seconds")
        case "readonly":
            profile.isReadOnly = try Self.bool(trimmed, key: key)
        case "iam", "iamauth":
            signsInWithIAM = try Self.bool(trimmed, key: key)
        case "clusterid", "clusteridentifier":
            let identifier = trimmed.lowercased()
            guard identifier.isEmpty || RedshiftEndpoint.isName(identifier) else {
                throw .invalidOptionValue(key: key, value: value, expected: "a cluster identifier of letters, digits and hyphens, like examplecluster")
            }
            profile.clusterIdentifier = identifier
        case "region", "awsregion":
            profile.region = try Self.region(trimmed, key: key)
        case "isserverless":
            deployment = try Self.bool(trimmed, key: key) ? .serverless : .provisioned
        case "serverlessworkgroup":
            let workgroup = trimmed.lowercased()
            guard workgroup.isEmpty || RedshiftEndpoint.isName(workgroup) else {
                throw .invalidOptionValue(key: key, value: value, expected: "a workgroup name of letters, digits and hyphens, like default-workgroup")
            }
            profile.workgroupName = workgroup
        case "serverlessacctid":
            guard trimmed.isEmpty || RedshiftEndpoint.isAccountID(trimmed) else {
                throw .invalidOptionValue(key: key, value: value, expected: "a twelve-digit AWS account ID")
            }
            profile.accountID = trimmed
        case "auth":
            namedMethod = try Self.method(named: trimmed, key: key)
        case "pluginname", "credentialsprovider":
            pluginMethod = try Self.method(plugin: trimmed, key: key)
        case "secretid":
            secretID = trimmed
        case "accesskeyid":
            awsCredentials = .accessKey(accessKeyID: trimmed)
        case "profile", "awsprofile":
            awsCredentials = .profile(name: trimmed)
        case "awscredentials":
            guard trimmed.lowercased() == "environment" else { throw .invalidOptionValue(key: key, value: value, expected: "environment") }
            awsCredentials = .environment
        case "driver":
            break
        case "dsn", "filedsn":
            throw .unsupportedRedshiftSetting(key: key, reason: "PuggleDB doesn’t read ODBC data sources. Paste the data source’s settings instead.")
        default:
            guard !RedshiftConnectionStringParser.holdsSecret(name) else { throw .unsupportedSecretOption(key) }
            extra[key.lowercased()] = value
        }
    }

    /// One of the sign-in methods' settings, into every method's settings that has it.
    private mutating func applySignIn(name: String, key: String, value: String) throws(ConnectionStringError) {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        switch name {
        case "dbuser":
            iam.databaseUser = trimmed
            databaseUser = trimmed
        case "autocreate":
            let autoCreate = try Self.bool(trimmed, key: key)
            iam.autoCreate = autoCreate
            sso.autoCreate = autoCreate
        case "dbgroups":
            let groups = trimmed.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            iam.databaseGroups = groups
            sso.dbGroups = groups
        case "iamduration":
            let seconds = try Self.number(trimmed, key: key, in: 900...3_600, of: "seconds")
            iam.durationSeconds = seconds
            sso.durationSeconds = seconds
        case "groupfederation":
            iam.usesIAMIdentity = try Self.bool(trimmed, key: key)
        case "forcelowercase":
            sso.forceLowercase = try Self.bool(trimmed, key: key)
        case "allowdbuseroverride":
            sso.prefersIdentityProviderUser = try Self.bool(trimmed, key: key)
        case "loginurl":
            sso.loginURL = trimmed
        case "preferredrole":
            sso.preferredRole = trimmed
        case "issuerurl":
            sso.issuerURL = trimmed
        case "authorizationurl":
            sso.authorizationURL = trimmed
        case "tokenurl":
            sso.tokenURL = trimmed
        case "clientid":
            sso.clientID = trimmed
            token.clientID = trimmed
        case "scope":
            sso.scope = trimmed
            token.scope = trimmed
        case "rolearn":
            sso.roleARN = trimmed
        case "rolesessionname":
            sso.roleSessionName = trimmed
        case "idcregion":
            sso.region = try Self.region(trimmed, key: key)
        case "identitynamespace":
            sso.identityNamespace = trimmed
            token.identityNamespace = trimmed
        case "idcclientdisplayname":
            sso.clientDisplayName = trimmed
        case "listenport":
            let port = try Self.number(trimmed, key: key, in: 1...65_535, of: "a port")
            sso.listenPort = port
            token.listenPort = port
        case "idpresponsetimeout":
            let seconds = try Self.number(trimmed, key: key, in: RedshiftSSOSettings.minimumResponseTimeoutSeconds...86_400, of: "seconds")
            sso.responseTimeoutSeconds = seconds
            token.responseTimeoutSeconds = seconds
        case "idptenant":
            token.tenantID = trimmed
        case "providername":
            token.providerName = trimmed
        case "idpauthority":
            token.authority = trimmed.isEmpty ? RedshiftTokenSettings.defaultAuthority : trimmed
        case "tokentype":
            switch trimmed.uppercased() {
            case "ACCESS_TOKEN": tokenKind = .identityCenterAccessToken
            case "EXT_JWT": tokenKind = .identityCenterJWT
            default: throw .invalidOptionValue(key: key, value: value, expected: "ACCESS_TOKEN or EXT_JWT")
            }
        default:
            break
        }
    }

    /// The settings, once every one is read. Throws when the string names no endpoint, or a host that can't be one.
    func finish() throws(ConnectionStringError) -> (profile: RedshiftProfile, password: String?) {
        var profile = self.profile
        let host = profile.host
        if host.isEmpty {
            guard !profile.clusterIdentifier.isEmpty || !profile.workgroupName.isEmpty else { throw .missingRedshiftEndpoint }
        } else {
            guard !host.hasPrefix("/") else { throw .unixSocketNotSupported }
            guard MySQLConnectionString.isHost(host) else { throw .invalidHost(host) }
        }
        profile.deployment = deployment ?? Self.deployment(host: host, workgroupName: profile.workgroupName, accountID: profile.accountID,
                                                           clusterIdentifier: profile.clusterIdentifier)
        let method = namedMethod ?? pluginMethod ?? (secretID != nil ? .secretsManager : signsInWithIAM ? .iam : .password)
        let used: Set<String>
        switch method {
        case .password:
            profile.authentication = .password
            used = []
        case .secretsManager:
            profile.authentication = .secretsManager(RedshiftSecretsManagerSettings(secretID: secretID ?? ""))
            used = []
        case .iam:
            profile.authentication = .iam(iam)
            used = ["dbuser", "autocreate", "dbgroups", "iamduration", "groupfederation"]
        case .singleSignOn(let kind):
            var settings = sso
            settings.kind = kind
            profile.authentication = .browserSSO(settings)
            switch kind {
            case .saml:
                used = ["dbuser", "autocreate", "dbgroups", "iamduration", "forcelowercase", "allowdbuseroverride", "loginurl", "preferredrole",
                        "listenport", "idpresponsetimeout"]
            case .oidc:
                used = ["dbuser", "autocreate", "dbgroups", "iamduration", "forcelowercase", "allowdbuseroverride", "issuerurl", "authorizationurl",
                        "tokenurl", "clientid", "scope", "rolearn", "rolesessionname", "listenport", "idpresponsetimeout"]
            case .identityCenter:
                used = ["issuerurl", "idcregion", "identitynamespace", "idcclientdisplayname", "listenport", "idpresponsetimeout"]
            }
            // The database user a federated sign-in asks for is the connection's.
            if kind != .identityCenter, profile.user.isEmpty, let databaseUser { profile.user = databaseUser }
        case .token(let source, let pluginKind):
            var settings = token
            settings.source = source
            if source == .pasted { settings.pastedKind = tokenKind ?? pluginKind ?? .identityProviderJWT }
            profile.authentication = .identityProviderToken(settings)
            used = source == .browser
                ? ["idptenant", "clientid", "scope", "providername", "idpauthority", "listenport", "idpresponsetimeout"]
                : ["tokentype", "identitynamespace", "providername"]
        }
        var extra = self.extra
        for option in signInOptions where !used.contains(option.name) {
            extra[option.key.lowercased()] = option.value
        }
        profile.extraParameters = extra
        profile.sslMode = sslMode ?? (usesSSL == false ? (method == .iam ? .prefer : .disable) : .verifyFull)
        profile.aws = awsCredentials.map { RedshiftAWSSettings(credentials: $0) }
        let password = self.password.flatMap { RedshiftConnectionStringParser.isPlaceholderPassword($0) ? nil : $0 }
        return (profile, password)
    }

    /// The deployment a string's host and names say, when no setting says: a Serverless endpoint's, else Serverless for
    /// a workgroup or an account without a cluster, else a provisioned cluster.
    static func deployment(host: String, workgroupName: String, accountID: String, clusterIdentifier: String) -> RedshiftDeployment {
        if let endpoint = RedshiftEndpoint(host: host) { return endpoint.deployment }
        return (!workgroupName.isEmpty || !accountID.isEmpty) && clusterIdentifier.isEmpty ? .serverless : .provisioned
    }

    /// A link's `auth` value for a single sign-on kind.
    static func authName(of kind: RedshiftSSOSettings.Kind) -> String {
        switch kind {
        case .saml: "browser-saml"
        case .oidc: "browser-oidc"
        case .identityCenter: "browser-identity-center"
        }
    }

    /// The sign-in a link's `auth` names.
    private static func method(named value: String, key: String) throws(ConnectionStringError) -> Method {
        switch value.lowercased() {
        case "password": return .password
        case "secrets-manager": return .secretsManager
        case "iam": return .iam
        case "idp-browser": return .token(.browser, nil)
        case "idp-token": return .token(.pasted, nil)
        default:
            guard let kind = RedshiftSSOSettings.Kind.allCases.first(where: { authName(of: $0) == value.lowercased() }) else {
                throw .invalidOptionValue(key: key, value: value,
                                          expected: "password, secrets-manager, iam, browser-saml, browser-oidc, browser-identity-center, idp-browser or idp-token")
            }
            return .singleSignOn(kind)
        }
    }

    /// The sign-in a credentials plugin's class name stands for, with or without its package.
    private static func method(plugin value: String, key: String) throws(ConnectionStringError) -> Method {
        switch value.split(separator: ".").last.map({ $0.lowercased() }) ?? "" {
        case "browsersamlcredentialsprovider": return .singleSignOn(.saml)
        case "browseridcauthplugin": return .singleSignOn(.identityCenter)
        case "browserazureoauth2credentialsprovider": return .token(.browser, nil)
        case "idptokenauthplugin": return .token(.pasted, .identityCenterAccessToken)
        case "basicjwtcredentialsprovider": return .token(.pasted, .identityProviderJWT)
        default:
            throw .invalidOptionValue(key: key, value: value,
                                      expected: "BrowserSamlCredentialsProvider, BrowserIdcAuthPlugin, BrowserAzureOAuth2CredentialsProvider, IdpTokenAuthPlugin or BasicJwtCredentialsProvider")
        }
    }

    /// `true`, `1`, `yes` or `on`, or nothing at all (a switch named alone); `false`, `0`, `no` or `off`.
    private static func bool(_ value: String, key: String) throws(ConnectionStringError) -> Bool {
        switch value.lowercased() {
        case "", "true", "1", "yes", "on": return true
        case "false", "0", "no", "off": return false
        default: throw .invalidOptionValue(key: key, value: value, expected: "true or false")
        }
    }

    /// A whole number in a range: `what` is "seconds" or "a port".
    private static func number(_ value: String, key: String, in range: ClosedRange<Int>, of what: String) throws(ConnectionStringError) -> Int {
        guard let number = Int(decimalDigits: value[...]), range.contains(number) else {
            throw .invalidOptionValue(key: key, value: value,
                                      expected: what == "seconds" ? "a number of seconds from \(range.lowerBound) to \(range.upperBound)"
                                          : "\(what) from \(range.lowerBound) to \(range.upperBound)")
        }
        return number
    }

    /// An AWS Region's code in lower case, or empty.
    private static func region(_ value: String, key: String) throws(ConnectionStringError) -> String {
        let region = value.lowercased()
        guard region.isEmpty || RedshiftEndpoint.isRegion(region) else {
            throw .invalidOptionValue(key: key, value: value, expected: "an AWS Region’s code, like us-west-2")
        }
        return region
    }
}
