import Foundation
import Security

/// What a connection is doing while it connects, for the connecting sheet and the explorer’s status line.
public enum MySQLConnectProgress: Hashable, Sendable {
    /// Reading the user name and password from AWS Secrets Manager.
    case readingSecret
    /// Making the IAM token that signs in in place of a password.
    case makingToken
    /// Looking up the host’s addresses.
    case resolving(host: String)
    /// Connecting to an address.
    case connecting(host: String, port: Int)
    /// A serverless instance that was paused is waking up: the connection waits (15 to 45 seconds, longer after a day
    /// asleep) up to a limit, and says so rather than failing.
    case waitingForServer(elapsed: Duration)
    /// Starting TLS.
    case securing
    /// Signing in as an account.
    case signingIn(user: String)
    /// Connected and signed in.
    case ready

    /// What the connecting sheet says: "Waking the database up (20 seconds so far)…".
    public var sentence: String {
        switch self {
        case .readingSecret: "Reading the user name and password from AWS Secrets Manager…"
        case .makingToken: "Making an IAM sign-in token…"
        case .resolving(let host): "Looking up \(host)…"
        case .connecting(let host, let port): "Connecting to \(host.contains(":") ? "[\(host)]" : host):\(port)…"
        case .waitingForServer(let elapsed): "Waking the database up (\(elapsed.wholeSecondsText) so far)…"
        case .securing: "Securing the connection…"
        case .signingIn(let user): "Signing in as \(user)…"
        case .ready: "Connected."
        }
    }
}

/// PuggleDB’s own MySQL client: the MySQL protocol over Network.framework, with TLS, `caching_sha2_password`,
/// `mysql_native_password` and IAM tokens (`mysql_clear_password`, only over TLS), AWS Secrets Manager, SSH tunnels and
/// proxies, for MySQL 8.0 and later (8.4, 9.7, 26.10…) and Amazon Aurora MySQL 3 and 8.4. It’s the app’s
/// `RelationalConnecting` for Amazon Aurora MySQL and MySQL connections.
///
/// - MariaDB and servers older than MySQL 8.0 are refused right after their greeting, before signing in, with a
///   sentence (`MySQLServerSupport`): Test Connection’s Connecting step fails with it.
/// - A paused serverless instance is waited for (`MySQLConnectProgress.waitingForServer`) rather than given up on.
/// - After a failover (a lost connection, or a write refused as read-only on what should be the writer;
///   `AuroraFailover`), connections are opened again to the cluster’s writer.
/// - A refused sign-in throws `DatabaseError.configuration` with a sentence; an unreachable or busy server throws
///   `DatabaseError.connection`.
/// - An account whose password has expired is refused with `MySQLPasswordExpired`; `changeExpiredPassword` and
///   `connect(_:secrets:changingPasswordTo:)` give it a new one.
public struct MySQLConnector: RelationalConnecting {
    /// PuggleDB’s version, sent with the connection attributes.
    public let appVersion: String
    /// Checks SSH servers' host keys (the app’s known hosts); without one, SSH connections are refused.
    public let sshHostKeys: (any SSHHostKeyVerifier)?
    /// A read-only profile’s check of each statement before it’s sent, given the session’s `sql_mode`; tests replace it.
    var readOnlyRefusal: @Sendable (_ sql: String, _ sqlMode: String) -> String? = { MySQLStatementSafety.refusal(forStatement: $0, sqlMode: $1) }
    /// The same check on MariaDB connections, whose server runs the text of `/*M!` comments as statements.
    var mariaDBReadOnlyRefusal: @Sendable (_ sql: String, _ sqlMode: String) -> String? = {
        MySQLStatementSafety.refusal(forStatement: $0, sqlMode: $1, isMariaDB: true)
    }
    /// Opens the byte stream to an SSH server: TCP through Network.framework (with PuggleDB’s own SOCKS5 handshake,
    /// which keeps the server’s version line), or an in-process server in tests.
    var sshStreamOpener: SSHTunnel.StreamOpener = SSHTunnel.networkStreamsWithOwnSOCKS
    /// The SSH algorithms offered; tests narrow them.
    var sshAlgorithms = SSHAlgorithmPreferences()
    /// The newest TLS version offered; nil for the newest the Mac has. Tests set TLS 1.2 to try it against servers that
    /// also offer 1.3.
    var tlsMaximumVersion: tls_protocol_version_t?
    /// Pooled connections per database, and how long an idle one is kept (and how often they’re looked at); tests and
    /// the app’s self-tests shorten them (a serverless instance pauses only once every connection has closed).
    var poolSize = MySQLClientSession.poolSize
    public var idleLimit = MySQLClientSession.idleLimit
    public var sweepInterval = MySQLClientSession.sweepInterval
    /// How long an Aurora connection waits for a paused serverless instance’s greeting; tests shorten it.
    var wakeUpLimit = MySQLConnector.defaultWakeUpLimit
    /// Reads AWS Secrets Manager’s secrets; tests replace it.
    var readSecret: @Sendable (String, String, AWSCredentials) async throws -> RDSSecret = { id, region, credentials in
        try await AWSSecretsManager().secret(id, region: region, credentials: credentials)
    }
    /// Looks up a host’s addresses on this Mac within a time limit (`MySQLHostLookup`); tests replace it.
    var hostLookup: @Sendable (String, Duration?) async throws -> [String] = { host, limit in
        try await MySQLHostLookup.addresses(of: host, within: limit)
    }
    /// Where `.environment` AWS keys come from; tests replace it.
    var environment: @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment }

    /// How long an Aurora connection waits for the server’s greeting: a paused serverless instance holds it while it
    /// wakes, usually 15 seconds and 30 or more after a day asleep.
    public static let defaultWakeUpLimit = Duration.seconds(90)

    public init(appVersion: String, sshHostKeys: (any SSHHostKeyVerifier)? = nil) {
        self.appVersion = appVersion
        self.sshHostKeys = sshHostKeys
    }

    /// Connects with settings that may not be saved yet, reporting each step as it goes (`tunneling`, the AWS steps
    /// `awsCredentials`, `awsSecret` and `iamToken` when the sign-in needs them, `resolving` when this Mac looks the host
    /// up, `connecting` with TLS,
    /// `authenticating`, `serverVersion`, `listingDatabases`; steps that don’t apply are skipped), and disconnects.
    /// Throws the failing step’s error after reporting it.
    public func test(_ profile: MySQLProfile, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        let steps = StepReporter(progress)
        // A paused serverless instance waking up: the connecting step says how long it has waited, every second.
        let session = try await establish(profile, secrets: secrets, steps: steps, progress: { step in
            if case .waitingForServer = step { steps.running(.connecting, step.sentence) }
        })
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

    /// A live session, reporting what it’s doing to `progress`. Throws `DatabaseError` with a sentence when the server
    /// can’t be reached or refuses the sign-in (or AWS refuses the keys), `MySQLPasswordExpired` when the account’s
    /// password has expired, and the server’s error for anything it refuses later.
    public func connect(_ profile: MySQLProfile, secrets: ConnectionSecrets, progress: (@Sendable (MySQLConnectProgress) -> Void)? = nil) async throws
        -> any MySQLSession {
        try await establish(profile, secrets: secrets, steps: StepReporter(nil), progress: progress)
    }

    public func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        try await test(try Self.profile(of: saved), secrets: secrets, progress: progress)
    }

    public func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        try await connect(try Self.profile(of: saved), secrets: secrets)
    }

    /// A saved connection’s MySQL settings, or a sentence for one of another kind.
    private static func profile(of saved: SavedConnection) throws -> MySQLProfile {
        guard let profile = saved.mySQL else {
            throw DatabaseError.configuration(message: "“\(saved.displayName)” isn’t an Amazon Aurora MySQL or MySQL connection.")
        }
        return profile
    }
}

extension MySQLConnector {
    /// Checks the settings, reads the AWS keys, secret or token the sign-in needs, opens the tunnel, signs in and reads
    /// the server’s facts: Test Connection’s steps up to the database list.
    func establish(_ profile: MySQLProfile, secrets: ConnectionSecrets, steps: StepReporter, progress: (@Sendable (MySQLConnectProgress) -> Void)?)
        async throws -> MySQLClientSession {
        var tunnel: SSHTunnel?
        do {
            let factory: MySQLConnectionFactory
            (factory, tunnel) = try await makeFactory(profile, secrets: secrets, steps: steps, progress: progress)
            let first = try await factory.open(database: profile.database.trimmingCharacters(in: .whitespaces), steps: steps, progress: progress)
            steps.skipped(.discovering, "Not needed: a \(profile.kind == .mariaDB ? "MariaDB" : "MySQL") connection works with one server.")
            steps.running(.serverVersion, "Asking for the server’s version…")
            var server: MySQLServerInfo
            do {
                server = try await MySQLServerFacts.read(on: first, timeout: Self.connectTimeout(profile))
            } catch {
                await first.close()
                // A server that lets an account with an expired password in (disconnect_on_expired_password is off) says so
                // with the first statement.
                if let error = error as? MySQLServerError, MySQLPasswordExpired.codes.contains(error.code) {
                    throw factory.passwordExpired(usedTLS: first.tlsVersion != nil)
                }
                throw error
            }
            // A server whose greeting hid what it is (behind a proxy) is refused once its facts say so.
            if let refusal = MySQLServerSupport.refusal(server: server, kind: profile.kind) {
                await first.close()
                throw DatabaseError.configuration(message: refusal)
            }
            steps.succeeded(.serverVersion, server.serverDescription + ".")
            server.isAmazonRDS = !server.isAurora && (server.isAmazonRDS || factory.isAmazonRDSHost)
            factory.sqlMode.set(server.sqlMode)
            factory.isAurora.set(server.isAurora)
            factory.isAmazonRDS.set(server.isAmazonRDS)
            factory.account.set(server.currentUser)
            // Aurora’s instance and topology, read once; a failure here leaves them to be read when they’re first asked for.
            let aurora = server.isAurora ? try? await AuroraTopologyReader().info(on: first) : nil
            // The geographic systems the server defines beyond MySQL’s own, read once: which way round their points are.
            server.spatialSystems = await MySQLSpatial.systems(on: first, timeout: Self.connectTimeout(profile))
            factory.spatialSystems.set(server.spatialSystems)
            let user = try await factory.signIn.credentials().user
            let session = MySQLClientSession(
                profile: profile, server: server, user: user, first: first, factory: factory, tunnel: tunnel, aurora: aurora, poolSize: poolSize,
                idleLimit: idleLimit, sweepInterval: sweepInterval
            )
            await session.adopt(first)
            progress?(.ready)
            return session
        } catch {
            await tunnel?.close()
            let mapped: any Error = Task.isCancelled ? CancellationError() : error
            steps.failCurrent(mapped)
            throw mapped
        }
    }

    /// What opens the profile’s connections, and the SSH tunnel they go through, ready for the first one: the settings are
    /// checked, the tunnel is open, the AWS keys, secret or token the sign-in needs are read, and the host is looked up.
    /// Throws a sentence, with the tunnel closed again.
    func makeFactory(_ profile: MySQLProfile, secrets: ConnectionSecrets, steps: StepReporter, progress: (@Sendable (MySQLConnectProgress) -> Void)?)
        async throws -> (factory: MySQLConnectionFactory, tunnel: SSHTunnel?) {
        // An IPv6 address may be typed in brackets; it’s the address everywhere from here on.
        var host = profile.host.trimmingCharacters(in: .whitespaces)
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        let plan: MySQLTLSPlan
        do {
            guard !host.isEmpty else { throw DatabaseError.configuration(message: "Enter the server’s host name.") }
            guard (1...65_535).contains(profile.effectivePort) else {
                throw DatabaseError.configuration(message: "\(profile.effectivePort) isn’t a valid port for \(host). Use a number from 1 to 65535.")
            }
            if case .awsIAM = profile.authentication, profile.tlsMode == .disabled {
                throw DatabaseError.configuration(message: "An IAM token goes only over TLS. Choose a TLS mode other than Disabled.")
            }
            plan = try MySQLTLSPlan(profile: profile, secrets: secrets, maximumVersion: tlsMaximumVersion)
        } catch {
            // Settings that can't work fail the connecting step, before anything is sent.
            steps.running(.connecting, "Connecting to \(profile.serverDescription)…")
            throw error
        }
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
            let signIn = try await makeSignIn(profile, secrets: secrets, host: host, steps: steps, progress: progress)
            let proxy = profile.usesSSH ? nil : try profile.proxy.map { settings throws(DatabaseError) in try ProxyOptions(settings: settings, secrets: secrets) }
            let factory = MySQLConnectionFactory(
                profile: profile, host: host, plan: plan, streams: MySQLStreamOpener(proxy: proxy, tunnel: tunnel), signIn: signIn,
                connectTimeout: Self.connectTimeout(profile), greetingLimit: greetingLimit(profile, host: host),
                auroraGreetingLimit: auroraGreetingLimit(profile), commandTimeout: Self.commandTimeout(profile), readOnlyRefusal: profile.isReadOnly ? (profile.kind == .mariaDB ? mariaDBReadOnlyRefusal : readOnlyRefusal) : nil,
                appVersion: appVersion
            )
            try await lookUpHost(host, profile: profile, steps: steps, progress: progress)
            return (factory, tunnel)
        } catch {
            await tunnel?.close()
            throw error
        }
    }

    /// How the profile signs in, reading what it needs from AWS (Test Connection’s AWS steps) before anything is sent to
    /// the server.
    func makeSignIn(_ profile: MySQLProfile, secrets: ConnectionSecrets, host: String, steps: StepReporter,
                    progress: (@Sendable (MySQLConnectProgress) -> Void)?) async throws -> MySQLSignIn {
        switch profile.authentication {
        case .password(let user):
            let name = user.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else {
                steps.running(.authenticating, "Signing in…")
                throw DatabaseError.configuration(message: "Enter the account’s user name.")
            }
            steps.skipped(.awsCredentials, "Not needed: the connection signs in with a password.")
            steps.skipped(.awsSecret, "Not needed: the connection signs in with a password.")
            steps.skipped(.iamToken, "Not needed: the connection signs in with a password.")
            return MySQLSignIn(method: .password(user: name, password: secrets.password ?? ""))
        case .awsIAM(let user):
            let name = user.trimmingCharacters(in: .whitespaces)
            let (credentials, region) = try awsCredentials(profile, secrets: secrets, steps: steps, purpose: "An IAM token is signed")
            guard !name.isEmpty else {
                steps.running(.iamToken, "Making an IAM sign-in token…")
                throw DatabaseError.configuration(message: "Enter the database account the IAM token signs in as.")
            }
            steps.skipped(.awsSecret, "Not needed: the connection signs in with an IAM token.")
            steps.running(.iamToken, "Making an IAM sign-in token…")
            progress?(.makingToken)
            // Signed for the endpoint’s name in lower case, as AWS writes it, and the profile’s port: never the address a
            // tunnel or a test map sends the connection to.
            let signIn = MySQLSignIn(method: .iam(user: name, host: host.lowercased(), port: profile.effectivePort, region: region,
                                                  credentials: credentials))
            _ = try await signIn.credentials()
            steps.succeeded(.iamToken, "Made a token for \(name) at \(HostAddress(host: host, port: profile.effectivePort).displayString), good for 15 minutes.")
            return signIn
        case .secretsManager(let secretID):
            let id = secretID.trimmingCharacters(in: .whitespacesAndNewlines)
            let (credentials, region) = try awsCredentials(profile, secrets: secrets, steps: steps, purpose: "The secret is read")
            steps.skipped(.iamToken, "Not needed: the connection signs in with a secret.")
            steps.running(.awsSecret, "Reading the secret from AWS Secrets Manager…")
            guard !id.isEmpty else { throw DatabaseError.configuration(message: "Enter the secret’s name or ARN.") }
            progress?(.readingSecret)
            let signIn = MySQLSignIn(method: .secret(id: id, region: region, credentials: credentials), readSecret: readSecret)
            let read: MySQLCredentials
            do {
                read = try await signIn.credentials()
            } catch let error as AWSServiceError {
                throw DatabaseError.configuration(message: error.errorDescription ?? "AWS Secrets Manager refused to read the secret.")
            }
            steps.succeeded(.awsSecret, "Read the account \(read.user) from the secret.")
            return signIn
        }
    }

    /// The AWS keys and region the sign-in uses, as Test Connection’s `awsCredentials` step.
    private func awsCredentials(_ profile: MySQLProfile, secrets: ConnectionSecrets, steps: StepReporter, purpose: String) throws
        -> (AWSCredentials, String) {
        steps.running(.awsCredentials, "Finding the AWS keys…")
        guard let aws = profile.aws else {
            throw DatabaseError.configuration(message: "\(purpose) with AWS keys, and the connection has no AWS settings. Add them in the connection’s settings.")
        }
        let region = aws.region.trimmingCharacters(in: .whitespaces)
        guard !region.isEmpty else { throw DatabaseError.configuration(message: "Choose the cluster’s AWS region in the connection’s AWS settings.") }
        let credentials = try aws.resolveCredentials(secrets: secrets, environment: environment())
        let source = if case .environment = aws.credentials { " from the environment" } else { "" }
        steps.succeeded(.awsCredentials, "Using the access key \(credentials.shortAccessKeyID)\(source), in \(region).")
        return (credentials, region)
    }

    /// Test Connection’s first step: the SSH server, its host key and the sign-in, through the proxy when there is one.
    private func openTunnel(_ ssh: SSHSettings, profile: MySQLProfile, secrets: ConnectionSecrets, steps: StepReporter) async throws -> SSHTunnel {
        steps.running(.tunneling, "Connecting to \(HostAddress(host: ssh.host, port: ssh.port).displayString)…")
        let proxy = try profile.proxy.map { settings throws(DatabaseError) in try ProxyOptions(settings: settings, secrets: secrets) }
        let tunnel = try await SSHTunnel.open(
            ssh, secrets: secrets, proxy: proxy, hostKeys: sshHostKeys, connectTimeout: Self.connectTimeout(profile), appVersion: appVersion,
            algorithms: sshAlgorithms, openStream: sshStreamOpener
        )
        steps.succeeded(.tunneling, "Signed in to \(tunnel.host) as \(tunnel.username), host key \(tunnel.hostKey.fingerprint).")
        return tunnel
    }

    /// Seconds to wait for a connection, from connecting to signed in: 30 by default, none for 0, at least 2.
    static func connectTimeout(_ profile: MySQLProfile) -> Duration? {
        guard let seconds = profile.connectTimeoutSeconds else { return .seconds(MySQLProfile.defaultConnectTimeoutSeconds) }
        return seconds <= 0 ? nil : .seconds(max(seconds, 2))
    }

    /// A statement’s time limit when its run doesn’t give one; none for nil or 0.
    static func commandTimeout(_ profile: MySQLProfile) -> Duration? {
        guard let seconds = profile.commandTimeoutSeconds, seconds > 0 else { return nil }
        return .seconds(seconds)
    }

    /// How long to wait for the greeting once TCP is connected: for an Aurora connection up to the wake-up limit, since a
    /// paused serverless instance holds the greeting while it wakes; otherwise the connect timeout (a MySQL connection’s
    /// later ones wait `auroraGreetingLimit` once the server says it’s Aurora). Amazon RDS for MySQL doesn’t pause.
    func greetingLimit(_ profile: MySQLProfile, host: String) -> Duration {
        let connect = Self.connectTimeout(profile) ?? wakeUpLimit
        guard profile.kind == .auroraMySQL else { return connect }
        return auroraGreetingLimit(profile)
    }

    /// How long to wait for the greeting of a server that is Aurora: up to the wake-up limit, or the connect timeout when
    /// that’s longer.
    func auroraGreetingLimit(_ profile: MySQLProfile) -> Duration {
        max(Self.connectTimeout(profile) ?? wakeUpLimit, wakeUpLimit)
    }
}
