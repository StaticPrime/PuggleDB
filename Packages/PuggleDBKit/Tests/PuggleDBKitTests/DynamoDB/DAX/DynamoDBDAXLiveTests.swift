@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// PuggleDB's DAX connections against the stand-in's DAX front, which a live run starts with `--dax` (the README's
/// Tests): connected as the app connects, through the cluster endpoint in
/// `PUGGLEDB_LIVE_DYNAMODB_DAX` over TCP, the nodes found and signed in to, items read and written in DynamoDB local
/// through the front, the TLS cluster with the run's CA, and DAX's management API sent to the front as to AWS.
@Suite("Live: DynamoDB through the stand-in's DAX front", .enabled(if: DynamoDBLive.isAvailable && DynamoDBLive.daxEndpoint != nil), .serialized,
       .timeLimit(.minutes(2)))
struct DynamoDBDAXLiveTests {
    typealias Support = DynamoDBStandInTestSupport

    /// Runs `body` with AWS's hosts going to the stand-in's front, so DAX's management API reaches it.
    static func withFront<T>(_ body: () async throws -> T) async throws -> T {
        let front = try #require(DynamoDBLive.awsURL.flatMap(URL.init(string:)))
        return try await AWSTestHooks.withShared(aws: front, hosts: [:], body)
    }

    /// A session of a DAX connection to the cluster at `endpoint`, signed in with `keys`, as the app opens one.
    static func connect(_ endpoint: String, clusterName: String = DynamoDBStandInDAX.clusterName, keys: AWSCredentials,
                        tls: TLSSettings = TLSSettings()) async throws -> DynamoDBSession {
        var connector = DynamoDBConnector()
        connector.credentialsProvider = { _ in AWSStaticCredentialsProvider(keys) }
        let settings = DynamoDBDAXSettings(clusterEndpoint: endpoint, usesTLS: endpoint.hasPrefix("daxs://"), clusterName: clusterName)
        let profile = DynamoDBProfile(name: "DAX live", deployment: .dax, region: DynamoDBLive.region, dax: settings, tls: tls, maxAttempts: 2)
        return try await connector.connect(profile: profile, secrets: ConnectionSecrets())
    }

    static func plane(_ session: DynamoDBSession) throws -> DAXDataPlane {
        try #require(session.dataPlane as? DAXDataPlane)
    }

    static func code(_ error: (any Error)?) -> String? {
        (error as? DynamoDBError)?.code ?? (error as? DAXServerError)?.exceptionCode
    }

    /// The cluster as DescribeClusters gives it, once `done` holds for it (at most 20 seconds).
    static func cluster(_ client: DynamoDBClient, _ name: String = DynamoDBStandInDAX.clusterName,
                        until done: (DAXClusterDescription) -> Bool) async throws -> DAXClusterDescription {
        let deadline = Date().addingTimeInterval(20)
        while true {
            let cluster = try await DAXManagement.cluster(named: name, client: client)
            if done(cluster) || Date() > deadline { return cluster }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    @Test("A DAX connection finds the three nodes through the cluster endpoint, the primary first, and puts, gets, updates, queries, scans and deletes items of a table in DynamoDB local, which the HTTP front sees as the account's own requests; a failed condition comes back as DynamoDB's: catches the DAX front and PuggleDB's DAX client disagreeing on the wire")
    func items() async throws {
        let keys = try #require(DynamoDBLive.credentials)
        let endpoint = try #require(DynamoDBLive.daxEndpoint)
        let table = try await DynamoDBLive.makeTable("dax", credentials: keys)
        try await Self.withFront {
            let session = try await Self.connect(endpoint, keys: keys)
            let plane = try Self.plane(session)
            let status = await plane.status()
            #expect(status.nodes.count == 3 && status.nodes.first?.role == .leader && !status.isSingleEndpoint, "\(status.nodes)")

            let item: DynamoDBItem = ["pk": .string("pug#1"), "name": .string("Biscuit"), "age": .number(DynamoDBNumber(3))]
            _ = try await plane.putItem(DynamoDBPutItemRequest(tableName: table, item: item))
            #expect(try await plane.getItem(DynamoDBGetItemRequest(tableName: table, key: ["pk": .string("pug#1")])).item == item)
            let attributes = DynamoDBExpressionAttributes(values: [":one": .number(DynamoDBNumber(1))])
            let updated = try await plane.updateItem(DynamoDBUpdateItemRequest(
                tableName: table, key: ["pk": .string("pug#1")], updateExpression: "SET age = age + :one",
                options: DynamoDBWriteOptions(expressionAttributes: attributes, returnValues: .updatedNew)))
            #expect(updated.attributes == ["age": .number(DynamoDBNumber(4))])
            _ = try await plane.putItem(DynamoDBPutItemRequest(tableName: table, item: ["pk": .string("pug#2"), "name": .string("Waffles")]))
            let queried = try await plane.query(DynamoDBQueryRequest(tableName: table, keyConditionExpression: "pk = :p", options: DynamoDBReadOptions(
                expressionAttributes: DynamoDBExpressionAttributes(values: [":p": .string("pug#2")]))))
            #expect(queried.items.map { $0["name"] } == [.string("Waffles")])
            let scanned = try await plane.scan(DynamoDBScanRequest(tableName: table))
            #expect(Set(scanned.items.compactMap { $0["pk"]?.stringValue }) == ["pug#1", "pug#2"])
            let failed = await #expect(throws: DynamoDBError.self) {
                _ = try await plane.putItem(DynamoDBPutItemRequest(tableName: table, item: item,
                                                                   options: DynamoDBWriteOptions(conditionExpression: "attribute_not_exists(pk)")))
            }
            #expect(failed?.isConditionFailure == true)
            _ = try await plane.deleteItem(DynamoDBDeleteItemRequest(tableName: table, key: ["pk": .string("pug#2")]))
            await session.close()
        }
        // DynamoDB local has what the DAX connection wrote, as the HTTP front shows it.
        let url = try #require(DynamoDBLive.awsURL)
        let read = try await Support.send(url, "GetItem", ["TableName": .string(table), "Key": ["pk": ["S": "pug#1"]], "ConsistentRead": true],
                                          credentials: keys)
        #expect(read.json["Item"]?["age"]?["N"]?.string == "4", "\(read.text)")
        let gone = try await Support.send(url, "GetItem", ["TableName": .string(table), "Key": ["pk": ["S": "pug#2"]]], credentials: keys)
        #expect(gone.status == 200 && gone.json["Item"] == nil)
        let events = await DynamoDBLive.events { events in
            events.contains { $0.name == "awsRequest" && $0.text("table") == table && $0.text("action") == "UpdateItem" }
        }
        #expect(events.contains { $0.name == "awsRequest" && $0.text("table") == table && $0.text("action") == "UpdateItem" && $0.number("status") == 200
            && $0.text("account") == DynamoDBLive.account })
        _ = try await Support.send(url, "DeleteTable", ["TableName": .string(table)], credentials: keys)
    }

    @Test("Signing in to the DAX front: a wrong secret is refused as DAX refuses one, the second account's keys are refused each operation on the first account's cluster, and a role session's keys and token are taken: catches the DAX front and the HTTP front checking keys differently")
    func signIn() async throws {
        let keys = try #require(DynamoDBLive.credentials)
        let endpoint = try #require(DynamoDBLive.daxEndpoint)
        let table = try await DynamoDBLive.makeTable("dax-keys", credentials: keys)
        try await Self.withFront {
            let wrong = await #expect(throws: (any Error).self) {
                let session = try await Self.connect(endpoint, keys: AWSCredentials(accessKeyID: keys.accessKeyID, secretAccessKey: "wrong"))
                defer { Task { await session.close() } }
                _ = try await Self.plane(session).getItem(DynamoDBGetItemRequest(tableName: table, key: ["pk": .string("x")]))
            }
            #expect(Self.code(wrong) == "InvalidSignatureException", "\(String(describing: wrong))")
            if let extra = DynamoDBLive.extraCredentials {
                let session = try await Self.connect(endpoint, keys: extra)
                let denied = await #expect(throws: DynamoDBError.self) {
                    _ = try await Self.plane(session).getItem(DynamoDBGetItemRequest(tableName: table, key: ["pk": .string("x")]))
                }
                #expect(denied?.code == "AccessDeniedException")
                await session.close()
            }
            if DynamoDBLive.hasSignIn, let role = DynamoDBLive.roleARN, let url = DynamoDBLive.awsURL {
                let assumed = try await Support.sts(url, ["Action": "AssumeRole", "RoleArn": role, "RoleSessionName": "dax-live"], credentials: keys)
                let temporary = try #require(assumed.credentials, "\(assumed.text)")
                let session = try await Self.connect(endpoint, keys: temporary)
                _ = try await Self.plane(session).putItem(DynamoDBPutItemRequest(tableName: table, item: ["pk": .string("role")]))
                #expect(try await Self.plane(session).getItem(DynamoDBGetItemRequest(tableName: table, key: ["pk": .string("role")])).item != nil)
                await session.close()
            }
        }
        _ = try await Support.send(try #require(DynamoDBLive.awsURL), "DeleteTable", ["TableName": .string(table)], credentials: keys)
    }

    @Test("The management API through the connection's client: both clusters with their endpoints, settings, subnet group and events; Add Nodes makes four, found again once it's available, Remove Nodes takes the one named, and Reboot Node keeps the items readable: catches the front's node changes and the app's DAX Cluster tab disagreeing")
    func management() async throws {
        let keys = try #require(DynamoDBLive.credentials)
        let endpoint = try #require(DynamoDBLive.daxEndpoint)
        let table = try await DynamoDBLive.makeTable("dax-nodes", credentials: keys)
        try await Self.withFront {
            let session = try await Self.connect(endpoint, keys: keys)
            let plane = try Self.plane(session)
            let client = session.client
            let clusters = try await DAXManagement.clusters(client)
            #expect(clusters.map(\.name).contains(DynamoDBStandInDAX.clusterName))
            let cluster = try #require(clusters.first { $0.name == DynamoDBStandInDAX.clusterName })
            #expect(cluster.connectionSettings?.clusterEndpoint == endpoint && cluster.status == "available" && cluster.totalNodes == 3)
            if DynamoDBLive.identityPath != nil {
                #expect(clusters.first { $0.name == DynamoDBStandInDAX.tlsClusterName }?.usesTLS == true)
            }
            #expect(try await DAXManagement.parameters(group: try #require(cluster.parameterGroup), client: client).map(\.name)
                == ["query-ttl-millis", "record-ttl-millis"])
            #expect(try await client.send(DAXDescribeSubnetGroupsRequest(subnetGroupNames: [try #require(cluster.subnetGroup)])).first?.subnets.count == 3)
            #expect(try await DAXManagement.events(cluster: cluster.name, client: client).contains { $0.message == "Cluster created" })

            _ = try await plane.putItem(DynamoDBPutItemRequest(tableName: table, item: ["pk": .string("kept")]))
            let adding = try await client.send(DAXIncreaseReplicationFactorRequest(clusterName: cluster.name, newReplicationFactor: 4))
            #expect(adding.status == "modifying" && adding.totalNodes == 4)
            let four = try await Self.cluster(client) { $0.isAvailable }
            #expect(four.nodes.count == 4 && four.activeNodes == 4)
            await plane.refreshNodes()
            #expect(await plane.status().nodes.count == 4)

            _ = try await client.send(DAXDecreaseReplicationFactorRequest(clusterName: cluster.name, newReplicationFactor: 3,
                                                                          nodeIDsToRemove: ["\(cluster.name)-d"]))
            let three = try await Self.cluster(client) { $0.isAvailable }
            #expect(three.nodes.map(\.nodeID) == ["\(cluster.name)-a", "\(cluster.name)-b", "\(cluster.name)-c"])
            await plane.refreshNodes()
            #expect(await plane.status().nodes.count == 3)

            _ = try await client.send(DAXRebootNodeRequest(clusterName: cluster.name, nodeID: "\(cluster.name)-b"))
            #expect(try await plane.getItem(DynamoDBGetItemRequest(tableName: table, key: ["pk": .string("kept")])).item != nil)
            let back = try await Self.cluster(client) { $0.nodes.allSatisfy { $0.status == "available" } }
            #expect(back.nodes.allSatisfy { $0.status == "available" })
            await session.close()
        }
        _ = try await Support.send(try #require(DynamoDBLive.awsURL), "DeleteTable", ["TableName": .string(table)], credentials: keys)
    }

    @Test("The TLS cluster: Choose DAX Cluster…'s settings from DescribeClusters connect with TLS when the run's CA is trusted, and items go through its nodes; without the CA the certificate is refused: catches the DAX front's TLS and the DAX client's certificate checks disagreeing")
    func tls() async throws {
        let keys = try #require(DynamoDBLive.credentials)
        let endpoint = try #require(DynamoDBLive.daxEndpoint)
        guard let caPath = DynamoDBLive.caPath, DynamoDBLive.identityPath != nil else { return }
        let pem = try String(contentsOfFile: caPath, encoding: .utf8)
        let table = try await DynamoDBLive.makeTable("dax-tls", credentials: keys)
        try await Self.withFront {
            let plain = try await Self.connect(endpoint, keys: keys)
            let described = try await DAXManagement.cluster(named: DynamoDBStandInDAX.tlsClusterName, client: plain.client)
            await plain.close()
            let settings = try #require(described.connectionSettings)
            #expect(settings.usesTLS && settings.clusterEndpoint.hasPrefix("daxs://127.0.0.1:"))

            let trusted = TLSSettings(caCertificate: CACertificate(fileName: "ca.pem", pem: pem))
            let session = try await Self.connect(settings.clusterEndpoint, clusterName: described.name, keys: keys, tls: trusted)
            let plane = try Self.plane(session)
            #expect(await plane.status().nodes.count == 2)
            _ = try await plane.putItem(DynamoDBPutItemRequest(tableName: table, item: ["pk": .string("tls")]))
            #expect(try await plane.getItem(DynamoDBGetItemRequest(tableName: table, key: ["pk": .string("tls")])).item == ["pk": .string("tls")])
            await session.close()

            await #expect(throws: (any Error).self) {
                let untrusted = try await Self.connect(settings.clusterEndpoint, clusterName: described.name, keys: keys)
                await untrusted.close()
            }
        }
        _ = try await Support.send(try #require(DynamoDBLive.awsURL), "DeleteTable", ["TableName": .string(table)], credentials: keys)
    }
}
