import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The item editor's text: an item in DynamoDB JSON (every type kept) or plain JSON (offered when the item has no sets
/// or binary values, which plain JSON can't tell apart), checked as it's typed against what DynamoDB would refuse for the
/// table, with the item's size.
@Observable
final class DynamoDBItemEditorState {
    enum Format: String, CaseIterable, Identifiable {
        case dynamoDB, plain

        var id: Self { self }

        var title: String {
            switch self {
            case .dynamoDB: "DynamoDB JSON"
            case .plain: "Plain JSON"
            }
        }
    }

    let request: DynamoDBItemEditorRequest
    let table: DynamoDBTableDescription?
    var text: String
    private(set) var format: Format = .dynamoDB
    @ObservationIgnored var close: () -> Void = {}
    @ObservationIgnored var saved: (DynamoDBItem) -> Void = { _ in }

    init(request: DynamoDBItemEditorRequest, table: DynamoDBTableDescription?) {
        self.request = request
        self.table = table
        text = DynamoDBJSON.text(request.item, pretty: true)
    }

    var isEditable: Bool { request.kind != .view }

    var title: String {
        switch request.kind {
        case .add: "Add Item"
        case .duplicate: "Duplicate Item"
        case .edit: "Edit Item"
        case .view: "View Item"
        }
    }

    /// The text read as an item, or why it isn't one.
    var parsed: Result<DynamoDBItem, DynamoDBValueError> {
        do {
            let item = format == .dynamoDB ? try DynamoDBJSON.item(from: text) : try DynamoDBPlainJSON.item(from: text)
            return .success(item)
        } catch {
            return .failure(error)
        }
    }

    /// Why the item can't be saved as it is: the text doesn't read, or DynamoDB would refuse it.
    var problem: String? {
        switch parsed {
        case .failure(let error): return error.message
        case .success(let item):
            guard let table else { return nil }
            return DynamoDBItemChanges.problem(with: item, table: table)
        }
    }

    /// "1.2 KB of 400 KB".
    var sizeText: String? {
        guard case .success(let item) = parsed else { return nil }
        return ByteCountFormatter.string(fromByteCount: Int64(item.storedSize), countStyle: .binary) + " of 400 KB"
    }

    /// Whether plain JSON would keep the item as it is: no sets, no binary values.
    var allowsPlain: Bool {
        guard case .success(let item) = parsed else { return format == .plain }
        return Self.isPlain(.map(item))
    }

    static func isPlain(_ value: DynamoDBValue) -> Bool {
        switch value {
        case .binary, .stringSet, .numberSet, .binarySet: false
        case .map(let map): map.attributes.allSatisfy { isPlain($0.value) }
        case .list(let list): list.allSatisfy(isPlain)
        default: true
        }
    }

    /// Shows the item in the other format, when the text reads.
    func setFormat(_ newFormat: Format) {
        guard newFormat != format, case .success(let item) = parsed else { return }
        if newFormat == .plain, !Self.isPlain(.map(item)) { return }
        format = newFormat
        text = newFormat == .dynamoDB ? DynamoDBJSON.text(item, pretty: true) : DynamoDBPlainJSON.text(item, pretty: true)
    }

    /// Saves the item, when it can be.
    func save() {
        guard isEditable, problem == nil, case .success(let item) = parsed else { return }
        saved(item)
        close()
    }
}

/// The item editor in a sheet over the window.
@MainActor
enum DynamoDBItemEditorSheet {
    static func show(_ state: DynamoDBItemEditorState, over window: NSWindow?) {
        let closer = SheetCloser()
        state.close = { closer.close() }
        let host = NSHostingController(rootView: DynamoDBItemEditorView(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = state.title
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(NSSize(width: 620, height: 520))
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }
}

struct DynamoDBItemEditorView: View {
    @Bindable var state: DynamoDBItemEditorState

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(state.title).font(.db(14, .bold))
                Spacer()
                Picker("Format", selection: Binding(get: { state.format }, set: { state.setFormat($0) })) {
                    ForEach(DynamoDBItemEditorState.Format.allCases) { format in
                        Text(format.title).tag(format)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .disabled(!state.allowsPlain && state.format == .dynamoDB)
                .help(state.allowsPlain ? "Show the item as DynamoDB JSON, which keeps every type, or as plain JSON"
                      : "Plain JSON can’t keep sets or binary values, so this item stays in DynamoDB JSON")
            }
            .padding(.horizontal, 14)
            .frame(height: 44)
            .background(Theme.bar)
            Divider()
            CodeEditor(text: $state.text, isEditable: state.isEditable, wraps: true, highlights: false)
            Divider()
            HStack(spacing: 8) {
                if let problem = state.problem, state.isEditable {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
                    Text(problem).font(.db(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(3).textSelection(.enabled)
                } else if let size = state.sizeText {
                    Text(size).font(.db(11.5)).foregroundStyle(Theme.textTertiary)
                }
                Spacer()
                if state.isEditable {
                    Button("Cancel") { state.close() }.keyboardShortcut(.cancelAction)
                    Button(state.request.kind == .edit ? "Save" : "Add") { state.save() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(state.problem != nil)
                } else {
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(state.text, forType: .string)
                    }
                    Button("Close") { state.close() }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 48)
            .background(Theme.bar)
        }
        .frame(minWidth: 480, minHeight: 320)
    }
}

// MARK: - One value

/// A value's type and text, for Edit Value and Add Attribute: the text read as the type as it's typed, a key attribute
/// kept to its type.
@Observable
final class DynamoDBValueSheetState {
    struct Result {
        var name: String?
        var value: DynamoDBValue?
    }

    let title: String
    /// The attribute's name, for Add Attribute; nil when there's none to type.
    var name: String?
    var type: DynamoDBValueType
    var text: String
    /// A key attribute's type, which can't change.
    let keyType: DynamoDBValueType?
    @ObservationIgnored var close: () -> Void = {}
    @ObservationIgnored var done: (Result) -> Void = { _ in }

    init(title: String, name: String?, value: DynamoDBValue, keyType: DynamoDBValueType?) {
        self.title = title
        self.name = name
        type = value.type
        text = DynamoDBValueText.editing(value)
        self.keyType = keyType
    }

    var parsed: Swift.Result<DynamoDBValue, DynamoDBValueError> {
        DynamoDBValueText.parse(text, as: type)
    }

    var problem: String? {
        if let name, name.isEmpty { return "Type the attribute’s name." }
        if case .failure(let error) = parsed { return error.message }
        if keyType != nil, case .success(let value) = parsed, value == .string("") || value == .binary(Data()) {
            return "A key attribute can’t be empty."
        }
        return nil
    }

    /// Switches the type, keeping the text when it still reads.
    func setType(_ newType: DynamoDBValueType) {
        guard keyType == nil else { return }
        if case .success(let value) = parsed, newType == .list || newType == .map, value.type != newType {
            text = newType == .list ? "[]" : "{}"
        }
        if newType == .bool, !["true", "false"].contains(text) { text = "true" }
        type = newType
    }

    func finish() {
        guard problem == nil, case .success(let value) = parsed else { return }
        done(Result(name: name, value: value))
        close()
    }
}

@MainActor
enum DynamoDBValueSheet {
    static func show(title: String, name: String?, value: DynamoDBValue, keyType: DynamoDBValueType?, over window: NSWindow?,
                     done: @escaping (DynamoDBValueSheetState.Result) -> Void) {
        let state = DynamoDBValueSheetState(title: title, name: name, value: value, keyType: keyType)
        let closer = SheetCloser()
        state.close = { closer.close() }
        state.done = done
        let host = NSHostingController(rootView: DynamoDBValueSheetView(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = title
        sheet.styleMask = [.titled, .closable, .resizable]
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }
}

struct DynamoDBValueSheetView: View {
    @Bindable var state: DynamoDBValueSheetState

    private var isLong: Bool { [.map, .list, .stringSet, .numberSet, .binarySet].contains(state.type) || state.text.contains("\n") }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(state.title).font(.db(14, .bold))
            if state.name != nil {
                TextField("Name", text: Binding(get: { state.name ?? "" }, set: { state.name = $0 }))
                    .textFieldStyle(.roundedBorder)
                    .font(.code(12))
            }
            Picker("Type", selection: Binding(get: { state.type }, set: { state.setType($0) })) {
                ForEach([DynamoDBValueType.string, .number, .binary, .bool, .null, .stringSet, .numberSet, .binarySet, .map, .list], id: \.self) { type in
                    Text(type.displayName + " (\(type.rawValue))").tag(type)
                }
            }
            .disabled(state.keyType != nil)
            .fixedSize()
            if state.type != .null {
                if isLong {
                    CodeEditor(text: $state.text, isEditable: true, wraps: true, highlights: false)
                        .frame(minHeight: 140)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.divider))
                } else if state.type == .bool {
                    Picker("Value", selection: $state.text) {
                        Text("true").tag("true")
                        Text("false").tag("false")
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                } else {
                    TextField("Value", text: $state.text)
                        .textFieldStyle(.roundedBorder)
                        .font(.code(12))
                }
            }
            Text(hint).font(.db(11)).foregroundStyle(Theme.textTertiary)
            HStack {
                if let problem = state.problem {
                    Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger).lineLimit(3)
                }
                Spacer()
                Button("Cancel") { state.close() }.keyboardShortcut(.cancelAction)
                Button("OK") { state.finish() }.keyboardShortcut(.defaultAction).disabled(state.problem != nil)
            }
        }
        .padding(16)
        .frame(width: 460)
    }

    private var hint: String {
        switch state.type {
        case .number: "Up to 38 digits, kept exactly as typed."
        case .binary: "Base64, such as AAEC."
        case .stringSet, .numberSet, .binarySet: "Elements separated by commas; quotes keep a comma in a string."
        case .map: "A JSON object of DynamoDB JSON values, or plain JSON."
        case .list: "A JSON array of DynamoDB JSON values, or plain JSON."
        default: " "
        }
    }
}

// MARK: - Preview

/// The requests pending changes would send, as text, in a sheet.
@MainActor
enum DynamoDBPreviewSheet {
    static func show(title: String, text: String, over window: NSWindow?) {
        let closer = SheetCloser()
        let host = NSHostingController(rootView: DynamoDBPreviewView(title: title, text: text) { closer.close() })
        let sheet = NSWindow(contentViewController: host)
        sheet.title = title
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(NSSize(width: 640, height: 520))
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }
}

private struct DynamoDBPreviewView: View {
    let title: String
    @State var text: String
    let close: () -> Void

    init(title: String, text: String, close: @escaping () -> Void) {
        self.title = title
        _text = State(initialValue: text)
        self.close = close
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.db(14, .bold))
                Spacer()
            }
            .padding(.horizontal, 14)
            .frame(height: 40)
            .background(Theme.bar)
            Divider()
            CodeEditor(text: $text, isEditable: false, wraps: true, highlights: false)
            Divider()
            HStack {
                Text("What Submit sends. Nothing has been sent yet.").font(.db(11.5)).foregroundStyle(Theme.textTertiary)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                Button("Close", action: close).keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
            .background(Theme.bar)
        }
        .frame(minWidth: 480, minHeight: 320)
    }
}
