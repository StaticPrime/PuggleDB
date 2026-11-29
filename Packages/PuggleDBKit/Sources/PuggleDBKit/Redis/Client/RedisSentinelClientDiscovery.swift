import Foundation

/// What the sentinels said about a group, and its primary.
struct RedisSentinelClientFound: Sendable {
    /// The primary, which said it's the primary.
    var primary: RedisNode
    /// Its replicas that the sentinels consider up.
    var replicas: [RedisNode]
    /// The sentinel that answered, then the others it knows.
    var sentinels: [RedisNode]
    /// A signed-in connection to the primary, which said it's the primary, for the session to keep; nil when it wasn't
    /// kept.
    var connection: RedisClientConnection?
    /// What the primary's handshake found.
    var hello: RedisClientHello?
}

/// What Test Connection wants to hear while the sentinels are asked.
struct RedisSentinelClientSteps: Sendable {
    /// A sentinel is about to be tried.
    var contacting: @Sendable (_ sentinel: RedisNode) -> Void
    /// The sentinel connection's own steps (connected, signing in, signed in).
    var opening: RedisClientOpenSteps
    /// The sentinel is about to be asked for the group's primary.
    var asking: @Sendable () -> Void
}

/// Finds a group's primary through its sentinels.
///
/// The sentinels are tried in order (a sentinel that can't be reached moves on to the next; one that refuses the
/// sign-in stops there), signing in with the sentinels' own user and password. The first that answers names the
/// primary (`SENTINEL GET-MASTER-ADDR-BY-NAME`), its replicas (`SENTINEL REPLICAS`, or `SLAVES` before Redis 5) and
/// the other sentinels (`SENTINEL SENTINELS`). The primary is then connected to with the profile's own user and
/// password, and asked `ROLE`: while it doesn't say it's the primary (a failover under way), or can't be reached, the
/// sentinels are asked again, waiting a quarter of a second, then twice as long each time up to 2 seconds, for at most
/// twice the connect timeout (10 seconds at least). A primary whose user may not run `ROLE` is taken at the
/// sentinels' word. Addresses the sentinels announce are reached as `RedisClientAddressMap` says, falling back to the
/// host of the sentinel that answered.
enum RedisSentinelClientDiscovery {
    /// The group's primary, its replicas and sentinels, asking `sentinels` in order (signing in with
    /// `sentinelFactory`) and connecting to the primary with `dataFactory`, in `database`; the connection is kept when
    /// `keepsConnection`. Throws `DatabaseError` with a sentence.
    static func discover(group: String, sentinels: [RedisNode], sentinelFactory: RedisClientConnectionFactory, dataFactory: RedisClientConnectionFactory,
                         database: Int, keepsConnection: Bool, steps: RedisSentinelClientSteps? = nil) async throws -> RedisSentinelClientFound {
        let clock = ContinuousClock()
        let deadline = clock.now + max(dataFactory.connectTimeout * 2, .seconds(10))
        var delay = Duration.milliseconds(250)
        var reporting = steps
        while true {
            let answer = try await ask(group: group, sentinels: sentinels, factory: sentinelFactory, steps: reporting)
            reporting = nil
            dataFactory.addresses.setFallbackHost(answer.answeredBy.host)
            let problem: String
            do {
                let (connection, hello) = try await dataFactory.open(answer.primary, database: database)
                let role: RedisValue
                do {
                    role = try await connection.exchange([RedisCommand("ROLE")], timeout: dataFactory.commandTimeout)[0]
                } catch let failure as RedisClientFailure {
                    throw failure.error
                }
                if role.error != nil || role.elements?.first?.string?.lowercased() == "master" {
                    if !keepsConnection { connection.closeNow() }
                    return RedisSentinelClientFound(
                        primary: answer.primary, replicas: answer.replicas, sentinels: answer.sentinels,
                        connection: keepsConnection ? connection : nil, hello: hello
                    )
                }
                connection.closeNow()
                problem = "it says it’s a replica"
            } catch let error as DatabaseError where error.isConnectionFailure {
                let reason = (error.errorDescription ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "."))
                problem = reason.isEmpty ? "PuggleDB couldn’t reach it" : "PuggleDB couldn’t reach it (\(reason))"
            }
            guard clock.now + delay < deadline else {
                throw DatabaseError.connection(
                    message: "The sentinels name \(answer.primary.address) as \(group)’s primary, but \(problem). A failover may be under way; try again in a moment."
                )
            }
            try await Task.sleep(for: delay)
            delay = min(delay * 2, .seconds(2))
        }
    }

    /// What the first sentinel that answers says about the group.
    private struct Answer: Sendable {
        var primary: RedisNode
        var replicas: [RedisNode]
        var sentinels: [RedisNode]
        var answeredBy: RedisNode
    }

    private static func ask(group: String, sentinels: [RedisNode], factory: RedisClientConnectionFactory, steps: RedisSentinelClientSteps?) async throws -> Answer {
        var notes: [String] = []
        for sentinel in sentinels {
            steps?.contacting(sentinel)
            do {
                let (connection, _) = try await factory.open(sentinel, database: 0, steps: steps?.opening)
                defer { connection.closeNow() }
                steps?.asking()
                return try await answer(group: group, sentinel: sentinel, connection: connection, timeout: factory.commandTimeout)
            } catch let error as DatabaseError where error.isConnectionFailure {
                notes.append(error.errorDescription ?? "Couldn’t reach \(sentinel.address).")
            }
        }
        // One sentinel's own sentence says it best; several get a summary first.
        if notes.count == 1, let only = notes.first { throw DatabaseError.connection(message: only) }
        throw DatabaseError.connection(message: (["None of the sentinels answered."] + notes).joined(separator: " "))
    }

    private static func answer(group: String, sentinel: RedisNode, connection: RedisClientConnection, timeout: Duration?) async throws -> Answer {
        func exchange(_ commands: [RedisCommand]) async throws -> [RedisValue] {
            do {
                return try await connection.exchange(commands, timeout: timeout)
            } catch let failure as RedisClientFailure {
                throw failure.error
            }
        }
        let name = RedisArgument(group)
        let replies = try await exchange([
            RedisCommand("SENTINEL", "GET-MASTER-ADDR-BY-NAME", name), RedisCommand("SENTINEL", "REPLICAS", name), RedisCommand("SENTINEL", "SENTINELS", name),
        ])
        if let error = replies[0].error {
            if RedisClientConnectionFactory.isUnknownCommand(error) {
                throw DatabaseError.configuration(
                    message: "\(sentinel.address) isn’t a sentinel: it doesn’t know SENTINEL GET-MASTER-ADDR-BY-NAME. Check the host and port (sentinels usually listen on 26379)."
                )
            }
            throw DatabaseError.configuration(message: "\(sentinel.address) won’t say which server is \(group)’s primary: \(error.text)")
        }
        guard let address = replies[0].elements, address.count >= 2, let port = address[1].int else {
            let masters = (try? await exchange([RedisCommand("SENTINEL", "MASTERS")]))?.first
            let names = RedisSentinelClientReplies.groups(from: masters ?? .null).map(\.name)
            let watched = names.isEmpty ? "They watch no groups yet." : "They watch \(names.map { "“\($0)”" }.formatted(.list(type: .and)))."
            throw DatabaseError.configuration(message: "The sentinels don’t watch a group named “\(group)”. \(watched) Check the group’s name in the connection’s settings.")
        }
        let primary = RedisNode(host: host(address[0], fallback: sentinel.host), port: Int(port), role: .primary)
        var replicaReply = replies[1]
        if replicaReply.error != nil {
            // Before Redis 5, replicas were slaves.
            replicaReply = (try? await exchange([RedisCommand("SENTINEL", "SLAVES", name)]))?.first ?? .null
        }
        let replicas = (replicaReply.elements ?? []).compactMap { entry -> RedisNode? in
            guard let port = entry.field("port")?.int else { return nil }
            let flags = (entry.field("flags")?.string ?? "").split(separator: ",")
            guard !flags.contains(where: { ["s_down", "o_down", "disconnected"].contains($0) }) else { return nil }
            return RedisNode(host: host(entry.field("ip") ?? .null, fallback: sentinel.host), port: Int(port), role: .replica, primaryID: primary.address)
        }
        let others = (replies[2].elements ?? []).compactMap { entry -> RedisNode? in
            guard let port = entry.field("port")?.int else { return nil }
            return RedisNode(host: host(entry.field("ip") ?? .null, fallback: sentinel.host), port: Int(port))
        }
        var seen = Set([sentinel.address])
        return Answer(primary: primary, replicas: replicas, sentinels: [sentinel] + others.filter { seen.insert($0.address).inserted }, answeredBy: sentinel)
    }

    /// A host the sentinels announce, or the sentinel's own when they announce none.
    private static func host(_ value: RedisValue, fallback: String) -> String {
        guard let text = value.string, !text.isEmpty, text != "?" else { return fallback }
        return text
    }

    /// "The sentinels’ primary for mymaster is 10.0.0.5:6379, with 1 replica."
    static func sentence(group: String, _ found: RedisSentinelClientFound) -> String {
        let replicas = found.replicas.count == 1 ? "1 replica" : "\(found.replicas.count) replicas"
        return "The sentinels’ primary for \(group) is \(found.primary.address), with \(replicas)."
    }
}
