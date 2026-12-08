import Foundation
import PuggleDBKit

/// Where a running stand-in can be reached, and the test keys and clusters it takes: what `aurora-standin` prints as
/// its one JSON line.
public struct AuroraStandInEndpoints: Codable, Sendable, Hashable {
    /// Each endpoint name to the local port that plays it (on 127.0.0.1): what `NetworkHostOverrides.set` takes.
    public var hostMap: [String: Int]
    /// The fake AWS endpoint (the RDS API and AWS Secrets Manager): what `AWSServiceEndpoints.override` takes.
    public var awsEndpoint: URL
    /// The PEM of the CA that issued the stand-in’s certificate, for a profile’s `.custom` certificate authorities.
    public var caPEM: String
    /// The test access key ID the fake AWS endpoint and IAM tokens take.
    public var accessKeyID: String
    /// The test secret access key.
    public var secretAccessKey: String
    /// The clusters the stand-in plays, by identifier.
    public var clusterIdentifiers: [String]

    public init(hostMap: [String: Int], awsEndpoint: URL, caPEM: String, accessKeyID: String = "", secretAccessKey: String = "",
                clusterIdentifiers: [String] = []) {
        self.hostMap = hostMap
        self.awsEndpoint = awsEndpoint
        self.caPEM = caPEM
        self.accessKeyID = accessKeyID
        self.secretAccessKey = secretAccessKey
        self.clusterIdentifiers = clusterIdentifiers
    }

    /// The test keys, as a client signs with them.
    public var credentials: AWSCredentials { AWSCredentials(accessKeyID: accessKeyID, secretAccessKey: secretAccessKey) }

    /// The host map as `NetworkHostOverrides.set` takes it: every endpoint name to 127.0.0.1 and its port.
    public var hostOverrides: [String: (host: String, port: Int)] {
        hostMap.mapValues { ("127.0.0.1", $0) }
    }
}

/// What the stand-in saw, in order, for tests to check what the client did.
public enum AuroraStandInEvent: Hashable, Sendable {
    /// A client connected to an endpoint and was handed to an instance.
    case connected(endpoint: String, instance: String)
    /// A client signed in, with an IAM token or a password.
    case signedIn(endpoint: String, user: String, usedIAM: Bool)
    /// A sign-in was refused, with why ("the token has expired").
    case signInRefused(endpoint: String, user: String, reason: String)
    /// A request reached the fake AWS endpoint: the service ("rds", "secretsmanager"), the action and the status sent.
    case awsRequest(service: String, action: String, status: Int)
    /// A cluster failed over to a new writer.
    case failedOver(cluster: String, newWriter: String)
    /// A cluster’s serverless instances paused.
    case paused(cluster: String)
    /// A paused cluster woke for a connection.
    case resumed(cluster: String)
    /// A connection was refused or dropped, with why (a name the stand-in doesn’t play, a stopped stand-in).
    case refused(endpoint: String, reason: String)
}

/// A fake Amazon Aurora MySQL for tests, with no AWS behind it: it answers on a local port for each of the clusters’
/// endpoint names, shows TLS with the test identity, checks IAM tokens signed with the test keys, passes connections on
/// to the local MySQL servers, answers Aurora’s own variables and topology table as the instance it plays, and runs a
/// fake AWS endpoint for the RDS API and AWS Secrets Manager. Failovers and serverless pauses happen when a test asks.
///
/// - Each endpoint name gets its own port on 127.0.0.1 (`AuroraStandInEndpoints.hostMap`); a client reaches it through
///   `NetworkHostOverrides` and keeps the name for TLS and IAM tokens. TLS is required on the 8.4 line and for IAM users.
/// - Sign-in: IAM users with a token checked against the endpoint’s name and port 3306; the master user with the
///   backend’s admin password (`caching_sha2_password` on the 8.4 line, full sign-in first, fast after); anyone else
///   as themselves on the backend.
/// - Readers are read-only, and writes there fail with Aurora’s 1290.
/// - A failover drops every connection of the cluster, refuses new ones for `failoverRefusalSeconds`, and then for
///   `staleWriterSeconds` sends the writer endpoint’s connections to the old writer, now a reader, as stale DNS would.
/// - A serverless cluster with a minimum of 0 ACUs pauses after `secondsUntilAutoPause` without connections; the next
///   connection waits `wakeUpDelaySeconds` before its greeting.
public final class AuroraStandIn: Sendable {
    public let configuration: AuroraStandInConfiguration
    /// What the stand-in sees, as it sees it; one consumer. `recordedEvents` has them all too.
    public let events: AsyncStream<AuroraStandInEvent>
    private let eventSink: AsyncStream<AuroraStandInEvent>.Continuation
    private let core: StandInCore

    public convenience init(configuration: AuroraStandInConfiguration) {
        self.init(configuration: configuration, now: { Date() })
    }

    /// A stand-in whose failovers, reboots, pauses and wake-ups go by `now` rather than the Mac's clock: a test that moves
    /// the time itself puts each step inside the window it means, however slowly a busy Mac runs the steps.
    init(configuration: AuroraStandInConfiguration, now: @escaping @Sendable () -> Date) {
        self.configuration = configuration
        let (events, sink) = AsyncStream<AuroraStandInEvent>.makeStream()
        self.events = events
        eventSink = sink
        core = StandInCore(configuration: configuration, now: now, sink: { sink.yield($0) })
    }

    /// Starts listening on free local ports, and returns where each endpoint and the fake AWS endpoint are. Throws a
    /// sentence when the identity can’t be read or a port can’t be opened. A MySQL server behind it that can’t be reached
    /// yet isn’t an error: the stand-in sets it up at the first connection, which fails with a sentence while it’s down.
    public func start() async throws -> AuroraStandInEndpoints {
        try await core.start()
    }

    /// Fails `cluster` over to `instance` (nil: the reader with the best promotion tier): its connections drop, new ones
    /// are refused for `failoverRefusalSeconds`, and the cluster endpoint reaches the new writer once the old one has
    /// answered as a reader for `staleWriterSeconds`, as stale DNS would make it. Does nothing for a cluster or instance
    /// the stand-in doesn’t play.
    public func failover(cluster: String, to instance: String?) async {
        await core.failover(cluster: cluster, to: instance)
    }

    /// Pauses `cluster`’s serverless instances: the next connection waits `wakeUpDelaySeconds` before the server greets
    /// it. Connections already open carry on. Does nothing for a cluster without serverless pauses.
    public func pause(cluster: String) async {
        core.pause(cluster: cluster)
    }

    /// Reboots an instance as `RebootDBInstance` does: its connections drop and new ones are refused for
    /// `failoverRefusalSeconds`; with `failover`, a writer fails over first.
    public func reboot(instance: String, failover: Bool = false) async {
        await core.reboot(instance: instance, forceFailover: failover)
    }

    /// The cluster’s writer now; nil for a cluster the stand-in doesn’t play.
    public func writer(of cluster: String) -> String? {
        core.clusterIndex(cluster).map(core.writer(ofClusterAt:))
    }

    /// Whether the cluster’s serverless instances are paused (or still waking) now.
    public func isPaused(_ cluster: String) -> Bool {
        guard let index = core.clusterIndex(cluster) else { return false }
        return core.clusterState(index).isPaused(at: core.now())
    }

    /// Every event so far, in order, whether or not `events` is read.
    public var recordedEvents: [AuroraStandInEvent] { core.events }

    /// The backend schema that holds a cluster’s topology table and procedures (`aurora_standin_…`), for tests that
    /// look at it directly.
    public func backendSchema(of cluster: String) -> String? {
        core.clusterIndex(cluster).map(core.schema)
    }

    /// Stops listening and closes every connection, drops the stand-in’s schemas from the MySQL servers, and finishes
    /// `events`.
    public func stop() async {
        await core.stop()
        eventSink.finish()
    }
}
