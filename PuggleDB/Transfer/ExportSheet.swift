import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// The Export sheet (File ▸ Export…): documents out of MongoDB as JSON, CSV or a dump folder, to a file or the
/// clipboard. The source is a whole collection, a query's or an aggregation's results, the selected documents, or
/// several collections of a database. The export itself runs in the background, in Operations.
@MainActor
enum ExportSheet {
    static func show(_ choices: [ExportSheetState.SourceChoice], name: String, connection: OpenConnection, app: AppModel, over window: NSWindow?) {
        guard let session = connection.session, !choices.isEmpty else { return }
        let closer = SheetCloser()
        let state = ExportSheetState(choices: choices, name: name, connection: connection, session: session, app: app, closer: closer)
        let host = NSHostingController(rootView: ExportSheetView(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Export"
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(NSSize(width: 760, height: 640))
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
        state.sourceChanged()
    }
}

@MainActor
@Observable
final class ExportSheetState {
    /// One thing the sheet can export: "The query’s results (1,204)", "The selected documents (3)", "The whole collection".
    struct SourceChoice: Identifiable {
        let id = UUID()
        var title: String
        var source: ExportSource
    }

    enum FormatKind: String, CaseIterable, Identifiable {
        case json = "JSON"
        case csv = "CSV"
        case dump = "BSON Dump"
        var id: Self { self }
    }

    enum Destination: String, CaseIterable, Identifiable {
        case file = "File"
        case clipboard = "Clipboard"
        var id: Self { self }
    }

    enum Delimiter: String, CaseIterable, Identifiable {
        case comma = "Comma"
        case semicolon = "Semicolon"
        case tab = "Tab"
        case pipe = "Pipe (|)"
        var id: Self { self }

        var text: String {
            switch self {
            case .comma: ","
            case .semicolon: ";"
            case .tab: "\t"
            case .pipe: "|"
            }
        }
    }

    struct FieldChoice: Identifiable, Hashable {
        var path: String
        var isIncluded = true
        /// The path, scalar by scalar: fields `é` and `e` with U+0301 are two rows.
        var id: ScalarName { ScalarName(path) }
    }

    let choices: [SourceChoice]
    /// The file's name without its extension: the collection's, or the database's for several.
    let name: String
    let connection: OpenConnection
    let session: any MongoSession
    let app: AppModel
    let closer: SheetCloser

    var choiceID: UUID
    /// For several collections: the ones chosen, of `collectionNames`, by their names' scalars (`é` and `e` with U+0301
    /// are two collections).
    var chosenCollections: Set<ScalarName> = []
    var format: FormatKind = .json
    var flavor: JSONExportFlavor = .relaxed
    var layout: JSONExportLayout = .documents
    var pretty = false
    var fields: [FieldChoice] = []
    var delimiter: Delimiter = .comma
    var lineEnding: CSVExportOptions.LineEnding = .lf
    var includesHeader = true
    var nullStyle: CSVExportOptions.NullStyle = .empty
    var destination: Destination = .file
    /// Saved as a task, each run writes files of its own, dated, instead of replacing the last run's.
    var datesTaskFiles = false
    private(set) var previewDocuments: [BSONDocument] = []
    private(set) var isLoadingPreview = false
    private(set) var isScanningFields = false
    private(set) var problem: String?
    @ObservationIgnored private var fieldsScannedFor: UUID?

    init(choices: [SourceChoice], name: String, connection: OpenConnection, session: any MongoSession, app: AppModel, closer: SheetCloser) {
        self.choices = choices
        self.name = name
        self.connection = connection
        self.session = session
        self.app = app
        self.closer = closer
        choiceID = choices[0].id
        if case .collections(let namespaces) = choices[0].source {
            chosenCollections = Set(namespaces.map { ScalarName(Self.listName($0, among: namespaces)) })
        }
    }

    var choice: SourceChoice { choices.first { $0.id == choiceID } ?? choices[0] }

    /// A collection's name in the list of several: its own, or with its database's ("shop.orders") when the collections
    /// are in more than one database.
    static func listName(_ namespace: CollectionNamespace, among namespaces: [CollectionNamespace]) -> String {
        let databases = Set(namespaces.map { ScalarName($0.database) })
        return databases.count > 1 ? namespace.description : namespace.collection
    }

    /// The collections of a several-collections source, in order, as the list names them.
    var collectionNames: [String] {
        if case .collections(let namespaces) = choice.source { namespaces.map { Self.listName($0, among: namespaces) } } else { [] }
    }

    var isSeveral: Bool { !collectionNames.isEmpty }

    /// The source as chosen: for several collections, only the ones ticked.
    var source: ExportSource {
        if case .collections(let namespaces) = choice.source {
            return .collections(namespaces.filter { chosenCollections.contains(ScalarName(Self.listName($0, among: namespaces))) })
        }
        return choice.source
    }

    var exportFormat: ExportFormat {
        switch format {
        case .json: .json(JSONExportOptions(flavor: flavor, layout: layout, pretty: pretty))
        case .csv: .csv(CSVExportOptions(fields: fields.filter(\.isIncluded).map(\.path), delimiter: delimiter.text, lineEnding: lineEnding,
                                         includesHeader: includesHeader, nullStyle: nullStyle))
        case .dump: .bsonDump
        }
    }

    /// Clipboard only works for text of one source.
    var canUseClipboard: Bool { format != .dump && !isSeveral }

    var preview: String {
        guard !previewDocuments.isEmpty else { return isLoadingPreview ? "" : "No documents." }
        if format == .csv, fields.allSatisfy({ !$0.isIncluded }) { return "Choose at least one field." }
        return ExportPreview.text(for: previewDocuments, format: exportFormat)
    }

    // MARK: Changes

    func sourceChanged() {
        problem = nil
        let source = choice.source
        let session = session
        isLoadingPreview = true
        Task {
            defer { isLoadingPreview = false }
            do {
                previewDocuments = try await Self.firstDocuments(of: source, session: session, limit: 5)
            } catch {
                previewDocuments = []
                problem = OpenConnection.message(error)
            }
            if format == .csv { scanFields() }
        }
    }

    func formatChanged() {
        if !canUseClipboard { destination = .file }
        if format == .csv, fieldsScannedFor != choiceID { scanFields() }
    }

    /// Finds the fields of the source's first documents (or all of them), for the CSV columns. Fields chosen before
    /// keep their place and whether they're included.
    func scanFields(all: Bool = false) {
        let source = isSeveral ? choice.source : choice.source
        let session = session
        fieldsScannedFor = choiceID
        isScanningFields = true
        Task {
            defer { isScanningFields = false }
            do {
                let paths = try await FieldScan.scan(source, session: session, limit: all ? nil : FieldScan.defaultLimit)
                let known = Set(fields.map(\.id))
                fields += paths.filter { !known.contains(ScalarName($0)) }.map { FieldChoice(path: $0) }
            } catch {
                problem = OpenConnection.message(error)
            }
        }
    }

    func addField(_ path: String) {
        let path = path.trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty, !fields.contains(where: { ScalarName.same($0.path, path) }) else { return }
        fields.append(FieldChoice(path: path))
    }

    func setAllFields(_ included: Bool) {
        for index in fields.indices { fields[index].isIncluded = included }
    }

    // MARK: Exporting

    /// Asks where (unless it's the clipboard), then starts the export in Operations and closes the sheet.
    func export() {
        problem = nil
        if isSeveral, chosenCollections.isEmpty { problem = "Choose at least one collection."; return }
        if format == .csv, !isSeveral, fields.allSatisfy({ !$0.isIncluded }) { problem = "Choose at least one field."; return }
        if destination == .clipboard {
            start(ExportJob(source: source, format: exportFormat, destination: .text), detail: "to the clipboard")
            return
        }
        let window = closer.window
        if format == .dump || isSeveral {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Export"
            panel.message = format == .dump
                ? "Choose the folder for the dump. Each database gets a folder in it, with a .bson and a .metadata.json file for each collection."
                : "Choose the folder to export to. Each collection is written to its own file."
            let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
                guard let self, response == .OK, let url = panel.url else { return }
                start(ExportJob(source: source, format: exportFormat, destination: .folder(url)), detail: "to \(url.lastPathComponent)")
            }
            if let window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
        } else {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "\(name).\(exportFormat.fileExtension)"
            panel.allowedContentTypes = format == .csv ? [.commaSeparatedText] : [.json]
            panel.allowsOtherFileTypes = true
            panel.canCreateDirectories = true
            panel.prompt = "Export"
            let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
                guard let self, response == .OK, let url = panel.url else { return }
                start(ExportJob(source: source, format: exportFormat, destination: .file(url)), detail: "to \(url.lastPathComponent)")
            }
            if let window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
        }
    }

    /// Whether the export can be saved as a task: a source a later run can read again, to a file or folder.
    var canSaveAsTask: Bool {
        if case .documents = choice.source { return false }
        return destination == .file
    }

    /// Asks where (as Export does), then saves the export as a task instead of running it.
    func saveAsTask() {
        problem = nil
        guard canSaveAsTask, let taskSource = Self.taskSource(source) else { return }
        let format = exportFormat
        let connectionID = connection.id
        let name = name
        let app = app
        let window = closer.window
        let save: (URL, Bool) -> Void = { [weak self] url, isFolder in
            do {
                let location = try TaskLocation(url: url, isFolder: isFolder, bookmarksFolder: !isFolder)
                let task = ExportTask(connectionID: connectionID, source: taskSource, format: format, destination: location,
                                      datesFileNames: self?.datesTaskFiles ?? false)
                let parent = window?.sheetParent
                self?.closer.close()
                app.tasks.saveNew(.export(task), suggestedName: "Export \(name)", over: parent)
            } catch {
                self?.problem = OpenConnection.message(error)
            }
        }
        // A folder either way: a task that writes one file keeps the folder (and the file's name), so each run can
        // write it there again.
        let writesFolder = format == .bsonDump || isSeveral
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = writesFolder ? "Choose the folder the task exports to."
            : "Choose the folder the task writes \(name).\(format.fileExtension) to."
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let folder = panel.url else { return }
            save(writesFolder ? folder : folder.appendingPathComponent("\(name).\(format.fileExtension)"), writesFolder)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    /// An export's source as a task keeps it: a find as the query bar's text, an aggregation as its stages.
    static func taskSource(_ source: ExportSource) -> ExportTask.Source? {
        switch source {
        case .collection(let namespace): .collection(namespace)
        case .query(let namespace, let spec): .query(namespace, QueryText(spec: spec))
        case .aggregation(let namespace, let pipeline, let options):
            .aggregation(namespace, AggregationQuery(stages: pipeline.map(PipelineStage.init(document:)), options: options))
        case .collections(let namespaces): .collections(namespaces)
        case .documents: nil
        }
    }

    private func start(_ job: ExportJob, detail: String) {
        if let problem = job.problem {
            self.problem = problem
            return
        }
        let session = session
        let toClipboard = destination == .clipboard
        app.operations.start("Export \(name)", detail: detail, symbol: "square.and.arrow.up", connections: [connection.id]) { stop, progress in
            try await job.run(session: session, stop: stop, progress: progress)
        } finished: { report in
            if toClipboard, let text = report.text, !report.wasStopped {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
        closer.close()
    }

    /// The first documents a source gives, for the preview.
    static func firstDocuments(of source: ExportSource, session: any MongoSession, limit: Int) async throws -> [BSONDocument] {
        switch source {
        case .collection(let namespace):
            return try await session.page(of: namespace, spec: QuerySpec(), window: PageWindow(skip: 0, limit: limit)).documents
        case .query(let namespace, let spec):
            let window = PageWindow(skip: spec.skip, limit: min(limit, spec.limit.flatMap { $0 > 0 ? $0 : nil } ?? limit))
            return try await session.page(of: namespace, spec: spec, window: window).documents
        case .aggregation(let namespace, let pipeline, let options):
            guard !CommandBuilder.pipelineWrites(pipeline) else { return [] }
            return try await session.aggregatePage(namespace, pipeline: pipeline, options: options, window: PageWindow(skip: 0, limit: limit)).documents
        case .documents(let documents, _):
            return Array(documents.prefix(limit))
        case .collections(let namespaces):
            guard let first = namespaces.first else { return [] }
            return try await session.page(of: first, spec: QuerySpec(), window: PageWindow(skip: 0, limit: limit)).documents
        }
    }
}

private struct ExportSheetView: View {
    @Bindable var state: ExportSheetState
    @State private var newField = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Export \(state.name)").font(.db(16, .bold))
                Text(state.connection.name).font(.db(12)).foregroundStyle(Theme.textSecondary)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 10)
            HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        sourceSection
                        formatSection
                        destinationSection
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 380)
                Divider()
                previewSection
            }
            Divider()
            HStack {
                if let problem = state.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.db(11.5))
                        .foregroundStyle(Theme.danger)
                        .lineLimit(2)
                }
                Spacer()
                Button("Save as Task…") { state.saveAsTask() }
                    .disabled(!state.canSaveAsTask)
                    .help("Save this export to run again from Tasks, now or on a schedule")
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button(state.destination == .clipboard ? "Copy" : "Export…") { state.export() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(minWidth: 720, minHeight: 560)
    }

    // MARK: Sections

    @ViewBuilder private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Documents")
            if state.choices.count > 1 {
                Picker("Documents", selection: $state.choiceID) {
                    ForEach(state.choices) { choice in Text(choice.title).tag(choice.id) }
                }
                .labelsHidden()
                .pickerStyle(.radioGroup)
                .onChange(of: state.choiceID) { _, _ in state.sourceChanged() }
            } else {
                Text(state.choices[0].title).font(.db(12.5))
            }
            if state.isSeveral {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Collections").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Button("All") { state.chosenCollections = Set(state.collectionNames.map(ScalarName.init)) }.buttonStyle(.link)
                        Button("None") { state.chosenCollections = [] }.buttonStyle(.link)
                    }
                    .font(.db(11.5))
                    List(state.collectionNames.map(ScalarName.init), id: \.self) { name in
                        Toggle(name.text, isOn: Binding(
                            get: { state.chosenCollections.contains(name) },
                            set: { on in if on { state.chosenCollections.insert(name) } else { state.chosenCollections.remove(name) } }
                        ))
                        .toggleStyle(.checkbox)
                        .font(.db(12))
                    }
                    .listStyle(.bordered(alternatesRowBackgrounds: true))
                    .frame(height: 140)
                }
            }
        }
    }

    @ViewBuilder private var formatSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle("Format")
            Picker("Format", selection: $state.format) {
                ForEach(ExportSheetState.FormatKind.allCases) { kind in Text(kind.rawValue).tag(kind) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .onChange(of: state.format) { _, _ in state.formatChanged() }
            switch state.format {
            case .json:
                Picker("Style", selection: $state.flavor) {
                    Text("Relaxed Extended JSON").tag(JSONExportFlavor.relaxed)
                    Text("Canonical Extended JSON").tag(JSONExportFlavor.canonical)
                    Text("Shell syntax").tag(JSONExportFlavor.shell)
                }
                Text(flavorNote).font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                Picker("Layout", selection: $state.layout) {
                    Text("Documents one after another").tag(JSONExportLayout.documents)
                    Text("One JSON array").tag(JSONExportLayout.array)
                }
                Toggle("Indented, a field per line", isOn: $state.pretty).toggleStyle(.checkbox)
            case .csv:
                csvOptions
            case .dump:
                Text("A folder with a folder for each database, holding a .bson file of documents and a .metadata.json file of options and indexes for each collection. Views are kept as views.")
                    .font(.db(11.5))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var flavorNote: String {
        switch state.flavor {
        case .relaxed: "Plain JSON numbers and strings where they can’t be mistaken; what most tools read."
        case .canonical: "Every value carries its type, so nothing is guessed when it’s read back."
        case .shell: "ObjectId(…), ISODate(…) and NumberLong(…), as the JSON view writes them. Reads back exactly in PuggleDB and the MongoDB shell."
        }
    }

    @ViewBuilder private var csvOptions: some View {
        if state.isSeveral {
            Text("Each collection’s columns are the fields of its first \(FieldScan.defaultLimit.formatted()) documents.")
                .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Columns").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    if state.isScanningFields { ProgressView().controlSize(.mini) }
                    Spacer()
                    Button("All") { state.setAllFields(true) }.buttonStyle(.link)
                    Button("None") { state.setAllFields(false) }.buttonStyle(.link)
                    Button("Scan All Documents") { state.scanFields(all: true) }
                        .buttonStyle(.link)
                        .help("Find the fields of every document, not just the first \(FieldScan.defaultLimit.formatted())")
                }
                .font(.db(11.5))
                List {
                    ForEach($state.fields) { $field in
                        Toggle(field.path, isOn: $field.isIncluded).toggleStyle(.checkbox).font(.code(11.5))
                    }
                    .onMove { state.fields.move(fromOffsets: $0, toOffset: $1) }
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .frame(height: 160)
                HStack {
                    TextField("Add a field (address.city)", text: $newField)
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11.5))
                        .onSubmit { state.addField(newField); newField = "" }
                    Button("Add") { state.addField(newField); newField = "" }.disabled(newField.isEmpty)
                }
                Text("Drag columns to reorder them.").font(.db(10.5)).foregroundStyle(Theme.textTertiary)
            }
        }
        Picker("Delimiter", selection: $state.delimiter) {
            ForEach(ExportSheetState.Delimiter.allCases) { delimiter in Text(delimiter.rawValue).tag(delimiter) }
        }
        Picker("Line endings", selection: $state.lineEnding) {
            Text("macOS and Linux (LF)").tag(CSVExportOptions.LineEnding.lf)
            Text("Windows (CRLF)").tag(CSVExportOptions.LineEnding.crlf)
        }
        Picker("Empty values", selection: $state.nullStyle) {
            Text("Empty cell").tag(CSVExportOptions.NullStyle.empty)
            Text("The word null").tag(CSVExportOptions.NullStyle.text)
        }
        Toggle("A first row naming the columns", isOn: $state.includesHeader).toggleStyle(.checkbox)
    }

    @ViewBuilder private var destinationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Export To")
            Picker("Export to", selection: $state.destination) {
                Text(state.format == .dump || state.isSeveral ? "A folder" : "A file").tag(ExportSheetState.Destination.file)
                Text("The clipboard").tag(ExportSheetState.Destination.clipboard)
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
            .disabled(!state.canUseClipboard)
            Text("The export runs in the background: its progress shows in Operations.")
                .font(.db(11)).foregroundStyle(Theme.textTertiary)
            Toggle("Saved as a task, each run writes its own files, with the date in their names", isOn: $state.datesTaskFiles)
                .toggleStyle(.checkbox)
                .font(.db(11.5))
                .disabled(!state.canSaveAsTask)
        }
    }

    private var previewSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Preview").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                if state.isLoadingPreview { ProgressView().controlSize(.mini) }
                Spacer()
                Text("The first \(state.previewDocuments.count) documents").font(.db(10.5)).foregroundStyle(Theme.textTertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
            CodeEditor(text: .constant(state.preview), isEditable: false, wraps: false, highlights: state.format != .csv)
        }
        .background(Theme.surface)
    }
}

/// A small uppercase-free section heading inside a sheet.
struct SectionTitle: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text).font(.db(12, .semibold)).foregroundStyle(Theme.textPrimary)
    }
}
