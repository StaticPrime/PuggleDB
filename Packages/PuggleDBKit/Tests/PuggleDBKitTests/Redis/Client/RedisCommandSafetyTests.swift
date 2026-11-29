import Foundation
import Testing
@testable import PuggleDBKit

/// Which commands a read-only connection refuses, which reads may be sent twice, and what the session's shared
/// connections won't run.
@Suite("Redis command safety", .timeLimit(.minutes(1)))
struct RedisCommandSafetyTests {
    private func command(_ line: String) throws -> RedisCommand {
        RedisCommand(arguments: try RedisCommandLine.split(line))
    }

    @Test("Commands that change data or the server count as writes: catches a change slipping through a read-only connection", arguments: [
        "SET k v", "del a b", "EXPIRE k 10", "HSET h f v", "LPUSH l x", "ZADD z 1 m", "XADD s * f v", "XGROUP CREATE s g $", "XREADGROUP GROUP g c STREAMS s >",
        "EVAL \"return 1\" 0", "EVALSHA abc 0", "FCALL f 0", "SCRIPT LOAD \"return 1\"", "SCRIPT FLUSH", "FUNCTION LOAD x", "FUNCTION DELETE lib",
        "FUNCTION FLUSH", "FUNCTION RESTORE x", "CONFIG SET maxmemory 1", "CONFIG REWRITE", "CONFIG RESETSTAT", "SLOWLOG RESET", "ACL SETUSER bob on",
        "ACL DELUSER bob", "ACL LOAD", "ACL SAVE", "ACL LOG RESET", "FLUSHALL", "FLUSHDB ASYNC", "SWAPDB 0 1", "MOVE k 2", "MIGRATE h 6379 k 0 5000",
        "RESTORE k 0 x", "DEBUG SLEEP 0", "DEBUG OBJECT k", "SHUTDOWN", "FAILOVER", "REPLICAOF NO ONE", "SLAVEOF h 6379", "CLUSTER ADDSLOTS 1",
        "CLUSTER FAILOVER", "CLUSTER FORGET id", "CLUSTER MEET h 7000", "CLUSTER RESET", "CLUSTER SETSLOT 1 NODE id", "SENTINEL SET mymaster quorum 2",
        "SENTINEL FAILOVER mymaster", "MODULE LOAD /m.so", "MODULE UNLOAD search", "SAVE", "BGSAVE", "BGREWRITEAOF", "CLIENT KILL ID 3",
        "CLIENT PAUSE 1000", "LATENCY RESET", "MEMORY PURGE", "SORT l STORE out", "GEORADIUS g 0 0 1 km STORE out", "JSON.SET k $ 1", "TS.ADD t * 1",
        "FT.CREATE idx SCHEMA f TEXT", "BF.ADD b x", "VADD v VALUES 1 0.5 e", "GRAPH.QUERY g \"CREATE ()\"",
    ])
    func writes(_ line: String) throws {
        let command = try command(line)
        #expect(RedisCommandSafety.isWrite(command))
        #expect(RedisCommandSafety.refusal(for: command) == .readOnly)
    }

    @Test("Reads, read-only scripts, PUBLISH, subscriptions and MONITOR are allowed: catches a read-only connection refusing to read", arguments: [
        "GET k", "MGET a b", "HGETALL h", "SCAN 0 MATCH * COUNT 100", "TYPE k", "TTL k", "INFO", "DBSIZE", "EVAL_RO \"return 1\" 0", "EVALSHA_RO abc 0",
        "FCALL_RO f 0", "PUBLISH ch hi", "SPUBLISH ch hi", "SUBSCRIBE ch", "PSUBSCRIBE *", "MONITOR", "CONFIG GET maxmemory", "SLOWLOG GET 10",
        "ACL LOG", "ACL WHOAMI", "CLIENT LIST", "CLIENT SETNAME x", "SCRIPT EXISTS abc", "FUNCTION LIST", "SORT l", "SORT_RO l", "GEORADIUS g 0 0 1 km",
        "XINFO STREAM s", "CLUSTER NODES", "MODULE LIST", "MEMORY USAGE k", "LATENCY LATEST", "JSON.GET k", "FT.SEARCH idx *", "SELECT 2", "PING",
    ])
    func reads(_ line: String) throws {
        let command = try command(line)
        #expect(!RedisCommandSafety.isWrite(command))
        #expect(RedisCommandSafety.refusal(for: command) == nil)
    }

    @Test("The server's flags decide what PuggleDB's own rules leave open: catches a module's write allowed because PuggleDB didn't know it")
    func serverFlags() throws {
        #expect(RedisCommandSafety.isWrite(try command("CUSTOM.PUT k"), serverFlags: ["write", "module"]))
        #expect(!RedisCommandSafety.isWrite(try command("SET k v"), serverFlags: ["readonly"]))
        // PuggleDB's own rules come first, whatever the flags say.
        #expect(RedisCommandSafety.isWrite(try command("FLUSHALL"), serverFlags: []))
        #expect(!RedisCommandSafety.isWrite(try command("PUBLISH ch x"), serverFlags: ["write"]))
        #expect(RedisCommandSafety.refusal(for: [try command("GET a"), try command("DEL a")]) == .readOnly)
        #expect(RedisCommandSafety.refusal(for: [try command("GET a"), try command("TTL a")]) == nil)
    }

    @Test("COMMAND INFO's entries are read into flags and key positions, and containers are looked up by subcommand: catches flags given to the wrong command")
    func commandInfo() {
        let get = RedisValue.array([.bulk("get"), .integer(2), .set([.simple("readonly"), .simple("fast")]), .integer(1), .integer(1), .integer(1)])
        let info = RedisClientCommandInfo(entry: get)
        #expect(info?.flags == ["readonly", "fast"])
        #expect(info?.firstKey == 1)
        #expect(RedisClientCommandInfo(entry: .null) == nil)
        #expect(RedisClientCommandTable.lookups(RedisCommand("CONFIG", "SET", "x", "1")) == ["config|set", "config"])
        #expect(RedisClientCommandTable.lookups(RedisCommand("GET", "k")) == ["get"])
    }

    @Test("Only reads are sent twice after a lost connection: catches writes, blocking commands or scripts retried", arguments: [
        ("GET k", true), ("HGETALL h", true), ("SCAN 0", true), ("INFO", true), ("CONFIG GET x", true), ("CLIENT LIST", true), ("JSON.GET k", true),
        ("SET k v", false), ("INCR k", false), ("EVAL x 0", false), ("CONFIG SET x 1", false), ("CLIENT KILL ID 1", false), ("MULTI", false), ("EXEC", false),
        ("BLPOP l 0", false), ("CUSTOM.READ", false),
    ])
    func retryable(_ line: String, _ retryable: Bool) throws {
        #expect(RedisCommandSafety.isRetryableRead(try command(line)) == retryable)
    }

    @Test("Shared connections refuse what would change them, and allow a whole transaction in one pipeline: catches state left for the next caller")
    func pooledRules() throws {
        func refused(_ lines: [String]) throws -> Bool {
            RedisClientRules.refusal(forPooled: try lines.map(command)) != nil
        }
        #expect(try refused(["SELECT 1"]))
        #expect(try refused(["MULTI"]))
        #expect(try refused(["MULTI", "SET a 1"]))
        #expect(try refused(["WATCH a"]))
        #expect(try refused(["WATCH a", "MULTI", "SET a 1"]))
        #expect(try refused(["AUTH pw"]))
        #expect(try refused(["QUIT"]))
        #expect(!(try refused(["MULTI", "SET a 1", "EXEC"])))
        #expect(!(try refused(["WATCH a", "GET a", "MULTI", "SET a 2", "EXEC"])))
        #expect(!(try refused(["MULTI", "SET a 1", "DISCARD"])))
        #expect(!(try refused(["WATCH a", "UNWATCH"])))
        #expect(!(try refused(["GET a", "PING"])))
    }

    @Test("Every connection refuses commands whose replies don't come one by one: catches the reply stream put out of step", arguments: [
        ("SUBSCRIBE ch", true), ("MONITOR", true), ("SYNC", true), ("PSYNC ? -1", true), ("SCRIPT DEBUG YES", true), ("SCRIPT DEBUG NO", false),
        ("CLIENT REPLY OFF", true), ("CLIENT REPLY SKIP", true), ("CLIENT REPLY ON", false), ("GET k", false),
    ])
    func replyRules(_ line: String, _ refused: Bool) throws {
        #expect((RedisClientRules.refusal(forReplying: [try command(line)]) != nil) == refused)
    }
}
