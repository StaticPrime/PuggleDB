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
public final class AuroraStandIn: Sendable {
    public let configuration: AuroraStandInConfiguration
    /// What the stand-in sees, as it sees it; one consumer.
    public let events: AsyncStream<AuroraStandInEvent>
    private let eventSink: AsyncStream<AuroraStandInEvent>.Continuation

    public init(configuration: AuroraStandInConfiguration) {
        self.configuration = configuration
        (events, eventSink) = AsyncStream.makeStream()
    }

    /// Starts listening on free local ports, and returns where each endpoint and the fake AWS endpoint are. Throws a
    /// sentence when the identity can’t be read or a port can’t be opened.
    public func start() async throws -> AuroraStandInEndpoints {
        fatalError("AuroraStandIn isn't built yet")
    }

    /// Fails `cluster` over to `instance` (nil: the reader with the best promotion tier): its connections drop, and the
    /// cluster endpoint reaches the new writer once the old one has answered as a reader for a moment, as stale DNS
    /// would make it.
    public func failover(cluster: String, to instance: String?) async {
        fatalError("AuroraStandIn isn't built yet")
    }

    /// Pauses `cluster`’s serverless instances: the next connection waits `wakeUpDelaySeconds` before the server greets
    /// it.
    public func pause(cluster: String) async {
        fatalError("AuroraStandIn isn't built yet")
    }

    /// Stops listening and closes every connection; `events` finishes.
    public func stop() async {
        fatalError("AuroraStandIn isn't built yet")
    }
}
