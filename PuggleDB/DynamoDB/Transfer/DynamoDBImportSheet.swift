import AppKit
import PuggleDBKit
import SwiftUI

/// Import Items… (File, ⇧⌘I, in a DynamoDB window): a file (or the clipboard's text) of DynamoDB JSON, plain JSON or
/// CSV, gzip-compressed or not, written into a table with BatchWriteItem. The format is found from the file; a CSV's
/// delimiter is found too, and each column can be given a type (the table's key attributes take the key's own type). An
/// item already there is replaced, or kept as it is. The preview shows the first items as they'd be written, and the
/// ones that don't read. On a provisioned table it keeps to a share of the write capacity. The import runs in
/// Operations, and can be saved as a task.
@MainActor
enum DynamoDBImportSheet {
    /// The sheet opened last, while it's there: for the self-test.
    static weak var shown: DynamoDBImportState?

    /// Opens the sheet on a connection's table (the explorer's selection), with a file when one was dropped.
    @discardableResult
    static func show(connection: DynamoDBOpenConnection, table: String?, file: URL? = nil, over window: NSWindow?) -> DynamoDBImportState? {
        guard connection.session != nil, let app = connection.workspace?.app else { return nil }
        guard !connection.isReadOnly else {
            tell("“\(connection.name)” is read-only.", "PuggleDB never writes to a read-only connection.", over: window)
            return nil
        }
        let closer = SheetCloser()
        let state = DynamoDBImportState(connection: connection, table: table ?? connection.tables?.first ?? "", app: app, closer: closer)
        DynamoDBSheets.show(DynamoDBImportView(state: state), title: "Import Items", size: NSSize(width: 900, height: 640), closer: closer, over: window)
        shown = state
        if let file { state.use(file) }
        Task { await state.readTable() }
        return state
    }
}

@MainActor
@Observable
final class DynamoDBImportState {
    let app: AppModel
    let closer: SheetCloser
    let connection: DynamoDBOpenConnection
    var tableName: String
    /// The file chosen; nil until one is (or for the clipboard).
    private(set) var file: URL?
    /// The clipboard's text, when that's what's imported.
    private(set) var pasted: String?
    var format: DynamoDBFileFormat = .dynamoDBJSON
    /// The CSV's delimiter; empty to find it.
    var delimiter = ""
    var hasHeader = true
    /// The CSV's columns when it has no header, separated by commas.
    var columnNamesText = ""
    var types: [String: DynamoDBCSVColumnType] = [:]
    var emptyCells: DynamoDBCSVEmptyCells = .omit
    var mode: DynamoDBImportMode = .replace
    var stopsAtFirstError = false
    /// The share of a provisioned table's write capacity the import uses.
    var capacityShare = 0.5
    /// The table as DescribeTable read it: its keys, for CSV's key types and the preview.
    private(set) var table: DynamoDBTableDescription?
    private(set) var preview = ""
    private(set) var previewNote: String?
    private(set) var columns: [String] = []
    private(set) var foundDelimiter = ""
    private(set) var isLoadingPreview = false
    private(set) var problem: String?
    @ObservationIgnored private var previewTask: Task<Void, Never>?

    init(connection: DynamoDBOpenConnection, table: String, app: AppModel, closer: SheetCloser) {
        self.connection = connection
        tableName = table
        self.app = app
        self.closer = closer
    }

    var input: ImportInput? {
        if let file { return .file(file) }
        return pasted.map { .text($0) }
    }

    var sourceTitle: String {
        if let file { return file.lastPathComponent }
        if pasted != nil { return "The clipboard’s text" }
        return "No file chosen"
    }

    var csvOptions: DynamoDBCSVImportOptions {
        let names = columnNamesText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        return DynamoDBCSVImportOptions(delimiter: delimiter, hasHeader: hasHeader, columnNames: hasHeader ? [] : names, types: types, emptyCells: emptyCells)
    }

    /// The table's key attributes, in words: "customerId (String) + orderDate (String)".
    var keyWords: String {
        guard let table else { return "" }
        let types = Dictionary(table.attributeDefinitions.map { ($0.attributeName, $0.attributeType) }) { first, _ in first }
        return table.keyAttributeNames.map { name in name + (types[name].map { " (\($0.displayName))" } ?? "") }.joined(separator: " + ")
    }

    var writesProvisionedTable: Bool {
        guard let table else { return false }
        return (table.billingMode ?? "PROVISIONED") == "PROVISIONED" && (table.provisionedThroughput?.writeCapacityUnits ?? 0) > 0
    }

    // MARK: Choosing

    /// Imports a file: its format found from its name and start.
    func use(_ url: URL) {
        file = url
        pasted = nil
        problem = nil
        let detected = DynamoDBImportJob.detectFormat(.file(url))
        format = detected
        refreshPreview(after: .zero)
    }

    /// Imports the clipboard's text.
    func usePasteboard() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            problem = "The clipboard has no text."
            return
        }
        pasted = text
        file = nil
        problem = nil
        format = DynamoDBImportJob.detectFormat(.text(text))
        refreshPreview(after: .zero)
    }

    func chooseFile() {
        let window = closer.window
        Task {
            guard let url = await DynamoDBSheets.chooseFile(message: "Choose a file of DynamoDB JSON, JSON or CSV (or one of them compressed with gzip).",
                                                           over: window) else { return }
            use(url)
        }
    }

    /// Reads the table's keys (DescribeTable), for CSV's key types and the preview.
    func readTable() async {
        guard !tableName.isEmpty else { return }
        table = await connection.description(of: tableName)
        refreshPreview(after: .zero)
    }

    // MARK: Preview

    func refreshPreview(after delay: Duration = .milliseconds(300)) {
        previewTask?.cancel()
        guard let input else {
            preview = ""
            previewNote = "Choose a file to import."
            return
        }
        let format = format
        let options = csvOptions
        let table = table
        previewTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            isLoadingPreview = true
            defer { isLoadingPreview = false }
            do {
                let made = try await offMain { try DynamoDBImportJob.preview(input, format: format, csv: options, table: table) }
                guard !Task.isCancelled else { return }
                columns = made.columns
                foundDelimiter = made.delimiter
                preview = made.items.map { DynamoDBJSON.text($0) }.joined(separator: "\n")
                var notes = made.problems
                if made.items.isEmpty, notes.isEmpty { notes = ["The file holds no items."] }
                previewNote = notes.isEmpty ? nil : notes.joined(separator: "\n")
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                preview = ""
                previewNote = "The file couldn’t be read: \(OpenConnection.message(error))"
            }
        }
    }

    // MARK: Importing

    func check() -> Bool {
        problem = nil
        if connection.session == nil {
            problem = "“\(connection.name)” isn’t connected."
        } else if connection.isReadOnly {
            problem = "“\(connection.name)” is read-only."
        } else if tableName.isEmpty {
            problem = "Choose the table to import into."
        } else if input == nil {
            problem = "Choose a file to import."
        } else if format == .csv, !hasHeader, csvOptions.columnNames.allSatisfy(\.isEmpty) {
            problem = "Name the columns, since the file has no header."
        }
        return problem == nil
    }

    /// Asks before writing, then starts the import in Operations and closes the sheet. Nil when it can't run as chosen.
    @discardableResult
    func start() -> OperationsModel.Operation? {
        guard check(), let session = connection.session, let input else { return nil }
        let job = DynamoDBImportJob(input: input, tableName: tableName, format: format, csv: csvOptions, mode: mode, stopsAtFirstError: stopsAtFirstError,
                                    writeUnitsPerSecond: writesProvisionedTable ? DynamoDBCapacityPacer.share(capacityShare, of: table?.provisionedThroughput?.writeCapacityUnits) : nil)
        let title = "Import \(sourceTitle) into \(tableName)"
        let connection = connection
        let table = tableName
        let operation = app.operations.start(title, detail: "on \(connection.name)", symbol: "square.and.arrow.down", connections: [connection.id],
                                             unit: .dynamoDBItems) { stop, progress in
            try await job.run(on: session, stop: stop, progress: progress)
        } finished: { report in
            Task { await connection.describe(table) }
            DynamoDBTransferResults.show(report, title: title)
        }
        closer.close()
        return operation
    }

    // MARK: Saving as a task

    var canSaveAsTask: Bool { file != nil }

    /// The task the import would be.
    func task() throws -> DynamoDBImportTask {
        guard let file else { throw Problem(stringLiteral: "A task imports a file: choose one.") }
        return DynamoDBImportTask(connectionID: connection.id, tableName: tableName, source: try TaskLocation(url: file, isFolder: false), format: format,
                                  csv: csvOptions, mode: mode, stopsAtFirstError: stopsAtFirstError)
    }

    /// Saves the import as a task; `taskName` saves it without asking for a name.
    func saveAsTask(named taskName: String? = nil) {
        guard check() else { return }
        do {
            let task = try task()
            let parent = closer.window?.sheetParent
            closer.close()
            if let taskName {
                app.tasks.save(TaskDefinition(name: taskName, job: .dynamoDBImport(task)))
            } else {
                app.tasks.saveNew(.dynamoDBImport(task), suggestedName: "Import \(file?.deletingPathExtension().lastPathComponent ?? "items") into \(tableName)",
                                  over: parent)
            }
        } catch let error as Problem {
            problem = error.message
        } catch {
            problem = OpenConnection.message(error)
        }
    }
}

private struct DynamoDBImportView: View {
    @Bindable var state: DynamoDBImportState

    var body: some View {
        VStack(spacing: 0) {
            DynamoDBSheetHeader(title: "Import Items", subtitle: "into \(state.connection.name) · \(state.connection.place)", color: state.connection.color)
            HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        sourceSection
                        formatSection
                        targetSection
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 430)
                Divider()
                DynamoDBPreviewPane(title: "Preview, as DynamoDB JSON", text: state.preview, note: state.previewNote, isLoading: state.isLoadingPreview)
            }
            Divider()
            HStack {
                DynamoDBSheetProblem(text: state.problem)
                Spacer()
                Button("Save as Task…") { state.saveAsTask() }
                    .help(state.canSaveAsTask ? "Save this import to run again from Tasks, now or on a schedule" : "A task imports a file, not the clipboard")
                    .disabled(!state.canSaveAsTask)
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button("Import") { state.start() }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(minWidth: 800, minHeight: 560)
        .onChange(of: state.format) { _, _ in state.refreshPreview(after: .zero) }
        .onChange(of: state.delimiter) { _, _ in state.refreshPreview(after: .zero) }
        .onChange(of: state.hasHeader) { _, _ in state.refreshPreview(after: .zero) }
        .onChange(of: state.columnNamesText) { _, _ in state.refreshPreview() }
        .onChange(of: state.types) { _, _ in state.refreshPreview(after: .zero) }
        .onChange(of: state.emptyCells) { _, _ in state.refreshPreview(after: .zero) }
        .onChange(of: state.tableName) { _, _ in Task { await state.readTable() } }
    }

    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("From")
            HStack(spacing: 8) {
                Image(systemName: "doc").foregroundStyle(Theme.textSecondary).accessibilityHidden(true)
                Text(state.sourceTitle).font(.db(12.5)).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Choose File…") { state.chooseFile() }
                Button("Paste") { state.usePasteboard() }.help("Import the clipboard’s text")
            }
            DynamoDBSheetNote("A file compressed with gzip (.gz) is read as it is.")
        }
        .font(.db(12))
    }

    private var formatSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle("Format")
            Picker("Format", selection: $state.format) {
                ForEach(DynamoDBFileFormat.allCases, id: \.self) { format in Text(format.displayName).tag(format) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            switch state.format {
            case .dynamoDBJSON:
                DynamoDBSheetNote("An item a line, an array of items, a Scan’s reply, or an export’s {\"Item\": …} lines, every value with its type.")
            case .plainJSON:
                DynamoDBSheetNote("Ordinary JSON objects, a line each or in an array: strings, numbers (every digit kept), booleans, null, lists and maps.")
            case .csv:
                csvSection
            }
        }
        .toggleStyle(.checkbox)
        .font(.db(12))
    }

    private var csvSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            FieldRow("Delimiter", width: 70) {
                Picker("Delimiter", selection: $state.delimiter) {
                    Text(state.foundDelimiter.isEmpty ? "Find it" : "Find it (\(Self.delimiterName(state.foundDelimiter)))").tag("")
                    Text("Comma").tag(",")
                    Text("Semicolon").tag(";")
                    Text("Tab").tag("\t")
                }
                .labelsHidden()
                .fixedSize()
            }
            Toggle("The first row names the columns", isOn: $state.hasHeader)
            if !state.hasHeader {
                FieldRow("Columns", width: 70) {
                    TextField("pk, sk, name", text: $state.columnNamesText).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Column names")
                }
            }
            FieldRow("Empty cells", width: 70) {
                Picker("Empty cells", selection: $state.emptyCells) {
                    ForEach(DynamoDBCSVEmptyCells.allCases, id: \.self) { choice in Text(choice.displayName).tag(choice) }
                }
                .labelsHidden()
                .fixedSize()
            }
            if !state.columns.isEmpty {
                Text("Each column’s type").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(state.columns.filter { !$0.isEmpty }, id: \.self) { column in
                        HStack(spacing: 8) {
                            Text(column).font(.code(12)).lineLimit(1).frame(width: 150, alignment: .leading)
                            Picker(column, selection: Binding(get: { state.types[column] ?? .detect }, set: { state.types[column] = $0 })) {
                                ForEach(DynamoDBCSVColumnType.allCases, id: \.self) { type in Text(type.displayName).tag(type) }
                            }
                            .labelsHidden()
                            .fixedSize()
                            .accessibilityLabel("Type of \(column)")
                        }
                    }
                }
                DynamoDBSheetNote("Detect reads a number as a number, true and false as booleans, and JSON lists and maps as lists and maps; "
                    + "anything else is a string. The table’s key attributes always take the key’s own type.")
            }
        }
    }

    private static func delimiterName(_ delimiter: String) -> String {
        switch delimiter {
        case ",": "comma"
        case ";": "semicolon"
        case "\t": "tab"
        case "|": "bar"
        default: delimiter
        }
    }

    private var targetSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Into")
            Picker("Table", selection: $state.tableName) {
                ForEach(state.connection.tables ?? [], id: \.self) { table in Text(table).tag(table) }
            }
            .fixedSize()
            if !state.keyWords.isEmpty {
                Text("Its key: \(state.keyWords). Every item must have it.").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
            }
            Picker("Existing items", selection: $state.mode) {
                Text("Replace an item already there with the same key").tag(DynamoDBImportMode.replace)
                Text("Keep an item already there, skipping the file’s").tag(DynamoDBImportMode.skipExisting)
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
            Toggle("Stop at the first item that can’t be written", isOn: $state.stopsAtFirstError).toggleStyle(.checkbox)
            if state.writesProvisionedTable {
                HStack(spacing: 6) {
                    Text("Write capacity to use:").foregroundStyle(Theme.textSecondary)
                    DynamoDBCapacitySharePicker(share: $state.capacityShare, label: "Write capacity")
                }
            }
            DynamoDBSheetNote("Items are written 25 at a time; what DynamoDB doesn’t get to is sent again after a growing wait. "
                + "The import runs in the background: its progress shows in Operations.")
        }
        .font(.db(12))
    }
}
