import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// What the value editor puts in a cell.
enum RelationalValueEdit: Equatable {
    /// A value, nil for NULL.
    case value(String?)
    /// A new row’s cell left to its default.
    case setDefault
}

/// A cell’s whole value in a sheet: long text, JSON laid out to read, binary as its text (saved to a file, or read from
/// one), anything else as its text. A cell that can be changed is edited here, checked as it’s typed against the
/// kind’s rules (`RelationalValueSemantics`); one that can’t is shown to read and copy.
@MainActor
enum RelationalValueEditor {
    private static var open: [(NSWindowController, RelationalValueEditorState)] = []

    /// The editor shown last, while it’s open (for the self-tests).
    static var shown: RelationalValueEditorState? { open.last?.1 }

    /// Shows a value over `window`. With `commit`, it can be changed (NULL, and DEFAULT when `canSetDefault`); without,
    /// it’s read-only.
    /// `isTruncated` says the value was cut short when it was read: the sheet shows what was read, and says so.
    static func show(column: RelationalGridColumn, value: String?, isDefault: Bool = false, canSetDefault: Bool = false, isTruncated: Bool = false,
                     values: any RelationalValueSemantics, over window: NSWindow?, commit: ((RelationalValueEdit) -> Void)?) {
        let state = RelationalValueEditorState(column: column, value: value, isDefault: isDefault, canSetDefault: canSetDefault, values: values,
                                               commit: commit)
        state.isTruncated = isTruncated
        let host = NSHostingController(rootView: RelationalValueEditorView(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = commit == nil ? "Value of \(column.name)" : "Edit \(column.name)"
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(NSSize(width: 640, height: 460))
        sheet.minSize = NSSize(width: 460, height: 300)
        let controller = NSWindowController(window: sheet)
        open.append((controller, state))
        state.close = { [weak controller] in
            guard let controller, let sheetWindow = controller.window else { return }
            if let parent = sheetWindow.sheetParent { parent.endSheet(sheetWindow) } else { sheetWindow.close() }
            open.removeAll { $0.0 === controller }
        }
        if let window {
            window.beginSheet(sheet)
        } else {
            sheet.center()
            controller.showWindow(nil)
        }
    }
}

/// The value editor’s text and switches.
@MainActor
@Observable
final class RelationalValueEditorState {
    let column: RelationalGridColumn
    let original: String?
    let wasDefault: Bool
    let canSetDefault: Bool
    /// The value’s text. Typing into a NULL or DEFAULT value makes it a value.
    var text: String {
        didSet {
            if text != oldValue, !text.isEmpty {
                isNull = false
                isDefault = false
            }
        }
    }
    var isNull: Bool
    var isDefault: Bool
    /// Only the value’s start was read.
    var isTruncated = false
    var wraps = true
    var close: () -> Void = {}
    @ObservationIgnored private let values: any RelationalValueSemantics
    @ObservationIgnored private let commitHandler: ((RelationalValueEdit) -> Void)?

    init(column: RelationalGridColumn, value: String?, isDefault: Bool, canSetDefault: Bool, values: any RelationalValueSemantics,
         commit: ((RelationalValueEdit) -> Void)?) {
        self.column = column
        original = value
        wasDefault = isDefault
        self.canSetDefault = canSetDefault
        self.values = values
        commitHandler = commit
        text = value.map { values.editingText($0, type: column.type) } ?? ""
        isNull = value == nil && !isDefault
        self.isDefault = isDefault
    }

    var isReadOnly: Bool { commitHandler == nil }
    var isJSON: Bool { column.type.category == .json }
    var isBinary: Bool { column.type.category == .binary }
    /// The labels the value is picked from: an ENUM's, or a SET's members (several may be picked); nil for other types.
    var choices: [String]? { column.type.choiceLabels }
    /// Several labels may be picked at once (a SET).
    var choosesSeveral: Bool { column.type.setMembers != nil }

    /// The SET members the value holds, as the server writes them (separated by commas).
    var pickedMembers: Set<String> {
        Set(text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }

    /// Picks a label: an ENUM's value becomes it; a SET's member is added or taken away, the members kept in the type's
    /// order.
    func pick(_ label: String, on: Bool = true) {
        guard let choices else { return }
        if choosesSeveral {
            var picked = pickedMembers
            if on { picked.insert(label) } else { picked.remove(label) }
            text = choices.filter(picked.contains).joined(separator: ",")
            isNull = false
            isDefault = false
        } else {
            text = label
            isNull = false
            isDefault = false
        }
    }
    var canEditText: Bool { !isReadOnly }

    /// Why the value can’t be set as it is (the server checks the rest).
    var problem: String? {
        guard !isReadOnly, !isDefault else { return nil }
        if isNull { return column.isNullable ? nil : "“\(column.name)” can’t be NULL." }
        return values.problem(with: text, for: column.type)
    }

    /// The bytes of a binary value’s text, when it reads as bytes.
    var bytes: Data? { values.bytes(of: text, type: column.type) }

    /// “1,204 characters”, “2 lines”, “16 bytes”.
    var sizeText: String {
        if isNull { return "NULL" }
        if isDefault { return "DEFAULT" }
        if isBinary, let bytes {
            return bytes.count == 1 ? "1 byte" : "\(bytes.count.formatted()) bytes"
        }
        let characters = text.count
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).count
        let count = characters == 1 ? "1 character" : "\(characters.formatted()) characters"
        return lines > 1 ? count + ", \(lines.formatted()) lines" : count
    }

    func format() {
        guard isJSON else { return }
        text = values.editingText(text, type: column.type)
    }

    /// Sets the value (only what changed) and closes. Text is compared scalar by scalar: text that differs only in how
    /// an accent is written is a change, which the server stores as it’s written.
    func commit() {
        guard let commitHandler, problem == nil else { return }
        if isDefault {
            if !wasDefault { commitHandler(.setDefault) }
        } else if isNull {
            if original != nil || wasDefault { commitHandler(.value(nil)) }
        } else if let original, !wasDefault,
                  ScalarName.same(text, original) || ScalarName.same(text, values.editingText(original, type: column.type)) {
            // Unchanged.
        } else {
            commitHandler(.value(text))
        }
        close()
    }

    func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(isNull ? "NULL" : text, forType: .string)
    }

    /// Binary: the bytes saved to a file.
    func saveToFile() {
        guard let bytes else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = column.name + ".bin"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? bytes.write(to: url)
    }

    /// Binary: a file’s bytes as the value.
    func loadFromFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
        text = values.text(ofBytes: data, type: column.type)
        isNull = false
        isDefault = false
    }
}

/// The value editor’s sheet: the column, the value in a code editor, its problem, and the buttons.
private struct RelationalValueEditorView: View {
    @Bindable var state: RelationalValueEditorState

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if state.column.isPrimaryKey {
                    Image(systemName: "key.fill").font(.system(size: 10)).foregroundStyle(Color(nsColor: RelationalGridStyle.primaryKeyNS))
                        .accessibilityLabel("Primary key")
                }
                if state.column.foreignKey != nil {
                    Image(systemName: "link").font(.system(size: 10)).foregroundStyle(Color(nsColor: RelationalGridStyle.foreignKeyNS))
                        .accessibilityLabel("Foreign key")
                }
                Text(state.column.name)
                    .font(.code(12.5, .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text(state.column.typeLabel)
                    .font(.code(11.5))
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                Text(state.sizeText)
                    .font(.db(11))
                    .monospacedDigit()
                    .foregroundStyle(Theme.textTertiary)
            }
            .padding(.horizontal, 14)
            .frame(height: 34)
            .background(Theme.bar)
            Divider()
            if let choices = state.choices, !state.isReadOnly {
                RelationalValueChoices(state: state, choices: choices)
                Divider()
            }
            ZStack {
                CodeEditor(text: $state.text, isEditable: state.canEditText, wraps: state.wraps, highlights: state.isJSON)
                    .opacity(state.isNull || state.isDefault ? 0.35 : 1)
                if state.isNull || state.isDefault {
                    Text(state.isNull ? "NULL" : "DEFAULT")
                        .font(.code(15, .semibold))
                        .foregroundStyle(Theme.textTertiary)
                        .allowsHitTesting(false)
                }
            }
            if state.isTruncated {
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: "scissors").foregroundStyle(Theme.warning)
                    Text("This is only the start of the value: it was cut short when it was read.").font(.db(12)).foregroundStyle(Theme.textPrimary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
            }
            if let problem = state.problem {
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.danger)
                    Text(problem).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
            }
            Divider()
            HStack(spacing: 10) {
                if !state.isReadOnly {
                    Toggle("NULL", isOn: Binding(get: { state.isNull }, set: { on in
                        state.isNull = on
                        if on { state.isDefault = false }
                    }))
                    .toggleStyle(.checkbox)
                    .disabled(!state.column.isNullable && !state.isNull)
                    .help(state.column.isNullable ? "Set the value to NULL" : "This column can’t be NULL")
                    if state.canSetDefault {
                        Toggle("DEFAULT", isOn: Binding(get: { state.isDefault }, set: { on in
                            state.isDefault = on
                            if on { state.isNull = false }
                        }))
                        .toggleStyle(.checkbox)
                        .help("Leave it to the column’s default when the row is added")
                    }
                }
                Toggle("Wrap Lines", isOn: $state.wraps)
                    .toggleStyle(.checkbox)
                if state.isJSON, state.canEditText {
                    Button("Format") { state.format() }
                }
                if state.isBinary {
                    Button("Save to File…") { state.saveToFile() }
                        .disabled(state.isNull || state.bytes == nil)
                    if !state.isReadOnly {
                        Button("Load from File…") { state.loadFromFile() }
                    }
                }
                Spacer()
                if state.isReadOnly {
                    Button("Copy") { state.copy() }
                    Button("Close") { state.close() }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { state.close() }
                        .keyboardShortcut(.cancelAction)
                    Button("Set Value") { state.commit() }
                        .keyboardShortcut(.return, modifiers: .command)
                        .buttonStyle(.borderedProminent)
                        .disabled(state.problem != nil)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
            .background(Theme.bar)
        }
        .frame(minWidth: 460, minHeight: 300)
    }
}

/// The labels an ENUM or SET value is picked from, over its text: a menu of an ENUM's labels, or a box for each of a
/// SET's members.
private struct RelationalValueChoices: View {
    @Bindable var state: RelationalValueEditorState
    let choices: [String]

    var body: some View {
        Group {
            if state.choosesSeveral {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Members").font(.db(12)).foregroundStyle(Theme.textSecondary)
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 3), alignment: .leading, spacing: 4) {
                        ForEach(choices, id: \.self) { member in
                            Toggle(member, isOn: Binding(get: { !state.isNull && state.pickedMembers.contains(member) }, set: { state.pick(member, on: $0) }))
                                .toggleStyle(.checkbox)
                        }
                    }
                }
            } else {
                HStack(spacing: 10) {
                    Text("Value").font(.db(12)).foregroundStyle(Theme.textSecondary)
                    Picker("Value", selection: Binding(get: { state.isNull || !choices.contains(state.text) ? "" : state.text }, set: { state.pick($0) })) {
                        if state.isNull || !choices.contains(state.text) { Text("Choose…").tag("") }
                        ForEach(choices, id: \.self) { label in Text(label).tag(label) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Spacer()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

extension RelationalColumnType {
    /// The labels a value is picked from: a MySQL ENUM's (`enumLabels`), or a SET's members; nil for other types. Only
    /// MySQL's, whose type names spell their labels out (`enum('toys','treats')`): other kinds' enum types keep editing in
    /// their cells as before.
    var choiceLabels: [String]? {
        if category == .enumeration, name.lowercased().hasPrefix("enum("), let labels = enumLabels, !labels.isEmpty { return labels }
        return setMembers
    }

    /// A SET type's members, as its name lists them (`set('toys','treats')`, a quote inside doubled); nil for other types.
    var setMembers: [String]? {
        let text = name.trimmingCharacters(in: .whitespaces)
        guard text.lowercased().hasPrefix("set("), text.hasSuffix(")") else { return nil }
        var members: [String] = []
        var current = ""
        var inQuote = false
        var characters = Array(text.dropFirst(4).dropLast())[...]
        while let character = characters.popFirst() {
            if inQuote {
                if character == "'" {
                    if characters.first == "'" {
                        current.append("'")
                        characters.removeFirst()
                    } else {
                        inQuote = false
                        members.append(current)
                        current = ""
                    }
                } else if character == "\\", let next = characters.popFirst() {
                    current.append(next)
                } else {
                    current.append(character)
                }
            } else if character == "'" {
                inQuote = true
            }
        }
        return members.isEmpty ? nil : members
    }
}
