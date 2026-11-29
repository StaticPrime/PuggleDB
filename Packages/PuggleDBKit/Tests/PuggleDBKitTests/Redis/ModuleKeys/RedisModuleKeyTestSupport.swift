import Foundation
@testable import PuggleDBKit

// Shared by the stream and module key suites.

/// Replies written the way each protocol sends them, and sessions that answer with them.
enum RedisModuleKeyFixtures {
    /// A RESP3 map with text keys: `map(("length", .integer(3)))`.
    static func map(_ pairs: (String, RedisValue)...) -> RedisValue {
        .map(pairs.map { RedisPair(key: .bulk($0.0), value: $0.1) })
    }

    /// A RESP3 map whose keys are status strings, as module commands write them.
    static func simpleMap(_ pairs: (String, RedisValue)...) -> RedisValue {
        .map(pairs.map { RedisPair(key: .simple($0.0), value: $0.1) })
    }

    /// A RESP2 flat list of names and values: `flat(("length", .integer(3)))`.
    static func flat(_ pairs: (String, RedisValue)...) -> RedisValue {
        .array(pairs.flatMap { [RedisValue.bulk($0.0), $0.1] })
    }

    /// A RESP2 flat list whose names are status strings, as module commands write them.
    static func simpleFlat(_ pairs: (String, RedisValue)...) -> RedisValue {
        .array(pairs.flatMap { [RedisValue.simple($0.0), $0.1] })
    }

    /// A stream entry: `entry("1-1", "a", "1", "b", "2")`.
    static func entry(_ id: String, _ fieldsAndValues: String...) -> RedisValue {
        .array([.bulk(id), .array(fieldsAndValues.map { .bulk($0) })])
    }

    /// UTF-8 bytes.
    static func bytes(_ text: String) -> Data { Data(text.utf8) }

    /// A session that answers from a table of command lines, on a server of `version` speaking `protocolVersion`,
    /// with JSON at `jsonVersion` (none when nil), time series and the probabilistic types.
    static func session(version: RedisVersion = RedisVersion(8, 2, 0), protocolVersion: RedisProtocolVersion = .resp2,
                        jsonVersion: RedisVersion? = RedisVersion(8, 2, 0), modules: [RedisModule] = [],
                        replies: [String: RedisValue]) -> ScriptedRedisSession {
        ScriptedRedisSession(server: server(version: version, protocolVersion: protocolVersion, jsonVersion: jsonVersion, modules: modules),
                             replies: replies)
    }

    /// A session whose replies come from a closure of the command line.
    static func session(version: RedisVersion = RedisVersion(8, 2, 0), protocolVersion: RedisProtocolVersion = .resp2,
                        jsonVersion: RedisVersion? = RedisVersion(8, 2, 0), modules: [RedisModule] = [],
                        respond: @escaping @Sendable (String) -> RedisValue) -> ScriptedRedisSession {
        ScriptedRedisSession(server: server(version: version, protocolVersion: protocolVersion, jsonVersion: jsonVersion, modules: modules)) { command, _, _ in
            respond(command.description)
        }
    }

    static func server(version: RedisVersion, protocolVersion: RedisProtocolVersion, jsonVersion: RedisVersion?, modules: [RedisModule]) -> RedisServerInfo {
        RedisServerInfo.scripted(version: version, protocolVersion: protocolVersion, modules: modules) { capabilities in
            capabilities.json = jsonVersion != nil
            capabilities.jsonVersion = jsonVersion
            capabilities.timeSeries = true
            capabilities.probabilistic = true
        }
    }

    /// The error a server without a module answers its commands with.
    static func unknownCommand(_ name: String) -> RedisValue {
        .error(RedisError(message: "ERR unknown command '\(name)', with args beginning with: 'k' "))
    }
}

/// Live servers for the stream and module key suites, beyond `RedisLive`’s Redis 8.
///
/// `PUGGLEDB_LIVE_REDIS_72_URI` is a Redis without modules, to check how each type reports itself missing:
/// `docker run -d --rm --name puggledb-test-redis-plain -p 127.0.0.1:56380:6379 redis:7.2-alpine` and
/// `PUGGLEDB_LIVE_REDIS_72_URI=redis://127.0.0.1:56380`. `PUGGLEDB_LIVE_REDIS_62_URI` is a Redis 6.2, for streams
/// without the fields 7.0 and 7.2 added. These suites write only keys of their own, and delete them.
enum RedisModuleKeyLive {
    static var noModulesURI: String? { ProcessInfo.processInfo.environment["PUGGLEDB_LIVE_REDIS_72_URI"] }
    static var noModulesAvailable: Bool { noModulesURI != nil }
    /// A Redis 6.2 (`redis:6.2-alpine`), the variable the client’s older-server suite reads too.
    static var redis62URI: String? { ProcessInfo.processInfo.environment["PUGGLEDB_LIVE_REDIS_62_URI"] }

    /// A session to a server, in `database`, speaking the protocol asked for.
    static func session(uri: String, database: Int, protocolPreference: RedisProtocolPreference) async throws -> any RedisSession {
        var (profile, password) = try RedisConnectionString.parse(uri)
        profile.database = database
        profile.protocolPreference = protocolPreference
        return try await RedisClientConnector(appVersion: "test").connect(RedisConnectionRequest(profile: profile, secrets: ConnectionSecrets(password: password)))
    }

    /// A RESP3 session to the live Redis 8, in a scratch database another session already holds.
    static func resp3Session(database: Int) async throws -> any RedisSession {
        guard let uri = RedisLive.uri else { throw DatabaseError.configuration(message: "PUGGLEDB_LIVE_REDIS_URI isn't set.") }
        return try await session(uri: uri, database: database, protocolPreference: .resp3)
    }

    /// Sends a command and returns its reply, for setting up what the types don’t (`XREADGROUP`, `TS.MRANGE`).
    @discardableResult
    static func send(_ session: any RedisSession, _ database: Int, _ arguments: String...) async throws -> RedisValue {
        try await session.send(RedisCommand(arguments[0], arguments: arguments.dropFirst().map { RedisArgument($0) }), database: database)
    }
}
