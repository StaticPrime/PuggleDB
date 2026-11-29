import Foundation
import Testing
@testable import PuggleDBKit

/// Bloom and cuckoo filters, count-min sketches, top-k lists and t-digests: their summaries in RESP2 and RESP3,
/// adding and checking, making them, and servers without them.
@Suite("Redis probabilistic types", .timeLimit(.minutes(1)))
struct RedisProbabilisticTests {
    typealias F = RedisModuleKeyFixtures
    let key = RedisKey("p")

    // MARK: Summaries

    @Test("BF.INFO and CF.INFO read RESP2 lists and RESP3 maps, a filter that can't grow included: catches a null expansion read as 0")
    func filterInfo() async throws {
        let session = F.session(replies: [
            "BF.INFO a": F.simpleFlat(("Capacity", .integer(1000)), ("Size", .integer(1480)), ("Number of filters", .integer(1)),
                                      ("Number of items inserted", .integer(3)), ("Expansion rate", .integer(2))),
            "BF.INFO b": F.simpleMap(("Capacity", .integer(100)), ("Size", .integer(216)), ("Number of filters", .integer(1)),
                                     ("Number of items inserted", .integer(0)), ("Expansion rate", .null)),
            "CF.INFO c": F.simpleMap(("Size", .integer(1080)), ("Number of buckets", .integer(512)), ("Number of filters", .integer(1)),
                                     ("Number of items inserted", .integer(1)), ("Number of items deleted", .integer(0)), ("Bucket size", .integer(2)),
                                     ("Expansion rate", .integer(1)), ("Max iterations", .integer(20))),
        ])
        let a = try await RedisBloomFilters(session: session, database: 0).info(of: RedisKey("a"))
        #expect(a == RedisBloomInfo(capacity: 1000, size: 1480, filterCount: 1, itemCount: 3, expansionRate: 2, fields: a.fields))
        let b = try await RedisBloomFilters(session: session, database: 0).info(of: RedisKey("b"))
        #expect(b.expansionRate == nil && b.capacity == 100)
        let c = try await RedisCuckooFilters(session: session, database: 0).info(of: RedisKey("c"))
        #expect(c.bucketCount == 512 && c.bucketSize == 2 && c.maxIterations == 20 && c.deletedCount == 0)
    }

    @Test("CMS.INFO, TOPK.INFO and TDIGEST.INFO read both protocols, a decay as text or double, and older digests without observations")
    func otherInfo() async throws {
        let session = F.session(replies: [
            "CMS.INFO c": F.simpleFlat(("width", .integer(2000)), ("depth", .integer(5)), ("count", .integer(4)), ("cell_size", .integer(4))),
            "TOPK.INFO t": F.simpleFlat(("k", .integer(3)), ("width", .integer(50)), ("depth", .integer(4)), ("decay", .bulk("0.9"))),
            "TOPK.INFO t3": F.simpleMap(("k", .integer(3)), ("width", .integer(8)), ("depth", .integer(7)), ("decay", .double(0.9))),
            "TDIGEST.INFO d": F.simpleMap(("Compression", .integer(100)), ("Capacity", .integer(610)), ("Merged nodes", .integer(5)),
                                          ("Unmerged nodes", .integer(0)), ("Merged weight", .integer(5)), ("Unmerged weight", .integer(0)),
                                          ("Observations", .integer(5)), ("Total compressions", .integer(1)), ("Memory usage", .integer(9840))),
            "TDIGEST.INFO old": F.simpleFlat(("Compression", .integer(100)), ("Capacity", .integer(610)), ("Merged nodes", .integer(2)),
                                             ("Unmerged nodes", .integer(1)), ("Merged weight", .bulk("2.000000")), ("Unmerged weight", .bulk("1.000000")),
                                             ("Total compressions", .integer(1))),
        ])
        let sketch = try await RedisCountMinSketches(session: session, database: 0).info(of: RedisKey("c"))
        #expect(sketch.width == 2000 && sketch.depth == 5 && sketch.count == 4 && sketch.fields.count == 4)
        let topK = RedisTopK(session: session, database: 0)
        #expect(try await topK.info(of: RedisKey("t")).decay == 0.9)
        #expect(try await topK.info(of: RedisKey("t3")).width == 8)
        let digests = RedisTDigests(session: session, database: 0)
        let d = try await digests.info(of: RedisKey("d"))
        #expect(d.observations == 5 && d.memoryUsage == 9840 && d.mergedWeight == 5)
        let old = try await digests.info(of: RedisKey("old"))
        #expect(old.observations == nil && old.memoryUsage == nil && old.mergedWeight == 2 && old.unmergedWeight == 1)
    }

    // MARK: Adding and checking

    @Test("Bloom and cuckoo answers read as integers (RESP2) or booleans (RESP3), and items stay bytes")
    func filterAnswers() async throws {
        let raw = Data([0xFF, 0x00])
        let session = F.session { line in
            switch line {
            case "BF.ADD p a": .integer(1)
            case "BF.MADD p a b": .array([.integer(0), .integer(1)])
            case "BF.EXISTS p a": .boolean(true)
            case "BF.MEXISTS p a z": .array([.boolean(true), .boolean(false)])
            case RedisCommand("BF.ADD", "p", RedisArgument(raw)).description: .integer(1)
            case "CF.ADD p a": .integer(1)
            case "CF.ADDNX p a": .integer(0)
            case "CF.EXISTS p a": .boolean(true)
            case "CF.COUNT p a": .integer(2)
            case "CF.DEL p a": .integer(1)
            default: .error(RedisError(message: "ERR not scripted: \(line)"))
            }
        }
        let bloom = RedisBloomFilters(session: session, database: 0)
        #expect(try await bloom.add(F.bytes("a"), to: key))
        #expect(try await bloom.add([F.bytes("a"), F.bytes("b")], to: key) == [false, true])
        #expect(try await bloom.contains(F.bytes("a"), in: key))
        #expect(try await bloom.contains([F.bytes("a"), F.bytes("z")], in: key) == [true, false])
        #expect(try await bloom.add(raw, to: key))
        #expect(try await bloom.add([], to: key) == [])
        let cuckoo = RedisCuckooFilters(session: session, database: 0)
        #expect(try await cuckoo.add(F.bytes("a"), to: key))
        #expect(try await !cuckoo.addIfMissing(F.bytes("a"), to: key))
        #expect(try await cuckoo.contains(F.bytes("a"), in: key))
        #expect(try await cuckoo.count(of: F.bytes("a"), in: key) == 2)
        #expect(try await cuckoo.delete(F.bytes("a"), from: key))
    }

    @Test("Count-min increments and queries, top-k lists with counts, expelled items and queries")
    func countsAndTopK() async throws {
        let session = F.session(replies: [
            "CMS.INCRBY p a 3 b 1": .array([.integer(3), .integer(1)]),
            "CMS.QUERY p a z": .array([.integer(3), .integer(0)]),
            "TOPK.LIST p WITHCOUNT": .array([.bulk("b"), .integer(6), .bulk("a"), .integer(3)]),
            "TOPK.LIST p": .strings("b", "a"),
            "TOPK.ADD p a c": .array([.null, .bulk("d")]),
            "TOPK.INCRBY p b 5": .array([.null]),
            "TOPK.QUERY p a z": .array([.integer(1), .integer(0)]),
        ])
        let sketches = RedisCountMinSketches(session: session, database: 0)
        #expect(try await sketches.increment([RedisCountMinIncrement(item: F.bytes("a"), amount: 3), RedisCountMinIncrement(item: F.bytes("b"), amount: 1)],
                                             in: key) == [3, 1])
        #expect(try await sketches.counts(of: [F.bytes("a"), F.bytes("z")], in: key) == [3, 0])
        let topK = RedisTopK(session: session, database: 0)
        #expect(try await topK.items(of: key) == [RedisTopKItem(item: F.bytes("b"), count: 6), RedisTopKItem(item: F.bytes("a"), count: 3)])
        #expect(try await topK.items(of: key, withCounts: false).map(\.count) == [nil, nil])
        #expect(try await topK.add([F.bytes("a"), F.bytes("c")], to: key) == [nil, F.bytes("d")])
        #expect(try await topK.increment([RedisTopKIncrement(item: F.bytes("b"), amount: 5)], in: key) == [nil])
        #expect(try await topK.contains([F.bytes("a"), F.bytes("z")], in: key) == [true, false])
    }

    @Test("T-digest estimates read as text (RESP2) or doubles (RESP3), and an empty digest's NaN is no value")
    func digestEstimates() async throws {
        let session = F.session(replies: [
            "TDIGEST.ADD p 1 2.5": .ok,
            "TDIGEST.QUANTILE p 0.5 0.9": .array([.bulk("3"), .double(5.5)]),
            "TDIGEST.CDF p 3": .array([.bulk("0.5")]),
            "TDIGEST.MIN p": .bulk("1"),
            "TDIGEST.MAX p": .double(5.5),
            "TDIGEST.MIN empty": .bulk("nan"),
            "TDIGEST.RANK p 3 100": .array([.integer(2), .integer(5)]),
            "TDIGEST.REVRANK p 3": .array([.integer(2)]),
            "TDIGEST.BYRANK p 0": .array([.bulk("1")]),
            "TDIGEST.TRIMMED_MEAN p 0.1 0.9": .bulk("3.1"),
        ])
        let digests = RedisTDigests(session: session, database: 0)
        try await digests.add([1, 2.5], to: key)
        #expect(try await digests.quantiles([0.5, 0.9], in: key) == [3, 5.5])
        #expect(try await digests.cumulativeFractions(of: [3], in: key) == [0.5])
        #expect(try await digests.minimum(of: key) == 1)
        #expect(try await digests.maximum(of: key) == 5.5)
        #expect(try await digests.minimum(of: RedisKey("empty")) == nil)
        #expect(try await digests.ranks(of: [3, 100], in: key) == [2, 5])
        #expect(try await digests.reverseRanks(of: [3], in: key) == [2])
        #expect(try await digests.values(atRanks: [0], in: key) == [1])
        #expect(try await digests.trimmedMean(of: key, from: 0.1, to: 0.9) == 3.1)
        await #expect(throws: RedisProbabilisticError.self) { try await digests.trimmedMean(of: key, from: 0.9, to: 0.1) }
    }

    // MARK: Making

    @Test("Each type is made with its own command and settings, after the name is checked; settings out of range never leave")
    func creating() async throws {
        let session = F.session { line in
            switch line {
            case "EXISTS taken": .integer(1)
            case let line where line.hasPrefix("EXISTS"): .integer(0)
            case "BF.RESERVE p 0.01 1000 EXPANSION 4", "BF.RESERVE q 0.001 50 NONSCALING", "CF.RESERVE p 1000 BUCKETSIZE 4 MAXITERATIONS 10 EXPANSION 2",
                 "CMS.INITBYDIM p 2000 5", "CMS.INITBYPROB q 0.001 0.01", "TOPK.RESERVE p 3 50 4 0.9", "TOPK.RESERVE q 10", "TDIGEST.CREATE p COMPRESSION 200",
                 "TDIGEST.CREATE q": .ok
            case "EXPIRE p 100": .integer(1)
            default: .error(RedisError(message: "ERR not scripted: \(line)"))
            }
        }
        let p = key, q = RedisKey("q")
        #expect(try await RedisBloomFilters(session: session, database: 0).create(p, errorRate: 0.01, capacity: 1000, expansion: 4, ttl: 100) == RedisProbabilisticCreation())
        _ = try await RedisBloomFilters(session: session, database: 0).create(q, errorRate: 0.001, capacity: 50, expansion: 4, nonScaling: true)
        _ = try await RedisCuckooFilters(session: session, database: 0).create(p, capacity: 1000, bucketSize: 4, maxIterations: 10, expansion: 2)
        _ = try await RedisCountMinSketches(session: session, database: 0).create(p, width: 2000, depth: 5)
        _ = try await RedisCountMinSketches(session: session, database: 0).create(q, errorRate: 0.001, probability: 0.01)
        _ = try await RedisTopK(session: session, database: 0).create(p, k: 3, width: 50, depth: 4, decay: 0.9)
        _ = try await RedisTopK(session: session, database: 0).create(q, k: 10)
        _ = try await RedisTDigests(session: session, database: 0).create(p, compression: 200)
        _ = try await RedisTDigests(session: session, database: 0).create(q)
        await #expect(throws: RedisProbabilisticError.keyExists(RedisKey("taken"))) {
            try await RedisBloomFilters(session: session, database: 0).create(RedisKey("taken"), errorRate: 0.01, capacity: 10)
        }
        await #expect(throws: RedisProbabilisticError.self) { try await RedisBloomFilters(session: session, database: 0).create(p, errorRate: 1.5, capacity: 10) }
        await #expect(throws: RedisProbabilisticError.self) { try await RedisTopK(session: session, database: 0).create(p, k: 3, width: 50) }
        await #expect(throws: RedisProbabilisticError.self) { try await RedisCountMinSketches(session: session, database: 0).create(p, width: 0, depth: 5) }
        #expect(!session.sentLines.contains { $0.hasPrefix("BF.RESERVE p 1.5") || $0.hasPrefix("CMS.INITBYDIM p 0") })
    }

    @Test("A server without the probabilistic types says so for each of them: catches 'unknown command' shown raw")
    func unavailable() async throws {
        let session = F.session { line in line.hasPrefix("EXISTS") ? .integer(0) : F.unknownCommand(String(line.prefix { $0 != " " })) }
        await #expect(throws: RedisProbabilisticError.unavailable) { try await RedisBloomFilters(session: session, database: 0).info(of: key) }
        await #expect(throws: RedisProbabilisticError.unavailable) { try await RedisCuckooFilters(session: session, database: 0).add(F.bytes("a"), to: key) }
        await #expect(throws: RedisProbabilisticError.unavailable) { try await RedisCountMinSketches(session: session, database: 0).create(key, width: 1, depth: 1) }
        await #expect(throws: RedisProbabilisticError.unavailable) { try await RedisTopK(session: session, database: 0).items(of: key) }
        await #expect(throws: RedisProbabilisticError.unavailable) { try await RedisTDigests(session: session, database: 0).minimum(of: key) }
    }
}
