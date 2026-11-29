import Foundation
import Testing
@testable import PuggleDBKit

/// Streams, JSON documents, time series, the probabilistic types, vector sets and arrays against a real Redis 8, each
/// test in a scratch database of its own; and the same reads over RESP3 compared with RESP2.
@Suite("Live: Redis stream and module keys", .enabled(if: RedisLive.isAvailable), .timeLimit(.minutes(3)))
struct RedisModuleKeyLiveTests {
    typealias F = RedisModuleKeyFixtures
    typealias Live = RedisModuleKeyLive

    static func field(_ name: String, _ value: String) -> RedisStreamField { RedisStreamField(name: name, value: value) }
    static func id(_ text: String) -> RedisStreamID { RedisStreamID(text)! }

    // MARK: Streams

    @Test("A stream is made, paged both ways and by time, described, and trimmed down to empty without the key going")
    func streamEntries() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            let streams = RedisStreams(session: session, database: database)
            let key = RedisKey("orders")
            let created = try await streams.create(key, entries: [
                RedisStreamNewEntry(id: .explicit(Self.id("1000-1")), fields: [Self.field("a", "1")]),
                RedisStreamNewEntry(id: .explicit(Self.id("1000-2")), fields: [Self.field("a", "2"), Self.field("a", "3")]),
            ], ttl: 600)
            #expect(created == RedisStreamCreation(entryIDs: [Self.id("1000-1"), Self.id("1000-2")]))
            let ttl = try await Live.send(session, database, "TTL", "orders").int ?? 0
            #expect((1...600).contains(ttl))
            await #expect(throws: RedisStreamError.keyExists(key)) { try await streams.create(key, entries: [RedisStreamNewEntry(fields: [Self.field("a", "1")])]) }

            try await streams.add(to: key, id: .explicit(Self.id("2000-0")), fields: [Self.field("b", "x")])
            #expect(try await streams.add(to: key, id: .automaticSequence(milliseconds: 2000), fields: [Self.field("b", "y")]) == Self.id("2000-1"))
            let binary = Data([0xFF, 0x00, 0x41])
            try await streams.add(to: key, id: .explicit(Self.id("3000-0")), fields: [RedisStreamField(name: binary, value: binary)])
            await #expect(throws: RedisError.self) { try await streams.add(to: key, id: .explicit(Self.id("2500-0")), fields: [Self.field("c", "1")]) }
            #expect(try await streams.add(to: RedisKey("absent"), fields: [Self.field("a", "1")], createStream: false) == nil)
            #expect(try await streams.length(of: key) == 5)

            var ids: [String] = []
            var range: RedisStreamRange? = .all
            while let next = range {
                let page = try await streams.entries(of: key, in: next, count: 2)
                ids += page.entries.map(\.id.description)
                range = page.nextRange
            }
            #expect(ids == ["3000-0", "2000-1", "2000-0", "1000-2", "1000-1"])
            let byTime = try await streams.entries(of: key, in: RedisStreamRange(start: .time(milliseconds: 1000), end: .time(milliseconds: 2000), order: .ascending))
            #expect(byTime.entries.map(\.id.description) == ["1000-1", "1000-2", "2000-0", "2000-1"])
            #expect(byTime.columns.contains(RedisStreamColumn(name: F.bytes("a"), occurrence: 1)))
            let newest = try await streams.entries(of: key, count: 1)
            #expect(newest.entries.first?.fields == [RedisStreamField(name: binary, value: binary)])

            let info = try await streams.info(of: key)
            #expect(info.length == 5 && info.lastGeneratedID == Self.id("3000-0") && info.firstEntry?.id == Self.id("1000-1") && info.entriesAdded == 5)

            #expect(try await streams.delete([Self.id("3000-0"), Self.id("9-9")], from: key) == 1)
            #expect(try await streams.trim(key, RedisStreamTrim(.maximumLength(2))) == 2)
            #expect(try await streams.trim(key, RedisStreamTrim(.minimumID(Self.id("2000-1")))) == 1)
            #expect(try await streams.trim(key, RedisStreamTrim(.maximumLength(0), approximate: false)) == 1)
            #expect(try await Live.send(session, database, "EXISTS", "orders").int == 1)
            #expect(try await streams.info(of: key).lastGeneratedID == Self.id("3000-0"))
        }
    }

    @Test("Consumer groups, consumers and pending entries: made, read, claimed, acknowledged and removed")
    func streamGroups() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            let streams = RedisStreams(session: session, database: database)
            let key = RedisKey("jobs")
            for milliseconds in [1000, 2000, 3000] as [UInt64] {
                try await streams.add(to: key, id: .explicit(RedisStreamID(milliseconds: milliseconds)), fields: [Self.field("n", "\(milliseconds)")])
            }
            let group = F.bytes("workers")
            try await streams.createGroup(group, on: key, startingAfter: .beginning)
            try await streams.createGroup(F.bytes("late"), on: RedisKey("fresh"), makeStream: true)
            await #expect(throws: RedisError.self) { try await streams.createGroup(group, on: key) }
            try await Live.send(session, database, "XREADGROUP", "GROUP", "workers", "alice", "COUNT", "3", "STREAMS", "jobs", ">")

            let summary = try await streams.pendingSummary(of: group, on: key)
            #expect(summary == RedisStreamPendingSummary(count: 3, smallestID: Self.id("1000-0"), greatestID: Self.id("3000-0"),
                                                         consumers: [RedisStreamPendingConsumer(name: F.bytes("alice"), count: 3)]))
            let first = try await streams.pendingEntries(of: group, on: key, count: 2)
            #expect(first.entries.map(\.id) == [Self.id("1000-0"), Self.id("2000-0")] && first.entries[0].deliveryCount == 1)
            let second = try await streams.pendingEntries(of: group, on: key, from: first.nextStart, count: 2)
            #expect(second.entries.map(\.id) == [Self.id("3000-0")] && second.nextStart == nil)
            let filtered = try await streams.pendingEntries(of: group, on: key, filter: RedisStreamPendingFilter(minimumIdleMilliseconds: 0, consumer: F.bytes("alice")))
            #expect(filtered.entries.count == 3)

            #expect(try await streams.createConsumer(F.bytes("bob"), in: group, on: key))
            #expect(try await !streams.createConsumer(F.bytes("bob"), in: group, on: key))
            let consumers = try await streams.consumers(of: group, on: key)
            #expect(consumers.map(\.name) == [F.bytes("alice"), F.bytes("bob")])
            #expect(consumers[0].pendingCount == 3 && consumers[1].inactivity == .neverRead)

            #expect(try await streams.claim([Self.id("1000-0")], in: group, on: key, for: F.bytes("bob")).map(\.id) == [Self.id("1000-0")])
            #expect(try await streams.claimIDs([Self.id("2000-0")], in: group, on: key, for: F.bytes("bob"), options: RedisStreamClaimOptions(retryCount: 5))
                    == [Self.id("2000-0")])
            let auto = try await streams.autoClaim(in: group, on: key, for: F.bytes("bob"), count: 10)
            #expect(auto.isFinished && auto.ids.contains(Self.id("3000-0")))
            #expect(try await streams.acknowledge([Self.id("1000-0"), Self.id("1000-0")], in: group, on: key) == 1)

            let groups = try await streams.groups(of: key, pendingSummaries: true)
            #expect(groups.map(\.name) == [group] && groups[0].pendingCount == 2 && groups[0].consumerCount == 2)
            #expect(groups[0].pending?.consumers == [RedisStreamPendingConsumer(name: F.bytes("bob"), count: 2)] && groups[0].lag == 0)
            try await streams.setLastDeliveredID(of: group, on: key, to: .beginning, entriesRead: 0)
            #expect(try await streams.groups(of: key).first?.lastDeliveredID == .zero)
            #expect(try await streams.deleteConsumer(F.bytes("bob"), in: group, on: key) == 2)
            #expect(try await streams.deleteGroup(group, on: key))
            #expect(try await !streams.deleteGroup(group, on: key))
            #expect(try await streams.groups(of: RedisKey("fresh")).map(\.name) == [F.bytes("late")])
        }
    }

    // MARK: JSON documents

    @Test("A JSON document keeps big integers and odd member names exactly, and edits at any path")
    func jsonDocuments() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            let documents = RedisJSONDocuments(session: session, database: database)
            let key = RedisKey("doc")
            let created = try await documents.create(key, json: #"{"id":9007199254740993,"big":18446744073709551615,"a.b":{"x":1},"say \"hi\"":"yes","café":[1,2,3],"n":null}"#,
                                                     ttl: 300)
            #expect(created.expiryError == nil)
            await #expect(throws: RedisJSONDocumentError.keyExists(key)) { try await documents.create(key, json: "{}") }
            guard case .whole(let value) = try await documents.content(of: key) else { Issue.record("a small document loaded a level at a time"); return }
            #expect(value[.member("id")] == .number("9007199254740993"))
            #expect(value[.member("big")] == .number("18446744073709551615"))
            let x = RedisJSONPath([.member("a.b"), .member("x")])
            let cafe = RedisJSONPath([.member("café")])
            #expect(try await documents.value(of: key, at: x) == .number("1"))
            #expect(try await documents.value(of: key, at: RedisJSONPath([.member("say \"hi\"")])) == .string("yes"))
            #expect(try await documents.value(of: key, at: RedisJSONPath([.member("nope")])) == nil)
            #expect(try await documents.type(of: key, at: cafe) == .array)
            #expect(try await documents.length(of: key, at: cafe) == 3)
            #expect(try await documents.set(.string("new"), at: RedisJSONPath([.member("with space")]), in: key, condition: .ifMissing))
            #expect(try await !documents.set(.string("again"), at: RedisJSONPath([.member("with space")]), in: key, condition: .ifMissing))
            #expect(try await documents.append([.number("4")], toArrayAt: cafe, in: key) == 4)
            #expect(try await documents.insert([.number("0")], intoArrayAt: cafe, before: 0, in: key) == 5)
            #expect(try await documents.incrementNumber(at: x, in: key, by: "2") == .number("3"))
            #expect(try await documents.delete(at: RedisJSONPath([.member("n")]), in: key) == RedisJSONDocumentRemoval(removed: 1, keyDeleted: false))
            let text = try #require(try await documents.documentText(of: key))
            #expect(try RedisJSONDocumentValue(parsing: text)[.member("café")] == .array(["0", "1", "2", "3", "4"].map { .number($0) }))
            await #expect(throws: RedisJSONDocumentError.self) { try await documents.set(json: "{oops", in: key) }
            #expect(try await documents.delete(at: .root, in: key) == RedisJSONDocumentRemoval(removed: 1, keyDeleted: true))
        }
    }

    @Test("A big JSON document opens one level at a time, and a child container loads its own level")
    func jsonLazyLoading() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            let documents = RedisJSONDocuments(session: session, database: database)
            let key = RedisKey("big")
            let items = (0..<300).map(String.init).joined(separator: ",")
            _ = try await documents.create(key, json: #"{"list":[\#(items)],"name":"pug","nested":{"deep":{"x":1}},"flag":true}"#)
            guard case .level(let level) = try await documents.content(of: key) else { Issue.record("a big document loaded whole"); return }
            #expect(level.type == .object && level.childCount == 4)
            #expect(level.children.map(\.name) == ["list", "name", "nested", "flag"])
            #expect(level.children[0].type == .array && level.children[0].length == 300 && level.children[0].value == nil)
            #expect(level.children[1].value == .string("pug") && level.children[1].length == 3)
            #expect(level.children[2].type == .object && level.children[2].length == 1)
            #expect(level.children[3].value == .bool(true))
            let list = try await documents.level(of: key, at: RedisJSONPath([.member("list")]), range: 295..<400)
            #expect(list.childCount == 300 && list.children.map(\.value) == (295..<300).map { .number(String($0)) })
            let nested = try await documents.content(of: key, at: RedisJSONPath([.member("nested")]))
            #expect(nested == .whole(try RedisJSONDocumentValue(parsing: #"{"deep":{"x":1}}"#)))
            guard case .whole = try await documents.content(of: key, loadWhole: true) else { Issue.record("loadWhole loaded a level"); return }
        }
    }

    // MARK: Time series

    /// Runs `TS.MRANGE - + [before] FILTER run=<run> [after]` until `isComplete` accepts what it lists, labelling the keys
    /// again before each try: the server’s label index is shared by every logical database, and a `FLUSHDB` in any of
    /// them (another test’s scratch database) empties it.
    static func multiRange(_ session: any RedisSession, _ database: Int, labelled: [(key: RedisKey, labels: [RedisTimeSeriesLabel])], run: String,
                           before: [String] = ["WITHLABELS"], after: [String] = [],
                           isComplete: ([RedisTimeSeriesSeries]) -> Bool) async throws -> (command: RedisCommand, reply: RedisValue) {
        let command = RedisCommand("TS.MRANGE", arguments: (["-", "+"] + before + ["FILTER", "run=\(run)"] + after).map { RedisArgument($0) })
        let series = RedisTimeSeries(session: session, database: database)
        var reply = RedisValue.null
        for _ in 0..<8 {
            for (key, labels) in labelled { try await series.alter(key, RedisTimeSeriesSettings(labels: labels)) }
            reply = try await session.send(command, database: database)
            if let listed = try? RedisTimeSeries.series(fromMultiRangeReply: reply), isComplete(listed) { break }
        }
        return (command, reply)
    }

    @Test("A time series is made with labels and a rule, filled, read in aggregated ranges and charted from TS.MRANGE")
    func timeSeries() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            let series = RedisTimeSeries(session: session, database: database)
            let temp = RedisKey("temp"), average = RedisKey("temp:avg")
            let run = RedisTimeSeriesLabel(name: "run", value: UUID().uuidString)
            let tempLabels = [RedisTimeSeriesLabel(name: "sensor", value: "1"), RedisTimeSeriesLabel(name: "room", value: "kitchen"), run]
            let averageLabels = [RedisTimeSeriesLabel(name: "sensor", value: "1"), RedisTimeSeriesLabel(name: "kind", value: "avg"), run]
            _ = try await series.create(temp, settings: RedisTimeSeriesSettings(retentionMilliseconds: 0, duplicatePolicy: .last, labels: tempLabels), ttl: 600)
            _ = try await series.create(average, settings: RedisTimeSeriesSettings(labels: averageLabels))
            await #expect(throws: RedisTimeSeriesError.keyExists(temp)) { try await series.create(temp) }
            for (timestamp, value) in [(1000, 1.5), (1500, 2.5), (2000, 3), (3000, 4)] as [(Int64, Double)] {
                #expect(try await series.add(to: temp, at: .milliseconds(timestamp), value: value) == timestamp)
            }
            // Redis 8.12 drops a series’ compaction rules when a sample replaces another outside database 0, so this comes
            // before the rule.
            #expect(try await series.add(to: temp, at: .milliseconds(3000), value: 5, onDuplicate: .last) == 3000)
            try await series.createRule(from: temp, to: average, .average, bucketMilliseconds: 1000)
            let all = try await series.samples(of: temp)
            #expect(all.map(\.timestamp) == [1000, 1500, 2000, 3000] && all.last?.value == 5)
            let maxima = try await series.samples(of: temp, RedisTimeSeriesQuery(bucketing: RedisTimeSeriesBucketing(.maximum, bucketMilliseconds: 1000)))
            #expect(maxima.map(\.value) == [2.5, 3, 5])
            let middle = try await series.samples(of: temp, RedisTimeSeriesQuery(bucketing: RedisTimeSeriesBucketing(.count, bucketMilliseconds: 1000, bucketTimestamp: .middle,
                                                                                                                   includesEmptyBuckets: true)))
            #expect(middle.first?.timestamp == 1500)
            #expect(try await series.samples(of: temp, RedisTimeSeriesQuery(newestFirst: true, count: 2)).map(\.timestamp) == [3000, 2000])
            #expect(try await series.samples(of: temp, RedisTimeSeriesQuery(values: 2...3.5)).map(\.timestamp) == [1500, 2000])
            #expect(try await series.latestSample(of: temp)?.value == 5)

            let info = try await series.info(of: temp)
            #expect(info.totalSamples == 4 && info.duplicatePolicy == .last && info.firstTimestamp == 1000 && info.lastTimestamp == 3000)
            #expect(info.labels == tempLabels)
            #expect(info.rules.map(\.destination) == [average] && info.rules.first?.aggregation == .average && info.rules.first?.bucketMilliseconds == 1000)
            #expect(try await series.info(of: average).sourceKey == temp)

            let labelled = [(key: temp, labels: tempLabels), (key: average, labels: averageLabels)]
            let ranged = try await Self.multiRange(session, database, labelled: labelled, run: run.value ?? "") { $0.count == 2 }
            let chart = try #require(RedisTimeSeries.chartSeries(for: ranged.command, reply: ranged.reply))
            #expect(Set(chart.map(\.displayName)) == ["temp", "temp:avg"])
            #expect(chart.first { $0.displayName == "temp" }?.samples.count == 4)
            #expect(chart.first { $0.displayName == "temp" }?.labels == tempLabels)
            let groupedReply = try await Self.multiRange(session, database, labelled: labelled, run: run.value ?? "",
                                                         after: ["GROUPBY", "sensor", "REDUCE", "max"]) { $0.count == 1 && $0[0].sources.count == 2 }
            let grouped = try RedisTimeSeries.series(fromMultiRangeReply: groupedReply.reply)
            #expect(grouped.map(\.displayName) == ["sensor=1"])
            #expect(grouped.first?.reducers == ["max"] && Set(grouped.first?.sources ?? []) == [F.bytes("temp"), F.bytes("temp:avg")])

            try await series.deleteRule(from: temp, to: average)
            #expect(try await series.info(of: temp).rules.isEmpty)
            try await series.alter(temp, RedisTimeSeriesSettings(retentionMilliseconds: 86_400_000, labels: []))
            let altered = try await series.info(of: temp)
            #expect(altered.labels.isEmpty && altered.retentionMilliseconds == 86_400_000)
            #expect(try await series.delete(from: temp, between: 0, and: 1500) == 2)
            #expect(try await series.delete(from: temp, between: 0, and: 10_000) == 2)
            #expect(try await Live.send(session, database, "EXISTS", "temp").int == 1)
        }
    }

    // MARK: Probabilistic types

    @Test("Each probabilistic type is made, filled, queried and described")
    func probabilistic() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            let bloom = RedisBloomFilters(session: session, database: database)
            _ = try await bloom.create(RedisKey("bf"), errorRate: 0.01, capacity: 1000, expansion: 4, ttl: 600)
            #expect(try await bloom.add(F.bytes("a"), to: RedisKey("bf")))
            #expect(try await bloom.add([F.bytes("a"), F.bytes("b")], to: RedisKey("bf")) == [false, true])
            #expect(try await bloom.contains([F.bytes("a"), F.bytes("zz")], in: RedisKey("bf")) == [true, false])
            let bloomInfo = try await bloom.info(of: RedisKey("bf"))
            #expect(bloomInfo.capacity == 1000 && bloomInfo.itemCount == 2 && bloomInfo.expansionRate == 4)
            _ = try await bloom.create(RedisKey("bf2"), errorRate: 0.01, capacity: 100, nonScaling: true)
            #expect(try await bloom.info(of: RedisKey("bf2")).expansionRate == nil)
            await #expect(throws: RedisProbabilisticError.keyExists(RedisKey("bf"))) { try await bloom.create(RedisKey("bf"), errorRate: 0.01, capacity: 10) }

            let cuckoo = RedisCuckooFilters(session: session, database: database)
            _ = try await cuckoo.create(RedisKey("cf"), capacity: 1000, bucketSize: 4)
            #expect(try await cuckoo.add(F.bytes("a"), to: RedisKey("cf")))
            #expect(try await !cuckoo.addIfMissing(F.bytes("a"), to: RedisKey("cf")))
            #expect(try await cuckoo.count(of: F.bytes("a"), in: RedisKey("cf")) == 1)
            #expect(try await cuckoo.delete(F.bytes("a"), from: RedisKey("cf")))
            #expect(try await !cuckoo.contains(F.bytes("a"), in: RedisKey("cf")))
            #expect(try await cuckoo.info(of: RedisKey("cf")).bucketSize == 4)

            let sketches = RedisCountMinSketches(session: session, database: database)
            _ = try await sketches.create(RedisKey("cms"), width: 2000, depth: 5)
            _ = try await sketches.create(RedisKey("cms2"), errorRate: 0.001, probability: 0.01)
            #expect(try await sketches.increment([RedisCountMinIncrement(item: F.bytes("a"), amount: 3)], in: RedisKey("cms")) == [3])
            #expect(try await sketches.counts(of: [F.bytes("a"), F.bytes("z")], in: RedisKey("cms")) == [3, 0])
            #expect(try await sketches.info(of: RedisKey("cms")).count == 3)

            let topK = RedisTopK(session: session, database: database)
            _ = try await topK.create(RedisKey("tk"), k: 2, width: 50, depth: 4, decay: 0.9)
            _ = try await topK.add([F.bytes("a"), F.bytes("a"), F.bytes("b")], to: RedisKey("tk"))
            _ = try await topK.increment([RedisTopKIncrement(item: F.bytes("b"), amount: 5)], in: RedisKey("tk"))
            #expect(try await topK.items(of: RedisKey("tk")).first == RedisTopKItem(item: F.bytes("b"), count: 6))
            #expect(try await topK.contains([F.bytes("a"), F.bytes("q")], in: RedisKey("tk")) == [true, false])
            #expect(try await topK.info(of: RedisKey("tk")).k == 2)

            let digests = RedisTDigests(session: session, database: database)
            _ = try await digests.create(RedisKey("td"), compression: 100)
            #expect(try await digests.minimum(of: RedisKey("td")) == nil)
            try await digests.add([1, 2, 3, 4, 5], to: RedisKey("td"))
            #expect(try await digests.minimum(of: RedisKey("td")) == 1)
            #expect(try await digests.maximum(of: RedisKey("td")) == 5)
            #expect(try await digests.quantiles([0.5], in: RedisKey("td")) == [3])
            #expect(try await digests.ranks(of: [3], in: RedisKey("td")).count == 1)
            #expect(try await digests.info(of: RedisKey("td")).observations == 5)
        }
    }

    // MARK: Vector sets

    @Test("A vector set is made, paged in order, searched by element, vector and filter, and goes with its last element")
    func vectorSets() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            let sets = RedisVectorSets(session: session, database: database)
            let key = RedisKey("words")
            var elements = (0..<15).map { index in
                RedisVectorSetNewElement(name: F.bytes(String(format: "e%02d", index)), vector: .values([Double(index), 1, 0]),
                                         attributes: index.isMultiple(of: 2) ? #"{"even":true,"i":\#(index)}"# : nil)
            }
            elements.append(RedisVectorSetNewElement(name: Data([0xFF, 0x01]), vector: .values([0, 0, 1])))
            let created = try await sets.create(key, elements: elements, options: RedisVectorSetAddOptions(quantization: RedisVectorSetQuantization.none), ttl: 600)
            #expect(created == RedisVectorSetCreation(added: 16))
            let info = try #require(try await sets.info(of: key))
            #expect(info.dimension == 3 && info.size == 16 && info.quantization == RedisVectorSetQuantization.none)
            #expect(try await sets.count(of: key) == 16)
            #expect(await sets.hasRange())

            let first = try await sets.elements(of: key)
            #expect(first.elements.count == 10 && !first.isSample && first.elements[0].name == F.bytes("e00"))
            #expect(first.elements[0].attributesJSON?[.member("even")] == .bool(true) && first.elements[1].attributes == nil)
            let second = try await sets.elements(of: key, after: first.nextCursor)
            #expect(second.elements.count == 6 && second.nextCursor == nil && second.elements.last?.name == Data([0xFF, 0x01]))

            let vector = try #require(try await sets.vector(of: F.bytes("e03"), in: key))
            #expect(abs(vector[0] - 3) < 0.001 && abs(vector[1] - 1) < 0.001)
            #expect(try await sets.rawVector(of: F.bytes("e03"), in: key)?.quantization == "f32")
            #expect(try await sets.vector(of: F.bytes("nope"), in: key) == nil)
            #expect(try await sets.setAttributes(#"{"odd":true}"#, of: F.bytes("e01"), in: key))
            #expect(try await sets.attributes(of: F.bytes("e01"), in: key) == F.bytes(#"{"odd":true}"#))
            #expect(try await sets.setAttributes(nil, of: F.bytes("e01"), in: key))
            #expect(try await sets.attributes(of: F.bytes("e01"), in: key) == nil)

            let similar = try await sets.similar(in: key, RedisVectorSetQuery(target: .element(F.bytes("e05")), count: 3, withAttributes: true))
            #expect(similar.count == 3 && similar[0].element == F.bytes("e05") && (similar[0].score ?? 0) > 0.99)
            let even = try await sets.similar(in: key, RedisVectorSetQuery(target: .vector(.values([1, 0, 0])), count: 5, withAttributes: true, filter: ".even"))
            #expect(even.count == 5 && even.allSatisfy { $0.attributes.flatMap { try? RedisJSONDocumentValue(parsing: $0) }?[.member("even")] == .bool(true) })
            let blob = Data([0, 0, 0x80, 0x3F, 0, 0, 0, 0, 0, 0, 0, 0])
            #expect(try await sets.similar(in: key, RedisVectorSetQuery(target: .vector(.fp32(blob)), count: 1)).count == 1)
            #expect(try await sets.add(RedisVectorSetNewElement(name: F.bytes("e00"), vector: .values([0, 2, 0])), to: key) == false)
            await #expect(throws: RedisVectorSetError.dimensionMismatch(expected: 3, found: 2)) {
                try await sets.add(RedisVectorSetNewElement(name: F.bytes("x"), vector: .values([1, 2])), to: key)
            }

            let partly = try await sets.remove([F.bytes("e00"), F.bytes("missing")], from: key)
            #expect(partly == RedisVectorSetRemoval(removed: 1, keyDeleted: false))
            let rest = elements.dropFirst().map(\.name)
            #expect(try await sets.remove(Array(rest), from: key) == RedisVectorSetRemoval(removed: 15, keyDeleted: true))
        }
    }

    // MARK: Arrays

    @Test("An array is found, made, read dense and sparse at the largest indexes, searched, aggregated, and goes with its last value")
    func arrays() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            let arrays = RedisArrayKeys(session: session, database: database)
            guard await arrays.isAvailable() else { Issue.record("Redis 8 here has no arrays"); return }
            let key = RedisKey("readings")
            #expect(try await arrays.create(key, values: [F.bytes("a"), F.bytes("b"), F.bytes("c")], ttl: 600) == RedisArrayKeyCreation(written: 3))
            await #expect(throws: RedisArrayKeyError.keyExists(key)) { try await arrays.create(key, values: [F.bytes("x")]) }
            #expect(try await arrays.set([RedisArrayKeySlot(index: 10, value: F.bytes("x")), RedisArrayKeySlot(index: RedisArrayKeys.maximumIndex, value: F.bytes("top"))],
                                         in: key) == 2)
            #expect(try await arrays.set([F.bytes("B")], from: 1, in: key) == 0)
            #expect(try await arrays.length(of: key) == .max)
            #expect(try await arrays.count(of: key) == 5)
            #expect(try await arrays.info(of: key).length == .max)
            let dense = try await arrays.range(of: key, from: 0, to: 11)
            #expect(dense.count == 12 && dense[1].value == F.bytes("B") && dense[3].value == nil && dense[10].value == F.bytes("x"))
            #expect(try await arrays.range(of: key, from: RedisArrayKeys.maximumIndex, to: RedisArrayKeys.maximumIndex - 1).map(\.value) == [F.bytes("top"), nil])
            let populated = try await arrays.populatedSlots(of: key)
            #expect(populated.map(\.index) == [0, 1, 2, 10, RedisArrayKeys.maximumIndex])
            #expect(try await arrays.search(key, RedisArrayKeySearch([.contains(F.bytes("t"))])) == [RedisArrayKeySlot(index: RedisArrayKeys.maximumIndex, value: F.bytes("top"))])
            #expect(try await arrays.search(key, RedisArrayKeySearch([.exact(F.bytes("b"))], ignoresCase: true, withValues: false)).map(\.index) == [1])
            #expect(try await arrays.aggregate(key, from: 0, to: 20, .used) == "4")
            #expect(try await arrays.aggregate(key, from: 0, to: 20, .sum) == nil)
            await #expect(throws: RedisArrayKeyError.full) { try await arrays.append(F.bytes("more"), to: key) }
            #expect(try await arrays.delete(ranges: [0...2], from: key) == RedisArrayKeyRemoval(removed: 3, keyDeleted: false))
            #expect(try await arrays.delete(at: [10, RedisArrayKeys.maximumIndex], from: key) == RedisArrayKeyRemoval(removed: 2, keyDeleted: true))
            let numbers = RedisKey("numbers")
            _ = try await arrays.create(numbers, values: ["1", "2", "3.5"].map(F.bytes))
            #expect(try await arrays.aggregate(numbers, from: 0, to: 5, .sum) == "6.5")
            #expect(try await arrays.append(F.bytes("4"), to: numbers) == 3)
        }
    }

    // MARK: RESP3

    @Test("Every type reads the same over RESP3 as over RESP2: catches parsers that only know RESP2's flat lists")
    func resp3MatchesResp2() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            let streams = RedisStreams(session: session, database: database)
            try await streams.add(to: RedisKey("s"), id: .explicit(Self.id("1-1")), fields: [Self.field("a", "1")])
            try await streams.createGroup(F.bytes("g"), on: RedisKey("s"), startingAfter: .beginning)
            try await Live.send(session, database, "XREADGROUP", "GROUP", "g", "c", "STREAMS", "s", ">")
            _ = try await RedisJSONDocuments(session: session, database: database).create(RedisKey("j"), json: #"{"a":[1,2],"b":{"c":"d"},"n":12345678901234567890}"#)
            let series = RedisTimeSeries(session: session, database: database)
            _ = try await series.create(RedisKey("t"), settings: RedisTimeSeriesSettings(labels: [RedisTimeSeriesLabel(name: "run", value: UUID().uuidString)]))
            try await series.add(to: RedisKey("t"), at: .milliseconds(5), value: 2.25)
            _ = try await RedisBloomFilters(session: session, database: database).create(RedisKey("bf"), errorRate: 0.01, capacity: 10)
            _ = try await RedisTDigests(session: session, database: database).create(RedisKey("td"))
            try await RedisTDigests(session: session, database: database).add([1, 2], to: RedisKey("td"))
            _ = try await RedisVectorSets(session: session, database: database).create(RedisKey("v"), elements: [
                RedisVectorSetNewElement(name: F.bytes("a"), vector: .values([1, 0]), attributes: "{}"),
                RedisVectorSetNewElement(name: F.bytes("b"), vector: .values([0, 1])),
            ])

            let resp3 = try await Live.resp3Session(database: database)
            do {
                try await Self.compare(resp2: session, resp3: resp3, database: database)
            } catch {
                await resp3.disconnect()
                throw error
            }
            await resp3.disconnect()
        }
    }

    /// The reads `resp3MatchesResp2` compares, each made over both sessions.
    static func compare(resp2 session: any RedisSession, resp3: any RedisSession, database: Int) async throws {
        #expect(resp3.server.protocolVersion == .resp3)
        let streams2 = RedisStreams(session: session, database: database), streams3 = RedisStreams(session: resp3, database: database)
        let info2 = try await streams2.info(of: RedisKey("s")), info3 = try await streams3.info(of: RedisKey("s"))
        #expect(info3.length == info2.length && info3.firstEntry == info2.firstEntry && info3.lastGeneratedID == info2.lastGeneratedID)
        let groups2 = try await streams2.groups(of: RedisKey("s"), pendingSummaries: true)
        let groups3 = try await streams3.groups(of: RedisKey("s"), pendingSummaries: true)
        #expect(groups3 == groups2)
        #expect(try await streams3.consumers(of: F.bytes("g"), on: RedisKey("s")).map(\.name) == [F.bytes("c")])
        #expect(try await streams3.pendingEntries(of: F.bytes("g"), on: RedisKey("s")).entries.map(\.id) == [Self.id("1-1")])

        let documents2 = RedisJSONDocuments(session: session, database: database), documents3 = RedisJSONDocuments(session: resp3, database: database)
        let content2 = try await documents2.content(of: RedisKey("j")), content3 = try await documents3.content(of: RedisKey("j"))
        #expect(content3 == content2)
        let level2 = try await documents2.level(of: RedisKey("j")), level3 = try await documents3.level(of: RedisKey("j"))
        #expect(level3 == level2)
        #expect(try await documents3.type(of: RedisKey("j"), at: RedisJSONPath([.member("a")])) == .array)
        #expect(try await documents3.incrementNumber(at: RedisJSONPath([.member("a"), .index(0)]), in: RedisKey("j"), by: "1") == .number("2"))

        let series2 = RedisTimeSeries(session: session, database: database), series3 = RedisTimeSeries(session: resp3, database: database)
        let labels2 = try await series2.info(of: RedisKey("t")).labels, labels3 = try await series3.info(of: RedisKey("t")).labels
        #expect(labels3 == labels2)
        let samples2 = try await series2.samples(of: RedisKey("t")), samples3 = try await series3.samples(of: RedisKey("t"))
        #expect(samples3 == samples2)
        let run = labels2.first { $0.name == "run" }?.value ?? ""
        let ranged3 = try await multiRange(resp3, database, labelled: [(key: RedisKey("t"), labels: labels2)], run: run) { $0.count == 1 }
        let ranged2 = try await multiRange(session, database, labelled: [(key: RedisKey("t"), labels: labels2)], run: run) { $0.count == 1 }
        let chart3 = RedisTimeSeries.chartSeries(for: ranged3.command, reply: ranged3.reply)
        let chart2 = RedisTimeSeries.chartSeries(for: ranged2.command, reply: ranged2.reply)
        #expect(chart3?.count == 1 && chart3?.map(\.samples) == chart2?.map(\.samples) && chart3?.map(\.labels) == chart2?.map(\.labels))

        #expect(try await RedisBloomFilters(session: resp3, database: database).contains([F.bytes("x")], in: RedisKey("bf")) == [false])
        #expect(try await RedisBloomFilters(session: resp3, database: database).info(of: RedisKey("bf")).capacity == 10)
        let quantiles2 = try await RedisTDigests(session: session, database: database).quantiles([0.5], in: RedisKey("td"))
        let quantiles3 = try await RedisTDigests(session: resp3, database: database).quantiles([0.5], in: RedisKey("td"))
        #expect(quantiles3 == quantiles2)

        let sets2 = RedisVectorSets(session: session, database: database), sets3 = RedisVectorSets(session: resp3, database: database)
        #expect(try await sets3.info(of: RedisKey("v"))?.dimension == 2)
        let query = RedisVectorSetQuery(target: .element(F.bytes("a")), withAttributes: true)
        let similar2 = try await sets2.similar(in: RedisKey("v"), query), similar3 = try await sets3.similar(in: RedisKey("v"), query)
        #expect(similar3 == similar2)
        let page2 = try await sets2.elements(of: RedisKey("v")), page3 = try await sets3.elements(of: RedisKey("v"))
        #expect(page3 == page2)
    }
}

/// Every module type on a Redis without modules (and before arrays and vector sets) says it's unavailable rather than
/// showing the server's "unknown command"; streams, which Redis has built in, work there.
@Suite("Live: Redis without modules", .enabled(if: RedisModuleKeyLive.noModulesAvailable), .timeLimit(.minutes(3)))
struct RedisModuleKeyMissingLiveTests {
    typealias F = RedisModuleKeyFixtures

    @Test("JSON, time series, the probabilistic types, vector sets, arrays and graphs report themselves unavailable, and write nothing")
    func unavailable() async throws {
        let session = try await RedisModuleKeyLive.session(uri: try #require(RedisModuleKeyLive.noModulesURI), database: 0, protocolPreference: .automatic)
        let key = RedisKey("puggledb-modkeys-\(UUID().uuidString)")
        await #expect(throws: RedisJSONDocumentError.unavailable) { try await RedisJSONDocuments(session: session, database: 0).type(of: key) }
        await #expect(throws: RedisJSONDocumentError.unavailable) { try await RedisJSONDocuments(session: session, database: 0).create(key, json: "{}") }
        await #expect(throws: RedisTimeSeriesError.unavailable) { try await RedisTimeSeries(session: session, database: 0).info(of: key) }
        await #expect(throws: RedisTimeSeriesError.unavailable) { try await RedisTimeSeries(session: session, database: 0).create(key) }
        await #expect(throws: RedisProbabilisticError.unavailable) { try await RedisBloomFilters(session: session, database: 0).info(of: key) }
        await #expect(throws: RedisProbabilisticError.unavailable) { try await RedisTopK(session: session, database: 0).create(key, k: 3) }
        await #expect(throws: RedisProbabilisticError.unavailable) { try await RedisTDigests(session: session, database: 0).add([1], to: key) }
        await #expect(throws: RedisVectorSetError.unavailable) { try await RedisVectorSets(session: session, database: 0).info(of: key) }
        await #expect(throws: RedisVectorSetError.unavailable) { try await RedisVectorSets(session: session, database: 0).elements(of: key) }
        #expect(await !RedisArrayKeys(session: session, database: 0).isAvailable())
        await #expect(throws: RedisArrayKeyError.unavailable) { try await RedisArrayKeys(session: session, database: 0).length(of: key) }
        await #expect(throws: RedisGraphKeyError.unavailable) { try await RedisGraphKeys(session: session, database: 0).nodeCount(of: key) }
        #expect(try await session.send(RedisCommand("EXISTS", RedisArgument(key.bytes)), database: 0).int == 0)
        await session.disconnect()
    }

    @Test("Streams work on Redis 7.2 with its newer fields, and leave nothing behind")
    func streamsOn72() async throws {
        let session = try await RedisModuleKeyLive.session(uri: try #require(RedisModuleKeyLive.noModulesURI), database: 0, protocolPreference: .resp2)
        let key = RedisKey("puggledb-modkeys-\(UUID().uuidString)")
        let streams = RedisStreams(session: session, database: 0)
        do {
            try await streams.add(to: key, id: .automaticSequence(milliseconds: 5), fields: [RedisStreamField(name: "a", value: "1")])
            try await streams.createGroup(F.bytes("g"), on: key, startingAfter: .beginning)
            try await streams.createConsumer(F.bytes("c"), in: F.bytes("g"), on: key)
            let info = try await streams.info(of: key)
            #expect(info.length == 1 && info.entriesAdded == 1 && info.recordedFirstEntryID == RedisStreamID(milliseconds: 5))
            #expect(try await streams.groups(of: key).first?.lag == 1)
            #expect(try await streams.consumers(of: F.bytes("g"), on: key).first?.inactivity == .neverRead)
        } catch {
            _ = try? await session.send(RedisCommand("DEL", RedisArgument(key.bytes)), database: 0)
            await session.disconnect()
            throw error
        }
        _ = try await session.send(RedisCommand("DEL", RedisArgument(key.bytes)), database: 0)
        await session.disconnect()
    }
}

/// Streams on Redis 6.2, which has no `ms-*` IDs, no entries-added, lag or inactivity, and a two-part `XAUTOCLAIM`.
@Suite("Live: Redis streams on 6.2", .enabled(if: RedisModuleKeyLive.redis62URI != nil), .timeLimit(.minutes(3)))
struct RedisStream62LiveTests {
    typealias F = RedisModuleKeyFixtures

    @Test("Streams work on Redis 6.2 without the newer fields, and refuse what it can't do before sending")
    func streamsOn62() async throws {
        let session = try await RedisModuleKeyLive.session(uri: try #require(RedisModuleKeyLive.redis62URI), database: 0, protocolPreference: .automatic)
        let key = RedisKey("puggledb-modkeys-\(UUID().uuidString)")
        let streams = RedisStreams(session: session, database: 0)
        do {
            await #expect(throws: RedisStreamError.self) {
                try await streams.add(to: key, id: .automaticSequence(milliseconds: 5), fields: [RedisStreamField(name: "a", value: "1")])
            }
            try await streams.add(to: key, id: .explicit(RedisStreamID(milliseconds: 5)), fields: [RedisStreamField(name: "a", value: "1")])
            try await streams.add(to: key, id: .explicit(RedisStreamID(milliseconds: 6)), fields: [RedisStreamField(name: "a", value: "2")])
            try await streams.createGroup(F.bytes("g"), on: key, startingAfter: .beginning)
            await #expect(throws: RedisStreamError.self) { try await streams.createGroup(F.bytes("h"), on: key, entriesRead: 1) }
            #expect(try await streams.createConsumer(F.bytes("c"), in: F.bytes("g"), on: key))
            _ = try await session.send(RedisCommand("XREADGROUP", "GROUP", "g", "c", "STREAMS", RedisArgument(key.bytes), ">"), database: 0)
            let info = try await streams.info(of: key)
            #expect(info.length == 2 && info.entriesAdded == nil && info.maxDeletedEntryID == nil && info.groupCount == 1)
            let group = try #require(try await streams.groups(of: key).first)
            #expect(group.pendingCount == 2 && group.lag == nil && group.entriesRead == nil)
            #expect(try await streams.consumers(of: F.bytes("g"), on: key).first?.inactivity == nil)
            let idle = try await streams.pendingEntries(of: F.bytes("g"), on: key, filter: RedisStreamPendingFilter(minimumIdleMilliseconds: 0))
            #expect(idle.entries.count == 2)
            let claimed = try await streams.autoClaim(in: F.bytes("g"), on: key, for: F.bytes("d"))
            #expect(claimed.isFinished && claimed.ids.count == 2 && claimed.deletedIDs.isEmpty)
            #expect(try await streams.trim(key, RedisStreamTrim(.minimumID(RedisStreamID(milliseconds: 6)))) == 1)
        } catch {
            _ = try? await session.send(RedisCommand("DEL", RedisArgument(key.bytes)), database: 0)
            await session.disconnect()
            throw error
        }
        _ = try await session.send(RedisCommand("DEL", RedisArgument(key.bytes)), database: 0)
        await session.disconnect()
    }
}
