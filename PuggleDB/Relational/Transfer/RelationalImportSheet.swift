import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// The SQL windows' Import sheet (File ▸ Import…, ⇧⌘I, or a file dropped on the explorer): a CSV, TSV or JSON file into a
/// table, one that's there or a new one made from the file's columns. It reads the start of the file to show its rows
/// and to guess each column's type in the kind's words, which can be changed; the file's columns are matched to the
/// table's by name, which can be changed too. The rows go in by the kind's bulk load or by INSERTs, in one transaction,
/// in Operations (`RelationalImportJob`); rows that can't go in are reported by row or line, and the rest go in. It can
/// be saved as a task.
@MainActor
enum RelationalImportSheet {
    /// Opens the sheet aimed at a table of `connection` (`table` in `schema` of `database`, there or to be made), with
    /// `file` read straight away, or a file chosen first.
    @discardableResult
    static func show(connection: RelationalOpenConnection, database: String?, schema: String?, table: String?, file: URL? = nil,
                     over window: NSWindow?) -> RelationalImportState? {
        guard let session = connection.session, let app = connection.workspace?.app else { return nil }
        let closer = SheetCloser()
        let state = RelationalImportState(connection: connection, session: session, database: database, schema: schema, table: table, app: app, closer: closer)
        RelationalTransferSheet.present("Import", size: NSSize(width: 960, height: 660), over: window, closer: closer, content: RelationalImportView(state: state))
        state.loadTargets()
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
final class RelationalImportState {
    enum Kind: String, CaseIterable, Identifiable {
        case csv = "CSV"
        case tsv = "TSV"
        case json = "JSON"
        var id: Self { self }
    }

    /// A column of the file, and what becomes of it.
    struct FileColumn: Identifiable, Hashable {
        let index: Int
        let name: String
        let guessedType: String
        /// Into a table that's there: the table's column it goes in; nil skips it.
        var mapping: String?
        /// Into a new table: whether it's one of its columns, with what name and type.
        var isIncluded = true
        var newName: String
        var type: String
        var id: Int { index }
    }

    let connection: RelationalOpenConnection
    let session: any RelationalSession
    let app: AppModel
    let closer: SheetCloser
    /// What the kind offers: its types for a new table's columns, its default schema.
    let choices: RelationalTransferChoices

    private(set) var file: URL?
    /// "customers.csv", "The clipboard".
    private(set) var fileName = ""
    private(set) var fileSize: Int64?
    private(set) var isFromClipboard = false
    var kind: Kind = .csv
    /// The CSV delimiter; empty to find it from the file's first lines.
    var delimiter = ""
    var hasHeader = true
    var nullText = ""
    var database: String
    var schema: String
    var table: String
    var method: RelationalImportMethod
    var truncatesFirst = false
    var columns: [FileColumn] = []
    private(set) var rows: [RelationalRow] = []
    /// The delimiter the file was found to use.
    private(set) var foundDelimiter = ""
    private(set) var schemaNames: [String] = []
    private(set) var tableNames: [String] = []
    private(set) var tableColumns: [RelationalColumnInfo] = []
    private(set) var isReading = false
    private(set) var problem: String?
    /// A table given when the sheet opened stays the target whatever file is chosen.
    @ObservationIgnored private let tableGiven: Bool
    @ObservationIgnored private var readTask: Task<Void, Never>?
    @ObservationIgnored private var targetTask: Task<Void, Never>?
    @ObservationIgnored private var columnsTask: Task<Void, Never>?

    init(connection: RelationalOpenConnection, session: any RelationalSession, database: String?, schema: String?, table: String?, app: AppModel,
         closer: SheetCloser) {
        self.connection = connection
        self.session = session
        self.app = app
        self.closer = closer
        choices = RelationalTransferChoices.choices(for: connection.kind)
        self.database = database ?? connection.initialDatabase
        self.schema = schema ?? choices.defaultSchema
        self.table = table ?? ""
        tableGiven = table != nil
        method = session.dialect.capabilities.contains(.bulkLoad) ? .bulkLoad : .insert
    }

    var dialect: any RelationalDialect { session.dialect }

    /// Whether objects live in schemas.
    var usesSchemas: Bool { dialect.capabilities.contains(.schemas) }

    /// Whether the kind loads rows faster than INSERTs.
    var hasBulkLoad: Bool { dialect.capabilities.contains(.bulkLoad) }

    var databaseNames: [String] { RelationalTransferDatabases.names(on: connection, keeping: database) }

    /// Whether the import makes its table: the schema has none of that name.
    var isNewTable: Bool {
        let name = table.trimmingCharacters(in: .whitespaces)
        return !tableNames.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    var format: RelationalImportFormat {
        switch kind {
        case .csv: .csv(delimiter: delimiter, hasHeader: hasHeader, nullText: nullText)
        case .tsv: .csv(delimiter: "\t", hasHeader: hasHeader, nullText: nullText)
        case .json: .json
        }
    }

    var target: RelationalObjectRef {
        RelationalObjectRef(database: database.trimmingCharacters(in: .whitespaces), schema: usesSchemas ? schema.trimmingCharacters(in: .whitespaces) : "",
                            name: table.trimmingCharacters(in: .whitespaces))
    }

    /// The table's columns rows can be written to: not computed, row version or generated-always ones.
    var writableColumns: [RelationalColumnInfo] {
        tableColumns.filter { $0.computedExpression == nil && !$0.isRowVersion && !$0.isGeneratedAlways }
    }

    /// Why the import can't run as set up, or nil.
    var setupProblem: String? {
        if file == nil { return "Choose a file to import." }
        if connection.isReadOnly { return RelationalTransferText.readOnly(connection) }
        if target.database.isEmpty || (usesSchemas && target.schema.isEmpty) || target.name.isEmpty { return "Name the table to import into." }
        if columns.isEmpty { return isReading ? nil : "The file has no columns to import." }
        if isNewTable {
            let included = columns.filter(\.isIncluded)
            if included.isEmpty { return "Choose at least one column for the new table." }
            if included.contains(where: { $0.newName.trimmingCharacters(in: .whitespaces).isEmpty }) { return "Every column of the new table needs a name." }
            if included.contains(where: { $0.type.trimmingCharacters(in: .whitespaces).isEmpty }) { return "Every column of the new table needs a type." }
            let names = included.map { $0.newName.trimmingCharacters(in: .whitespaces).lowercased() }
            if Set(names).count != names.count { return "Two columns of the new table have the same name." }
        } else {
            let mapped = columns.compactMap(\.mapping)
            if mapped.isEmpty { return "Choose the table’s column for at least one of the file’s columns." }
            if Set(mapped).count != mapped.count { return "Two of the file’s columns go into the same column of the table." }
        }
        return nil
    }

    var canImport: Bool { !isReading && setupProblem == nil }

    /// The file's columns (by position) to the table's.
    var mapping: [String?] {
        isNewTable ? columns.map { $0.isIncluded ? $0.newName.trimmingCharacters(in: .whitespaces) : nil } : columns.map(\.mapping)
    }

    var createColumns: [RelationalImportJob.Column] {
        columns.filter(\.isIncluded).map { RelationalImportJob.Column(name: $0.newName.trimmingCharacters(in: .whitespaces), type: $0.type.trimmingCharacters(in: .whitespaces)) }
    }

    var job: RelationalImportJob? {
        guard let file else { return nil }
        return RelationalImportJob(file: file, format: format, target: target, createsTable: isNewTable, createColumns: isNewTable ? createColumns : [],
                                   mapping: mapping, method: method, truncatesFirst: !isNewTable && truncatesFirst)
    }

    // MARK: The file

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose a CSV, TSV or JSON file to import, or a SQL file to run."
        RelationalTransferSheet.run(panel, over: closer.window) { [weak self] url in self?.open(url) }
    }

    /// Imports the clipboard's text: it's kept in a file of its own for the import to read.
    func pasteFromClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            problem = "The clipboard holds no text."
            return
        }
        let start = text.drop(while: \.isWhitespace).first
        let isJSON = start == "[" || start == "{"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB clipboard \(UUID().uuidString).\(isJSON ? "json" : "csv")")
        do {
            try Data(text.utf8).write(to: url)
        } catch {
            problem = OpenConnection.message(error)
            return
        }
        open(url)
        isFromClipboard = true
        fileName = "The clipboard"
        if !tableGiven, table.isEmpty || table.hasPrefix("PuggleDB_clipboard") { table = "imported" }
    }

    func open(_ url: URL) {
        problem = nil
        if url.pathExtension.lowercased() == "sql" {
            // A script isn't rows: it's run.
            let parent = closer.window?.sheetParent
            closer.close()
            RelationalRunScriptSheet.show(connection: connection, database: database, file: url, over: parent)
            return
        }
        file = url
        isFromClipboard = false
        fileName = url.lastPathComponent
        fileSize = RelationalTransferText.fileSize(of: url)
        kind = Self.kind(of: url)
        if !tableGiven { table = RelationalTransferText.tableName(for: url) }
        read()
        targetChanged()
    }

    static func kind(of url: URL) -> Kind {
        switch url.pathExtension.lowercased() {
        case "tsv", "tab": .tsv
        case "json", "jsonl", "ndjson", "geojson": .json
        default: .csv
        }
    }

    /// Reads the start of the file: its columns with their guessed types, and its first rows.
    func read() {
        guard let file else { return }
        readTask?.cancel()
        problem = nil
        isReading = true
        let format = format
        let dialect = dialect
        readTask = Task {
            defer { isReading = false }
            do {
                let preview = try await offMain { try RelationalImportJob.preview(of: file, format: format, rows: 20, dialect: dialect) }
                guard !Task.isCancelled else { return }
                let old = Dictionary(columns.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
                columns = preview.columns.enumerated().map { index, column in
                    var made = FileColumn(index: index, name: column.name, guessedType: column.guessedType, mapping: nil, newName: column.name,
                                          type: column.guessedType)
                    if let kept = old[column.name] {
                        made.isIncluded = kept.isIncluded
                        made.newName = kept.newName
                        made.type = kept.type == kept.guessedType ? column.guessedType : kept.type
                    }
                    return made
                }
                rows = preview.rows
                foundDelimiter = preview.delimiter
                matchColumns()
            } catch {
                guard !Task.isCancelled else { return }
                columns = []
                rows = []
                problem = "The file couldn’t be read: \(OpenConnection.message(error))"
            }
        }
    }

    // MARK: The target

    /// Lists the database's schemas and the schema's tables, and the target's columns when it's there; as they're typed,
    /// once the typing pauses.
    func loadTargets(after delay: Duration = .zero) {
        let session = session
        let database = database.trimmingCharacters(in: .whitespaces)
        let schema = schema.trimmingCharacters(in: .whitespaces)
        let usesSchemas = usesSchemas
        guard !database.isEmpty else { return }
        targetTask?.cancel()
        targetTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            let catalog = session.dialect.catalog
            if usesSchemas {
                let schemas = (try? await catalog.schemas(in: database, session: session)) ?? []
                guard !Task.isCancelled else { return }
                schemaNames = schemas.filter { !$0.isSystem }.map(\.name)
            }
            let objects = (try? await catalog.objects(in: usesSchemas ? schema : "", database: database, session: session)) ?? []
            guard !Task.isCancelled else { return }
            tableNames = objects.filter { RelationalTransferItems.tableKinds.contains($0.kind) && !$0.traits.contains(.system) }.map(\.ref.name)
            await loadTableColumns()
        }
    }

    func loadTableColumns() async {
        guard !isNewTable else {
            tableColumns = []
            return
        }
        // The table as the server names it, whatever case it was typed in.
        var ref = target
        if let listed = tableNames.first(where: { $0.caseInsensitiveCompare(ref.name) == .orderedSame }) { ref.name = listed }
        tableColumns = (try? await dialect.catalog.columns(of: ref, session: session)) ?? []
        matchColumns()
    }

    func targetChanged() {
        columnsTask?.cancel()
        columnsTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await loadTableColumns()
        }
    }

    /// Matches the file's columns to the table's: by name (exactly, or in any case when only one matches), else by
    /// position when no name matches at all (leaving out identity columns, which the server numbers).
    func matchColumns() {
        let writable = writableColumns
        guard !writable.isEmpty else { return }
        let names = writable.map(\.name)
        var matched = columns.map { column -> String? in
            if names.contains(column.name) { return column.name }
            let loose = names.filter { $0.caseInsensitiveCompare(column.name) == .orderedSame }
            return loose.count == 1 ? loose[0] : nil
        }
        if matched.allSatisfy({ $0 == nil }) {
            let positional = writable.filter { $0.identity == .none }.map(\.name)
            matched = columns.indices.map { positional.indices.contains($0) ? positional[$0] : nil }
        }
        for index in columns.indices { columns[index].mapping = matched[index] }
    }

    // MARK: Importing

    /// Starts the import in Operations and closes the sheet, once a production connection has confirmed it. Returns
    /// the operation, or nil when it can't run as set up (`problem` says why) or wasn't confirmed.
    @discardableResult
    func start() async -> OperationsModel.Operation? {
        if let setupProblem {
            problem = setupProblem
            return nil
        }
        guard let job else { return nil }
        let risk: RelationalChangeRisk = job.truncatesFirst ? .bulk : .edit
        let what = job.truncatesFirst ? "empties \(RelationalTransferText.fullName(job.target)) first, then imports \(fileName) into it"
            : "imports \(fileName) into \(RelationalTransferText.fullName(job.target))"
        guard await RelationalTransferSheet.confirm(risk, on: connection, title: "Import into “\(connection.name)”?",
                                                    message: "This \(what), on a production connection.", action: "Import") else { return nil }
        return run(job)
    }

    /// Starts `job` in Operations and closes the sheet.
    @discardableResult
    func run(_ job: RelationalImportJob) -> OperationsModel.Operation {
        let session = session
        let connection = connection
        let title = "Import \(fileName)"
        let target = job.target
        let operation = app.operations.start(title, detail: "into \(RelationalTransferText.fullName(target))", symbol: "square.and.arrow.down",
                                             connections: [connection.id], unit: .rows) { stop, progress in
            try await job.run(session: session, stop: stop, progress: progress)
        } finished: { report in
            RelationalTransferRefresh.objectsChanged(in: target.database, on: connection)
            if report.failed > 0 { TransferReportSheet.show(report, title: title, unit: .rows) }
        }
        closer.close()
        return operation
    }

    var canSaveAsTask: Bool { canImport && !isFromClipboard }

    /// The task's job for this import.
    func taskJob() throws -> TaskDefinition.Job? {
        guard canSaveAsTask, let file, let job else { return nil }
        return .relationalImport(RelationalImportTask(connectionID: connection.id, source: try TaskLocation(url: file, isFolder: false), format: format,
                                                      target: job.target, createsTable: job.createsTable, createColumns: job.createColumns,
                                                      mapping: job.mapping, method: job.method, truncatesFirst: job.truncatesFirst))
    }

    /// Saves the import as a task: named `taskName`, or asked for a name.
    func saveAsTask(named taskName: String? = nil) {
        do {
            guard let job = try taskJob() else {
                problem = setupProblem ?? (isFromClipboard ? "Text from the clipboard can’t be imported again by a task." : nil)
                return
            }
            let parent = closer.window?.sheetParent
            closer.close()
            if let taskName {
                app.tasks.save(TaskDefinition(name: taskName, job: job))
            } else {
                app.tasks.saveNew(job, suggestedName: "Import \(fileName)", over: parent)
            }
        } catch {
            problem = OpenConnection.message(error)
        }
    }
}

private struct RelationalImportView: View {
    @Bindable var state: RelationalImportState
    @State private var isDropTarget = false

    var body: some View {
        VStack(spacing: 0) {
            sourceBar
            Divider()
            HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if state.kind != .json { fileSection }
                        targetSection
                        methodSection
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 360)
                Divider()
                columnsArea
            }
            Divider()
            HStack {
                RelationalTransferProblem(text: state.problem ?? (state.columns.isEmpty ? nil : state.setupProblem))
                Spacer()
                Button("Save as Task…") { state.saveAsTask() }
                    .disabled(!state.canSaveAsTask)
                    .help("Save this import to run again from Tasks, now or on a schedule")
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button("Import") { Task { await state.start() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!state.canImport)
            }
            .padding(14)
        }
        .frame(minWidth: 880, minHeight: 560)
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

    private var sourceBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(state.fileName.isEmpty ? "Choose a file to import" : state.fileName)
                    .font(.db(14, .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    if let size = state.fileSize { Text(size.fileSize) }
                    Text("into \(state.connection.name)")
                }
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
            }
            if state.isReading { ProgressView().controlSize(.small) }
            Spacer()
            Picker("Format", selection: $state.kind) {
                ForEach(RelationalImportState.Kind.allCases) { kind in Text(kind.rawValue).tag(kind) }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("Format")
            .onChange(of: state.kind) { _, _ in state.read() }
            Button("Choose…") { state.chooseFile() }
            Button("Paste") { state.pasteFromClipboard() }
                .help("Import CSV or JSON text from the clipboard")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    // MARK: Options

    private var fileSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(state.kind == .tsv ? "TSV" : "CSV")
            if state.kind == .csv {
                Picker("Delimiter", selection: $state.delimiter) {
                    Text(state.foundDelimiter.isEmpty || state.delimiter != "" ? "Find it" : "Find it (\(Self.delimiterName(state.foundDelimiter)))").tag("")
                    Text("Comma").tag(",")
                    Text("Semicolon").tag(";")
                    Text("Tab").tag("\t")
                    Text("Pipe (|)").tag("|")
                }
                .onChange(of: state.delimiter) { _, _ in state.read() }
            }
            Toggle("The first row names the columns", isOn: $state.hasHeader)
                .onChange(of: state.hasHeader) { _, _ in state.read() }
            FieldRow("NULL is", width: 60) {
                TextField("an empty cell", text: $state.nullText).textFieldStyle(.roundedBorder).frame(width: 120)
                    .accessibilityLabel("The text that means NULL")
            }
            RelationalTransferNote("A quoted cell is never NULL: \"\" is an empty string. The file is read as UTF-8 unless it starts with a byte-order mark.")
        }
        .toggleStyle(.checkbox)
    }

    static func delimiterName(_ delimiter: String) -> String {
        switch delimiter {
        case ",": "comma"
        case ";": "semicolon"
        case "\t": "tab"
        case "|": "pipe"
        default: "“\(delimiter)”"
        }
    }

    private var targetSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Into")
            FieldRow("Database", width: 70) {
                ComboField(text: $state.database, choices: state.databaseNames, placeholder: "Database")
                    .onSubmit { state.loadTargets() }
                    .onChange(of: state.database) { _, _ in state.loadTargets(after: .milliseconds(300)) }
            }
            if state.usesSchemas {
                FieldRow("Schema", width: 70) {
                    ComboField(text: $state.schema, choices: state.schemaNames, placeholder: "Schema")
                        .onChange(of: state.schema) { _, _ in state.loadTargets(after: .milliseconds(300)) }
                }
            }
            FieldRow("Table", width: 70) {
                ComboField(text: $state.table, choices: state.tableNames, placeholder: "Table")
                    .onChange(of: state.table) { _, _ in state.targetChanged() }
            }
            RelationalTransferNote(state.isNewTable ? "A new table is made from the file’s columns, with the types beside them. A later row a guessed type can’t hold widens its column."
                                   : "The table is there: the rows are added to it, each of the file’s columns into the column chosen beside it.")
        }
    }

    private var methodSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("How")
            Picker("Method", selection: $state.method) {
                if state.hasBulkLoad {
                    Text("Bulk load: fastest").tag(RelationalImportMethod.bulkLoad)
                }
                Text("INSERT statements").tag(RelationalImportMethod.insert)
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
            Toggle("Empty the table first, in the same transaction", isOn: $state.truncatesFirst)
                .toggleStyle(.checkbox)
                .disabled(state.isNewTable)
            RelationalTransferNote("Either way it runs in one transaction, checking constraints and firing triggers; a row that can’t go in is reported by its row or line, and the rest go in. Its progress shows in Operations.")
        }
    }

    // MARK: Columns and rows

    private var columnsArea: some View {
        VSplitView {
            VStack(spacing: 0) {
                HStack {
                    Text(state.isNewTable ? "The New Table’s Columns" : "Where Each Column Goes")
                        .font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Text("\(state.columns.count) \(state.columns.count == 1 ? "column" : "columns") in the file")
                        .font(.db(10.5)).foregroundStyle(Theme.textTertiary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider()
                if state.isNewTable { newTableColumns } else { mappingColumns }
            }
            .frame(minHeight: 180, idealHeight: 280)
            VStack(spacing: 0) {
                HStack {
                    Text("The File’s First Rows").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider()
                RelationalTransferRowsPreview(columns: state.columns.map(\.name), rows: state.rows)
            }
            .frame(minHeight: 120)
        }
        .background(Theme.surface)
    }

    private var newTableColumns: some View {
        Table($state.columns) {
            TableColumn("") { $column in
                Toggle("", isOn: $column.isIncluded).labelsHidden().toggleStyle(.checkbox).accessibilityLabel("Include \(column.name)")
            }
            .width(24)
            TableColumn("Column") { $column in
                TextField("Name", text: $column.newName).textFieldStyle(.plain).font(.code(11.5))
            }
            .width(min: 100, ideal: 160)
            TableColumn("Type") { $column in
                RelationalTransferTypeField(type: $column.type, guessed: column.guessedType, types: state.choices.columnTypes)
            }
            .width(min: 150, ideal: 200)
            TableColumn("First Values") { $column in
                Text(sample(column.index)).font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
        }
    }

    private var mappingColumns: some View {
        Table($state.columns) {
            TableColumn("In the File") { $column in
                Text(column.name).font(.code(11.5)).lineLimit(1)
            }
            .width(min: 90, ideal: 140)
            TableColumn("") { _ in
                Image(systemName: "arrow.right").font(.system(size: 10)).foregroundStyle(Theme.textTertiary).accessibilityHidden(true)
            }
            .width(18)
            TableColumn("Into the Column") { $column in
                Picker("Column", selection: $column.mapping) {
                    Text("Skip it").tag(String?.none)
                    ForEach(state.writableColumns) { info in
                        Text("\(info.name) (\(info.type.name))").tag(Optional(info.name))
                    }
                }
                .labelsHidden()
                .accessibilityLabel("The column \(column.name) goes into")
            }
            .width(min: 150, ideal: 220)
            TableColumn("First Values") { $column in
                Text(sample(column.index)).font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
        }
    }

    private func sample(_ index: Int) -> String {
        state.rows.prefix(3).map { row in row.indices.contains(index) ? row[index] ?? "NULL" : "" }.joined(separator: ", ")
    }
}
