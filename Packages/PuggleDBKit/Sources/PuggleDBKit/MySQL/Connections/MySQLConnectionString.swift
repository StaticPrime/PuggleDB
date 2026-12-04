import Foundation
import Network

/// MySQL’s connection strings: `mysql://user@host:3306/shop?ssl-mode=VERIFY_IDENTITY` URIs (also with `jdbc:` before
/// them, as Java programs write them), and the common `key=value` form
/// (`Server=db.example.com;Port=3306;Database=shop;Uid=admin`).
public enum MySQLConnectionString {
    /// Reads either form into settings (everything PuggleDB has a field for, the rest kept in `extraParameters`) and
    /// the password, if the string holds one; a `jdbc:mysql://` URI reads as the `mysql://` one after `jdbc:`, its
    /// connect timeout in milliseconds. Of several TLS settings the strongest wins, wherever it stands. The profile is a
    /// MySQL one (`parse(_:kind:)` for `.mySQL`). Throws `ConnectionStringError`, with a sentence that never quotes the
    /// password, for a string that isn’t one, and for one with a setting PuggleDB can’t use or keep: a certificate’s file,
    /// a TLS setting it doesn’t know, one that may hold a secret.
    public static func parse(_ text: String) throws -> (profile: MySQLProfile, password: String?) {
        try MySQLConnectionStringParser.parse(text, kind: .mySQL)
    }

    /// Reads either form into a new connection of a kind, as `parse(_:)` does: the kind’s defaults for the string’s host
    /// (`MySQLProfile(kind:host:)`), with everything the string says over them. An Amazon Aurora MySQL connection gets
    /// Verify Identity unless the string has its own `ssl-mode`, Amazon RDS’s certificate authorities (no string names
    /// authorities), and AWS settings in the host’s region (`us-east-1` for a host that names none); a MySQL one gets
    /// Preferred, the Mac’s authorities and no AWS settings.
    public static func parse(_ text: String, kind: DatabaseKind) throws -> (profile: MySQLProfile, password: String?) {
        try MySQLConnectionStringParser.parse(text, kind: kind)
    }

    /// Reads either form onto settings there already, for a form filled in from a string (the editor’s Paste or Copy…):
    /// the string’s host, port and database replace `base`’s (a port or database it doesn’t give is 3306 or none), its
    /// account replaces the sign-in when it names one, and every other setting it names replaces `base`’s; `ssl=true`, and
    /// the settings that ask for TLS or a check, only raise its TLS mode. What it doesn’t name stays as `base` has it: the
    /// TLS mode, the timeouts, local files, the application name, the session’s time zone and SQL mode, the statements run
    /// on connecting, and everything no string names (the kind, the certificate authorities, AWS settings, SSH, the proxy,
    /// the environment). Its other settings replace `base`’s. Throws as `parse(_:)` does.
    public static func parse(_ text: String, onto base: MySQLProfile) throws -> (profile: MySQLProfile, password: String?) {
        try MySQLConnectionStringParser.parse(text, onto: base)
    }

    /// The `mysql://` URI for these settings, never with a password unless `password` is given. The port when it isn’t
    /// 3306, the database when set, and settings that differ from MySQL’s defaults are written (the session’s
    /// `time-zone` and `sql-mode` and the statements run on connecting, `init-command`, when there are some);
    /// `extraParameters` come last, by name, without any that may hold a secret or that PuggleDB has a field for, which
    /// would read as that field’s.
    public static func format(_ profile: MySQLProfile, password: String? = nil) -> String {
        MySQLConnectionStringParser.format(profile, password: password)
    }

    /// Whether `text` is a MariaDB link: a `mariadb://` or `jdbc:mariadb://` URI, which only MariaDB connections read (they
    /// read `mysql://` ones too).
    public static func isMariaDBConnectionString(_ text: String) -> Bool {
        MySQLConnectionStringParser.trimmed(text).droppingPrefix(caseInsensitive: MySQLConnectionStringParser.mariaDBScheme) != nil
    }

    /// Whether `text` looks like a MySQL connection string, for pasting: a `mysql://` or `jdbc:mysql://` URI, or
    /// `Server=` settings with MySQL’s keywords.
    public static func looksLikeConnectionString(_ text: String) -> Bool {
        MySQLConnectionStringParser.looksLikeConnectionString(text)
    }

    /// The name of the setting a string’s option sets, when PuggleDB has a field for it or reads it in its own way
    /// (`host`, `ssl-mode`, `connect-timeout`, `ssl-ca`, `tls` for a TLS setting it doesn’t know), however a string
    /// spells it: any case, with spaces, dashes or underscores. Nil for any other name, which goes with the other
    /// settings.
    public static func settingName(_ name: String) -> String? {
        MySQLConnectionStringParser.settingName(name)
    }

    /// Whether a setting’s name says it may hold a secret (`password1`, `clientCertificateKeyStorePassword`): PuggleDB
    /// keeps secrets only in the keychain, so strings with one are turned down, and none is kept or copied.
    public static func mayHoldSecret(_ name: String) -> Bool {
        MySQLConnectionStringParser.mayHoldSecret(name)
    }

    /// Whether text can be a server’s host: a name of letters, digits, hyphens, underscores and dots, or an IP address
    /// (IPv6 without brackets, with its zone or not).
    public static func isHost(_ text: String) -> Bool {
        MySQLConnectionStringParser.isHost(text)
    }
}

/// Reads and writes MySQL connection strings. Both forms become one list of settings by canonical name, applied in
/// order (a later one wins, but for TLS, where the strongest does), which then fills a profile.
enum MySQLConnectionStringParser {
    static let scheme = "mysql://"
    /// MariaDB’s links, which MariaDB connections read and write.
    static let mariaDBScheme = "mariadb://"

    /// The text without spaces around it, and without the `jdbc:` Java programs write before `mysql://` and `mariadb://`.
    static func trimmed(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rest = trimmed.droppingPrefix(caseInsensitive: "jdbc:"),
              String(rest).droppingPrefix(caseInsensitive: scheme) != nil || String(rest).droppingPrefix(caseInsensitive: mariaDBScheme) != nil else {
            return trimmed
        }
        return String(rest)
    }

    /// Whether the text is a Java program’s (`jdbc:mysql://`), which counts its timeouts in milliseconds.
    static func isJava(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).droppingPrefix(caseInsensitive: "jdbc:") != nil
    }

    static func parse(_ text: String, kind: DatabaseKind) throws(ConnectionStringError) -> (profile: MySQLProfile, password: String?) {
        var read = try parse(text, onto: MySQLProfile(kind: kind, host: "", authentication: .password(user: "")))
        // An Amazon Aurora MySQL connection’s AWS settings are for its host’s region.
        if read.profile.aws != nil { read.profile.aws?.region = RDSAuthToken.region(fromHost: read.profile.host) ?? MySQLAWSSettings.defaultRegion }
        return read
    }

    static func parse(_ text: String, onto base: MySQLProfile) throws(ConnectionStringError) -> (profile: MySQLProfile, password: String?) {
        let trimmed = Self.trimmed(text)
        let isMariaDB = base.kind == .mariaDB
        guard !trimmed.isEmpty else { throw isMariaDB ? .emptyMariaDB : .emptyMySQL }
        let settings: [(key: String, value: String)]
        if let rest = trimmed.droppingPrefix(caseInsensitive: scheme) ?? (isMariaDB ? trimmed.droppingPrefix(caseInsensitive: mariaDBScheme) : nil) {
            settings = try uriSettings(rest)
        } else if trimmed.droppingPrefix(caseInsensitive: "mysqlx://") != nil {
            throw .unsupportedMySQLSetting(key: "mysqlx://",
                                           reason: isMariaDB ? "it’s MySQL’s X Protocol, which MariaDB doesn’t speak. Use mariadb:// and the server’s port (3306)."
                                               : "it’s MySQL’s X Protocol, which PuggleDB doesn’t speak. Use mysql:// and the server’s classic port (3306).")
        } else if trimmed.contains("="), !trimmed.contains("://") {
            settings = try keywordSettings(trimmed)
        } else {
            throw isMariaDB ? .notMariaDB : .notMySQL
        }
        return try profile(from: settings, onto: base, isJava: isJava(text))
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

    /// The canonical name of a setting, however either form spells it (any case; spaces, dashes and underscores alike):
    /// `tls` for a TLS setting PuggleDB doesn’t know. Other names PuggleDB doesn’t know come back as written.
    static func canonical(_ key: String) -> String {
        known(key) ?? (isTLSSetting(key) ? unknownTLS : key)
    }

    /// The canonical name of a setting PuggleDB knows; nil for any other.
    private static func known(_ key: String) -> String? {
        switch folded(key) {
        case "server", "host", "hostname", "datasource", "address", "addr", "networkaddress": "host"
        case "port": "port"
        case "database", "db", "initialcatalog", "dbname": "database"
        case "user", "userid", "uid", "username", "login": "user"
        case "password", "pwd", "pass", "passwd": "password"
        case "sslmode": "ssl-mode"
        case "ssl", "usessl": "ssl"
        case "requiressl": "require-ssl"
        case "verifyservercertificate", "sslverifycert": "ssl-verify-ca"
        case "sslverifyservercert", "sslverifyidentity": "ssl-verify-identity"
        case "sslca", "sslcafile", "sslcapath", "cacertificatefile", "trustcertificatekeystoreurl": "ssl-ca"
        case "sslcert", "sslkey", "sslcertfile", "sslkeyfile", "certificatefile", "certificatepassword", "clientcertificatekeystoreurl": "ssl-cert"
        case "connecttimeout", "connectiontimeout": "connect-timeout"
        case "defaultcommandtimeout", "commandtimeout": "default-command-timeout"
        case "localinfile", "allowloadlocalinfile", "allowlocalinfile": "local-infile"
        case "applicationname", "programname": "application-name"
        case "timezone", "sessiontimezone": "time-zone"
        case "sqlmode": "sql-mode"
        case "initcommand": "init-command"
        case "socket", "unixsocket", "pipe", "pipename", "sharedmemorybasename", "sharedmemoryname": "socket"
        case "charset", "characterset": "charset"
        case "allowpublickeyretrieval", "getserverpublickey": "allow-public-key-retrieval"
        default: nil
        }
    }

    /// What a TLS setting PuggleDB doesn’t know is called.
    private static let unknownTLS = "tls"

    /// A setting’s name in lower case, without spaces, dashes and underscores.
    private static func folded(_ key: String) -> String {
        key.lowercased().filter { $0 != " " && $0 != "-" && $0 != "_" }
    }

    /// `MySQLConnectionString.settingName(_:)`: the known names that fill a field, or that are turned down for one.
    static func settingName(_ name: String) -> String? {
        guard let key = known(name) else { return isTLSSetting(name) ? unknownTLS : nil }
        // MySQL’s keyword PuggleDB has no field for stays with the other settings.
        return key == "charset" ? nil : key
    }

    /// Whether a name PuggleDB doesn’t know is a TLS setting’s, so that a check it may demand isn’t dropped without a word:
    /// a word of it starts with ssl or tls, or it’s about certificates or their stores. TLS versions and ciphers aren’t
    /// counted (PuggleDB uses TLS 1.2 or 1.3 whatever they say), nor SQL Server’s own keywords, which tell its strings apart.
    private static func isTLSSetting(_ key: String) -> Bool {
        let name = folded(key)
        guard !["tlsversion", "tlsversions", "enabledtlsprotocols", "tlsciphersuites", "enabledsslciphersuites", "sslcipher", "trustservercertificate",
                "hostnameincertificate", "servercertificate"].contains(name) else { return false }
        // “enabledTLSProtocols” in words: a capital after a small letter starts one, as a space, dash or underscore does.
        var words: [String] = [""]
        var previous: Character = " "
        for character in key {
            if !character.isLetter && !character.isNumber || (character.isUppercase && previous.isLowercase) { words.append("") }
            if character.isLetter || character.isNumber { words[words.count - 1].append(character) }
            previous = character
        }
        if words.contains(where: { word in ["ssl", "tls", "certificate"].contains { word.lowercased().hasPrefix($0) } }) { return true }
        return ["ssl", "tls", "usessl", "usetls", "requiressl", "requiretls", "enablessl", "enabletls", "disablessl", "disabletls"].contains { name.hasPrefix($0) }
            || ["certificate", "keystore", "truststore"].contains { name.contains($0) }
    }

    /// `MySQLConnectionString.mayHoldSecret(_:)`.
    static func mayHoldSecret(_ name: String) -> Bool {
        let name = folded(name)
        return ["password", "passwd", "passphrase", "pwd", "secret", "token"].contains { name.contains($0) } || name == "pass"
    }

    /// `MySQLConnectionString.isHost(_:)`.
    static func isHost(_ text: String) -> Bool {
        if text.contains(":") {
            let parts = text.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
            guard IPv6Address(String(parts[0])) != nil else { return false }
            return parts.count == 1 || (!parts[1].isEmpty && parts[1].allSatisfy { $0.isLetter || $0.isNumber || "-_.~".contains($0) })
        }
        var labels = text.split(separator: ".", omittingEmptySubsequences: false)
        // A full name may end with its last dot.
        if labels.count > 1, labels.last?.isEmpty == true { labels.removeLast() }
        return labels.allSatisfy { label in !label.isEmpty && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" } }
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
        guard !hostPart.contains(",") else { throw .unsupportedMySQLSetting(key: "host", reason: severalHostsReason(hostPart)) }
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
            guard let equals = pair.firstIndex(of: "=") else {
                // What follows a password may be the rest of it, after an unencoded &.
                if let last = settings.last, canonical(last.key) == "password" { throw .unescapedUserInfo }
                throw .incompleteOption(PercentEncoding.decode(pair) ?? String(pair))
            }
            guard let key = PercentEncoding.decode(pair[..<equals]) else { throw .invalidPercentEncoding(part: "option name") }
            guard !key.isEmpty else { throw .unsupportedMySQLSetting(key: "An option without a name", reason: "write each option as name=value.") }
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
            guard PercentEncoding.decode(rawHost).map(isHost) != false else { throw .invalidHost(String(rawHost.prefix { $0 != ":" })) }
        } else {
            let colon = piece.firstIndex(of: ":")
            rawHost = piece[..<(colon ?? piece.endIndex)]
            rawPort = colon.map { piece[piece.index(after: $0)...] }
            quotedHost = String(rawHost)
            guard rawPort?.contains(":") != true else {
                guard IPv6Address(String(piece)) == nil else {
                    throw .unsupportedMySQLSetting(key: "host", reason: "an IPv6 address goes in brackets, like mysql://[::1]:3306.")
                }
                throw .invalidPort(quotedHost)
            }
        }
        guard let host = PercentEncoding.decode(rawHost), !host.isEmpty else { throw .invalidPercentEncoding(part: "host") }
        guard let rawPort else { return (host, nil) }
        guard let port = Int(decimalDigits: rawPort), (1...65_535).contains(port) else { throw .invalidPort(quotedHost) }
        return (host, port)
    }

    // MARK: key=value

    /// `key=value` settings separated by semicolons; a value may be quoted with `"` or `'`, doubling the quote inside.
    /// The keys PuggleDB knows are made canonical.
    static func keywordSettings(_ text: String) throws(ConnectionStringError) -> [(key: String, value: String)] {
        var settings: [(key: String, value: String)] = []
        var characters = Array(text)[...]
        while true {
            while let first = characters.first, first.isWhitespace || first == ";" { characters.removeFirst() }
            guard !characters.isEmpty else { break }
            let equals = characters.firstIndex(of: "=")
            let rawKey = String(characters[..<(equals ?? characters.endIndex)]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let equals, !rawKey.contains(";") else {
                // What follows a password may be the rest of it, after a ; that needed quotes: it’s never quoted back.
                if settings.last?.key == "password" {
                    throw .invalidMySQLValue(key: "the password", value: "…", expected: "quotes around it when it holds a ;")
                }
                throw .incompleteOption(String(rawKey.prefix { $0 != ";" }).trimmingCharacters(in: .whitespaces))
            }
            guard !rawKey.isEmpty else { throw .unsupportedMySQLSetting(key: "An option without a name", reason: "write each option as name=value.") }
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
                value = String(characters[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
                characters = characters[end...]
            }
            settings.append((known(rawKey) ?? rawKey, value))
        }
        return settings
    }

    // MARK: Filling the profile

    /// A profile from settings in order (a later one wins), on `base`: the host, port and database are the settings’
    /// own (none given is 3306 or no database), as are the other settings PuggleDB has no field for; everything else
    /// the settings don’t name stays as `base` has it. Of the TLS settings the strongest wins: `ssl-mode` and `ssl=false`
    /// name a mode, and the others (`ssl=true`, `requireSSL`, those that verify) only raise it, or `base`’s.
    private static func profile(from settings: [(key: String, value: String)], onto base: MySQLProfile, isJava: Bool) throws(ConnectionStringError)
        -> (profile: MySQLProfile, password: String?) {
        var profile = base
        profile.host = ""
        profile.port = nil
        profile.database = ""
        var password: String?
        var extra: [String: String] = [:]
        // The strongest TLS mode the settings name, and the weakest that the others leave.
        var namedMode: MySQLTLSMode?
        var leastMode: MySQLTLSMode?
        for (rawKey, value) in settings {
            let key = canonical(rawKey)
            try refuseControlCharacters(in: value, of: key, named: rawKey)
            guard known(rawKey) != nil || !mayHoldSecret(rawKey) else { throw .unsupportedSecretOption(rawKey) }
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            switch key {
            case "host":
                guard !trimmed.contains(",") else { throw .unsupportedMySQLSetting(key: rawKey, reason: severalHostsReason(Substring(trimmed))) }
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
                // MariaDB’s links also say `trust` for TLS without checks.
                guard let mode = tlsMode(trimmed) ?? (base.kind == .mariaDB && trimmed.lowercased() == "trust" ? .required : nil) else {
                    throw .invalidMySQLValue(key: rawKey, value: value, expected: "DISABLED, PREFERRED, REQUIRED, VERIFY_CA or VERIFY_IDENTITY")
                }
                namedMode = max(namedMode ?? mode, mode)
            case "ssl":
                guard let on = flag(trimmed) else { throw .invalidMySQLValue(key: rawKey, value: value, expected: "true or false") }
                if on {
                    leastMode = max(leastMode ?? .required, .required)
                } else {
                    namedMode = namedMode ?? .disabled
                }
            case "require-ssl", "ssl-verify-ca", "ssl-verify-identity":
                guard let on = flag(trimmed) else { throw .invalidMySQLValue(key: rawKey, value: value, expected: "true or false") }
                let mode: MySQLTLSMode = key == "require-ssl" ? .required : key == "ssl-verify-ca" ? .verifyCA : .verifyIdentity
                if on { leastMode = max(leastMode ?? mode, mode) }
            case unknownTLS:
                throw .unsupportedMySQLSetting(key: rawKey,
                                               reason: "choose how the connection uses TLS, and which certificates it trusts, in its TLS settings instead.")
            case "ssl-ca":
                throw .unsupportedMySQLSetting(key: rawKey, reason: "choose the CA certificate in the connection’s TLS settings instead, which keep a copy of it.")
            case "ssl-cert":
                throw .unsupportedMySQLSetting(key: rawKey,
                                               reason: "choose the client certificate in the connection’s TLS settings instead, which keep it in the keychain.")
            case "socket":
                throw .unsupportedMySQLSetting(key: rawKey, reason: "PuggleDB connects over TCP. Enter the server’s host name and port.")
            case "connect-timeout":
                guard let number = Int(decimalDigits: Substring(trimmed)) else {
                    throw .invalidMySQLValue(key: rawKey, value: value, expected: isJava ? "a number of milliseconds" : "a number of seconds")
                }
                profile.connectTimeoutSeconds = isJava ? number / 1_000 + (number % 1_000 == 0 ? 0 : 1) : number
            case "default-command-timeout":
                guard let seconds = Int(decimalDigits: Substring(trimmed)) else {
                    throw .invalidMySQLValue(key: rawKey, value: value, expected: "a number of seconds")
                }
                profile.commandTimeoutSeconds = seconds
            case "local-infile":
                guard let on = flag(trimmed) else { throw .invalidMySQLValue(key: rawKey, value: value, expected: "true or false") }
                profile.allowsLocalFiles = on
            case "allow-public-key-retrieval":
                guard let on = flag(trimmed) else { throw .invalidMySQLValue(key: rawKey, value: value, expected: "true or false") }
                profile.allowsPublicKeyRetrieval = on
            case "application-name":
                profile.applicationName = value
            case "time-zone":
                profile.sessionTimeZone = trimmed.isEmpty ? nil : trimmed
            case "sql-mode":
                profile.sqlMode = trimmed.isEmpty ? nil : trimmed
            case "init-command":
                profile.initStatements = value.trimmingCharacters(in: .whitespacesAndNewlines)
            default:
                extra[rawKey] = value
            }
        }
        guard !profile.host.isEmpty else { throw .missingHost }
        guard isHost(profile.host) else { throw notAHost(profile.host) }
        if let namedMode {
            profile.tlsMode = max(namedMode, leastMode ?? namedMode)
        } else if let leastMode {
            profile.tlsMode = max(base.tlsMode, leastMode)
        }
        profile.extraParameters = extra
        return (profile, password)
    }

    /// Why a host is turned down, quoting nothing that could be a password (a Java address list holds one).
    private static func notAHost(_ host: String) -> ConnectionStringError {
        guard !host.contains(where: { "()=;".contains($0) }) else {
            return .unsupportedMySQLSetting(key: "host", reason: "PuggleDB connects to one server, by its host and port, like mysql://db.example.com:3306/shop.")
        }
        return .invalidHost(String(host.prefix { $0 != ":" }))
    }

    /// Turns down a setting whose name or value holds a control character, which would end it early in the sign-in or hide
    /// it on screen: only statements have lines and tabs, and a password, which is never shown, anything but a NUL.
    private static func refuseControlCharacters(in value: String, of key: String, named name: String) throws(ConnectionStringError) {
        func first(in text: String, but allowed: (Unicode.Scalar) -> Bool = { _ in false }) -> String? {
            text.unicodeScalars.first { $0.properties.generalCategory == .control && !allowed($0) }.map { "U+" + String(format: "%04X", $0.value) }
        }
        if let code = first(in: name) { throw .unsupportedMySQLSetting(key: "A setting’s name", reason: "it holds a control character (\(code)).") }
        let found = first(in: value) { scalar in
            switch key {
            case "init-command": scalar == "\n" || scalar == "\r" || scalar == "\t"
            case "password": scalar.value != 0
            default: false
            }
        }
        if let found { throw .unsupportedMySQLSetting(key: name, reason: "it holds a control character (\(found)).") }
    }

    /// Why a string with several hosts (`a,b`) is turned down: PuggleDB connects to one server. Amazon Aurora’s advice,
    /// its cluster endpoint, comes only when one of the hosts is an Amazon RDS name.
    static func severalHostsReason(_ hosts: Substring) -> String {
        let reachesRDS = hosts.split(separator: ",").contains { RDSAuthToken.region(fromHost: String($0).trimmingCharacters(in: .whitespaces)) != nil }
        return reachesRDS ? "PuggleDB connects to one server. For Amazon Aurora, use the cluster’s endpoint."
            : "PuggleDB connects to one server. Keep one host, and make a connection of its own for each of the others."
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
        var text = profile.kind == .mariaDB ? mariaDBScheme : scheme
        let user = profile.authentication.userName ?? ""
        if !user.isEmpty || password != nil {
            text += PercentEncoding.encode(user)
            if let password { text += ":" + PercentEncoding.encode(password) }
            text += "@"
        }
        text += profile.host.contains(":") ? "[" + PercentEncoding.encode(profile.host, allowing: [UInt8(ascii: ":")]) + "]" : PercentEncoding.encode(profile.host)
        if profile.effectivePort != MySQLProfile.defaultPort { text += ":" + String(profile.effectivePort) }
        if !profile.database.isEmpty { text += "/" + PercentEncoding.encode(profile.database) }
        var options: [(String, String)] = []
        if profile.tlsMode != .preferred { options.append(("ssl-mode", profile.tlsMode.sslModeName)) }
        if let seconds = profile.connectTimeoutSeconds { options.append(("connect-timeout", String(seconds))) }
        if let seconds = profile.commandTimeoutSeconds { options.append(("default-command-timeout", String(seconds))) }
        if !profile.allowsLocalFiles { options.append(("local-infile", "false")) }
        if let allows = profile.allowsPublicKeyRetrieval { options.append(("allow-public-key-retrieval", allows ? "true" : "false")) }
        let name = profile.applicationName.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty, name != "PuggleDB" { options.append(("application-name", name)) }
        if let zone = profile.sessionTimeZone?.trimmingCharacters(in: .whitespaces), !zone.isEmpty { options.append(("time-zone", zone)) }
        if let mode = profile.sqlMode?.trimmingCharacters(in: .whitespaces), !mode.isEmpty { options.append(("sql-mode", mode)) }
        let statements = profile.initStatements.trimmingCharacters(in: .whitespacesAndNewlines)
        if !statements.isEmpty { options.append(("init-command", statements)) }
        for key in profile.extraParameters.keys.sorted() where settingName(key) == nil && !mayHoldSecret(key) {
            options.append((key, profile.extraParameters[key] ?? ""))
        }
        if !options.isEmpty {
            text += "?" + options.map { PercentEncoding.encode($0.0) + "=" + PercentEncoding.encode($0.1) }.joined(separator: "&")
        }
        return text
    }
}
