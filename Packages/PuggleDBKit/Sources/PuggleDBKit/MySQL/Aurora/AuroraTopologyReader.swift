import Foundation

/// Reads which Aurora instance a connection reached and the cluster’s topology: `@@aurora_version`,
/// `@@aurora_server_id`, `@@innodb_read_only`, and `information_schema.replica_host_status` (rows updated in the last
/// five minutes, and the writer’s).
public struct AuroraTopologyReader: Sendable {
    public init() {}

    /// The instance and topology, or nil on a server that isn’t Aurora (`SHOW VARIABLES LIKE 'aurora_version'` finds no
    /// row there), without an error. Throws the server’s error for anything else that fails.
    public func info(on connection: any MySQLConnection) async throws -> AuroraInstanceInfo? {
        fatalError("AuroraTopologyReader isn't built yet")
    }
}
