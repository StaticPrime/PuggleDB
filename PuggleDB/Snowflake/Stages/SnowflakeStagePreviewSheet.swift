import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// Preview File…: a staged file's first rows, read with `SELECT $1, $2 … FROM @stage/path` in a console. Reading a
/// staged file needs a warehouse, so it runs only when asked: the sheet chooses the file format (the stage's own, or a
/// named one, as a query of staged files takes only those), how many columns a CSV file's records are read as (or each
/// record whole, for JSON, Avro, ORC, Parquet and XML files) and how many rows, shows the SELECT, and Preview opens it
/// in a new console and runs it there.
@Observable
final class SnowflakeStagePreviewForm {
    let file: SnowflakeStageLocation
    /// The schema the stage is in, for the named formats offered; empty for the user's stage.
    let database: String
    let schema: String
    var usesNamedFormat = false
    /// The named format as typed: its name in the schema, or `DB.SCHEMA.NAME`.
    var formatName = ""
    /// Each record whole (`$1`), for a semi-structured file.
    var wholeRecords: Bool
    var columns = 10
    var rows = 100
    var formats: [SnowflakeFileFormatInfo] = []
    var warehouse: String?

    init(file: SnowflakeStageLocation, database: String, schema: String) {
        self.file = file
        self.database = database
        self.schema = schema
        wholeRecords = Self.isSemiStructured(file.name)
    }

    /// Whether a file's name says it holds JSON, Avro, ORC, Parquet or XML (compressed or not).
    static func isSemiStructured(_ name: String) -> Bool {
        let parts = name.lowercased().split(separator: ".").map(String.init)
        return parts.dropFirst().contains { ["json", "ndjson", "avro", "orc", "parquet", "xml"].contains($0) }
    }

    /// The named format chosen; nil for the stage's own (or a name that won't do).
    var format: RelationalObjectRef? {
        guard usesNamedFormat else { return nil }
        return SnowflakeStageDraft.objectRef(formatName, database: database, schema: schema)
    }

    var problem: String? {
        if usesNamedFormat, format == nil { return "Type or choose the file format’s name." }
        return nil
    }

    var sql: String {
        SnowflakeStagePreview.sql(file, format: format, semiStructured: wholeRecords, columns: columns, rows: rows)
    }

    func read(_ session: any SnowflakeSession) async {
        warehouse = await session.context.warehouse
        guard !database.isEmpty else { return }
        formats = (try? await SnowflakeFileFormats.formats(inDatabase: database, schema: schema, session: session)) ?? []
    }

    /// Shows the sheet for a file over `window`; Preview opens a console running its SELECT.
    @MainActor
    static func present(_ file: SnowflakeStageLocation, on connection: RelationalOpenConnection, over window: NSWindow?) {
        guard let session = connection.snowflakeSession else { return }
        let object = file.stage.object
        let form = SnowflakeStagePreviewForm(file: file, database: object?.database ?? "", schema: object?.schema ?? "")
        Task { await form.read(session) }
        RelationalSheet.present("Preview File", over: window) { closer in
            SnowflakeStagePreviewSheet(form: form) { run in
                closer.close()
                if run { form.run(on: connection) }
            }
        }
    }

    /// Opens a console with the SELECT, in the stage's database, and runs it; the console it opened.
    @discardableResult
    func run(on connection: RelationalOpenConnection) -> RelationalConsoleModel? {
        guard let workspace = connection.workspace else { return nil }
        let console = workspace.openConsole(in: connection, database: database.isEmpty ? connection.initialDatabase : database, script: sql + ";\n")
        console.runAll()
        return console
    }
}

struct SnowflakeStagePreviewSheet: View {
    @Bindable var form: SnowflakeStagePreviewForm
    /// Called with true for Preview, false for Cancel.
    let finish: (Bool) -> Void
    private let labelWidth: CGFloat = 100

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Preview File").font(.db(15, .bold))
                Text(form.file.displayName).font(.code(12)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 12)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                FieldRow("File format", width: labelWidth) {
                    Picker("File format", selection: $form.usesNamedFormat) {
                        Text("The stage’s own").tag(false)
                        Text("A named format").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                if form.usesNamedFormat {
                    FieldRow("Name", width: labelWidth) {
                        HStack(spacing: 6) {
                            TextField("Format name", text: $form.formatName, prompt: Text("JSON_FORMAT, or DB.SCHEMA.NAME")).textFieldStyle(.roundedBorder)
                                .font(.code(12)).frame(width: 240).accessibilityLabel("File format name")
                            if !form.formats.isEmpty {
                                Picker("In this schema", selection: $form.formatName) {
                                    if !form.formats.contains(where: { SnowflakeFormatChoiceFields.written($0) == form.formatName }) {
                                        Text("In this schema").tag(form.formatName)
                                    }
                                    ForEach(form.formats) { format in
                                        Text(format.ref.name + " (" + format.typeName + ")").tag(SnowflakeFormatChoiceFields.written(format))
                                    }
                                }
                                .labelsHidden()
                                .fixedSize()
                            }
                        }
                    }
                }
                FieldRow("Records", width: labelWidth) {
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("Each record whole ($1): JSON, Avro, ORC, Parquet and XML files", isOn: $form.wholeRecords).toggleStyle(.checkbox)
                        if !form.wholeRecords {
                            Stepper("The first \(form.columns) columns ($1 … $\(form.columns))", value: $form.columns, in: 1...100)
                        }
                        Stepper("The first \(form.rows) rows", value: $form.rows, in: 10...1000, step: 10)
                    }
                    .font(.db(12))
                }
                RelationalSQLText(text: form.sql, syntax: SnowflakeDialect(), showsLineNumbers: false, wraps: true, fontSize: 12, accessibilityLabel: "SQL preview")
                    .frame(height: 70)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                SnowflakeStageWarehouseNote(warehouse: form.warehouse, what: "reading a staged file")
            }
            .padding(18)
            Divider()
            HStack {
                if let problem = form.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").font(.db(11.5)).foregroundStyle(Theme.warning)
                }
                Spacer()
                Button("Cancel") { finish(false) }.keyboardShortcut(.cancelAction)
                Button("Preview in Console") { finish(true) }.keyboardShortcut(.defaultAction).disabled(form.problem != nil)
            }
            .padding(14)
        }
        .frame(width: 600)
    }
}
