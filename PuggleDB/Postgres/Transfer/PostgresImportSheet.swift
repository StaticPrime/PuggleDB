import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// The PostgreSQL Import sheet (File ▸ Import…, or files dropped on the explorer): a CSV, TSV or JSON file into a table,
/// an existing one or a new one made from the file's columns, or several files into their tables at once. It reads the start of the file to show its rows and to
/// guess each column's type, which can be changed; the file's columns are matched to the table's, and that can be
/// changed too. The import runs in the background, in Operations, by COPY (fast, all or nothing) or INSERTs (a bad row
/// is skipped), and says at the end what it did.
@MainActor
enum PostgresImportSheet {
    /// Opens the sheet aimed at a table of `connection` (`table` in `schema` of `database`, existing or to be made),
    /// with `file` read straight away, or a file chosen first.
    @discardableResult
    static func show(connection: PostgresOpenConnection, database: String?, schema: String?, table: String?, file: URL? = nil, files: [URL] = [],
                     over window: NSWindow?) -> PostgresImportState? {
        guard let session = connection.session, let app = connection.workspace?.app else { return nil }
        let closer = SheetCloser()
        let state = PostgresImportState(connection: connection, session: session, database: database, schema: schema, table: table, app: app, closer: closer)
        let host = NSHostingController(rootView: PostgresImportView(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Import"
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(NSSize(width: 940, height: 660))
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
        state.loadTargets()
        if !files.isEmpty {
            state.open(files)
        } else if let file {
            state.open(file)
        } else {
            DispatchQueue.main.async { state.chooseFile() }
        }
        return state
    }

    /// The types offered for a new table's columns, besides the one guessed.
    static let types = ["integer", "bigint", "numeric", "double precision", "boolean", "date", "timestamp with time zone", "timestamp",
                        "time", "interval", "uuid", "jsonb", "text", "character varying(255)", "bytea", "inet"]
}

@MainActor
@Observable
final class PostgresImportState {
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
        /// Into an existing table: the table's column it goes in; nil skips it.
        var mapping: String? {
            get { mappedColumn?.text }
            set { mappedColumn = newValue.map(ScalarName.init) }
        }
        /// `mapping` by the column's name's scalars, for its picker: of two columns whose names differ only in how an
        /// accent is written (PostgreSQL keeps both), each is a choice, and choosing the other is a change.
        var mappedColumn: ScalarName?
        /// Into a new table: whether it's one of its columns, with what name and type.
        var isIncluded = true
        var newName: String
        var type: String
        var id: Int { index }
    }

    /// What the sheet shows for one file of several, kept while another is shown.
    struct FileFields {
        var file: URL?
        var fileName: String
        var fileSize: Int64?
        var isFromClipboard: Bool
        var kind: Kind
        var delimiter: String
        var hasHeader: Bool
        var nullText: String
        var table: String
        var columns: [FileColumn]
        var rows: [PGRow]
    }

    /// One file of several.
    struct FileSlot: Identifiable {
        let id: UUID
        var fields: FileFields
    }

    let connection: PostgresOpenConnection
    let session: any PostgresSession
    let app: AppModel
    let closer: SheetCloser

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
    /// The database the rows go into.
    var database: String {
        get { chosenDatabase.text }
        set { chosenDatabase = ScalarName(newValue) }
    }
    /// `database` by its name's scalars: of two names that differ only in how an accent is written (PostgreSQL keeps
    /// both), choosing the other from the field's menu is a change, which lists its tables.
    var chosenDatabase: ScalarName
    var schema: String
    var table: String
    var method: PGImportMethod = .copy
    var truncatesFirst = false
    var columns: [FileColumn] = []
    private(set) var rows: [PGRow] = []
    private(set) var schemaNames: [String] = []
    private(set) var tableNames: [String] = []
    private(set) var tableColumns: [PGColumnInfo] = []
    private(set) var isReading = false
    private(set) var problem: String?
    /// A table given when the sheet opened stays the target whatever file is chosen.
    @ObservationIgnored private let givenTable: String?
    private var tableGiven: Bool { givenTable != nil }
    @ObservationIgnored private var readTask: Task<Void, Never>?
    @ObservationIgnored private var targetTask: Task<Void, Never>?
    @ObservationIgnored private var columnsTask: Task<Void, Never>?
    /// The files of an import of several, when there are two or more; the one selected is in the fields above, and its
    /// slot is brought up to date when another is selected or the import starts.
    private(set) var files: [FileSlot] = []
    private(set) var selectedFileID: UUID?

    init(connection: PostgresOpenConnection, session: any PostgresSession, database: String?, schema: String?, table: String?, app: AppModel,
         closer: SheetCloser) {
        self.connection = connection
        self.session = session
        self.app = app
        self.closer = closer
        chosenDatabase = ScalarName(database ?? session.profile.initialDatabase)
        self.schema = schema ?? "public"
        self.table = table ?? ""
        givenTable = table
    }

    var databaseNames: [String] {
        (connection.databases ?? []).filter { $0.info?.allowsConnections != false && $0.info?.isTemplate != true }.map(\.name)
    }

    /// Whether the import makes its table: the schema has none of that name.
    var isNewTable: Bool { !tableNames.containsByScalars(table.trimmingCharacters(in: .whitespaces)) }

    var format: PGImportFormat {
        switch kind {
        case .csv: .csv(delimiter: delimiter, hasHeader: hasHeader, nullText: nullText)
        case .tsv: .csv(delimiter: "\t", hasHeader: hasHeader, nullText: nullText)
        case .json: .json
        }
    }

    var target: PGRelationRef {
        PGRelationRef(database: database.trimmingCharacters(in: .whitespaces), schema: schema.trimmingCharacters(in: .whitespaces),
                      name: table.trimmingCharacters(in: .whitespaces))
    }

    /// The table's columns that rows can be written to: not generated ones.
    var writableColumns: [PGColumnInfo] { tableColumns.filter { $0.generatedExpression == nil } }

    /// Why the import can't run as set up, or nil.
    var setupProblem: String? {
        if file == nil { return "Choose a file to import." }
        if connection.isReadOnly { return "“\(connection.name)” is read-only: PuggleDB never writes to a read-only connection." }
        if target.database.isEmpty || target.schema.isEmpty || target.name.isEmpty { return "Name the table to import into." }
        if columns.isEmpty { return isReading ? nil : "The file has no columns to import." }
        if isNewTable {
            let included = columns.filter(\.isIncluded)
            if included.isEmpty { return "Choose at least one column for the new table." }
            if included.contains(where: { $0.newName.trimmingCharacters(in: .whitespaces).isEmpty }) { return "Every column of the new table needs a name." }
            if included.contains(where: { $0.type.trimmingCharacters(in: .whitespaces).isEmpty }) { return "Every column of the new table needs a type." }
            let names = included.map { $0.newName.trimmingCharacters(in: .whitespaces) }
            if names.uniqueByScalars().count != names.count { return "Two columns of the new table have the same name." }
        } else {
            let mapped = columns.compactMap(\.mapping)
            if mapped.isEmpty { return "Choose the table’s column for at least one of the file’s columns." }
            if mapped.uniqueByScalars().count != mapped.count { return "Two of the file’s columns go into the same column of the table." }
        }
        return nil
    }

    var canImport: Bool { !isReading && (isMany ? manyProblem == nil : setupProblem == nil) }

    /// The file's columns (by position) to the table's.
    var mapping: [String?] {
        isNewTable ? columns.map { $0.isIncluded ? $0.newName.trimmingCharacters(in: .whitespaces) : nil } : columns.map(\.mapping)
    }

    var createColumns: [(name: String, type: String)] {
        columns.filter(\.isIncluded).map { ($0.newName.trimmingCharacters(in: .whitespaces), $0.type.trimmingCharacters(in: .whitespaces)) }
    }

    var job: PGImportJob? {
        guard let file else { return nil }
        return PGImportJob(file: file, format: format, target: target, createsTable: isNewTable, createColumns: isNewTable ? createColumns : [],
                           mapping: mapping, method: method, truncatesFirst: !isNewTable && truncatesFirst)
    }

    // MARK: The file

    func chooseFile() {
        ImportFilePicking.choose(message: "Choose CSV, TSV or JSON files to import, or a SQL file to run.", over: closer.window) { [weak self] urls in
            self?.open(urls)
        }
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
        if isMany {
            var fields = fields(for: url)
            fields.isFromClipboard = true
            fields.fileName = "The clipboard"
            if !tableGiven { fields.table = "imported" }
            add([fields])
            return
        }
        open(url)
        isFromClipboard = true
        fileName = "The clipboard"
        if !tableGiven, table.isEmpty || table.hasPrefix("puggledb_clipboard") { table = "imported" }
    }

    func open(_ url: URL) {
        problem = nil
        if url.pathExtension.lowercased() == "sql" {
            // A script isn't rows: it's run, by Restore.
            let parent = closer.window?.sheetParent
            closer.close()
            PostgresRestoreSheet.show(connection: connection, database: database, file: url, over: parent)
            return
        }
        file = url
        isFromClipboard = false
        fileName = url.lastPathComponent
        fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
        kind = Self.kind(of: url)
        if !tableGiven { table = Self.tableName(for: url) }
        read()
    }

    static func kind(of url: URL) -> Kind {
        switch url.pathExtension.lowercased() {
        case "tsv", "tab": .tsv
        case "json", "jsonl", "ndjson", "geojson": .json
        default: .csv
        }
    }

    /// "customers" for Customers.csv: lower case, letters, digits and underscores, as an unquoted name is.
    static func tableName(for url: URL) -> String {
        let base = url.deletingPathExtension().lastPathComponent.lowercased()
        var name = String(base.map { $0.isLetter || $0.isNumber ? $0 : "_" })
        while name.contains("__") { name = name.replacingOccurrences(of: "__", with: "_") }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        if let first = name.first, first.isNumber { name = "t_" + name }
        return name.isEmpty ? "imported" : name
    }

    /// Reads the start of the file: its columns with their guessed types, and its first rows.
    func read() {
        guard let file else { return }
        readTask?.cancel()
        problem = nil
        isReading = true
        let format = format
        readTask = Task {
            defer { isReading = false }
            do {
                let preview = try await offMain { try PGImportJob.preview(of: file, format: format, rows: 20) }
                guard !Task.isCancelled else { return }
                let old = Dictionary(columns.map { (ScalarName($0.name), $0) }, uniquingKeysWith: { first, _ in first })
                columns = preview.columns.enumerated().map { index, column in
                    var made = FileColumn(index: index, name: column.name, guessedType: column.guessedType, mappedColumn: nil,
                                          newName: column.name, type: column.guessedType)
                    if let kept = old[ScalarName(column.name)] {
                        made.isIncluded = kept.isIncluded
                        made.newName = kept.newName
                        made.type = kept.type == kept.guessedType ? column.guessedType : kept.type
                    }
                    return made
                }
                rows = preview.rows
                matchColumns()
            } catch {
                guard !Task.isCancelled else { return }
                columns = []
                rows = []
                problem = "The file couldn’t be read: \(OpenConnection.message(error))"
            }
        }
    }

    // MARK: Several files

    var isMany: Bool { files.count > 1 }

    /// Opens what was chosen: one file as before (a SQL file in Restore), several as an import of several.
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
            file = nil
        }
        add(urls)
    }

    /// Adds files to the import, making it one of several: the file shown, if there's one, stays as the first.
    func add(_ urls: [URL]) {
        let chosen = urls.filter { $0.pathExtension.lowercased() != "sql" }
        problem = chosen.count < urls.count ? "A SQL file is run on its own, by Restore: choose it alone." : nil
        add(chosen.map(fields(for:)))
    }

    private func add(_ added: [FileFields]) {
        guard !added.isEmpty else { return }
        if isMany {
            storeSelected()
        } else {
            files = file != nil ? [FileSlot(id: UUID(), fields: currentFields)] : []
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

    private var currentFields: FileFields {
        FileFields(file: file, fileName: fileName, fileSize: fileSize, isFromClipboard: isFromClipboard, kind: kind, delimiter: delimiter, hasHeader: hasHeader,
                   nullText: nullText, table: table, columns: columns, rows: rows)
    }

    private func storeSelected() {
        guard let index = files.firstIndex(where: { $0.id == selectedFileID }) else { return }
        files[index].fields = currentFields
    }

    /// Puts a file's fields in the sheet: its start is read when it hasn't been, and its table's columns are listed
    /// again without changing where its columns go.
    private func show(_ fields: FileFields) {
        readTask?.cancel()
        columnsTask?.cancel()
        isReading = false
        file = fields.file
        fileName = fields.fileName
        fileSize = fields.fileSize
        isFromClipboard = fields.isFromClipboard
        kind = fields.kind
        delimiter = fields.delimiter
        hasHeader = fields.hasHeader
        nullText = fields.nullText
        table = fields.table
        columns = fields.columns
        rows = fields.rows
        tableColumns = []
        if columns.isEmpty {
            read()
            targetChanged()
        } else {
            columnsTask = Task {
                guard !isNewTable else { return }
                tableColumns = (try? await PostgresCatalog.columns(of: target, session: session)) ?? []
            }
        }
    }

    private func fields(for url: URL) -> FileFields {
        FileFields(file: url, fileName: url.lastPathComponent, fileSize: (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value,
                   isFromClipboard: false, kind: Self.kind(of: url), delimiter: "", hasHeader: true, nullText: "",
                   table: givenTable ?? Self.tableName(for: url), columns: [], rows: [])
    }

    /// Every file, the selected one as it's shown.
    private var allFields: [(id: UUID, fields: FileFields)] {
        files.map { ($0.id, $0.id == selectedFileID ? currentFields : $0.fields) }
    }

    private func target(of fields: FileFields) -> PGRelationRef {
        PGRelationRef(database: database.trimmingCharacters(in: .whitespaces), schema: schema.trimmingCharacters(in: .whitespaces),
                      name: fields.table.trimmingCharacters(in: .whitespaces))
    }

    private func isNewTable(_ fields: FileFields) -> Bool { !tableNames.containsByScalars(fields.table.trimmingCharacters(in: .whitespaces)) }

    /// The first file before `id` going into the same new table: it makes the table, and `id`'s file adds to it.
    func newTableMaker(before id: UUID?) -> FileFields? {
        let all = allFields
        guard let index = all.firstIndex(where: { $0.id == id }) else { return nil }
        let fields = all[index].fields
        guard isNewTable(fields) else { return nil }
        return all[..<index].first { target(of: $0.fields) == target(of: fields) }?.fields
    }

    var fileRows: [ImportFileRow] {
        allFields.map { id, fields in
            ImportFileRow(id: id, name: fields.fileName, size: fields.fileSize, target: target(of: fields).name, problem: slotProblem(id, fields))
        }
    }

    /// What's wrong with one file of several, or nil. A file never shown is checked when it's imported.
    private func slotProblem(_ id: UUID, _ fields: FileFields) -> String? {
        if fields.table.trimmingCharacters(in: .whitespaces).isEmpty { return "Name the table it goes into." }
        guard !fields.columns.isEmpty, newTableMaker(before: id) == nil else { return nil }
        if isNewTable(fields) {
            let included = fields.columns.filter(\.isIncluded)
            if included.isEmpty { return "Choose at least one column for the new table." }
            if included.contains(where: { $0.newName.trimmingCharacters(in: .whitespaces).isEmpty }) { return "Every column of the new table needs a name." }
            if included.contains(where: { $0.type.trimmingCharacters(in: .whitespaces).isEmpty }) { return "Every column of the new table needs a type." }
            let names = included.map { $0.newName.trimmingCharacters(in: .whitespaces) }
            if names.uniqueByScalars().count != names.count { return "Two columns of the new table have the same name." }
        } else {
            let mapped = fields.columns.compactMap(\.mapping)
            if mapped.isEmpty { return "Choose the table’s column for at least one of the file’s columns." }
            if mapped.uniqueByScalars().count != mapped.count { return "Two of the file’s columns go into the same column of the table." }
        }
        return nil
    }

    /// Why the files can't be imported as set up, or nil.
    var manyProblem: String? {
        if connection.isReadOnly { return "“\(connection.name)” is read-only: PuggleDB never writes to a read-only connection." }
        if database.trimmingCharacters(in: .whitespaces).isEmpty || schema.trimmingCharacters(in: .whitespaces).isEmpty { return "Choose the database and schema to import into." }
        for (id, fields) in allFields {
            if let problem = slotProblem(id, fields) { return "\(fields.fileName): \(problem)" }
        }
        return nil
    }

    var concurrency: ImportConcurrency { .relational() }

    var planItems: [ParallelImport.Item] {
        allFields.map { _, fields in
            let target = target(of: fields)
            return ParallelImport.Item(name: fields.fileName, bytes: fields.fileSize ?? 0, target: target.database + "." + target.schema + "." + target.name,
                                       preparesTarget: isNewTable(fields) || truncatesFirst)
        }
    }

    var planExplanation: String {
        ImportPlanText.explanation(concurrency, connections: "each file is written over a connection of its own, beside the ones the window uses")
    }

    /// A file's job as it's set up. A file never shown leaves its columns to the import: by name, or for a new table
    /// the file's own with their guessed types.
    private func job(for fields: FileFields) -> PGImportJob? {
        guard let file = fields.file else { return nil }
        let format: PGImportFormat = switch fields.kind {
        case .csv: .csv(delimiter: fields.delimiter, hasHeader: fields.hasHeader, nullText: fields.nullText)
        case .tsv: .csv(delimiter: "\t", hasHeader: fields.hasHeader, nullText: fields.nullText)
        case .json: .json
        }
        let isNew = isNewTable(fields)
        let mapping: [String?] = fields.columns.isEmpty ? [] : isNew
            ? fields.columns.map { $0.isIncluded ? $0.newName.trimmingCharacters(in: .whitespaces) : nil } : fields.columns.map(\.mapping)
        let createColumns = isNew ? fields.columns.filter(\.isIncluded).map { ($0.newName.trimmingCharacters(in: .whitespaces), $0.type.trimmingCharacters(in: .whitespaces)) } : []
        return PGImportJob(file: file, format: format, target: target(of: fields), createsTable: isNew, createColumns: createColumns, mapping: mapping,
                           method: method, truncatesFirst: !isNew && truncatesFirst)
    }

    /// Starts an import of several in Operations and closes the sheet.
    private func startMany() -> OperationsModel.Operation? {
        if let manyProblem {
            problem = manyProblem
            return nil
        }
        storeSelected()
        // A file adding to a new table that another makes has its columns matched to the new table's names when it runs.
        var planned: [(name: String, job: PGImportJob, first: [(name: String, newName: String?)]?)] = []
        for (id, fields) in allFields {
            guard let job = job(for: fields) else { continue }
            let maker = newTableMaker(before: id)
            let first = maker.flatMap { $0.columns.isEmpty ? nil : $0.columns.map { ($0.name, $0.isIncluded ? $0.newName.trimmingCharacters(in: .whitespaces) : nil) } }
            planned.append((fields.fileName, job, first))
        }
        let session = session
        let connection = connection
        let database = database.trimmingCharacters(in: .whitespaces)
        let schema = schema.trimmingCharacters(in: .whitespaces)
        let title = "Import \(planned.count) files"
        let plan = planned
        let operation = app.operations.start(title, detail: "into \(database).\(schema)", symbol: "square.and.arrow.down", connections: [connection.id],
                                             unit: .rows, partsTitle: "Files") { stop, progress in
            let jobs = plan.map { item -> (name: String, job: PGImportJob) in
                guard let first = item.first, let columns = try? PGImportJob.preview(of: item.job.file, format: item.job.format, rows: 0).columns else {
                    return (item.name, item.job)
                }
                var job = item.job
                job.mapping = ImportFollowerMapping.mapping(columns.map(\.name), first: first)
                return (item.name, job)
            }
            return try await PGImportJob.run(jobs, session: session, stop: stop, progress: progress)
        } finished: { report in
            PostgresTransferRefresh.schema(schema, of: database, on: connection)
            if report.failed > 0 || report.parts.contains(where: { $0.problem != nil }) {
                TransferReportSheet.show(report, title: title, unit: .rows, partsTitle: "Files")
            }
        }
        closer.close()
        return operation
    }

    // MARK: The target

    /// Lists the database's schemas and the schema's tables, and the target's columns when it's there; as they're
    /// typed, once the typing pauses.
    func loadTargets(after delay: Duration = .zero) {
        let session = session
        let database = database.trimmingCharacters(in: .whitespaces)
        let schema = schema.trimmingCharacters(in: .whitespaces)
        guard !database.isEmpty else { return }
        targetTask?.cancel()
        targetTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            let schemas = (try? await PostgresCatalog.schemas(in: database, session: session)) ?? []
            guard !Task.isCancelled else { return }
            schemaNames = schemas.filter { !$0.isSystem }.map(\.name)
            let relations = (try? await PostgresCatalog.relations(in: schema, database: database, session: session)) ?? []
            tableNames = relations.filter { [.table, .partitionedTable, .foreignTable].contains($0.kind) }.map(\.ref.name)
            await loadTableColumns()
        }
    }

    func loadTableColumns() async {
        guard !isNewTable else {
            tableColumns = []
            return
        }
        tableColumns = (try? await PostgresCatalog.columns(of: target, session: session)) ?? []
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

    /// Matches the file's columns to the table's: by name (exactly, scalar by scalar, or in any case when only one
    /// matches), else by position when no name matches at all.
    func matchColumns() {
        let writable = writableColumns.map(\.name)
        guard !writable.isEmpty else { return }
        var matched = columns.map { column -> String? in
            if writable.containsByScalars(column.name) { return column.name }
            let loose = writable.filter { $0.caseInsensitiveCompare(column.name) == .orderedSame }
            return loose.count == 1 ? loose[0] : nil
        }
        if matched.allSatisfy({ $0 == nil }) {
            matched = columns.indices.map { writable.indices.contains($0) ? writable[$0] : nil }
        }
        for index in columns.indices { columns[index].mapping = matched[index] }
    }

    // MARK: Importing

    /// Starts the import in Operations and closes the sheet. A copy that a row stops is a failure: nothing was written.
    @discardableResult
    func start() -> OperationsModel.Operation? {
        if isMany { return startMany() }
        if let setupProblem {
            problem = setupProblem
            return nil
        }
        guard let job else { return nil }
        let session = session
        let connection = connection
        let title = "Import \(fileName)"
        let target = job.target
        let operation = app.operations.start(title, detail: "into \(target.database).\(target.qualifiedName)", symbol: "square.and.arrow.down",
                                             connections: [connection.id], unit: .rows) { stop, progress in
            let report = try await job.run(session: session, stop: stop, progress: progress)
            if job.method == .copy, report.failed > 0, !report.wasStopped {
                let issue = report.issues.first.map { "\($0.location): \($0.message)" } ?? ""
                throw TransferError("Nothing was imported: a copy writes every row or none. " + issue)
            }
            return report
        } finished: { report in
            PostgresTransferRefresh.schema(target.schema, of: target.database, on: connection)
            if report.failed > 0 { TransferReportSheet.show(report, title: title, unit: .rows) }
        }
        closer.close()
        return operation
    }

    var canSaveAsTask: Bool { canImport && !isFromClipboard && !isMany }

    func saveAsTask() {
        guard canSaveAsTask, let file, let job else { return }
        do {
            let task = PGImportTask(connectionID: connection.id, source: try TaskLocation(url: file, isFolder: false), format: format, target: job.target,
                                    createsTable: job.createsTable, createColumns: job.createColumns.map { PGImportTask.Column(name: $0.name, type: $0.type) },
                                    mapping: job.mapping, method: method, truncatesFirst: job.truncatesFirst)
            let parent = closer.window?.sheetParent
            closer.close()
            app.tasks.saveNew(.postgresImport(task), suggestedName: "Import \(file.lastPathComponent)", over: parent)
        } catch {
            problem = OpenConnection.message(error)
        }
    }
}

/// Lists a schema's tables again in the explorer of whichever window has the connection, after a transfer changed them.
@MainActor
enum PostgresTransferRefresh {
    static func schema(_ schema: String, of database: String, on connection: PostgresOpenConnection) {
        Task {
            guard let node = connection.database(database) else { return }
            if node.schema(schema) == nil, node.schemas != nil { await node.loadSchemas() }
            await node.schema(schema)?.loadObjects()
        }
    }
}

private struct PostgresImportView: View {
    @Bindable var state: PostgresImportState
    @State private var isDropTarget = false

    var body: some View {
        VStack(spacing: 0) {
            sourceBar
            Divider()
            HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if state.isMany { filesSection }
                        if state.kind != .json { fileSection }
                        targetSection
                        methodSection
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 350)
                Divider()
                columnsArea
            }
            Divider()
            HStack {
                if let problem = state.problem ?? (state.isMany ? state.manyProblem : state.columns.isEmpty ? nil : state.setupProblem) {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.db(11.5)).foregroundStyle(Theme.danger).lineLimit(2)
                }
                Spacer()
                Button("Save as Task…") { state.saveAsTask() }
                    .disabled(!state.canSaveAsTask)
                    .help("Save this import to run again from Tasks, now or on a schedule")
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button(state.isMany ? "Import \(state.files.count) Files" : "Import") { state.start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!state.canImport)
            }
            .padding(14)
        }
        // A file of several is shown afresh, so its settings don't read as changes to the one before.
        .id(state.selectedFileID)
        .frame(minWidth: 860, minHeight: 560)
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
            hint: "Click a file to see it, and to set how it reads, its table and its columns. The database, schema and how rows go in are for every file.",
            add: {
                ImportFilePicking.choose(message: "Choose CSV, TSV or JSON files to add.", prompt: "Add", over: state.closer.window) { urls in state.add(urls) }
            },
            remove: { state.removeFile($0) }
        )
    }

    private var sourceBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(state.isMany ? "\(state.files.count) files" : state.fileName.isEmpty ? "Choose a file to import" : state.fileName)
                    .font(.db(14, .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    if state.isMany {
                        Text(state.planItems.reduce(Int64(0)) { $0 + $1.bytes }.fileSize)
                        Text("· showing \(state.fileName)").lineLimit(1).truncationMode(.middle)
                    } else if let size = state.fileSize {
                        Text(size.fileSize)
                    }
                    Text("into \(state.connection.name)")
                }
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
            }
            if state.isReading { ProgressView().controlSize(.small) }
            Spacer()
            Picker("Format", selection: $state.kind) {
                ForEach(PostgresImportState.Kind.allCases) { kind in Text(kind.rawValue).tag(kind) }
            }
            .labelsHidden()
            .fixedSize()
            .onChange(of: state.kind) { _, _ in state.read() }
            Button("Choose…") { state.chooseFile() }
                .help("Choose one file or several")
            Button("Paste") { state.pasteFromClipboard() }
                .help(state.isMany ? "Add the clipboard’s CSV or JSON text to the files" : "Import CSV or JSON text from the clipboard")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    // MARK: Options

    private var fileSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle((state.kind == .tsv ? "TSV" : "CSV") + (state.isMany ? " · \(state.fileName)" : ""))
            if state.kind == .csv {
                Picker("Delimiter", selection: $state.delimiter) {
                    Text("Find it").tag("")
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
            }
            Text("A quoted cell is never NULL: \"\" is an empty string.").font(.db(10.5)).foregroundStyle(Theme.textTertiary)
        }
        .toggleStyle(.checkbox)
    }

    private var targetSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Into")
            FieldRow("Database", width: 70) {
                ComboField(text: $state.database, choices: state.databaseNames, placeholder: "Database")
                    .onSubmit { state.loadTargets() }
                    .onChange(of: state.chosenDatabase) { _, _ in state.loadTargets(after: .milliseconds(300)) }
            }
            FieldRow("Schema", width: 70) {
                ComboField(text: $state.schema, choices: state.schemaNames, placeholder: "Schema")
                    .onChange(of: state.schema) { _, _ in state.loadTargets(after: .milliseconds(300)) }
            }
            FieldRow("Table", width: 70) {
                ComboField(text: $state.table, choices: state.tableNames, placeholder: "Table")
                    .onChange(of: state.table) { _, _ in state.targetChanged() }
            }
            Text(tableNote)
                .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var tableNote: String {
        if let maker = state.newTableMaker(before: state.selectedFileID) {
            return "\(maker.fileName) makes this new table first: this file’s rows are added to it, its columns going into the table’s of the same names."
        }
        let note = state.isNewTable ? "A new table is made from the file’s columns, with the types below."
            : "The table exists: the rows are added to it, each of the file’s columns into the column chosen below."
        return state.isMany ? "\(state.fileName): " + note : note
    }

    private var methodSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("How")
            Picker("Method", selection: $state.method) {
                Text("COPY: fastest, every row or none").tag(PGImportMethod.copy)
                Text("INSERTs: a bad row is skipped, the rest go in").tag(PGImportMethod.insert)
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
            Toggle("Empty the table first (TRUNCATE), in the same transaction", isOn: $state.truncatesFirst)
                .toggleStyle(.checkbox)
                .disabled(state.isNewTable)
            Text("The import runs in the background: its progress shows in Operations, and what it did, at the end.")
                .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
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
                if let maker = state.newTableMaker(before: state.selectedFileID) {
                    Text("\(maker.fileName) makes this table, so its columns are set there. This file’s columns go into the columns of the same names.")
                        .font(.db(12)).foregroundStyle(Theme.textSecondary).padding(16)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else if state.isNewTable {
                    newTableColumns
                } else {
                    mappingColumns
                }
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
                PostgresRowsPreview(columns: state.columns.map(\.name), rows: state.rows)
            }
            .frame(minHeight: 120)
        }
        .background(Theme.surface)
    }

    private var newTableColumns: some View {
        Table($state.columns) {
            TableColumn("") { $column in
                Toggle("", isOn: $column.isIncluded).labelsHidden().toggleStyle(.checkbox)
            }
            .width(24)
            TableColumn("Column") { $column in
                TextField("Name", text: $column.newName).textFieldStyle(.plain).font(.code(11.5))
            }
            .width(min: 100, ideal: 160)
            TableColumn("Type") { $column in
                PostgresTypeField(type: $column.type, guessed: column.guessedType)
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
                Image(systemName: "arrow.right").font(.system(size: 10)).foregroundStyle(Theme.textTertiary)
            }
            .width(18)
            TableColumn("Into the Column") { $column in
                // By the columns' names' scalars: of two that differ only in how an accent is written, each is a choice.
                Picker("Column", selection: $column.mappedColumn) {
                    Text("Skip it").tag(ScalarName?.none)
                    ForEach(state.writableColumns, id: \.name.scalarName) { info in
                        Text("\(info.name) (\(info.type.name))").tag(Optional(info.name.scalarName))
                    }
                }
                .labelsHidden()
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

/// A column's type, typed or chosen from the common ones (the one guessed from the file first).
struct PostgresTypeField: View {
    @Binding var type: String
    let guessed: String

    var body: some View {
        HStack(spacing: 4) {
            TextField("type", text: $type).textFieldStyle(.plain).font(.code(11.5))
            Menu {
                Button("\(guessed) (guessed)") { type = guessed }
                Divider()
                ForEach(PostgresImportSheet.types.filter { $0 != guessed }, id: \.self) { name in
                    Button(name) { type = name }
                }
            } label: {
                Image(systemName: "chevron.down")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }
}

/// Rows as a grid of text, for previews: each value as it reads, NULL dimmed.
struct PostgresRowsPreview: View {
    let columns: [String]
    let rows: [PGRow]

    var body: some View {
        if columns.isEmpty {
            Text("No rows to show.").font(.db(12)).foregroundStyle(Theme.textTertiary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView([.horizontal, .vertical]) {
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                    GridRow {
                        ForEach(Array(columns.enumerated()), id: \.offset) { _, name in
                            Text(name).font(.code(11, .semibold)).foregroundStyle(Theme.textSecondary)
                                .lineLimit(1)
                                .frame(width: 130, alignment: .leading)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                        }
                    }
                    .background(Theme.bar)
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        GridRow {
                            ForEach(columns.indices, id: \.self) { column in
                                let value = row.indices.contains(column) ? row[column] : nil
                                Text(value ?? "NULL")
                                    .font(.code(11))
                                    .foregroundStyle(value == nil ? Theme.textTertiary : Theme.textPrimary)
                                    .lineLimit(1)
                                    .frame(width: 130, alignment: .leading)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                            }
                        }
                        .background(index.isMultiple(of: 2) ? Color.clear : Theme.bar.opacity(0.5))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
    }
}
