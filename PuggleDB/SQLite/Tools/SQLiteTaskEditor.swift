import AppKit
import PuggleDBKit
import SwiftUI

/// The Tasks window's editor for a SQLite task (Edit…): a maintenance task's connection, databases and steps, or a
/// backup's connection, database, way of copying and file. Both are saved from a database's Maintenance tab (Save as
/// Task…).
@MainActor
@Observable
final class SQLiteTaskEditorState: Identifiable {
    enum Kind {
        case maintenance, backup
    }

    /// The editor being shown, for the self-test.
    static weak var shown: SQLiteTaskEditorState?

    let id = UUID()
    let task: TaskDefinition
    let model: TaskLibraryModel
    let kind: Kind
    /// The SQLite connections in the library.
    let connections: [RelationalTaskConnectionChoice]
    var connectionID: ConnectionProfile.ID
    @ObservationIgnored weak var window: NSWindow?

    // A maintenance task's.
    var everyDatabase = true
    /// The databases, separated by commas, when it isn't every one.
    var databases = ""
    var check: SQLiteMaintenance.Check?
    var checksForeignKeys = true
    var statistics: SQLiteMaintenanceTask.Statistics?
    var vacuums = false
    var checkpoint: SQLiteMaintenance.CheckpointMode?

    // A backup task's.
    var database = "main"
    var method = SQLiteBackup.Method.backup
    private(set) var destination: TaskLocation?
    /// The copy's name in its folder.
    var fileName = ""
    var datesFileNames = true
    var verifies = true
    /// A folder chosen again in this editor, which PuggleDB may reach until the editor closes.
    private var folder: URL?
    var locationProblem: String?

    init?(task: TaskDefinition, model: TaskLibraryModel) {
        self.task = task
        self.model = model
        connections = model.app.map { RelationalTaskConnectionChoice.all(in: $0).filter { $0.kind.windowKind == .sqlite } } ?? []
        switch task.job {
        case .sqliteMaintenance(let maintenance):
            kind = .maintenance
            connectionID = maintenance.connectionID
            everyDatabase = maintenance.schemas.isEmpty
            databases = maintenance.schemas.joined(separator: ", ")
            check = maintenance.check
            checksForeignKeys = maintenance.checksForeignKeys
            statistics = maintenance.statistics
            vacuums = maintenance.vacuums
            checkpoint = maintenance.checkpoint
        case .sqliteBackup(let backup):
            kind = .backup
            connectionID = backup.connectionID
            database = backup.schema
            method = backup.method
            destination = backup.destination
            fileName = backup.destination.fileName ?? backup.destination.name
            datesFileNames = backup.datesFileNames
            verifies = backup.verifies
        default:
            return nil
        }
    }

    /// Whether Edit… opens this editor for a task.
    static func isSQLite(_ job: TaskDefinition.Job) -> Bool {
        switch job {
        case .sqliteMaintenance, .sqliteBackup: true
        default: false
        }
    }

    /// The databases named, without repeats.
    var databaseNames: [String] {
        var seen: Set<String> = []
        return databases.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    private var trimmedFileName: String { fileName.trimmingCharacters(in: .whitespaces) }

    /// What's wrong with the task as edited, each a sentence.
    var problems: [String] {
        var list: [String] = []
        if !connections.contains(where: { $0.id == connectionID }) { list.append("Choose the connection the task runs on: its own was deleted.") }
        switch kind {
        case .maintenance:
            if check == nil, !checksForeignKeys, statistics == nil, !vacuums, checkpoint == nil {
                list.append("Choose what the task does: a check, statistics, VACUUM or a checkpoint.")
            }
            if !everyDatabase, databaseNames.isEmpty { list.append("Name the databases to maintain, or choose every database.") }
            if !everyDatabase, databaseNames.contains(where: { $0.lowercased() == "temp" }) {
                list.append("A task can’t maintain temp: it lasts only as long as the connection that made it.")
            }
        case .backup:
            let name = database.trimmingCharacters(in: .whitespaces)
            if name.isEmpty { list.append("Name the database to back up: main, or an attached database’s name.") }
            if name.lowercased() == "temp" { list.append("A task can’t back up temp: it lasts only as long as the connection that made it.") }
            if destination == nil && folder == nil { list.append("Choose the folder the copy is written to.") }
            if trimmedFileName.isEmpty || trimmedFileName.contains("/") { list.append("Give the copy a file name, without “/”.") }
        }
        return list
    }

    /// The task as edited, for its summary; nil for a backup whose folder isn't chosen yet.
    private var editedJob: TaskDefinition.Job? {
        switch kind {
        case .maintenance:
            return .sqliteMaintenance(SQLiteMaintenanceTask(connectionID: connectionID, schemas: everyDatabase ? [] : databaseNames, check: check,
                                                            checksForeignKeys: checksForeignKeys, statistics: statistics, vacuums: vacuums,
                                                            checkpoint: checkpoint))
        case .backup:
            guard let destination else { return nil }
            return .sqliteBackup(backup(to: destination))
        }
    }

    private func backup(to destination: TaskLocation) -> SQLiteBackupTask {
        SQLiteBackupTask(connectionID: connectionID, schema: database.trimmingCharacters(in: .whitespaces), method: method, destination: destination,
                         datesFileNames: datesFileNames, verifies: verifies)
    }

    /// What the task will do, as the Tasks window says it.
    var summary: String {
        editedJob.map { TaskDefinition(name: task.name, job: $0).summary } ?? "Choose the folder the copy is written to."
    }

    /// Where the copy goes, for showing: its folder's path and its name.
    var destinationPath: String {
        if let folder { return folder.appendingPathComponent(trimmedFileName).path }
        guard let destination else { return "No folder chosen" }
        return URL(fileURLWithPath: destination.path).deletingLastPathComponent().appendingPathComponent(trimmedFileName).path
    }

    /// Choose Folder…: the folder the copy is written to, chosen again.
    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose the folder the task writes “\(trimmedFileName.isEmpty ? "backup.sqlite" : trimmedFileName)” to."
        RelationalTransferSheet.run(panel, over: window) { [weak self] url in
            self?.folder = url
            self?.locationProblem = nil
        }
    }

    /// Saves the task as edited; false when it has problems, or its file can't be kept.
    func save() async -> Bool {
        guard problems.isEmpty else { return false }
        var changed = task
        switch kind {
        case .maintenance:
            guard let job = editedJob else { return false }
            changed.job = job
        case .backup:
            let name = trimmedFileName
            do {
                let location: TaskLocation
                if let folder {
                    location = try TaskLocation(url: folder.appendingPathComponent(name), isFolder: false, bookmarksFolder: true)
                } else if let destination, (destination.fileName ?? destination.name) != name {
                    location = try await Self.location(of: destination, renamed: name)
                } else if let destination {
                    location = destination
                } else {
                    return false
                }
                changed.job = .sqliteBackup(backup(to: location))
            } catch {
                locationProblem = OpenConnection.message(error)
                return false
            }
        }
        model.save(changed)
        return true
    }

    /// A file kept by its folder, under another name in that folder.
    nonisolated private static func location(of destination: TaskLocation, renamed name: String) async throws -> TaskLocation {
        try await destination.withAccess { file in
            try TaskLocation(url: file.deletingLastPathComponent().appendingPathComponent(name), isFolder: false, bookmarksFolder: true)
        }
    }
}

/// The SQLite task editor's sheet.
struct SQLiteTaskEditor: View {
    @Bindable var state: SQLiteTaskEditorState
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(state.kind == .maintenance ? "SQLite Maintenance" : "SQLite Backup").font(.db(15, .bold)).padding([.horizontal, .top], 18)
                .padding(.bottom, 4)
            Text("“\(state.task.name)”").font(.db(12)).foregroundStyle(Theme.textSecondary).padding(.horizontal, 18)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    FormRow(label: "Connection:") {
                        Picker("Connection", selection: $state.connectionID) {
                            if !state.connections.contains(where: { $0.id == state.connectionID }) { Text("A deleted connection").tag(state.connectionID) }
                            ForEach(state.connections) { choice in Text(choice.title).tag(choice.id) }
                        }
                        .labelsHidden().fixedSize()
                    }
                    switch state.kind {
                    case .maintenance: maintenance
                    case .backup: backup
                    }
                    Label(state.summary, systemImage: "info.circle").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    ForEach(state.problems, id: \.self) { problem in RelationalTransferProblem(text: problem) }
                    RelationalTransferProblem(text: state.locationProblem)
                    Text("Tasks run while PuggleDB is open, on the connection as it’s open in a window, or opening it for the run alone.")
                        .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(.checkbox)
                .font(.db(12))
                .padding(18)
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Save") { Task { if await state.save() { close() } } }.keyboardShortcut(.defaultAction).disabled(!state.problems.isEmpty)
            }
            .padding(14)
        }
        .frame(width: 560, height: state.kind == .maintenance ? 520 : 460)
        .background(SQLiteTaskEditorWindowReader { state.window = $0 })
        .onAppear { SQLiteTaskEditorState.shown = state }
        .onDisappear { if SQLiteTaskEditorState.shown === state { SQLiteTaskEditorState.shown = nil } }
    }

    @ViewBuilder private var maintenance: some View {
        FormRow(label: "Databases:") {
            VStack(alignment: .leading, spacing: 4) {
                Picker("Databases", selection: $state.everyDatabase) {
                    Text("main and every attached database").tag(true)
                    Text("These:").tag(false)
                }
                .labelsHidden().pickerStyle(.radioGroup)
                TextField("main, archive", text: $state.databases).textFieldStyle(.roundedBorder).disabled(state.everyDatabase)
            }
        }
        FormRow(label: "Check:") {
            Picker("Check", selection: $state.check) {
                Text("None").tag(SQLiteMaintenance.Check?.none)
                Text("Integrity check: every page and index (slow on a big database)").tag(SQLiteMaintenance.Check?.some(.integrity))
                Text("Quick check: quicker, without checking indexes against their tables").tag(SQLiteMaintenance.Check?.some(.quick))
            }
            .labelsHidden().fixedSize()
        }
        FormRow(label: "") {
            Toggle("Check foreign keys, each row whose parent is missing an issue", isOn: $state.checksForeignKeys)
        }
        FormRow(label: "Statistics:") {
            Picker("Statistics", selection: $state.statistics) {
                Text("Leave them").tag(SQLiteMaintenanceTask.Statistics?.none)
                Text("Optimize: analyze tables whose statistics are out of date").tag(SQLiteMaintenanceTask.Statistics?.some(.optimize))
                Text("ANALYZE: every table and index again").tag(SQLiteMaintenanceTask.Statistics?.some(.analyze))
            }
            .labelsHidden().fixedSize()
        }
        FormRow(label: "") {
            Toggle("Compact the file (VACUUM), while nothing else uses it", isOn: $state.vacuums)
        }
        FormRow(label: "Checkpoint:") {
            Picker("Checkpoint", selection: $state.checkpoint) {
                Text("None").tag(SQLiteMaintenance.CheckpointMode?.none)
                ForEach(SQLiteMaintenance.CheckpointMode.allCases) { mode in Text(mode.rawValue).tag(SQLiteMaintenance.CheckpointMode?.some(mode)) }
            }
            .labelsHidden().fixedSize()
        }
        Text("A checkpoint copies the write-ahead log into the database; databases not in WAL mode skip it. Damage a check finds fails the run.")
            .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var backup: some View {
        FormRow(label: "Database:") {
            TextField("main", text: $state.database).textFieldStyle(.roundedBorder).frame(width: 180)
        }
        FormRow(label: "Copy with:") {
            Picker("Copy with", selection: $state.method) {
                ForEach(SQLiteBackup.Method.allCases) { Text($0.displayName).tag($0) }
            }
            .labelsHidden().pickerStyle(.segmented).fixedSize()
        }
        FormRow(label: "File name:") {
            TextField("backup.sqlite", text: $state.fileName).textFieldStyle(.roundedBorder).frame(width: 260)
        }
        FormRow(label: "Folder:") {
            VStack(alignment: .leading, spacing: 4) {
                Text(state.destinationPath).font(.db(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(2).truncationMode(.middle)
                Button("Choose Folder…") { state.chooseFolder() }
            }
        }
        FormRow(label: "") {
            VStack(alignment: .leading, spacing: 6) {
                Toggle("A file for each run, its name ending with the run’s date and time", isOn: $state.datesFileNames)
                Toggle("Check the copy once it’s written (quick check)", isOn: $state.verifies)
            }
        }
    }
}

/// Hands the editor's window to `found` once the view is in one, for the open panel shown as a sheet over it.
private struct SQLiteTaskEditorWindowReader: NSViewRepresentable {
    let found: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { if let window = view.window { found(window) } }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

extension TasksWindowState {
    /// Whether the selected task is a SQLite maintenance or backup task, which Edit… changes.
    var selectedIsSQLite: Bool {
        selected.map { SQLiteTaskEditorState.isSQLite($0.job) } ?? false
    }

    /// Edit…: the selected SQLite maintenance or backup task.
    func editSQLiteTask() {
        guard let task = selected, let editor = SQLiteTaskEditorState(task: task, model: model) else { return }
        editingSQLite = editor
    }
}
