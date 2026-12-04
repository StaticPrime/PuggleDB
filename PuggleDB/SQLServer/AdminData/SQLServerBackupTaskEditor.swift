import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Tasks window's editor for a SQL Server backup or restore task (Edit…): a backup's database, kind, folder on the
/// server and dated file name, and how it's written; a restore's backup files on the server, the database it restores
/// into, the point it stops at and what happens afterwards (a test restore can check the database and drop it). Paths
/// are the server's; with the connection open in a window, folders and files can be chosen from the server. A task can
/// be scheduled on the server from here too.
@MainActor
@Observable
final class SQLServerBackupTaskEditorState: Identifiable {
    enum Kind {
        case backup
        case restore
    }

    let id = UUID()
    let task: TaskDefinition
    let model: TaskLibraryModel
    let kind: Kind
    /// The library's SQL Server and Azure SQL Database connections.
    let connections: [RelationalTaskConnectionChoice]
    var connectionID: ConnectionProfile.ID
    // A backup
    var database = ""
    var backupKind: SQLServerBackupTask.Kind = .full
    var folder = ""
    var fileNameTemplate = ""
    var copyOnly = false
    var compression: SQLServerBackupTask.Compression = .serverDefault
    var checksum = true
    var verify = true
    var overwrites = false
    var keepsForDays = false
    var retainDays = 14
    // A restore
    var backupFiles: [String] = []
    var selectedFile: String?
    var typedFile = ""
    var targetDatabase = ""
    var replaces = false
    var recovery: SQLServerRestoreTask.Recovery = .recovery
    var standbyFile = ""
    var closesConnections = true
    var stopsAtTime = false
    var stopAt = Date()
    var relocatesFiles = true
    var checksIntegrity = false
    var dropsAfterwards = false
    private var fileMoves: [SQLServerRestoreTask.FileMove] = []
    private(set) var problem: String?
    @ObservationIgnored weak var window: NSWindow?

    /// An editor for a SQL Server backup or restore task; nil for any other task.
    init?(task: TaskDefinition, model: TaskLibraryModel) {
        self.task = task
        self.model = model
        connections = (model.app.map { RelationalTaskConnectionChoice.all(in: $0) } ?? []).filter { $0.kind.windowKind == .sqlServer }
        switch task.job {
        case .sqlServerBackup(let backup):
            kind = .backup
            connectionID = backup.connectionID
            database = backup.database
            backupKind = backup.kind
            folder = backup.folder
            fileNameTemplate = backup.fileNameTemplate
            copyOnly = backup.copyOnly
            compression = backup.compression
            checksum = backup.checksum
            verify = backup.verify
            overwrites = backup.overwrites
            keepsForDays = backup.retainDays != nil
            retainDays = backup.retainDays ?? 14
        case .sqlServerRestore(let restore):
            kind = .restore
            connectionID = restore.connectionID
            backupFiles = restore.backupFiles
            targetDatabase = restore.targetDatabase
            replaces = restore.replaces
            recovery = restore.recovery
            standbyFile = restore.standbyFile ?? ""
            closesConnections = restore.closesConnections
            stopsAtTime = restore.stopAt != nil
            stopAt = restore.stopAt ?? Date()
            relocatesFiles = restore.relocatesFiles
            checksIntegrity = restore.checksIntegrity
            dropsAfterwards = restore.dropsAfterwards
            fileMoves = restore.fileMoves
        default:
            return nil
        }
    }

    /// Whether a job is a SQL Server backup or restore.
    static func isSQLServerBackup(_ job: TaskDefinition.Job) -> Bool {
        switch job {
        case .sqlServerBackup, .sqlServerRestore: true
        default: false
        }
    }

    var title: String { kind == .backup ? "Edit the Backup" : "Edit the Restore" }

    /// The task's connection, when it's open in a window (folders and files can then be chosen from the server).
    var openConnection: RelationalOpenConnection? {
        guard let open = model.app?.openRelationalConnection(connectionID), open.sqlServerSession != nil else { return nil }
        return open
    }

    /// The connection's databases, when it's open.
    var databaseNames: [String] {
        (openConnection?.databases ?? []).map(\.name).filter { $0.caseInsensitiveCompare("tempdb") != .orderedSame }
    }

    /// An example of the file name the template makes, now.
    var exampleFileName: String {
        let clock = openConnection?.adminData.clock ?? SQLServerServerClock(now: Date())
        return SQLServerBackupFileName.render(fileNameTemplate, database: database.isEmpty ? "shop" : database, kind: backupKind,
                                              serverName: openConnection?.sqlServerInfo?.serverName ?? "", at: Date(), clock: clock)
    }

    // MARK: Choosing on the server

    /// Choose…: the backup folder, from the server.
    func chooseFolder() {
        guard let connection = openConnection else { return }
        SQLServerFolderBrowserModel.present(connection: connection, purpose: .backup, mode: .folder, title: "Back Up Into", startingAt: folder.isEmpty ? nil : folder,
                                            over: window) { [weak self] paths in
            if let path = paths.first { self?.folder = path }
        }
    }

    /// Add…: backup files, from the server.
    func addFiles() {
        guard let connection = openConnection else { return }
        SQLServerFolderBrowserModel.present(connection: connection, purpose: .restore, mode: .files(multiple: true, extensions: []), title: "Restore From",
                                            startingAt: backupFiles.last, over: window) { [weak self] paths in
            guard let self else { return }
            backupFiles += paths.filter { !self.backupFiles.contains($0) }
        }
    }

    /// Adds the path typed.
    func addTypedFile() {
        let path = typedFile.trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty, !backupFiles.contains(path) else { return }
        backupFiles.append(path)
        typedFile = ""
    }

    func removeFile() {
        guard let selectedFile else { return }
        backupFiles.removeAll { $0 == selectedFile }
        self.selectedFile = nil
    }

    func moveFile(by offset: Int) {
        guard let selectedFile, let index = backupFiles.firstIndex(of: selectedFile), backupFiles.indices.contains(index + offset) else { return }
        backupFiles.swapAt(index, index + offset)
    }

    // MARK: Saving

    /// The job as edited, or nil (with `problem` saying why) when it can't be saved so.
    func editedJob() -> TaskDefinition.Job? {
        problem = nil
        guard let connection = connections.first(where: { $0.id == connectionID }) else {
            problem = "Choose a SQL Server connection."
            return nil
        }
        switch kind {
        case .backup:
            let name = database.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else {
                problem = "Enter the database to back up."
                return nil
            }
            if let refusal = SQLServerBackupFileName.problem(fileNameTemplate) {
                problem = refusal
                return nil
            }
            let trimmedFolder = folder.trimmingCharacters(in: .whitespaces)
            if !trimmedFolder.isEmpty, SQLServerBackupDevice(trimmedFolder).kind == .disk {
                let style = SQLServerPathStyle.of(trimmedFolder) ?? openConnection?.sqlServerInfo.map(SQLServerPathStyle.init(server:)) ?? .posix
                if let refusal = SQLServerServerPath.problem(trimmedFolder, style: style) {
                    problem = refusal
                    return nil
                }
            }
            if backupKind == .differential, copyOnly {
                problem = "A differential backup can’t be copy-only."
                return nil
            }
            return .sqlServerBackup(SQLServerBackupTask(connectionID: connectionID, database: name, kind: backupKind, folder: trimmedFolder,
                                                        fileNameTemplate: fileNameTemplate, copyOnly: copyOnly, compression: compression, checksum: checksum,
                                                        verify: verify, overwrites: overwrites, retainDays: keepsForDays ? max(retainDays, 0) : nil))
        case .restore:
            if connection.isReadOnly {
                problem = "“\(connection.name)” is read-only: PuggleDB never writes to a read-only connection."
                return nil
            }
            guard !backupFiles.isEmpty else {
                problem = "Add the backup files to restore from."
                return nil
            }
            let target = targetDatabase.trimmingCharacters(in: .whitespaces)
            guard !target.isEmpty else {
                problem = "Enter the database to restore into."
                return nil
            }
            if ["master", "tempdb"].contains(target.lowercased()) {
                problem = "PuggleDB doesn’t restore \(target.lowercased())."
                return nil
            }
            if recovery == .standby, standbyFile.trimmingCharacters(in: .whitespaces).isEmpty {
                problem = "Choose the standby file on the server."
                return nil
            }
            return .sqlServerRestore(SQLServerRestoreTask(connectionID: connectionID, backupFiles: backupFiles, targetDatabase: target, replaces: replaces,
                                                          recovery: recovery, standbyFile: standbyFile.isEmpty ? nil : standbyFile, fileMoves: fileMoves,
                                                          closesConnections: closesConnections, stopAt: stopsAtTime ? stopAt : nil, relocatesFiles: relocatesFiles,
                                                          checksIntegrity: checksIntegrity, dropsAfterwards: dropsAfterwards))
        }
    }

    /// Saves the task with its edited job; false when it can't be saved as it is.
    @discardableResult
    func save() -> Bool {
        guard let job = editedJob() else { return false }
        var edited = task
        edited.job = job
        model.save(edited)
        return true
    }

    /// Schedule on the Server…: the task as edited, made a SQL Server Agent job.
    func scheduleOnServer() {
        guard kind == .backup, let job = editedJob() else { return }
        var edited = task
        edited.job = job
        SQLServerScheduleOnServerModel.present(definition: edited, app: model.app, over: window)
    }
}

struct SQLServerBackupTaskEditor: View {
    @Bindable var state: SQLServerBackupTaskEditorState
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(state.title).font(.db(15, .bold)).padding([.horizontal, .top], 18).padding(.bottom, 4)
            Text("“\(state.task.name)”").font(.db(12)).foregroundStyle(Theme.textSecondary).padding(.horizontal, 18)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    SQLServerDataSection("Connection") {
                        Picker("Connection", selection: $state.connectionID) {
                            ForEach(state.connections) { connection in Text(connection.title).tag(connection.id) }
                            if !state.connections.contains(where: { $0.id == state.connectionID }) { Text("A deleted connection").tag(state.connectionID) }
                        }
                        .labelsHidden()
                        .fixedSize()
                        if state.openConnection == nil {
                            Text("Connect to it in a SQL Server window to choose folders and files from the server.").font(.db(11)).foregroundStyle(Theme.textTertiary)
                        }
                    }
                    switch state.kind {
                    case .backup: backupFields
                    case .restore: restoreFields
                    }
                }
                .font(.db(12))
                .toggleStyle(.checkbox)
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                RelationalTransferProblem(text: state.problem)
                Spacer()
                if state.kind == .backup {
                    Button("Schedule on the Server…") { state.scheduleOnServer() }
                        .help("Make a SQL Server Agent job that takes this backup on the server, around the clock")
                }
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Save") { if state.save() { close() } }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(width: 580, height: 620)
        .background(SQLServerTaskEditorWindowFinder { state.window = $0 })
    }

    private var backupFields: some View {
        VStack(alignment: .leading, spacing: 16) {
            SQLServerDataSection("Back Up") {
                FieldRow("Database") {
                    TextField("Database", text: $state.database).textFieldStyle(.roundedBorder)
                    if !state.databaseNames.isEmpty {
                        // By the names' scalars: of two that differ only in how an accent is written, each is a choice.
                        Menu("Choose") {
                            ForEach(state.databaseNames, id: \.scalarName) { name in Button(name) { state.database = name } }
                        }
                        .fixedSize()
                    }
                }
                FieldRow("Kind") {
                    Picker("Kind", selection: $state.backupKind) {
                        ForEach(SQLServerBackupTask.Kind.allCases, id: \.self) { kind in Text(kind.displayName).tag(kind) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                FieldRow("") { Toggle("Copy-only", isOn: $state.copyOnly).disabled(state.backupKind == .differential) }
            }
            SQLServerDataSection("File on the Server") {
                FieldRow("Folder") {
                    TextField("The server’s default backup folder", text: $state.folder).textFieldStyle(.roundedBorder).font(.code(11.5))
                    Button("Choose…") { state.chooseFolder() }.disabled(state.openConnection == nil)
                }
                FieldRow("File name") {
                    TextField("{database}_{kind}_{date}_{time}.{extension}", text: $state.fileNameTemplate).textFieldStyle(.roundedBorder).font(.code(11.5))
                }
                FieldRow("") {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Now it would be “\(state.exampleFileName)”, in the server’s time.").font(.db(11)).foregroundStyle(Theme.textSecondary)
                        Text(SQLServerBackupFileName.tokens.joined(separator: " ")).font(.code(10.5)).foregroundStyle(Theme.textTertiary)
                    }
                }
                FieldRow("") { Toggle("Overwrite what the file holds (INIT), rather than add to it", isOn: $state.overwrites) }
                FieldRow("") {
                    HStack {
                        Toggle("Keep it from being overwritten for", isOn: $state.keepsForDays)
                        TextField("14", value: $state.retainDays, format: .number).textFieldStyle(.roundedBorder).frame(width: 50).disabled(!state.keepsForDays)
                            .accessibilityLabel("Days")
                        Text("days")
                    }
                }
            }
            SQLServerDataSection("How It’s Written") {
                Picker("Compression", selection: $state.compression) {
                    Text("The server’s default compression").tag(SQLServerBackupTask.Compression.serverDefault)
                    Text("Compressed").tag(SQLServerBackupTask.Compression.compressed)
                    Text("Not compressed").tag(SQLServerBackupTask.Compression.uncompressed)
                }
                .labelsHidden()
                .fixedSize()
                Toggle("Checksum the pages as they’re written", isOn: $state.checksum)
                Toggle("Check the backup can be restored once it’s written", isOn: $state.verify)
            }
        }
    }

    private var restoreFields: some View {
        VStack(alignment: .leading, spacing: 16) {
            SQLServerDataSection("Backup Files on the Server") {
                List(state.backupFiles, id: \.self, selection: $state.selectedFile) { path in
                    Text(path).font(.code(11)).lineLimit(1).truncationMode(.middle)
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .frame(height: 90)
                HStack(spacing: 6) {
                    Button("Add…") { state.addFiles() }.disabled(state.openConnection == nil)
                    Button("Remove") { state.removeFile() }.disabled(state.selectedFile == nil)
                    IconButton(symbol: "chevron.up", help: "Move up", size: 22, iconSize: 10, isDisabled: state.selectedFile == nil) { state.moveFile(by: -1) }
                    IconButton(symbol: "chevron.down", help: "Move down", size: 22, iconSize: 10, isDisabled: state.selectedFile == nil) { state.moveFile(by: 1) }
                    TextField("…or type a path", text: $state.typedFile).textFieldStyle(.roundedBorder).font(.code(11)).onSubmit { state.addTypedFile() }
                        .accessibilityLabel("Backup file path")
                }
                Text("Each run reads the files’ backups and plans the restore from them: a full backup, a differential, then logs.")
                    .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
            }
            SQLServerDataSection("Restore Into") {
                FieldRow("Database") { TextField("Database", text: $state.targetDatabase).textFieldStyle(.roundedBorder) }
                FieldRow("") { Toggle("Overwrite it when it’s there (WITH REPLACE)", isOn: $state.replaces) }
                FieldRow("") { Toggle("Move files that can’t keep their paths to the server’s default folders", isOn: $state.relocatesFiles) }
                FieldRow("") { Toggle("Close other connections first", isOn: $state.closesConnections) }
                FieldRow("Stop at") {
                    Toggle("A moment", isOn: $state.stopsAtTime)
                    DatePicker("Moment", selection: $state.stopAt).labelsHidden().disabled(!state.stopsAtTime)
                        .environment(\.timeZone, state.openConnection?.adminData.clock?.timeZone ?? .current)
                    Text("server time").foregroundStyle(Theme.textTertiary)
                }
                FieldRow("Afterwards") {
                    Picker("State", selection: $state.recovery) {
                        Text("Ready to use").tag(SQLServerRestoreTask.Recovery.recovery)
                        Text("Waiting for more backups").tag(SQLServerRestoreTask.Recovery.noRecovery)
                        Text("Read-only, in standby").tag(SQLServerRestoreTask.Recovery.standby)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                if state.recovery == .standby {
                    FieldRow("Standby file") { TextField("Undo file on the server", text: $state.standbyFile).textFieldStyle(.roundedBorder).font(.code(11.5)) }
                }
            }
            SQLServerDataSection("A Test Restore") {
                Toggle("Check the restored database’s integrity (DBCC CHECKDB); a problem fails the run", isOn: $state.checksIntegrity)
                Toggle("Drop it afterwards (only when it has a name other than the backup’s)", isOn: $state.dropsAfterwards)
            }
        }
    }
}

/// Hands a SwiftUI view's window to `found` once the view is in one, for the folder browser's sheets over it.
private struct SQLServerTaskEditorWindowFinder: NSViewRepresentable {
    let found: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { if let window = view.window { found(window) } }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

extension TasksWindowState {
    /// Whether the selected task is a SQL Server backup or restore, which Edit… changes.
    var selectedIsSQLServerBackup: Bool {
        guard let task = selected else { return false }
        return SQLServerBackupTaskEditorState.isSQLServerBackup(task.job)
    }

    /// Edit…: the selected backup or restore task's settings.
    func editSQLServerBackupTask() {
        guard let task = selected else { return }
        editingSQLServerBackup = SQLServerBackupTaskEditorState(task: task, model: model)
    }

    /// Schedule on the Server…: a backup or maintenance task made a SQL Server Agent job.
    func scheduleOnServer(_ task: TaskDefinition) {
        SQLServerScheduleOnServerModel.present(definition: task, app: model.app, over: window)
    }
}
