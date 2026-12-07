import Foundation

/// Connects to Snowflake accounts: tests a connection's settings, or signs in a session for a window. Sign-ins that need
/// the person (a passcode, a push to approve, the browser) go through `interaction`; without one they fail with a
/// sentence saying so. Through an SSH tunnel, every request goes over the tunnel (see `SnowflakeSSHFront`), and the
/// profile's proxy, when it has one, carries the SSH connection.
public struct SnowflakeConnector: RelationalConnecting {
    /// What a sign-in asks of the person; nil where nobody can answer (a task running on a schedule).
    public let interaction: (any SnowflakeSignInInteraction)?
    /// How a console's PUT and GET ask the person for files; nil where nobody can be asked.
    public let files: (any SnowflakeFileAccess)?
    /// Checks SSH servers' host keys (the app’s known hosts); without one, connections through an SSH tunnel are refused.
    public let sshHostKeys: (any SSHHostKeyVerifier)?
    /// Opens the byte stream to an SSH server: TCP through Network.framework (with PuggleDB’s own SOCKS5 handshake for
    /// a proxy), or an in-process server in tests.
    var sshStreamOpener: SSHTunnel.StreamOpener = SSHTunnel.networkStreamsWithOwnSOCKS
    /// The SSH algorithms offered; tests narrow them.
    var sshAlgorithms = SSHAlgorithmPreferences()
    /// How long the SSH tunnel's front waits; tests shorten it.
    var sshFrontLimits = SnowflakeSSHFront.Limits()

    public init(interaction: (any SnowflakeSignInInteraction)? = nil, files: (any SnowflakeFileAccess)? = nil,
                sshHostKeys: (any SSHHostKeyVerifier)? = nil) {
        self.interaction = interaction
        self.files = files
        self.sshHostKeys = sshHostKeys
    }

    /// Signs in with settings that may not be saved yet, reporting each step (`tunneling` with SSH, `connecting`,
    /// `authenticating`, `serverVersion`, `listingDatabases`), and signs out. Throws the failing step's error after
    /// reporting it; cancelling the task stops it.
    public func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        try await test(try Self.profile(of: saved), secrets: secrets, progress: progress)
    }

    /// Test Connection for a profile: see `test(_:secrets:progress:)`.
    public func test(_ profile: SnowflakeProfile, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        let steps = StepReporter(progress)
        let session = try await establish(profile, secrets: secrets, steps: steps, probes: true)
        do {
            steps.running(.listingDatabases, "Listing the databases…")
            let databases = try await session.databases()
            steps.succeeded(.listingDatabases, databases.count == 1 ? "Found 1 database." : "Found \(databases.count) databases.")
            let tlsVersion = session.tlsVersion
            await session.disconnect()
            return RelationalTestResult(serverDescription: session.serverDescription, tlsVersion: tlsVersion, databases: databases.map(\.name))
        } catch {
            let mapped: any Error = Task.isCancelled ? CancellationError() : error
            steps.failCurrent(mapped)
            await session.disconnect()
            throw mapped
        }
    }

    public func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        try await open(try Self.profile(of: saved), secrets: secrets)
    }

    /// A signed-in session for a profile, as a `SnowflakeSession`. Throws `SnowflakeError` with a sentence when Snowflake
    /// can't be reached or refuses the sign-in; cancelling the task stops it.
    public func open(_ profile: SnowflakeProfile, secrets: ConnectionSecrets) async throws -> any SnowflakeSession {
        try await establish(profile, secrets: secrets, steps: StepReporter(nil), probes: false)
    }

    /// Reaches the account, signs in and reads Snowflake's version: Test Connection's steps up to the database list.
    /// `probes` reaches the account before signing in, so a failure to reach it is told from a refused sign-in.
    func establish(_ profile: SnowflakeProfile, secrets: ConnectionSecrets, steps: StepReporter, probes: Bool) async throws -> SnowflakeClientSession {
        let http: SnowflakeHTTPClient
        do {
            http = try await client(for: profile, secrets: secrets, steps: steps)
        } catch {
            let mapped: any Error = Task.isCancelled ? CancellationError() : error
            steps.failCurrent(mapped)
            throw mapped
        }
        do {
            let host = profile.serverDescription
            if probes {
                steps.running(.connecting, "Connecting to \(host)…")
                _ = try await http.send(SnowflakeHTTPRequest(method: "GET", path: "/", timeout: TimeInterval(max(profile.loginTimeoutSeconds, 5))))
                let tls = http.lastTLSVersion.value.map { " with " + $0 } ?? (profile.usesTLS ? "" : " over plain HTTP")
                let way = http.front.map { " through the SSH tunnel to \($0.serverName)" } ?? profile.proxy.map { " through the proxy at \($0.host)" } ?? ""
                steps.succeeded(.connecting, "Reached \(host)\(tls)\(way).")
            }
            let signIn = SnowflakeSignIn(profile: profile, secrets: secrets, interaction: interaction)
            steps.running(.authenticating, "Signing in as \(profile.user.isEmpty ? "the token’s user" : profile.user) (\(profile.authentication.displayName))…")
            let refusal: (@Sendable (String) -> String?)? = profile.isReadOnly ? { @Sendable sql in SnowflakeDialect().readOnlyRefusal(sql) } : nil
            let opener = SnowflakeSessionOpener(signIn: signIn, http: http, readOnlyRefusal: refusal,
                                                files: files.map { SnowflakeBoundFileAccess(access: $0, context: signIn.context) })
            let first = try await opener.open()
            let context = first.currentContext
            var signedIn = "Signed in as \(profile.user.isEmpty ? "the token’s user" : profile.user)"
            if !context.role.isEmpty { signedIn += " with the role \(context.role)" }
            signedIn += context.warehouse.isEmpty ? "; no warehouse is in use, so queries that need one won’t run until one is chosen." : ", using the warehouse \(context.warehouse)."
            steps.succeeded(.authenticating, signedIn)
            steps.running(.serverVersion, "Asking for Snowflake’s version…")
            var version = first.serverVersion
            if version.isEmpty, let result = try? await first.query("SELECT CURRENT_VERSION()"), let value = result.rows.first?.first ?? nil {
                version = value
            }
            let session = SnowflakeClientSession(profile: profile, opener: opener, first: first, serverVersion: version)
            steps.succeeded(.serverVersion, session.serverDescription + ".")
            return session
        } catch {
            http.invalidate()
            let mapped: any Error = Task.isCancelled ? CancellationError() : error
            steps.failCurrent(mapped)
            throw mapped
        }
    }

    /// The HTTP client for a profile: through its SSH tunnel (opened here, Test Connection's first step), or its proxy,
    /// or neither. The settings are checked before the tunnel opens.
    func client(for profile: SnowflakeProfile, secrets: ConnectionSecrets, steps: StepReporter) async throws -> SnowflakeHTTPClient {
        guard profile.transport == .ssh else {
            steps.skipped(.tunneling, "Not needed: this connection doesn’t use SSH.")
            return try SnowflakeHTTPClient(profile: profile, secrets: secrets, proxy: Self.route(profile, secrets: secrets))
        }
        _ = try SnowflakeHTTPClient.address(of: profile)
        guard let ssh = profile.ssh else {
            steps.running(.tunneling, "Opening the SSH tunnel…")
            throw SnowflakeError.configuration("Enter the SSH server to connect through, or turn the SSH tunnel off.")
        }
        steps.running(.tunneling, "Connecting to \(HostAddress(host: ssh.host, port: ssh.port).displayString)…")
        let proxy = try profile.proxy.map { settings throws(DatabaseError) in try ProxyOptions(settings: settings, secrets: secrets) }
        let tunnel = try await SSHTunnel.open(ssh, secrets: secrets, proxy: proxy, hostKeys: sshHostKeys,
                                              connectTimeout: .seconds(max(profile.loginTimeoutSeconds, 5)), appVersion: SnowflakeClientInfo.appVersion,
                                              algorithms: sshAlgorithms, openStream: sshStreamOpener)
        let front: SnowflakeSSHFront
        do {
            front = try await SnowflakeSSHFront.start(tunnel: tunnel, limits: sshFrontLimits)
        } catch {
            await tunnel.close()
            throw error
        }
        steps.succeeded(.tunneling, "Signed in to \(tunnel.host) as \(tunnel.username), host key \(tunnel.hostKey.fingerprint).")
        do {
            return try SnowflakeHTTPClient(profile: profile, secrets: secrets, front: front)
        } catch {
            await front.stop()
            throw error
        }
    }

    /// The way the profile's requests go without SSH: its proxy (SOCKS5 or HTTP CONNECT) or none.
    static func route(_ profile: SnowflakeProfile, secrets: ConnectionSecrets) -> SnowflakeProxyRoute? {
        guard let proxy = profile.proxy, !proxy.host.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return SnowflakeProxyRoute(kind: proxy.kind == .socks5 ? .socks5 : .httpConnect, host: proxy.host.trimmingCharacters(in: .whitespaces),
                                   port: proxy.port, username: proxy.username.isEmpty ? nil : proxy.username, password: secrets.proxyPassword)
    }

    private static func profile(of saved: SavedConnection) throws -> SnowflakeProfile {
        guard let profile = saved.snowflake else {
            throw SnowflakeError.configuration("This connection isn’t a Snowflake connection.")
        }
        return profile
    }
}

/// OAuth access tokens pasted for Snowflake connections, kept in memory for this run of PuggleDB and never written
/// anywhere. Connections that sign in with `.oauthAccessToken` send the one pasted for them.
public enum SnowflakeAccessTokens {
    /// Keeps a pasted access token for a connection until PuggleDB quits; nil or an empty token forgets it.
    public static func setPastedToken(_ token: String?, for connection: SnowflakeProfile.ID) {
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        pasted.withLock { tokens in
            tokens[connection] = trimmed.isEmpty ? nil : trimmed
        }
    }

    /// Whether a connection has a pasted token this run.
    public static func hasPastedToken(for connection: SnowflakeProfile.ID) -> Bool {
        pasted.value[connection] != nil
    }

    /// Forgets a connection's pasted token.
    public static func forget(_ connection: SnowflakeProfile.ID) {
        pasted.withLock { _ = $0.removeValue(forKey: connection) }
    }

    /// Forgets every pasted token.
    public static func forgetAll() {
        pasted.withLock { $0 = [:] }
    }

    static func pastedToken(for connection: SnowflakeProfile.ID) -> String? {
        pasted.value[connection]
    }

    private static let pasted = LockedValue<[SnowflakeProfile.ID: String]>([:])
}
