import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// New File Format… and Edit File Format…: a named file format's type (CSV, JSON, Avro, ORC, Parquet or XML) and that
/// type's options, as a `SnowflakeFileFormatDraft`. A new format's CREATE FILE FORMAT shows under the form and runs
/// with Create File Format; a change (only the options away from what they were, a comment, a new name: never the type,
/// which Snowflake can't change) goes on to Review SQL first. Reading a format needs no warehouse.
@MainActor
enum SnowflakeFormatSheets {
    /// New File Format… in a schema.
    static func newFormat(inDatabase database: String, schema: String, on connection: RelationalOpenConnection, over window: NSWindow?) {
        present(SnowflakeFormatForm(database: database, schema: schema, original: nil), on: connection, over: window)
    }

    /// Edit File Format…: the format as DESCRIBE FILE FORMAT and SHOW FILE FORMATS give it, changed.
    static func editFormat(_ ref: RelationalObjectRef, on connection: RelationalOpenConnection, over window: NSWindow?) {
        guard let session = connection.snowflakeSession else { return }
        Task {
            do {
                let draft = try await SnowflakeFileFormats.draft(ref, session: session)
                present(SnowflakeFormatForm(database: ref.database, schema: ref.schema, original: draft), on: connection, over: window)
            } catch {
                if connection.noteFailure(error) { return }
                tell("The file format “\(ref.name)” couldn’t be read.", SnowflakeStageText.message(error), over: window)
            }
        }
    }

    private static func present(_ form: SnowflakeFormatForm, on connection: RelationalOpenConnection, over window: NSWindow?) {
        guard let runner = SnowflakeStageChangeRunner(connection) else { return }
        let flow = RelationalFormFlow()
        flow.makeChange = {
            guard form.problem == nil else { return nil }
            let state = RelationalChangeState(
                title: form.isNew ? "New File Format" : "Change the file format “\(form.original?.ref.name ?? "")”?",
                message: form.isNew ? "" : "Stages and COPY statements that name the format read their files with it as changed.",
                actionTitle: form.isNew ? "Create File Format" : "Change File Format", connection: runner,
                change: RelationalChange(statements: form.statements, mode: .eachOnItsOwn, database: form.database))
            state.onDone = { RelationalStructureRefresh.objectsChanged(in: form.database, on: connection) }
            return state
        }
        RelationalFormFlow.present(form.isNew ? "New File Format" : "Edit File Format", over: window, flow: flow, form: form) {
            SnowflakeFormatSheet(form: form, flow: flow)
        }
    }
}

/// The file format sheet's state.
@Observable
final class SnowflakeFormatForm {
    let database: String
    let schema: String
    /// The format as it was, for Edit File Format…; nil for a new one.
    let original: SnowflakeFileFormatDraft?
    var draft: SnowflakeFileFormatDraft

    init(database: String, schema: String, original: SnowflakeFileFormatDraft?) {
        self.database = database
        self.schema = schema
        self.original = original
        draft = original ?? SnowflakeFileFormatDraft(ref: RelationalObjectRef(database: database, schema: schema, name: ""))
    }

    var isNew: Bool { original == nil }

    /// The format as the form has it, its name trimmed.
    var result: SnowflakeFileFormatDraft {
        var format = draft
        format.ref.name = format.ref.name.trimmingCharacters(in: .whitespaces)
        return format
    }

    /// CREATE FILE FORMAT, or the ALTER FILE FORMAT statements of a change.
    var statements: [String] {
        guard let original else { return [result.createSQL] }
        return result.alterStatements(from: original) ?? []
    }

    /// Why the format can't be made (or changed) yet, in a sentence; nil when it can.
    var problem: String? {
        if let problem = result.problem { return problem }
        if !isNew, statements.isEmpty { return "Nothing’s changed yet." }
        return nil
    }
}

struct SnowflakeFormatSheet: View {
    @Bindable var form: SnowflakeFormatForm
    let flow: RelationalFormFlow
    private let labelWidth: CGFloat = 90

    var body: some View {
        RelationalFormSheet(title: form.isNew ? "New File Format" : "Edit File Format",
                            subtitle: form.isNew ? "A file format in \(form.database).\(form.schema) says how stages and COPY read and write files of a type."
                                : "A \(form.draft.settings.type.rawValue) file format in \(form.database).\(form.schema). Its type can’t change: make another format for another type.",
                            flow: flow, syntax: SnowflakeDialect(), problem: form.problem,
                            preview: form.isNew ? (sql: form.problem == nil ? form.statements.joined(separator: ";\n") : "", action: "Create File Format") : nil,
                            width: 640) {
            FieldRow("Name", width: labelWidth) {
                HStack(spacing: 10) {
                    TextField("Format name", text: $form.draft.ref.name, prompt: Text("CSV_FORMAT")).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 240)
                        .accessibilityLabel("File format name")
                    if form.isNew {
                        Toggle("Temporary (for this session)", isOn: $form.draft.isTemporary).toggleStyle(.checkbox)
                    }
                }
            }
            FieldRow("Type", width: labelWidth) {
                if form.isNew {
                    Picker("Type", selection: Binding(get: { form.draft.settings.type }, set: { form.draft.settings.retype($0) })) {
                        ForEach(SnowflakeFileFormatType.allCases) { type in Text(type.rawValue).tag(type) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                } else {
                    Text(form.draft.settings.type.rawValue).font(.code(12)).foregroundStyle(Theme.textSecondary)
                }
            }
            SnowflakeFormatOptionsEditor(options: form.draft.settings.type.options, values: $form.draft.settings.values, height: 260)
            FieldRow("Comment", width: labelWidth) {
                TextField("Comment", text: $form.draft.comment, prompt: Text("What the format reads")).textFieldStyle(.roundedBorder).accessibilityLabel("Comment")
            }
        }
    }
}
