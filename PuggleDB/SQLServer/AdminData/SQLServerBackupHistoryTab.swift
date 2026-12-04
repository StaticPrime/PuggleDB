import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Backup History tab of a database (Connection ▸ Backup History): its backups from msdb, newest first, each with
/// the files it was written to, and the restores made into it; on Azure SQL Database, its automatic backups. A backup
/// can be restored from (to its end), and old history forgotten. Times are the server's.
@Observable
final class SQLServerBackupHistoryTabModel: RelationalDatabaseTabModel {
    enum Pane: String, CaseIterable, Identifiable {
        case backups = "Backups"
        case restores = "Restores"
        var id: Self { self }
    }

    /// The tab's identity for a database.
    static func identity(_ database: String) -> String { "sqlserver.backups:" + database }

    let connection: RelationalOpenConnection
    let database: String
    @ObservationIgnored weak var hostWindow: NSWindow?
    @ObservationIgnored weak var controller: SQLServerWindowController?
    var pane: Pane = .backups
    private(set) var backups: [SQLServerBackupSet] = []
    private(set) var restores: [SQLServerRestoreHistoryEntry] = []
    private(set) var lastBackups: SQLServerLastBackups?
    private(set) var clock: SQLServerServerClock?
    var selectedBackup: String?
    var selectedRestore: Int?
    var search = ""
    /// The columns the lists are sorted by, the first first; none keeps the server's order.
    var backupOrder: [KeyPathComparator<SQLServerBackupSet>] = []
    var restoreOrder: [KeyPathComparator<SQLServerRestoreHistoryEntry>] = []
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    var notice: (text: String, isError: Bool)?
    @ObservationIgnored private var loadCount = 0

    init(connection: RelationalOpenConnection, database: String, controller: SQLServerWindowController?) {
        self.connection = connection
        self.database = database
        self.controller = controller
    }

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { "Backup History" }
    var tabSymbol: String { "clock.arrow.circlepath" }
    var tabIdentity: String? { Self.identity(database) }

    /// Azure SQL Database: automatic backups, read-only.
    var isAzure: Bool { connection.isAzureSQLDatabase }

    var zone: TimeZone { clock?.timeZone ?? .current }

    func refresh() { load() }

    func close() {}

    func makeView(app: AppModel) -> AnyView { AnyView(SQLServerBackupHistoryView(model: self)) }

    /// Reads the database's backups, its restores and when it was last backed up.
    func load() {
        guard let session = connection.sqlServerSession else { return }
        isLoading = true
        loadCount += 1
        let count = loadCount
        let database = database
        let azure = isAzure
        Task {
            defer {
                if count == loadCount {
                    isLoading = false
                    hasLoaded = true
                }
            }
            do {
                let clock = try await SQLServerServerClock.read(session: session)
                let backups = try await SQLServerBackupHistory.backups(of: database, clock: clock, session: session)
                let restores = azure ? [] : ((try? await SQLServerBackupHistory.restores(of: database, clock: clock, session: session)) ?? [])
                let last = try? await SQLServerBackupHistory.lastBackups(clock: clock, session: session)
                    .first { connection.isSameDatabase($0.database, database) }
                guard count == loadCount else { return }
                self.clock = clock
                connection.adminData.clock = clock
                self.backups = backups
                self.restores = restores
                lastBackups = last
                if selectedBackup == nil || !backups.contains(where: { $0.id == selectedBackup }) { selectedBackup = backups.first?.id }
            } catch {
                guard count == loadCount else { return }
                if connection.noteFailure(error) { return }
                notice = (SQLServerDataText.message(error), true)
            }
        }
    }

    /// Reads every open Backup History tab of `database` on the connection again (after a backup or a restore).
    static func refreshOpen(on connection: RelationalOpenConnection, database: String) {
        guard let workspace = connection.workspace else { return }
        for tab in workspace.tabs where tab.connection === connection {
            guard let model = tab.model as? SQLServerBackupHistoryTabModel, connection.isSameDatabase(model.database, database) else { continue }
            model.load()
        }
    }

    // MARK: What's shown

    var shownBackups: [SQLServerBackupSet] {
        let text = search.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return backups.sorted(using: backupOrder) }
        return backups.filter { set in
            set.type.displayName.localizedCaseInsensitiveContains(text) || (set.name ?? "").localizedCaseInsensitiveContains(text)
                || set.devices.contains { $0.path.localizedCaseInsensitiveContains(text) } || (set.userName ?? "").localizedCaseInsensitiveContains(text)
        }
        .sorted(using: backupOrder)
    }

    var shownRestores: [SQLServerRestoreHistoryEntry] {
        let text = search.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return restores.sorted(using: restoreOrder) }
        return restores.filter { entry in
            (entry.sourceDatabase ?? "").localizedCaseInsensitiveContains(text) || entry.devices.contains { $0.localizedCaseInsensitiveContains(text) }
                || (entry.userName ?? "").localizedCaseInsensitiveContains(text)
        }
        .sorted(using: restoreOrder)
    }

    var selected: SQLServerBackupSet? { backups.first { $0.id == selectedBackup } }

    /// When the database was last backed up, in a line.
    var lastBackupsText: String {
        guard let lastBackups else { return "" }
        var parts: [String] = []
        parts.append("Last full: " + (lastBackups.lastFull.map { SQLServerDataTime.short($0, in: zone) } ?? "never"))
        if let differential = lastBackups.lastDifferential { parts.append("differential: " + SQLServerDataTime.short(differential, in: zone)) }
        if lastBackups.recoveryModel?.uppercased() != "SIMPLE" {
            parts.append("log: " + (lastBackups.lastLog.map { SQLServerDataTime.short($0, in: zone) } ?? "never"))
        }
        return parts.joined(separator: ", ")
    }

    // MARK: Commands

    /// Restore…: the Restore sheet on this database's history, restoring to the selected backup's end.
    func restoreFromSelected() {
        guard !isAzure, let set = selected else { return }
        SQLServerRestoreSheetModel.present(connection: connection, database: database, point: set.finished, controller: controller)
    }

    /// Forget History ▸: msdb's records of backups and restores older than a number of days (or of this database), with
    /// a review of the procedure call. The backup files stay where they are.
    func forgetHistory(olderThanDays days: Int?) {
        guard !isAzure, let clock = clock ?? connection.adminData.clock else { return }
        let sql: String
        let title: String
        if let days {
            let date = clock.now.addingTimeInterval(-Double(days) * 86_400)
            sql = SQLServerBackupHistory.deleteHistorySQL(olderThan: date, clock: clock)
            title = "Forget the server’s backup history older than \(days) days?"
        } else {
            sql = SQLServerBackupHistory.deleteHistorySQL(of: database)
            title = "Forget every backup and restore of “\(database)”?"
        }
        SQLServerDataReview.present(title: title, message: "msdb forgets the records, for every database when it’s by age; the backup files stay where they are.",
                                    action: "Forget", destructive: true, connection: connection, database: "msdb", risk: .delete, over: hostWindow,
                                    build: { _ in [sql] }, perform: { [weak self] _ in
                                        guard let session = self?.connection.sqlServerSession else { return }
                                        _ = try await session.execute(sql, in: "msdb")
                                    }, done: { [weak self] in
                                        self?.notice = ("The history was forgotten.", false)
                                        self?.load()
                                    })
    }

    /// The selected backup's files, copied as paths.
    func copyFiles() {
        guard let set = selected else { return }
        SQLServerDataText.copy(set.devices.map(\.path).joined(separator: "\n"))
    }
}

// MARK: The tab

struct SQLServerBackupHistoryView: View {
    @Bindable var model: SQLServerBackupHistoryTabModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: SQLServerDataConnectionDisplay(model.connection), database: model.database, tool: "Backup History") {
                if !model.isAzure {
                    BarButton(title: "Restore…", symbol: "arrow.uturn.backward.circle", help: "Restore the database to the selected backup’s end",
                              isDisabled: model.selected == nil || model.connection.isReadOnly) { model.restoreFromSelected() }
                    Menu {
                        Button("Older Than 30 Days…") { model.forgetHistory(olderThanDays: 30) }
                        Button("Older Than 90 Days…") { model.forgetHistory(olderThanDays: 90) }
                        Button("Older Than a Year…") { model.forgetHistory(olderThanDays: 365) }
                        Divider()
                        Button("Every Record of “\(model.database)”…") { model.forgetHistory(olderThanDays: nil) }
                    } label: {
                        Label("Forget History", systemImage: "trash")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .disabled(model.connection.isReadOnly)
                    .help("Forget msdb’s records of old backups and restores")
                    BarDivider()
                }
                BarButton(symbol: "arrow.clockwise", help: "Read the history again") { model.load() }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if model.isAzure, let server = model.connection.sqlServerInfo, let reason = SQLServerBackup.unavailableReason(server: server) {
                NoticeBar(text: reason, isError: false)
                Divider()
            }
            RelationalToolFilterBar {
                if !model.isAzure {
                    Picker("Show", selection: $model.pane) {
                        ForEach(SQLServerBackupHistoryTabModel.Pane.allCases) { pane in Text(pane.rawValue).tag(pane) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                Spacer()
                RelationalSearchField(text: $model.search, placeholder: model.pane == .backups ? "Search backups" : "Search restores")
            }
            Divider()
            if model.pane == .backups || model.isAzure {
                VSplitView {
                    backupTable.frame(minHeight: 160, idealHeight: 320)
                    SQLServerBackupDetail(model: model).frame(minHeight: 120, idealHeight: 170)
                }
            } else {
                restoreTable
            }
            Divider()
            RelationalStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text(model.pane == .backups || model.isAzure ? SQLServerDataCount.count(model.backups.count, "backup") : SQLServerDataCount.count(model.restores.count, "restore"))
                Text(model.lastBackupsText).foregroundStyle(Theme.textTertiary).lineLimit(1)
                Spacer()
                Text(SQLServerDataTime.zoneNote(model.clock)).foregroundStyle(Theme.textTertiary)
            }
        }
        .background(Theme.surface)
        .onAppear { if !model.hasLoaded && !model.isLoading { model.load() } }
    }

    private var backupTable: some View {
        Table(model.shownBackups, selection: $model.selectedBackup, sortOrder: $model.backupOrder) {
            TableColumn("Type", value: \.typeText) { set in
                HStack(spacing: 5) {
                    Image(systemName: Self.symbol(set.type)).foregroundStyle(Theme.accent).frame(width: 14)
                    Text(set.type.displayName)
                    if set.isCopyOnly { RelationalBadge(text: "Copy-only", color: Theme.textSecondary) }
                    if set.isDamaged { RelationalBadge(text: "Damaged", color: Theme.danger) }
                    if set.isEncrypted { RelationalBadge(text: "Encrypted", color: Theme.textSecondary, symbol: "lock.fill") }
                    if set.isInRetention == false { RelationalBadge(text: "Expired", color: Theme.textSecondary) }
                }
            }
            .width(min: 110, ideal: 180)
            TableColumn("Finished", value: \.finishedOrNever) { set in Text(SQLServerDataTime.full(set.finished, in: model.zone)) }
                .width(min: 110, ideal: 150)
            TableColumn("Took", value: \.tookOrNone) { set in
                Text(set.started.flatMap { start in set.finished.map { SQLServerDataTime.duration(Int($0.timeIntervalSince(start).rounded())) } } ?? "")
                    .monospacedDigit().foregroundStyle(Theme.textSecondary)
            }
            .width(min: 40, ideal: 60)
            TableColumn("Size", value: \.writtenSizeOrNone) { set in
                Text(SQLServerDataText.size(set.compressedSize ?? set.size)).monospacedDigit()
                    .help(set.compressedSize.map { "\(SQLServerDataText.size($0)) written, \(SQLServerDataText.size(set.size)) backed up" } ?? "")
            }
            .width(min: 50, ideal: 70)
            TableColumn("File", value: \.fileText) { set in
                Text(set.devices.map { SQLServerServerPath.lastComponent($0.path) }.joined(separator: ", "))
                    .font(.code(11)).lineLimit(1).truncationMode(.middle).help(set.devices.map(\.path).joined(separator: "\n"))
            }
            .width(min: 120, ideal: 220)
            TableColumn("Name", value: \.nameText) { set in Text(set.name ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 80, ideal: 150)
            TableColumn("User", value: \.userText) { set in Text(set.userName ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 50, ideal: 80)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first, model.backups.contains(where: { $0.id == id }) {
                if !model.isAzure {
                    Button("Restore to This Backup’s End…") { model.selectedBackup = id; model.restoreFromSelected() }
                        .disabled(model.connection.isReadOnly)
                }
                Button("Copy File Paths") { model.selectedBackup = id; model.copyFiles() }
            }
        } primaryAction: { ids in
            if let id = ids.first, !model.isAzure, !model.connection.isReadOnly {
                model.selectedBackup = id
                model.restoreFromSelected()
            }
        }
        .overlay {
            if model.shownBackups.isEmpty, model.hasLoaded, !model.isLoading {
                EmptyStateView(symbol: "clock.arrow.circlepath", title: model.search.isEmpty ? "No Backups" : "No Matches",
                               message: model.search.isEmpty ? "msdb has no record of a backup of “\(model.database)”." : "No backup has “\(model.search)” in it.")
            }
        }
    }

    private var restoreTable: some View {
        Table(model.shownRestores, selection: $model.selectedRestore, sortOrder: $model.restoreOrder) {
            TableColumn("Restored", value: \.dateOrNever) { entry in Text(SQLServerDataTime.full(entry.date, in: model.zone)) }
                .width(min: 110, ideal: 150)
            TableColumn("What", value: \.whatText) { entry in
                Text(entry.backupType?.displayName ?? Self.restoreKind(entry.kind))
            }
            .width(min: 60, ideal: 90)
            TableColumn("From", value: \.fromText) { entry in
                Text([entry.sourceDatabase, entry.sourceServer.map { "on " + $0 }].compactMap { $0 }.joined(separator: " ")).foregroundStyle(Theme.textSecondary)
            }
            .width(min: 90, ideal: 160)
            TableColumn("Backup Finished", value: \.backupFinishedOrNever) { entry in Text(SQLServerDataTime.full(entry.backupFinished, in: model.zone)).foregroundStyle(Theme.textSecondary) }
                .width(min: 100, ideal: 150)
            TableColumn("How", value: \.howText) { entry in
                Text([entry.replaced ? "Replaced" : nil, entry.recovered ? "Recovered" : "Left restoring",
                      entry.stopAt.map { "stopped at " + SQLServerDataTime.short($0, in: model.zone) }].compactMap { $0 }.joined(separator: ", "))
                    .foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            .width(min: 100, ideal: 180)
            TableColumn("File", value: \.fileText) { entry in
                Text(entry.devices.map(SQLServerServerPath.lastComponent).joined(separator: ", ")).font(.code(11)).lineLimit(1).truncationMode(.middle)
                    .help(entry.devices.joined(separator: "\n"))
            }
            .width(min: 100, ideal: 200)
            TableColumn("User", value: \.userText) { entry in Text(entry.userName ?? "").foregroundStyle(Theme.textSecondary) }
                .width(min: 50, ideal: 80)
        }
        .font(.db(12))
        .overlay {
            if model.shownRestores.isEmpty, model.hasLoaded, !model.isLoading {
                EmptyStateView(symbol: "arrow.uturn.backward.circle", title: "No Restores", message: "msdb has no record of a restore into “\(model.database)”.")
            }
        }
    }

    static func symbol(_ type: SQLServerBackupSetType) -> String {
        switch type {
        case .full: "shippingbox.fill"
        case .differential: "shippingbox"
        case .log: "doc.text"
        default: "doc.on.doc"
        }
    }

    static func restoreKind(_ kind: SQLServerRestoreHistoryEntry.Kind?) -> String {
        switch kind {
        case .database?: "Database"
        case .file?: "File"
        case .fileGroup?: "Filegroup"
        case .differential?: "Differential"
        case .log?: "Log"
        case .verifyOnly?: "Verify only"
        case nil: ""
        }
    }
}

/// The selected backup's facts: its files, its place in the log, where it came from and how it was written.
private struct SQLServerBackupDetail: View {
    let model: SQLServerBackupHistoryTabModel

    var body: some View {
        if let set = model.selected {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 18) {
                        SQLServerDataFact("Started", SQLServerDataTime.full(set.started, in: model.zone))
                        SQLServerDataFact("Finished", SQLServerDataTime.full(set.finished, in: model.zone))
                        SQLServerDataFact("Backed up", SQLServerDataText.size(set.size))
                        SQLServerDataFact("Written", SQLServerDataText.size(set.compressedSize))
                        SQLServerDataFact("Recovery model", set.recoveryModel?.capitalized ?? "")
                        SQLServerDataFact("Expires", set.expires.map { SQLServerDataTime.full($0, in: model.zone) } ?? (model.isAzure ? "" : "Never"))
                        Spacer()
                    }
                    HStack(alignment: .top, spacing: 18) {
                        SQLServerDataFact("Server", [set.serverName, set.machineName.isEmpty || set.machineName == set.serverName ? nil : "(\(set.machineName))"]
                            .compactMap { $0 }.joined(separator: " "))
                        SQLServerDataFact("Version", set.softwareVersion ?? "")
                        SQLServerDataFact("Compatibility", set.compatibilityLevel.map(String.init) ?? "")
                        SQLServerDataFact("Checksums", set.hasChecksums ? "Yes" : "No")
                        SQLServerDataFact("Position", "\(set.position)")
                        SQLServerDataFact("First LSN", set.firstLSN?.digits ?? "")
                        SQLServerDataFact("Last LSN", set.lastLSN?.digits ?? "")
                        Spacer()
                    }
                    if !set.devices.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(set.familyCount > 1 ? "Files (striped: every one is needed)" : "File").font(.db(10.5)).foregroundStyle(Theme.textTertiary)
                            ForEach(set.devices, id: \.path) { device in
                                Text(device.path).font(.code(11.5)).textSelection(.enabled)
                            }
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            EmptyStateView(symbol: "shippingbox", title: "Select a Backup", message: "Its files, its place in the log and how it was written show here.")
        }
    }
}

// MARK: What the columns sort by

/// What the lists' columns show, which a click on their header sorts by, blanks first; How sorts by its words.
fileprivate extension SQLServerBackupSet {
    var typeText: String { type.displayName }
    var finishedOrNever: Date { finished ?? .distantPast }
    var tookOrNone: Int { started.flatMap { start in finished.map { Int($0.timeIntervalSince(start).rounded()) } } ?? -1 }
    var writtenSizeOrNone: Int64 { compressedSize ?? size ?? -1 }
    var fileText: String { devices.map { SQLServerServerPath.lastComponent($0.path) }.joined(separator: ", ") }
    var nameText: String { name ?? "" }
    var userText: String { userName ?? "" }
}

fileprivate extension SQLServerRestoreHistoryEntry {
    var dateOrNever: Date { date ?? .distantPast }
    var whatText: String { backupType?.displayName ?? SQLServerBackupHistoryView.restoreKind(kind) }
    var fromText: String { [sourceDatabase, sourceServer.map { "on " + $0 }].compactMap { $0 }.joined(separator: " ") }
    var backupFinishedOrNever: Date { backupFinished ?? .distantPast }
    var howText: String {
        [replaced ? "Replaced" : nil, recovered ? "Recovered" : "Left restoring", stopAt == nil ? nil : "stopped at"].compactMap { $0 }.joined(separator: ", ")
    }
    var fileText: String { devices.map(SQLServerServerPath.lastComponent).joined(separator: ", ") }
    var userText: String { userName ?? "" }
}
