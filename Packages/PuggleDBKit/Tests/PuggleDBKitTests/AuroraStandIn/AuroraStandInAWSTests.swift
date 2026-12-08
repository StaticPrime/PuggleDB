import AuroraStandIn
import Foundation
import Testing
@testable import AuroraStandIn
@testable import PuggleDBKit

/// The stand-in’s fake AWS endpoint: AWS Signature Version 4 checked as AWS checks it, the RDS API’s and AWS Secrets
/// Manager’s replies in their real shapes, and the Kit’s own AWS clients reading them.
@Suite("Aurora stand-in AWS endpoint", .timeLimit(.minutes(1)))
struct AuroraStandInAWSTests {
    static let configuration = AuroraStandInConfiguration(backend: .init(port: 1, adminPassword: "admin-pw", iamPassword: "iam-pw"),
                                                          identity: .init(pkcs12Path: "/nonexistent.p12"), clusters: [.puggleDBTest, .puggleDBTest84])
    static let keys = configuration.credentials
    static let now = Date(timeIntervalSince1970: 1_796_126_400)

    /// A request signed as the Kit signs one: for the service’s own host, though it reaches 127.0.0.1.
    static func request(service: String, region: String = "us-east-1", form: String? = nil, json: String? = nil, target: String? = nil,
                        keys: AWSCredentials = keys, date: Date = now) -> StandInHTTPServer.Request {
        let body = Data((form ?? json ?? "").utf8)
        var headers: [(name: String, value: String)] = [("Content-Type", json == nil ? "application/x-www-form-urlencoded; charset=utf-8" : "application/x-amz-json-1.1")]
        if let target { headers.append(("X-Amz-Target", target)) }
        headers.append(("X-Amz-Date", AWSRequestSignature.amzDate(date)))
        if let token = keys.sessionToken { headers.append(("X-Amz-Security-Token", token)) }
        let signed = headers + [("host", AWSServiceEndpoints.realHost(service: service, region: region))]
        let authorization = AWSRequestSignature.authorization(method: "POST", headers: signed, body: body, credentials: keys, region: region, service: service,
                                                              date: date)
        return StandInHTTPServer.Request(method: "POST", headers: headers + [("Host", "127.0.0.1:50000"), ("Authorization", authorization)], body: body)
    }

    static func refusal(_ outcome: StandInAWSRequestCheck.Outcome) -> StandInAWSError? {
        if case .refused(let error, _) = outcome { return error }
        return nil
    }

    @Test("A request signed for the service’s own host with the test keys is accepted though it reached 127.0.0.1: catches the stand-in checking the wrong host")
    func acceptsSignedRequests() {
        let check = StandInAWSRequestCheck(credentials: Self.keys)
        guard case .accepted(let service, let region) = check.check(Self.request(service: "rds", form: "Action=DescribeDBClusters&Version=2014-10-31"), now: Self.now) else {
            Issue.record("A well-signed RDS request was refused.")
            return
        }
        #expect(service == "rds" && region == "us-east-1")
        let secret = Self.request(service: "secretsmanager", json: #"{"SecretId":"x"}"#, target: "secretsmanager.GetSecretValue")
        guard case .accepted(let other, _) = check.check(secret, now: Self.now.addingTimeInterval(14 * 60)) else {
            Issue.record("A well-signed Secrets Manager request was refused.")
            return
        }
        #expect(other == "secretsmanager")
    }

    @Test("Unknown keys, a wrong secret, a stale date, a session token and no signature get AWS’s codes in each protocol: catches the Kit’s sentences going untested")
    func refusesWithAWSCodes() {
        let check = StandInAWSRequestCheck(credentials: Self.keys)
        let form = "Action=DescribeDBClusters&Version=2014-10-31"
        let unknown = AWSCredentials(accessKeyID: "AKIAUNKNOWNKEY000001", secretAccessKey: Self.keys.secretAccessKey)
        let wrongSecret = AWSCredentials(accessKeyID: Self.keys.accessKeyID, secretAccessKey: "WrongSecretAccessKey00000000000000000000")
        let temporary = AWSCredentials(accessKeyID: Self.keys.accessKeyID, secretAccessKey: Self.keys.secretAccessKey, sessionToken: "token")
        #expect(Self.refusal(check.check(Self.request(service: "rds", form: form, keys: unknown), now: Self.now))
            == StandInAWSError(code: "InvalidClientTokenId", message: "The security token included in the request is invalid.", status: 403))
        #expect(Self.refusal(check.check(Self.request(service: "rds", form: form, keys: wrongSecret), now: Self.now))?.code == "SignatureDoesNotMatch")
        #expect(Self.refusal(check.check(Self.request(service: "rds", form: form, keys: temporary), now: Self.now))?.code == "InvalidClientTokenId")
        let stale = Self.refusal(check.check(Self.request(service: "rds", form: form), now: Self.now.addingTimeInterval(16 * 60)))
        #expect(stale?.code == "SignatureDoesNotMatch" && stale?.message.hasPrefix("Signature expired:") == true && stale?.status == 403)
        let json = #"{"SecretId":"x"}"#
        #expect(Self.refusal(check.check(Self.request(service: "secretsmanager", json: json, target: "secretsmanager.GetSecretValue", keys: unknown),
                                         now: Self.now))?.code == "UnrecognizedClientException")
        let jsonWrong = Self.refusal(check.check(Self.request(service: "secretsmanager", json: json, target: "secretsmanager.GetSecretValue", keys: wrongSecret),
                                                 now: Self.now))
        #expect(jsonWrong?.code == "InvalidSignatureException" && jsonWrong?.status == 400)
        var unsigned = Self.request(service: "rds", form: form)
        unsigned.headers.removeAll { $0.name == "Authorization" }
        #expect(Self.refusal(check.check(unsigned, now: Self.now))?.code == "MissingAuthenticationToken")
        var changed = Self.request(service: "rds", form: form)
        changed.body = Data("Action=FailoverDBCluster&Version=2014-10-31".utf8)
        #expect(Self.refusal(check.check(changed, now: Self.now))?.code == "SignatureDoesNotMatch")
    }

    @Test("DescribeDBClusters names every field the client reads, with the real element names, and lists other engines without a filter: catches a reply misread")
    func describeClusters() throws {
        let api = StandInRDSAPI(configuration: Self.configuration, region: "us-east-1", views: Self.views())
        let all = try #require(StandInXMLElement.parse(try api.describeClusters([])))
        #expect(all.name == "DescribeDBClustersResponse" && all.first("ResponseMetadata", "RequestId") != nil)
        let identifiers = try #require(all.first("DBClusters")).all("DBCluster").compactMap { $0.text("DBClusterIdentifier") }
        #expect(identifiers == ["puggledb-graph", "puggledb-orders-pg", "puggledb-test", "puggledb-test-84"])
        let filtered = try #require(StandInXMLElement.parse(try api.describeClusters([("Filters.Filter.1.Name", "engine"),
                                                                                         ("Filters.Filter.1.Values.Value.1", "aurora-mysql")])))
        let clusters = try #require(filtered.first("DBClusters")).all("DBCluster")
        #expect(clusters.compactMap { $0.text("DBClusterIdentifier") } == ["puggledb-test", "puggledb-test-84"])
        let test = clusters[0]
        #expect(test.text("Endpoint") == "puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com")
        #expect(test.text("ReaderEndpoint") == "puggledb-test.cluster-ro-c0ffee123abc.us-east-1.rds.amazonaws.com")
        #expect(test.first("CustomEndpoints")?.all("member").map(\.text) == ["puggledb-analytics.cluster-custom-c0ffee123abc.us-east-1.rds.amazonaws.com"])
        #expect(test.text("Engine") == "aurora-mysql" && test.text("EngineVersion") == "8.0.mysql_aurora.3.10.2" && test.text("EngineMode") == "provisioned")
        #expect(test.text("Port") == "3306" && test.text("MasterUsername") == "admin" && test.text("IAMDatabaseAuthenticationEnabled") == "true")
        #expect(test.text("DbClusterResourceId") == "cluster-PUGGLEDBTEST0000000001" && test.text("Status") == "available")
        #expect(test.text("MasterUserSecret", "SecretArn") == AuroraStandInConfiguration.Cluster.puggleDBTest.managedSecretARN)
        #expect(test.text("MasterUserSecret", "SecretStatus") == "active")
        #expect(test.text("ServerlessV2ScalingConfiguration", "MinCapacity") == "0.0" && test.text("ServerlessV2ScalingConfiguration", "MaxCapacity") == "2.0")
        #expect(test.text("ServerlessV2ScalingConfiguration", "SecondsUntilAutoPause") == "300")
        let members = try #require(test.first("DBClusterMembers")).all("DBClusterMember")
        #expect(members.map { $0.text("DBInstanceIdentifier") } == ["puggledb-test-instance-1", "puggledb-test-instance-2"])
        #expect(members.map { $0.text("IsClusterWriter") } == ["true", "false"] && members.map { $0.text("PromotionTier") } == ["0", "15"])
        #expect(clusters[1].first("ServerlessV2ScalingConfiguration") == nil && clusters[1].first("MasterUserSecret") == nil)
        #expect(throws: StandInAWSError.self) { try api.describeClusters([("DBClusterIdentifier", "nope")]) }
        do {
            _ = try api.describeClusters([("DBClusterIdentifier", "nope")])
        } catch {
            #expect(error == StandInAWSError(code: "DBClusterNotFoundFault", message: "DBCluster nope not found.", status: 404))
        }
        let byARN = try #require(StandInXMLElement.parse(try api.describeClusters([("DBClusterIdentifier", "arn:aws:rds:us-east-1:123456789012:cluster:puggledb-test-84")])))
        #expect(byARN.first("DBClusters")?.all("DBCluster").count == 1)
        let elsewhere = StandInRDSAPI(configuration: Self.configuration, region: "eu-west-1", views: Self.views())
        let empty = try elsewhere.describeClusters([])
        #expect(StandInXMLElement.parse(empty)?.first("DBClusters")?.children.isEmpty == true)
    }

    @Test("Lists come in pages with a Marker when the page size is small, and MaxRecords outside 20 to 100 is refused: catches a client that stops at page one")
    func pages() throws {
        var configuration = Self.configuration
        configuration.rdsPageSize = 1
        let api = StandInRDSAPI(configuration: configuration, region: "us-east-1", views: Self.views())
        var seen: [String] = []
        var marker: String?
        repeat {
            var parameters: [(name: String, value: String)] = [("MaxRecords", "100")]
            if let marker { parameters.append(("Marker", marker)) }
            let page = try #require(StandInXMLElement.parse(try api.describeClusters(parameters)))
            seen += page.first("DBClusters")?.all("DBCluster").compactMap { $0.text("DBClusterIdentifier") } ?? []
            marker = page.all("DescribeDBClustersResult").first?.all("Marker").first?.text
        } while marker != nil && seen.count < 10
        #expect(seen == ["puggledb-graph", "puggledb-orders-pg", "puggledb-test", "puggledb-test-84"])
        #expect(throws: StandInAWSError.self) { try api.describeClusters([("MaxRecords", "5")]) }
        #expect(throws: StandInAWSError.self) { try api.describeClusters([("Marker", "garbage")]) }
    }

    @Test("Instances and endpoints read as DescribeDBInstances and DescribeDBClusterEndpoints write them, with their filters: catches a cluster without instances")
    func instancesAndEndpoints() throws {
        let api = StandInRDSAPI(configuration: Self.configuration, region: "us-east-1", views: Self.views())
        let instances = try #require(StandInXMLElement.parse(try api.describeInstances([("Filters.Filter.1.Name", "db-cluster-id"),
                                                                                           ("Filters.Filter.1.Values.Value.1", "puggledb-test")])))
        let list = try #require(instances.first("DBInstances")).all("DBInstance")
        #expect(list.map { $0.text("DBInstanceIdentifier") } == ["puggledb-test-instance-1", "puggledb-test-instance-2"])
        #expect(list[1].text("Endpoint", "Address") == "puggledb-test-instance-2.c0ffee123abc.us-east-1.rds.amazonaws.com")
        #expect(list[1].text("DBInstanceClass") == "db.serverless" && list[1].text("AvailabilityZone") == "us-east-1b" && list[1].text("PromotionTier") == "15")
        #expect(list[1].text("DBInstanceStatus") == "available" && list[1].text("PubliclyAccessible") == "true" && list[1].text("DBClusterIdentifier") == "puggledb-test")
        let mysqlOnly = try #require(StandInXMLElement.parse(try api.describeInstances([("Filters.Filter.1.Name", "engine"),
                                                                                           ("Filters.Filter.1.Values.Value.1", "aurora-mysql")])))
        #expect(mysqlOnly.first("DBInstances")?.all("DBInstance").count == 4)
        #expect(throws: StandInAWSError.self) { try api.describeInstances([("DBInstanceIdentifier", "nope")]) }
        let custom = try #require(StandInXMLElement.parse(try api.describeEndpoints([("Filters.Filter.1.Name", "db-cluster-endpoint-type"),
                                                                                         ("Filters.Filter.1.Values.Value.1", "custom")])))
        let entries = try #require(custom.first("DBClusterEndpoints")).all("DBClusterEndpointList")
        #expect(entries.count == 1 && entries[0].text("DBClusterEndpointIdentifier") == "puggledb-analytics" && entries[0].text("CustomEndpointType") == "READER")
        #expect(entries[0].text("Endpoint") == "puggledb-analytics.cluster-custom-c0ffee123abc.us-east-1.rds.amazonaws.com" && entries[0].text("Status") == "available")
        #expect(entries[0].first("StaticMembers")?.all("member").map(\.text) == ["puggledb-test-instance-2"] && entries[0].text("EndpointType") == "CUSTOM")
        let ofTest = try #require(StandInXMLElement.parse(try api.describeEndpoints([("DBClusterIdentifier", "puggledb-test")])))
        #expect(ofTest.first("DBClusterEndpoints")?.all("DBClusterEndpointList").map { $0.text("EndpointType") } == ["WRITER", "READER", "CUSTOM"])
    }

    @Test("GetSecretValue answers the managed secret by ARN, partial ARN or name with the master user’s name and password: catches a secret the client can’t use")
    func secrets() throws {
        let api = StandInSecretsManagerAPI(configuration: Self.configuration, region: "us-east-1")
        let arn = try #require(AuroraStandInConfiguration.Cluster.puggleDBTest.managedSecretARN)
        for id in [arn, "rds!cluster-puggledb-test-0001", String(arn.dropLast(7))] {
            let reply = try #require(try JSONSerialization.jsonObject(with: Data(try api.getSecretValue(Data(#"{"SecretId":"\#(id)"}"#.utf8)).utf8)) as? [String: Any])
            #expect(reply["ARN"] as? String == arn && reply["Name"] as? String == "rds!cluster-puggledb-test-0001", "\(id)")
            #expect(reply["VersionStages"] as? [String] == ["AWSCURRENT"] && reply["CreatedDate"] is Double)
            let secret = try #require(try JSONSerialization.jsonObject(with: Data((reply["SecretString"] as? String ?? "").utf8)) as? [String: String])
            #expect(secret == ["username": "admin", "password": "admin-pw"])
        }
        #expect(throws: StandInAWSError(code: "ResourceNotFoundException", message: "Secrets Manager can’t find the specified secret.")) {
            try api.getSecretValue(Data(#"{"SecretId":"rds!cluster-other"}"#.utf8))
        }
        #expect(throws: StandInAWSError.self) { try api.getSecretValue(Data(#"{"SecretId":"\#(arn)","VersionStage":"AWSPREVIOUS"}"#.utf8)) }
        #expect(StandInSecretsManagerAPI.errorBody(StandInAWSError(code: "ResourceNotFoundException", message: "m"))
            == #"{"__type":"ResourceNotFoundException","message":"m"}"#)
    }

    @Test("The Kit lists the stand-in’s clusters, reads its secret and fails it over through the fake endpoint, and wrong keys get the Kit’s sentences: catches either side misreading the other")
    func kitClientsAgainstTheStandIn() async throws {
        var configuration = Self.configuration
        configuration.identity = .init(pkcs12Path: try AuroraStandInTestIdentity.file())
        configuration.rdsPageSize = 1
        try await StandInHarness.run(configuration: configuration) { harness in
            // The Kit's clients send to this stand-in's fake endpoint themselves, so the test doesn't hold the process-wide
            // AWS test hooks or wait behind the suites that do, a wait that would count against its time limit.
            var directory = AuroraClusterDirectory()
            directory.http.endpoint = harness.endpoints.awsEndpoint
            var secrets = AWSSecretsManager()
            secrets.http.endpoint = harness.endpoints.awsEndpoint
            let clusters = try await directory.clusters(region: "us-east-1", credentials: harness.endpoints.credentials)
            #expect(clusters.map(\.identifier) == ["puggledb-test", "puggledb-test-84"])
            let test = try #require(clusters.first)
            #expect(test.writerInstanceID == "puggledb-test-instance-1" && test.instances.map(\.id) == ["puggledb-test-instance-1", "puggledb-test-instance-2"])
            #expect(test.customEndpoints.map(\.name) == ["puggledb-analytics"] && test.customEndpoints.first?.isReaderOnly == true)
            #expect(test.serverless == AuroraStandInConfiguration.Cluster.puggleDBTest.serverless && test.iamAuthenticationEnabled)
            #expect(test.address(for: .reader) == configuration.readerEndpoint(of: .puggleDBTest))
            let arn = try #require(test.masterUserSecretARN)
            let secret = try await secrets.secret(arn, region: "us-east-1", credentials: harness.endpoints.credentials)
            #expect(secret.username == "admin" && secret.password == "admin-pw")
            let failing = try await directory.failover(cluster: "puggledb-test", to: nil, region: "us-east-1", credentials: harness.endpoints.credentials)
            #expect(failing.status == "failing-over" && failing.writerInstanceID == "puggledb-test-instance-2")
            #expect(harness.standIn.writer(of: "puggledb-test") == "puggledb-test-instance-2")
            #expect(harness.standIn.recordedEvents.contains(.failedOver(cluster: "puggledb-test", newWriter: "puggledb-test-instance-2")))
            let rebooting = try await directory.rebootInstance("puggledb-test-84-instance-2", region: "us-east-1", credentials: harness.endpoints.credentials)
            #expect(rebooting.status == "rebooting")
            let wrong = AWSCredentials(accessKeyID: harness.endpoints.accessKeyID, secretAccessKey: "WrongSecretAccessKey00000000000000000000")
            await #expect { try await directory.clusters(region: "us-east-1", credentials: wrong) } throws: { error in
                (error as? AWSServiceError)?.code == "SignatureDoesNotMatch" && (error as? AWSServiceError)?.isCredentialFailure == true
            }
            await #expect { try await directory.cluster("nope", region: "us-east-1", credentials: harness.endpoints.credentials) } throws: { error in
                (error as? AWSServiceError)?.code == "DBClusterNotFoundFault"
            }
            #expect(harness.standIn.recordedEvents.contains(.awsRequest(service: "secretsmanager", action: "GetSecretValue", status: 200)))
        }
    }

    /// The clusters as the RDS API shows them at start, with the other engines.
    static func views() -> [StandInClusterView] {
        configuration.clusters.map { StandInClusterView(cluster: $0, writer: $0.initialWriter) } + StandInClusterView.otherEngines()
    }
}
