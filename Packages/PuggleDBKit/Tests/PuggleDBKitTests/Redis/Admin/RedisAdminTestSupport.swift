import Foundation
import Testing
@testable import PuggleDBKit

// Shared by the server tools’ suites (metrics, Slow Log, Profiler, Pub/Sub, Cluster Details, clients, settings, and
// Database Analysis).

enum RedisToolsTesting {
    // MARK: The captured cluster

    /// The Redis 8.12 cluster the fixtures were captured from: three primaries, each with a replica.
    static let primary1 = RedisNode(host: "172.18.0.6", port: 6379, role: .primary, nodeID: "04c59b516db51a6d9f3cb33d0a25a25d708a0b00", slots: [0...5460])
    static let primary2 = RedisNode(host: "172.18.0.7", port: 6379, role: .primary, nodeID: "d01618d86ccb328156ed2f9ec1cb793de1c2c8ba", slots: [5461...10922])
    static let primary3 = RedisNode(host: "172.18.0.8", port: 6379, role: .primary, nodeID: "d10aa59f0cd2b466a4965b8544bc4937f69bd53c", slots: [10923...16383])
    static let replica4 = RedisNode(host: "172.18.0.9", port: 6379, role: .replica, nodeID: "fee2c0fcf4e468d61c2d61cebb370ff0231cfe64",
                                    primaryID: "d10aa59f0cd2b466a4965b8544bc4937f69bd53c")
    static let replica5 = RedisNode(host: "172.18.0.10", port: 6379, role: .replica, nodeID: "a5ff74a011a9831d0b1eb9b0cdef4ec3d973ae61",
                                    primaryID: "04c59b516db51a6d9f3cb33d0a25a25d708a0b00")
    static let replica6 = RedisNode(host: "172.18.0.11", port: 6379, role: .replica, nodeID: "43c1a0b2ab6625ad03b7f87f80be64a1336da159",
                                    primaryID: "d01618d86ccb328156ed2f9ec1cb793de1c2c8ba")

    /// Every node, in the order of the fixtures’ node numbers.
    static let clusterNodes = [primary1, primary2, primary3, replica4, replica5, replica6]
    static let primaries = [primary1, primary2, primary3]
    static let replicas = [replica4, replica5, replica6]

    /// Each node’s captured INFO, by address.
    static let clusterInfo: [String: RedisValue] = [
        primary1.address: RedisToolsFixtures.cluster8InfoNode1, primary2.address: RedisToolsFixtures.cluster8InfoNode2,
        primary3.address: RedisToolsFixtures.cluster8InfoNode3, replica4.address: RedisToolsFixtures.cluster8InfoNode4,
        replica5.address: RedisToolsFixtures.cluster8InfoNode5, replica6.address: RedisToolsFixtures.cluster8InfoNode6,
    ]

    /// Each node’s captured DBSIZE, by address.
    static let clusterDatabaseSizes: [String: RedisValue] = [
        primary1.address: RedisToolsFixtures.cluster8DBSizeNode1, primary2.address: RedisToolsFixtures.cluster8DBSizeNode2,
        primary3.address: RedisToolsFixtures.cluster8DBSizeNode3, replica4.address: RedisToolsFixtures.cluster8DBSizeNode4,
        replica5.address: RedisToolsFixtures.cluster8DBSizeNode5, replica6.address: RedisToolsFixtures.cluster8DBSizeNode6,
    ]

    /// The server a cluster session reports.
    static let clusterServer = RedisServerInfo.scripted(version: RedisVersion(8, 12, 0), mode: .cluster)

    /// A session to the captured cluster, answered by `respond`.
    static func clusterSession(profile: RedisProfile = RedisProfile(), server: RedisServerInfo = clusterServer, nodes: [RedisNode] = clusterNodes,
                               respond: @escaping ScriptedRedisSession.Responder) -> ScriptedRedisSession {
        ScriptedRedisSession(profile: profile, server: server, nodes: nodes, respond: respond)
    }

    /// A standalone session answered by `respond`.
    static func standalone(profile: RedisProfile = RedisProfile(), server: RedisServerInfo = .scripted(version: RedisVersion(8, 12, 0)),
                           respond: @escaping ScriptedRedisSession.Responder) -> ScriptedRedisSession {
        ScriptedRedisSession(profile: profile, server: server, respond: respond)
    }

    /// A read-only profile.
    static var readOnlyProfile: RedisProfile {
        var profile = RedisProfile()
        profile.isReadOnly = true
        return profile
    }

    /// The error a scripted session gives for a command it wasn’t told about.
    static func unscripted(_ command: RedisCommand) -> RedisValue {
        .error(RedisError(message: "ERR not scripted: \(command.description)"))
    }

    /// INFO text with fields changed (or added to the first section when missing), for readings a moment apart.
    static func info(_ value: RedisValue, changing fields: [String: String]) -> RedisValue {
        var text = value.string ?? ""
        for (name, newValue) in fields {
            let lines = text.components(separatedBy: "\r\n")
            if lines.contains(where: { $0.hasPrefix(name + ":") }) {
                text = lines.map { $0.hasPrefix(name + ":") ? "\(name):\(newValue)" : $0 }.joined(separator: "\r\n")
            } else {
                text = text.replacingOccurrences(of: "# Server\r\n", with: "# Server\r\n\(name):\(newValue)\r\n")
            }
        }
        return .bulk(text)
    }

    /// INFO text with a field taken out.
    static func info(_ value: RedisValue, removing field: String) -> RedisValue {
        let lines = (value.string ?? "").components(separatedBy: "\r\n").filter { !$0.hasPrefix(field + ":") }
        return .bulk(lines.joined(separator: "\r\n"))
    }

    // MARK: Waiting

    /// Waits until `condition` holds, checking every 5 ms, for up to `seconds`; records an issue when it never does.
    @discardableResult
    static func eventually(within seconds: Double = 10, _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation,
                           _ condition: @Sendable () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record(comment ?? "The condition never held.", sourceLocation: sourceLocation)
        return false
    }

    /// The connection a scripted session opened `index`th, once it has.
    static func connection(_ session: ScriptedRedisSession, _ index: Int = 0) async -> ScriptedRedisConnection? {
        await eventually { session.openedConnections.count > index }
        let connections = session.openedConnections
        return connections.count > index ? connections[index] : nil
    }

    /// Text as a key name or channel, in bytes.
    static func data(_ text: String) -> Data { Data(text.utf8) }
}

/// A clock for the metrics sampler that moves only when told.
final class RedisToolsClock: Sendable {
    private let state: LockedValue<ContinuousClock.Instant>

    init() {
        state = LockedValue(ContinuousClock.now)
    }

    var now: ContinuousClock.Instant { state.value }

    func advance(by duration: Duration) {
        state.withLock { $0 = $0.advanced(by: duration) }
    }
}
