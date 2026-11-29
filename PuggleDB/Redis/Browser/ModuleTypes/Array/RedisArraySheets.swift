import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The array editor's sheets: Set Values (in a run from an index), Edit Value, Add at the End and Delete Range.
@MainActor
enum RedisArraySheets {
    static func set(_ model: RedisArrayModel) {
        let state = RedisArrayValuesState(model: model, mode: .set, index: model.selection.min() ?? 0)
        show("Set Values", state: state, over: model)
    }

    static func edit(_ index: UInt64, in model: RedisArrayModel) {
        let state = RedisArrayValuesState(model: model, mode: .edit, index: index)
        show("Edit Value", state: state, over: model)
    }

    static func append(_ model: RedisArrayModel) {
        let state = RedisArrayValuesState(model: model, mode: .append, index: model.length)
        show("Add a Value", state: state, over: model)
    }

    static func deleteRange(_ model: RedisArrayModel) {
        let state = RedisArrayDeleteRangeState(model: model)
        RedisModuleSheet.show("Delete Range", over: model.context.hostWindow) { closer in
            RedisArrayDeleteRangeView(state: state, close: closer.close)
        }
    }

    private static func show(_ title: String, state: RedisArrayValuesState, over model: RedisArrayModel) {
        RedisModuleSheet.show(title, over: model.context.hostWindow) { closer in
            RedisArrayValuesView(state: state, close: closer.close)
        }
    }
}

// MARK: Values

/// The form for writing values: one value at an index (Edit Value), values one per line from an index (Set Values), or
/// one value after the array's last (Add at the End).
@MainActor
@Observable
final class RedisArrayValuesState {
    enum Mode { case set, edit, append }

    let model: RedisArrayModel
    let mode: Mode
    var indexText: String
    var text: String
    private(set) var isWorking = false

    init(model: RedisArrayModel, mode: Mode, index: UInt64) {
        self.model = model
        self.mode = mode
        indexText = String(index)
        if mode == .edit, let value = model.slots.first(where: { $0.index == index })?.value {
            text = model.context.formatted(value, role: .arrayValue).editText ?? String(decoding: value, as: UTF8.self)
        } else {
            text = ""
        }
    }

    /// The values to write: the text whole for one value, else one per line.
    var values: [String] {
        mode == .set ? text.components(separatedBy: "\n").filter { !$0.isEmpty } : [text]
    }

    var problem: String? {
        if mode != .append, RedisModuleInput.index(indexText) == nil { return "The index must be a whole number from 0." }
        if mode == .set, values.isEmpty { return "Enter at least one value, one per line." }
        if UInt64(values.count) > RedisArrayKeys.maximumSpan { return "One change can write at most 1,000,000 values." }
        return nil
    }

    func save() async -> Bool {
        guard problem == nil else { return false }
        let data: [Data]
        do {
            data = try values.map { try RedisModuleInput.bytes($0, format: model.context.format) }
        } catch {
            model.notice = .error(OpenConnection.message(error))
            return false
        }
        isWorking = true
        defer { isWorking = false }
        switch mode {
        case .append: return await model.append(data[0])
        case .set, .edit: return await model.setValues(data, from: RedisModuleInput.index(indexText) ?? 0)
        }
    }
}

private struct RedisArrayValuesView: View {
    @Bindable var state: RedisArrayValuesState
    let close: () -> Void

    private var title: String {
        switch state.mode {
        case .set: "Set Values in “\(state.model.context.key.text)”"
        case .edit: "Edit the Value at Index \(state.indexText)"
        case .append: "Add a Value to the End of “\(state.model.context.key.text)”"
        }
    }

    private var message: String {
        switch state.mode {
        case .set: "Each line is a value, written from the index on; values there already are replaced."
        case .edit: "The new value replaces the old one."
        case .append: "The value goes at index \(state.model.length.formatted()), after the array’s last."
        }
    }

    var body: some View {
        RedisModuleForm(title: title, message: message, problem: state.problem, action: state.mode == .append ? "Add" : "Save",
                        canSave: state.problem == nil, isWorking: state.isWorking, width: 520,
                        cancel: close, save: { Task { if await state.save() { close() } } }) {
            if state.mode == .set {
                Form {
                    TextField("From index:", text: $state.indexText).frame(width: 240)
                }
                .formStyle(.columns)
            }
            RedisModuleTextArea(text: $state.text, placeholder: state.mode == .set ? "One value per line" : "The value", minHeight: 90)
                .frame(maxHeight: 220)
            if state.model.context.format == .ascii {
                RedisModuleNote(text: "With the ASCII format, write other bytes as \\xHH.")
            }
        }
    }
}

// MARK: Delete Range

/// Delete Range's form: the first and last index, both included.
@MainActor
@Observable
final class RedisArrayDeleteRangeState {
    let model: RedisArrayModel
    var startText: String
    var endText: String
    private(set) var isWorking = false

    init(model: RedisArrayModel) {
        self.model = model
        let selected = model.selection.sorted()
        startText = String(selected.first ?? model.range?.lowerBound ?? 0)
        endText = String(selected.last ?? model.range?.upperBound ?? 0)
    }

    var range: ClosedRange<UInt64>? {
        guard let start = RedisModuleInput.index(startText), let end = RedisModuleInput.index(endText), start <= end else { return nil }
        return start...end
    }

    var problem: String? { range == nil ? "Enter whole numbers from 0, the first at most the last." : nil }

    func save() async -> Bool {
        guard let range else { return false }
        isWorking = true
        defer { isWorking = false }
        return await model.deleteRange(range)
    }
}

private struct RedisArrayDeleteRangeView: View {
    @Bindable var state: RedisArrayDeleteRangeState
    let close: () -> Void

    var body: some View {
        RedisModuleForm(title: "Delete a Range of “\(state.model.context.key.text)”",
                        message: "Every value from the first index to the last is deleted. When the last value goes, the key goes too.",
                        problem: state.problem, action: "Delete", isDestructive: true, canSave: state.problem == nil, isWorking: state.isWorking,
                        cancel: close, save: { Task { if await state.save() { close() } } }) {
            Form {
                TextField("From index:", text: $state.startText).frame(width: 240)
                TextField("To index:", text: $state.endText).frame(width: 240)
            }
            .formStyle(.columns)
        }
    }
}
