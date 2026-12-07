#if DEBUG
import Foundation
import os
import PuggleDBKit

/// The cluster's and workgroup's tools ask AWS, not SQL, so the made-up account's sessions answer none of their
/// statements: the made-up account's AWS answers are `SampleRedshiftControlPlane`'s.
nonisolated extension SampleRedshiftData {
    /// The answer to one of the area's statements; nil for any other (the area sends none).
    static func clusterAnswer(to text: String, upper: String, parameters: [RelationalParameter], state: inout SampleRedshiftSessionState)
        -> [RelationalEvent]? {
        nil
    }
}

/// The made-up account's AWS control plane: what a made-up connection's cluster and workgroup tools ask in place of AWS
/// (`RedshiftWindowController.redshiftAWSControl(for:)`), as AWS would answer them, a moment later:
/// - the provisioned cluster `pugshop` (two ra3.xlplus nodes in us-west-2, available), which pauses, resumes, reboots and
///   resizes (elastic to 1, 3 or 4 nodes of its own type, or classic to any size it offers), passing through AWS's
///   statuses ("pausing", "resuming", "rebooting", "resizing", "cancelling-resize") for a step (`step`, longer for a
///   resize) before it settles;
/// - its snapshots: two automated and one manual, and the manual ones taken here ("creating", then "available");
/// - the Serverless workgroup `pugshop` in the namespace `pugshop-ns` (base 8 RPUs, at most 64, "AVAILABLE"), whose
///   capacity changes one `UpdateWorkgroup` at a time ("MODIFYING", then "AVAILABLE"), with settings that include query
///   queues and limits (`wlm_json_configuration`, `max_query_execution_time`) and a query group;
/// - the namespace's snapshots: two, and those taken here.
///
/// Calls are recorded in AWS's words ("PauseCluster pugshop", "UpdateWorkgroup pugshop maxCapacity=128"), so checks can
/// say what was asked and when; `failNext(_:with:)` makes the next call of an action fail with AWS's error, and
/// `answers` set to false makes made-up connections have no AWS access. AWS's refusals are made-up but in its form: an
/// `AWSServiceError` with AWS's code.
nonisolated final class SampleRedshiftControlPlane: RedshiftAWSControl {
    static let shared = SampleRedshiftControlPlane()

    let region = SampleRedshiftData.region

    /// A change AWS finishes a moment after it starts.
    private enum Finish: Sendable {
        case paused, resumed, rebooted
        case resized(nodeType: String, numberOfNodes: Int)
        case resizeCancelled
        case clusterSnapshotTaken(String)
        case workgroupChanged
        case serverlessSnapshotTaken(String)
    }

    private struct State: Sendable {
        var answers = true
        var step: Duration = .seconds(2)
        var cluster: RedshiftAWSCluster
        var resize: RedshiftAWSResizeProgress?
        /// When the resize under way began and when it's done, for its progress.
        var resizeTimes: (start: ContinuousClock.Instant, end: ContinuousClock.Instant)?
        var clusterSnapshots: [RedshiftAWSClusterSnapshot]
        var workgroup: RedshiftAWSWorkgroup
        var namespace: RedshiftAWSNamespace
        var serverlessSnapshots: [RedshiftAWSServerlessSnapshot]
        var finishing: [(at: ContinuousClock.Instant, finish: Finish)] = []
        var calls: [String] = []
        /// The error the next call of an action throws, by the action's name.
        var failures: [String: AWSServiceError] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: SampleRedshiftControlPlane.start())

    // MARK: For checks

    /// Whether made-up connections have AWS access: when false, their tools say they have none.
    var answers: Bool {
        get { state.withLock { $0.answers } }
        set { state.withLock { $0.answers = newValue } }
    }

    /// How long a change takes to settle: a pause, a resume, a reboot, a snapshot, a capacity change (an elastic resize
    /// takes three steps, a classic one five).
    var step: Duration {
        get { state.withLock { $0.step } }
        set { state.withLock { $0.step = newValue } }
    }

    /// Every call since the last `reset()` or `clearCalls()`, in AWS's words: the action and what it names.
    var calls: [String] { state.withLock { $0.calls } }

    func clearCalls() {
        state.withLock { $0.calls = [] }
    }

    /// Starts over: the cluster and the workgroup as they began, the first snapshots, AWS access, a two-second step, and
    /// no calls recorded.
    func reset() {
        state.withLock { $0 = Self.start() }
    }

    /// Makes the next call of `action` ("PauseCluster", "UpdateWorkgroup") fail with `error`.
    func failNext(_ action: String, with error: AWSServiceError) {
        state.withLock { $0.failures[action] = error }
    }

    /// Changes the cluster as AWS would describe it, to put it in a state a check needs (keys in an HSM, automated
    /// snapshots off, a status of AWS's).
    func changeCluster(_ change: @Sendable (inout RedshiftAWSCluster) -> Void) {
        state.withLock { change(&$0.cluster) }
    }

    /// Changes the workgroup as AWS would describe it.
    func changeWorkgroup(_ change: @Sendable (inout RedshiftAWSWorkgroup) -> Void) {
        state.withLock { change(&$0.workgroup) }
    }

    /// An error in AWS's form.
    static func refusal(_ code: String, _ message: String, action: String, status: Int = 400, resource: String? = nil) -> AWSServiceError {
        AWSServiceError(code: code, message: message, status: status, action: action, region: SampleRedshiftData.region, resourceName: resource)
    }

    // MARK: Provisioned clusters

    func cluster(_ identifier: String) async throws -> RedshiftAWSCluster {
        try await call("DescribeClusters", identifier) { state, _ in
            try Self.found(identifier, in: state, action: "DescribeClusters")
            return state.cluster
        }
    }

    func clusterIdentifier(forCustomDomain domain: String) async throws -> String {
        try await call("DescribeCustomDomainAssociations", domain) { _, _ in
            throw Self.refusal("CustomDomainAssociationNotFoundFault", "No cluster uses the custom domain name \(domain).",
                               action: "redshift:DescribeCustomDomainAssociations", status: 404, resource: domain)
        }
    }

    func pauseCluster(_ identifier: String) async throws -> RedshiftAWSCluster {
        try await call("PauseCluster", identifier) { state, now in
            try Self.found(identifier, in: state, action: "PauseCluster")
            guard state.cluster.canPause else {
                throw Self.refusal("InvalidClusterState", "You can't pause cluster \(identifier) because it's in the \(state.cluster.status) state.",
                                   action: "redshift:PauseCluster", resource: identifier)
            }
            state.cluster.status = "pausing"
            state.cluster.availability = "Unavailable"
            state.finishing.append((now + state.step, .paused))
            return state.cluster
        }
    }

    func resumeCluster(_ identifier: String) async throws -> RedshiftAWSCluster {
        try await call("ResumeCluster", identifier) { state, now in
            try Self.found(identifier, in: state, action: "ResumeCluster")
            guard state.cluster.canResume else {
                throw Self.refusal("InvalidClusterState", "You can't resume cluster \(identifier) because it isn't paused.",
                                   action: "redshift:ResumeCluster", resource: identifier)
            }
            state.cluster.status = "resuming"
            state.cluster.availability = "Modifying"
            state.finishing.append((now + state.step, .resumed))
            return state.cluster
        }
    }

    func rebootCluster(_ identifier: String) async throws -> RedshiftAWSCluster {
        try await call("RebootCluster", identifier) { state, now in
            try Self.found(identifier, in: state, action: "RebootCluster")
            guard state.cluster.isAvailable else {
                throw Self.refusal("InvalidClusterState", "The cluster \(identifier) isn't in the available state.", action: "redshift:RebootCluster",
                                   resource: identifier)
            }
            state.cluster.status = "rebooting"
            state.cluster.availability = "Modifying"
            state.finishing.append((now + state.step, .rebooted))
            return state.cluster
        }
    }

    func resizeCluster(_ identifier: String, to resize: RedshiftAWSResize) async throws -> RedshiftAWSCluster {
        let detail = [identifier, resize.nodeType ?? "", resize.numberOfNodes.map(String.init) ?? "", resize.isClassic ? "classic" : "elastic"]
            .filter { !$0.isEmpty }.joined(separator: " ")
        return try await call("ResizeCluster", detail) { state, now in
            try Self.found(identifier, in: state, action: "ResizeCluster")
            guard state.cluster.isAvailable else {
                throw Self.refusal("InvalidClusterState", "The cluster \(identifier) isn't in the available state.", action: "redshift:ResizeCluster",
                                   resource: identifier)
            }
            let nodeType = resize.nodeType ?? state.cluster.nodeType
            let count = resize.numberOfNodes ?? state.cluster.numberOfNodes
            guard Self.options.contains(where: { $0.nodeType == nodeType && $0.numberOfNodes == count }) else {
                throw Self.refusal("InvalidParameterCombination", "The cluster can't be resized to \(count) nodes of type \(nodeType).",
                                   action: "redshift:ResizeCluster", resource: identifier)
            }
            if !resize.isClassic, nodeType == state.cluster.nodeType, !state.cluster.elasticResizeNodeCounts.contains(count) {
                throw Self.refusal("UnsupportedOperation", "Elastic resize doesn't support \(count) nodes for this cluster. Use classic resize instead.",
                                   action: "redshift:ResizeCluster", resource: identifier)
            }
            let type = resize.isClassic ? "ClassicResize" : "ElasticResize"
            let end = now + state.step * (resize.isClassic ? 5 : 3)
            state.cluster.status = "resizing"
            state.cluster.availability = "Modifying"
            state.cluster.resize = RedshiftAWSCluster.ResizeInfo(type: type, allowsCancel: resize.isClassic)
            state.cluster.pending = RedshiftAWSCluster.PendingChanges(nodeType: nodeType, numberOfNodes: count,
                                                                       clusterType: count == 1 ? "single-node" : "multi-node")
            var progress = RedshiftAWSResizeProgress(status: "IN_PROGRESS", type: type, targetNodeType: nodeType, targetNumberOfNodes: count)
            progress.targetClusterType = count == 1 ? "single-node" : "multi-node"
            progress.totalMB = 52_480
            progress.progressMB = 0
            progress.percentDone = 0
            progress.elapsedSeconds = 0
            state.resize = progress
            state.resizeTimes = (now, end)
            state.finishing.append((end, .resized(nodeType: nodeType, numberOfNodes: count)))
            return state.cluster
        }
    }

    func resizeProgress(_ identifier: String) async throws -> RedshiftAWSResizeProgress? {
        try await call("DescribeResize", identifier) { state, now in
            try Self.found(identifier, in: state, action: "DescribeResize")
            guard var progress = state.resize else { return nil }
            if let times = state.resizeTimes, progress.status == "IN_PROGRESS" {
                let done = min(1, max(0, (now - times.start) / (times.end - times.start)))
                progress.percentDone = (done * 1000).rounded() / 10
                progress.progressMB = Int(Double(progress.totalMB ?? 0) * done)
                progress.elapsedSeconds = Int((now - times.start).components.seconds)
                progress.estimatedSecondsLeft = Int((times.end - now).components.seconds)
                progress.megabytesPerSecond = 61.4
            }
            return progress
        }
    }

    func cancelResize(_ identifier: String) async throws -> RedshiftAWSResizeProgress {
        try await call("CancelResize", identifier) { state, now in
            try Self.found(identifier, in: state, action: "CancelResize")
            guard var progress = state.resize, progress.status == "IN_PROGRESS" else {
                throw Self.refusal("ResizeNotFound", "The cluster \(identifier) isn't being resized.", action: "redshift:CancelResize", status: 404,
                                   resource: identifier)
            }
            guard state.cluster.resize?.allowsCancel == true else {
                throw Self.refusal("InvalidClusterState", "This resize can't be cancelled.", action: "redshift:CancelResize", resource: identifier)
            }
            state.finishing.removeAll {
                if case .resized = $0.finish { return true }
                return false
            }
            state.cluster.status = "cancelling-resize"
            progress.status = "CANCELLING"
            state.resize = progress
            state.resizeTimes = nil
            state.finishing.append((now + state.step, .resizeCancelled))
            return progress
        }
    }

    func resizeOptions(_ identifier: String) async throws -> [RedshiftAWSNodeOption] {
        try await call("DescribeNodeConfigurationOptions", identifier) { state, _ in
            try Self.found(identifier, in: state, action: "DescribeNodeConfigurationOptions")
            return Self.options
        }
    }

    func clusterSnapshots(_ identifier: String, type: String?) async throws -> [RedshiftAWSClusterSnapshot] {
        try await call("DescribeClusterSnapshots", identifier) { state, _ in
            try Self.found(identifier, in: state, action: "DescribeClusterSnapshots")
            let wanted = type?.lowercased()
            return state.clusterSnapshots.filter { wanted == nil || $0.type == wanted }
                .sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
        }
    }

    func createClusterSnapshot(of identifier: String, name: String, retentionDays: Int?) async throws -> RedshiftAWSClusterSnapshot {
        try await call("CreateClusterSnapshot", identifier + " " + name) { state, now in
            try Self.found(identifier, in: state, action: "CreateClusterSnapshot")
            if let problem = RedshiftAWSClient.snapshotNameProblem(name) {
                throw Self.refusal("InvalidParameterValue", problem, action: "redshift:CreateClusterSnapshot", resource: name)
            }
            guard !state.clusterSnapshots.contains(where: { $0.identifier == name }) else {
                throw Self.refusal("ClusterSnapshotAlreadyExists", "Cannot create the snapshot because a snapshot with the identifier \(name) already exists.",
                                   action: "redshift:CreateClusterSnapshot", resource: name)
            }
            guard state.cluster.isAvailable else {
                throw Self.refusal("InvalidClusterState", "The cluster \(identifier) isn't in the available state.",
                                   action: "redshift:CreateClusterSnapshot", resource: identifier)
            }
            var snapshot = RedshiftAWSClusterSnapshot(identifier: name, clusterIdentifier: identifier, createdAt: Date(), status: "creating", type: "manual")
            snapshot.nodeType = state.cluster.nodeType
            snapshot.numberOfNodes = state.cluster.numberOfNodes
            snapshot.databaseName = state.cluster.databaseName
            snapshot.retentionDays = retentionDays
            snapshot.remainingDays = retentionDays
            snapshot.isEncrypted = true
            snapshot.ownerAccount = SampleRedshiftData.accountID
            state.clusterSnapshots.append(snapshot)
            state.finishing.append((now + state.step, .clusterSnapshotTaken(name)))
            return snapshot
        }
    }

    // MARK: Serverless

    func workgroup(_ name: String) async throws -> RedshiftAWSWorkgroup {
        try await call("GetWorkgroup", name) { state, _ in
            try Self.found(workgroup: name, in: state, action: "GetWorkgroup")
            return state.workgroup
        }
    }

    func workgroupName(forCustomDomain domain: String) async throws -> String {
        try await call("ListCustomDomainAssociations", domain) { _, _ in
            throw Self.refusal("ResourceNotFoundException", "No workgroup uses the custom domain name \(domain).",
                               action: "redshift-serverless:ListCustomDomainAssociations", status: 404, resource: domain)
        }
    }

    /// Sends one `UpdateWorkgroup` for each value that differs from `workgroup`'s, the maximum first when the new base is
    /// above the old maximum, waiting between them until the workgroup is available again, as the client does.
    func setCapacity(of workgroup: RedshiftAWSWorkgroup, base: Int?, max: Int?, pollInterval: Duration, timeout: Duration) async throws
        -> RedshiftAWSWorkgroup {
        let newBase = base.flatMap { $0 == workgroup.baseCapacity ? nil : $0 }
        let newMax = max.flatMap { $0 == workgroup.maxCapacity ? nil : $0 }
        var changes: [(key: String, value: Int)] = []
        if let newBase, let newMax, newBase > workgroup.maxCapacity ?? Int.max {
            changes = [("maxCapacity", newMax), ("baseCapacity", newBase)]
        } else {
            if let newBase { changes.append(("baseCapacity", newBase)) }
            if let newMax { changes.append(("maxCapacity", newMax)) }
        }
        var described = workgroup
        for (index, change) in changes.enumerated() {
            if index > 0 { try await Task.sleep(for: step + .milliseconds(100)) }
            described = try await update(workgroup.name, key: change.key, value: change.value)
        }
        return described
    }

    /// One `UpdateWorkgroup` of one capacity.
    private func update(_ name: String, key: String, value: Int) async throws -> RedshiftAWSWorkgroup {
        try await call("UpdateWorkgroup", "\(name) \(key)=\(value)") { state, now in
            try Self.found(workgroup: name, in: state, action: "UpdateWorkgroup")
            guard state.workgroup.isAvailable else {
                throw Self.refusal("ConflictException", "The workgroup \(name) is being modified. Try again once it's available.",
                                   action: "redshift-serverless:UpdateWorkgroup", resource: name)
            }
            if key == "baseCapacity" {
                guard RedshiftAWSClient.baseCapacityChoices(in: SampleRedshiftData.region).contains(value) else {
                    throw Self.refusal("ValidationException", "The base capacity \(value) isn't valid: use 8 to 512 RPUs in steps of 8.",
                                       action: "redshift-serverless:UpdateWorkgroup", resource: name)
                }
                state.workgroup.baseCapacity = value
            } else {
                guard value >= 8, value <= RedshiftAWSClient.maxCapacityLimit, value % 8 == 0 else {
                    throw Self.refusal("ValidationException", "The maximum capacity \(value) isn't valid: use 8 to 5632 RPUs in steps of 8.",
                                       action: "redshift-serverless:UpdateWorkgroup", resource: name)
                }
                state.workgroup.maxCapacity = value
            }
            state.workgroup.status = "MODIFYING"
            state.finishing.append((now + state.step, .workgroupChanged))
            return state.workgroup
        }
    }

    func namespace(_ name: String) async throws -> RedshiftAWSNamespace {
        try await call("GetNamespace", name) { state, _ in
            try Self.found(namespace: name, in: state, action: "GetNamespace")
            return state.namespace
        }
    }

    func serverlessSnapshots(of namespace: String) async throws -> [RedshiftAWSServerlessSnapshot] {
        try await call("ListSnapshots", namespace) { state, _ in
            try Self.found(namespace: namespace, in: state, action: "ListSnapshots")
            return state.serverlessSnapshots.sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
        }
    }

    func createServerlessSnapshot(of namespace: String, name: String, retentionDays: Int?) async throws -> RedshiftAWSServerlessSnapshot {
        try await call("CreateSnapshot", namespace + " " + name) { state, now in
            try Self.found(namespace: namespace, in: state, action: "CreateSnapshot")
            guard !state.serverlessSnapshots.contains(where: { $0.name == name }) else {
                throw Self.refusal("ConflictException", "A snapshot named \(name) already exists.", action: "redshift-serverless:CreateSnapshot",
                                   resource: name)
            }
            guard state.namespace.isAvailable, state.workgroup.namespaceName == namespace else {
                throw Self.refusal("ConflictException", "The namespace \(namespace) isn't available.", action: "redshift-serverless:CreateSnapshot",
                                   resource: namespace)
            }
            var snapshot = RedshiftAWSServerlessSnapshot(name: name, namespaceName: namespace, status: "CREATING", createdAt: Date())
            snapshot.retentionDays = retentionDays
            snapshot.remainingDays = retentionDays
            snapshot.ownerAccount = SampleRedshiftData.accountID
            state.serverlessSnapshots.append(snapshot)
            state.finishing.append((now + state.step, .serverlessSnapshotTaken(name)))
            return snapshot
        }
    }

    // MARK: Answering

    /// Records a call, waits a moment as AWS's reply would take, settles the changes that are due, and answers; the
    /// failure set for the action, if any, comes instead.
    private func call<Answer: Sendable>(_ action: String, _ detail: String,
                                        _ answer: @Sendable (inout State, ContinuousClock.Instant) throws -> Answer) async throws -> Answer {
        state.withLock { $0.calls.append(action + " " + detail) }
        try await Task.sleep(for: .milliseconds(40))
        let now = ContinuousClock.now
        return try state.withLock { state in
            Self.settle(&state, now: now)
            if let failure = state.failures.removeValue(forKey: action) { throw failure }
            return try answer(&state, now)
        }
    }

    /// Finishes the changes whose time has come, in order.
    private static func settle(_ state: inout State, now: ContinuousClock.Instant) {
        let due = state.finishing.filter { $0.at <= now }.sorted { $0.at < $1.at }
        state.finishing.removeAll { $0.at <= now }
        for item in due {
            switch item.finish {
            case .paused:
                state.cluster.status = "paused"
                state.cluster.availability = "Unavailable"
            case .resumed:
                state.cluster.status = "available"
                state.cluster.availability = "Available"
            case .rebooted:
                state.cluster.status = "available"
                state.cluster.availability = "Available"
                state.cluster.pending = RedshiftAWSCluster.PendingChanges()
            case .resized(let nodeType, let count):
                state.cluster.status = "available"
                state.cluster.availability = "Available"
                state.cluster.nodeType = nodeType
                state.cluster.numberOfNodes = count
                state.cluster.nodes = nodes(count)
                state.cluster.resize = nil
                state.cluster.pending = RedshiftAWSCluster.PendingChanges()
                state.cluster.elasticResizeNodeCounts = elasticCounts(for: count)
                if var progress = state.resize {
                    progress.status = "SUCCEEDED"
                    progress.percentDone = 100
                    progress.progressMB = progress.totalMB
                    progress.estimatedSecondsLeft = 0
                    state.resize = progress
                }
                state.resizeTimes = nil
            case .resizeCancelled:
                state.cluster.status = "available"
                state.cluster.availability = "Available"
                state.cluster.resize = nil
                state.cluster.pending = RedshiftAWSCluster.PendingChanges()
                state.resize?.status = "FAILED"
                state.resize?.message = "The resize was cancelled."
            case .clusterSnapshotTaken(let name):
                if let index = state.clusterSnapshots.firstIndex(where: { $0.identifier == name }) {
                    state.clusterSnapshots[index].status = "available"
                    state.clusterSnapshots[index].totalSizeMB = 41_870
                    state.clusterSnapshots[index].incrementalSizeMB = 214
                }
            case .workgroupChanged:
                if !state.finishing.contains(where: { if case .workgroupChanged = $0.finish { true } else { false } }) {
                    state.workgroup.status = "AVAILABLE"
                }
            case .serverlessSnapshotTaken(let name):
                if let index = state.serverlessSnapshots.firstIndex(where: { $0.name == name }) {
                    state.serverlessSnapshots[index].status = "AVAILABLE"
                    state.serverlessSnapshots[index].totalSizeMB = 18_420
                }
            }
        }
    }

    private static func found(_ identifier: String, in state: State, action: String) throws {
        guard identifier.lowercased() == state.cluster.identifier else {
            throw refusal("ClusterNotFound", "Cluster \(identifier) not found.", action: "redshift:" + action, status: 404, resource: identifier)
        }
    }

    private static func found(workgroup name: String, in state: State, action: String) throws {
        guard name == state.workgroup.name else {
            throw refusal("ResourceNotFoundException", "Workgroup \(name) not found.", action: "redshift-serverless:" + action, status: 404,
                          resource: name)
        }
    }

    private static func found(namespace name: String, in state: State, action: String) throws {
        guard name == state.namespace.name else {
            throw refusal("ResourceNotFoundException", "Namespace \(name) not found.", action: "redshift-serverless:" + action, status: 404,
                          resource: name)
        }
    }

    // MARK: The made-up account

    /// The node types and counts the cluster can be resized to, with how full AWS reckons their disks would be.
    static let options: [RedshiftAWSNodeOption] = [
        RedshiftAWSNodeOption(nodeType: "ra3.large", numberOfNodes: 2, estimatedDiskUtilizationPercent: 82.4, mode: "standard"),
        RedshiftAWSNodeOption(nodeType: "ra3.large", numberOfNodes: 4, estimatedDiskUtilizationPercent: 41.2, mode: "standard"),
        RedshiftAWSNodeOption(nodeType: "ra3.xlplus", numberOfNodes: 1, estimatedDiskUtilizationPercent: 82.4, mode: "standard"),
        RedshiftAWSNodeOption(nodeType: "ra3.xlplus", numberOfNodes: 2, estimatedDiskUtilizationPercent: 41.2, mode: "standard"),
        RedshiftAWSNodeOption(nodeType: "ra3.xlplus", numberOfNodes: 3, estimatedDiskUtilizationPercent: 27.5, mode: "standard"),
        RedshiftAWSNodeOption(nodeType: "ra3.xlplus", numberOfNodes: 4, estimatedDiskUtilizationPercent: 20.6, mode: "standard"),
        RedshiftAWSNodeOption(nodeType: "ra3.xlplus", numberOfNodes: 6, estimatedDiskUtilizationPercent: 13.7, mode: "standard"),
        RedshiftAWSNodeOption(nodeType: "ra3.xlplus", numberOfNodes: 8, estimatedDiskUtilizationPercent: 10.3, mode: "standard"),
        RedshiftAWSNodeOption(nodeType: "ra3.4xlarge", numberOfNodes: 2, estimatedDiskUtilizationPercent: 10.3, mode: "standard"),
        RedshiftAWSNodeOption(nodeType: "ra3.4xlarge", numberOfNodes: 3, estimatedDiskUtilizationPercent: 6.9, mode: "standard"),
        RedshiftAWSNodeOption(nodeType: "ra3.4xlarge", numberOfNodes: 4, estimatedDiskUtilizationPercent: 5.2, mode: "high-performance"),
    ]

    /// The counts an elastic resize of ra3.xlplus nodes allows from `count`: up to twice as many, down to a quarter.
    private static func elasticCounts(for count: Int) -> [Int] {
        Array(Swift.max(1, count / 4)...(count * 2)).filter { $0 != count }
    }

    /// The leader and the compute nodes of a cluster of `count` nodes (one shared node for a single-node cluster).
    private static func nodes(_ count: Int) -> [RedshiftAWSCluster.Node] {
        if count == 1 { return [RedshiftAWSCluster.Node(role: "SHARED", privateIPAddress: "10.0.1.20")] }
        return [RedshiftAWSCluster.Node(role: "LEADER", privateIPAddress: "10.0.1.20")]
            + (0..<count).map { RedshiftAWSCluster.Node(role: "COMPUTE-\($0)", privateIPAddress: "10.0.1.\(21 + $0)") }
    }

    /// The made-up account as it begins: the cluster and the workgroup available, and their first snapshots.
    private static func start() -> State {
        let now = Date()
        let created = Date(timeIntervalSince1970: 1_741_910_400)
        let role = "arn:aws:iam::\(SampleRedshiftData.accountID):role/PugShopCopyUnload"
        let utc = TimeZone(identifier: "UTC") ?? .gmt
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = utc
        formatter.dateFormat = "yyyy-MM-dd-HH-mm-ss"

        var cluster = RedshiftAWSCluster(identifier: SampleRedshiftData.clusterIdentifier, nodeType: SampleRedshiftData.nodeType,
                                         numberOfNodes: SampleRedshiftData.numberOfNodes, address: SampleRedshift.clusterHost,
                                         port: RedshiftProfile.defaultPort)
        cluster.availability = "Available"
        cluster.adminUser = "awsuser"
        cluster.databaseName = "dev"
        cluster.createdAt = created
        cluster.version = "1.0"
        cluster.revision = String(SampleRedshiftData.version.split(separator: ".").last ?? "")
        cluster.maintenanceTrack = "current"
        cluster.maintenanceWindow = "sun:05:00-sun:05:30"
        cluster.nextMaintenance = calendar.nextDate(after: now, matching: DateComponents(hour: 5, minute: 0, weekday: 1), matchingPolicy: .nextTime)
        cluster.automatedSnapshotRetentionDays = 1
        cluster.manualSnapshotRetentionDays = -1
        cluster.availabilityZone = SampleRedshiftData.region + "a"
        cluster.vpcID = "vpc-0a1b2c3d4e5f60718"
        cluster.isEncrypted = true
        cluster.isMultiAZ = false
        cluster.storageCapacityMB = 67_108_864
        cluster.elasticResizeNodeCounts = [1, 3, 4]
        cluster.nodes = nodes(SampleRedshiftData.numberOfNodes)
        cluster.iamRoleARNs = [role]
        cluster.defaultIAMRoleARN = role
        cluster.namespaceARN = "arn:aws:redshift:\(SampleRedshiftData.region):\(SampleRedshiftData.accountID):namespace:\(SampleRedshiftData.namespaceID)"

        func automated(hoursAgo: Double) -> RedshiftAWSClusterSnapshot {
            let at = now.addingTimeInterval(-hoursAgo * 3600)
            var snapshot = RedshiftAWSClusterSnapshot(identifier: "rs:pugshop-" + formatter.string(from: at), clusterIdentifier: cluster.identifier,
                                                      createdAt: at, type: "automated")
            snapshot.nodeType = cluster.nodeType
            snapshot.numberOfNodes = cluster.numberOfNodes
            snapshot.totalSizeMB = 41_652
            snapshot.incrementalSizeMB = 96
            snapshot.isEncrypted = true
            snapshot.ownerAccount = SampleRedshiftData.accountID
            return snapshot
        }
        var manual = RedshiftAWSClusterSnapshot(identifier: "pugshop-before-orders-reload", clusterIdentifier: cluster.identifier,
                                                createdAt: now.addingTimeInterval(-18 * 86_400), type: "manual")
        manual.nodeType = cluster.nodeType
        manual.numberOfNodes = cluster.numberOfNodes
        manual.totalSizeMB = 39_904
        manual.incrementalSizeMB = 2_310
        manual.retentionDays = 30
        manual.remainingDays = 12
        manual.isEncrypted = true
        manual.ownerAccount = SampleRedshiftData.accountID

        var workgroup = RedshiftAWSWorkgroup(name: SampleRedshiftData.workgroupName, namespaceName: SampleRedshiftData.namespaceName,
                                             baseCapacity: SampleRedshiftData.baseCapacity, maxCapacity: 64, address: SampleRedshift.workgroupHost,
                                             port: RedshiftProfile.defaultPort)
        workgroup.workgroupID = "3f1d2c4b-5a69-4788-9a0b-1c2d3e4f5a6b"
        workgroup.arn = "arn:aws:redshift-serverless:\(SampleRedshiftData.region):\(SampleRedshiftData.accountID):workgroup/3f1d2c4b-5a69-4788-9a0b-1c2d3e4f5a6b"
        workgroup.createdAt = created
        workgroup.version = SampleRedshiftData.version
        workgroup.patchVersion = "patch 190"
        workgroup.track = "current"
        workgroup.configParameters = [
            .init(key: "auto_mv", value: "true"),
            .init(key: "datestyle", value: "ISO, MDY"),
            .init(key: "enable_case_sensitive_identifier", value: "false"),
            .init(key: "enable_user_activity_logging", value: "true"),
            .init(key: "max_query_execution_time", value: "3600"),
            .init(key: "query_group", value: "default"),
            .init(key: "require_ssl", value: "true"),
            .init(key: "search_path", value: "$user, public"),
            .init(key: "use_fips_ssl", value: "false"),
            .init(key: "wlm_json_configuration", value: """
                [{"name":"dashboards","user_role":["analyst"],"query_group":["dashboard"],"query_group_wild_card":false,\
                "rules":[{"rule_name":"long_dashboards","predicate":[{"metric_name":"query_execution_time","operator":">","value":120}],\
                "action":"abort"}]},{"name":"etl","user_role":["etl_runner"],"query_group":["etl*"],"query_group_wild_card":true,"rules":[]}]
                """),
        ]
        workgroup.subnetIDs = ["subnet-0a1b2c3d4e5f60718", "subnet-1b2c3d4e5f6071829", "subnet-2c3d4e5f607182930"]
        workgroup.securityGroupIDs = ["sg-0f1e2d3c4b5a69788"]

        var namespace = RedshiftAWSNamespace(name: SampleRedshiftData.namespaceName, databaseName: "dev", adminUser: "admin")
        namespace.namespaceID = SampleRedshiftData.namespaceID
        namespace.arn = "arn:aws:redshift-serverless:\(SampleRedshiftData.region):\(SampleRedshiftData.accountID):namespace/\(SampleRedshiftData.namespaceID)"
        namespace.createdAt = created
        namespace.iamRoleARNs = [role]
        namespace.defaultIAMRoleARN = role
        namespace.logExports = ["userlog", "connectionlog"]

        var launch = RedshiftAWSServerlessSnapshot(name: "pugshop-ns-before-launch", namespaceName: namespace.name,
                                                   createdAt: now.addingTimeInterval(-40 * 86_400))
        launch.totalSizeMB = 17_206
        launch.ownerAccount = SampleRedshiftData.accountID
        var nightly = RedshiftAWSServerlessSnapshot(name: "pugshop-ns-nightly-copy", namespaceName: namespace.name,
                                                    createdAt: now.addingTimeInterval(-86_400))
        nightly.totalSizeMB = 18_388
        nightly.retentionDays = 7
        nightly.remainingDays = 6
        nightly.ownerAccount = SampleRedshiftData.accountID

        return State(cluster: cluster, clusterSnapshots: [automated(hoursAgo: 3), automated(hoursAgo: 11), manual], workgroup: workgroup,
                     namespace: namespace, serverlessSnapshots: [launch, nightly])
    }
}

extension SampleRedshiftControlPlane {
    /// Whether a connection's tools ask the made-up control plane: it's signed in to the made-up account, or was before
    /// its sessions were lost (its host is the made-up cluster's or workgroup's, which only the made-up account answers).
    @MainActor static func serves(_ connection: RelationalOpenConnection) -> Bool {
        if connection.redshiftSession is SampleRedshiftSession { return true }
        guard connection.session == nil, let host = connection.redshiftProfile?.host else { return false }
        return host == SampleRedshift.clusterHost || host == SampleRedshift.workgroupHost
    }
}
#endif
