import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// Import Keys… (File, ⇧⌘I, in a Redis window): a file read into a database. Its format is found from its first line
/// (PuggleDB's key file, or Redis commands), and its first keys (or lines) are shown. A key file's keys can replace
/// keys already there, skip them or stop at the first, keep their times to live, and lose or gain a prefix; a commands
/// file runs as it is. A read-only connection can't be the target, and a production one asks for its name to be typed.
/// The import runs in Operations, and can be saved as a task.
@MainActor
enum RedisImportKeysSheet {
    /// Opens the sheet aimed at a database of `connection` (or the first of `connections` that may be written to), with
    /// `file` read straight away, or a file chosen first.
    @discardableResult
    static func show(connection: RedisOpenConnection, database: Int, file: URL? = nil, connections: [RedisOpenConnection],
                     over window: NSWindow?) -> RedisImportKeysState? {
        guard let app = connection.workspace?.app else { return nil }
        let open = connections.filter { $0.session != nil }
        guard let target = connection.session != nil && !connection.isReadOnly ? connection : open.first(where: { !$0.isReadOnly }) else { return nil }
        let closer = SheetCloser()
        let state = RedisImportKeysState(target: target, database: target === connection ? database : target.profile.database,
                                         connections: open.contains { $0 === target } ? open : [target] + open, app: app, closer: closer)
        let host = NSHostingController(rootView: RedisImportKeysView(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Import Keys"
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(NSSize(width: 880, height: 600))
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
        if let file {
            state.open(file)
        } else {
            DispatchQueue.main.async { state.chooseFile() }
        }
        return state
    }
}

@MainActor
@Observable
final class RedisImportKeysState {
    let app: AppModel
    let closer: SheetCloser
    /// The window's connected connections; read-only ones can't be chosen.
    let connections: [RedisOpenConnection]
    private(set) var target: RedisOpenConnection
    var database: Int
    private(set) var file: URL?
    private(set) var fileSize: Int64?
    /// What the file holds, as found from its first line (or as chosen).
    var format: RedisImportFormat?
    var existing: RedisTransferExistingKeys = .replace
    var keepsTTLs = true
    var removing = ""
    var adding = ""
    /// A key file's first keys.
    private(set) var entries: [RedisDumpFileEntry] = []
    /// A commands file's first lines.
    private(set) var firstLines = ""
    private(set) var isReading = false
    private(set) var problem: String?
    @ObservationIgnored private var readTask: Task<Void, Never>?

    init(target: RedisOpenConnection, database: Int, connections: [RedisOpenConnection], app: AppModel, closer: SheetCloser) {
        self.target = target
        self.database = database
        self.connections = connections
        self.app = app
        self.closer = closer
    }

    var rename: RedisTransferKeyRename { RedisTransferBytes.rename(removing: removing, adding: adding) }

    var isKeyFile: Bool { format == .jsonLines }

    /// The job as set up; nil without a file.
    var job: RedisImportJob? {
        guard let file, let format else { return nil }
        return RedisImportJob(file: file, format: format, database: database, existing: existing, keepsTTLs: keepsTTLs, rename: isKeyFile ? rename : .none)
    }

    /// Why the import can't run as set up, or nil.
    var setupProblem: String? {
        if file == nil { return "Choose a file to import." }
        if format == nil { return isReading ? nil : "The file is empty." }
        if target.isReadOnly { return "“\(target.name)” is read-only: PuggleDB never writes to a read-only connection." }
        if target.session == nil { return "“\(target.name)” isn’t connected." }
        if target.isCluster, database != 0 { return "A cluster has only database 0." }
        return nil
    }

    var canImport: Bool { !isReading && setupProblem == nil }

    /// What's asked before the import runs, or nil: a production target asks every time, by typing its name; any other
    /// asks when keys already there are replaced, or the file's commands run as they are.
    var question: RedisTransferQuestion? {
        guard let file else { return nil }
        let replaces = !isKeyFile || existing == .replace
        guard target.isProduction || replaces else { return nil }
        let message: String
        if !isKeyFile {
            message = "Every command in the file runs, as written, starting in db\(database)."
        } else {
            switch existing {
            case .replace: message = "Keys already in db\(database) with the same names are replaced."
            case .skip: message = "Keys already in db\(database) with the same names are left as they are."
            case .stop: message = "The import stops at the first key that’s already in db\(database)."
            }
        }
        return RedisTransferQuestion(title: "Import “\(file.lastPathComponent)” into \(target.name) · db\(database)?", message: message,
                                     action: "Import", typesName: target.isProduction, connectionName: target.name)
    }

    func chooseTarget(_ id: ConnectionProfile.ID) {
        guard let chosen = connections.first(where: { $0.id == id }), !chosen.isReadOnly, chosen !== target else { return }
        target = chosen
        database = chosen.profile.database
    }

    // MARK: The file

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose a key file PuggleDB exported (.jsonl), or a file of Redis commands, one per line."
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.open(url)
        }
        if let window = closer.window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    /// Reads a file's format and its first keys or lines.
    func open(_ url: URL) {
        file = url
        fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
        problem = nil
        format = nil
        read(detecting: true)
    }

    /// Reads the file's start again: its format (when `detecting`) and its first keys or lines.
    func read(detecting: Bool = false) {
        guard let file else { return }
        readTask?.cancel()
        isReading = true
        let chosen = format
        readTask = Task {
            defer { isReading = false }
            do {
                let found = detecting ? try await offMain { RedisImportFormat.detect(file) } : chosen
                guard !Task.isCancelled else { return }
                format = found
                switch found {
                case .jsonLines?:
                    entries = try await offMain { try RedisDumpFile.preview(of: file, limit: 30) }
                    firstLines = ""
                case .commands?:
                    firstLines = try await offMain { try Self.firstLines(of: file, count: 40) }
                    entries = []
                case nil:
                    entries = []
                    firstLines = ""
                }
            } catch {
                guard !Task.isCancelled else { return }
                entries = []
                firstLines = ""
                problem = "The file couldn’t be read: \(OpenConnection.message(error))"
            }
        }
    }

    /// The first lines of a text file, read from its first 64 KB.
    nonisolated static func firstLines(of url: URL, count: Int) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: 64 * 1024) ?? Data()
        var lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).prefix(count + 1).map(String.init)
        if data.count == 64 * 1024 || lines.count > count { lines = Array(lines.prefix(count)) }
        return lines.map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }.joined(separator: "\n")
    }

    // MARK: Importing

    /// Asks what the target wants asked, then starts the import.
    func importKeys() {
        if let setupProblem {
            problem = setupProblem
            return
        }
        guard let question else {
            start()
            return
        }
        Task {
            guard await question.ask(over: closer.window) else { return }
            start()
        }
    }

    /// Starts the import in Operations and closes the sheet, without asking. Returns the operation, or nil when it can't
    /// run as set up (`problem` says why).
    @discardableResult
    func start() -> OperationsModel.Operation? {
        if let setupProblem {
            problem = setupProblem
            return nil
        }
        guard let job, let session = target.session else { return nil }
        let title = "Import \(job.file.lastPathComponent)"
        let unit: OperationUnit = job.format == .commands ? .commands : .keys
        let id = target.id
        let app = app
        let operation = app.operations.start(title, detail: "into \(target.name) · db\(database)", symbol: "square.and.arrow.down", connections: [id],
                                             unit: unit) { stop, progress in
            try await job.run(session: session, stop: stop, progress: progress)
        } finished: { report in
            RedisTransferResults.refreshKeyspace(of: id, app: app)
            RedisTransferResults.show(report, title: title, unit: unit)
        }
        closer.close()
        return operation
    }

    // MARK: Saving as a task

    var canSaveAsTask: Bool { canImport }

    /// The task the import would be.
    func task() throws -> RedisImportTask? {
        guard let job else { return nil }
        return RedisImportTask(connectionID: target.id, source: try TaskLocation(url: job.file, isFolder: false), format: job.format, database: job.database,
                               existing: job.existing, keepsTTLs: job.keepsTTLs, rename: job.rename)
    }

    /// Saves the import as a task, once a production target's name is typed.
    func saveAsTask() {
        guard canSaveAsTask, let file else { return }
        let task: RedisImportTask
        do {
            guard let made = try self.task() else { return }
            task = made
        } catch {
            problem = OpenConnection.message(error)
            return
        }
        let target = target
        Task {
            if target.isProduction, !(await RedisTransferQuestion.savingTask(writingTo: target.name).ask(over: closer.window)) { return }
            let parent = closer.window?.sheetParent
            closer.close()
            app.tasks.saveNew(.redisImport(task), suggestedName: "Import \(file.lastPathComponent)", over: parent)
        }
    }
}

private struct RedisImportKeysView: View {
    @Bindable var state: RedisImportKeysState
    @State private var isDropTarget = false

    var body: some View {
        VStack(spacing: 0) {
            fileBar
            Divider()
            HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        targetSection
                        if state.isKeyFile {
                            RedisExistingKeysPicker(existing: $state.existing)
                            VStack(alignment: .leading, spacing: 6) {
                                SectionTitle("Times to Live")
                                Toggle("Keys that had a time to live get it again, counted from now", isOn: $state.keepsTTLs)
                                    .toggleStyle(.checkbox)
                            }
                            RedisRenameFields(removing: $state.removing, adding: $state.adding, example: state.entries.first?.key)
                        } else if state.format == .commands {
                            VStack(alignment: .leading, spacing: 6) {
                                SectionTitle("Commands")
                                RedisTransferNote("Each line runs as it’s written, in order, starting in the database above; a SELECT in the file moves to another. Lines that fail are listed at the end, with their line numbers.")
                            }
                        }
                        RedisTransferNote("The import runs in the background: its progress shows in Operations, and what it did, at the end.")
                    }
                    .font(.db(12))
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 360)
                Divider()
                previewArea
            }
            Divider()
            HStack {
                RedisTransferProblem(text: state.problem ?? (state.file == nil || state.isReading ? nil : state.setupProblem))
                Spacer()
                Button("Save as Task…") { state.saveAsTask() }
                    .disabled(!state.canSaveAsTask)
                    .help("Save this import to run again from Tasks, now or on a schedule")
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button("Import") { state.importKeys() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!state.canImport)
            }
            .padding(14)
        }
        .frame(minWidth: 800, minHeight: 520)
        .background(isDropTarget ? Theme.dropTarget : .clear)
        .onDrop(of: [.fileURL], isTargeted: $isDropTarget) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                DispatchQueue.main.async { state.open(url) }
            }
            return true
        }
    }

    private var fileBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text").font(.system(size: 22, weight: .light)).foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(state.file?.lastPathComponent ?? "Choose a file to import")
                    .font(.db(14, .semibold)).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 6) {
                    if let size = state.fileSize { Text(size.fileSize) }
                    if let format = state.format { Text(format.displayName) }
                }
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
            }
            if state.isReading { ProgressView().controlSize(.small) }
            Spacer()
            if state.format != nil {
                Picker("Read as", selection: Binding(get: { state.format ?? .jsonLines }, set: { state.format = $0; state.read() })) {
                    Text("Key File").tag(RedisImportFormat.jsonLines)
                    Text("Commands").tag(RedisImportFormat.commands)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("What the file holds: PuggleDB’s key file, or Redis commands, one per line")
                .accessibilityLabel("Read the file as")
            }
            Button("Choose…") { state.chooseFile() }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var targetSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Into")
            HStack(spacing: 6) {
                Picker("Connection", selection: Binding(get: { state.target.id }, set: { state.chooseTarget($0) })) {
                    ForEach(state.connections) { connection in
                        Text(connection.name + (connection.isReadOnly ? " (read-only)" : ""))
                            .tag(connection.id)
                            .disabled(connection.isReadOnly)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Connection")
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
                    .accessibilityHidden(true)
                RedisDatabasePicker(connection: state.target, database: $state.database)
            }
            if state.target.isProduction {
                HStack(spacing: 6) {
                    RedisProductionCapsule()
                    Text("You’ll be asked to type its name.").font(.db(11)).foregroundStyle(Theme.textSecondary)
                }
            }
        }
    }

    @ViewBuilder private var previewArea: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(state.isKeyFile ? "The File’s First Keys" : "The File’s First Lines").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                Spacer()
                if state.isKeyFile, !state.entries.isEmpty {
                    Text(state.entries.count == 1 ? "1 key" : "\(state.entries.count) keys").font(.db(10.5)).foregroundStyle(Theme.textTertiary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
            if state.isKeyFile {
                if state.entries.isEmpty {
                    placeholder(state.isReading ? "Reading the file…" : "No keys to show: the file’s lines don’t read as keys.")
                } else {
                    Table(state.entries.indices.map { RedisImportPreviewRow(index: $0, entry: state.entries[$0]) }) {
                        TableColumn("Key") { row in Text(row.entry.key.text).font(.code(11.5)).lineLimit(1).truncationMode(.middle) }
                            .width(min: 120, ideal: 210)
                        TableColumn("Type") { row in Text(row.entry.type.displayName).font(.db(11.5)) }
                            .width(min: 50, ideal: 76)
                        TableColumn("Time to Live") { row in Text(Self.ttlText(row.entry.ttl)).font(.db(11.5)).foregroundStyle(Theme.textSecondary) }
                            .width(min: 60, ideal: 84)
                        TableColumn("Line") { row in Text(row.entry.line.formatted()).font(.db(11.5)).foregroundStyle(Theme.textTertiary).monospacedDigit() }
                            .width(min: 36, ideal: 44)
                    }
                    .font(.db(11.5))
                }
            } else if state.format == .commands {
                CodeEditor(text: .constant(state.firstLines), isEditable: false, wraps: false, highlights: false)
            } else {
                placeholder(state.file == nil ? "Choose a file, or drop one here." : state.isReading ? "Reading the file…" : "The file is empty.")
            }
        }
        .background(Theme.surface)
    }

    private func placeholder(_ text: String) -> some View {
        Text(text).font(.db(12)).foregroundStyle(Theme.textTertiary).multilineTextAlignment(.center)
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// “—” for a key that doesn't expire, else what it had left: “4 min”.
    static func ttlText(_ ttl: RedisTTL) -> String {
        guard case .expires(let milliseconds) = ttl else { return "—" }
        let seconds = Double(milliseconds) / 1000
        if seconds < 60 { return String(format: "%.0f s", max(seconds, 1)) }
        return Duration.seconds(seconds.rounded()).formatted(.units(allowed: [.days, .hours, .minutes], width: .abbreviated, maximumUnitCount: 2))
    }
}

/// A row of the import's preview.
private struct RedisImportPreviewRow: Identifiable {
    let index: Int
    let entry: RedisDumpFileEntry
    var id: Int { index }
}
