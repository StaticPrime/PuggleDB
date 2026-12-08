@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// The stand-in's DAX front over a fake DynamoDB local, so it runs without Docker: DAX's protocol over TCP to its
/// nodes, signed in as the HTTP front checks signatures, the items reaching DynamoDB local in the caller's account
/// through the front, and DAX's management API with its node changes.
@Suite("DAX: the stand-in's DAX front", .serialized, .timeLimit(.minutes(1)))
struct DynamoDBStandInDAXTests {
    typealias Support = DynamoDBStandInTestSupport

    /// A fake DynamoDB local with one table, `Books`, keyed by the string `pk`, holding one item.
    static let answer: @Sendable (String, DynamoDBStandInJSON) -> (Int, String) = { target, body in
        let operation = target.split(separator: ".").last.map(String.init) ?? ""
        guard body["TableName"]?.string == "Books" else {
            return (400, #"{"__type":"com.amazonaws.dynamodb.v20120810#ResourceNotFoundException","Message":"Cannot do operations on a non-existent table"}"#)
        }
        switch operation {
        case "DescribeTable":
            return (200, DynamoDBStandInJSON.object(["Table": [
                "TableName": "Books", "TableStatus": "ACTIVE", "TableArn": "arn:aws:dynamodb:ddblocal:000000000000:table/Books",
                "KeySchema": [["AttributeName": "pk", "KeyType": "HASH"]], "AttributeDefinitions": [["AttributeName": "pk", "AttributeType": "S"]],
                "ItemCount": 1, "TableSizeBytes": 20, "CreationDateTime": 1_765_000_000,
            ]]).text)
        case "GetItem":
            return (200, #"{"Item":{"pk":{"S":"b1"},"title":{"S":"Pug Tales"}}}"#)
        case "PutItem":
            return (200, "{}")
        default:
            return (400, #"{"__type":"com.amazonaws.dynamodb.v20120810#ValidationException","Message":"Not in this fake."}"#)
        }
    }

    /// A data plane on the cluster at `endpoint`, found through it over TCP, signing in with `keys`.
    static func plane(_ endpoint: String, keys: AWSCredentials) async throws -> DAXDataPlane {
        let url = try #require(URLComponents(string: endpoint))
        let host = try #require(url.host)
        let port = try #require(url.port)
        let credentials = AWSStaticCredentialsProvider(keys)
        let opener = DAXStreamOpener(tlsServerName: host)
        let settings = DAXNodeSettings(opener: opener, credentials: credentials, region: "us-east-1", connectTimeout: .seconds(5), requestTimeout: .seconds(10))
        let cluster = try await DAXCluster.discover(host: host, port: port, usesTLS: false, settings: settings)
        return DAXDataPlane(cluster: cluster, profile: DynamoDBProfile(deployment: .dax, region: "us-east-1", maxAttempts: 1), credentials: credentials,
                            region: "us-east-1", clusterEndpoint: "\(host):\(port)", sleep: { _ in })
    }

    /// The code an error carries, DynamoDB's or DAX's.
    static func code(_ error: (any Error)?) -> String? {
        (error as? DynamoDBError)?.code ?? (error as? DAXServerError)?.exceptionCode
    }

    /// The error code reading `Books`' item through a plane signed in with `keys` ends in; nil when it's read.
    static func refusal(_ endpoint: String, keys: AWSCredentials) async -> String? {
        do {
            let plane = try await plane(endpoint, keys: keys)
            defer { Task { await plane.close() } }
            _ = try await plane.getItem(DynamoDBGetItemRequest(tableName: "Books", key: ["pk": .string("b1")]))
            return nil
        } catch {
            return code(error)
        }
    }

    /// A management API request to the front.
    static func dax(_ standIn: DynamoDBStandIn, _ operation: String, _ body: DynamoDBStandInJSON = [:], keys: AWSCredentials = Support.keys,
                    region: String = "us-east-1") async throws -> Support.Reply {
        try await Support.send(standIn.awsURL, target: "AmazonDAXV3." + operation, body: body.data, credentials: keys, region: region, service: "dax",
                               signedHost: "dax.\(region).amazonaws.com")
    }

    /// The cluster DescribeClusters describes, once `done` holds for it (at most five seconds).
    static func cluster(_ standIn: DynamoDBStandIn, until done: (DynamoDBStandInJSON) -> Bool) async throws -> DynamoDBStandInJSON {
        let deadline = Date().addingTimeInterval(5)
        while true {
            let reply = try await dax(standIn, "DescribeClusters", ["ClusterNames": [.string(DynamoDBStandInDAX.clusterName)]])
            let cluster = reply.json["Clusters"]?.array?.first ?? .null
            if done(cluster) || Date() > deadline { return cluster }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @Test("With --dax the front runs a cluster of three nodes on 127.0.0.1: found through its endpoint, the primary first, items read and written through the HTTP front in the caller's account; DynamoDB's errors come back in DAX's words")
    func items() async throws {
        try await Support.withFront({ $0.dax = true }, answer: Self.answer) { standIn, local in
            let endpoint = standIn.summary.daxEndpoint
            #expect(endpoint.hasPrefix("dax://127.0.0.1:"))
            #expect(standIn.summary.environment["PUGGLEDB_LIVE_DYNAMODB_DAX"] == endpoint)
            let plane = try await Self.plane(endpoint, keys: Support.keys)
            let status = await plane.status()
            #expect(status.nodes.count == 3 && status.nodes.first?.role == .leader && !status.isSingleEndpoint)
            #expect(status.nodes.map { $0.hostname ?? "" } == ["puggledb-dax-a.localhost", "puggledb-dax-b.localhost", "puggledb-dax-c.localhost"])
            #expect(status.nodes.map { $0.availabilityZone ?? "" } == ["us-east-1a", "us-east-1b", "us-east-1c"])
            #expect(Set(status.nodes.map(\.port)).count == 3 && status.nodes.allSatisfy { $0.address == "127.0.0.1" })

            let read = try await plane.getItem(DynamoDBGetItemRequest(tableName: "Books", key: ["pk": .string("b1")]))
            #expect(read.item?["title"] == .string("Pug Tales"))
            _ = try await plane.putItem(DynamoDBPutItemRequest(tableName: "Books", item: ["pk": .string("b2"), "title": .string("More")]))
            let missing = await #expect(throws: (any Error).self) {
                _ = try await plane.getItem(DynamoDBGetItemRequest(tableName: "Gone", key: ["pk": .string("x")]))
            }
            #expect(Self.code(missing) == "ResourceNotFoundException")
            await plane.close()

            // Every item operation reached DynamoDB local in the first account, as the HTTP front passes requests on.
            let reached = local.received.filter { $0.target.hasSuffix(".GetItem") || $0.target.hasSuffix(".PutItem") }
            #expect(reached.count >= 2 && reached.allSatisfy { $0.accessKeyID == "P123456789012" && $0.region == "us-east-1" })
            let requests = Support.requests(standIn).filter { $0.text("action") == "PutItem" }
            #expect(requests.contains { $0.number("status") == 200 && $0.text("account") == "123456789012" && $0.text("host") == "dynamodb.us-east-1.amazonaws.com" })
        }
    }

    @Test("Signing in: a wrong secret and an unknown key are refused as DAX refuses them, another account's keys are refused each operation, a role session's keys need their token, and expired ones are refused as expired")
    func signIn() async throws {
        try await Support.withFront({ $0.dax = true }, answer: Self.answer) { standIn, _ in
            let endpoint = standIn.summary.daxEndpoint
            let main = Support.keys
            #expect(await Self.refusal(endpoint, keys: AWSCredentials(accessKeyID: main.accessKeyID, secretAccessKey: "wrong")) == "InvalidSignatureException")
            #expect(await Self.refusal(endpoint, keys: AWSCredentials(accessKeyID: "AKIAPUGGLEDBNOBODY01", secretAccessKey: "x")) == "UnrecognizedClientException")
            #expect(await Self.refusal(endpoint, keys: Support.extraKeys) == "AccessDeniedException")

            let role = try #require(standIn.summary.roleARN)
            let session = try await Support.sts(standIn.awsURL, ["Action": "AssumeRole", "RoleArn": role, "RoleSessionName": "dax"], credentials: main)
            let temporary = try #require(session.credentials, "\(session.text)")
            #expect(await Self.refusal(endpoint, keys: temporary) == nil)
            #expect(await Self.refusal(endpoint, keys: AWSCredentials(accessKeyID: temporary.accessKeyID, secretAccessKey: temporary.secretAccessKey))
                == "UnrecognizedClientException")
            standIn.expireEverything()
            #expect(await Self.refusal(endpoint, keys: temporary) == "ExpiredTokenException")
            #expect(standIn.events.recorded.contains { $0.name == "refused" && $0.text("reason") == "ExpiredTokenException" })
        }
    }

    @Test("The management API: the cluster with its nodes and endpoint, settings, subnet group, events and tags; nothing in another account or region; DAX's faults; and what it doesn't play refused as a gap")
    func management() async throws {
        try await Support.withFront({ $0.dax = true }, answer: Self.answer) { standIn, _ in
            let described = try await Self.dax(standIn, "DescribeClusters")
            #expect(described.status == 200, "\(described.text)")
            let clusters = try DAXDescribeClustersRequest.response(from: described.body).clusters
            #expect(clusters.map(\.name) == [DynamoDBStandInDAX.clusterName])
            let cluster = try #require(clusters.first)
            #expect(cluster.status == "available" && cluster.totalNodes == 3 && cluster.activeNodes == 3 && !cluster.usesTLS)
            #expect(cluster.arn == "arn:aws:dax:us-east-1:123456789012:cache/puggledb-dax")
            #expect(cluster.connectionSettings?.clusterEndpoint == standIn.summary.daxEndpoint)
            #expect(cluster.nodes.map(\.nodeID) == ["puggledb-dax-a", "puggledb-dax-b", "puggledb-dax-c"])
            #expect(cluster.nodes.map { $0.endpoint?.address ?? "" } == ["puggledb-dax-a.localhost", "puggledb-dax-b.localhost", "puggledb-dax-c.localhost"])

            let parameters = try DAXDescribeParametersRequest.response(from: try await Self.dax(standIn, "DescribeParameters",
                                                                                                ["ParameterGroupName": "default.dax1.0"]).body)
            #expect(parameters.parameters.map(\.name) == ["query-ttl-millis", "record-ttl-millis"])
            let subnets = try DAXDescribeSubnetGroupsRequest.response(from: try await Self.dax(standIn, "DescribeSubnetGroups").body)
            #expect(subnets.first?.name == "default" && subnets.first?.subnets.count == 3)
            let events = try DAXDescribeEventsRequest.response(from: try await Self.dax(standIn, "DescribeEvents", ["SourceName": "puggledb-dax"]).body)
            #expect(events.events.map(\.message) == ["Cluster created"])
            let arn = cluster.arn ?? ""
            #expect(try await Self.dax(standIn, "TagResource", ["ResourceName": .string(arn), "Tags": [["Key": "team", "Value": "pugs"]]]).status == 200)
            let tags = try DAXListTagsRequest.response(from: try await Self.dax(standIn, "ListTags", ["ResourceName": .string(arn)]).body)
            #expect(tags.tags.map(\.key) == ["team"])

            let other = try await Self.dax(standIn, "DescribeClusters", keys: Support.extraKeys)
            #expect(other.status == 200 && other.json["Clusters"]?.array?.isEmpty == true)
            let elsewhere = try await Self.dax(standIn, "DescribeClusters", region: "eu-west-1")
            #expect(elsewhere.status == 200 && elsewhere.json["Clusters"]?.array?.isEmpty == true)
            let unknown = try await Self.dax(standIn, "DescribeClusters", ["ClusterNames": ["nope"]])
            #expect(unknown.status == 400 && unknown.code == "ClusterNotFoundFault" && unknown.message == "Cluster nope not found.")
            let node = try await Self.dax(standIn, "RebootNode", ["ClusterName": "puggledb-dax", "NodeId": "puggledb-dax-z"])
            #expect(node.code == "NodeNotFoundFault")
            let tooMany = try await Self.dax(standIn, "IncreaseReplicationFactor", ["ClusterName": "puggledb-dax", "NewReplicationFactor": 12])
            #expect(tooMany.code == "NodeQuotaForClusterExceededFault")
            let gap = try await Self.dax(standIn, "CreateCluster", ["ClusterName": "another"])
            #expect(gap.code == "UnknownOperationException")
            #expect(standIn.events.recorded.contains { $0.name == "gap" && $0.text("what") == "DAX CreateCluster" })
        }
    }

    @Test("Adding and removing nodes: the cluster is modifying for a while, then the nodes listen or stop, and finding them again shows the change; rebooting the primary hands over to the next node, and its reads go on")
    func nodeChanges() async throws {
        try await Support.withFront({ $0.dax = true; $0.updateSeconds = 1 }, answer: Self.answer) { standIn, _ in
            let plane = try await Self.plane(standIn.summary.daxEndpoint, keys: Support.keys)
            let added = try await Self.dax(standIn, "IncreaseReplicationFactor", ["ClusterName": "puggledb-dax", "NewReplicationFactor": 4])
            #expect(added.status == 200 && added.json["Cluster"]?["Status"]?.string == "modifying" && added.json["Cluster"]?["TotalNodes"]?.int == 4)
            let busy = try await Self.dax(standIn, "DecreaseReplicationFactor", ["ClusterName": "puggledb-dax", "NewReplicationFactor": 2])
            #expect(busy.code == "InvalidClusterStateFault")
            let grown = try await Self.cluster(standIn) { $0["Status"]?.string == "available" }
            #expect(grown["Nodes"]?.array?.count == 4 && grown["ActiveNodes"]?.int == 4)
            await plane.refreshNodes()
            #expect(await plane.status().nodes.map { $0.hostname ?? "" }.last == "puggledb-dax-d.localhost")

            let removed = try await Self.dax(standIn, "DecreaseReplicationFactor", ["ClusterName": "puggledb-dax", "NewReplicationFactor": 3,
                                                                                    "NodeIdsToRemove": ["puggledb-dax-b"]])
            #expect(removed.json["Cluster"]?["NodeIdsToRemove"]?.array?.compactMap(\.string) == ["puggledb-dax-b"])
            let shrunk = try await Self.cluster(standIn) { $0["Status"]?.string == "available" }
            #expect(shrunk["Nodes"]?.array?.compactMap { $0["NodeId"]?.string } == ["puggledb-dax-a", "puggledb-dax-c", "puggledb-dax-d"])
            await plane.refreshNodes()
            #expect(await plane.status().nodes.count == 3)

            let rebooted = try await Self.dax(standIn, "RebootNode", ["ClusterName": "puggledb-dax", "NodeId": "puggledb-dax-a"])
            #expect(rebooted.status == 200)
            let during = rebooted.json["Cluster"]?["Nodes"]?.array?.first { $0["NodeId"]?.string == "puggledb-dax-a" }
            #expect(during?["NodeStatus"]?.string == "rebooting")
            await plane.refreshNodes()
            let handedOver = await plane.status().nodes
            #expect(handedOver.first?.role == .leader && handedOver.first?.hostname == "puggledb-dax-c.localhost" && handedOver.count == 2)
            #expect(try await plane.getItem(DynamoDBGetItemRequest(tableName: "Books", key: ["pk": .string("b1")])).item != nil)
            let back = try await Self.cluster(standIn) { cluster in
                cluster["Nodes"]?.array?.allSatisfy { $0["NodeStatus"]?.string == "available" } == true
            }
            #expect(back["Nodes"]?.array?.count == 3)
            await plane.refreshNodes()
            #expect(await plane.status().nodes.count == 3)
            let events = try DAXDescribeEventsRequest.response(from: try await Self.dax(standIn, "DescribeEvents").body).events.map(\.message)
            #expect(events.contains("Node puggledb-dax-d added") && events.contains("Node puggledb-dax-b removed")
                && events.contains("Node puggledb-dax-c is now the primary") && events.contains("Node puggledb-dax-a rebooted"))
            await plane.close()
        }
    }
}
