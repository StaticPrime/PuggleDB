import Foundation

/// Snowflake's ways of naming an account in a connection string: `snowflake://` links
/// (`snowflake://user@myorg-myaccount/SALES/PUBLIC?warehouse=WH&role=ANALYST`), JDBC's `jdbc:snowflake://` strings, and
/// pasted account URLs (`https://myorg-myaccount.snowflakecomputing.com`, or the web interface's
/// `https://app.snowflake.com/myorg/myaccount/…`).
public enum SnowflakeConnectionString {
    /// Reads a connection string into a profile draft, with the password when the string has one. Throws
    /// `ConnectionStringError` with a sentence for a string that isn't Snowflake's, or that holds a secret PuggleDB
    /// keeps only in the keychain (a token, a private key's passphrase).
    public static func parse(_ text: String) throws -> (profile: SnowflakeProfile, password: String?) {
        try SnowflakeConnectionStringParser.parse(text)
    }

    /// The `snowflake://` link for a profile, without secrets.
    public static func format(_ profile: SnowflakeProfile) -> String {
        SnowflakeConnectionStringParser.format(profile)
    }

    /// Whether `text` looks like a Snowflake connection string rather than another kind's, for pasting.
    public static func looksLikeConnectionString(_ text: String) -> Bool {
        SnowflakeConnectionStringParser.looksLikeConnectionString(text)
    }
}

enum SnowflakeConnectionStringParser {
    static let scheme = "snowflake://"
    static let jdbcScheme = "jdbc:snowflake://"
    /// The web interface's host, whose paths name the account.
    static let webHost = "app.snowflake.com"

    static func looksLikeConnectionString(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix(scheme) || lower.hasPrefix(jdbcScheme) { return true }
        if lower.hasPrefix("https://") || lower.hasPrefix("http://"), let host = URLComponents(string: trimmed)?.host?.lowercased() {
            return host == webHost || SnowflakeAccountIdentifier(host: host) != nil
        }
        return !lower.contains("/") && !lower.contains(" ") && SnowflakeAccountIdentifier(host: lower) != nil
    }

    // MARK: Reading

    static func parse(_ text: String) throws(ConnectionStringError) -> (profile: SnowflakeProfile, password: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw .emptySnowflake }
        let lower = trimmed.lowercased()
        if lower.hasPrefix(jdbcScheme) { return try parseLink(trimmed.dropFirst(jdbcScheme.count)) }
        if lower.hasPrefix(scheme) { return try parseLink(trimmed.dropFirst(scheme.count)) }
        if lower.hasPrefix("https://") || lower.hasPrefix("http://") { return (try parseAccountURL(trimmed), nil) }
        if !lower.contains("/"), !lower.contains(" "), let identifier = SnowflakeAccountIdentifier(host: lower) {
            return (SnowflakeProfile(account: identifier.identifier), nil)
        }
        throw .notSnowflake
    }

    /// A pasted account URL: the account's own host, or the web interface's address with the organization and account
    /// (or the region and account locator) in its path.
    private static func parseAccountURL(_ text: String) throws(ConnectionStringError) -> SnowflakeProfile {
        guard let components = URLComponents(string: text), let host = components.host?.lowercased() else { throw .notSnowflake }
        if let identifier = SnowflakeAccountIdentifier(host: host) {
            return SnowflakeProfile(account: identifier.identifier)
        }
        guard host == webHost else { throw .notSnowflake }
        let parts = components.path.split(separator: "/").map(String.init)
        guard parts.count >= 2 else { throw .invalidSnowflakeAccount(text) }
        let first = parts[0].lowercased()
        let second = parts[1].lowercased()
        // A region ("us-east-2.aws", "us-west-2") then a locator, or an organization then an account.
        let account = first.contains("-") || first.contains(".") ? (first == "us-west-2" ? second : second + "." + first) : first + "-" + second
        guard let identifier = SnowflakeAccountIdentifier(account) else { throw .invalidSnowflakeAccount(account) }
        return SnowflakeProfile(account: identifier.identifier)
    }

    /// `[user[:password]@]account-or-host[:port][/database[/schema]][?name=value&…]`, percent-decoded: a `snowflake://`
    /// link, or what follows `jdbc:snowflake://`.
    private static func parseLink(_ rest: Substring) throws(ConnectionStringError) -> (profile: SnowflakeProfile, password: String?) {
        var profile = SnowflakeProfile()
        var password: String?
        let queryStart = rest.firstIndex(of: "?")
        let beforeQuery = rest[..<(queryStart ?? rest.endIndex)]
        let pathStart = beforeQuery.firstIndex(of: "/")
        var authority = beforeQuery[..<(pathStart ?? beforeQuery.endIndex)]
        if let at = authority.lastIndex(of: "@") {
            let userInfo = authority[..<at]
            authority = authority[authority.index(after: at)...]
            let colon = userInfo.firstIndex(of: ":")
            profile.user = try decoded(userInfo[..<(colon ?? userInfo.endIndex)], part: "user name")
            if let colon {
                password = try decoded(userInfo[userInfo.index(after: colon)...], part: "password")
            }
        }
        try readAuthority(authority, into: &profile)
        if let pathStart {
            let segments = beforeQuery[beforeQuery.index(after: pathStart)...].split(separator: "/", omittingEmptySubsequences: true)
            if let database = segments.first { profile.database = try decoded(database, part: "database") }
            if segments.count > 1 { profile.schema = try decoded(segments[1], part: "schema") }
        }
        if let queryStart {
            for pair in rest[rest.index(after: queryStart)...].split(separator: "&", omittingEmptySubsequences: true) {
                guard let equals = pair.firstIndex(of: "=") else { throw .incompleteOption(String(pair)) }
                let key = try decoded(pair[..<equals], part: "option name")
                let value = try decoded(pair[pair.index(after: equals)...], part: "value of \(key)")
                if let given = try apply(key: key, value: value, to: &profile) { password = given }
            }
        }
        guard !profile.account.isEmpty || !profile.host.isEmpty else { throw .invalidSnowflakeAccount("") }
        return (profile, password)
    }

    /// The account identifier, an account's host, or another host (a proxy's, a stand-in's) with its port.
    private static func readAuthority(_ authority: Substring, into profile: inout SnowflakeProfile) throws(ConnectionStringError) {
        var hostPart = authority
        if hostPart.hasPrefix("["), let close = hostPart.firstIndex(of: "]") {
            let after = hostPart[hostPart.index(after: close)...]
            if after.hasPrefix(":") { profile.port = try port(after.dropFirst(), host: String(hostPart[...close])) }
            hostPart = hostPart[...close]
        } else if let colon = hostPart.lastIndex(of: ":") {
            profile.port = try port(hostPart[hostPart.index(after: colon)...], host: String(hostPart[..<colon]))
            hostPart = hostPart[..<colon]
        }
        let host = try decoded(hostPart, part: "account").trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { return }
        if let identifier = SnowflakeAccountIdentifier(host: host) {
            profile.account = identifier.identifier
        } else if !SnowflakeProfile.isLoopback(host), !host.hasPrefix("["), isAccountIdentifier(host), let identifier = SnowflakeAccountIdentifier(host) {
            profile.account = identifier.identifier
        } else {
            profile.host = host
        }
    }

    /// Whether a name in a link's host place is an account identifier rather than a host: "myorg-myaccount", "xy12345",
    /// or a locator with its region and cloud ("xy12345.us-east-2.aws", "xy12345.us-east-2").
    static func isAccountIdentifier(_ text: String) -> Bool {
        let segments = text.lowercased().split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count > 1 else { return true }
        guard (2...4).contains(segments.count), let last = segments.last else { return false }
        return ["aws", "azure", "gcp", "privatelink"].contains(last) || (segments.count == 2 && segments[1].contains("-"))
    }

    private static func port(_ text: Substring, host: String) throws(ConnectionStringError) -> Int {
        guard let port = Int(decimalDigits: text), (1...65535).contains(port) else { throw .invalidPort(host + ":" + text) }
        return port
    }

    private static func decoded(_ text: Substring, part: String) throws(ConnectionStringError) -> String {
        guard let decoded = PercentEncoding.decode(text) else { throw .invalidPercentEncoding(part: part) }
        return decoded
    }

    /// An option's name without case, dashes or underscores: "private_key_file" and "privateKeyFile" are "privatekeyfile".
    static func normalized(_ key: String) -> String {
        key.lowercased().filter { $0 != "_" && $0 != "-" && $0 != " " }
    }

    /// Whether an option's name says it holds a secret PuggleDB keeps only in the keychain.
    static func holdsSecret(_ key: String) -> Bool {
        let name = normalized(key)
        let allowed: Set<String> = ["password", "pwd", "privatekeyfile", "privatekeypath", "oauthtokenrequesturl", "tokenfilepath"]
        return !allowed.contains(name) && ["password", "passwd", "pwd", "passcode", "secret", "token", "privatekey"].contains { name.contains($0) }
    }

    /// Applies one option; returns the password when the option gives one. Options PuggleDB has no setting for are left
    /// out; ones that hold a secret are turned down.
    private static func apply(key: String, value: String, to profile: inout SnowflakeProfile) throws(ConnectionStringError) -> String? {
        let name = normalized(key)
        switch name {
        case "password", "pwd":
            return value
        case "user", "username", "login", "loginname":
            profile.user = value
        case "account", "accountname":
            guard let identifier = SnowflakeAccountIdentifier(value) else { throw .invalidSnowflakeAccount(value) }
            profile.account = identifier.identifier
        case "host":
            if let identifier = SnowflakeAccountIdentifier(host: value), profile.account.isEmpty || profile.account == identifier.identifier {
                profile.account = identifier.identifier
            } else {
                profile.host = value
            }
        case "port":
            profile.port = try port(Substring(value), host: profile.host)
        case "protocol":
            switch value.lowercased() {
            case "https": profile.usesTLS = true
            case "http": profile.usesTLS = false
            default: throw .invalidOptionValue(key: key, value: value, expected: "https or http")
            }
        case "ssl":
            switch value.lowercased() {
            case "on", "true", "1", "yes": profile.usesTLS = true
            case "off", "false", "0", "no": profile.usesTLS = false
            default: throw .invalidOptionValue(key: key, value: value, expected: "on or off")
            }
        case "warehouse": profile.warehouse = value
        case "role", "rolename": profile.role = value
        case "db", "database", "databasename": profile.database = value
        case "schema", "schemaname": profile.schema = value
        case "querytag": profile.queryTag = value
        case "logintimeout":
            guard let seconds = Int(value), seconds > 0 else { throw .invalidOptionValue(key: key, value: value, expected: "a number of seconds") }
            profile.loginTimeoutSeconds = seconds
        case "clientsessionkeepalive":
            switch value.lowercased() {
            case "true", "on", "1", "yes": profile.keepsSessionAlive = true
            case "false", "off", "0", "no": profile.keepsSessionAlive = false
            default: throw .invalidOptionValue(key: key, value: value, expected: "true or false")
            }
        case "authenticator":
            profile.authentication = try authentication(value, key: key, current: profile.authentication)
        case "privatekeyfile", "privatekeypath":
            // The key itself goes to the keychain when it's chosen in the editor; the string only says which file it was.
            let file = (value as NSString).lastPathComponent
            profile.authentication = .keyPair(keyFileName: file.isEmpty ? nil : file)
        case "oauthclientid", "oauthauthorizationurl", "oauthtokenrequesturl", "oauthscope", "oauthredirecturi":
            var settings: SnowflakeOAuthSettings
            if case .oauth(let current) = profile.authentication { settings = current } else { settings = SnowflakeOAuthSettings() }
            switch name {
            case "oauthclientid": settings.clientID = value
            case "oauthauthorizationurl": settings.authorizationURL = value
            case "oauthtokenrequesturl": settings.tokenURL = value
            case "oauthscope": settings.scope = value
            default: settings.redirectURI = value
            }
            if !settings.authorizationURL.isEmpty, !settings.authorizationURL.lowercased().contains(SnowflakeAccountIdentifier.defaultDomain) {
                settings.provider = .external
            }
            profile.authentication = .oauth(settings)
        default:
            if holdsSecret(key) { throw .unsupportedSecretOption(key) }
        }
        return nil
    }

    /// The sign-in an `authenticator` names.
    private static func authentication(_ value: String, key: String, current: SnowflakeAuthentication) throws(ConnectionStringError) -> SnowflakeAuthentication {
        switch value.lowercased() {
        case "snowflake": return .password
        case "username_password_mfa": return .passwordWithMFA(.push)
        case "snowflake_jwt":
            if case .keyPair = current { return current }
            return .keyPair(keyFileName: nil)
        case "programmatic_access_token": return .programmaticAccessToken
        case "externalbrowser": return .browserSSO
        case "oauth": return .oauthAccessToken
        case "oauth_authorization_code":
            if case .oauth = current { return current }
            return .oauth(SnowflakeOAuthSettings())
        default:
            throw .invalidOptionValue(key: key, value: value, expected: "snowflake, username_password_mfa, snowflake_jwt, programmatic_access_token, externalbrowser, oauth or oauth_authorization_code")
        }
    }

    // MARK: Writing

    static func format(_ profile: SnowflakeProfile) -> String {
        var text = scheme
        let user = profile.user.trimmingCharacters(in: .whitespaces)
        if !user.isEmpty { text += PercentEncoding.encode(user) + "@" }
        let identifier = profile.accountIdentifier?.identifier ?? profile.account.trimmingCharacters(in: .whitespaces)
        let host = profile.host.trimmingCharacters(in: .whitespaces)
        var options: [(String, String)] = []
        if !identifier.isEmpty {
            text += PercentEncoding.encode(identifier)
            if !host.isEmpty {
                options.append(("host", host))
                if profile.port != (profile.usesTLS ? SnowflakeProfile.defaultPort : 80) { options.append(("port", String(profile.port))) }
            }
        } else {
            text += host.contains(":") && !host.hasPrefix("[") ? "[" + host + "]" : PercentEncoding.encode(host)
            if profile.port != (profile.usesTLS ? SnowflakeProfile.defaultPort : 80) { text += ":" + String(profile.port) }
        }
        if !profile.usesTLS { options.append(("protocol", "http")) }
        let database = profile.database.trimmingCharacters(in: .whitespaces)
        let schema = profile.schema.trimmingCharacters(in: .whitespaces)
        if !database.isEmpty {
            text += "/" + PercentEncoding.encode(database)
            if !schema.isEmpty { text += "/" + PercentEncoding.encode(schema) }
        } else if !schema.isEmpty {
            options.append(("schema", schema))
        }
        let warehouse = profile.warehouse.trimmingCharacters(in: .whitespaces)
        if !warehouse.isEmpty { options.append(("warehouse", warehouse)) }
        let role = profile.role.trimmingCharacters(in: .whitespaces)
        if !role.isEmpty { options.append(("role", role)) }
        switch profile.authentication {
        case .password: break
        case .passwordWithMFA: options.append(("authenticator", "username_password_mfa"))
        case .keyPair: options.append(("authenticator", "snowflake_jwt"))
        case .programmaticAccessToken: options.append(("authenticator", "programmatic_access_token"))
        case .browserSSO: options.append(("authenticator", "externalbrowser"))
        case .oauthAccessToken: options.append(("authenticator", "oauth"))
        case .oauth(let settings):
            options.append(("authenticator", "oauth_authorization_code"))
            if !settings.clientID.isEmpty { options.append(("oauth_client_id", settings.clientID)) }
            if !settings.authorizationURL.isEmpty { options.append(("oauth_authorization_url", settings.authorizationURL)) }
            if !settings.tokenURL.isEmpty { options.append(("oauth_token_request_url", settings.tokenURL)) }
            if !settings.scope.isEmpty { options.append(("oauth_scope", settings.scope)) }
            if !settings.redirectURI.isEmpty { options.append(("oauth_redirect_uri", settings.redirectURI)) }
        }
        if !profile.queryTag.isEmpty { options.append(("query_tag", profile.queryTag)) }
        if profile.loginTimeoutSeconds != SnowflakeProfile.defaultLoginTimeoutSeconds {
            options.append(("login_timeout", String(profile.loginTimeoutSeconds)))
        }
        if !profile.keepsSessionAlive { options.append(("client_session_keep_alive", "false")) }
        if !options.isEmpty {
            text += "?" + options.map { $0.0 + "=" + PercentEncoding.encode($0.1, allowing: PercentEncoding.optionValueAllowed) }.joined(separator: "&")
        }
        return text
    }
}
