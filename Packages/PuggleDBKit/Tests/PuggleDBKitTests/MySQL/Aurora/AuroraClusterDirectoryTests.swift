import Foundation
import Testing
@testable import PuggleDBKit

/// The RDS API as PuggleDB uses it: listing an account’s Aurora MySQL clusters with their instances and custom
/// endpoints, page by page; one cluster; a failover and a reboot. The replies are hand-written XML in the API’s shape.
@Suite("Aurora cluster directory", .timeLimit(.minutes(1)))
struct AuroraClusterDirectoryTests {
    static let secretARN = "arn:aws:secretsmanager:us-east-1:123456789012:secret:rds!cluster-puggledb-test-0001-PuG0x1"

    /// The test account’s two clusters, an Aurora PostgreSQL cluster the reply also lists, and their instances and
    /// endpoints, answering every page in one.
    static func account(_ call: AuroraAWSStub.Call) -> TestHTTPServer.Response {
        switch call.action {
        case "DescribeDBClusters":
            AuroraFixtures.clusters([
                AuroraFixtures.cluster("puggledb-test-84", version: "8.4.mysql_aurora.8.4.12", iam: false,
                                       members: [("puggledb-test-84-instance-2", false, 1), ("puggledb-test-84-instance-1", true, 0)]),
                AuroraFixtures.cluster("puggledb-test", secretARN: secretARN, serverless: ("0.0", "2.0", 300),
                                       members: [("puggledb-test-instance-2", false, 15), ("puggledb-test-instance-1", true, 0)],
                                       customEndpoints: ["puggledb-analytics"]),
                AuroraFixtures.cluster("other-postgres", engine: "aurora-postgresql", version: "16.4", members: [("other-postgres-1", true, 1)]),
            ])
        case "DescribeDBInstances":
            AuroraFixtures.instances([
                AuroraFixtures.instance("puggledb-test-instance-2", cluster: "puggledb-test", zone: "us-east-1b"),
                AuroraFixtures.instance("puggledb-test-instance-1", cluster: "puggledb-test"),
                AuroraFixtures.instance("puggledb-test-84-instance-1", cluster: "puggledb-test-84", instanceClass: "db.r7g.large", isPublic: false),
                AuroraFixtures.instance("puggledb-test-84-instance-2", cluster: "puggledb-test-84", instanceClass: "db.r7g.large", status: "rebooting"),
            ])
        case "DescribeDBClusterEndpoints":
            AuroraFixtures.endpoints([
                AuroraFixtures.endpoint("puggledb-analytics", cluster: "puggledb-test"),
                AuroraFixtures.endpoint("puggledb-test", cluster: "puggledb-test", kind: "WRITER", customType: nil),
                AuroraFixtures.endpoint("puggledb-any", cluster: "puggledb-test-84", customType: "ANY", status: "creating"),
            ])
        default:
            AuroraFixtures.xmlError("InvalidAction", "Not scripted: \(call.action)", status: 400)
        }
    }

    // MARK: Listing

    @Test("Listing asks for aurora-mysql clusters and reads every field the app shows: catches a cluster’s secret, serverless range or members lost")
    func listsClusters() async throws {
        let (clusters, calls) = try await AuroraTestSupport.withStub(Self.account) { stub in
            (try await AuroraTestSupport.directory.clusters(region: "us-east-1", credentials: AuroraTestSupport.credentials), stub.calls)
        }
        #expect(clusters.map(\.identifier) == ["puggledb-test", "puggledb-test-84"])
        let first = try #require(calls.first)
        #expect(first.form["Version"] == "2014-10-31" && first.form["Filters.Filter.1.Name"] == "engine"
            && first.form["Filters.Filter.1.Values.Value.1"] == "aurora-mysql" && first.form["MaxRecords"] == "100")
        #expect(calls.allSatisfy { $0.signatureMatches && $0.service == "rds" })

        let test = clusters[0]
        #expect(test.resourceID == "cluster-PUGGLEDBTEST0001" && test.engine == "aurora-mysql" && test.engineVersion == "8.0.mysql_aurora.3.10.2")
        #expect(test.auroraVersion == "3.10.2" && test.engineMode == "provisioned" && test.status == "available" && test.port == 3306)
        #expect(test.endpoint == "puggledb-test.cluster-" + AuroraTestSupport.suffix && test.readerEndpoint == "puggledb-test.cluster-ro-" + AuroraTestSupport.suffix)
        #expect(test.masterUsername == "admin" && test.masterUserSecretARN == Self.secretARN && test.iamAuthenticationEnabled)
        #expect(test.serverless == AuroraServerlessScaling(minCapacity: 0, maxCapacity: 2, secondsUntilAutoPause: 300) && test.serverless?.pausesWhenIdle == true)
        #expect(test.members == [AuroraClusterMember(instanceID: "puggledb-test-instance-1", isWriter: true, promotionTier: 0),
                                 AuroraClusterMember(instanceID: "puggledb-test-instance-2", isWriter: false, promotionTier: 15)])
        #expect(test.writerInstanceID == "puggledb-test-instance-1")
        #expect(!clusters[1].iamAuthenticationEnabled && clusters[1].serverless == nil && clusters[1].masterUserSecretARN == nil)
    }

    @Test("Each cluster gets its instances and custom endpoints, and only custom endpoints count: catches a writer endpoint listed as custom")
    func instancesAndEndpoints() async throws {
        let (clusters, calls) = try await AuroraTestSupport.withStub(Self.account) { stub in
            (try await AuroraTestSupport.directory.clusters(region: "us-east-1", credentials: AuroraTestSupport.credentials), stub.calls)
        }
        #expect(calls.map(\.action) == ["DescribeDBClusters", "DescribeDBInstances", "DescribeDBClusterEndpoints"])
        #expect(calls[1].form["Filters.Filter.1.Name"] == "engine" && calls[1].form["Filters.Filter.1.Values.Value.1"] == "aurora-mysql")
        #expect(calls[2].form["Filters.Filter.1.Name"] == "db-cluster-endpoint-type" && calls[2].form["Filters.Filter.1.Values.Value.1"] == "custom")

        let test = clusters[0]
        #expect(test.instances.map(\.id) == ["puggledb-test-instance-1", "puggledb-test-instance-2"])
        let reader = test.instances[1]
        #expect(reader.instanceClass == "db.serverless" && reader.isServerless && reader.status == "available" && reader.availabilityZone == "us-east-1b")
        #expect(reader.endpoint == "puggledb-test-instance-2." + AuroraTestSupport.suffix && reader.port == 3306 && reader.publiclyAccessible)
        #expect(test.customEndpoints == [AuroraEndpoint(name: "puggledb-analytics", address: "puggledb-analytics.cluster-custom-" + AuroraTestSupport.suffix,
                                                        type: "READER", status: "available")])
        #expect(test.address(for: .instance(id: "puggledb-test-instance-2")) == reader.endpoint)
        #expect(test.endpointChoice(forHost: "puggledb-analytics.cluster-custom-" + AuroraTestSupport.suffix) == .custom(name: "puggledb-analytics"))

        let other = clusters[1]
        #expect(other.instances.map(\.instanceClass) == ["db.r7g.large", "db.r7g.large"] && other.instances[1].status == "rebooting")
        #expect(!other.instances[0].publiclyAccessible && other.customEndpoints.map(\.type) == ["ANY"] && other.customEndpoints[0].status == "creating")
    }

    @Test("Every page is read, each asking with the last page’s marker: catches an account’s clusters after the first hundred missing")
    func pages() async throws {
        let (clusters, calls) = try await AuroraTestSupport.withStub({ call in
            switch (call.action, call.form["Marker"]) {
            case ("DescribeDBClusters", nil): AuroraFixtures.clusters([AuroraFixtures.cluster("zeta")], marker: "page-2 +/=")
            case ("DescribeDBClusters", "page-2 +/="): AuroraFixtures.clusters([AuroraFixtures.cluster("alpha")], marker: "page-3")
            case ("DescribeDBClusters", "page-3"): AuroraFixtures.clusters([AuroraFixtures.cluster("mid")])
            case ("DescribeDBInstances", nil): AuroraFixtures.instances([AuroraFixtures.instance("zeta-1", cluster: "zeta")], marker: "i2")
            case ("DescribeDBInstances", "i2"): AuroraFixtures.instances([AuroraFixtures.instance("alpha-1", cluster: "alpha")])
            default: AuroraFixtures.endpoints([])
            }
        }) { stub in
            (try await AuroraTestSupport.directory.clusters(region: "us-east-1", credentials: AuroraTestSupport.credentials), stub.calls)
        }
        #expect(clusters.map(\.identifier) == ["alpha", "mid", "zeta"])
        #expect(clusters.map { $0.instances.map(\.id) } == [["alpha-1"], [], ["zeta-1"]])
        #expect(calls.map(\.action) == ["DescribeDBClusters", "DescribeDBClusters", "DescribeDBClusters", "DescribeDBInstances", "DescribeDBInstances",
                                        "DescribeDBClusterEndpoints"])
        #expect(calls[1].form["Marker"] == "page-2 +/=" && calls[1].signatureMatches)
    }

    @Test("A marker that comes back again ends the paging: catches an endless loop on a confused reply")
    func repeatedMarker() async throws {
        let calls = try await AuroraTestSupport.withStub({ call in
            call.action == "DescribeDBClusters" ? AuroraFixtures.clusters([AuroraFixtures.cluster("loop")], marker: "same")
                : call.action == "DescribeDBInstances" ? AuroraFixtures.instances([]) : AuroraFixtures.endpoints([])
        }) { stub in
            _ = try await AuroraTestSupport.directory.clusters(region: "us-east-1", credentials: AuroraTestSupport.credentials)
            return stub.calls.filter { $0.action == "DescribeDBClusters" }
        }
        #expect(calls.count == 2)
    }

    @Test("An account with no Aurora MySQL clusters lists none and asks nothing more: catches needless calls for an empty region")
    func emptyRegion() async throws {
        let (clusters, calls) = try await AuroraTestSupport.withStub({ _ in
            AuroraFixtures.clusters([AuroraFixtures.cluster("pg", engine: "aurora-postgresql")])
        }) { stub in
            (try await AuroraTestSupport.directory.clusters(region: "us-east-1", credentials: AuroraTestSupport.credentials), stub.calls)
        }
        #expect(clusters.isEmpty && calls.count == 1)
    }

    // MARK: Narrow permissions

    @Test("Keys limited to some clusters still list them: instances by cluster, then by name, and endpoints from the cluster: catches the whole list failing")
    func narrowPermissions() async throws {
        let (clusters, calls) = try await AuroraTestSupport.withStub({ call in
            switch call.action {
            case "DescribeDBClusters":
                return AuroraFixtures.clusters([AuroraFixtures.cluster("puggledb-test", members: [("puggledb-test-instance-1", true, 0),
                                                                                                  ("puggledb-test-instance-2", false, 15)],
                                                                       customEndpoints: ["puggledb-analytics"])])
            case "DescribeDBInstances":
                guard let id = call.form["DBInstanceIdentifier"] else { return AuroraFixtures.denied("DescribeDBInstances") }
                return id == "puggledb-test-instance-1" ? AuroraFixtures.instances([AuroraFixtures.instance(id, cluster: "puggledb-test")])
                    : AuroraFixtures.denied("DescribeDBInstances")
            default:
                return AuroraFixtures.denied(call.action)
            }
        }) { stub in
            (try await AuroraTestSupport.directory.clusters(region: "us-east-1", credentials: AuroraTestSupport.credentials), stub.calls)
        }
        let cluster = try #require(clusters.first)
        #expect(cluster.instances.map(\.id) == ["puggledb-test-instance-1"])
        #expect(cluster.customEndpoints == [AuroraEndpoint(name: "puggledb-analytics", address: "puggledb-analytics.cluster-custom-" + AuroraTestSupport.suffix,
                                                           type: "", status: "")])
        let instanceCalls = calls.filter { $0.action == "DescribeDBInstances" }
        #expect(instanceCalls.map { $0.form["Filters.Filter.1.Name"] ?? $0.form["DBInstanceIdentifier"] ?? "" }
            == ["engine", "db-cluster-id", "puggledb-test-instance-1", "puggledb-test-instance-2"])
        #expect(calls.filter { $0.action == "DescribeDBClusterEndpoints" }.map { $0.form["DBClusterIdentifier"] } == [nil, "puggledb-test"])
    }

    @Test("Keys that may not list clusters get a sentence naming rds:DescribeDBClusters: catches an empty list for a missing permission")
    func deniedListing() async throws {
        let error = try await AuroraTestSupport.withStub({ _ in AuroraFixtures.denied("DescribeDBClusters") }) { _ in
            await #expect(throws: AWSServiceError.self) {
                try await AuroraTestSupport.directory.clusters(region: "us-east-1", credentials: AuroraTestSupport.credentials)
            }
        }
        #expect(error?.isAccessDenied == true && error?.errorDescription?.contains("allowed to call rds:DescribeDBClusters") == true)
    }

    // MARK: One cluster

    @Test("One cluster is asked for by identifier, with its instances and endpoints by cluster: catches the whole region listed to find one")
    func oneCluster() async throws {
        let (cluster, calls) = try await AuroraTestSupport.withStub({ call in
            switch call.action {
            case "DescribeDBClusters": AuroraFixtures.clusters([AuroraFixtures.cluster("puggledb-test", members: [("puggledb-test-instance-1", true, 0)])])
            case "DescribeDBInstances": AuroraFixtures.instances([AuroraFixtures.instance("puggledb-test-instance-1", cluster: "puggledb-test")])
            default: AuroraFixtures.endpoints([AuroraFixtures.endpoint("puggledb-analytics", cluster: "puggledb-test")])
            }
        }) { stub in
            (try await AuroraTestSupport.directory.cluster(" puggledb-test ", region: "us-east-1", credentials: AuroraTestSupport.credentials), stub.calls)
        }
        #expect(cluster.identifier == "puggledb-test" && cluster.instances.map(\.id) == ["puggledb-test-instance-1"]
            && cluster.customEndpoints.map(\.name) == ["puggledb-analytics"])
        #expect(calls[0].form["DBClusterIdentifier"] == "puggledb-test" && calls[0].form["Filters.Filter.1.Name"] == nil)
        #expect(calls[1].form["Filters.Filter.1.Name"] == "db-cluster-id" && calls[1].form["Filters.Filter.1.Values.Value.1"] == "puggledb-test")
        #expect(calls[2].form["DBClusterIdentifier"] == "puggledb-test" && calls[2].form["Filters.Filter.1.Values.Value.1"] == "custom")
    }

    @Test("A cluster ARN is asked for in the ARN’s region: catches a cluster in eu-west-1 looked for in us-east-1")
    func clusterARN() async throws {
        let arn = "arn:aws:rds:eu-west-1:123456789012:cluster:puggledb-eu"
        let calls = try await AuroraTestSupport.withStub({ call in
            call.action == "DescribeDBClusters" ? AuroraFixtures.clusters([AuroraFixtures.cluster("puggledb-eu")])
                : call.action == "DescribeDBInstances" ? AuroraFixtures.instances([]) : AuroraFixtures.endpoints([])
        }) { stub in
            _ = try await AuroraTestSupport.directory.cluster(arn, region: "us-east-1", credentials: AuroraTestSupport.credentials)
            return stub.calls
        }
        #expect(calls.first?.region == "eu-west-1" && calls.first?.form["DBClusterIdentifier"] == arn && calls.allSatisfy(\.signatureMatches))
    }

    @Test("A missing cluster, or one that isn’t Aurora MySQL, is a sentence naming it: catches a PostgreSQL cluster offered for a MySQL connection")
    func clusterRefusals() async throws {
        let errors = try await AuroraTestSupport.withStub({ call in
            call.form["DBClusterIdentifier"] == "pg" ? AuroraFixtures.clusters([AuroraFixtures.cluster("pg", engine: "aurora-postgresql")])
                : AuroraFixtures.xmlError("DBClusterNotFoundFault", "DBCluster nope not found.", status: 404)
        }) { _ in
            let missing = await #expect(throws: AWSServiceError.self) {
                try await AuroraTestSupport.directory.cluster("nope", region: "us-east-1", credentials: AuroraTestSupport.credentials)
            }
            let other = await #expect(throws: AWSServiceError.self) {
                try await AuroraTestSupport.directory.cluster("pg", region: "us-east-1", credentials: AuroraTestSupport.credentials)
            }
            return (missing, other)
        }
        #expect(errors.0?.errorDescription == "There’s no Aurora cluster “nope” in us-east-1. Check the cluster’s identifier and the region.")
        #expect(errors.1?.code == "PuggleDB.NotAuroraMySQL" && errors.1?.errorDescription == "“pg” isn’t an Aurora MySQL cluster.")
    }

    @Test("An empty identifier is refused before anything is sent, and sentences name the region as its code: catches every cluster described to find “”")
    func emptyIdentifier() async throws {
        let (errors, calls) = try await AuroraTestSupport.withStub({ _ in
            AuroraFixtures.xmlError("DBClusterNotFoundFault", "DBCluster nope not found.", status: 404)
        }) { stub in
            let empty = await #expect(throws: AWSServiceError.self) {
                try await AuroraTestSupport.directory.cluster("  ", region: "us-east-1", credentials: AuroraTestSupport.credentials)
            }
            let reboot = await #expect(throws: AWSServiceError.self) {
                try await AuroraTestSupport.directory.rebootInstance("", region: "us-east-1", credentials: AuroraTestSupport.credentials)
            }
            #expect(stub.calls.isEmpty)
            let typed = await #expect(throws: AWSServiceError.self) {
                try await AuroraTestSupport.directory.cluster("nope", region: " US-East-1 ", credentials: AuroraTestSupport.credentials)
            }
            return ([empty, reboot, typed], stub.calls)
        }
        #expect(errors.map { $0?.errorDescription } == ["Enter the cluster’s identifier.", "Enter the instance’s identifier.",
                                                         "There’s no Aurora cluster “nope” in us-east-1. Check the cluster’s identifier and the region."])
        #expect(calls.count == 1 && calls[0].region == "us-east-1")
    }

    // MARK: Actions

    @Test("A failover names the cluster and the target, returns the cluster failing over, and is never sent twice after a server error: catches two failovers")
    func failover() async throws {
        let replies = LockedValue([TestHTTPServer.Response(status: 503)])
        let (cluster, calls, error) = try await AuroraTestSupport.withStub({ _ in
            replies.withLock { $0.isEmpty ? AuroraFixtures.rds("FailoverDBCluster", AuroraFixtures.cluster("puggledb-test", status: "failing-over",
                members: [("puggledb-test-instance-1", true, 0), ("puggledb-test-instance-2", false, 15)])) : $0.removeFirst() }
        }) { stub in
            let error = await #expect(throws: AWSServiceError.self) {
                try await AuroraTestSupport.directory.failover(cluster: "puggledb-test", to: nil, region: "us-east-1", credentials: AuroraTestSupport.credentials)
            }
            let cluster = try await AuroraTestSupport.directory.failover(cluster: "puggledb-test", to: "puggledb-test-instance-2", region: "us-east-1",
                                                                         credentials: AuroraTestSupport.credentials)
            return (cluster, stub.calls, error)
        }
        #expect(error?.status == 503 && error?.errorDescription == "AWS couldn’t answer just now (ServiceUnavailable). Try again in a moment.")
        #expect(calls.count == 2 && calls.allSatisfy { $0.action == "FailoverDBCluster" && $0.form["DBClusterIdentifier"] == "puggledb-test" })
        #expect(calls[0].form["TargetDBInstanceIdentifier"] == nil && calls[1].form["TargetDBInstanceIdentifier"] == "puggledb-test-instance-2")
        #expect(cluster.status == "failing-over" && cluster.members.count == 2 && cluster.instances.isEmpty)
    }

    @Test("A failover AWS refuses for the cluster’s state or a missing target says so: catches a raw fault code after Fail Over")
    func failoverRefusals() async throws {
        let errors = try await AuroraTestSupport.withStub({ call in
            call.form["TargetDBInstanceIdentifier"] == "ghost"
                ? AuroraFixtures.xmlError("DBInstanceNotFoundFault", "DBInstance ghost not found.", status: 404)
                : AuroraFixtures.xmlError("InvalidDBClusterStateFault", "Cluster is in failing-over state", status: 400)
        }) { _ in
            let busy = await #expect(throws: AWSServiceError.self) {
                try await AuroraTestSupport.directory.failover(cluster: "puggledb-test", to: nil, region: "us-east-1", credentials: AuroraTestSupport.credentials)
            }
            let ghost = await #expect(throws: AWSServiceError.self) {
                try await AuroraTestSupport.directory.failover(cluster: "puggledb-test", to: "ghost", region: "us-east-1", credentials: AuroraTestSupport.credentials)
            }
            return (busy, ghost)
        }
        #expect(errors.0?.errorDescription?.hasPrefix("The cluster isn’t ready for that right now") == true)
        #expect(errors.1?.errorDescription == "There’s no database instance “ghost” in us-east-1. Check the instance’s identifier and the region.")
    }

    @Test("A reboot names the instance and returns it rebooting: catches the wrong instance rebooted")
    func reboot() async throws {
        let (instance, calls) = try await AuroraTestSupport.withStub({ _ in
            AuroraFixtures.rds("RebootDBInstance", AuroraFixtures.instance("puggledb-test-instance-2", cluster: "puggledb-test", status: "rebooting"))
        }) { stub in
            (try await AuroraTestSupport.directory.rebootInstance("puggledb-test-instance-2", region: "us-east-1", credentials: AuroraTestSupport.credentials),
             stub.calls)
        }
        #expect(calls.map(\.action) == ["RebootDBInstance"] && calls[0].form["DBInstanceIdentifier"] == "puggledb-test-instance-2")
        #expect(instance.id == "puggledb-test-instance-2" && instance.status == "rebooting")
    }

    @Test("A reply that isn’t the action’s XML is a sentence, not a crash or an empty list: catches a proxy’s page read as no clusters")
    func unreadableReply() async throws {
        let error = try await AuroraTestSupport.withStub({ _ in
            TestHTTPServer.Response(status: 200, headers: ["Content-Type": "text/html"], body: Data("<html><body>Sign in to the proxy</body></html>".utf8))
        }) { _ in
            await #expect(throws: AWSServiceError.self) {
                try await AuroraTestSupport.directory.clusters(region: "us-east-1", credentials: AuroraTestSupport.credentials)
            }
        }
        #expect(error?.errorDescription == "AWS’s reply to rds:DescribeDBClusters couldn’t be read.")
    }

    // MARK: Requests

    @Test("Request bodies number filters as the protocol does and encode every value: catches a filter AWS ignores or a marker cut at “+”")
    func formEncoding() {
        let body = String(decoding: RDSQuery.form("DescribeDBInstances", RDSQuery.filters([("db-cluster-id", ["a", "b c"])]) + [("Marker", "x+y/z=")]),
                          as: UTF8.self)
        #expect(body == "Action=DescribeDBInstances&Version=2014-10-31&Filters.Filter.1.Name=db-cluster-id&Filters.Filter.1.Values.Value.1=a"
            + "&Filters.Filter.1.Values.Value.2=b%20c&Marker=x%2By%2Fz%3D")
        #expect(AWSARN("arn:aws:rds:eu-west-1:123456789012:cluster:puggledb-eu")?.resourceName == "puggledb-eu")
        #expect(AWSARN("arn:aws:secretsmanager:us-east-1:123456789012:secret:rds!cluster-a:b")?.resourceName == "rds!cluster-a:b")
        #expect(AWSARN("puggledb-test") == nil && AWSARN("arn:aws:rds") == nil)
    }
}
