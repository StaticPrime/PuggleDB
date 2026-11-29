import Foundation

/// A Redis server's host and port.
public struct RedisHost: Hashable, Sendable, Codable {
    public static let defaultPort = 6379
    public static let defaultSentinelPort = 26379

    public var host: String
    public var port: Int

    public init(host: String, port: Int = RedisHost.defaultPort) {
        self.host = host
        self.port = port
    }

    /// "cache.example.com:6379", or with brackets for an IPv6 address.
    public var displayString: String {
        (host.contains(":") ? "[\(host)]" : host) + ":\(port)"
    }
}

/// How a connection finds its servers.
public enum RedisDeployment: String, Hashable, Sendable, Codable, CaseIterable {
    /// Connects to the server and works with what it is: a cluster's nodes when it's part of one, else the server.
    case automatic
    /// The server alone, even when it's part of a cluster (for a proxy that fronts one).
    case standalone
    /// A cluster, found from any of its nodes.
    case cluster
    /// A primary found through sentinels, which follow it when it fails over.
    case sentinel

    public var displayName: String {
        switch self {
        case .automatic: "Automatic"
        case .standalone: "Standalone"
        case .cluster: "Cluster"
        case .sentinel: "Sentinel"
        }
    }
}

/// The sentinels' side of a Sentinel connection. The primary's user and password are the profile's own.
public struct RedisSentinelSettings: Hashable, Sendable, Codable {
    /// The primary group the sentinels watch (Sentinel's master name).
    public var group: String
    /// The sentinels' ACL user; empty when they need none or take the default user. Their password is the
    /// `sentinelPassword` secret.
    public var username: String

    public init(group: String = "", username: String = "") {
        self.group = group
        self.username = username
    }

    private enum CodingKeys: String, CodingKey { case group, username }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        group = try container.decodeIfPresent(String.self, forKey: .group) ?? ""
        username = try container.decodeIfPresent(String.self, forKey: .username) ?? ""
    }
}

/// What a connection is used for, which decides how carefully PuggleDB treats it.
public enum RedisEnvironment: String, Hashable, Sendable, Codable, CaseIterable {
    case unspecified
    /// Asks less: deleting a key needs no confirmation.
    case development
    /// Asks more: every change is confirmed, bulk deletes are typed to confirm, and memory sizes (which cost the
    /// server work) aren't fetched for the key list.
    case production

    public var displayName: String {
        switch self {
        case .unspecified: "Unspecified"
        case .development: "Development"
        case .production: "Production"
        }
    }
}

/// How an app compressed the values it wrote, so PuggleDB can show them decompressed. PuggleDB never compresses.
public enum RedisCompression: String, Hashable, Sendable, Codable, CaseIterable {
    case none
    case gzip
    case zstd
    case lz4
    case snappy
    case brotli
    /// zlib's format, as PHP's `gzcompress` writes it.
    case phpGZCompress

    public var displayName: String {
        switch self {
        case .none: "None"
        case .gzip: "GZIP"
        case .zstd: "Zstandard"
        case .lz4: "LZ4"
        case .snappy: "Snappy"
        case .brotli: "Brotli"
        case .phpGZCompress: "PHP gzcompress"
        }
    }
}

/// How key names are shown.
public enum RedisKeyNameFormat: String, Hashable, Sendable, Codable, CaseIterable {
    /// As text, with bytes that aren't UTF-8 written `\xHH`.
    case unicode
    /// Every byte in hex, for binary keys.
    case hex
}

/// Which protocol a connection asks for.
public enum RedisProtocolPreference: String, Hashable, Sendable, Codable, CaseIterable {
    /// RESP3 when the server has it (Redis 6 and later), else RESP2.
    case automatic
    case resp2
    case resp3
}

/// A saved Redis connection's settings. Secrets (the password, the sentinels' password, the client certificate, SSH
/// and proxy secrets) are never here: they're keychain items (`ConnectionSecrets`) under the same `id`.
public struct RedisProfile: Hashable, Sendable, Codable, Identifiable {
    public typealias ID = ConnectionProfile.ID

    public var id: ID
    public var name: String
    public var color: ConnectionColor
    public var deployment: RedisDeployment
    /// The server (standalone and automatic), seed nodes (cluster) or sentinels (sentinel), tried in order.
    public var hosts: [RedisHost]
    /// The sentinels' group and user, for a Sentinel connection.
    public var sentinel: RedisSentinelSettings?
    /// The ACL user (Redis 6 and later). Empty signs in with the password alone, as the default user.
    public var username: String
    /// The logical database to open (a cluster has only database 0).
    public var database: Int
    /// TLS (`rediss://`): `isEnabled`, the CA certificate, whether invalid certificates or host names are accepted,
    /// and whether a client certificate is presented.
    public var tls: TLSSettings
    /// The name sent for SNI and checked against the server's certificate, when it isn't the host's.
    public var tlsServerName: String?
    public var transport: Transport
    public var ssh: SSHSettings?
    public var proxy: ProxySettings?
    public var protocolPreference: RedisProtocolPreference
    /// Seconds to wait for each server, from connecting to signed in; nil means 15, and less than 2 means 2.
    public var connectTimeoutSeconds: Int?
    /// Seconds to wait for a reply before the connection is given up; nil means 30, 0 waits as long as it takes.
    public var commandTimeoutSeconds: Int?
    /// The name connections give themselves (`CLIENT SETNAME`, shown in the client list); nil means "PuggleDB".
    public var clientName: String?
    /// What separates the parts of key names in the key tree (":" unless changed; several are allowed).
    public var keyDelimiters: [String]
    public var environment: RedisEnvironment
    public var compression: RedisCompression
    public var keyNameFormat: RedisKeyNameFormat
    /// PuggleDB changes nothing: commands that write are refused before they're sent.
    public var isReadOnly: Bool
    public var lastConnectedAt: Date?
    /// Connection string options PuggleDB has no field for, kept as written.
    public var extraParameters: [String: String]

    public init(id: ID = ID(UUID()), name: String = "", color: ConnectionColor = .default, deployment: RedisDeployment = .automatic,
                hosts: [RedisHost] = [RedisHost(host: "localhost")], sentinel: RedisSentinelSettings? = nil, username: String = "", database: Int = 0,
                tls: TLSSettings = TLSSettings(isEnabled: false), tlsServerName: String? = nil, transport: Transport = .direct, ssh: SSHSettings? = nil,
                proxy: ProxySettings? = nil, protocolPreference: RedisProtocolPreference = .automatic, connectTimeoutSeconds: Int? = nil,
                commandTimeoutSeconds: Int? = nil, clientName: String? = nil, keyDelimiters: [String] = [":"], environment: RedisEnvironment = .unspecified,
                compression: RedisCompression = .none, keyNameFormat: RedisKeyNameFormat = .unicode, isReadOnly: Bool = false,
                lastConnectedAt: Date? = nil, extraParameters: [String: String] = [:]) {
        self.id = id
        self.name = name
        self.color = color
        self.deployment = deployment
        self.hosts = hosts
        self.sentinel = sentinel
        self.username = username
        self.database = database
        self.tls = tls
        self.tlsServerName = tlsServerName
        self.transport = transport
        self.ssh = ssh
        self.proxy = proxy
        self.protocolPreference = protocolPreference
        self.connectTimeoutSeconds = connectTimeoutSeconds
        self.commandTimeoutSeconds = commandTimeoutSeconds
        self.clientName = clientName
        self.keyDelimiters = keyDelimiters
        self.environment = environment
        self.compression = compression
        self.keyNameFormat = keyNameFormat
        self.isReadOnly = isReadOnly
        self.lastConnectedAt = lastConnectedAt
        self.extraParameters = extraParameters
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, color, deployment, hosts, sentinel, username, database, tls, tlsServerName, transport, ssh, proxy, protocolPreference
        case connectTimeoutSeconds, commandTimeoutSeconds, clientName, keyDelimiters, environment, compression, keyNameFormat, isReadOnly
        case lastConnectedAt, extraParameters
    }

    /// Fields missing from older files decode with their defaults, so a field added later never hides a connection.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(ID.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        color = try container.decodeIfPresent(ConnectionColor.self, forKey: .color) ?? .default
        deployment = try container.decodeIfPresent(RedisDeployment.self, forKey: .deployment) ?? .automatic
        hosts = try container.decodeIfPresent([RedisHost].self, forKey: .hosts) ?? [RedisHost(host: "localhost")]
        sentinel = try container.decodeIfPresent(RedisSentinelSettings.self, forKey: .sentinel)
        username = try container.decodeIfPresent(String.self, forKey: .username) ?? ""
        database = try container.decodeIfPresent(Int.self, forKey: .database) ?? 0
        tls = try container.decodeIfPresent(TLSSettings.self, forKey: .tls) ?? TLSSettings(isEnabled: false)
        tlsServerName = try container.decodeIfPresent(String.self, forKey: .tlsServerName)
        transport = try container.decodeIfPresent(Transport.self, forKey: .transport) ?? .direct
        ssh = try container.decodeIfPresent(SSHSettings.self, forKey: .ssh)
        proxy = try container.decodeIfPresent(ProxySettings.self, forKey: .proxy)
        protocolPreference = try container.decodeIfPresent(RedisProtocolPreference.self, forKey: .protocolPreference) ?? .automatic
        connectTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .connectTimeoutSeconds)
        commandTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .commandTimeoutSeconds)
        clientName = try container.decodeIfPresent(String.self, forKey: .clientName)
        keyDelimiters = try container.decodeIfPresent([String].self, forKey: .keyDelimiters) ?? [":"]
        environment = try container.decodeIfPresent(RedisEnvironment.self, forKey: .environment) ?? .unspecified
        compression = try container.decodeIfPresent(RedisCompression.self, forKey: .compression) ?? .none
        keyNameFormat = try container.decodeIfPresent(RedisKeyNameFormat.self, forKey: .keyNameFormat) ?? .unicode
        isReadOnly = try container.decodeIfPresent(Bool.self, forKey: .isReadOnly) ?? false
        lastConnectedAt = try container.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
        extraParameters = try container.decodeIfPresent([String: String].self, forKey: .extraParameters) ?? [:]
    }

    /// Whether connections use TLS (`rediss://`).
    public var usesTLS: Bool { tls.isEnabled == true }

    public var usesSSH: Bool { transport == .ssh && ssh != nil }

    /// "cache.example.com:6379" (and "+2" for more hosts); for Sentinel, "mymaster via sentinel.example.com:26379".
    public var serverDescription: String {
        guard let first = hosts.first else { return "" }
        let servers = first.displayString + (hosts.count > 1 ? " +\(hosts.count - 1)" : "")
        if deployment == .sentinel, let group = sentinel?.group, !group.isEmpty { return group + " via " + servers }
        return servers
    }

    /// A name for a connection that has none: "cache.example.com:6379", with "/3" for a database other than 0.
    public var suggestedName: String {
        let server = deployment == .sentinel ? (sentinel?.group).flatMap { $0.isEmpty ? nil : $0 } ?? "Sentinel" : hosts.first?.displayString ?? "Redis"
        return server + (database == 0 ? "" : "/\(database)")
    }

    /// A copy with a new ID and " copy" added to the name, never connected.
    public func duplicate(id: ID) -> RedisProfile {
        var copy = self
        copy.id = id
        copy.name = name.isEmpty ? "" : name + " copy"
        copy.lastConnectedAt = nil
        return copy
    }
}

/// `redis://` and `rediss://` connection strings: `redis://[[user]:password@]host[:port][,host[:port]…][/database][?option=value…]`,
/// or a bare `host[:port]`.
///
/// - The user info is everything before the last `@` of the part that names the servers, so a password may hold `@`
///   and `:`; it splits at its first `:` into the user (which may be empty: `:password@host`) and the password. Both
///   are percent-decoded when every `%` starts an escape. An `@` after the servers (in the database or an option) could
///   be a password cut short by an unencoded `/` or `?`, so it's refused rather than guessed.
/// - IPv6 addresses go in brackets (`[::1]:6380`); several servers (a cluster's seeds, or sentinels) are separated by
///   commas. Without a server, the string means localhost; without a port, 6379.
/// - `/2` opens database 2.
/// - Options: `protocol=2|3`, `timeout` or `connect_timeout` (seconds, or with `s` or `ms`), `command_timeout` or
///   `socket_timeout`, `name` or `client_name`, `sni`, `ssl_cert_reqs=none` (accept any certificate),
///   `ssl_check_hostname=false` (accept another host name) and `db`. The rest are kept as written in
///   `extraParameters`. Options that carry a secret (`password`, `ssl_password`…) are refused: secrets live in the
///   keychain.
public enum RedisConnectionString {
    /// Reads a connection string into settings (anything PuggleDB has no field for goes in `extraParameters`) and the
    /// password it carried, if any. Throws `ConnectionStringError` with a sentence that never quotes the password.
    public static func parse(_ text: String) throws -> (profile: RedisProfile, password: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ConnectionStringError.emptyRedis }
        var profile = RedisProfile()
        if let rest = trimmed.droppingPrefix(caseInsensitive: "rediss://") {
            profile.tls.isEnabled = true
            return try parseURI(rest, into: profile)
        }
        if let rest = trimmed.droppingPrefix(caseInsensitive: "redis://") {
            return try parseURI(rest, into: profile)
        }
        // A bare host and port, as servers and logs write them.
        guard !trimmed.contains("://"), !trimmed.contains(where: { $0.isWhitespace || "/?@,".contains($0) }) else {
            throw ConnectionStringError.notRedis
        }
        profile.hosts = [try host(trimmed[...])]
        return (profile, nil)
    }

    /// The connection string for settings, with the password only when it's given. Parsing it gives back the same
    /// settings, except the deployment, the sentinels' settings and what only PuggleDB shows (name, color, key
    /// delimiters…), which a connection string doesn't carry.
    public static func format(_ profile: RedisProfile, password: String? = nil) -> String {
        var text = profile.usesTLS ? "rediss://" : "redis://"
        if !profile.username.isEmpty || password != nil {
            text += PercentEncoding.encode(profile.username)
            if let password { text += ":" + PercentEncoding.encode(password) }
            text += "@"
        }
        text += profile.hosts.map { host in
            let name = host.host.contains(":") ? "[\(host.host)]" : PercentEncoding.encode(host.host)
            return host.port == RedisHost.defaultPort ? name : name + ":\(host.port)"
        }.joined(separator: ",")
        if profile.database != 0 {
            text += "/\(profile.database)"
        }
        var options: [(String, String)] = []
        switch profile.protocolPreference {
        case .automatic: break
        case .resp2: options.append(("protocol", "2"))
        case .resp3: options.append(("protocol", "3"))
        }
        if let seconds = profile.connectTimeoutSeconds { options.append(("connect_timeout", String(seconds))) }
        if let seconds = profile.commandTimeoutSeconds { options.append(("command_timeout", String(seconds))) }
        if let name = profile.clientName, !name.isEmpty { options.append(("name", name)) }
        if let serverName = profile.tlsServerName, !serverName.isEmpty { options.append(("sni", serverName)) }
        if profile.tls.allowsInvalidCertificates { options.append(("ssl_cert_reqs", "none")) }
        if profile.tls.allowsInvalidHostnames { options.append(("ssl_check_hostname", "false")) }
        for key in profile.extraParameters.keys.sorted() {
            options.append((key, profile.extraParameters[key] ?? ""))
        }
        if !options.isEmpty {
            text += "?" + options.map { key, value in
                PercentEncoding.encode(key) + "=" + PercentEncoding.encode(value, allowing: PercentEncoding.optionValueAllowed)
            }.joined(separator: "&")
        }
        return text
    }

    /// Whether text starts like a Redis connection string (`redis://` or `rediss://`, in any case).
    public static func looksLikeConnectionString(_ text: String) -> Bool {
        let lowered = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lowered.hasPrefix("redis://") || lowered.hasPrefix("rediss://")
    }

    // MARK: Reading

    /// What follows the scheme: user info, servers, database and options.
    private static func parseURI(_ rest: Substring, into base: RedisProfile) throws(ConnectionStringError) -> (profile: RedisProfile, password: String?) {
        var profile = base
        var password: String?
        let authorityEnd = rest.firstIndex { $0 == "/" || $0 == "?" } ?? rest.endIndex
        let authority = rest[..<authorityEnd]
        let tail = rest[authorityEnd...]
        guard !tail.contains("@") else { throw .unescapedUserInfo }
        let hostList: Substring
        if let at = authority.lastIndex(of: "@") {
            let userInfo = authority[..<at]
            hostList = authority[authority.index(after: at)...]
            guard !userInfo.contains(where: \.isWhitespace) else { throw .unescapedUserInfo }
            let colon = userInfo.firstIndex(of: ":")
            profile.username = decodedLeniently(userInfo[..<(colon ?? userInfo.endIndex)])
            if let colon { password = decodedLeniently(userInfo[userInfo.index(after: colon)...]) }
        } else {
            hostList = authority
        }
        if hostList.isEmpty {
            profile.hosts = [RedisHost(host: "localhost")]
        } else {
            profile.hosts = try hostList.split(separator: ",", omittingEmptySubsequences: false).map { piece throws(ConnectionStringError) in try host(piece) }
        }
        var query: Substring?
        if tail.first == "/" {
            let afterSlash = tail.dropFirst()
            let queryStart = afterSlash.firstIndex(of: "?")
            let path = afterSlash[..<(queryStart ?? afterSlash.endIndex)]
            guard let database = PercentEncoding.decode(path) else { throw .invalidPercentEncoding(part: "database number") }
            if !database.isEmpty { profile.database = try databaseNumber(database) }
            query = queryStart.map { afterSlash[afterSlash.index(after: $0)...] }
        } else if !tail.isEmpty {
            query = tail.dropFirst()
        }
        for pair in query?.split(separator: "&") ?? [] {
            guard let equals = pair.firstIndex(of: "=") else { throw .incompleteOption(PercentEncoding.decode(pair) ?? String(pair)) }
            guard let key = PercentEncoding.decode(pair[..<equals]), !key.isEmpty else { throw .invalidPercentEncoding(part: "option name") }
            guard let value = PercentEncoding.decode(pair[pair.index(after: equals)...]) else { throw .invalidPercentEncoding(part: "value of \(key)") }
            try apply(key: key, value: value, to: &profile)
        }
        return (profile, password)
    }

    /// One option: a field of the profile, a secret (refused), or an extra parameter.
    private static func apply(key: String, value: String, to profile: inout RedisProfile) throws(ConnectionStringError) {
        switch key.lowercased() {
        case "protocol":
            switch value.lowercased() {
            case "2", "resp2": profile.protocolPreference = .resp2
            case "3", "resp3": profile.protocolPreference = .resp3
            default: throw .invalidOptionValue(key: key, value: value, expected: "2 or 3")
            }
        case "timeout", "connect_timeout", "connecttimeout":
            profile.connectTimeoutSeconds = try seconds(key: key, value: value)
        case "command_timeout", "socket_timeout":
            profile.commandTimeoutSeconds = try seconds(key: key, value: value)
        case "name", "client_name", "clientname":
            profile.clientName = value.isEmpty ? nil : value
        case "sni":
            profile.tlsServerName = value.isEmpty ? nil : value
        case "ssl_cert_reqs":
            switch value.lowercased() {
            case "none": profile.tls.allowsInvalidCertificates = true
            case "optional", "required": profile.tls.allowsInvalidCertificates = false
            default: throw .invalidOptionValue(key: key, value: value, expected: "none, optional or required")
            }
        case "ssl_check_hostname":
            switch value.lowercased() {
            case "false", "0", "no": profile.tls.allowsInvalidHostnames = true
            case "true", "1", "yes": profile.tls.allowsInvalidHostnames = false
            default: throw .invalidOptionValue(key: key, value: value, expected: "true or false")
            }
        case "db", "database":
            profile.database = try databaseNumber(value)
        case "password", "pass", "auth", "sentinel_password", "ssl_password", "ssl_keyfile_password", "tls_key_password":
            throw .unsupportedSecretOption(key)
        default:
            profile.extraParameters[key] = value
        }
    }

    /// One server: `host`, `host:port`, `[ipv6]` or `[ipv6]:port`, percent-decoded. Errors quote only the host, never
    /// what follows its colon, which can be a password when the `@host` is missing.
    private static func host(_ piece: Substring) throws(ConnectionStringError) -> RedisHost {
        guard !piece.isEmpty else { throw .emptyHost }
        let rawHost: Substring
        let rawPort: Substring?
        let quotedHost: String
        if piece.first == "[" {
            guard let close = piece.firstIndex(of: "]") else { throw .invalidHost(String(piece.prefix { $0 != ":" })) }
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
        guard !host.isEmpty else { throw .invalidHost("") }
        // An IPv6 address may name its zone after a % (fe80::1%en0).
        let forbidden = host.contains(":") ? "@/?#[]\\\"'" : "@/?#[]%\\\"'"
        guard !host.contains(where: { $0.isWhitespace || forbidden.contains($0) || $0.unicodeScalars.contains { $0.properties.generalCategory == .control } }) else {
            throw .invalidHost(host)
        }
        guard let rawPort else { return RedisHost(host: host) }
        guard let port = Int(decimalDigits: rawPort), (1...65_535).contains(port) else { throw .invalidPort(quotedHost) }
        return RedisHost(host: host, port: port)
    }

    private static func databaseNumber(_ text: String) throws(ConnectionStringError) -> Int {
        guard let database = Int(decimalDigits: Substring(text)) else { throw .invalidRedisDatabase(text) }
        return database
    }

    /// Whole seconds from `10`, `1.5` (rounded up), `10s` or `500ms`.
    private static func seconds(key: String, value: String) throws(ConnectionStringError) -> Int {
        let trimmed = value.trimmingCharacters(in: .whitespaces).lowercased()
        let milliseconds = trimmed.hasSuffix("ms")
        let number = milliseconds ? trimmed.dropLast(2) : trimmed.hasSuffix("s") ? trimmed.dropLast() : trimmed[...]
        guard !number.isEmpty, number.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }), let amount = Double(number), amount >= 0 else {
            throw .invalidOptionValue(key: key, value: value, expected: "a number of seconds, like 10")
        }
        return Int((milliseconds ? amount / 1_000 : amount).rounded(.up))
    }

    /// Percent-decoded when every `%` starts a valid escape; otherwise the part was typed unencoded (`100%sure`).
    private static func decodedLeniently(_ part: Substring) -> String {
        PercentEncoding.decode(part) ?? String(part)
    }
}
