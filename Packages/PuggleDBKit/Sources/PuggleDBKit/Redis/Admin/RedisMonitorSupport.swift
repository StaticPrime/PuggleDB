import Foundation

/// Why one server of several couldn’t do its part: a cluster node that refused a command or didn’t answer, while the
/// others did.
public struct RedisMonitorNodeProblem: Hashable, Sendable, Identifiable {
    /// The server.
    public var node: RedisNode
    /// What went wrong, as a sentence.
    public var message: String
    /// The server’s error, when it answered with one (`NOPERM`, `ERR unknown command`…); nil when it couldn’t be
    /// reached.
    public var error: RedisError?

    public var id: String { node.id }

    public init(node: RedisNode, message: String, error: RedisError? = nil) {
        self.node = node
        self.message = message
        self.error = error
    }

    /// Whether the server said the user isn’t allowed to run the command.
    public var isPermissionDenied: Bool { error?.code == "NOPERM" }
}

/// What the server tools share: which nodes to ask, asking them all at once, refusing changes on read-only
/// connections, and reading replies.
enum RedisMonitorSupport {
    // MARK: Nodes

    /// Every data server of a cluster, replicas included; else the one server (a Sentinel connection’s primary).
    static func everyNode(of session: any RedisSession) async -> [RedisNode] {
        let topology = await session.topology
        if topology.isCluster { return topology.nodes }
        return Array(topology.primaries.prefix(1))
    }

    /// The servers keys live on: a cluster’s primaries, else the one server.
    static func primaries(of session: any RedisSession) async -> [RedisNode] {
        let topology = await session.topology
        if topology.isCluster { return topology.primaries }
        return Array(topology.primaries.prefix(1))
    }

    /// The logical database to send a command in: always 0 in a cluster, which has no other.
    static func database(_ requested: Int, for session: any RedisSession) async -> Int {
        await session.topology.isCluster ? 0 : requested
    }

    /// Runs `body` for each node at once and returns each node’s outcome, in the nodes’ order. Cancelling the caller
    /// cancels them all.
    static func eachNode<T: Sendable>(_ nodes: [RedisNode],
                                      _ body: @escaping @Sendable (RedisNode) async throws -> T) async -> [(node: RedisNode, result: Result<T, any Error>)] {
        await withTaskGroup(of: (Int, Result<T, any Error>).self) { group in
            for (index, node) in nodes.enumerated() {
                group.addTask {
                    do { return (index, .success(try await body(node))) } catch { return (index, .failure(error)) }
                }
            }
            var results = [Result<T, any Error>?](repeating: nil, count: nodes.count)
            for await (index, result) in group { results[index] = result }
            return zip(nodes, results).map { ($0, $1 ?? .failure(CancellationError())) }
        }
    }

    /// Splits outcomes into values and problems. When every node failed, the first failure is thrown instead, so a
    /// single server’s refusal reads as the error it is; a cancellation is always rethrown.
    static func gather<T: Sendable>(_ outcomes: [(node: RedisNode, result: Result<T, any Error>)]) throws -> (values: [(RedisNode, T)], problems: [RedisMonitorNodeProblem]) {
        var values: [(RedisNode, T)] = []
        var problems: [RedisMonitorNodeProblem] = []
        var firstError: (any Error)?
        for (node, result) in outcomes {
            switch result {
            case .success(let value): values.append((node, value))
            case .failure(let error):
                if error is CancellationError { throw error }
                firstError = firstError ?? error
                problems.append(problem(on: node, error))
            }
        }
        if values.isEmpty, let firstError { throw firstError }
        return (values, problems)
    }

    static func problem(on node: RedisNode, _ error: any Error) -> RedisMonitorNodeProblem {
        RedisMonitorNodeProblem(node: node, message: describe(error), error: error as? RedisError)
    }

    /// An error as a sentence: the server’s own words for its errors.
    static func describe(_ error: any Error) -> String {
        if let error = error as? RedisError { return error.message }
        if let error = error as? LocalizedError, let description = error.errorDescription { return description }
        return error.localizedDescription
    }

    // MARK: Changes

    /// Throws `DatabaseError.readOnly` on a read-only connection, before anything is sent.
    static func requireWritable(_ session: any RedisSession) throws {
        if session.profile.isReadOnly { throw DatabaseError.readOnly }
    }

    // MARK: Replies

    /// A text reply: a bulk string, a status, or a verbatim string (RESP3 sends INFO and CLIENT LIST as those).
    static func text(_ value: RedisValue) -> String? {
        switch value {
        case .bulk, .simple, .verbatim: value.string
        default: nil
        }
    }

    /// A `CONFIG GET` reply as name-value pairs: a flat array in RESP2, a map in RESP3.
    static func configPairs(_ value: RedisValue) -> [(name: String, value: String)] {
        guard let pairs = value.pairs else { return [] }
        return pairs.compactMap { pair in
            guard let name = pair.key.string else { return nil }
            return (name, pair.value.string ?? "")
        }
    }
}
