import Foundation
@testable import PuggleDBKit

/// Live tests of the key browser against more servers than `RedisLive`’s.
///
/// `PUGGLEDB_LIVE_REDIS_5_URI` is a Redis 5 server, for the fallbacks older servers need (no `SCAN … TYPE`, no
/// `KEEPTTL`, no `LPOP` count, no `COPY`, no `ZRANGE … REV`), for example
/// `docker run -d --rm --name puggledb-test-keys-redis5 -p 127.0.0.1:56451:6379 redis:5-alpine` and
/// `PUGGLEDB_LIVE_REDIS_5_URI=redis://127.0.0.1:56451`. Suites use a logical database of their own and leave it empty.
enum RedisKeysLive {
    static var legacyURI: String? { ProcessInfo.processInfo.environment["PUGGLEDB_LIVE_REDIS_5_URI"] }
    static var isLegacyAvailable: Bool { legacyURI != nil }

    /// A session to the server at `uri`, in `database`, with its settings changed by `configure` (to make it read-only,
    /// say).
    static func session(uri: String, database: Int, configure: (inout RedisProfile) -> Void = { _ in }) async throws -> any RedisSession {
        var (profile, password) = try RedisConnectionString.parse(uri)
        profile.database = database
        configure(&profile)
        return try await RedisClientConnector(appVersion: "test").connect(RedisConnectionRequest(profile: profile, secrets: ConnectionSecrets(password: password)))
    }

    /// Runs `body` with an empty logical database of its own on the Redis 5 server (one of 1–15, never two suites’ at
    /// once), emptied before and after.
    static func withLegacyDatabase(_ body: (any RedisSession, Int) async throws -> Void) async throws {
        guard let uri = legacyURI else { throw DatabaseError.configuration(message: "PUGGLEDB_LIVE_REDIS_5_URI isn’t set.") }
        let database = await RedisKeysLegacyDatabases.shared.take()
        do {
            let session = try await session(uri: uri, database: database)
            try await RedisLive.emptyDatabase(database, of: session)
            do {
                try await body(session, database)
            } catch {
                try? await RedisLive.emptyDatabase(database, of: session)
                await session.disconnect()
                throw error
            }
            try await RedisLive.emptyDatabase(database, of: session)
            await session.disconnect()
        } catch {
            await RedisKeysLegacyDatabases.shared.give(database)
            throw error
        }
        await RedisKeysLegacyDatabases.shared.give(database)
    }

    /// Sends commands one after another, each written as a line, and returns the last reply: for setting up data.
    @discardableResult
    static func run(_ lines: [String], session: any RedisSession, database: Int) async throws -> RedisValue {
        var last = RedisValue.null
        for line in lines {
            last = try await session.send(RedisCommand(arguments: try RedisCommandLine.split(line)), database: database)
        }
        return last
    }

    /// Sends one command given as its arguments.
    @discardableResult
    static func send(_ arguments: [RedisArgument], session: any RedisSession, database: Int) async throws -> RedisValue {
        try await session.send(RedisCommand(arguments: arguments.map(\.data)), database: database)
    }
}

/// Hands out the Redis 5 server’s logical databases 1–15 to live suites one at a time.
actor RedisKeysLegacyDatabases {
    static let shared = RedisKeysLegacyDatabases()
    private var free = Array(1...15)
    private var waiting: [CheckedContinuation<Int, Never>] = []

    func take() async -> Int {
        if !free.isEmpty { return free.removeFirst() }
        return await withCheckedContinuation { waiting.append($0) }
    }

    func give(_ database: Int) {
        if waiting.isEmpty { free.append(database) } else { waiting.removeFirst().resume(returning: database) }
    }
}
