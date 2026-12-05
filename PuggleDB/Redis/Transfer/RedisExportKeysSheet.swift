import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// Export Keys… (File, ⇧⌘X, in a Redis window): a database's keys (every one, those a pattern and types take, or the
/// keys selected in the Browser) written as PuggleDB's key file, as Redis commands, or as a CSV list of the keys, to a
/// file or to a folder under a dated name, with a preview of what the first keys become. Several databases selected in
/// the explorer are exported together, a file each, into a folder. The export runs in Operations, and can be saved as a
/// task.
@MainActor
enum RedisExportKeysSheet {
    /// Opens the sheet on a connection and database, starting from a filter (the Browser's pattern and types) or from
    /// keys chosen one by one. `connections` are the window's, any of which can be the source. With `databases` (several
    /// selected in the explorer), each of them is exported to a file of its own.
    @discardableResult
    static func show(connection: RedisOpenConnection, database: Int, databases: [Int] = [], filter: RedisTransferFilter? = nil, keys: [RedisKey] = [],
                     connections: [RedisOpenConnection], over window: NSWindow?) -> RedisExportKeysState? {
        guard connection.session != nil, let app = connection.workspace?.app else { return nil }
        let closer = SheetCloser()
        let state = RedisExportKeysState(connection: connection, database: database, databases: databases,
                                         choice: RedisKeysChoice(filter: filter, selectedKeys: keys),
                                         connections: connections.filter { $0.session != nil }, app: app, closer: closer)
        let host = NSHostingController(rootView: RedisExportKeysView(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Export Keys"
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(NSSize(width: 860, height: 640))
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
        state.refreshPreview(after: .zero)
        return state
    }

    /// A file's name made from a connection's name and a database (“Pug Cache db0”), safe in the Finder.
    static func baseName(_ connection: String, database: Int) -> String {
        let name = connection.isEmpty ? "Redis" : connection
        return (name + " db\(database)").replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    }

    /// The date and time a dated name ends with: “2026-11-28 14.05”.
    static func stamp(_ date: Date = Date()) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents(in: .current, from: date)
        return String(format: "%04d-%02d-%02d %02d.%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0, parts.hour ?? 0, parts.minute ?? 0)
    }
}

@MainActor
@Observable
final class RedisExportKeysState {
    enum FormatKind: String, CaseIterable, Identifiable {
        case keyFile = "Key File"
        case commands = "Commands"
        case keyList = "Key List"
        var id: Self { self }
    }

    enum Destination: Hashable {
        /// A file, chosen in a save panel.
        case file
        /// A folder: the file in it is named for the connection and database, with the date and time.
        case folder
    }

    enum Delimiter: String, CaseIterable, Identifiable {
        case comma = "Comma"
        case semicolon = "Semicolon"
        case tab = "Tab"
        var id: Self { self }

        var text: String {
            switch self {
            case .comma: ","
            case .semicolon: ";"
            case .tab: "\t"
            }
        }
    }

    let app: AppModel
    let closer: SheetCloser
    /// The window's connected connections, any of which can be the source.
    let connections: [RedisOpenConnection]
    private(set) var connection: RedisOpenConnection
    var database: Int
    /// The databases exported together when several are selected in the explorer, a file each; empty for one.
    let databases: [Int]
    let choice: RedisKeysChoice
    var format: FormatKind = .keyFile
    var includesStreamGroups = true
    /// A commands file starts each key with DEL, so it replaces keys of the same names.
    var replacesKeys = true
    var delimiter: Delimiter = .comma
    var includesHeader = true
    /// The key list's columns, in `RedisExportFormat.keyListColumns`'s order; memory is off unless asked, as it costs a
    /// command for each key.
    var columns: [String: Bool] = ["key": true, "type": true, "ttl": true, "memory": false, "length": true]
    var destination: Destination = .file
    /// Saved as a task with a file, each run writes a file of its own, with the date in its name.
    var datesTaskFiles = false
    private(set) var preview = ""
    private(set) var previewNote: String?
    private(set) var previewKeys = 0
    private(set) var isLoadingPreview = false
    private(set) var problem: String?
    @ObservationIgnored private var previewTask: Task<Void, Never>?

    init(connection: RedisOpenConnection, database: Int, databases: [Int] = [], choice: RedisKeysChoice, connections: [RedisOpenConnection], app: AppModel,
         closer: SheetCloser) {
        self.connection = connection
        self.database = database
        self.databases = databases.count > 1 ? databases : []
        self.choice = choice
        self.connections = connections.contains { $0 === connection } ? connections : [connection] + connections
        self.app = app
        self.closer = closer
        // Several databases go to a folder, a file each.
        if isSeveral { destination = .folder }
    }

    /// Whether several databases are exported together.
    var isSeveral: Bool { databases.count > 1 }

    /// The databases in words: “db0”, or “db1, db2 and db5”.
    var databasesText: String { isSeveral ? SeveralRows.list(databases.map { "db\($0)" }) : "db\(database)" }

    /// How many keys the databases hold, when the keyspace says.
    var databasesKeys: Int? {
        guard isSeveral else { return connection.keys(in: database) }
        let counts = databases.compactMap { connection.keys(in: $0) }
        return counts.count == databases.count ? counts.reduce(0, +) : nil
    }

    // MARK: What it writes

    var filter: RedisTransferFilter { choice.filter(database: database) }

    var exportFormat: RedisExportFormat {
        switch format {
        case .keyFile: .jsonLines(includesStreamGroups: includesStreamGroups)
        case .commands: .commands(replacesKeys: replacesKeys, includesStreamGroups: includesStreamGroups)
        case .keyList:
            .keyList(CSVExportOptions(fields: chosenColumns, delimiter: delimiter.text, includesHeader: includesHeader, nullStyle: .empty),
                     includesMemory: columns["memory"] == true)
        }
    }

    var chosenColumns: [String] { RedisExportFormat.keyListColumns.filter { columns[$0] == true } }

    /// The file's name without its extension: “Pug Cache db0”.
    var name: String { RedisExportKeysSheet.baseName(connection.name, database: database) }

    /// The keys in a few words, for the operation: “every key”, “keys matching user:*”.
    var keysSummary: String { choice.summary }

    /// How many keys it writes, when that's known: the database's count for every key, the selection's.
    var expectedKeys: Int? {
        switch choice.scope {
        case .all: connection.keys(in: database)
        case .matching: choice.pattern.trimmingCharacters(in: .whitespaces).isEmpty && choice.types.isEmpty ? connection.keys(in: database) : nil
        case .selected: choice.selectedKeys.count
        }
    }

    /// What the format is, in a sentence.
    var formatExplanation: String {
        switch format {
        case .keyFile:
            "PuggleDB’s key file: each key with its type, value and time to live, one JSON object per line. Import Keys… reads it back exactly, binary values too."
        case .commands:
            "Redis commands that make the keys again (SET, HSET, RPUSH, ZADD, XADD…, and PEXPIRE for a key that expires), one per line, for Upload Commands… or any Redis command line."
        case .keyList:
            "A list of the keys, not their values: each key’s name, type, time to live, memory and length, for a spreadsheet."
        }
    }

    // MARK: Changes

    /// Another of the window's connections becomes the source: its own database, and every key (the Browser's
    /// selection was another connection's).
    func chooseConnection(_ id: ConnectionProfile.ID) {
        guard !isSeveral, let chosen = connections.first(where: { $0.id == id }), chosen !== connection else { return }
        connection = chosen
        database = chosen.profile.database
        if choice.scope == .selected { choice.scope = .all }
        refreshPreview()
    }

    /// Reads the first keys again and writes them in the format, once typing pauses.
    func refreshPreview(after delay: Duration = .milliseconds(300)) {
        previewTask?.cancel()
        guard let session = connection.session else {
            preview = ""
            previewNote = "“\(connection.name)” isn’t connected."
            return
        }
        let filter = filter
        let format = exportFormat
        previewTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            isLoadingPreview = true
            defer { isLoadingPreview = false }
            do {
                let made = try await RedisExportPreview.make(session: session, filter: filter, format: format)
                guard !Task.isCancelled else { return }
                preview = made.text
                previewKeys = made.keys
                previewNote = made.note
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                preview = ""
                previewKeys = 0
                previewNote = "The preview couldn’t be read: \(OpenConnection.message(error))"
            }
        }
    }

    // MARK: Exporting

    /// Why it can't be exported as chosen.
    private func check() -> Bool {
        problem = nil
        if connection.session == nil {
            problem = "“\(connection.name)” isn’t connected."
            return false
        }
        if format == .keyList, chosenColumns.isEmpty {
            problem = "Choose at least one column."
            return false
        }
        let placeholder = URL(fileURLWithPath: "/", isDirectory: true)
        if let problem = RedisExportJob(filter: filter, format: exportFormat, destination: .file(placeholder)).problem {
            self.problem = problem
            return false
        }
        return true
    }

    /// Asks where, then starts the export in Operations and closes the sheet.
    func export() {
        guard check() else { return }
        let window = closer.window
        if isSeveral {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Export"
            panel.message = "Choose the folder to export to. Each database is written to a file of its own, named for the connection and database, "
                + "with the date and time: “\(datedFileName)”."
            let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
                guard response == .OK, let url = panel.url else { return }
                self?.startEach(inFolder: url)
            }
            if let window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
            return
        }
        switch destination {
        case .file:
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "\(name).\(exportFormat.fileExtension)"
            panel.allowedContentTypes = [Self.contentType(format)]
            panel.allowsOtherFileTypes = true
            panel.canCreateDirectories = true
            panel.prompt = "Export"
            let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
                guard response == .OK, let url = panel.url else { return }
                self?.start(to: .file(url))
            }
            if let window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
        case .folder:
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Export"
            panel.message = "Choose the folder to export to. The file is named for the connection and database, with the date and time: “\(datedFileName)”."
            let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
                guard response == .OK, let url = panel.url else { return }
                self?.start(toFolder: url)
            }
            if let window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
        }
    }

    /// The name a folder export writes: “Pug Cache db0 2026-11-28 14.05.jsonl”.
    var datedFileName: String { "\(name) \(RedisExportKeysSheet.stamp()).\(exportFormat.fileExtension)" }

    static func contentType(_ format: FormatKind) -> UTType {
        switch format {
        case .keyFile: UTType(filenameExtension: "jsonl") ?? .json
        case .commands: .plainText
        case .keyList: .commaSeparatedText
        }
    }

    /// Exports into a folder, under a dated name that no file there has yet.
    @discardableResult
    func start(toFolder folder: URL) -> OperationsModel.Operation? {
        start(to: .file(Self.unusedFile(in: folder, name: name, stamp: RedisExportKeysSheet.stamp(), ending: "." + exportFormat.fileExtension)))
    }

    /// A dated file in a folder that no file there has yet: “Pug Cache db0 2026-11-28 14.05.jsonl”, else with “2”, “3”…
    private static func unusedFile(in folder: URL, name: String, stamp: String, ending: String) -> URL {
        var url = folder.appendingPathComponent("\(name) \(stamp)\(ending)", isDirectory: false)
        var number = 2
        while FileManager.default.fileExists(atPath: url.path), number < 1000 {
            url = folder.appendingPathComponent("\(name) \(stamp) \(number)\(ending)", isDirectory: false)
            number += 1
        }
        return url
    }

    /// Starts the export in Operations and closes the sheet. Returns the operation, or nil when it can't run as chosen
    /// (`problem` says why).
    @discardableResult
    func start(to destination: ExportDestination) -> OperationsModel.Operation? {
        guard check(), let session = connection.session else { return nil }
        let operation = run(database: database, to: destination, session: session)
        closer.close()
        return operation
    }

    /// Several databases: each exported into the folder, to a dated file of its own, in an operation of its own; the
    /// sheet closes. Returns the operations, none when it can't run as chosen (`problem` says why).
    @discardableResult
    func startEach(inFolder folder: URL) -> [OperationsModel.Operation] {
        guard check(), let session = connection.session else { return [] }
        let stamp = RedisExportKeysSheet.stamp()
        let ending = "." + exportFormat.fileExtension
        let operations = databases.map { database in
            let name = RedisExportKeysSheet.baseName(connection.name, database: database)
            return run(database: database, to: .file(Self.unusedFile(in: folder, name: name, stamp: stamp, ending: ending)), session: session)
        }
        closer.close()
        return operations
    }

    /// Starts one database's export in Operations.
    private func run(database: Int, to destination: ExportDestination, session: any RedisSession) -> OperationsModel.Operation {
        let job = RedisExportJob(filter: choice.filter(database: database), format: exportFormat, destination: destination)
        let detail = switch destination {
        case .text: "to the clipboard"
        case .file(let url), .folder(let url): "to \(url.lastPathComponent)"
        }
        let title = "Export \(keysSummary) from \(connection.name) db\(database)"
        return app.operations.start(title, detail: detail, symbol: "square.and.arrow.up", connections: [connection.id], unit: .keys) { stop, progress in
            try await job.run(session: session, stop: stop, progress: progress)
        } finished: { report in
            RedisTransferResults.show(report, title: title)
        }
    }

    // MARK: Saving as a task

    /// Asks for the folder the task writes in, then saves the export as a task instead of running it.
    func saveAsTask() {
        guard !isSeveral else {
            problem = "A task exports one database: select one database to save its export as a task."
            return
        }
        guard check() else { return }
        let window = closer.window
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = destination == .folder
            ? "Choose the folder the task exports to. Each run writes a file of its own there, with the date and time in its name."
            : "Choose the folder the task writes \(name).\(exportFormat.fileExtension) to."
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let folder = panel.url else { return }
            self?.saveAsTask(in: folder)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    /// The task the export would be, writing in `folder`.
    func task(in folder: URL) throws -> RedisExportTask {
        let isFolder = destination == .folder
        let url = isFolder ? folder : folder.appendingPathComponent("\(name).\(exportFormat.fileExtension)", isDirectory: false)
        let location = try TaskLocation(url: url, isFolder: isFolder, bookmarksFolder: !isFolder)
        return RedisExportTask(connectionID: connection.id, filter: filter, format: exportFormat, destination: location,
                               datesFileNames: isFolder || datesTaskFiles)
    }

    /// Saves the export as a task writing in `folder`; `taskName` saves it without asking for a name.
    func saveAsTask(in folder: URL, named taskName: String? = nil) {
        guard check() else { return }
        do {
            let task = try task(in: folder)
            let parent = closer.window?.sheetParent
            closer.close()
            if let taskName {
                app.tasks.save(TaskDefinition(name: taskName, job: .redisExport(task)))
            } else {
                app.tasks.saveNew(.redisExport(task), suggestedName: "Export \(name)", over: parent)
            }
        } catch {
            problem = OpenConnection.message(error)
        }
    }
}

/// The Export sheet's preview: what the export writes for the first few keys, read for real with the export's own job.
/// Large keys are left out of it (their values would be read whole just to be shown), and so is anything past the
/// first five.
nonisolated enum RedisExportPreview {
    struct Made: Sendable {
        var text: String
        /// How many keys it shows.
        var keys: Int
        var note: String?
    }

    /// The most keys a preview shows.
    static let shownKeys = 5

    static func make(session: any RedisSession, filter: RedisTransferFilter, format: RedisExportFormat) async throws -> Made {
        let candidates: [RedisKey]
        if !filter.keys.isEmpty {
            candidates = Array(filter.keys.prefix(40))
        } else {
            let scanner = RedisKeyScanner(session: session, database: filter.database, keysToScan: 2000)
            let type = filter.types.count == 1 ? filter.types[0] : nil
            candidates = try await scanner.firstPage(RedisKeyFilter(pattern: RedisPattern(filter.pattern), type: type), size: 40).keys
        }
        guard !candidates.isEmpty else { return Made(text: "", keys: 0, note: "No keys to show.") }
        var chosen: [RedisKey] = []
        var leftOut = 0
        if case .keyList = format {
            chosen = Array(candidates.prefix(shownKeys))
        } else {
            let types = try await session.pipeline(candidates.map { RedisCommand("TYPE", RedisArgument($0.bytes)) }, database: filter.database)
            let wanted = Set(filter.types)
            var sized: [(key: RedisKey, type: RedisKeyType)] = []
            for (key, reply) in zip(candidates, types) {
                let type = RedisKeyType(rawValue: reply.string ?? "none")
                guard type != .none, wanted.isEmpty || wanted.contains(type) else { continue }
                sized.append((key, type))
            }
            let lengths = try await session.pipeline(sized.map { lengthCommand($0.key, type: $0.type, server: session.server) }, database: filter.database)
            for (entry, reply) in zip(sized, lengths) where chosen.count < shownKeys {
                if isSmall(entry.type, reply.int) { chosen.append(entry.key) } else { leftOut += 1 }
            }
        }
        guard !chosen.isEmpty else {
            return Made(text: "", keys: 0, note: leftOut > 0 ? "The first keys are too large to show here; they’re exported whole." : "No keys to show.")
        }
        let job = RedisExportJob(filter: RedisTransferFilter(database: filter.database, keys: chosen), format: format, destination: .text)
        let report = try await job.run(session: session)
        let note = leftOut > 0 ? "Large keys aren’t shown here; they’re exported whole." : nil
        return Made(text: report.text ?? "", keys: chosen.count, note: note)
    }

    /// What tells a key's size: its length for Redis's own types, its memory for the others.
    private static func lengthCommand(_ key: RedisKey, type: RedisKeyType, server: RedisServerInfo) -> RedisCommand {
        let argument = RedisArgument(key.bytes)
        switch type {
        case .string: return RedisCommand("STRLEN", argument)
        case .hash: return RedisCommand("HLEN", argument)
        case .list: return RedisCommand("LLEN", argument)
        case .set: return RedisCommand("SCARD", argument)
        case .sortedSet: return RedisCommand("ZCARD", argument)
        case .stream: return RedisCommand("XLEN", argument)
        default: return server.capabilities.memoryUsage ? RedisCommand("MEMORY", "USAGE", argument) : RedisCommand("EXISTS", argument)
        }
    }

    /// Whether a key is small enough to read for the preview: a string of up to 2 KB, up to 20 elements, a stream of up
    /// to 10 entries, anything else of up to 8 KB.
    private static func isSmall(_ type: RedisKeyType, _ size: Int64?) -> Bool {
        guard let size else { return false }
        switch type {
        case .string: return size <= 2048
        case .hash, .list, .set, .sortedSet: return size <= 20
        case .stream: return size <= 10
        default: return size <= 8192
        }
    }
}

private struct RedisExportKeysView: View {
    @Bindable var state: RedisExportKeysState

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Export Keys").font(.db(16, .bold))
                Text("from \(state.connection.name) · \(state.databasesText)").font(.db(12)).foregroundStyle(Theme.textSecondary)
                if state.connection.isProduction { RedisProductionCapsule() }
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 10)
            HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        sourceSection
                        RedisKeysChoiceSection(choice: state.choice, keyCount: state.databasesKeys, database: state.database, databases: state.databases)
                        formatSection
                        destinationSection
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 400)
                Divider()
                previewSection
            }
            Divider()
            HStack {
                RedisTransferProblem(text: state.problem)
                Spacer()
                Button("Save as Task…") { state.saveAsTask() }
                    .help(state.isSeveral ? "A task exports one database: select one database to save its export as a task"
                        : "Save this export to run again from Tasks, now or on a schedule")
                    .disabled(state.isSeveral)
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button("Export…") { state.export() }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(minWidth: 780, minHeight: 560)
        .onChange(of: state.choice.scope) { _, _ in state.refreshPreview(after: .zero) }
        .onChange(of: state.choice.pattern) { _, _ in state.refreshPreview() }
        .onChange(of: state.choice.types) { _, _ in state.refreshPreview(after: .zero) }
        .onChange(of: state.database) { _, _ in state.refreshPreview(after: .zero) }
        .onChange(of: state.format) { _, _ in state.refreshPreview(after: .zero) }
        .onChange(of: state.replacesKeys) { _, _ in state.refreshPreview(after: .zero) }
        .onChange(of: state.includesStreamGroups) { _, _ in state.refreshPreview(after: .zero) }
        .onChange(of: state.delimiter) { _, _ in state.refreshPreview(after: .zero) }
        .onChange(of: state.includesHeader) { _, _ in state.refreshPreview(after: .zero) }
        .onChange(of: state.columns) { _, _ in state.refreshPreview(after: .zero) }
    }

    // MARK: Sections

    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("From")
            HStack(spacing: 6) {
                if state.connections.count > 1, !state.isSeveral {
                    Picker("Connection", selection: Binding(get: { state.connection.id }, set: { state.chooseConnection($0) })) {
                        ForEach(state.connections) { connection in Text(connection.name).tag(connection.id) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("Connection")
                } else {
                    ColorDot(color: Theme.connectionColor(state.connection.color), size: 8)
                    Text(state.connection.name).font(.db(12.5))
                }
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
                    .accessibilityHidden(true)
                if state.isSeveral {
                    Text(state.databasesText).font(.db(12.5))
                } else {
                    RedisDatabasePicker(connection: state.connection, database: $state.database)
                }
            }
        }
    }

    private var formatSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle("Format")
            Picker("Format", selection: $state.format) {
                ForEach(RedisExportKeysState.FormatKind.allCases) { kind in Text(kind.rawValue).tag(kind) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            Text(state.formatExplanation)
                .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            switch state.format {
            case .keyFile:
                Toggle("Streams’ consumer groups, with their consumers and pending entries", isOn: $state.includesStreamGroups)
            case .commands:
                Toggle("Start each key with DEL, so the file replaces keys of the same names", isOn: $state.replacesKeys)
                Toggle("Streams’ consumer groups, with their consumers and pending entries", isOn: $state.includesStreamGroups)
            case .keyList:
                Picker("Delimiter", selection: $state.delimiter) {
                    ForEach(RedisExportKeysState.Delimiter.allCases) { delimiter in Text(delimiter.rawValue).tag(delimiter) }
                }
                .fixedSize()
                Toggle("A first row naming the columns", isOn: $state.includesHeader)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Columns").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    HStack(spacing: 12) {
                        ForEach(RedisExportFormat.keyListColumns, id: \.self) { column in
                            Toggle(Self.columnTitle(column), isOn: Binding(get: { state.columns[column] == true }, set: { state.columns[column] = $0 }))
                        }
                    }
                    RedisTransferNote("Time to live is in milliseconds, empty for a key that doesn’t expire. Memory asks the server about each key, which takes longer.")
                }
            }
        }
        .toggleStyle(.checkbox)
        .font(.db(12))
    }

    private static func columnTitle(_ column: String) -> String {
        switch column {
        case "ttl": "TTL"
        default: column.prefix(1).uppercased() + column.dropFirst()
        }
    }

    @ViewBuilder private var destinationSection: some View {
        if state.isSeveral {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle("Export To")
                Text("A folder: a file for each database, named for the connection and database, with the date and time.")
                    .fixedSize(horizontal: false, vertical: true)
                Text(state.datedFileName).font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                RedisTransferNote("Each database’s export runs in the background: its progress shows in Operations, counted in keys.")
            }
            .font(.db(12))
        } else {
            singleDestinationSection
        }
    }

    private var singleDestinationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Export To")
            Picker("Export to", selection: $state.destination) {
                Text("A file").tag(RedisExportKeysState.Destination.file)
                Text("A folder, under a name with the date and time").tag(RedisExportKeysState.Destination.folder)
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
            if state.destination == .folder {
                Text(state.datedFileName).font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                    .padding(.leading, 20)
            }
            RedisTransferNote("The export runs in the background: its progress shows in Operations, counted in keys.")
            Toggle("Saved as a task, each run writes a file of its own, with the date in its name", isOn: $state.datesTaskFiles)
                .toggleStyle(.checkbox)
                .font(.db(11.5))
                .disabled(state.destination == .folder)
        }
        .font(.db(12))
    }

    private var previewCaption: String {
        if state.previewKeys == 0 { return "" }
        let keys = state.previewKeys == 1 ? "The first key" : "The first \(state.previewKeys) keys"
        return state.isSeveral ? keys + " of db\(state.database)" : keys
    }

    private var previewSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Preview").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                if state.isLoadingPreview { ProgressView().controlSize(.mini) }
                Spacer()
                Text(previewCaption).font(.db(10.5)).foregroundStyle(Theme.textTertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
            if state.preview.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "doc.text.magnifyingglass").font(.system(size: 26, weight: .light)).foregroundStyle(Theme.textTertiary)
                        .accessibilityHidden(true)
                    Text(state.previewNote ?? (state.isLoadingPreview ? "Reading the first keys…" : "No keys to show."))
                        .font(.db(12)).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center)
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                CodeEditor(text: .constant(state.preview), isEditable: false, wraps: state.format != .keyList, highlights: false)
                if let note = state.previewNote {
                    Divider()
                    Text(note).font(.db(11)).foregroundStyle(Theme.textTertiary).padding(.horizontal, 12).padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .background(Theme.surface)
    }
}
