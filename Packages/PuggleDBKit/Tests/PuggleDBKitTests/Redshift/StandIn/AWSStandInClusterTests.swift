import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// PuggleDB's own Amazon Redshift client against the local Redshift stand-in's fake AWS endpoint: every cluster call it
/// makes, the states clusters move through on the stand-in's short timers, and the temporary database credentials the
/// fronts take.
@Suite("Redshift stand-in AWS: clusters", .serialized, .timeLimit(.minutes(1)))
struct RedshiftStandInAWSClusterTests {
    typealias Support = RedshiftStandInAWSTestSupport

    @Test("The Kit lists and describes the seeded clusters as Redshift describes them, and a missing one is ClusterNotFound: catches the Kit and the stand-in reading Redshift's XML differently")
    func describe() async throws {
        try await Support.withStandIn { standIn, host in
            let client = Support.client(standIn)
            let clusters = try await client.clusters()
            #expect(clusters.map(\.identifier) == ["puggledb-test", "puggledb-paused"])
            #expect(clusters.map(\.status) == ["available", "paused"] && clusters[1].isPaused && clusters[1].canResume)
            let cluster = try await client.cluster("puggledb-test")
            #expect(cluster.nodeType == "rg.large" && cluster.numberOfNodes == 1 && cluster.nodes.map(\.role) == ["SHARED"])
            #expect(cluster.address == standIn.configuration.host(ofCluster: "puggledb-test") && cluster.port == 5439)
            #expect(cluster.adminUser == "puggle_admin" && cluster.databaseName == "dev" && cluster.canPause && cluster.isAvailable)
            #expect(cluster.tags == [RedshiftAWSTag(key: "purpose", value: "puggledb-tests")])
            #expect(cluster.iamRoleARNs == ["arn:aws:iam::123456789012:role/puggledb-copy"])
            #expect(cluster.adminPasswordSecretARN?.contains(":secret:redshift!puggledb-test-puggle_admin-") == true)
            #expect(cluster.namespaceARN?.hasPrefix("arn:aws:redshift:us-east-1:123456789012:namespace:") == true)
            #expect(cluster.createdAt != nil && cluster.nextMaintenance != nil && cluster.pending.isEmpty && cluster.resize == nil)
            let missing = await Support.awsError { try await client.cluster("puggledb-nope") }
            #expect(missing?.code == "ClusterNotFound" && missing?.status == 404 && missing?.isNotFound == true)
            let other = await Support.awsError { try await RedshiftAWSClient(region: "eu-west-1", credentials: standIn.configuration.credentials).cluster("puggledb-test") }
            #expect(other?.code == "ClusterNotFound")
            #expect(await Support.requests(host).prefix(3) == ["redshift DescribeClusters 200", "redshift DescribeClusters 200", "redshift DescribeClusters 404"])
        }
    }

    @Test("Pausing ends the cluster's sessions and moves it through pausing to paused, resuming through resuming to available, and rebooting through rebooting, each recorded: catches the console's buttons never tested against AWS's states")
    func pauseResumeReboot() async throws {
        try await Support.withStandIn { standIn, host in
            let client = Support.client(standIn)
            let pausing = try await client.pauseCluster("puggledb-test")
            #expect(pausing.status == "pausing" && pausing.connectionBlocker != nil)
            let twice = await Support.awsError { try await client.pauseCluster("puggledb-test") }
            #expect(twice?.code == "InvalidClusterState")
            let paused = try await Support.waitFor({ try await client.cluster("puggledb-test") }, until: { $0.isPaused })
            #expect(paused.isPaused)
            #expect(await host.controlPlane.admission(to: "puggledb-test", deployment: .provisioned, at: Date()) == .closed(status: "paused"))
            let resuming = try await client.resumeCluster("puggledb-test")
            #expect(resuming.status == "resuming")
            _ = try await Support.waitFor({ try await client.cluster("puggledb-test") }, until: { $0.isAvailable })
            let rebooting = try await client.rebootCluster("puggledb-test")
            #expect(rebooting.status == "rebooting" && rebooting.unavailableSentence != nil)
            let available = try await Support.waitFor({ try await client.cluster("puggledb-test") }, until: { $0.isAvailable })
            #expect(available.isAvailable)
            let ended = await host.endedSessions
            #expect(ended.map(\.reason) == ["The cluster is pausing.", "The cluster is rebooting."] && ended.allSatisfy { $0.target == "puggledb-test" })
            let states = await Support.states(host).filter { $0.hasPrefix("puggledb-test ") }
            #expect(states == ["puggledb-test pausing", "puggledb-test paused", "puggledb-test resuming", "puggledb-test available",
                               "puggledb-test rebooting", "puggledb-test available"])
            let resumeAvailable = await Support.awsError { try await client.resumeCluster("puggledb-test") }
            #expect(resumeAvailable?.code == "InvalidClusterState")
        }
    }

    @Test("A classic resize shows its progress, table by table, then switches the cluster to the new nodes and ends its sessions; the options stay in the node type's family: catches resize progress the Kit can't read")
    func classicResize() async throws {
        try await Support.withStandIn { standIn, host in
            let client = Support.client(standIn)
            let options = try await client.resizeOptions("puggledb-test")
            #expect(!options.isEmpty && options.allSatisfy { $0.nodeType.hasPrefix("rg.") } && !options.contains { $0.nodeType == "rg.large" && $0.numberOfNodes == 1 })
            #expect(try await client.resizeProgress("puggledb-test") == nil)
            let elastic = await Support.awsError { try await client.resizeCluster("puggledb-test", to: RedshiftAWSResize(numberOfNodes: 2)) }
            #expect(elastic?.code == "UnsupportedOperation" && elastic?.message.contains("classic") == true)
            let resizing = try await client.resizeCluster("puggledb-test", to: RedshiftAWSResize(numberOfNodes: 2, isClassic: true))
            #expect(resizing.status == "resizing" && resizing.pending.numberOfNodes == 2 && resizing.isResizing)
            let progress = try #require(try await client.resizeProgress("puggledb-test"))
            #expect(progress.status == "IN_PROGRESS" && progress.type == "ClassicResize" && progress.targetNumberOfNodes == 2 && progress.isInProgress)
            #expect(progress.totalMB == 2048 && progress.tablesDone.count + progress.tablesInProgress.count + progress.tablesWaiting.count == 7)
            #expect(await host.controlPlane.admission(to: "puggledb-test", deployment: .provisioned, at: Date()) == .readOnly(status: "resizing"))
            let resized = try await Support.waitFor({ try await client.cluster("puggledb-test") }, until: { $0.isAvailable })
            #expect(resized.numberOfNodes == 2 && resized.nodes.map(\.role) == ["LEADER", "COMPUTE-0", "COMPUTE-1"])
            let done = try #require(try await client.resizeProgress("puggledb-test"))
            #expect(done.status == "SUCCEEDED" && done.tablesDone.count == 7 && done.percentDone == 100)
            #expect(await host.endedSessions.map(\.reason) == ["The cluster is switching to its resized nodes."])
        }
    }

    @Test("An elastic resize goes to between half and double the nodes, and a classic resize held in progress can be cancelled back to the old size: catches Cancel Resize sent for a resize that can't be")
    func elasticResizeAndCancel() async throws {
        let clusters = [RedshiftStandInConfiguration.Cluster(identifier: "puggledb-multi", nodeType: "ra3.xlplus", numberOfNodes: 2)]
        try await Support.withStandIn(Support.configuration(clusters: clusters)) { standIn, host in
            let client = Support.client(standIn)
            let tooMany = await Support.awsError { try await client.resizeCluster("puggledb-multi", to: RedshiftAWSResize(numberOfNodes: 5)) }
            #expect(tooMany?.code == "UnsupportedOperation")
            let resizing = try await client.resizeCluster("puggledb-multi", to: RedshiftAWSResize(numberOfNodes: 4))
            #expect(resizing.status == "resizing")
            #expect(try await client.resizeProgress("puggledb-multi")?.type == "ElasticResize")
            let cancelElastic = await Support.awsError { try await client.cancelResize("puggledb-multi") }
            #expect(cancelElastic?.code == "UnsupportedOperation")
            let four = try await Support.waitFor({ try await client.cluster("puggledb-multi") }, until: { $0.isAvailable })
            #expect(four.numberOfNodes == 4)
            await host.withControlPlane { $0.delays.held = ["resizing"] }
            _ = try await client.resizeCluster("puggledb-multi", to: RedshiftAWSResize(nodeType: "ra3.4xlarge", numberOfNodes: 2, isClassic: true))
            let cancelling = try await client.cancelResize("puggledb-multi")
            #expect(cancelling.status == "CANCELLING")
            let back = try await Support.waitFor({ try await client.cluster("puggledb-multi") }, until: { $0.isAvailable })
            #expect(back.numberOfNodes == 4 && back.nodeType == "ra3.xlplus")
            #expect(try await client.resizeProgress("puggledb-multi")?.status == "FAILED")
            let nothing = await Support.awsError { try await client.cancelResize("puggledb-multi") }
            #expect(nothing?.code == "ResizeNotFound")
        }
    }

    @Test("Snapshots: the seeded automated one is listed, a manual one is made, becomes available and is listed newest first, and a taken name or a paused cluster is refused: catches Create Snapshot never seen to finish")
    func snapshots() async throws {
        try await Support.withStandIn { standIn, host in
            let client = Support.client(standIn)
            let seeded = try await client.clusterSnapshots("puggledb-test")
            #expect(seeded.count == 1 && seeded[0].type == "automated" && seeded[0].status == "available" && seeded[0].identifier.hasPrefix("rs:puggledb-test-"))
            let made = try await client.createClusterSnapshot(of: "puggledb-test", name: "puggledb-before-change", retentionDays: 7)
            #expect(made.status == "creating" && made.isManual && made.retentionDays == 7 && made.clusterIdentifier == "puggledb-test")
            let taken = await Support.awsError { try await client.createClusterSnapshot(of: "puggledb-test", name: "puggledb-before-change") }
            #expect(taken?.code == "ClusterSnapshotAlreadyExists")
            let paused = await Support.awsError { try await client.createClusterSnapshot(of: "puggledb-paused", name: "puggledb-paused-copy") }
            #expect(paused?.code == "InvalidClusterState")
            let manual = try await Support.waitFor({ try await client.clusterSnapshots("puggledb-test", type: "manual") }, until: { $0.first?.status == "available" })
            #expect(manual.map(\.identifier) == ["puggledb-before-change"] && manual[0].status == "available")
            #expect(try await client.clusterSnapshots("puggledb-test").map(\.identifier).first == "puggledb-before-change")
            #expect(await Support.states(host).contains("puggledb-before-change available"))
        }
    }

    @Test("Temporary database credentials: a database user's (made on first use, in groups, for one database and a duration), the IAM identity's, a workgroup's through redshift-serverless-, and a custom domain's whatever its case, each kept for the fronts: catches credentials the fronts wouldn't take")
    func credentials() async throws {
        try await Support.withStandIn { standIn, host in
            let client = Support.client(standIn)
            let start = Date()
            let user = try await client.databaseCredentials(for: .cluster("puggledb-test"), as: .databaseUser("alice", autoCreate: true, groups: ["puggle_readers"]),
                                                            database: "dev", durationSeconds: 1800)
            #expect(user.user == "IAMA:alice" && !user.password.isEmpty && abs(user.expiration.timeIntervalSince(start) - 1800) < 30)
            let iam = try await client.databaseCredentials(for: .cluster("puggledb-test"), as: .iamIdentity)
            #expect(iam.user == "IAM:puggledb-tester" && iam.nextRefresh != nil)
            let serverless = try await client.databaseCredentials(for: .workgroup("puggledb-wg"), as: .databaseUser("puggle"))
            #expect(serverless.user == "IAM:puggle")
            await host.withControlPlane { plane in
                if let index = plane.clusters.firstIndex(where: { $0.identifier == "puggledb-test" }) { plane.clusters[index].customDomainName = "Warehouse.PuggleDB.test" }
            }
            #expect(try await client.clusterIdentifier(forCustomDomain: "warehouse.puggledb.test") == "puggledb-test")
            let domain = try await client.databaseCredentials(for: .cluster("", customDomain: "warehouse.puggledb.test"), as: .databaseUser("puggle"))
            #expect(domain.user == "IAM:puggle")
            let issued = await host.credentials
            #expect(issued.count == 4)
            #expect(issued[0].source == .clusterCredentials && issued[0].sessionUser == "alice" && issued[0].createsUser && issued[0].groups == ["puggle_readers"])
            #expect(issued[0].database == "dev" && issued[0].target == "puggledb-test" && issued[0].deployment == .provisioned && issued[0].password == user.password)
            #expect(issued[0].requestedBy == "arn:aws:iam::123456789012:user/puggledb-tester")
            #expect(issued[1].source == .clusterCredentialsWithIAM && issued[1].sessionUser == "IAM:puggledb-tester" && issued[1].createsUser)
            #expect(issued[2].target == "puggledb-wg" && issued[2].deployment == .serverless && !issued[2].createsUser)
            #expect(issued[3].target == "puggledb-test" && issued[3].signsIn(to: "puggledb-test", deployment: .provisioned))
            let badUser = await Support.awsError { try await client.databaseCredentials(for: .cluster("puggledb-test"), as: .databaseUser("1puggle")) }
            #expect(badUser?.code == "InvalidParameterValue")
            let noDomain = await Support.awsError { try await client.databaseCredentials(for: .cluster("", customDomain: "nowhere.puggledb.test"), as: .databaseUser("puggle")) }
            #expect(noDomain != nil)
            let endpoint = try await client.endpoint(of: .cluster("puggledb-test"))
            #expect(endpoint.host == standIn.configuration.host(ofCluster: "puggledb-test") && endpoint.port == 5439)
            #expect(await client.unavailability(of: .cluster("puggledb-paused"))?.contains("paused") == true)
        }
    }
}
