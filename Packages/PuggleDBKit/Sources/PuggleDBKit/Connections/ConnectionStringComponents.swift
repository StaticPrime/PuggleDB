/// What a connection string can express: the URI half of a `ConnectionProfile`, plus the
/// password a pasted string may carry. The password goes to the keychain, never the profile.
public struct ConnectionStringComponents: Hashable, Sendable {
    public var endpoint: Endpoint
    public var auth: Authentication
    public var password: String?
    /// `tls` / `ssl`; nil when the string doesn't say (SRV then defaults to on).
    public var isTLSEnabled: Bool?
    public var allowsInvalidCertificates: Bool
    /// `tlsAllowInvalidHostnames`.
    public var allowsInvalidHostnames: Bool
    public var defaultDatabase: String?
    public var appName: String?
    public var connectTimeoutMS: Int?
    public var socketTimeoutMS: Int?
    public var serverSelectionTimeoutMS: Int?
    public var maxConnections: Int?
    /// `readPreference`; primary, the default, is left out of the string.
    public var readPreference: ReadPreference
    /// `replicaSet`.
    public var replicaSetName: String?
    /// `directConnection`; nil when the string doesn't say.
    public var directConnection: Bool?
    /// `proxyHost`, `proxyPort` and `proxyUsername`: a SOCKS5 proxy. The proxy's password is never in the string.
    public var proxy: ProxySettings?
    public var extraOptions: [ConnectionOption]

    public init(
        endpoint: Endpoint,
        auth: Authentication = Authentication(),
        password: String? = nil,
        isTLSEnabled: Bool? = nil,
        allowsInvalidCertificates: Bool = false,
        allowsInvalidHostnames: Bool = false,
        defaultDatabase: String? = nil,
        appName: String? = nil,
        connectTimeoutMS: Int? = nil,
        socketTimeoutMS: Int? = nil,
        serverSelectionTimeoutMS: Int? = nil,
        maxConnections: Int? = nil,
        readPreference: ReadPreference = .primary,
        replicaSetName: String? = nil,
        directConnection: Bool? = nil,
        proxy: ProxySettings? = nil,
        extraOptions: [ConnectionOption] = []
    ) {
        self.endpoint = endpoint
        self.auth = auth
        self.password = password
        self.isTLSEnabled = isTLSEnabled
        self.allowsInvalidCertificates = allowsInvalidCertificates
        self.allowsInvalidHostnames = allowsInvalidHostnames
        self.defaultDatabase = defaultDatabase
        self.appName = appName
        self.connectTimeoutMS = connectTimeoutMS
        self.socketTimeoutMS = socketTimeoutMS
        self.serverSelectionTimeoutMS = serverSelectionTimeoutMS
        self.maxConnections = maxConnections
        self.readPreference = readPreference
        self.replicaSetName = replicaSetName
        self.directConnection = directConnection
        self.proxy = proxy
        self.extraOptions = extraOptions
    }
}

extension ConnectionProfile {
    /// The profile's connection-string half. `password` is always nil: the string never shows it.
    public var connectionStringComponents: ConnectionStringComponents {
        ConnectionStringComponents(
            endpoint: endpoint,
            auth: auth,
            isTLSEnabled: tls.isEnabled,
            allowsInvalidCertificates: tls.allowsInvalidCertificates,
            allowsInvalidHostnames: tls.allowsInvalidHostnames,
            defaultDatabase: defaultDatabase,
            appName: appName,
            connectTimeoutMS: connectTimeoutMS,
            socketTimeoutMS: socketTimeoutMS,
            serverSelectionTimeoutMS: serverSelectionTimeoutMS,
            maxConnections: maxConnections,
            readPreference: readPreference,
            replicaSetName: replicaSetName,
            directConnection: directConnection,
            // An HTTP proxy can't be written in a connection string; only SOCKS5 has options there.
            proxy: proxy?.kind == .socks5 ? proxy : nil,
            extraOptions: extraOptions
        )
    }

    /// Fills the form from a parsed string. Name, color, read-only, the CA certificate, the
    /// client certificate setting, OIDC's allowed hosts, the SSH tunnel, an HTTP proxy and history
    /// aren't in a connection string, so they stay; the caller handles the password.
    public mutating func apply(_ components: ConnectionStringComponents) {
        endpoint = components.endpoint
        let kept = auth.propertiesOutsideConnectionStrings
        auth = components.auth
        auth.properties.merge(kept) { parsed, _ in parsed }
        tls.isEnabled = components.isTLSEnabled
        tls.allowsInvalidCertificates = components.allowsInvalidCertificates
        tls.allowsInvalidHostnames = components.allowsInvalidHostnames
        defaultDatabase = components.defaultDatabase
        appName = components.appName
        connectTimeoutMS = components.connectTimeoutMS
        socketTimeoutMS = components.socketTimeoutMS
        serverSelectionTimeoutMS = components.serverSelectionTimeoutMS
        maxConnections = components.maxConnections
        readPreference = components.readPreference
        replicaSetName = components.replicaSetName
        directConnection = components.directConnection
        if components.proxy != nil || proxy?.kind == .socks5 {
            proxy = components.proxy
        }
        extraOptions = components.extraOptions
    }
}

/// Printing or dumping components never shows the password.
extension ConnectionStringComponents: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        var copy = self
        copy.password = password.map { _ in ConnectionString.redactionMark }
        return "ConnectionStringComponents(\(ConnectionString.format(copy)), password: \(copy.password ?? "none"))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror { Mirror(self, children: ["description": description]) }
}

extension ConnectionStringComponents {
    /// The string may hold a username and password with the `@host` missing:
    /// `mongodb://admin:12345/db` reads as host `admin`, port `12345`, so a numeric password would
    /// be saved as a port. True for a single host with no dot (not `localhost` or an IPv6 address),
    /// an explicit port and no username. A warning only: `mongo:27017` in a container network is
    /// a real host, so the string is never refused.
    public var hostMayBeCredentials: Bool {
        guard case .hosts(let hosts) = endpoint, hosts.count == 1, let host = hosts.first else { return false }
        return host.port != nil
            && auth.username.isEmpty
            && !host.host.contains(".")
            && !host.host.contains(":")
            && host.host.lowercased() != "localhost"
    }
}
