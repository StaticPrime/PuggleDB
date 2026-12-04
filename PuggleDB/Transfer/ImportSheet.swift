import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// The Import sheet (File ▸ Import…, or files dropped on the connection tree): JSON, CSV or BSON from a file or the
/// clipboard into a collection, several files into their collections at once, or a dump folder's collections into
/// their databases. It reads the start of the source to show what the documents will be (for CSV, each column's field
/// name and type, which can be changed), then the import runs in the background, in Operations.
@MainActor
enum ImportSheet {
    /// Opens the sheet with `url` read straight away, or `urls` (several files at once), or a file chosen first.
    @discardableResult
    static func show(connection: OpenConnection, database: String?, collection: String?, url: URL? = nil, urls: [URL] = [], app: AppModel,
                     over window: NSWindow?) -> ImportSheetState? {
        guard let session = connection.session else { return nil }
        let closer = SheetCloser()
        let state = ImportSheetState(connection: connection, session: session, database: database, collection: collection, app: app, closer: closer)
        let host = NSHostingController(rootView: ImportSheetView(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Import"
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(NSSize(width: 900, height: 660))
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
        if !urls.isEmpty {
            state.open(urls)
        } else if let url {
            state.open(url)
        } else {
            DispatchQueue.main.async { state.chooseFile() }
        }
        return state
    }
}

@MainActor
@Observable
final class ImportSheetState {
    enum Kind: String, CaseIterable, Identifiable {
        case json = "JSON"
        case csv = "CSV"
        case bson = "BSON"
        case dump = "Dump Folder"
        var id: Self { self }

        var format: ImportFormat? {
            switch self {
            case .json: .json
            case .csv: .csv
            case .bson: .bson
            case .dump: nil
            }
        }
    }

    enum Pane: Hashable {
        case columns, documents
    }

    /// A collection of a dump folder, and where it goes.
    struct DumpChoice: Identifiable {
        var source: DumpFolder.Collection
        var isIncluded = true
        var database: String
        var collection: String
        var id: ScalarName { source.id }
    }

    /// What the sheet shows for one file of several, kept while another is shown.
    struct FileFields {
        var input: ImportInput?
        var inputName: String
        var inputSize: Int64?
        var kind: Kind
        var csv: CSVImportOptions
        var analysis: CSVAnalysis?
        var preview: ImportPreview?
        var collection: String
        var pane: Pane
    }

    /// One file of several.
    struct FileSlot: Identifiable {
        let id: UUID
        var fields: FileFields
    }

    let connection: OpenConnection
    let session: any MongoSession
    let app: AppModel
    let closer: SheetCloser

    private(set) var input: ImportInput?
    /// "customers.csv", "The clipboard".
    private(set) var inputName = ""
    private(set) var inputSize: Int64?
    var kind: Kind = .json
    var csv = CSVImportOptions()
    private(set) var analysis: CSVAnalysis?
    private(set) var preview: ImportPreview?
    private(set) var dump: DumpFolder?
    var dumpChoices: [DumpChoice] = []
    var restoresIndexes = true
    var restoresOptions = true
    /// The database the documents go into.
    var database: String {
        get { chosenDatabase.text }
        set { chosenDatabase = ScalarName(newValue) }
    }
    /// `database` by its name's scalars: of two names that differ only in how an accent is written (MongoDB keeps both),
    /// choosing the other from the field's menu is a change, so the collections offered are its own.
    var chosenDatabase: ScalarName
    var collection: String
    var mode: InsertionMode = .insert
    var stopsAtFirstError = false
    var pane: Pane = .documents
    private(set) var isReading = false
    private(set) var problem: String?
    @ObservationIgnored private var readTask: Task<Void, Never>?
    /// The files of an import of several, when there are two or more; the one selected is in the fields above, and its
    /// slot is brought up to date when another is selected or the import starts.
    private(set) var files: [FileSlot] = []
    private(set) var selectedFileID: UUID?

    init(connection: OpenConnection, session: any MongoSession, database: String?, collection: String?, app: AppModel, closer: SheetCloser) {
        self.connection = connection
        self.session = session
        self.app = app
        self.closer = closer
        chosenDatabase = ScalarName(database ?? connection.profile.defaultDatabase
            ?? connection.databases?.first(where: { !["admin", "config", "local"].contains($0.name) })?.name ?? "test")
        self.collection = collection ?? ""
        givenCollection = collection
    }

    /// A collection given when the sheet opened stays the target whatever file is chosen.
    @ObservationIgnored private let givenCollection: String?
    private var collectionGiven: Bool { givenCollection != nil }

    var databaseNames: [String] {
        (connection.databases ?? []).map(\.name).filter { !["admin", "config", "local"].contains($0) }
    }

    var collectionNames: [String] {
        (connection.database(database)?.userCollections ?? []).map(\.name)
    }

    /// The documents the preview shows.
    var previewDocuments: [BSONDocument] {
        kind == .csv ? analysis?.documents ?? [] : preview?.documents ?? []
    }

    var previewIssues: [TransferIssue] {
        kind == .csv ? analysis?.issues ?? [] : preview?.issues ?? []
    }

    var canImport: Bool {
        if isMany { return !isReading && manyProblem == nil }
        guard input != nil || dump != nil, !isReading else { return false }
        if kind == .dump { return dumpChoices.contains(where: \.isIncluded) }
        return !database.trimmingCharacters(in: .whitespaces).isEmpty && !collection.trimmingCharacters(in: .whitespaces).isEmpty
    }

    // MARK: The source

    func chooseFile() {
        ImportFilePicking.choose(message: "Choose JSON, CSV or BSON files, or a dump folder.", foldersToo: true, over: closer.window) { [weak self] urls in
            self?.open(urls)
        }
    }

    func pasteFromClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            problem = "The clipboard holds no text."
            return
        }
        if isMany {
            let start = text.drop(while: \.isWhitespace).first
            add([FileFields(input: .text(text), inputName: "The clipboard", inputSize: Int64(text.utf8.count), kind: start == "[" || start == "{" ? .json : .csv,
                            csv: CSVImportOptions(), collection: givenCollection ?? "imported", pane: .documents)])
            return
        }
        input = .text(text)
        dump = nil
        inputName = "The clipboard"
        inputSize = Int64(text.utf8.count)
        let start = text.drop(while: \.isWhitespace).first
        kind = start == "[" || start == "{" ? .json : .csv
        if !collectionGiven, collection.isEmpty { collection = "imported" }
        read()
    }

    func open(_ url: URL) {
        problem = nil
        var isFolder: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder)
        inputName = url.lastPathComponent
        if isFolder.boolValue {
            input = nil
            inputSize = nil
            kind = .dump
        } else {
            input = .file(url)
            inputSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
            dump = nil
            kind = switch ImportFormat.detect(url) {
            case .csv: .csv
            case .bson: .bson
            default: .json
            }
            if !collectionGiven {
                collection = Self.collectionName(for: url)
            }
        }
        dumpURL = isFolder.boolValue ? url : nil
        read()
    }

    @ObservationIgnored private var dumpURL: URL?

    // MARK: Several files

    var isMany: Bool { files.count > 1 }

    /// Opens what was chosen: one file or a dump folder as before, several files as an import of several.
    func open(_ urls: [URL]) {
        guard urls.count > 1 else {
            if let url = urls.first {
                files = []
                selectedFileID = nil
                open(url)
            }
            return
        }
        if isMany {
            files = []
            selectedFileID = nil
            input = nil
        }
        add(urls)
    }

    /// Adds files to the import, making it one of several: the file shown, if there's one, stays as the first.
    func add(_ urls: [URL]) {
        let chosen = urls.filter { !Self.isFolder($0) }
        problem = chosen.count < urls.count ? "A dump folder is restored on its own: choose it alone." : nil
        add(chosen.map(fields(for:)))
    }

    private func add(_ added: [FileFields]) {
        guard !added.isEmpty else { return }
        if isMany {
            storeSelected()
        } else {
            files = input != nil && kind != .dump ? [FileSlot(id: UUID(), fields: currentFields)] : []
            dump = nil
            dumpURL = nil
            dumpChoices = []
        }
        let firstAdded = UUID()
        for (index, fields) in added.enumerated() { files.append(FileSlot(id: index == 0 ? firstAdded : UUID(), fields: fields)) }
        if files.count == 1 {
            let only = files[0].fields
            files = []
            selectedFileID = nil
            show(only)
            return
        }
        selectFile(selectedFileID ?? firstAdded, force: selectedFileID == nil)
    }

    /// Shows a file of several: the one shown before is kept in its slot.
    func selectFile(_ id: UUID?, force: Bool = false) {
        guard let id, force || id != selectedFileID, let slot = files.first(where: { $0.id == id }) else { return }
        if !force { storeSelected() }
        selectedFileID = id
        show(slot.fields)
    }

    func removeFile(_ id: UUID) {
        guard let index = files.firstIndex(where: { $0.id == id }) else { return }
        storeSelected()
        files.remove(at: index)
        if files.count == 1 {
            let only = files[0].fields
            files = []
            selectedFileID = nil
            show(only)
        } else if id == selectedFileID, !files.isEmpty {
            selectFile(files[min(index, files.count - 1)].id, force: true)
        }
    }

    /// The fields shown, for the selected file's slot.
    private var currentFields: FileFields {
        FileFields(input: input, inputName: inputName, inputSize: inputSize, kind: kind, csv: csv, analysis: analysis, preview: preview,
                   collection: collection, pane: pane)
    }

    private func storeSelected() {
        guard let index = files.firstIndex(where: { $0.id == selectedFileID }) else { return }
        files[index].fields = currentFields
    }

    /// Puts a file's fields in the sheet, and reads its start when it hasn't been read.
    private func show(_ fields: FileFields) {
        readTask?.cancel()
        isReading = false
        input = fields.input
        inputName = fields.inputName
        inputSize = fields.inputSize
        kind = fields.kind
        csv = fields.csv
        analysis = fields.analysis
        preview = fields.preview
        collection = fields.collection
        pane = fields.pane
        dump = nil
        dumpURL = nil
        if kind == .csv ? analysis == nil : preview == nil { read() }
    }

    private func fields(for url: URL) -> FileFields {
        let kind: Kind = switch ImportFormat.detect(url) {
        case .csv: .csv
        case .bson: .bson
        default: .json
        }
        return FileFields(input: .file(url), inputName: url.lastPathComponent,
                          inputSize: (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value, kind: kind,
                          csv: CSVImportOptions(), collection: givenCollection ?? Self.collectionName(for: url), pane: .documents)
    }

    private static func isFolder(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
    }

    /// Every file, the selected one as it's shown.
    private var allFields: [(id: UUID, fields: FileFields)] {
        files.map { ($0.id, $0.id == selectedFileID ? currentFields : $0.fields) }
    }

    var fileRows: [ImportFileRow] {
        allFields.map { id, fields in
            let collection = fields.collection.trimmingCharacters(in: .whitespaces)
            return ImportFileRow(id: id, name: fields.inputName, size: fields.inputSize, target: collection,
                                 problem: collection.isEmpty ? "Name the collection it goes into." : nil)
        }
    }

    /// Why the files can't be imported as set up, or nil.
    var manyProblem: String? {
        if database.trimmingCharacters(in: .whitespaces).isEmpty { return "Choose a database to import into." }
        if let unnamed = allFields.first(where: { $0.fields.collection.trimmingCharacters(in: .whitespaces).isEmpty }) {
            return "Name the collection \(unnamed.fields.inputName) goes into."
        }
        return nil
    }

    var concurrency: ImportConcurrency { .mongoDB(maxConnections: session.profile.effectiveMaxConnections) }

    var planItems: [ParallelImport.Item] {
        allFields.map { _, fields in
            let target = CollectionNamespace(database: database.trimmingCharacters(in: .whitespaces), collection: fields.collection.trimmingCharacters(in: .whitespaces))
            return ParallelImport.Item(name: fields.inputName, bytes: fields.inputSize ?? 0, target: target.description, preparesTarget: mode == .dropFirst)
        }
    }

    var planExplanation: String {
        ImportPlanText.explanation(concurrency, connections: "MongoDB writes through the connection’s pool of \(session.profile.effectiveMaxConnections), two of which stay free for browsing")
    }

    /// The jobs of an import of several, in the list's order.
    private func manyJobs() -> [(name: String, job: ImportJob)] {
        storeSelected()
        let database = database.trimmingCharacters(in: .whitespaces)
        return files.compactMap { slot in
            let fields = slot.fields
            guard let input = fields.input, let format = fields.kind.format else { return nil }
            let target = CollectionNamespace(database: database, collection: fields.collection.trimmingCharacters(in: .whitespaces))
            return (fields.inputName, ImportJob(input: input, format: format, csv: fields.csv, target: target, mode: mode, stopsAtFirstError: stopsAtFirstError))
        }
    }

    /// "customers" for customers.csv, "orders" for orders.bson.gz.
    static func collectionName(for url: URL) -> String {
        var name = url.deletingPathExtension().lastPathComponent
        if name.hasSuffix(".bson") || name.hasSuffix(".json") { name = String(name.dropLast(5)) }
        let allowed = name.unicodeScalars.map { CharacterSet(charactersIn: "$\0").contains($0) ? "_" : String($0) }.joined()
        return allowed.isEmpty ? "imported" : allowed
    }

    /// Reads the start of the source for the preview (and for CSV, its columns).
    func read() {
        readTask?.cancel()
        problem = nil
        isReading = true
        let kind = kind
        let input = input
        let csv = csv
        let dumpURL = dumpURL
        readTask = Task {
            defer { isReading = false }
            do {
                switch kind {
                case .csv:
                    guard let input else { return }
                    let analysis = try await offMain { try CSVImport.analyze(input, options: csv) }
                    guard !Task.isCancelled else { return }
                    self.analysis = analysis
                    self.csv.columns = analysis.columns
                    if pane == .documents, self.csv.columns.count > 0, self.preview == nil { pane = .columns }
                case .json, .bson:
                    guard let input, let format = kind.format else { return }
                    let preview = try await offMain { try ImportPreview.read(input, format: format) }
                    guard !Task.isCancelled else { return }
                    self.preview = preview
                    pane = .documents
                case .dump:
                    guard let dumpURL else { return }
                    let folder = try await offMain { try DumpFolder.read(dumpURL) }
                    guard !Task.isCancelled else { return }
                    dump = folder
                    dumpChoices = folder.collections.map { DumpChoice(source: $0, database: $0.database, collection: $0.name) }
                    if folder.collections.isEmpty { problem = "The folder holds no dump: no .bson or .metadata.json files." }
                }
            } catch {
                guard !Task.isCancelled else { return }
                problem = OpenConnection.message(error)
            }
        }
    }

    /// A CSV option changed: read again with it (columns keep the names and types chosen).
    func csvChanged(resettingColumns: Bool = false) {
        if resettingColumns { csv.columns = [] }
        read()
    }

    func kindChanged() {
        analysis = nil
        preview = nil
        if kind == .dump, dumpURL == nil {
            problem = "Choose a dump folder."
            return
        }
        read()
    }

    // MARK: Saving as a task

    /// A file or a dump folder can be imported again; the clipboard can't.
    var canSaveAsTask: Bool {
        guard canImport, !isMany else { return false }
        if kind == .dump { return dumpURL != nil }
        if case .file = input { return true }
        return false
    }

    func saveAsTask() {
        guard canSaveAsTask else { return }
        let parent = closer.window?.sheetParent
        do {
            let job: TaskDefinition.Job
            let name: String
            if kind == .dump, let dumpURL {
                let items = dumpChoices.filter(\.isIncluded).map {
                    RestoreTask.Item(database: $0.source.database, collection: $0.source.name, target: CollectionNamespace(database: $0.database, collection: $0.collection))
                }
                job = .restore(RestoreTask(connectionID: connection.id, folder: try TaskLocation(url: dumpURL, isFolder: true), items: items, mode: mode,
                                           restoresIndexes: restoresIndexes, restoresOptions: restoresOptions, stopsAtFirstError: stopsAtFirstError))
                name = "Restore \(dumpURL.lastPathComponent)"
            } else if case .file(let url) = input, let format = kind.format {
                let target = CollectionNamespace(database: database.trimmingCharacters(in: .whitespaces), collection: collection.trimmingCharacters(in: .whitespaces))
                job = .importData(ImportTask(connectionID: connection.id, source: try TaskLocation(url: url, isFolder: false), format: format, csv: csv,
                                             target: target, mode: mode, stopsAtFirstError: stopsAtFirstError))
                name = "Import \(url.lastPathComponent)"
            } else {
                return
            }
            closer.close()
            app.tasks.saveNew(job, suggestedName: name, over: parent)
        } catch {
            problem = OpenConnection.message(error)
        }
    }

    // MARK: Importing

    func importDocuments() {
        guard canImport else { return }
        let session = session
        let connection = connection
        if isMany {
            let jobs = manyJobs()
            let database = database.trimmingCharacters(in: .whitespaces)
            let targets = Set(jobs.map(\.job.target))
            let stopsAtFirstError = stopsAtFirstError
            app.operations.start("Import \(jobs.count) files", detail: "into \(database)", symbol: "square.and.arrow.down", connections: [connection.id],
                                 partsTitle: "Files") { stop, progress in
                try await ImportJob.run(jobs, session: session, stopsAtFirstError: stopsAtFirstError, stop: stop, progress: progress)
            } finished: { _ in
                Self.refresh(databases: [database], in: connection)
                for model in connection.workspace?.tabs.compactMap(\.collection) ?? [] where targets.contains(model.namespace) && model.connection === connection {
                    model.refresh()
                }
            }
            closer.close()
            return
        }
        if kind == .dump, let dump {
            let items = dumpChoices.filter(\.isIncluded).map {
                DumpImportJob.Item(source: $0.source, target: CollectionNamespace(database: $0.database, collection: $0.collection))
            }
            let job = DumpImportJob(items: items, mode: mode, restoresIndexes: restoresIndexes, restoresOptions: restoresOptions,
                                    stopsAtFirstError: stopsAtFirstError)
            let databases = items.map(\.target.database).uniqueByScalars()
            app.operations.start("Restore \(dump.url.lastPathComponent)", detail: "\(items.count) \(items.count == 1 ? "collection" : "collections") into \(connection.name)",
                                 symbol: "square.and.arrow.down.on.square", connections: [connection.id]) { stop, progress in
                try await job.run(session: session, stop: stop, progress: progress)
            } finished: { _ in
                Self.refresh(databases: databases, in: connection)
            }
            closer.close()
            return
        }
        guard let input, let format = kind.format else { return }
        let target = CollectionNamespace(database: database.trimmingCharacters(in: .whitespaces), collection: collection.trimmingCharacters(in: .whitespaces))
        let job = ImportJob(input: input, format: format, csv: csv, target: target, mode: mode, stopsAtFirstError: stopsAtFirstError)
        app.operations.start("Import \(inputName)", detail: "into \(target.description)", symbol: "square.and.arrow.down",
                             connections: [connection.id]) { stop, progress in
            try await job.run(session: session, stop: stop, progress: progress)
        } finished: { _ in
            Self.refresh(databases: [target.database], in: connection)
            for model in connection.workspace?.tabs.compactMap(\.collection) ?? [] where model.namespace == target && model.connection === connection {
                model.refresh()
            }
        }
        closer.close()
    }

    /// Lists the databases again (an import may make one) and the collections of those written to, in the
    /// connection's window.
    static func refresh(databases: [String], in connection: OpenConnection) {
        Task {
            for database in databases where connection.database(database) == nil { connection.addDatabaseNode(database) }
            await connection.loadDatabases()
            for database in databases { await connection.database(database)?.loadCollections() }
            connection.treeChanged()
        }
    }
}

private struct ImportSheetView: View {
    @Bindable var state: ImportSheetState
    @State private var isDropTarget = false

    var body: some View {
        VStack(spacing: 0) {
            sourceBar
            Divider()
            HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if state.isMany { filesSection }
                        if state.kind == .csv { csvSection }
                        if state.kind == .dump { dumpSection } else { targetSection }
                        modeSection
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 360)
                Divider()
                previewArea
            }
            Divider()
            HStack {
                if let problem = state.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.db(11.5)).foregroundStyle(Theme.danger).lineLimit(2)
                }
                Spacer()
                Button("Save as Task…") { state.saveAsTask() }
                    .disabled(!state.canSaveAsTask)
                    .help("Save this import to run again from Tasks, now or on a schedule")
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button(state.isMany ? "Import \(state.files.count) Files" : state.kind == .dump ? "Restore" : "Import") { state.importDocuments() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!state.canImport)
            }
            .padding(14)
        }
        // A file of several is shown afresh, so its settings don't read as changes to the one before.
        .id(state.selectedFileID)
        .frame(minWidth: 820, minHeight: 560)
        .background(isDropTarget ? Theme.dropTarget : .clear)
        .onDrop(of: [.fileURL], isTargeted: $isDropTarget) { providers in
            ImportFilePicking.takeDrop(providers) { urls in
                if state.isMany { state.add(urls) } else { state.open(urls) }
            }
        }
    }

    private var filesSection: some View {
        ImportFilesSection(
            rows: state.fileRows, selection: Binding(get: { state.selectedFileID }, set: { state.selectFile($0) }),
            summary: ImportPlanText.summary(state.planItems, concurrency: state.concurrency), explanation: state.planExplanation,
            hint: "Click a file to see it, and to set its format and collection. The database and what happens to documents already there are for every file.",
            add: {
                ImportFilePicking.choose(message: "Choose JSON, CSV or BSON files to add.", prompt: "Add", over: state.closer.window) { urls in state.add(urls) }
            },
            remove: { state.removeFile($0) }
        )
    }

    private var sourceBar: some View {
        HStack(spacing: 10) {
            Image(systemName: state.kind == .dump ? "folder" : "doc.text")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(state.isMany ? "\(state.files.count) files" : state.inputName.isEmpty ? "Choose a file to import" : state.inputName)
                    .font(.db(14, .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    if state.isMany {
                        Text(state.planItems.reduce(Int64(0)) { $0 + $1.bytes }.fileSize)
                        Text("· showing \(state.inputName)").lineLimit(1).truncationMode(.middle)
                    } else if let size = state.inputSize {
                        Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                    }
                    Text("into \(state.connection.name)")
                }
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
            }
            if state.isReading { ProgressView().controlSize(.small) }
            Spacer()
            Picker("Format", selection: $state.kind) {
                ForEach(ImportSheetState.Kind.allCases.filter { !state.isMany || $0 != .dump }) { kind in Text(kind.rawValue).tag(kind) }
            }
            .labelsHidden()
            .fixedSize()
            .onChange(of: state.kind) { _, _ in state.kindChanged() }
            Button("Choose…") { state.chooseFile() }
                .help("Choose one file or several, or a dump folder")
            Button("Paste") { state.pasteFromClipboard() }
                .help(state.isMany ? "Add the clipboard’s JSON or CSV text to the files" : "Import JSON or CSV text from the clipboard")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    // MARK: Options

    @ViewBuilder private var csvSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(state.isMany ? "CSV · \(state.inputName)" : "CSV")
            Picker("Delimiter", selection: Binding(get: { state.csv.delimiter ?? "" }, set: { state.csv.delimiter = $0.isEmpty ? nil : $0 })) {
                Text("Detect" + (state.csv.delimiter == nil ? detectedDelimiter : "")).tag("")
                Text("Comma").tag(",")
                Text("Semicolon").tag(";")
                Text("Tab").tag("\t")
                Text("Pipe (|)").tag("|")
            }
            .onChange(of: state.csv.delimiter) { _, _ in state.csvChanged(resettingColumns: true) }
            Toggle("The first row names the columns", isOn: $state.csv.hasHeader)
                .onChange(of: state.csv.hasHeader) { _, _ in state.csvChanged(resettingColumns: true) }
            Stepper("Skip \(state.csv.skippedLines) \(state.csv.skippedLines == 1 ? "line" : "lines") at the start", value: $state.csv.skippedLines, in: 0...1000)
                .onChange(of: state.csv.skippedLines) { _, _ in state.csvChanged(resettingColumns: true) }
            Picker("Empty cells", selection: $state.csv.emptyCells) {
                Text("Leave the field out").tag(CSVImportOptions.EmptyCells.omit)
                Text("null").tag(CSVImportOptions.EmptyCells.null)
                Text("An empty string").tag(CSVImportOptions.EmptyCells.emptyString)
            }
            .onChange(of: state.csv.emptyCells) { _, _ in state.csvChanged() }
            Picker("Trim spaces", selection: $state.csv.trimming) {
                Text("Don’t trim").tag(CSVImportOptions.Trimming.none)
                Text("Leading").tag(CSVImportOptions.Trimming.leading)
                Text("Trailing").tag(CSVImportOptions.Trimming.trailing)
                Text("Both").tag(CSVImportOptions.Trimming.both)
            }
            .onChange(of: state.csv.trimming) { _, _ in state.csvChanged() }
            Toggle("Names with dots make embedded documents", isOn: $state.csv.nestsDottedNames)
                .onChange(of: state.csv.nestsDottedNames) { _, _ in state.csvChanged() }
            Toggle("Numbered names (tags.0, tags.1) make arrays", isOn: $state.csv.makesArrays)
                .onChange(of: state.csv.makesArrays) { _, _ in state.csvChanged() }
        }
        .toggleStyle(.checkbox)
    }

    private var detectedDelimiter: String {
        guard let delimiter = state.analysis?.delimiter else { return "" }
        let name = switch delimiter {
        case ",": "comma"
        case ";": "semicolon"
        case "\t": "tab"
        case "|": "pipe"
        default: "“\(delimiter)”"
        }
        return " (\(name))"
    }

    @ViewBuilder private var targetSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Into")
            FieldRow("Database") {
                ComboField(text: $state.database, choices: state.databaseNames, placeholder: "Database")
            }
            FieldRow("Collection") {
                ComboField(text: $state.collection, choices: state.collectionNames, placeholder: "Collection")
            }
            Text(collectionNote)
                .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var collectionNote: String {
        let exists = state.collectionNames.containsByScalars(state.collection)
        guard state.isMany else { return exists ? "The collection exists: the documents are added to it." : "A new collection is made." }
        return "\(state.inputName) goes into " + (exists ? "a collection that exists: its documents are added to it." : "a new collection.")
    }

    @ViewBuilder private var dumpSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Collections")
            if state.dumpChoices.isEmpty {
                Text("Nothing to restore.").font(.db(12)).foregroundStyle(Theme.textSecondary)
            } else {
                List {
                    ForEach($state.dumpChoices) { $choice in
                        HStack(spacing: 6) {
                            Toggle("", isOn: $choice.isIncluded).labelsHidden().toggleStyle(.checkbox)
                            Image(systemName: choice.source.isView ? "eye" : "tablecells").foregroundStyle(Theme.accent).frame(width: 14)
                            TextField("Database", text: $choice.database).textFieldStyle(.plain).frame(width: 90)
                            Text(".").foregroundStyle(Theme.textTertiary)
                            TextField("Collection", text: $choice.collection).textFieldStyle(.plain)
                            Spacer(minLength: 2)
                            Text(choice.source.isView ? "view" : ByteCountFormatter.string(fromByteCount: choice.source.bytes, countStyle: .file))
                                .font(.db(10.5)).foregroundStyle(Theme.textTertiary)
                        }
                        .font(.db(12))
                    }
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .frame(height: 200)
                Text("Click a name to restore it under another one.").font(.db(10.5)).foregroundStyle(Theme.textTertiary)
            }
            Toggle("Restore indexes", isOn: $state.restoresIndexes).toggleStyle(.checkbox)
            Toggle("Restore options (validation rules, collation, capped and time-series settings)", isOn: $state.restoresOptions)
                .toggleStyle(.checkbox)
            Text("Views are always restored as views.").font(.db(11)).foregroundStyle(Theme.textTertiary).padding(.leading, 20)
        }
    }

    @ViewBuilder private var modeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("When documents are already there")
            Picker("Mode", selection: $state.mode) {
                Text("Add the documents, skipping any whose _id is there").tag(InsertionMode.insert)
                Text("Add the documents, replacing any with the same _id").tag(InsertionMode.upsert)
                Text("Drop the collection first, then add them").tag(InsertionMode.dropFirst)
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
            Toggle("Stop at the first document that can’t be imported", isOn: $state.stopsAtFirstError).toggleStyle(.checkbox)
            Text("The import runs in the background: its progress shows in Operations.")
                .font(.db(11)).foregroundStyle(Theme.textTertiary)
        }
    }

    // MARK: Preview

    private var previewArea: some View {
        VStack(spacing: 0) {
            HStack {
                if state.kind == .csv {
                    Picker("Show", selection: $state.pane) {
                        Text("Columns").tag(ImportSheetState.Pane.columns)
                        Text("Documents").tag(ImportSheetState.Pane.documents)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                } else {
                    Text("Preview").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                if let summary = state.kind == .csv ? nil : state.preview?.summary {
                    Text(summary).font(.db(10.5)).foregroundStyle(Theme.textTertiary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
            if state.kind == .csv && state.pane == .columns {
                CSVColumnsEditor(state: state)
            } else if state.kind == .dump {
                dumpPreview
            } else {
                CodeEditor(text: .constant(documentsText), isEditable: false, wraps: false)
            }
            if !state.previewIssues.isEmpty {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(state.previewIssues.prefix(20).enumerated()), id: \.offset) { _, issue in
                            Text("\(issue.location): \(issue.message)").font(.db(11)).foregroundStyle(Theme.warning)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 90)
            }
        }
        .background(Theme.surface)
    }

    private var documentsText: String {
        let documents = state.previewDocuments
        guard !documents.isEmpty else { return state.isReading ? "" : "No documents to show." }
        return CopyText.documents(documents)
    }

    private var dumpPreview: some View {
        let included = state.dumpChoices.filter(\.isIncluded)
        return ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(included) { choice in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(choice.source.id.text) → \(choice.database).\(choice.collection)").font(.code(11.5))
                        if let metadata = choice.source.metadata {
                            Text("\(metadata.indexes.count) \(metadata.indexes.count == 1 ? "index" : "indexes")"
                                 + (metadata.options.isEmpty ? "" : ", options: " + metadata.options.keys.joined(separator: ", ")))
                                .font(.db(11)).foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A CSV import's columns: whether each is imported, the field it becomes, and its type.
private struct CSVColumnsEditor: View {
    @Bindable var state: ImportSheetState

    var body: some View {
        Table($state.csv.columns) {
            TableColumn("") { $column in
                Toggle("", isOn: $column.isIncluded).labelsHidden().toggleStyle(.checkbox)
                    .onChange(of: column.isIncluded) { _, _ in state.csvChanged() }
            }
            .width(24)
            TableColumn("Field") { $column in
                TextField("Field", text: $column.name)
                    .textFieldStyle(.plain)
                    .font(.code(11.5))
                    .onSubmit { state.csvChanged() }
            }
            TableColumn("Type") { $column in
                Picker("Type", selection: $column.type) {
                    ForEach(CSVValueType.allChoices, id: \.self) { type in Text(type.displayName).tag(type) }
                }
                .labelsHidden()
                .onChange(of: column.type) { _, _ in state.csvChanged() }
            }
            .width(min: 150, ideal: 180)
            TableColumn("First values") { $column in
                Text(sample(column.index)).font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
        }
    }

    private func sample(_ index: Int) -> String {
        (state.analysis?.rows ?? []).prefix(3).compactMap { $0.indices.contains(index) ? $0[index] : nil }.joined(separator: ", ")
    }
}

/// A text field with a menu of suggestions beside it.
struct ComboField: View {
    @Binding var text: String
    let choices: [String]
    var placeholder = ""

    var body: some View {
        HStack(spacing: 4) {
            TextField(placeholder, text: $text).textFieldStyle(.roundedBorder)
            if !choices.isEmpty {
                Menu {
                    // By the names' scalars: of two that differ only in how an accent is written, each is a choice.
                    ForEach(choices, id: \.scalarName) { choice in Button(choice) { text = choice } }
                } label: {
                    Image(systemName: "chevron.down")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
        }
    }
}
