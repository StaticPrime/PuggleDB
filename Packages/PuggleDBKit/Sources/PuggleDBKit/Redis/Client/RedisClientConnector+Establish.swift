import Foundation

extension RedisClientConnector {
    /// A sentinel found where a server was expected.
    struct SentinelFound: Sendable {
        /// What the sentinel said about itself.
        var server: RedisServerInfo
        /// Where it listens.
        var node: RedisNode
        /// "TLS 1.3", or nil without TLS.
        var tlsVersion: String?
        /// The groups it watches.
        var groups: [RedisSentinelGroup]
    }

    /// What connecting found: a session (with INFO as the first connection read it, nil when INFO was refused), or a
    /// sentinel.
    enum Established: Sendable {
        /// A session to the server, with INFO as the first connection read it.
        case session(RedisClientSession, RedisInfo?)
        /// A sentinel, which holds no keys.
        case sentinel(SentinelFound)
    }

    /// Whose credentials connections sign in with.
    enum Credentials: Sendable {
        /// The profile's user and password: the server's own.
        case profile
        /// The sentinels' user and the `sentinelPassword` secret.
        case sentinel
    }

    /// Opens the tunnel, connects to the first host that answers, signs in, and finds out what the server is: Test
    /// Connection's steps up to the database list. With `verifiesNodes` (Test Connection), every primary of a cluster
    /// is connected to as well.
    func establish(_ request: RedisConnectionRequest, steps: StepReporter, verifiesNodes: Bool = false) async throws -> Established {
        let profile = request.profile
        var tunnel: SSHTunnel?
        do {
            tunnel = try await openTunnelIfNeeded(request, steps: steps)
            steps.skipped(.resolving, "Not needed: the connection lists its hosts.")
            if profile.deployment == .sentinel {
                return try await establishThroughSentinels(request, tunnel: tunnel, steps: steps)
            }
            let factory: RedisClientConnectionFactory
            do {
                try Self.checkDeployment(profile)
                factory = try makeFactory(request, tunnel: tunnel, credentials: .profile)
            } catch {
                // Settings that can't work fail the connecting step, before anything is sent.
                steps.running(.connecting, "Connecting to \(profile.hosts.first?.displayString ?? "the server")…")
                throw error
            }
            let opened = try await openFirst(factory, hosts: profile.hosts, database: profile.database, steps: steps)
            let findings: RedisClientServerProbe.Findings
            do {
                findings = try await RedisClientServerProbe.probe(opened.connection, hello: opened.hello, timeout: factory.commandTimeout)
            } catch {
                opened.connection.closeNow()
                steps.running(.serverVersion, "Asking for the server’s version…")
                throw Self.unwrapped(error)
            }
            let server = findings.server
            let table = RedisClientCommandTable()
            let router: any RedisClientRouting
            switch server.mode {
            case .sentinel:
                steps.running(.discovering, "Asking the sentinel which groups it watches…")
                let groups: [RedisSentinelGroup]
                do {
                    groups = try await Self.sentinelMasters(on: opened.connection, timeout: factory.commandTimeout)
                } catch {
                    opened.connection.closeNow()
                    throw Self.unwrapped(error)
                }
                opened.connection.closeNow()
                steps.succeeded(.discovering, RedisSentinelClientReplies.groupsSentence(groups))
                steps.running(.serverVersion, "Asking for the server’s version…")
                steps.succeeded(.serverVersion, RedisClientServerProbe.versionSentence(server))
                await tunnel?.close()
                return .sentinel(SentinelFound(server: server, node: opened.node, tlsVersion: opened.connection.tlsVersion, groups: groups))
            case .cluster where profile.deployment != .standalone:
                steps.running(.discovering, "Reading the cluster’s slots…")
                do {
                    router = try await clusterRouter(opened: opened, factory: factory, profile: profile, table: table)
                } catch {
                    opened.connection.closeNow()
                    throw Self.unwrapped(error)
                }
            case .cluster:
                steps.skipped(.discovering, "Not needed: the connection treats this node of the cluster as a standalone server.")
                router = RedisClientStandaloneRouter(node: opened.node)
            case .standalone:
                if profile.deployment == .cluster {
                    opened.connection.closeNow()
                    steps.running(.discovering, "Reading the cluster’s slots…")
                    throw DatabaseError.configuration(
                        message: "\(opened.node.address) isn’t part of a cluster: its cluster mode is off. Choose Automatic or Standalone in the connection’s settings."
                    )
                }
                steps.skipped(.discovering, "Not needed: a standalone server works on its own.")
                router = RedisClientStandaloneRouter(node: opened.node)
            }
            let session = RedisClientSession(
                profile: profile, server: server, tlsVersion: opened.connection.tlsVersion, tunnel: tunnel, factory: factory, router: router,
                commandGuard: RedisClientCommandGuard(isReadOnly: profile.isReadOnly, table: table), poolSize: poolSize, idleLimit: idleLimit,
                sweepInterval: sweepInterval
            )
            if let cluster = router as? RedisClusterRouter {
                // The seed's connection serves its node when the seed is one of the primaries as they announce themselves
                // (a replica's connections say READONLY first).
                if cluster.map.node(at: opened.node.address)?.role == .primary { await session.adopt(opened.connection) } else { opened.connection.closeNow() }
                do {
                    if verifiesNodes { try await Self.verify(cluster.map.primaries, session: session) }
                } catch {
                    await session.disconnect()
                    throw Self.unwrapped(error)
                }
                steps.succeeded(.discovering, Self.clusterSentence(cluster.map))
            } else {
                await session.adopt(opened.connection)
            }
            steps.running(.serverVersion, "Asking for the server’s version…")
            steps.succeeded(.serverVersion, RedisClientServerProbe.versionSentence(server))
            return .session(session, findings.info)
        } catch {
            await tunnel?.close()
            let mapped: any Error = Task.isCancelled ? CancellationError() : Self.unwrapped(error)
            steps.failCurrent(mapped)
            throw mapped
        }
    }

    // MARK: Clusters

    /// The cluster's router, from the nodes the seed describes. Announced addresses fall back to the seed's host.
    private func clusterRouter(opened: Opened, factory: RedisClientConnectionFactory, profile: RedisProfile, table: RedisClientCommandTable) async throws -> RedisClusterRouter {
        factory.addresses.setFallbackHost(opened.node.host)
        let connection = opened.connection
        let timeout = factory.commandTimeout
        let (nodes, _) = try await RedisClusterSlotMap.read(defaultHost: opened.node.host, prefersTLSPort: profile.usesTLS, usesSlots: false) { commands in
            do {
                return try await connection.exchange(commands, timeout: timeout)
            } catch let failure as RedisClientFailure {
                throw failure.error
            }
        }
        guard nodes.contains(where: { $0.role == .primary && !$0.slots.isEmpty }) else {
            throw DatabaseError.connection(message: "The cluster has no primary that serves slots yet. Assign its slots (or wait for it to finish forming), then connect again.")
        }
        let seeds = profile.hosts.map { RedisNode(host: $0.host.trimmingCharacters(in: .whitespaces), port: $0.port) }
        return RedisClusterRouter(nodes: nodes, seeds: seeds, table: table)
    }

    /// Connects to each of `primaries` at once, so Test Connection proves the Mac reaches every one.
    private static func verify(_ primaries: [RedisNode], session: RedisClientSession) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for primary in primaries {
                group.addTask { _ = try await session.send(RedisCommand("PING"), database: 0, on: primary) }
            }
            try await group.waitForAll()
        }
    }

    /// "Found 3 primaries and 3 replicas serving all 16,384 slots.", or the slots no primary serves.
    static func clusterSentence(_ map: RedisClusterSlotMap) -> String {
        let primaries = map.primaries.count
        let replicas = map.replicas.count
        let found = "Found \(primaries) \(primaries == 1 ? "primary" : "primaries") and \(replicas) \(replicas == 1 ? "replica" : "replicas")"
        let missing = map.missingSlots
        guard !missing.isEmpty else { return found + " serving all 16,384 slots." }
        let ranges = missing.map { $0.count == 1 ? "\($0.lowerBound)" : "\($0.lowerBound)–\($0.upperBound)" }
        let noun = missing.count == 1 && missing[0].count == 1 ? "slot" : "slots"
        return found + ", but no primary serves \(noun) \(ranges.formatted(.list(type: .and)))."
    }

    // MARK: Sentinels

    /// Asks the sentinels for the group's primary, connects to it, and starts the session that follows its failovers.
    private func establishThroughSentinels(_ request: RedisConnectionRequest, tunnel: SSHTunnel?, steps: StepReporter) async throws -> Established {
        let profile = request.profile
        let group = profile.sentinel?.group.trimmingCharacters(in: .whitespaces) ?? ""
        let dataFactory: RedisClientConnectionFactory
        let sentinelFactory: RedisClientConnectionFactory
        do {
            guard !group.isEmpty else {
                throw DatabaseError.configuration(message: "Enter the name of the group the sentinels watch (its master name), or choose another kind of connection.")
            }
            if profile.database < 0 {
                throw DatabaseError.configuration(message: "\(profile.database) isn’t a database number. Redis numbers its databases from 0.")
            }
            dataFactory = try makeFactory(request, tunnel: tunnel, credentials: .profile)
            sentinelFactory = try makeFactory(request, tunnel: tunnel, credentials: .sentinel, addresses: dataFactory.addresses)
        } catch {
            steps.running(.connecting, "Connecting to \(profile.hosts.first?.displayString ?? "the sentinels")…")
            throw error
        }
        let sentinels = profile.hosts.map { RedisNode(host: $0.host.trimmingCharacters(in: .whitespaces), port: $0.port) }
        let sentinelUser = sentinelFactory.username
        let signsIn = sentinelFactory.signsIn
        let reporting = RedisSentinelClientSteps(
            contacting: { sentinel in steps.running(.connecting, "Connecting to the sentinel \(sentinel.address)…") },
            opening: RedisClientOpenSteps(
                connected: { place, tlsVersion in
                    steps.succeeded(.connecting, "Connected to the sentinel \(place)" + (tlsVersion.map { " with \($0)" } ?? "") + ".")
                },
                signingIn: {
                    steps.running(.authenticating, !sentinelUser.isEmpty ? "Signing in to the sentinel as \(sentinelUser)…"
                        : signsIn ? "Signing in to the sentinel with its password…" : "Opening a session with the sentinel…")
                },
                signedIn: { hello in
                    let protocolName = hello.protocolVersion == .resp3 ? "RESP3" : "RESP2"
                    steps.succeeded(.authenticating, !sentinelUser.isEmpty ? "Signed in to the sentinel as \(sentinelUser) (\(protocolName))."
                        : signsIn ? "Signed in to the sentinel with its password (\(protocolName))." : "The sentinel needs no password (\(protocolName)).")
                }
            ),
            asking: { steps.running(.discovering, "Asking the sentinels for \(group)’s primary…") }
        )
        let database = profile.database
        let found = try await RedisSentinelClientDiscovery.discover(
            group: group, sentinels: sentinels, sentinelFactory: sentinelFactory, dataFactory: dataFactory, database: database, keepsConnection: true,
            steps: reporting
        )
        guard let connection = found.connection, let hello = found.hello else {
            throw DatabaseError.connection(message: "The sentinels’ primary for \(group) didn’t keep its connection open. Connect again.")
        }
        steps.succeeded(.discovering, RedisSentinelClientDiscovery.sentence(group: group, found))
        let findings: RedisClientServerProbe.Findings
        do {
            findings = try await RedisClientServerProbe.probe(connection, hello: hello, timeout: dataFactory.commandTimeout)
        } catch {
            connection.closeNow()
            steps.running(.serverVersion, "Asking for the server’s version…")
            throw Self.unwrapped(error)
        }
        let router = RedisSentinelClientRouter(group: group, found: found)
        router.setDiscoverer { [weak router] in
            // The sentinels found so far, after the profile's own.
            var seen = Set<String>()
            let known = (sentinels + (router?.sentinels ?? [])).filter { seen.insert($0.address).inserted }
            return try await RedisSentinelClientDiscovery.discover(
                group: group, sentinels: known, sentinelFactory: sentinelFactory, dataFactory: dataFactory, database: database, keepsConnection: false
            )
        }
        let session = RedisClientSession(
            profile: profile, server: findings.server, tlsVersion: connection.tlsVersion, tunnel: tunnel, factory: dataFactory, router: router,
            commandGuard: RedisClientCommandGuard(isReadOnly: profile.isReadOnly), poolSize: poolSize, idleLimit: idleLimit, sweepInterval: sweepInterval
        )
        await session.adopt(connection)
        router.setWatcher(Task { [weak router] in
            guard let router else { return }
            await RedisSentinelClientRouter.watch(router, factory: sentinelFactory)
        })
        steps.running(.serverVersion, "Asking for the server’s version…")
        steps.succeeded(.serverVersion, RedisClientServerProbe.versionSentence(findings.server))
        return .session(session, findings.info)
    }

    /// The groups the profile's sentinels watch, from the first sentinel that answers.
    func listSentinelGroups(_ request: RedisConnectionRequest) async throws -> [RedisSentinelGroup] {
        let profile = request.profile
        var tunnel: SSHTunnel?
        do {
            tunnel = try await openTunnelIfNeeded(request, steps: StepReporter(nil))
            let factory = try makeFactory(request, tunnel: tunnel, credentials: profile.deployment == .sentinel ? .sentinel : .profile)
            var notes: [String] = []
            for host in profile.hosts {
                let node = RedisNode(host: host.host.trimmingCharacters(in: .whitespaces), port: host.port)
                do {
                    let (connection, _) = try await factory.open(node, database: 0)
                    defer { connection.closeNow() }
                    let groups = try await Self.sentinelMasters(on: connection, timeout: factory.commandTimeout)
                    await tunnel?.close()
                    return groups
                } catch let error as DatabaseError where error.isConnectionFailure && profile.hosts.count > 1 {
                    notes.append(error.errorDescription ?? "Couldn’t reach \(node.address).")
                }
            }
            throw DatabaseError.connection(message: (["None of the sentinels answered."] + notes).joined(separator: " "))
        } catch {
            await tunnel?.close()
            throw Task.isCancelled ? CancellationError() : Self.unwrapped(error)
        }
    }

    // MARK: Steps

    /// The connection and handshake to the first host that takes them.
    struct Opened: Sendable {
        /// The signed-in connection.
        var connection: RedisClientConnection
        /// What its handshake found.
        var hello: RedisClientHello
        /// The host that took it.
        var node: RedisNode
    }

    /// Tries the hosts in order until one connects and signs in. A host that can't be reached (or isn't taking
    /// connections) moves on to the next; settings the server refuses, such as a wrong password, stop there.
    func openFirst(_ factory: RedisClientConnectionFactory, hosts: [RedisHost], database: Int, steps: StepReporter) async throws -> Opened {
        var notes: [String] = []
        let username = factory.username
        let signingIn = !username.isEmpty ? "Signing in as \(username)…" : factory.signsIn ? "Signing in with the password…" : "Opening the session…"
        for host in hosts {
            let node = RedisNode(host: host.host.trimmingCharacters(in: .whitespaces), port: host.port)
            steps.running(.connecting, "Connecting to \(node.address)…")
            let soFar = notes
            let signsIn = factory.signsIn
            let openSteps = RedisClientOpenSteps(
                connected: { place, tlsVersion in
                    let detail = "Connected to \(place)" + (tlsVersion.map { " with \($0)" } ?? "") + "."
                    steps.succeeded(.connecting, ([detail] + soFar).joined(separator: " "))
                },
                signingIn: { steps.running(.authenticating, signingIn) },
                signedIn: { hello in
                    let protocolName = hello.protocolVersion == .resp3 ? "RESP3" : "RESP2"
                    let detail = !username.isEmpty ? "Signed in as \(username) (\(protocolName))."
                        : signsIn ? "Signed in with the password (\(protocolName))."
                        : "Signed in as the default user, which needs no password (\(protocolName))."
                    steps.succeeded(.authenticating, detail)
                }
            )
            do {
                let (connection, hello) = try await factory.open(node, database: database, steps: openSteps)
                return Opened(connection: connection, hello: hello, node: node)
            } catch let error as DatabaseError where error.isConnectionFailure && hosts.count > 1 {
                notes.append(error.errorDescription ?? "Couldn’t reach \(node.address).")
            }
        }
        steps.running(.connecting, "Connecting to \(hosts.map(\.displayString).formatted(.list(type: .and)))…")
        throw DatabaseError.connection(message: (["None of the servers took the connection."] + notes).joined(separator: " "))
    }

    /// Test Connection's first step: the SSH server, its host key and the sign-in, through the proxy when there is one.
    private func openTunnelIfNeeded(_ request: RedisConnectionRequest, steps: StepReporter) async throws -> SSHTunnel? {
        let profile = request.profile
        guard profile.transport == .ssh else {
            steps.skipped(.tunneling, "Not needed: the connection doesn’t use an SSH tunnel.")
            return nil
        }
        guard let ssh = profile.ssh else {
            steps.running(.tunneling, "Opening the SSH tunnel…")
            throw DatabaseError.configuration(message: "Enter the SSH server to connect through, or turn the SSH tunnel off.")
        }
        steps.running(.tunneling, "Connecting to \(HostAddress(host: ssh.host, port: ssh.port).displayString)…")
        let proxy = try profile.proxy.map { settings throws(DatabaseError) in try ProxyOptions(settings: settings, secrets: request.secrets) }
        let tunnel = try await SSHTunnel.open(
            ssh, secrets: request.secrets, proxy: proxy, hostKeys: sshHostKeys, connectTimeout: Self.connectTimeout(profile), appVersion: appVersion,
            algorithms: sshAlgorithms, openStream: sshStreamOpener
        )
        steps.succeeded(.tunneling, "Signed in to \(tunnel.host) as \(tunnel.username), host key \(tunnel.hostKey.fingerprint).")
        return tunnel
    }

    // MARK: Settings

    /// Everything a session's connections are opened with, checked before anything is sent.
    func makeFactory(_ request: RedisConnectionRequest, tunnel: SSHTunnel?, credentials: Credentials,
                     addresses: RedisClientAddressMap = RedisClientAddressMap()) throws -> RedisClientConnectionFactory {
        let profile = request.profile
        let secrets = request.secrets
        guard !profile.hosts.isEmpty else { throw DatabaseError.configuration(message: "Add at least one host.") }
        for host in profile.hosts {
            let name = host.host.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { throw DatabaseError.configuration(message: "A host is empty. Enter the server’s host name or address.") }
            guard (1...65_535).contains(host.port) else {
                throw DatabaseError.configuration(message: "\(host.port) isn’t a valid port for \(name). Use a number from 1 to 65535.")
            }
        }
        guard profile.database >= 0 else {
            throw DatabaseError.configuration(message: "\(profile.database) isn’t a database number. Redis numbers its databases from 0.")
        }
        let tls = profile.usesTLS ? try TLSOptions(settings: profile.tls, secrets: secrets) : nil
        let proxy = profile.usesSSH ? nil : try profile.proxy.map { settings throws(DatabaseError) in try ProxyOptions(settings: settings, secrets: secrets) }
        let serverName = profile.tlsServerName?.trimmingCharacters(in: .whitespaces)
        let streams = RedisClientStreamOpener(
            proxy: proxy, tunnel: tunnel, tls: tls, tlsServerName: serverName?.isEmpty == false ? serverName : nil, wrap: streamWrapper
        )
        let username: String
        let password: String?
        switch credentials {
        case .profile:
            username = profile.username
            password = secrets.password
        case .sentinel:
            username = profile.sentinel?.username ?? ""
            password = secrets.sentinelPassword
        }
        return RedisClientConnectionFactory(
            streams: streams, username: username.trimmingCharacters(in: .whitespaces), password: password, clientName: profile.clientName ?? "PuggleDB",
            connectTimeout: Self.connectTimeout(profile), commandTimeout: Self.commandTimeout(profile), preference: profile.protocolPreference,
            addresses: addresses, isSentinel: credentials == .sentinel
        )
    }

    /// Settings a deployment can't work with: a cluster has only database 0.
    static func checkDeployment(_ profile: RedisProfile) throws {
        if profile.deployment == .cluster, profile.database != 0 {
            throw DatabaseError.configuration(message: "A cluster has only database 0. Choose database 0 in the connection’s settings.")
        }
    }

    /// Seconds per server, from connecting to signed in: 15 by default, at least 2.
    static func connectTimeout(_ profile: RedisProfile) -> Duration {
        .seconds(max(profile.connectTimeoutSeconds ?? 15, 2))
    }

    /// Seconds to wait for a reply: 30 by default, none for 0.
    static func commandTimeout(_ profile: RedisProfile) -> Duration? {
        guard let seconds = profile.commandTimeoutSeconds else { return .seconds(30) }
        return seconds <= 0 ? nil : .seconds(seconds)
    }

    // MARK: Helpers

    /// `SENTINEL MASTERS` on a connection, read into groups.
    static func sentinelMasters(on connection: RedisClientConnection, timeout: Duration?) async throws -> [RedisSentinelGroup] {
        let reply = try await connection.exchange([RedisCommand("SENTINEL", "MASTERS")], timeout: timeout)[0]
        if let error = reply.error {
            if RedisClientConnectionFactory.isUnknownCommand(error) {
                throw DatabaseError.configuration(
                    message: "\(connection.place) isn’t a sentinel: it doesn’t know SENTINEL MASTERS. Check the host and port (sentinels usually listen on 26379)."
                )
            }
            throw DatabaseError.configuration(message: "\(connection.place) won’t list the groups it watches: \(error.text)")
        }
        return RedisSentinelClientReplies.groups(from: reply)
    }

    /// The sentence `connect` throws for a sentinel.
    static func sentinelError(_ sentinel: SentinelFound) -> DatabaseError {
        let watched = sentinel.groups.isEmpty
            ? "It watches no groups yet."
            : "Choose the Sentinel deployment and one of the groups it watches: \(sentinel.groups.map(\.name).formatted(.list(type: .or)))."
        return .configuration(message: "\(sentinel.node.address) is a Redis Sentinel, not a server that holds keys. \(watched)")
    }

    /// A connection's internal failure as the error it carries.
    static func unwrapped(_ error: any Error) -> any Error {
        (error as? RedisClientFailure)?.error ?? error
    }
}
