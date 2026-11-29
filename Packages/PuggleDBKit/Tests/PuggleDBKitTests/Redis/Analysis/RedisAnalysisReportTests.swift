import Foundation
import Testing
@testable import PuggleDBKit

/// The analysis report: totals by type, namespaces by the first delimiter, the top keys, expiry buckets, and scaling up
/// to the whole database.
@Suite("Redis analysis reports", .timeLimit(.minutes(1)))
struct RedisAnalysisReportTests {
    private typealias T = RedisAnalysisTesting

    @Test("Types add up keys and memory, most keys first, and can be ordered by memory")
    func types() {
        let report = T.report([T.node([
            T.key("a", .string, memory: 10), T.key("b", .string, memory: 10), T.key("c", .string, memory: nil),
            T.key("h", .hash, memory: 500),
        ], total: 4)])
        #expect(report.types.map(\.type) == [.string, .hash])
        #expect(report.types.map(\.keys) == [3, 1])
        #expect(report.types.map(\.memory) == [20, 500])
        #expect(report.typesByMemory.map(\.type) == [.hash, .string])
        #expect(report.totalMemory == 520)
        #expect(report.keysSampled == 4)
    }

    @Test("A namespace is a key’s name up to the first delimiter, top level only, and keys without one are in none: catches user:1:cart counted in user:1")
    func namespaces() throws {
        let report = T.report([T.node([
            T.key("user:1:cart", .hash, memory: 300), T.key("user:2", .string, memory: 100), T.key("order:9", .string, memory: 50),
            T.key("plain", .string, memory: 1_000), T.key(":leading", .string, memory: 5),
        ], total: 5)])
        #expect(report.namespacesByMemory.map(\.text) == ["user", "order", ""])
        let user = try #require(report.namespacesByMemory.first)
        #expect(user.keys == 2 && user.memory == 400)
        #expect(user.types.map(\.type) == [.hash, .string], "by memory, the hash first")
        #expect(user.pattern(delimiter: ":") == Data("user:*".utf8))
        #expect(report.namespacesByKeys.first?.text == "user")

        let slashes = T.report([T.node([T.key("a/b:c", .string), T.key("a/d", .string)], total: 2)], options: RedisAnalysisOptions(delimiter: "/"))
        #expect(slashes.namespacesByKeys.map(\.text) == ["a"])
        let multi = T.report([T.node([T.key("a::b", .string), T.key("a:b", .string)], total: 2)], options: RedisAnalysisOptions(delimiter: "::"))
        #expect(multi.namespacesByKeys.map(\.text) == ["a"] && multi.namespacesByKeys[0].keys == 1)
        let none = T.report([T.node([T.key("a:b", .string)], total: 1)], options: RedisAnalysisOptions(delimiter: ""))
        #expect(none.namespacesByKeys.isEmpty)
    }

    @Test("Namespace and key names are bytes, and only the top 15 of each list are kept")
    func topLimits() {
        let binary = RedisAnalysisKey(name: Data([0xFF, 0x3A, 0x01]), type: .string, memory: 1, length: 1)
        var keys = (0..<20).map { T.key("ns\($0):key", .string, memory: Int64(100 + $0), length: Int64($0)) }
        keys.append(binary)
        let report = T.report([T.node(keys, total: 21)])
        #expect(report.namespacesByMemory.count == 15)
        #expect(report.namespacesByMemory.first?.text == "ns19")
        #expect(report.topKeysByMemory.count == 15)
        #expect(report.topKeysByMemory.first?.key.text == "ns19:key")
        #expect(report.topKeysByLength.first?.length == 19)
        let small = T.report([T.node([binary], total: 1)])
        #expect(small.namespacesByKeys.first?.name == Data([0xFF]))
        #expect(small.namespacesByKeys.first?.text == #"\xff"#)
    }

    @Test("The top keys leave out keys whose size or length is unknown, and are never scaled up")
    func topKeys() {
        let report = T.report([T.node([T.key("big", memory: 900, length: nil), T.key("unknown", memory: nil, length: 5), T.key("small", memory: 10, length: 1)],
                                      total: 300)])
        #expect(report.topKeysByMemory.map(\.key.text) == ["big", "small"])
        #expect(report.topKeysByLength.map(\.key.text) == ["unknown", "small"])
    }

    @Test("Keys fall into expiry buckets below each bucket’s upper bound, and keys that don’t expire into their own", arguments: [
        (-1 as Int64, RedisAnalysisExpiry.noExpiry), (-2, .noExpiry), (0, .underOneHour), (3_599_999, .underOneHour), (3_600_000, .oneToFourHours),
        (14_399_999, .oneToFourHours), (14_400_000, .fourToTwelveHours), (43_200_000, .twelveToTwentyFourHours), (86_399_999, .twelveToTwentyFourHours),
        (86_400_000, .oneToSevenDays), (604_800_000, .sevenToThirtyDays), (2_591_999_999, .sevenToThirtyDays), (2_592_000_000, .overThirtyDays),
        (999_999_999_999, .overThirtyDays),
    ])
    func buckets(_ milliseconds: Int64, _ bucket: RedisAnalysisExpiry) {
        #expect(RedisAnalysisExpiry.bucket(milliseconds: milliseconds) == bucket)
    }

    @Test("Memory and keys add up per expiry bucket, every bucket present in order, the chart without “No expiry” unless asked")
    func expiration() {
        let report = T.report([T.node([
            T.key("soon", memory: 10, ttl: 60_000), T.key("soon2", memory: 20, ttl: 1_000), T.key("week", memory: 100, ttl: 700_000_000),
            T.key("forever", memory: 1_000),
        ], total: 4)])
        #expect(report.expiration.map(\.expiry) == RedisAnalysisExpiry.allCases)
        #expect(report.expiration.first { $0.expiry == .underOneHour }.map { ($0.keys, $0.memory) } ?? (0, 0) == (2, 30))
        #expect(report.expiration.first { $0.expiry == .sevenToThirtyDays }?.memory == 100)
        #expect(report.expiration.first { $0.expiry == .noExpiry }?.memory == 1_000)
        #expect(report.expiringMemory().count == 7)
        #expect(report.expiringMemory(includingNoExpiry: true).last?.expiry == .noExpiry)
        #expect(RedisAnalysisExpiry.sevenToThirtyDays.displayName == "7–30 days")
    }

    @Test("Scaling up multiplies by the key count over the keys sampled, with “~”, only where asked: catches extrapolated values without a mark")
    func extrapolation() {
        let report = T.report([T.node([T.key("a", memory: 100), T.key("b", memory: 300)], total: 1_000)])
        #expect(report.extrapolationFactor == 500)
        #expect(report.canExtrapolate)
        #expect(report.coverage == 0.002)
        let scaled = report.estimate(Int64(400), extrapolated: true)
        #expect(scaled.value == 200_000 && scaled.isExtrapolated && scaled.prefix == "~")
        #expect(scaled.text { String($0) } == "~200000")
        let plain = report.estimate(Int64(400), extrapolated: false)
        #expect(plain.value == 400 && !plain.isExtrapolated && plain.text { String($0) } == "400")
        #expect(report.estimate(2, extrapolated: true).rounded == 1_000)

        let whole = T.report([T.node([T.key("a"), T.key("b")], total: 2, complete: true)])
        #expect(whole.extrapolationFactor == 1 && !whole.canExtrapolate)
        #expect(whole.estimate(Int64(5), extrapolated: true).isExtrapolated == false)
        let empty = T.report([T.node([], total: 0, complete: true)])
        #expect(empty.extrapolationFactor == nil && empty.coverage == 1)
        let unknown = T.report([T.node([T.key("a")], total: nil)])
        #expect(unknown.extrapolationFactor == nil && unknown.coverage == nil)
        let filtered = T.report([T.node([T.key("a")], total: 100)], options: RedisAnalysisOptions(type: .string))
        #expect(filtered.extrapolationFactor == nil && filtered.isFiltered)
    }

    @Test("A cluster’s report adds up the primaries’ key counts and samples into one factor, and is unknown when a node’s count is")
    func clusterTotals() {
        let report = T.report([T.node([T.key("a")], total: 10, address: "10.0.0.1"), T.node([T.key("b"), T.key("c")], total: 50, address: "10.0.0.2")])
        #expect(report.totalKeys == 60 && report.keysSampled == 3 && report.extrapolationFactor == 20)
        #expect(report.nodes.map(\.address) == ["10.0.0.1:6379", "10.0.0.2:6379"])
        #expect(T.report([T.node([T.key("a")], total: 10), T.node([T.key("b")], total: nil, address: "10.0.0.2")]).totalKeys == nil)
    }

    @Test("A report saves and reads back whole, key names as bytes")
    func coding() throws {
        var report = T.report([T.node([RedisAnalysisKey(name: Data([0x00, 0xFF]), type: .hash, memory: 9, length: 2, ttl: 5_000, memoryIsEstimate: true, node: "n")],
                                      total: 7)], options: RedisAnalysisOptions(database: 3, delimiter: "/", pattern: Data([0x01, 0x2A])),
                              createdAt: Date(timeIntervalSince1970: 1_800_000_000.125))
        report.recommendations = [RedisRecommendation(rule: .bigHashes, exampleKey: Data([0x00, 0xFF]), measured: 2)]
        let data = try RedisAnalysisStore.encoder().encode(report)
        #expect(try RedisAnalysisStore.decoder().decode(RedisAnalysisReport.self, from: data) == report)
    }
}

/// Saved reports: the newest 5 of each connection and logical database, listed, opened and deleted.
@Suite("Redis analysis report store", .timeLimit(.minutes(1)))
struct RedisAnalysisStoreTests {
    private static func report(database: Int = 0, at seconds: TimeInterval, connection: RedisProfile.ID = RedisAnalysisTesting.connection) -> RedisAnalysisReport {
        var report = RedisAnalysisTesting.report([RedisAnalysisTesting.node([RedisAnalysisTesting.key("k")], total: 1)],
                                                 options: RedisAnalysisOptions(database: database), createdAt: Date(timeIntervalSince1970: seconds))
        report.connectionID = connection
        return report
    }

    @Test("Saving a sixth report of a connection and database removes the oldest, and other databases keep theirs: catches reports piling up")
    func keepsNewestFive() throws {
        let folder = RedisAnalysisTesting.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = RedisAnalysisStore(directory: folder)
        let reports = (0..<6).map { Self.report(at: 1_800_000_000 + Double($0) * 0.25) }
        var removed: [UUID] = []
        for report in reports { removed += try store.save(report) }
        let other = Self.report(database: 1, at: 1_700_000_000)
        try store.save(other)
        #expect(removed == [reports[0].id])
        #expect(store.summaries(for: RedisAnalysisTesting.connection, database: 0).map(\.id) == reports.dropFirst().reversed().map(\.id))
        #expect(store.summaries(for: RedisAnalysisTesting.connection, database: 1).map(\.id) == [other.id])
        #expect(store.summaries(for: RedisAnalysisTesting.connection).count == 6)
        #expect(store.summaries(for: RedisProfile.ID(UUID())).isEmpty)
        let summary = try #require(store.summaries(for: RedisAnalysisTesting.connection, database: 1).first)
        #expect(summary == RedisAnalysisReportSummary(other))
        #expect(try store.load(summary) == other)
    }

    @Test("Reports are deleted one at a time or all for a connection, and a missing, damaged or newer report says why")
    func deleteAndProblems() throws {
        let folder = RedisAnalysisTesting.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = RedisAnalysisStore(directory: folder)
        let first = Self.report(at: 1)
        let second = Self.report(at: 2)
        try store.save(first)
        try store.save(second)
        try store.delete(first.id, connection: first.connectionID)
        #expect(store.summaries(for: first.connectionID).map(\.id) == [second.id])
        #expect(throws: RedisAnalysisStoreError.missing) { try store.load(first.id, connection: first.connectionID) }
        try store.delete(first.id, connection: first.connectionID)

        let damaged = store.file(UUID(), connection: second.connectionID)
        try Data("{not json".utf8).write(to: damaged)
        let newer = UUID()
        try Data(#"{"schemaVersion": 99, "report": {}}"#.utf8).write(to: store.file(newer, connection: second.connectionID))
        #expect(store.summaries(for: second.connectionID).map(\.id) == [second.id], "files that can’t be read aren’t listed")
        #expect(throws: RedisAnalysisStoreError.newerVersion) { try store.load(newer, connection: second.connectionID) }
        let unreadable = UUID()
        try Data(#"{"schemaVersion": 1, "report": {"id": 3}}"#.utf8).write(to: store.file(unreadable, connection: second.connectionID))
        #expect(throws: RedisAnalysisStoreError.unreadable) { try store.load(unreadable, connection: second.connectionID) }

        try store.deleteAll(for: second.connectionID)
        #expect(store.summaries(for: second.connectionID).isEmpty)
        try store.deleteAll(for: second.connectionID)
    }
}
