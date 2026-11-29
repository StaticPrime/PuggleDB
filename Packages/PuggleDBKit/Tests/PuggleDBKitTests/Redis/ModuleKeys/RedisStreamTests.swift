import Foundation
import Testing
@testable import PuggleDBKit

/// Streams: IDs, pages of entries, adding, deleting and trimming, stream information, consumer groups, consumers,
/// pending entries, claiming and acknowledging, in RESP2 and RESP3 and on servers from 6.0 to 8.
@Suite("Redis streams", .timeLimit(.minutes(1)))
struct RedisStreamTests {
    typealias F = RedisModuleKeyFixtures
    let key = RedisKey("s")

    // MARK: IDs

    @Test("IDs read, write, compare and step to their neighbours: catches paging that repeats or skips an entry")
    func ids() throws {
        #expect(RedisStreamID("1526919030474-55") == RedisStreamID(milliseconds: 1526919030474, sequence: 55))
        #expect(RedisStreamID("17") == RedisStreamID(milliseconds: 17))
        #expect(RedisStreamID(" 3-4 ")?.description == "3-4")
        for bad in ["", "-", "*", "$", "1-", "-1", "1-2-3", "a-1", "18446744073709551616-0", "+1"] {
            #expect(RedisStreamID(bad) == nil, "\(bad)")
        }
        #expect(RedisStreamID(milliseconds: 5, sequence: 1) < RedisStreamID(milliseconds: 5, sequence: 2))
        #expect(RedisStreamID(milliseconds: 4, sequence: .max) < RedisStreamID(milliseconds: 5, sequence: 0))
        #expect(RedisStreamID(milliseconds: 5, sequence: 0).previous == RedisStreamID(milliseconds: 4, sequence: .max))
        #expect(RedisStreamID(milliseconds: 5, sequence: .max).next == RedisStreamID(milliseconds: 6, sequence: 0))
        #expect(RedisStreamID(milliseconds: 0, sequence: 1).previous == nil)
        #expect(RedisStreamID.max.next == nil)
        #expect(RedisStreamID(milliseconds: 1_700_000_000_000).date == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(RedisStreamID(milliseconds: 99_999_999_999_999_999).date == nil)
    }

    @Test("New entry IDs read every form XADD takes and say why one can't be added: catches IDs refused only after the round trip")
    func newIDs() {
        #expect(RedisStreamNewID("*") == .automatic)
        #expect(RedisStreamNewID("12-3") == .explicit(RedisStreamID(milliseconds: 12, sequence: 3)))
        #expect(RedisStreamNewID("12") == .explicit(RedisStreamID(milliseconds: 12)))
        #expect(RedisStreamNewID("12-*") == .automaticSequence(milliseconds: 12))
        #expect(RedisStreamNewID("12-*")?.description == "12-*")
        #expect(RedisStreamNewID("-*") == nil)
        #expect(RedisStreamNewID("abc") == nil)
        let last = RedisStreamID(milliseconds: 10, sequence: 5)
        #expect(RedisStreamNewID.explicit(.zero).problem(after: nil) == .zeroID)
        #expect(RedisStreamNewID.explicit(last).problem(after: last) == .notAfterLast(id: "10-5", last: last))
        #expect(RedisStreamNewID.explicit(RedisStreamID(milliseconds: 10, sequence: 6)).problem(after: last) == nil)
        #expect(RedisStreamNewID.automaticSequence(milliseconds: 10).problem(after: last) == nil)
        #expect(RedisStreamNewID.automaticSequence(milliseconds: 9).problem(after: last) == .notAfterLast(id: "9-*", last: last))
        #expect(RedisStreamNewID.automaticSequence(milliseconds: 0).problem(after: nil) == nil)
        #expect(RedisStreamNewID.automaticSequence(milliseconds: 20).problem(after: nil, version: RedisVersion(6, 2))
                == .needsNewerServer(feature: "An ID with an automatic sequence number (ms-*)", version: RedisVersion(7), serverVersion: RedisVersion(6, 2)))
        #expect(RedisStreamNewID.automatic.problem(after: .max) == .exhausted)
        #expect(RedisStreamNewID.automatic.problem(after: last) == nil)
    }

    @Test("Group starts read $, 0 and IDs")
    func groupStarts() {
        #expect(RedisStreamGroupStart("$") == .newEntries)
        #expect(RedisStreamGroupStart("0") == .beginning)
        #expect(RedisStreamGroupStart.beginning.description == "0")
        #expect(RedisStreamGroupStart("5-1") == .after(RedisStreamID(milliseconds: 5, sequence: 1)))
        #expect(RedisStreamGroupStart("x") == nil)
    }

    // MARK: Entries

    @Test("Columns list each field name once, plus a column per repeat within an entry: catches repeated fields losing values")
    func columns() {
        let entries = [
            RedisStreamEntry(id: RedisStreamID(milliseconds: 1), fields: [RedisStreamField(name: "a", value: "1"), RedisStreamField(name: "b", value: "2")]),
            RedisStreamEntry(id: RedisStreamID(milliseconds: 2), fields: [RedisStreamField(name: "a", value: "3"), RedisStreamField(name: "c", value: "4"),
                                                                         RedisStreamField(name: "a", value: "5")]),
        ]
        let columns = RedisStreamColumn.columns(for: entries)
        #expect(columns == [RedisStreamColumn(name: F.bytes("a")), RedisStreamColumn(name: F.bytes("a"), occurrence: 1),
                            RedisStreamColumn(name: F.bytes("b")), RedisStreamColumn(name: F.bytes("c"))])
        #expect(entries[1].value(for: columns[1]) == F.bytes("5"))
        #expect(entries[0].value(for: columns[1]) == nil)
        #expect(entries[0].value(for: columns[2]) == F.bytes("2"))
    }

    @Test("A page newest first continues below its last entry: catches the next page starting at an entry already shown")
    func descendingPages() async throws {
        let session = F.session(replies: [
            "XREVRANGE s + - COUNT 2": .array([F.entry("5-1", "a", "1"), F.entry("5-0", "a", "2", "b", "3")]),
            "XREVRANGE s 4-18446744073709551615 - COUNT 2": .array([F.entry("3-0", "b", "4")]),
        ])
        let streams = RedisStreams(session: session, database: 0)
        let first = try await streams.entries(of: key, count: 2)
        #expect(first.entries.map(\.id.description) == ["5-1", "5-0"])
        #expect(first.columns.map { String(decoding: $0.name, as: UTF8.self) } == ["a", "b"])
        #expect(first.nextRange == RedisStreamRange(start: .minimum, end: .id(RedisStreamID(milliseconds: 4, sequence: .max)), order: .descending))
        let second = try await streams.entries(of: key, in: try #require(first.nextRange), count: 2)
        #expect(second.entries.map(\.id.description) == ["3-0"])
        #expect(second.nextRange == nil)
    }

    @Test("A page oldest first in a time range sends milliseconds and continues after its last entry")
    func ascendingTimePages() async throws {
        let session = F.session(replies: [
            "XRANGE s 1000 2000 COUNT 1": .array([F.entry("1000-7", "a", "1")]),
            "XRANGE s 1000-8 2000 COUNT 1": .array([]),
        ])
        let streams = RedisStreams(session: session, database: 0)
        let range = RedisStreamRange(start: .time(milliseconds: 1000), end: .time(milliseconds: 2000), order: .ascending)
        let first = try await streams.entries(of: key, in: range, count: 1)
        #expect(first.nextRange?.start == .id(RedisStreamID(milliseconds: 1000, sequence: 8)))
        let second = try await streams.entries(of: key, in: try #require(first.nextRange), count: 1)
        #expect(second.entries.isEmpty && second.nextRange == nil)
        #expect(RedisStreamBound.time(Date(timeIntervalSince1970: 1.5)) == .time(milliseconds: 1500))
    }

    @Test("Field names and values stay bytes: catches binary fields garbled on the way in")
    func binaryFields() async throws {
        let raw = Data([0xFF, 0x00, 0x41])
        let session = F.session(replies: ["XRANGE s - + COUNT 500": .array([.array([.bulk("1-1"), .array([.bulk(raw), .bulk(raw)])])])])
        let page = try await RedisStreams(session: session, database: 0).entries(of: key, in: RedisStreamRange(order: .ascending))
        #expect(page.entries.first?.fields == [RedisStreamField(name: raw, value: raw)])
    }

    @Test("XADD writes the ID, fields and options, and refuses what the server would: catches NOMKSTREAM or MINID sent to old servers")
    func adding() async throws {
        let session = F.session(replies: [
            "XADD s * f v": .bulk("9-0"),
            "XADD s NOMKSTREAM MAXLEN ~ 100 LIMIT 10 12-* f v": .null,
            "XADD s MINID 5-0 7-1 a 1 b 2": .bulk("7-1"),
        ])
        let streams = RedisStreams(session: session, database: 0)
        #expect(try await streams.add(to: key, fields: [RedisStreamField(name: "f", value: "v")]) == RedisStreamID(milliseconds: 9))
        #expect(try await streams.add(to: key, id: .automaticSequence(milliseconds: 12), fields: [RedisStreamField(name: "f", value: "v")],
                                      trim: RedisStreamTrim(.maximumLength(100), approximate: true, limit: 10), createStream: false) == nil)
        #expect(try await streams.add(to: key, id: .explicit(RedisStreamID(milliseconds: 7, sequence: 1)),
                                      fields: [RedisStreamField(name: "a", value: "1"), RedisStreamField(name: "b", value: "2")],
                                      trim: RedisStreamTrim(.minimumID(RedisStreamID(milliseconds: 5)))) == RedisStreamID(milliseconds: 7, sequence: 1))
        await #expect(throws: RedisStreamError.noFields) { try await streams.add(to: key, fields: []) }
        await #expect(throws: RedisStreamError.zeroID) { try await streams.add(to: key, id: .explicit(.zero), fields: [RedisStreamField(name: "f", value: "v")]) }
        await #expect(throws: RedisStreamError.notAfterLast(id: "3-0", last: RedisStreamID(milliseconds: 4))) {
            try await streams.add(to: key, id: .explicit(RedisStreamID(milliseconds: 3)), fields: [RedisStreamField(name: "f", value: "v")],
                                  lastID: RedisStreamID(milliseconds: 4))
        }
        let old = RedisStreams(session: F.session(version: RedisVersion(6, 0, 9), replies: [:]), database: 0)
        await #expect(throws: RedisStreamError.needsNewerServer(feature: "Adding only to an existing stream", version: RedisVersion(6, 2),
                                                                serverVersion: RedisVersion(6, 0, 9))) {
            try await old.add(to: key, fields: [RedisStreamField(name: "f", value: "v")], createStream: false)
        }
        #expect(session.sentLines.count == 3)
    }

    @Test("XDEL and XTRIM report what they removed; an exact trim sends no '=' for servers before 6.2")
    func deletingAndTrimming() async throws {
        let session = F.session(version: RedisVersion(5, 0, 14), replies: [
            "XDEL s 1-0 2-0": .integer(1),
            "XTRIM s MAXLEN 10": .integer(4),
            "XTRIM s MAXLEN ~ 10": .integer(0),
        ])
        let streams = RedisStreams(session: session, database: 0)
        #expect(try await streams.delete([RedisStreamID(milliseconds: 1), RedisStreamID(milliseconds: 2)], from: key) == 1)
        #expect(try await streams.delete([], from: key) == 0)
        #expect(try await streams.trim(key, RedisStreamTrim(.maximumLength(10))) == 4)
        #expect(try await streams.trim(key, RedisStreamTrim(.maximumLength(10), approximate: true)) == 0)
        await #expect(throws: RedisStreamError.self) { try await streams.trim(key, RedisStreamTrim(.minimumID(RedisStreamID(milliseconds: 3)))) }
        #expect(session.sentLines == ["XDEL s 1-0 2-0", "XTRIM s MAXLEN 10", "XTRIM s MAXLEN ~ 10"])
    }

    @Test("Making a stream key adds its entries and sets its TTL in one round trip, and refuses a name that's taken")
    func creating() async throws {
        let session = F.session(replies: [
            "EXISTS s": .integer(0),
            "XADD s 1-1 a 1": .bulk("1-1"),
            "XADD s * b 2": .bulk("1700000000000-0"),
            "EXPIRE s 60": .integer(1),
            "EXISTS taken": .integer(1),
            "EXISTS t2": .integer(0),
            "XADD t2 * a 1": .bulk("5-0"),
            "EXPIRE t2 60": .error(RedisError(message: "NOPERM this user has no permissions to run the 'expire' command")),
        ])
        let streams = RedisStreams(session: session, database: 0)
        let created = try await streams.create(key, entries: [RedisStreamNewEntry(id: .explicit(RedisStreamID(milliseconds: 1, sequence: 1)),
                                                                                  fields: [RedisStreamField(name: "a", value: "1")]),
                                                              RedisStreamNewEntry(fields: [RedisStreamField(name: "b", value: "2")])], ttl: 60)
        #expect(created == RedisStreamCreation(entryIDs: [RedisStreamID(milliseconds: 1, sequence: 1), RedisStreamID(milliseconds: 1_700_000_000_000)]))
        await #expect(throws: RedisStreamError.keyExists(RedisKey("taken"))) {
            try await streams.create(RedisKey("taken"), entries: [RedisStreamNewEntry(fields: [RedisStreamField(name: "a", value: "1")])])
        }
        let partly = try await streams.create(RedisKey("t2"), entries: [RedisStreamNewEntry(fields: [RedisStreamField(name: "a", value: "1")])], ttl: 60)
        #expect(partly.expiryError?.code == "NOPERM")
        await #expect(throws: RedisStreamError.self) {
            try await streams.create(RedisKey("t3"), entries: [RedisStreamNewEntry(fields: [RedisStreamField(name: "a", value: "1")])], ttl: 0)
        }
        await #expect(throws: RedisStreamError.notAfterLast(id: "1-0", last: RedisStreamID(milliseconds: 2))) {
            try await streams.create(RedisKey("t4"), entries: [RedisStreamNewEntry(id: .explicit(RedisStreamID(milliseconds: 2)), fields: [RedisStreamField(name: "a", value: "1")]),
                                                               RedisStreamNewEntry(id: .explicit(RedisStreamID(milliseconds: 1)), fields: [RedisStreamField(name: "a", value: "1")])])
        }
    }

    // MARK: Stream information

    @Test("XINFO STREAM reads RESP2 lists and RESP3 maps from 6.2, 7.2 and 8: catches 7.0 fields read as zero on older servers")
    func streamInfo() async throws {
        let resp2 = F.flat(("length", .integer(2)), ("radix-tree-keys", .integer(1)), ("radix-tree-nodes", .integer(2)),
                           ("last-generated-id", .bulk("2-0")), ("max-deleted-entry-id", .bulk("0-0")), ("entries-added", .integer(2)),
                           ("recorded-first-entry-id", .bulk("1-1")), ("groups", .integer(1)),
                           ("first-entry", F.entry("1-1", "a", "1", "b", "2")), ("last-entry", F.entry("2-0", "a", "3")))
        let resp3 = F.map(("length", .integer(0)), ("radix-tree-keys", .integer(0)), ("radix-tree-nodes", .integer(1)),
                          ("last-generated-id", .bulk("17-0")), ("max-deleted-entry-id", .bulk("0-0")), ("entries-added", .integer(1)),
                          ("recorded-first-entry-id", .bulk("0-0")), ("idmp-duration", .integer(100)), ("groups", .integer(0)),
                          ("first-entry", .null), ("last-entry", .null))
        let old = F.map(("length", .integer(1)), ("radix-tree-keys", .integer(1)), ("radix-tree-nodes", .integer(2)),
                        ("last-generated-id", .bulk("1-1")), ("groups", .integer(1)), ("first-entry", F.entry("1-1", "a", "1")),
                        ("last-entry", F.entry("1-1", "a", "1")))
        let session = F.session(replies: ["XINFO STREAM a": resp2, "XINFO STREAM b": resp3, "XINFO STREAM c": old])
        let streams = RedisStreams(session: session, database: 0)
        let a = try await streams.info(of: RedisKey("a"))
        #expect(a.length == 2 && a.groupCount == 1 && a.entriesAdded == 2 && a.recordedFirstEntryID == RedisStreamID(milliseconds: 1, sequence: 1))
        #expect(a.firstEntry?.fields.count == 2 && a.lastEntry?.id == RedisStreamID(milliseconds: 2))
        let b = try await streams.info(of: RedisKey("b"))
        #expect(b.length == 0 && b.firstEntry == nil && b.lastEntry == nil && b.lastGeneratedID == RedisStreamID(milliseconds: 17))
        #expect(b.fields.contains { $0.key.string == "idmp-duration" })
        let c = try await streams.info(of: RedisKey("c"))
        #expect(c.entriesAdded == nil && c.maxDeletedEntryID == nil && c.recordedFirstEntryID == nil && c.radixTreeNodes == 2)
    }

    // MARK: Groups and consumers

    @Test("XINFO GROUPS reads 6.2's four fields and 7.0's entries-read and lag, a null lag included, sorted by name")
    func groups() async throws {
        let resp3 = RedisValue.array([
            F.map(("name", .bulk("zeta")), ("consumers", .integer(2)), ("pending", .integer(2)), ("last-delivered-id", .bulk("2-0")),
                  ("entries-read", .integer(2)), ("lag", .null)),
            F.map(("name", .bulk("alpha")), ("consumers", .integer(0)), ("pending", .integer(0)), ("last-delivered-id", .bulk("0-0")),
                  ("entries-read", .null), ("lag", .integer(3))),
        ])
        let resp2Old = RedisValue.array([F.flat(("name", .bulk("g1")), ("consumers", .integer(1)), ("pending", .integer(1)), ("last-delivered-id", .bulk("1-1")))])
        let session = F.session(replies: [
            "XINFO GROUPS a": resp3, "XINFO GROUPS b": resp2Old,
            "XPENDING b g1": .array([.integer(1), .bulk("1-1"), .bulk("1-1"), .array([.array([.bulk("alice"), .bulk("1")])])]),
        ])
        let streams = RedisStreams(session: session, database: 0)
        let a = try await streams.groups(of: RedisKey("a"))
        #expect(a.map { String(decoding: $0.name, as: UTF8.self) } == ["alpha", "zeta"])
        #expect(a[1].lag == nil && a[1].entriesRead == 2 && a[0].lag == 3 && a[0].entriesRead == nil)
        let b = try await streams.groups(of: RedisKey("b"), pendingSummaries: true)
        #expect(b[0].entriesRead == nil && b[0].lag == nil && b[0].lastDeliveredID == RedisStreamID(milliseconds: 1, sequence: 1))
        #expect(b[0].pending == RedisStreamPendingSummary(count: 1, smallestID: RedisStreamID(milliseconds: 1, sequence: 1),
                                                         greatestID: RedisStreamID(milliseconds: 1, sequence: 1),
                                                         consumers: [RedisStreamPendingConsumer(name: F.bytes("alice"), count: 1)]))
    }

    @Test("XGROUP commands are written with their options, and refused where the server is too old")
    func groupCommands() async throws {
        let session = F.session(version: RedisVersion(6, 2, 14), replies: [
            "XGROUP CREATE s g $": .ok,
            "XGROUP CREATE s g2 0 MKSTREAM": .ok,
            "XGROUP SETID s g 5-0": .ok,
            "XGROUP DESTROY s g": .integer(1),
            "XGROUP DESTROY s nope": .integer(0),
            "XGROUP CREATECONSUMER s g bob": .integer(1),
            "XGROUP DELCONSUMER s g bob": .integer(3),
        ])
        let streams = RedisStreams(session: session, database: 0)
        try await streams.createGroup(F.bytes("g"), on: key)
        try await streams.createGroup(F.bytes("g2"), on: key, startingAfter: .beginning, makeStream: true)
        try await streams.setLastDeliveredID(of: F.bytes("g"), on: key, to: .after(RedisStreamID(milliseconds: 5)))
        #expect(try await streams.deleteGroup(F.bytes("g"), on: key))
        #expect(try await !streams.deleteGroup(F.bytes("nope"), on: key))
        #expect(try await streams.createConsumer(F.bytes("bob"), in: F.bytes("g"), on: key))
        #expect(try await streams.deleteConsumer(F.bytes("bob"), in: F.bytes("g"), on: key) == 3)
        await #expect(throws: RedisStreamError.self) { try await streams.createGroup(F.bytes("g3"), on: key, entriesRead: 5) }
        let newer = RedisStreams(session: F.session(version: RedisVersion(7, 0), replies: ["XGROUP CREATE s g3 $ ENTRIESREAD 5": .ok,
                                                                                         "XGROUP SETID s g3 0 ENTRIESREAD 0": .ok]), database: 0)
        try await newer.createGroup(F.bytes("g3"), on: key, entriesRead: 5)
        try await newer.setLastDeliveredID(of: F.bytes("g3"), on: key, to: .beginning, entriesRead: 0)
        let older = RedisStreams(session: F.session(version: RedisVersion(6, 0), replies: [:]), database: 0)
        await #expect(throws: RedisStreamError.self) { try await older.createConsumer(F.bytes("bob"), in: F.bytes("g"), on: key) }
    }

    @Test("XINFO CONSUMERS reads inactive on 7.2 (-1 is never) and leaves it out before: catches 'never read' shown as a time")
    func consumers() async throws {
        let session = F.session(replies: [
            "XINFO CONSUMERS s g": .array([
                F.map(("name", .bulk("bob")), ("pending", .integer(0)), ("idle", .integer(9)), ("inactive", .integer(-1))),
                F.map(("name", .bulk("alice")), ("pending", .integer(2)), ("idle", .integer(5)), ("inactive", .integer(5))),
            ]),
            "XINFO CONSUMERS s old": .array([F.flat(("name", .bulk("carol")), ("pending", .integer(1)), ("idle", .integer(7)))]),
        ])
        let streams = RedisStreams(session: session, database: 0)
        let consumers = try await streams.consumers(of: F.bytes("g"), on: key)
        #expect(consumers.map(\.name) == [F.bytes("alice"), F.bytes("bob")])
        #expect(consumers[0].inactivity == .milliseconds(5) && consumers[1].inactivity == .neverRead && consumers[1].idleMilliseconds == 9)
        #expect(try await streams.consumers(of: F.bytes("old"), on: key).first?.inactivity == nil)
    }

    // MARK: Pending entries

    @Test("XPENDING in short reads nothing pending as nulls, and consumers as lists or maps")
    func pendingSummaries() async throws {
        let session = F.session(replies: [
            "XPENDING s g": .array([.integer(0), .null, .null, .null]),
            "XPENDING s h": .array([.integer(3), .bulk("1-0"), .bulk("4-0"),
                                    .map([RedisPair(key: .bulk("a"), value: .integer(2)), RedisPair(key: .bulk("b"), value: .integer(1))])]),
        ])
        let streams = RedisStreams(session: session, database: 0)
        #expect(try await streams.pendingSummary(of: F.bytes("g"), on: key) == RedisStreamPendingSummary(count: 0))
        let h = try await streams.pendingSummary(of: F.bytes("h"), on: key)
        #expect(h.consumers == [RedisStreamPendingConsumer(name: F.bytes("a"), count: 2), RedisStreamPendingConsumer(name: F.bytes("b"), count: 1)])
        #expect(h.greatestID == RedisStreamID(milliseconds: 4))
    }

    @Test("Pending entries page with the idle and consumer filters: catches IDLE sent to servers before 6.2")
    func pendingPages() async throws {
        let session = F.session(replies: [
            "XPENDING s g IDLE 1000 - + 2 alice": .array([.array([.bulk("1-0"), .bulk("alice"), .integer(1500), .integer(2)]),
                                                          .array([.bulk("2-0"), .bulk("alice"), .integer(1200), .integer(1)])]),
            "XPENDING s g IDLE 1000 2-1 + 2 alice": .array([]),
        ])
        let streams = RedisStreams(session: session, database: 0)
        let filter = RedisStreamPendingFilter(minimumIdleMilliseconds: 1000, consumer: F.bytes("alice"))
        let first = try await streams.pendingEntries(of: F.bytes("g"), on: key, filter: filter, count: 2)
        #expect(first.entries.map(\.deliveryCount) == [2, 1] && first.nextStart == RedisStreamID(milliseconds: 2, sequence: 1))
        let second = try await streams.pendingEntries(of: F.bytes("g"), on: key, from: first.nextStart, filter: filter, count: 2)
        #expect(second.entries.isEmpty && second.nextStart == nil)
        let now = Date(timeIntervalSince1970: 100)
        #expect(first.entries[0].lastDelivered(now: now) == Date(timeIntervalSince1970: 98.5))
        let old = RedisStreams(session: F.session(version: RedisVersion(6, 0), replies: [:]), database: 0)
        await #expect(throws: RedisStreamError.self) { try await old.pendingEntries(of: F.bytes("g"), on: key, filter: filter) }
    }

    @Test("XCLAIM writes its options and skips deleted entries; JUSTID returns IDs")
    func claiming() async throws {
        let session = F.session(replies: [
            "XCLAIM s g bob 100 1-0 2-0 IDLE 5 RETRYCOUNT 3 FORCE": .array([F.entry("1-0", "a", "1"), .array([.bulk("2-0"), .null])]),
            "XCLAIM s g bob 0 1-0 TIME 1700000000000 JUSTID": .array([.bulk("1-0")]),
            "XACK s g 1-0 2-0": .integer(2),
        ])
        let streams = RedisStreams(session: session, database: 0)
        let claimed = try await streams.claim([RedisStreamID(milliseconds: 1), RedisStreamID(milliseconds: 2)], in: F.bytes("g"), on: key, for: F.bytes("bob"),
                                              minimumIdleMilliseconds: 100, options: RedisStreamClaimOptions(delivery: .idle(milliseconds: 5), retryCount: 3, force: true))
        #expect(claimed.map(\.id) == [RedisStreamID(milliseconds: 1)])
        let ids = try await streams.claimIDs([RedisStreamID(milliseconds: 1)], in: F.bytes("g"), on: key, for: F.bytes("bob"),
                                             options: RedisStreamClaimOptions(delivery: .time(milliseconds: 1_700_000_000_000)))
        #expect(ids == [RedisStreamID(milliseconds: 1)])
        #expect(try await streams.acknowledge([RedisStreamID(milliseconds: 1), RedisStreamID(milliseconds: 2)], in: F.bytes("g"), on: key) == 2)
    }

    @Test("XAUTOCLAIM reads 7.0's deleted IDs and 6.2's two-part reply, and is refused before 6.2")
    func autoClaiming() async throws {
        let session = F.session(replies: [
            "XAUTOCLAIM s g bob 0 0-0 COUNT 100": .array([.bulk("0-0"), .array([F.entry("1-1", "a", "1")]), .array([.bulk("2-0")])]),
            "XAUTOCLAIM s g bob 0 0-0 COUNT 10 JUSTID": .array([.bulk("3-0"), .array([.bulk("1-1")])]),
        ])
        let streams = RedisStreams(session: session, database: 0)
        let full = try await streams.autoClaim(in: F.bytes("g"), on: key, for: F.bytes("bob"))
        #expect(full.isFinished && full.ids == [RedisStreamID(milliseconds: 1, sequence: 1)] && full.deletedIDs == [RedisStreamID(milliseconds: 2)])
        let ids = try await streams.autoClaim(in: F.bytes("g"), on: key, for: F.bytes("bob"), count: 10, justIDs: true)
        #expect(!ids.isFinished && ids.nextStart == RedisStreamID(milliseconds: 3) && ids.entries.isEmpty && ids.deletedIDs.isEmpty)
        let old = RedisStreams(session: F.session(version: RedisVersion(6, 0), replies: [:]), database: 0)
        await #expect(throws: RedisStreamError.self) { try await old.autoClaim(in: F.bytes("g"), on: key, for: F.bytes("bob")) }
    }

    @Test("Stream commands in a cluster go to the session to route by key, in the database asked for")
    func routing() async throws {
        let session = F.session(replies: ["XLEN s": .integer(7)])
        #expect(try await RedisStreams(session: session, database: 3).length(of: key) == 7)
        #expect(session.sent.first?.database == 3 && session.sent.first?.node == nil)
    }
}
