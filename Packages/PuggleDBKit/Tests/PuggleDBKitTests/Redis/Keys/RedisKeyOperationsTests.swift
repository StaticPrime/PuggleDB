import Foundation
import Testing
@testable import PuggleDBKit

/// What can be done to any key: the key list’s metadata, renaming, times to live, deleting, copying, and refusals.
@Suite("Redis key operations", .timeLimit(.minutes(1)))
struct RedisKeyOperationsTests {
    /// A session answering from a table of lines; anything else is an error reply.
    private func session(_ replies: [String: RedisValue], server: RedisServerInfo = .scripted(), profile: RedisProfile = RedisProfile(),
                         nodes: [RedisNode] = [RedisNode(host: "127.0.0.1", port: 6379)]) -> ScriptedRedisSession {
        ScriptedRedisSession(profile: profile, server: server, nodes: nodes) { command, _, _ in
            replies[command.description] ?? .error(RedisError(message: "ERR not scripted: \(command.description)"))
        }
    }

    private var metadata: [String: RedisValue] {
        [
            "TYPE greeting": .simple("string"), "PTTL greeting": .integer(-1), "STRLEN greeting": .integer(5),
            "TYPE user:1": .simple("hash"), "PTTL user:1": .integer(90_000), "HLEN user:1": .integer(3),
            "TYPE gone": .simple("none"), "PTTL gone": .integer(-2),
            "TYPE board": .simple("zset"), "PTTL board": .integer(-1), "ZCARD board": .integer(60_000),
            "MEMORY USAGE greeting SAMPLES 0": .integer(56), "MEMORY USAGE user:1 SAMPLES 0": .integer(120),
            "MEMORY USAGE board SAMPLES 0": .integer(9_999_999),
        ]
    }

    @Test("The key list’s metadata is TYPE and PTTL, then each type’s length, without MEMORY USAGE unless asked: catches rows that cost the server a measure each")
    func metadataWithoutMemory() async throws {
        let session = session(metadata)
        let keys = ["greeting", "user:1", "gone", "board"].map { RedisKey($0) }
        let infos = try await RedisKeyOperations(session: session, database: 0).info(for: keys)
        #expect(infos.map(\.type) == [.string, .hash, RedisKeyType.none, .sortedSet])
        #expect(infos.map(\.length) == [5, 3, nil, 60_000])
        #expect(infos[1].ttl == .expires(milliseconds: 90_000))
        #expect(infos[2].ttl == .missing)
        #expect(!infos[2].exists)
        #expect(infos.allSatisfy { $0.memoryUsage == .notRequested })
        #expect(session.sentLines == ["TYPE greeting", "PTTL greeting", "TYPE user:1", "PTTL user:1", "TYPE gone", "PTTL gone", "TYPE board", "PTTL board",
                                      "STRLEN greeting", "HLEN user:1", "ZCARD board"])
    }

    @Test("Memory is measured when asked, except for collections of 50,000 elements or more: catches MEMORY USAGE holding up the server on a huge key")
    func metadataWithMemory() async throws {
        let session = session(metadata)
        let keys = ["greeting", "user:1", "board"].map { RedisKey($0) }
        let infos = try await RedisKeyOperations(session: session, database: 0).info(for: keys, memoryUsage: true)
        #expect(infos.map(\.memoryUsage) == [.bytes(56), .bytes(120), .tooLarge])
        #expect(!session.sentLines.contains("MEMORY USAGE board SAMPLES 0"))
        let lengthless = try await RedisKeyOperations(session: self.session(metadata), database: 0).info(for: keys, length: false, memoryUsage: true)
        #expect(lengthless.map(\.length) == [nil, nil, nil])
        #expect(lengthless.map(\.memoryUsage) == [.bytes(56), .bytes(120), .tooLarge])
    }

    @Test("Production connections and servers without MEMORY USAGE never measure: catches a production server asked for every key’s memory")
    func memorySkipped() async throws {
        var production = RedisProfile()
        production.environment = .production
        let productionSession = session(metadata, profile: production)
        let infos = try await RedisKeyOperations(session: productionSession, database: 0).info(for: [RedisKey("greeting")], memoryUsage: true)
        #expect(infos[0].memoryUsage == .skippedForProduction)
        #expect(!productionSession.sentLines.contains { $0.hasPrefix("MEMORY") })
        let old = session(metadata, server: .scripted(version: RedisVersion(3, 2, 12)))
        let oldInfos = try await RedisKeyOperations(session: old, database: 0).info(for: [RedisKey("greeting")], memoryUsage: true)
        #expect(oldInfos[0].memoryUsage == .unavailable)
        #expect(!old.sentLines.contains { $0.hasPrefix("MEMORY") })
    }

    @Test("A type known from the scan’s filter skips TYPE, and a key that changed type since is left without one: catches a wrong badge")
    func knownTypes() async throws {
        let session = session(["PTTL a": .integer(-1), "PTTL b": .integer(-1), "HLEN a": .integer(2),
                               "HLEN b": .error(RedisError(message: "WRONGTYPE Operation against a key holding the wrong kind of value"))])
        let infos = try await RedisKeyOperations(session: session, database: 0).info(for: [RedisKey("a"), RedisKey("b")], type: .hash)
        #expect(!session.sentLines.contains { $0.hasPrefix("TYPE") })
        #expect(infos[0].type == .hash && infos[0].length == 2)
        #expect(infos[1].type == nil && infos[1].length == nil)
    }

    @Test("JSON lengths come from JSON.TYPE then OBJLEN or ARRLEN, time series from TS.INFO, and a big document isn’t measured: catches module types without a length")
    func moduleLengths() async throws {
        let session = session([
            "TYPE doc": .simple("ReJSON-RL"), "PTTL doc": .integer(-1), "JSON.TYPE doc": .bulk("object"), "JSON.OBJLEN doc": .integer(4),
            "MEMORY USAGE doc SAMPLES 0": .integer(300),
            "TYPE list": .simple("ReJSON-RL"), "PTTL list": .integer(-1), "JSON.TYPE list": .array([.bulk("array")]), "JSON.ARRLEN list": .integer(150),
            "TYPE number": .simple("ReJSON-RL"), "PTTL number": .integer(-1), "JSON.TYPE number": .bulk("integer"),
            "MEMORY USAGE number SAMPLES 0": .integer(40),
            "TYPE temps": .simple("TSDB-TYPE"), "PTTL temps": .integer(-1),
            "TS.INFO temps": .array([.bulk("totalSamples"), .integer(1_440), .bulk("memoryUsage"), .integer(4_000)]),
            "MEMORY USAGE temps SAMPLES 0": .integer(4_100),
            "TYPE filter": .simple("MBbloom--"), "PTTL filter": .integer(-1), "MEMORY USAGE filter SAMPLES 0": .integer(800),
        ])
        let keys = ["doc", "list", "number", "temps", "filter"].map { RedisKey($0) }
        let infos = try await RedisKeyOperations(session: session, database: 0).info(for: keys, memoryUsage: true)
        #expect(infos.map(\.length) == [4, 150, nil, 1_440, nil])
        #expect(infos.map(\.memoryUsage) == [.bytes(300), .tooLarge, .bytes(40), .bytes(4_100), .bytes(800)])
        #expect(!session.sentLines.contains("MEMORY USAGE list SAMPLES 0"))
    }

    @Test("In a cluster each key’s metadata goes to the primary that holds it, all at once: catches every command sent to one node and redirected")
    func clusterMetadata() async throws {
        let names = ["alpha", "beta", "gamma", "delta", "epsilon"]
        let session = ScriptedRedisSession(server: .scripted(mode: .cluster), nodes: RedisTestCluster.nodes) { command, _, node in
            let key = String(decoding: command.arguments[1], as: UTF8.self)
            guard node == RedisTestCluster.primary(for: key) else { return .error(RedisError(message: "MOVED 1 10.0.0.9:7000")) }
            return command.name == "TYPE" ? .simple("string") : command.name == "PTTL" ? .integer(-1) : .integer(Int64(key.count))
        }
        let infos = try await RedisKeyOperations(session: session, database: 0).info(for: names.map { RedisKey($0) })
        #expect(infos.map(\.length) == names.map(\.count))
        #expect(Set(session.sent.compactMap(\.node)).count > 1)
        #expect(session.sent.allSatisfy { $0.node != nil })
    }

    @Test("A command whose slot moved is sent again the session’s way: catches MOVED left as a failure after resharding")
    func movedRetried() async throws {
        let session = ScriptedRedisSession(server: .scripted(mode: .cluster), nodes: RedisTestCluster.primaries) { command, _, node in
            if node != nil { return .error(RedisError(message: "MOVED 866 10.0.0.2:7001")) }
            return command.name == "TYPE" ? .simple("set") : .integer(-1)
        }
        let infos = try await RedisKeyOperations(session: session, database: 0).info(for: [RedisKey("k")], length: false)
        #expect(infos[0].type == .set)
        #expect(session.sent.contains { $0.node == nil && $0.command.name == "TYPE" })
    }

    @Test("A key’s details throw when it has gone, and refused commands leave their fields empty: catches a details panel for a deleted key")
    func singleKeyInfo() async throws {
        let operations = RedisKeyOperations(session: session(metadata.merging([
            "TYPE locked": .simple("list"), "PTTL locked": .integer(-1),
            "LLEN locked": .error(RedisError(message: "NOPERM this user has no permissions to access the 'locked' key")),
        ]) { $1 }), database: 0)
        await #expect(throws: RedisKeyError.keyNotFound(RedisKey("gone"))) { try await operations.info(for: RedisKey("gone")) }
        let locked = try await operations.info(for: RedisKey("locked"))
        #expect(locked.type == .list)
        #expect(locked.length == nil)
        #expect(try await operations.info(for: RedisKey("greeting")).length == 5)
    }

    // MARK: Renaming

    @Test("Renaming uses RENAMENX and says when the new name is taken or the key has gone: catches a rename that overwrites another key")
    func renaming() async throws {
        let session = session([
            "RENAMENX old new": .integer(1), "RENAMENX old taken": .integer(0),
            "RENAMENX gone new": .error(RedisError(message: "ERR no such key")), "RENAME old taken": .ok,
        ])
        let operations = RedisKeyOperations(session: session, database: 0)
        try await operations.rename(RedisKey("old"), to: RedisKey("new"))
        await #expect(throws: RedisKeyError.nameInUse(RedisKey("taken"))) { try await operations.rename(RedisKey("old"), to: RedisKey("taken")) }
        await #expect(throws: RedisKeyError.keyNotFound(RedisKey("gone"))) { try await operations.rename(RedisKey("gone"), to: RedisKey("new")) }
        try await operations.rename(RedisKey("old"), to: RedisKey("taken"), replacing: true)
        try await operations.rename(RedisKey("same"), to: RedisKey("same"))
        #expect(session.sentLines == ["RENAMENX old new", "RENAMENX old taken", "RENAMENX gone new", "RENAME old taken"])
    }

    @Test("In a cluster, renaming across hash slots is refused before anything is sent, and within one goes to its primary: catches a CROSSSLOT error toast")
    func clusterRenaming() async throws {
        let session = ScriptedRedisSession(server: .scripted(mode: .cluster), nodes: RedisTestCluster.primaries) { _, _, _ in .integer(1) }
        let operations = RedisKeyOperations(session: session, database: 0)
        await #expect(throws: RedisKeyError.differentSlots(RedisKey("user:1"), RedisKey("member:1"))) {
            try await operations.rename(RedisKey("user:1"), to: RedisKey("member:1"))
        }
        #expect(session.sent.isEmpty)
        try await operations.rename(RedisKey("{u1}:cart"), to: RedisKey("{u1}:basket"))
        #expect(session.sent.first?.node == RedisTestCluster.primary(for: "u1"))
        let message = RedisKeyError.differentSlots(RedisKey("user:1"), RedisKey("member:1")).errorDescription ?? ""
        #expect(message.contains("same hash slot") && message.contains("{user:1}:profile"))
    }

    // MARK: Times to live

    @Test("Setting a TTL sends EXPIRE with PTTL after it and returns the new TTL; 0 deletes the key: catches the TTL cell stale after editing")
    func settingTTL() async throws {
        let session = session([
            "EXPIRE k 60": .integer(1), "PTTL k": .integer(59_998), "EXPIRE gone 60": .integer(0), "PTTL gone": .integer(-2),
            "PEXPIRE k 1500": .integer(1), "EXPIRE doomed 0": .integer(1), "PTTL doomed": .integer(-2),
        ])
        let operations = RedisKeyOperations(session: session, database: 0)
        #expect(try await operations.setTTL(RedisKey("k"), seconds: 60) == .expires(milliseconds: 59_998))
        #expect(try await operations.setTTL(RedisKey("k"), milliseconds: 1_500) == .expires(milliseconds: 59_998))
        #expect(try await operations.setTTL(RedisKey("doomed"), seconds: 0) == .missing)
        await #expect(throws: RedisKeyError.keyNotFound(RedisKey("gone"))) { try await operations.setTTL(RedisKey("gone"), seconds: 60) }
        let before = session.sent.count
        await #expect(throws: RedisKeyError.self) { try await operations.setTTL(RedisKey("k"), seconds: 2_147_483_648) }
        await #expect(throws: RedisKeyError.self) { try await operations.setTTL(RedisKey("k"), seconds: -1) }
        #expect(session.sent.count == before)
    }

    @Test("Removing a TTL sends PERSIST and tells a missing key apart from one that never expired: catches No limit shown for a deleted key")
    func removingTTL() async throws {
        let session = session(["PERSIST k": .integer(0), "PTTL k": .integer(-1), "PERSIST gone": .integer(0), "PTTL gone": .integer(-2)])
        let operations = RedisKeyOperations(session: session, database: 0)
        try await operations.removeTTL(RedisKey("k"))
        await #expect(throws: RedisKeyError.keyNotFound(RedisKey("gone"))) { try await operations.removeTTL(RedisKey("gone")) }
    }

    // MARK: Deleting

    @Test("Deleting sends one UNLINK a key and sorts out deleted, missing and refused keys: catches failures reported as deletions")
    func deleting() async throws {
        let session = session([
            "UNLINK a": .integer(1), "UNLINK b": .integer(0),
            "UNLINK c": .error(RedisError(message: "NOPERM this user has no permissions to access the 'c' key")),
        ])
        let result = try await RedisKeyOperations(session: session, database: 0).delete(["a", "b", "c"].map { RedisKey($0) })
        #expect(result.deleted == [RedisKey("a")])
        #expect(result.missing == [RedisKey("b")])
        #expect(result.failures == [RedisKeyFailure(key: RedisKey("c"), message: "NOPERM this user has no permissions to access the 'c' key")])
        let operations = RedisKeyOperations(session: session, database: 0)
        #expect(try await operations.delete(RedisKey("a")))
        #expect(try await !operations.delete(RedisKey("b")))
        await #expect(throws: RedisError.self) { try await operations.delete(RedisKey("c")) }
    }

    @Test("Before Redis 4.0 deleting uses DEL, and in a cluster each key goes to its primary: catches UNLINK refused by old servers")
    func deletingOldAndClustered() async throws {
        let old = session(["DEL a": .integer(1)], server: .scripted(version: RedisVersion(3, 2, 0)))
        #expect(try await RedisKeyOperations(session: old, database: 0).delete([RedisKey("a")]).deleted == [RedisKey("a")])
        let keyspace = FakeKeyspace(nodes: RedisTestCluster.primaries, keys: (0..<30).map { ("k\($0)", "string") })
        let cluster = keyspace.session(server: .scripted(mode: .cluster))
        let result = try await RedisKeyOperations(session: cluster, database: 0).delete((0..<30).map { RedisKey("k\($0)") })
        #expect(result.deleted.count == 30)
        #expect(keyspace.remaining.isEmpty)
        #expect(cluster.sent.allSatisfy { $0.node == keyspace.node(for: $0.command.arguments[1]) })
    }

    // MARK: Copying

    @Test("Copying uses COPY on Redis 6.2 and says when the new name is taken or the key has gone: catches Duplicate overwriting a key")
    func copying() async throws {
        let session = session([
            "EXISTS a": .integer(1), "COPY a b": .integer(1), "COPY a taken": .integer(0), "COPY a taken REPLACE": .integer(1),
            "EXISTS gone": .integer(0), "COPY gone b": .integer(0),
        ])
        let operations = RedisKeyOperations(session: session, database: 0)
        try await operations.copy(RedisKey("a"), to: RedisKey("b"))
        await #expect(throws: RedisKeyError.nameInUse(RedisKey("taken"))) { try await operations.copy(RedisKey("a"), to: RedisKey("taken")) }
        try await operations.copy(RedisKey("a"), to: RedisKey("taken"), replacing: true)
        await #expect(throws: RedisKeyError.keyNotFound(RedisKey("gone"))) { try await operations.copy(RedisKey("gone"), to: RedisKey("b")) }
    }

    @Test("Before Redis 6.2, and across cluster slots, a copy travels through DUMP and RESTORE with its TTL: catches Duplicate failing on older servers")
    func copyingByDump() async throws {
        let payload = Data([0x00, 0x05, 0x68, 0x65, 0x6C, 0x6C, 0x6F, 0x0A, 0x00])
        let old = session([
            "DUMP a": .bulk(payload), "PTTL a": .integer(5_000), "RESTORE b 5000 " + RedisCommandLine.quote(payload): .ok,
            "RESTORE taken 5000 " + RedisCommandLine.quote(payload): .error(RedisError(message: "BUSYKEY Target key name already exists.")),
            "DUMP gone": .null, "PTTL gone": .integer(-2),
        ], server: .scripted(version: RedisVersion(6, 0, 20)))
        let operations = RedisKeyOperations(session: old, database: 0)
        try await operations.copy(RedisKey("a"), to: RedisKey("b"))
        await #expect(throws: RedisKeyError.nameInUse(RedisKey("taken"))) { try await operations.copy(RedisKey("a"), to: RedisKey("taken")) }
        await #expect(throws: RedisKeyError.keyNotFound(RedisKey("gone"))) { try await operations.copy(RedisKey("gone"), to: RedisKey("b")) }

        let cluster = ScriptedRedisSession(server: .scripted(mode: .cluster), nodes: RedisTestCluster.primaries) { command, _, _ in
            switch command.name {
            case "DUMP": .bulk(payload)
            case "PTTL": .integer(-1)
            default: .ok
            }
        }
        try await RedisKeyOperations(session: cluster, database: 0).copy(RedisKey("user:1"), to: RedisKey("member:1"))
        #expect(cluster.sent.map(\.command.name) == ["DUMP", "PTTL", "RESTORE"])
        #expect(cluster.sent[0].node == RedisTestCluster.primary(for: "user:1"))
        #expect(cluster.sent[2].node == RedisTestCluster.primary(for: "member:1"))
        #expect(cluster.sent[2].command.arguments[2] == Data("0".utf8))
    }

    // MARK: Refusals

    @Test("Every write on a read-only connection is refused before anything is sent: catches a read-only connection that writes")
    func readOnly() async throws {
        let session = session([:], profile: RedisKeysFixtures.readOnlyProfile)
        let operations = RedisKeyOperations(session: session, database: 0)
        await #expect(throws: DatabaseError.readOnly) { try await operations.rename(RedisKey("a"), to: RedisKey("b")) }
        await #expect(throws: DatabaseError.readOnly) { try await operations.setTTL(RedisKey("a"), seconds: 5) }
        await #expect(throws: DatabaseError.readOnly) { try await operations.setTTL(RedisKey("a"), milliseconds: 5) }
        await #expect(throws: DatabaseError.readOnly) { try await operations.removeTTL(RedisKey("a")) }
        await #expect(throws: DatabaseError.readOnly) { try await operations.delete([RedisKey("a")]) }
        await #expect(throws: DatabaseError.readOnly) { try await operations.copy(RedisKey("a"), to: RedisKey("b")) }
        #expect(session.sent.isEmpty)
    }

    @Test("An ACL refusal comes through in the server’s words: catches NOPERM turned into a vague error")
    func aclRefusals() async throws {
        let refusal = RedisError(message: "NOPERM this user has no permissions to run the 'renamenx' command")
        let operations = RedisKeyOperations(session: session(["RENAMENX a b": .error(refusal)]), database: 0)
        await #expect(throws: refusal) { try await operations.rename(RedisKey("a"), to: RedisKey("b")) }
    }

    @Test("Errors about keys read as sentences with advice: catches bare codes shown to people")
    func messages() {
        #expect(RedisKeyError.keyNotFound(RedisKey("user:1")).errorDescription?.hasPrefix("The key “user:1” no longer exists.") == true)
        let changed = RedisKeyError.typeChanged(RedisKey("k"), expected: .hash, actual: .list).errorDescription ?? ""
        #expect(changed.contains("holds a List now, not a Hash"))
        #expect(RedisKeyError.needsVersion(feature: "Removing several elements at once", version: RedisVersion(6, 2)).errorDescription
            == "Removing several elements at once needs Redis 6.2 or later.")
        let long = RedisKey(String(repeating: "x", count: 200))
        #expect((RedisKeyError.nameInUse(long).errorDescription ?? "").count < 140)
    }
}
