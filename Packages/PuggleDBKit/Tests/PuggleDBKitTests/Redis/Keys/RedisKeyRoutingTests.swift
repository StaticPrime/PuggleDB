import Foundation
import Testing
@testable import PuggleDBKit

/// Sending commands about keys where the keys live: redirections while a slot moves, and transactions.
@Suite("Redis key routing", .timeLimit(.minutes(1)))
struct RedisKeyRoutingTests {
    @Test("Only the commands redirected while a slot moves go again, so a write the server ran isn’t run twice: catches HDEL sent twice during resharding")
    func onlyRedirectedCommandsRepeat() async throws {
        let session = ScriptedRedisSession(server: .scripted(mode: .cluster), nodes: RedisTestCluster.primaries) { command, _, node in
            switch (command.name, node == nil) {
            case ("HDEL", false): .integer(1)
            case ("EXISTS", false): .error(RedisError(message: "ASK 1 10.0.0.2:7001"))
            case ("EXISTS", true): .integer(1)
            default: .error(RedisError(message: "ERR unexpected"))
            }
        }
        let removal = try await RedisHashKey(session: session, database: 0, key: RedisKey("h")).delete([Data("f".utf8)])
        #expect(removal == RedisKeyElementRemoval(removed: 1, keyDeleted: false))
        #expect(session.sent.filter { $0.command.name == "HDEL" }.count == 1)
        #expect(session.sent.filter { $0.command.name == "EXISTS" }.map { $0.node == nil } == [false, true])
    }

    @Test("A transaction refused because its slot moved is sent once more after the slots are read again: catches Add Key failing with MOVED")
    func movedTransactionRetried() async throws {
        let attempts = LockedValue(0)
        let session = ScriptedRedisSession(server: .scripted(mode: .cluster), nodes: RedisTestCluster.primaries) { command, _, _ in
            switch command.name {
            case "EXISTS": return .integer(0)
            case "MULTI": attempts.withLock { $0 += 1 }; return .ok
            case "SADD": return attempts.value == 1 ? .error(RedisError(message: "MOVED 866 10.0.0.2:7001")) : .simple("QUEUED")
            case "EXEC": return attempts.value == 1 ? .error(RedisError(message: "EXECABORT Transaction discarded because of previous errors.")) : .array([.integer(1)])
            default: return .error(RedisError(message: "ERR unexpected"))
            }
        }
        try await RedisNewKey(name: RedisKey("s"), value: .set([Data("a".utf8)])).create(session: session, database: 0)
        #expect(attempts.value == 2)
        #expect(session.sentLines.filter { $0 == "MULTI" }.count == 2)
    }

    @Test("A transaction refused for another reason is refused at once, in the server’s words: catches a syntax error retried")
    func otherRefusalsThrown() async throws {
        let refusing = ScriptedRedisSession { command, _, _ in
            switch command.name {
            case "EXISTS": .integer(0)
            case "MULTI": .ok
            case "SADD": .error(RedisError(message: "ERR wrong number of arguments for 'sadd' command"))
            default: .error(RedisError(message: "EXECABORT Transaction discarded because of previous errors."))
            }
        }
        await #expect(throws: RedisError(message: "ERR wrong number of arguments for 'sadd' command")) {
            try await RedisNewKey(name: RedisKey("s"), value: .set([Data("a".utf8)])).create(session: refusing, database: 0)
        }
        #expect(refusing.sentLines.filter { $0 == "MULTI" }.count == 1)
    }
}
