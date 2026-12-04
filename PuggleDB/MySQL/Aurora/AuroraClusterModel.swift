import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Aurora cluster view (Connection ▸ Aurora Cluster, or a click on the toolbar's Aurora badge;
/// `MySQLToolKind.auroraCluster`), one tab per connection whose server is Amazon Aurora:
/// - **From the server (SQL):** the instance the connection reached, its role and Aurora version, and the cluster's
///   topology (each instance's role, replica lag, CPU and last update, `session.aurora`), read again every 5 seconds
///   while the view is shown;
/// - **From Amazon RDS (with the connection's AWS keys):** the cluster's status, engine version, serverless range and
///   auto-pause, IAM database authentication, its endpoints (with Copy buttons) and its instances (class, zone,
///   status, role, promotion tier), read when the view opens, on Refresh, and while an action is under way. Without
///   keys, the view says what's missing and where to add them;
/// - **Actions:** Fail Over… (to a chosen reader, or the one Aurora picks), Reboot Instance… (with or without a
///   failover), both confirmed by typing; AWS's refusals are shown in its sentences, and a refusal of the keys points at
///   them in Edit Connection.
///
/// A MySQL connection whose server is Aurora has the view too, from the server, but no AWS keys to ask Amazon RDS with:
/// the view says so and offers to make it an Amazon Aurora MySQL connection (`makeAuroraConnection`). Each time the
/// connection's settings are saved, wherever that is (this window, a Connection Manager open over another window),
/// Amazon RDS is read again with what they hold (`followSavedSettings`).
@Observable
final class AuroraClusterModel: RelationalToolTabModel {
    /// What's under way from the view.
    enum Action: Equatable {
        /// A failover the person started, to a reader (nil: the one Aurora picks).
        case failingOver(target: String?, from: String?, started: Date)
        /// An instance's reboot, failing over first when asked (for the writer).
        case rebooting(instance: String, withFailover: Bool, started: Date)

        var started: Date {
            switch self {
            case .failingOver(_, _, let started), .rebooting(_, _, let started): started
            }
        }
    }

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    @ObservationIgnored weak var window: MySQLWindowController?

    // MARK: From the server

    /// The instance the connection reached and the topology, as last read.
    private(set) var instance: AuroraInstanceInfo?
    private(set) var sqlProblem: String?
    private(set) var isReadingSQL = false

    // MARK: From Amazon RDS

    /// The cluster as Amazon RDS last described it.
    private(set) var cluster: AuroraCluster?
    /// Why the cluster couldn't be read from Amazon RDS.
    private(set) var awsProblem: String?
    /// AWS refused the keys themselves (unknown, wrong secret, expired, the Mac's clock): the view points at them.
    private(set) var awsProblemIsKeys = false
    /// The connection has no AWS keys to ask with: what's missing.
    private(set) var missingKeys: String?
    private(set) var isReadingAWS = false
    private(set) var awsReadAt: Date?

    // MARK: Actions

    private(set) var action: Action?
    /// What the last action did or is doing, or why it couldn't start.
    private(set) var actionNote: String?
    private(set) var actionFailed = false
    /// The action's refusal was AWS refusing the keys.
    private(set) var actionProblemIsKeys = false

    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var awsTask: Task<Void, Never>?
    @ObservationIgnored private var actionTask: Task<Void, Never>?
    @ObservationIgnored private(set) var hasReadAWS = false
    /// Whether the view is shown (between `appeared` and `disappeared`).
    @ObservationIgnored private var isShown = false
    /// The tab closed: the connection's saves aren't followed any more.
    @ObservationIgnored private var isClosed = false
    /// How many times the connection's settings had been saved when the view last looked (`LibraryModel.revisions`).
    @ObservationIgnored private var savedRevision = 0
    #if DEBUG
    /// Made-up values for a screenshot: nothing is read.
    @ObservationIgnored private(set) var isSample = false
    #endif

    /// How often the server is asked again while the view is shown.
    static let pollInterval: Duration = .seconds(5)
    /// How often Amazon RDS is asked while an action is under way, and for how long at most.
    static let actionPollInterval: Duration = .seconds(3)
    static let actionLimit: Duration = .seconds(180)

    init(connection: RelationalOpenConnection, window: MySQLWindowController?) {
        self.connection = connection
        self.window = window
        instance = window?.mySQL.auroraInstance(of: connection)
        followSavedSettings()
    }

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { MySQLToolKind.auroraCluster.title }
    var tabSymbol: String { MySQLToolKind.auroraCluster.symbol }
    var tabIdentity: String? { MySQLToolKind.auroraCluster.identity() }

    func makeView(app: AppModel) -> AnyView { AnyView(AuroraClusterView(model: self)) }

    func refresh() {
        Task { await readSQL() }
        readAWS()
    }

    func close() {
        isClosed = true
        pollTask?.cancel()
        awsTask?.cancel()
        actionTask?.cancel()
    }

    func canPerformSharedCommand(_ action: Selector) -> Bool? { nil }

    func performSharedCommand(_ action: Selector, sender: Any?) {}

    // MARK: Showing

    /// The view is shown: the server is read now and every 5 seconds, and Amazon RDS the first time.
    func appeared() {
        #if DEBUG
        if isSample { return }
        #endif
        isShown = true
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.readSQL()
                try? await Task.sleep(for: Self.pollInterval)
            }
        }
        if !hasReadAWS { readAWS() }
    }

    /// The view is hidden (another tab in front, or closing): the server isn't asked while nobody looks.
    func disappeared() {
        isShown = false
        pollTask?.cancel()
        pollTask = nil
    }

    /// Follows the library's saves of the connection's settings, wherever they're made (Edit AWS Keys…, Make It an
    /// Aurora Connection…, Edit Connection in this window, or a Connection Manager open over another window): after each,
    /// Amazon RDS is read again with what they hold, at once while the view is shown, or the next time it's shown.
    private func followSavedSettings() {
        guard let library = connection.workspace?.app?.library else { return }
        let id = connection.id
        savedRevision = library.revisions[id] ?? 0
        withObservationTracking {
            _ = library[id]
        } onChange: { [weak self] in
            // Told as the library changes: the save counts once it's done.
            DispatchQueue.main.async {
                guard let self, !self.isClosed else { return }
                if library.revisions[id] ?? 0 != self.savedRevision { self.settingsSaved() }
                self.followSavedSettings()
            }
        }
    }

    /// The connection's settings were saved: Amazon RDS is read again with what they hold now.
    private func settingsSaved() {
        #if DEBUG
        if isSample { return }
        #endif
        if isShown { readAWS() } else { hasReadAWS = false }
    }

    // MARK: Reading the server

    /// Reads the instance and topology again.
    func readSQL() async {
        guard let session = connection.mySQLSession else {
            sqlProblem = window?.mySQL.follower.isFollowing(connection) == true ? nil : "“\(connection.name)” isn’t connected."
            return
        }
        guard session.server.isAurora else {
            sqlProblem = "“\(connection.name)” isn’t an Amazon Aurora server: \(session.server.serverDescription)."
            return
        }
        isReadingSQL = true
        defer { isReadingSQL = false }
        do {
            try await session.refreshAurora()
            let info = await session.aurora
            guard connection.session === session else { return }
            instance = info
            sqlProblem = nil
            if let info { window?.mySQL.adopt(info, for: connection) }
        } catch is CancellationError {
            return
        } catch {
            guard connection.session === session else { return }
            // A lost connection: the window's follower reconnects (Aurora may be failing over).
            if connection.noteFailure(error) { return }
            sqlProblem = OpenConnection.message(error)
        }
    }

    // MARK: Reading Amazon RDS

    /// Reads the cluster from Amazon RDS again (when the connection has AWS keys).
    func readAWS() {
        #if DEBUG
        if isSample { return }
        #endif
        awsTask?.cancel()
        awsTask = Task { [weak self] in await self?.readAWSNow() }
    }

    /// Reads the cluster from Amazon RDS again, and waits until it's read (or couldn't be). A read that starts meanwhile
    /// (the connection's settings were saved) takes this one's place, and is waited for instead.
    func readAWSAndWait() async {
        readAWS()
        while let task = awsTask {
            await task.value
            if awsTask == task { return }
        }
    }

    private func readAWSNow() async {
        hasReadAWS = true
        let keys: (credentials: AWSCredentials, region: String)
        do {
            keys = try await connection.awsCredentials()
        } catch {
            missingKeys = OpenConnection.message(error)
            return
        }
        missingKeys = nil
        isReadingAWS = true
        defer { isReadingAWS = false }
        do {
            let identifier = try await clusterIdentifier(keys)
            let read = try await AuroraClusterDirectory().cluster(identifier, region: keys.region, credentials: keys.credentials)
            guard !Task.isCancelled else { return }
            cluster = read
            awsReadAt = Date()
            awsProblem = nil
            awsProblemIsKeys = false
        } catch is CancellationError {
            return
        } catch {
            let words = AuroraText.awsWords(error)
            awsProblem = words.text
            awsProblemIsKeys = words.isKeys
        }
    }

    /// The cluster's identifier: the one the connection was made from, else the one its endpoint names, else the one
    /// whose endpoints or instances include the connection's (the region's clusters, listed).
    private func clusterIdentifier(_ keys: (credentials: AWSCredentials, region: String)) async throws -> String {
        if let saved = connection.awsSettings?.clusterIdentifier?.trimmingCharacters(in: .whitespaces), !saved.isEmpty { return saved }
        if let cluster { return cluster.identifier }
        let host = connection.mySQLProfile?.host.lowercased() ?? ""
        if let named = AuroraText.clusterIdentifier(inEndpoint: host) { return named }
        let clusters = try await AuroraClusterDirectory().clusters(region: keys.region, credentials: keys.credentials)
        if let found = clusters.first(where: { $0.endpointChoice(forHost: host) != .manual })
            ?? clusters.first(where: { cluster in instance.map { info in cluster.members.contains { $0.instanceID == info.serverID } } ?? false }) {
            return found.identifier
        }
        throw DatabaseError.configuration(message: "PuggleDB couldn’t tell which Aurora cluster in \(keys.region) “\(host)” belongs to. "
            + "Choose the cluster in the connection’s settings (Choose Cluster…).")
    }

    /// The failover the window's follower saw through: the new writer is shown, and Amazon RDS is read again.
    func followedFailover(to info: AuroraInstanceInfo) {
        instance = info
        sqlProblem = nil
        if missingKeys == nil { readAWS() }
    }

    // MARK: What the view shows

    /// The readers a failover can go to: Amazon RDS's members when it was read, else the topology's.
    var failoverTargets: [AuroraActionChoice] {
        if let cluster, !cluster.members.isEmpty {
            return cluster.members.filter { !$0.isWriter }.map { member in
                let instance = cluster.instances.first { $0.id == member.instanceID }
                return AuroraActionChoice(id: member.instanceID, detail: AuroraText.instanceDetail(instance, tier: member.promotionTier), tier: member.promotionTier)
            }
            .sorted { ($0.tier ?? 99, $0.id) < ($1.tier ?? 99, $1.id) }
        }
        return (instance?.readers ?? []).map { AuroraActionChoice(id: $0.serverID, detail: "A reader in the topology", tier: nil) }
    }

    /// Every instance, for Reboot Instance….
    var rebootTargets: [AuroraActionChoice] {
        if let cluster, !cluster.members.isEmpty {
            return cluster.members.map { member in
                let instance = cluster.instances.first { $0.id == member.instanceID }
                let role = member.isWriter ? "The writer" : "A reader"
                return AuroraActionChoice(id: member.instanceID, detail: role + ", " + AuroraText.instanceDetail(instance, tier: member.promotionTier),
                                          tier: member.promotionTier, isWriter: member.isWriter)
            }
        }
        return (instance?.topology ?? []).map {
            AuroraActionChoice(id: $0.serverID, detail: $0.isWriter ? "The writer" : "A reader", tier: nil, isWriter: $0.isWriter)
        }
    }

    /// The cluster's identifier, as Amazon RDS knows it (or the connection's settings, before it's read).
    var clusterID: String? {
        cluster?.identifier ?? connection.awsSettings?.clusterIdentifier.flatMap { $0.isEmpty ? nil : $0 }
            ?? AuroraText.clusterIdentifier(inEndpoint: connection.mySQLProfile?.host.lowercased() ?? "")
    }

    /// Whether the connection is a MySQL one, which can't hold AWS keys: the view offers to make it an Amazon Aurora
    /// MySQL connection where it would offer to add them.
    var isMySQLConnection: Bool { connection.isSavedAsMySQL }

    /// Why Fail Over… and Reboot Instance… can't start now; nil when they can.
    var actionUnavailableReason: String? {
        if connection.isReadOnly { return "“\(connection.name)” is read-only, so PuggleDB doesn’t fail over or reboot the cluster through it." }
        if action != nil { return "Wait until the \(actionName) under way has finished." }
        if missingKeys != nil, isMySQLConnection {
            return "Failing over and rebooting go through Amazon RDS, which needs AWS keys. " + AuroraConnectionSettings.noKeysSentence(connection.name)
        }
        if missingKeys != nil { return "Failing over and rebooting go through Amazon RDS, which needs the connection’s AWS keys. Add them in Edit Connection." }
        if clusterID == nil { return "PuggleDB doesn’t know the connection’s cluster yet. Choose it in the connection’s settings (Choose Cluster…)." }
        return nil
    }

    private var actionName: String {
        switch action {
        case .failingOver?: "failover"
        case .rebooting?: "reboot"
        case nil: "action"
        }
    }

    // MARK: Actions

    /// Starts a failover to `target` (nil: Aurora picks), once confirmed, and follows it: the window reconnects to the
    /// new writer, and the view reads Amazon RDS until the cluster is available with its new writer.
    func startFailover(to target: String?) async {
        guard action == nil, let identifier = clusterID else { return }
        let keys: (credentials: AWSCredentials, region: String)
        do {
            keys = try await connection.awsCredentials()
        } catch {
            note(OpenConnection.message(error), failed: true)
            return
        }
        let from = instance.map(AuroraFailoverFollower.writer(in:)) ?? cluster?.writerInstanceID
        action = .failingOver(target: target, from: from, started: Date())
        note(nil, failed: false)
        do {
            let reply = try await AuroraClusterDirectory().failover(cluster: identifier, to: target, region: keys.region, credentials: keys.credentials)
            // The reply describes neither the instances nor the custom endpoints: those already read stay.
            if var current = cluster {
                current.status = reply.status
                if !reply.members.isEmpty { current.members = reply.members }
                cluster = current
            }
            window?.mySQL.follower.expectFailover(of: connection, to: target)
            note("Aurora is failing over" + (target.map { " to \($0)" } ?? "") + " (started at \(AuroraText.time(Date()))). It usually takes under 30 seconds, "
                 + "and at most about a minute; connections to the writer drop meanwhile.", failed: false)
            followAction(keys: keys, identifier: identifier)
        } catch {
            action = nil
            let words = AuroraText.awsWords(error)
            note(words.text, failed: true, isKeys: words.isKeys)
        }
    }

    /// Reboots an instance (failing over first when asked and it's the writer), once confirmed, and follows it.
    func startReboot(of instanceID: String, withFailover: Bool) async {
        guard action == nil, let identifier = clusterID else { return }
        let keys: (credentials: AWSCredentials, region: String)
        do {
            keys = try await connection.awsCredentials()
        } catch {
            note(OpenConnection.message(error), failed: true)
            return
        }
        let isWriter = rebootTargets.first { $0.id == instanceID }?.isWriter == true
        let failsOver = withFailover && isWriter
        action = .rebooting(instance: instanceID, withFailover: failsOver, started: Date())
        note(nil, failed: false)
        do {
            let rebooted = try await AuroraClusterDirectory().rebootInstance(instanceID, forcingFailover: failsOver, region: keys.region,
                                                                             credentials: keys.credentials)
            if var current = cluster, let index = current.instances.firstIndex(where: { $0.id == instanceID }) {
                current.instances[index].status = rebooted.status
                cluster = current
            }
            if failsOver { window?.mySQL.follower.expectFailover(of: connection, to: nil) }
            note("\(instanceID) is rebooting" + (failsOver ? ", after handing the writer’s role to a reader" : "")
                 + " (started at \(AuroraText.time(Date()))). Its connections drop until it’s back, usually within a minute.", failed: false)
            followAction(keys: keys, identifier: identifier)
        } catch {
            action = nil
            let words = AuroraText.awsWords(error)
            note(words.text, failed: true, isKeys: words.isKeys)
        }
    }

    /// Reads Amazon RDS every 3 seconds until the action is done (the cluster and the instance available again, and
    /// for a failover a new writer), for at most 3 minutes.
    private func followAction(keys: (credentials: AWSCredentials, region: String), identifier: String) {
        actionTask?.cancel()
        actionTask = Task { [weak self] in
            let clock = ContinuousClock()
            let deadline = clock.now + Self.actionLimit
            var sawChange = false
            while !Task.isCancelled, clock.now < deadline {
                try? await Task.sleep(for: Self.actionPollInterval)
                guard let self, let action = self.action else { return }
                guard let read = try? await AuroraClusterDirectory().cluster(identifier, region: keys.region, credentials: keys.credentials) else { continue }
                self.cluster = read
                self.awsReadAt = Date()
                self.awsProblem = nil
                switch action {
                case .failingOver(let target, let from, _):
                    let writer = read.writerInstanceID
                    if read.status != "available" { sawChange = true }
                    let moved = writer != nil && (target.map { writer == $0 } ?? (writer != from))
                    if read.status == "available", moved {
                        self.action = nil
                        self.note("The failover finished: \(writer ?? "") is the cluster’s writer now.", failed: false)
                        return
                    }
                case .rebooting(let instanceID, let withFailover, _):
                    let status = read.instances.first { $0.id == instanceID }?.status ?? read.status
                    if status != "available" { sawChange = true }
                    if status == "available", sawChange || clock.now > deadline - .seconds(170) {
                        self.action = nil
                        self.note("\(instanceID) rebooted" + (withFailover ? " after failing over: \(read.writerInstanceID ?? "another instance") is the writer now." : "."),
                                  failed: false)
                        return
                    }
                }
            }
            guard let self, self.action != nil else { return }
            self.action = nil
            self.note("Amazon RDS still doesn’t describe the cluster as available after 3 minutes. Check it in Amazon RDS, then Refresh.", failed: true)
        }
    }

    private func note(_ text: String?, failed: Bool, isKeys: Bool = false) {
        actionNote = text
        actionFailed = failed
        actionProblemIsKeys = isKeys
    }

    /// Dismisses what the last action said.
    func dismissActionNote() {
        guard action == nil else { return }
        note(nil, failed: false)
    }

    /// Edit Connection on the Cluster tab, where the AWS keys are, saying what AWS said about them. Once the settings
    /// are saved, Amazon RDS is read again with what they hold (`followSavedSettings`).
    func editAWSKeys(problem: String?) {
        AuroraConnectionSettings.showAWSKeys(of: connection, over: hostWindow ?? window?.window, problem: problem)
    }

    /// Make It an Aurora Connection…: the MySQL connection becomes an Amazon Aurora MySQL one (its kind, with AWS
    /// settings in its host's region), Amazon RDS is read with what it has, and its settings open at the AWS keys. When it
    /// can't be made one, the view says why.
    func makeAuroraConnection() {
        Task {
            if let problem = await AuroraConnectionSettings.makeAurora(connection) {
                note(problem, failed: true)
                return
            }
            if action == nil { note(nil, failed: false) }
            editAWSKeys(problem: nil)
        }
    }
}

#if DEBUG
extension AuroraClusterModel {
    /// Shows made-up values without a server or AWS (launch options for screenshots): nothing is read.
    func showSample(instance: AuroraInstanceInfo, cluster: AuroraCluster?, missingKeys: String? = nil, actionNote: String? = nil) {
        isSample = true
        self.instance = instance
        self.cluster = cluster
        self.missingKeys = missingKeys
        awsReadAt = cluster == nil ? nil : Date()
        hasReadAWS = true
        if let actionNote { note(actionNote, failed: false) }
    }
}
#endif

/// One instance a failover or a reboot can go to.
struct AuroraActionChoice: Identifiable, Hashable {
    let id: String
    /// Its class, zone and promotion tier, in a few words.
    let detail: String
    var tier: Int?
    var isWriter = false
}

/// The Aurora area's words.
enum AuroraText {
    /// An AWS failure in AWS's sentence (`AWSServiceError`), and whether AWS refused the keys themselves.
    static func awsWords(_ error: any Error) -> (text: String, isKeys: Bool) {
        if let aws = error as? AWSServiceError { return (aws.localizedDescription, aws.isCredentialFailure) }
        return (OpenConnection.message(error), false)
    }

    /// The cluster an endpoint names: "puggledb-test" in "puggledb-test.cluster-c0ffee.us-east-1.rds.amazonaws.com" (or
    /// its reader endpoint); nil for custom endpoints, instances and other hosts.
    static func clusterIdentifier(inEndpoint host: String) -> String? {
        let labels = host.split(separator: ".")
        guard labels.count > 2, host.hasSuffix(".amazonaws.com") || host.hasSuffix(".amazonaws.com.cn") else { return nil }
        let second = labels[1]
        guard second.hasPrefix("cluster-"), !second.hasPrefix("cluster-custom-") else { return nil }
        return String(labels[0])
    }

    /// An instance's class, zone and promotion tier in a few words.
    static func instanceDetail(_ instance: AuroraInstance?, tier: Int?) -> String {
        var parts: [String] = []
        if let instance {
            parts.append(instance.isServerless ? "serverless" : instance.instanceClass)
            if let zone = instance.availabilityZone { parts.append(zone) }
            if instance.status != "available" { parts.append(instance.status) }
        }
        if let tier { parts.append("promotion tier \(tier)") }
        return parts.joined(separator: ", ")
    }

    /// A clock time: "23:41:05".
    static func time(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .standard)
    }

    /// A replica's lag: "12.5 ms", "1.2 s"; "—" when unknown.
    static func lag(_ milliseconds: Double?) -> String {
        guard let milliseconds else { return "—" }
        if milliseconds < 1_000 { return milliseconds.formatted(.number.precision(.fractionLength(0...1))) + " ms" }
        return (milliseconds / 1_000).formatted(.number.precision(.fractionLength(1))) + " s"
    }

    /// A CPU percentage: "3.2%"; "—" when unknown.
    static func cpu(_ percent: Double?) -> String {
        guard let percent else { return "—" }
        return percent.formatted(.number.precision(.fractionLength(0...1))) + "%"
    }

    /// How long ago, in a few words: "just now", "4 seconds ago", "2 minutes ago".
    static func ago(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "—" }
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 2 { return "just now" }
        if seconds < 90 { return "\(seconds) seconds ago" }
        let minutes = seconds / 60
        return minutes < 90 ? "\(minutes) minutes ago" : date.formatted(date: .abbreviated, time: .shortened)
    }

    /// How a status from Amazon RDS reads: "available" → "Available", "failing-over" → "Failing over".
    static func status(_ status: String) -> String {
        guard !status.isEmpty else { return "Unknown" }
        let words = status.replacingOccurrences(of: "-", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }
}
