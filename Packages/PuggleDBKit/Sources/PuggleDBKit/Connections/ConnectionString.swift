import Foundation

/// MongoDB connection strings, parsed and written per the connection-string spec: the
/// editor's two-way field, and what the client connects with.
public enum ConnectionString {
    public static let scheme = "mongodb://"
    public static let srvScheme = "mongodb+srv://"

    /// Parses a pasted or typed string. Leading and trailing whitespace is ignored.
    public static func parse(_ text: String) throws(ConnectionStringError) -> ConnectionStringComponents {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw .empty }
        let isSRV: Bool
        let rest: Substring
        if let afterScheme = trimmed.droppingPrefix(caseInsensitive: srvScheme) {
            isSRV = true
            rest = afterScheme
        } else if let afterScheme = trimmed.droppingPrefix(caseInsensitive: scheme) {
            isSRV = false
            rest = afterScheme
        } else {
            throw .invalidScheme
        }
        let parts = try URIParts(rest)
        let credentials = try parts.userInfo.map(Credentials.init)
        let hosts = try parts.hostList.split(separator: ",", omittingEmptySubsequences: false).map(Self.host)
        let endpoint = try Self.endpoint(hosts, isSRV: isSRV)
        let options = try parts.query.map(Self.options) ?? []
        var components = ConnectionStringComponents(endpoint: endpoint, password: credentials?.password)
        components.defaultDatabase = try parts.path.flatMap(Self.database)
        var interpreter = OptionInterpreter(components: components)
        for (key, value) in options {
            try interpreter.apply(key: key, value: value)
        }
        return try interpreter.finish(username: credentials?.username)
    }

    // MARK: Pieces

    /// The spec's first steps: the host list ends at the first `/` or `?`, and the user info is
    /// everything before the host list's last `@`.
    private struct URIParts {
        var userInfo: Substring?
        var hostList: Substring
        var path: Substring?
        var query: Substring?

        init(_ rest: Substring) throws(ConnectionStringError) {
            let authorityEnd = rest.firstIndex { $0 == "/" || $0 == "?" } ?? rest.endIndex
            let authority = rest[..<authorityEnd]
            let tail = rest[authorityEnd...]
            // An unencoded `/` or `?` in a password ends the host list early, and the rest of the
            // password, `@` included, lands in the database or the options. An `@` there can't be
            // told apart from one, so it must be percent-encoded (%40); otherwise part of the
            // password could be saved as a database name or quoted in an error.
            guard !tail.contains("@") else { throw .unescapedUserInfo }
            if let at = authority.lastIndex(of: "@") {
                userInfo = authority[..<at]
                hostList = authority[authority.index(after: at)...]
            } else {
                userInfo = nil
                hostList = authority
            }
            guard !hostList.isEmpty else { throw .missingHost }
            if tail.first == "/" {
                let afterSlash = tail.dropFirst()
                let queryStart = afterSlash.firstIndex(of: "?")
                path = afterSlash[..<(queryStart ?? afterSlash.endIndex)]
                query = queryStart.map { afterSlash[afterSlash.index(after: $0)...] }
            } else {
                path = nil
                query = tail.isEmpty ? nil : tail.dropFirst()
            }
        }
    }

    /// The user info's username and optional password.
    ///
    /// Forgiving where only one reading exists (the user's call, 2026-09-30): the user info ends
    /// at the host list's last `@`, so an unencoded `@` or `:` inside the password, or an `@`
    /// inside the username, can't be mistaken for anything else. The spec would refuse these.
    private struct Credentials {
        var username: String?
        var password: String?

        init(_ userInfo: Substring) throws(ConnectionStringError) {
            guard !userInfo.isEmpty else { return }
            // Whitespace stays refused: text around a pasted string ends at whitespace, so
            // redaction couldn't find the rest of such a password.
            guard !userInfo.contains(where: \.isWhitespace) else { throw .unescapedUserInfo }
            let colon = userInfo.firstIndex(of: ":")
            let username = Self.decoded(userInfo[..<(colon ?? userInfo.endIndex)])
            if let colon {
                guard !username.isEmpty else { throw .missingUsername }
                password = Self.decoded(userInfo[userInfo.index(after: colon)...])
            }
            self.username = username.isEmpty ? nil : username
        }

        /// Percent-decoded when every `%` starts a valid escape. Otherwise the part was typed
        /// unencoded (`100%sure`), and it's taken as is.
        private static func decoded(_ part: Substring) -> String {
            PercentEncoding.decode(part) ?? String(part)
        }
    }

    /// One `host[:port]` or `[ipv6][:port]`.
    ///
    /// Errors quote only the host, never what follows its colon: with the `@host` missing,
    /// `user:password` reads as a host and port, so the "port" can be a password.
    private static func host(_ piece: Substring) throws(ConnectionStringError) -> HostAddress {
        guard !piece.isEmpty else { throw .emptyHost }
        let rawHost: Substring
        let rawPort: Substring?
        let quotedHost: String // The host as typed, for errors.
        if piece.first == "[" {
            guard let close = piece.firstIndex(of: "]") else { throw .invalidHost(String(piece)) }
            rawHost = piece[piece.index(after: piece.startIndex)..<close]
            let afterClose = piece[piece.index(after: close)...]
            guard afterClose.isEmpty || afterClose.first == ":" else { throw .invalidHost(String(piece)) }
            rawPort = afterClose.isEmpty ? nil : afterClose.dropFirst()
            quotedHost = String(piece[...close])
            guard !rawHost.isEmpty, rawHost.contains(":") else { throw .invalidHost(quotedHost) }
        } else {
            let colon = piece.firstIndex(of: ":")
            rawHost = piece[..<(colon ?? piece.endIndex)]
            rawPort = colon.map { piece[piece.index(after: $0)...] }
            quotedHost = String(rawHost)
            guard rawPort?.contains(":") != true else { throw .invalidPort(quotedHost) }
        }
        guard let host = PercentEncoding.decode(rawHost) else { throw .invalidPercentEncoding(part: "host") }
        guard !host.contains("/"), !host.hasSuffix(".sock") else { throw .unixSocketNotSupported }
        guard !host.isEmpty, !host.contains(where: \.isInvalidInHost) else { throw .invalidHost(quotedHost) }
        let port = try rawPort.map { rawPort throws(ConnectionStringError) in
            guard let port = Int(decimalDigits: rawPort), (1...65_535).contains(port) else { throw .invalidPort(quotedHost) }
            return port
        }
        return HostAddress(host: host, port: port)
    }

    private static func endpoint(_ hosts: [HostAddress], isSRV: Bool) throws(ConnectionStringError) -> Endpoint {
        guard isSRV else { return .hosts(hosts) }
        guard hosts.count == 1, let seed = hosts.first else { throw .srvWithMultipleHosts }
        guard seed.port == nil else { throw .srvWithPort }
        guard !seed.host.contains(":") else { throw .invalidHost(seed.host) }
        return .srv(hostname: seed.host)
    }

    /// The path is the default (and default auth) database. Nil when empty.
    private static func database(_ rawPath: Substring) throws(ConnectionStringError) -> String? {
        guard let name = PercentEncoding.decode(rawPath) else { throw .invalidPercentEncoding(part: "database name") }
        guard !name.isEmpty else { return nil }
        guard !name.contains(where: \.isInvalidInDatabaseName) else { throw .invalidDatabaseName(name) }
        return name
    }

    /// `key=value` pairs in order, percent-decoded. Empty pairs (`&&`, a trailing `&`) are skipped.
    private static func options(_ query: Substring) throws(ConnectionStringError) -> [(key: String, value: String)] {
        var options: [(key: String, value: String)] = []
        for pair in query.split(separator: "&") {
            guard let equals = pair.firstIndex(of: "=") else {
                throw .incompleteOption(PercentEncoding.decode(pair) ?? String(pair))
            }
            guard let key = PercentEncoding.decode(pair[..<equals]), !key.isEmpty else {
                throw .invalidPercentEncoding(part: "option name")
            }
            guard let value = PercentEncoding.decode(pair[pair.index(after: equals)...]) else {
                throw .invalidPercentEncoding(part: "value of \(key)")
            }
            options.append((key, value))
        }
        return options
    }
}

// MARK: Character rules

private extension Character {
    var isInvalidInHost: Bool {
        isWhitespace || "@/?#[]%,\\\"".contains(self) || unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    /// MongoDB's database-name rules on macOS and Linux, plus `.` (a namespace, not a database).
    var isInvalidInDatabaseName: Bool {
        "/\\. \"$\0".contains(self)
    }
}

extension Int {
    /// ASCII digits only: no sign, no spaces, no `+`. Nil on overflow.
    init?(decimalDigits text: Substring) {
        guard !text.isEmpty, text.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }) else { return nil }
        self.init(text)
    }
}

extension String {
    func droppingPrefix(caseInsensitive prefix: String) -> Substring? {
        guard let range = range(of: prefix, options: [.caseInsensitive, .anchored]) else { return nil }
        return self[range.upperBound...]
    }
}
