import Foundation

/// A saved connection: structured settings, never secrets. The connection string is a view of
/// these fields (`ConnectionString`); passwords and client certificates live in the keychain under
/// (profile ID, `SecretKind`).
public struct ConnectionProfile: Identifiable, Hashable, Sendable {
    /// Stable identity: keychain items, the window registry and the store all key on it.
    public struct ID: Hashable, Codable, Sendable, CustomStringConvertible {
        public var rawValue: UUID

        public init(_ rawValue: UUID) {
            self.rawValue = rawValue
        }

        public init(from decoder: any Decoder) throws {
            rawValue = try decoder.singleValueContainer().decode(UUID.self)
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }

        public var description: String { rawValue.uuidString }
    }

    /// Bumped when a change can't be expressed as a new optional field. A newer version's
    /// profile fails to decode instead of being misread ("Saved by a newer version").
    public static let currentSchemaVersion = 1

    /// Used when `connectTimeoutMS` is nil.
    public static let defaultConnectTimeoutMS = 10_000
    /// Used when `serverSelectionTimeoutMS` is nil: how long an operation waits for a suitable
    /// server (a primary during an election, say) before it fails.
    public static let defaultServerSelectionTimeoutMS = 15_000
    /// Used when `maxConnections` is nil: the most connections the session opens to each server.
    public static let defaultMaxConnections = 10
    /// Sent to the server when `appName` is nil or empty.
    public static let defaultAppName = "PuggleDB"

    public var id: ID
    public var name: String
    public var color: ConnectionColor
    /// Blocks every write in the client itself, not only in the UI.
    public var isReadOnly: Bool
    public var endpoint: Endpoint
    public var auth: Authentication
    public var tls: TLSSettings
    /// The connection string's database: the sidebar's fallback when listing is denied,
    /// and the auth database when none is set.
    public var defaultDatabase: String?
    public var appName: String?
    /// Nil means `defaultConnectTimeoutMS`; 0 means no timeout.
    public var connectTimeoutMS: Int?
    /// How long to wait for a reply before closing the connection. Nil or 0 means no limit beyond
    /// each command's own `maxTimeMS`.
    public var socketTimeoutMS: Int?
    /// Nil means `defaultServerSelectionTimeoutMS`.
    public var serverSelectionTimeoutMS: Int?
    /// Nil means `defaultMaxConnections`.
    public var maxConnections: Int?
    /// Which replica set members answer reads.
    public var readPreference: ReadPreference
    /// The replica set to connect to (`replicaSet`); its members are discovered from the hosts.
    public var replicaSetName: String?
    /// True connects to the one host alone, whatever it is; false always discovers the
    /// deployment; nil discovers unless there's a single host and no replica set name.
    public var directConnection: Bool?
    /// Connection-string options PuggleDB doesn't act on, kept in order and shown as
    /// "Not supported".
    public var extraOptions: [ConnectionOption]
    public var transport: Transport
    /// The SSH tunnel's server, when `transport` is `.ssh`. Kept when the transport changes back, so switching it in
    /// the editor loses nothing.
    public var ssh: SSHSettings?
    /// A proxy to connect through, or nil for a direct connection.
    public var proxy: ProxySettings?
    /// Set from the injected clock when a connect succeeds; drives Last Connected and the
    /// recent-connections menu.
    public var lastConnectedAt: Date?

    public init(
        id: ID,
        name: String = "",
        color: ConnectionColor = .default,
        isReadOnly: Bool = false,
        endpoint: Endpoint = .hosts([HostAddress(host: "localhost")]),
        auth: Authentication = Authentication(),
        tls: TLSSettings = TLSSettings(),
        defaultDatabase: String? = nil,
        appName: String? = nil,
        connectTimeoutMS: Int? = nil,
        socketTimeoutMS: Int? = nil,
        serverSelectionTimeoutMS: Int? = nil,
        maxConnections: Int? = nil,
        readPreference: ReadPreference = .primary,
        replicaSetName: String? = nil,
        directConnection: Bool? = nil,
        extraOptions: [ConnectionOption] = [],
        transport: Transport = .direct,
        ssh: SSHSettings? = nil,
        proxy: ProxySettings? = nil,
        lastConnectedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.color = color
        self.isReadOnly = isReadOnly
        self.endpoint = endpoint
        self.auth = auth
        self.tls = tls
        self.defaultDatabase = defaultDatabase
        self.appName = appName
        self.connectTimeoutMS = connectTimeoutMS
        self.socketTimeoutMS = socketTimeoutMS
        self.serverSelectionTimeoutMS = serverSelectionTimeoutMS
        self.maxConnections = maxConnections
        self.readPreference = readPreference
        self.replicaSetName = replicaSetName
        self.directConnection = directConnection
        self.extraOptions = extraOptions
        self.transport = transport
        self.ssh = ssh
        self.proxy = proxy
        self.lastConnectedAt = lastConnectedAt
    }

    /// Whether connections go through an SSH tunnel.
    public var usesSSH: Bool { transport == .ssh && ssh != nil }

    /// TLS is on by default for SRV unless the profile says otherwise.
    public var usesTLS: Bool { tls.isEnabled ?? endpoint.isSRV }

    public var effectiveConnectTimeoutMS: Int { connectTimeoutMS ?? Self.defaultConnectTimeoutMS }
    public var effectiveMaxConnections: Int { maxConnections ?? Self.defaultMaxConnections }
    public var effectiveServerSelectionTimeoutMS: Int { serverSelectionTimeoutMS ?? Self.defaultServerSelectionTimeoutMS }

    /// A copy for Duplicate: a new identity, "<Name> Copy", and no connection history.
    /// The caller copies the secrets.
    public func duplicate(id newID: ID) -> ConnectionProfile {
        var copy = self
        copy.id = newID
        copy.name = name.isEmpty ? "Copy" : name + " Copy"
        copy.lastConnectedAt = nil
        return copy
    }
}

// MARK: Codable

extension ConnectionProfile: Codable {
    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, name, color, isReadOnly, endpoint, auth, tls, defaultDatabase, appName
        case connectTimeoutMS, socketTimeoutMS, serverSelectionTimeoutMS, maxConnections
        case readPreference, replicaSetName, directConnection
        case extraOptions, transport, ssh, proxy, lastConnectedAt
        /// Written before `readPreference` existed: true meant secondaryPreferred.
        case allowsSecondaryReads
    }

    /// Thrown for a profile written by a newer schema, so the store keeps it untouched.
    public struct NewerSchemaError: Error, Hashable, LocalizedError {
        public var schemaVersion: Int

        public var errorDescription: String? {
            "This connection was saved by a newer version of PuggleDB (schema \(schemaVersion))."
        }
    }

    /// Fields other than the identity decode with defaults, so older payloads keep loading as
    /// fields are added.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .schemaVersion)
        guard version <= Self.currentSchemaVersion else { throw NewerSchemaError(schemaVersion: version) }
        let readPreference: ReadPreference
        if let stored = try container.decodeIfPresent(ReadPreference.self, forKey: .readPreference) {
            readPreference = stored
        } else {
            let allowsSecondaryReads = try container.decodeIfPresent(Bool.self, forKey: .allowsSecondaryReads) ?? false
            readPreference = allowsSecondaryReads ? .secondaryPreferred : .primary
        }
        self.init(
            id: try container.decode(ID.self, forKey: .id),
            name: try container.decodeIfPresent(String.self, forKey: .name) ?? "",
            color: try container.decodeIfPresent(ConnectionColor.self, forKey: .color) ?? .graphite,
            isReadOnly: try container.decodeIfPresent(Bool.self, forKey: .isReadOnly) ?? false,
            endpoint: try container.decode(Endpoint.self, forKey: .endpoint),
            auth: try container.decodeIfPresent(Authentication.self, forKey: .auth) ?? Authentication(),
            tls: try container.decodeIfPresent(TLSSettings.self, forKey: .tls) ?? TLSSettings(),
            defaultDatabase: try container.decodeIfPresent(String.self, forKey: .defaultDatabase),
            appName: try container.decodeIfPresent(String.self, forKey: .appName),
            connectTimeoutMS: try container.decodeIfPresent(Int.self, forKey: .connectTimeoutMS),
            socketTimeoutMS: try container.decodeIfPresent(Int.self, forKey: .socketTimeoutMS),
            serverSelectionTimeoutMS: try container.decodeIfPresent(Int.self, forKey: .serverSelectionTimeoutMS),
            maxConnections: try container.decodeIfPresent(Int.self, forKey: .maxConnections),
            readPreference: readPreference,
            replicaSetName: try container.decodeIfPresent(String.self, forKey: .replicaSetName),
            directConnection: try container.decodeIfPresent(Bool.self, forKey: .directConnection),
            extraOptions: try container.decodeIfPresent([ConnectionOption].self, forKey: .extraOptions) ?? [],
            transport: try container.decodeIfPresent(Transport.self, forKey: .transport) ?? .direct,
            ssh: try container.decodeIfPresent(SSHSettings.self, forKey: .ssh),
            proxy: try container.decodeIfPresent(ProxySettings.self, forKey: .proxy),
            lastConnectedAt: try container.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
        )
        if !container.contains(.readPreference) {
            // Written before these options were settings of their own: an option such as
            // `replicaSet=rs0` was kept among the unsupported ones, and now becomes the setting.
            adoptExtraOptionsThatAreNowSettings()
        }
        adoptProxyOptions()
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentSchemaVersion, forKey: .schemaVersion)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(color, forKey: .color)
        try container.encode(isReadOnly, forKey: .isReadOnly)
        try container.encode(endpoint, forKey: .endpoint)
        try container.encode(auth, forKey: .auth)
        try container.encode(tls, forKey: .tls)
        try container.encodeIfPresent(defaultDatabase, forKey: .defaultDatabase)
        try container.encodeIfPresent(appName, forKey: .appName)
        try container.encodeIfPresent(connectTimeoutMS, forKey: .connectTimeoutMS)
        try container.encodeIfPresent(socketTimeoutMS, forKey: .socketTimeoutMS)
        try container.encodeIfPresent(serverSelectionTimeoutMS, forKey: .serverSelectionTimeoutMS)
        try container.encodeIfPresent(maxConnections, forKey: .maxConnections)
        try container.encode(readPreference, forKey: .readPreference)
        try container.encodeIfPresent(replicaSetName, forKey: .replicaSetName)
        try container.encodeIfPresent(directConnection, forKey: .directConnection)
        try container.encode(extraOptions, forKey: .extraOptions)
        try container.encode(transport, forKey: .transport)
        try container.encodeIfPresent(ssh, forKey: .ssh)
        try container.encodeIfPresent(proxy, forKey: .proxy)
        try container.encodeIfPresent(lastConnectedAt, forKey: .lastConnectedAt)
    }

    /// Moves options with a valid value out of `extraOptions` into the settings they now fill.
    /// The last one of a key wins, as in a connection string; an invalid value stays an extra.
    private mutating func adoptExtraOptionsThatAreNowSettings() {
        var kept: [ConnectionOption] = []
        for option in extraOptions {
            let value = option.value
            switch option.normalizedKey {
            case "readpreference":
                guard let mode = ReadPreference(connectionStringValue: value) else { kept.append(option); continue }
                readPreference = mode
            case "replicaset":
                guard !value.isEmpty else { kept.append(option); continue }
                replicaSetName = value
            case "directconnection":
                guard let flag = Self.flag(value) else { kept.append(option); continue }
                directConnection = flag
            case "tlsallowinvalidhostnames":
                guard let flag = Self.flag(value) else { kept.append(option); continue }
                tls.allowsInvalidHostnames = flag
            case "serverselectiontimeoutms":
                guard let number = Int(decimalDigits: value[...]), number >= 1, number <= Int(Int32.max) else { kept.append(option); continue }
                serverSelectionTimeoutMS = number
            case "sockettimeoutms":
                guard let number = Int(decimalDigits: value[...]), number <= Int(Int32.max) else { kept.append(option); continue }
                socketTimeoutMS = number
            default:
                kept.append(option)
            }
        }
        extraOptions = kept
    }

    /// Written before proxies were settings: `proxyHost=…` and its port and user name were kept among the
    /// unsupported options. Valid ones become the SOCKS5 proxy they describe; anything invalid stays as it was.
    private mutating func adoptProxyOptions() {
        guard proxy == nil, extraOptions.contains(where: { $0.normalizedKey == "proxyhost" }) else { return }
        let keys: Set<String> = ["proxyhost", "proxyport", "proxyusername"]
        var interpreter = ConnectionString.OptionInterpreter(components: ConnectionStringComponents(endpoint: endpoint))
        for option in extraOptions where keys.contains(option.normalizedKey) {
            guard (try? interpreter.apply(key: option.key, value: option.value)) != nil else { return }
        }
        guard let adopted = (try? interpreter.finish(username: nil))?.proxy else { return }
        proxy = adopted
        extraOptions.removeAll { keys.contains($0.normalizedKey) }
    }

    private static func flag(_ value: String) -> Bool? {
        switch value.lowercased() {
        case "true": true
        case "false": false
        default: nil
        }
    }
}
