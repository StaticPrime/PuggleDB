import Foundation
import Testing
@testable import PuggleDBKit

/// Time series: TS.INFO, range queries and their options, edits and rules, and the parsers that read range replies
/// into series for the Workbench's charts, in RESP2 and RESP3.
@Suite("Redis time series", .timeLimit(.minutes(1)))
struct RedisTimeSeriesTests {
    typealias F = RedisModuleKeyFixtures
    let key = RedisKey("t")

    static func sample(_ timestamp: Int64, _ value: RedisValue) -> RedisValue { .array([.integer(timestamp), value]) }

    // MARK: Charts

    @Test("Range replies read in RESP2 (values as text, NaN included) and RESP3 (doubles): catches RESP3 samples read as missing")
    func rangeReplies() throws {
        let resp2 = try RedisTimeSeries.samples(fromRangeReply: .array([Self.sample(1000, .simple("1.5")), Self.sample(2000, .simple("NaN"))]))
        #expect(resp2.map(\.timestamp) == [1000, 2000] && resp2[0].value == 1.5 && resp2[0].text == "1.5")
        #expect(resp2[1].value.isNaN && resp2[1].text == "NaN")
        let resp3 = try RedisTimeSeries.samples(fromRangeReply: .array([Self.sample(1000, .double(2.25))]))
        #expect(resp3 == [RedisTimeSeriesSample(timestamp: 1000, value: 2.25, text: "2.25")])
        #expect(resp3[0].date == Date(timeIntervalSince1970: 1))
        #expect(throws: RedisError.self) { try RedisTimeSeries.samples(fromRangeReply: .error(RedisError(message: "ERR TSDB: the key does not exist"))) }
    }

    @Test("Multi-range replies read WITHLABELS, SELECTED_LABELS and GROUPBY in RESP2: catches __reducer__ and __source__ shown as labels")
    func multiRangeRESP2() throws {
        let reply = RedisValue.array([
            .array([.bulk("t"), .array([.strings("sensor", "1"), .strings("room", "kitchen")]), .array([Self.sample(1000, .simple("1.5"))])]),
            .array([.bulk("t2"), .array([.array([.bulk("room"), .null])]), .array([])]),
            .array([.bulk("sensor=1"), .array([.strings("sensor", "1"), .strings("__reducer__", "max"), .strings("__source__", "t,t3")]),
                    .array([Self.sample(1000, .simple("7"))])]),
            .array([.bulk("plain"), .array([]), .array([Self.sample(5, .simple("1"))])]),
        ])
        let series = try RedisTimeSeries.series(fromMultiRangeReply: reply)
        #expect(series.map(\.displayName) == ["t", "t2", "sensor=1", "plain"])
        #expect(series[0].labels == [RedisTimeSeriesLabel(name: "sensor", value: "1"), RedisTimeSeriesLabel(name: "room", value: "kitchen")])
        #expect(series[1].labels == [RedisTimeSeriesLabel(name: "room", value: nil)] && series[1].samples.isEmpty)
        #expect(series[2].labels == [RedisTimeSeriesLabel(name: "sensor", value: "1")])
        #expect(series[2].reducers == ["max"] && series[2].sources == [F.bytes("t"), F.bytes("t3")])
        #expect(series[3].labels.isEmpty && series[3].samples.first?.value == 1)
    }

    @Test("Multi-range replies read RESP3 maps with their labels, reducers, sources and aggregators")
    func multiRangeRESP3() throws {
        let reply = RedisValue.map([
            RedisPair(key: .bulk("t"), value: .array([F.map(("sensor", .bulk("1"))), F.map(("aggregators", .array([.bulk("avg")]))),
                                                      .array([Self.sample(1000, .double(1.5)), Self.sample(2000, .double(4.625))])])),
            RedisPair(key: .bulk("sensor=2"), value: .array([F.map(("sensor", .bulk("2"))), F.map(("reducers", .array([.bulk("max")]))),
                                                             F.map(("sources", .array([.bulk("t2")]))), .array([Self.sample(1000, .double(1))])])),
            RedisPair(key: .bulk("bare"), value: .array([.map([]), F.map(("aggregators", .array([]))), .array([])])),
        ])
        let series = try RedisTimeSeries.series(fromMultiRangeReply: reply)
        #expect(series.count == 3)
        #expect(series[0].labels == [RedisTimeSeriesLabel(name: "sensor", value: "1")] && series[0].aggregators == ["avg"] && series[0].samples.count == 2)
        #expect(series[1].reducers == ["max"] && series[1].sources == [F.bytes("t2")] && series[1].samples.first?.text == "1")
        #expect(series[2].labels.isEmpty && series[2].samples.isEmpty)
    }

    @Test("Charts are offered for the four range commands only, named after the key for single ranges")
    func chartSeries() {
        let samples = RedisValue.array([Self.sample(1, .simple("2"))])
        let range = RedisTimeSeries.chartSeries(for: RedisCommand("TS.REVRANGE", "temp:1", "-", "+"), reply: samples)
        #expect(range == [RedisTimeSeriesSeries(name: F.bytes("temp:1"), samples: [RedisTimeSeriesSample(timestamp: 1, value: 2, text: "2")])])
        #expect(RedisTimeSeries.chartSeries(for: RedisCommand("ts.mrange", "-", "+", "FILTER", "a=1"), reply: .array([])) == [])
        #expect(RedisTimeSeries.chartSeries(for: RedisCommand("GET", "x"), reply: .bulk("1")) == nil)
        #expect(RedisTimeSeries.chartSeries(for: RedisCommand("TS.RANGE", "t", "-", "+"), reply: .error(RedisError(message: "ERR nope"))) == nil)
        #expect(RedisTimeSeries.chartSeries(for: RedisCommand("TS.RANGE", "t", "-", "+"), reply: .bulk("not samples")) == nil)
    }

    // MARK: TS.INFO

    @Test("TS.INFO reads RESP2 lists and RESP3 maps, rules in both shapes, and a missing duplicate policy: catches rules lost in RESP3")
    func info() async throws {
        let resp2 = F.simpleFlat(("totalSamples", .integer(4)), ("memoryUsage", .integer(6328)), ("firstTimestamp", .integer(1000)),
                                 ("lastTimestamp", .integer(3000)), ("retentionTime", .integer(60000)), ("chunkCount", .integer(1)),
                                 ("chunkSize", .integer(4096)), ("chunkType", .simple("compressed")), ("duplicatePolicy", .simple("block")),
                                 ("labels", .array([.strings("sensor", "1")])), ("sourceKey", .null),
                                 ("rules", .array([.array([.bulk("t2"), .integer(1000), .simple("AVG"), .integer(0)])])),
                                 ("ignoreMaxTimeDiff", .integer(10)), ("ignoreMaxValDiff", .bulk("0.5")))
        let resp3 = F.simpleMap(("totalSamples", .integer(2)), ("firstTimestamp", .integer(1)), ("lastTimestamp", .integer(2)),
                                ("retentionTime", .integer(0)), ("duplicatePolicy", .null), ("labels", F.map(("room", .bulk("hall")))),
                                ("sourceKey", .bulk("raw")), ("rules", .map([RedisPair(key: .bulk("hourly"), value: .array([.integer(3_600_000), .simple("TWA"), .integer(5)]))])),
                                ("ignoreMaxValDiff", .double(0)))
        let old = F.simpleFlat(("totalSamples", .integer(1)), ("retentionTime", .integer(0)), ("labels", .array([])),
                               ("rules", .array([.array([.bulk("d"), .integer(60), .simple("MAX")])])))
        let session = F.session(replies: ["TS.INFO a": resp2, "TS.INFO b": resp3, "TS.INFO c": old])
        let series = RedisTimeSeries(session: session, database: 0)
        let a = try await series.info(of: RedisKey("a"))
        #expect(a.totalSamples == 4 && a.memoryUsage == 6328 && a.retentionMilliseconds == 60000 && a.chunkType == "compressed")
        #expect(a.duplicatePolicy == .block && a.labels == [RedisTimeSeriesLabel(name: "sensor", value: "1")] && a.sourceKey == nil)
        #expect(a.rules == [RedisTimeSeriesRule(destination: RedisKey("t2"), bucketMilliseconds: 1000, aggregationName: "AVG", alignment: 0)])
        #expect(a.rules.first?.aggregation == .average && a.ignoreMaxTimeDifference == 10 && a.ignoreMaxValueDifference == 0.5)
        let b = try await series.info(of: RedisKey("b"))
        #expect(b.duplicatePolicy == nil && b.sourceKey == RedisKey("raw") && b.labels == [RedisTimeSeriesLabel(name: "room", value: "hall")])
        #expect(b.rules.first?.aggregation == .timeWeightedAverage && b.rules.first?.alignment == 5 && b.memoryUsage == nil)
        let c = try await series.info(of: RedisKey("c"))
        #expect(c.rules.first?.alignment == nil && c.rules.first?.aggregation == .maximum && c.ignoreMaxTimeDifference == nil)
    }

    // MARK: Queries

    @Test("Range queries write every option in order, and refuse what the module is too old for: catches EMPTY sent to time series 1.6")
    func queries() async throws {
        let session = F.session(modules: [RedisModule(name: "timeseries", version: RedisVersion(moduleVersion: 81200))], replies: [
            "TS.REVRANGE t 1000 + LATEST FILTER_BY_TS 1000 2000 FILTER_BY_VALUE 0 10.5 COUNT 5 ALIGN end AGGREGATION avg 60000 BUCKETTIMESTAMP mid EMPTY":
                .array([Self.sample(2000, .simple("3"))]),
            "TS.RANGE t - +": .array([]),
            "TS.GET t": Self.sample(5, .simple("1")),
            "TS.GET empty": .array([]),
        ])
        let series = RedisTimeSeries(session: session, database: 0)
        let query = RedisTimeSeriesQuery(from: .milliseconds(1000), newestFirst: true, includesLatestBucket: true, timestamps: [1000, 2000],
                                         values: 0...10.5, count: 5, bucketing: RedisTimeSeriesBucketing(.average, bucketMilliseconds: 60000, alignment: .end,
                                                                                                          bucketTimestamp: .middle, includesEmptyBuckets: true))
        #expect(try await series.samples(of: key, query).map(\.timestamp) == [2000])
        #expect(try await series.samples(of: key).isEmpty)
        #expect(try await series.latestSample(of: key)?.timestamp == 5)
        #expect(try await series.latestSample(of: RedisKey("empty")) == nil)
        await #expect(throws: RedisTimeSeriesError.self) { try await series.samples(of: key, RedisTimeSeriesQuery(from: .milliseconds(5), to: .milliseconds(1))) }
        await #expect(throws: RedisTimeSeriesError.self) {
            try await series.samples(of: key, RedisTimeSeriesQuery(bucketing: RedisTimeSeriesBucketing(.sum, bucketMilliseconds: 0)))
        }
        let old = RedisTimeSeries(session: F.session(modules: [RedisModule(name: "timeseries", version: RedisVersion(1, 6, 9))], replies: [:]), database: 0)
        await #expect(throws: RedisTimeSeriesError.needsNewerModule(feature: "Reporting empty buckets", version: RedisVersion(1, 8), moduleVersion: RedisVersion(1, 6, 9))) {
            try await old.samples(of: key, RedisTimeSeriesQuery(bucketing: RedisTimeSeriesBucketing(.sum, bucketMilliseconds: 10, includesEmptyBuckets: true)))
        }
        await #expect(throws: RedisTimeSeriesError.self) {
            try await old.samples(of: key, RedisTimeSeriesQuery(bucketing: RedisTimeSeriesBucketing(.timeWeightedAverage, bucketMilliseconds: 10)))
        }
    }

    // MARK: Editing

    @Test("Adding, deleting, altering and rules write the commands TS takes")
    func editing() async throws {
        let session = F.session(replies: [
            "TS.ADD t * 2.5": .integer(1_700_000_000_000),
            "TS.ADD t 1000 nan ON_DUPLICATE LAST": .integer(1000),
            "TS.DEL t 0 5000": .integer(3),
            "TS.ALTER t RETENTION 0 DUPLICATE_POLICY SUM LABELS a b": .ok,
            "TS.ALTER t LABELS": .ok,
            "TS.CREATERULE t hourly AGGREGATION max 3600000": .ok,
            "TS.CREATERULE t daily AGGREGATION twa 86400000 0": .ok,
            "TS.DELETERULE t hourly": .ok,
        ])
        let series = RedisTimeSeries(session: session, database: 0)
        #expect(try await series.add(to: key, value: 2.5) == 1_700_000_000_000)
        #expect(try await series.add(to: key, at: .milliseconds(1000), value: .nan, onDuplicate: .last) == 1000)
        #expect(try await series.delete(from: key, between: 0, and: 5000) == 3)
        try await series.alter(key, RedisTimeSeriesSettings(retentionMilliseconds: 0, encoding: .uncompressed, duplicatePolicy: .sum,
                                                           labels: [RedisTimeSeriesLabel(name: "a", value: "b")]))
        try await series.alter(key, RedisTimeSeriesSettings(labels: []))
        try await series.alter(key, RedisTimeSeriesSettings())
        try await series.createRule(from: key, to: RedisKey("hourly"), .maximum, bucketMilliseconds: 3_600_000)
        try await series.createRule(from: key, to: RedisKey("daily"), .timeWeightedAverage, bucketMilliseconds: 86_400_000, alignment: 0)
        try await series.deleteRule(from: key, to: RedisKey("hourly"))
        await #expect(throws: RedisTimeSeriesError.self) { try await series.delete(from: key, between: 5, and: 1) }
        #expect(session.sentLines.count == 8)
    }

    @Test("Making a series checks the name, writes its settings, sets the TTL and reports a failed EXPIRE")
    func creating() async throws {
        let session = F.session(replies: [
            "EXISTS t": .integer(0),
            "TS.CREATE t RETENTION 60000 ENCODING UNCOMPRESSED CHUNK_SIZE 128 DUPLICATE_POLICY LAST LABELS room hall": .ok,
            "EXPIRE t 10": .integer(1),
            "EXISTS taken": .integer(1),
            "EXISTS u": .integer(0),
            "TS.CREATE u": .ok,
            "EXPIRE u 10": .error(RedisError(message: "NOPERM no")),
        ])
        let series = RedisTimeSeries(session: session, database: 0)
        let settings = RedisTimeSeriesSettings(retentionMilliseconds: 60000, encoding: .uncompressed, chunkSize: 128, duplicatePolicy: .last,
                                               labels: [RedisTimeSeriesLabel(name: "room", value: "hall")])
        #expect(try await series.create(key, settings: settings, ttl: 10) == RedisTimeSeriesCreation())
        await #expect(throws: RedisTimeSeriesError.keyExists(RedisKey("taken"))) { try await series.create(RedisKey("taken")) }
        #expect(try await series.create(RedisKey("u"), ttl: 10).expiryError?.code == "NOPERM")
    }

    @Test("A server without time series says so: catches 'unknown command' shown raw")
    func unavailable() async throws {
        let session = F.session { line in line.hasPrefix("EXISTS") ? .integer(0) : F.unknownCommand("TS.INFO") }
        let series = RedisTimeSeries(session: session, database: 0)
        await #expect(throws: RedisTimeSeriesError.unavailable) { try await series.info(of: key) }
        await #expect(throws: RedisTimeSeriesError.unavailable) { try await series.create(key) }
    }
}
