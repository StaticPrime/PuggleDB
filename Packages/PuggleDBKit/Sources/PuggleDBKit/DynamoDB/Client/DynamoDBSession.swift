import Foundation

/// What a window holds for one DynamoDB connection: the profile, the data plane its items go through (DynamoDB's HTTP
/// endpoint, or the DAX cluster for a DAX connection), and the client for everything else, always the region's
/// DynamoDB endpoint. Closing it lets go of its connections, its SSH tunnel and its DAX nodes.
public final class DynamoDBSession: Sendable {
    public let profile: DynamoDBProfile
    /// Tables, PartiQL, backups, metrics and every other request: the region's endpoint (DynamoDB local's, the custom
    /// endpoint's).
    public let client: DynamoDBClient
    /// The ten item operations: `client` itself, or the DAX cluster's.
    public let dataPlane: any DynamoDBDataPlane
    /// What closing the session also closes, in order.
    private let closers: [@Sendable () async -> Void]
    private let isClosed = LockedValue(false)

    public init(profile: DynamoDBProfile, client: DynamoDBClient, dataPlane: (any DynamoDBDataPlane)? = nil,
                onClose: [@Sendable () async -> Void] = []) {
        self.profile = profile
        self.client = client
        self.dataPlane = dataPlane ?? client
        closers = onClose
    }

    /// Whether items go through a DAX cluster.
    public var usesDAX: Bool { profile.deployment == .dax && !(dataPlane is DynamoDBClient) }

    /// Whether the session was closed.
    public var isOpen: Bool { !isClosed.value }

    /// Lets go of the connections, the SSH tunnel and the DAX nodes. Closing it again does nothing.
    public func close() async {
        let first = isClosed.withLock { closed in
            defer { closed = true }
            return !closed
        }
        guard first else { return }
        for closer in closers { await closer() }
        if let dax = dataPlane as? any DynamoDBClosableDataPlane { await dax.close() }
        client.transport.close()
    }
}

/// A data plane with connections of its own to let go of when its session closes: a DAX cluster's.
public protocol DynamoDBClosableDataPlane: DynamoDBDataPlane {
    /// Lets go of its connections. Closing it again does nothing.
    func close() async
}

/// What opening a data plane other than the client's needs: a DAX connection's profile, secrets (for its SSH tunnel)
/// and keys, and the region's client.
public struct DynamoDBDataPlaneContext: Sendable {
    public var profile: DynamoDBProfile
    public var secrets: ConnectionSecrets
    public var credentials: any AWSCredentialsProviding
    /// Checks SSH servers' host keys; without one, connections through an SSH tunnel are refused.
    public var sshHostKeys: (any SSHHostKeyVerifier)?
    /// The region's DynamoDB endpoint, for tables' key schemas.
    public var client: DynamoDBClient

    public init(profile: DynamoDBProfile, secrets: ConnectionSecrets, credentials: any AWSCredentialsProviding, sshHostKeys: (any SSHHostKeyVerifier)?,
                client: DynamoDBClient) {
        self.profile = profile
        self.secrets = secrets
        self.credentials = credentials
        self.sshHostKeys = sshHostKeys
        self.client = client
    }
}

/// Opens DynamoDB sessions: the keys from the profile's AWS settings, the endpoint from its deployment, the transport
/// through its SSH tunnel or proxy (or the made-up account's exchange), and for a DAX connection the cluster's data
/// plane. Opening sends nothing to AWS: the first request does, and says why when it fails.
public struct DynamoDBConnector: Sendable {
    /// Answers every request in place of the network (the app's made-up account, tests); nil sends them.
    public let exchange: (any DynamoDBExchange)?
    /// Checks SSH servers' host keys (the app's known hosts); without one, connections through an SSH tunnel are
    /// refused.
    public let sshHostKeys: (any SSHHostKeyVerifier)?
    /// The AWS folder's files that named AWS profiles are read from; nil when the person hasn't allowed PuggleDB to
    /// read the folder.
    public let awsProfileFiles: (any AWSProfileFiles)?
    /// The URLSession sign-ins send AWS STS's, IAM Identity Center's and identity providers' requests through in place
    /// of the connection's own: one that answers them where the network would (the app's made-up account); nil for
    /// the connection's, so they take its SSH tunnel, proxy and TLS settings.
    public var signInSession: URLSession?
    /// The environment AWS keys may come from; tests replace it.
    var environment: @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment }
    /// What opening an SSH tunnel takes besides the profile; tests replace it.
    var sshOptions = DynamoDBTransport.SSHOptions()
    /// Makes the provider of a session's keys; tests replace it.
    var credentialsProvider: @Sendable (DynamoDBSignInContext) async throws -> any AWSCredentialsProviding = { context in
        try await DynamoDBSignIn.credentialsProvider(in: context)
    }

    public init(exchange: (any DynamoDBExchange)? = nil, sshHostKeys: (any SSHHostKeyVerifier)? = nil, awsProfileFiles: (any AWSProfileFiles)? = nil) {
        self.exchange = exchange
        self.sshHostKeys = sshHostKeys
        self.awsProfileFiles = awsProfileFiles
    }

    /// A session for a saved connection; throws for another kind's.
    public func connect(_ saved: SavedConnection, secrets: ConnectionSecrets, interaction: (any DynamoDBSignInInteraction)? = nil) async throws
        -> DynamoDBSession {
        guard let profile = saved.dynamoDB else {
            throw DatabaseError.configuration(message: "This connection isn’t an Amazon DynamoDB connection.")
        }
        return try await connect(profile: profile, secrets: secrets, interaction: interaction)
    }

    /// A session for a profile. Throws `DatabaseError.configuration` with a sentence for settings that can't work (no
    /// region, a missing key, plain HTTP to another Mac), the sign-in's errors, and `CancellationError` when the task
    /// is cancelled.
    public func connect(profile: DynamoDBProfile, secrets: ConnectionSecrets, interaction: (any DynamoDBSignInInteraction)? = nil) async throws
        -> DynamoDBSession {
        // The endpoint is checked first: a mistake there is quicker to fix than one in the keys.
        _ = try DynamoDBEndpoints.endpoint(for: .dynamoDB, profile: profile)
        let context = signInContext(profile: profile, secrets: secrets, interaction: interaction)
        let credentials = try await credentialsProvider(context)
        try Task.checkCancellation()
        let transport = try await openTransport(profile: profile, secrets: secrets)
        route(context, through: transport)
        let client = DynamoDBClient(profile: profile, credentials: credentials, transport: transport)
        guard profile.deployment == .dax else { return DynamoDBSession(profile: profile, client: client) }
        do {
            let dataPlane = try await DAXDataPlaneFactory.open(DynamoDBDataPlaneContext(profile: profile, secrets: secrets, credentials: credentials,
                                                                                         sshHostKeys: sshHostKeys, client: client))
            return DynamoDBSession(profile: profile, client: client, dataPlane: dataPlane)
        } catch {
            transport.close()
            throw error
        }
    }

    /// A client for a profile without opening a session: the made-up account's, or a transport of its own. For Test
    /// Connection's steps and the app's checks before a window opens.
    public func client(profile: DynamoDBProfile, secrets: ConnectionSecrets, credentials: any AWSCredentialsProviding) async throws -> DynamoDBClient {
        DynamoDBClient(profile: profile, credentials: credentials, transport: try await openTransport(profile: profile, secrets: secrets))
    }

    /// A client for a profile without opening a session, signing in as its AWS settings say, with the sign-in's
    /// requests going through the client's transport (its SSH tunnel and proxy): for Test Connection, which then asks it
    /// for the keys (`client.credentials`) step by step. Throws what `connect` throws before it sends anything.
    public func client(profile: DynamoDBProfile, secrets: ConnectionSecrets, interaction: (any DynamoDBSignInInteraction)?) async throws -> DynamoDBClient {
        _ = try DynamoDBEndpoints.endpoint(for: .dynamoDB, profile: profile)
        let context = signInContext(profile: profile, secrets: secrets, interaction: interaction)
        let credentials = try await credentialsProvider(context)
        try Task.checkCancellation()
        let transport = try await openTransport(profile: profile, secrets: secrets)
        route(context, through: transport)
        return DynamoDBClient(profile: profile, credentials: credentials, transport: transport)
    }

    /// What a sign-in works with, its requests going through `signInSession` until the transport is open.
    private func signInContext(profile: DynamoDBProfile, secrets: ConnectionSecrets, interaction: (any DynamoDBSignInInteraction)?)
        -> DynamoDBSignInContext {
        DynamoDBSignInContext(profile: profile, secrets: secrets, interaction: interaction, environment: environment(), awsProfileFiles: awsProfileFiles,
                              session: signInSession)
    }

    /// The made-up account's exchange, or a transport of the profile's own.
    private func openTransport(profile: DynamoDBProfile, secrets: ConnectionSecrets) async throws -> DynamoDBTransport {
        if let exchange { return .exchange(exchange) }
        return try await DynamoDBTransport.open(profile: profile, secrets: secrets, sshHostKeys: sshHostKeys, ssh: sshOptions)
    }

    /// Sends the sign-in's requests through the connection's URLSession from now on (unless `signInSession` answers
    /// them): keys fetched when a request first needs them, and again before they expire, take its SSH tunnel and proxy.
    private func route(_ context: DynamoDBSignInContext, through transport: DynamoDBTransport) {
        guard signInSession == nil, case .session(let session) = transport.route else { return }
        context.send(through: session)
    }
}
