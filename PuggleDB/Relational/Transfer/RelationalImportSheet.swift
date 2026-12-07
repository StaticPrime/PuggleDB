import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// The SQL windows' Import sheet (File ▸ Import…, ⇧⌘I, or files dropped on the explorer): a CSV, TSV or JSON file into a
/// table, one that's there or a new one made from the file's columns, or several files into their tables at once. It reads the start of the file to show its rows
/// and to guess each column's type in the kind's words, which can be changed; the file's columns are matched to the
/// table's by name, which can be changed too. The rows go in by the kind's bulk load or by INSERTs, in one transaction,
/// in Operations (`RelationalImportJob`); rows that can't go in are reported by row or line, and the rest go in. It can
/// be saved as a task.
@MainActor
enum RelationalImportSheet {
    /// The sheet opened last, while it's there: for the self-tests, which drop files on the explorer.
    static weak var shown: RelationalImportState?

    /// Opens the sheet aimed at a table of `connection` (`table` in `schema` of `database`, there or to be made), with
    /// `file` read straight away, or a file chosen first.
    @discardableResult
    static func show(connection: RelationalOpenConnection, database: String?, schema: String?, table: String?, file: URL? = nil, files: [URL] = [],
                     over window: NSWindow?) -> RelationalImportState? {
        guard let session = connection.session, let app = connection.workspace?.app else { return nil }
        let closer = SheetCloser()
        let state = RelationalImportState(connection: connection, session: session, database: database, schema: schema, table: table, app: app, closer: closer)
        shown = state
        RelationalTransferSheet.present("Import", size: NSSize(width: 960, height: 660), over: window, closer: closer, content: RelationalImportView(state: state))
        state.loadTargets()
        state.loadBulkLoadNote()
        if !files.isEmpty {
            state.open(files)
        } else if let file {
            state.open(file)
        } else {
            DispatchQueue.main.async { state.chooseFile() }
        }
        return state
    }
}

/// What a kind's dialect says its imports check as each row goes in, when that isn't the constraints and triggers most
/// kinds check: Redshift enforces only NOT NULL and the column types, since its keys only inform its planner and it has
/// no CHECK constraints or triggers. The Import sheet says it in the dialect's words.
nonisolated protocol RelationalImportChecking: Sendable {
    /// The clause the Import sheet says it with: "checking only NOT NULL and the column types".
    var importChecking: String { get }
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
        var rows: [RelationalRow]
        var foundDelimiter: String
    }

    /// One file of several.
    struct FileSlot: Identifiable {
        let id: UUID
        var fields: FileFields
    }

    /// Whether two of a new table's column names are one column's, as the server compares column names: MySQL and MariaDB in any case
    /// but scalar by scalar (two names that differ only in how an accent is written are two columns), the others in any
    /// case as Swift compares text.
    static func repeatsColumnName(_ names: [String], kind: DatabaseKind) -> Bool {
        let names = names.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        if kind == .mySQL || kind == .auroraMySQL || kind == .mariaDB { return Set(names.map(ScalarName.init)).count != names.count }
        return Set(names).count != names.count
    }

    /// Whether two of a file's columns go into one column of the table: its columns as listed, told apart scalar by scalar.
    static func repeatsMapping(_ mapped: [String]) -> Bool {
        Set(mapped.map(ScalarName.init)).count != mapped.count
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
    /// The database the rows go into.
    var database: String {
        get { chosenDatabase.text }
        set { chosenDatabase = ScalarName(newValue) }
    }
    /// `database` by its name's scalars: of two names that differ only in how an accent is written (MySQL keeps both),
    /// choosing the other from the field's menu is a change, which lists its tables.
    var chosenDatabase: ScalarName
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
    /// What the kind says about how its bulk load sends rows on this connection (MySQL's: LOAD DATA LOCAL INFILE or INSERT
    /// statements, and why), once it's read.
    private(set) var bulkLoadNote: String?
    /// Why rows that go into the table stay when the import fails after them, in a clause (MySQL's tables whose storage engine
    /// has no transactions); nil when its transaction undoes them.
    private(set) var rowsStayBecause: String?
    /// What the last import's report noted (MySQL's: which load method ran and why, the server's notes).
    private(set) var outcomeNotes: [String] = []
    /// A table given when the sheet opened stays the target whatever file is chosen.
    @ObservationIgnored private let givenTable: String?
    private var tableGiven: Bool { givenTable != nil }
    @ObservationIgnored private var readTask: Task<Void, Never>?
    @ObservationIgnored private var targetTask: Task<Void, Never>?
    @ObservationIgnored private var columnsTask: Task<Void, Never>?
    @ObservationIgnored private var precedentsTask: Task<Void, Never>?
    /// For each table the files of an import of several go into, the others among them its rows refer to (MySQL's foreign
    /// keys), whose files go first; empty for kinds that don't say.
    private(set) var precedents: [RelationalObjectRef: Set<RelationalObjectRef>] = [:]
    /// The files of an import of several, when there are two or more; the one selected is in the fields above, and its
    /// slot is brought up to date when another is selected or the import starts.
    private(set) var files: [FileSlot] = []
    private(set) var selectedFileID: UUID?

    init(connection: RelationalOpenConnection, session: any RelationalSession, database: String?, schema: String?, table: String?, app: AppModel,
         closer: SheetCloser) {
        self.connection = connection
        self.session = session
        self.app = app
        self.closer = closer
        choices = RelationalTransferChoices.choices(for: connection.kind)
        chosenDatabase = ScalarName(database ?? connection.initialDatabase)
        self.schema = schema ?? choices.defaultSchema
        self.table = table ?? ""
        givenTable = table
        method = session.dialect.capabilities.contains(.bulkLoad) ? .bulkLoad : .insert
    }

    var dialect: any RelationalDialect { session.dialect }

    /// Reads what the kind says about its bulk load on this connection, for the How section.
    func loadBulkLoadNote() {
        guard let support = choices.importSupport else { return }
        let connection = connection
        Task { bulkLoadNote = await support.bulkLoadNote(on: connection) }
    }

    /// Whether objects live in schemas.
    var usesSchemas: Bool { dialect.capabilities.contains(.schemas) }

    /// Whether the kind loads rows faster than INSERTs.
    var hasBulkLoad: Bool { dialect.capabilities.contains(.bulkLoad) }

    var databaseNames: [String] { RelationalTransferDatabases.names(on: connection, keeping: database) }

    /// Whether the import makes its table: the schema has none of that name (`listed`).
    var isNewTable: Bool {
        Self.listed(table.trimmingCharacters(in: .whitespaces), in: tableNames) == nil
    }

    /// The name among `names` (tables, or a table's columns) a typed one stands for, as the server lists it: the one written
    /// exactly so, scalar by scalar, as MySQL keeps two names that differ only in how an accent is written apart; else the
    /// only one that differs by case (a server that folds case); else the only one that differs by case or in how an accent
    /// is written (a file's name or header written the other way). Nil when none is, or more than one.
    static func listed(_ name: String, in names: [String]) -> String? {
        if let exact = names.first(where: { ScalarName.same($0, name) }) { return exact }
        let lowered = name.lowercased()
        let byCase = names.filter { ScalarName.same($0.lowercased(), lowered) }
        if !byCase.isEmpty { return byCase.count == 1 ? byCase[0] : nil }
        let alike = names.filter { $0.caseInsensitiveCompare(name) == .orderedSame }
        return alike.count == 1 ? alike[0] : nil
    }

    var format: RelationalImportFormat {
        switch kind {
        case .csv: .csv(delimiter: delimiter, hasHeader: hasHeader, nullText: nullText)
        case .tsv: .csv(delimiter: "\t", hasHeader: hasHeader, nullText: nullText)
        case .json: .json
        }
    }

    /// The table, named as the server lists it when it's there (`listed`).
    var target: RelationalObjectRef {
        let name = table.trimmingCharacters(in: .whitespaces)
        return RelationalObjectRef(database: database.trimmingCharacters(in: .whitespaces), schema: usesSchemas ? schema.trimmingCharacters(in: .whitespaces) : "",
                                   name: Self.listed(name, in: tableNames) ?? name)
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
            if Self.repeatsColumnName(included.map(\.newName), kind: connection.kind) { return "Two columns of the new table have the same name." }
        } else {
            let mapped = columns.compactMap(\.mapping)
            if mapped.isEmpty { return "Choose the table’s column for at least one of the file’s columns." }
            if Self.repeatsMapping(mapped) { return "Two of the file’s columns go into the same column of the table." }
        }
        return nil
    }

    var canImport: Bool { !isReading && (isMany ? manyProblem == nil : setupProblem == nil) }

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

    // MARK: Several files

    var isMany: Bool { files.count > 1 }

    /// Opens what was chosen: one file as before (a SQL file is run), several as an import of several.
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
        problem = chosen.count < urls.count ? "A SQL file is run on its own: choose it alone." : nil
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
        defer { loadPrecedents() }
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
        defer { loadPrecedents() }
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
                   nullText: nullText, table: table, columns: columns, rows: rows, foundDelimiter: foundDelimiter)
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
        foundDelimiter = fields.foundDelimiter
        tableColumns = []
        if columns.isEmpty {
            read()
            targetChanged()
        } else {
            columnsTask = Task {
                guard !isNewTable else { return }
                tableColumns = (try? await dialect.catalog.columns(of: target, session: session)) ?? []
            }
        }
    }

    private func fields(for url: URL) -> FileFields {
        FileFields(file: url, fileName: url.lastPathComponent, fileSize: RelationalTransferText.fileSize(of: url), isFromClipboard: false, kind: Self.kind(of: url),
                   delimiter: "", hasHeader: true, nullText: "", table: givenTable ?? RelationalTransferText.tableName(for: url), columns: [], rows: [],
                   foundDelimiter: "")
    }

    /// Every file, the selected one as it's shown.
    private var allFields: [(id: UUID, fields: FileFields)] {
        files.map { ($0.id, $0.id == selectedFileID ? currentFields : $0.fields) }
    }

    /// A file's table, named as the server lists it when it's there (`listed`).
    private func target(of fields: FileFields) -> RelationalObjectRef {
        let name = fields.table.trimmingCharacters(in: .whitespaces)
        return RelationalObjectRef(database: database.trimmingCharacters(in: .whitespaces), schema: usesSchemas ? schema.trimmingCharacters(in: .whitespaces) : "",
                                   name: Self.listed(name, in: tableNames) ?? name)
    }

    private func isNewTable(_ fields: FileFields) -> Bool {
        Self.listed(fields.table.trimmingCharacters(in: .whitespaces), in: tableNames) == nil
    }

    /// Whether two files' tables are one: tables that are there by their names as the server lists them, scalar by scalar;
    /// new ones as the server takes two names, the import's own rule (`RelationalDatabaseNames.areSame`): MySQL's in any
    /// case only where `lower_case_table_names` folds it, and never two ways of writing an accent as one; SQL Server's by
    /// its collation.
    private func sameTable(_ lhs: RelationalObjectRef, _ rhs: RelationalObjectRef) -> Bool {
        guard ScalarName.same(lhs.database, rhs.database) else { return false }
        if tableNames.containsByScalars(lhs.name) || tableNames.containsByScalars(rhs.name) {
            return ScalarName.same(lhs.schema, rhs.schema) && ScalarName.same(lhs.name, rhs.name)
        }
        func same(_ one: String, _ other: String) -> Bool { RelationalDatabaseNames.areSame(one, other, kind: session.kind, dialect: dialect) }
        return same(lhs.schema, rhs.schema) && same(lhs.name, rhs.name)
    }

    /// The first file before `id` going into the same new table: it makes the table, and `id`'s file adds to it.
    func newTableMaker(before id: UUID?) -> FileFields? {
        let all = allFields
        guard let index = all.firstIndex(where: { $0.id == id }) else { return nil }
        let fields = all[index].fields
        guard isNewTable(fields) else { return nil }
        return all[..<index].first { sameTable(target(of: $0.fields), target(of: fields)) }?.fields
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
            if Self.repeatsColumnName(included.map(\.newName), kind: connection.kind) { return "Two columns of the new table have the same name." }
        } else {
            let mapped = fields.columns.compactMap(\.mapping)
            if mapped.isEmpty { return "Choose the table’s column for at least one of the file’s columns." }
            if Self.repeatsMapping(mapped) { return "Two of the file’s columns go into the same column of the table." }
        }
        return nil
    }

    /// Why the files can't be imported as set up, or nil.
    var manyProblem: String? {
        if connection.isReadOnly { return RelationalTransferText.readOnly(connection) }
        if database.trimmingCharacters(in: .whitespaces).isEmpty || (usesSchemas && schema.trimmingCharacters(in: .whitespaces).isEmpty) {
            return usesSchemas ? "Choose the database and schema to import into." : "Choose the database to import into."
        }
        for (id, fields) in allFields {
            if let problem = slotProblem(id, fields) { return "\(fields.fileName): \(problem)" }
        }
        return nil
    }

    var concurrency: ImportConcurrency { .relational() }

    /// The files' tables that are emptied together, by one of the files: those emptied first whose rows refer to one another.
    private var emptiedTogether: [RelationalObjectRef: [RelationalObjectRef]] {
        guard truncatesFirst, !precedents.isEmpty else { return [:] }
        return RelationalImportJob.emptiedTogether(allFields.filter { !isNewTable($0.fields) }.map { target(of: $0.fields) }, precedents: precedents)
    }

    var planItems: [ParallelImport.Item] {
        var targets: [RelationalObjectRef] = []
        let together = emptiedTogether
        return allFields.map { _, fields in
            // Files going into one table share its target: new tables are one when the server takes their names for one.
            var target = target(of: fields)
            if let same = targets.first(where: { sameTable($0, target) }) { target = same } else { targets.append(target) }
            return ParallelImport.Item(name: fields.fileName, bytes: fields.fileSize ?? 0, target: target.database + "." + target.displayName,
                                       preparesTarget: isNewTable(fields) || truncatesFirst,
                                       after: Set((precedents[target] ?? []).map { ScalarName($0.database + "." + $0.displayName) }),
                                       preparedBy: together[target]?.last.map { $0.database + "." + $0.displayName })
        }
    }

    var planExplanation: String {
        ImportPlanText.explanation(concurrency, connections: "each file is written over a connection of its own, beside the ones the window uses")
            + (precedents.isEmpty ? "" : " Files going into a table whose rows refer to another’s (a foreign key) wait for that table’s files.")
            + (emptiedTogether.isEmpty ? "" : " Tables emptied first whose rows refer to one another are emptied together, by the first of their files: if it fails, "
                + "nothing is emptied and the others aren’t imported.")
    }

    /// Reads which of the files' tables refer to one another, for the plan.
    private func loadPrecedents() {
        precedentsTask?.cancel()
        guard isMany else {
            precedents = [:]
            return
        }
        let targets = allFields.map { target(of: $0.fields) }
        let session = session
        precedentsTask = Task {
            let found = await RelationalImportJob.precedents(of: targets, session: session)
            guard !Task.isCancelled else { return }
            precedents = found
        }
    }

    /// A file's job as it's set up. A file never shown leaves its columns to the import: by name, or for a new table
    /// the file's own with their guessed types.
    private func job(for fields: FileFields) -> RelationalImportJob? {
        guard let file = fields.file else { return nil }
        let format: RelationalImportFormat = switch fields.kind {
        case .csv: .csv(delimiter: fields.delimiter, hasHeader: fields.hasHeader, nullText: fields.nullText)
        case .tsv: .csv(delimiter: "\t", hasHeader: fields.hasHeader, nullText: fields.nullText)
        case .json: .json
        }
        let isNew = isNewTable(fields)
        let mapping: [String?] = fields.columns.isEmpty ? [] : isNew
            ? fields.columns.map { $0.isIncluded ? $0.newName.trimmingCharacters(in: .whitespaces) : nil } : fields.columns.map(\.mapping)
        let createColumns = isNew ? fields.columns.filter(\.isIncluded).map {
            RelationalImportJob.Column(name: $0.newName.trimmingCharacters(in: .whitespaces), type: $0.type.trimmingCharacters(in: .whitespaces))
        } : []
        return RelationalImportJob(file: file, format: format, target: target(of: fields), createsTable: isNew, createColumns: createColumns, mapping: mapping,
                                   method: method, truncatesFirst: !isNew && truncatesFirst)
    }

    /// Starts an import of several in Operations and closes the sheet, once a production connection has confirmed it.
    private func startMany() async -> OperationsModel.Operation? {
        if let manyProblem {
            problem = manyProblem
            return nil
        }
        storeSelected()
        let database = database.trimmingCharacters(in: .whitespaces)
        let count = allFields.count
        let what = truncatesFirst ? "empties tables that are there first, then imports \(count) files into them" : "imports \(count) files"
        guard await RelationalTransferSheet.confirm(truncatesFirst ? .bulk : .edit, on: connection, title: "Import into “\(connection.name)”?",
                                                    message: "This \(what), into \(database), on a production connection.", action: "Import") else { return nil }
        // A file adding to a new table that another makes goes into that table as it's spelled there, with its columns
        // matched to the new table's names when it runs.
        var planned: [(name: String, job: RelationalImportJob, first: [(name: String, newName: String?)]?)] = []
        for (id, fields) in allFields {
            guard var job = job(for: fields) else { continue }
            let maker = newTableMaker(before: id)
            if let maker { job.target = target(of: maker) }
            let first = maker.flatMap { $0.columns.isEmpty ? nil : $0.columns.map { ($0.name, $0.isIncluded ? $0.newName.trimmingCharacters(in: .whitespaces) : nil) } }
            planned.append((fields.fileName, job, first))
        }
        let plan = planned
        let session = session
        let connection = connection
        let dialect = dialect
        let title = "Import \(plan.count) files"
        let operation = app.operations.start(title, detail: "into \(database)", symbol: "square.and.arrow.down", connections: [connection.id], unit: .rows,
                                             partsTitle: "Files") { stop, progress in
            let jobs = plan.map { item -> (name: String, job: RelationalImportJob) in
                guard let first = item.first,
                      let columns = try? RelationalImportJob.preview(of: item.job.file, format: item.job.format, rows: 0, dialect: dialect).columns else {
                    return (item.name, item.job)
                }
                var job = item.job
                job.mapping = ImportFollowerMapping.mapping(columns.map(\.name), first: first)
                return (item.name, job)
            }
            return try await RelationalImportJob.run(jobs, session: session, stop: stop, progress: progress)
        } finished: { [weak self] report in
            RelationalTransferRefresh.objectsChanged(in: database, on: connection)
            self?.outcomeNotes = report.notes
            if report.failed > 0 || report.parts.contains(where: { $0.problem != nil }) || !report.notes.isEmpty {
                TransferReportSheet.show(report, title: title, unit: .rows, partsTitle: "Files")
            }
        }
        closer.close()
        return operation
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
            loadPrecedents()
        }
    }

    func loadTableColumns() async {
        guard !isNewTable else {
            tableColumns = []
            rowsStayBecause = nil
            return
        }
        // The table as the server names it, whatever case it was typed in (`target`).
        let ref = target
        tableColumns = (try? await dialect.catalog.columns(of: ref, session: session)) ?? []
        matchColumns()
        rowsStayBecause = await RelationalImportJob.rowsStayBecause(in: ref, session: session)
    }

    /// What emptying the table first is, and how the rows go in, for a table whose rows its import can't undo (why, in a
    /// clause) or another.
    static func emptyingWords(rowsStayBecause reason: String?) -> String {
        reason == nil ? "Empty the table first, in the same transaction" : "Empty the table first"
    }

    /// What going in checks, unless the dialect says otherwise (`RelationalImportChecking`).
    static let checksConstraintsAndTriggers = "checking constraints and firing triggers"

    /// What a row going in is checked for, in the dialect's words: "checking constraints and firing triggers" unless it
    /// says otherwise (`RelationalImportChecking`).
    static func checkingWords(dialect: any RelationalDialect) -> String {
        (dialect as? any RelationalImportChecking)?.importChecking ?? checksConstraintsAndTriggers
    }

    /// What this import's rows are checked for as they go in, in its kind's words.
    var checkingWords: String { Self.checkingWords(dialect: dialect) }

    static func sendingWords(rowsStayBecause reason: String?, checking: String = checksConstraintsAndTriggers) -> String {
        let rest = "a row that can’t go in is reported by its row or line, and the rest go in. Its progress shows in Operations."
        guard let reason else { return "Either way it runs in one transaction, \(checking); " + rest }
        return reason.prefix(1).uppercased() + reason.dropFirst() + ", so each row goes in as a statement of its own, \(checking), and what "
            + "went in (or was emptied) stays so if the import fails; " + rest
    }

    func targetChanged() {
        columnsTask?.cancel()
        columnsTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await loadTableColumns()
            loadPrecedents()
        }
    }

    /// Matches the file's columns to the table's: by name (exactly, or in any case or way of writing an accent when only
    /// one matches so: `listed`), else by position when no name matches at all (leaving out identity columns, which the
    /// server numbers).
    func matchColumns() {
        let writable = writableColumns
        guard !writable.isEmpty else { return }
        let names = writable.map(\.name)
        // Each the table's own name (`listed`), so rows go into the column as the server spells it.
        var matched = columns.map { Self.listed($0.name, in: names) }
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
        if isMany { return await startMany() }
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
        } finished: { [weak self] report in
            RelationalTransferRefresh.objectsChanged(in: target.database, on: connection)
            self?.outcomeNotes = report.notes
            if report.failed > 0 || !report.notes.isEmpty { TransferReportSheet.show(report, title: title, unit: .rows) }
        }
        closer.close()
        return operation
    }

    var canSaveAsTask: Bool { canImport && !isFromClipboard && !isMany }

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
                        if state.isMany { filesSection }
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
                RelationalTransferProblem(text: state.problem ?? (state.isMany ? state.manyProblem : state.columns.isEmpty ? nil : state.setupProblem))
                Spacer()
                Button("Save as Task…") { state.saveAsTask() }
                    .disabled(!state.canSaveAsTask)
                    .help("Save this import to run again from Tasks, now or on a schedule")
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button(state.isMany ? "Import \(state.files.count) Files" : "Import") { Task { await state.start() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!state.canImport)
            }
            .padding(14)
        }
        // A file of several is shown afresh, so its settings don't read as changes to the one before.
        .id(state.selectedFileID)
        .frame(minWidth: 880, minHeight: 560)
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
            hint: "Click a file to see it, and to set how it reads, its table and its columns. The database\(state.usesSchemas ? ", schema" : "") and how rows go in are for every file.",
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
                .accessibilityHidden(true)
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
                ForEach(RelationalImportState.Kind.allCases) { kind in Text(kind.rawValue).tag(kind) }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("Format")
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
                    .onChange(of: state.chosenDatabase) { _, _ in state.loadTargets(after: .milliseconds(300)) }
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
            RelationalTransferNote(tableNote)
        }
    }

    private var tableNote: String {
        if let maker = state.newTableMaker(before: state.selectedFileID) {
            return "\(maker.fileName) makes this new table first: this file’s rows are added to it, its columns going into the table’s of the same names."
        }
        let note = state.isNewTable ? "A new table is made from the file’s columns, with the types beside them. A later row a guessed type can’t hold widens its column."
            : "The table is there: the rows are added to it, each of the file’s columns into the column chosen beside it."
        return state.isMany ? "\(state.fileName): " + note : note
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
            if state.method == .bulkLoad || !state.hasBulkLoad, state.rowsStayBecause == nil, let note = state.bulkLoadNote {
                RelationalTransferNote(note).padding(.leading, 20)
            }
            Toggle(RelationalImportState.emptyingWords(rowsStayBecause: state.rowsStayBecause), isOn: $state.truncatesFirst)
                .toggleStyle(.checkbox)
                .disabled(state.isNewTable)
            RelationalTransferNote(RelationalImportState.sendingWords(rowsStayBecause: state.rowsStayBecause, checking: state.checkingWords))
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
