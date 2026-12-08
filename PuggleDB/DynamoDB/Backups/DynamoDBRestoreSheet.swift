import AppKit
import PuggleDBKit
import SwiftUI

/// Where a restore comes from: an on-demand backup, or a table with point-in-time recovery at a time in its window.
enum DynamoDBRestoreSource {
    case backup(DynamoDBBackupSummary)
    case pointInTime(table: String, recovery: DynamoDBContinuousBackups)

    /// The table restored from.
    var tableName: String {
        switch self {
        case .backup(let backup): backup.tableName
        case .pointInTime(let table, _): table
        }
    }
}

/// Restore… (the Backups tab, for a backup) and Restore to a Point in Time… (for a table with point-in-time recovery):
/// a new table from either, under a name that isn't taken. The restore can change the table's billing and capacity,
/// leave out indexes, and set its encryption; the rest is the source's. It runs in Operations: DynamoDB makes the table
/// CREATING and fills it, and the operation waits until it's ACTIVE. What the restore doesn't carry (time to live, tags,
/// streams, deletion protection, point-in-time recovery, auto scaling, policies, alarms…) is read from the source as it
/// begins, and once the table is ready the checklist (`DynamoDBRestoreChecklistSheet`) shows it, to set again what
/// PuggleDB can.
@MainActor
enum DynamoDBRestoreSheet {
    /// The sheet opened last, while it's there: for the self-test.
    static weak var shown: DynamoDBRestoreState?

    @discardableResult
    static func show(connection: DynamoDBOpenConnection, from source: DynamoDBRestoreSource, over window: NSWindow?) -> DynamoDBRestoreState? {
        guard connection.session != nil, let app = connection.workspace?.app else { return nil }
        guard !connection.isReadOnly else {
            tell("“\(connection.name)” is read-only.", "PuggleDB makes no tables on a read-only connection.", over: window)
            return nil
        }
        let closer = SheetCloser()
        let state = DynamoDBRestoreState(connection: connection, source: source, app: app, closer: closer, window: window)
        let title = if case .backup = source { "Restore Backup" } else { "Restore to a Point in Time" }
        DynamoDBSheets.show(DynamoDBRestoreView(state: state), title: title, size: NSSize(width: 600, height: 640), closer: closer, over: window)
        shown = state
        Task { await state.readSource() }
        return state
    }

    /// A name for a new table that isn't taken: "orders-restored", "orders-restored-2".
    static func freeName(for table: String, suffix: String = "-restored", taken: [String]) -> String {
        let taken = Set(taken)
        var name = table + suffix
        var number = 2
        while taken.contains(name) {
            name = table + suffix + "-\(number)"
            number += 1
        }
        return name
    }
}

@MainActor
@Observable
final class DynamoDBRestoreState {
    /// The restored table's capacity.
    enum Billing: Hashable {
        case source
        case onDemand
        case provisioned
    }

    /// The restored table's encryption.
    enum Encryption: Hashable {
        case source
        case ownedByDynamoDB
        case awsManagedKey
        case customerManagedKey
    }

    let app: AppModel
    let closer: SheetCloser
    let connection: DynamoDBOpenConnection
    let source: DynamoDBRestoreSource
    /// The window the sheet is over, where the checklist opens once the restore is done.
    @ObservationIgnored weak var window: NSWindow?
    var targetName: String
    /// Restore to the latest restorable time rather than `time`.
    var usesLatestTime = true
    var time: Date
    var billing: Billing = .source
    var readUnits = 5
    var writeUnits = 5
    /// The global secondary indexes kept, by name.
    var keptGlobalIndexes: Set<String> = []
    /// The local secondary indexes kept, by name.
    var keptLocalIndexes: Set<String> = []
    var encryption: Encryption = .source
    var keyID = ""
    /// The source's indexes and settings, as DescribeBackup or DescribeTable tell them.
    private(set) var globalIndexes: [DynamoDBIndexDescription] = []
    private(set) var localIndexes: [DynamoDBIndexDescription] = []
    private(set) var sourceBilling: String?
    private(set) var sourceThroughput: DynamoDBProvisionedThroughput?
    private(set) var sourceTable: DynamoDBTableDescription?
    private(set) var backupDescription: DynamoDBBackupDescription?
    private(set) var isReading = false
    private(set) var problem: String?

    init(connection: DynamoDBOpenConnection, source: DynamoDBRestoreSource, app: AppModel, closer: SheetCloser, window: NSWindow?) {
        self.connection = connection
        self.source = source
        self.app = app
        self.closer = closer
        self.window = window
        targetName = DynamoDBRestoreSheet.freeName(for: source.tableName, taken: connection.tables ?? [])
        if case .pointInTime(_, let recovery) = source {
            time = recovery.latestRestorableDateTime ?? Date()
        } else {
            time = Date()
        }
    }

    var recovery: DynamoDBContinuousBackups? {
        if case .pointInTime(_, let recovery) = source { recovery } else { nil }
    }

    /// The times a point-in-time restore can go to.
    var window_: ClosedRange<Date>? {
        guard let recovery, let earliest = recovery.earliestRestorableDateTime else { return nil }
        let latest = max(recovery.latestRestorableDateTime ?? Date(), earliest)
        return earliest...latest
    }

    /// "the backup “orders-2026-12-07”", "orders, as at the latest restorable time".
    var sourceWords: String {
        switch source {
        case .backup(let backup):
            "the backup “\(backup.backupName)” of \(backup.tableName)"
        case .pointInTime(let table, _):
            usesLatestTime ? "\(table), as at the latest restorable time" : "\(table), as at \(DynamoDBBackupText.time(time))"
        }
    }

    /// Reads the source's indexes and settings: DescribeBackup for a backup, DescribeTable for a table.
    func readSource() async {
        guard let session = connection.session else { return }
        isReading = true
        defer { isReading = false }
        do {
            switch source {
            case .backup(let backup):
                let described = try await session.client.send(DynamoDBDescribeBackupRequest(backupARN: backup.backupARN))
                backupDescription = described
                globalIndexes = described.globalSecondaryIndexes
                localIndexes = described.localSecondaryIndexes
                sourceBilling = described.billingMode
                sourceThroughput = described.provisionedThroughput
            case .pointInTime(let table, _):
                let described = try await session.client.send(DynamoDBDescribeTableRequest(tableName: table))
                sourceTable = described
                globalIndexes = described.globalSecondaryIndexes
                localIndexes = described.localSecondaryIndexes
                sourceBilling = described.billingMode
                sourceThroughput = described.provisionedThroughput
            }
            keptGlobalIndexes = Set(globalIndexes.map(\.indexName))
            keptLocalIndexes = Set(localIndexes.map(\.indexName))
            if let sourceThroughput, sourceThroughput.readCapacityUnits > 0 {
                readUnits = sourceThroughput.readCapacityUnits
                writeUnits = sourceThroughput.writeCapacityUnits
            }
        } catch {
            if connection.noteFailure(error) { return }
            problem = OpenConnection.message(error)
        }
    }

    /// What the restore changes from the source.
    var overrides: DynamoDBRestoreOverrides {
        var overrides = DynamoDBRestoreOverrides()
        switch billing {
        case .source:
            break
        case .onDemand:
            overrides.billingMode = "PAY_PER_REQUEST"
        case .provisioned:
            overrides.billingMode = "PROVISIONED"
            overrides.provisionedThroughput = DynamoDBProvisionedThroughput(readCapacityUnits: readUnits, writeCapacityUnits: writeUnits)
        }
        // A restore to provisioned capacity names each global index it keeps, with its capacity.
        if keptGlobalIndexes.count < globalIndexes.count || (billing == .provisioned && !globalIndexes.isEmpty) {
            overrides.globalSecondaryIndexes = globalIndexes.filter { keptGlobalIndexes.contains($0.indexName) }.map { index in
                var kept = DynamoDBRestoreIndex(index)
                if billing == .provisioned, kept.provisionedThroughput == nil {
                    kept.provisionedThroughput = DynamoDBProvisionedThroughput(readCapacityUnits: readUnits, writeCapacityUnits: writeUnits)
                }
                return kept
            }
        }
        if keptLocalIndexes.count < localIndexes.count {
            overrides.localSecondaryIndexes = localIndexes.filter { keptLocalIndexes.contains($0.indexName) }.map(DynamoDBRestoreIndex.init)
        }
        switch encryption {
        case .source: break
        case .ownedByDynamoDB: overrides.encryption = .ownedByDynamoDB
        case .awsManagedKey: overrides.encryption = .awsManagedKey
        case .customerManagedKey: overrides.encryption = .customerManagedKey(keyID.trimmingCharacters(in: .whitespaces))
        }
        return overrides
    }

    var name: String { targetName.trimmingCharacters(in: .whitespaces) }

    func check() -> Bool {
        problem = nil
        if connection.session == nil {
            problem = "“\(connection.name)” isn’t connected."
        } else if connection.isReadOnly {
            problem = "“\(connection.name)” is read-only."
        } else if name.isEmpty {
            problem = "Name the new table."
        } else if let invalid = DynamoDBCopyState.nameProblem(name) {
            problem = invalid
        } else if connection.tables?.contains(name) == true {
            problem = "There’s already a table “\(name)”: a restore makes a new table."
        } else if !usesLatestTime, let window = window_, !window.contains(time) {
            problem = "Choose a time from \(DynamoDBBackupText.time(window.lowerBound)) to \(DynamoDBBackupText.time(window.upperBound))."
        } else if billing == .provisioned, readUnits < 1 || writeUnits < 1 {
            problem = "Provisioned capacity is at least 1 read and 1 write capacity unit."
        } else if encryption == .customerManagedKey, keyID.trimmingCharacters(in: .whitespaces).isEmpty {
            problem = "Give the AWS KMS key’s ID, ARN or alias."
        }
        return problem == nil
    }

    /// Starts the restore in Operations and closes the sheet. Nil when it can't run as chosen.
    @discardableResult
    func start() -> OperationsModel.Operation? {
        guard check(), let session = connection.session else { return nil }
        let name = name
        let overrides = overrides
        let source = source
        let time = usesLatestTime ? nil : time
        let sourceTable = sourceTable
        let backupDescription = backupDescription
        let connection = connection
        let sourceName = source.tableName
        let held = DynamoDBRestoreChecklistHolder()
        let waiter = DynamoDBStatusWaiter(client: session.client)
        let operation = app.operations.start("Restore \(name)", detail: "from " + sourceWords, symbol: "arrow.uturn.backward",
                                             connections: [connection.id], unit: .dynamoDBTables) { stop, progress in
            let started = ContinuousClock.now
            switch source {
            case .backup(let backup):
                _ = try await session.client.send(DynamoDBRestoreTableFromBackupRequest(targetTableName: name, backupARN: backup.backupARN, overrides: overrides))
            case .pointInTime(let table, _):
                _ = try await session.client.send(DynamoDBRestoreTableToPointInTimeRequest(sourceTableName: table, targetTableName: name,
                                                                                          restoreDateTime: time, overrides: overrides))
            }
            progress(TransferProgress(item: "Reading what the restore doesn’t carry"))
            var described = sourceTable
            if described == nil { described = try? await session.client.send(DynamoDBDescribeTableRequest(tableName: sourceName)) }
            let checklist = await DynamoDBRestoreChecklist.read(sourceTable: sourceName, table: described, backup: backupDescription,
                                                               client: session.client)
            await held.keep(checklist)
            progress(TransferProgress(item: "CREATING"))
            let ready = try await DynamoDBWaiting.until(stop) {
                try await waiter.tableReady(name) { status in progress(TransferProgress(item: status)) }
            }
            guard let ready else {
                return TransferReport(wasStopped: true, duration: ContinuousClock.now - started,
                                      notes: ["PuggleDB stopped waiting: DynamoDB carries on restoring “\(name)”."])
            }
            let items = ready.itemCount.map { $0 == 1 ? "1 item" : "\($0.formatted()) items" } ?? "its items"
            return TransferReport(documents: 1, duration: ContinuousClock.now - started, notes: ["“\(name)” is ACTIVE, with \(items)."])
        } finished: { [weak self] report in
            Task { await connection.listTables() }
            guard !report.wasStopped, let checklist = held.checklist else { return }
            DynamoDBRestoreChecklistSheet.show(checklist, table: name, source: sourceName, connection: connection, over: self?.window)
        }
        closer.close()
        return operation
    }
}

/// The checklist read while a restore runs, kept for when it's done.
@MainActor
final class DynamoDBRestoreChecklistHolder {
    private(set) var checklist: DynamoDBRestoreChecklist?

    func keep(_ checklist: DynamoDBRestoreChecklist) {
        self.checklist = checklist
    }
}

private struct DynamoDBRestoreView: View {
    @Bindable var state: DynamoDBRestoreState

    var body: some View {
        VStack(spacing: 0) {
            DynamoDBSheetHeader(title: state.recovery == nil ? "Restore Backup" : "Restore to a Point in Time",
                                subtitle: "\(state.connection.name) · \(state.connection.place)", color: state.connection.color)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    fromSection
                    capacitySection
                    if !state.globalIndexes.isEmpty || !state.localIndexes.isEmpty { indexesSection }
                    encryptionSection
                    DynamoDBSheetNote("The new table gets the source’s keys, indexes and items. Time to live, tags, streams, deletion protection, "
                        + "point-in-time recovery, auto scaling, policies and alarms aren’t restored: once the table is ACTIVE, PuggleDB shows "
                        + "what the source has, and sets again what you choose.")
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                DynamoDBSheetProblem(text: state.problem)
                Spacer()
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button("Restore") { state.start() }.keyboardShortcut(.defaultAction).disabled(state.isReading)
            }
            .padding(14)
        }
        .frame(minWidth: 520, minHeight: 480)
    }

    private var fromSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("From")
            switch state.source {
            case .backup(let backup):
                FieldRow("Backup") { Text(backup.backupName).font(.code(12)).textSelection(.enabled) }
                FieldRow("Of table") { Text(backup.tableName).font(.code(12)) }
                FieldRow("Made") { Text(DynamoDBBackupText.time(backup.creationDateTime)) }
            case .pointInTime(let table, _):
                FieldRow("Table") { Text(table).font(.code(12)) }
                Picker("Time", selection: $state.usesLatestTime) {
                    Text("The latest restorable time").tag(true)
                    Text("A time in the window").tag(false)
                }
                .pickerStyle(.radioGroup)
                if !state.usesLatestTime {
                    if let window = state.window_ {
                        DatePicker("At", selection: $state.time, in: window, displayedComponents: [.date, .hourAndMinute])
                            .fixedSize()
                        DynamoDBSheetNote("From \(DynamoDBBackupText.time(window.lowerBound)) to \(DynamoDBBackupText.time(window.upperBound)).")
                    } else {
                        DatePicker("At", selection: $state.time, displayedComponents: [.date, .hourAndMinute]).fixedSize()
                    }
                }
            }
            HStack(spacing: 8) {
                Text("New table").foregroundStyle(Theme.textSecondary)
                TextField("Name", text: $state.targetName).textFieldStyle(.roundedBorder).font(.code(12)).frame(maxWidth: 300)
                    .accessibilityLabel("New table’s name")
            }
        }
        .font(.db(12))
    }

    private var capacitySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Capacity")
            Picker("Capacity", selection: $state.billing) {
                Text("As the source (\(Self.billingWords(state.sourceBilling, state.sourceThroughput)))").tag(DynamoDBRestoreState.Billing.source)
                Text("On-demand").tag(DynamoDBRestoreState.Billing.onDemand)
                Text("Provisioned").tag(DynamoDBRestoreState.Billing.provisioned)
            }
            .labelsHidden()
            .fixedSize()
            if state.billing == .provisioned {
                HStack(spacing: 8) {
                    Text("Read").foregroundStyle(Theme.textSecondary)
                    TextField("Read", value: $state.readUnits, format: .number).textFieldStyle(.roundedBorder).frame(width: 70)
                        .accessibilityLabel("Read capacity units")
                    Text("Write").foregroundStyle(Theme.textSecondary)
                    TextField("Write", value: $state.writeUnits, format: .number).textFieldStyle(.roundedBorder).frame(width: 70)
                        .accessibilityLabel("Write capacity units")
                    Text("capacity units, for the table and each global index").foregroundStyle(Theme.textTertiary)
                }
            }
        }
        .font(.db(12))
    }

    private var indexesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle("Indexes")
            ForEach(state.globalIndexes, id: \.indexName) { index in
                Toggle(isOn: binding(index.indexName, in: \.keptGlobalIndexes)) {
                    Text(index.indexName).font(.code(12)) + Text("  global").foregroundStyle(Theme.textTertiary)
                }
            }
            ForEach(state.localIndexes, id: \.indexName) { index in
                Toggle(isOn: binding(index.indexName, in: \.keptLocalIndexes)) {
                    Text(index.indexName).font(.code(12)) + Text("  local").foregroundStyle(Theme.textTertiary)
                }
            }
            DynamoDBSheetNote("An index left out isn’t made on the new table.")
        }
        .toggleStyle(.checkbox)
        .font(.db(12))
    }

    private var encryptionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Encryption")
            Picker("Encryption", selection: $state.encryption) {
                Text("As the source").tag(DynamoDBRestoreState.Encryption.source)
                Text("Owned by Amazon DynamoDB").tag(DynamoDBRestoreState.Encryption.ownedByDynamoDB)
                Text("AWS managed key (aws/dynamodb)").tag(DynamoDBRestoreState.Encryption.awsManagedKey)
                Text("Customer managed key in AWS KMS").tag(DynamoDBRestoreState.Encryption.customerManagedKey)
            }
            .labelsHidden()
            .fixedSize()
            if state.encryption == .customerManagedKey {
                TextField("Key ID, ARN or alias", text: $state.keyID).textFieldStyle(.roundedBorder).font(.code(12)).frame(maxWidth: 380)
                    .accessibilityLabel("AWS KMS key")
            }
        }
        .font(.db(12))
    }

    private func binding(_ name: String, in path: ReferenceWritableKeyPath<DynamoDBRestoreState, Set<String>>) -> Binding<Bool> {
        Binding(get: { state[keyPath: path].contains(name) }, set: { kept in
            if kept { state[keyPath: path].insert(name) } else { state[keyPath: path].remove(name) }
        })
    }

    /// "on-demand", "provisioned, 5 read and 5 write", "reading…".
    static func billingWords(_ mode: String?, _ throughput: DynamoDBProvisionedThroughput?) -> String {
        if mode == "PAY_PER_REQUEST" { return "on-demand" }
        guard let throughput, throughput.readCapacityUnits > 0 else { return mode == nil ? "as it was" : "provisioned" }
        return "provisioned, \(throughput.readCapacityUnits) read and \(throughput.writeCapacityUnits) write"
    }
}

/// What a restore didn't carry, once the restored table is ACTIVE: each setting the source has, and a box beside the
/// ones PuggleDB can set on the new table (time to live, tags, the stream, deletion protection, point-in-time recovery,
/// table class, Contributor Insights), ticked when the source has them. Set Again sets those chosen, one at a time,
/// and shows how each went; the rest (auto scaling, policies, alarms, a Kinesis destination) say what to set up.
@MainActor
enum DynamoDBRestoreChecklistSheet {
    /// The sheet opened last, while it's there: for the self-test.
    static weak var shown: DynamoDBRestoreChecklistState?

    @discardableResult
    static func show(_ checklist: DynamoDBRestoreChecklist, table: String, source: String, connection: DynamoDBOpenConnection,
                     over window: NSWindow?) -> DynamoDBRestoreChecklistState {
        let closer = SheetCloser()
        let state = DynamoDBRestoreChecklistState(checklist: checklist, table: table, source: source, connection: connection, closer: closer)
        DynamoDBSheets.show(DynamoDBRestoreChecklistView(state: state), title: "After the Restore", size: NSSize(width: 620, height: 520),
                            closer: closer, over: window)
        shown = state
        return state
    }
}

@MainActor
@Observable
final class DynamoDBRestoreChecklistState {
    let checklist: DynamoDBRestoreChecklist
    /// The restored table.
    let table: String
    /// The table it was restored from.
    let source: String
    let connection: DynamoDBOpenConnection
    let closer: SheetCloser
    var chosen: Set<DynamoDBRestoreChecklist.Setting>
    /// How each setting set went: nil when it was set, else why not.
    private(set) var results: [DynamoDBRestoreChecklist.Setting: String?] = [:]
    private(set) var activity: String?
    private(set) var problem: String?
    /// Waits between status reads; the self-test shortens them.
    @ObservationIgnored var waitIntervals: [Duration]?

    init(checklist: DynamoDBRestoreChecklist, table: String, source: String, connection: DynamoDBOpenConnection, closer: SheetCloser) {
        self.checklist = checklist
        self.table = table
        self.source = source
        self.connection = connection
        self.closer = closer
        chosen = Set(checklist.entries.filter { $0.canReapply && $0.needsAttention }.map(\.setting))
    }

    var isApplying: Bool { activity != nil }

    /// Sets the settings chosen on the restored table, and shows how each went.
    func reapply() async {
        guard let session = connection.session, !chosen.isEmpty, !isApplying else { return }
        problem = nil
        activity = "Setting…"
        defer { activity = nil }
        var waiter = DynamoDBStatusWaiter(client: session.client)
        if let waitIntervals { waiter.intervals = waitIntervals }
        let done = await checklist.reapply(chosen, to: table, client: session.client, waiter: waiter) { [weak self] step in
            await MainActor.run { self?.activity = step }
        }
        results.merge(done) { _, new in new }
        chosen.subtract(done.compactMap { $0.value == nil ? $0.key : nil })
        let failed = done.values.compactMap { $0 }.count
        if failed > 0 { problem = failed == 1 ? "A setting wasn’t set." : "\(failed) settings weren’t set." }
        await connection.describe(table)
    }
}

private struct DynamoDBRestoreChecklistView: View {
    @Bindable var state: DynamoDBRestoreChecklistState

    var body: some View {
        VStack(spacing: 0) {
            DynamoDBSheetHeader(title: "“\(state.table)” is ready", subtitle: "restored from \(state.source)", color: state.connection.color)
            Text("A restore doesn’t carry these settings. Here’s what “\(state.source)” has; tick what PuggleDB should set on “\(state.table)”.")
                .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 18).padding(.bottom, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            List(state.checklist.entries) { entry in
                row(entry)
            }
            .listStyle(.inset)
            Divider()
            HStack {
                if let activity = state.activity {
                    ProgressView().controlSize(.small)
                    Text(activity).font(.db(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                } else {
                    DynamoDBSheetProblem(text: state.problem)
                }
                Spacer()
                Button("Done") { state.closer.close() }.keyboardShortcut(.cancelAction).disabled(state.isApplying)
                Button("Set Again") { Task { await state.reapply() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(state.chosen.isEmpty || state.isApplying || state.connection.isReadOnly)
            }
            .padding(14)
        }
        .frame(minWidth: 520, minHeight: 400)
    }

    private func row(_ entry: DynamoDBRestoreChecklist.Entry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if entry.canReapply {
                Toggle(entry.setting.title, isOn: Binding(get: { state.chosen.contains(entry.setting) }, set: { on in
                    if on { state.chosen.insert(entry.setting) } else { state.chosen.remove(entry.setting) }
                }))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(state.isApplying)
            } else {
                Image(systemName: entry.needsAttention ? "exclamationmark.circle" : "minus.circle")
                    .foregroundStyle(entry.needsAttention ? Theme.warning : Theme.textTertiary)
                    .frame(width: 16)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.setting.title).font(.db(12, .semibold))
                Text(entry.source).font(.db(11.5)).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let result = state.results[entry.setting] {
                    if let result {
                        Label(result, systemImage: "xmark.octagon.fill").font(.db(11)).foregroundStyle(Theme.danger).textSelection(.enabled)
                    } else {
                        Label("Set on “\(state.table)”.", systemImage: "checkmark.circle.fill").font(.db(11)).foregroundStyle(Theme.success)
                    }
                } else if !entry.canReapply, entry.needsAttention {
                    Text("Set this up again yourself.").font(.db(11)).foregroundStyle(Theme.textTertiary)
                }
            }
            Spacer()
        }
        .padding(.vertical, 3)
    }
}
