import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Backups tab (Table ▸ Backups, or the explorer's Backups row): a connection's backups, or one table's, as
/// ListBackups lists them (on demand, made when a table was deleted, and AWS Backup's), newest first, with what
/// DescribeBackup tells of the one selected. Back Up Table… makes one and waits until it's AVAILABLE; Restore… makes a
/// new table from one (`DynamoDBRestoreSheet`); Delete… deletes on-demand ones. For a table, the tab also shows its
/// point-in-time recovery: whether it's on, its recovery period and the window it can be restored to, with a switch,
/// and Restore to a Point in Time….
@MainActor
@Observable
final class DynamoDBBackupsTabModel: DynamoDBTabModel {
    let connection: DynamoDBOpenConnection
    /// The table whose backups it shows; nil for every table's.
    let table: String?
    @ObservationIgnored weak var hostWindow: NSWindow?
    private(set) var backups: [DynamoDBBackupSummary] = []
    var selection: Set<String> = []
    /// What DescribeBackup told of the backup selected.
    private(set) var details: DynamoDBBackupDescription?
    private(set) var recovery: DynamoDBContinuousBackups?
    private(set) var isLoading = false
    /// A backup being made, a deletion, a change to recovery: what it's doing, in a few words.
    private(set) var activity: String?
    private(set) var problem: String?
    /// What was done last, for the notice bar.
    private(set) var notice: String?
    /// The recovery period chosen for turning point-in-time recovery on.
    var recoveryDays = 35
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var detailsTask: Task<Void, Never>?
    @ObservationIgnored private var workTask: Task<Void, Never>?
    /// Waits between status reads; the self-test shortens them.
    @ObservationIgnored var waitIntervals: [Duration]?

    init(connection: DynamoDBOpenConnection, table: String?) {
        self.connection = connection
        self.table = table
    }

    /// The identity a connection's (or a table's) Backups tab opens under.
    static func identity(_ table: String?) -> String {
        "data.backups" + (table.map { "/" + $0 } ?? "")
    }

    var tabTitle: String { table.map { "Backups of \($0)" } ?? "Backups" }
    var tabSymbol: String { "archivebox" }
    var tableName: String? { table }

    func refresh() { load() }

    func close() {
        loadTask?.cancel()
        detailsTask?.cancel()
        workTask?.cancel()
    }

    func makeView(app: AppModel) -> AnyView { AnyView(DynamoDBBackupsView(model: self)) }

    var selectedBackup: DynamoDBBackupSummary? {
        selection.count == 1 ? backups.first { selection.contains($0.backupARN) } : nil
    }

    var waiter: DynamoDBStatusWaiter? {
        guard let client = connection.session?.client else { return nil }
        var waiter = DynamoDBStatusWaiter(client: client)
        if let waitIntervals { waiter.intervals = waitIntervals }
        return waiter
    }

    // MARK: Reading

    /// Lists the backups again (every page), newest first, and reads point-in-time recovery for a table.
    func load() {
        loadTask?.cancel()
        guard let session = connection.session else {
            problem = "“\(connection.name)” isn’t connected."
            return
        }
        isLoading = true
        problem = nil
        let table = table
        loadTask = Task {
            defer { isLoading = false }
            do {
                var listed: [DynamoDBBackupSummary] = []
                var start: String?
                repeat {
                    let page = try await session.client.send(DynamoDBListBackupsRequest(tableName: table, exclusiveStartBackupARN: start))
                    listed += page.backups
                    start = page.lastEvaluatedBackupARN
                } while start != nil && listed.count < 5000 && !Task.isCancelled
                guard !Task.isCancelled else { return }
                backups = listed.sorted { ($0.creationDateTime ?? .distantPast) > ($1.creationDateTime ?? .distantPast) }
                selection = selection.filter { arn in backups.contains { $0.backupARN == arn } }
                if let table {
                    recovery = try await session.client.send(DynamoDBDescribeContinuousBackupsRequest(tableName: table))
                    if let days = recovery?.recoveryPeriodInDays { recoveryDays = days }
                }
                readDetails()
            } catch is CancellationError {
                return
            } catch {
                if connection.noteFailure(error) { return }
                problem = OpenConnection.message(error)
            }
        }
    }

    /// Reads what DescribeBackup tells of the backup selected.
    func readDetails() {
        detailsTask?.cancel()
        guard let backup = selectedBackup, let session = connection.session else {
            details = nil
            return
        }
        detailsTask = Task {
            do {
                let described = try await session.client.send(DynamoDBDescribeBackupRequest(backupARN: backup.backupARN))
                guard !Task.isCancelled else { return }
                details = described
            } catch is CancellationError {
                return
            } catch {
                if connection.noteFailure(error) { return }
                details = nil
                problem = OpenConnection.message(error)
            }
        }
    }

    // MARK: Backing up

    /// Back Up Table…: asks for the backup's name (a dated one to begin with), makes it and waits until it's AVAILABLE.
    func backUp(_ tableName: String? = nil) {
        guard let tableName = tableName ?? table else { return }
        Task {
            guard let name = await askForText("Back up “\(tableName)”", "The backup’s name: 3 to 255 letters, digits, “_”, “-” and “.”.",
                                              value: DynamoDBBackupSummary.suggestedName(for: tableName), action: "Back Up", over: hostWindow) else { return }
            backUp(tableName, named: name.trimmingCharacters(in: .whitespaces))
        }
    }

    /// Makes a backup of `tableName` named `name`, and waits until it's AVAILABLE.
    func backUp(_ tableName: String, named name: String) {
        if let problem = DynamoDBBackupSummary.problem(withName: name) {
            self.problem = problem
            return
        }
        guard !connection.isReadOnly else {
            problem = "“\(connection.name)” is read-only: PuggleDB makes no backups on it."
            return
        }
        guard let session = connection.session, let waiter else { return }
        problem = nil
        activity = "Backing up “\(tableName)”…"
        workTask = Task {
            defer { activity = nil }
            do {
                let made = try await session.client.send(DynamoDBCreateBackupRequest(tableName: tableName, backupName: name))
                load()
                try await waiter.backupAvailable(made.backupARN) { status in
                    await MainActor.run { self.activity = status }
                }
                notice = "“\(name)” of “\(tableName)” is AVAILABLE."
                selection = [made.backupARN]
                load()
            } catch is CancellationError {
                return
            } catch {
                if connection.noteFailure(error) { return }
                problem = OpenConnection.message(error)
            }
        }
    }

    /// Save as Task…: a task that backs the table up each time it runs, keeping the last seven it made; the Tasks window
    /// sets when it runs.
    func saveBackupTask() {
        guard let table, let app = connection.workspace?.app else { return }
        let job = DynamoDBBackupTask(connectionID: connection.id, tableNames: [table], keepsLast: 7)
        app.tasks.saveNew(.dynamoDBBackup(job), suggestedName: "Back up \(table)", over: hostWindow)
    }

    // MARK: Deleting

    /// Delete…: the backups selected that can be deleted, once asked.
    func deleteSelected() {
        let chosen = backups.filter { selection.contains($0.backupARN) && $0.isDeletable }
        guard !chosen.isEmpty, let session = connection.session else { return }
        guard !connection.isReadOnly else {
            problem = "“\(connection.name)” is read-only."
            return
        }
        Task {
            let title = chosen.count == 1 ? "Delete the backup “\(chosen[0].backupName)”?" : "Delete \(chosen.count) backups?"
            guard await ask(title, "A deleted backup can’t be restored, or brought back.", action: "Delete", destructive: true, over: hostWindow) else { return }
            await delete(chosen, session: session)
        }
    }

    /// Deletes backups (DeleteBackup each), and lists them again.
    func delete(_ chosen: [DynamoDBBackupSummary], session: DynamoDBSession) async {
        activity = chosen.count == 1 ? "Deleting “\(chosen[0].backupName)”…" : "Deleting \(chosen.count) backups…"
        defer { activity = nil }
        var failures: [String] = []
        for backup in chosen {
            do {
                _ = try await session.client.send(DynamoDBDeleteBackupRequest(backupARN: backup.backupARN))
            } catch {
                if connection.noteFailure(error) { return }
                failures.append("“\(backup.backupName)”: \(OpenConnection.message(error))")
            }
        }
        problem = failures.isEmpty ? nil : failures.joined(separator: "\n")
        notice = failures.isEmpty ? (chosen.count == 1 ? "The backup was deleted." : "\(chosen.count) backups were deleted.") : nil
        selection = []
        load()
    }

    // MARK: Point-in-time recovery

    /// Turns point-in-time recovery on (with `recoveryDays`) or off, and waits until it says so.
    func setRecovery(_ enabled: Bool) {
        guard let table, let session = connection.session, let waiter else { return }
        guard !connection.isReadOnly else {
            problem = "“\(connection.name)” is read-only."
            return
        }
        problem = nil
        activity = enabled ? "Turning on point-in-time recovery…" : "Turning off point-in-time recovery…"
        let days = recoveryDays
        workTask = Task {
            defer { activity = nil }
            do {
                recovery = try await session.client.send(DynamoDBUpdateContinuousBackupsRequest(tableName: table, isEnabled: enabled,
                                                                                                recoveryPeriodInDays: enabled ? days : nil))
                recovery = try await waiter.pointInTimeRecovery(of: table, enabled: enabled)
                notice = enabled ? "Point-in-time recovery is on, for \(days) \(days == 1 ? "day" : "days")." : "Point-in-time recovery is off."
            } catch is CancellationError {
                return
            } catch {
                if connection.noteFailure(error) { return }
                problem = OpenConnection.message(error)
            }
        }
    }

    func dismissNotice() {
        notice = nil
        problem = nil
    }
}

/// The time a recovery window or a backup was made, as the tabs show it.
enum DynamoDBBackupText {
    static func time(_ date: Date?) -> String {
        date.map { $0.formatted(date: .abbreviated, time: .standard) } ?? "—"
    }

    static func size(_ bytes: Int?) -> String {
        bytes.map { Int64($0).fileSize } ?? "—"
    }

    /// "AVAILABLE", "CREATING", as DynamoDB says them, with a color.
    static func color(_ status: String) -> Color {
        switch status {
        case "AVAILABLE", "COMPLETED", "ENABLED", "ACTIVE": Theme.success
        case "DELETED", "FAILED", "CANCELLED", "DISABLED": Theme.danger
        default: Theme.textSecondary
        }
    }
}

private struct DynamoDBBackupsView: View {
    @Bindable var model: DynamoDBBackupsTabModel

    var body: some View {
        VStack(spacing: 0) {
            bar
            Divider()
            if let problem = model.problem {
                NoticeBar(text: problem) { model.dismissNotice() }
                Divider()
            } else if let notice = model.notice {
                NoticeBar(text: notice, isError: false) { model.dismissNotice() }
                Divider()
            }
            if model.table != nil {
                recoveryPanel
                Divider()
            }
            HSplitView {
                list.frame(minWidth: 420)
                detailsPane.frame(minWidth: 240, idealWidth: 300)
            }
        }
        .onAppear { if model.backups.isEmpty { model.load() } }
        .onChange(of: model.selection) { _, _ in model.readDetails() }
    }

    private var bar: some View {
        HStack(spacing: 6) {
            ColorDot(color: Theme.connectionColor(model.connection.color), size: 8)
            Text(model.connection.name).font(.db(12)).foregroundStyle(Theme.textSecondary)
            if let table = model.table {
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
                Text(table).font(.code(12, .semibold))
            }
            Text("Backups").font(.db(10.5, .semibold)).foregroundStyle(Theme.accentText).padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(Theme.accent.opacity(0.12)))
            if let activity = model.activity {
                ProgressView().controlSize(.small)
                Text(activity).font(.db(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            Spacer()
            if model.table != nil {
                BarButton(title: "Back Up…", symbol: "archivebox", help: "Make an on-demand backup of the table", isProminent: true,
                          isDisabled: model.connection.isReadOnly || model.activity != nil) { model.backUp() }
                BarButton(title: "Back Up on a Schedule…", symbol: "calendar.badge.clock",
                          help: "Save backing up the table as a task, to run on a schedule",
                          isDisabled: model.connection.isReadOnly) { model.saveBackupTask() }
            }
            BarButton(title: "Restore…", symbol: "arrow.uturn.backward", help: "Make a new table from the backup selected",
                      isDisabled: model.selectedBackup?.isAvailable != true || model.connection.isReadOnly) {
                if let backup = model.selectedBackup {
                    DynamoDBRestoreSheet.show(connection: model.connection, from: .backup(backup), over: model.hostWindow)
                }
            }
            BarButton(symbol: "trash", help: "Delete the backups selected",
                      isDisabled: model.selection.isEmpty || model.connection.isReadOnly || model.activity != nil) { model.deleteSelected() }
            BarButton(symbol: "arrow.clockwise", help: "List the backups again", isDisabled: model.isLoading) { model.load() }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Theme.bar)
    }

    @ViewBuilder private var recoveryPanel: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "clock.arrow.circlepath").font(.system(size: 18)).foregroundStyle(Theme.accent).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Point-in-time recovery").font(.db(12.5, .semibold))
                Text(recoveryWords).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if model.recovery?.isEnabled == true {
                Button("Restore to a Point in Time…") {
                    if let table = model.table, let recovery = model.recovery {
                        DynamoDBRestoreSheet.show(connection: model.connection, from: .pointInTime(table: table, recovery: recovery), over: model.hostWindow)
                    }
                }
                .disabled(model.connection.isReadOnly)
                Button("Turn Off") { model.setRecovery(false) }.disabled(model.connection.isReadOnly || model.activity != nil)
            } else {
                Picker("Recovery period", selection: $model.recoveryDays) {
                    ForEach(Array(DynamoDBContinuousBackups.recoveryPeriods), id: \.self) { days in Text(days == 1 ? "1 day" : "\(days) days").tag(days) }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Recovery period")
                Button("Turn On") { model.setRecovery(true) }.disabled(model.connection.isReadOnly || model.activity != nil || model.recovery == nil)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var recoveryWords: String {
        guard let recovery = model.recovery else { return model.isLoading ? "Reading…" : "Not read yet." }
        guard recovery.isEnabled else {
            return "Off (\(recovery.pointInTimeRecoveryStatus)). Turned on, the table can be restored to any second of its recovery period, up to about five minutes ago."
        }
        let days = recovery.recoveryPeriodInDays ?? 35
        return "On, for \(days) \(days == 1 ? "day" : "days"). The table can be restored to any second from "
            + DynamoDBBackupText.time(recovery.earliestRestorableDateTime) + " to " + DynamoDBBackupText.time(recovery.latestRestorableDateTime) + "."
    }

    private var list: some View {
        Group {
            if model.backups.isEmpty {
                EmptyStateView(symbol: "archivebox", title: model.isLoading ? "Reading Backups…" : "No Backups",
                               message: model.table == nil ? "Back up a table from its context menu, or from Table ▸ Back Up Table…."
                                   : "An on-demand backup keeps the table as it is now, until it’s deleted.")
            } else {
                Table(model.backups, selection: $model.selection) {
                    TableColumn("Name") { backup in Text(backup.backupName).font(.code(12)) }
                    TableColumn("Table") { backup in Text(backup.tableName).font(.code(12)) }
                    TableColumn("Made") { backup in Text(DynamoDBBackupText.time(backup.creationDateTime)) }
                    TableColumn("Status") { backup in Text(backup.backupStatus).foregroundStyle(DynamoDBBackupText.color(backup.backupStatus)) }
                        .width(min: 70, ideal: 90)
                    TableColumn("Type") { backup in Text(backup.type?.displayName ?? backup.backupType) }
                    TableColumn("Size") { backup in Text(DynamoDBBackupText.size(backup.sizeBytes)) }.width(min: 60, ideal: 80)
                }
                .font(.db(12))
            }
        }
    }

    private var detailsPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let details = model.details, let backup = model.selectedBackup, details.backup.backupARN == backup.backupARN {
                    Text(backup.backupName).font(.code(13, .semibold)).textSelection(.enabled)
                    fact("ARN", backup.backupARN)
                    fact("Table", backup.tableName)
                    fact("Made", DynamoDBBackupText.time(backup.creationDateTime))
                    if let expiry = backup.expiryDateTime { fact("Expires", DynamoDBBackupText.time(expiry)) }
                    fact("Items", details.itemCount.map { $0.formatted() } ?? "—")
                    fact("Size", DynamoDBBackupText.size(details.tableSizeBytes ?? backup.sizeBytes))
                    fact("Key", details.keySchema.map { $0.attributeName + ($0.keyType == .hash ? " (partition)" : " (sort)") }.joined(separator: ", "))
                    fact("Capacity", details.billingMode == "PAY_PER_REQUEST" ? "On-demand"
                        : details.provisionedThroughput.map { "Provisioned (\($0.readCapacityUnits) read, \($0.writeCapacityUnits) write)" } ?? "—")
                    fact("Indexes", (details.globalSecondaryIndexes.map(\.indexName) + details.localSecondaryIndexes.map(\.indexName)).joined(separator: ", "))
                    fact("Stream", details.streamViewType ?? "Off")
                    fact("Time to live", details.timeToLiveAttribute ?? "Off")
                    fact("Encryption", details.encryptionType ?? details.encryptionStatus ?? "Owned by DynamoDB")
                } else {
                    Text(model.selection.count > 1 ? "\(model.selection.count) backups selected." : "Select a backup to see what it holds.")
                        .font(.db(12)).foregroundStyle(Theme.textSecondary)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.surface)
    }

    private func fact(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.db(10.5, .semibold)).foregroundStyle(Theme.textTertiary)
            Text(value.isEmpty ? "—" : value).font(.db(12)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}
