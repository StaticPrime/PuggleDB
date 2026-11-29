import Foundation
import Testing
@testable import PuggleDBKit

/// Live search tests against the server in `PUGGLEDB_LIVE_REDIS_URI` (a Redis 8, which has search and JSON built in).
/// Search indexes only exist in database 0, so these suites can’t use the scratch databases the other Redis suites
/// use. Instead each run gets a namespace of its own in database 0 (`pdbtest1a2b3c:`): it writes only keys and
/// indexes under it, and drops those indexes (with their documents) and deletes those keys when it ends. Runs take
/// turns, so they never see each other’s indexes.
enum RedisSearchLive {
    /// Both protocols: sessions negotiate RESP3 on Redis 8 unless told otherwise.
    static let protocols: [RedisProtocolPreference] = [.resp3, .resp2]

    /// A session to the live server in database 0, speaking the protocol asked for.
    static func session(_ preference: RedisProtocolPreference) async throws -> any RedisSession {
        guard let uri = RedisLive.uri else { throw DatabaseError.configuration(message: "PUGGLEDB_LIVE_REDIS_URI isn't set.") }
        var (profile, password) = try RedisConnectionString.parse(uri)
        profile.database = 0
        profile.protocolPreference = preference
        return try await RedisClientConnector(appVersion: "test").connect(RedisConnectionRequest(profile: profile, secrets: ConnectionSecrets(password: password)))
    }

    /// Runs `body` with a session and a namespace of its own, then cleans up everything under the namespace.
    static func withNamespace(_ preference: RedisProtocolPreference, _ body: (any RedisSession, String) async throws -> Void) async throws {
        await RedisSearchLiveTurns.shared.take()
        let namespace = "pdbtest" + String(UUID().uuidString.prefix(6)).lowercased() + ":"
        let session: any RedisSession
        do {
            session = try await self.session(preference)
        } catch {
            await RedisSearchLiveTurns.shared.give()
            throw error
        }
        do {
            try await body(session, namespace)
        } catch {
            await cleanUp(namespace, session: session)
            await session.disconnect()
            await RedisSearchLiveTurns.shared.give()
            throw error
        }
        await cleanUp(namespace, session: session)
        await session.disconnect()
        await RedisSearchLiveTurns.shared.give()
    }

    /// Drops the namespace’s indexes with their documents and deletes its other keys.
    static func cleanUp(_ namespace: String, session: any RedisSession) async {
        for name in (try? await RedisIndexes.names(session: session)) ?? [] where name.hasPrefix(namespace) {
            _ = try? await RedisIndexes.drop(name, deletingDocuments: true, session: session)
        }
        var cursor = "0"
        repeat {
            guard let reply = try? await session.send(RedisCommand("SCAN", RedisArgument(cursor), "MATCH", RedisArgument(RedisSearchSyntax.scanPattern(forPrefix: namespace)),
                                                                   "COUNT", "1000"), database: 0),
                  let parts = reply.elements, parts.count == 2 else { return }
            cursor = parts[0].string ?? "0"
            let keys = (parts[1].elements ?? []).compactMap(\.data)
            if !keys.isEmpty { _ = try? await session.pipeline(keys.map { RedisCommand("DEL", RedisArgument($0)) }, database: 0) }
        } while cursor != "0"
    }

    /// Waits (up to 10 seconds) until an index has finished indexing and holds `documents` documents, and returns its
    /// info.
    @discardableResult
    static func waitForIndex(_ name: String, documents: Int64, session: any RedisSession) async throws -> RedisIndexInfo {
        var info = try await RedisIndexes.info(name, session: session)
        var waited = 0
        while (info.isIndexing || info.documentCount != documents) && waited < 100 {
            try await Task.sleep(for: .milliseconds(100))
            waited += 1
            info = try await RedisIndexes.info(name, session: session)
        }
        return info
    }

    /// Loads both sample datasets under a namespace and waits for their indexes.
    static func loadSamples(_ namespace: String, session: any RedisSession) async throws {
        for dataset in RedisSearchSampleData.datasets {
            let load = try await RedisSearchSampleData.load(dataset, namespace: namespace, session: session)
            try await waitForIndex(load.index, documents: Int64(load.keyCount), session: session)
        }
    }
}

/// Live search runs take turns, one at a time in this process.
actor RedisSearchLiveTurns {
    static let shared = RedisSearchLiveTurns()
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func take() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func give() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }
}
