import Foundation
@testable import PuggleDBKit

/// Shared by the Redshift AWS suites: a client that sends to the scripted endpoint with short waits, and replies shaped
/// like AWS's for clusters, snapshots, workgroups and the rest. The names, hosts and keys are made up.
enum RedshiftAWSTestSupport {
    /// The Amazon Redshift API's XML namespace.
    static let namespace = "http://redshift.amazonaws.com/doc/2012-12-01/"

    /// A client in `region` signed with the test keys, waiting only briefly before trying again.
    static func client(region: String = "us-east-1", credentials: AWSCredentials = AuroraTestSupport.credentials) -> RedshiftAWSClient {
        var client = RedshiftAWSClient(region: region, credentials: credentials)
        client.http = AuroraTestSupport.http
        return client
    }

    /// A 200 reply to an Amazon Redshift API action.
    static func redshift(_ action: String, _ result: String) -> TestHTTPServer.Response {
        AWSReplies.query(action, result, namespace: namespace)
    }

    /// An Amazon Redshift API error.
    static func redshiftError(_ code: String, _ message: String, status: Int = 400) -> TestHTTPServer.Response {
        AWSReplies.xmlError(code, message, status: status)
    }

    /// A `<Cluster>` element, with `extra` elements inside it (whose `PendingModifiedValues` and `Tags` replace the empty
    /// ones it otherwise has).
    static func cluster(_ identifier: String, status: String = "available", availability: String = "Available", nodeType: String = "ra3.xlplus",
                        nodes: Int = 2, address: String? = nil, port: Int = 5439, extra: String = "") -> String {
        let host = address ?? identifier + ".c0ffee123abc.us-east-1.redshift.amazonaws.com"
        let pending = extra.contains("<PendingModifiedValues>") ? "" : "<PendingModifiedValues/>"
        let tags = extra.contains("<Tags>") ? "" : "<Tags/>"
        return """
            <Cluster>
              <ClusterIdentifier>\(identifier)</ClusterIdentifier>
              <NodeType>\(nodeType)</NodeType>
              <ClusterStatus>\(status)</ClusterStatus>
              <ClusterAvailabilityStatus>\(availability)</ClusterAvailabilityStatus>
              <MasterUsername>awsuser</MasterUsername>
              <DBName>dev</DBName>
              <Endpoint><Address>\(host)</Address><Port>\(port)</Port><VpcEndpoints/></Endpoint>
              <ClusterCreateTime>2026-11-02T09:30:00.123Z</ClusterCreateTime>
              <AutomatedSnapshotRetentionPeriod>1</AutomatedSnapshotRetentionPeriod>
              <ManualSnapshotRetentionPeriod>-1</ManualSnapshotRetentionPeriod>
              \(pending)
              <NumberOfNodes>\(nodes)</NumberOfNodes>
              <PubliclyAccessible>false</PubliclyAccessible>
              <Encrypted>true</Encrypted>
              <ClusterVersion>1.0</ClusterVersion>
              <ClusterRevisionNumber>11978</ClusterRevisionNumber>
              \(tags)
              \(extra)
            </Cluster>
            """
    }

    /// A `DescribeClusters` reply with `clusters`, and the marker for the next page when there is one.
    static func clusters(_ clusters: [String], marker: String? = nil) -> TestHTTPServer.Response {
        redshift("DescribeClusters", "<Clusters>" + clusters.joined() + "</Clusters>" + (marker.map { "<Marker>\($0)</Marker>" } ?? ""))
    }

    /// A `<Snapshot>` element.
    static func snapshot(_ identifier: String, cluster: String = "examplecluster", created: String = "2026-12-01T04:31:08.442Z", status: String = "available",
                         type: String = "manual", size: String = "1024.5", secondsLeft: String = "0", retention: String = "-1") -> String {
        """
        <Snapshot>
          <SnapshotIdentifier>\(identifier)</SnapshotIdentifier>
          <ClusterIdentifier>\(cluster)</ClusterIdentifier>
          <SnapshotCreateTime>\(created)</SnapshotCreateTime>
          <Status>\(status)</Status>
          <SnapshotType>\(type)</SnapshotType>
          <NodeType>ra3.xlplus</NodeType>
          <NumberOfNodes>2</NumberOfNodes>
          <DBName>dev</DBName>
          <Encrypted>true</Encrypted>
          <TotalBackupSizeInMegaBytes>\(size)</TotalBackupSizeInMegaBytes>
          <ActualIncrementalBackupSizeInMegaBytes>\(size)</ActualIncrementalBackupSizeInMegaBytes>
          <EstimatedSecondsToCompletion>\(secondsLeft)</EstimatedSecondsToCompletion>
          <ManualSnapshotRetentionPeriod>\(retention)</ManualSnapshotRetentionPeriod>
          <EngineFullVersion>1.0.15503</EngineFullVersion>
          <Tags><Tag><Key>team</Key><Value>analytics</Value></Tag></Tags>
        </Snapshot>
        """
    }

    /// A workgroup's JSON object.
    static func workgroup(_ name: String, namespace: String = "default-namespace", status: String = "AVAILABLE", base: Int = 128, max: Int = 512,
                          port: Int = 5439) -> String {
        """
        {"workgroupName": "\(name)", "workgroupId": "875083e4-0000-4000-8000-00000000c0de",
         "workgroupArn": "arn:aws:redshift-serverless:us-east-1:123456789012:workgroup/875083e4-0000-4000-8000-00000000c0de",
         "namespaceName": "\(namespace)", "status": "\(status)", "baseCapacity": \(base), "maxCapacity": \(max), "port": \(port),
         "endpoint": {"address": "\(name).123456789012.us-east-1.redshift-serverless.amazonaws.com", "port": \(port), "vpcEndpoints": []},
         "creationDate": "2026-10-05T17:21:56.123456Z", "publiclyAccessible": false, "enhancedVpcRouting": true,
         "configParameters": [{"parameterKey": "datestyle", "parameterValue": "ISO, MDY"}, {"parameterKey": "require_ssl", "parameterValue": "true"}],
         "pricePerformanceTarget": {"status": "ENABLED", "level": 50}, "trackName": "current", "pendingTrackName": "trailing",
         "workgroupVersion": "1.0.88543", "patchVersion": "patch 191", "subnetIds": ["subnet-1"], "securityGroupIds": ["sg-1"]}
        """
    }

    /// A Redshift Serverless snapshot's JSON object.
    static func serverlessSnapshot(_ name: String, created: String, status: String = "AVAILABLE") -> String {
        """
        {"snapshotName": "\(name)", "namespaceName": "default-namespace", "status": "\(status)", "snapshotCreateTime": "\(created)",
         "totalBackupSizeInMegaBytes": 2048.0, "actualIncrementalBackupSizeInMegaBytes": 12.5, "estimatedSecondsToCompletion": -1,
         "snapshotRetentionPeriod": 7, "snapshotRemainingDays": 6, "ownerAccount": "123456789012",
         "snapshotArn": "arn:aws:redshift-serverless:us-east-1:123456789012:snapshot/\(name)"}
        """
    }
}
