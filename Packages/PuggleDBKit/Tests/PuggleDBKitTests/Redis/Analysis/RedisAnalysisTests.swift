import Foundation
import Testing
@testable import PuggleDBKit

/// Running Database Analysis: the SCAN sample, measuring keys in pipelines, huge keys estimated, a cluster’s primaries
/// at once, progress and cancellation, and what the tips need from each node.
@Suite("Redis database analysis", .timeLimit(.minutes(1)))
struct RedisAnalysisTests {
    @Test("Up to 10,000 keys per primary are sampled from the start of SCAN’s order, 2,000 at a time: catches the sample counted by keys asked for rather than found")
    func sampleCap() async throws {
        let keyspace = RedisAnalysisFakeKeyspace(RedisAnalysisTesting.keys(12_000, prefix: "user:"))
        let session = keyspace.session()
        let report = try await RedisAnalysis.run(options: RedisAnalysisOptions(), session: session)
        #expect(report.keysSampled == 10_000)
        #expect(report.totalKeys == 12_000)
        #expect(report.nodes.first?.scanCalls == 5)
        #expect(report.nodes.first?.isComplete == false)
        let scans = session.sentLines.filter { $0.hasPrefix("SCAN") }
        #expect(scans.first == "SCAN 0 MATCH * COUNT 2000")
        #expect(scans.count == 5)
        #expect(report.extrapolationFactor == 1.2)

        let filtered = RedisAnalysisFakeKeyspace(RedisAnalysisTesting.keys(3_000, prefix: "user:") + RedisAnalysisTesting.keys(3_000, prefix: "cart:"))
        let filteredSession = filtered.session()
        let pattern = try await RedisAnalysis.run(options: RedisAnalysisOptions(pattern: Data("cart:*".utf8), sampleSize: 100), session: filteredSession)
        #expect(pattern.keysSampled == 100)
        #expect(pattern.topKeysByMemory.allSatisfy { $0.key.text.hasPrefix("cart:") })
        #expect(pattern.nodes.first?.scanCalls == 2, "a page of users finds no carts, so SCAN goes on")
        #expect(pattern.extrapolationFactor == nil, "a filtered sample says nothing about the keys left out")
    }

    @Test("A whole keyspace smaller than the sample is complete, each key counted once")
    func completeScan() async throws {
        var keys = RedisAnalysisTesting.keys(30, prefix: "k")
        keys.append(keys[0])
        let report = try await RedisAnalysis.run(options: RedisAnalysisOptions(), session: RedisAnalysisFakeKeyspace(keys).session())
        #expect(report.keysSampled == 30, "SCAN can return a key twice; it’s counted once")
        #expect(report.nodes.first?.isComplete == true)
    }

    @Test("Each key’s type, expiry, length and memory come from pipelines, by type, with JSON documents’ size from their root")
    func measuring() async throws {
        let keyspace = RedisAnalysisFakeKeyspace([
            RedisAnalysisFakeKey("greeting", .string, length: 5, memory: 56),
            RedisAnalysisFakeKey("user:1", .hash, length: 3, memory: 120, ttl: 90_000),
            RedisAnalysisFakeKey("queue", .list, length: 7, memory: 200),
            RedisAnalysisFakeKey("tags", .set, length: 4, memory: 180),
            RedisAnalysisFakeKey("board", .sortedSet, length: 2, memory: 150),
            RedisAnalysisFakeKey("events", .stream, length: 9, memory: 900),
            RedisAnalysisFakeKey("doc", .json, length: 2, memory: 300, jsonRoot: "object"),
            RedisAnalysisFakeKey("list-doc", .json, length: 6, memory: 400, jsonRoot: "array"),
            RedisAnalysisFakeKey("temps", .timeSeries, length: 1440, memory: 5000),
            RedisAnalysisFakeKey("vecs", .vectorSet, length: 12, memory: 800),
            RedisAnalysisFakeKey("bloom", .bloomFilter, length: 0, memory: 1000),
        ])
        let session = keyspace.session()
        let report = try await RedisAnalysis.run(options: RedisAnalysisOptions(), session: session)
        let keys = Dictionary(uniqueKeysWithValues: report.topKeysByMemory.map { ($0.key.text, $0) })
        #expect(report.keysSampled == 11)
        #expect(keys["greeting"]?.length == 5)
        #expect(keys["user:1"]?.ttl == 90_000)
        #expect(keys["doc"]?.length == 2)
        #expect(keys["list-doc"]?.length == 6)
        #expect(keys["temps"]?.length == 1440)
        #expect(keys["vecs"]?.length == 12)
        #expect(keys["bloom"]?.length == nil, "types without a length have none")
        #expect(report.totalMemory == 56 + 120 + 200 + 180 + 150 + 900 + 300 + 400 + 5000 + 800 + 1000)
        #expect(report.memoryMeasured)
        let lines = session.sentLines
        #expect(lines.contains("JSON.OBJLEN doc") && lines.contains("JSON.ARRLEN list-doc") && lines.contains("TS.INFO temps") && lines.contains("VCARD vecs"))
        #expect(lines.contains("MEMORY USAGE greeting SAMPLES 0"))
        #expect(!lines.contains { $0.hasPrefix("TFUNCTION") })
    }

    @Test("Collections over 50,000 elements are measured from 1,000 of them and counted as estimates: catches the server held up by a huge key")
    func hugeKeys() async throws {
        let keyspace = RedisAnalysisFakeKeyspace([
            RedisAnalysisFakeKey("huge", .hash, length: 50_001, memory: 9_000_000),
            RedisAnalysisFakeKey("edge", .list, length: 50_000, memory: 2_000_000),
            RedisAnalysisFakeKey("long-string", .string, length: 900_000, memory: 900_100),
        ])
        let session = keyspace.session()
        let report = try await RedisAnalysis.run(options: RedisAnalysisOptions(), session: session)
        #expect(session.sentLines.contains("MEMORY USAGE huge SAMPLES 1000"))
        #expect(session.sentLines.contains("MEMORY USAGE edge SAMPLES 0"))
        #expect(session.sentLines.contains("MEMORY USAGE long-string SAMPLES 0"), "a string’s size costs nothing to measure")
        #expect(report.estimatedMemoryKeys == 1)
        #expect(report.topKeysByMemory.first { $0.key.text == "huge" }?.memoryIsEstimate == true)
    }

    @Test("Keys gone since the scan are left out, and a server without MEMORY USAGE leaves memory unmeasured")
    func goneAndUnmeasured() async throws {
        var keyspace = RedisAnalysisFakeKeyspace(RedisAnalysisTesting.keys(3, prefix: "k"))
        keyspace.overrides["TYPE k1"] = .simple("none")
        let report = try await RedisAnalysis.run(options: RedisAnalysisOptions(), session: keyspace.session())
        #expect(report.keysSampled == 2)

        let old = RedisAnalysisFakeKeyspace(RedisAnalysisTesting.keys(3, prefix: "k")).session(server: .scripted(version: RedisVersion(3, 2, 0)))
        let unmeasured = try await RedisAnalysis.run(options: RedisAnalysisOptions(), session: old)
        #expect(!unmeasured.memoryMeasured)
        #expect(unmeasured.totalMemory == 0)
        #expect(!old.sentLines.contains { $0.hasPrefix("MEMORY") })

        var refused = RedisAnalysisFakeKeyspace(RedisAnalysisTesting.keys(2, prefix: "k"))
        refused.overrides["MEMORY USAGE k0 SAMPLES 0"] = .error(RedisError(message: "NOPERM no MEMORY"))
        refused.overrides["MEMORY USAGE k1 SAMPLES 0"] = .error(RedisError(message: "NOPERM no MEMORY"))
        #expect(try await RedisAnalysis.run(options: RedisAnalysisOptions(), session: refused.session()).memoryMeasured == false)
    }

    @Test("The type filter rides on SCAN from Redis 6.0, and is refused before it on older servers")
    func typeFilter() async throws {
        let keyspace = RedisAnalysisFakeKeyspace(RedisAnalysisTesting.keys(5, prefix: "s") + RedisAnalysisTesting.keys(5, prefix: "h", type: .hash))
        let session = keyspace.session()
        let report = try await RedisAnalysis.run(options: RedisAnalysisOptions(type: .hash), session: session)
        #expect(report.keysSampled == 5)
        #expect(report.types.map(\.type) == [.hash])
        #expect(session.sentLines.first { $0.hasPrefix("SCAN") } == "SCAN 0 MATCH * COUNT 2000 TYPE hash")
        let old = keyspace.session(server: .scripted(version: RedisVersion(5, 0, 14)))
        await #expect(throws: RedisAnalysisError.typeFilterNeedsRedis6) { _ = try await RedisAnalysis.run(options: RedisAnalysisOptions(type: .hash), session: old) }
        #expect(old.sent.isEmpty)
    }

    @Test("A cluster’s primaries are sampled at once, each node asked only about its own keys, and their totals added: catches replicas sampled or keys sent to the wrong node")
    func cluster() async throws {
        let keyspace = RedisAnalysisFakeKeyspace(byNode: [
            RedisToolsTesting.primary1: RedisAnalysisTesting.keys(10, prefix: "a", memory: 500),
            RedisToolsTesting.primary2: RedisAnalysisTesting.keys(20, prefix: "b", memory: 500),
            RedisToolsTesting.primary3: RedisAnalysisTesting.keys(30, prefix: "c", memory: 500),
        ])
        let session = keyspace.session(server: RedisToolsTesting.clusterServer, nodes: RedisToolsTesting.clusterNodes)
        let report = try await RedisAnalysis.run(options: RedisAnalysisOptions(database: 4), session: session)
        #expect(report.keysSampled == 60)
        #expect(report.totalKeys == 60)
        #expect(report.nodes.map(\.address) == RedisToolsTesting.primaries.map(\.address))
        #expect(report.nodes.map(\.keysSampled) == [10, 20, 30])
        #expect(!session.sent.contains { $0.node.map(RedisToolsTesting.replicas.contains) == true }, "replicas are never asked")
        #expect(session.sent.allSatisfy { $0.database == 0 }, "a cluster has only database 0")
        for sent in session.sent where sent.command.name == "TYPE" && sent.node != nil {
            let name = String(decoding: sent.command.arguments[1], as: UTF8.self)
            let expected = name.hasPrefix("a") ? RedisToolsTesting.primary1 : (name.hasPrefix("b") ? RedisToolsTesting.primary2 : RedisToolsTesting.primary3)
            #expect(sent.node == expected)
        }
        #expect(report.recommendations.isEmpty)
        #expect(session.sent.filter { $0.command.name == "ACL" }.compactMap(\.node) == [RedisToolsTesting.primary1], "ACL LIST goes to the first node only")
    }

    @Test("A node that fails is described in the report while the others count; when every node fails, the error is thrown")
    func failingNode() async throws {
        let keyspace = RedisAnalysisFakeKeyspace(byNode: [
            RedisToolsTesting.primary1: RedisAnalysisTesting.keys(10, prefix: "a"),
            RedisToolsTesting.primary2: RedisAnalysisTesting.keys(20, prefix: "b"),
            RedisToolsTesting.primary3: RedisAnalysisTesting.keys(30, prefix: "c"),
        ])
        let session = RedisToolsFailingSession(base: keyspace.session(server: RedisToolsTesting.clusterServer, nodes: RedisToolsTesting.clusterNodes),
                                               failing: [RedisToolsTesting.primary2])
        let report = try await RedisAnalysis.run(options: RedisAnalysisOptions(), session: session)
        #expect(report.keysSampled == 40)
        #expect(report.nodes[1].problem != nil)
        #expect(report.totalKeys == nil, "a node’s key count is unknown")
        let everyNode = RedisToolsFailingSession(base: keyspace.session(server: RedisToolsTesting.clusterServer, nodes: RedisToolsTesting.clusterNodes))
        await #expect(throws: DatabaseError.self) { _ = try await RedisAnalysis.run(options: RedisAnalysisOptions(), session: everyNode) }
    }

    @Test("Progress goes node by node through counting, scanning, measuring and reviewing to finished")
    func progress() async throws {
        let snapshots = LockedValue<[RedisAnalysisProgress]>([])
        let keyspace = RedisAnalysisFakeKeyspace(RedisAnalysisTesting.keys(1_200, prefix: "k"))
        _ = try await RedisAnalysis.run(options: RedisAnalysisOptions(), session: keyspace.session()) { progress in
            snapshots.withLock { $0.append(progress) }
        }
        let all = snapshots.value
        let phases = all.compactMap { $0.nodes.first?.phase }
        #expect(phases.first == .waiting)
        #expect(phases.last == .finished)
        for phase in [RedisAnalysisProgress.Phase.counting, .scanning, .measuring, .reviewing] { #expect(phases.contains(phase)) }
        #expect(all.last?.fraction == 1)
        #expect(all.last?.keysMeasured == 1_200)
        let fractions = all.map(\.fraction)
        #expect(zip(fractions, fractions.dropFirst()).allSatisfy { $0 <= $1 + 1e-9 }, "progress never goes back")
    }

    @Test("Cancelling stops the analysis with CancellationError: catches an analysis that can’t be stopped")
    func cancellation() async throws {
        let keyspace = RedisAnalysisFakeKeyspace(RedisAnalysisTesting.keys(5_000, prefix: "k"))
        let session = keyspace.session()
        await #expect(throws: CancellationError.self) {
            _ = try await RedisAnalysis.run(options: RedisAnalysisOptions(), session: session) { progress in
                if progress.nodes.first?.phase == .scanning { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        #expect(!session.sentLines.contains { $0.hasPrefix("MEMORY") })
    }

    @Test("The tips get INFO, search indexes, the user list, the encoding limits of the types sampled, and sorted sets checked for timestamps and hand-built indexes")
    func evidence() async throws {
        var keyspace = RedisAnalysisFakeKeyspace([
            RedisAnalysisFakeKey("events", .sortedSet, length: 10, firstMember: "e1", firstScore: "1700000000000"),
            RedisAnalysisFakeKey("by-age", .sortedSet, length: 10, firstMember: "user:1", firstScore: "3"),
            RedisAnalysisFakeKey("user:1", .hash, length: 3),
            RedisAnalysisFakeKey("tags", .set, length: 600),
        ])
        keyspace.searchIndexes = .error(RedisError(message: "ERR unknown command 'FT._LIST'"))
        let session = keyspace.session()
        let evidence = await RedisAnalysis.evidence(for: try await RedisAnalysis.run(options: RedisAnalysisOptions(), session: session).topKeysByLength,
                                                    isFirst: true, node: RedisNode(host: "127.0.0.1", port: 6379), database: 0, session: session)
        #expect(evidence.searchIndexCount == nil)
        #expect(evidence.aclRules == ["user default on #abc ~* &* +@all"])
        #expect(evidence.setMaxIntsetEntries == 512)
        #expect(evidence.hashMaxEntries == 128)
        #expect(evidence.sortedSetMaxEntries == 128)
        #expect(evidence.timestampSortedSet == Data("events".utf8))
        #expect(evidence.indexSortedSet == Data("by-age".utf8))
        #expect(session.sentLines.contains("CONFIG GET hash-max-listpack-entries"))

        let report = try await RedisAnalysis.run(options: RedisAnalysisOptions(), session: keyspace.session())
        #expect(Set(report.recommendations.map(\.rule)) == [.timeSeries, .searchIndexes, .setIntsetEncoding])
        #expect(report.nodes.first?.searchIndexes == nil, "FT._LIST failed")
        let indexed = try await RedisAnalysis.run(options: RedisAnalysisOptions(), session: RedisAnalysisFakeKeyspace(RedisAnalysisTesting.keys(2, prefix: "k")).session())
        #expect(indexed.nodes.first?.searchIndexes == 1, "the report keeps what FT._LIST said, which the search tips go by")

        let old = keyspace.session(server: .scripted(version: RedisVersion(6, 2, 24)))
        _ = try await RedisAnalysis.run(options: RedisAnalysisOptions(), session: old)
        #expect(old.sentLines.contains("CONFIG GET hash-max-ziplist-entries") && old.sentLines.contains("CONFIG GET zset-max-ziplist-entries"))
        let onlyStrings = RedisAnalysisFakeKeyspace(RedisAnalysisTesting.keys(3, prefix: "s")).session()
        _ = try await RedisAnalysis.run(options: RedisAnalysisOptions(), session: onlyStrings)
        #expect(!onlyStrings.sentLines.contains { $0.hasPrefix("CONFIG") }, "limits are asked only for types sampled")
    }

    @Test("Options for a connection take its first key delimiter and its database")
    func options() {
        var profile = RedisProfile(database: 5)
        profile.keyDelimiters = ["/", ":"]
        let options = RedisAnalysisOptions(profile: profile)
        #expect(options.delimiter == "/" && options.database == 5 && options.sampleSize == 10_000)
        #expect(RedisAnalysisOptions(profile: profile, database: 2).database == 2)
        #expect(RedisAnalysisOptions(sampleSize: 0).sampleSize == 1)
    }
}
