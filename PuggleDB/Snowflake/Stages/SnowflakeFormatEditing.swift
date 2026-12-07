import PuggleDBKit
import SwiftUI

/// Edits a file format type's options (or COPY's): a row each with the option's name, a control for the values it
/// takes (a checkbox, a list of words, a field whose prompt is its default) and, once it's away from its default, a
/// button that puts it back. An option left at its default isn't written.
struct SnowflakeFormatOptionsEditor: View {
    let options: [SnowflakeFileFormatOption]
    @Binding var values: [String: String]
    var height: CGFloat = 230

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(options) { option in
                    SnowflakeFormatOptionRow(option: option, value: binding(option))
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: height)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.canvas))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
        .accessibilityLabel("Options")
    }

    /// An option's value: nil when it's left at its default.
    private func binding(_ option: SnowflakeFileFormatOption) -> Binding<String?> {
        Binding(get: { values[option.name] }, set: { values[option.name] = $0 })
    }
}

/// One option of `SnowflakeFormatOptionsEditor`.
struct SnowflakeFormatOptionRow: View {
    let option: SnowflakeFileFormatOption
    @Binding var value: String?

    /// It's set to something other than its default.
    private var isChanged: Bool {
        value.map { !SnowflakeFileFormatSettings.same($0, option.defaultValue, kind: option.kind) } ?? false
    }

    /// Its default as the form shows it (a list without its brackets).
    private var shownDefault: String {
        SnowflakeFileFormatSettings.formValue(option.defaultValue, kind: option.kind)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(option.name)
                .font(.code(11.5, isChanged ? .semibold : .regular))
                .foregroundStyle(isChanged ? Theme.accentText : Theme.textSecondary)
                .frame(width: 250, alignment: .trailing)
                .help(option.help)
            control
                .help(option.help)
            if isChanged {
                Button { value = nil } label: { Image(systemName: "arrow.uturn.backward").font(.system(size: 10, weight: .semibold)) }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.textTertiary)
                    .help(shownDefault.isEmpty ? "Back to its default" : "Back to its default, \(shownDefault)")
                    .accessibilityLabel("Back to the default of \(option.name)")
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var control: some View {
        switch option.kind {
        case .boolean:
            Toggle(option.name, isOn: Binding(get: { (value ?? option.defaultValue).lowercased() == "true" },
                                              set: { value = $0 ? "true" : "false" }))
                .labelsHidden()
                .toggleStyle(.checkbox)
        case .choice(let words):
            Picker(option.name, selection: Binding(get: { (value ?? option.defaultValue).uppercased() }, set: { value = $0 })) {
                ForEach(words, id: \.self) { word in Text(word).tag(word) }
            }
            .labelsHidden()
            .fixedSize()
        case .integer, .text, .list:
            TextField(option.name, text: Binding(get: { value ?? "" }, set: { value = $0.isEmpty ? nil : $0 }),
                      prompt: Text(shownDefault.isEmpty ? "None" : shownDefault))
                .textFieldStyle(.roundedBorder)
                .font(.code(11.5))
                .frame(width: 200)
                .accessibilityLabel(option.name)
        }
    }
}

/// Which file format a stage or a COPY uses, as a form edits it: none named (a stage's CSV defaults, or the stage's own
/// for a COPY), a named format (typed, or chosen from the schema's), or options of its own.
struct SnowflakeFormatChoiceDraft: Hashable {
    enum Mode: Hashable {
        case standard, named, own
    }

    var mode: Mode = .standard
    /// The named format as typed: its name in the schema, or `DB.SCHEMA.NAME`.
    var name = ""
    var settings = SnowflakeFileFormatSettings()

    init(_ choice: SnowflakeFileFormatChoice = .stageDefault, database: String, schema: String) {
        switch choice {
        case .stageDefault:
            break
        case .named(let ref):
            mode = .named
            name = ref.database == database && ref.schema == schema ? SnowflakeDialect().quoteIdentifier(ref.name) : SnowflakeDialect().qualifiedName(ref)
        case .inline(let settings):
            mode = .own
            self.settings = settings
        }
    }

    /// The choice as the statements take it; nil while a named format's name won't do.
    func choice(database: String, schema: String) -> SnowflakeFileFormatChoice? {
        switch mode {
        case .standard: .stageDefault
        case .named: SnowflakeStageDraft.objectRef(name, database: database, schema: schema).map { .named($0) }
        case .own: .inline(settings)
        }
    }

    /// Why the choice won't do, in a sentence; nil when it will.
    func problem(database: String, schema: String) -> String? {
        switch mode {
        case .standard: nil
        case .named: choice(database: database, schema: schema) == nil ? "Type or choose the file format’s name." : nil
        case .own: settings.problem
        }
    }
}

/// The file format part of a form: none named, a named format, or options of its own (`types` limits the types offered:
/// COPY INTO a stage writes CSV, JSON and Parquet).
struct SnowflakeFormatChoiceFields: View {
    @Binding var draft: SnowflakeFormatChoiceDraft
    /// What choosing none means: "CSV’s defaults" for a stage, "The stage’s own" for a COPY.
    let standardTitle: String
    /// The named formats in the schema, to choose from.
    let formats: [SnowflakeFileFormatInfo]
    var types: [SnowflakeFileFormatType] = SnowflakeFileFormatType.allCases
    var labelWidth: CGFloat = 110
    var optionsHeight: CGFloat = 230

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            FieldRow("File format", width: labelWidth) {
                Picker("File format", selection: $draft.mode) {
                    Text(standardTitle).tag(SnowflakeFormatChoiceDraft.Mode.standard)
                    Text("A named format").tag(SnowflakeFormatChoiceDraft.Mode.named)
                    Text("Options of its own").tag(SnowflakeFormatChoiceDraft.Mode.own)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
            switch draft.mode {
            case .standard:
                EmptyView()
            case .named:
                FieldRow("Name", width: labelWidth) {
                    HStack(spacing: 6) {
                        TextField("Format name", text: $draft.name, prompt: Text("CSV_FORMAT, or DB.SCHEMA.NAME"))
                            .textFieldStyle(.roundedBorder)
                            .font(.code(12))
                            .frame(width: 260)
                            .accessibilityLabel("File format name")
                        if !formats.isEmpty {
                            Picker("In this schema", selection: $draft.name) {
                                if !formats.contains(where: { Self.written($0) == draft.name }) { Text("In this schema").tag(draft.name) }
                                ForEach(formats) { format in
                                    Text(format.ref.name + " (" + format.typeName + ")").tag(Self.written(format))
                                }
                            }
                            .labelsHidden()
                            .fixedSize()
                            .help("The schema’s file formats")
                        }
                    }
                }
            case .own:
                FieldRow("Type", width: labelWidth) {
                    Picker("Type", selection: Binding(get: { draft.settings.type }, set: { draft.settings.retype($0) })) {
                        ForEach(types) { type in Text(type.rawValue).tag(type) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                SnowflakeFormatOptionsEditor(options: draft.settings.type.options, values: $draft.settings.values, height: optionsHeight)
            }
        }
    }
}

extension SnowflakeFileFormatSettings {
    /// Another type, keeping the values its options take.
    mutating func retype(_ type: SnowflakeFileFormatType) {
        self.type = type
        values = values.filter { name, value in SnowflakeFileFormatOption.named(name, of: type).map { $0.sql(value) != nil } ?? false }
    }
}

extension SnowflakeFormatChoiceFields {
    /// A format's name as the field takes it: quoted when SQL needs it.
    static func written(_ format: SnowflakeFileFormatInfo) -> String {
        SnowflakeDialect().quoteIdentifier(format.ref.name)
    }
}

/// Says which warehouse a statement that needs one runs on, or that the session has none.
struct SnowflakeStageWarehouseNote: View {
    /// The session's warehouse: "" for none; nil until it's read.
    let warehouse: String?
    let what: String

    var body: some View {
        if let warehouse {
            Label(warehouse.isEmpty ? "The session has no warehouse, and \(what) needs one: choose one with the Warehouse picker in the toolbar first."
                      : "\(what.prefix(1).uppercased() + what.dropFirst()) runs on the warehouse \(warehouse), which starts if it’s suspended.",
                  systemImage: warehouse.isEmpty ? "exclamationmark.triangle.fill" : "cpu")
                .font(.db(11.5))
                .foregroundStyle(warehouse.isEmpty ? Theme.warning : Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
