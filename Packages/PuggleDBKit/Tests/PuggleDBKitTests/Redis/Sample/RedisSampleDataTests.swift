import Compression
import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redis sample data", .timeLimit(.minutes(1)))
struct RedisSampleDataTests {
    private typealias T = RedisSampleTest

    /// Every key of a database with its type, TTL and value, as commands read them, in SCAN order.
    private static func dump(_ server: RedisSampleServer, database: Int) -> [String] {
        let client = server.openClient(database: database)
        defer { server.closeClient(client) }
        let keys = server.line("SCAN 0 COUNT 100000", client: client).elements?.last?.elements?.compactMap(\.data) ?? []
        return keys.map { key in
            let quoted = RedisCommandLine.quote(key)
            let type = server.line("TYPE \(quoted)", client: client).string ?? ""
            let value: RedisValue
            switch type {
            case "string": value = server.line("GET \(quoted)", client: client)
            case "hash": value = server.line("HGETALL \(quoted)", client: client)
            case "list": value = server.line("LRANGE \(quoted) 0 -1", client: client)
            case "set": value = server.line("SMEMBERS \(quoted)", client: client)
            case "zset": value = server.line("ZRANGE \(quoted) 0 -1 WITHSCORES", client: client)
            case "stream": value = server.line("XINFO STREAM \(quoted) FULL COUNT 0", client: client)
            default: value = server.line("JSON.GET \(quoted)", client: client)
            }
            return "\(quoted) \(type) \(server.line("PTTL \(quoted)", client: client)) \(value)"
        }
    }

    @Test("Building the sample twice gives the same keys, values, TTLs and SCAN order: catches screenshots that change from run to run")
    func deterministic() {
        let first = T.sampleServer()
        let second = T.sampleServer()
        for database in [0, 1, 3] {
            #expect(Self.dump(first, database: database) == Self.dump(second, database: database), "db\(database)")
        }
    }

    @Test("The sample holds the pet shop's cache: every type, namespaces three levels deep, keys in databases 0, 1 and 3: catches a missing kind of key")
    func shape() throws {
        let server = T.sampleServer()
        let counts = server.keyCounts
        let db0 = try #require(counts[0])
        #expect(db0 >= 280 && db0 <= 330)
        #expect(counts[1] == 2 && counts[3] == 2)
        #expect(Set(counts.keys) == [0, 1, 3])
        var types: [String: Int] = [:]
        let keys = server.line("KEYS *").elements?.compactMap(\.data) ?? []
        for key in keys { types[server.run(RedisCommand(arguments: [Data("TYPE".utf8), key])).string ?? "", default: 0] += 1 }
        #expect(types["hash"].map { $0 >= 40 } == true)
        #expect(types["string"].map { $0 >= 60 } == true)
        #expect(types["list"].map { $0 >= 20 } == true)
        #expect(types["set"].map { $0 >= 40 } == true)
        #expect(types["zset"] == 2)
        #expect(types["stream"] == 1)
        #expect(types["ReJSON-RL"] == 30)
        #expect(server.line("TYPE user:1001") == .simple("hash"))
        #expect(server.line("HGET user:1001 pug") == .bulk("Biscuit"))
        #expect(server.line("HTTL user:1003 FIELDS 1 reset_token").elements?.first?.int.map { $0 > 0 } == true)
        let sessions = server.line("SCAN 0 MATCH session:* COUNT 1000").elements?.last?.texts ?? []
        #expect(sessions.count == 30)
        for session in sessions {
            #expect((server.line("TTL \(session)").int ?? 0) > 0, "\(session)")
        }
        #expect(server.line("EXISTS stats:visits:daily:2026-11-27") == .integer(1))
        #expect(server.line("OBJECT ENCODING orders:recent:ids") == .bulk("intset"))
        #expect(server.line("OBJECT ENCODING visitors:today") == .bulk("hashtable"))
        #expect(server.line("OBJECT ENCODING inventory:stock") == .bulk("hashtable"))
        #expect(server.line("OBJECT ENCODING ranking:products:views") == .bulk("skiplist"))
        #expect(server.line("OBJECT ENCODING log:app:errors") == .bulk("quicklist"))
        #expect(server.line("ZCARD leaderboard:treats") == .integer(36))
        #expect(server.line("JSON.GET product:TOY-TACO $.name") == .bulk("[\"Squeaky Taco Toy\"]"))
        #expect(server.run(RedisCommand(arguments: [Data("GET".utf8), Data([0x62, 0x69, 0x6E, 0x3A, 0xFF, 0xFE, 0x00, 0x01])])) == .bulk("a key whose name isn’t UTF-8"))
        #expect(server.line("SELECT 3") == .ok)
        #expect(server.line("LLEN queue:emails") == .integer(4))
        #expect(server.line("SELECT 0") == .ok)
    }

    @Test("The order stream has consumer groups with entries still pending, and its IDs come from the reference date: catches a stream the stream views can't show")
    func orderStream() throws {
        let server = T.sampleServer()
        #expect(server.line("XLEN events:orders") == .integer(120))
        let groups = server.line("XINFO GROUPS events:orders").elements ?? []
        #expect(groups.compactMap { $0.field("name")?.string } == ["analytics", "fulfillment"])
        let fulfillment = try #require(groups.last)
        let pending = try #require(fulfillment.field("pending")?.int)
        #expect(pending > 0 && pending < 105)
        #expect(groups.first?.field("pending") == .integer(0))
        let consumers = server.line("XINFO CONSUMERS events:orders fulfillment").elements?.compactMap { $0.field("name")?.string }
        #expect(consumers == ["packer-1", "packer-2", "packer-3"])
        let first = try #require(server.line("XRANGE events:orders - + COUNT 1").elements?.first?.elements?.first?.string)
        let milliseconds = try #require(Int64(first.split(separator: "-").first ?? ""))
        let reference = Int64(RedisSampleData.referenceDate.timeIntervalSince1970 * 1000)
        #expect(milliseconds < reference && milliseconds > reference - 86_400_000)
        #expect(server.line("XPENDING events:orders fulfillment").elements?.first == .integer(pending))
    }

    @Test("The binary values are real gzip, MessagePack and float32 data: catches values the browser's decoders can't read")
    func binaryValues() throws {
        let server = T.sampleServer()
        let gzip = try #require(server.line("GET cache:page:home:gzip").data)
        #expect(gzip.prefix(3) == Data([0x1F, 0x8B, 0x08]))
        let size = gzip.suffix(4).reduce(into: UInt32(0)) { $0 = $0 >> 8 | UInt32($1) << 24 }
        let crc = gzip.dropLast(4).suffix(4).reduce(into: UInt32(0)) { $0 = $0 >> 8 | UInt32($1) << 24 }
        let deflated = Data(gzip.dropFirst(10).dropLast(8))
        var decoded = [UInt8](repeating: 0, count: Int(size))
        let count = deflated.withUnsafeBytes { source in
            compression_decode_buffer(&decoded, decoded.count, source.bindMemory(to: UInt8.self).baseAddress!, deflated.count, nil, COMPRESSION_ZLIB)
        }
        #expect(count == Int(size))
        #expect(RedisSampleBinary.crc32(Data(decoded)) == crc)
        #expect(String(decoding: decoded, as: UTF8.self).contains("PuggleSoft Pet Shop"))
        let msgpack = try #require(server.line("GET cache:pet:biscuit:msgpack").data)
        #expect(msgpack.first == 0x86)
        #expect(msgpack.contains(Data("Biscuit".utf8).first!))
        let vector = try #require(server.line("GET embedding:product:TOY-TACO").data)
        #expect(vector.count == 64)
        let floats = stride(from: 0, to: 64, by: 4).map { offset in
            Float(bitPattern: vector[offset..<offset + 4].enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) })
        }
        #expect(floats.allSatisfy { $0 >= -1 && $0 <= 1 })
    }

    @Test("The server looks lived in: twelve days up, the shop's clients connected, a believable slow log and command counts: catches an empty overview")
    func serverStory() throws {
        let server = T.sampleServer()
        let info = RedisInfo(parsing: server.line("INFO everything").string ?? "")
        #expect(try #require(info.int("uptime_in_days")) == 12)
        #expect(try #require(info.int("connected_clients")) >= 5)
        #expect(try #require(info.int("total_commands_processed")) > 18_000_000)
        #expect(try #require(info.int("instantaneous_ops_per_sec")) > 20)
        #expect(info["cmdstat_get"]?.hasPrefix("calls=6214008,") == true)
        let clients = server.line("CLIENT LIST").string ?? ""
        for name in ["web-1", "web-2", "worker-orders", "metrics-exporter", "cron-nightly"] {
            #expect(clients.contains("name=\(name) "), "\(name)")
        }
        let slow = server.line("SLOWLOG GET 10").elements ?? []
        #expect(slow.count == 6)
        #expect(slow.last?.elements?[3] == .strings("KEYS", "user:*"))
        #expect(slow.allSatisfy { ($0.elements?[2].int ?? 0) >= 10_000 })
        #expect(server.line("SLOWLOG LEN") == .integer(6))
        #expect(server.line("DBSIZE") == .integer(Int64(server.keyCounts[0] ?? 0)))
    }

    @Test("Sessions and rate limits expire as the clock moves, leaving the rest: catches TTLs counted from the wrong moment")
    func expiry() throws {
        let server = T.sampleServer()
        let before = try #require(server.keyCounts[0])
        server.clock.advance(seconds: 3 * 3600)
        server.sweepExpiredKeys()
        let after = try #require(server.keyCounts[0])
        #expect(before - after >= 30 + 20)
        #expect(server.line("EXISTS user:1001") == .integer(1))
        #expect(server.line("SCAN 0 MATCH session:* COUNT 1000").elements?.last == .array([]))
    }

    @Test("SCAN walks 100,000 keys quickly, each exactly once, and the sample builds quickly: catches a SCAN that slows down with the keyspace")
    func performance() throws {
        let clock = ContinuousClock()
        let build = clock.measure { _ = T.sampleServer() }
        #expect(build < .seconds(5))
        let server = T.server()
        for batch in 0..<100 {
            var arguments: [RedisArgument] = []
            for index in 0..<1000 {
                let number = batch * 1000 + index
                arguments.append(RedisArgument("bulk:\(number % 97):\(number)"))
                arguments.append("v")
            }
            server.run(RedisCommand("MSET", arguments: arguments))
        }
        #expect(server.keyCounts[0] == 100_000)
        var seen = Set<String>()
        var calls = 0
        let walk = clock.measure {
            var cursor = "0"
            repeat {
                let parts = server.line("SCAN \(cursor) COUNT 1000").elements ?? []
                cursor = parts.first?.string ?? "0"
                for key in parts.last?.elements ?? [] { if let text = key.string { seen.insert(text) } }
                calls += 1
            } while cursor != "0" && calls < 10_000
        }
        #expect(seen.count == 100_000)
        #expect(calls >= 100 && calls < 120)
        #expect(walk < .seconds(10))
        let matched = clock.measure { _ = server.line("SCAN 0 MATCH bulk:5:* COUNT 100000") }
        #expect(matched < .seconds(5))
    }
}
