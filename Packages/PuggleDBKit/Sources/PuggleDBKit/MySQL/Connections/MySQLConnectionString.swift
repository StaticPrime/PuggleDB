import Foundation

/// MySQL’s connection strings: `mysql://user@host:3306/shop?ssl-mode=VERIFY_IDENTITY` URIs (also with `jdbc:` before
/// them, as Java programs write them), and the common `key=value` form
/// (`Server=db.example.com;Port=3306;Database=shop;Uid=admin`).
public enum MySQLConnectionString {
    /// Reads either form into settings (everything PuggleDB has a field for, the rest kept in `extraParameters`) and
    /// the password, if the string holds one; a `jdbc:mysql://` URI reads as the `mysql://` one after `jdbc:`. The
    /// profile is a MySQL one; the caller makes it Amazon Aurora MySQL, with AWS settings for the host, when that’s the
    /// kind being made. Throws `ConnectionStringError` with a sentence that never quotes the password, for a string that
    /// isn’t one.
    public static func parse(_ text: String) throws -> (profile: MySQLProfile, password: String?) {
        try MySQLConnectionStringParser.parse(text)
    }

    /// The `mysql://` URI for these settings, never with a password unless `password` is given. The port when it isn’t
    /// 3306, the database when set, and settings that differ from MySQL’s defaults are written; `extraParameters` come
    /// last, by name.
    public static func format(_ profile: MySQLProfile, password: String? = nil) -> String {
        MySQLConnectionStringParser.format(profile, password: password)
    }

    /// Whether `text` looks like a MySQL connection string, for pasting: a `mysql://` or `jdbc:mysql://` URI, or
    /// `Server=` settings with MySQL’s keywords.
    public static func looksLikeConnectionString(_ text: String) -> Bool {
        MySQLConnectionStringParser.looksLikeConnectionString(text)
    }
}

/// Reads and writes MySQL connection strings. Both forms become one list of settings by canonical name, applied in
/// order (a later one wins), which then fills a profile.
enum MySQLConnectionStringParser {
    static let scheme = "mysql://"

    /// The text without spaces around it, and without the `jdbc:` Java programs write before `mysql://`.
    static func trimmed(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rest = trimmed.droppingPrefix(caseInsensitive: "jdbc:"), String(rest).droppingPrefix(caseInsensitive: scheme) != nil else { return trimmed }
        return String(rest)
    }

    static func parse(_ text: String) throws(ConnectionStringError) -> (profile: MySQLProfile, password: String?) {
        let trimmed = Self.trimmed(text)
        guard !trimmed.isEmpty else { throw .emptyMySQL }
        let settings: [(key: String, value: String)]
        if let rest = trimmed.droppingPrefix(caseInsensitive: scheme) {
            settings = try uriSettings(rest)
        } else if trimmed.droppingPrefix(caseInsensitive: "mysqlx://") != nil {
            throw .unsupportedMySQLSetting(key: "mysqlx://",
                                           reason: "it’s MySQL’s X Protocol, which PuggleDB doesn’t speak. Use mysql:// and the server’s classic port (3306).")
        } else if trimmed.contains("="), !trimmed.contains("://") {
            settings = try keywordSettings(trimmed)
        } else {
            throw .notMySQL
        }
        return try profile(from: settings)
    }

    static func looksLikeConnectionString(_ text: String) -> Bool {
        let trimmed = Self.trimmed(text)
        if trimmed.droppingPrefix(caseInsensitive: scheme) != nil { return true }
        guard trimmed.contains("="), !trimmed.contains("://"), let settings = try? keywordSettings(trimmed) else { return false }
        let keys = Set(settings.map(\.key))
        return keys.contains("host") && !keys.isDisjoint(with: mySQLOnlyKeys)
    }

    /// Keywords only MySQL’s `key=value` strings use; SQL Server’s, for one, put the port in `Server=host,port`.
    static let mySQLOnlyKeys: Set<String> = ["port", "ssl-mode", "local-infile", "charset", "allow-public-key-retrieval", "default-command-timeout"]

    // MARK: Canonical names

    /// The canonical name of a setting, however either form spells it (any case; spaces, dashes and underscores alike).
    /// Names PuggleDB has no field for come back as written.
    static func canonical(_ key: String) -> String {
        let folded = key.lowercased().filter { $0 != " " && $0 != "-" && $0 != "_" }
        switch folded {
        case "server", "host", "hostname", "datasource", "address", "addr", "networkaddress": return "host"
        case "port": return "port"
        case "database", "db", "initialcatalog", "dbname": return "database"
        case "user", "userid", "uid", "username", "login": return "user"
        case "password", "pwd", "pass": return "password"
        case "sslmode": return "ssl-mode"
        case "ssl", "usessl": return "ssl"
        case "sslca", "sslcafile", "sslcapath": return "ssl-ca"
        case "sslcert", "sslkey", "sslcertfile", "sslkeyfile", "certificatefile", "certificatepassword": return "ssl-cert"
        case "connecttimeout", "connectiontimeout": return "connect-timeout"
        case "defaultcommandtimeout", "commandtimeout": return "default-command-timeout"
        case "localinfile", "allowloadlocalinfile", "allowlocalinfile": return "local-infile"
        case "applicationname", "programname": return "application-name"
        case "socket", "unixsocket", "pipe", "pipename", "sharedmemorybasename", "sharedmemoryname": return "socket"
        case "charset", "characterset": return "charset"
        case "allowpublickeyretrieval", "getserverpublickey": return "allow-public-key-retrieval"
        default: return key
        }
    }

    // MARK: URIs

    /// `[user[:password]@]host[:port][/database][?name=value[&…]]`, percent-decoded. The host ends at the first `/` or
    /// `?`, and the user info is everything before its last `@`, so an unencoded `@` or `:` in a password reads only one
    /// way; an `@` after the host could be part of a password cut short by an unencoded `/` or `?`, so it’s refused.
    private static func uriSettings(_ rest: Substring) throws(ConnectionStringError) -> [(key: String, value: String)] {
        let authorityEnd = rest.firstIndex { $0 == "/" || $0 == "?" } ?? rest.endIndex
        let authority = rest[..<authorityEnd]
        let tail = rest[authorityEnd...]
        guard !tail.contains("@") else { throw .unescapedUserInfo }
        var settings: [(key: String, value: String)] = []
        let hostPart: Substring
        if let at = authority.lastIndex(of: "@") {
            let userInfo = authority[..<at]
            hostPart = authority[authority.index(after: at)...]
            guard !userInfo.contains(where: \.isWhitespace) else { throw .unescapedUserInfo }
            let colon = userInfo.firstIndex(of: ":")
            let rawUser = userInfo[..<(colon ?? userInfo.endIndex)]
            let user = PercentEncoding.decode(rawUser) ?? String(rawUser)
            if !user.isEmpty { settings.append(("user", user)) }
            if let colon {
                let rawPassword = userInfo[userInfo.index(after: colon)...]
                settings.append(("password", PercentEncoding.decode(rawPassword) ?? String(rawPassword)))
            }
        } else {
            hostPart = authority
        }
        guard !hostPart.isEmpty else { throw .missingHost }
        guard !hostPart.contains(",") else {
            throw .unsupportedMySQLSetting(key: "host", reason: "PuggleDB connects to one server. For Amazon Aurora, use the cluster’s endpoint.")
        }
        let (host, port) = try uriHost(hostPart)
        settings.append(("host", host))
        if let port { settings.append(("port", String(port))) }
        var query: Substring?
        if tail.first == "/" {
            let afterSlash = tail.dropFirst()
            let queryStart = afterSlash.firstIndex(of: "?")
            let path = afterSlash[..<(queryStart ?? afterSlash.endIndex)]
            guard let database = PercentEncoding.decode(path) else { throw .invalidPercentEncoding(part: "database name") }
            if !database.isEmpty { settings.append(("database", database)) }
            query = queryStart.map { afterSlash[afterSlash.index(after: $0)...] }
        } else if !tail.isEmpty {
            query = tail.dropFirst()
        }
        for pair in query?.split(separator: "&") ?? [] {
            guard let equals = pair.firstIndex(of: "=") else { throw .incompleteOption(PercentEncoding.decode(pair) ?? String(pair)) }
            guard let key = PercentEncoding.decode(pair[..<equals]), !key.isEmpty else { throw .invalidPercentEncoding(part: "option name") }
            guard let value = PercentEncoding.decode(pair[pair.index(after: equals)...]) else {
                throw .invalidPercentEncoding(part: "value of \(key)")
            }
            settings.append((key, value))
        }
        return settings
    }

    /// `host[:port]` or `[ipv6][:port]`, decoded. Errors quote only the host, never what follows its colon, which can
    /// be a password when the `@host` is missing.
    private static func uriHost(_ piece: Substring) throws(ConnectionStringError) -> (host: String, port: Int?) {
        let rawHost: Substring
        let rawPort: Substring?
        let quotedHost: String
        if piece.first == "[" {
            guard let close = piece.firstIndex(of: "]") else { throw .invalidHost(String(piece)) }
            rawHost = piece[piece.index(after: piece.startIndex)..<close]
            let afterClose = piece[piece.index(after: close)...]
            quotedHost = String(piece[...close])
            guard afterClose.isEmpty || afterClose.first == ":" else { throw .invalidHost(quotedHost) }
            rawPort = afterClose.isEmpty ? nil : afterClose.dropFirst()
            guard !rawHost.isEmpty, rawHost.contains(":") else { throw .invalidHost(quotedHost) }
        } else {
            let colon = piece.firstIndex(of: ":")
            rawHost = piece[..<(colon ?? piece.endIndex)]
            rawPort = colon.map { piece[piece.index(after: $0)...] }
            quotedHost = String(rawHost)
            guard rawPort?.contains(":") != true else { throw .invalidPort(quotedHost) }
        }
        guard let host = PercentEncoding.decode(rawHost), !host.isEmpty else { throw .invalidPercentEncoding(part: "host") }
        guard let rawPort else { return (host, nil) }
        guard let port = Int(decimalDigits: rawPort), (1...65_535).contains(port) else { throw .invalidPort(quotedHost) }
        return (host, port)
    }

    // MARK: key=value

    /// `key=value` settings separated by semicolons; a value may be quoted with `"` or `'`, doubling the quote inside.
    /// Keys are made canonical.
    static func keywordSettings(_ text: String) throws(ConnectionStringError) -> [(key: String, value: String)] {
        var settings: [(key: String, value: String)] = []
        var characters = Array(text)[...]
        while true {
            while let first = characters.first, first.isWhitespace || first == ";" { characters.removeFirst() }
            guard !characters.isEmpty else { break }
            guard let equals = characters.firstIndex(of: "=") else {
                throw .incompleteOption(String(characters.prefix { $0 != ";" }).trimmingCharacters(in: .whitespaces))
            }
            let rawKey = String(characters[..<equals]).trimmingCharacters(in: .whitespaces)
            guard !rawKey.isEmpty, !rawKey.contains(";") else { throw .incompleteOption(rawKey) }
            characters = characters[characters.index(after: equals)...]
            while let first = characters.first, first == " " || first == "\t" { characters.removeFirst() }
            var value = ""
            if let quote = characters.first, quote == "\"" || quote == "'" {
                characters.removeFirst()
                var closed = false
                while let character = characters.first {
                    characters.removeFirst()
                    if character == quote {
                        if characters.first == quote {
                            value.append(quote)
                            characters.removeFirst()
                            continue
                        }
                        closed = true
                        break
                    }
                    value.append(character)
                }
                guard closed else { throw .invalidMySQLValue(key: rawKey, value: "…", expected: "a value that ends with its closing quote") }
                while let first = characters.first, first != ";" {
                    guard first.isWhitespace else { throw .invalidMySQLValue(key: rawKey, value: "…", expected: "a quoted value followed by ;") }
                    characters.removeFirst()
                }
            } else {
                let end = characters.firstIndex(of: ";") ?? characters.endIndex
                value = String(characters[..<end]).trimmingCharacters(in: .whitespaces)
                characters = characters[end...]
            }
            settings.append((canonical(rawKey), value))
        }
        return settings
    }

    // MARK: Filling the profile

    /// A profile from settings in order (a later one wins).
    private static func profile(from settings: [(key: String, value: String)]) throws(ConnectionStringError) -> (profile: MySQLProfile, password: String?) {
        var profile = MySQLProfile(host: "", authentication: .password(user: ""))
        var password: String?
        var extra: [String: String] = [:]
        for (rawKey, value) in settings {
            let key = canonical(rawKey)
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            switch key {
            case "host":
                guard !trimmed.contains(",") else {
                    throw .unsupportedMySQLSetting(key: rawKey, reason: "PuggleDB connects to one server. For Amazon Aurora, use the cluster’s endpoint.")
                }
                guard !trimmed.hasPrefix("/") else {
                    throw .unsupportedMySQLSetting(key: rawKey, reason: "PuggleDB connects over TCP. Enter the server’s host name and port.")
                }
                if trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") {
                    profile.host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
                    let rest = trimmed[trimmed.index(after: close)...]
                    if rest.hasPrefix(":") { profile.port = try port(rest.dropFirst(), host: profile.host) }
                } else if trimmed.filter({ $0 == ":" }).count == 1, let colon = trimmed.firstIndex(of: ":") {
                    profile.host = String(trimmed[..<colon])
                    profile.port = try port(trimmed[trimmed.index(after: colon)...], host: profile.host)
                } else {
                    profile.host = trimmed
                }
            case "port":
                profile.port = try port(Substring(trimmed), host: profile.host, key: rawKey)
            case "database":
                profile.database = value
            case "user":
                profile.authentication = .password(user: value)
            case "password":
                password = value
            case "ssl-mode":
                guard let mode = tlsMode(trimmed) else {
                    throw .invalidMySQLValue(key: rawKey, value: value, expected: "DISABLED, PREFERRED, REQUIRED, VERIFY_CA or VERIFY_IDENTITY")
                }
                profile.tlsMode = mode
            case "ssl":
                guard let on = flag(trimmed) else { throw .invalidMySQLValue(key: rawKey, value: value, expected: "true or false") }
                profile.tlsMode = on ? .required : .disabled
            case "ssl-ca":
                throw .unsupportedMySQLSetting(key: rawKey, reason: "choose the CA certificate in the connection’s TLS settings instead, which keep a copy of it.")
            case "ssl-cert":
                throw .unsupportedMySQLSetting(key: rawKey,
                                               reason: "choose the client certificate in the connection’s TLS settings instead, which keep it in the keychain.")
            case "socket":
                throw .unsupportedMySQLSetting(key: rawKey, reason: "PuggleDB connects over TCP. Enter the server’s host name and port.")
            case "connect-timeout":
                guard let seconds = Int(decimalDigits: Substring(trimmed)) else {
                    throw .invalidMySQLValue(key: rawKey, value: value, expected: "a number of seconds")
                }
                profile.connectTimeoutSeconds = seconds
            case "default-command-timeout":
                guard let seconds = Int(decimalDigits: Substring(trimmed)) else {
                    throw .invalidMySQLValue(key: rawKey, value: value, expected: "a number of seconds")
                }
                profile.commandTimeoutSeconds = seconds
            case "local-infile":
                guard let on = flag(trimmed) else { throw .invalidMySQLValue(key: rawKey, value: value, expected: "true or false") }
                profile.allowsLocalFiles = on
            case "application-name":
                profile.applicationName = value
            default:
                extra[rawKey] = value
            }
        }
        guard !profile.host.isEmpty else { throw .missingHost }
        profile.extraParameters = extra
        return (profile, password)
    }

    /// A port number from 1 to 65535; nil for 3306, which a profile leaves out.
    private static func port(_ text: Substring, host: String, key: String? = nil) throws(ConnectionStringError) -> Int? {
        guard let number = Int(decimalDigits: text), (1...65_535).contains(number) else {
            if let key { throw .invalidMySQLValue(key: key, value: String(text), expected: "a port number from 1 to 65535") }
            throw .invalidPort(host)
        }
        return number == MySQLProfile.defaultPort ? nil : number
    }

    /// An `ssl-mode` value in any case, with dashes, underscores or spaces.
    static func tlsMode(_ value: String) -> MySQLTLSMode? {
        switch value.uppercased().replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: " ", with: "_") {
        case "DISABLED", "DISABLE", "NONE": .disabled
        case "PREFERRED", "PREFER": .preferred
        case "REQUIRED", "REQUIRE": .required
        case "VERIFY_CA", "VERIFYCA": .verifyCA
        case "VERIFY_IDENTITY", "VERIFYIDENTITY", "VERIFY_FULL", "VERIFYFULL": .verifyIdentity
        default: nil
        }
    }

    private static func flag(_ value: String) -> Bool? {
        switch value.lowercased() {
        case "true", "1", "yes", "on": true
        case "false", "0", "no", "off": false
        default: nil
        }
    }

    // MARK: Writing

    static func format(_ profile: MySQLProfile, password: String?) -> String {
        var text = scheme
        let user = profile.authentication.userName ?? ""
        if !user.isEmpty || password != nil {
            text += PercentEncoding.encode(user)
            if let password { text += ":" + PercentEncoding.encode(password) }
            text += "@"
        }
        text += profile.host.contains(":") ? "[" + profile.host + "]" : PercentEncoding.encode(profile.host)
        if profile.effectivePort != MySQLProfile.defaultPort { text += ":" + String(profile.effectivePort) }
        if !profile.database.isEmpty { text += "/" + PercentEncoding.encode(profile.database) }
        var options: [(String, String)] = []
        if profile.tlsMode != .preferred { options.append(("ssl-mode", profile.tlsMode.sslModeName)) }
        if let seconds = profile.connectTimeoutSeconds { options.append(("connect-timeout", String(seconds))) }
        if let seconds = profile.commandTimeoutSeconds { options.append(("default-command-timeout", String(seconds))) }
        if !profile.allowsLocalFiles { options.append(("local-infile", "false")) }
        let name = profile.applicationName.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty, name != "PuggleDB" { options.append(("application-name", name)) }
        for key in profile.extraParameters.keys.sorted() {
            options.append((key, profile.extraParameters[key] ?? ""))
        }
        if !options.isEmpty {
            text += "?" + options.map { PercentEncoding.encode($0.0) + "=" + PercentEncoding.encode($0.1) }.joined(separator: "&")
        }
        return text
    }
}
