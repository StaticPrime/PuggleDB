import Foundation
import PuggleDBKit

/// The clusters, workgroups, namespaces and snapshots a local Redshift stand-in's fake AWS endpoint describes, and how
/// AWS moves them from state to state:
/// - a pause goes "pausing", then "paused"; a resume "resuming", then "available";
/// - a reboot goes "rebooting", a resize "resizing", and a classic resize's cancel "cancelling-resize", each then
///   "available";
/// - a workgroup's change goes "MODIFYING", then "AVAILABLE";
/// - a snapshot goes "creating", then "available" ("CREATING", then "AVAILABLE" in Redshift Serverless).
///
/// Each change ends after its delay, unless its state is held. States are worked out from the time asked about, so
/// `admission(to:deployment:at:)` is right without anything settling them first; `settle(at:)` makes the changes that
/// have ended final and says what changed.
public struct RedshiftStandInControlPlane: Sendable, Hashable {
    /// How long each change takes, and the states that last until the stand-in stops so the UI can be seen in them.
    public struct Delays: Sendable, Hashable {
        /// Seconds for a pause, a resume, a reboot, an elastic resize, a workgroup's change and a snapshot.
        public var seconds: Double
        /// Seconds for a classic resize, which copies the data and takes longer.
        public var classicResizeSeconds: Double
        /// States held: "pausing", "resuming", "rebooting", "resizing", "cancelling-resize", "MODIFYING", "creating" or
        /// "CREATING". A change into one of them never ends.
        public var held: Set<String>

        public init(seconds: Double = 2, classicResizeSeconds: Double? = nil, held: Set<String> = []) {
            self.seconds = max(0, seconds)
            self.classicResizeSeconds = max(0, classicResizeSeconds ?? seconds * 2)
            self.held = held
        }

        /// When a change into `status` started at `date` ends, `seconds` later; nil when the state is held.
        func end(of status: String, from date: Date, seconds: Double) -> Date? {
            held.contains(status) ? nil : date.addingTimeInterval(seconds)
        }
    }

    /// A change under way, and what follows it.
    public struct Change: Sendable, Hashable {
        public enum Kind: String, Sendable, Hashable {
            case pause, resume, reboot, resize, cancelResize, modify, create
        }

        public var kind: Kind
        /// The state while it lasts: "pausing", "resizing", "MODIFYING".
        public var status: String
        /// The state after it: "paused", "available", "AVAILABLE".
        public var finalStatus: String
        public var startedAt: Date
        /// When it ends; nil while its state is held.
        public var endsAt: Date?

        public init(kind: Kind, status: String, finalStatus: String, startedAt: Date, endsAt: Date?) {
            self.kind = kind
            self.status = status
            self.finalStatus = finalStatus
            self.startedAt = startedAt
            self.endsAt = endsAt
        }

        /// Whether it has ended at `date`.
        public func isOver(at date: Date) -> Bool {
            endsAt.map { date >= $0 } ?? false
        }

        /// How far along it is at `date`, from 0 to 1; 0.5 while held.
        public func fraction(at date: Date) -> Double {
            guard let endsAt else { return 0.5 }
            let length = endsAt.timeIntervalSince(startedAt)
            guard length > 0 else { return 1 }
            return min(1, max(0, date.timeIntervalSince(startedAt) / length))
        }
    }

    /// A cluster's resize, as `DescribeResize` reports it: the one under way, or the last one.
    public struct Resize: Sendable, Hashable {
        public var isClassic: Bool
        public var fromNodeType: String
        public var fromNumberOfNodes: Int
        public var targetNodeType: String
        public var targetNumberOfNodes: Int
        public var startedAt: Date
        /// When it ended, or was cancelled; nil while it's under way.
        public var endedAt: Date?
        /// `DescribeResize`'s status once it's over: "SUCCEEDED", or "FAILED" after a cancel.
        public var outcome: String?
        /// How much data a classic resize copies, in megabytes.
        public var totalMB: Int

        /// "ClassicResize" or "ElasticResize".
        public var type: String { isClassic ? "ClassicResize" : "ElasticResize" }
        /// "single-node" or "multi-node".
        public var targetClusterType: String { targetNumberOfNodes == 1 ? "single-node" : "multi-node" }
    }

    /// A tag on a cluster or snapshot.
    public struct Tag: Sendable, Hashable {
        public var key: String
        public var value: String

        public init(key: String, value: String) {
            self.key = key
            self.value = value
        }
    }

    /// A provisioned cluster.
    public struct Cluster: Sendable, Hashable {
        public var identifier: String
        public var nodeType: String
        public var numberOfNodes: Int
        public var masterUser: String
        /// "dev".
        public var databaseName: String
        /// Its endpoint: "puggledb-test.c0ffee123abc.us-east-1.redshift.amazonaws.com", at 5439.
        public var address: String
        public var port: Int
        public var createdAt: Date
        /// `ClusterStatus` once every change has ended: "available" or "paused".
        public var settledStatus: String
        /// The change under way; nil when there's none.
        public var change: Change?
        /// The resize under way or the last one; nil when it has never been resized.
        public var resize: Resize?
        /// The custom domain name its connections may use, when it has one.
        public var customDomainName: String?
        /// 1 unless set: automated snapshots are kept a day.
        public var automatedSnapshotRetentionDays: Int
        /// -1: manual snapshots are kept until they're deleted.
        public var manualSnapshotRetentionDays: Int
        /// "us-east-1a".
        public var availabilityZone: String
        /// The ARN of the master user's password in AWS Secrets Manager.
        public var masterPasswordSecretARN: String?
        /// "arn:aws:redshift:us-east-1:123456789012:namespace:…".
        public var namespaceARN: String
        /// The IAM roles it may use (COPY, UNLOAD), by ARN.
        public var iamRoles: [String]
        public var tags: [Tag]

        /// `ClusterStatus` at `date`.
        public func status(at date: Date) -> String {
            guard let change else { return settledStatus }
            return change.isOver(at: date) ? change.finalStatus : change.status
        }

        /// `ClusterAvailabilityStatus` at `date`: "Available", "Unavailable", "Modifying" or "Maintenance".
        public func availability(at date: Date) -> String {
            switch status(at: date) {
            case "available": "Available"
            case "resizing", "cancelling-resize", "modifying": "Modifying"
            default: "Unavailable"
            }
        }

        /// "single-node" or "multi-node".
        public var clusterType: String { numberOfNodes == 1 ? "single-node" : "multi-node" }

        /// The resize under way at `date`; nil when none is.
        public func resizeUnderWay(at date: Date) -> Resize? {
            guard let change, [.resize, .cancelResize].contains(change.kind), !change.isOver(at: date) else { return nil }
            return resize
        }
    }

    /// A Redshift Serverless workgroup.
    public struct Workgroup: Sendable, Hashable {
        public var name: String
        public var namespaceName: String
        /// A made-up UUID that stays the same for the same name.
        public var id: String
        /// RPUs.
        public var baseCapacity: Int
        public var maxCapacity: Int
        /// "puggledb-wg.123456789012.us-east-1.redshift-serverless.amazonaws.com", at 5439.
        public var address: String
        public var port: Int
        public var createdAt: Date
        /// "AVAILABLE" once every change has ended.
        public var settledStatus: String
        public var change: Change?
        public var customDomainName: String?

        /// `status` at `date`.
        public func status(at date: Date) -> String {
            guard let change else { return settledStatus }
            return change.isOver(at: date) ? change.finalStatus : change.status
        }
    }

    /// A Redshift Serverless namespace.
    public struct Namespace: Sendable, Hashable {
        public var name: String
        public var id: String
        public var adminUser: String
        /// "dev".
        public var databaseName: String
        public var createdAt: Date
        /// "AVAILABLE".
        public var status: String
        public var adminPasswordSecretARN: String?
        public var iamRoles: [String]
    }

    /// A cluster's snapshot.
    public struct ClusterSnapshot: Sendable, Hashable {
        public var identifier: String
        public var clusterIdentifier: String
        /// "manual" or "automated".
        public var type: String
        public var createdAt: Date
        /// When it's done; nil while its "creating" state is held.
        public var readyAt: Date?
        public var nodeType: String
        public var numberOfNodes: Int
        public var databaseName: String
        public var masterUser: String
        /// Days a manual snapshot is kept; -1 until it's deleted.
        public var retentionDays: Int
        public var sizeMB: Double
        public var tags: [Tag]

        /// "creating" or "available" at `date`.
        public func status(at date: Date) -> String {
            readyAt.map { date >= $0 } ?? false ? "available" : "creating"
        }
    }

    /// A Redshift Serverless namespace's snapshot.
    public struct ServerlessSnapshot: Sendable, Hashable {
        public var name: String
        public var namespaceName: String
        public var createdAt: Date
        /// When it's done; nil while its "CREATING" state is held.
        public var readyAt: Date?
        /// Days it's kept; -1 until it's deleted.
        public var retentionDays: Int
        public var sizeMB: Double
        public var adminUser: String

        /// "CREATING" or "AVAILABLE" at `date`.
        public func status(at date: Date) -> String {
            readyAt.map { date >= $0 } ?? false ? "AVAILABLE" : "CREATING"
        }
    }

    /// What a settled change did, for the endpoint to pass on.
    public enum Effect: Sendable, Hashable {
        /// A cluster, workgroup or snapshot (by name) reached a new state.
        case stateChanged(resource: String, status: String)
        /// The sessions on a cluster end, with the reason the front gives them (a classic resize's switch to the new
        /// nodes).
        case endSessions(target: String, reason: String)
    }

    public var clusters: [Cluster] = []
    public var workgroups: [Workgroup] = []
    public var namespaces: [Namespace] = []
    public var clusterSnapshots: [ClusterSnapshot] = []
    public var serverlessSnapshots: [ServerlessSnapshot] = []
    public var delays = Delays()
    /// Whether an elastic resize may start from a single node; AWS offers only a classic resize there.
    public var allowsElasticResizeFromOneNode = false

    /// A control plane with nothing in it: everything the fronts ask about takes connections.
    public init() {}

    /// The clusters and workgroups `configuration` seeds, as they are at `date`: paused ones paused, every other one
    /// available, each cluster with an automated snapshot from the day before, and each namespace with one manual
    /// snapshot.
    public init(configuration: RedshiftStandInConfiguration, at date: Date = Date()) {
        delays = Delays(seconds: configuration.stateDelaySeconds)
        let created = Self.seedDate(before: date, days: 30)
        let names = RedshiftStandInAWSNames(configuration: configuration)
        for seed in configuration.clusters {
            clusters.append(Cluster(identifier: seed.identifier, nodeType: seed.nodeType, numberOfNodes: max(1, seed.numberOfNodes),
                                    masterUser: seed.masterUser, databaseName: "dev", address: configuration.host(ofCluster: seed.identifier), port: 5439,
                                    createdAt: created, settledStatus: seed.isPaused ? "paused" : "available", change: nil, resize: nil,
                                    customDomainName: nil, automatedSnapshotRetentionDays: 1, manualSnapshotRetentionDays: -1,
                                    availabilityZone: configuration.region + "a",
                                    masterPasswordSecretARN: names.secretARN(RedshiftStandInAWSNames.managedSecretName(of: seed.identifier, user: seed.masterUser)),
                                    namespaceARN: names.clusterNamespaceARN(of: seed.identifier),
                                    iamRoles: configuration.iamRoles.filter { $0.hasSuffix("/puggledb-copy") },
                                    tags: [Tag(key: "purpose", value: "puggledb-tests")]))
            clusterSnapshots.append(ClusterSnapshot(identifier: "rs:\(seed.identifier)-" + Self.snapshotStamp(date.addingTimeInterval(-86_400)),
                                                    clusterIdentifier: seed.identifier, type: "automated",
                                                    createdAt: date.addingTimeInterval(-86_400), readyAt: date.addingTimeInterval(-86_000),
                                                    nodeType: seed.nodeType, numberOfNodes: max(1, seed.numberOfNodes), databaseName: "dev",
                                                    masterUser: seed.masterUser, retentionDays: 1, sizeMB: 384.5, tags: []))
        }
        for seed in configuration.workgroups {
            workgroups.append(Workgroup(name: seed.name, namespaceName: seed.namespace, id: names.uuid(for: "workgroup/" + seed.name),
                                        baseCapacity: seed.baseCapacity, maxCapacity: seed.maxCapacity, address: configuration.host(ofWorkgroup: seed.name),
                                        port: 5439, createdAt: created, settledStatus: "AVAILABLE", change: nil, customDomainName: nil))
            guard !namespaces.contains(where: { $0.name == seed.namespace }) else { continue }
            namespaces.append(Namespace(name: seed.namespace, id: names.uuid(for: "namespace/" + seed.namespace), adminUser: seed.adminUser, databaseName: "dev",
                                        createdAt: created, status: "AVAILABLE",
                                        adminPasswordSecretARN: names.secretARN(RedshiftStandInAWSNames.managedSecretName(of: seed.namespace, user: seed.adminUser)),
                                        iamRoles: configuration.iamRoles.filter { $0.hasSuffix("/puggledb-copy") }))
            serverlessSnapshots.append(ServerlessSnapshot(name: seed.namespace + "-first", namespaceName: seed.namespace,
                                                          createdAt: date.addingTimeInterval(-2 * 86_400), readyAt: date.addingTimeInterval(-2 * 86_400 + 300),
                                                          retentionDays: -1, sizeMB: 512, adminUser: seed.adminUser))
        }
        settledSnapshots = Set(clusterSnapshots.map(\.identifier) + serverlessSnapshots.map { "serverless/" + $0.name })
    }

    /// Whether nothing is in it yet.
    public var isEmpty: Bool { clusters.isEmpty && workgroups.isEmpty }

    // MARK: What the fronts ask

    /// Whether the cluster (by identifier) or workgroup (by name) `target` takes connections at `date`. One the control
    /// plane doesn't know takes them, so a front works without the fake AWS endpoint.
    public func admission(to target: String, deployment: RedshiftDeployment, at date: Date = Date()) -> RedshiftStandInAdmission {
        switch deployment {
        case .provisioned:
            guard let cluster = cluster(target) else { return .open }
            let status = cluster.status(at: date)
            switch status {
            case "available", "modifying", "available, prep-for-resize", "available, resize-cleanup": return .open
            case "resizing" where cluster.resize?.isClassic == true: return .readOnly(status: status)
            default: return .closed(status: status)
            }
        case .serverless:
            guard let workgroup = workgroup(target) else { return .open }
            let status = workgroup.status(at: date)
            return ["AVAILABLE", "MODIFYING"].contains(status) ? .open : .closed(status: status)
        }
    }

    /// Whether the endpoint `endpoint` names takes connections at `date`.
    public func admission(to endpoint: RedshiftStandInEndpoint, at date: Date = Date()) -> RedshiftStandInAdmission {
        admission(to: endpoint.target, deployment: endpoint.deployment, at: date)
    }

    // MARK: Lookups

    public func cluster(_ identifier: String) -> Cluster? {
        clusters.first { $0.identifier == identifier.lowercased() }
    }

    public func workgroup(_ name: String) -> Workgroup? {
        workgroups.first { $0.name == name }
    }

    public func namespace(_ name: String) -> Namespace? {
        namespaces.first { $0.name == name }
    }

    // MARK: Settling

    /// Makes every change that has ended by `date` final (a resize's new nodes, a pause's "paused"), and returns what
    /// changed, in order.
    public mutating func settle(at date: Date) -> [Effect] {
        var effects: [Effect] = []
        for index in clusters.indices {
            guard let change = clusters[index].change, change.isOver(at: date) else { continue }
            clusters[index].settledStatus = change.finalStatus
            clusters[index].change = nil
            if change.kind == .resize, var resize = clusters[index].resize {
                clusters[index].nodeType = resize.targetNodeType
                clusters[index].numberOfNodes = resize.targetNumberOfNodes
                resize.endedAt = change.endsAt
                resize.outcome = "SUCCEEDED"
                clusters[index].resize = resize
                if resize.isClassic {
                    effects.append(.endSessions(target: clusters[index].identifier, reason: "The cluster is switching to its resized nodes."))
                }
            } else if change.kind == .cancelResize, var resize = clusters[index].resize {
                resize.endedAt = change.endsAt
                resize.outcome = "FAILED"
                clusters[index].resize = resize
            }
            effects.append(.stateChanged(resource: clusters[index].identifier, status: change.finalStatus))
        }
        for index in workgroups.indices {
            guard let change = workgroups[index].change, change.isOver(at: date) else { continue }
            workgroups[index].settledStatus = change.finalStatus
            workgroups[index].change = nil
            effects.append(.stateChanged(resource: workgroups[index].name, status: change.finalStatus))
        }
        for index in clusterSnapshots.indices {
            guard let ready = clusterSnapshots[index].readyAt, ready <= date, !settledSnapshots.contains(clusterSnapshots[index].identifier) else { continue }
            settledSnapshots.insert(clusterSnapshots[index].identifier)
            effects.append(.stateChanged(resource: clusterSnapshots[index].identifier, status: "available"))
        }
        for index in serverlessSnapshots.indices {
            guard let ready = serverlessSnapshots[index].readyAt, ready <= date,
                  !settledSnapshots.contains("serverless/" + serverlessSnapshots[index].name) else { continue }
            settledSnapshots.insert("serverless/" + serverlessSnapshots[index].name)
            effects.append(.stateChanged(resource: serverlessSnapshots[index].name, status: "AVAILABLE"))
        }
        return effects
    }

    /// Snapshots whose readiness `settle(at:)` has passed on already (the seeded ones count as passed on).
    private var settledSnapshots: Set<String> = []

    // MARK: Changes

    /// The node types Redshift offers, and the most nodes a cluster of each may have.
    static let nodeLimits: [String: Int] = [
        "dc2.large": 32, "dc2.8xlarge": 128, "ra3.large": 32, "ra3.xlplus": 32, "ra3.4xlarge": 128, "ra3.16xlarge": 128,
        "rg.large": 32, "rg.xlarge": 32, "rg.4xlarge": 128, "rg.12xlarge": 128,
    ]

    /// Starts pausing a cluster: AWS takes a final snapshot and ends every session. Only an available cluster that keeps
    /// automated snapshots pauses.
    mutating func pauseCluster(_ identifier: String, at date: Date) throws(RedshiftStandInAWSError) -> Cluster {
        let index = try clusterIndex(identifier)
        let status = clusters[index].status(at: date)
        guard status == "available" else { throw .invalidClusterState(identifier, status: status, action: "paused") }
        guard clusters[index].automatedSnapshotRetentionDays != 0 else {
            throw RedshiftStandInAWSError(code: "UnsupportedOperation",
                                          message: "Cluster \(identifier) can't be paused because its automated snapshot retention period is 0.")
        }
        start(.pause, status: "pausing", final: "paused", seconds: delays.seconds, on: index, at: date)
        return clusters[index]
    }

    /// Starts resuming a paused cluster.
    mutating func resumeCluster(_ identifier: String, at date: Date) throws(RedshiftStandInAWSError) -> Cluster {
        let index = try clusterIndex(identifier)
        let status = clusters[index].status(at: date)
        guard status == "paused" else { throw .invalidClusterState(identifier, status: status, action: "resumed") }
        start(.resume, status: "resuming", final: "available", seconds: delays.seconds, on: index, at: date)
        return clusters[index]
    }

    /// Starts rebooting an available cluster.
    mutating func rebootCluster(_ identifier: String, at date: Date) throws(RedshiftStandInAWSError) -> Cluster {
        let index = try clusterIndex(identifier)
        let status = clusters[index].status(at: date)
        guard status == "available" else { throw .invalidClusterState(identifier, status: status, action: "rebooted") }
        start(.reboot, status: "rebooting", final: "available", seconds: delays.seconds, on: index, at: date)
        return clusters[index]
    }

    /// Starts resizing an available cluster to `nodeType` (nil: the same) and `numberOfNodes` (nil: the same),
    /// elastic unless `classic`. An elastic resize keeps the node type (AWS's elastic node types only), stays within
    /// half and double the nodes, and doesn't start from one node.
    mutating func resizeCluster(_ identifier: String, nodeType: String?, clusterType: String?, numberOfNodes: Int?, classic: Bool,
                                at date: Date) throws(RedshiftStandInAWSError) -> Cluster {
        let index = try clusterIndex(identifier)
        let cluster = clusters[index]
        let status = cluster.status(at: date)
        guard status == "available" else { throw .invalidClusterState(identifier, status: status, action: "resized") }
        let targetType = nodeType ?? cluster.nodeType
        guard let limit = Self.nodeLimits[targetType] else {
            throw RedshiftStandInAWSError(code: "UnsupportedOptionFault", message: "Node type \(targetType) isn't supported.")
        }
        let count = numberOfNodes ?? (clusterType == "single-node" ? 1 : cluster.numberOfNodes)
        if let clusterType {
            guard ["single-node", "multi-node"].contains(clusterType) else {
                throw RedshiftStandInAWSError(code: "InvalidParameterValue", message: "Invalid cluster type \(clusterType). Use single-node or multi-node.")
            }
            guard (clusterType == "single-node") == (count == 1) else {
                throw RedshiftStandInAWSError(code: "InvalidParameterCombination",
                                              message: "A single-node cluster has one node, and a multi-node cluster at least two.")
            }
        }
        guard count >= 1 else { throw RedshiftStandInAWSError(code: "InvalidParameterValue", message: "The number of nodes must be at least 1.") }
        guard count <= limit else {
            throw RedshiftStandInAWSError(code: "NumberOfNodesPerClusterLimitExceeded",
                                          message: "A cluster of \(targetType) nodes can have at most \(limit) nodes.")
        }
        guard targetType != cluster.nodeType || count != cluster.numberOfNodes else {
            throw RedshiftStandInAWSError(code: "UnsupportedOperation", message: "The cluster already has \(count) \(targetType) node\(count == 1 ? "" : "s").")
        }
        if !classic {
            guard targetType == cluster.nodeType else {
                throw RedshiftStandInAWSError(code: "UnsupportedOperation",
                                              message: "An elastic resize keeps the node type. Use a classic resize to change it.")
            }
            guard cluster.numberOfNodes > 1 || allowsElasticResizeFromOneNode else {
                throw RedshiftStandInAWSError(code: "UnsupportedOperation",
                                              message: "A single-node cluster can't be resized elastically. Use a classic resize.")
            }
            guard count * 2 >= cluster.numberOfNodes, count <= cluster.numberOfNodes * 2 else {
                throw RedshiftStandInAWSError(code: "UnsupportedOperation",
                                              message: "An elastic resize goes to between half and double the nodes. Use a classic resize.")
            }
        }
        clusters[index].resize = Resize(isClassic: classic, fromNodeType: cluster.nodeType, fromNumberOfNodes: cluster.numberOfNodes,
                                        targetNodeType: targetType, targetNumberOfNodes: count, startedAt: date, endedAt: nil, outcome: nil,
                                        totalMB: classic ? 2048 * max(1, cluster.numberOfNodes) : 0)
        start(.resize, status: "resizing", final: "available", seconds: classic ? delays.classicResizeSeconds : delays.seconds, on: index, at: date)
        return clusters[index]
    }

    /// Cancels a classic resize under way: the cluster goes "cancelling-resize", then back to "available" as it was.
    mutating func cancelResize(_ identifier: String, at date: Date) throws(RedshiftStandInAWSError) -> Cluster {
        let index = try clusterIndex(identifier)
        guard let resize = clusters[index].resizeUnderWay(at: date) else {
            throw RedshiftStandInAWSError(code: "ResizeNotFound", message: "No resize is in progress on cluster \(identifier).", status: 404)
        }
        guard resize.isClassic, clusters[index].change?.kind == .resize else {
            throw RedshiftStandInAWSError(code: "UnsupportedOperation", message: "Only a classic resize can be cancelled, and only once.")
        }
        start(.cancelResize, status: "cancelling-resize", final: "available", seconds: delays.seconds, on: index, at: date)
        return clusters[index]
    }

    /// Starts a manual snapshot of an available cluster.
    mutating func createClusterSnapshot(_ name: String, of identifier: String, retentionDays: Int,
                                        at date: Date) throws(RedshiftStandInAWSError) -> ClusterSnapshot {
        let index = try clusterIndex(identifier)
        let cluster = clusters[index]
        guard !clusterSnapshots.contains(where: { $0.identifier == name }) else {
            throw RedshiftStandInAWSError(code: "ClusterSnapshotAlreadyExists",
                                          message: "Cannot create the snapshot because a snapshot with the identifier \(name) already exists.")
        }
        let status = cluster.status(at: date)
        guard status == "available" else { throw .invalidClusterState(identifier, status: status, action: "snapshotted") }
        let snapshot = ClusterSnapshot(identifier: name, clusterIdentifier: cluster.identifier, type: "manual", createdAt: date,
                                       readyAt: delays.end(of: "creating", from: date, seconds: delays.seconds), nodeType: cluster.nodeType,
                                       numberOfNodes: cluster.numberOfNodes, databaseName: cluster.databaseName, masterUser: cluster.masterUser,
                                       retentionDays: retentionDays, sizeMB: 384.5, tags: [])
        clusterSnapshots.append(snapshot)
        return snapshot
    }

    /// Changes a workgroup's base or maximum capacity (one per call, as AWS takes them): it goes "MODIFYING", then
    /// "AVAILABLE". A workgroup that's changing already refuses with ConflictException.
    mutating func updateWorkgroup(_ name: String, baseCapacity: Int?, maxCapacity: Int?, region: String,
                                  at date: Date) throws(RedshiftStandInAWSError) -> Workgroup {
        guard let index = workgroups.firstIndex(where: { $0.name == name }) else { throw .workgroupNotFound(name) }
        let status = workgroups[index].status(at: date)
        guard status == "AVAILABLE" else {
            throw RedshiftStandInAWSError(code: "ConflictException", message: "There is an operation running on the workgroup \(name). Try again later.")
        }
        let base = baseCapacity ?? workgroups[index].baseCapacity
        let maximum = maxCapacity ?? workgroups[index].maxCapacity
        if let baseCapacity, !RedshiftAWSClient.baseCapacityChoices(in: region).contains(baseCapacity) {
            throw RedshiftStandInAWSError(code: "ValidationException",
                                          message: "The base capacity \(baseCapacity) isn't valid in \(region): use 8 to 512 RPUs in steps of 8"
                                            + (RedshiftAWSClient.baseCapacityChoices(in: region).first == 4 ? ", or 4." : "."))
        }
        if let maxCapacity, maxCapacity < 8 || maxCapacity > RedshiftAWSClient.maxCapacityLimit || maxCapacity % 8 != 0 {
            throw RedshiftStandInAWSError(code: "ValidationException",
                                          message: "The maximum capacity \(maxCapacity) isn't valid: use 8 to \(RedshiftAWSClient.maxCapacityLimit) RPUs in steps of 8.")
        }
        guard base <= maximum else {
            throw RedshiftStandInAWSError(code: "ValidationException",
                                          message: "The base capacity (\(base) RPUs) can't be more than the maximum capacity (\(maximum) RPUs).")
        }
        workgroups[index].baseCapacity = base
        workgroups[index].maxCapacity = maximum
        workgroups[index].change = Change(kind: .modify, status: "MODIFYING", finalStatus: "AVAILABLE", startedAt: date,
                                          endsAt: delays.end(of: "MODIFYING", from: date, seconds: delays.seconds))
        return workgroups[index]
    }

    /// Starts a snapshot of a namespace that has a workgroup.
    mutating func createServerlessSnapshot(_ name: String, of namespaceName: String, retentionDays: Int,
                                           at date: Date) throws(RedshiftStandInAWSError) -> ServerlessSnapshot {
        guard let namespace = namespace(namespaceName) else { throw .namespaceNotFound(namespaceName) }
        guard !serverlessSnapshots.contains(where: { $0.name == name }) else {
            throw RedshiftStandInAWSError(code: "ConflictException", message: "A snapshot named \(name) already exists.")
        }
        guard workgroups.contains(where: { $0.namespaceName == namespaceName }) else {
            throw RedshiftStandInAWSError(code: "ValidationException", message: "The namespace \(namespaceName) has no workgroup to take a snapshot with.")
        }
        let snapshot = ServerlessSnapshot(name: name, namespaceName: namespaceName, createdAt: date,
                                          readyAt: delays.end(of: "CREATING", from: date, seconds: delays.seconds), retentionDays: retentionDays,
                                          sizeMB: 512, adminUser: namespace.adminUser)
        serverlessSnapshots.append(snapshot)
        return snapshot
    }

    /// The index of a cluster, or AWS's ClusterNotFound.
    func clusterIndex(_ identifier: String) throws(RedshiftStandInAWSError) -> Int {
        guard let index = clusters.firstIndex(where: { $0.identifier == identifier.lowercased() }) else { throw .clusterNotFound(identifier) }
        return index
    }

    /// Starts a change on a cluster, ending `seconds` from `date` unless its state is held.
    private mutating func start(_ kind: Change.Kind, status: String, final: String, seconds: Double, on index: Int, at date: Date) {
        clusters[index].settledStatus = clusters[index].status(at: date)
        clusters[index].change = Change(kind: kind, status: status, finalStatus: final, startedAt: date,
                                        endsAt: delays.end(of: status, from: date, seconds: seconds))
    }

    // MARK: Seeds

    /// Midnight UTC `days` before `date`, so seeded dates don't move within a day.
    static func seedDate(before date: Date, days: Int) -> Date {
        let day = (date.timeIntervalSince1970 / 86_400).rounded(.down) * 86_400
        return Date(timeIntervalSince1970: day - Double(days) * 86_400)
    }

    /// An automated snapshot's date in its name: "2026-12-06-04-31-08".
    static func snapshotStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd-HH-mm-ss"
        return formatter.string(from: date)
    }
}
