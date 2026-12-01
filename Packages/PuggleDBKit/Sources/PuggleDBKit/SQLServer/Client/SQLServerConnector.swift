import Foundation

/// What a Microsoft Entra ID sign-in asks of the app: to open the browser, to show a device code, and the application
/// (client) ID PuggleDB signs in as.
public struct SQLServerSignInHooks: Sendable {
    /// Opens Microsoft Entra ID’s sign-in page in the browser after asking the person; returns false when they decline,
    /// and the sign-in then ends without connecting.
    public var openBrowser: @Sendable (URL) async -> Bool
    /// Shows a device code sign-in’s instructions while it waits: Microsoft Entra ID’s message, the page to open on
    /// another device, and the code to enter there.
    public var showDeviceCode: @Sendable (_ message: String, _ url: URL, _ code: String) async -> Void
    /// The application (client) ID PuggleDB’s interactive and device code sign-ins use; nil when this copy of the app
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

/// PuggleDB’s own SQL Server client: TDS 7.4 and 8.0 over Network.framework, with TLS, every sign-in in
/// `SQLServerAuthentication`, named instances, SSH tunnels and proxies. It’s the app’s `RelationalConnecting` for SQL
/// Server and Azure SQL Database connections.
///
/// - Encryption follows the profile: Mandatory encrypts everything after PRELOGIN and checks the certificate unless
///   the profile trusts it; Optional encrypts whenever the server can, checking the certificate only when the server
///   forces encryption (login-only encryption isn’t possible here, so it asks for full encryption instead); Strict
///   starts TLS first (TDS 8.0) and always checks. A pinned certificate replaces the chain and name checks; a CA
///   certificate replaces the Mac’s authorities; the host name in the certificate replaces the host in the name check.
/// - Each connection starts with SQL Server’s interactive SET options (`SQLServerSessionOptions()`), and every
///   connection signs in to its own database, so Azure SQL Database works without `USE`.
/// - A refused sign-in throws `DatabaseError.configuration` with a sentence; an unreachable or busy server throws
///   `DatabaseError.connection`.
public struct SQLServerConnector: RelationalConnecting {
    /// PuggleDB’s version, for the server’s view of the client.
    public let appVersion: String
    /// Checks SSH servers' host keys (the app’s known hosts); without one, SSH connections are refused.
    public let sshHostKeys: (any SSHHostKeyVerifier)?
    /// What a Microsoft Entra ID sign-in asks of the app.
    public var signInHooks: SQLServerSignInHooks
    /// A read-only profile’s check of each batch before it’s sent; tests replace it.
    var readOnlyRefusal: @Sendable (String) -> String? = { SQLServerStatementSafety.refusal(forBatch: $0) }
    /// Opens the byte stream to an SSH server: TCP through Network.framework, or an in-process server in tests.
    var sshStreamOpener: SSHTunnel.StreamOpener = SSHTunnel.networkStreams
    /// The SSH algorithms offered; tests narrow them.
    var sshAlgorithms = SSHAlgorithmPreferences()
    /// Pooled connections per database, and how long an idle one is kept; tests shorten them.
    var poolSize = TDSClientSession.poolSize
    var idleLimit = TDSClientSession.idleLimit
    var sweepInterval = TDSClientSession.sweepInterval

    public init(appVersion: String, sshHostKeys: (any SSHHostKeyVerifier)? = nil, signInHooks: SQLServerSignInHooks = SQLServerSignInHooks()) {
        self.appVersion = appVersion
        self.sshHostKeys = sshHostKeys
        self.signInHooks = signInHooks
    }

    /// Connects with settings that may not be saved yet, reporting each step as it goes (`tunneling`, `resolving` a named
    /// instance, `connecting` with TLS, `authenticating`, `serverVersion`, `listingDatabases`), and disconnects. Throws
    /// the failing step’s error after reporting it.
    public func test(_ profile: SQLServerProfile, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        let steps = StepReporter(progress)
        let session = try await establish(profile, secrets: secrets, steps: steps)
        do {
            steps.running(.listingDatabases, "Listing the databases…")
            let databases = try await session.databases()
            steps.succeeded(.listingDatabases, databases.count == 1 ? "Found 1 database." : "Found \(databases.count) databases.")
            await session.disconnect()
            return RelationalTestResult(serverDescription: session.serverDescription, tlsVersion: session.tlsVersion, databases: databases.map(\.name))
        } catch {
            let mapped: any Error = Task.isCancelled ? CancellationError() : error
            steps.failCurrent(mapped)
            await session.disconnect()
            throw mapped
        }
    }

    /// A live session. Throws `DatabaseError` with a sentence when the server can’t be reached or refuses the sign-in,
    /// and the server’s error for anything it refuses later.
    public func connect(_ profile: SQLServerProfile, secrets: ConnectionSecrets) async throws -> any SQLServerSession {
        try await establish(profile, secrets: secrets, steps: StepReporter(nil))
    }

    public func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        try await test(try Self.profile(of: saved), secrets: secrets, progress: progress)
    }

    public func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        try await connect(try Self.profile(of: saved), secrets: secrets)
    }

    /// A saved connection’s SQL Server settings, or a sentence for one of another kind.
    private static func profile(of saved: SavedConnection) throws -> SQLServerProfile {
        guard let profile = saved.sqlServer else {
            throw DatabaseError.configuration(message: "“\(saved.displayName)” isn’t a SQL Server or Azure SQL Database connection.")
        }
        return profile
    }
}

extension SQLServerConnector {
    /// Opens the tunnel, signs in and reads the server’s facts: Test Connection’s steps up to the database list.
    func establish(_ profile: SQLServerProfile, secrets: ConnectionSecrets, steps: StepReporter) async throws -> TDSClientSession {
        var tunnel: SSHTunnel?
        do {
            if profile.usesSSH, let ssh = profile.ssh {
                tunnel = try await openTunnel(ssh, profile: profile, secrets: secrets, steps: steps)
            } else if profile.transport == .ssh {
                steps.running(.tunneling, "Opening the SSH tunnel…")
                throw DatabaseError.configuration(message: "Enter the SSH server to connect through, or turn the SSH tunnel off.")
            } else {
                steps.skipped(.tunneling, "Not needed: the connection doesn’t use an SSH tunnel.")
            }
            let factory: TDSConnectionFactory
            do {
                factory = try makeFactory(profile, secrets: secrets, tunnel: tunnel)
            } catch {
                // Settings that can't work fail the connecting step, before anything is sent.
                steps.running(.connecting, "Connecting to \(profile.serverDescription)…")
                throw error
            }
            steps.skipped(.resolving, "Not needed: the connection names its port.")
            steps.running(.connecting, "Connecting to \(factory.place)…")
            let user = factory.login.userName
            let openSteps = TDSOpenSteps(
                connected: { place, tlsVersion in
                    steps.succeeded(.connecting, "Connected to \(place)" + (tlsVersion.map { " with \($0)" } ?? " without encryption") + ".")
                },
                signingIn: { steps.running(.authenticating, "Signing in as \(user)…") },
                signedIn: { steps.succeeded(.authenticating, "Signed in as \(user).") }
            )
            let first = try await factory.open(database: profile.database.isEmpty ? nil : profile.database, steps: openSteps)
            steps.skipped(.discovering, "Not needed: a SQL Server connection works with one server.")
            steps.running(.serverVersion, "Asking for the server’s version…")
            let server: SQLServerServerInfo
            do {
                server = try await TDSClientSession.serverInfo(first, profile: profile)
            } catch {
                await first.close()
                throw error
            }
            steps.succeeded(.serverVersion, server.serverDescription + ".")
            let session = TDSClientSession(
                profile: profile, server: server, first: first, factory: factory, tunnel: tunnel, poolSize: poolSize, idleLimit: idleLimit,
                sweepInterval: sweepInterval
            )
            await session.adopt(first)
            return session
        } catch {
            await tunnel?.close()
            let mapped: any Error = Task.isCancelled ? CancellationError() : error
            steps.failCurrent(mapped)
            throw mapped
        }
    }

    /// Test Connection’s first step: the SSH server, its host key and the sign-in, through the proxy when there is one.
    private func openTunnel(_ ssh: SSHSettings, profile: SQLServerProfile, secrets: ConnectionSecrets, steps: StepReporter) async throws -> SSHTunnel {
        steps.running(.tunneling, "Connecting to \(HostAddress(host: ssh.host, port: ssh.port).displayString)…")
        let proxy = try profile.proxy.map { settings throws(DatabaseError) in try ProxyOptions(settings: settings, secrets: secrets) }
        let tunnel = try await SSHTunnel.open(
            ssh, secrets: secrets, proxy: proxy, hostKeys: sshHostKeys, connectTimeout: Self.connectTimeout(profile), appVersion: appVersion,
            algorithms: sshAlgorithms, openStream: sshStreamOpener
        )
        steps.succeeded(.tunneling, "Signed in to \(tunnel.host) as \(tunnel.username), host key \(tunnel.hostKey.fingerprint).")
        return tunnel
    }

    /// Seconds to wait for each connection: 15 by default, none for 0, at least 2.
    static func connectTimeout(_ profile: SQLServerProfile) -> Duration? {
        guard let seconds = profile.connectTimeoutSeconds else { return .seconds(15) }
        return seconds <= 0 ? nil : .seconds(max(seconds, 2))
    }

    /// A statement’s time limit when its run doesn’t give one; none for nil or 0.
    static func commandTimeout(_ profile: SQLServerProfile) -> Duration? {
        guard let seconds = profile.commandTimeoutSeconds, seconds > 0 else { return nil }
        return .seconds(seconds)
    }

    /// Everything a session’s connections are opened with, checked before anything is sent.
    func makeFactory(_ profile: SQLServerProfile, secrets: ConnectionSecrets, tunnel: SSHTunnel?) throws -> TDSConnectionFactory {
        var host = profile.host.trimmingCharacters(in: .whitespaces)
        if host.lowercased().hasPrefix("tcp:") { host = String(host.dropFirst(4)).trimmingCharacters(in: .whitespaces) }
        guard !host.isEmpty else { throw DatabaseError.configuration(message: "Enter the server’s host name.") }
        let instance = profile.instanceName.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0.trimmingCharacters(in: .whitespaces) }
        if instance != nil, profile.port == nil {
            throw DatabaseError.configuration(
                message: "PuggleDB can’t look up the named instance \(instance ?? "") through the SQL Server Browser yet. Enter the instance’s port instead."
            )
        }
        let port = profile.port ?? SQLServerProfile.defaultPort
        guard case .sqlLogin(let user) = profile.authentication else {
            throw DatabaseError.configuration(message: "PuggleDB can’t sign in with \(profile.authentication.displayName) yet. Use a SQL Server login.")
        }
        let userName = user.trimmingCharacters(in: .whitespaces)
        guard !userName.isEmpty else { throw DatabaseError.configuration(message: "Enter the login’s user name.") }
        let plan = try TDSTLSPlan(profile: profile)
        let proxy = profile.usesSSH ? nil : try profile.proxy.map { settings throws(DatabaseError) in try ProxyOptions(settings: settings, secrets: secrets) }
        var login = TDSLogin.Request()
        login.hostName = TDSLogin.hostName
        login.userName = userName
        login.password = secrets.password ?? ""
        login.applicationName = profile.applicationName.trimmingCharacters(in: .whitespaces).isEmpty ? "PuggleDB" : profile.applicationName
        login.serverName = host + (instance.map { "\\" + $0 } ?? "")
        login.readOnlyIntent = profile.applicationIntent == .readOnly
        login.features = TDSLogin.standardFeatures(readOnlyIntent: login.readOnlyIntent)
        login.packetSize = profile.packetSize ?? 8_000
        return TDSConnectionFactory(
            profile: profile, host: host, port: port, plan: plan, streams: TDSStreamOpener(proxy: proxy, tunnel: tunnel), login: login,
            connectTimeout: Self.connectTimeout(profile), commandTimeout: Self.commandTimeout(profile), readOnlyRefusal: profile.isReadOnly ? readOnlyRefusal : nil
        )
    }
}
