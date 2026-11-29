import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The vector set editor's sheet: Add Element.
@MainActor
enum RedisVectorSetSheets {
    static func addElement(_ model: RedisVectorSetModel) {
        let state = RedisVectorSetAddState(model: model)
        RedisModuleSheet.show("Add Element", over: model.context.hostWindow) { closer in
            RedisVectorSetAddView(state: state, close: closer.close)
        }
    }
}

/// Add Element's form: the element's name, its vector (numbers, or 32-bit floats as `\xHH` bytes) of the set's
/// dimension, and optional attributes (a JSON object).
@MainActor
@Observable
final class RedisVectorSetAddState {
    let model: RedisVectorSetModel
    var name = ""
    var vectorText = ""
    var attributesText = ""
    private(set) var isWorking = false

    init(model: RedisVectorSetModel) {
        self.model = model
    }

    /// The dimension vectors are added with.
    var dimension: Int? { model.info.map { $0.projectionInputDimension ?? $0.dimension } }

    var vector: RedisVectorSetVector? { try? RedisVectorSetVector(parsing: vectorText) }

    var problem: String? {
        if name.isEmpty { return "Enter the element’s name." }
        if vectorText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Enter the vector’s \(dimension.map { "\($0.formatted()) " } ?? "")numbers, separated by commas or spaces."
        }
        let vector: RedisVectorSetVector
        do {
            vector = try RedisVectorSetVector(parsing: vectorText)
        } catch {
            return error.localizedDescription
        }
        if let dimension, dimension > 0, vector.dimension != dimension {
            return RedisVectorSetError.dimensionMismatch(expected: dimension, found: vector.dimension).localizedDescription
        }
        return RedisVectorSetModel.attributesProblem(attributesText)
    }

    func save() async -> Bool {
        guard problem == nil, let vector else { return false }
        let nameData: Data
        do {
            nameData = try RedisModuleInput.bytes(name, format: model.context.format)
        } catch {
            model.notice = .error(OpenConnection.message(error))
            return false
        }
        let trimmed = attributesText.trimmingCharacters(in: .whitespacesAndNewlines)
        let attributes = trimmed.isEmpty ? nil : (try? RedisJSONDocumentValue(parsing: trimmed))?.text
        isWorking = true
        defer { isWorking = false }
        return await model.addElement(name: nameData, vector: vector, attributes: attributes)
    }
}

private struct RedisVectorSetAddView: View {
    @Bindable var state: RedisVectorSetAddState
    let close: () -> Void

    var body: some View {
        RedisModuleForm(title: "Add an Element to “\(state.model.context.key.text)”",
                        message: "An element is a name and a vector. Adding a name that’s in the set already changes its vector and attributes.",
                        problem: state.problem, action: "Add Element", canSave: state.problem == nil, isWorking: state.isWorking, width: 560,
                        cancel: close, save: { Task { if await state.save() { close() } } }) {
            Form {
                TextField("Name:", text: $state.name, prompt: Text("pug:otis")).font(.code(12))
            }
            .formStyle(.columns)
            VStack(alignment: .leading, spacing: 4) {
                Text("Vector" + (state.dimension.map { " (\($0.formatted()) numbers)" } ?? "") + ":").font(.db(12)).foregroundStyle(Theme.textSecondary)
                RedisModuleTextArea(text: $state.vectorText, placeholder: "0.12, -0.5, 0.33 … or 32-bit floats as \\x00\\x00\\x80?…", minHeight: 70)
                    .frame(maxHeight: 140)
                if let info = state.model.info {
                    Text("The set stores vectors as \(RedisVectorSetModel.name(of: info).lowercased()); the new element is stored the same way.")
                        .font(.db(11))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Attributes (optional JSON object):").font(.db(12)).foregroundStyle(Theme.textSecondary)
                RedisModuleTextArea(text: $state.attributesText, placeholder: "{\"breed\": \"pug\", \"age\": 3}", minHeight: 60)
                    .frame(maxHeight: 120)
            }
        }
    }
}
