import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// New Stage… and Edit Stage…: a stage's name, internal or external (its URL, and a storage integration or credentials
/// to reach its files), encryption, directory table, file format, copy options and comment, as a `SnowflakeStageDraft`.
/// A new stage's CREATE STAGE shows under the form and runs with Create Stage; a change goes on to Review SQL first.
/// Secrets typed (a secret key, a token, a master key) show as •••••••• in the SQL; Snowflake never shows them back, so
/// a change writes them only when they're typed again. Reading a stage and its schema's file formats needs no warehouse.
@MainActor
enum SnowflakeStageSheets {
    /// New Stage… in a schema.
    static func newStage(inDatabase database: String, schema: String, on connection: RelationalOpenConnection, over window: NSWindow?) {
        present(SnowflakeStageForm(database: database, schema: schema, original: nil), on: connection, over: window)
    }

    /// Edit Stage…: the stage as SHOW STAGES and DESCRIBE STAGE give it, changed.
    static func editStage(_ ref: RelationalObjectRef, on connection: RelationalOpenConnection, over window: NSWindow?) {
        guard let session = connection.snowflakeSession else { return }
        Task {
            do {
                let draft = try await SnowflakeStages.draft(ref, session: session)
                present(SnowflakeStageForm(database: ref.database, schema: ref.schema, original: draft), on: connection, over: window)
            } catch {
                if connection.noteFailure(error) { return }
                tell("The stage “\(ref.name)” couldn’t be read.", SnowflakeStageText.message(error), over: window)
            }
        }
    }

    private static func present(_ form: SnowflakeStageForm, on connection: RelationalOpenConnection, over window: NSWindow?) {
        guard let runner = SnowflakeStageChangeRunner(connection), let session = connection.snowflakeSession else { return }
        Task { await form.readFormats(session) }
        let flow = RelationalFormFlow()
        flow.makeChange = {
            guard form.problem == nil else { return nil }
            let stage = form.result
            let statements = form.statements
            runner.hidden = Dictionary(statements.map { (stage.redacted($0), $0) }, uniquingKeysWith: { first, _ in first })
            let state = RelationalChangeState(
                title: form.isNew ? "New Stage" : "Change the stage “\(form.original?.ref.name ?? stage.ref.name)”?",
                message: form.isNew ? "" : "ALTER STAGE changes it in place: the files in it stay as they are.",
                actionTitle: form.isNew ? "Create Stage" : "Change Stage", connection: runner,
                change: RelationalChange(statements: statements.map(stage.redacted), mode: .eachOnItsOwn, database: form.database))
            state.onDone = { RelationalStructureRefresh.objectsChanged(in: form.database, on: connection) }
            return state
        }
        RelationalFormFlow.present(form.isNew ? "New Stage" : "Edit Stage", over: window, flow: flow, form: form) {
            SnowflakeStageSheet(form: form, flow: flow)
        }
    }
}

/// The stage sheet's state.
@Observable
final class SnowflakeStageForm {
    /// The sheet's pages.
    enum Page: String, CaseIterable, Identifiable {
        case stage = "Stage"
        case fileFormat = "File Format"
        case copyOptions = "Copy Options"

        var id: String { rawValue }
    }

    /// How an external stage reaches its files.
    enum Access: Hashable {
        case integration, credentials
    }

    let database: String
    let schema: String
    /// The stage as it was, for Edit Stage…; nil for a new one.
    let original: SnowflakeStageDraft?
    var draft: SnowflakeStageDraft
    var page = Page.stage
    var access: Access
    var format: SnowflakeFormatChoiceDraft
    /// The schema's file formats, to choose from.
    private(set) var formats: [SnowflakeFileFormatInfo] = []

    init(database: String, schema: String, original: SnowflakeStageDraft?) {
        self.database = database
        self.schema = schema
        self.original = original
        draft = original ?? SnowflakeStageDraft(ref: RelationalObjectRef(database: database, schema: schema, name: ""))
        access = original.map { $0.storageIntegration.isEmpty ? .credentials : .integration } ?? .integration
        format = SnowflakeFormatChoiceDraft(original?.fileFormat ?? .stageDefault, database: database, schema: schema)
    }

    var isNew: Bool { original == nil }

    /// Reads the schema's file formats (SHOW FILE FORMATS); none when they can't be read.
    func readFormats(_ session: any RelationalSession) async {
        formats = (try? await SnowflakeFileFormats.formats(inDatabase: database, schema: schema, session: session)) ?? []
    }

    /// The stage as the form has it: the file format chosen, an external stage's integration or its credentials (the
    /// one chosen), and nothing of an external stage's for an internal one.
    var result: SnowflakeStageDraft {
        var stage = draft
        stage.ref.name = stage.ref.name.trimmingCharacters(in: .whitespaces)
        stage.fileFormat = format.choice(database: database, schema: schema) ?? .stageDefault
        if stage.isExternal {
            if access == .integration { stage.credentials = [:] } else { stage.storageIntegration = "" }
        } else {
            stage.url = ""
            stage.storageIntegration = ""
            stage.credentials = [:]
            stage.directoryAutoRefresh = false
        }
        if SnowflakeStageStorage.key(for: stage.encryptionType) == nil { stage.encryptionKey = "" }
        return stage
    }

    /// CREATE STAGE, or the ALTER STAGE statements of a change.
    var statements: [String] {
        guard let original else { return [result.createSQL] }
        return result.alterStatements(from: original)
    }

    /// Why the stage can't be made (or changed) yet, in a sentence; nil when it can.
    var problem: String? {
        if let problem = format.problem(database: database, schema: schema) { return problem }
        if let problem = result.problem(isNew: isNew) { return problem }
        if !isNew, statements.isEmpty { return "Nothing’s changed yet." }
        return nil
    }

    /// The SQL under a new stage's form, its secrets hidden.
    var shownSQL: String {
        problem == nil ? statements.map(result.redacted).joined(separator: ";\n") : ""
    }

    /// The ENCRYPTION types offered: an internal stage's, or those of the storage an external stage's URL names.
    var encryptionTypes: [String] {
        draft.isExternal ? (draft.storage?.encryptionTypes ?? []) : SnowflakeStageStorage.internalEncryptionTypes
    }
}

struct SnowflakeStageSheet: View {
    @Bindable var form: SnowflakeStageForm
    let flow: RelationalFormFlow
    private let labelWidth: CGFloat = 110

    var body: some View {
        RelationalFormSheet(title: form.isNew ? "New Stage" : "Edit Stage", subtitle: subtitle, flow: flow, syntax: SnowflakeDialect(), problem: form.problem,
                            preview: form.isNew ? (sql: form.shownSQL, action: "Create Stage") : nil, width: 680) {
            Picker("Page", selection: $form.page) {
                ForEach(SnowflakeStageForm.Page.allCases) { page in Text(page.rawValue).tag(page) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .frame(maxWidth: .infinity)
            switch form.page {
            case .stage: stagePage
            case .fileFormat: fileFormatPage
            case .copyOptions: copyOptionsPage
            }
        }
    }

    private var subtitle: String {
        form.isNew ? "A stage in \(form.database).\(form.schema) holds files to load into tables and unload from them: kept by Snowflake (internal) or in cloud storage (external)."
            : "\(form.original?.isExternal == true ? "An external" : "An internal") stage in \(form.database).\(form.schema). Secrets aren’t shown back: type them only to change them."
    }

    // MARK: The stage

    @ViewBuilder
    private var stagePage: some View {
        FieldRow("Name", width: labelWidth) {
            HStack(spacing: 10) {
                TextField("Stage name", text: $form.draft.ref.name, prompt: Text("RAW_FILES")).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 260)
                    .accessibilityLabel("Stage name")
                if form.isNew {
                    Toggle("Temporary (for this session)", isOn: $form.draft.isTemporary).toggleStyle(.checkbox)
                }
            }
        }
        FieldRow("Kind", width: labelWidth) {
            if form.isNew {
                Picker("Kind", selection: Binding(get: { form.draft.isExternal }, set: { isExternal in
                    form.draft.isExternal = isExternal
                    form.draft.encryptionType = ""
                })) {
                    Text("Internal: Snowflake keeps the files").tag(false)
                    Text("External: cloud storage").tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            } else {
                Text(form.draft.isExternal ? "External" : "Internal").font(.db(12)).foregroundStyle(Theme.textSecondary)
            }
        }
        if form.draft.isExternal { externalFields }
        encryptionFields
        FieldRow("Directory", width: labelWidth) {
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Keep a directory table of its files", isOn: $form.draft.directoryEnabled).toggleStyle(.checkbox)
                if form.isNew, form.draft.isExternal, form.draft.directoryEnabled {
                    Toggle("Refresh it as the storage’s files change (AUTO_REFRESH)", isOn: $form.draft.directoryAutoRefresh).toggleStyle(.checkbox)
                }
            }
        }
        FieldRow("Comment", width: labelWidth) {
            TextField("Comment", text: $form.draft.comment, prompt: Text("What the stage holds")).textFieldStyle(.roundedBorder).accessibilityLabel("Comment")
        }
    }

    @ViewBuilder
    private var externalFields: some View {
        FieldRow("URL", width: labelWidth) {
            TextField("URL", text: $form.draft.url, prompt: Text("s3://bucket/path/, azure://…/container/path/ or gcs://bucket/path/"))
                .textFieldStyle(.roundedBorder)
                .font(.code(12))
                .accessibilityLabel("URL")
        }
        FieldRow("Reached with", width: labelWidth) {
            Picker("Reached with", selection: $form.access) {
                Text("A storage integration").tag(SnowflakeStageForm.Access.integration)
                Text("Credentials of its own").tag(SnowflakeStageForm.Access.credentials)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
        }
        if form.access == .integration {
            FieldRow("Integration", width: labelWidth) {
                TextField("Storage integration", text: $form.draft.storageIntegration, prompt: Text("The integration’s name"))
                    .textFieldStyle(.roundedBorder)
                    .font(.code(12))
                    .frame(width: 260)
                    .accessibilityLabel("Storage integration")
            }
        } else if let storage = form.draft.storage {
            if storage.credentials.isEmpty {
                FieldRow("", width: labelWidth) {
                    Text("A \(storage.rawValue) stage reaches its files through a storage integration only.").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                }
            }
            ForEach(storage.credentials) { credential in
                FieldRow(credential.label, width: labelWidth) { credentialField(credential) }
            }
        }
    }

    @ViewBuilder
    private func credentialField(_ credential: SnowflakeStageCredential) -> some View {
        let text = Binding(get: { form.draft.credentials[credential.option] ?? "" },
                           set: { form.draft.credentials[credential.option] = $0.isEmpty ? nil : $0 })
        let prompt = Text(form.isNew ? credential.option : "Unchanged")
        Group {
            if credential.isSecret {
                SecureField(credential.label, text: text, prompt: prompt)
            } else {
                TextField(credential.label, text: text, prompt: prompt)
            }
        }
        .textFieldStyle(.roundedBorder)
        .font(.code(12))
        .frame(width: 320)
        .accessibilityLabel(credential.label)
    }

    @ViewBuilder
    private var encryptionFields: some View {
        FieldRow("Encryption", width: labelWidth) {
            HStack(spacing: 8) {
                Picker("Encryption", selection: $form.draft.encryptionType) {
                    Text(form.draft.isExternal ? "None given" : "Snowflake’s default").tag("")
                    ForEach(form.encryptionTypes, id: \.self) { type in Text(type).tag(type) }
                    if !form.draft.encryptionType.isEmpty, !form.encryptionTypes.contains(form.draft.encryptionType) {
                        Text(form.draft.encryptionType).tag(form.draft.encryptionType)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(!form.isNew && !form.draft.isExternal)
                if !form.isNew, !form.draft.isExternal {
                    Text("An internal stage’s encryption is chosen when it’s made.").font(.db(11.5)).foregroundStyle(Theme.textTertiary)
                }
            }
        }
        if let key = SnowflakeStageStorage.key(for: form.draft.encryptionType) {
            FieldRow(key.option == "MASTER_KEY" ? "Master key" : "KMS key ID", width: labelWidth) {
                Group {
                    if key.option == "MASTER_KEY" {
                        SecureField("Master key", text: $form.draft.encryptionKey, prompt: Text(form.isNew ? "The key the files are encrypted with" : "Unchanged"))
                    } else {
                        TextField("KMS key ID", text: $form.draft.encryptionKey, prompt: Text("Optional"))
                    }
                }
                .textFieldStyle(.roundedBorder)
                .font(.code(12))
                .frame(width: 320)
            }
        }
    }

    // MARK: The file format and copy options

    @ViewBuilder
    private var fileFormatPage: some View {
        Text("How COPY reads the stage’s files when a COPY doesn’t name a file format of its own.")
            .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        SnowflakeFormatChoiceFields(draft: $form.format, standardTitle: "CSV’s defaults", formats: form.formats, labelWidth: labelWidth)
    }

    @ViewBuilder
    private var copyOptionsPage: some View {
        Text("What COPY INTO a table does with the stage’s files when a COPY doesn’t say.")
            .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        SnowflakeFormatOptionsEditor(options: SnowflakeStageDraft.copyOptionList, values: $form.draft.copyOptions, height: 260)
    }
}
