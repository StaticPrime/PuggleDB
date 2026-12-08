import AuroraStandIn
import Foundation
import os
import PuggleDBKit

/// The DAX area: the stand-in's DAX front and DAX's management API.
///
/// With `--dax`, the front runs two clusters in the configuration's account and region, each a discovery endpoint
/// and a listener per node on 127.0.0.1, speaking DAX's own protocol (`DAXServer`):
/// - `puggledb-dax`, three nodes without TLS ("dax://127.0.0.1:P", DAX's port 8111 in kind), whose endpoint is the
///   summary's `daxEndpoint` and `PUGGLEDB_LIVE_DYNAMODB_DAX`;
/// - `puggledb-dax-tls`, two nodes with TLS ("daxs://127.0.0.1:P", as on 9111), showing the run's TLS identity, when
///   the stand-in has one.
///
/// Each connection signs in with `authorizeConnection`, checked as the HTTP front checks signatures: an account's test
/// keys, or a role session's temporary keys and session token from the sign-in services, refused once they've expired.
/// Every item operation then goes to the HTTP front as DynamoDB's own request, signed with the caller's keys, so it
/// reaches DynamoDB local in the caller's account (another account's keys are refused, as DAX's clusters are one
/// account's). Nothing is cached: every read reaches DynamoDB local.
///
/// DAX's management API (`AmazonDAXV3`, signing name `dax`) answers for those clusters (`DynamoDBStandInDAXManagement`).
///
/// Hooks it fills, one line each: `DynamoDBStandIn.daxFronts` (`start`) and `DynamoDBStandInRouter.services`
/// (`services`).
package enum DynamoDBStandInDAX {
    /// The cluster without TLS.
    package static let clusterName = "puggledb-dax"
    /// The cluster with TLS.
    package static let tlsClusterName = "puggledb-dax-tls"

    /// Starts the DAX front for `front`'s configuration.
    package static let start: @Sendable (DynamoDBStandInFront) async throws -> any DynamoDBStandInSideFront = { front in
        try await DynamoDBStandInDAXFront.start(front)
    }

    /// The management API, by signing name.
    package static let services: [String: DynamoDBStandInServiceHandler] = [
        "dax": { call in await DynamoDBStandInDAXManagement.answer(call) },
    ]

    // MARK: Signing in

    /// What the stand-in knows of an access key ID: an account's test keys, or a temporary key the sign-in services
    /// gave out (with its session token), or one whose time is up. A key it doesn't know, or that expired, is
    /// recorded as refused.
    static func keys(_ accessKeyID: String, front: DynamoDBStandInFront, now: Date = Date()) -> DAXServer.KeyStatus {
        if let account = front.configuration.account(withKey: accessKeyID) {
            return .known(DAXServer.Keys(accessKeyID: accessKeyID, secretAccessKey: account.secretAccessKey))
        }
        if let temporary = front.identity.temporaryKey(accessKeyID) {
            guard temporary.expiration > now else {
                front.events.record(.refused(reason: "ExpiredTokenException", message: "DAX: the security token included in the request is expired",
                                             host: nil))
                return .expired
            }
            return .known(DAXServer.Keys(accessKeyID: accessKeyID, secretAccessKey: temporary.credentials.secretAccessKey,
                                         sessionToken: temporary.credentials.sessionToken))
        }
        front.events.record(.refused(reason: "UnrecognizedClientException", message: "DAX: the security token included in the request is invalid",
                                     host: nil))
        return .unknown
    }

    /// Where a connection that signed in with `keys` reads and writes: DynamoDB through the HTTP front, each request
    /// signed with the caller's keys for the region's DynamoDB host. A caller from another account than the cluster's
    /// is refused each operation, as DAX refuses one IAM doesn't allow.
    static func backend(for keys: DAXServer.Keys, cluster: (name: String, account: String, region: String), front: DynamoDBStandInFront)
        -> DynamoDBClient {
        let caller = front.configuration.account(withKey: keys.accessKeyID).map(DynamoDBStandInCaller.user(of:))
            ?? front.identity.caller(ofKey: keys.accessKeyID)
        let callerAccount = caller?.account ?? front.configuration.account.id
        let exchange: DynamoDBClosureExchange
        if callerAccount == cluster.account {
            exchange = DynamoDBClosureExchange { request in
                var headers = request.headers.map { (name: $0.key, value: $0.value) }
                if request.headers["host"] == nil, let host = request.url.host { headers.append((name: "host", value: host)) }
                let path = request.url.path.isEmpty ? "/" : request.url.path
                let response = await front.answer(StandInHTTPServer.Request(method: "POST", path: path, headers: headers, body: request.body))
                var replyHeaders: [String: String] = [:]
                for header in response.headers { replyHeaders[header.name.lowercased()] = header.value }
                return DynamoDBExchangeReply(status: response.status, headers: replyHeaders, body: response.body)
            }
        } else {
            let arn = caller?.arn ?? "arn:aws:iam::\(callerAccount):user/unknown"
            let resource = "arn:aws:dax:\(cluster.region):\(cluster.account):cache/\(cluster.name)"
            exchange = DynamoDBClosureExchange { request in
                .error("AccessDeniedException", "User: \(arn) is not authorized to perform: dax:\(request.operation) on resource: \(resource)")
            }
        }
        var client = DynamoDBClient(profile: DynamoDBProfile(deployment: .aws, region: cluster.region, maxAttempts: 1),
                                    credentials: AWSStaticCredentialsProvider(AWSCredentials(accessKeyID: keys.accessKeyID, secretAccessKey: keys.secretAccessKey,
                                                                                             sessionToken: keys.sessionToken)),
                                    transport: .exchange(exchange))
        client.retryPolicy = DynamoDBRetryPolicy(maxAttempts: 1)
        return client
    }
}

/// The clusters the DAX front runs, for the management API: none until it starts.
package final class DynamoDBStandInDAXState: DynamoDBStandInAreaState {
    private let clusterList = OSAllocatedUnfairLock<[DynamoDBStandInDAXCluster]>(initialState: [])

    package required init() {}

    var clusters: [DynamoDBStandInDAXCluster] { clusterList.withLock { $0 } }

    func set(_ clusters: [DynamoDBStandInDAXCluster]) {
        clusterList.withLock { $0 = clusters }
    }
}

/// The running DAX front: its clusters' listeners.
final class DynamoDBStandInDAXFront: DynamoDBStandInSideFront {
    let clusters: [DynamoDBStandInDAXCluster]
    private let state: DynamoDBStandInDAXState

    private init(clusters: [DynamoDBStandInDAXCluster], state: DynamoDBStandInDAXState) {
        self.clusters = clusters
        self.state = state
    }

    /// The cluster without TLS's discovery endpoint: "dax://127.0.0.1:P".
    var endpoint: String { clusters.first?.endpoint ?? "" }

    static func start(_ front: DynamoDBStandInFront) async throws -> DynamoDBStandInDAXFront {
        let configuration = front.configuration
        let identity = try configuration.identity.map(DynamoDBStandInDAXIdentity.load)
        var clusters: [DynamoDBStandInDAXCluster] = []
        let plans: [(name: String, nodes: Int, identity: DynamoDBStandInDAXIdentity?)] =
            [(DynamoDBStandInDAX.clusterName, 3, nil)] + (identity.map { [(DynamoDBStandInDAX.tlsClusterName, 2, $0)] } ?? [])
        do {
            for plan in plans {
                let place = (name: plan.name, account: configuration.account.id, region: configuration.region)
                let server = DAXServer(region: configuration.region, nodes: [], keys: { DynamoDBStandInDAX.keys($0, front: front) },
                                       backend: { keys in DynamoDBStandInDAX.backend(for: keys, cluster: place, front: front) })
                clusters.append(try await DynamoDBStandInDAXCluster.start(name: plan.name, nodeCount: plan.nodes, account: place.account,
                                                                          region: place.region, identity: plan.identity, server: server,
                                                                          events: front.events, changeSeconds: configuration.updateSeconds))
            }
        } catch {
            for cluster in clusters { cluster.stop() }
            throw error
        }
        let state = front.state(DynamoDBStandInDAXState.self)
        state.set(clusters)
        return DynamoDBStandInDAXFront(clusters: clusters, state: state)
    }

    func stop() async {
        state.set([])
        for cluster in clusters { cluster.stop() }
    }
}
