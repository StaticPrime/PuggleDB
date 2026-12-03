import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// One thing the Export sheet can export, as the person reads it: "The 3 selected rows", "Every row of Orders".
struct RelationalExportChoice: Identifiable {
    let id = UUID()
    var title: String
    var source: RelationalExportSource

    init(_ title: String, _ source: RelationalExportSource) {
        self.title = title
        self.source = source
    }
}

/// A tab whose rows Export… (⇧⌘X) exports while it's in front: a table tab's rows as its filter gives them, a
/// console's result. The Table and Console areas' models adopt it; the first choice is what the tab shows.
protocol RelationalExportOffering: AnyObject {
    /// What Export offers for the tab, the first chosen; empty when it has nothing to export.
    func exportChoices() -> [RelationalExportChoice]
    /// The file's name without its extension: "Orders", "query".
    var exportName: String { get }
}

/// The SQL windows' Export sheet (File ▸ Export…, ⇧⌘X): rows out of a table or view, a query, rows at hand (a result's
/// selection) or several tables, as CSV, TSV, JSON, JSON Lines or INSERT statements, to a file, a folder (a file per
/// table) or the clipboard, with a live preview of what it writes. It runs `RelationalExportJob` in Operations, and
/// can be saved as a task. Written against `any RelationalSession`, so every SQL kind has it.
///
/// Other areas open it with what they have: `show(source:connection:over:)` for one source, or
/// `show(_:name:connection:over:)` with choices.
@MainActor
enum RelationalExportSheet {
    /// Opens the sheet for one source. `name` names the file; the source's own when nil.
    @discardableResult
    static func show(source: RelationalExportSource, connection: RelationalOpenConnection, over window: NSWindow?, name: String? = nil) -> RelationalExportState? {
        show([RelationalExportChoice(title(for: source), source)], name: name ?? defaultName(for: source), connection: connection, over: window)
    }

    /// Opens the sheet with several sources to choose from, the first chosen.
    @discardableResult
    static func show(_ choices: [RelationalExportChoice], name: String, connection: RelationalOpenConnection, over window: NSWindow?) -> RelationalExportState? {
        guard let session = connection.session, let app = connection.workspace?.app, !choices.isEmpty else { return nil }
        let closer = SheetCloser()
        let state = RelationalExportState(choices: choices, name: name, connection: connection, session: session, app: app, closer: closer)
        RelationalTransferSheet.present("Export", size: NSSize(width: 840, height: 640), over: window, closer: closer, content: RelationalExportView(state: state))
        state.sourceChanged()
        return state
    }

    /// "Every row of Orders", "The query’s rows", "The 3 selected rows", "3 tables, a file each".
    static func title(for source: RelationalExportSource) -> String {
        switch source {
        case .object(let ref, let query):
            let filtered = query.map { !$0.whereClause.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
            return filtered ? "The rows of \(ref.name) the filter gives" : "Every row of \(ref.name)"
        case .query: return "The query’s rows"
        case .rows(_, let rows, _): return rows.count == 1 ? "The selected row" : "The \(rows.count.formatted()) selected rows"
        case .objects(let refs): return refs.count == 1 ? "Every row of \(refs[0].name)" : "\(refs.count.formatted()) tables, a file each"
        }
    }

    /// The file's name for a source: the table's, "query", the rows' name, or the schema's for several tables of one (the
    /// database's, for a kind without schemas).
    static func defaultName(for source: RelationalExportSource) -> String {
        switch source {
        case .object(let ref, _): ref.name
        case .query: "query"
        case .rows(_, _, let name): name.isEmpty ? "rows" : name
        case .objects(let refs):
            if refs.count == 1 {
                refs[0].name
            } else if let first = refs.first, Set(refs.map(\.schema)).count == 1 {
                // Tables of a kind without schemas (MySQL's) are named after their database.
                first.schema.isEmpty ? (Set(refs.map(\.database)).count == 1 && !first.database.isEmpty ? first.database : "tables") : first.schema
            } else {
                "tables"
            }
        }
    }
}

/// The formats the SQL windows export in, as the sheet and the task editor offer them.
enum RelationalExportFormatKind: String, CaseIterable, Identifiable {
    case csv = "CSV"
    case tsv = "TSV"
    case json = "JSON"
    case jsonLines = "JSON Lines"
    case sql = "SQL"

    var id: Self { self }

    /// The kind of a saved format.
    init(_ format: RelationalExportFormat) {
        switch format {
        case .csv(let options): self = options.delimiter == "\t" ? .tsv : .csv
        case .json(let lines, _): self = lines ? .jsonLines : .json
        case .sqlInserts: self = .sql
        }
    }

    var contentType: UTType {
        switch self {
        case .csv: .commaSeparatedText
        case .tsv: .tabSeparatedText
        case .json: .json
        case .jsonLines: UTType(filenameExtension: "jsonl") ?? .plainText
        case .sql: UTType(filenameExtension: "sql") ?? .plainText
        }
    }
}

/// The CSV delimiters the sheet offers.
enum RelationalExportDelimiter: String, CaseIterable, Identifiable {
    case comma = "Comma"
    case semicolon = "Semicolon"
    case pipe = "Pipe (|)"

    var id: Self { self }

    var text: String {
        switch self {
        case .comma: ","
        case .semicolon: ";"
        case .pipe: "|"
        }
    }

    init(text: String) {
        self = Self.allCases.first { $0.text == text } ?? .comma
    }
}

@MainActor
@Observable
final class RelationalExportState {
    enum Destination: Hashable {
        case file
        case clipboard
    }

    /// One of the source's columns, chosen or not, in the order the export writes them.
    struct ColumnChoice: Identifiable, Hashable {
        /// Its place among the source's columns (a query can have two of one name).
        var position: Int
        var name: String
        var isIncluded = true
        var id: Int { position }
    }

    let choices: [RelationalExportChoice]
    /// The file's name without its extension.
    let name: String
    let connection: RelationalOpenConnection
    let session: any RelationalSession
    let app: AppModel
    let closer: SheetCloser

    var choiceID: UUID
    /// For several tables: the ones chosen.
    var chosenTables: Set<RelationalObjectRef> = []
    var format: RelationalExportFormatKind = .csv
    var delimiter: RelationalExportDelimiter = .comma
    var lineEnding: CSVExportOptions.LineEnding = .lf
    var includesHeader = true
    var nullStyle: CSVExportOptions.NullStyle = .empty
    var prettyJSON = true
    /// The table INSERT statements write into: the source's own by default.
    var insertSchema = ""
    var insertTable = ""
    var rowsPerStatement = 100
    var columns: [ColumnChoice] = []
    var destination: Destination = .file
    /// Saved as a task, each run writes files of its own, dated, instead of replacing the last run's.
    var datesTaskFiles = false
    private(set) var previewColumns: [RelationalColumn] = []
    private(set) var previewRows: [RelationalRow] = []
    private(set) var previewNote: String?
    private(set) var isLoadingPreview = false
    private(set) var problem: String?
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var shownPreviewTable: RelationalObjectRef?

    init(choices: [RelationalExportChoice], name: String, connection: RelationalOpenConnection, session: any RelationalSession, app: AppModel, closer: SheetCloser) {
        self.choices = choices
        self.name = name
        self.connection = connection
        self.session = session
        self.app = app
        self.closer = closer
        choiceID = choices[0].id
    }

    var dialect: any RelationalDialect { session.dialect }

    var choice: RelationalExportChoice { choices.first { $0.id == choiceID } ?? choices[0] }

    /// The tables of a several-tables source, in order.
    var tables: [RelationalObjectRef] {
        if case .objects(let refs) = choice.source { refs } else { [] }
    }

    var isSeveral: Bool { tables.count > 1 }

    /// The table or view the source reads, when it reads one.
    var sourceObject: RelationalObjectRef? {
        switch choice.source {
        case .object(let ref, _): ref
        case .objects(let refs): refs.count == 1 ? refs[0] : nil
        case .query, .rows: nil
        }
    }

    /// Whether choosing columns applies: always for one table (through its query), for CSV of a query or of rows.
    var choosesColumns: Bool {
        guard !isSeveral, !columns.isEmpty else { return false }
        if sourceObject != nil { return true }
        return format == .csv || format == .tsv
    }

    private var columnsChanged: Bool {
        columns.contains { !$0.isIncluded } || columns.map(\.position) != Array(columns.indices)
    }

    var includedColumns: [String] { columns.filter(\.isIncluded).map(\.name) }

    /// The source as chosen: several tables narrowed to those ticked, a table's columns as chosen.
    var source: RelationalExportSource {
        switch choice.source {
        case .objects(let refs) where refs.count > 1:
            return .objects(refs.filter(chosenTables.contains))
        case .objects(let refs):
            return refs.first.map { objectSource($0, nil) } ?? choice.source
        case .object(let ref, let query):
            return objectSource(ref, query)
        case .query, .rows:
            return choice.source
        }
    }

    private func objectSource(_ ref: RelationalObjectRef, _ query: RelationalTableQuery?) -> RelationalExportSource {
        guard !columns.isEmpty, columnsChanged else { return .object(ref, query) }
        var narrowed = query ?? RelationalTableQuery(object: ref)
        narrowed.columns = includedColumns.map(dialect.quoteIdentifier)
        return .object(ref, narrowed)
    }

    /// The table INSERT statements write into, when it isn't the source's own.
    var insertTarget: RelationalObjectRef? {
        let table = insertTable.trimmingCharacters(in: .whitespaces)
        guard !table.isEmpty else { return nil }
        let schema = insertSchema.trimmingCharacters(in: .whitespaces)
        let database = sourceObject?.database ?? queryDatabase ?? connection.initialDatabase
        let target = RelationalObjectRef(database: database, schema: schema, name: table)
        return target == sourceObject ? nil : target
    }

    private var queryDatabase: String? {
        if case .query(_, let database) = choice.source { database } else { nil }
    }

    var exportFormat: RelationalExportFormat {
        exportFormat(fields: (sourceObject == nil && !isSeveral && columnsChanged) ? includedColumns : [])
    }

    private func exportFormat(fields: [String]) -> RelationalExportFormat {
        switch format {
        case .csv, .tsv:
            .csv(CSVExportOptions(fields: fields, delimiter: format == .tsv ? "\t" : delimiter.text, lineEnding: lineEnding, includesHeader: includesHeader,
                                  nullStyle: nullStyle))
        case .json: .json(lines: false, pretty: prettyJSON)
        case .jsonLines: .json(lines: true, pretty: false)
        case .sql: .sqlInserts(table: insertTarget, rowsPerStatement: max(rowsPerStatement, 1))
        }
    }

    /// The clipboard takes the text of one source.
    var canUseClipboard: Bool { !isSeveral }

    /// What the export writes for the first rows, as it writes them.
    var preview: String {
        if let previewNote { return previewNote }
        guard !previewColumns.isEmpty else { return isLoadingPreview ? "" : "No rows to show." }
        var columns = previewColumns
        var rows = previewRows
        if choosesColumns {
            let indexes = self.columns.filter(\.isIncluded).map(\.position).filter(previewColumns.indices.contains)
            guard !indexes.isEmpty else { return "Choose at least one column." }
            columns = indexes.map { previewColumns[$0] }
            rows = previewRows.map { row in indexes.map { row.indices.contains($0) ? row[$0] : nil } }
        }
        var format = exportFormat(fields: [])
        if case .sqlInserts(nil, let perStatement) = format, let object = sourceObject ?? tables.first {
            format = .sqlInserts(table: object, rowsPerStatement: perStatement)
        }
        return RelationalExportPreview.text(columns: columns, rows: rows, format: format, name: name, dialect: dialect)
    }

    // MARK: Changes

    /// Reads the source's first rows again, for the preview and the columns.
    func sourceChanged() {
        problem = nil
        if isSeveral, chosenTables.isEmpty { chosenTables = Set(tables) }
        shownPreviewTable = previewTable
        // INSERT statements write into the table they come from, unless told otherwise; a query's need a table named.
        insertSchema = sourceObject?.schema ?? RelationalTransferChoices.choices(for: connection.kind).defaultSchema
        insertTable = sourceObject?.name ?? ""
        if !canUseClipboard { destination = .file }
        previewTask?.cancel()
        isLoadingPreview = true
        previewNote = nil
        let source = previewSource
        let session = session
        previewTask = Task {
            defer { isLoadingPreview = false }
            do {
                let (columns, rows) = try await Self.firstRows(of: source, session: session, limit: 5)
                guard !Task.isCancelled else { return }
                previewColumns = columns
                previewRows = rows
                let kept = Dictionary(self.columns.map { ($0.name, $0.isIncluded) }, uniquingKeysWith: { first, _ in first })
                self.columns = columns.enumerated().map { ColumnChoice(position: $0.offset, name: $0.element.name, isIncluded: kept[$0.element.name] ?? true) }
                if case .object(_, let query?) = source, !query.columns.isEmpty {
                    // A table tab's own columns are what it shows: all of them, in its order.
                    self.columns = columns.enumerated().map { ColumnChoice(position: $0.offset, name: $0.element.name) }
                }
            } catch PreviewSkipped.changesData {
                previewColumns = []
                previewRows = []
                previewNote = "The query changes data, so it isn’t run for a preview: it runs once, when it’s exported."
            } catch {
                guard !Task.isCancelled else { return }
                previewColumns = []
                previewRows = []
                previewNote = "The preview couldn’t be read: \(OpenConnection.message(error))"
            }
        }
    }

    func formatChanged() {
        if !canUseClipboard { destination = .file }
    }

    /// What the preview reads: the source, or of several tables the first one chosen.
    private var previewSource: RelationalExportSource {
        if isSeveral, let first = previewTable { return .objects([first]) }
        return choice.source
    }

    /// The table of several whose rows the preview shows.
    var previewTable: RelationalObjectRef? {
        isSeveral ? tables.first(where: chosenTables.contains) ?? tables.first : nil
    }

    /// Ticking tables can change which one the preview shows.
    func chosenTablesChanged() {
        guard isSeveral, let previewTable, previewTable != shownPreviewTable else { return }
        sourceChanged()
    }

    func setAllColumns(_ included: Bool) {
        for index in columns.indices { columns[index].isIncluded = included }
    }

    private enum PreviewSkipped: Error {
        case changesData
    }

    /// A source's first rows, for the preview: a table's through its query, a query's with no more than `limit` kept
    /// (one that changes data isn't run), rows at hand as they are.
    static func firstRows(of source: RelationalExportSource, session: any RelationalSession, limit: Int) async throws -> ([RelationalColumn], [RelationalRow]) {
        let dialect = session.dialect
        // As the export reads them: with every digit of their numbers.
        let exactNumbers = dialect.asksForExactNumbers()
        func firstPage(_ query: RelationalTableQuery, in database: String) async throws -> ([RelationalColumn], [RelationalRow]) {
            let sql = dialect.pageSQL(query, offset: 0, limit: limit, identity: [])
            let options = RelationalExecuteOptions(exactNumbers: exactNumbers)
            let result = try await session.execute(sql, parameters: [], in: database, options: options).last ?? RelationalResult()
            return (result.columns, Array(result.rows.prefix(limit)))
        }
        switch source {
        case .object(let ref, let query):
            return try await firstPage(query ?? RelationalTableQuery(object: ref), in: ref.database)
        case .objects(let refs):
            guard let first = refs.first else { return ([], []) }
            return try await firstPage(RelationalTableQuery(object: first), in: first.database)
        case .query(let sql, let database):
            if dialect.changesData(sql) { throw PreviewSkipped.changesData }
            let results = try await session.execute(sql, parameters: [], in: database.isEmpty ? session.defaultDatabase : database,
                                                    options: RelationalExecuteOptions(maxRows: limit, timeout: .seconds(5), exactNumbers: exactNumbers))
            let result = results.first(where: \.hasResultSet) ?? RelationalResult()
            return (result.columns, Array(result.rows.prefix(limit)))
        case .rows(let columns, let rows, _):
            return (columns, Array(rows.prefix(limit)))
        }
    }

    // MARK: Exporting

    /// Why it can't be exported as chosen, before asking where.
    private func check() -> Bool {
        problem = nil
        if isSeveral, chosenTables.isEmpty {
            problem = "Choose at least one table."
            return false
        }
        if choosesColumns, includedColumns.isEmpty {
            problem = "Choose at least one column."
            return false
        }
        let placeholder = URL(fileURLWithPath: "/", isDirectory: true)
        if let refusal = RelationalExportJob(source: source, format: exportFormat, destination: isSeveral ? .folder(placeholder) : .file(placeholder)).problem {
            problem = refusal
            return false
        }
        return true
    }

    /// Asks where (unless it's the clipboard), then starts the export in Operations and closes the sheet.
    func export() {
        guard check() else { return }
        if destination == .clipboard {
            start(to: .text)
            return
        }
        if isSeveral {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Export"
            panel.message = "Choose the folder to export to. Each table is written to a file of its own, named after it."
            RelationalTransferSheet.run(panel, over: closer.window) { [weak self] url in self?.start(to: .folder(url)) }
        } else {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "\(name).\(exportFormat.fileExtension)"
            panel.allowedContentTypes = [format.contentType]
            panel.allowsOtherFileTypes = true
            panel.canCreateDirectories = true
            panel.prompt = "Export"
            RelationalTransferSheet.run(panel, over: closer.window) { [weak self] url in self?.start(to: .file(url)) }
        }
    }

    /// Starts the export to `destination` in Operations, and closes the sheet. Returns the operation, or nil when the
    /// export can't run as chosen (`problem` says why).
    @discardableResult
    func start(to destination: ExportDestination) -> OperationsModel.Operation? {
        guard check() else { return nil }
        let job = RelationalExportJob(source: source, format: exportFormat, destination: destination)
        let session = session
        let detail = switch destination {
        case .text: "to the clipboard"
        case .file(let url), .folder(let url): "to \(url.lastPathComponent)"
        }
        let operation = app.operations.start("Export \(name)", detail: detail, symbol: "square.and.arrow.up", connections: [connection.id], unit: .rows) { stop, progress in
            try await job.run(session: session, stop: stop, progress: progress)
        } finished: { report in
            if case .text = destination, let text = report.text, !report.wasStopped {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
        closer.close()
        return operation
    }

    // MARK: Saving as a task

    /// A table, a query or tables can be read again by a task; rows at hand can't, nor can the clipboard.
    var canSaveAsTask: Bool {
        if case .rows = choice.source { return false }
        return destination == .file
    }

    var taskSource: RelationalExportTask.Source? {
        switch source {
        case .object(let ref, let query): .object(ref, query)
        case .query(let sql, let database): .query(sql: sql, database: database)
        case .objects(let refs): .objects(refs)
        case .rows: nil
        }
    }

    /// Asks for the folder it writes to, then saves the export as a task instead of running it.
    func saveAsTask() {
        guard canSaveAsTask, check() else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = isSeveral ? "Choose the folder the task exports to." : "Choose the folder the task writes \(name).\(exportFormat.fileExtension) to."
        RelationalTransferSheet.run(panel, over: closer.window) { [weak self] folder in self?.saveAsTask(in: folder) }
    }

    /// The task's job for an export writing in `folder` (one file named as the sheet names it, or a folder of them).
    func taskJob(in folder: URL) throws -> TaskDefinition.Job? {
        guard let taskSource, check() else { return nil }
        let url = isSeveral ? folder : folder.appendingPathComponent("\(name).\(exportFormat.fileExtension)")
        let location = try TaskLocation(url: url, isFolder: isSeveral, bookmarksFolder: !isSeveral)
        return .relationalExport(RelationalExportTask(connectionID: connection.id, source: taskSource, format: exportFormat, destination: location,
                                                      datesFileNames: datesTaskFiles))
    }

    /// Saves the export as a task writing in `folder`: named `taskName`, or asked for a name.
    func saveAsTask(in folder: URL, named taskName: String? = nil) {
        do {
            guard let job = try taskJob(in: folder) else { return }
            let parent = closer.window?.sheetParent
            closer.close()
            if let taskName {
                app.tasks.save(TaskDefinition(name: taskName, job: job))
            } else {
                app.tasks.saveNew(job, suggestedName: "Export \(name)", over: parent)
            }
        } catch {
            problem = OpenConnection.message(error)
        }
    }
}

private struct RelationalExportView: View {
    @Bindable var state: RelationalExportState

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
                        if state.choosesColumns { columnsSection }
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
                RelationalTransferProblem(text: state.problem)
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
        .frame(minWidth: 780, minHeight: 560)
    }

    // MARK: Sections

    @ViewBuilder private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Rows")
            if state.choices.count > 1 {
                Picker("Rows", selection: $state.choiceID) {
                    ForEach(state.choices) { choice in Text(choice.title).tag(choice.id) }
                }
                .labelsHidden()
                .pickerStyle(.radioGroup)
                .onChange(of: state.choiceID) { _, _ in state.sourceChanged() }
            } else {
                Text(state.choice.title).font(.db(12.5))
            }
            if case .query(let sql, let database) = state.choice.source {
                Text(sql.split(whereSeparator: \.isNewline).joined(separator: " ")).font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(3)
                Text("Run on \(database)").font(.db(11)).foregroundStyle(Theme.textTertiary)
            }
            if state.isSeveral {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Tables").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Button("All") { state.chosenTables = Set(state.tables) }.buttonStyle(.link)
                        Button("None") { state.chosenTables = [] }.buttonStyle(.link)
                    }
                    .font(.db(11.5))
                    List(state.tables, id: \.self) { ref in
                        Toggle(isOn: Binding(get: { state.chosenTables.contains(ref) },
                                             set: { on in if on { state.chosenTables.insert(ref) } else { state.chosenTables.remove(ref) } })) {
                            HStack(spacing: 4) {
                                Text(ref.name)
                                Text(ref.schema).foregroundStyle(Theme.textTertiary)
                            }
                        }
                        .toggleStyle(.checkbox)
                        .font(.db(12))
                    }
                    .listStyle(.bordered(alternatesRowBackgrounds: true))
                    .frame(height: 150)
                    .onChange(of: state.chosenTables) { _, _ in state.chosenTablesChanged() }
                }
            }
        }
    }

    @ViewBuilder private var formatSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle("Format")
            Picker("Format", selection: $state.format) {
                ForEach(RelationalExportFormatKind.allCases) { kind in Text(kind.rawValue).tag(kind) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .onChange(of: state.format) { _, _ in state.formatChanged() }
            switch state.format {
            case .csv, .tsv:
                if state.format == .csv {
                    Picker("Delimiter", selection: $state.delimiter) {
                        ForEach(RelationalExportDelimiter.allCases) { delimiter in Text(delimiter.rawValue).tag(delimiter) }
                    }
                }
                Picker("Line endings", selection: $state.lineEnding) {
                    Text("macOS and Linux (LF)").tag(CSVExportOptions.LineEnding.lf)
                    Text("Windows (CRLF)").tag(CSVExportOptions.LineEnding.crlf)
                }
                Picker("NULL as", selection: $state.nullStyle) {
                    Text("An empty cell").tag(CSVExportOptions.NullStyle.empty)
                    Text("The word null").tag(CSVExportOptions.NullStyle.text)
                }
                Toggle("A first row naming the columns", isOn: $state.includesHeader).toggleStyle(.checkbox)
            case .json:
                RelationalTransferNote("One JSON array of objects, a key for each column. Numbers, booleans and JSON values are written as JSON, NULL as null, anything else as its text.")
                Toggle("Indented, a key per line", isOn: $state.prettyJSON).toggleStyle(.checkbox)
            case .jsonLines:
                RelationalTransferNote("One JSON object per line, what log tools and streaming loaders read.")
            case .sql:
                RelationalTransferNote("INSERT statements that add the rows to a table of the same columns, values written as typed literals. Columns the server fills in are left out, and "
                    + "\(RelationalTransferChoices.choices(for: state.connection.kind).identityName) values are kept.")
                if !state.isSeveral {
                    FieldRow("Into the table") {
                        HStack(spacing: 4) {
                            if state.dialect.capabilities.contains(.schemas) {
                                TextField("schema", text: $state.insertSchema).textFieldStyle(.roundedBorder).frame(width: 90)
                                    .accessibilityLabel("Schema")
                                Text(".").foregroundStyle(Theme.textTertiary)
                            }
                            TextField(state.sourceObject?.name ?? "table", text: $state.insertTable)
                                .textFieldStyle(.roundedBorder)
                                .accessibilityLabel("Table")
                        }
                    }
                } else {
                    RelationalTransferNote("Each table’s statements write into the table of its own name.")
                }
                Picker("Rows in each", selection: $state.rowsPerStatement) {
                    ForEach([1, 10, 100, 1000], id: \.self) { count in Text(count == 1 ? "1 row" : "\(count.formatted()) rows").tag(count) }
                }
            }
        }
    }

    private var columnsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                SectionTitle("Columns")
                Spacer()
                Button("All") { state.setAllColumns(true) }.buttonStyle(.link)
                Button("None") { state.setAllColumns(false) }.buttonStyle(.link)
            }
            .font(.db(11.5))
            List {
                ForEach($state.columns) { $column in
                    Toggle(column.name, isOn: $column.isIncluded).toggleStyle(.checkbox).font(.code(11.5))
                }
                .onMove { state.columns.move(fromOffsets: $0, toOffset: $1) }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .frame(height: 150)
            Text("Drag columns to reorder them.").font(.db(10.5)).foregroundStyle(Theme.textTertiary)
        }
    }

    @ViewBuilder private var destinationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Export To")
            Picker("Export to", selection: $state.destination) {
                Text(state.isSeveral ? "A folder, a file for each table" : "A file").tag(RelationalExportState.Destination.file)
                Text("The clipboard").tag(RelationalExportState.Destination.clipboard)
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
            .disabled(!state.canUseClipboard)
            RelationalTransferNote("The export runs in the background: its progress shows in Operations.")
            Toggle("Saved as a task, each run writes its own files, with the date in their names", isOn: $state.datesTaskFiles)
                .toggleStyle(.checkbox)
                .font(.db(11.5))
                .disabled(!state.canSaveAsTask)
        }
    }

    private var previewCaption: String {
        let rows = state.previewRows.count
        let of = state.previewTable.map { " of \($0.name)" } ?? ""
        if rows == 0 { return state.isLoadingPreview || state.previewColumns.isEmpty ? "" : "No rows\(of)" }
        return "The first \(rows == 1 ? "row" : "\(rows) rows")\(of)"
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
            if state.format == .sql, state.previewNote == nil, !state.previewColumns.isEmpty {
                RelationalSQLPreview(text: state.preview, syntax: state.dialect, wraps: false, fontSize: 12)
            } else {
                CodeEditor(text: .constant(state.preview), isEditable: false, wraps: false, highlights: state.format == .json || state.format == .jsonLines)
            }
        }
        .background(Theme.surface)
    }
}
