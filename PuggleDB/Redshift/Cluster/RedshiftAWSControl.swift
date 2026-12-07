import Foundation
import PuggleDBKit

/// The AWS calls a Redshift window's tools make about a connection's cluster or workgroup: Amazon Redshift's for a
/// provisioned cluster (its status, pausing, resuming, resizing and rebooting it, its snapshots) and Redshift
/// Serverless's for a workgroup (its status and settings, its capacity, its namespace and its snapshots). The
/// connection's AWS client makes them (`RedshiftAWSClient`); in debug builds the made-up account's control plane answers
/// for a made-up connection (`SampleRedshiftControlPlane`). Tools get one from
/// `RedshiftWindowController.redshiftAWSControl(for:)`.
///
/// Each call throws what the client throws: `AWSServiceError`, whose description is AWS's refusal in a sentence, or
/// `DatabaseError` with a sentence saying what's missing.
nonisolated protocol RedshiftAWSControl: Sendable {
    /// The AWS Region the calls go to.
    var region: String { get }

    // MARK: Provisioned clusters

    /// The cluster as AWS describes it now (`DescribeClusters`).
    func cluster(_ identifier: String) async throws -> RedshiftAWSCluster
    /// The identifier of the cluster a custom domain name belongs to.
    func clusterIdentifier(forCustomDomain domain: String) async throws -> String
    func pauseCluster(_ identifier: String) async throws -> RedshiftAWSCluster
    func resumeCluster(_ identifier: String) async throws -> RedshiftAWSCluster
    func rebootCluster(_ identifier: String) async throws -> RedshiftAWSCluster
    func resizeCluster(_ identifier: String, to resize: RedshiftAWSResize) async throws -> RedshiftAWSCluster
    /// The latest resize's progress (`DescribeResize`); nil when the cluster has never been resized.
    func resizeProgress(_ identifier: String) async throws -> RedshiftAWSResizeProgress?
    func cancelResize(_ identifier: String) async throws -> RedshiftAWSResizeProgress
    /// The node types and counts the cluster can be resized to (`DescribeNodeConfigurationOptions`).
    func resizeOptions(_ identifier: String) async throws -> [RedshiftAWSNodeOption]
    /// The cluster's snapshots, newest first; only `manual` or `automated` ones when `type` says.
    func clusterSnapshots(_ identifier: String, type: String?) async throws -> [RedshiftAWSClusterSnapshot]
    func createClusterSnapshot(of identifier: String, name: String, retentionDays: Int?) async throws -> RedshiftAWSClusterSnapshot

    // MARK: Serverless

    /// The workgroup as AWS describes it now (`GetWorkgroup`), with its settings (`configParameters`).
    func workgroup(_ name: String) async throws -> RedshiftAWSWorkgroup
    /// The name of the workgroup a custom domain name belongs to.
    func workgroupName(forCustomDomain domain: String) async throws -> String
    /// Sets the base and maximum capacity, one `UpdateWorkgroup` each, waiting between them until the workgroup is
    /// available again (asked every `pollInterval`, for up to `timeout`).
    func setCapacity(of workgroup: RedshiftAWSWorkgroup, base: Int?, max: Int?, pollInterval: Duration, timeout: Duration) async throws
        -> RedshiftAWSWorkgroup
    /// The namespace as AWS describes it now (`GetNamespace`).
    func namespace(_ name: String) async throws -> RedshiftAWSNamespace
    /// The namespace's snapshots, newest first.
    func serverlessSnapshots(of namespace: String) async throws -> [RedshiftAWSServerlessSnapshot]
    func createServerlessSnapshot(of namespace: String, name: String, retentionDays: Int?) async throws -> RedshiftAWSServerlessSnapshot
}

nonisolated extension RedshiftAWSClient: RedshiftAWSControl {}

nonisolated extension RedshiftAWSControl {
    /// The identifier of the cluster, or the name of the workgroup, a connection's settings point at: the one they name,
    /// else the one AWS says their custom domain belongs to. Throws a sentence when they name neither.
    func name(of target: RedshiftAWSTarget) async throws -> String {
        if !target.name.isEmpty { return target.name }
        guard let domain = target.customDomain else {
            throw DatabaseError.configuration(message: target.isServerless
                ? "Enter the Redshift Serverless workgroup’s name in the connection’s settings."
                : "Enter the Amazon Redshift cluster’s identifier in the connection’s settings.")
        }
        return target.isServerless ? try await workgroupName(forCustomDomain: domain) : try await clusterIdentifier(forCustomDomain: domain)
    }
}

extension RedshiftWindowController {
    /// What a connection's cluster and workgroup tools make their AWS calls with: the connection's AWS client
    /// (`redshiftAWSClient(for:)`); nil when the connection has no AWS settings. In debug builds a made-up connection
    /// (signed in to the made-up account) gets the made-up account's control plane instead, so its tools work without
    /// AWS, unless a self-test has turned that off (`SampleRedshiftControlPlane.answers`).
    ///
    /// Throws what `redshiftAWSClient(for:)` throws: a sentence saying what's missing, or AWS's refusal of a named AWS
    /// profile's sign-in.
    func redshiftAWSControl(for connection: RelationalOpenConnection) async throws -> (any RedshiftAWSControl)? {
        #if DEBUG
        if SampleRedshiftControlPlane.serves(connection) {
            let plane = SampleRedshiftControlPlane.shared
            return plane.answers ? plane : nil
        }
        #endif
        return try await redshiftAWSClient(for: connection)
    }
}
