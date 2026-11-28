import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// What the value editor puts in a cell.
enum PostgresValueEdit: Equatable {
    /// A value, nil for NULL.
    case value(String?)
    /// A new row's cell left to its default.
    case setDefault
}

/// A cell's whole value in a sheet: long text, JSON laid out to read, bytea as hex (saved to a file, or read from
/// one), anything else as its text. A cell that can be changed is edited here, checked as it's typed; one that can't
/// is shown to read and copy.
@MainActor
enum PostgresValueEditor {
    private static var open: [(NSWindowController, PostgresValueEditorState)] = []

    /// The editor shown last, while it's open (for the self-test).
    static var shown: PostgresValueEditorState? { open.last?.1 }

    /// Shows a value over `window`. With `commit`, it can be changed (NULL, and DEFAULT when `canSetDefault`); without,
    /// it's read-only.
    static func show(column: PostgresGridColumn, value: String?, isDefault: Bool = false, canSetDefault: Bool = false, over window: NSWindow?,
                     commit: ((PostgresValueEdit) -> Void)?) {
        let state = PostgresValueEditorState(column: column, value: value, isDefault: isDefault, canSetDefault: canSetDefault, commit: commit)
        let host = NSHostingController(rootView: PostgresValueEditorView(state: state))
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

/// The value editor's text and switches.
@MainActor
@Observable
final class PostgresValueEditorState {
    let column: PostgresGridColumn
    let original: String?
    let wasDefault: Bool
    let canSetDefault: Bool
    /// The value's text. Typing into a NULL or DEFAULT value makes it a value.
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
    var wraps = true
    var close: () -> Void = {}
    @ObservationIgnored private let commitHandler: ((PostgresValueEdit) -> Void)?

    init(column: PostgresGridColumn, value: String?, isDefault: Bool, canSetDefault: Bool, commit: ((PostgresValueEdit) -> Void)?) {
        self.column = column
        original = value
        wasDefault = isDefault
        self.canSetDefault = canSetDefault
        commitHandler = commit
        text = value.map { column.type.category == .json ? PGValues.prettyJSON($0) : $0 } ?? ""
        isNull = value == nil && !isDefault
        self.isDefault = isDefault
    }

    var isReadOnly: Bool { commitHandler == nil }
    var isJSON: Bool { column.type.category == .json }
    var isBinary: Bool { column.type.category == .binary }
    var canEditText: Bool { !isReadOnly }

    /// Why the value can't be set as it is (the server checks the rest).
    var problem: String? {
        guard !isReadOnly, !isDefault else { return nil }
        if isNull { return column.isNullable ? nil : "“\(column.name)” can’t be NULL." }
        return PGValues.problem(with: text, for: column.type)
    }

    /// "1,204 characters", "2 lines", "16 bytes".
    var sizeText: String {
        if isNull { return "NULL" }
        if isDefault { return "DEFAULT" }
        if isBinary, let bytes = PGValues.bytes(ofBytea: text) {
            return bytes.count == 1 ? "1 byte" : "\(bytes.count.formatted()) bytes"
        }
        let characters = text.count
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).count
        let count = characters == 1 ? "1 character" : "\(characters.formatted()) characters"
        return lines > 1 ? count + ", \(lines.formatted()) lines" : count
    }

    func format() {
        guard isJSON else { return }
        text = PGValues.prettyJSON(text)
    }

    /// Sets the value (only what changed) and closes.
    func commit() {
        guard let commitHandler, problem == nil else { return }
        if isDefault {
            if !wasDefault { commitHandler(.setDefault) }
        } else if isNull {
            if original != nil || wasDefault { commitHandler(.value(nil)) }
        } else if let original, !wasDefault, text == original || (isJSON && text == PGValues.prettyJSON(original)) {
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

    /// bytea: the bytes saved to a file.
    func saveToFile() {
        guard let bytes = PGValues.bytes(ofBytea: text) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = column.name + ".bin"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? bytes.write(to: url)
    }

    /// bytea: a file's bytes as the value.
    func loadFromFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
        text = "\\x" + data.map { String(format: "%02x", $0) }.joined()
        isNull = false
        isDefault = false
    }
}

private struct PostgresValueEditorView: View {
    @Bindable var state: PostgresValueEditorState

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if state.column.isPrimaryKey {
                    Image(systemName: "key.fill").font(.system(size: 10)).foregroundStyle(Color(nsColor: PostgresGridStyle.primaryKeyNS))
                }
                if state.column.foreignKey != nil {
                    Image(systemName: "link").font(.system(size: 10)).foregroundStyle(Color(nsColor: PostgresGridStyle.foreignKeyNS))
                }
                Text(state.column.name)
                    .font(.code(12.5, .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text(state.column.column.typeName.isEmpty ? state.column.type.name : state.column.column.typeName)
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
                        .disabled(state.isNull || PGValues.bytes(ofBytea: state.text) == nil)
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
