import Foundation

/// What a Microsoft Entra ID sign-in asks of the app: to open the browser, to show a device code, and the application
/// (client) ID PuggleDB signs in as.
public struct SQLServerSignInHooks: Sendable {
    /// Opens Microsoft Entra ID's sign-in page in the browser after asking the person; returns false when they decline,
    /// and the sign-in then ends without connecting.
    public var openBrowser: @Sendable (URL) async -> Bool
    /// Shows a device code sign-in's instructions while it waits: Microsoft Entra ID's message, the page to open on
    /// another device, and the code to enter there.
    public var showDeviceCode: @Sendable (_ message: String, _ url: URL, _ code: String) async -> Void
    /// The application (client) ID PuggleDB's interactive and device code sign-ins use; nil when this copy of the app
    /// has none, and those sign-ins then say so.
    public var entraClientID: String?

    public init(openBrowser: @escaping @Sendable (URL) async -> Bool = { _ in false },
                showDeviceCode: @escaping @Sendable (_ message: String, _ url: URL, _ code: String) async -> Void = { _, _, _ in },
                entraClientID: String? = nil) {
        self.openBrowser = openBrowser
        self.showDeviceCode = showDeviceCode
        self.entraClientID = entraClientID
    }
}

/// PuggleDB's own SQL Server client: TDS 7.4 and 8.0 over Network.framework, with TLS, every sign-in in
/// `SQLServerAuthentication`, named instances, SSH tunnels and proxies. It's the app's `RelationalConnecting` for SQL
/// Server and Azure SQL Database connections.
public struct SQLServerConnector: RelationalConnecting {
    /// PuggleDB's version, for the server's view of the client.
    public let appVersion: String
    /// Checks SSH servers' host keys (the app's known hosts); without one, SSH connections are refused.
    public let sshHostKeys: (any SSHHostKeyVerifier)?
    /// What a Microsoft Entra ID sign-in asks of the app.
    public var signInHooks: SQLServerSignInHooks

    public init(appVersion: String, sshHostKeys: (any SSHHostKeyVerifier)? = nil, signInHooks: SQLServerSignInHooks = SQLServerSignInHooks()) {
        self.appVersion = appVersion
        self.sshHostKeys = sshHostKeys
        self.signInHooks = signInHooks
    }

    /// Connects with settings that may not be saved yet, reporting each step as it goes (`tunneling`, `resolving` a named
    /// instance, `connecting` with TLS, `authenticating`, `serverVersion`, `listingDatabases`), and disconnects. Throws
    /// the failing step's error after reporting it.
    public func test(_ profile: SQLServerProfile, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        fatalError("SQLServerConnector isn't built yet")
    }

    /// A live session. Throws `DatabaseError` with a sentence when the server can't be reached or refuses the sign-in,
    /// and the server's error for anything it refuses later.
    public func connect(_ profile: SQLServerProfile, secrets: ConnectionSecrets) async throws -> any SQLServerSession {
        fatalError("SQLServerConnector isn't built yet")
    }

    public func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        try await test(try Self.profile(of: saved), secrets: secrets, progress: progress)
    }

    public func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        try await connect(try Self.profile(of: saved), secrets: secrets)
    }

    /// A saved connection's SQL Server settings, or a sentence for one of another kind.
    private static func profile(of saved: SavedConnection) throws -> SQLServerProfile {
        guard let profile = saved.sqlServer else {
            throw DatabaseError.configuration(message: "“\(saved.displayName)” isn’t a SQL Server or Azure SQL Database connection.")
        }
        return profile
    }
}
