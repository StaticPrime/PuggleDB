#if DEBUG
import Foundation
import PuggleDBKit

/// Made-up clusters and workgroups for Choose Cluster… without AWS (`-DBRedshiftChooser sample`, for screenshots, and the
/// main self-test), as AWS would list them in the made-up account's Region (`SampleRedshiftData`): its cluster and its
/// workgroup, both available; a paused cluster and one still being made, which has no endpoint yet; and a workgroup
/// being changed.
nonisolated enum SampleRedshiftChooser {
    static let accessKeyID = "AKIAPUGGLEDBSAMPLE02"
    static let secretAccessKey = "PuggleDBSampleSecretAccessKey000000000002"
    /// The Region the made-up clusters and workgroups are in.
    static let region = SampleRedshiftData.region

    /// Lists the made-up clusters and workgroups, whatever the keys.
    static let loader: RedshiftConnectionClusterChooserModel.Loader = { _ in directory }

    static var directory: RedshiftAWSDirectory {
        RedshiftAWSDirectory(region: region, clusters: clusters, workgroups: workgroups)
    }

    /// The archive cluster's endpoint: paused, it keeps one.
    static let archiveHost = "pugshop-archive.c7xq2ve8lmzk.us-west-2.redshift.amazonaws.com"
    /// The ad hoc workgroup's endpoint.
    static let adhocHost = "pugshop-adhoc.123456789012.us-west-2.redshift-serverless.amazonaws.com"

    static let clusters: [RedshiftAWSCluster] = {
        var pugshop = RedshiftAWSCluster(identifier: SampleRedshiftData.clusterIdentifier, nodeType: SampleRedshiftData.nodeType,
                                         numberOfNodes: SampleRedshiftData.numberOfNodes, address: SampleRedshift.clusterHost,
                                         port: RedshiftProfile.defaultPort)
        pugshop.availability = "Available"
        pugshop.databaseName = "dev"
        var archive = RedshiftAWSCluster(identifier: "pugshop-archive", status: "paused", nodeType: "ra3.4xlarge", numberOfNodes: 4,
                                         address: archiveHost, port: 5440)
        archive.availability = "Unavailable"
        archive.databaseName = "archive"
        var staging = RedshiftAWSCluster(identifier: "pugshop-staging", status: "creating", nodeType: "ra3.large")
        staging.availability = "Unavailable"
        staging.databaseName = "staging"
        return [staging, pugshop, archive]
    }()

    static let workgroups: [RedshiftAWSWorkgroup] = [
        RedshiftAWSWorkgroup(name: "pugshop-adhoc", namespaceName: "pugshop-adhoc-ns", status: "MODIFYING", baseCapacity: 8, maxCapacity: 32,
                             address: adhocHost, port: RedshiftProfile.defaultPort),
        RedshiftAWSWorkgroup(name: SampleRedshiftData.workgroupName, namespaceName: SampleRedshiftData.namespaceName,
                             baseCapacity: SampleRedshiftData.baseCapacity, maxCapacity: 64, address: SampleRedshift.workgroupHost,
                             port: RedshiftProfile.defaultPort),
    ]
}
#endif
