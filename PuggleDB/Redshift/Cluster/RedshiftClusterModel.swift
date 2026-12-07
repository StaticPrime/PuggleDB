import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Cluster tab of a Redshift connection to a provisioned cluster, or the Workgroup tab of one to a Serverless
/// workgroup (Connection ▸ Cluster ▸ Show Cluster, Connection ▸ Workgroup ▸ Show Workgroup, or the explorer's Cluster or
/// Workgroup row), one per connection. Everything it shows comes from AWS, asked with the connection's AWS settings
/// (`RedshiftWindowController.redshiftAWSControl(for:)`), never from SQL, so it works while the cluster is paused and
/// the connection's sessions are gone:
/// - **A cluster:** its availability with AWS's own status beside it, its endpoint, nodes, version, maintenance window
///   and the changes waiting for it, and a resize's progress; Pause…, Resume…, Resize… (elastic or classic), Cancel
///   Resize… and Reboot…; its snapshots, newest first, and Create Snapshot….
/// - **A workgroup:** its status and its namespace's, its base and maximum capacity with Change Capacity…, its settings
///   (query queues, limits, the query group); the namespace's snapshots and Create Snapshot….
///
/// It asks AWS only when the person does something: the status as the tab first opens, Refresh, Show Snapshots, and
/// each change, which shows what it does, interrupts and costs first (`RedshiftClusterReview`). Once AWS has taken a
/// change, the tab follows it, asking AWS at a gentle pace that slows as it goes on, until AWS describes it done
/// (`RedshiftClusterFollow`); that's the only asking it does on its own. AWS's refusals are shown in its words; a
/// refusal of the keys themselves offers the connection's AWS settings. A connection without AWS settings says how to
/// add them.
@Observable
final class RedshiftClusterModel: RelationalToolTabModel {
    static let identity = "redshift.cluster"

    /// A sentence over the details: what a change did, or why it couldn't be made.
    struct Note: Equatable {
        var text: String
        var isFailure: Bool
        /// AWS refused the connection's AWS keys themselves: the note offers its AWS settings.
        var isKeys = false
    }

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    @ObservationIgnored weak var window: RedshiftWindowController?
    /// Whether the connection reaches a Serverless workgroup rather than a provisioned cluster.
    let isServerless: Bool

    // MARK: What AWS said

    private(set) var cluster: RedshiftAWSCluster?
    /// The latest resize's progress, read while the cluster is being resized and while a resize is followed.
    private(set) var resizeProgress: RedshiftAWSResizeProgress?
    private(set) var workgroup: RedshiftAWSWorkgroup?
    private(set) var namespace: RedshiftAWSNamespace?
    /// The AWS Region asked: the client's, else the connection's.
    private(set) var region: String
    private(set) var readAt: Date?
    private(set) var isReading = false
    /// Whether the status has been asked for since the tab opened.
    private(set) var hasRead = false
    /// The connection has no AWS settings: what to do about it.
    private(set) var noAccess: String?
    /// Why the status couldn't be read, in AWS's words.
    private(set) var problem: Note?

    // MARK: Snapshots

    /// Whether the person asked for the snapshots: until then, they aren't read.
    private(set) var snapshotsShown = false
    private(set) var clusterSnapshots: [RedshiftAWSClusterSnapshot] = []
    private(set) var serverlessSnapshots: [RedshiftAWSServerlessSnapshot] = []
    private(set) var snapshotsProblem: Note?
    private(set) var isReadingSnapshots = false
    private(set) var snapshotsReadAt: Date?
    /// Which of a cluster's snapshots the list shows.
    var snapshotKind: SnapshotKind = .all

    enum SnapshotKind: String, CaseIterable, Identifiable {
        case all = "All", manual = "Manual", automated = "Automated"
        var id: Self { self }
    }

    // MARK: What's under way

    /// The change the person started that AWS hasn't yet described done; kept for the connection, so a tab opened
    /// again goes on following it.
    private(set) var follow: RedshiftClusterFollow? {
        didSet { keeper.follow = follow }
    }
    /// What the last change did or is doing, or why it couldn't start.
    private(set) var note: Note?
    /// Whether a change's request is being sent, or its form is being prepared (Resize… reads AWS's options first).
    private(set) var isPreparing = false

    @ObservationIgnored private let keeper: RedshiftClusterFollowKeeper
    @ObservationIgnored private var readTask: Task<Void, Never>?
    @ObservationIgnored private var snapshotTask: Task<Void, Never>?
    @ObservationIgnored private var followTask: Task<Void, Never>?
    /// The cluster's identifier or the workgroup's name, once found (by a custom domain name, it takes a call).
    @ObservationIgnored private var resolvedName: String?
    @ObservationIgnored private var isClosed = false
    /// How many times the connection's settings had been saved when the tab last looked (`LibraryModel.revisions`).
    @ObservationIgnored private var savedRevision = 0

    #if DEBUG
    /// How much shorter than usual the waits between a followed change's reads are, for the self-test.
    static var intervalScale: Double = 1
    #endif

    init(connection: RelationalOpenConnection, window: RedshiftWindowController?) {
        self.connection = connection
        self.window = window
        isServerless = connection.redshiftProfile?.deployment == .serverless
        region = connection.redshiftProfile?.effectiveRegion ?? ""
        keeper = connection.areaState("cluster.follow") { RedshiftClusterFollowKeeper() }
        follow = keeper.follow
        followSavedSettings()
    }

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { isServerless ? "Workgroup" : "Cluster" }
    var tabSymbol: String { isServerless ? "cloud" : "server.rack" }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(RedshiftClusterView(model: self)) }

    /// Refresh (⌘R): the status again, and the snapshots when they're shown.
    func refresh() {
        read()
        if snapshotsShown { readSnapshots() }
    }

    func close() {
        isClosed = true
        readTask?.cancel()
        snapshotTask?.cancel()
        followTask?.cancel()
    }

    func canPerformSharedCommand(_ action: Selector) -> Bool? { nil }

    func performSharedCommand(_ action: Selector, sender: Any?) {}

    /// The tab is shown: the status is read the first time, and a change kept from before goes on being followed.
    func appeared() {
        if !hasRead { read() }
        if follow != nil, followTask == nil { followTask = Task { [weak self] in await self?.followUntilSettled() } }
    }

    /// The Redshift window the tab is in, for its AWS client.
    private var redshiftWindow: RedshiftWindowController? {
        window ?? hostWindow?.windowController as? RedshiftWindowController
    }

    /// The window sheets go over.
    var sheetWindow: NSWindow? { redshiftWindow?.presentingWindow ?? hostWindow }

    /// What the tab calls the cluster or workgroup: its identifier or name as read, else as the connection names it.
    var targetName: String {
        if let cluster { return cluster.identifier }
        if let workgroup { return workgroup.name }
        if let resolvedName { return resolvedName }
        return connection.redshiftProfile?.awsTarget.name ?? ""
    }

    /// "cluster" or "workgroup", for sentences.
    var kindWord: String { isServerless ? "workgroup" : "cluster" }

    // MARK: Asking AWS

    /// What the tab asks AWS with; nil when the connection has no AWS settings (`noAccess` says what to do) or they
    /// can't make a client (`problem` says why).
    private func control() async -> (any RedshiftAWSControl)? {
        guard let window = redshiftWindow else { return nil }
        do {
            guard let control = try await window.redshiftAWSControl(for: connection) else {
                noAccess = Self.noAccessSentence(connection: connection.name, kind: kindWord)
                return nil
            }
            noAccess = nil
            region = control.region
            return control
        } catch is CancellationError {
            return nil
        } catch {
            noAccess = nil
            problem = words(error)
            return nil
        }
    }

    /// The cluster's identifier or the workgroup's name, found the first time (a custom domain name's takes a call).
    private func name(with control: any RedshiftAWSControl) async throws -> String {
        if let resolvedName { return resolvedName }
        guard let target = connection.redshiftProfile?.awsTarget else {
            throw DatabaseError.configuration(message: "“\(connection.name)” isn’t an Amazon Redshift connection.")
        }
        let found = try await control.name(of: target)
        resolvedName = found
        return found
    }

    /// An error in AWS's words; AWS's refusal of the keys themselves makes the window find them again next time, and
    /// offers the connection's AWS settings.
    private func words(_ error: any Error) -> Note {
        if let aws = error as? AWSServiceError {
            if aws.isCredentialFailure { redshiftWindow?.forgetRedshiftAWSClient(for: connection) }
            return Note(text: aws.errorDescription ?? aws.message, isFailure: true, isKeys: aws.isCredentialFailure)
        }
        return Note(text: OpenConnection.message(error), isFailure: true)
    }

    /// What the tab says when the connection has no AWS settings.
    static func noAccessSentence(connection: String, kind: String) -> String {
        "“\(connection)” has no AWS access, so PuggleDB can’t ask AWS about its \(kind). Choose Add AWS Access…, then on the AWS tab choose "
            + "where its AWS keys come from: an access key, environment variables or an AWS profile. They need permission to describe the "
            + "\(kind), and to make the changes you choose here."
    }

    // MARK: Reading

    /// Reads the status again: the cluster (with its resize's progress while it's being resized), or the workgroup and
    /// its namespace.
    func read() {
        hasRead = true
        readTask?.cancel()
        readTask = Task { [weak self] in await self?.readNow() }
    }

    /// Reads the status and waits until it's read, or couldn't be.
    func readAndWait() async {
        read()
        await readTask?.value
    }

    private func readNow() async {
        guard let control = await control() else { return }
        isReading = true
        defer { isReading = false }
        do {
            try await readStatus(with: control)
            guard !Task.isCancelled else { return }
            readAt = Date()
            problem = nil
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            problem = words(error)
        }
    }

    private func readStatus(with control: any RedshiftAWSControl) async throws {
        let name = try await name(with: control)
        if isServerless {
            let read = try await control.workgroup(name)
            let space = try await control.namespace(read.namespaceName)
            workgroup = read
            namespace = space
        } else {
            let read = try await control.cluster(name)
            var progress = resizeProgress
            if read.isResizing || isFollowingResize {
                progress = try await control.resizeProgress(name)
            }
            cluster = read
            resizeProgress = progress
        }
    }

    private var isFollowingResize: Bool {
        switch follow?.change {
        case .resize?, .cancelResize?: true
        default: false
        }
    }

    // MARK: Snapshots

    /// Show Snapshots: the cluster's or namespace's snapshots are read, and again on each Refresh.
    func showSnapshots() {
        snapshotsShown = true
        readSnapshots()
    }

    func readSnapshots() {
        snapshotTask?.cancel()
        snapshotTask = Task { [weak self] in await self?.readSnapshotsNow() }
    }

    func readSnapshotsAndWait() async {
        readSnapshots()
        await snapshotTask?.value
    }

    private func readSnapshotsNow() async {
        guard let control = await control() else { return }
        isReadingSnapshots = true
        defer { isReadingSnapshots = false }
        do {
            try await readSnapshotList(with: control)
            guard !Task.isCancelled else { return }
            snapshotsReadAt = Date()
            snapshotsProblem = nil
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            snapshotsProblem = words(error)
        }
    }

    private func readSnapshotList(with control: any RedshiftAWSControl) async throws {
        if isServerless {
            let space = try await namespaceName(with: control)
            serverlessSnapshots = try await control.serverlessSnapshots(of: space).sorted(by: Self.newestFirst)
        } else {
            let identifier = try await name(with: control)
            clusterSnapshots = try await control.clusterSnapshots(identifier, type: nil).sorted(by: Self.newestFirst)
        }
    }

    /// The workgroup's namespace: as read, else read now.
    private func namespaceName(with control: any RedshiftAWSControl) async throws -> String {
        if let workgroup { return workgroup.namespaceName }
        let read = try await control.workgroup(try await name(with: control))
        workgroup = read
        return read.namespaceName
    }

    private static func newestFirst(_ first: RedshiftAWSClusterSnapshot, _ second: RedshiftAWSClusterSnapshot) -> Bool {
        (first.createdAt ?? .distantFuture) > (second.createdAt ?? .distantFuture)
    }

    private static func newestFirst(_ first: RedshiftAWSServerlessSnapshot, _ second: RedshiftAWSServerlessSnapshot) -> Bool {
        (first.createdAt ?? .distantFuture) > (second.createdAt ?? .distantFuture)
    }

    /// The cluster's snapshots the list shows.
    var shownClusterSnapshots: [RedshiftAWSClusterSnapshot] {
        switch snapshotKind {
        case .all: clusterSnapshots
        case .manual: clusterSnapshots.filter(\.isManual)
        case .automated: clusterSnapshots.filter { !$0.isManual }
        }
    }

    // MARK: What can be done now

    /// Why no change can start now, whatever it is; nil when one can.
    var changeRefusal: String? {
        if connection.isReadOnly { return "“\(connection.name)” is read-only, so PuggleDB doesn’t change its \(kindWord) through it." }
        if noAccess != nil { return "Add AWS access to “\(connection.name)” first." }
        if follow != nil { return "Wait until the change under way is done." }
        if isPreparing { return "Wait a moment: PuggleDB is asking AWS." }
        return nil
    }

    /// Why a cluster's action can't start now; nil when it can. Before the cluster's been read, AWS decides.
    func refusal(of action: RedshiftClusterAction) -> String? {
        if isServerless { return "“\(connection.name)” reaches a Serverless workgroup, not a provisioned cluster." }
        if action == .cancelResize, case .resize? = follow?.change, !connection.isReadOnly, !isPreparing {
            // A resize under way is what Cancel Resize is for.
            return cluster?.refusal(of: action)
        }
        if let refusal = changeRefusal { return refusal }
        return cluster?.refusal(of: action)
    }

    /// Why a workgroup's action can't start now; nil when it can.
    func refusal(of action: RedshiftWorkgroupAction) -> String? {
        if !isServerless { return "“\(connection.name)” reaches a provisioned cluster, not a Serverless workgroup." }
        if let refusal = changeRefusal { return refusal }
        return workgroup?.refusal(of: action, namespace: namespace)
    }

    // MARK: Changing the cluster

    /// Starts one of the cluster's actions the person chose: reads the cluster first when it hasn't been read, says why
    /// AWS wouldn't take it now, else shows what it does (with a form first for Resize… and Create Snapshot…), and once
    /// confirmed asks AWS and follows the change.
    func perform(_ action: RedshiftClusterAction) async {
        if let refusal = refusal(of: action) {
            note = Note(text: refusal, isFailure: true)
            return
        }
        if cluster == nil { await readAndWait() }
        // Without it, the tab says why: no AWS access, or AWS's refusal.
        guard let cluster, let control = await control() else { return }
        if let refusal = refusal(of: action) {
            note = Note(text: refusal, isFailure: true)
            return
        }
        let identifier = cluster.identifier
        switch action {
        case .pause:
            present(.review(.pause(cluster, region: region))) { [weak self] _ in
                let reply = try await control.pauseCluster(identifier)
                self?.started(.pause, cluster: reply, saying: "AWS is pausing “\(identifier)”. It usually takes several minutes.")
            }
        case .resume:
            present(.review(.resume(cluster, region: region))) { [weak self] _ in
                let reply = try await control.resumeCluster(identifier)
                self?.started(.resume, cluster: reply, saying: "AWS is resuming “\(identifier)”. It takes connections again in several minutes.")
            }
        case .reboot:
            present(.review(.reboot(cluster, region: region))) { [weak self] _ in
                let reply = try await control.rebootCluster(identifier)
                self?.started(.reboot, cluster: reply, saying: "AWS is rebooting “\(identifier)”. It’s back in a minute or two.")
            }
        case .cancelResize:
            present(.review(.cancelResize(cluster, region: region))) { [weak self] _ in
                let progress = try await control.cancelResize(identifier)
                self?.resizeProgress = progress
                self?.started(.cancelResize, cluster: nil, saying: "AWS is cancelling the resize of “\(identifier)”.")
            }
        case .resize:
            await presentResize(cluster, control: control)
        case .createSnapshot:
            present(.clusterSnapshot(cluster)) { [weak self] sheet in
                guard let review = sheet.snapshotRequest else { return }
                let snapshot = try await control.createClusterSnapshot(of: identifier, name: review.name, retentionDays: review.retentionDays)
                self?.snapshotStarted(name: snapshot.identifier, cluster: snapshot)
            }
        }
    }

    /// Resize…: AWS's node types and counts for the cluster are read, then the form shows them.
    private func presentResize(_ cluster: RedshiftAWSCluster, control: any RedshiftAWSControl) async {
        isPreparing = true
        let options: [RedshiftAWSNodeOption]
        do {
            options = try await control.resizeOptions(cluster.identifier)
            isPreparing = false
        } catch {
            isPreparing = false
            if error is CancellationError { return }
            note = words(error)
            return
        }
        let choices = RedshiftResizeChoices(cluster: cluster, options: options)
        guard choices.suggested != nil else {
            note = Note(text: "AWS offers no other size for “\(cluster.identifier)” in \(region).", isFailure: true)
            return
        }
        let identifier = cluster.identifier
        present(.resize(choices)) { [weak self] sheet in
            guard let resize = sheet.resizeRequest else { return }
            let reply = try await control.resizeCluster(identifier, to: resize)
            let kind = resize.isClassic ? "a classic resize" : "an elastic resize"
            let length = resize.isClassic ? "It can take hours." : "It usually takes about 10 minutes."
            self?.started(.resize(classic: resize.isClassic), cluster: reply, saying: "AWS has started \(kind) of “\(identifier)”. \(length)")
        }
    }

    // MARK: Changing the workgroup

    /// Starts one of the workgroup's actions the person chose, as `perform(_:)` does for a cluster's.
    func perform(_ action: RedshiftWorkgroupAction) async {
        if let refusal = refusal(of: action) {
            note = Note(text: refusal, isFailure: true)
            return
        }
        if workgroup == nil { await readAndWait() }
        guard let workgroup, let control = await control() else { return }
        if let refusal = refusal(of: action) {
            note = Note(text: refusal, isFailure: true)
            return
        }
        switch action {
        case .changeCapacity:
            present(.capacity(workgroup)) { [weak self] sheet in
                guard let self, let request = sheet.capacityRequest else { return }
                self.changeCapacity(of: workgroup, base: request.base, max: request.max, control: control)
            }
        case .createSnapshot:
            let space = workgroup.namespaceName
            present(.serverlessSnapshot(namespace: space, workgroup: workgroup.name)) { [weak self] sheet in
                guard let request = sheet.snapshotRequest else { return }
                let snapshot = try await control.createServerlessSnapshot(of: space, name: request.name, retentionDays: request.retentionDays)
                self?.snapshotStarted(name: snapshot.name, serverless: snapshot)
            }
        }
    }

    /// Sets the capacity once the review is confirmed: AWS takes one setting at a time, so the second is sent once the
    /// workgroup is available again after the first, while the tab shows the change under way.
    private func changeCapacity(of workgroup: RedshiftAWSWorkgroup, base: Int?, max: Int?, control: any RedshiftAWSControl) {
        let change = RedshiftClusterFollow.Change.capacity(base: base, max: max)
        follow = RedshiftClusterFollow(change)
        note = Note(text: "AWS is changing the capacity of “\(workgroup.name)”.", isFailure: false)
        followTask?.cancel()
        followTask = Task { [weak self] in
            do {
                let interval = Self.scaled(.seconds(10))
                let latest = try await control.setCapacity(of: workgroup, base: base, max: max, pollInterval: interval, timeout: .seconds(20 * 60))
                guard let self, !Task.isCancelled else { return }
                self.workgroup = latest
                self.readAt = Date()
                // AWS's reply to the last change, "MODIFYING", shows it under way.
                if var current = self.follow {
                    _ = current.isSettled(by: latest)
                    self.follow = current
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.follow = nil
                self.note = self.words(error)
                self.read()
                return
            }
            await self?.followUntilSettled()
        }
    }

    // MARK: Following a change

    /// AWS took a change: the tab shows it under way, and follows it until AWS describes it done.
    private func started(_ change: RedshiftClusterFollow.Change, cluster reply: RedshiftAWSCluster?, saying sentence: String) {
        var follow = RedshiftClusterFollow(change)
        if let reply {
            cluster = reply
            readAt = Date()
            _ = follow.isSettled(by: reply)
        }
        self.follow = follow
        note = Note(text: sentence, isFailure: false)
        followTask?.cancel()
        followTask = Task { [weak self] in await self?.followUntilSettled() }
    }

    /// AWS is taking a snapshot: the snapshots are shown, and followed until it's taken.
    private func snapshotStarted(name: String, cluster snapshot: RedshiftAWSClusterSnapshot? = nil, serverless: RedshiftAWSServerlessSnapshot? = nil) {
        snapshotsShown = true
        if let snapshot { clusterSnapshots = [snapshot] + clusterSnapshots.filter { $0.identifier != snapshot.identifier } }
        if let serverless { serverlessSnapshots = [serverless] + serverlessSnapshots.filter { $0.name != serverless.name } }
        started(.snapshot(name), cluster: nil, saying: "AWS is taking the snapshot “\(name)”.")
        readSnapshots()
    }

    /// Asks AWS about the change now and then, more slowly as it goes on, until AWS describes it done or it's been
    /// followed for its limit.
    private func followUntilSettled() async {
        while !Task.isCancelled, !isClosed, var current = follow {
            let elapsed = Date().timeIntervalSince(current.started)
            if elapsed > current.limit {
                follow = nil
                note = Note(text: current.title + " " + current.stillGoingSentence, isFailure: false)
                return
            }
            try? await Task.sleep(for: Self.scaled(current.interval(after: elapsed)))
            guard !Task.isCancelled, !isClosed, follow == current else { return }
            guard let control = await control() else { return }
            do {
                let settled = try await check(&current, with: control)
                guard !Task.isCancelled, follow?.change == current.change else { return }
                readAt = Date()
                problem = nil
                if settled {
                    follow = nil
                    note = finishedNote(current.change)
                    return
                }
                follow = current
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                let refusal = words(error)
                if refusal.isKeys {
                    follow = nil
                    note = refusal
                    return
                }
                // A refusal of one read (too many requests, a blip on AWS's side) doesn't end the follow.
                problem = refusal
            }
        }
    }

    /// Reads what the change is about, and says whether AWS describes it done.
    private func check(_ follow: inout RedshiftClusterFollow, with control: any RedshiftAWSControl) async throws -> Bool {
        let name = try await name(with: control)
        switch follow.change {
        case .pause, .resume, .reboot, .resize, .cancelResize:
            let read = try await control.cluster(name)
            var progress: RedshiftAWSResizeProgress?
            switch follow.change {
            case .resize, .cancelResize: progress = try await control.resizeProgress(name)
            default: break
            }
            cluster = read
            if let progress { resizeProgress = progress }
            return follow.isSettled(by: read, resize: progress)
        case .capacity:
            let read = try await control.workgroup(name)
            workgroup = read
            return follow.isSettled(by: read)
        case .snapshot(let snapshot):
            if isServerless {
                let list = try await control.serverlessSnapshots(of: try await namespaceName(with: control)).sorted(by: Self.newestFirst)
                serverlessSnapshots = list
                snapshotsReadAt = Date()
                return follow.isSettled(bySnapshotStatus: list.first { $0.name == snapshot }?.status)
            }
            let list = try await control.clusterSnapshots(name, type: nil).sorted(by: Self.newestFirst)
            clusterSnapshots = list
            snapshotsReadAt = Date()
            return follow.isSettled(bySnapshotStatus: list.first { $0.identifier == snapshot }?.status)
        }
    }

    /// What the tab says once AWS describes a change done.
    private func finishedNote(_ change: RedshiftClusterFollow.Change) -> Note {
        let name = "“\(targetName)”"
        let available = cluster?.isAvailable == true
        let says = cluster.map(Self.awsSays) ?? "AWS doesn’t say why"
        let connect = connection.session == nil ? " Connect again to use it." : ""
        switch change {
        case .pause:
            if cluster?.isPaused == true {
                return Note(text: "\(name) is paused. AWS bills only its storage until it’s resumed.", isFailure: false)
            }
            return Note(text: "\(name) didn’t pause: \(says).", isFailure: true)
        case .resume:
            guard available else { return Note(text: "\(name) didn’t resume: \(says).", isFailure: true) }
            return Note(text: "\(name) is available again." + connect, isFailure: false)
        case .reboot:
            guard available else { return Note(text: "\(name) isn’t available after the reboot: \(says).", isFailure: true) }
            return Note(text: "\(name) has rebooted and is available." + connect, isFailure: false)
        case .resize:
            if let progress = resizeProgress, progress.status.uppercased() == "FAILED" {
                return Note(text: "The resize of \(name) didn’t finish: " + (progress.message ?? "AWS says it failed."), isFailure: true)
            }
            guard available else { return Note(text: "The resize of \(name) didn’t finish: \(says).", isFailure: true) }
            let size = cluster.map { RedshiftClusterText.nodes($0.numberOfNodes, $0.nodeType) } ?? ""
            return Note(text: "The resize is done: \(name) has \(size).", isFailure: false)
        case .cancelResize:
            guard available else { return Note(text: "\(name) isn’t available after the resize was cancelled: \(says).", isFailure: true) }
            let size = cluster.map { " It has \(RedshiftClusterText.nodes($0.numberOfNodes, $0.nodeType)), as before." } ?? ""
            return Note(text: "The resize of \(name) was cancelled.\(size)", isFailure: false)
        case .capacity:
            let base = workgroup?.baseCapacity.map { "\($0) RPUs" } ?? "unknown"
            let max = workgroup?.maxCapacity.map { "\($0) RPUs" } ?? "unknown"
            return Note(text: "The capacity of \(name) is changed: a base of \(base), and at most \(max).", isFailure: false)
        case .snapshot(let snapshot):
            let status = isServerless ? serverlessSnapshots.first { $0.name == snapshot }?.status
                : clusterSnapshots.first { $0.identifier == snapshot }?.status
            if let status, status.lowercased() != "available" {
                return Note(text: "The snapshot “\(snapshot)” wasn’t taken: AWS says it’s “\(status)”.", isFailure: true)
            }
            return Note(text: "The snapshot “\(snapshot)” is taken.", isFailure: false)
        }
    }

    /// What AWS says of the cluster, for a sentence: its availability (`ClusterAvailabilityStatus`) with its status.
    static func awsSays(_ cluster: RedshiftAWSCluster) -> String {
        let status = cluster.status.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let availability = cluster.availability?.trimmingCharacters(in: .whitespacesAndNewlines), !availability.isEmpty else {
            return "AWS says its status is “\(status)”"
        }
        return "AWS says it’s “\(availability)”, with the status “\(status)”"
    }

    /// A wait as the self-test scales it.
    static func scaled(_ duration: Duration) -> Duration {
        #if DEBUG
        return duration * intervalScale
        #else
        return duration
        #endif
    }

    /// Dismisses what the last change said.
    func dismissNote() {
        note = nil
    }

    // MARK: Sheets

    /// Shows a change's sheet: its form when it has one, what it does, and its button, which sends it with `send`
    /// (AWS's refusal stays in the sheet, in AWS's words).
    private func present(_ form: RedshiftClusterSheetState.Form,
                         send: @escaping (RedshiftClusterSheetState) async throws -> Void) {
        let sheet = RedshiftClusterSheetState(form: form, region: region)
        sheet.send = { [weak self] sheet in
            do {
                try await send(sheet)
                return nil
            } catch {
                guard let self else { return OpenConnection.message(error) }
                let refusal = self.words(error)
                // Keys AWS refused: the tab offers the connection's AWS settings once the sheet is closed.
                if refusal.isKeys { self.note = refusal }
                return refusal.text
            }
        }
        RedshiftClusterSheet.present(sheet, over: sheetWindow)
    }

    // MARK: The connection's AWS settings

    /// Add AWS Access… or Edit AWS Settings…: the connection's settings, on the AWS tab. Once they're saved, the status
    /// is read again with what they hold.
    func editAWSSettings() {
        guard let app = connection.workspace?.app else { return }
        let id = connection.id
        ConnectionManager.show(app: app, over: sheetWindow, startingWith: .edit(id))
        Task {
            for _ in 0..<60 {
                if case .redshiftEditor(let editor)? = ConnectionManager.shownState?.page, editor.draft.profile.id == id {
                    editor.tab = .aws
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// Follows the library's saves of the connection's settings: after one, when the tab couldn't ask AWS (no access,
    /// or keys AWS refused), it reads the status again with what they hold.
    private func followSavedSettings() {
        guard let library = connection.workspace?.app?.library else { return }
        let id = connection.id
        savedRevision = library.revisions[id] ?? 0
        withObservationTracking {
            _ = library[id]
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                guard let self, !self.isClosed else { return }
                let revision = library.revisions[id] ?? 0
                if revision != self.savedRevision {
                    self.savedRevision = revision
                    self.settingsSaved()
                }
                self.followSavedSettings()
            }
        }
    }

    private func settingsSaved() {
        resolvedName = nil
        let couldNotAsk = noAccess != nil || problem?.isKeys == true || note?.isKeys == true
        guard couldNotAsk, hasRead else { return }
        if note?.isKeys == true { note = nil }
        read()
    }

    /// Connect Again, after a resume or reboot, when the connection's sessions were lost meanwhile.
    func connectAgain() {
        guard connection.session == nil else { return }
        connection.start()
    }
}

/// The change a Redshift connection's Cluster or Workgroup tab follows, kept for the connection while it's open so the
/// tab, opened again, goes on following it.
final class RedshiftClusterFollowKeeper: RelationalAreaState {
    var follow: RedshiftClusterFollow?

    func close() {
        follow = nil
    }
}

/// Words the Cluster and Workgroup tabs share.
enum RedshiftClusterText {
    /// "2 ra3.xlplus nodes", "1 ra3.xlplus node".
    static func nodes(_ count: Int, _ nodeType: String) -> String {
        "\(count) \(nodeType) \(count == 1 ? "node" : "nodes")"
    }

    /// A time: "Dec 7, 2026 at 04:12".
    static func time(_ date: Date?) -> String {
        guard let date else { return "—" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    /// A clock time: "04:12:09".
    static func clock(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .standard)
    }

    /// A size in megabytes, as a person reads it: "51.2 GB".
    static func megabytes(_ value: Double?) -> String {
        guard let value else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(value * 1_048_576), countStyle: .binary)
    }

    /// A number of seconds in a few words: "4 min", "1 h 12 min", "35 s".
    static func duration(_ seconds: Int?) -> String {
        guard let seconds, seconds >= 0 else { return "—" }
        if seconds < 60 { return "\(seconds) s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes) min" }
        return "\(minutes / 60) h \(minutes % 60) min"
    }

    /// How long a snapshot is kept: "Until deleted", "30 days (12 left)".
    static func retention(_ days: Int?, remaining: Int?) -> String {
        guard let days else { return "Until deleted" }
        let kept = days == 1 ? "1 day" : "\(days) days"
        return remaining.map { kept + " (\($0) left)" } ?? kept
    }
}
