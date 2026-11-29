import Foundation

/// Where the Mac reaches the servers a cluster or the sentinels announce.
///
/// Nodes announce the addresses they know themselves by, which needn't be reachable from the Mac: a container's IP
/// address, or a private address behind an SSH server. Each node is tried at the address it announces first; when
/// that host doesn't resolve or doesn't connect, at the host the session reached first (the profile's host that
/// answered, or the sentinel that did) with the port the node announces. Whichever works is remembered for the node,
/// and once a node needed the second way, the others try it first. Through an SSH tunnel the same rule applies, with
/// both addresses reached from the SSH server.
///
/// A node announced without a host of its own is reached at the fallback host.
final class RedisClientAddressMap: Sendable {
    /// How long the announced address gets before the fallback is tried, when there is one.
    static let firstTry = Duration.seconds(3)

    private let state = LockedValue(State())

    private struct State: Sendable {
        var fallbackHost: String?
        /// The host that worked, by announced address.
        var reached: [String: String] = [:]
        /// A node needed the fallback, so the others try it first.
        var prefersFallback = false
    }

    /// A map with no fallback yet: every node is reached at the address it announces.
    init() {}

    /// Sets the host announced addresses fall back to.
    func setFallbackHost(_ host: String) {
        state.withLock { $0.fallbackHost = host }
    }

    /// The host announced addresses fall back to, once set.
    var fallbackHost: String? { state.value.fallbackHost }

    /// The hosts to try for `node`, in order, each with how long it gets.
    func targets(for node: RedisNode, connectTimeout: Duration) -> [(host: String, timeout: Duration)] {
        state.withLock { state in
            if let host = state.reached[node.address] { return [(host, connectTimeout)] }
            guard let fallback = state.fallbackHost, !fallback.isEmpty, fallback.caseInsensitiveCompare(node.host) != .orderedSame else {
                return [(node.host, connectTimeout)]
            }
            let short = min(Self.firstTry, connectTimeout)
            return state.prefersFallback ? [(fallback, short), (node.host, connectTimeout)] : [(node.host, short), (fallback, connectTimeout)]
        }
    }

    /// Remembers where `node` was reached.
    func record(_ node: RedisNode, reachedAt host: String) {
        state.withLock { state in
            state.reached[node.address] = host
            if host.caseInsensitiveCompare(node.host) != .orderedSame { state.prefersFallback = true }
        }
    }

    /// Where `node` was reached, when it was through the fallback.
    func reached(_ node: RedisNode) -> String? {
        state.value.reached[node.address]
    }
}
