import Foundation

/// Connects to Amazon Redshift: tests a connection's settings, or signs in a session for a window. Each connection
/// signs in with the credential its profile's sign-in method gives (`RedshiftCredentialProvider`); sign-ins that need
/// the person (the browser, a pasted token) go through `interaction`, and without one they fail with a sentence saying
/// so.
///
/// Connections reach the cluster or workgroup directly, through the profile's proxy, or through its SSH tunnel (the
/// proxy then carries the SSH connection), with TLS as its SSL mode says. A profile without a host has its endpoint
/// looked up in AWS with its AWS settings, or, signing in with single sign-on through IAM and without them, with the
/// IAM role's credentials the sign-in gets (`RedshiftCredentialProvider.endpoint()`).
public struct RedshiftConnector: RelationalConnecting {
    /// What a sign-in asks of the person; nil where nobody can answer (a task running on a schedule).
    public let interaction: (any RedshiftSignInInteraction)?
    /// Checks SSH servers' host keys (the app's known hosts); without one, connections through an SSH tunnel are refused.
    public let sshHostKeys: (any SSHHostKeyVerifier)?
    /// PuggleDB's version, in the default `application_name` ("PuggleDB 1.2.0").
    public let appVersion: String
    /// The AWS folder's files that named AWS profiles are read from, as the app gives them; nil when the person hasn't
    /// allowed PuggleDB to read the folder. Every sign-in's context carries them.
    public let awsProfileFiles: (any RedshiftAWSProfileFiles)?
    /// The environment AWS keys may come from; tests replace it.
    var environment: @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment }
    /// Makes the provider that hands a session's connections their credentials; tests replace it.
    var credentialProvider: @Sendable (RedshiftSignInContext) throws -> any RedshiftCredentialProvider = { context in
        try context.profile.authentication.credentialProvider(in: context)
    }
    /// The client's nonce for the SHA-256 digest exchange; tests fix it.
    var clientNonce: @Sendable () -> [UInt8] = { RedshiftPasswordDigest.clientNonce() }
    /// Opens the byte stream to an SSH server: TCP through Network.framework (with PuggleDB's own SOCKS5 handshake for a
    /// proxy), or an in-process server in tests.
    var sshStreamOpener: SSHTunnel.StreamOpener = SSHTunnel.networkStreamsWithOwnSOCKS
    /// The SSH algorithms offered; tests narrow them.
    var sshAlgorithms = SSHAlgorithmPreferences()
    /// Pooled connections per database, and how long an idle one is kept; tests shorten them.
    var poolSize = RedshiftClientSession.poolSize
    var idleLimit = RedshiftClientSession.idleLimit
    var sweepInterval = RedshiftClientSession.sweepInterval
    /// How long a pooled connection goes unused before it's asked whether the server still answers, and how long the
    /// answer may take; tests shorten them.
    var checkAfterIdle = RedshiftClientSession.checkAfterIdle
    var checkLimit = RedshiftClientSession.checkLimit

    /// `appVersion` nil takes the app's own version.
    public init(interaction: (any RedshiftSignInInteraction)? = nil, sshHostKeys: (any SSHHostKeyVerifier)? = nil, appVersion: String? = nil,
                awsProfileFiles: (any RedshiftAWSProfileFiles)? = nil) {
        self.interaction = interaction
        self.sshHostKeys = sshHostKeys
        self.appVersion = appVersion ?? Self.bundleVersion
        self.awsProfileFiles = awsProfileFiles
    }

    /// The app's version ("1.2.0"); empty outside an app.
    static let bundleVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""

    /// Signs in with settings that may not be saved yet, reporting each step, and signs out. Throws the failing step's
    /// error after reporting it; cancelling the task stops it.
    ///
    /// The steps, in order: `tunneling` (SSH), `awsCredentials` (the AWS keys IAM, AWS Secrets Manager or an endpoint
    /// lookup sign with), `resolving` (the endpoint, looked up in AWS for a profile without a host), the credential
    /// the sign-in sends (`awsSecret` for AWS Secrets Manager; `iamToken` for IAM's temporary credentials, single
    /// sign-on and identity provider tokens), `connecting` (with TLS), `authenticating`, `serverVersion` and
    /// `listingDatabases`. Single sign-on through IAM without a host or AWS settings signs in before `resolving`, since
    /// the endpoint is looked up with the role's credentials. Steps that don't apply are skipped; `discovering` always
    /// is.
    public func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        try await test(try Self.profile(of: saved), secrets: secrets, progress: progress)
    }

    /// Test Connection for a profile: see `test(_:secrets:progress:)`.
    public func test(_ profile: RedshiftProfile, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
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

    public func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        try await open(try Self.profile(of: saved), secrets: secrets)
    }

    /// A signed-in session for a profile, as a `RedshiftSession`. Throws with a sentence when Redshift can't be reached
    /// or refuses the sign-in; cancelling the task stops it.
    public func open(_ profile: RedshiftProfile, secrets: ConnectionSecrets) async throws -> any RedshiftSession {
        try await establish(profile, secrets: secrets, steps: StepReporter(nil))
    }

    /// The Redshift profile of a saved connection; throws for another kind's.
    static func profile(of saved: SavedConnection) throws -> RedshiftProfile {
        guard let profile = saved.redshift else {
            throw DatabaseError.configuration(message: "This connection isn’t an Amazon Redshift connection.")
        }
        return profile
    }

    /// The context every sign-in of a session works in: the profile, its secrets, the person, the environment and the
    /// AWS folder's files.
    func signInContext(_ profile: RedshiftProfile, secrets: ConnectionSecrets) -> RedshiftSignInContext {
        RedshiftSignInContext(profile: profile, secrets: secrets, interaction: interaction, environment: environment(), awsProfileFiles: awsProfileFiles)
    }

    // MARK: Establishing a session

    /// Opens the tunnel, finds the endpoint, gets the first credential, signs in and reads what the server says about
    /// itself: Test Connection's steps up to the database list.
    func establish(_ profile: RedshiftProfile, secrets: ConnectionSecrets, steps: StepReporter) async throws -> RedshiftClientSession {
        var tunnel: SSHTunnel?
        do {
            try Self.checkSignInTLS(profile, steps: steps)
            tunnel = try await openTunnel(profile, secrets: secrets, steps: steps)
            let context = signInContext(profile, secrets: secrets)
            let aws = try await awsClient(profile, context: context, steps: steps)
            let endpoint: (host: String, port: Int)
            let credentials: any RedshiftCredentialProvider
            if aws == nil, Self.signInFindsEndpoint(profile) {
                // Single sign-on through IAM looks the endpoint up with the role's credentials, once it has them.
                try Self.checkLookupTarget(profile, steps: steps)
                credentials = try await firstCredential(profile, context: context, steps: steps)
                endpoint = try await signInEndpoint(profile, credentials: credentials, steps: steps)
            } else {
                endpoint = try await resolveEndpoint(profile, aws: aws, steps: steps)
                credentials = try await firstCredential(profile, context: context, steps: steps)
            }
            let factory: RedshiftConnectionFactory
            do {
                factory = try makeFactory(profile, secrets: secrets, context: context, endpoint: endpoint, credentials: credentials, tunnel: tunnel)
            } catch {
                // Settings that can't work fail the connecting step, before anything is sent.
                steps.running(.connecting, "Connecting to \(HostAddress(host: endpoint.host, port: endpoint.port).displayString)…")
                throw error
            }
            steps.running(.connecting, "Connecting to \(factory.place)…")
            let way = tunnel.map { " through the SSH tunnel to \($0.host)" } ?? factory.streams.proxy.map { " through the proxy at \($0.host)" } ?? ""
            let openSteps = RedshiftOpenSteps(
                connected: { place, tlsVersion in
                    steps.succeeded(.connecting, "Connected to \(place)" + (tlsVersion.map { " with \($0)" } ?? " without TLS") + way + ".")
                },
                signingIn: { user in steps.running(.authenticating, "Signing in as \(Self.who(user))…") },
                signedIn: { user, method in steps.succeeded(.authenticating, Self.signedInDetail(user: user, method: method)) }
            )
            let first = try await factory.open(database: profile.effectiveDatabase, steps: openSteps)
            steps.skipped(.discovering, "Not needed: a Redshift connection works with one endpoint.")
            steps.running(.serverVersion, "Asking for Redshift’s version…")
            let facts: RedshiftServerFacts
            do {
                facts = try await RedshiftServerFacts.read(on: first)
            } catch {
                await first.close()
                throw error
            }
            let session = RedshiftClientSession(profile: profile, facts: facts, first: first, factory: factory, tunnel: tunnel, poolSize: poolSize,
                                                idleLimit: idleLimit, sweepInterval: sweepInterval, checkAfterIdle: checkAfterIdle,
                                                checkLimit: checkLimit)
            steps.succeeded(.serverVersion, session.serverDescription + ".")
            await session.adopt(first)
            return session
        } catch {
            await tunnel?.close()
            let mapped: any Error = Task.isCancelled ? CancellationError() : error
            steps.failCurrent(mapped)
            throw mapped
        }
    }

    /// Test Connection's first step: the SSH server, its host key and the sign-in, through the proxy when there is one.
    private func openTunnel(_ profile: RedshiftProfile, secrets: ConnectionSecrets, steps: StepReporter) async throws -> SSHTunnel? {
        guard profile.transport == .ssh else {
            steps.skipped(.tunneling, "Not needed: the connection doesn’t use an SSH tunnel.")
            return nil
        }
        guard let ssh = profile.ssh else {
            steps.running(.tunneling, "Opening the SSH tunnel…")
            throw DatabaseError.configuration(message: "Enter the SSH server to connect through, or turn the SSH tunnel off.")
        }
        steps.running(.tunneling, "Connecting to \(HostAddress(host: ssh.host, port: ssh.port).displayString)…")
        let proxy = try profile.proxy.map { settings throws(DatabaseError) in try ProxyOptions(settings: settings, secrets: secrets) }
        let tunnel = try await SSHTunnel.open(ssh, secrets: secrets, proxy: proxy, hostKeys: sshHostKeys,
                                              connectTimeout: RedshiftConnectionFactory.connectTimeout(profile), appVersion: appVersion,
                                              algorithms: sshAlgorithms, openStream: sshStreamOpener)
        steps.succeeded(.tunneling, "Signed in to \(tunnel.host) as \(tunnel.username), host key \(tunnel.hostKey.fingerprint).")
        return tunnel
    }

    /// The AWS client the sign-in or the endpoint lookup signs its calls with (Test Connection's `awsCredentials`
    /// step); nil when neither needs AWS.
    private func awsClient(_ profile: RedshiftProfile, context: RedshiftSignInContext, steps: StepReporter) async throws -> RedshiftAWSClient? {
        let looksUpEndpoint = Self.endpointHost(profile).isEmpty
        let signInLooksUp = profile.aws == nil && Self.signInFindsEndpoint(profile)
        guard profile.authentication.usesAWSSettings || (looksUpEndpoint && !signInLooksUp) else {
            steps.skipped(.awsCredentials, Self.awsNotNeeded(profile.authentication))
            return nil
        }
        steps.running(.awsCredentials, "Finding the AWS keys…")
        guard let aws = profile.aws else {
            if looksUpEndpoint, !profile.authentication.usesAWSSettings {
                throw DatabaseError.configuration(message: "Enter the endpoint’s host: without AWS settings, PuggleDB can’t look it up.")
            }
            throw DatabaseError.configuration(message: "\(profile.authentication.displayName) signs in with AWS keys, and the connection has no AWS "
                + "settings. Add them in the connection’s AWS settings.")
        }
        let client = try await aws.client(in: context)
        let source = switch aws.credentials {
        case .accessKey: ""
        case .environment: " from the environment"
        case .profile(let name): " from the AWS profile “\(name.trimmingCharacters(in: .whitespacesAndNewlines))”"
        }
        steps.succeeded(.awsCredentials, "Using the access key \(client.credentials.shortAccessKeyID)\(source), in \(client.region).")
        return client
    }

    /// The endpoint connections go to: the profile's host, or for a profile without one, the endpoint AWS gives for its
    /// cluster or workgroup (Test Connection's `resolving` step).
    private func resolveEndpoint(_ profile: RedshiftProfile, aws: RedshiftAWSClient?, steps: StepReporter) async throws -> (host: String, port: Int) {
        let host = Self.endpointHost(profile)
        guard host.isEmpty else {
            steps.skipped(.resolving, "Not needed: the connection names its host.")
            return (host, profile.port)
        }
        try Self.checkLookupTarget(profile, steps: steps)
        let target = profile.awsTarget
        steps.running(.resolving, Self.lookingUp(target))
        guard let aws else { throw DatabaseError.configuration(message: "Enter the endpoint’s host: without AWS settings, PuggleDB can’t look it up.") }
        let endpoint = try await aws.endpoint(of: target)
        steps.succeeded(.resolving, Self.gaveEndpoint(endpoint))
        return endpoint
    }

    /// Whether a profile without a host has its endpoint looked up by its sign-in: single sign-on through IAM, whose
    /// IAM role's credentials may ask AWS for it.
    static func signInFindsEndpoint(_ profile: RedshiftProfile) -> Bool {
        guard endpointHost(profile).isEmpty, case .browserSSO(let settings) = profile.authentication else { return false }
        return settings.signsInThroughIAM
    }

    /// Fails the `resolving` step, before anything is asked of AWS or the person, when nothing names the cluster or
    /// workgroup whose endpoint a profile without a host needs.
    static func checkLookupTarget(_ profile: RedshiftProfile, steps: StepReporter) throws {
        let target = profile.awsTarget
        guard target.name.isEmpty else { return }
        steps.running(.resolving, lookingUp(target))
        let thing = target.isServerless ? "the workgroup’s name" : "the cluster’s identifier"
        throw DatabaseError.configuration(message: "Enter the endpoint’s host, or \(thing) so PuggleDB can look the endpoint up in AWS.")
    }

    /// The endpoint, as the sign-in asks AWS for it with the IAM role's credentials it got (Test Connection's
    /// `resolving` step, after the sign-in's).
    private func signInEndpoint(_ profile: RedshiftProfile, credentials: any RedshiftCredentialProvider, steps: StepReporter) async throws
        -> (host: String, port: Int) {
        steps.running(.resolving, Self.lookingUp(profile.awsTarget))
        guard let endpoint = try await credentials.endpoint() else {
            throw DatabaseError.configuration(message: "Enter the endpoint’s host: this sign-in can’t look it up in AWS.")
        }
        steps.succeeded(.resolving, Self.gaveEndpoint(endpoint))
        return endpoint
    }

    /// "Looking up the cluster’s endpoint in AWS…"
    static func lookingUp(_ target: RedshiftAWSTarget) -> String {
        "Looking up the \(target.isServerless ? "workgroup" : "cluster")’s endpoint in AWS…"
    }

    /// "AWS gave the endpoint examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com:5439."
    static func gaveEndpoint(_ endpoint: (host: String, port: Int)) -> String {
        "AWS gave the endpoint \(HostAddress(host: endpoint.host, port: endpoint.port).displayString)."
    }

    /// The provider that hands connections their credentials, with the first one asked for now, before anything is sent
    /// to Redshift: Test Connection's `awsSecret` or `iamToken` step. The provider keeps what it got, so the first
    /// connection signs in with it.
    private func firstCredential(_ profile: RedshiftProfile, context: RedshiftSignInContext, steps: StepReporter) async throws
        -> any RedshiftCredentialProvider {
        let authentication = profile.authentication
        let (kind, running): (ConnectionTestStep.Kind?, String) = switch authentication {
        case .password: (nil, "")
        case .secretsManager: (.awsSecret, "Reading the secret from AWS Secrets Manager…")
        case .iam: (.iamToken, "Getting temporary credentials from IAM…")
        case .browserSSO: (.iamToken, "Signing in to the identity provider in the browser…")
        case .identityProviderToken(let settings):
            (.iamToken, settings.source == .pasted ? "Using the pasted token…" : "Signing in to the identity provider in the browser…")
        }
        guard let kind else {
            steps.skipped(.awsSecret, "Not needed: the connection signs in with a password.")
            steps.skipped(.iamToken, "Not needed: the connection signs in with a password.")
            return try credentialProvider(context)
        }
        steps.skipped(kind == .awsSecret ? .iamToken : .awsSecret, "Not needed: the connection signs in with \(Self.methodPhrase(authentication)).")
        steps.running(kind, running)
        let provider = try credentialProvider(context)
        let credential = try await provider.credential(for: profile.effectiveDatabase)
        steps.succeeded(kind, Self.credentialDetail(credential, authentication: authentication))
        return provider
    }

    /// Everything a session's connections are opened with, checked before anything is sent.
    func makeFactory(_ profile: RedshiftProfile, secrets: ConnectionSecrets, context: RedshiftSignInContext, endpoint: (host: String, port: Int),
                     credentials: any RedshiftCredentialProvider, tunnel: SSHTunnel?) throws -> RedshiftConnectionFactory {
        guard (1...65_535).contains(endpoint.port) else {
            throw DatabaseError.configuration(message: "\(endpoint.port) isn’t a valid port. Use a number from 1 to 65535; Redshift’s is 5439.")
        }
        let tls = try RedshiftTLSPlan(profile: profile, secrets: secrets)
        if tls.signInNeedsTLS, profile.sslMode == .disable || profile.sslMode == .allow {
            throw DatabaseError.configuration(message: "An identity provider’s token works like a password, so PuggleDB sends it only over TLS. Choose "
                + "the SSL mode require, verify-ca or verify-full.")
        }
        let proxy = profile.usesSSH ? nil : try profile.proxy.map { settings throws(DatabaseError) in try ProxyOptions(settings: settings, secrets: secrets) }
        let streams = RedshiftStreamOpener(proxy: proxy, tunnel: tunnel, keepaliveIdleSeconds: RedshiftStreamOpener.keepalive(of: profile))
        let named = profile.applicationName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let applicationName = named.isEmpty ? (appVersion.isEmpty ? "PuggleDB" : "PuggleDB \(appVersion)") : named
        let aws = profile.aws
        var factory = RedshiftConnectionFactory(
            profile: profile, host: endpoint.host, port: endpoint.port, tls: tls, streams: streams, credentials: credentials,
            applicationName: applicationName, connectTimeout: RedshiftConnectionFactory.connectTimeout(profile),
            explainUnreachable: { await aws?.unreachableExplanation(in: context) }
        )
        factory.clientNonce = clientNonce
        return factory
    }

    // MARK: Words

    /// The host connections go to, as the person typed it; empty when there's none.
    static func endpointHost(_ profile: RedshiftProfile) -> String {
        profile.host.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "alice", or "the identity provider’s user" when a token names the user.
    static func who(_ user: String) -> String {
        user.isEmpty ? "the identity provider’s user" : user
    }

    /// "Signed in as alice with a SHA-256 password digest."
    static func signedInDetail(user: String, method: RedshiftSignInMethod) -> String {
        switch method {
        case .noPassword: "Signed in as \(who(user)): Redshift asked for no password."
        default: "Signed in as \(who(user)) with \(method.phrase)."
        }
    }

    /// Why the AWS keys step doesn't apply.
    static func awsNotNeeded(_ authentication: RedshiftAuthentication) -> String {
        "Not needed: the connection signs in with \(methodPhrase(authentication))."
    }

    /// "a password", "single sign-on".
    static func methodPhrase(_ authentication: RedshiftAuthentication) -> String {
        switch authentication {
        case .password: "a password"
        case .secretsManager: "a secret from AWS Secrets Manager"
        case .iam: "IAM credentials"
        case .browserSSO: "single sign-on"
        case .identityProviderToken: "an identity provider’s token"
        }
    }

    /// What the first credential was: "Got temporary credentials for IAM:alice, good until 3:45 PM."
    static func credentialDetail(_ credential: RedshiftCredential, authentication: RedshiftAuthentication) -> String {
        let until = credential.expiration.map { ", good until \($0.formatted(date: .omitted, time: .shortened))" } ?? ""
        switch credential {
        case .password(let password):
            switch authentication {
            case .secretsManager: return "Read the user \(password.user) from the secret."
            case .browserSSO: return "Signed in to the identity provider and got temporary credentials for \(password.user)\(until)."
            default: return "Got temporary credentials for \(password.user)\(until)."
            }
        case .identityProviderToken(let token):
            return "Got a token from the identity provider (\(token.identityProviderType))\(until)."
        }
    }
}
