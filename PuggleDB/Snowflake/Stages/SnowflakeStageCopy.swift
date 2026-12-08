import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// Load from Stage… (COPY INTO a table from a stage's files) and Unload to Stage… (COPY INTO a stage from a table or a
/// query), as sheets whose SQL shows under the form and runs with their action button. Both need a warehouse: the sheet
/// says which one the session has, and Snowflake's "No active warehouse" says how to choose one. Once a COPY has run,
/// a tab shows what it did with each file (`SnowflakeCopyResultsModel`).
@MainActor
enum SnowflakeCopySheets {
    /// Load from Stage…: files of a stage into a table. `table` is the table's name as typed (in the schema), `files`
    /// the files chosen under `path`, by their paths from it.
    static func load(intoTable table: String, stage: SnowflakeStageChoice, path: String = "", files: [String] = [], database: String, schema: String,
                     on connection: RelationalOpenConnection, over window: NSWindow?) {
        guard let runner = SnowflakeStageChangeRunner(connection), let session = connection.snowflakeSession else { return }
        let form = SnowflakeLoadForm(database: database, schema: schema, table: table, stage: stage, path: path, files: files)
        Task { await form.read(session) }
        let flow = RelationalFormFlow()
        flow.makeChange = {
            guard form.problem == nil, let copy = form.copy else { return nil }
            let state = RelationalChangeState(title: "Load from Stage", message: "", actionTitle: form.actionTitle, connection: runner,
                                              change: RelationalChange(statements: [copy.sql], mode: .eachOnItsOwn, database: database))
            state.onDone = {
                guard let result = runner.lastResults.last else { return }
                SnowflakeCopyResultsModel.open(SnowflakeCopyResult(columns: result.columns.map(\.name), rows: result.rows), sql: copy.sql,
                                               title: (copy.validation == nil ? "Load into " : "Check for ") + copy.table.name, on: connection)
                if copy.validation == nil { RelationalStructureRefresh.objectChanged(copy.table, on: connection) }
            }
            return state
        }
        RelationalFormFlow.present("Load from Stage", over: window, flow: flow, form: form) {
            SnowflakeLoadSheet(form: form, flow: flow)
        }
    }

    /// Unload to Stage…: a table's rows (or a query's) into files in a stage.
    static func unload(table: String, stage: SnowflakeStageChoice, path: String = "", database: String, schema: String, on connection: RelationalOpenConnection,
                       over window: NSWindow?) {
        guard let runner = SnowflakeStageChangeRunner(connection), let session = connection.snowflakeSession else { return }
        let form = SnowflakeUnloadForm(database: database, schema: schema, table: table, stage: stage, path: path)
        Task { await form.read(session) }
        let flow = RelationalFormFlow()
        flow.makeChange = {
            guard form.problem == nil, let copy = form.copy else { return nil }
            let state = RelationalChangeState(title: "Unload to Stage", message: "", actionTitle: "Unload", connection: runner,
                                              change: RelationalChange(statements: [copy.sql], mode: .eachOnItsOwn, database: database))
            state.onDone = {
                guard let result = runner.lastResults.last else { return }
                SnowflakeCopyResultsModel.open(SnowflakeCopyResult(columns: result.columns.map(\.name), rows: result.rows), sql: copy.sql,
                                               title: "Unload to " + copy.target.displayName, on: connection)
                connection.workspace?.tabs.compactMap { $0.model as? SnowflakeStageBrowserModel }
                    .filter { $0.connection === connection && $0.stage == copy.target.stage }.forEach { $0.refresh() }
            }
            return state
        }
        RelationalFormFlow.present("Unload to Stage", over: window, flow: flow, form: form) {
            SnowflakeUnloadSheet(form: form, flow: flow)
        }
    }
}

/// The stage a COPY form reads from or writes to: the user's (`@~`), the table's own (`@%TABLE`, of the table the form
/// names), or a named stage.
enum SnowflakeStageChoice: Hashable {
    case user
    case tableOwn
    case named(RelationalObjectRef)

    /// The stage, given the table the form names.
    func stage(table: RelationalObjectRef?) -> SnowflakeStageLocation.Stage? {
        switch self {
        case .user: .user
        case .tableOwn: table.map { .table($0) }
        case .named(let ref): .named(ref)
        }
    }

    /// What the menu calls it.
    var title: String {
        switch self {
        case .user: "@~ (your user stage)"
        case .tableOwn: "The table’s own stage (@%)"
        case .named(let ref): "@" + ref.name
        }
    }
}

/// What a COPY form reads first: the schema's named stages and file formats (SHOW, no warehouse) and the session's
/// warehouse.
@MainActor
protocol SnowflakeCopyFormReading: AnyObject {
    var database: String { get }
    var schema: String { get }
    var namedStages: [RelationalObjectRef] { get set }
    var formats: [SnowflakeFileFormatInfo] { get set }
    var warehouse: String? { get set }
}

extension SnowflakeCopyFormReading {
    func read(_ session: any SnowflakeSession) async {
        warehouse = await session.context.warehouse
        namedStages = ((try? await SnowflakeStages.stages(inDatabase: database, schema: schema, session: session)) ?? []).map(\.ref)
        formats = (try? await SnowflakeFileFormats.formats(inDatabase: database, schema: schema, session: session)) ?? []
    }

    /// The stages offered: the user's, the table's own, the schema's named ones (and the one chosen, wherever it is).
    func stageChoices(including chosen: SnowflakeStageChoice) -> [SnowflakeStageChoice] {
        var choices: [SnowflakeStageChoice] = [.user, .tableOwn] + namedStages.map { .named($0) }
        if !choices.contains(chosen) { choices.append(chosen) }
        return choices
    }
}

// MARK: - Load from Stage

/// The Load from Stage sheet's state, as a `SnowflakeCopyIntoTable`.
@Observable
final class SnowflakeLoadForm: SnowflakeCopyFormReading {
    /// Which files load.
    enum Files: Hashable {
        case all, chosen, pattern
    }

    /// Whether the files load, or are only checked (VALIDATION_MODE).
    enum Run: Hashable {
        case load, errors, allErrors, rows
    }

    let database: String
    let schema: String
    /// The table as typed: its name in the schema, or `DB.SCHEMA.NAME`.
    var table: String
    var stage: SnowflakeStageChoice
    /// The folder (or file) in the stage the files are under.
    var path: String
    var files: Files
    /// The files chosen, a line each, by their paths from `path`.
    var fileList: String
    var pattern = ""
    var format: SnowflakeFormatChoiceDraft
    var options: [String: String] = [:]
    var run = Run.load
    var namedStages: [RelationalObjectRef] = []
    var formats: [SnowflakeFileFormatInfo] = []
    var warehouse: String?

    init(database: String, schema: String, table: String, stage: SnowflakeStageChoice, path: String, files: [String]) {
        self.database = database
        self.schema = schema
        self.table = table
        self.stage = stage
        self.path = path
        self.files = files.isEmpty ? .all : .chosen
        fileList = files.joined(separator: "\n")
        format = SnowflakeFormatChoiceDraft(database: database, schema: schema)
    }

    /// The table the rows go in; nil while its name won't do.
    var tableRef: RelationalObjectRef? {
        table.trimmingCharacters(in: .whitespaces).isEmpty ? nil : SnowflakeStageDraft.objectRef(table, database: database, schema: schema)
    }

    var chosenFiles: [String] {
        fileList.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// The COPY the form makes; nil while the table or the file format won't do.
    var copy: SnowflakeCopyIntoTable? {
        guard let tableRef, let stage = stage.stage(table: tableRef), let fileFormat = format.choice(database: database, schema: schema) else { return nil }
        var copy = SnowflakeCopyIntoTable(table: tableRef, source: SnowflakeStageLocation(stage, path: path.trimmingCharacters(in: .whitespaces)))
        switch files {
        case .all: break
        case .chosen: copy.files = chosenFiles
        case .pattern: copy.pattern = pattern.trimmingCharacters(in: .whitespaces)
        }
        copy.fileFormat = fileFormat
        copy.options = options
        copy.validation = switch run {
        case .load: nil
        case .errors: .errors
        case .allErrors: .allErrors
        case .rows: .rows(10)
        }
        return copy
    }

    var problem: String? {
        if tableRef == nil { return "Type the table the rows go in: its name, or DATABASE.SCHEMA.NAME." }
        if files == .chosen, chosenFiles.isEmpty { return "Type the files to load, a line each, by their paths from the folder." }
        if files == .pattern, pattern.trimmingCharacters(in: .whitespaces).isEmpty { return "Type the pattern the files’ paths match." }
        if let problem = format.problem(database: database, schema: schema) { return problem }
        return copy?.problem
    }

    var actionTitle: String { run == .load ? "Load" : "Check Files" }
}

struct SnowflakeLoadSheet: View {
    @Bindable var form: SnowflakeLoadForm
    let flow: RelationalFormFlow
    private let labelWidth: CGFloat = 110

    var body: some View {
        RelationalFormSheet(title: "Load from Stage", subtitle: "COPY INTO reads a stage’s files into a table. Snowflake remembers the files a table has "
                                + "loaded and skips them, unless FORCE says otherwise.", flow: flow, syntax: SnowflakeDialect(), problem: form.problem,
                            preview: (sql: form.problem == nil ? form.copy?.sql ?? "" : "", action: form.actionTitle), width: 700) {
            FieldRow("Table", width: labelWidth) {
                TextField("Table", text: $form.table, prompt: Text("ORDERS, or DATABASE.SCHEMA.NAME")).textFieldStyle(.roundedBorder).font(.code(12))
                    .frame(width: 300).accessibilityLabel("Table")
            }
            FieldRow("From", width: labelWidth) {
                HStack(spacing: 6) {
                    Picker("Stage", selection: $form.stage) {
                        ForEach(form.stageChoices(including: form.stage), id: \.self) { choice in Text(choice.title).tag(choice) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    TextField("Path", text: $form.path, prompt: Text("folder/ or a file; empty for all of it")).textFieldStyle(.roundedBorder).font(.code(12))
                        .accessibilityLabel("Path in the stage")
                }
            }
            FieldRow("Files", width: labelWidth) {
                SegmentedPicker("Files", selection: $form.files, options: [
                    (value: SnowflakeLoadForm.Files.all, label: "Every file there"),
                    (value: SnowflakeLoadForm.Files.chosen, label: "These files"),
                    (value: SnowflakeLoadForm.Files.pattern, label: "Those matching a pattern"),
                ])
                .labelsHidden()
                .layoutPriority(1)
            }
            switch form.files {
            case .all:
                EmptyView()
            case .chosen:
                FieldRow("", width: labelWidth) {
                    TextEditor(text: $form.fileList)
                        .font(.code(12))
                        .frame(height: 54)
                        .scrollContentBackground(.hidden)
                        .padding(4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.field))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.fieldBorder))
                        .accessibilityLabel("Files to load")
                }
            case .pattern:
                FieldRow("", width: labelWidth) {
                    TextField("Pattern", text: $form.pattern, prompt: Text(".*[.]csv[.]gz")).textFieldStyle(.roundedBorder).font(.code(12))
                        .accessibilityLabel("Pattern")
                }
            }
            SnowflakeFormatChoiceFields(draft: $form.format, standardTitle: "The stage’s own", formats: form.formats, labelWidth: labelWidth, optionsHeight: 150)
            DisclosureGroup("Copy options") {
                SnowflakeFormatOptionsEditor(options: SnowflakeStageDraft.copyOptionList, values: $form.options, height: 150)
            }
            .font(.db(12))
            FieldRow("Run", width: labelWidth) {
                Picker("Run", selection: $form.run) {
                    Text("Load the files").tag(SnowflakeLoadForm.Run.load)
                    Text("Only check them: first errors").tag(SnowflakeLoadForm.Run.errors)
                    Text("Only check them: every error").tag(SnowflakeLoadForm.Run.allErrors)
                    Text("Only check them: the first 10 rows").tag(SnowflakeLoadForm.Run.rows)
                }
                .labelsHidden()
                .fixedSize()
            }
            SnowflakeStageWarehouseNote(warehouse: form.warehouse, what: "a COPY")
        }
    }
}

// MARK: - Unload to Stage

/// The Unload to Stage sheet's state, as a `SnowflakeCopyIntoStage`.
@Observable
final class SnowflakeUnloadForm: SnowflakeCopyFormReading {
    /// Where the rows come from.
    enum Source: Hashable {
        case table, query
    }

    let database: String
    let schema: String
    var source: Source
    /// The table as typed: its name in the schema, or `DB.SCHEMA.NAME`.
    var table: String
    var query = ""
    var stage: SnowflakeStageChoice
    /// The folder the files go in (ending with "/"), or the start of their names (`exports/orders_`).
    var path: String
    var format: SnowflakeFormatChoiceDraft
    var header = true
    var single = false
    /// The largest a file gets, in MB; "" for Snowflake's 16 MB.
    var maxFileSize = ""
    var overwrite = false
    var partitionBy = ""
    var includeQueryID = false
    var namedStages: [RelationalObjectRef] = []
    var formats: [SnowflakeFileFormatInfo] = []
    var warehouse: String?

    init(database: String, schema: String, table: String, stage: SnowflakeStageChoice, path: String) {
        self.database = database
        self.schema = schema
        self.table = table
        source = .table
        self.stage = stage
        self.path = path
        format = SnowflakeFormatChoiceDraft(database: database, schema: schema)
    }

    var tableRef: RelationalObjectRef? {
        table.trimmingCharacters(in: .whitespaces).isEmpty ? nil : SnowflakeStageDraft.objectRef(table, database: database, schema: schema)
    }

    /// The largest file in bytes; nil for Snowflake's default (or a size that isn't a number).
    var maxFileBytes: Int64? {
        Double(maxFileSize.trimmingCharacters(in: .whitespaces)).flatMap { $0 > 0 ? Int64($0 * 1_048_576) : nil }
    }

    /// The COPY the form makes; nil while the table or the file format won't do.
    var copy: SnowflakeCopyIntoStage? {
        guard let fileFormat = format.choice(database: database, schema: schema) else { return nil }
        let rows: SnowflakeCopyIntoStage.Source
        switch source {
        case .table:
            guard let tableRef else { return nil }
            rows = .table(tableRef)
        case .query:
            rows = .query(query)
        }
        guard let stage = stage.stage(table: tableRef) else { return nil }
        var copy = SnowflakeCopyIntoStage(target: SnowflakeStageLocation(stage, path: path.trimmingCharacters(in: .whitespaces)), source: rows)
        copy.fileFormat = fileFormat
        copy.header = header && (fileFormat.type ?? .csv) == .csv
        copy.single = single
        copy.maxFileSize = maxFileBytes
        copy.overwrite = overwrite
        copy.partitionBy = partitionBy.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.includeQueryID = includeQueryID
        return copy
    }

    var problem: String? {
        if source == .table, tableRef == nil { return "Type the table whose rows go in the files: its name, or DATABASE.SCHEMA.NAME." }
        if stage == .tableOwn, tableRef == nil { return "A table’s own stage is the table’s: type the table, or choose another stage." }
        if !maxFileSize.trimmingCharacters(in: .whitespaces).isEmpty, maxFileBytes == nil { return "The largest file is a number of MB." }
        if let problem = format.problem(database: database, schema: schema) { return problem }
        return copy?.problem
    }
}

struct SnowflakeUnloadSheet: View {
    @Bindable var form: SnowflakeUnloadForm
    let flow: RelationalFormFlow
    private let labelWidth: CGFloat = 110

    var body: some View {
        RelationalFormSheet(title: "Unload to Stage", subtitle: "COPY INTO a stage writes rows into files there, to download or to load elsewhere. "
                                + "Each file written is listed once it’s done.", flow: flow, syntax: SnowflakeDialect(), problem: form.problem,
                            preview: (sql: form.problem == nil ? form.copy?.sql ?? "" : "", action: "Unload"), width: 700) {
            FieldRow("Rows of", width: labelWidth) {
                SegmentedPicker("Rows of", selection: $form.source, options: [
                    (value: SnowflakeUnloadForm.Source.table, label: "A table or view"),
                    (value: SnowflakeUnloadForm.Source.query, label: "A query"),
                ])
                .labelsHidden()
                .layoutPriority(1)
            }
            if form.source == .table {
                FieldRow("Table", width: labelWidth) {
                    TextField("Table", text: $form.table, prompt: Text("ORDERS, or DATABASE.SCHEMA.NAME")).textFieldStyle(.roundedBorder).font(.code(12))
                        .frame(width: 300).accessibilityLabel("Table")
                }
            } else {
                FieldRow("Query", width: labelWidth) {
                    TextEditor(text: $form.query)
                        .font(.code(12))
                        .frame(height: 60)
                        .scrollContentBackground(.hidden)
                        .padding(4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.field))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.fieldBorder))
                        .accessibilityLabel("Query")
                }
            }
            FieldRow("Into", width: labelWidth) {
                HStack(spacing: 6) {
                    Picker("Stage", selection: $form.stage) {
                        ForEach(form.stageChoices(including: form.stage), id: \.self) { choice in Text(choice.title).tag(choice) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    TextField("Path", text: $form.path, prompt: Text("exports/ or exports/orders_")).textFieldStyle(.roundedBorder).font(.code(12))
                        .accessibilityLabel("Path in the stage")
                }
            }
            SnowflakeFormatChoiceFields(draft: $form.format, standardTitle: "The stage’s own", formats: form.formats, types: [.csv, .json, .parquet],
                                        labelWidth: labelWidth, optionsHeight: 140)
            FieldRow("Files", width: labelWidth) {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("A header line naming the columns (CSV)", isOn: $form.header).toggleStyle(.checkbox)
                    Toggle("One file only (SINGLE)", isOn: $form.single).toggleStyle(.checkbox)
                    Toggle("Replace files of the same names (OVERWRITE)", isOn: $form.overwrite).toggleStyle(.checkbox)
                    Toggle("The query’s ID in the files’ names (INCLUDE_QUERY_ID)", isOn: $form.includeQueryID).toggleStyle(.checkbox)
                }
            }
            FieldRow("Largest file", width: labelWidth) {
                HStack(spacing: 6) {
                    TextField("Largest file", text: $form.maxFileSize, prompt: Text("16")).textFieldStyle(.roundedBorder).frame(width: 70)
                        .accessibilityLabel("Largest file in MB")
                    Text("MB").font(.db(12)).foregroundStyle(Theme.textSecondary)
                }
            }
            FieldRow("Partition by", width: labelWidth) {
                TextField("Partition by", text: $form.partitionBy, prompt: Text("TO_VARCHAR(PLACED_ON, 'YYYY/MM'): folders by its values"))
                    .textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Partition by")
            }
            SnowflakeStageWarehouseNote(warehouse: form.warehouse, what: "a COPY")
        }
    }
}
