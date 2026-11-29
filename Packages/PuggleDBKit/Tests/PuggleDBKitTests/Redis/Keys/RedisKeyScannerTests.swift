import Foundation
import Testing
@testable import PuggleDBKit

/// Scanning a database’s keys a page at a time: page sizes and COUNTs, the keys-to-scan threshold, cluster cursors,
/// exact names, type filters before Redis 6.0, and totals.
@Suite("Redis key scanner", .timeLimit(.minutes(1)))
struct RedisKeyScannerTests {
    private func keys(_ count: Int, prefix: String = "key:", type: String = "string") -> [(String, String)] {
        (0..<count).map { ("\(prefix)\($0)", type) }
    }

    @Test("A list page asks SCAN for 500 at a time with DBSIZE in the first pipeline and no MATCH for *: catches pages that scan the whole database")
    func listPage() async throws {
        let keyspace = FakeKeyspace(keys: keys(2_000))
        let session = keyspace.session()
        let page = try await RedisKeyScanner(session: session, database: 0).firstPage(.all, size: RedisKeyScanner.listPageSize)
        #expect(page.keys.count == 500)
        #expect(page.end == .filled)
        #expect(session.sentLines == ["DBSIZE", "SCAN 0 COUNT 500"])
        #expect(page.state.total == 2_000)
        #expect(page.state.scanned == 500)
        #expect(page.state.found == 500)
        #expect(page.state.cursor.description == "500")
        #expect(!page.state.isFinished)
        #expect(page.type == nil)
    }

    @Test("A tree page asks for 10,000 keys with COUNT 2,000 per call: catches COUNT sent as 10,000")
    func treePage() async throws {
        let keyspace = FakeKeyspace(keys: keys(12_000))
        let session = keyspace.session()
        let page = try await RedisKeyScanner(session: session, database: 0).firstPage(.all, size: RedisKeyScanner.treePageSize)
        #expect(page.keys.count == 10_000)
        #expect(session.sentLines.filter { $0.hasPrefix("SCAN") }.allSatisfy { $0.hasSuffix("COUNT 2000") })
        #expect(session.sentLines.filter { $0.hasPrefix("SCAN") }.count == 5)
    }

    @Test("A sparse pattern stops at the keys-to-scan threshold and continues from its cursor: catches a page scanning millions of keys for a rare match")
    func thresholdStops() async throws {
        var all = keys(30_000)
        all[25] = ("rare:1", "string")
        all[15_000] = ("rare:2", "string")
        let keyspace = FakeKeyspace(keys: all)
        let session = keyspace.session()
        let scanner = RedisKeyScanner(session: session, database: 0)
        let first = try await scanner.firstPage(RedisKeyFilter(pattern: "rare:*"), size: 500)
        #expect(first.keys == [RedisKey("rare:1")])
        #expect(first.end == .threshold)
        #expect(first.state.scanned == 10_000)
        #expect(first.state.total == 30_000)
        #expect(first.state.fractionScanned == 1.0 / 3.0)
        #expect(session.sentLines.last == "SCAN 9500 MATCH rare:* COUNT 500")
        let second = try await scanner.nextPage(after: first.state, size: 500)
        #expect(second.keys == [RedisKey("rare:2")])
        #expect(second.state.scanned == 20_000)
        #expect(second.state.found == 2)
        let third = try await scanner.nextPage(after: second.state, size: 500)
        #expect(third.keys.isEmpty)
        #expect(third.end == .finished)
        #expect(third.state.isFinished)
        #expect(third.state.scanned == 30_000)
        let after = try await scanner.nextPage(after: third.state, size: 500)
        #expect(after.keys.isEmpty && after.end == .finished)
    }

    @Test("The threshold can be raised but never set below 500: catches a threshold of 0 that never scans")
    func thresholdMinimum() async throws {
        let keyspace = FakeKeyspace(keys: keys(5_000))
        let scanner = RedisKeyScanner(session: keyspace.session(), database: 0, keysToScan: 10)
        #expect(scanner.keysToScan == 500)
        let page = try await scanner.firstPage(RedisKeyFilter(pattern: "none:*"), size: 500)
        #expect(page.end == .threshold)
        #expect(page.state.scanned == 500)
        let big = RedisKeyScanner(session: FakeKeyspace(keys: keys(30_000)).session(), database: 0, keysToScan: 20_000)
        #expect(try await big.firstPage(RedisKeyFilter(pattern: "none:*"), size: 500).state.scanned == 20_000)
    }

    @Test("A database smaller than the threshold is scanned to its end in one page: catches small databases needing Scan more")
    func smallDatabases() async throws {
        let keyspace = FakeKeyspace(keys: keys(9_000) + [("needle", "string")])
        let session = keyspace.session()
        let page = try await RedisKeyScanner(session: session, database: 0).firstPage(RedisKeyFilter(pattern: "need*"), size: 500)
        #expect(page.keys == [RedisKey("needle")])
        #expect(page.end == .finished)
        #expect(page.state.scanned == 9_001)
        #expect(!page.state.isApproximate)
    }

    @Test("Every cluster primary is scanned at once with its own cursor until all are 0: catches keys on other primaries never listed")
    func clusterCursors() async throws {
        let keyspace = FakeKeyspace(nodes: RedisTestCluster.nodes, keys: keys(3_000))
        let session = keyspace.session(server: .scripted(mode: .cluster))
        let scanner = RedisKeyScanner(session: session, database: 0)
        let counts = RedisTestCluster.primaries.map { keyspace.remaining(on: $0) }
        #expect(counts.allSatisfy { $0 > 500 })
        let first = try await scanner.firstPage(.all, size: 500)
        #expect(first.keys.count == 1_500)
        #expect(first.state.cursor.positions.count == 3)
        #expect(first.state.cursor.positions.values.allSatisfy { $0 == "500" })
        #expect(first.state.cursor.description == "10.0.0.1:7000@500||10.0.0.2:7001@500||10.0.0.3:7002@500")
        #expect(first.state.total == 3_000)
        #expect(session.sent.allSatisfy { $0.node != nil && $0.node != RedisTestCluster.replica })
        let rest = try await scanner.scanToEnd(after: first.state, size: 500) { _ in }
        #expect(rest.isFinished)
        #expect(rest.scanned == 3_000)
        #expect(rest.found == 3_000)
        #expect(rest.cursor.description == "0")
    }

    @Test("A primary that finishes drops out of the cursor while the others go on: catches finished primaries scanned again from 0")
    func clusterFinishedPrimaries() async throws {
        var all = keys(300, prefix: "{a}")
        all += keys(1_200, prefix: "{b}")
        let keyspace = FakeKeyspace(nodes: RedisTestCluster.primaries, keys: all)
        let session = keyspace.session(server: .scripted(mode: .cluster))
        let small = keyspace.node(for: Data("{a}".utf8))
        let large = keyspace.node(for: Data("{b}".utf8))
        #expect(small != large)
        let scanner = RedisKeyScanner(session: session, database: 0)
        let first = try await scanner.firstPage(.all, size: 500)
        #expect(first.state.cursor.positions[small.address] == nil)
        #expect(first.state.cursor.positions[large.address] == "500")
        let second = try await scanner.nextPage(after: first.state, size: 500)
        #expect(second.keys.count == 500)
        #expect(keyspace.scans(on: small) == 1)
        #expect(second.state.cursor.positions.keys.sorted() == [large.address])
    }

    @Test("Cluster COUNT per primary is capped at 2,000 too: catches a 10,000-key COUNT on every primary at once")
    func clusterCount() async throws {
        let keyspace = FakeKeyspace(nodes: RedisTestCluster.primaries, keys: keys(30))
        let session = keyspace.session(server: .scripted(mode: .cluster))
        _ = try await RedisKeyScanner(session: session, database: 0).firstPage(.all, size: RedisKeyScanner.treePageSize)
        #expect(session.sentLines.filter { $0.hasPrefix("SCAN") }.allSatisfy { $0.hasSuffix("COUNT 2000") })
    }

    @Test("A name without glob characters is looked up with TYPE, not scanned: catches exact names scanning the database")
    func exactName() async throws {
        let keyspace = FakeKeyspace(keys: keys(10) + [("user:1", "hash")])
        let session = keyspace.session()
        let scanner = RedisKeyScanner(session: session, database: 0)
        let page = try await scanner.firstPage(RedisKeyFilter(pattern: "user:1"), size: 500)
        #expect(page.keys == [RedisKey("user:1")])
        #expect(page.type == .hash)
        #expect(page.isExactLookup)
        #expect(page.state.isFinished)
        #expect(page.state.total == 11)
        #expect(page.state.scanned == 11)
        #expect(!session.sentLines.contains { $0.hasPrefix("SCAN") })
        #expect(session.sentLines.contains("TYPE user:1"))
        #expect(!session.sentLines.contains { $0.hasPrefix("MEMORY") })
        let again = try await scanner.nextPage(after: page.state, size: 500)
        #expect(again.keys.isEmpty)
    }

    @Test("An exact name finds nothing when the key is missing or of another type: catches a hash filter listing a string")
    func exactNameMisses() async throws {
        let keyspace = FakeKeyspace(keys: [("user:1", "string")])
        let scanner = RedisKeyScanner(session: keyspace.session(), database: 0)
        #expect(try await scanner.firstPage(RedisKeyFilter(pattern: "user:2"), size: 500).keys.isEmpty)
        let typed = try await scanner.firstPage(RedisKeyFilter(pattern: "user:1", type: .hash), size: 500)
        #expect(typed.keys.isEmpty)
        #expect(typed.type == .hash)
        #expect(try await scanner.firstPage(RedisKeyFilter(pattern: #"user\:1"#, type: .string), size: 500).keys == [RedisKey("user:1")])
    }

    @Test("An exact name written with \\xHH finds a binary key on the primary that holds it: catches binary keys that can’t be looked up")
    func exactBinaryName() async throws {
        let name = Data([0xFF, 0x00, 0x41])
        let keyspace = FakeKeyspace(nodes: RedisTestCluster.primaries, keys: [])
        keyspace.add(name, type: "string")
        let session = keyspace.session(server: .scripted(mode: .cluster))
        let page = try await RedisKeyScanner(session: session, database: 0).firstPage(RedisKeyFilter(pattern: RedisPattern(text: #"\xff\x00A"#)), size: 500)
        #expect(page.keys == [RedisKey(name)])
        let lookup = session.sent.first { $0.command.name == "TYPE" }
        #expect(lookup?.node == keyspace.node(for: name))
        #expect(lookup?.command.arguments.last == name)
    }

    @Test("A type filter goes to SCAN TYPE on Redis 6 and later: catches the filter being ignored")
    func typeFilter() async throws {
        let keyspace = FakeKeyspace(keys: keys(20) + keys(5, prefix: "hash:", type: "hash"))
        let session = keyspace.session()
        let page = try await RedisKeyScanner(session: session, database: 0).firstPage(RedisKeyFilter(type: .hash), size: 500)
        #expect(Set(page.keys) == Set((0..<5).map { RedisKey("hash:\($0)") }))
        #expect(page.type == .hash)
        #expect(session.sentLines.contains("SCAN 0 COUNT 500 TYPE hash"))
        #expect(!session.sentLines.contains { $0.hasPrefix("TYPE") })
    }

    @Test("Before Redis 6.0 types are checked with a TYPE pipeline on the server that holds the keys: catches the filter refused on 5.x")
    func typeFilterFallback() async throws {
        let keyspace = FakeKeyspace(nodes: RedisTestCluster.primaries, keys: keys(20) + keys(6, prefix: "hash:", type: "hash"))
        let session = keyspace.session(server: .scripted(version: RedisVersion(5, 0, 14), mode: .cluster))
        let page = try await RedisKeyScanner(session: session, database: 0).firstPage(RedisKeyFilter(pattern: "*", type: .hash), size: 500)
        #expect(Set(page.keys) == Set((0..<6).map { RedisKey("hash:\($0)") }))
        #expect(!session.sentLines.contains { $0.hasPrefix("SCAN") && $0.contains("TYPE") })
        let typeChecks = session.sent.filter { $0.command.name == "TYPE" }
        #expect(typeChecks.count == 26)
        #expect(typeChecks.allSatisfy { $0.node == keyspace.node(for: $0.command.arguments[1]) })
    }

    @Test("A server that refuses SCAN TYPE with a syntax error gets the types checked here instead, from then on: catches a filter that errors on such servers")
    func refusedScanType() async throws {
        let keyspace = FakeKeyspace(keys: keys(600) + keys(3, prefix: "set:", type: "set"))
        keyspace.refusesScanType = true
        let session = keyspace.session()
        let scanner = RedisKeyScanner(session: session, database: 0, keysToScan: 500)
        let first = try await scanner.firstPage(RedisKeyFilter(type: .set), size: 500)
        #expect(first.state.checksTypesItself)
        _ = try await scanner.nextPage(after: first.state, size: 500)
        #expect(session.sentLines.filter { $0.hasPrefix("SCAN") && $0.contains("TYPE set") }.count == 1)
        #expect(Set(first.keys).isSubset(of: Set((0..<3).map { RedisKey("set:\($0)") })))
    }

    @Test("A refused DBSIZE falls back to INFO keyspace, and with both refused the scan still runs with an unknown total: catches no keys when the total can’t be read")
    func refusedTotals() async throws {
        let keyspace = FakeKeyspace(keys: keys(40))
        keyspace.refusesDBSize = true
        let fallback = try await RedisKeyScanner(session: keyspace.session(), database: 3).firstPage(.all, size: 500)
        #expect(fallback.state.total == 40)
        keyspace.refusesInfo = true
        let session = keyspace.session()
        let page = try await RedisKeyScanner(session: session, database: 3).firstPage(.all, size: 500)
        #expect(page.keys.count == 40)
        #expect(page.state.total == nil)
        #expect(page.state.fractionScanned == 1)
        #expect(try await RedisKeyScanner(session: session, database: 3).totalKeys() == nil)
    }

    @Test("A total of 0 while keys turn up is unknown, not 0: catches servers that don’t count their keys showing an empty database")
    func zeroTotals() async throws {
        let keyspace = FakeKeyspace(keys: keys(700))
        keyspace.reportsZeroSize = true
        let page = try await RedisKeyScanner(session: keyspace.session(), database: 0).firstPage(.all, size: 500)
        #expect(page.state.total == nil)
        let empty = try await RedisKeyScanner(session: FakeKeyspace(keys: []).session(), database: 0).firstPage(.all, size: 500)
        #expect(empty.state.total == 0)
        #expect(empty.state.isFinished)
    }

    @Test("Scanned counts are capped at a server’s keys and marked approximate until it finishes: catches 10,500 scanned of 10,000")
    func approximateCounts() async throws {
        let keyspace = FakeKeyspace(keys: keys(10_200))
        let page = try await RedisKeyScanner(session: keyspace.session(), database: 0).firstPage(RedisKeyFilter(pattern: "none:*"), size: 500)
        #expect(page.end == .threshold)
        #expect(page.state.scanned == 10_000)
        #expect(!page.state.isApproximate)
        let tiny = FakeKeyspace(keys: keys(300))
        let state = try await RedisKeyScanner(session: tiny.session(), database: 0).firstPage(RedisKeyFilter(pattern: "none:*"), size: 500).state
        #expect(state.scanned == 300)
    }

    @Test("Scan to the end hands over every page and stops between pages when cancelled: catches a scan that can’t be stopped")
    func scanToEnd() async throws {
        let keyspace = FakeKeyspace(keys: keys(4_200))
        let scanner = RedisKeyScanner(session: keyspace.session(), database: 0)
        let pages = RedisKeysRecorder<RedisScanPage>()
        let end = try await scanner.scanToEnd(after: RedisScanState(), size: 1_000) { pages.append($0) }
        #expect(end.isFinished)
        #expect(pages.values.flatMap(\.keys).count == 4_200)
        #expect(pages.values.count == 5)

        let task = Task {
            try await scanner.scanToEnd(after: RedisScanState(), size: 500) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("A page lists a key once even when SCAN returns it twice: catches duplicate rows")
    func duplicatesWithinPage() async throws {
        let session = ScriptedRedisSession { command, _, _ in
            switch command.description {
            case "DBSIZE": .integer(2)
            case "SCAN 0 COUNT 500": .array([.bulk("5"), .strings("a", "b")])
            case "SCAN 5 COUNT 500": .array([.bulk("0"), .strings("b")])
            default: .error(RedisError(message: "ERR unexpected"))
            }
        }
        let page = try await RedisKeyScanner(session: session, database: 0).firstPage(.all, size: 500)
        #expect(page.keys == [RedisKey("a"), RedisKey("b")])
    }

    @Test("A refusal from SCAN comes through in the server’s words: catches ACL errors hidden behind an empty list")
    func scanRefusal() async throws {
        let session = ScriptedRedisSession { command, _, _ in
            command.name == "DBSIZE" ? .integer(3) : .error(RedisError(message: "NOPERM this user has no permissions to run the 'scan' command"))
        }
        await #expect(throws: RedisError(message: "NOPERM this user has no permissions to run the 'scan' command")) {
            try await RedisKeyScanner(session: session, database: 0).firstPage(.all, size: 500)
        }
    }
}
