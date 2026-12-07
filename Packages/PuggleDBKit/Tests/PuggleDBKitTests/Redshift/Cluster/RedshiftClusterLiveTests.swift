import Foundation
import Testing
@testable import PuggleDBKit
import RedshiftStandIn

/// The cluster and workgroup tools' changes against a local Redshift stand-in of the suite's own, started in the test
/// process when `rs-run.sh` gives a live run (`RedshiftLive.standInConfiguration()`): each change is sent with
/// PuggleDB's AWS client and followed the way the tools follow it (`RedshiftClusterFollow`), from what AWS describes,
/// with AWS's `ClusterAvailabilityStatus` as every description's headline.
///
/// Each test starts its own stand-in, with its own clusters, workgroup and fake AWS endpoint on this Mac, which its
/// clients reach through their own endpoint (`AWSHTTPClient.endpoint`). Nothing here changes the run's stand-in,
/// whose paused cluster and workgroup other live suites expect as they are, or moves the process-wide AWS override
/// they share (`RedshiftLive.withOverrides`). The suite's stand-ins never sign anyone in, so they leave the run's
/// PostgreSQL server as it is too.
///
/// From Packages/PuggleDBKit: `../../../rs-run.sh -- ../../../slot.sh swift test -j 4 --skip-build --scratch-path
/// ../../../.build-<worktree> --filter RedshiftClusterLiveTests`.
@Suite("Live: Redshift cluster tools", .enabled(if: RedshiftClusterLive.isAvailable), .serialized, .timeLimit(.minutes(3)))
struct RedshiftClusterLiveTests {
    typealias Live = RedshiftClusterLive
    typealias Support = RedshiftStandInAWSTestSupport

    @Test("Resume, Reboot and Pause are each followed from AWS's descriptions until they're done, the headline always AWS's availability: catches a follow that stops before AWS has begun, or never stops on a state it doesn't name")
    func lifecycle() async throws {
        try await Live.run { client, standIn in
            let id = try Live.pausedCluster(of: standIn)
            let start = try await client.cluster(id)
            let startStatus = RedshiftClusterStatus(start)
            #expect(start.isPaused && startStatus.tone == .stopped && startStatus.headline == start.availability)
            #expect(start.refusal(of: .resume) == nil && start.refusal(of: .reboot)?.hasSuffix("Resume it first.") == true)

            let resuming = try await client.resumeCluster(id)
            #expect(!resuming.isAvailable && RedshiftClusterStatus(resuming).tone == .changing, "\(resuming.status)")
            let resumed = try await Live.follow(.resume, of: id, with: client)
            #expect(resumed.isSettled && resumed.hasSeenItUnderWay && resumed.cluster.isAvailable, "\(resumed.states)")
            #expect(RedshiftClusterStatus(resumed.cluster).tone == .ready && resumed.cluster.refusal(of: .reboot) == nil)

            _ = try await client.rebootCluster(id)
            let rebooted = try await Live.follow(.reboot, of: id, with: client)
            #expect(rebooted.isSettled && rebooted.hasSeenItUnderWay && rebooted.cluster.isAvailable, "\(rebooted.states)")

            #expect(rebooted.cluster.refusal(of: .pause) == nil)
            _ = try await client.pauseCluster(id)
            let paused = try await Live.follow(.pause, of: id, with: client)
            #expect(paused.isSettled && paused.hasSeenItUnderWay && paused.cluster.isPaused, "\(paused.states)")
            Live.note("resume", resumed)
            Live.note("reboot", rebooted)
            Live.note("pause", paused)
        }
    }

    @Test("Resize: AWS's sizes are offered with the elastic ones marked; a classic resize cancelled while it's under way leaves the cluster as it was; a classic one is followed with its progress to the end; then an elastic one, which AWS doesn't let be cancelled: catches progress the tools can't follow, and Cancel offered where AWS refuses it")
    func resize() async throws {
        try await Live.run { client, standIn in
            let id = try Live.availableCluster(of: standIn)
            let before = try await client.cluster(id)
            try #require(before.isAvailable, "\(before.status)")
            let choices = RedshiftResizeChoices(cluster: before, options: try await client.resizeOptions(id))
            let suggested = try #require(choices.suggested)
            #expect(choices.nodeTypes.first == before.nodeType && suggested.nodeType == before.nodeType && suggested.numberOfNodes > before.numberOfNodes)
            // From a single node AWS lists no elastic sizes, so only a classic resize is offered.
            #expect(before.numberOfNodes > 1 || !choices.elastic(nodeType: suggested.nodeType, count: suggested.numberOfNodes).isPossible)
            let classic = RedshiftAWSResize(nodeType: suggested.nodeType, numberOfNodes: suggested.numberOfNodes, isClassic: true)

            // Cancelled while it's under way.
            let started = try await client.resizeCluster(id, to: classic)
            #expect(started.isResizing && started.resize?.allowsCancel == true && started.refusal(of: .cancelResize) == nil,
                    "\(started.status) \(String(describing: started.resize))")
            #expect(RedshiftClusterStatus(started).tone == .changing && RedshiftClusterStatus(started).headline == started.availability)
            let underWay = try #require(try await client.resizeProgress(id))
            #expect(underWay.isInProgress && underWay.targetNumberOfNodes == suggested.numberOfNodes, "\(underWay.status)")
            let cancelling = try await client.cancelResize(id)
            #expect(cancelling.status.uppercased() == "CANCELLING", "\(cancelling.status)")
            let cancelled = try await Live.follow(.cancelResize, of: id, with: client)
            #expect(cancelled.isSettled && cancelled.hasSeenItUnderWay && cancelled.cluster.isAvailable, "\(cancelled.states)")
            #expect(cancelled.cluster.numberOfNodes == before.numberOfNodes && cancelled.cluster.nodeType == before.nodeType)
            let afterCancel = try await client.resizeProgress(id)
            #expect(afterCancel?.isInProgress == false, "\(afterCancel?.status ?? "no resize")")

            // Followed to the end, with its progress.
            _ = try await client.resizeCluster(id, to: classic)
            let resized = try await Live.follow(.resize(classic: true), of: id, with: client)
            #expect(resized.isSettled && resized.hasSeenItUnderWay && resized.cluster.isAvailable, "\(resized.states)")
            #expect(resized.cluster.numberOfNodes == suggested.numberOfNodes && resized.cluster.nodeType == suggested.nodeType)
            let percents = resized.progress.compactMap(\.percentDone)
            #expect(resized.progress.contains { $0.isInProgress } && resized.progress.last?.status.uppercased() == "SUCCEEDED",
                    "\(resized.progress.map(\.status))")
            #expect(percents == percents.sorted(), "\(percents)")

            // Then an elastic resize, to a size AWS lists for the larger cluster.
            let larger = resized.cluster
            let more = RedshiftResizeChoices(cluster: larger, options: try await client.resizeOptions(id))
            let elastic = try #require(more.options(for: larger.nodeType).first { more.elastic(nodeType: $0.nodeType, count: $0.numberOfNodes) == .offered },
                                       "\(larger.elasticResizeNodeCounts)")
            let growing = try await client.resizeCluster(id, to: RedshiftAWSResize(numberOfNodes: elastic.numberOfNodes))
            #expect(growing.isResizing && growing.resize?.allowsCancel == false
                        && growing.refusal(of: .cancelResize) == "AWS doesn’t allow this resize of “\(id)” to be cancelled.",
                    "\(growing.status) \(String(describing: growing.resize))")
            let grown = try await Live.follow(.resize(classic: false), of: id, with: client)
            #expect(grown.isSettled && grown.hasSeenItUnderWay && grown.cluster.numberOfNodes == elastic.numberOfNodes, "\(grown.states)")
            Live.note("classic resize cancelled", cancelled)
            Live.note("classic resize", resized)
            Live.note("elastic resize", grown)
        }
    }

    @Test("Create Snapshot: a suggested name AWS takes, kept for a day, followed until AWS lists it available, newest first; a taken name and a paused cluster are refused in AWS's words: catches a snapshot never seen to finish")
    func clusterSnapshot() async throws {
        try await Live.run { client, standIn in
            let id = try Live.availableCluster(of: standIn)
            let name = RedshiftSnapshotChoices.suggestedName(for: id, at: Date())
            #expect(RedshiftAWSClient.snapshotNameProblem(name) == nil, "\(name)")
            let cluster = try await client.cluster(id)
            #expect(cluster.isAvailable && cluster.refusal(of: .createSnapshot) == nil, "\(cluster.status)")
            let made = try await client.createClusterSnapshot(of: id, name: name, retentionDays: 1)
            #expect(made.identifier == name && made.isManual && made.retentionDays == 1, "\(made.status)")
            let follow = RedshiftClusterFollow(.snapshot(name))
            let snapshots = try await Live.poll({ try await client.clusterSnapshots(id) }) { snapshots in
                follow.isSettled(bySnapshotStatus: snapshots.first { $0.identifier == name }?.status)
            }
            let newest = try #require(snapshots.first)
            #expect(newest.identifier == name && newest.status.lowercased() == "available" && newest.retentionDays == 1,
                    "\(snapshots.map { "\($0.identifier) \($0.status)" })")
            let dates = snapshots.compactMap(\.createdAt)
            #expect(dates == dates.sorted(by: >))
            #expect(try await client.clusterSnapshots(id, type: "manual").first?.identifier == name)
            let taken = await Support.awsError { try await client.createClusterSnapshot(of: id, name: name, retentionDays: 1) }
            #expect(taken?.code == "ClusterSnapshotAlreadyExists" && taken?.errorDescription?.contains(name) == true,
                    "\(taken?.errorDescription ?? "taken")")

            let pausedID = try Live.pausedCluster(of: standIn)
            let paused = try await client.cluster(pausedID)
            #expect(paused.isPaused && paused.refusal(of: .createSnapshot)?.hasSuffix("Resume it first.") == true)
            let refused = await Support.awsError {
                try await client.createClusterSnapshot(of: pausedID, name: RedshiftSnapshotChoices.suggestedName(for: pausedID, at: Date()), retentionDays: 1)
            }
            #expect(refused?.code == "InvalidClusterState" && Live.inAWSWords(refused), "\(refused?.errorDescription ?? "taken")")
        }
    }

    @Test("Change Capacity: a base above the maximum sends the new maximum first, then the base once AWS says the workgroup is available, followed until AWS describes both, then set back; a change while one is under way is refused in AWS's words: catches capacities sent in an order AWS refuses")
    func capacity() async throws {
        try await Live.run { client, standIn in
            let before = try await client.workgroup(try Live.workgroup(of: standIn))
            #expect(before.isAvailable && RedshiftWorkgroupStatus(before).tone == .ready && before.refusal(of: .changeCapacity, namespace: nil) == nil)
            let oldBase = try #require(before.baseCapacity)
            let oldMax = try #require(before.maxCapacity)
            let base = try #require(RedshiftCapacityChoices.bases(in: client.region, current: oldBase).first { $0 > oldMax })
            let maximum = try #require(RedshiftCapacityChoices.maximums(base: base, current: oldMax).first)
            #expect(maximum >= base && RedshiftCapacityChoices.maximumProblem(maximum, base: base) == nil
                        && RedshiftCapacityChoices.baseProblem(base, in: client.region) == nil)

            let sent = try await client.setCapacity(of: before, base: base, max: maximum, pollInterval: .milliseconds(250), timeout: .seconds(60))
            #expect(!sent.isAvailable && sent.refusal(of: .changeCapacity, namespace: nil) != nil, "\(sent.status)")
            let busy = await Support.awsError { try await client.setMaxCapacity(of: before.name, to: maximum + 8) }
            #expect(busy?.code == "ConflictException" && Live.inAWSWords(busy), "\(busy?.errorDescription ?? "taken")")
            let changed = try await Live.follow(capacity: .capacity(base: base, max: maximum), of: before.name, with: client)
            #expect(changed.isSettled && changed.hasSeenItUnderWay, "\(changed.states)")
            #expect(changed.workgroup.baseCapacity == base && changed.workgroup.maxCapacity == maximum && changed.workgroup.isAvailable)

            _ = try await client.setCapacity(of: changed.workgroup, base: oldBase, max: oldMax, pollInterval: .milliseconds(250), timeout: .seconds(60))
            let back = try await Live.follow(capacity: .capacity(base: oldBase, max: oldMax), of: before.name, with: client)
            #expect(back.isSettled && back.workgroup.baseCapacity == oldBase && back.workgroup.maxCapacity == oldMax, "\(back.states)")
            Live.note("capacity \(oldBase)/\(oldMax) → \(base)/\(maximum)", changed.states)
        }
    }

    @Test("A namespace snapshot: a suggested name, kept for a day, followed until AWS lists it available, newest first: catches Serverless snapshots never seen to finish")
    func namespaceSnapshot() async throws {
        try await Live.run { client, standIn in
            let workgroup = try await client.workgroup(try Live.workgroup(of: standIn))
            let namespace = try await client.namespace(workgroup.namespaceName)
            #expect(namespace.isAvailable && workgroup.refusal(of: .createSnapshot, namespace: namespace) == nil, "\(namespace.status)")
            let name = RedshiftSnapshotChoices.suggestedName(for: namespace.name, at: Date())
            let made = try await client.createServerlessSnapshot(of: namespace.name, name: name, retentionDays: 1)
            #expect(made.name == name && made.namespaceName == namespace.name, "\(made.status)")
            let follow = RedshiftClusterFollow(.snapshot(name))
            let snapshots = try await Live.poll({ try await client.serverlessSnapshots(of: namespace.name) }) { snapshots in
                follow.isSettled(bySnapshotStatus: snapshots.first { $0.name == name }?.status)
            }
            let newest = try #require(snapshots.first)
            #expect(newest.name == name && newest.status.uppercased() == "AVAILABLE" && newest.retentionDays == 1,
                    "\(snapshots.map { "\($0.name) \($0.status)" })")
            let taken = await Support.awsError { try await client.createServerlessSnapshot(of: namespace.name, name: name, retentionDays: 1) }
            #expect(taken?.code == "ConflictException" && Live.inAWSWords(taken), "\(taken?.errorDescription ?? "taken")")
        }
    }

    @Test("AWS's refusals come back in AWS's words: keys it doesn't take, a pause of a paused cluster, and a base capacity above the maximum sent alone, which changes nothing: catches refusals the tools would have to explain themselves")
    func refusals() async throws {
        try await Live.run { client, standIn in
            let id = try Live.pausedCluster(of: standIn)
            let wrongKeys = AWSCredentials(accessKeyID: client.credentials.accessKeyID, secretAccessKey: String(client.credentials.secretAccessKey.reversed()))
            let wrong = try Live.client(like: client, credentials: wrongKeys)
            let keys = await Support.awsError { try await wrong.cluster(id) }
            #expect(keys?.isCredentialFailure == true, "\(keys?.code ?? "taken")")

            let paused = try await client.cluster(id)
            #expect(paused.isPaused && paused.refusal(of: .pause) == "“\(id)” is already paused.")
            let again = await Support.awsError { try await client.pauseCluster(id) }
            #expect(again?.code == "InvalidClusterState" && Live.inAWSWords(again), "\(again?.errorDescription ?? "taken")")

            let workgroup = try await client.workgroup(try Live.workgroup(of: standIn))
            let maximum = try #require(workgroup.maxCapacity)
            let above = await Support.awsError { try await client.setBaseCapacity(of: workgroup.name, to: maximum + 8) }
            #expect(above?.code == "ValidationException" && Live.inAWSWords(above), "\(above?.errorDescription ?? "taken")")
            let after = try await client.workgroup(workgroup.name)
            #expect(after.isAvailable && after.baseCapacity == workgroup.baseCapacity && after.maxCapacity == maximum)
        }
    }
}

/// A change followed the way a cluster tool follows it, asked about every quarter second instead of at the tool's
/// gentle pace.
struct RedshiftFollowedCluster {
    /// The cluster as AWS last described it.
    var cluster: RedshiftAWSCluster
    /// Each state AWS described, once and in order: "resuming (Unavailable)".
    var states: [String]
    /// The resize's progress, as each read gave it.
    var progress: [RedshiftAWSResizeProgress]
    var isSettled: Bool
    var hasSeenItUnderWay: Bool
}

/// A workgroup's capacity change, followed the same way.
struct RedshiftFollowedWorkgroup {
    var workgroup: RedshiftAWSWorkgroup
    /// Each state AWS described, once and in order: "MODIFYING 16/32".
    var states: [String]
    var isSettled: Bool
    var hasSeenItUnderWay: Bool
}

/// What the cluster tools' live suite runs against: a stand-in of each test's own, over the live run's server.
enum RedshiftClusterLive {
    /// The live run gives its PostgreSQL server and the fronts' TLS identity, which a stand-in of the suite's own needs.
    static var isAvailable: Bool {
        RedshiftLive.hasBackend && RedshiftLive.identityPath != nil
    }

    static func isLocal(_ url: URL) -> Bool {
        ["127.0.0.1", "localhost", "::1"].contains(url.host ?? "")
    }

    /// Runs `body` with a stand-in of the test's own over the run's server (its fronts open, the server left as it is),
    /// its own fake AWS endpoint, and a client for its region and keys whose requests go only there; stops both
    /// afterwards, however `body` ends.
    static func run(_ body: (RedshiftAWSClient, RedshiftStandIn) async throws -> Void) async throws {
        let configuration = try #require(RedshiftLive.standInConfiguration())
        let standIn = try await RedshiftStandIn.start(configuration: configuration, setsUpServer: false)
        let aws: RedshiftStandInAWS
        do {
            aws = try await RedshiftStandInAWS(configuration: configuration, host: standIn.state, identityProviders: standIn.identityProviders)
        } catch {
            await standIn.stop()
            throw error
        }
        var failure: (any Error)?
        do {
            let endpoint = try #require(URL(string: aws.endpoints.awsURL))
            try #require(isLocal(endpoint), "\(endpoint)")
            var client = RedshiftAWSClient(region: configuration.region, credentials: configuration.credentials)
            client.http.endpoint = endpoint
            try await body(client, standIn)
        } catch {
            failure = error
        }
        aws.stop()
        await standIn.stop()
        if let failure { throw failure }
    }

    /// A client like `client`, with other keys, whose requests go to the same stand-in.
    static func client(like client: RedshiftAWSClient, credentials: AWSCredentials) throws -> RedshiftAWSClient {
        let endpoint = try #require(client.http.endpoint)
        var other = RedshiftAWSClient(region: client.region, credentials: credentials)
        other.http.endpoint = endpoint
        return other
    }

    /// The stand-in's paused cluster.
    static func pausedCluster(of standIn: RedshiftStandIn) throws -> String {
        try #require(standIn.configuration.clusters.first { $0.isPaused }?.identifier)
    }

    /// The stand-in's available cluster.
    static func availableCluster(of standIn: RedshiftStandIn) throws -> String {
        try #require(standIn.configuration.clusters.first { !$0.isPaused }?.identifier)
    }

    /// The stand-in's workgroup.
    static func workgroup(of standIn: RedshiftStandIn) throws -> String {
        try #require(standIn.configuration.workgroups.first?.name)
    }

    /// Follows `change` of the cluster as the tool does (`RedshiftClusterFollow.isSettled`), reading the resize's
    /// progress too while it's a resize, until the follow says it's done or `seconds` pass. Every description's
    /// headline must be AWS's availability.
    static func follow(_ change: RedshiftClusterFollow.Change, of identifier: String, with client: RedshiftAWSClient,
                       seconds: Double = 60) async throws -> RedshiftFollowedCluster {
        var follow = RedshiftClusterFollow(change)
        var states: [String] = []
        var progress: [RedshiftAWSResizeProgress] = []
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            let cluster = try await client.cluster(identifier)
            var resize: RedshiftAWSResizeProgress?
            if case .resize = change { resize = try await client.resizeProgress(identifier) }
            if let resize { progress.append(resize) }
            let availability = cluster.availability?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let headline = RedshiftClusterStatus(cluster).headline
            #expect(!availability.isEmpty && headline == availability, "“\(headline)” for \(cluster.status) (\(availability))")
            let state = "\(cluster.status) (\(availability))"
            if states.last != state { states.append(state) }
            let settled = follow.isSettled(by: cluster, resize: resize)
            if settled || Date() > deadline {
                return RedshiftFollowedCluster(cluster: cluster, states: states, progress: progress, isSettled: settled,
                                               hasSeenItUnderWay: follow.hasSeenItUnderWay)
            }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Follows a workgroup's capacity change as the tool does, until AWS describes it available with both capacities.
    static func follow(capacity change: RedshiftClusterFollow.Change, of name: String, with client: RedshiftAWSClient,
                       seconds: Double = 60) async throws -> RedshiftFollowedWorkgroup {
        var follow = RedshiftClusterFollow(change)
        var states: [String] = []
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            let workgroup = try await client.workgroup(name)
            let state = "\(workgroup.status) \(workgroup.baseCapacity.map(String.init) ?? "?")/\(workgroup.maxCapacity.map(String.init) ?? "?")"
            if states.last != state { states.append(state) }
            let settled = follow.isSettled(by: workgroup)
            if settled || Date() > deadline {
                return RedshiftFollowedWorkgroup(workgroup: workgroup, states: states, isSettled: settled, hasSeenItUnderWay: follow.hasSeenItUnderWay)
            }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Asks `read` every quarter second until `done` holds or `seconds` pass; returns the last answer.
    static func poll<T>(seconds: Double = 60, _ read: () async throws -> T, until done: (T) -> Bool) async throws -> T {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            let value = try await read()
            if done(value) || Date() > deadline { return value }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Whether AWS's refusal is told in AWS's own words: its message is in the sentence PuggleDB shows.
    static func inAWSWords(_ error: AWSServiceError?) -> Bool {
        guard let error, let sentence = error.errorDescription else { return false }
        var message = error.message.trimmingCharacters(in: .whitespacesAndNewlines)
        if message.hasSuffix(".") { message.removeLast() }
        return !message.isEmpty && sentence.contains(message)
    }

    /// Prints the states a change went through, for the run's log.
    static func note(_ change: String, _ followed: RedshiftFollowedCluster) {
        note(change, followed.states)
    }

    static func note(_ change: String, _ states: [String]) {
        print("Redshift cluster tools, live: \(change): " + states.joined(separator: " → "))
    }
}
