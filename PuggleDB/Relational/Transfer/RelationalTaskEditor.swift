import AppKit
import PuggleDBKit
import SwiftUI

/// A SQL connection in the library a task can use: SQL Server's, Azure SQL Database's, and the SQL kinds to come.
struct RelationalTaskConnectionChoice: Identifiable, Hashable {
    let id: ConnectionProfile.ID
    let name: String
    let kind: DatabaseKind
    let isReadOnly: Bool
    let isProduction: Bool

    /// Every connection of a kind with a SQL connector, in the library's order.
    static func all(in app: AppModel) -> [RelationalTaskConnectionChoice] {
        app.library.connections.compactMap { saved in
            guard app.relationalConnector(for: saved.kind) != nil else { return nil }
            return RelationalTaskConnectionChoice(id: saved.id, name: saved.displayName, kind: saved.kind, isReadOnly: saved.isReadOnly,
                                                  isProduction: saved.relationalSettings.isProduction)
        }
    }

    /// "Pug Shop", "Pug Shop (read-only)".
    var title: String {
        name + (isReadOnly ? " (read-only)" : "") + (isProduction && !isReadOnly ? " (production)" : "")
    }
}

/// The Tasks window's editor for a SQL task (Edit…): what a script, an export, an import, a copy of tables or a dump does,
/// changed without making the task again: its connections, databases and tables, its options, and the file or folder it
/// reads or writes, which can be chosen again. Each change is checked as the sheets check it before it's saved.
@MainActor
@Observable
final class RelationalTaskEditorState: Identifiable {
    enum Kind {
        case script, export, importing, copy, dump
    }

    enum ScriptSource: Hashable {
        case text, file
    }

    enum DumpScopeKind: Hashable {
        case database, schemas, objects
    }

    let id = UUID()
    let task: TaskDefinition
    let model: TaskLibraryModel
    let kind: Kind
    let connections: [RelationalTaskConnectionChoice]
    /// The task's connection (a copy's source).
    var connectionID: ConnectionProfile.ID
    /// The database a script runs in.
    var database = ""
    // A script
    var scriptSource: ScriptSource = .text
    var scriptText = ""
    var stopsOnError = true
    var singleTransaction = false
    // The file or folder a task reads or writes.
    var location: TaskLocation?
    var datesFileNames = false
    // An export
    var exportObject: RelationalObjectRef?
    var exportColumns: [String] = []
    var whereClause = ""
    var orderBy = ""
    var querySQL = ""
    var queryDatabase = ""
    var exportObjects: [RelationalObjectRef] = []
    var format: RelationalExportFormatKind = .csv
    var delimiter: RelationalExportDelimiter = .comma
    var lineEnding: CSVExportOptions.LineEnding = .lf
    var includesHeader = true
    var nullStyle: CSVExportOptions.NullStyle = .empty
    var prettyJSON = true
    var insertTable: RelationalObjectRef?
    var rowsPerStatement = 100
    /// An export's CSV columns, kept as they were chosen.
    private var csvFields: [String] = []
    // An import
    var importKind: RelationalImportState.Kind = .csv
    var importDelimiter = ""
    var hasHeader = true
    var nullText = ""
    var targetDatabase = ""
    var targetSchema = ""
    var targetTable = ""
    var createsTable = false
    var method: RelationalImportMethod = .insert
    var truncatesFirst = false
    private var createColumns: [RelationalImportTask.Column] = []
    private var mapping: [String?] = []
    // A copy
    var targetID: ConnectionProfile.ID
    var sources: [RelationalObjectRef] = []
    private var renames: [RelationalObjectRef: String] = [:]
    var existing: RelationalExistingTablePolicy = .append
    var createsTables = true
    var copiesRows = true
    var copiesIndexes = true
    var copiesForeignKeys = true
    var keepsIdentity = true
    var usesBulkLoad = true
    var batchSize = 10_000
    // A dump
    var dumpScopeKind: DumpScopeKind = .database
    var dumpSchemas = ""
    var dumpObjects: [RelationalObjectRef] = []
    var options = RelationalScriptOptions(data: .schemaAndData)
    /// The dump is a Generate Scripts task's (`RelationalDumpTask.usesGenerateScripts`), kept as it's edited.
    private(set) var usesGenerateScripts = false
    private(set) var problem: String?
    @ObservationIgnored weak var window: NSWindow?

    /// An editor for a SQL task; nil for any other kind of task.
    init?(task: TaskDefinition, model: TaskLibraryModel) {
        self.task = task
        self.model = model
        connections = model.app.map { RelationalTaskConnectionChoice.all(in: $0) } ?? []
        switch task.job {
        case .relationalScript(let script):
            kind = .script
            connectionID = script.connectionID
            targetID = script.connectionID
            database = script.database
            switch script.script {
            case .text(let text):
                scriptSource = .text
                scriptText = text
            case .file(let file):
                scriptSource = .file
                location = file
            }
            stopsOnError = script.stopsOnError
            singleTransaction = script.singleTransaction
        case .relationalExport(let export):
            kind = .export
            connectionID = export.connectionID
            targetID = export.connectionID
            switch export.source {
            case .object(let ref, let query):
                exportObject = ref
                whereClause = query?.whereClause ?? ""
                orderBy = query?.orderBy ?? ""
                exportColumns = query?.columns ?? []
            case .query(let sql, let database):
                querySQL = sql
                queryDatabase = database
            case .objects(let refs):
                exportObjects = refs
            }
            format = RelationalExportFormatKind(export.format)
            switch export.format {
            case .csv(let csv):
                delimiter = RelationalExportDelimiter(text: csv.delimiter)
                lineEnding = csv.lineEnding
                includesHeader = csv.includesHeader
                nullStyle = csv.nullStyle
                csvFields = csv.fields
            case .json(_, let pretty):
                prettyJSON = pretty
            case .sqlInserts(let table, let perStatement):
                insertTable = table
                rowsPerStatement = perStatement
            }
            location = export.destination
            datesFileNames = export.datesFileNames
        case .relationalImport(let importing):
            kind = .importing
            connectionID = importing.connectionID
            targetID = importing.connectionID
            location = importing.source
            switch importing.format {
            case .csv(let delimiter, let hasHeader, let nullText):
                importKind = delimiter == "\t" ? .tsv : .csv
                importDelimiter = delimiter == "\t" ? "" : delimiter
                self.hasHeader = hasHeader
                self.nullText = nullText
            case .json:
                importKind = .json
            }
            targetDatabase = importing.target.database
            targetSchema = importing.target.schema
            targetTable = importing.target.name
            createsTable = importing.createsTable
            createColumns = importing.createColumns
            mapping = importing.mapping
            method = importing.method
            truncatesFirst = importing.truncatesFirst
        case .relationalCopy(let copy):
            kind = .copy
            connectionID = copy.sourceConnectionID
            targetID = copy.targetConnectionID
            sources = copy.sources
            renames = copy.renames
            targetDatabase = copy.targetDatabase
            targetSchema = copy.targetSchema
            existing = copy.existing
            createsTables = copy.createsTables
            copiesRows = copy.copiesRows
            copiesIndexes = copy.copiesIndexes
            copiesForeignKeys = copy.copiesForeignKeys
            keepsIdentity = copy.keepsIdentity
            usesBulkLoad = copy.usesBulkLoad
            batchSize = copy.batchSize
        case .relationalDump(let dump):
            kind = .dump
            connectionID = dump.connectionID
            targetID = dump.connectionID
            switch dump.scope {
            case .database(let name):
                dumpScopeKind = .database
                database = name
            case .schemas(let name, let schemas):
                dumpScopeKind = .schemas
                database = name
                dumpSchemas = schemas.joined(separator: ", ")
            case .objects(let refs):
                dumpScopeKind = .objects
                dumpObjects = refs
                database = refs.first?.database ?? ""
            }
            options = dump.options
            location = dump.destination
            datesFileNames = dump.datesFileNames
            usesGenerateScripts = dump.usesGenerateScripts
        default:
            return nil
        }
    }

    /// Whether a job is one of the SQL kinds' transfers, which this editor changes.
    static func isRelational(_ job: TaskDefinition.Job) -> Bool {
        switch job {
        case .relationalScript, .relationalExport, .relationalImport, .relationalCopy, .relationalDump: true
        default: false
        }
    }

    var title: String {
        switch kind {
        case .script: "Edit the Script"
        case .export: "Edit the Export"
        case .importing: "Edit the Import"
        case .copy: "Edit the Copy"
        case .dump: "Edit the Dump"
        }
    }

    func connection(_ id: ConnectionProfile.ID) -> RelationalTaskConnectionChoice? { connections.first { $0.id == id } }

    /// The databases of a connection open in a window, for the database fields' menus.
    func databases(of id: ConnectionProfile.ID) -> [String] {
        guard let open = model.app?.openRelationalConnection(id) else { return [] }
        return RelationalTransferDatabases.names(on: open)
    }

    /// What a connection's kind offers in the transfers (its words, its dump's options); the shared ones without one.
    func choices(of id: ConnectionProfile.ID?) -> RelationalTransferChoices {
        id.flatMap(connection).map { RelationalTransferChoices.choices(for: $0.kind) } ?? .standard
    }

    /// Whether a connection's kind keeps tables in schemas (a MySQL database is its own schema); true when it's unknown.
    func usesSchemas(of id: ConnectionProfile.ID?) -> Bool {
        id.flatMap(connection).map { Self.usesSchemas($0.kind) } ?? true
    }

    /// The connections a copy's target can be: those of the source's kind.
    var targetChoices: [RelationalTaskConnectionChoice] {
        guard let source = connection(connectionID) else { return connections }
        return connections.filter { $0.kind.windowKind == source.kind.windowKind }
    }

    /// Whether the location is a folder: an export of several tables writes one.
    var writesFolder: Bool { kind == .export && exportObjects.count > 1 }

    // MARK: The file or folder

    /// Chooses the file or folder again: an export's destination (a folder, or a file kept by its folder), a dump's
    /// file, an import's or a script's file.
    func chooseLocation() {
        let writes = kind == .export || kind == .dump
        let isFolder = writesFolder
        let panel: NSSavePanel
        if writes, !isFolder {
            let save = NSSavePanel()
            save.nameFieldStringValue = location?.name ?? (kind == .dump ? "dump.sql" : "rows.\(exportFormat.fileExtension)")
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
        RelationalTransferSheet.run(panel, over: window) { [weak self] url in self?.choose(url) }
    }

    /// Keeps a file or folder chosen again.
    func choose(_ url: URL) {
        do {
            let writes = kind == .export || kind == .dump
            location = try TaskLocation(url: url, isFolder: writesFolder, bookmarksFolder: writes && !writesFolder)
            if kind == .importing { importKind = RelationalImportState.kind(of: url) }
            problem = nil
        } catch {
            problem = OpenConnection.message(error)
        }
    }

    // MARK: The job

    var exportFormat: RelationalExportFormat {
        switch format {
        case .csv, .tsv:
            .csv(CSVExportOptions(fields: csvFields, delimiter: format == .tsv ? "\t" : delimiter.text, lineEnding: lineEnding, includesHeader: includesHeader,
                                  nullStyle: nullStyle))
        case .json: .json(lines: false, pretty: prettyJSON)
        case .jsonLines: .json(lines: true, pretty: false)
        case .sql: .sqlInserts(table: insertTable, rowsPerStatement: max(rowsPerStatement, 1))
        }
    }

    var exportSource: RelationalExportTask.Source? {
        if let exportObject {
            let filter = whereClause.trimmingCharacters(in: .whitespacesAndNewlines)
            let order = orderBy.trimmingCharacters(in: .whitespacesAndNewlines)
            let query = filter.isEmpty && order.isEmpty && exportColumns.isEmpty
                ? nil : RelationalTableQuery(object: exportObject, whereClause: filter, orderBy: order, columns: exportColumns)
            return .object(exportObject, query)
        }
        if !exportObjects.isEmpty { return .objects(exportObjects) }
        let sql = querySQL.trimmingCharacters(in: .whitespacesAndNewlines)
        return sql.isEmpty ? nil : .query(sql: sql, database: queryDatabase.trimmingCharacters(in: .whitespaces))
    }

    var importFormat: RelationalImportFormat {
        switch importKind {
        case .csv: .csv(delimiter: importDelimiter, hasHeader: hasHeader, nullText: nullText)
        case .tsv: .csv(delimiter: "\t", hasHeader: hasHeader, nullText: nullText)
        case .json: .json
        }
    }

    var dumpScope: RelationalDumpScope? {
        let database = database.trimmingCharacters(in: .whitespaces)
        switch dumpScopeKind {
        case .database: return database.isEmpty ? nil : .database(database)
        case .schemas:
            let schemas = dumpSchemas.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            // A kind without schemas dumps the databases listed (MySQL's schemas are its databases).
            let database = database.isEmpty && !usesSchemas(of: connectionID) ? schemas.first ?? "" : database
            return database.isEmpty || schemas.isEmpty ? nil : .schemas(database: database, schemas)
        case .objects: return dumpObjects.isEmpty ? nil : .objects(dumpObjects)
        }
    }

    private func fail(_ message: String) -> TaskDefinition.Job? {
        problem = message
        return nil
    }

    /// The job as edited, or nil (with `problem` saying why) when it can't be saved so.
    func editedJob() -> TaskDefinition.Job? {
        problem = nil
        guard let connection = connection(connectionID) else { return fail("Choose a connection.") }
        if kind == .script || kind == .importing, connection.isReadOnly {
            return fail("“\(connection.name)” is read-only: PuggleDB never writes to a read-only connection.")
        }
        switch kind {
        case .script:
            let database = database.trimmingCharacters(in: .whitespaces)
            guard !database.isEmpty else { return fail("Name the database the script runs in.") }
            let script: RelationalScriptTask.Script
            switch scriptSource {
            case .text:
                guard !scriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return fail("The script is empty.") }
                script = .text(scriptText)
            case .file:
                guard let location else { return fail("Choose the SQL file to run.") }
                script = .file(location)
            }
            return .relationalScript(RelationalScriptTask(connectionID: connectionID, database: database, script: script, stopsOnError: stopsOnError,
                                                          singleTransaction: singleTransaction))
        case .export:
            guard let source = exportSource else { return fail("Write the query to export.") }
            guard let location else { return fail("Choose where the export writes.") }
            let placeholder = URL(fileURLWithPath: "/", isDirectory: true)
            let jobSource: RelationalExportSource = switch source {
            case .object(let ref, let query): .object(ref, query)
            case .query(let sql, let database): .query(sql: sql, database: database)
            case .objects(let refs): .objects(refs)
            }
            if let refusal = RelationalExportJob(source: jobSource, format: exportFormat, destination: writesFolder ? .folder(placeholder) : .file(placeholder)).problem {
                return fail(refusal)
            }
            if location.isFolder != writesFolder {
                return fail(writesFolder ? "Several tables export to a folder: choose one." : "One table exports to a file: choose where it goes.")
            }
            return .relationalExport(RelationalExportTask(connectionID: connectionID, source: source, format: exportFormat, destination: location,
                                                          datesFileNames: datesFileNames))
        case .importing:
            guard let location else { return fail("Choose the file to import.") }
            let target = RelationalObjectRef(database: targetDatabase.trimmingCharacters(in: .whitespaces), schema: targetSchema.trimmingCharacters(in: .whitespaces),
                                             name: targetTable.trimmingCharacters(in: .whitespaces))
            guard !target.database.isEmpty, !target.name.isEmpty else { return fail("Name the table to import into.") }
            if target.schema.isEmpty, Self.usesSchemas(connection.kind) { return fail("Name the schema of the table to import into.") }
            return .relationalImport(RelationalImportTask(connectionID: connectionID, source: location, format: importFormat, target: target,
                                                          createsTable: createsTable, createColumns: createsTable ? createColumns : [], mapping: mapping,
                                                          method: method, truncatesFirst: !createsTable && truncatesFirst))
        case .copy:
            guard let target = self.connection(targetID) else { return fail("Choose the connection to copy to.") }
            if target.isReadOnly { return fail("“\(target.name)” is read-only: PuggleDB never writes to a read-only connection.") }
            if target.kind.windowKind != connection.kind.windowKind {
                return fail("Tables copy only between databases of the same kind, and “\(target.name)” is \(target.kind.displayName).")
            }
            let database = targetDatabase.trimmingCharacters(in: .whitespaces)
            let schema = targetSchema.trimmingCharacters(in: .whitespaces)
            guard !database.isEmpty else { return fail("Name the database to copy into.") }
            if schema.isEmpty, Self.usesSchemas(target.kind) { return fail("Name the schema to copy into.") }
            guard !sources.isEmpty else { return fail("Keep at least one table to copy.") }
            if !createsTables, !copiesRows { return fail("Choose to make the tables, copy their rows, or both.") }
            if targetID == connectionID, let onto = sources.first(where: { ($0.database.caseInsensitiveCompare(database) == .orderedSame)
                && $0.schema.caseInsensitiveCompare(schema) == .orderedSame && (renames[$0] ?? $0.name).caseInsensitiveCompare($0.name) == .orderedSame }) {
                return fail("“\(onto.name)” would be copied onto itself. Choose another database\(Self.usesSchemas(target.kind) ? " or schema" : "").")
            }
            let kept = renames.filter { sources.contains($0.key) }
            return .relationalCopy(RelationalCopyTask(sourceConnectionID: connectionID, targetConnectionID: targetID, sources: sources, targetDatabase: database,
                                                      targetSchema: schema, renames: kept, existing: existing, createsTables: createsTables,
                                                      copiesRows: copiesRows, copiesIndexes: copiesIndexes, copiesForeignKeys: copiesForeignKeys,
                                                      keepsIdentity: keepsIdentity, usesBulkLoad: usesBulkLoad, batchSize: batchSize))
        case .dump:
            guard let scope = dumpScope else {
                let schemas = usesSchemas(of: connectionID) ? "Name the database and at least one schema." : "Name at least one database."
                return fail(dumpScopeKind == .schemas ? schemas : dumpScopeKind == .objects ? "Keep at least one table to dump." : "Name the database to dump.")
            }
            guard let location else { return fail("Choose the file the dump writes.") }
            var dump = RelationalDumpTask(connectionID: connectionID, scope: scope, options: options, destination: location, datesFileNames: datesFileNames)
            dump.usesGenerateScripts = usesGenerateScripts
            return .relationalDump(dump)
        }
    }

    /// Whether a kind keeps tables in schemas (it has a default one: SQL Server's `dbo`).
    static func usesSchemas(_ kind: DatabaseKind) -> Bool {
        !RelationalTransferChoices.choices(for: kind).defaultSchema.isEmpty
    }

    /// Saves the task with its edited job; false when it can't be saved as it is.
    @discardableResult
    func save() -> Bool {
        guard let job = editedJob() else { return false }
        var edited = task
        edited.job = job
        edited.modified = Date()
        model.save(edited)
        return true
    }
}

/// The editor's sheet.
struct RelationalTaskEditor: View {
    @Bindable var state: RelationalTaskEditorState
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(state.title).font(.db(15, .bold)).padding([.horizontal, .top], 18).padding(.bottom, 4)
            Text("“\(state.task.name)”").font(.db(12)).foregroundStyle(Theme.textSecondary).padding(.horizontal, 18)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch state.kind {
                    case .script: RelationalScriptTaskFields(state: state)
                    case .export: RelationalExportTaskFields(state: state)
                    case .importing: RelationalImportTaskFields(state: state)
                    case .copy: RelationalCopyTaskFields(state: state)
                    case .dump: RelationalDumpTaskFields(state: state)
                    }
                }
                .font(.db(12))
                .toggleStyle(.checkbox)
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                RelationalTransferProblem(text: state.problem)
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Save") { if state.save() { close() } }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(width: 580, height: 620)
        .background(RelationalTaskEditorWindowFinder { state.window = $0 })
    }
}

// MARK: Shared fields

/// A picker of the library's SQL connections.
private struct RelationalTaskConnectionPicker: View {
    @Binding var selection: ConnectionProfile.ID
    let choices: [RelationalTaskConnectionChoice]
    let label: String
    /// Read-only connections can't be chosen.
    var writable = false

    var body: some View {
        Picker(label, selection: $selection) {
            ForEach(choices) { connection in
                Text(connection.title).tag(connection.id).disabled(writable && connection.isReadOnly)
            }
            if !choices.contains(where: { $0.id == selection }) {
                Text("A deleted connection").tag(selection)
            }
        }
        .labelsHidden()
        .fixedSize()
        .accessibilityLabel(label)
    }
}

/// The file or folder a task reads or writes, with Choose….
private struct RelationalTaskLocationRow: View {
    let state: RelationalTaskEditorState
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title)
            HStack(spacing: 8) {
                Image(systemName: state.location?.isFolder == true ? "folder" : "doc.text").foregroundStyle(Theme.accent).accessibilityHidden(true)
                Text(state.location?.path ?? "Nothing chosen").font(.db(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(2).truncationMode(.middle)
                Spacer()
                Button("Choose…") { state.chooseLocation() }
            }
        }
    }
}

/// A list of tables a task works on, each of which can be taken out.
private struct RelationalTaskTablesList: View {
    @Binding var tables: [RelationalObjectRef]
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(title)
            List {
                ForEach(tables, id: \.self) { table in
                    HStack {
                        Text(RelationalTransferText.fullName(table)).font(.db(12))
                        Spacer()
                        Button {
                            tables.removeAll { $0 == table }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Take out \(table.name)")
                        .disabled(tables.count == 1)
                    }
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .frame(height: min(CGFloat(max(tables.count, 1)) * 24 + 8, 150))
        }
    }
}

// MARK: Each kind's fields

private struct RelationalScriptTaskFields: View {
    @Bindable var state: RelationalTaskEditorState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Run It On")
            HStack(spacing: 6) {
                RelationalTaskConnectionPicker(selection: $state.connectionID, choices: state.connections, label: "Connection", writable: true)
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary).accessibilityHidden(true)
                ComboField(text: $state.database, choices: state.databases(of: state.connectionID), placeholder: "Database").frame(width: 200)
            }
        }
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Script")
            Picker("Script", selection: $state.scriptSource) {
                Text("SQL kept with the task").tag(RelationalTaskEditorState.ScriptSource.text)
                Text("A SQL file, read as it runs").tag(RelationalTaskEditorState.ScriptSource.file)
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
            if state.scriptSource == .text {
                CodeEditor(text: $state.scriptText, highlights: false)
                    .frame(height: 180)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                    .accessibilityLabel("The script")
            } else {
                RelationalTaskLocationRow(state: state, title: "File")
            }
        }
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Stop at the first failure", isOn: $state.stopsOnError)
            Toggle("Run everything in one transaction, taken back when it stops at a failure", isOn: $state.singleTransaction)
        }
    }
}

private struct RelationalExportTaskFields: View {
    @Bindable var state: RelationalTaskEditorState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Connection")
            RelationalTaskConnectionPicker(selection: $state.connectionID, choices: state.connections, label: "Connection")
        }
        VStack(alignment: .leading, spacing: 8) {
            if let object = state.exportObject {
                SectionTitle("Rows of \(RelationalTransferText.fullName(object))")
                FieldRow("WHERE", width: 70) {
                    TextField("every row", text: $state.whereClause).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("WHERE")
                }
                FieldRow("ORDER BY", width: 70) {
                    TextField("the server’s order", text: $state.orderBy).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("ORDER BY")
                }
            } else if !state.exportObjects.isEmpty {
                RelationalTaskTablesList(tables: $state.exportObjects, title: "Tables, a file each")
            } else {
                SectionTitle("Query")
                CodeEditor(text: $state.querySQL, highlights: false)
                    .frame(height: 120)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                    .accessibilityLabel("The query")
                FieldRow("Run on", width: 70) {
                    ComboField(text: $state.queryDatabase, choices: state.databases(of: state.connectionID), placeholder: "Database").frame(width: 200)
                }
            }
        }
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Format")
            Picker("Format", selection: $state.format) {
                ForEach(RelationalExportFormatKind.allCases) { kind in Text(kind.rawValue).tag(kind) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            switch state.format {
            case .csv, .tsv:
                if state.format == .csv {
                    Picker("Delimiter", selection: $state.delimiter) {
                        ForEach(RelationalExportDelimiter.allCases) { delimiter in Text(delimiter.rawValue).tag(delimiter) }
                    }
                    .fixedSize()
                }
                Picker("Line endings", selection: $state.lineEnding) {
                    Text("macOS and Linux (LF)").tag(CSVExportOptions.LineEnding.lf)
                    Text("Windows (CRLF)").tag(CSVExportOptions.LineEnding.crlf)
                }
                .fixedSize()
                Picker("NULL as", selection: $state.nullStyle) {
                    Text("An empty cell").tag(CSVExportOptions.NullStyle.empty)
                    Text("The word null").tag(CSVExportOptions.NullStyle.text)
                }
                .fixedSize()
                Toggle("A first row naming the columns", isOn: $state.includesHeader)
            case .json:
                Toggle("Indented, a key per line", isOn: $state.prettyJSON)
            case .jsonLines:
                RelationalTransferNote("One JSON object per line.")
            case .sql:
                Picker("Rows in each", selection: $state.rowsPerStatement) {
                    ForEach([1, 10, 100, 1000], id: \.self) { count in Text(count == 1 ? "1 row" : "\(count.formatted()) rows").tag(count) }
                }
                .fixedSize()
                if let table = state.insertTable {
                    RelationalTransferNote("Into \(RelationalTransferText.fullName(table)).")
                }
            }
        }
        RelationalTaskLocationRow(state: state, title: state.writesFolder ? "Export to the Folder" : "Export To")
        Toggle("Each run writes files of its own, with the date in their names", isOn: $state.datesFileNames)
    }
}

private struct RelationalImportTaskFields: View {
    @Bindable var state: RelationalTaskEditorState

    var body: some View {
        RelationalTaskLocationRow(state: state, title: "File")
        VStack(alignment: .leading, spacing: 8) {
            Picker("Read as", selection: $state.importKind) {
                ForEach(RelationalImportState.Kind.allCases) { kind in Text(kind.rawValue).tag(kind) }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            if state.importKind == .csv {
                Picker("Delimiter", selection: $state.importDelimiter) {
                    Text("Find it").tag("")
                    Text("Comma").tag(",")
                    Text("Semicolon").tag(";")
                    Text("Pipe (|)").tag("|")
                }
                .fixedSize()
            }
            if state.importKind != .json {
                Toggle("The first row names the columns", isOn: $state.hasHeader)
                FieldRow("NULL is", width: 60) {
                    TextField("an empty cell", text: $state.nullText).textFieldStyle(.roundedBorder).frame(width: 120).accessibilityLabel("The text that means NULL")
                }
            }
        }
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Into")
            RelationalTaskConnectionPicker(selection: $state.connectionID, choices: state.connections, label: "Connection", writable: true)
            FieldRow("Database", width: 70) {
                ComboField(text: $state.targetDatabase, choices: state.databases(of: state.connectionID), placeholder: "Database").frame(width: 220)
            }
            if state.usesSchemas(of: state.connectionID) {
                FieldRow("Schema", width: 70) {
                    TextField("Schema", text: $state.targetSchema).textFieldStyle(.roundedBorder).frame(width: 220).accessibilityLabel("Schema")
                }
            }
            FieldRow("Table", width: 70) {
                TextField("Table", text: $state.targetTable).textFieldStyle(.roundedBorder).frame(width: 220).accessibilityLabel("Table")
            }
            Picker("Table", selection: $state.createsTable) {
                Text("A table that’s there").tag(false)
                Text("A new table, made from the file’s columns (it mustn’t be there yet)").tag(true)
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
        }
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle("How")
            Picker("Method", selection: $state.method) {
                Text("Bulk load: fastest").tag(RelationalImportMethod.bulkLoad)
                Text("INSERT statements").tag(RelationalImportMethod.insert)
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
            // MySQL's tables may be of an engine without transactions.
            Toggle("Empty the table first, in the same transaction\(state.usesSchemas(of: state.connectionID) ? "" : " if its storage engine has them")",
                   isOn: $state.truncatesFirst).disabled(state.createsTable)
        }
    }
}

private struct RelationalCopyTaskFields: View {
    @Bindable var state: RelationalTaskEditorState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("From")
            RelationalTaskConnectionPicker(selection: $state.connectionID, choices: state.connections, label: "Source connection")
        }
        RelationalTaskTablesList(tables: $state.sources, title: "Tables")
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("To")
            RelationalTaskConnectionPicker(selection: $state.targetID, choices: state.targetChoices, label: "Target connection", writable: true)
            FieldRow("Database", width: 70) {
                ComboField(text: $state.targetDatabase, choices: state.databases(of: state.targetID), placeholder: "Database").frame(width: 220)
            }
            if state.usesSchemas(of: state.targetID) {
                FieldRow("Schema", width: 70) {
                    TextField("Schema", text: $state.targetSchema).textFieldStyle(.roundedBorder).frame(width: 220).accessibilityLabel("Target schema")
                }
            }
        }
        VStack(alignment: .leading, spacing: 6) {
            Text("When a table is already there").font(.db(12, .semibold))
            Picker("Existing", selection: $state.existing) {
                Text("Add the rows to it").tag(RelationalExistingTablePolicy.append)
                Text("Empty it first, then add the rows").tag(RelationalExistingTablePolicy.truncate)
                Text("Replace it: drop it and make it again").tag(RelationalExistingTablePolicy.replace)
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
        }
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Make missing tables, with their keys and checks", isOn: $state.createsTables)
            Toggle("Their indexes too", isOn: $state.copiesIndexes).padding(.leading, 20).disabled(!state.createsTables)
            Toggle("Copy the rows", isOn: $state.copiesRows)
            Toggle("Keep \(state.choices(of: state.targetID).identityName) values", isOn: $state.keepsIdentity).padding(.leading, 20).disabled(!state.copiesRows)
            Toggle("Copy foreign keys between the tables", isOn: $state.copiesForeignKeys)
            HStack(spacing: 8) {
                Toggle("Bulk load the rows", isOn: $state.usesBulkLoad)
                Picker("Rows at a time", selection: $state.batchSize) {
                    ForEach([1_000, 10_000, 50_000], id: \.self) { size in Text("\(size.formatted()) rows at a time").tag(size) }
                    if ![1_000, 10_000, 50_000].contains(state.batchSize) { Text("\(state.batchSize.formatted()) rows at a time").tag(state.batchSize) }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Rows at a time")
            }
            .disabled(!state.copiesRows)
        }
    }
}

private struct RelationalDumpTaskFields: View {
    @Bindable var state: RelationalTaskEditorState

    /// Whether the connection's kind has schemas; without them, a dump of several takes databases.
    private var usesSchemas: Bool { state.usesSchemas(of: state.connectionID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("What")
            RelationalTaskConnectionPicker(selection: $state.connectionID, choices: state.connections, label: "Connection")
            Picker("What", selection: $state.dumpScopeKind) {
                Text("A whole database").tag(RelationalTaskEditorState.DumpScopeKind.database)
                Text(usesSchemas ? "Some of its schemas" : "Several databases").tag(RelationalTaskEditorState.DumpScopeKind.schemas)
                if !state.dumpObjects.isEmpty {
                    Text("These tables").tag(RelationalTaskEditorState.DumpScopeKind.objects)
                }
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
            if state.dumpScopeKind == .objects {
                RelationalTaskTablesList(tables: $state.dumpObjects, title: "Tables")
            } else if state.dumpScopeKind == .schemas, !usesSchemas {
                FieldRow("Databases", width: 70) {
                    TextField("pugshop, analytics", text: $state.dumpSchemas).textFieldStyle(.roundedBorder).accessibilityLabel("Databases, between commas")
                }
            } else {
                FieldRow("Database", width: 70) {
                    ComboField(text: $state.database, choices: state.databases(of: state.connectionID), placeholder: "Database").frame(width: 220)
                }
                if state.dumpScopeKind == .schemas {
                    FieldRow("Schemas", width: 70) {
                        TextField("dbo, sales", text: $state.dumpSchemas).textFieldStyle(.roundedBorder).accessibilityLabel("Schemas, between commas")
                    }
                }
            }
        }
        VStack(alignment: .leading, spacing: 5) {
            SectionTitle("What It Holds")
            Picker("Holds", selection: $state.options.data) {
                Text("Definitions only").tag(RelationalScriptOptions.DataScope.none)
                Text("Definitions and rows").tag(RelationalScriptOptions.DataScope.schemaAndData)
                Text("Rows only").tag(RelationalScriptOptions.DataScope.dataOnly)
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
            // A Generate Scripts task keeps the sheet's options, not a kind's own dump's.
            if !state.usesGenerateScripts, let options = state.choices(of: state.connectionID).dumpTaskOptions {
                options($state.options)
            } else {
                Toggle("Make each object only when it isn’t there, so the script runs again", isOn: $state.options.checkExistence)
                Toggle("Indexes", isOn: $state.options.includeIndexes)
                Toggle("Triggers", isOn: $state.options.includeTriggers)
                Toggle("Comments (extended properties)", isOn: $state.options.includeExtendedProperties)
                Toggle("Permissions", isOn: $state.options.includePermissions)
                Toggle("Start with USE, naming the database", isOn: $state.options.includeUse)
            }
        }
        RelationalTaskLocationRow(state: state, title: "Dump To")
        Toggle("Each run writes its own file, with the date in its name", isOn: $state.datesFileNames)
    }
}

/// Hands a SwiftUI view's window to `found` once the view is in one, for panels shown as sheets over it.
private struct RelationalTaskEditorWindowFinder: NSViewRepresentable {
    let found: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { if let window = view.window { found(window) } }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
