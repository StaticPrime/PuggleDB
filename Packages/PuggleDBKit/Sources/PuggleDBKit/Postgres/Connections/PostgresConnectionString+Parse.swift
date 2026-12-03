import Foundation

/// Reads PostgreSQL connection strings the way PostgreSQL's own client does: `postgresql://` and `postgres://` URIs, and `key=value`
/// settings. Both forms become the same ordered list of settings, where a later one wins (a URI's query can name the
/// host, port, user or database again), which then fills a profile.
enum PGConnectionStringParser {
    static let schemes = ["postgresql://", "postgres://"]

    static func parse(_ text: String) throws(ConnectionStringError) -> (profile: PostgresProfile, password: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw .emptyPostgres }
        let settings: [(key: String, value: String)]
        if let rest = schemes.lazy.compactMap({ trimmed.droppingPrefix(caseInsensitive: $0) }).first {
            settings = try uriSettings(rest)
        } else if trimmed.contains("=") {
            settings = try keywordSettings(trimmed)
        } else {
            throw .notPostgres
        }
        return try PGSettingsInterpreter.profile(from: settings)
    }

    /// Whether `text` is a URI with either scheme, or `key=value` settings that name a host or a database.
    static func looksLikeConnectionString(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if schemes.contains(where: { trimmed.droppingPrefix(caseInsensitive: $0) != nil }) { return true }
        guard trimmed.contains("="), let settings = try? keywordSettings(trimmed) else { return false }
        return settings.contains { ["host", "hostaddr", "dbname"].contains($0.key) }
    }

    // MARK: URIs

    /// `[user[:password]@][host[:port][,…]][/dbname][?name=value[&…]]`, everything percent-decoded. The host list ends
    /// at the first `/` or `?`, and the user info is everything before its last `@`, so an unencoded `@` or `:` in a
    /// password reads only one way. An `@` after the host list could be part of a password cut short by an unencoded
    /// `/` or `?`, so it's refused rather than guessed.
    private static func uriSettings(_ rest: Substring) throws(ConnectionStringError) -> [(key: String, value: String)] {
        let authorityEnd = rest.firstIndex { $0 == "/" || $0 == "?" } ?? rest.endIndex
        let authority = rest[..<authorityEnd]
        let tail = rest[authorityEnd...]
        guard !tail.contains("@") else { throw .unescapedUserInfo }
        var settings: [(key: String, value: String)] = []
        let hostList: Substring
        if let at = authority.lastIndex(of: "@") {
            let userInfo = authority[..<at]
            hostList = authority[authority.index(after: at)...]
            guard !userInfo.contains(where: \.isWhitespace) else { throw .unescapedUserInfo }
            let colon = userInfo.firstIndex(of: ":")
            let user = decodedLeniently(userInfo[..<(colon ?? userInfo.endIndex)])
            if !user.isEmpty { settings.append(("user", user)) }
            if let colon {
                settings.append(("password", decodedLeniently(userInfo[userInfo.index(after: colon)...])))
            }
        } else {
            hostList = authority
        }
        if !hostList.isEmpty {
            var hosts: [String] = []
            var ports: [String] = []
            for piece in hostList.split(separator: ",", omittingEmptySubsequences: false) {
                let (host, port) = try uriHost(piece)
                hosts.append(host)
                ports.append(port)
            }
            settings.append(("host", hosts.joined(separator: ",")))
            if ports.contains(where: { !$0.isEmpty }) { settings.append(("port", ports.joined(separator: ","))) }
        }
        var query: Substring?
        if tail.first == "/" {
            let afterSlash = tail.dropFirst()
            let queryStart = afterSlash.firstIndex(of: "?")
            let path = afterSlash[..<(queryStart ?? afterSlash.endIndex)]
            guard let database = PercentEncoding.decode(path) else { throw .invalidPercentEncoding(part: "database name") }
            if !database.isEmpty { settings.append(("dbname", database)) }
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
            // PostgreSQL reads `ssl=true`, an older way of asking for TLS some URIs still use, as sslmode=require.
            if key == "ssl" {
                guard value == "true" else { throw .invalidOptionValue(key: "ssl", value: value, expected: "true, or sslmode instead") }
                settings.append(("sslmode", PostgresSSLMode.require.rawValue))
            } else {
                settings.append((key, value))
            }
        }
        return settings
    }

    /// One `host[:port]` or `[ipv6][:port]` of a URI, decoded; the port is empty when it isn't given. Errors quote only
    /// the host, never what follows its colon, which can be a password when the `@host` is missing.
    private static func uriHost(_ piece: Substring) throws(ConnectionStringError) -> (host: String, port: String) {
        guard !piece.isEmpty else { throw .emptyHost }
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
        guard let host = PercentEncoding.decode(rawHost) else { throw .invalidPercentEncoding(part: "host") }
        if let rawPort {
            guard let port = Int(decimalDigits: rawPort), (1...65_535).contains(port) else { throw .invalidPort(quotedHost) }
            return (host, String(port))
        }
        return (host, "")
    }

    /// Percent-decoded when every `%` starts a valid escape; otherwise the part was typed unencoded (`100%sure`).
    private static func decodedLeniently(_ part: Substring) -> String {
        PercentEncoding.decode(part) ?? String(part)
    }

    // MARK: key=value

    /// `key = value` settings separated by whitespace. A value is either everything up to the next whitespace or a
    /// single-quoted string; in both, a backslash makes the next character literal (`\'`, `\\`, `\ `).
    static func keywordSettings(_ text: String) throws(ConnectionStringError) -> [(key: String, value: String)] {
        var settings: [(key: String, value: String)] = []
        var scalars = Array(text.unicodeScalars)[...]
        func skipWhitespace() {
            while let first = scalars.first, first.properties.isWhitespace { scalars.removeFirst() }
        }
        while true {
            skipWhitespace()
            guard !scalars.isEmpty else { break }
            var name = String.UnicodeScalarView()
            while let first = scalars.first, first != "=", !first.properties.isWhitespace {
                name.append(first)
                scalars.removeFirst()
            }
            let key = String(name)
            skipWhitespace()
            guard scalars.first == "=" else { throw .incompleteOption(key) }
            scalars.removeFirst()
            skipWhitespace()
            var value = String.UnicodeScalarView()
            if scalars.first == "'" {
                scalars.removeFirst()
                var closed = false
                while let scalar = scalars.popFirst() {
                    if scalar == "\\" {
                        if let escaped = scalars.popFirst() { value.append(escaped) }
                    } else if scalar == "'" {
                        closed = true
                        break
                    } else {
                        value.append(scalar)
                    }
                }
                guard closed else { throw .unterminatedQuote(key) }
            } else {
                while let scalar = scalars.first, !scalar.properties.isWhitespace {
                    scalars.removeFirst()
                    if scalar == "\\" {
                        if let escaped = scalars.popFirst() { value.append(escaped) }
                    } else {
                        value.append(scalar)
                    }
                }
            }
            guard !key.isEmpty else { throw .notPostgres }
            settings.append((key, String(value)))
        }
        return settings
    }
}

/// Turns settings, in the order they were written, into a profile and a password.
private struct PGSettingsInterpreter {
    private var profile = PostgresProfile()
    private var password: String?
    private var hosts: String?
    private var hostAddresses: String?
    private var ports: String?
    private var extra: [String: String] = [:]

    static func profile(from settings: [(key: String, value: String)]) throws(ConnectionStringError) -> (profile: PostgresProfile, password: String?) {
        var interpreter = PGSettingsInterpreter()
        interpreter.profile.database = ""
        for (key, value) in settings {
            try interpreter.apply(key: key, value: value)
        }
        return try interpreter.finish()
    }

    /// Everything without a field of its own lands in `extra`, files (`PostgresConnectionString.fileParameters`) too.
    private mutating func apply(key: String, value: String) throws(ConnectionStringError) {
        switch key {
        case "user":
            profile.username = value
        case "password":
            password = value
        case "dbname":
            profile.database = value
        case "host":
            hosts = value
        case "hostaddr":
            hostAddresses = value
        case "port":
            ports = value
        case "sslmode":
            guard let mode = PostgresSSLMode(rawValue: value) else {
                throw .invalidOptionValue(key: key, value: value, expected: "disable, allow, prefer, require, verify-ca or verify-full")
            }
            profile.sslMode = mode
        case "application_name":
            profile.applicationName = value.isEmpty ? nil : value
        case "connect_timeout":
            guard let seconds = Int(value.trimmingCharacters(in: .whitespaces)), seconds >= 0 else {
                throw .invalidOptionValue(key: key, value: value, expected: "a number of seconds (0 waits as long as it takes)")
            }
            profile.connectTimeoutSeconds = seconds
        case "target_session_attrs":
            guard let target = PostgresTargetSession(rawValue: value) else {
                throw .invalidOptionValue(key: key, value: value, expected: "any, read-write, read-only, primary, standby or prefer-standby")
            }
            profile.targetSession = target
        case "krbsrvname":
            profile.kerberosServiceName = value.isEmpty ? nil : value
        case "options":
            let options = PGStartupOptions(parsing: value)
            if let searchPath = options.searchPath { profile.searchPath = searchPath }
            if let timeout = options.statementTimeoutSeconds { profile.statementTimeoutSeconds = timeout }
            extra["options"] = options.remainder.isEmpty ? nil : options.remainder
        case "sslpassword":
            // The client key's passphrase is a secret, which a profile can't keep.
            throw .unsupportedSecretOption(key)
        default:
            extra[key] = value
        }
    }

    private mutating func finish() throws(ConnectionStringError) -> (profile: PostgresProfile, password: String?) {
        var hostNames = try Self.list(hosts)
        if hostNames.isEmpty, hostAddresses != nil {
            // Only numeric addresses: they're the hosts.
            hostNames = try Self.list(hostAddresses)
            hostAddresses = nil
        }
        if let hostAddresses { extra["hostaddr"] = hostAddresses }
        if hostNames.isEmpty { hostNames = ["localhost"] }
        for host in hostNames {
            guard !host.hasPrefix("/"), !host.hasPrefix("@") else { throw .unixSocketNotSupported }
            guard !host.contains(where: \.isInvalidInPostgresHost) else { throw .invalidHost(host) }
        }
        let portList = ports.map { $0.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) } } ?? []
        guard portList.count <= 1 || portList.count == hostNames.count else {
            throw .portCountMismatch(ports: portList.count, hosts: hostNames.count)
        }
        profile.hosts = try hostNames.enumerated().map { index, host throws(ConnectionStringError) in
            let text = portList.count == 1 ? portList[0] : portList.isEmpty ? "" : portList[index]
            guard !text.isEmpty else { return PostgresHost(host: host) }
            guard let port = Int(decimalDigits: Substring(text)), (1...65_535).contains(port) else { throw .invalidPort(host) }
            return PostgresHost(host: host, port: port)
        }
        profile.extraParameters = extra
        return (profile, password)
    }

    /// A comma-separated list without its surrounding whitespace; an empty entry among others is refused.
    private static func list(_ text: String?) throws(ConnectionStringError) -> [String] {
        guard let text, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        let entries = text.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard !entries.contains(where: \.isEmpty) else { throw .emptyHost }
        return entries
    }
}

private extension Character {
    var isInvalidInPostgresHost: Bool {
        isWhitespace || "@/?#[]%,\\\"'".contains(self) || unicodeScalars.contains { $0.properties.generalCategory == .control }
    }
}

/// The `options` startup parameter: command-line switches for the server process, split at whitespace, where a
/// backslash makes the next character literal. `-c name=value`, `-cname=value` and `--name=value` set a run-time
/// parameter; PuggleDB has fields for `search_path` and `statement_timeout`, and keeps the rest as written.
struct PGStartupOptions: Hashable, Sendable {
    var searchPath: String?
    /// Whole seconds only; a timeout with a fraction of a second stays in `remainder`.
    var statementTimeoutSeconds: Int?
    /// Everything else, escaped again.
    var remainder: String

    init(searchPath: String? = nil, statementTimeoutSeconds: Int? = nil, remainder: String = "") {
        self.searchPath = searchPath
        self.statementTimeoutSeconds = statementTimeoutSeconds
        self.remainder = remainder
    }

    init(parsing text: String) {
        var tokens = Self.split(text)[...]
        var kept: [String] = []
        while let token = tokens.popFirst() {
            let setting: String
            if token == "-c", let next = tokens.first {
                tokens.removeFirst()
                setting = next
            } else if token.hasPrefix("-c"), token.count > 2 {
                setting = String(token.dropFirst(2))
            } else if token.hasPrefix("--"), token.count > 2 {
                setting = String(token.dropFirst(2))
            } else {
                kept.append(token)
                continue
            }
            guard let equals = setting.firstIndex(of: "=") else {
                kept += ["-c", setting]
                continue
            }
            let name = setting[..<equals].lowercased().replacingOccurrences(of: "-", with: "_")
            let value = String(setting[setting.index(after: equals)...])
            switch name {
            case "search_path":
                searchPath = value
            case "statement_timeout" where Self.wholeSeconds(value) != nil:
                statementTimeoutSeconds = Self.wholeSeconds(value)
            default:
                kept += ["-c", setting]
            }
        }
        remainder = kept.map(Self.escape).joined(separator: " ")
    }

    /// The options a connection starts with: the search path, the statement timeout, `extra` (the connection
    /// string's other options, as written) and read-only transactions.
    static func startupValue(searchPath: String?, statementTimeoutSeconds: Int?, extra: String?, readOnly: Bool) -> String {
        var tokens: [String] = []
        if let searchPath, !searchPath.isEmpty { tokens.append("-c " + escape("search_path=" + searchPath)) }
        if let seconds = statementTimeoutSeconds, seconds > 0 { tokens.append("-c statement_timeout=\(seconds)s") }
        if let extra, !extra.isEmpty { tokens.append(extra) }
        if readOnly { tokens.append("-c default_transaction_read_only=on") }
        return tokens.joined(separator: " ")
    }

    /// Splits at unescaped whitespace, removing the escapes.
    static func split(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = String.UnicodeScalarView()
        var hasToken = false
        var scalars = text.unicodeScalars[...]
        while let scalar = scalars.popFirst() {
            if scalar == "\\" {
                if let escaped = scalars.popFirst() { current.append(escaped) }
                hasToken = true
            } else if scalar.properties.isWhitespace {
                if hasToken { tokens.append(String(current)) }
                current = String.UnicodeScalarView()
                hasToken = false
            } else {
                current.append(scalar)
                hasToken = true
            }
        }
        if hasToken { tokens.append(String(current)) }
        return tokens
    }

    /// A backslash before whitespace and backslashes, whatever mark joins them, so the server reads one switch.
    static func escape(_ token: String) -> String {
        ScalarText.rewriting(token) { $0 == "\\" || $0.properties.isWhitespace ? "\\" + String($0) : nil }
    }

    /// `statement_timeout`'s value in whole seconds, when it's a whole number of them: a number of milliseconds
    /// without a unit, or with `ms`, `s`, `min`, `h` or `d`.
    static func wholeSeconds(_ value: String) -> Int? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        let digits = trimmed.prefix { $0.isASCII && $0.isNumber }
        guard let number = Int(digits) else { return nil }
        let unit = trimmed.dropFirst(digits.count).trimmingCharacters(in: .whitespaces)
        let milliseconds: Int
        switch unit {
        case "", "ms": milliseconds = number
        case "s": milliseconds = number * 1_000
        case "min": milliseconds = number * 60_000
        case "h": milliseconds = number * 3_600_000
        case "d": milliseconds = number * 86_400_000
        default: return nil
        }
        return milliseconds % 1_000 == 0 ? milliseconds / 1_000 : nil
    }
}
