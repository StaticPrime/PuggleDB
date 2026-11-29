import Foundation
import Testing
@testable import PuggleDBKit

/// Bulk delete: every primary at once, batches of UNLINK, progress, stopping after the batch in flight, per-key
/// failures, the preview, estimates and refusals.
@Suite("Redis bulk delete", .timeLimit(.minutes(1)))
struct RedisBulkDeleteTests {
    private func keys(_ count: Int, prefix: String, type: String = "string") -> [(String, String)] {
        (0..<count).map { ("\(prefix)\($0)", type) }
    }

    @Test("It deletes every matching key on every primary and leaves the rest: catches a cluster’s other primaries left untouched")
    func deletesAcrossPrimaries() async throws {
        let keyspace = FakeKeyspace(nodes: RedisTestCluster.nodes, keys: keys(3_000, prefix: "temp:") + keys(500, prefix: "keep:"))
        let session = keyspace.session(server: .scripted(mode: .cluster))
        let progress = RedisKeysRecorder<RedisBulkDeleteProgress>()
        let summary = try await RedisBulkDelete(filter: RedisKeyFilter(pattern: "temp:*")).run(session: session, database: 0) { progress.append($0) }
        #expect(summary.outcome == .completed)
        #expect(summary.deleted == 3_000)
        #expect(summary.matched == 3_000)
        #expect(summary.failed == 0 && summary.missing == 0)
        #expect(summary.scanned == 3_500)
        #expect(summary.total == 3_500)
        #expect(keyspace.remaining.count == 500)
        #expect(keyspace.remaining.allSatisfy { $0.hasPrefix("keep:") })
        #expect(summary.servers.map(\.address) == RedisTestCluster.primaries.map(\.address))
        #expect(summary.servers.allSatisfy { $0.isFinished })
        #expect(progress.values.last?.fraction == 1)
        #expect(!session.sent.contains { $0.node == RedisTestCluster.replica })
        #expect(session.sentLines.contains("SCAN 0 MATCH temp:* COUNT 10000"))
        #expect(session.sent.filter { $0.command.name == "UNLINK" }.allSatisfy { $0.node == keyspace.node(for: $0.command.arguments[1]) })
    }

    @Test("A type filter goes to SCAN TYPE, or before Redis 6.0 to a TYPE pipeline, and old servers delete with DEL: catches strings deleted by a hash filter")
    func typesAndOldServers() async throws {
        let keyspace = FakeKeyspace(keys: keys(40, prefix: "a:") + keys(10, prefix: "a:h", type: "hash"))
        let modern = keyspace.session()
        let summary = try await RedisBulkDelete(filter: RedisKeyFilter(pattern: "a:*", type: .hash)).run(session: modern, database: 0)
        #expect(summary.deleted == 10)
        #expect(modern.sentLines.contains("SCAN 0 MATCH a:* COUNT 10000 TYPE hash"))

        let oldKeyspace = FakeKeyspace(keys: keys(40, prefix: "a:") + keys(10, prefix: "a:h", type: "hash"))
        let old = oldKeyspace.session(server: .scripted(version: RedisVersion(3, 2, 12)))
        let oldSummary = try await RedisBulkDelete(filter: RedisKeyFilter(pattern: "a:*", type: .hash)).run(session: old, database: 0)
        #expect(oldSummary.deleted == 10)
        #expect(oldKeyspace.remaining.count == 40)
        #expect(old.sentLines.contains("SCAN 0 MATCH a:* COUNT 10000"))
        #expect(old.sent.filter { $0.command.name == "TYPE" }.count == 50)
        #expect(old.sent.contains { $0.command.name == "DEL" } && !old.sent.contains { $0.command.name == "UNLINK" })
    }

    @Test("Each batch’s deleted keys are handed over as it finishes: catches a report or key list that never learns what went")
    func batches() async throws {
        let keyspace = FakeKeyspace(keys: keys(25_000, prefix: "x:"))
        let batches = RedisKeysRecorder<RedisBulkDeleteBatch>()
        let summary = try await RedisBulkDelete(filter: RedisKeyFilter(pattern: "x:*")).run(session: keyspace.session(), database: 0,
                                                                                            batch: { batches.append($0) })
        #expect(summary.deleted == 25_000)
        #expect(batches.values.count == 3)
        #expect(batches.values.map(\.deleted.count) == [10_000, 10_000, 5_000])
        #expect(Set(batches.values.flatMap(\.deleted)).count == 25_000)
    }

    @Test("Keys the server refuses are collected while the rest are deleted, up to 1,000 kept: catches one refusal ending the whole run")
    func failures() async throws {
        let keyspace = FakeKeyspace(keys: keys(1_200, prefix: "locked:") + keys(300, prefix: "free:"))
        keyspace.deleteRefusal = { key in
            key.starts(with: Data("locked:".utf8)) ? "NOPERM this user has no permissions to access one of the keys used as arguments" : nil
        }
        let summary = try await RedisBulkDelete(filter: .all).run(session: keyspace.session(), database: 0)
        #expect(summary.outcome == .completed)
        #expect(summary.deleted == 300)
        #expect(summary.failed == 1_200)
        #expect(summary.failures.count == RedisBulkDeleteSummary.maximumFailures)
        #expect(summary.failures.first?.message.hasPrefix("NOPERM") == true)
    }

    @Test("Stopping lets the batch in flight finish, so the summary says exactly what was deleted: catches a stop that loses track of deletions")
    func stopping() async throws {
        let keyspace = FakeKeyspace(keys: keys(25_000, prefix: "x:"))
        let stop = TransferStopSignal()
        let scans = LockedValue(0)
        keyspace.beforeScan = { _ in
            if scans.withLock({ $0 += 1; return $0 }) == 2 { stop.stop() }
        }
        let summary = try await RedisBulkDelete(filter: .all).run(session: keyspace.session(), database: 0, stop: stop)
        #expect(summary.outcome == .stopped)
        #expect(summary.deleted == 20_000)
        #expect(keyspace.remaining.count == 5_000)
        #expect(summary.servers.first?.isFinished == false)
    }

    @Test("Cancelling the task stops it the same way, after the batch in flight: catches a cancel that abandons a half-sent batch")
    func cancelling() async throws {
        let keyspace = FakeKeyspace(keys: keys(25_000, prefix: "x:"))
        let holder = LockedValue<Task<RedisBulkDeleteSummary, any Error>?>(nil)
        let scans = LockedValue(0)
        keyspace.beforeScan = { _ in
            if scans.withLock({ $0 += 1; return $0 }) == 2 { holder.value?.cancel() }
        }
        let session = keyspace.session()
        let task = Task { try await RedisBulkDelete(filter: .all).run(session: session, database: 0) }
        holder.set(task)
        let summary = try await task.value
        #expect(summary.outcome == .stopped)
        #expect(summary.deleted == 20_000)
        #expect(keyspace.remaining.count == 5_000)
    }

    @Test("A server whose part fails is reported while the others finish: catches one primary’s refusal hiding what the others deleted")
    func serverFailure() async throws {
        let keyspace = FakeKeyspace(nodes: RedisTestCluster.primaries, keys: keys(300, prefix: "k"))
        let failing = RedisTestCluster.second
        let session = ScriptedRedisSession(server: .scripted(mode: .cluster), nodes: RedisTestCluster.primaries) { command, database, node in
            if node == failing, command.name == "SCAN" { return .error(RedisError(message: "NOPERM this user has no permissions to run the 'scan' command")) }
            return keyspace.respond(command, database: database, node: node)
        }
        let summary = try await RedisBulkDelete(filter: .all).run(session: session, database: 0)
        #expect(summary.outcome == .failed("NOPERM this user has no permissions to run the 'scan' command"))
        #expect(summary.deleted == 300 - keyspace.remaining(on: failing))
        #expect(summary.servers.first { $0.address == failing.address }?.error != nil)
        #expect(keyspace.remaining.count == keyspace.remaining(on: failing))
    }

    @Test("The preview counts matching keys on every primary without deleting any: catches a preview that deletes")
    func preview() async throws {
        let keyspace = FakeKeyspace(nodes: RedisTestCluster.primaries, keys: keys(700, prefix: "a:") + keys(300, prefix: "b:"))
        let session = keyspace.session(server: .scripted(mode: .cluster))
        let preview = try await RedisBulkDelete(filter: RedisKeyFilter(pattern: "a:*")).preview(session: session, database: 0)
        #expect(preview.matched == 700)
        #expect(preview.scanned == 1_000)
        #expect(preview.total == 1_000)
        #expect(preview.isComplete)
        #expect(keyspace.remaining.count == 1_000)
        #expect(keyspace.deletions == 0)

        let big = FakeKeyspace(keys: keys(25_000, prefix: "a:"))
        let stop = TransferStopSignal()
        big.beforeScan = { _ in stop.stop() }
        let stopped = try await RedisBulkDelete(filter: .all).preview(session: big.session(), database: 0, stop: stop)
        #expect(!stopped.isComplete)
        #expect(stopped.matched == 10_000)
    }

    @Test("The estimate is exact once the key list’s scan has finished and extrapolated before: catches an estimate of 500 for a database of millions")
    func estimates() {
        var state = RedisScanState(filter: RedisKeyFilter(pattern: "a:*"))
        #expect(RedisBulkDelete.estimate(from: state) == nil)
        state.cursor = RedisScanCursor(positions: ["127.0.0.1:6379": "500"], hasStarted: true)
        state.scanned = 10_000
        state.total = 1_000_000
        state.found = 40
        #expect(RedisBulkDelete.estimate(from: state) == RedisBulkDeleteEstimate(keys: 4_000, isApproximate: true))
        #expect(RedisBulkDelete.estimate(matching: 5, in: state) == RedisBulkDeleteEstimate(keys: 500, isApproximate: true))
        state.found = 0
        #expect(RedisBulkDelete.estimate(from: state) == nil)
        state.cursor = .finished
        state.found = 12
        #expect(RedisBulkDelete.estimate(from: state) == RedisBulkDeleteEstimate(keys: 12, isApproximate: false))
    }

    @Test("A read-only connection refuses before anything is sent, and Production asks for the name typed: catches a bulk delete on a read-only connection")
    func refusalsAndConfirmation() async throws {
        let keyspace = FakeKeyspace(keys: keys(5, prefix: "a"))
        let session = keyspace.session(profile: RedisKeysFixtures.readOnlyProfile)
        await #expect(throws: DatabaseError.readOnly) { try await RedisBulkDelete(filter: .all).run(session: session, database: 0) }
        #expect(session.sent.isEmpty)
        var profile = RedisProfile(name: "Orders cache", hosts: [RedisHost(host: "cache.example.com")])
        #expect(!RedisBulkDelete.needsTypedConfirmation(for: profile))
        profile.environment = .production
        #expect(RedisBulkDelete.needsTypedConfirmation(for: profile))
        #expect(RedisBulkDelete.confirmationText(for: profile) == "Orders cache")
        profile.name = " "
        #expect(RedisBulkDelete.confirmationText(for: profile) == "cache.example.com:6379")
        #expect(RedisBulkDelete(filter: .all).deletesEveryKey)
        #expect(!RedisBulkDelete(filter: RedisKeyFilter(type: .hash)).deletesEveryKey)
    }
}
