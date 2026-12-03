import Foundation

/// PuggleDBKit's own Redis client: RESP2 and RESP3 over Network.framework, with TLS, SSH tunnels and proxies, ACL
/// sign-in, pipelines and pooled connections, clusters and primaries found through sentinels.
///
/// - Hosts are tried in order: one that can't be reached moves on to the next; a refused sign-in stops there.
/// - `.automatic` works with what the server turns out to be: a cluster's nodes when its cluster mode is on
///   (`RedisClusterRouter`), else the server alone. `.standalone` keeps to the server (a cluster node's redirects come
///   back as errors); `.cluster` refuses a server whose cluster mode is off.
/// - `.sentinel` treats the profile's hosts as sentinels, signing in to them with the sentinels' user and the
///   `sentinelPassword` secret, and to the primary they name (and its replicas) with the profile's own user and
///   password. The TLS settings, SSH tunnel and proxy apply to the sentinels and the data servers alike. The session
///   follows failovers (`RedisSentinelClientRouter`).
/// - Addresses a cluster or the sentinels announce are reached as `RedisClientAddressMap` says: the announced host
///   first, then the host the session reached first with the announced port.
/// - TLS starts with the first byte (`rediss://`): it sends the profile's TLS server name (SNI), else the host's name,
///   and checks the certificate against that name, with the profile's CA certificate as the only authority when it has
///   one, a client certificate when it uses one, and the checks it turns off (invalid certificates, invalid host names).
/// - Each connection signs in with `HELLO 3` (RESP3) when the profile's protocol allows it, falling back to RESP2
///   (`AUTH`, `CLIENT SETNAME`) on servers before 6.0 or ones that refuse `HELLO`; it then selects its database. It
///   gives itself the profile's client name ("PuggleDB" when there's none).
/// - The connect timeout (15 seconds unless the profile says, at least 2) covers each server from connecting to signed
///   in; the command timeout (30 seconds unless the profile says, 0 for none) covers each reply, plus what a blocking
///   command (`BLPOP`, `XREAD … BLOCK`, `WAIT`…) may wait on the server.
/// - The first connection finds out what the server is (`RedisClientServerProbe`). A sentinel reached as a standalone
///   server fails `connect` with a sentence saying so, while Test Connection lists the groups it watches.
/// - A refused sign-in throws `DatabaseError.configuration` with advice; an unreachable server, a lost connection or a
///   reply that didn't come in time throws `DatabaseError.connection`. Error replies throw `RedisError`.
public struct RedisClientConnector: RedisConnector {
    /// Checks SSH servers' host keys (the app's known hosts); without one, SSH connections are refused.
    public let sshHostKeys: (any SSHHostKeyVerifier)?
    /// PuggleDB's version, sent in the SSH client banner.
    public let appVersion: String
    /// Opens the byte stream to an SSH server: TCP through Network.framework (with PuggleDB’s own SOCKS5 handshake,
    /// which keeps the server’s version line), or an in-process server in tests.
    var sshStreamOpener: SSHTunnel.StreamOpener = SSHTunnel.networkStreamsWithOwnSOCKS
    /// The SSH algorithms offered; tests narrow them.
    var sshAlgorithms = SSHAlgorithmPreferences()
    /// Pooled connections per server and database; tests change it.
    var poolSize = RedisClientSession.poolSize
    /// How long an idle pooled connection is kept; tests shorten it.
    var idleLimit = RedisClientSession.idleLimit
    /// How often idle connections are looked for; tests shorten it.
    var sweepInterval = RedisClientSession.sweepInterval
    /// Wraps every Redis connection's stream; tests watch what the network says with it, or make it refuse a write.
    var streamWrapper: (@Sendable (any RedisClientStream) -> any RedisClientStream)?

    /// A connector that sends `appVersion` in the SSH client banner and checks SSH host keys with `sshHostKeys`.
    public init(appVersion: String, sshHostKeys: (any SSHHostKeyVerifier)? = nil) {
        self.appVersion = appVersion
        self.sshHostKeys = sshHostKeys
    }

    /// Connects with settings that may not be saved yet, reporting each step: `tunneling` (or skipped), `resolving`
    /// (skipped), `connecting` (with the TLS version), `authenticating`, `discovering` (skipped for a standalone server;
    /// a sentinel's groups), `serverVersion` and `listingDatabases` (the keys in each database). Then disconnects.
    /// Throws the failing step's error after reporting it.
    public func test(_ request: RedisConnectionRequest, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws -> RedisTestResult {
        let steps = StepReporter(progress)
        let established = try await establish(request, steps: steps, verifiesNodes: true)
        switch established {
        case .sentinel(let sentinel):
            steps.skipped(.listingDatabases, "Not needed: a sentinel holds no keys. Choose one of the groups it watches to connect to.")
            return RedisTestResult(server: sentinel.server, topology: .standalone(sentinel.node), tlsVersion: sentinel.tlsVersion,
                                   sentinelGroups: sentinel.groups)
        case .session(let session, let info):
            do {
                steps.running(.listingDatabases, "Counting the keys in each database…")
                let keyspace = try await keyspace(of: session, info: info)
                steps.succeeded(.listingDatabases, keyspace.map {
                    RedisClientServerProbe.keyspaceSentence($0, databaseCount: session.server.databaseCount)
                } ?? "The server didn’t say how many keys its databases hold: this user may not run INFO or DBSIZE.")
                let topology = await session.topology
                await session.disconnect()
                return RedisTestResult(server: session.server, topology: topology, tlsVersion: session.tlsVersion, keyspace: keyspace ?? [])
            } catch {
                let mapped: any Error = Task.isCancelled ? CancellationError() : error
                steps.failCurrent(mapped)
                await session.disconnect()
                throw mapped
            }
        }
    }

    /// A live session to the profile's first host that answers. Throws `DatabaseError` with a sentence, or
    /// `CancellationError`.
    public func connect(_ request: RedisConnectionRequest) async throws -> any RedisSession {
        switch try await establish(request, steps: StepReporter(nil)) {
        case .session(let session, _):
            return session
        case .sentinel(let sentinel):
            throw Self.sentinelError(sentinel)
        }
    }

    /// The groups the profile's sentinels watch (`SENTINEL MASTERS` on the first one that answers), signing in with the
    /// sentinels' user and password for a Sentinel connection, else the profile's own.
    public func sentinelGroups(_ request: RedisConnectionRequest) async throws -> [RedisSentinelGroup] {
        try await listSentinelGroups(request)
    }

    /// The keys in each database: INFO's keyspace section, or when INFO was refused, `DBSIZE` in the profile's
    /// database; nil when neither is allowed.
    private func keyspace(of session: RedisClientSession, info: RedisInfo?) async throws -> [RedisKeyspaceEntry]? {
        if let info { return info.keyspace }
        let database = session.server.mode == .cluster ? 0 : session.profile.database
        do {
            let keys = try await session.send(RedisCommand("DBSIZE"), database: database)
            return (keys.int ?? 0) > 0 ? [RedisKeyspaceEntry(database: database, keys: Int(keys.int ?? 0))] : []
        } catch is RedisError {
            return nil
        }
    }
}
