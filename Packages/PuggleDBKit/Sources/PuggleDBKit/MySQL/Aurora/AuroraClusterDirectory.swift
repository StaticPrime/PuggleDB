import Foundation

/// The Aurora MySQL clusters an AWS account has in a region, from the RDS API (the AWS Query protocol: form-encoded
/// `POST /` requests, XML replies, `Marker` pages), and the actions on them PuggleDB offers: a failover and an instance’s
/// reboot. Only `aurora-mysql` clusters are listed (the API also lists Aurora PostgreSQL, Neptune and DocumentDB). It
/// calls AWS only when the person asks.
public struct AuroraClusterDirectory: Sendable {
    public init() {}

    /// Every Aurora MySQL cluster in the region, with its members, custom endpoints and instances, in identifier order.
    /// Throws `AWSServiceError` with a sentence for keys AWS refuses or permissions they lack.
    public func clusters(region: String, credentials: AWSCredentials) async throws -> [AuroraCluster] {
        fatalError("AuroraClusterDirectory isn't built yet")
    }

    /// One cluster, by identifier or ARN, with its members, custom endpoints and instances. Throws `AWSServiceError`
    /// (`DBClusterNotFoundFault`) with a sentence when there’s no such cluster, or it isn’t Aurora MySQL.
    public func cluster(_ identifier: String, region: String, credentials: AWSCredentials) async throws -> AuroraCluster {
        fatalError("AuroraClusterDirectory isn't built yet")
    }

    /// Starts a failover (`FailoverDBCluster`) to `instance`, or to the reader Aurora picks by promotion tier when it’s
    /// nil, and returns the cluster as AWS describes it then (usually "failing-over"). The failover itself takes up to
    /// a minute.
    public func failover(cluster identifier: String, to instance: String?, region: String, credentials: AWSCredentials) async throws -> AuroraCluster {
        fatalError("AuroraClusterDirectory isn't built yet")
    }

    /// Reboots an instance (`RebootDBInstance`) and returns it as AWS describes it then (usually "rebooting").
    public func rebootInstance(_ identifier: String, region: String, credentials: AWSCredentials) async throws -> AuroraInstance {
        fatalError("AuroraClusterDirectory isn't built yet")
    }
}
