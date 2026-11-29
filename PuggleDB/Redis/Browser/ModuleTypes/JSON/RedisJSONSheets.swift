import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The JSON editor's sheets: Edit Value (JSON text, checked as it's typed) and Add Member or Add Item.
@MainActor
enum RedisJSONSheets {
    /// Edits the value at a path as JSON text: read whole first when it came a level at a time.
    static func edit(_ path: RedisJSONPath, in model: RedisJSONModel) async {
        guard let value = await model.wholeValue(at: path) else { return }
        let state = RedisJSONEditState(model: model, path: path, value: value)
        RedisModuleSheet.show("Edit Value", over: model.context.hostWindow) { closer in
            RedisJSONEditView(state: state, close: closer.close)
        }
    }

    /// Adds a member to an object, or an item to the end of an array.
    static func add(to node: RedisJSONModel.Node, in model: RedisJSONModel) {
        let state = RedisJSONAddState(model: model, parent: node)
        RedisModuleSheet.show(node.type == .array ? "Add Item" : "Add Member", over: model.context.hostWindow) { closer in
            RedisJSONAddView(state: state, close: closer.close)
        }
    }
}

/// Checking JSON text as it's typed.
enum RedisJSONText {
    /// Why text isn't JSON (with where), or nil when it is.
    static func problem(_ text: String) -> String? {
        do {
            _ = try RedisJSONDocumentValue(parsing: text)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

// MARK: Edit Value

/// Edit Value's form: the value at a path as JSON laid out with two spaces; numbers keep every digit.
@MainActor
@Observable
final class RedisJSONEditState {
    let model: RedisJSONModel
    let path: RedisJSONPath
    let original: String
    var text: String
    private(set) var isWorking = false

    init(model: RedisJSONModel, path: RedisJSONPath, value: RedisJSONDocumentValue) {
        self.model = model
        self.path = path
        original = value.type.isContainer ? value.pretty(indent: 2) : value.text
        text = original
    }

    var problem: String? { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Enter a JSON value." : RedisJSONText.problem(text) }

    func save() async -> Bool {
        guard problem == nil else { return false }
        if text == original { return true }
        isWorking = true
        defer { isWorking = false }
        return await model.setValue(at: path, json: text)
    }
}

private struct RedisJSONEditView: View {
    @Bindable var state: RedisJSONEditState
    let close: () -> Void

    var body: some View {
        RedisModuleForm(title: state.path.isRoot ? "Edit the Document" : "Edit \(state.model.pathText(state.path))",
                        message: "Write the value as JSON: strings in double quotes, numbers as they are (every digit is kept).",
                        problem: state.problem, action: "Save", canSave: state.problem == nil && state.model.canEdit, isWorking: state.isWorking, width: 620,
                        cancel: close, save: { Task { if await state.save() { close() } } }) {
            CodeEditor(text: $state.text, isEditable: state.model.canEdit, wraps: true, highlights: true)
                .frame(minHeight: 220, idealHeight: 320, maxHeight: 520)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.fieldBorder))
        }
    }
}

// MARK: Add Member or Item

/// Add Member's form (a name the object doesn't have yet, and a JSON value) or Add Item's (a JSON value added to the
/// end of the array).
@MainActor
@Observable
final class RedisJSONAddState {
    let model: RedisJSONModel
    let parent: RedisJSONModel.Node
    var name = ""
    var text = ""
    private(set) var isWorking = false

    init(model: RedisJSONModel, parent: RedisJSONModel.Node) {
        self.model = model
        self.parent = parent
    }

    var isArray: Bool { parent.type == .array }

    var problem: String? {
        if !isArray {
            if name.isEmpty { return "Enter the member’s name." }
            if parent.children?.contains(parent.path.appending(member: name)) == true {
                return RedisJSONDocumentError.memberExists(name).localizedDescription
            }
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a JSON value, such as \"text\", 12 or {}." }
        return RedisJSONText.problem(text)
    }

    func save() async -> Bool {
        guard problem == nil else { return false }
        isWorking = true
        defer { isWorking = false }
        return isArray ? await model.appendItem(to: parent.path, json: text) : await model.addMember(to: parent.path, name: name, json: text)
    }
}

private struct RedisJSONAddView: View {
    @Bindable var state: RedisJSONAddState
    let close: () -> Void

    var body: some View {
        let place = state.parent.path.isRoot ? "the Document" : state.model.pathText(state.parent.path)
        RedisModuleForm(title: state.isArray ? "Add an Item to \(place)" : "Add a Member to \(place)",
                        message: state.isArray ? "The item goes at the end of the array." : "The name is used exactly as typed.",
                        problem: state.problem, action: "Add", canSave: state.problem == nil, isWorking: state.isWorking, width: 560,
                        cancel: close, save: { Task { if await state.save() { close() } } }) {
            if !state.isArray {
                Form {
                    TextField("Name:", text: $state.name, prompt: Text("color"))
                }
                .formStyle(.columns)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Value (JSON):").font(.db(12)).foregroundStyle(Theme.textSecondary)
                CodeEditor(text: $state.text, isEditable: true, wraps: true, highlights: true)
                    .frame(minHeight: 120, idealHeight: 160, maxHeight: 360)
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.fieldBorder))
            }
        }
    }
}
