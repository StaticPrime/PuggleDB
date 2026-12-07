import AuroraStandIn
import Foundation
import PuggleDBKit

/// The Amazon Redshift API (2012-12-01, the Query protocol) as the fake AWS endpoint plays it, from the control plane in
/// the stand-in's shared state: clusters, their pauses, resumes, reboots and resizes, snapshots, custom domains, and the
/// temporary database passwords of GetClusterCredentials and GetClusterCredentialsWithIAM, which the fronts then take.
/// Replies and errors follow the API's documented shapes; a region other than the stand-in's has no clusters.
struct RedshiftStandInRedshiftAPI: Sendable {
    typealias Cluster = RedshiftStandInControlPlane.Cluster

    static let namespace = "http://redshift.amazonaws.com/doc/2012-12-01/"
    /// The API version every request names.
    static let version = "2012-12-01"
    /// What a Serverless workgroup's name follows as GetClusterCredentials's ClusterIdentifier.
    static let serverlessPrefix = "redshift-serverless-"
    /// How long a temporary database password lasts unless the request says otherwise, and the range it may say.
    static let defaultDuration = 900
    static let durations = 900...3600

    let configuration: RedshiftStandInConfiguration
    let names: RedshiftStandInAWSNames
    let host: any RedshiftStandInAWSHost

    /// Answers `action`, signed by `caller` for `region`.
    func answer(_ action: String, _ parameters: RedshiftStandInQueryParameters, region: String, caller: RedshiftStandInAWSCaller,
                requestID: String, at date: Date) async throws(RedshiftStandInAWSError) -> StandInHTTPServer.Response {
        let inRegion = region == configuration.region
        let plane = inRegion ? await host.controlPlane : RedshiftStandInControlPlane()
        if caller.isCopyRole, !action.hasPrefix("GetClusterCredentials") {
            let resource = parameters.text("ClusterIdentifier").map(names.clusterARN) ?? "*"
            throw caller.denied("redshift:" + action, on: resource)
        }
        switch action {
        case "DescribeClusters":
            return try describeClusters(parameters, plane: plane, requestID: requestID, at: date)
        case "PauseCluster", "ResumeCluster", "RebootCluster", "ResizeCluster", "CancelResize":
            return try await change(action, parameters, inRegion: inRegion, requestID: requestID, at: date)
        case "DescribeResize":
            let identifier = try parameters.required("ClusterIdentifier")
            guard let cluster = plane.cluster(identifier) else { throw .clusterNotFound(identifier) }
            guard let resize = cluster.resize else {
                throw RedshiftStandInAWSError(code: "ResizeNotFound", message: "Resize operation for cluster \(identifier) not found.", status: 404)
            }
            return RedshiftStandInAWSFormat.queryDocument(action, namespace: Self.namespace, requestID: requestID) { xml in
                Self.write(resize, of: cluster, at: date, into: &xml)
            }
        case "DescribeNodeConfigurationOptions":
            return try nodeConfigurationOptions(parameters, plane: plane, requestID: requestID)
        case "DescribeClusterSnapshots":
            return try describeSnapshots(parameters, plane: plane, requestID: requestID, at: date)
        case "CreateClusterSnapshot":
            return try await createSnapshot(parameters, inRegion: inRegion, requestID: requestID, at: date)
        case "DescribeCustomDomainAssociations":
            return try customDomainAssociations(parameters, plane: plane, requestID: requestID, at: date)
        case "GetClusterCredentials", "GetClusterCredentialsWithIAM":
            return try await credentials(action, parameters, plane: plane, region: region, caller: caller, requestID: requestID, at: date)
        default:
            throw RedshiftStandInAWSError(code: "InvalidAction", message: "The action \(action) is not valid for this web service.")
        }
    }

    // MARK: Clusters

    private func describeClusters(_ parameters: RedshiftStandInQueryParameters, plane: RedshiftStandInControlPlane, requestID: String,
                                  at date: Date) throws(RedshiftStandInAWSError) -> StandInHTTPServer.Response {
        let size = try parameters.maxRecords(20...100, default: 100)
        var clusters = plane.clusters
        if let identifier = parameters.text("ClusterIdentifier") {
            guard let cluster = plane.cluster(identifier) else { throw .clusterNotFound(identifier) }
            clusters = [cluster]
        }
        let keys = parameters.list("TagKeys", item: "TagKey")
        let values = parameters.list("TagValues", item: "TagValue")
        if !keys.isEmpty { clusters = clusters.filter { $0.tags.contains { keys.contains($0.key) } } }
        if !values.isEmpty { clusters = clusters.filter { $0.tags.contains { values.contains($0.value) } } }
        let page = try RedshiftStandInAWSFormat.page(clusters, size: size, marker: parameters.text("Marker"), invalid: .invalid("The marker isn't valid."))
        return RedshiftStandInAWSFormat.queryDocument("DescribeClusters", namespace: Self.namespace, requestID: requestID) { xml in
            xml.group("Clusters") { list in
                for cluster in page.items {
                    list.group("Cluster") { write(cluster, at: date, into: &$0) }
                }
            }
            xml.element("Marker", page.next)
        }
    }

    /// PauseCluster, ResumeCluster, RebootCluster, ResizeCluster and CancelResize: the change starts in the control plane,
    /// and the reply has the cluster (or, for CancelResize, the resize) as it now is. Pausing and rebooting end the
    /// cluster's sessions.
    private func change(_ action: String, _ parameters: RedshiftStandInQueryParameters, inRegion: Bool, requestID: String,
                        at date: Date) async throws(RedshiftStandInAWSError) -> StandInHTTPServer.Response {
        let identifier = try parameters.required("ClusterIdentifier")
        var resize: (nodeType: String?, clusterType: String?, count: Int?, classic: Bool)?
        if action == "ResizeCluster" {
            if parameters.text("ReservedNodeId") != nil || parameters.text("TargetReservedNodeOfferingId") != nil {
                throw .unsupported("resizing with reserved nodes")
            }
            resize = (parameters.text("NodeType"), parameters.text("ClusterType"), try parameters.int("NumberOfNodes"), try parameters.bool("Classic") ?? false)
        }
        guard inRegion else { throw .clusterNotFound(identifier) }
        let requested = resize
        let outcome: Swift.Result<Cluster, RedshiftStandInAWSError> = await host.withControlPlane { plane in
            do throws(RedshiftStandInAWSError) {
                switch action {
                case "PauseCluster": return .success(try plane.pauseCluster(identifier, at: date))
                case "ResumeCluster": return .success(try plane.resumeCluster(identifier, at: date))
                case "RebootCluster": return .success(try plane.rebootCluster(identifier, at: date))
                case "CancelResize": return .success(try plane.cancelResize(identifier, at: date))
                default:
                    return .success(try plane.resizeCluster(identifier, nodeType: requested?.nodeType, clusterType: requested?.clusterType,
                                                            numberOfNodes: requested?.count, classic: requested?.classic ?? false, at: date))
                }
            } catch {
                return .failure(error)
            }
        }
        let cluster = try outcome.get()
        await host.record(.stateChanged(resource: cluster.identifier, status: cluster.status(at: date)))
        if action == "PauseCluster" { await host.endSessions(on: cluster.identifier, reason: "The cluster is pausing.") }
        if action == "RebootCluster" { await host.endSessions(on: cluster.identifier, reason: "The cluster is rebooting.") }
        return RedshiftStandInAWSFormat.queryDocument(action, namespace: Self.namespace, requestID: requestID) { xml in
            if action == "CancelResize", let resize = cluster.resize {
                Self.write(resize, of: cluster, at: date, into: &xml)
            } else {
                xml.group("Cluster") { write(cluster, at: date, into: &$0) }
            }
        }
    }

    /// A `<Cluster>`'s members, as DescribeClusters and the actions that change a cluster send them.
    func write(_ cluster: Cluster, at date: Date, into xml: inout StandInXML) {
        let status = cluster.status(at: date)
        let underway = cluster.resizeUnderWay(at: date)
        xml.element("ClusterIdentifier", cluster.identifier)
        xml.element("NodeType", cluster.nodeType)
        xml.element("ClusterStatus", status)
        xml.element("ClusterAvailabilityStatus", cluster.availability(at: date))
        xml.element("MasterUsername", cluster.masterUser)
        xml.element("DBName", cluster.databaseName)
        xml.group("Endpoint") { endpoint in
            endpoint.element("Address", cluster.address)
            endpoint.element("Port", cluster.port)
            endpoint.group("VpcEndpoints") { _ in }
        }
        xml.element("ClusterCreateTime", RedshiftStandInAWSFormat.iso(cluster.createdAt))
        xml.element("AutomatedSnapshotRetentionPeriod", cluster.automatedSnapshotRetentionDays)
        xml.element("ManualSnapshotRetentionPeriod", cluster.manualSnapshotRetentionDays)
        xml.group("ClusterSecurityGroups") { _ in }
        xml.group("VpcSecurityGroups") { groups in
            groups.group("VpcSecurityGroup") { group in
                group.element("VpcSecurityGroupId", names.resourceID("sg", for: "security-group"))
                group.element("Status", "active")
            }
        }
        xml.group("ClusterParameterGroups") { groups in
            groups.group("ClusterParameterGroup") { group in
                group.element("ParameterGroupName", "default.redshift-2.0")
                group.element("ParameterApplyStatus", "in-sync")
            }
        }
        xml.element("ClusterSubnetGroupName", "default")
        xml.element("VpcId", names.resourceID("vpc", for: "vpc"))
        xml.element("AvailabilityZone", cluster.availabilityZone)
        xml.element("PreferredMaintenanceWindow", "sun:05:00-sun:05:30")
        xml.group("PendingModifiedValues") { pending in
            guard let underway else { return }
            if underway.targetNodeType != underway.fromNodeType { pending.element("NodeType", underway.targetNodeType) }
            pending.element("NumberOfNodes", underway.targetNumberOfNodes)
            pending.element("ClusterType", underway.targetClusterType)
        }
        xml.element("ClusterVersion", "1.0")
        xml.element("AllowVersionUpgrade", true)
        xml.element("NumberOfNodes", cluster.numberOfNodes)
        xml.element("PubliclyAccessible", false)
        xml.element("Encrypted", true)
        if let underway, underway.isClassic, let change = cluster.change {
            let fraction = change.fraction(at: date)
            xml.group("DataTransferProgress") { progress in
                progress.element("Status", "transferringdata")
                progress.element("CurrentRateInMegaBytesPerSecond", RedshiftStandInAWSFormat.number(Self.rate(underway, change)))
                progress.element("TotalDataInMegaBytes", underway.totalMB)
                progress.element("DataTransferredInMegaBytes", Int(Double(underway.totalMB) * fraction))
                progress.element("EstimatedTimeToCompletionInSeconds", change.endsAt.map { String(max(0, Int($0.timeIntervalSince(date).rounded(.up)))) })
                progress.element("ElapsedTimeInSeconds", Int(date.timeIntervalSince(change.startedAt)))
            }
        }
        xml.element("ClusterPublicKey", "ssh-rsa " + Data(RedshiftStandInDigest.sha256(Array(cluster.identifier.utf8))).base64EncodedString() + " Amazon-Redshift")
        xml.group("ClusterNodes") { nodes in
            for (index, role) in Self.nodeRoles(cluster.numberOfNodes).enumerated() {
                nodes.group("member") { node in
                    node.element("NodeRole", role)
                    node.element("PrivateIPAddress", "10.0.\(index / 250).\(10 + index % 250)")
                }
            }
        }
        xml.element("ClusterRevisionNumber", configuration.build.split(separator: ".").last.map(String.init) ?? configuration.build)
        xml.group("Tags") { tags in
            for tag in cluster.tags {
                tags.group("Tag") { item in
                    item.element("Key", tag.key)
                    item.element("Value", tag.value)
                }
            }
        }
        xml.element("EnhancedVpcRouting", false)
        xml.group("IamRoles") { roles in
            for role in cluster.iamRoles {
                roles.group("ClusterIamRole") { item in
                    item.element("IamRoleArn", role)
                    item.element("ApplyStatus", "in-sync")
                }
            }
        }
        xml.group("PendingActions") { _ in }
        xml.element("MaintenanceTrackName", "current")
        let elastic = Self.elasticCounts(cluster)
        if !elastic.isEmpty { xml.element("ElasticResizeNumberOfNodeOptions", "[" + elastic.map(String.init).joined(separator: ",") + "]") }
        xml.group("DeferredMaintenanceWindows") { _ in }
        xml.element("NextMaintenanceWindowStartTime", Self.nextMaintenance(after: date).map(RedshiftStandInAWSFormat.iso))
        if let resize = cluster.resize {
            xml.group("ResizeInfo") { info in
                info.element("ResizeType", resize.type)
                info.element("AllowCancelResize", underway?.isClassic == true && cluster.change?.kind == .resize)
            }
        }
        xml.element("ClusterNamespaceArn", cluster.namespaceARN)
        xml.element("TotalStorageCapacityInMegaBytes", cluster.numberOfNodes * Self.storagePerNode(cluster.nodeType))
        xml.group("AquaConfiguration") { aqua in
            aqua.element("AquaStatus", "disabled")
            aqua.element("AquaConfigurationStatus", "auto")
        }
        xml.element("DefaultIamRoleArn", cluster.iamRoles.first)
        if let domain = cluster.customDomainName {
            xml.element("CustomDomainName", domain)
            xml.element("CustomDomainCertificateArn", names.certificateARN(for: domain))
            xml.element("CustomDomainCertificateExpiryDate", RedshiftStandInAWSFormat.iso(cluster.createdAt.addingTimeInterval(395 * 86_400)))
        }
        xml.element("MasterPasswordSecretArn", cluster.masterPasswordSecretARN)
        xml.element("IpAddressType", "ipv4")
        xml.element("MultiAZ", "Disabled")
    }

    /// "SHARED" for a single node; "LEADER" and "COMPUTE-0"… for several.
    static func nodeRoles(_ count: Int) -> [String] {
        count <= 1 ? ["SHARED"] : ["LEADER"] + (0..<count).map { "COMPUTE-\($0)" }
    }

    /// The node counts an elastic resize can go to: half to double the nodes, at least two, the cluster's own aside.
    static func elasticCounts(_ cluster: Cluster) -> [Int] {
        guard cluster.numberOfNodes > 1, let limit = RedshiftStandInControlPlane.nodeLimits[cluster.nodeType] else { return [] }
        let lowest = max(2, (cluster.numberOfNodes + 1) / 2)
        let highest = min(limit, cluster.numberOfNodes * 2)
        guard lowest <= highest else { return [] }
        return (lowest...highest).filter { $0 != cluster.numberOfNodes }
    }

    /// The next Sunday at 05:00 UTC, the maintenance window's start.
    static func nextMaintenance(after date: Date) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar.nextDate(after: date, matching: DateComponents(hour: 5, minute: 0, second: 0, weekday: 1), matchingPolicy: .nextTime)
    }

    /// The managed storage a node of `nodeType` has, in megabytes.
    static func storagePerNode(_ nodeType: String) -> Int {
        let terabytes = switch nodeType.split(separator: ".").last ?? "" {
        case "large": 1
        case "xlarge", "xlplus": 4
        case "4xlarge", "8xlarge": 128
        case "12xlarge", "16xlarge": 128
        default: 1
        }
        return terabytes * 1_048_576
    }

    /// How much bigger a node of `nodeType` is than a `large` one.
    static func nodeWeight(_ nodeType: String) -> Double {
        switch nodeType.split(separator: ".").last ?? "" {
        case "large": 1
        case "xlarge", "xlplus": 2
        case "4xlarge": 8
        case "8xlarge": 16
        case "12xlarge": 24
        case "16xlarge": 32
        default: 1
        }
    }

    // MARK: Resizes

    /// A resize's progress, as DescribeResize and CancelResize send it (ResizeProgressMessage).
    static func write(_ resize: RedshiftStandInControlPlane.Resize, of cluster: Cluster, at date: Date, into xml: inout StandInXML) {
        let change = cluster.change.flatMap { [.resize, .cancelResize].contains($0.kind) ? $0 : nil }
        let status: String
        var fraction = 1.0
        if let change, !change.isOver(at: date) {
            status = change.kind == .cancelResize ? "CANCELLING" : "IN_PROGRESS"
            fraction = change.kind == .resize ? change.fraction(at: date) : 0
        } else if let change {
            status = change.kind == .cancelResize ? "FAILED" : "SUCCEEDED"
        } else {
            status = resize.outcome ?? "SUCCEEDED"
        }
        if status == "FAILED" || status == "CANCELLING" { fraction = 0 }
        xml.element("TargetNodeType", resize.targetNodeType)
        xml.element("TargetNumberOfNodes", resize.targetNumberOfNodes)
        xml.element("TargetClusterType", resize.targetClusterType)
        xml.element("Status", status)
        if resize.isClassic {
            let tables = ["public.category", "public.date", "public.event", "public.listing", "public.sales", "public.users", "public.venue"]
            let done = status == "SUCCEEDED" ? tables.count : Int(Double(tables.count) * fraction)
            let moving = status == "IN_PROGRESS" && done < tables.count ? 1 : 0
            xml.list("ImportTablesCompleted", item: "member", Array(tables.prefix(done)))
            xml.list("ImportTablesInProgress", item: "member", Array(tables.dropFirst(done).prefix(moving)))
            xml.list("ImportTablesNotStarted", item: "member", status == "IN_PROGRESS" ? Array(tables.dropFirst(done + moving)) : [])
            xml.element("AvgResizeRateInMegaBytesPerSecond", RedshiftStandInAWSFormat.number(change.map { rate(resize, $0) } ?? 512))
            xml.element("TotalResizeDataInMegaBytes", resize.totalMB)
            xml.element("ProgressInMegaBytes", Int(Double(resize.totalMB) * fraction))
        }
        let end = resize.endedAt ?? (change?.isOver(at: date) == true ? change?.endsAt : nil)
        xml.element("ElapsedTimeInSeconds", max(0, Int((end ?? date).timeIntervalSince(resize.startedAt))))
        if status == "IN_PROGRESS" {
            xml.element("EstimatedTimeToCompletionInSeconds", change?.endsAt.map { String(max(0, Int($0.timeIntervalSince(date).rounded(.up)))) })
        } else if status == "SUCCEEDED" {
            xml.element("EstimatedTimeToCompletionInSeconds", 0)
        }
        xml.element("ResizeType", resize.type)
        switch status {
        case "SUCCEEDED": xml.element("Message", "The resize operation completed.")
        case "FAILED": xml.element("Message", "The resize operation was cancelled.")
        default: break
        }
        xml.element("TargetEncryptionType", "KMS")
        if resize.isClassic { xml.element("DataTransferProgressPercent", RedshiftStandInAWSFormat.number((fraction * 1000).rounded() / 10)) }
    }

    /// The megabytes a classic resize moves each second, from its size and how long it takes.
    static func rate(_ resize: RedshiftStandInControlPlane.Resize, _ change: RedshiftStandInControlPlane.Change) -> Double {
        guard let end = change.endsAt, end > change.startedAt else { return 512 }
        return (Double(resize.totalMB) / end.timeIntervalSince(change.startedAt) * 10).rounded() / 10
    }

    /// DescribeNodeConfigurationOptions: the node types and counts a cluster can be resized to (or a snapshot restored
    /// to), each with the share of its storage the data would fill.
    private func nodeConfigurationOptions(_ parameters: RedshiftStandInQueryParameters, plane: RedshiftStandInControlPlane,
                                          requestID: String) throws(RedshiftStandInAWSError) -> StandInHTTPServer.Response {
        let actionType = try parameters.required("ActionType")
        guard ["restore-cluster", "recommend-node-config", "resize-cluster"].contains(actionType) else {
            throw .invalid("Invalid value \(actionType) for ActionType. Use restore-cluster, recommend-node-config or resize-cluster.")
        }
        let size = try parameters.maxRecords(100...500, default: 500)
        let from: (nodeType: String, count: Int)
        if actionType == "restore-cluster" {
            guard let name = parameters.text("SnapshotIdentifier") ?? parameters.text("SnapshotArn").map({ String($0.split(separator: "/").last ?? "") }) else {
                throw .missing("SnapshotIdentifier")
            }
            guard let snapshot = plane.clusterSnapshots.first(where: { $0.identifier == name }) else {
                throw RedshiftStandInAWSError(code: "ClusterSnapshotNotFound", message: "Snapshot \(name) not found.", status: 404)
            }
            from = (snapshot.nodeType, snapshot.numberOfNodes)
        } else {
            let identifier = try parameters.required("ClusterIdentifier")
            guard let cluster = plane.cluster(identifier) else { throw .clusterNotFound(identifier) }
            from = (cluster.nodeType, cluster.numberOfNodes)
        }
        let options = Self.nodeOptions(from: from.nodeType, count: from.count)
        let page = try RedshiftStandInAWSFormat.page(options, size: size, marker: parameters.text("Marker"), invalid: .invalid("The marker isn't valid."))
        return RedshiftStandInAWSFormat.queryDocument("DescribeNodeConfigurationOptions", namespace: Self.namespace, requestID: requestID) { xml in
            xml.group("NodeConfigurationOptionList") { list in
                for option in page.items {
                    list.group("NodeConfigurationOption") { item in
                        item.element("NodeType", option.nodeType)
                        item.element("NumberOfNodes", option.count)
                        item.element("EstimatedDiskUtilizationPercent", RedshiftStandInAWSFormat.number(option.utilization))
                        item.element("Mode", "standard")
                    }
                }
            }
            xml.element("Marker", page.next)
        }
    }

    /// The configurations of the node type's family a cluster of `count` `nodeType` nodes can go to, its own aside.
    static func nodeOptions(from nodeType: String, count: Int) -> [(nodeType: String, count: Int, utilization: Double)] {
        let family = nodeType.split(separator: ".").first.map(String.init) ?? nodeType
        let types = RedshiftStandInControlPlane.nodeLimits.keys.filter { $0.hasPrefix(family + ".") }.sorted { nodeWeight($0) < nodeWeight($1) }
        let used = 12.5 * Double(count) * nodeWeight(nodeType)
        var options: [(nodeType: String, count: Int, utilization: Double)] = []
        for type in types {
            let limit = RedshiftStandInControlPlane.nodeLimits[type] ?? 1
            let lowest = type == nodeType ? 1 : max(1, count / 2)
            let highest = type == nodeType ? min(limit, max(4, count * 2)) : min(limit, max(2, count))
            guard lowest <= highest else { continue }
            for option in lowest...highest where type != nodeType || option != count {
                options.append((type, option, (used / (Double(option) * nodeWeight(type)) * 100).rounded() / 100))
            }
        }
        return options
    }

    // MARK: Snapshots

    private func describeSnapshots(_ parameters: RedshiftStandInQueryParameters, plane: RedshiftStandInControlPlane, requestID: String,
                                   at date: Date) throws(RedshiftStandInAWSError) -> StandInHTTPServer.Response {
        let size = try parameters.maxRecords(20...100, default: 100)
        var snapshots = plane.clusterSnapshots
        if let identifier = parameters.text("ClusterIdentifier")?.lowercased() {
            snapshots = snapshots.filter { $0.clusterIdentifier == identifier }
        }
        if let type = parameters.text("SnapshotType") {
            guard ["automated", "manual"].contains(type) else { throw .invalid("Invalid value \(type) for SnapshotType. Use automated or manual.") }
            snapshots = snapshots.filter { $0.type == type }
        }
        let named = parameters.text("SnapshotIdentifier")?.lowercased() ?? parameters.text("SnapshotArn").map { String($0.split(separator: "/").last ?? "") }
        if let named {
            snapshots = snapshots.filter { $0.identifier == named }
            guard !snapshots.isEmpty else {
                throw RedshiftStandInAWSError(code: "ClusterSnapshotNotFound", message: "Snapshot \(named) not found.", status: 404)
            }
        }
        snapshots.sort { $0.createdAt > $1.createdAt }
        let page = try RedshiftStandInAWSFormat.page(snapshots, size: size, marker: parameters.text("Marker"), invalid: .invalid("The marker isn't valid."))
        return RedshiftStandInAWSFormat.queryDocument("DescribeClusterSnapshots", namespace: Self.namespace, requestID: requestID) { xml in
            xml.group("Snapshots") { list in
                for snapshot in page.items {
                    list.group("Snapshot") { write(snapshot, at: date, into: &$0) }
                }
            }
            xml.element("Marker", page.next)
        }
    }

    private func createSnapshot(_ parameters: RedshiftStandInQueryParameters, inRegion: Bool, requestID: String,
                                at date: Date) async throws(RedshiftStandInAWSError) -> StandInHTTPServer.Response {
        let name = try parameters.required("SnapshotIdentifier")
        let identifier = try parameters.required("ClusterIdentifier")
        guard Self.isIdentifier(name) else {
            throw .invalid("The snapshot identifier \(name) isn't valid: it must start with a letter, hold only letters, digits and hyphens, have at most "
                + "255 characters, and not end with a hyphen or hold two hyphens in a row.")
        }
        let retention = try parameters.int("ManualSnapshotRetentionPeriod")
        if let retention, retention != -1, !(1...3653).contains(retention) {
            throw RedshiftStandInAWSError(code: "InvalidRetentionPeriodFault",
                                          message: "The retention period must be from 1 to 3653 days, or -1 to keep the snapshot until it's deleted.")
        }
        guard inRegion else { throw .clusterNotFound(identifier) }
        let tags = parameters.tags().map { RedshiftStandInControlPlane.Tag(key: $0.key, value: $0.value) }
        let outcome: Swift.Result<RedshiftStandInControlPlane.ClusterSnapshot, RedshiftStandInAWSError> = await host.withControlPlane { plane in
            do throws(RedshiftStandInAWSError) {
                let days = retention ?? plane.cluster(identifier)?.manualSnapshotRetentionDays ?? -1
                var snapshot = try plane.createClusterSnapshot(name.lowercased(), of: identifier, retentionDays: days, at: date)
                if let index = plane.clusterSnapshots.lastIndex(where: { $0.identifier == snapshot.identifier }) {
                    plane.clusterSnapshots[index].tags = tags
                    snapshot = plane.clusterSnapshots[index]
                }
                return .success(snapshot)
            } catch {
                return .failure(error)
            }
        }
        let snapshot = try outcome.get()
        await host.record(.stateChanged(resource: snapshot.identifier, status: snapshot.status(at: date)))
        return RedshiftStandInAWSFormat.queryDocument("CreateClusterSnapshot", namespace: Self.namespace, requestID: requestID) { xml in
            xml.group("Snapshot") { write(snapshot, at: date, into: &$0) }
        }
    }

    /// Whether `name` is a cluster or snapshot identifier as Redshift allows one.
    static func isIdentifier(_ name: String) -> Bool {
        guard (1...255).contains(name.count), let first = name.unicodeScalars.first, CharacterSet.letters.contains(first), first.isASCII else { return false }
        guard name.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-") }) else { return false }
        return !name.hasSuffix("-") && !name.contains("--")
    }

    /// A `<Snapshot>`'s members.
    func write(_ snapshot: RedshiftStandInControlPlane.ClusterSnapshot, at date: Date, into xml: inout StandInXML) {
        let status = snapshot.status(at: date)
        let length = snapshot.readyAt.map { max(1, $0.timeIntervalSince(snapshot.createdAt)) }
        let fraction = status == "available" ? 1 : length.map { min(1, max(0, date.timeIntervalSince(snapshot.createdAt) / $0)) } ?? 0.5
        xml.element("SnapshotIdentifier", snapshot.identifier)
        xml.element("ClusterIdentifier", snapshot.clusterIdentifier)
        xml.element("SnapshotCreateTime", RedshiftStandInAWSFormat.iso(snapshot.createdAt))
        xml.element("Status", status)
        xml.element("Port", 5439)
        xml.element("AvailabilityZone", configuration.region + "a")
        xml.element("ClusterCreateTime", RedshiftStandInAWSFormat.iso(RedshiftStandInControlPlane.seedDate(before: date, days: 30)))
        xml.element("MasterUsername", snapshot.masterUser)
        xml.element("ClusterVersion", "1.0")
        xml.element("EngineFullVersion", "Redshift " + configuration.build)
        xml.element("SnapshotType", snapshot.type)
        xml.element("NodeType", snapshot.nodeType)
        xml.element("NumberOfNodes", snapshot.numberOfNodes)
        xml.element("DBName", snapshot.databaseName)
        xml.element("VpcId", names.resourceID("vpc", for: "vpc"))
        xml.element("Encrypted", true)
        xml.element("EncryptedWithHSM", false)
        xml.group("AccountsWithRestoreAccess") { _ in }
        xml.element("OwnerAccount", configuration.account)
        xml.element("TotalBackupSizeInMegaBytes", RedshiftStandInAWSFormat.number(snapshot.sizeMB))
        xml.element("ActualIncrementalBackupSizeInMegaBytes", RedshiftStandInAWSFormat.number(snapshot.sizeMB))
        xml.element("BackupProgressInMegaBytes", RedshiftStandInAWSFormat.number((snapshot.sizeMB * fraction * 10).rounded() / 10))
        let rate = length.map { (snapshot.sizeMB / $0 * 10).rounded() / 10 } ?? 0
        xml.element("CurrentBackupRateInMegaBytesPerSecond", RedshiftStandInAWSFormat.number(status == "available" ? 0 : rate))
        let remaining = status == "available" ? 0 : snapshot.readyAt.map { max(0, Int($0.timeIntervalSince(date).rounded(.up))) } ?? -1
        xml.element("EstimatedSecondsToCompletion", remaining)
        xml.element("ElapsedTimeInSeconds", Int((status == "available" ? snapshot.readyAt ?? date : date).timeIntervalSince(snapshot.createdAt)))
        xml.element("SourceRegion", configuration.region)
        xml.group("Tags") { tags in
            for tag in snapshot.tags {
                tags.group("Tag") { item in
                    item.element("Key", tag.key)
                    item.element("Value", tag.value)
                }
            }
        }
        xml.list("RestorableNodeTypes", item: "NodeType", [snapshot.nodeType])
        xml.element("EnhancedVpcRouting", false)
        xml.element("MaintenanceTrackName", "current")
        if snapshot.type == "manual" {
            xml.element("ManualSnapshotRetentionPeriod", snapshot.retentionDays)
            if snapshot.retentionDays > 0 {
                let days = Int(date.timeIntervalSince(snapshot.createdAt) / 86_400)
                xml.element("ManualSnapshotRemainingDays", max(0, snapshot.retentionDays - days))
            }
        }
        xml.element("SnapshotRetentionStartTime", RedshiftStandInAWSFormat.iso(snapshot.createdAt))
        xml.element("SnapshotArn", names.clusterSnapshotARN(snapshot.identifier, of: snapshot.clusterIdentifier))
    }

    // MARK: Custom domains

    private func customDomainAssociations(_ parameters: RedshiftStandInQueryParameters, plane: RedshiftStandInControlPlane, requestID: String,
                                          at date: Date) throws(RedshiftStandInAWSError) -> StandInHTTPServer.Response {
        let size = try parameters.maxRecords(20...100, default: 100)
        let domain = parameters.text("CustomDomainName").map { $0.lowercased() }
        let certificate = parameters.text("CustomDomainCertificateArn")
        let associated = plane.clusters.compactMap { cluster in cluster.customDomainName.map { (domain: $0, cluster: cluster) } }
            .filter { association in
                (domain == nil || association.domain.lowercased() == domain) && (certificate == nil || names.certificateARN(for: association.domain) == certificate)
            }
        if (domain != nil || certificate != nil) && associated.isEmpty {
            throw RedshiftStandInAWSError(code: "CustomDomainAssociationNotFoundFault", message: "The custom domain association doesn't exist.", status: 404)
        }
        let page = try RedshiftStandInAWSFormat.page(associated, size: size, marker: parameters.text("Marker"), invalid: .invalid("The marker isn't valid."))
        return RedshiftStandInAWSFormat.queryDocument("DescribeCustomDomainAssociations", namespace: Self.namespace, requestID: requestID) { xml in
            xml.group("Associations") { list in
                for association in page.items {
                    list.group("Association") { item in
                        item.element("CustomDomainCertificateArn", names.certificateARN(for: association.domain))
                        item.element("CustomDomainCertificateExpiryDate",
                                     RedshiftStandInAWSFormat.iso(association.cluster.createdAt.addingTimeInterval(395 * 86_400)))
                        item.group("CertificateAssociations") { certificates in
                            certificates.group("CertificateAssociation") { pair in
                                pair.element("CustomDomainName", association.domain)
                                pair.element("ClusterIdentifier", association.cluster.identifier)
                            }
                        }
                    }
                }
            }
            xml.element("Marker", page.next)
        }
    }

    // MARK: Temporary database passwords

    /// GetClusterCredentials (as `IAM:` or, when it creates the user, `IAMA:` and the given DbUser, the session running as
    /// that user) and GetClusterCredentialsWithIAM (as the caller's own `IAM:` user or `IAMR:` role). The password goes
    /// to the fronts through the host, for the cluster, or for the workgroup a `redshift-serverless-` identifier names.
    private func credentials(_ action: String, _ parameters: RedshiftStandInQueryParameters, plane: RedshiftStandInControlPlane, region: String,
                             caller: RedshiftStandInAWSCaller, requestID: String, at date: Date) async throws(RedshiftStandInAWSError)
        -> StandInHTTPServer.Response {
        let withIAM = action == "GetClusterCredentialsWithIAM"
        var requestedUser: String?
        var autoCreate = false
        var groups: [String] = []
        if !withIAM {
            let user = try parameters.required("DbUser")
            if let problem = Self.databaseUserProblem(user, named: "DbUser") { throw .invalid(problem) }
            requestedUser = user
            autoCreate = try parameters.bool("AutoCreate") ?? false
            groups = parameters.list("DbGroups", item: "DbGroup")
            for group in groups {
                if let problem = Self.databaseUserProblem(group, named: "DbGroups") { throw .invalid(problem) }
            }
        }
        let database = parameters.text("DbName")
        let duration = try parameters.int("DurationSeconds") ?? Self.defaultDuration
        guard Self.durations.contains(duration) else {
            throw .invalid("The value of DurationSeconds must be from \(Self.durations.lowerBound) to \(Self.durations.upperBound).")
        }
        let target: (name: String, deployment: RedshiftDeployment)
        if let identifier = parameters.text("ClusterIdentifier") {
            if identifier.lowercased().hasPrefix(Self.serverlessPrefix),
               let workgroup = plane.workgroup(String(identifier.dropFirst(Self.serverlessPrefix.count))) {
                target = (workgroup.name, .serverless)
            } else if let cluster = plane.cluster(identifier) {
                target = (cluster.identifier, .provisioned)
            } else {
                throw .clusterNotFound(identifier)
            }
        } else if let domain = parameters.text("CustomDomainName")?.lowercased() {
            guard let cluster = plane.clusters.first(where: { $0.customDomainName?.lowercased() == domain }) else {
                throw RedshiftStandInAWSError(code: "ClusterNotFound", message: "Cluster with custom domain name \(domain) not found.", status: 404)
            }
            target = (cluster.identifier, .provisioned)
        } else {
            throw RedshiftStandInAWSError(code: "InvalidParameterCombination", message: "Either ClusterIdentifier or CustomDomainName must be specified.")
        }
        let account = configuration.account
        let resource = requestedUser.map { "arn:aws:redshift:\(region):\(account):dbuser:\(target.name)/\($0)" }
            ?? "arn:aws:redshift:\(region):\(account):dbname:\(target.name)/\(database ?? "dev")"
        if caller.isCopyRole { throw caller.denied("redshift:" + action, on: resource) }
        let signInUser = requestedUser.map { (autoCreate ? "IAMA:" : "IAM:") + $0 } ?? caller.databaseUser
        let password = RedshiftStandInAWSFormat.password()
        let expiration = date.addingTimeInterval(TimeInterval(duration))
        let credential = RedshiftStandInDatabaseCredential(source: withIAM ? .clusterCredentialsWithIAM : .clusterCredentials, signInUser: signInUser,
                                                           password: password, expiration: expiration, target: target.name,
                                                           deployment: target.deployment, database: database,
                                                           sessionUser: requestedUser ?? caller.databaseUser, createsUser: withIAM || autoCreate,
                                                           groups: groups, requestedBy: caller.arn)
        await host.issue(credential)
        return RedshiftStandInAWSFormat.queryDocument(action, namespace: Self.namespace, requestID: requestID) { xml in
            xml.element("DbUser", signInUser)
            xml.element("DbPassword", password)
            xml.element("Expiration", RedshiftStandInAWSFormat.iso(expiration))
            if withIAM { xml.element("NextRefreshTime", RedshiftStandInAWSFormat.iso(Self.nextRefresh(expiration, duration: duration))) }
        }
    }

    /// When a password lasting `duration` seconds is best fetched again: a quarter of its life, at most five minutes,
    /// before it expires.
    static func nextRefresh(_ expiration: Date, duration: Int) -> Date {
        expiration.addingTimeInterval(-min(300, TimeInterval(duration) / 4))
    }

    /// What's wrong with a database user or group name as GetClusterCredentials takes it (1 to 64 characters, starting
    /// with a letter, of letters, digits and `_+.@-`); nil when nothing is.
    static func databaseUserProblem(_ name: String, named parameter: String) -> String? {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_+.@-")
        guard (1...64).contains(name.count), let first = name.unicodeScalars.first, first.isASCII, CharacterSet.letters.contains(first),
              name.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return "\(parameter) \(name) isn't valid: it must be 1 to 64 characters, start with a letter, and hold only letters, digits and _+.@-."
        }
        return nil
    }
}
