import AppKit
import PuggleDBKit
import SwiftUI

/// The Tasks window's editor for a Redis task (Edit…): what an export, an import, a copy of keys or an upload of
/// commands does, changed without making the task again. Keys chosen one by one in the Browser stay as they were
/// chosen (or give way to a pattern); a file or folder can be chosen again.
@MainActor
@Observable
final class RedisTaskEditorState: Identifiable {
    enum Kind {
        case export
        case importing
        case copy
        case upload
    }

    let id = UUID()
    let task: TaskDefinition
    let model: TaskLibraryModel
    let kind: Kind
    /// Every Redis connection in the library.
    let connections: [RedisConnectionChoice]
    /// The task's connection (a copy's source).
    var connectionID: ConnectionProfile.ID
    /// The database it reads (an export's, a copy's) or writes (an import's, an upload's).
    var database: Int
    /// Keys chosen one by one, which a pattern can replace.
    let listedKeys: [RedisKey]
    var usesListedKeys: Bool
    var pattern: String
    var types: Set<RedisKeyType>
    // Export
    var format: RedisExportKeysState.FormatKind = .keyFile
    var includesStreamGroups = true
    var replacesKeys = true
    var csv = CSVExportOptions()
    var includesMemory = false
    var datesFileNames = false
    // The file or folder it reads or writes.
    var location: TaskLocation?
    var importFormat: RedisImportFormat = .jsonLines
    // Import and copy
    var existing: RedisTransferExistingKeys = .replace
    var keepsTTLs = true
    var removing = ""
    var adding = ""
    // Copy
    var targetID: ConnectionProfile.ID
    var targetDatabase = 0
    private(set) var problem: String?
    @ObservationIgnored weak var window: NSWindow?

    /// An editor for a Redis task; nil for any other kind of task.
    init?(task: TaskDefinition, model: TaskLibraryModel) {
        self.task = task
        self.model = model
        connections = model.app.map { RedisConnectionChoice.all(in: $0) } ?? []
        var filter = RedisTransferFilter()
        switch task.job {
        case .redisExport(let export):
            kind = .export
            connectionID = export.connectionID
            targetID = export.connectionID
            filter = export.filter
            location = export.destination
            datesFileNames = export.datesFileNames
            switch export.format {
            case .jsonLines(let groups):
                format = .keyFile
                includesStreamGroups = groups
            case .commands(let replaces, let groups):
                format = .commands
                replacesKeys = replaces
                includesStreamGroups = groups
            case .keyList(let options, let memory):
                format = .keyList
                csv = options
                includesMemory = memory
            }
        case .redisImport(let importing):
            kind = .importing
            connectionID = importing.connectionID
            targetID = importing.connectionID
            filter.database = importing.database
            location = importing.source
            importFormat = importing.format
            existing = importing.existing
            keepsTTLs = importing.keepsTTLs
            removing = RedisTransferBytes.text(importing.rename.removing)
            adding = RedisTransferBytes.text(importing.rename.adding)
        case .redisCopy(let copy):
            kind = .copy
            connectionID = copy.sourceConnectionID
            filter = copy.filter
            targetID = copy.targetConnectionID
            targetDatabase = copy.targetDatabase
            existing = copy.existing
            keepsTTLs = copy.keepsTTLs
            removing = RedisTransferBytes.text(copy.rename.removing)
            adding = RedisTransferBytes.text(copy.rename.adding)
        case .redisUpload(let upload):
            kind = .upload
            connectionID = upload.connectionID
            targetID = upload.connectionID
            filter.database = upload.database
            location = upload.file
        default:
            return nil
        }
        database = filter.database
        listedKeys = filter.keys
        usesListedKeys = !filter.keys.isEmpty
        pattern = filter.matchesEveryName ? "" : RedisPattern(filter.pattern).text
        types = Set(filter.types)
    }

    var title: String {
        switch kind {
        case .export: "Edit the Export"
        case .importing: "Edit the Import"
        case .copy: "Edit the Copy"
        case .upload: "Edit the Upload"
        }
    }

    func connection(_ id: ConnectionProfile.ID) -> RedisConnectionChoice? { connections.first { $0.id == id } }

    func openConnection(_ id: ConnectionProfile.ID) -> RedisOpenConnection? { model.app?.openRedisConnection(id) }

    var filter: RedisTransferFilter {
        if usesListedKeys { return RedisTransferFilter(database: database, keys: listedKeys) }
        let typed = pattern.trimmingCharacters(in: .whitespaces)
        let order = RedisKeyType.filterable.filter(types.contains) + types.filter { !RedisKeyType.filterable.contains($0) }
        return RedisTransferFilter(database: database, patternBytes: typed.isEmpty ? Data("*".utf8) : RedisPattern(text: typed).bytes, types: order)
    }

    var exportFormat: RedisExportFormat {
        switch format {
        case .keyFile: .jsonLines(includesStreamGroups: includesStreamGroups)
        case .commands: .commands(replacesKeys: replacesKeys, includesStreamGroups: includesStreamGroups)
        case .keyList: .keyList(csv, includesMemory: includesMemory)
        }
    }

    var rename: RedisTransferKeyRename { RedisTransferBytes.rename(removing: removing, adding: adding) }

    /// Chooses the file or folder again: an export's destination (a folder, or a file kept by its folder), an import's
    /// or an upload's file.
    func chooseLocation() {
        let panel: NSSavePanel
        let isFolder = kind == .export && location?.isFolder != false
        if kind == .export, !isFolder {
            let save = NSSavePanel()
            save.nameFieldStringValue = location?.name ?? "keys.\(exportFormat.fileExtension)"
            save.canCreateDirectories = true
            panel = save
        } else {
            let open = NSOpenPanel()
            open.canChooseFiles = !isFolder
            open.canChooseDirectories = isFolder
            open.canCreateDirectories = isFolder
            panel = open
        }
        panel.prompt = "Choose"
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            do {
                location = try TaskLocation(url: url, isFolder: isFolder, bookmarksFolder: kind == .export && !isFolder)
                if kind == .importing, let found = RedisImportFormat.detect(url) { importFormat = found }
                problem = nil
            } catch {
                problem = OpenConnection.message(error)
            }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    /// The job as edited, or nil (with `problem` saying why) when it can't be saved so.
    func editedJob() -> TaskDefinition.Job? {
        problem = nil
        guard let connection = connection(connectionID) else {
            problem = "Choose a connection."
            return nil
        }
        if kind != .export, kind != .copy, connection.isReadOnly {
            problem = "“\(connection.name)” is read-only: PuggleDB never writes to a read-only connection."
            return nil
        }
        switch kind {
        case .export:
            guard let location else {
                problem = "Choose where the export writes."
                return nil
            }
            let placeholder = URL(fileURLWithPath: "/", isDirectory: true)
            if let refusal = RedisExportJob(filter: filter, format: exportFormat, destination: .folder(placeholder)).problem {
                problem = refusal
                return nil
            }
            return .redisExport(RedisExportTask(connectionID: connectionID, filter: filter, format: exportFormat, destination: location, datesFileNames: datesFileNames))
        case .importing:
            guard let location else {
                problem = "Choose the file to import."
                return nil
            }
            return .redisImport(RedisImportTask(connectionID: connectionID, source: location, format: importFormat, database: database, existing: existing,
                                                keepsTTLs: keepsTTLs, rename: importFormat == .jsonLines ? rename : .none))
        case .copy:
            guard let target = self.connection(targetID) else {
                problem = "Choose the connection to copy to."
                return nil
            }
            if target.isReadOnly {
                problem = "“\(target.name)” is read-only: PuggleDB never writes to a read-only connection."
                return nil
            }
            if targetID == connectionID, targetDatabase == database, rename.keepsNames {
                problem = "The keys would be copied onto themselves. Choose another database, or put a prefix on their names."
                return nil
            }
            return .redisCopy(RedisCopyTask(sourceConnectionID: connectionID, targetConnectionID: targetID, filter: filter, targetDatabase: targetDatabase,
                                            rename: rename, existing: existing, keepsTTLs: keepsTTLs))
        case .upload:
            guard let location else {
                problem = "Choose the file of commands."
                return nil
            }
            return .redisUpload(RedisUploadTask(connectionID: connectionID, file: location, database: database))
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
}

struct RedisTaskEditor: View {
    @Bindable var state: RedisTaskEditorState
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(state.title).font(.db(15, .bold)).padding([.horizontal, .top], 18).padding(.bottom, 4)
            Text("“\(state.task.name)”").font(.db(12)).foregroundStyle(Theme.textSecondary).padding(.horizontal, 18)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    connectionSection
                    if state.kind == .export || state.kind == .copy { keysSection }
                    if state.kind == .copy { targetSection }
                    if state.kind == .export { formatSection }
                    if state.kind != .copy { locationSection }
                    if state.kind == .importing || state.kind == .copy {
                        RedisExistingKeysPicker(existing: $state.existing)
                        Toggle(state.kind == .copy ? "The copies expire when the keys do" : "Keys that had a time to live get it again",
                               isOn: $state.keepsTTLs)
                            .toggleStyle(.checkbox)
                        if state.kind == .copy || state.importFormat == .jsonLines {
                            RedisRenameFields(removing: $state.removing, adding: $state.adding, example: state.listedKeys.first)
                        }
                    }
                }
                .font(.db(12))
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                RedisTransferProblem(text: state.problem)
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Save") { if state.save() { close() } }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(width: 560, height: 600)
        .background(WindowFinder { state.window = $0 })
    }

    private func connectionPicker(_ selection: Binding<ConnectionProfile.ID>, label: String, writable: Bool) -> some View {
        Picker(label, selection: selection) {
            ForEach(state.connections) { connection in
                Text(connection.title).tag(connection.id).disabled(writable && connection.isReadOnly)
            }
            if state.connection(selection.wrappedValue) == nil {
                Text("A deleted connection").tag(selection.wrappedValue)
            }
        }
        .labelsHidden()
        .fixedSize()
        .accessibilityLabel(label)
    }

    private var connectionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(state.kind == .copy ? "From" : state.kind == .export ? "Connection" : "Into")
            HStack(spacing: 6) {
                connectionPicker($state.connectionID, label: "Connection", writable: state.kind == .importing || state.kind == .upload)
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
                    .accessibilityHidden(true)
                RedisDatabasePicker(connection: state.openConnection(state.connectionID), database: $state.database)
            }
        }
    }

    private var keysSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Keys")
            if !state.listedKeys.isEmpty {
                Picker("Keys", selection: $state.usesListedKeys) {
                    Text(state.listedKeys.count == 1 ? "The key chosen: “\(state.listedKeys[0].text)”" : "The \(state.listedKeys.count.formatted()) keys chosen")
                        .tag(true)
                    Text("The keys matching a pattern").tag(false)
                }
                .labelsHidden()
                .pickerStyle(.radioGroup)
            }
            if !state.usesListedKeys {
                HStack(spacing: 6) {
                    TextField("every key", text: $state.pattern).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Pattern")
                    RedisTypesMenu(types: $state.types)
                }
            }
        }
    }

    private var targetSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("To")
            HStack(spacing: 6) {
                connectionPicker($state.targetID, label: "Target connection", writable: true)
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
                    .accessibilityHidden(true)
                RedisDatabasePicker(connection: state.openConnection(state.targetID), database: $state.targetDatabase, label: "Target database")
            }
        }
    }

    private var formatSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Format")
            Picker("Format", selection: $state.format) {
                ForEach(RedisExportKeysState.FormatKind.allCases) { kind in Text(kind.rawValue).tag(kind) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            switch state.format {
            case .keyFile:
                Toggle("Streams’ consumer groups, with their consumers and pending entries", isOn: $state.includesStreamGroups)
            case .commands:
                Toggle("Start each key with DEL, so the file replaces keys of the same names", isOn: $state.replacesKeys)
                Toggle("Streams’ consumer groups, with their consumers and pending entries", isOn: $state.includesStreamGroups)
            case .keyList:
                Toggle("A first row naming the columns", isOn: $state.csv.includesHeader)
                Toggle("Each key’s memory (MEMORY USAGE, slower)", isOn: $state.includesMemory)
            }
        }
        .toggleStyle(.checkbox)
    }

    private var locationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(state.kind == .export ? "Export To" : "File")
            HStack(spacing: 8) {
                Image(systemName: state.location?.isFolder == true ? "folder" : "doc.text").foregroundStyle(Theme.accent).accessibilityHidden(true)
                Text(state.location?.path ?? "Nothing chosen").font(.db(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(2).truncationMode(.middle)
                Spacer()
                Button("Choose…") { state.chooseLocation() }
            }
            if state.kind == .importing {
                Picker("Read as", selection: $state.importFormat) {
                    Text("Key File").tag(RedisImportFormat.jsonLines)
                    Text("Commands").tag(RedisImportFormat.commands)
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }
            if state.kind == .export {
                Toggle("Each run writes a file of its own, with the date in its name", isOn: $state.datesFileNames)
                    .toggleStyle(.checkbox)
                    .disabled(state.location?.isFolder == true)
            }
        }
    }
}

/// Hands a SwiftUI view's window to `found` once the view is in one, for panels shown as sheets over it.
private struct WindowFinder: NSViewRepresentable {
    let found: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { if let window = view.window { found(window) } }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

extension RedisTaskEditorState {
    /// Whether a job is a Redis one.
    static func isRedis(_ job: TaskDefinition.Job) -> Bool {
        switch job {
        case .redisExport, .redisImport, .redisCopy, .redisUpload: true
        default: false
        }
    }
}
