import Foundation

/// Finds out what a server is and can do, on a session's first connection.
///
/// - `INFO` gives the version (`redis_version`), the mode (`redis_mode`: standalone, cluster or sentinel, or
///   `cluster_enabled:1` in its cluster section), the name a
///   server other than Redis gives itself (`server_name`) and the keys in each database. When `INFO` is refused (ACL
///   users without `@dangerous`, some managed services), `HELLO` says the version, mode and name instead.
/// - `CONFIG GET databases` gives the number of logical databases: 16 when `CONFIG` is refused, 1 in a cluster.
/// - `MODULE LIST` gives the modules and their versions (Redis 8 lists the ones it has built in: search, ReJSON,
///   timeseries, bf and vectorset). When it's refused or lists none, `HELLO`'s modules are used, and failing those,
///   `COMMAND INFO` on one command of each module (`FT._LIST`, `JSON.GET`, `TS.RANGE`, `BF.ADD`, `VADD`,
///   `GRAPH.QUERY`) shows which are there, without versions.
enum RedisClientServerProbe {
    struct Findings: Sendable {
        /// What the server is and can do.
        var server: RedisServerInfo
        /// INFO as the server gave it; nil when it was refused.
        var info: RedisInfo?
    }

    /// One command of each module, asked about with `COMMAND INFO`, and the name `MODULE LIST` gives the module. Search
    /// counts only from 2.0, which added `FT._LIST`.
    static let probes: [(command: String, module: String)] = [
        ("FT._LIST", "search"), ("JSON.GET", "ReJSON"), ("TS.RANGE", "timeseries"), ("BF.ADD", "bf"), ("VADD", "vectorset"),
        ("GRAPH.QUERY", "graph"),
    ]

    /// Asks the server on `connection` (whose handshake found `hello`). Throws `RedisClientFailure` when the
    /// connection fails.
    static func probe(_ connection: RedisClientConnection, hello: RedisClientHello, timeout: Duration?) async throws -> Findings {
        let replies = try await connection.exchange(
            [RedisCommand("INFO"), RedisCommand("CONFIG", "GET", "databases"), RedisCommand("MODULE", "LIST")], timeout: timeout
        )
        let info = replies[0].error == nil ? replies[0].string.map { RedisInfo(parsing: $0) } : nil
        var described = hello
        if info == nil, hello.version == nil {
            // HELLO without a protocol describes the server without changing anything (Redis 6 and later).
            let reply = try await connection.exchange([RedisCommand("HELLO")], timeout: timeout)[0]
            if reply.error == nil {
                let found = RedisClientConnectionFactory.hello(from: reply, protocolVersion: hello.protocolVersion)
                described.server = found.server
                described.version = found.version
                described.mode = found.mode
                described.role = found.role
                if described.modules.isEmpty { described.modules = found.modules }
            }
        }
        let version = (info?["redis_version"] ?? described.version).flatMap(RedisVersion.init) ?? RedisVersion(0)
        // INFO's cluster section says so too (cluster_enabled:1), for servers whose server section doesn't.
        let clusterEnabled = info?.section("Cluster")?["cluster_enabled"] == "1"
        let mode = clusterEnabled ? .cluster : (info?["redis_mode"] ?? described.mode).flatMap(RedisServerInfo.Mode.init(rawValue:)) ?? .standalone
        let serverName = described.server ?? info?["server_name"] ?? "redis"
        var modules = replies[2].error == nil ? Self.modules(from: replies[2]) : []
        if modules.isEmpty { modules = described.modules }
        if modules.isEmpty, mode != .sentinel {
            let reply = try await connection.exchange([RedisCommand("COMMAND", arguments: ["INFO"] + probes.map { RedisArgument($0.command) })], timeout: timeout)[0]
            if let entries = reply.elements {
                for (index, probe) in probes.enumerated() where entries.indices.contains(index) && !entries[index].isNull {
                    modules.append(RedisModule(name: probe.module))
                }
            }
        }
        let databaseCount: Int
        switch mode {
        case .cluster, .sentinel: databaseCount = 1
        case .standalone: databaseCount = replies[1].error == nil ? replies[1].field("databases")?.int.map { max(Int($0), 1) } ?? 16 : 16
        }
        let server = RedisServerInfo(
            version: version, serverName: serverName, mode: mode, protocolVersion: hello.protocolVersion, modules: modules,
            capabilities: capabilities(version: version, modules: modules), databaseCount: databaseCount
        )
        return Findings(server: server, info: info)
    }

    /// The modules in a `MODULE LIST` reply (or `HELLO`'s `modules`): each a map, or in RESP2 a flat array, with `name`
    /// and `ver` (20810 is 2.8.10).
    static func modules(from reply: RedisValue) -> [RedisModule] {
        (reply.elements ?? []).compactMap { entry in
            guard let name = entry.field("name")?.string, !name.isEmpty else { return nil }
            let version = entry.field("ver")?.int.map { RedisVersion(moduleVersion: Int($0)) }
            return RedisModule(name: name, version: version)
        }
    }

    /// What a server of `version` with `modules` can do. Search counts from 2.0 (a version unknown counts, since only
    /// 2.0 and later answer the probe); vector sets come with Redis 8.0, or the vectorset module.
    static func capabilities(version: RedisVersion, modules: [RedisModule]) -> RedisCapabilities {
        var capabilities = RedisCapabilities(version: version)
        for module in modules {
            switch module.name.lowercased() {
            case "search", "ft", "redisearch":
                if module.version.map({ $0 >= RedisVersion(2) }) ?? true {
                    capabilities.search = true
                    capabilities.searchVersion = module.version
                }
            case "rejson", "json", "redisjson":
                capabilities.json = true
                capabilities.jsonVersion = module.version
            case "timeseries":
                capabilities.timeSeries = true
            case "bf", "bloom", "redisbloom":
                capabilities.probabilistic = true
            case "vectorset":
                capabilities.vectorSets = true
            case "graph":
                capabilities.graph = true
            default:
                break
            }
        }
        return capabilities
    }

    /// "Redis 8.12.0.", or for a server that names itself otherwise, "valkey, compatible with Redis 7.2.4."
    static func versionSentence(_ server: RedisServerInfo) -> String {
        let kind = server.mode == .sentinel ? "Redis Sentinel" : "Redis"
        if server.serverName.lowercased() == "redis" { return "\(kind) \(server.version)." }
        return "\(server.serverName), compatible with \(kind) \(server.version)."
    }

    /// The keys in each database as a sentence: "The server has 16 databases. Database 0 holds 12 keys and database 3
    /// holds 1 key."
    static func keyspaceSentence(_ keyspace: [RedisKeyspaceEntry], databaseCount: Int) -> String {
        let count = databaseCount == 1 ? "The server has 1 database" : "The server has \(databaseCount) databases"
        let filled = keyspace.filter { $0.keys > 0 }
        guard !filled.isEmpty else { return databaseCount == 1 ? count + ", which is empty." : count + ", all empty." }
        let parts = filled.enumerated().map { index, entry in
            "\(index == 0 ? "Database" : "database") \(entry.database) holds \(entry.keys.formatted()) \(entry.keys == 1 ? "key" : "keys")"
        }
        return count + ". " + parts.formatted(.list(type: .and)) + "."
    }
}
