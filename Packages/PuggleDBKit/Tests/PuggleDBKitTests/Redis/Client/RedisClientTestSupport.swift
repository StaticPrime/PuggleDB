import Foundation
@testable import PuggleDBKit

// Shared by the Redis client suites.

extension RedisClientConnector {
    /// A connector for scripted servers.
    static func scripted(poolSize: Int = RedisClientSession.poolSize) -> RedisClientConnector {
        var connector = RedisClientConnector(appVersion: "9.9.9")
        connector.poolSize = poolSize
        return connector
    }
}

extension ScriptedRedisServer {
    /// A request for this server, with `password` as the secret.
    func request(password: String? = nil, secrets: ConnectionSecrets? = nil, _ configure: (inout RedisProfile) -> Void = { _ in }) -> RedisConnectionRequest {
        var allSecrets = secrets ?? ConnectionSecrets()
        if allSecrets.password == nil { allSecrets.password = password }
        return RedisConnectionRequest(profile: profile(configure), secrets: allSecrets)
    }

    /// A session to this server.
    func connect(password: String? = nil, connector: RedisClientConnector = .scripted(), _ configure: (inout RedisProfile) -> Void = { _ in }) async throws -> RedisClientSession {
        let session = try await connector.connect(request(password: password, configure))
        guard let client = session as? RedisClientSession else { throw CancellationError() }
        return client
    }

    /// The lines received after the handshakes, without `HELLO`, `AUTH`, `CLIENT`, `SELECT` and the probe's commands.
    var commandLines: [String] {
        lines.filter { line in
            !["HELLO", "AUTH", "CLIENT", "SELECT", "INFO", "CONFIG GET databases", "MODULE LIST", "COMMAND INFO"].contains { line.hasPrefix($0) }
        }
    }
}

extension RedisConnection {
    /// The next message, or nil when `messages()` finished; waits at most `limit`.
    func nextMessage(from iterator: inout AsyncThrowingStream<RedisValue, any Error>.Iterator, within limit: Duration = .seconds(10)) async throws -> RedisValue? {
        try await RedisTestMessages.next(&iterator, within: limit)
    }
}

/// Reading `messages()` with a deadline, so a test that waits for one that never comes fails instead of hanging.
enum RedisTestMessages {
    struct TimedOut: Error {}

    static func next(_ iterator: inout AsyncThrowingStream<RedisValue, any Error>.Iterator, within limit: Duration) async throws -> RedisValue? {
        let box = IteratorBox(iterator)
        let result = try await withThrowingTaskGroup(of: RedisValue??.self) { group in
            group.addTask { .some(try await box.next()) }
            group.addTask {
                try? await Task.sleep(for: limit)
                return .none
            }
            let first = try await group.next() ?? nil
            group.cancelAll()
            return first
        }
        iterator = box.iterator
        guard let result else { throw TimedOut() }
        return result
    }

    /// Lets a task group use the iterator.
    private final class IteratorBox: @unchecked Sendable {
        // Unchecked: only one task uses it at a time.
        var iterator: AsyncThrowingStream<RedisValue, any Error>.Iterator

        init(_ iterator: AsyncThrowingStream<RedisValue, any Error>.Iterator) {
            self.iterator = iterator
        }

        func next() async throws -> RedisValue? {
            try await iterator.next()
        }
    }
}
