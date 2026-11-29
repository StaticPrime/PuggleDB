import Foundation
import Testing
@testable import PuggleDBKit

/// Arrays (Redis 8.8's preview type): availability, ranges dense and sparse, big indexes in both protocols, search,
/// aggregates, edits, the key going with its last value, making one, and servers without them. Graphs: the node count.
@Suite("Redis arrays and graphs", .timeLimit(.minutes(1)))
struct RedisArrayAndGraphKeyTests {
    typealias F = RedisModuleKeyFixtures
    let key = RedisKey("ar")

    // MARK: Availability

    @Test("Arrays are found by COMMAND INFO ARGET, or by version when COMMAND is refused")
    func availability() async {
        let present = F.session(replies: ["COMMAND INFO ARGET": .array([.array([.bulk("arget"), .integer(3)])])])
        #expect(await RedisArrayKeys(session: present, database: 0).isAvailable())
        let absent = F.session(replies: ["COMMAND INFO ARGET": .array([.null])])
        #expect(await !RedisArrayKeys(session: absent, database: 0).isAvailable())
        let refusedOld = F.session(version: RedisVersion(8, 6), replies: ["COMMAND INFO ARGET": .error(RedisError(message: "NOPERM no"))])
        #expect(await !RedisArrayKeys(session: refusedOld, database: 0).isAvailable())
        let refusedNew = F.session(version: RedisVersion(8, 8), replies: ["COMMAND INFO ARGET": .error(RedisError(message: "NOPERM no"))])
        #expect(await RedisArrayKeys(session: refusedNew, database: 0).isAvailable())
    }

    // MARK: Reading

    @Test("Lengths and indexes above Int64.max read as strings (RESP2) and big numbers (RESP3): catches the last slots of a huge array lost")
    func bigIndexes() async throws {
        let session = F.session(replies: [
            "ARLEN ar": .bulk("18446744073709551615"),
            "ARCOUNT ar": .integer(6),
            "ARINFO ar": F.map(("count", .integer(6)), ("len", .bigNumber("18446744073709551615")), ("next-insert-index", .integer(0)),
                               ("slices", .integer(2)), ("directory-size", .integer(4)), ("super-dir-entries", .integer(2)), ("slice-size", .integer(4096))),
            "ARSCAN ar 0 18446744073709551614 LIMIT 1000000": .array([.array([.integer(0), .bulk("a")]), .array([.bulk("18446744073709551614"), .bulk("top")]),
                                                                       .array([.bigNumber("18446744073709551613"), .bulk("near")])]),
        ])
        let arrays = RedisArrayKeys(session: session, database: 0)
        #expect(try await arrays.length(of: key) == .max)
        #expect(try await arrays.count(of: key) == 6)
        let info = try await arrays.info(of: key)
        #expect(info.length == .max && info.count == 6 && info.sliceSize == 4096 && info.nextInsertIndex == 0)
        let slots = try await arrays.populatedSlots(of: key)
        #expect(slots.map(\.index) == [0, RedisArrayKeys.maximumIndex, RedisArrayKeys.maximumIndex - 1])
    }

    @Test("Dense ranges number every slot, empty ones nil, both ways round, and refuse spans over 1,000,000")
    func ranges() async throws {
        let session = F.session(replies: [
            "ARGETRANGE ar 0 3": .array([.bulk("a"), .null, .null, .bulk("d")]),
            "ARGETRANGE ar 3 1": .array([.bulk("d"), .null, .bulk("b")]),
            "ARGET ar 5": .null,
            "ARGET ar 0": .bulk("a"),
        ])
        let arrays = RedisArrayKeys(session: session, database: 0)
        #expect(try await arrays.range(of: key, from: 0, to: 3) == [RedisArrayKeySlot(index: 0, value: F.bytes("a")), RedisArrayKeySlot(index: 1, value: nil),
                                                                   RedisArrayKeySlot(index: 2, value: nil), RedisArrayKeySlot(index: 3, value: F.bytes("d"))])
        #expect(try await arrays.range(of: key, from: 3, to: 1).map(\.index) == [3, 2, 1])
        #expect(try await arrays.value(at: 5, in: key) == nil)
        #expect(try await arrays.value(at: 0, in: key) == F.bytes("a"))
        await #expect(throws: RedisArrayKeyError.spanTooLarge(1_000_001)) { try await arrays.range(of: key, from: 0, to: 1_000_000) }
        await #expect(throws: RedisArrayKeyError.indexTooLarge) { try await arrays.range(of: key, from: .max, to: .max) }
        await #expect(throws: RedisArrayKeyError.tooMany(0)) { try await arrays.populatedSlots(of: key, limit: 0) }
        #expect(session.sentLines.count == 4)
    }

    @Test("Searches write predicates, AND or OR, NOCASE, WITHVALUES and LIMIT, and read indexes with or without values")
    func searching() async throws {
        let session = F.session(replies: [
            "ARGREP ar - + EXACT b MATCH c OR WITHVALUES": .array([.array([.integer(1), .bulk("b")]), .array([.integer(2), .bulk("c")])]),
            "ARGREP ar 0 3 RE ^[ab]$ GLOB * AND NOCASE LIMIT 2": .array([.integer(0), .bulk("18446744073709551614")]),
        ])
        let arrays = RedisArrayKeys(session: session, database: 0)
        let found = try await arrays.search(key, RedisArrayKeySearch([.exact(F.bytes("b")), .contains(F.bytes("c"))]))
        #expect(found == [RedisArrayKeySlot(index: 1, value: F.bytes("b")), RedisArrayKeySlot(index: 2, value: F.bytes("c"))])
        let indexes = try await arrays.search(key, RedisArrayKeySearch([.regex(F.bytes("^[ab]$")), .glob(F.bytes("*"))], matchesAll: true, range: 0...3,
                                                                        ignoresCase: true, withValues: false, limit: 2))
        #expect(indexes.map(\.index) == [0, RedisArrayKeys.maximumIndex] && indexes.allSatisfy { $0.value == nil })
        await #expect(throws: RedisArrayKeyError.self) { try await arrays.search(key, RedisArrayKeySearch([])) }
        await #expect(throws: RedisArrayKeyError.self) { try await arrays.search(key, RedisArrayKeySearch([.exact(F.bytes("a"))], limit: 0)) }
    }

    @Test("Aggregates return the server's text, integers as digits, and nil when nothing in the range counts")
    func aggregates() async throws {
        let session = F.session(replies: ["AROP ar 0 5 SUM": .bulk("6.5"), "AROP ar 0 5 XOR": .integer(0), "AROP ar 0 5 MATCH b": .integer(1),
                                          "AROP ar 0 20 MAX": .null, "AROP ar 0 5 USED": .integer(4)])
        let arrays = RedisArrayKeys(session: session, database: 0)
        #expect(try await arrays.aggregate(key, from: 0, to: 5, .sum) == "6.5")
        #expect(try await arrays.aggregate(key, from: 0, to: 5, .xor) == "0")
        #expect(try await arrays.aggregate(key, from: 0, to: 5, .matching(F.bytes("b"))) == "1")
        #expect(try await arrays.aggregate(key, from: 0, to: 20, .maximum) == nil)
        #expect(try await arrays.aggregate(key, from: 0, to: 5, .used) == "4")
    }

    // MARK: Editing

    @Test("Values are set in a run or scattered, appended after the last, and refused past the last index")
    func setting() async throws {
        let session = F.session(replies: [
            "ARSET ar 0 a b c": .integer(3),
            "ARMSET ar 10 x 18446744073709551614 top": .integer(2),
            "ARLEN ar": .integer(11),
            "ARSET ar 11 next": .integer(1),
            "ARLEN full": .bulk("18446744073709551615"),
        ])
        let arrays = RedisArrayKeys(session: session, database: 0)
        #expect(try await arrays.set([F.bytes("a"), F.bytes("b"), F.bytes("c")], from: 0, in: key) == 3)
        #expect(try await arrays.set([RedisArrayKeySlot(index: 10, value: F.bytes("x")), RedisArrayKeySlot(index: RedisArrayKeys.maximumIndex, value: F.bytes("top")),
                                      RedisArrayKeySlot(index: 4, value: nil)], in: key) == 2)
        #expect(try await arrays.append(F.bytes("next"), to: key) == 11)
        await #expect(throws: RedisArrayKeyError.full) { try await arrays.append(F.bytes("x"), to: RedisKey("full")) }
        await #expect(throws: RedisArrayKeyError.indexTooLarge) { try await arrays.set([F.bytes("v"), F.bytes("w")], from: RedisArrayKeys.maximumIndex, in: key) }
        await #expect(throws: RedisArrayKeyError.noValues) { try await arrays.set([], from: 0, in: key) }
        await #expect(throws: RedisArrayKeyError.noValues) { try await arrays.set([RedisArrayKeySlot(index: 1, value: nil)], in: key) }
    }

    @Test("Deleting the last values reports the key gone: catches a deleted array left in the key list")
    func deleting() async throws {
        let session = F.session(replies: [
            "ARDEL ar 1 2": .integer(2), "EXISTS ar": .integer(0),
            "ARDELRANGE other 0 0 10 18446744073709551614": .integer(2), "EXISTS other": .integer(1),
        ])
        let arrays = RedisArrayKeys(session: session, database: 0)
        #expect(try await arrays.delete(at: [1, 2], from: key) == RedisArrayKeyRemoval(removed: 2, keyDeleted: true))
        #expect(try await arrays.delete(ranges: [0...0, 10...RedisArrayKeys.maximumIndex], from: RedisKey("other")) == RedisArrayKeyRemoval(removed: 2, keyDeleted: false))
        #expect(try await arrays.delete(at: [], from: key) == RedisArrayKeyRemoval(removed: 0, keyDeleted: false))
    }

    @Test("Making an array checks the name, writes contiguously or sparsely, then sets the TTL")
    func creating() async throws {
        let session = F.session(replies: ["EXISTS ar": .integer(0), "ARSET ar 5 a b": .integer(2), "EXPIRE ar 9": .integer(1),
                                          "EXISTS sparse": .integer(0), "ARMSET sparse 1 a 100 b": .integer(2), "EXISTS taken": .integer(1)])
        let arrays = RedisArrayKeys(session: session, database: 0)
        #expect(try await arrays.create(key, values: [F.bytes("a"), F.bytes("b")], from: 5, ttl: 9) == RedisArrayKeyCreation(written: 2))
        #expect(try await arrays.create(RedisKey("sparse"), slots: [RedisArrayKeySlot(index: 1, value: F.bytes("a")), RedisArrayKeySlot(index: 100, value: F.bytes("b"))])
                == RedisArrayKeyCreation(written: 2))
        await #expect(throws: RedisArrayKeyError.keyExists(RedisKey("taken"))) { try await arrays.create(RedisKey("taken"), values: [F.bytes("a")]) }
    }

    @Test("A server without arrays reports them unavailable: catches 'unknown command' shown raw")
    func unavailable() async throws {
        let session = F.session(version: RedisVersion(8, 2)) { line in line.hasPrefix("EXISTS") ? .integer(0) : F.unknownCommand(String(line.prefix { $0 != " " })) }
        let arrays = RedisArrayKeys(session: session, database: 0)
        await #expect(throws: RedisArrayKeyError.unavailable) { try await arrays.length(of: key) }
        await #expect(throws: RedisArrayKeyError.unavailable) { try await arrays.delete(at: [1], from: key) }
        await #expect(throws: RedisArrayKeyError.unavailable) { try await arrays.create(key, values: [F.bytes("a")]) }
    }

    // MARK: Graphs

    @Test("A graph's node count comes from a read-only query, in the plain or compact reply: catches the write form failing on replicas")
    func graphNodeCount() async throws {
        let line = RedisCommand("GRAPH.RO_QUERY", "g", "MATCH (n) RETURN count(n)").description
        let session = F.session(replies: [
            line: .array([.strings("count(n)"), .array([.array([.integer(42)])]), .strings("Cached execution: 0")]),
            RedisCommand("GRAPH.RO_QUERY", "c", "MATCH (n) RETURN count(n)").description:
                .array([.array([.array([.integer(1), .bulk("count(n)")])]), .array([.array([.array([.integer(3), .integer(7)])])]), .array([])]),
        ])
        let graphs = RedisGraphKeys(session: session, database: 0)
        #expect(try await graphs.nodeCount(of: RedisKey("g")) == 42)
        #expect(try await graphs.nodeCount(of: RedisKey("c")) == 7)
        #expect(session.sentLines.allSatisfy { $0.hasPrefix("GRAPH.RO_QUERY") })
        let missing = F.session { _ in F.unknownCommand("GRAPH.RO_QUERY") }
        await #expect(throws: RedisGraphKeyError.unavailable) { try await RedisGraphKeys(session: missing, database: 0).nodeCount(of: RedisKey("g")) }
        #expect(throws: DatabaseError.self) { try RedisGraphKeys.count(from: .array([])) }
    }
}
