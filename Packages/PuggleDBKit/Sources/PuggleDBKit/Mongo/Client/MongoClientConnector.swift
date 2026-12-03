import Foundation

/// Connects to MongoDB deployments with PuggleDB's own client: the wire protocol, the handshake,
/// SCRAM, X.509, LDAP, Kerberos, AWS IAM and OpenID Connect sign-in, replica set and sharded cluster
/// discovery, and connection pools, directly, through a SOCKS5 or HTTP proxy, or through an SSH tunnel.
public struct MongoClientConnector: MongoConnector {
    public let transportFactory: any MongoTransportFactory
    public let dnsResolver: any DNSResolver
    /// The app's version, sent to servers in the handshake as the driver's version.
    public let appVersion: String
    /// Decides whether to trust an SSH server's host key (the app's known hosts, and asking about a new one). Without
    /// it, SSH tunnels are refused.
    public let sshHostKeys: (any SSHHostKeyVerifier)?
    /// Signs a person in with an identity provider, for OIDC (MONGODB-OIDC). Without it, OIDC sign-in is refused.
    public let oidcSignIn: (any OIDCSignIn)?
    /// Kerberos, AWS and OIDC sign-in's parts, kept for the connector's life: its OIDC tokens and agreements live as long
    /// as the app keeps the connector. Tests replace them (a scripted Kerberos, a free port for the OIDC redirect).
    var signInServices = SignInServices()
    /// Opens the byte stream to an SSH server: TCP through Network.framework (with PuggleDB’s own SOCKS5 handshake,
    /// which keeps the server’s version line), or an in-process server in tests.
    var sshStreamOpener: SSHTunnel.StreamOpener = SSHTunnel.networkStreamsWithOwnSOCKS
    /// The SSH algorithms offered; tests narrow them.
    var sshAlgorithms = SSHAlgorithmPreferences()

    /// - Parameters:
    ///   - transportFactory: `NetworkTransportFactory()` for real servers, or an
    ///     `InMemoryTransportFactory` for a server in the app's own process.
    ///   - dnsResolver: looks up `mongodb+srv://` seed lists; `SystemDNSResolver()` in the app.
    ///   - appVersion: such as "1.2.0".
    public init(
        transportFactory: any MongoTransportFactory = NetworkTransportFactory(),
        dnsResolver: any DNSResolver = SystemDNSResolver(),
        appVersion: String,
        sshHostKeys: (any SSHHostKeyVerifier)? = nil,
        oidcSignIn: (any OIDCSignIn)? = nil
    ) {
        self.transportFactory = transportFactory
        self.dnsResolver = dnsResolver
        self.appVersion = appVersion
        self.sshHostKeys = sshHostKeys
        self.oidcSignIn = oidcSignIn
    }

    public func connect(_ request: ConnectionRequest) async throws -> any MongoSession {
        try await establish(request, steps: StepReporter(nil)).session
    }

    public func test(
        _ request: ConnectionRequest,
        progress: @escaping @Sendable (ConnectionTestStep) -> Void
    ) async throws -> ConnectionTestResult {
        let clock = ContinuousClock()
        let start = clock.now
        let steps = StepReporter(progress)
        let established = try await establish(request, steps: steps)
        let session = established.session
        do {
            steps.running(.listingDatabases, "Listing the databases…")
            let databases = try await session.listDatabases()
            let names = databases?.map(\.name)
            steps.succeeded(.listingDatabases, Self.databasesDetail(names))
            await session.disconnect()
            return ConnectionTestResult(server: session.server, databases: names, duration: start.duration(to: clock.now))
        } catch {
            let mapped = Task.isCancelled ? CancellationError() : ErrorMapping.databaseError(error)
            steps.failCurrent(mapped)
            await session.disconnect()
            throw mapped
        }
    }

    // MARK: Establishing a session

    private struct Established {
        var session: MongoClientSession
    }

    /// Resolves the seed list, connects, signs in, discovers the deployment, waits for a server
    /// the profile's reads can use, and reads the server's version: the steps Test Connection
    /// lists, in order.
    private func establish(_ request: ConnectionRequest, steps: StepReporter) async throws -> Established {
        let profile = request.profile
        var opened: [WireConnection] = []
        var cluster: Cluster?
        var tunnel: SSHTunnel?
        do {
            // Tunneling
            let factory: any MongoTransportFactory
            if profile.usesSSH, let ssh = profile.ssh {
                let opening = try await openTunnel(ssh, request: request, steps: steps)
                tunnel = opening
                factory = SSHTunnelTransportFactory(tunnel: opening)
            } else if profile.transport == .ssh {
                // Connecting directly instead would bypass the tunnel the person chose.
                steps.running(.tunneling, "Opening the SSH tunnel…")
                throw DatabaseError.configuration(message: "Enter the SSH server to connect through, or turn the SSH tunnel off.")
            } else {
                steps.skipped(.tunneling, "Not needed: the connection doesn’t use an SSH tunnel.")
                factory = transportFactory
            }

            // Resolving
            let resolution: SeedListResolution?
            let seeds: [HostAddress]
            switch profile.endpoint {
            case .hosts(let hosts):
                steps.skipped(.resolving, "Not needed: the connection lists its hosts.")
                guard !hosts.isEmpty else { throw DatabaseError.configuration(message: "Add at least one host.") }
                resolution = nil
                seeds = hosts
            case .srv(let hostname):
                steps.running(.resolving, "Looking up the SRV and TXT records of \(hostname)…")
                let resolved = try await SeedListResolution.resolve(hostname, with: dnsResolver)
                resolution = resolved
                seeds = resolved.hosts
                steps.succeeded(.resolving, Self.resolvedDetail(resolved))
            }

            // Connecting
            let addresses = seeds.map(ServerAddress.init)
            steps.running(.connecting, "Connecting to \(Self.list(addresses))…")
            let plan = try ConnectionPlan(
                request: request, seeds: addresses, resolution: resolution, appVersion: appVersion, factory: factory,
                oidcSignIn: oidcSignIn, signInServices: signInServices
            )
            var discovery = Discovery(mode: plan.mode, seeds: addresses, requiredSetName: plan.replicaSetName)
            try await discovery.runRound(with: plan.opener)
            guard let first = discovery.firstAnswered else {
                throw Discovery.combined(discovery.failures, seeds: addresses)
            }
            steps.succeeded(.connecting, Self.connectedDetail(first, tlsVersion: discovery.firstTLSVersion, discovery: discovery, seedCount: addresses.count))

            // Authenticating
            var signedIn: WireConnection?
            if let authenticator = plan.opener.authenticator {
                steps.running(.authenticating, authenticator.signingInText)
                try plan.checkCredentials()
                if discovery.authenticationTarget == nil {
                    // Only members without data answered so far; the others hold the users.
                    try await discovery.runToEnd(with: plan.opener)
                }
                guard let target = discovery.authenticationTarget else { throw Self.topologyError(discovery) }
                let connection = try await plan.opener.open(target.address)
                opened.append(connection)
                signedIn = connection
                steps.succeeded(.authenticating, await authenticator.signedInDetail(on: connection, certificateSubject: plan.certificateSubject))
            } else {
                steps.skipped(.authenticating, "Not needed: the connection doesn’t sign in.")
            }

            // Discovering
            steps.running(.discovering, Self.discoveringText(plan.mode))
            try await discovery.runToEnd(with: plan.opener)
            let topology = try discovery.topology()
            let settings = ClusterSettings(
                seeds: addresses,
                mode: plan.mode,
                replicaSetName: plan.replicaSetName ?? topology.setName,
                serverSelectionTimeout: .milliseconds(max(profile.effectiveServerSelectionTimeoutMS, 1)),
                maxPoolSize: max(profile.effectiveMaxConnections, 1)
            )
            let newCluster = Cluster(settings: settings, opener: plan.opener, topology: topology)
            cluster = newCluster
            if let signedIn {
                opened.removeAll { $0 === signedIn }
                await newCluster.adopt(signedIn)
            }
            let (selection, _) = try await newCluster.select(.read(profile.readPreference))
            steps.succeeded(.discovering, Self.topologyDetail(await newCluster.topology, selected: selection.server))

            // Server version
            steps.running(.serverVersion, "Asking for the server’s version…")
            let session = MongoClientSession(profile: profile, cluster: newCluster, tunnel: tunnel)
            let version: String
            do {
                version = try await session.serverVersion()
            } catch {
                await session.disconnect()
                cluster = nil
                tunnel = nil
                throw error
            }
            await newCluster.setVersion(version)
            steps.succeeded(.serverVersion, "MongoDB \(version).")
            return Established(session: session)
        } catch {
            for connection in opened { connection.close() }
            await cluster?.close()
            await tunnel?.close()
            let mapped = Task.isCancelled ? CancellationError() : ErrorMapping.databaseError(error)
            steps.failCurrent(mapped)
            throw mapped
        }
    }

    /// Test Connection's first step: connects to the SSH server (through the proxy when there is one), checks its
    /// host key, signs in, and listens on 127.0.0.1 for the session's connections.
    private func openTunnel(_ ssh: SSHSettings, request: ConnectionRequest, steps: StepReporter) async throws -> SSHTunnel {
        let profile = request.profile
        steps.running(.tunneling, "Connecting to \(HostAddress(host: ssh.host, port: ssh.port).displayString)…")
        let proxy = try profile.proxy.map { settings throws(DatabaseError) in try ProxyOptions(settings: settings, secrets: request.secrets) }
        let connectTimeoutMS = profile.effectiveConnectTimeoutMS
        let tunnel = try await SSHTunnel.open(
            ssh, secrets: request.secrets, proxy: proxy, hostKeys: sshHostKeys,
            connectTimeout: connectTimeoutMS > 0 ? .milliseconds(connectTimeoutMS) : nil, appVersion: appVersion,
            algorithms: sshAlgorithms, openStream: sshStreamOpener
        )
        steps.succeeded(.tunneling, "Signed in to \(tunnel.host) as \(tunnel.username), host key \(tunnel.hostKey.fingerprint).")
        return tunnel
    }

    private static func topologyError(_ discovery: Discovery) -> any Error {
        do {
            _ = try discovery.topology()
            return DatabaseError.connection(message: "No server that holds users answered.")
        } catch {
            return error
        }
    }

    // MARK: Step details

    private static func list(_ addresses: [ServerAddress]) -> String {
        switch addresses.count {
        case 0: "the servers"
        case 1...3: addresses.map(\.description).formatted(.list(type: .and))
        default: "\(addresses[0]) and \(addresses.count - 1) other servers"
        }
    }

    private static func resolvedDetail(_ resolution: SeedListResolution) -> String {
        let hosts = resolution.hosts.map(ServerAddress.init)
        let noun = hosts.count == 1 ? "server" : "servers"
        var detail = "Found \(hosts.count) \(noun): \(list(hosts))."
        let options = resolution.options.map { "\($0.key)=\($0.value)" }
        if !options.isEmpty { detail += " The TXT record sets \(options.joined(separator: ", "))." }
        return detail
    }

    private static func connectedDetail(_ first: ServerAddress, tlsVersion: String?, discovery: Discovery, seedCount: Int) -> String {
        var detail = "Connected to \(first)" + (tlsVersion.map { " with \($0)" } ?? "") + "."
        if seedCount > 1 {
            let answered = seedCount - discovery.failures.count
            detail += " \(answered) of \(seedCount) servers answered."
        }
        return detail
    }

    private static func discoveringText(_ mode: DiscoveryMode) -> String {
        switch mode {
        case .single: "Checking the server…"
        case .loadBalanced: "Checking the load balancer…"
        case .discover: "Finding the deployment’s servers…"
        }
    }

    private static func topologyDetail(_ topology: Topology, selected: ServerDescription) -> String {
        switch topology.kind {
        case .replicaSet:
            let name = topology.setName.map { "Replica set \($0)" } ?? "A replica set"
            let members = topology.members.count
            let primary = topology.primary.map { ", primary \($0.address)" } ?? ", no primary right now"
            let reads = selected.type == .rsPrimary ? "" : "; reads go to \(selected.address)"
            return "\(name): \(members) \(members == 1 ? "member" : "members")\(primary)\(reads)."
        case .sharded:
            let routers = topology.servers.count
            return "A sharded cluster: \(routers) \(routers == 1 ? "router" : "routers") (mongos) answered."
        case .loadBalanced:
            return "A deployment behind a load balancer."
        case .single:
            switch selected.type {
            case .standalone: return "A standalone server."
            case .mongos: return "A router (mongos) of a sharded cluster."
            case .loadBalancer: return "A load balancer."
            default:
                let set = selected.setName.map { " of replica set \($0)" } ?? ""
                return "Connected directly to \(selected.type.displayName)\(set)."
            }
        }
    }

    private static func databasesDetail(_ names: [String]?) -> String {
        guard let names else { return "This user may not list databases; the connection’s database is used instead." }
        return names.count == 1 ? "Found 1 database." : "Found \(names.count) databases."
    }
}

/// What a connection request turns into before anything is sent: how to treat the seeds, how to
/// open connections, and how to sign in.
private struct ConnectionPlan {
    let mode: DiscoveryMode
    let replicaSetName: String?
    let opener: ConnectionOpener
    let certificateSubject: String?
    private let credentialProblem: DatabaseError?

    init(
        request: ConnectionRequest,
        seeds: [ServerAddress],
        resolution: SeedListResolution?,
        appVersion: String,
        factory: any MongoTransportFactory,
        oidcSignIn: (any OIDCSignIn)?,
        signInServices: SignInServices
    ) throws {
        let profile = request.profile
        let isSRV = profile.endpoint.isSRV
        let loadBalanced = resolution?.isLoadBalanced ?? false
        replicaSetName = profile.replicaSetName ?? resolution?.replicaSetName
        if loadBalanced {
            guard seeds.count == 1 else {
                throw DatabaseError.configuration(message: "The DNS record says to use a load balancer, which takes exactly one host, but it lists \(seeds.count).")
            }
            guard replicaSetName == nil, profile.directConnection != true else {
                throw DatabaseError.configuration(message: "A connection through a load balancer can’t also name a replica set or connect directly.")
            }
            mode = .loadBalanced
        } else if profile.directConnection == true {
            guard seeds.count == 1, !isSRV else {
                throw DatabaseError.configuration(message: "A direct connection takes exactly one host.")
            }
            mode = .single
        } else if profile.directConnection == nil, !isSRV, seeds.count == 1, replicaSetName == nil {
            mode = .single
        } else {
            mode = .discover
        }

        let tls: TLSOptions?
        if profile.usesTLS {
            let options = try TLSOptions(settings: profile.tls, secrets: request.secrets)
            tls = options
            certificateSubject = options.clientCertificateSubject
        } else {
            tls = nil
            certificateSubject = nil
        }

        let auth = profile.auth
        var authenticator: Authenticator?
        var problem: DatabaseError?
        if auth.requiresCredentials {
            let source = auth.resolvedSource(txtAuthSource: resolution?.authSource, defaultDatabase: profile.defaultDatabase)
            let password = request.secrets.password ?? ""
            let signIn = ExternalSignIn(request: request, oidcSignIn: oidcSignIn, services: signInServices)
            if let externalProblem = signIn.problem {
                problem = externalProblem
            } else if auth.mechanism.requiresUsername, auth.username.isEmpty {
                problem = .configuration(message: "Enter a user name, or set Authentication to None.")
            } else if auth.mechanism.usesPassword, auth.mechanism != .aws, password.isEmpty {
                problem = .configuration(message: "Enter the password for \(auth.username).")
            } else if auth.mechanism == .x509, tls == nil {
                problem = .configuration(message: "MONGODB-X509 authentication needs TLS. Turn TLS on in the connection’s settings.")
            } else if auth.mechanism == .x509, tls?.clientIdentity == nil {
                problem = .configuration(message: "MONGODB-X509 authentication needs a client certificate. Choose one in the TLS settings.")
            }
            authenticator = Authenticator(
                mechanism: auth.mechanism, username: auth.username, password: password, source: source,
                aws: signIn.aws, kerberos: signIn.kerberos, oidc: signIn.oidc
            )
        }
        credentialProblem = problem

        // With an SSH tunnel, the proxy carries the connection to the SSH server instead.
        let proxy = profile.usesSSH ? nil : try profile.proxy.map { settings throws(DatabaseError) in try ProxyOptions(settings: settings, secrets: request.secrets) }
        let connectTimeoutMS = profile.effectiveConnectTimeoutMS
        let socketTimeoutMS = profile.socketTimeoutMS ?? 0
        opener = ConnectionOpener(
            factory: factory,
            transportOptions: TransportOptions(connectTimeout: nil, tls: tls, proxy: proxy),
            connectTimeout: connectTimeoutMS > 0 ? .milliseconds(connectTimeoutMS) : nil,
            socketTimeout: socketTimeoutMS > 0 ? .milliseconds(socketTimeoutMS) : nil,
            clientMetadata: CommandBuilder.clientMetadata(appName: profile.appName, driverVersion: appVersion),
            loadBalanced: loadBalanced,
            authenticator: authenticator
        )
    }

    /// Throws what's wrong with the credentials before any are sent.
    func checkCredentials() throws {
        if let credentialProblem { throw credentialProblem }
    }
}

/// Reports Test Connection's steps as they run, and which one a failure belongs to.
final class StepReporter: Sendable {
    private let progress: (@Sendable (ConnectionTestStep) -> Void)?
    private let current = LockedValue<ConnectionTestStep.Kind?>(nil)

    init(_ progress: (@Sendable (ConnectionTestStep) -> Void)?) {
        self.progress = progress
    }

    func running(_ kind: ConnectionTestStep.Kind, _ detail: String) {
        current.set(kind)
        progress?(ConnectionTestStep(kind: kind, outcome: .running, detail: detail))
    }

    func succeeded(_ kind: ConnectionTestStep.Kind, _ detail: String) {
        current.set(nil)
        progress?(ConnectionTestStep(kind: kind, outcome: .succeeded, detail: detail))
    }

    func skipped(_ kind: ConnectionTestStep.Kind, _ detail: String) {
        progress?(ConnectionTestStep(kind: kind, outcome: .skipped, detail: detail))
    }

    /// Reports the running step as failed with the error's sentence.
    func failCurrent(_ error: any Error) {
        guard let kind = current.withLock({ value -> ConnectionTestStep.Kind? in
            defer { value = nil }
            return value
        }) else { return }
        let detail: String
        if error is CancellationError {
            detail = "Stopped before it finished."
        } else {
            detail = (error as? DatabaseError)?.errorDescription ?? error.localizedDescription
        }
        progress?(ConnectionTestStep(kind: kind, outcome: .failed, detail: detail))
    }
}
