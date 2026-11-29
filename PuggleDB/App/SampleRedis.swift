#if DEBUG
import Foundation
import PuggleDBKit

/// The sample Redis for the main self-test and Redis windows' screenshots (`-DBWindowKind redis -DBConnect …`):
/// PuggleDBKit's in-memory Redis holding the pet shop's cache, shared by every sample connection. A connection to port 1
/// fails the way an unreachable server's does, so checks and screenshots can show a connection that can't connect.
nonisolated enum SampleRedis {
    /// The in-memory server every sample connection talks to.
    static let server = RedisSampleData.makeServer()

    /// The connector sample runs use.
    static let connector: any RedisConnector = SampleRedisConnector(sample: RedisSampleConnector(server: server))

    /// What connecting to port 1 says.
    static let unreachableMessage = "Couldn’t connect to 127.0.0.1:1: the server refused the connection."
}

/// The in-memory sample, except for connections to port 1, which fail as a refused connection does.
nonisolated private struct SampleRedisConnector: RedisConnector {
    let sample: RedisSampleConnector

    func test(_ request: RedisConnectionRequest, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws -> RedisTestResult {
        try refuseUnreachable(request)
        return try await sample.test(request, progress: progress)
    }

    func connect(_ request: RedisConnectionRequest) async throws -> any RedisSession {
        try refuseUnreachable(request)
        return try await sample.connect(request)
    }

    func sentinelGroups(_ request: RedisConnectionRequest) async throws -> [RedisSentinelGroup] {
        try refuseUnreachable(request)
        return try await sample.sentinelGroups(request)
    }

    private func refuseUnreachable(_ request: RedisConnectionRequest) throws {
        if request.profile.hosts.first?.port == 1 { throw DatabaseError.connection(message: SampleRedis.unreachableMessage) }
    }
}
#endif
