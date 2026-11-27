import AppKit
import PuggleDBKit
import SwiftUI

/// Edit Value / Type, Add Field / Value, Rename Field and Remove Field: each changes one document, or every document
/// the query matches, or the whole collection.
@MainActor
enum FieldOperationSheet {
    enum Operation {
        case editValue, addField, renameField, removeField

        var title: String {
            switch self {
            case .editValue: "Edit Value / Type"
            case .addField: "Add Field / Value"
            case .renameField: "Rename Field"
            case .removeField: "Remove Field"
            }
        }

        var actionTitle: String {
            switch self {
            case .editValue: "Set Value"
            case .addField: "Add Field / Value"
            case .renameField: "Rename"
            case .removeField: "Remove Field"
            }
        }

        var scopeLabel: String {
            switch self {
            case .editValue: "Set this field in:"
            case .addField: "Add this field to:"
            case .renameField: "Rename this field in:"
            case .removeField: "Remove this field from:"
            }
        }
    }

    private static var open: NSWindowController?

    static func show(_ operation: Operation, cell: ResultCell, model: CollectionTabModel, over window: NSWindow?) {
        let state = FieldOperationState(operation: operation, cell: cell, model: model)
        let host = NSHostingController(rootView: FieldOperationView(state: state))
        host.sizingOptions = .preferredContentSize
        let sheet = NSWindow(contentViewController: host)
        sheet.title = operation.title
        sheet.styleMask = [.titled, .closable]
        let controller = NSWindowController(window: sheet)
        open = controller
        state.close = { [weak controller] in
            guard let controller, let sheetWindow = controller.window else { return }
            if let parent = sheetWindow.sheetParent { parent.endSheet(sheetWindow) } else { sheetWindow.close() }
            open = nil
        }
        if let window { window.beginSheet(sheet) } else { sheet.center(); controller.showWindow(nil) }
    }
}

/// Which documents a field operation changes.
enum FieldScope: String, CaseIterable, Identifiable {
    case currentDocument, matchingQuery, matchingQueryWithField, matchingQueryWithoutField, allDocuments, allWithField, allWithoutField

    var id: Self { self }

    var title: String {
        switch self {
        case .currentDocument: "Current document only"
        case .matchingQuery: "Documents matching the query"
        case .matchingQueryWithField: "Documents matching the query that have this field"
        case .matchingQueryWithoutField: "Documents matching the query that don’t have this field"
        case .allDocuments: "All documents in the collection"
        case .allWithField: "All documents in the collection that have this field"
        case .allWithoutField: "All documents in the collection that don’t have this field"
        }
    }

    /// The scopes each operation offers: a field that's being added can't be required to exist, and so on.
    static func choices(for operation: FieldOperationSheet.Operation) -> [FieldScope] {
        switch operation {
        case .addField: [.currentDocument, .matchingQuery, .matchingQueryWithoutField, .allDocuments, .allWithoutField]
        case .renameField, .removeField: [.currentDocument, .matchingQuery, .allDocuments]
        case .editValue: allCases
        }
    }

    /// The filter for these documents.
    func filter(document: BSONDocument, query: BSONDocument, field: String) -> BSONDocument {
        let base: BSONDocument
        switch self {
        case .currentDocument: return document["_id"].map { ["_id": $0] } ?? document
        case .matchingQuery, .matchingQueryWithField, .matchingQueryWithoutField: base = query
        case .allDocuments, .allWithField, .allWithoutField: base = [:]
        }
        let exists: Bool? = switch self {
        case .matchingQueryWithField, .allWithField: true
        case .matchingQueryWithoutField, .allWithoutField: false
        default: nil
        }
        guard let exists else { return base }
        let condition: BSONDocument = BSONDocument(elements: [BSONElement(key: field, value: .document(["$exists": .bool(exists)]))])
        return base.isEmpty ? condition : ["$and": .array([.document(base), .document(condition)])]
    }

    var isOneDocument: Bool { self == .currentDocument }
}

@MainActor
@Observable
final class FieldOperationState {
    let operation: FieldOperationSheet.Operation
    let cell: ResultCell
    let model: CollectionTabModel
    /// The field's name: the new name, for Add and Rename.
    var name: String
    var type: BSONType
    var valueText: String
    var scope: FieldScope = .currentDocument
    /// Edit Value: change the value (true), or convert the existing value to the type (false).
    var forcesValue = true
    var problem: String?
    var isWorking = false
    var close: () -> Void = {}

    init(operation: FieldOperationSheet.Operation, cell: ResultCell, model: CollectionTabModel) {
        self.operation = operation
        self.cell = cell
        self.model = model
        switch operation {
        case .addField:
            name = ""
            type = .string
            valueText = ""
        default:
            name = cell.path.last ?? ""
            // The value's own type, whatever it is, so setting it unchanged writes back exactly the same value.
            type = cell.value.type
            valueText = ResultCommands.editingText(for: cell.value)
        }
    }

    /// The types the value can be given: every type that can be typed (objects and arrays, binary, regular
    /// expressions… in shell syntax), plus the value's own if it's a deprecated one. Converting offers what
    /// `$convert` can convert to.
    var typeChoices: [BSONType] {
        if operation == .editValue && !forcesValue { return Self.convertibleTypes }
        var types = BSONType.editableTypes
        if operation == .editValue, !types.contains(cell.value.type) { types.append(cell.value.type) }
        return types
    }

    /// Whether the type has a value to type: null, MinKey and MaxKey are only themselves.
    var takesValue: Bool { ![.null, .minKey, .maxKey].contains(type) }

    /// The types the builder reads from plain text ("19.99", "2026-11-27", a hex ObjectId); every other type is
    /// written in shell syntax.
    private static let plainTextTypes: [BSONType] = [.string, .int32, .int64, .double, .decimal128, .bool, .date, .objectId, .null]

    /// The value typed, as the type chosen. Shell syntax has to be of that type: `[1, 2]` isn't an Object.
    static func parse(_ text: String, as type: BSONType) -> Result<BSONValue, BuilderValue.Problem> {
        switch type {
        case .minKey: return .success(.minKey)
        case .maxKey: return .success(.maxKey)
        default: break
        }
        guard !plainTextTypes.contains(type) else { return BuilderValue.parse(text, as: type) }
        switch Result(catching: { () throws(ShellSyntaxError) -> BSONValue in try ShellSyntax.parseValue(text) }) {
        case .success(let value) where value.type == type:
            return .success(value)
        case .success(let value):
            return .failure(BuilderValue.Problem(
                message: "That’s \(value.type.displayName), not \(type.displayName): choose \(value.type.displayName) as the type, or change the value."))
        case .failure(let error):
            return .failure(BuilderValue.Problem(message: error.errorDescription ?? "A value in shell syntax."))
        }
    }

    /// An example of the type in shell syntax, shown in the empty Value field.
    static func example(for type: BSONType) -> String {
        switch type {
        case .document: #"{ field: "value" }"#
        case .array: "[1, 2, 3]"
        case .binary: #"UUID("…") or BinData(0, "AQID")"#
        case .regex: "/^pug/i"
        case .timestamp: "Timestamp({ t: 1727712000, i: 1 })"
        case .javascript: #"Code("function () { return 1 }")"#
        default: ""
        }
    }

    /// The document's own path to the field's parent: "{ document }" or "address".
    var parentDescription: String {
        let parent = operation == .addField ? cell.path : FieldPath(Array(cell.path.keys.dropLast()))
        return parent.isEmpty ? "{ document }" : parent.dotted
    }

    /// The field's path once named.
    var fieldPath: String {
        switch operation {
        case .addField: cell.path.isEmpty ? name : cell.path.dotted + "." + name
        default: cell.path.dotted
        }
    }

    /// The types `$convert` can convert to, for Only Change Type.
    static let convertibleTypes: [BSONType] = [.string, .int32, .int64, .double, .decimal128, .bool, .date, .objectId]

    func apply() {
        problem = nil
        guard model.documents.indices.contains(cell.documentIndex) else { return }
        let document = model.documents[cell.documentIndex]
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        if operation == .addField || operation == .renameField {
            guard !trimmedName.isEmpty, !trimmedName.hasPrefix("$"), !trimmedName.contains(".") else {
                problem = "Name the field: no dots, and it can’t start with $."
                return
            }
        }
        let update: UpdateSpec
        switch operation {
        case .removeField:
            update = .operators(["$unset": .document(BSONDocument(elements: [BSONElement(key: fieldPath, value: .string(""))]))])
        case .renameField:
            let parent = FieldPath(Array(cell.path.keys.dropLast()))
            let target = parent.isEmpty ? trimmedName : parent.dotted + "." + trimmedName
            guard target != fieldPath else { return close() }
            update = .operators(["$rename": .document(BSONDocument(elements: [BSONElement(key: fieldPath, value: .string(target))]))])
        case .addField, .editValue:
            let value: BSONValue
            switch Self.parse(valueText, as: type) {
            case .success(let parsed): value = parsed
            case .failure(let failure):
                problem = failure.message
                return
            }
            if operation == .editValue, !forcesValue {
                // Converts each document's own value, falling back to the value typed where it can't be converted.
                let conversion: BSONDocument = ["$convert": .document([
                    "input": .string("$" + fieldPath), "to": .string(type.queryAlias), "onError": value, "onNull": value,
                ])]
                update = .pipeline([["$set": .document(BSONDocument(elements: [BSONElement(key: fieldPath, value: .document(conversion))]))]])
            } else {
                update = .operators(["$set": .document(BSONDocument(elements: [BSONElement(key: operation == .addField ? fieldPath : fieldPath, value: value)]))])
            }
        }
        let filter = scope.filter(document: document, query: model.spec?.filter ?? [:], field: operation == .addField ? fieldPath : cell.path.dotted)
        isWorking = true
        Task {
            let succeeded = await model.update(filter: filter, update: update, multi: !scope.isOneDocument)
            isWorking = false
            if succeeded { close() } else { problem = model.notice?.text ?? "The change wasn’t made." }
        }
    }
}

private struct FieldOperationView: View {
    @Bindable var state: FieldOperationState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(state.operation.title).font(.db(15, .bold))
            Form {
                LabeledContent("Parent:") {
                    Text(state.parentDescription).font(.code(12)).foregroundStyle(Theme.textSecondary)
                }
                switch state.operation {
                case .addField, .renameField:
                    TextField("Field:", text: $state.name)
                        .font(.code(12))
                default:
                    LabeledContent("Field:") { Text(state.cell.path.dotted).font(.code(12, .semibold)) }
                }
                if state.operation == .editValue || state.operation == .addField {
                    Picker("Type:", selection: $state.type) {
                        ForEach(state.typeChoices, id: \.self) { type in
                            Text(type.displayName).tag(type)
                        }
                    }
                    if state.operation == .editValue {
                        Picker("Change:", selection: $state.forcesValue) {
                            Text("Always change the value").tag(true)
                            Text("Only change the type (convert)").tag(false)
                        }
                        .pickerStyle(.radioGroup)
                        .onChange(of: state.forcesValue) { _, forces in
                            if !forces, !FieldOperationState.convertibleTypes.contains(state.type) { state.type = .string }
                        }
                    }
                    if state.takesValue {
                        TextField(state.operation == .editValue && !state.forcesValue ? "Fallback value:" : "Value:", text: $state.valueText,
                                  prompt: Text(FieldOperationState.example(for: state.type)))
                            .font(.code(12))
                    }
                }
                Picker(state.operation.scopeLabel, selection: $state.scope) {
                    ForEach(FieldScope.choices(for: state.operation)) { scope in
                        Text(scope.title).tag(scope)
                    }
                }
                if state.operation == .editValue && !state.forcesValue {
                    Text("Each document’s value is converted to \(state.type.displayName). Where it can’t be (or there’s none), the fallback value is used.")
                        .font(.db(11)).foregroundStyle(Theme.textSecondary)
                }
                if !state.scope.isOneDocument {
                    Text("This changes every document it applies to at once, and can’t be undone.")
                        .font(.db(11)).foregroundStyle(Theme.warning)
                }
            }
            .formStyle(.columns)
            if let problem = state.problem {
                Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger)
            }
            HStack {
                Spacer()
                if state.isWorking { ProgressView().controlSize(.small) }
                Button("Cancel") { state.close() }
                    .keyboardShortcut(.cancelAction)
                Button(state.operation.actionTitle) { state.apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(state.isWorking)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}
