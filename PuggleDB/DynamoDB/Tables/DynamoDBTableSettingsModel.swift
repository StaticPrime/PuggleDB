import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// What the Tables area keeps for the whole app while it runs: the changes PuggleDB made to tables, for the limits
/// DynamoDB counts over hours and days that DescribeTable doesn't fully show (switches to on-demand, table class and
/// encryption key changes, time to live, resource-based policies). It isn't saved: after PuggleDB starts again, only what
/// DescribeTable shows is counted, and DynamoDB's own refusal says the rest.
enum DynamoDBTablesArea {
    static var changeLog = DynamoDBTableChangeLog()

    /// The words for a read-only connection's refusal.
    static let readOnlySentence = "This connection is read-only, so PuggleDB changes nothing through it."

    /// Whether a connection reaches the services beside DynamoDB that tables use: tags, AWS KMS and Application Auto
    /// Scaling. DynamoDB local has none of them.
    static func hasSideServices(_ connection: DynamoDBOpenConnection) -> Bool {
        connection.profile.deployment != .local
    }

    /// The sentence a section shows on DynamoDB local instead of what it can't read there.
    static func localSentence(_ what: String) -> String {
        "DynamoDB local doesn’t keep \(what), so there’s nothing to show or change here."
    }

    /// The tab's identity for a table's settings.
    static func identity(_ table: String) -> String {
        RelationalTabIdentity.make("dynamodb-table-settings", table)
    }
}

/// A table's settings tab: everything about the table PuggleDB can change after it's made, read when the tab opens and
/// again on Refresh. Capacity and auto scaling, global secondary indexes, the stream, time to live, the encryption key,
/// the table class, deletion protection, tags and the resource-based policy. Each change is checked against DynamoDB's
/// rules on the table as it is now before it's sent (`DynamoDBTableChangeRules`), and refused with a sentence naming the
/// rule; once DynamoDB takes it, the tab waits for the table to be ACTIVE again, showing what it's waiting for, until it is
/// or Stop Waiting is clicked.
@Observable
final class DynamoDBTableSettingsModel: DynamoDBTabModel {
    /// The tab's sections, in order.
    enum Section: String, CaseIterable, Identifiable, Hashable {
        case overview, capacity, indexes, stream, timeToLive, encryption, protection, tags, policy

        var id: String { rawValue }

        var title: String {
            switch self {
            case .overview: "Overview"
            case .capacity: "Capacity"
            case .indexes: "Indexes"
            case .stream: "Stream"
            case .timeToLive: "Time to Live"
            case .encryption: "Encryption"
            case .protection: "Table Class and Deletion Protection"
            case .tags: "Tags"
            case .policy: "Resource-Based Policy"
            }
        }
    }

    /// A line the tab shows after something happened: a change taken, a wait stopped, or what went wrong.
    struct Note: Equatable {
        var text: String
        var isError: Bool
    }

    let connection: DynamoDBOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    let table: String

    /// The table as last read.
    private(set) var description: DynamoDBTableDescription?
    /// Why the table couldn't be read.
    private(set) var loadError: String?
    private(set) var isLoading = false
    private(set) var timeToLive: DynamoDBTimeToLive?
    /// The table's tags; nil until read (or where they can't be).
    private(set) var tags: [DynamoDBTag]?
    /// The table's resource-based policy; nil when it has none (or it wasn't read: `policyRead`).
    private(set) var policy: DynamoDBResourcePolicy?
    private(set) var policyRead = false
    /// Auto scaling of each side of the table and its global indexes; nil until read.
    private(set) var autoScaling: [DynamoDBScalingTarget: DynamoDBAutoScalingSetting]?
    /// A global table's auto scaling in every replica's region (DescribeTableReplicaAutoScaling); nil for a table
    /// without replicas, an on-demand one, or until read.
    private(set) var replicaAutoScaling: DynamoDBTableAutoScaling?
    /// "AWS" or "CUSTOMER" for the KMS key that encrypts the table, when AWS KMS says.
    private(set) var keyManager: String?
    /// Why a part couldn't be read, by section.
    private(set) var sectionErrors: [Section: String] = [:]
    /// What the tab waits for after a change ("Create the index “by-day”"); nil when it isn't waiting.
    private(set) var waitTitle: String?
    /// The wait's last reading.
    private(set) var progress: DynamoDBTableProgress?
    private(set) var note: Note?
    /// The section to scroll to (Indexes for Table ▸ Indexes).
    var focus: Section?

    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var waitTask: Task<Void, Never>?

    init(connection: DynamoDBOpenConnection, table: String, focus: Section? = nil) {
        self.connection = connection
        self.table = table
        self.focus = focus
        description = connection.descriptions[table]
    }

    // MARK: DynamoDBTabModel

    var tabTitle: String { table + " Settings" }
    var tabSymbol: String { "slider.horizontal.3" }
    var tableName: String? { table }

    func refresh() { load() }

    func close() {
        loadTask?.cancel()
        waitTask?.cancel()
    }

    func makeView(app: AppModel) -> AnyView {
        AnyView(DynamoDBTableSettingsView(model: self))
    }

    // MARK: What it shows

    var settings: DynamoDBTableSettings? { description.map(DynamoDBTableSettings.init) }

    /// Whether the connection reaches tags, AWS KMS and Application Auto Scaling (not on DynamoDB local).
    var hasSideServices: Bool { DynamoDBTablesArea.hasSideServices(connection) }

    var isWaiting: Bool { waitTitle != nil }

    /// Whether changes can be made: connected, not read-only, the table read.
    var canChange: Bool { !connection.isReadOnly && connection.session != nil && description != nil }

    // MARK: Reading

    /// Reads the table and its settings again.
    func load() {
        loadTask?.cancel()
        loadTask = Task { [weak self] in await self?.read() }
    }

    /// Reads DescribeTable, then each section's own: time to live, tags, the policy, auto scaling, the key's kind.
    func read() async {
        guard let session = connection.session else {
            loadError = "The connection isn’t connected."
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            description = try await session.client.send(DynamoDBDescribeTableRequest(tableName: table))
            loadError = nil
        } catch is CancellationError {
            return
        } catch {
            if connection.noteFailure(error) { return }
            loadError = DynamoDBOpenConnection.message(error)
            return
        }
        guard let description else { return }
        var errors: [Section: String] = [:]
        let client = session.client
        do {
            timeToLive = try await client.send(DynamoDBDescribeTimeToLiveRequest(tableName: table))
        } catch {
            if Self.stopped(error) || connection.noteFailure(error) { return }
            errors[.timeToLive] = DynamoDBOpenConnection.message(error)
        }
        if hasSideServices, let arn = description.tableARN {
            do {
                tags = try await DynamoDBListTagsRequest.all(resourceARN: arn, client: client)
            } catch {
                if Self.stopped(error) || connection.noteFailure(error) { return }
                errors[.tags] = DynamoDBOpenConnection.message(error)
            }
            do {
                policy = try await DynamoDBGetResourcePolicyRequest.policy(of: arn, client: client)
                policyRead = true
            } catch {
                if Self.stopped(error) || connection.noteFailure(error) { return }
                errors[.policy] = DynamoDBOpenConnection.message(error)
            }
            if DynamoDBTableSettings(description).billingMode == .provisioned {
                do {
                    autoScaling = try await DynamoDBAutoScaling.read(table: table, indexes: description.globalSecondaryIndexes.map(\.indexName), client: client)
                } catch {
                    if Self.stopped(error) || connection.noteFailure(error) { return }
                    errors[.capacity] = "Auto scaling couldn’t be read: " + DynamoDBOpenConnection.message(error)
                }
            } else {
                autoScaling = [:]
            }
            if Self.hasReplicaAutoScaling(description) {
                do {
                    replicaAutoScaling = try await client.send(DynamoDBDescribeTableReplicaAutoScalingRequest(tableName: table))
                } catch {
                    if Self.stopped(error) || connection.noteFailure(error) { return }
                    errors[.capacity] = "Auto scaling across the replicas couldn’t be read: " + DynamoDBOpenConnection.message(error)
                }
            } else {
                replicaAutoScaling = nil
            }
            if let arn = DynamoDBTableSettings(description).encryption?.kmsKeyARN {
                keyManager = try? await DynamoDBKMSKeys.keyManager(ofKeyARN: arn, client: client)
            } else {
                keyManager = nil
            }
        }
        sectionErrors = errors
    }

    private static func stopped(_ error: any Error) -> Bool { error is CancellationError }

    /// Whether the table is a provisioned global table, whose auto scaling is set across its replicas.
    static func hasReplicaAutoScaling(_ table: DynamoDBTableDescription) -> Bool {
        let settings = DynamoDBTableSettings(table)
        return settings.billingMode == .provisioned && !settings.replicas.isEmpty
    }

    // MARK: Changing the table

    /// Sends one UpdateTable change, once DynamoDB's rules allow it on the table as it is now (read again first), then
    /// waits for the table to be ACTIVE again. Nil when DynamoDB took it; else why not, in a sentence: PuggleDB's check
    /// naming DynamoDB's rule, or DynamoDB's own refusal.
    func apply(_ change: DynamoDBTableChange) async -> String? {
        guard !connection.isReadOnly else { return DynamoDBTablesArea.readOnlySentence }
        guard let session = connection.session else { return "The connection isn’t connected." }
        let current: DynamoDBTableDescription
        do {
            current = try await session.client.send(DynamoDBDescribeTableRequest(tableName: table))
            description = current
        } catch {
            connection.noteFailure(error)
            return DynamoDBOpenConnection.message(error)
        }
        let now = Date()
        if let refusal = DynamoDBTableChangeRules.refusal(of: change, to: current, log: DynamoDBTablesArea.changeLog, now: now) { return refusal }
        let billing = DynamoDBTableSettings(current).billingMode
        do {
            description = try await session.client.send(DynamoDBUpdateTableRequest(tableName: table, change: change, billingMode: billing))
        } catch {
            connection.noteFailure(error)
            return DynamoDBOpenConnection.message(error)
        }
        let key = DynamoDBTableChangeRules.logKey(of: current)
        switch change {
        case .capacity(let capacity) where capacity.billingMode == .onDemand && billing == .provisioned:
            DynamoDBTablesArea.changeLog.record(.switchToOnDemand, on: key, at: now)
        case .tableClass:
            DynamoDBTablesArea.changeLog.record(.tableClass, on: key, at: now)
        case .encryption:
            DynamoDBTablesArea.changeLog.record(.encryption, on: key, at: now)
        default:
            break
        }
        note = Note(text: "DynamoDB took the change: " + change.title + ".", isError: false)
        startWaiting(for: change.title)
        return nil
    }

    /// Turns time to live on with an attribute, or off. DynamoDB takes one change an hour, and turning it on or off
    /// takes it up to an hour (ENABLING, DISABLING).
    func setTimeToLive(enabled: Bool, attribute: String) async -> String? {
        guard !connection.isReadOnly else { return DynamoDBTablesArea.readOnlySentence }
        guard let session = connection.session, let description else { return "The connection isn’t connected." }
        let attribute = attribute.trimmingCharacters(in: .whitespaces)
        if let refusal = DynamoDBTableChangeRules.refusalOfTimeToLive(enable: enabled, attribute: attribute, table: description, current: timeToLive,
                                                                       log: DynamoDBTablesArea.changeLog) {
            return refusal
        }
        do {
            timeToLive = try await session.client.send(DynamoDBUpdateTimeToLiveRequest(tableName: table, isEnabled: enabled, attributeName: attribute))
        } catch {
            connection.noteFailure(error)
            return DynamoDBOpenConnection.message(error)
        }
        DynamoDBTablesArea.changeLog.record(.timeToLive, on: DynamoDBTableChangeRules.logKey(of: description))
        note = Note(text: enabled ? "Time to live is turning on with “\(attribute)”; DynamoDB can take up to an hour."
                        : "Time to live is turning off; DynamoDB can take up to an hour.", isError: false)
        return nil
    }

    /// Makes the table's tags these: tags taken away are untagged, new and changed ones tagged.
    func saveTags(_ new: [DynamoDBTag]) async -> String? {
        guard !connection.isReadOnly else { return DynamoDBTablesArea.readOnlySentence }
        guard let session = connection.session, let arn = description?.tableARN else { return "The table’s ARN isn’t known yet." }
        if let problem = DynamoDBNaming.problems(tags: new).first { return problem }
        let old = tags ?? []
        let removed = old.map(\.key).filter { key in !new.contains { $0.key == key } }
        let changed = new.filter { tag in !old.contains(tag) }
        do {
            if !removed.isEmpty { try await session.client.send(DynamoDBUntagResourceRequest(resourceARN: arn, tagKeys: removed)) }
            if !changed.isEmpty { try await session.client.send(DynamoDBTagResourceRequest(resourceARN: arn, tags: changed)) }
            tags = try await DynamoDBListTagsRequest.all(resourceARN: arn, client: session.client)
        } catch {
            connection.noteFailure(error)
            return DynamoDBOpenConnection.message(error)
        }
        note = Note(text: removed.isEmpty && changed.isEmpty ? "The tags are as they were." : "The tags are saved.", isError: false)
        return nil
    }

    /// Puts the table's resource-based policy: a new one, or this one in place of the revision read (DynamoDB refuses
    /// it when someone changed it meanwhile). `removingOwnAccess` confirms a policy that takes the caller's own access
    /// away.
    func savePolicy(_ text: String, removingOwnAccess: Bool = false) async -> String? {
        guard !connection.isReadOnly else { return DynamoDBTablesArea.readOnlySentence }
        guard let session = connection.session, let arn = description?.tableARN else { return "The table’s ARN isn’t known yet." }
        if let problem = DynamoDBNaming.problem(policy: text) { return problem }
        if let refusal = DynamoDBTableChangeRules.refusalOfPolicyChange(on: arn, log: DynamoDBTablesArea.changeLog) { return refusal }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let revision = try await session.client.send(DynamoDBPutResourcePolicyRequest(
                resourceARN: arn, policy: body, expectedRevisionID: policy?.revisionID ?? DynamoDBPutResourcePolicyRequest.noPolicy,
                confirmRemoveSelfResourceAccess: removingOwnAccess))
            policy = DynamoDBResourcePolicy(policy: body, revisionID: revision)
            policyRead = true
        } catch {
            connection.noteFailure(error)
            return DynamoDBOpenConnection.message(error)
        }
        DynamoDBTablesArea.changeLog.record(.resourcePolicy, on: arn)
        note = Note(text: "The resource-based policy is saved; DynamoDB applies it within a few seconds.", isError: false)
        return nil
    }

    /// Deletes the table's resource-based policy (the revision read).
    func deletePolicy() async -> String? {
        guard !connection.isReadOnly else { return DynamoDBTablesArea.readOnlySentence }
        guard let session = connection.session, let arn = description?.tableARN else { return "The table’s ARN isn’t known yet." }
        if let refusal = DynamoDBTableChangeRules.refusalOfPolicyChange(on: arn, log: DynamoDBTablesArea.changeLog) { return refusal }
        do {
            try await session.client.send(DynamoDBDeleteResourcePolicyRequest(resourceARN: arn, expectedRevisionID: policy?.revisionID))
            policy = nil
        } catch {
            connection.noteFailure(error)
            return DynamoDBOpenConnection.message(error)
        }
        DynamoDBTablesArea.changeLog.record(.resourcePolicy, on: arn)
        note = Note(text: "The resource-based policy is deleted.", isError: false)
        return nil
    }

    /// Turns auto scaling on (or changes it) for one side of the table or a global index, or off with nil.
    func setAutoScaling(_ setting: DynamoDBAutoScalingSetting?, for target: DynamoDBScalingTarget, tableMaximum: Int? = nil) async -> String? {
        guard !connection.isReadOnly else { return DynamoDBTablesArea.readOnlySentence }
        guard let session = connection.session else { return "The connection isn’t connected." }
        if let setting, let problem = setting.problems(tableMaximum: tableMaximum).first { return problem }
        do {
            if let setting {
                try await DynamoDBAutoScaling.apply(setting, to: target, client: session.client)
            } else {
                try await DynamoDBAutoScaling.remove(target, client: session.client)
            }
            autoScaling = try await DynamoDBAutoScaling.read(table: table, indexes: description?.globalSecondaryIndexes.map(\.indexName) ?? [],
                                                             client: session.client)
        } catch {
            connection.noteFailure(error)
            return DynamoDBOpenConnection.message(error)
        }
        note = Note(text: setting == nil ? "Auto scaling is off for the \(target.words); the capacity stays where it is."
                        : "Auto scaling is on for the \(target.words).", isError: false)
        return nil
    }

    /// Changes a global table's auto scaling across its replicas: writes in every region, reads in one.
    func setReplicaAutoScaling(_ request: DynamoDBUpdateTableReplicaAutoScalingRequest) async -> String? {
        guard !connection.isReadOnly else { return DynamoDBTablesArea.readOnlySentence }
        guard let session = connection.session else { return "The connection isn’t connected." }
        if let problem = request.problems.first { return problem }
        do {
            replicaAutoScaling = try await session.client.send(request)
            // This region's targets are the same ones, as Application Auto Scaling has them.
            autoScaling = try await DynamoDBAutoScaling.read(table: table, indexes: description?.globalSecondaryIndexes.map(\.indexName) ?? [],
                                                             client: session.client)
        } catch {
            connection.noteFailure(error)
            return DynamoDBOpenConnection.message(error)
        }
        note = Note(text: "Auto scaling across the replicas is saved.", isError: false)
        return nil
    }

    // MARK: Waiting

    /// Shows a table DynamoDB has just taken CreateTable for, and waits for it to be ACTIVE.
    func created(_ table: DynamoDBTableDescription) {
        description = table
        note = Note(text: "DynamoDB is making “\(self.table)”.", isError: false)
        startWaiting(for: "Create the table")
    }

    /// Waits for the table and its indexes to be ACTIVE, showing each reading, until they are or `stopWaiting()`.
    func startWaiting(for title: String) {
        guard let session = connection.session else { return }
        waitTask?.cancel()
        waitTitle = title
        progress = nil
        let waiter = DynamoDBTableWaiter(client: session.client)
        let name = table
        waitTask = Task { [weak self] in
            do {
                let table = try await waiter.wait(for: name, until: .active) { [weak self] report in await self?.show(report) }
                await self?.finishWaiting(table)
            } catch is CancellationError {
                return
            } catch {
                self?.waitFailed(error)
            }
        }
    }

    /// Stops waiting; DynamoDB carries on with the change.
    func stopWaiting() {
        guard isWaiting else { return }
        waitTask?.cancel()
        waitTask = nil
        waitTitle = nil
        progress = nil
        note = Note(text: "Stopped waiting. DynamoDB carries on with the change; Refresh shows where it is.", isError: false)
    }

    private func show(_ report: DynamoDBTableProgress) {
        guard isWaiting else { return }
        progress = report
        if let table = report.description { description = table }
    }

    private func finishWaiting(_ table: DynamoDBTableDescription?) async {
        guard isWaiting else { return }
        let title = waitTitle ?? ""
        waitTitle = nil
        progress = nil
        waitTask = nil
        if let table { description = table }
        note = Note(text: title.isEmpty ? "“\(self.table)” is ACTIVE." : "Done: \(title.prefix(1).lowercased() + title.dropFirst()). “\(self.table)” is ACTIVE.",
                    isError: false)
        await connection.describe(self.table)
        await read()
    }

    private func waitFailed(_ error: any Error) {
        waitTitle = nil
        progress = nil
        waitTask = nil
        if connection.noteFailure(error) { return }
        note = Note(text: "PuggleDB stopped waiting: " + DynamoDBOpenConnection.message(error), isError: true)
    }

    /// Clears the note.
    func dismissNote() { note = nil }

    /// Shows a note (the change sheets' outcome when they close).
    func show(note text: String, isError: Bool) { note = Note(text: text, isError: isError) }
}
