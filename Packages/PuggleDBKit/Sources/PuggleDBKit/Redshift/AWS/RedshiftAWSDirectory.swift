import Foundation

/// The provisioned clusters and Serverless workgroups in one region, as Choose Cluster… lists them for a connection's AWS
/// keys (`RedshiftAWSClient.directory()`): `DescribeClusters`, and `ListWorkgroups`, whose reply holds each workgroup's
/// endpoint. The two are asked for side by side and each on its own, so keys allowed only one of them still list what
/// they may. What couldn't be listed keeps why (`clustersFailure`, `workgroupsFailure`), and `problem` says it in a
/// sentence, naming the IAM actions to allow when AWS refused the keys' permission.
public struct RedshiftAWSDirectory: Sendable {
    /// The region listed: "us-east-1".
    public var region: String
    /// The region's provisioned clusters, in identifier order; empty when they couldn't be listed.
    public var clusters: [RedshiftAWSCluster]
    /// The region's Serverless workgroups, in name order; empty when they couldn't be listed.
    public var workgroups: [RedshiftAWSWorkgroup]
    /// Why the clusters couldn't be listed, when they couldn't.
    public var clustersFailure: (any Error)?
    /// Why the workgroups couldn't be listed, when they couldn't.
    public var workgroupsFailure: (any Error)?

    /// The IAM action that lists the clusters.
    public static let clustersAction = "redshift:DescribeClusters"
    /// The IAM action that lists the workgroups.
    public static let workgroupsAction = "redshift-serverless:ListWorkgroups"

    public init(region: String, clusters: [RedshiftAWSCluster] = [], workgroups: [RedshiftAWSWorkgroup] = [], clustersFailure: (any Error)? = nil,
                workgroupsFailure: (any Error)? = nil) {
        self.region = region
        self.clusters = clusters.sorted { $0.identifier.localizedStandardCompare($1.identifier) == .orderedAscending }
        self.workgroups = workgroups.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        self.clustersFailure = clustersFailure
        self.workgroupsFailure = workgroupsFailure
    }

    /// Whether neither the clusters nor the workgroups could be listed.
    public var listedNothing: Bool { clustersFailure != nil && workgroupsFailure != nil }

    /// What couldn't be listed, and why, in the app's words with AWS's where it gives them; nil when both lists were read.
    /// AWS refusing the keys' permission names the actions to allow. The same trouble for both lists (keys AWS doesn't
    /// take, AWS out of reach) is said once.
    public var problem: String? {
        switch (clustersFailure, workgroupsFailure) {
        case (nil, nil):
            return nil
        case (let clusters?, let workgroups?):
            if Self.isDenied(clusters), Self.isDenied(workgroups) {
                return "These AWS keys aren’t allowed to list the region’s clusters or workgroups. Ask whoever manages the AWS account to allow "
                    + "\(Self.clustersAction) and \(Self.workgroupsAction) for the user or role the keys belong to."
            }
            let first = Self.sentence(clusters), second = Self.sentence(workgroups)
            if first == second || (Self.isUnreachable(clusters) && Self.isUnreachable(workgroups)) { return first }
            return "The provisioned clusters aren’t listed. " + Self.reason(clusters, action: Self.clustersAction)
                + " The Serverless workgroups aren’t listed either. " + Self.reason(workgroups, action: Self.workgroupsAction)
        case (let clusters?, nil):
            return "The provisioned clusters aren’t listed. " + Self.reason(clusters, action: Self.clustersAction)
        case (nil, let workgroups?):
            return "The Serverless workgroups aren’t listed. " + Self.reason(workgroups, action: Self.workgroupsAction)
        }
    }

    /// Why one list wasn't read: the action to allow when AWS refused it, else the error's own sentence.
    private static func reason(_ error: any Error, action: String) -> String {
        guard isDenied(error) else { return sentence(error) }
        return "These AWS keys aren’t allowed to call \(action). Ask whoever manages the AWS account to allow it for the user or role the keys belong to."
    }

    /// AWS refused the keys' permission.
    private static func isDenied(_ error: any Error) -> Bool {
        (error as? AWSServiceError)?.isAccessDenied == true
    }

    /// AWS couldn't be reached at all.
    private static func isUnreachable(_ error: any Error) -> Bool {
        (error as? DatabaseError)?.isConnectionFailure == true
    }

    /// An error's sentence.
    private static func sentence(_ error: any Error) -> String {
        (error as? any LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

extension RedshiftAWSClient {
    /// The region's provisioned clusters and Serverless workgroups, for Choose Cluster… (`DescribeClusters` and
    /// `ListWorkgroups`, each a page at a time): asked for side by side, each on its own, so what one of them couldn't
    /// list is kept as its failure beside what the other listed. Throws only `CancellationError`, when the task is
    /// cancelled.
    public func directory() async throws -> RedshiftAWSDirectory {
        async let clusterList = Self.attempt { try await self.clusters() }
        async let workgroupList = Self.attempt { try await self.workgroups() }
        let (listedClusters, listedWorkgroups) = await (clusterList, workgroupList)
        try Task.checkCancellation()
        var clusters: [RedshiftAWSCluster] = [], workgroups: [RedshiftAWSWorkgroup] = []
        var clustersFailure: (any Error)?, workgroupsFailure: (any Error)?
        switch listedClusters {
        case .success(let found): clusters = found
        case .failure(let error): clustersFailure = error
        }
        switch listedWorkgroups {
        case .success(let found): workgroups = found
        case .failure(let error): workgroupsFailure = error
        }
        return RedshiftAWSDirectory(region: region, clusters: clusters, workgroups: workgroups, clustersFailure: clustersFailure,
                                    workgroupsFailure: workgroupsFailure)
    }

    /// What `body` gave, or how it failed.
    private static func attempt<Value: Sendable>(_ body: @Sendable () async throws -> Value) async -> Result<Value, any Error> {
        do {
            return .success(try await body())
        } catch {
            return .failure(error)
        }
    }
}
