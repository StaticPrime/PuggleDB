import Foundation
import Testing
@testable import PuggleDBKit

/// The cluster tools' Amazon Redshift API calls: describing clusters, pausing, resuming, rebooting and resizing them,
/// and their snapshots. Every request goes to a scripted AWS endpoint on 127.0.0.1.
@Suite("Redshift cluster tools' AWS calls", .timeLimit(.minutes(1)))
struct RedshiftAWSClusterTests {
    typealias Support = RedshiftAWSTestSupport

    /// Everything a resizing cluster's description may hold beyond the basics.
    static let resizingExtras = """
        <PendingModifiedValues><NodeType>ra3.4xlarge</NodeType><NumberOfNodes>4</NumberOfNodes><ClusterType>multi-node</ClusterType></PendingModifiedValues>
        <ResizeInfo><AllowCancelResize>true</AllowCancelResize><ResizeType>ClassicResize</ResizeType></ResizeInfo>
        <DataTransferProgress><Status>transferringdata</Status><TotalDataInMegaBytes>2048</TotalDataInMegaBytes>
          <DataTransferredInMegaBytes>512</DataTransferredInMegaBytes><EstimatedTimeToCompletionInSeconds>600</EstimatedTimeToCompletionInSeconds>
        </DataTransferProgress>
        <ClusterNodes>
          <member><NodeRole>LEADER</NodeRole><PrivateIPAddress>10.0.0.10</PrivateIPAddress></member>
          <member><NodeRole>COMPUTE-0</NodeRole><PrivateIPAddress>10.0.0.11</PrivateIPAddress><PublicIPAddress>54.0.0.11</PublicIPAddress></member>
        </ClusterNodes>
        <PendingActions><member>resize</member></PendingActions>
        <IamRoles><ClusterIamRole><IamRoleArn>arn:aws:iam::123456789012:role/RedshiftCopy</IamRoleArn><ApplyStatus>in-sync</ApplyStatus></ClusterIamRole></IamRoles>
        <Tags><Tag><Key>team</Key><Value>analytics</Value></Tag></Tags>
        <PreferredMaintenanceWindow>sun:23:15-mon:03:15</PreferredMaintenanceWindow>
        <NextMaintenanceWindowStartTime>2026-12-13T23:15:00Z</NextMaintenanceWindowStartTime>
        <MaintenanceTrackName>current</MaintenanceTrackName>
        <DeferredMaintenanceWindows><DeferredMaintenanceWindow><DeferMaintenanceIdentifier>dfm-1</DeferMaintenanceIdentifier>
          <DeferMaintenanceStartTime>2026-12-01T00:00:00Z</DeferMaintenanceStartTime><DeferMaintenanceEndTime>2026-12-20T00:00:00Z</DeferMaintenanceEndTime>
        </DeferredMaintenanceWindow></DeferredMaintenanceWindows>
        <ElasticResizeNumberOfNodeOptions>[4,6,8]</ElasticResizeNumberOfNodeOptions>
        <MultiAZ>Disabled</MultiAZ>
        <CustomDomainName>warehouse.example.com</CustomDomainName>
        <TotalStorageCapacityInMegaBytes>134217728</TotalStorageCapacityInMegaBytes>
        <MasterPasswordSecretArn>arn:aws:secretsmanager:us-east-1:123456789012:secret:redshift!examplecluster-awsuser-AbCdEf</MasterPasswordSecretArn>
        """

    @Test("DescribeClusters is read a page at a time with every field the tools show, odd lists and sentinels included: catches a second page of clusters never shown")
    func describeClusters() async throws {
        let (clusters, calls) = try await ScriptedAWSEndpoint.with({ call in
            call.form["Marker"] == nil
                ? Support.clusters([Support.cluster("examplecluster", status: "resizing", availability: "Modifying", extra: Self.resizingExtras)],
                                   marker: "page-2")
                : Support.clusters([Support.cluster("paused-one", status: "paused", availability: "Unavailable")])
        }) { endpoint in
            (try await Support.client().clusters(), endpoint.calls)
        }
        #expect(calls.map { $0.form["Marker"] } == [nil, "page-2"] && calls.allSatisfy { $0.form["MaxRecords"] == "100" && $0.signatureMatches })
        #expect(clusters.map(\.identifier) == ["examplecluster", "paused-one"])
        let cluster = try #require(clusters.first)
        #expect(cluster.status == "resizing" && cluster.availability == "Modifying" && cluster.isResizing && !cluster.canPause)
        #expect(cluster.address == "examplecluster.c0ffee123abc.us-east-1.redshift.amazonaws.com" && cluster.port == 5439)
        #expect(cluster.nodeType == "ra3.xlplus" && cluster.numberOfNodes == 2 && cluster.adminUser == "awsuser" && cluster.databaseName == "dev")
        #expect(cluster.pending == RedshiftAWSCluster.PendingChanges(nodeType: "ra3.4xlarge", numberOfNodes: 4, clusterType: "multi-node"))
        #expect(cluster.resize == RedshiftAWSCluster.ResizeInfo(type: "ClassicResize", allowsCancel: true))
        #expect(cluster.dataTransfer?.transferredMB == 512 && cluster.dataTransfer?.estimatedSecondsLeft == 600)
        #expect(cluster.nodes.map(\.role) == ["LEADER", "COMPUTE-0"] && cluster.nodes[1].publicIPAddress == "54.0.0.11")
        #expect(cluster.pendingActions == ["resize"] && cluster.iamRoleARNs == ["arn:aws:iam::123456789012:role/RedshiftCopy"])
        #expect(cluster.tags == [RedshiftAWSTag(key: "team", value: "analytics")] && cluster.elasticResizeNodeCounts == [4, 6, 8])
        #expect(cluster.maintenanceWindow == "sun:23:15-mon:03:15" && cluster.maintenanceTrack == "current" && cluster.deferredMaintenance.count == 1)
        #expect(cluster.nextMaintenance == Date(timeIntervalSince1970: 1_797_203_700))
        #expect(cluster.isMultiAZ == false && cluster.customDomainName == "warehouse.example.com" && cluster.storageCapacityMB == 134_217_728)
        #expect(cluster.manualSnapshotRetentionDays == -1 && cluster.automatedSnapshotRetentionDays == 1 && cluster.version == "1.0")
        #expect(cluster.adminPasswordSecretARN?.contains("redshift!examplecluster") == true && cluster.isEncrypted && !cluster.usesHSM)
        #expect(cluster.createdAt.map { abs($0.timeIntervalSince1970 - 1_793_611_800.123) < 0.0005 } == true)
        #expect(clusters[1].isPaused && clusters[1].canResume)
    }

    @Test("One cluster is asked for by its identifier, and one AWS doesn't have says so: catches the tools showing another cluster's status")
    func describeOneCluster() async throws {
        try await ScriptedAWSEndpoint.with({ call in
            call.form["ClusterIdentifier"] == "examplecluster"
                ? Support.clusters([Support.cluster("examplecluster")])
                : Support.clusters([])
        }) { endpoint in
            let client = Support.client()
            let found = try await client.cluster(" examplecluster ")
            #expect(found.identifier == "examplecluster")
            let missing = await #expect(throws: AWSServiceError.self) { try await client.cluster("other") }
            #expect(missing?.isNotFound == true && missing?.errorDescription?.contains("no Amazon Redshift cluster “other”") == true)
            #expect(endpoint.calls.first?.form == ["Action": "DescribeClusters", "Version": "2012-12-01", "ClusterIdentifier": "examplecluster"])
        }
    }

    @Test("Pause, resume and reboot send the cluster, return it as AWS then describes it, and aren't sent twice after a server error: catches a reboot sent again after a 500")
    func clusterActions() async throws {
        let calls = try await ScriptedAWSEndpoint.with({ call in
            switch call.action {
            case "PauseCluster": Support.redshift("PauseCluster", Support.cluster("examplecluster", status: "pausing", availability: "Unavailable"))
            case "ResumeCluster": Support.redshift("ResumeCluster", Support.cluster("examplecluster", status: "resuming", availability: "Unavailable"))
            default: TestHTTPServer.Response(status: 500)
            }
        }) { endpoint in
            let client = Support.client()
            let paused = try await client.pauseCluster("examplecluster")
            #expect(paused.status == "pausing" && paused.connectionBlocker?.contains("is pausing") == true)
            #expect(try await client.resumeCluster("examplecluster").status == "resuming")
            await #expect(throws: AWSServiceError.self) { try await client.rebootCluster("examplecluster") }
            return endpoint.calls
        }
        #expect(calls.map(\.action) == ["PauseCluster", "ResumeCluster", "RebootCluster"])
        #expect(calls.allSatisfy { $0.form["ClusterIdentifier"] == "examplecluster" && $0.form.count == 3 })
    }

    @Test("A throttled pause is sent again, since AWS didn't act on it: catches a pause lost to “Rate exceeded”")
    func throttledActionRetried() async throws {
        let replies = LockedValue([Support.redshiftError("Throttling", "Rate exceeded")])
        let calls = try await ScriptedAWSEndpoint.with({ _ in
            replies.withLock { $0.isEmpty ? Support.redshift("PauseCluster", Support.cluster("examplecluster", status: "pausing")) : $0.removeFirst() }
        }) { endpoint in
            _ = try await Support.client().pauseCluster("examplecluster")
            return endpoint.calls
        }
        #expect(calls.count == 2)
    }

    @Test("A resize sends the node type, count, cluster type and classic choice; its progress and options are read, and no resize reads as none: catches a resize to one node sent as multi-node")
    func resize() async throws {
        let progress = """
            <TargetNodeType>ra3.4xlarge</TargetNodeType><TargetNumberOfNodes>4</TargetNumberOfNodes><TargetClusterType>multi-node</TargetClusterType>
            <Status>IN_PROGRESS</Status><ResizeType>ClassicResize</ResizeType><ProgressInMegaBytes>512</ProgressInMegaBytes>
            <TotalResizeDataInMegaBytes>2048</TotalResizeDataInMegaBytes><DataTransferProgressPercent>25.0</DataTransferProgressPercent>
            <ImportTablesCompleted><member>public.sales</member></ImportTablesCompleted><ImportTablesInProgress><member>public.events</member></ImportTablesInProgress>
            <ImportTablesNotStarted/><Message>Resize in progress.</Message>
            """
        let calls = try await ScriptedAWSEndpoint.with({ call in
            switch (call.action, call.form["ClusterIdentifier"]) {
            case ("ResizeCluster", _): Support.redshift("ResizeCluster", Support.cluster("examplecluster", status: "resizing"))
            case ("DescribeResize", "never"?): Support.redshiftError("ResizeNotFound", "No resize found.", status: 404)
            case ("DescribeResize", _): Support.redshift("DescribeResize", progress)
            case ("CancelResize", _): Support.redshift("CancelResize", progress.replacingOccurrences(of: "IN_PROGRESS", with: "CANCELLING"))
            default: Support.redshift("DescribeNodeConfigurationOptions", """
                <NodeConfigurationOptionList>
                  <NodeConfigurationOption><NodeType>ra3.xlplus</NodeType><NumberOfNodes>4</NumberOfNodes><EstimatedDiskUtilizationPercent>12.5</EstimatedDiskUtilizationPercent><Mode>standard</Mode></NodeConfigurationOption>
                  <NodeConfigurationOption><NodeType>ra3.4xlarge</NodeType><NumberOfNodes>2</NumberOfNodes></NodeConfigurationOption>
                </NodeConfigurationOptionList>
                """)
            }
        }) { endpoint in
            let client = Support.client()
            _ = try await client.resizeCluster("examplecluster", to: RedshiftAWSResize(nodeType: "ra3.4xlarge", numberOfNodes: 4, isClassic: true))
            _ = try await client.resizeCluster("examplecluster", to: RedshiftAWSResize(numberOfNodes: 1))
            let current = try #require(try await client.resizeProgress("examplecluster"))
            #expect(current.isInProgress && current.targetNumberOfNodes == 4 && current.percentDone == 25 && current.totalMB == 2048)
            #expect(current.tablesDone == ["public.sales"] && current.tablesInProgress == ["public.events"] && current.tablesWaiting.isEmpty)
            #expect(current.message == "Resize in progress." && current.type == "ClassicResize")
            #expect(try await client.resizeProgress("never") == nil)
            #expect(try await client.cancelResize("examplecluster").status == "CANCELLING")
            let options = try await client.resizeOptions("examplecluster")
            #expect(options == [RedshiftAWSNodeOption(nodeType: "ra3.xlplus", numberOfNodes: 4, estimatedDiskUtilizationPercent: 12.5, mode: "standard"),
                                RedshiftAWSNodeOption(nodeType: "ra3.4xlarge", numberOfNodes: 2)])
            return endpoint.calls
        }
        #expect(calls[0].form == ["Action": "ResizeCluster", "Version": "2012-12-01", "ClusterIdentifier": "examplecluster", "NodeType": "ra3.4xlarge",
                                  "ClusterType": "multi-node", "NumberOfNodes": "4", "Classic": "true"])
        #expect(calls[1].form["ClusterType"] == "single-node" && calls[1].form["NodeType"] == nil && calls[1].form["Classic"] == nil)
        #expect(calls.last?.form["ActionType"] == "resize-cluster" && calls.last?.form["MaxRecords"] == "100")
    }

    @Test("Snapshots are listed newest first with AWS's -1 read as unknown, and made with their name and retention after the name is checked: catches “-1 MB” in the snapshot list")
    func snapshots() async throws {
        let calls = try await ScriptedAWSEndpoint.with({ call in
            switch call.action {
            case "DescribeClusterSnapshots":
                Support.redshift("DescribeClusterSnapshots", "<Snapshots>" + Support.snapshot("older", created: "2026-11-30T04:31:08Z")
                    + Support.snapshot("rs:examplecluster-2026-12-01", type: "automated", retention: "-1")
                    + Support.snapshot("making", created: "2026-12-02T10:00:00Z", status: "creating", size: "-1.0", secondsLeft: "-1", retention: "7")
                    + "</Snapshots>")
            case "CreateClusterSnapshot" where call.form["SnapshotIdentifier"] == "taken":
                Support.redshiftError("ClusterSnapshotAlreadyExists", "Cannot create the snapshot because a snapshot with the identifier taken already exists.")
            default:
                Support.redshift("CreateClusterSnapshot", Support.snapshot("before-resize", status: "creating", size: "-1.0", secondsLeft: "-1", retention: "30"))
            }
        }) { endpoint in
            let client = Support.client()
            let snapshots = try await client.clusterSnapshots("examplecluster", type: "manual")
            #expect(snapshots.map(\.identifier) == ["making", "rs:examplecluster-2026-12-01", "older"])
            let making = snapshots[0]
            #expect(making.totalSizeMB == nil && making.estimatedSecondsLeft == nil && making.retentionDays == 7 && making.status == "creating")
            #expect(snapshots[1].retentionDays == nil && !snapshots[1].isManual && snapshots[2].isManual && snapshots[2].totalSizeMB == 1024.5)
            #expect(snapshots[2].tags == [RedshiftAWSTag(key: "team", value: "analytics")] && snapshots[2].engineVersion == "1.0.15503")
            let made = try await client.createClusterSnapshot(of: "examplecluster", name: "before-resize", retentionDays: 30)
            #expect(made.identifier == "before-resize" && made.status == "creating" && made.retentionDays == 30)
            let taken = await #expect(throws: AWSServiceError.self) { try await client.createClusterSnapshot(of: "examplecluster", name: "taken") }
            #expect(taken?.errorDescription == "There’s already a snapshot named “taken” in us-east-1. Choose another name.")
            let badName = await #expect(throws: AWSServiceError.self) { try await client.createClusterSnapshot(of: "examplecluster", name: "Before Resize") }
            #expect(badName?.errorDescription == "A snapshot’s name can hold only lower-case letters, digits and hyphens.")
            return endpoint.calls
        }
        #expect(calls.count == 3)
        #expect(calls[0].form["ClusterIdentifier"] == "examplecluster" && calls[0].form["SnapshotType"] == "manual" && calls[0].form["MaxRecords"] == "100")
        #expect(calls[1].form == ["Action": "CreateClusterSnapshot", "Version": "2012-12-01", "SnapshotIdentifier": "before-resize",
                                  "ClusterIdentifier": "examplecluster", "ManualSnapshotRetentionPeriod": "30"])
    }

    @Test("A snapshot's name is checked against AWS's rules: catches names AWS refuses only after a round trip")
    func snapshotNames() {
        #expect(RedshiftAWSClient.snapshotNameProblem("before-resize-2026") == nil)
        #expect(RedshiftAWSClient.snapshotNameProblem("") == "Enter a name for the snapshot.")
        #expect(RedshiftAWSClient.snapshotNameProblem("2026-before")?.contains("start with a letter") == true)
        #expect(RedshiftAWSClient.snapshotNameProblem("a--b")?.contains("two hyphens") == true)
        #expect(RedshiftAWSClient.snapshotNameProblem("ends-")?.contains("end with a hyphen") == true)
        #expect(RedshiftAWSClient.snapshotNameProblem(String(repeating: "a", count: 256))?.contains("255") == true)
    }
}
