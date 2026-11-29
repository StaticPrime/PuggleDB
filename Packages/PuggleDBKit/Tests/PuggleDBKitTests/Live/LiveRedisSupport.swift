import Foundation
@testable import PuggleDBKit

/// The Redis client's live suites run only when environment variables name servers (each a `redis://` or `rediss://`
/// string whose password is used as the secret), so plain `swift test` passes anywhere. With Docker, from
/// `Packages/PuggleDBKit/Tests/PuggleDBKitTests/Fixtures/RedisTLS` (for the certificates):
///
///     docker run -d --rm --name puggledb-test-redis -p 127.0.0.1:56400:6379 redis:8
///     docker run -d --rm --name puggledb-test-redis-auth -p 127.0.0.1:56401:6379 redis:8 redis-server --requirepass pug \
///         --user reader on '>readerpass' '~*' '&*' '+@read' '+@connection' '+@pubsub' '-@dangerous'
///     docker run -d --rm --name puggledb-test-redis-tls -p 127.0.0.1:56402:6380 -v "$PWD":/tls:ro redis:8 redis-server --port 0 \
///         --tls-port 6380 --tls-cert-file /tls/server.pem --tls-key-file /tls/server-key.pem --tls-ca-cert-file /tls/ca.pem \
///         --tls-auth-clients yes
///     docker run -d --rm --name puggledb-test-redis-62 -p 127.0.0.1:56403:6379 redis:6.2-alpine
///     docker run -d --rm --name puggledb-test-redis-5 -p 127.0.0.1:56404:6379 redis:5-alpine redis-server --requirepass pug
///
/// - `PUGGLEDB_LIVE_REDIS_URI`: Redis 8 without a password, `redis://127.0.0.1:56400` (see `RedisLive`).
/// - `PUGGLEDB_LIVE_REDIS_AUTH_URI`: a Redis 8 with a password, `redis://:pug@127.0.0.1:56401`; with
///   `PUGGLEDB_LIVE_REDIS_ACL_URI`, an ACL user of it who may read but not write, nor run `INFO`, `CONFIG` or
///   `MODULE LIST`: `redis://reader:readerpass@127.0.0.1:56401`.
/// - `PUGGLEDB_LIVE_REDIS_TLS_URI`: a Redis 8 that takes only TLS and asks for a client certificate, with the
///   RedisTLS fixture's identities: `rediss://localhost:56402`. Optional: `PUGGLEDB_LIVE_REDIS_TLS_CA` (the CA's PEM
///   file; the fixture's `ca.pem` when unset), `PUGGLEDB_LIVE_REDIS_TLS_CLIENT_P12` and
///   `PUGGLEDB_LIVE_REDIS_TLS_CLIENT_P12_PASSWORD` (the fixture's `client.p12` when unset).
/// - `PUGGLEDB_LIVE_REDIS_62_URI`: Redis 6.2, `redis://127.0.0.1:56403`.
/// - `PUGGLEDB_LIVE_REDIS_5_URI`: Redis 5 (no `HELLO`, no users) with a password, `redis://:pug@127.0.0.1:56404`.
///
/// A cluster and a group of sentinels each run in one container, every server on a port of its own published as it
/// is, announcing 127.0.0.1 (a Mac can't reach containers' own addresses); the cluster's bus ports stay inside the
/// container, which is why Redis 8.12's protection of an unencrypted bus can be turned off:
///
///     docker run -d --rm --name puggledb-test-redis-cluster -p 127.0.0.1:56410-56415:56410-56415 redis:8 sh -c '
///       for port in 56410 56411 56412 56413 56414 56415; do
///         redis-server --port $port --cluster-enabled yes --cluster-port $((port - 40000)) --cluster-bus-port-protected-mode no \
///           --cluster-config-file /data/nodes-$port.conf --cluster-announce-ip 127.0.0.1 --cluster-node-timeout 3000 --save "" \
///           --appendonly no --daemonize yes --logfile /data/$port.log
///       done
///       exec tail -F /data/56410.log'
///     docker run -d --rm --name puggledb-test-redis-sentinel -p 127.0.0.1:56420-56424:56420-56424 redis:8 sh -c '
///       redis-server --port 56420 --requirepass pug --masterauth pug --replica-announce-ip 127.0.0.1 --save "" --daemonize yes --logfile /data/56420.log
///       redis-server --port 56421 --requirepass pug --masterauth pug --replicaof 127.0.0.1 56420 --replica-announce-ip 127.0.0.1 --save "" \
///         --daemonize yes --logfile /data/56421.log
///       for port in 56422 56423 56424; do
///         printf "port $port\nsentinel announce-ip 127.0.0.1\nsentinel announce-port $port\nsentinel monitor mymaster 127.0.0.1 56420 2\n" > /data/s-$port.conf
///         printf "sentinel auth-pass mymaster pug\nsentinel down-after-milliseconds mymaster 3000\nsentinel failover-timeout mymaster 10000\n" >> /data/s-$port.conf
///         printf "requirepass sentinelpw\nsentinel sentinel-pass sentinelpw\n" >> /data/s-$port.conf
///         redis-sentinel /data/s-$port.conf --daemonize yes --logfile /data/s-$port.log
///       done
///       exec tail -F /data/56420.log'
///
/// - `PUGGLEDB_LIVE_REDIS_CLUSTER_URI`: the cluster's nodes, the first half to be its primaries and the rest their
///   replicas: `redis://127.0.0.1:56410,127.0.0.1:56411,127.0.0.1:56412,127.0.0.1:56413,127.0.0.1:56414,127.0.0.1:56415`.
///   The suite forms the cluster itself on its first run (`RedisLiveCluster.formIfNeeded`), with PuggleDB's own client.
/// - `PUGGLEDB_LIVE_REDIS_SENTINEL_URI`: the sentinels, with the data servers' password:
///   `redis://:pug@127.0.0.1:56422,127.0.0.1:56423,127.0.0.1:56424`, with `PUGGLEDB_LIVE_REDIS_SENTINEL_GROUP` (`mymaster`)
///   and `PUGGLEDB_LIVE_REDIS_SENTINEL_PASSWORD` (`sentinelpw`). The failover test leaves the other server as primary;
///   the suite works with either.
enum RedisLiveServers {
    static let environment = ProcessInfo.processInfo.environment

    static var authURI: String? { environment["PUGGLEDB_LIVE_REDIS_AUTH_URI"] }
    static var aclURI: String? { environment["PUGGLEDB_LIVE_REDIS_ACL_URI"] }
    static var tlsURI: String? { environment["PUGGLEDB_LIVE_REDIS_TLS_URI"] }
    static var tlsCAPath: String? { environment["PUGGLEDB_LIVE_REDIS_TLS_CA"] }
    static var tlsClientP12Path: String? { environment["PUGGLEDB_LIVE_REDIS_TLS_CLIENT_P12"] }
    static var tlsClientP12Password: String? { environment["PUGGLEDB_LIVE_REDIS_TLS_CLIENT_P12_PASSWORD"] }
    static var redis62URI: String? { environment["PUGGLEDB_LIVE_REDIS_62_URI"] }
    static var redis5URI: String? { environment["PUGGLEDB_LIVE_REDIS_5_URI"] }
    static var clusterURI: String? { environment["PUGGLEDB_LIVE_REDIS_CLUSTER_URI"] }
    static var sentinelURI: String? { environment["PUGGLEDB_LIVE_REDIS_SENTINEL_URI"] }
    static var sentinelGroup: String { environment["PUGGLEDB_LIVE_REDIS_SENTINEL_GROUP"] ?? "mymaster" }
    static var sentinelPassword: String? { environment["PUGGLEDB_LIVE_REDIS_SENTINEL_PASSWORD"] }

    static let connector = RedisClientConnector(appVersion: "0.0.0-tests")

    /// A request for `uri` with its password as the secret; `configure` changes the profile after.
    static func request(_ uri: String, secrets: ConnectionSecrets? = nil, _ configure: (inout RedisProfile) -> Void = { _ in }) throws -> RedisConnectionRequest {
        var (profile, password) = try RedisConnectionString.parse(uri)
        profile.name = "Live test"
        profile.connectTimeoutSeconds = profile.connectTimeoutSeconds ?? 10
        configure(&profile)
        var allSecrets = secrets ?? ConnectionSecrets()
        if allSecrets.password == nil { allSecrets.password = password }
        return RedisConnectionRequest(profile: profile, secrets: allSecrets)
    }

    static func connect(_ uri: String, _ configure: (inout RedisProfile) -> Void = { _ in }) async throws -> any RedisSession {
        try await connector.connect(try request(uri, configure))
    }

    /// The TLS server's CA certificate: the environment's file, else the fixture's.
    static func tlsCA() throws -> CACertificate {
        if let path = tlsCAPath { return try Live.pem(at: path) }
        return try RedisTestTLS.ca()
    }

    /// The client certificate the TLS server accepts, as secrets.
    static func tlsClientSecrets() throws -> ConnectionSecrets {
        if let path = tlsClientP12Path {
            return ConnectionSecrets(clientCertificate: try Data(contentsOf: URL(fileURLWithPath: path)), clientCertificatePassword: tlsClientP12Password ?? "")
        }
        return ConnectionSecrets(clientCertificate: try RedisTestTLS.data("client.p12"), clientCertificatePassword: RedisTestTLS.password)
    }

    /// The connections named `name` in `CLIENT LIST`, by their IDs.
    static func clients(named name: String, on session: any RedisSession) async throws -> [Int64] {
        let list = try await session.send(RedisCommand("CLIENT", "LIST"), database: 0).string ?? ""
        return list.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = RedisInfo.properties(line.replacingOccurrences(of: " ", with: ","))
            guard fields["name"] == name else { return nil }
            return fields["id"].flatMap { Int64($0) }
        }
    }
}

/// Forms the live cluster from its nodes with PuggleDB's own client, once: slots for the first half, `CLUSTER MEET`
/// for every node, and the second half replicating the first.
enum RedisLiveCluster {
    /// The cluster's nodes, in the order `PUGGLEDB_LIVE_REDIS_CLUSTER_URI` lists them.
    static func hosts() throws -> [RedisHost] {
        guard let uri = RedisLiveServers.clusterURI else { return [] }
        return try RedisConnectionString.parse(uri).profile.hosts
    }

    /// A request for the cluster, seeded with its first node.
    static func request(_ configure: (inout RedisProfile) -> Void = { _ in }) throws -> RedisConnectionRequest {
        try RedisLiveServers.request(RedisLiveServers.clusterURI ?? "") { profile in
            profile.hosts = Array(profile.hosts.prefix(1))
            configure(&profile)
        }
    }

    private static let formed = LockedValue(false)

    /// Forms the cluster unless it has formed already, and waits until every node says it's ready.
    static func formIfNeeded() async throws {
        if formed.value { return }
        let hosts = try hosts()
        guard hosts.count >= 2 else { throw DatabaseError.configuration(message: "The live cluster needs at least two nodes.") }
        var opened: [any RedisSession] = []
        for host in hosts {
            opened.append(try await RedisLiveServers.connector.connect(try RedisLiveServers.request("redis://\(host.host):\(host.port)") {
                $0.deployment = .standalone
            }))
        }
        let sessions = opened
        do {
            try await form(hosts, sessions)
        } catch {
            for session in sessions { await session.disconnect() }
            throw error
        }
        for session in sessions { await session.disconnect() }
        formed.set(true)
    }

    private static func form(_ hosts: [RedisHost], _ sessions: [any RedisSession]) async throws {
        func send(_ index: Int, _ arguments: [String]) async throws -> RedisValue {
            try await sessions[index].send(RedisCommand(arguments: arguments.map { Data($0.utf8) }), database: 0)
        }
        func info(_ index: Int) async throws -> RedisInfo {
            RedisInfo(parsing: try await send(index, ["CLUSTER", "INFO"]).string ?? "")
        }
        if try await info(0)["cluster_state"] == "ok", try await info(0)["cluster_known_nodes"] == String(hosts.count) { return }
        let primaries = hosts.count / 2
        var ids: [String] = []
        var busPorts: [String] = []
        for index in hosts.indices {
            ids.append(try await send(index, ["CLUSTER", "MYID"]).string ?? "")
            busPorts.append(try await send(index, ["CONFIG", "GET", "cluster-port"]).field("cluster-port")?.string ?? String(hosts[index].port + 10_000))
        }
        let share = Double(RedisSlots.count) / Double(primaries)
        for primary in 0..<primaries {
            let first = Int((Double(primary) * share).rounded())
            let last = Int((Double(primary + 1) * share).rounded()) - 1
            _ = try? await send(primary, ["CLUSTER", "ADDSLOTSRANGE", String(first), String(last)])
        }
        for index in hosts.indices.dropFirst() {
            _ = try await send(0, ["CLUSTER", "MEET", hosts[index].host, String(hosts[index].port), busPorts[index]])
        }
        try await waitFor("every node to know the others") {
            for index in hosts.indices {
                let nodes = try await send(index, ["CLUSTER", "NODES"]).string ?? ""
                if nodes.split(whereSeparator: \.isNewline).count < hosts.count { return false }
            }
            return true
        }
        for replica in primaries..<hosts.count {
            let primary = (replica - primaries) % primaries
            try await waitFor("node \(replica) to replicate node \(primary)") {
                (try? await send(replica, ["CLUSTER", "REPLICATE", ids[primary]])) != nil
            }
        }
        try await waitFor("the cluster to be ready") {
            for index in hosts.indices where try await info(index)["cluster_state"] != "ok" { return false }
            return true
        }
    }

    /// Waits up to 30 seconds for `condition`, checking every 200 ms.
    private static func waitFor(_ what: String, _ condition: () async throws -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(30)
        while clock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw DatabaseError.connection(message: "The live cluster didn’t get ready: waited 30 seconds for \(what).")
    }
}
