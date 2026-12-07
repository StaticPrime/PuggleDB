import Foundation

/// Provisioned clusters: what they are and how they're doing, pausing, resuming, resizing and rebooting them, and their
/// snapshots. Each action is one Amazon Redshift API call; those that change something are tried again only when AWS
/// throttled them.
extension RedshiftAWSClient {
    /// Every cluster in the region the keys may see (`DescribeClusters`, a page at a time).
    public func clusters() async throws -> [RedshiftAWSCluster] {
        try await redshiftList("DescribeClusters", list: "Clusters", []).compactMap(RedshiftAWSCluster.init)
    }

    /// One cluster by its identifier (`DescribeClusters`). Throws `AWSServiceError` ("There's no Amazon Redshift
    /// cluster “x” in us-east-1…") when it isn't in the region.
    public func cluster(_ identifier: String) async throws -> RedshiftAWSCluster {
        let identifier = try checkedIdentifier(identifier, for: "DescribeClusters")
        let result = try await redshift("DescribeClusters", [("ClusterIdentifier", identifier)], resource: identifier)
        return try onlyCluster(in: result.items("Clusters").compactMap(RedshiftAWSCluster.init), identifier: identifier, action: "DescribeClusters")
    }

    /// Pauses a cluster (`PauseCluster`): AWS takes a snapshot, ends what's running and stops billing its compute until
    /// it's resumed. Returns the cluster as AWS describes it then ("pausing").
    public func pauseCluster(_ identifier: String) async throws -> RedshiftAWSCluster {
        try await clusterAction("PauseCluster", identifier)
    }

    /// Resumes a paused cluster (`ResumeCluster`); it takes connections again a few minutes later.
    public func resumeCluster(_ identifier: String) async throws -> RedshiftAWSCluster {
        try await clusterAction("ResumeCluster", identifier)
    }

    /// Reboots a cluster (`RebootCluster`): a short outage that ends every session, and applies pending changes.
    public func rebootCluster(_ identifier: String) async throws -> RedshiftAWSCluster {
        try await clusterAction("RebootCluster", identifier)
    }

    /// Resizes a cluster (`ResizeCluster`), elastic unless `resize.isClassic`. A count of one node makes it a
    /// single-node cluster, more a multi-node one.
    public func resizeCluster(_ identifier: String, to resize: RedshiftAWSResize) async throws -> RedshiftAWSCluster {
        var parameters: [(name: String, value: String)] = []
        if let nodeType = resize.nodeType.map({ Self.trimmed($0) }), !nodeType.isEmpty { parameters.append(("NodeType", nodeType)) }
        if let count = resize.numberOfNodes {
            parameters.append(("ClusterType", count == 1 ? "single-node" : "multi-node"))
            parameters.append(("NumberOfNodes", String(count)))
        }
        if resize.isClassic { parameters.append(("Classic", AWSQueryProtocol.bool(true))) }
        return try await clusterAction("ResizeCluster", identifier, parameters)
    }

    /// How the cluster's latest resize went or is going (`DescribeResize`); nil when it has never been resized.
    public func resizeProgress(_ identifier: String) async throws -> RedshiftAWSResizeProgress? {
        let identifier = try checkedIdentifier(identifier, for: "DescribeResize")
        do {
            return RedshiftAWSResizeProgress(try await redshift("DescribeResize", [("ClusterIdentifier", identifier)], resource: identifier))
        } catch let error as AWSServiceError where error.code == "ResizeNotFound" {
            return nil
        }
    }

    /// Cancels the resize under way (`CancelResize`), which AWS allows only when the cluster's `resize.allowsCancel`.
    public func cancelResize(_ identifier: String) async throws -> RedshiftAWSResizeProgress {
        let identifier = try checkedIdentifier(identifier, for: "CancelResize")
        return RedshiftAWSResizeProgress(try await redshift("CancelResize", [("ClusterIdentifier", identifier)], resource: identifier, changes: true))
    }

    /// The node types and counts the cluster can be resized to, as AWS works them out (`DescribeNodeConfigurationOptions`
    /// with `ActionType=resize-cluster`).
    public func resizeOptions(_ identifier: String) async throws -> [RedshiftAWSNodeOption] {
        let identifier = try checkedIdentifier(identifier, for: "DescribeNodeConfigurationOptions")
        let items = try await redshiftList("DescribeNodeConfigurationOptions", list: "NodeConfigurationOptionList",
                                           [("ActionType", "resize-cluster"), ("ClusterIdentifier", identifier)], resource: identifier)
        return items.compactMap { item in
            guard let nodeType = item.string("NodeType"), let count = item.int("NumberOfNodes") else { return nil }
            return RedshiftAWSNodeOption(nodeType: nodeType, numberOfNodes: count, estimatedDiskUtilizationPercent: item.double("EstimatedDiskUtilizationPercent"),
                                         mode: item.string("Mode"))
        }
    }

    // MARK: Snapshots

    /// The cluster's snapshots (`DescribeClusterSnapshots`, a page at a time), newest first; only `manual` or
    /// `automated` ones when `type` says.
    public func clusterSnapshots(_ identifier: String, type: String? = nil) async throws -> [RedshiftAWSClusterSnapshot] {
        let identifier = try checkedIdentifier(identifier, for: "DescribeClusterSnapshots")
        var parameters: [(name: String, value: String)] = [("ClusterIdentifier", identifier)]
        if let type = type.map({ Self.trimmed($0) }), !type.isEmpty { parameters.append(("SnapshotType", type)) }
        let snapshots = try await redshiftList("DescribeClusterSnapshots", list: "Snapshots", parameters, resource: identifier)
            .compactMap(RedshiftAWSClusterSnapshot.init)
        return snapshots.sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
    }

    /// Takes a manual snapshot of the cluster (`CreateClusterSnapshot`), kept `retentionDays` (1 to 3,653; nil for as
    /// long as it's there). AWS takes it only while the cluster is available. Returns it as AWS describes it then
    /// ("creating").
    public func createClusterSnapshot(of identifier: String, name: String, retentionDays: Int? = nil) async throws -> RedshiftAWSClusterSnapshot {
        let identifier = try checkedIdentifier(identifier, for: "CreateClusterSnapshot")
        let name = Self.trimmed(name)
        if let problem = Self.snapshotNameProblem(name) {
            throw ownError("BadSnapshotName", problem, action: "redshift:CreateClusterSnapshot", resource: name)
        }
        var parameters: [(name: String, value: String)] = [("SnapshotIdentifier", name), ("ClusterIdentifier", identifier)]
        if let retentionDays { parameters.append(("ManualSnapshotRetentionPeriod", String(retentionDays))) }
        let result = try await redshift("CreateClusterSnapshot", parameters, resource: name, changes: true)
        guard let snapshot = result.child("Snapshot").flatMap(RedshiftAWSClusterSnapshot.init) else {
            throw AWSServiceError.unreadableReply(action: "redshift:CreateClusterSnapshot", status: 200, region: region)
        }
        return snapshot
    }

    /// What's wrong with a cluster snapshot's name, in a sentence; nil when AWS takes it. AWS's rules: 1 to 255
    /// lower-case letters, digits and hyphens, starting with a letter, without two hyphens in a row or one at the end.
    public static func snapshotNameProblem(_ name: String) -> String? {
        guard !name.isEmpty else { return "Enter a name for the snapshot." }
        guard name.count <= 255 else { return "A snapshot’s name can be at most 255 characters long." }
        guard name.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }) else {
            return "A snapshot’s name can hold only lower-case letters, digits and hyphens."
        }
        guard let first = name.unicodeScalars.first, ("a"..."z").contains(first) else { return "A snapshot’s name must start with a letter." }
        guard !name.hasSuffix("-"), !name.contains("--") else { return "A snapshot’s name can’t end with a hyphen or hold two hyphens in a row." }
        return nil
    }

    // MARK: Helpers

    /// Sends an action that changes one cluster and returns the cluster in its reply.
    private func clusterAction(_ action: String, _ identifier: String, _ parameters: [(name: String, value: String)] = []) async throws
        -> RedshiftAWSCluster {
        let identifier = try checkedIdentifier(identifier, for: action)
        let result = try await redshift(action, [("ClusterIdentifier", identifier)] + parameters, resource: identifier, changes: true)
        return try onlyCluster(in: [result.child("Cluster")].compactMap { $0 }.compactMap(RedshiftAWSCluster.init), identifier: identifier,
                               action: action)
    }

    /// A cluster identifier, trimmed. Throws when it's empty.
    private func checkedIdentifier(_ identifier: String, for action: String) throws -> String {
        let identifier = Self.trimmed(identifier)
        guard !identifier.isEmpty else {
            throw ownError("NoCluster", "Enter the Amazon Redshift cluster’s identifier.", action: "redshift:" + action)
        }
        return identifier
    }

    /// The one cluster a reply about `identifier` holds.
    private func onlyCluster(in clusters: [RedshiftAWSCluster], identifier: String, action: String) throws -> RedshiftAWSCluster {
        if let cluster = clusters.first(where: { $0.identifier.lowercased() == identifier.lowercased() }) ?? clusters.first { return cluster }
        if action == "DescribeClusters" {
            throw AWSServiceError(code: "ClusterNotFound", message: "", status: 404, action: "redshift:DescribeClusters", region: region,
                                  resourceName: identifier)
        }
        throw AWSServiceError.unreadableReply(action: "redshift:" + action, status: 200, region: region)
    }
}
