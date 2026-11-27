import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// The visual query builder, beside a collection tab's results: build the query by dragging fields (with their
/// values) from the table or tree into it, then drag conditions, groups and fields around inside it. Every change is
/// written into the query bar as it's made, and typing in the query bar changes the builder's rows.
struct QueryBuilderPanel: View {
    let model: CollectionTabModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let note = model.builderNote {
                        NoteView(text: note)
                    }
                    SectionCard(title: "Query", isOn: binding(\.isQueryEnabled)) {
                        RootGroupView(model: model)
                    }
                    SectionCard(title: "Projection", isOn: binding(\.isProjectionEnabled)) {
                        ProjectionList(model: model)
                    }
                    SectionCard(title: "Sort", isOn: binding(\.isSortEnabled)) {
                        SortList(model: model)
                    }
                }
                .padding(12)
            }
        }
        .background(Theme.surface)
    }

    private func binding(_ keyPath: WritableKeyPath<QueryBuilder, Bool>) -> Binding<Bool> {
        Binding(get: { model.builder[keyPath: keyPath] }, set: { on in model.editBuilder { $0[keyPath: keyPath] = on } })
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "rectangle.righthalf.inset.filled")
                .foregroundStyle(Theme.accent)
            Text("Visual Query Builder")
                .font(.db(13, .semibold))
                .foregroundStyle(Theme.textPrimary)
            Spacer()
            Button("Clear") { model.editBuilder { $0.clear() } }
                .controlSize(.small)
                .disabled(model.builder.isEmpty)
                .help("Remove every condition, field and sort")
            Button {
                model.run()
            } label: {
                Label("Run", systemImage: "play.fill")
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
            .help("Run Query (⌘↩)")
            IconButton(symbol: "xmark", help: "Hide the Visual Query Builder (⌘B)", size: 22, iconSize: 10) {
                model.showsBuilder = false
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 38)
        .background(Theme.bar)
    }
}

/// A section of the builder (Query, Projection, Sort): a header with its switch, then its rows.
private struct SectionCard<Content: View>: View {
    let title: String
    @Binding var isOn: Bool
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title)
                    .font(.db(11.5, .semibold))
                    .foregroundStyle(Theme.onSelection)
                Spacer()
                Toggle(isOn: $isOn) { EmptyView() }
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .help(isOn ? "Leave the whole \(title.lowercased()) out of the query" : "Put the \(title.lowercased()) back in the query")
                    .accessibilityLabel("Use the \(title.lowercased())")
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(Theme.selection.opacity(0.7))
            content
                .padding(10)
                .opacity(isOn ? 1 : 0.45)
        }
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.canvas))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.divider))
    }
}

private struct NoteView: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
            Text(text)
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.warning.opacity(0.1)))
    }
}

// MARK: - Groups

/// The Query section: the root group's match, its rows, and a place to drop more.
private struct RootGroupView: View {
    let model: CollectionTabModel

    var body: some View {
        let root = model.builder.root
        VStack(alignment: .leading, spacing: 6) {
            MatchPicker(group: root, model: model)
            GroupRows(group: root, model: model)
        }
    }
}

/// A group's match menu, and for an array-element group, the array.
private struct MatchPicker: View {
    let group: ConditionGroup
    let model: CollectionTabModel

    var body: some View {
        HStack(spacing: 6) {
            Picker("Match", selection: Binding(get: { group.match }, set: { match in
                model.editBuilder { $0.setMatch(match, of: group.id) }
            })) {
                ForEach(ConditionGroup.Match.allCases, id: \.self) { match in
                    Text(match.title).tag(match)
                }
            }
            .labelsHidden()
            .fixedSize()
            .help("Match all: every condition must match. Match any: at least one. Match none: no condition may match. Has array element matching: one element of the array matches every condition.")
            if group.match == .arrayElement {
                Text("Array:")
                    .font(.db(12))
                    .foregroundStyle(Theme.textSecondary)
                FieldNameField(field: group.arrayField, placeholder: "array field", suggestions: model.knownArrayFields) { field in
                    model.editBuilder { $0.updateGroup(group.id) { $0.arrayField = field } }
                }
            }
        }
    }
}

/// A group's rows, then its drop zone and "Add AND/OR group".
private struct GroupRows: View {
    let group: ConditionGroup
    let model: CollectionTabModel
    @State private var isTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(group.items.enumerated()), id: \.element.id) { index, item in
                HStack(alignment: .top, spacing: 4) {
                    Text(group.match.label(at: index))
                        .font(.db(10.5, .medium))
                        .foregroundStyle(Theme.textTertiary)
                        .frame(width: 44, alignment: .trailing)
                        .padding(.top, 8)
                    switch item {
                    case .condition(let condition):
                        ConditionRow(condition: condition, inElementGroup: group.match == .arrayElement, model: model)
                            .onDrop(of: [.queryPart], delegate: BuilderDropDelegate(model: model, target: .onto(condition: condition.id,
                                                                                                                   group: group.id, index: index)))
                    case .group(let inner):
                        NestedGroupView(group: inner, model: model)
                            .onDrop(of: [.queryPart], delegate: BuilderDropDelegate(model: model, target: .before(group: group.id, index: index)))
                    }
                }
            }
            HStack(spacing: 8) {
                DropZone(text: "Drag and drop field here or double-click", isTargeted: isTargeted)
                    .onTapGesture(count: 2) { model.addEmptyCondition(to: group.id) }
                    .onDrop(of: [.queryPart], delegate: BuilderDropDelegate(model: model, target: .end(group: group.id), isTargeted: $isTargeted))
                Button("Add AND/OR group") {
                    model.editBuilder { $0.addGroup(.any, to: group.id) }
                }
                .buttonStyle(.link)
                .font(.db(11.5))
                .fixedSize()
            }
        }
    }
}

/// A group inside a group: its handle, match, switch and remove button, then its rows.
private struct NestedGroupView: View {
    let group: ConditionGroup
    let model: CollectionTabModel

    private var tint: Color {
        switch group.match {
        case .all, .arrayElement: Theme.groupAll
        case .any: Theme.groupAny
        case .none: Theme.groupNone
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                DragHandle()
                    .onDrag { QueryPartDrag.item(group.id).itemProvider() }
                MatchPicker(group: group, model: model)
                Spacer(minLength: 0)
                SmallButton(symbol: "plus.square.on.square", help: "Duplicate this group") { model.editBuilder { _ = $0.duplicate(group.id) } }
                SmallButton(symbol: "trash", help: "Remove this group") { model.editBuilder { $0.remove(group.id) } }
                EnableBox(isOn: group.isEnabled, what: "group") { on in
                    model.editBuilder { $0.updateGroup(group.id) { $0.isEnabled = on } }
                }
            }
            GroupRows(group: group, model: model)
                .opacity(group.isEnabled ? 1 : 0.45)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(tint.opacity(0.05))
                .overlay(alignment: .leading) {
                    UnevenRoundedRectangle(topLeadingRadius: 8, bottomLeadingRadius: 8, style: .continuous)
                        .fill(tint.opacity(0.8))
                        .frame(width: 3)
                }
        )
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.divider))
    }
}

// MARK: - Conditions

/// One condition: a handle to drag it, the field, the operator, Duplicate and Remove; under them the value's type, the
/// value, and the switch that leaves it out of the query.
private struct ConditionRow: View {
    let condition: Condition
    let inElementGroup: Bool
    let model: CollectionTabModel

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                DragHandle()
                    .onDrag { QueryPartDrag.item(condition.id).itemProvider() }
                if condition.op != .textSearch {
                    FieldNameField(field: condition.field,
                                   placeholder: inElementGroup ? "<Array Element>" : "field",
                                   suggestions: model.knownFields) { field in
                        model.editBuilder { $0.updateCondition(condition.id) { $0.field = field } }
                    }
                }
                OperatorMenu(condition: condition) { op in
                    model.editBuilder { $0.updateCondition(condition.id) { $0.changeOperator(to: op) } }
                }
                Spacer(minLength: 0)
                SmallButton(symbol: "plus.square.on.square", help: "Duplicate this condition") {
                    model.editBuilder { _ = $0.duplicate(condition.id) }
                }
                SmallButton(symbol: "trash", help: "Remove this condition") { model.editBuilder { $0.remove(condition.id) } }
                EnableBox(isOn: condition.isEnabled, what: "condition") { on in
                    model.editBuilder { $0.updateCondition(condition.id) { $0.isEnabled = on } }
                }
            }
            if condition.op == .custom {
                CustomValueEditor(value: condition.value) { value in
                    model.editBuilder { $0.updateCondition(condition.id) { $0.value = value } }
                }
                .padding(.leading, 19)
            } else if condition.op.takesValue {
                ValueEditor(condition: condition, model: model)
                    .padding(.leading, 19)
            }
        }
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Theme.divider))
        .opacity(condition.isEnabled ? 1 : 0.5)
        .help(ShellSyntax.format(.document(condition.filterDocument)))
    }
}

/// A field: typed, or picked from the fields the results have.
private struct FieldNameField: View {
    let field: String
    var placeholder = "field"
    let suggestions: [String]
    let onChange: (String) -> Void
    @State private var text = ""

    var body: some View {
        HStack(spacing: 2) {
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.code(12, .semibold))
                .foregroundStyle(Theme.onFieldChip)
                .frame(minWidth: 50, maxWidth: 160)
                .fixedSize(horizontal: text.count < 16, vertical: false)
                .onSubmit { onChange(text) }
                .onChange(of: text) { _, value in if value != field { onChange(value) } }
            if !suggestions.isEmpty {
                Menu {
                    ForEach(suggestions, id: \.self) { name in
                        Button(name) {
                            text = name
                            onChange(name)
                        }
                    }
                } label: {
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Choose a field the results have")
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(Theme.fieldChip))
        .onAppear { text = field }
        .onChange(of: field) { _, value in if value != text { text = value } }
        .accessibilityLabel(placeholder == "field" ? "Field" : placeholder)
    }
}

private struct OperatorMenu: View {
    let condition: Condition
    let onChange: (ConditionOperator) -> Void

    var body: some View {
        Menu {
            ForEach(Array(ConditionOperator.menuSections.enumerated()), id: \.offset) { index, section in
                if index > 0 { Divider() }
                ForEach(section, id: \.self) { op in
                    Button {
                        onChange(op)
                    } label: {
                        if op == condition.op { Label(op.title, systemImage: "checkmark") } else { Text(op.title) }
                    }
                }
            }
        } label: {
            Text(condition.op.shortTitle).font(.db(12, .medium))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("\(condition.op.title) (\(condition.op.queryOperator))")
        .accessibilityLabel("Operator: \(condition.op.title)")
    }
}

/// A condition's value: its type (a menu) and the value typed in that type; two values for a range; a list for the
/// list operators; the text for the text operators; the type for "has type".
private struct ValueEditor: View {
    let condition: Condition
    let model: CollectionTabModel
    @State private var text = ""
    @State private var secondText = ""
    @State private var type: BSONType = .string
    @State private var problem: String?
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if condition.op.takesType {
                    Picker("Type", selection: Binding(get: { condition.value.stringValue ?? "string" }, set: { alias in
                        model.editBuilder { $0.updateCondition(condition.id) { $0.value = .string(alias) } }
                    })) {
                        ForEach(BSONType.editableTypes, id: \.self) { type in
                            Text(type.displayName).tag(type.queryAlias)
                        }
                        Divider()
                        Text("Any Number").tag("number")
                    }
                    .labelsHidden()
                    .fixedSize()
                } else if condition.op == .arraySize {
                    field(placeholder: "0", width: 70)
                } else {
                    if condition.op.takesText {
                        typeLabel("Text")
                    } else if condition.op == .matchesRegex {
                        typeLabel("RegEx")
                    } else {
                        TypeMenu(type: $type)
                    }
                    if type == .bool && !condition.op.takesList && !condition.op.takesText && !condition.op.takesRange
                        && condition.op != .matchesRegex {
                        Picker("Value", selection: Binding(get: { condition.value == .bool(true) }, set: { flag in
                            model.editBuilder { $0.updateCondition(condition.id) { $0.value = .bool(flag) } }
                        })) {
                            Text("true").tag(true)
                            Text("false").tag(false)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                    } else if type == .null && !condition.op.takesText && condition.op != .matchesRegex {
                        Text("null").font(.code(12)).foregroundStyle(Theme.textTertiary)
                    } else if condition.op.takesRange {
                        field(placeholder: "from", width: 90)
                        Text("to").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                        TextField("to", text: $secondText)
                            .textFieldStyle(.roundedBorder)
                            .font(.code(12))
                            .frame(width: 90)
                            .onChange(of: secondText) { _, _ in commit() }
                    } else {
                        field(placeholder: placeholder, width: nil)
                    }
                    if condition.op.takesText {
                        Toggle("Ignore case", isOn: Binding(get: { condition.ignoresCase }, set: { on in
                            model.editBuilder { $0.updateCondition(condition.id) { $0.ignoresCase = on } }
                        }))
                        .toggleStyle(.checkbox)
                        .font(.db(11))
                    }
                }
            }
            if let problem {
                Text(problem).font(.db(11)).foregroundStyle(Theme.danger)
            }
        }
        .onAppear {
            load()
            if model.focusConditionID == condition.id {
                isFocused = true
                model.focusConditionID = nil
            }
        }
        .onChange(of: type) { _, _ in commit() }
        .onChange(of: condition.op) { _, _ in load() }
    }

    private func field(placeholder: String, width: CGFloat?) -> some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.roundedBorder)
            .font(.code(12))
            .frame(minWidth: width ?? 110, maxWidth: width ?? .infinity)
            .focused($isFocused)
            .onChange(of: text) { _, _ in commit() }
    }

    private func typeLabel(_ name: String) -> some View {
        Text(name)
            .font(.db(11, .medium))
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(Theme.hover))
    }

    private var placeholder: String {
        if condition.op.takesList { return "values, separated by commas" }
        if condition.op == .matchesRegex { return "pattern" }
        if condition.op == .textSearch { return "words to search for" }
        return "value"
    }

    /// Fills the editor from the condition.
    private func load() {
        let value = condition.value
        if condition.op.takesList, case .array(let elements) = value {
            type = elements.first.map { BSONType.forBuilder($0.type) } ?? .string
            text = elements.map { BuilderValue.text(for: $0) }.joined(separator: ", ")
        } else if condition.op.takesRange, case .array(let bounds) = value {
            type = bounds.first.map { BSONType.forBuilder($0.type) } ?? .int32
            text = bounds.first.map { BuilderValue.text(for: $0) } ?? ""
            secondText = bounds.count > 1 ? BuilderValue.text(for: bounds[1]) : ""
        } else if condition.op == .arraySize {
            text = value.exactInteger.map(String.init) ?? "0"
        } else if condition.op.takesText || condition.op == .matchesRegex {
            type = .string
            text = condition.text
        } else {
            type = BSONType.forBuilder(value.type)
            text = BuilderValue.text(for: value)
        }
    }

    /// Reads the text as the chosen type and puts it in the condition, or says why it can't.
    private func commit() {
        let result: Result<BSONValue, BuilderValue.Problem>
        if condition.op.takesText {
            result = .success(.string(text))
        } else if condition.op == .matchesRegex {
            result = .success(.regex(BSONRegex(pattern: text, options: "")))
        } else if condition.op == .arraySize {
            if let size = Int(text.trimmingCharacters(in: .whitespaces)), size >= 0 {
                result = .success(.integer(size))
            } else {
                result = .failure(BuilderValue.Problem(message: "A whole number, 0 or more."))
            }
        } else if condition.op.takesList {
            result = BuilderValue.parseList(text, as: type)
        } else if condition.op.takesRange {
            switch (BuilderValue.parse(text, as: type), BuilderValue.parse(secondText, as: type)) {
            case let (.success(from), .success(to)): result = .success(.array([from, to]))
            case let (.failure(problem), _), let (_, .failure(problem)): result = .failure(problem)
            }
        } else {
            result = BuilderValue.parse(text, as: type)
        }
        switch result {
        case .success(let value):
            problem = nil
            if value != condition.value {
                model.editBuilder { $0.updateCondition(condition.id) { $0.value = value } }
            }
        case .failure(let failure):
            problem = failure.message
        }
    }
}

/// The value's type, picked from a menu: String, Int32, Int64, Double, Decimal128, Boolean, Date, ObjectId, Null.
private struct TypeMenu: View {
    @Binding var type: BSONType

    var body: some View {
        Menu {
            ForEach(BSONType.editableTypes.filter(\.isScalarForBuilder), id: \.self) { option in
                Button {
                    type = option
                } label: {
                    if option == type { Label(option.displayName, systemImage: "checkmark") } else { Text(option.displayName) }
                }
            }
        } label: {
            Text(type.displayName).font(.db(11, .medium)).foregroundStyle(Theme.valueColor(type))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("The type of the value to compare with")
        .accessibilityLabel("Type: \(type.displayName)")
    }
}

/// A custom row's value: everything after the field name, as shell syntax.
private struct CustomValueEditor: View {
    let value: BSONValue
    let commit: (BSONValue) -> Void
    @State private var text = ""
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            TextField("expression", text: $text, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .font(.code(12))
                .lineLimit(1...5)
                .onChange(of: text) { _, newText in read(newText) }
            Text(problem ?? "Shown as written in the query bar: the builder has no condition for it.")
                .font(.db(10.5))
                .foregroundStyle(problem == nil ? Theme.textTertiary : Theme.danger)
        }
        .onAppear { text = ShellSyntax.format(value) }
    }

    private func read(_ newText: String) {
        switch Result(catching: { () throws(ShellSyntaxError) -> BSONValue in try ShellSyntax.parseValue(newText) }) {
        case .success(let parsed):
            problem = nil
            if parsed != value { commit(parsed) }
        case .failure(let error):
            problem = error.errorDescription
        }
    }
}

extension BSONType {
    /// The types a builder value can be typed as.
    var isScalarForBuilder: Bool {
        switch self {
        case .document, .array, .binary, .regex, .javascript, .timestamp, .minKey, .maxKey: false
        default: true
        }
    }

    /// The type the builder offers for a value of this type (types it can't type fall back to their text as a string).
    static func forBuilder(_ type: BSONType) -> BSONType {
        type.isScalarForBuilder ? type : .string
    }
}

/// Typing values into the builder: text in, a value of the chosen type out.
enum BuilderValue {
    struct Problem: Error {
        var message: String
    }

    /// How a value reads in the builder's text field: strings bare, the rest without constructors (the type menu
    /// already says the type).
    static func text(for value: BSONValue) -> String {
        switch value {
        case .string(let string): string
        case .int32(let int): String(int)
        case .int64(let int): String(int)
        case .double: ShellSyntax.format(value).replacingOccurrences(of: ".0e", with: "e")
        case .decimal128(let decimal): decimal.description
        case .objectId(let id): id.hex
        case .date(let date): date.iso8601String ?? ShellSyntax.format(value)
        case .bool(let flag): flag ? "true" : "false"
        case .null: ""
        default: ShellSyntax.format(value)
        }
    }

    static func parse(_ raw: String, as type: BSONType) -> Result<BSONValue, Problem> {
        let text = raw.trimmingCharacters(in: .whitespaces)
        switch type {
        case .string:
            return .success(.string(raw))
        case .int32:
            guard let value = Int32(text) else { return .failure(Problem(message: "A whole number from −2,147,483,648 to 2,147,483,647.")) }
            return .success(.int32(value))
        case .int64:
            guard let value = Int64(text) else { return .failure(Problem(message: "A whole number (Int64).")) }
            return .success(.int64(value))
        case .double:
            guard let value = Double(text) else { return .failure(Problem(message: "A number, such as 3.5.")) }
            return .success(.double(value))
        case .decimal128:
            guard let value = Decimal128(text) else { return .failure(Problem(message: "A decimal number, such as 19.99.")) }
            return .success(.decimal128(value))
        case .bool:
            switch text.lowercased() {
            case "true": return .success(.bool(true))
            case "false": return .success(.bool(false))
            default: return .failure(Problem(message: "true or false."))
            }
        case .date:
            guard let date = BSONDate(iso8601: text) else {
                return .failure(Problem(message: "A date such as 2026-11-27 or 2026-11-27T14:30:00Z."))
            }
            return .success(.date(date))
        case .objectId:
            guard let id = ObjectId(hex: text) else { return .failure(Problem(message: "24 hexadecimal digits.")) }
            return .success(.objectId(id))
        case .null:
            return .success(.null)
        default:
            guard let value = try? ShellSyntax.parseValue(text) else { return .failure(Problem(message: "A value in shell syntax.")) }
            return .success(value)
        }
    }

    static func parseList(_ text: String, as type: BSONType) -> Result<BSONValue, Problem> {
        var values: [BSONValue] = []
        for part in splitList(text) {
            switch parse(part, as: type) {
            case .success(let value): values.append(value)
            case .failure(let problem): return .failure(problem)
            }
        }
        return .success(.array(values))
    }

    /// "a, b, c" as its parts. Quoted parts keep their commas: "a, "b, c"" is two parts.
    static func splitList(_ text: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var quote: Character?
        for character in text {
            if let open = quote {
                if character == open { quote = nil } else { current.append(character) }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "," {
                parts.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(character)
            }
        }
        let last = current.trimmingCharacters(in: .whitespaces)
        if !last.isEmpty || !parts.isEmpty { parts.append(last) }
        return parts.filter { !$0.isEmpty }
    }
}

extension Condition {
    /// Changes the operator, keeping the value where it still makes sense: one value becomes a one-item list (or both
    /// ends of a range) and back, and text operators keep the text and ignore case by default.
    mutating func changeOperator(to newOperator: ConditionOperator) {
        let oldOperator = op
        op = newOperator
        let single: BSONValue = if case .array(let elements) = value, oldOperator.takesList || oldOperator.takesRange {
            elements.first ?? .null
        } else {
            value
        }
        if newOperator.takesList {
            if !oldOperator.takesList { value = single == .null ? .array([]) : .array([single]) }
        } else if newOperator.takesRange {
            if !oldOperator.takesRange { value = .array([single, single]) }
        } else if newOperator.takesText || newOperator == .matchesRegex {
            if case .string = single {} else { value = .string(single == .null ? "" : (single.stringValue ?? ShellSyntax.format(single))) }
            if newOperator.takesText && !oldOperator.takesText { ignoresCase = true }
        } else {
            value = single
        }
        switch newOperator {
        case .exists: value = .bool(true)
        case .doesNotExist: value = .bool(false)
        case .isNull, .isNotNull: value = .null
        case .hasType, .doesNotHaveType:
            if value.stringValue.map({ BSONType.editableTypes.map(\.queryAlias).contains($0) || $0 == "number" }) != true {
                value = .string(BSONType.forBuilder(single.type) == .null ? "string" : BSONType.forBuilder(single.type).queryAlias)
            }
        case .arraySize: if value.exactInteger == nil { value = .int32(0) }
        default: break
        }
    }
}

// MARK: - Projection and sort

private struct ProjectionList: View {
    let model: CollectionTabModel
    @State private var isTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(model.builder.projection.enumerated()), id: \.element.id) { index, field in
                HStack(spacing: 6) {
                    DragHandle()
                        .onDrag { QueryPartDrag.projection(field.id).itemProvider() }
                    FieldChip(name: field.field)
                    if let custom = field.custom {
                        Text(ShellSyntax.format(custom))
                            .font(.code(11.5))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                            .help("Shown as written in the query bar")
                    } else {
                        Picker("Show", selection: Binding(get: { field.include }, set: { include in
                            model.editBuilder { $0.project(field.field, include: include) }
                        })) {
                            Text("include").tag(true)
                            Text("exclude").tag(false)
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    Spacer(minLength: 0)
                    SmallButton(symbol: "trash", help: "Remove from the projection") {
                        model.editBuilder { $0.projection.removeAll { $0.id == field.id } }
                    }
                    EnableBox(isOn: field.isEnabled, what: "field") { on in
                        model.editBuilder { builder in
                            if let position = builder.projection.firstIndex(where: { $0.id == field.id }) { builder.projection[position].isEnabled = on }
                        }
                    }
                }
                .opacity(field.isEnabled ? 1 : 0.5)
                .onDrop(of: [.queryPart], delegate: BuilderDropDelegate(model: model, target: .projection(index)))
            }
            if model.builder.projectionMixesModes {
                Text("A projection can’t both include and exclude fields, apart from excluding _id.")
                    .font(.db(11)).foregroundStyle(Theme.danger)
            }
            DropZone(text: "Drag and drop fields here or double-click", isTargeted: isTargeted)
                .onTapGesture(count: 2) { model.editBuilder { $0.projection.append(ProjectionField(field: "")) } }
                .onDrop(of: [.queryPart], delegate: BuilderDropDelegate(model: model, target: .projection(nil), isTargeted: $isTargeted))
        }
    }
}

private struct SortList: View {
    let model: CollectionTabModel
    @State private var isTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(model.builder.sort.enumerated()), id: \.element.id) { index, field in
                HStack(spacing: 6) {
                    DragHandle()
                        .onDrag { QueryPartDrag.sort(field.id).itemProvider() }
                    FieldChip(name: field.field)
                    if let custom = field.custom {
                        Text(ShellSyntax.format(custom))
                            .font(.code(11.5))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                            .help("Shown as written in the query bar")
                    } else {
                        Picker("Direction", selection: Binding(get: { field.ascending }, set: { ascending in
                            model.editBuilder { $0.sortBy(field.field, ascending: ascending) }
                        })) {
                            Text("ascending").tag(true)
                            Text("descending").tag(false)
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    Spacer(minLength: 0)
                    SmallButton(symbol: "trash", help: "Remove from the sort") {
                        model.editBuilder { $0.sort.removeAll { $0.id == field.id } }
                    }
                    EnableBox(isOn: field.isEnabled, what: "sort") { on in
                        model.editBuilder { builder in
                            if let position = builder.sort.firstIndex(where: { $0.id == field.id }) { builder.sort[position].isEnabled = on }
                        }
                    }
                }
                .opacity(field.isEnabled ? 1 : 0.5)
                .onDrop(of: [.queryPart], delegate: BuilderDropDelegate(model: model, target: .sort(index)))
            }
            DropZone(text: "Drag and drop fields here or double-click", isTargeted: isTargeted)
                .onTapGesture(count: 2) { model.editBuilder { $0.sort.append(SortField(field: "")) } }
                .onDrop(of: [.queryPart], delegate: BuilderDropDelegate(model: model, target: .sort(nil), isTargeted: $isTargeted))
        }
    }
}

/// A field's name in a chip (an empty one is typed in).
private struct FieldChip: View {
    let name: String

    var body: some View {
        Text(name.isEmpty ? "field" : name)
            .font(.code(12, .semibold))
            .foregroundStyle(name.isEmpty ? Theme.textTertiary : Theme.onFieldChip)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(Theme.fieldChip))
    }
}

// MARK: - Dropping

/// Where something is dropped in the builder.
enum BuilderDropTarget: Equatable {
    /// Before the item at `index` in a group.
    case before(group: UUID, index: Int)
    /// Onto a condition: a field takes its place (keeping the operator); a moved item goes before it.
    case onto(condition: UUID, group: UUID, index: Int)
    /// At the end of a group.
    case end(group: UUID)
    /// In the projection, before the field at an index (nil: at the end).
    case projection(Int?)
    case sort(Int?)
}

private struct BuilderDropDelegate: DropDelegate {
    let model: CollectionTabModel
    let target: BuilderDropTarget
    var isTargeted: Binding<Bool>?

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.queryPart]) }

    func dropEntered(info: DropInfo) { isTargeted?.wrappedValue = true }
    func dropExited(info: DropInfo) { isTargeted?.wrappedValue = false }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted?.wrappedValue = false
        let model = model
        let target = target
        return QueryPartDrag.load(from: info.itemProviders(for: [.queryPart])) { drags in
            model.drop(drags, on: target)
        }
    }
}

/// A dashed place to drop a field, which lights up while something is dragged over it.
private struct DropZone: View {
    let text: String
    let isTargeted: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "plus")
                .font(.system(size: 10, weight: .bold))
            Text(text)
                .lineLimit(1)
        }
        .font(.db(11.5))
        .foregroundStyle(isTargeted ? Theme.accent : Theme.textTertiary)
        .frame(maxWidth: .infinity, minHeight: 30)
        .padding(.horizontal, 6)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(isTargeted ? Theme.dropTarget : Theme.surface))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(isTargeted ? Theme.accent : Theme.textTertiary.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        )
        .contentShape(Rectangle())
        .accessibilityLabel(text)
        .accessibilityAddTraits(.isButton)
    }
}

private struct DragHandle: View {
    var body: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Theme.textTertiary)
            .frame(width: 14, height: 18)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.openHand.push() } else { NSCursor.pop() }
            }
            .help("Drag to move")
            .accessibilityHidden(true)
    }
}

private struct SmallButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11))
                .foregroundStyle(hovering ? Theme.textPrimary : Theme.textTertiary)
                .frame(width: 20, height: 20)
                .background(RoundedRectangle(cornerRadius: 4).fill(hovering ? Theme.hover : .clear))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// The checkbox that leaves a row out of the query without deleting it.
private struct EnableBox: View {
    let isOn: Bool
    let what: String
    let onChange: (Bool) -> Void

    var body: some View {
        Toggle(isOn: Binding(get: { isOn }, set: { onChange($0) })) { EmptyView() }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .help(isOn ? "Leave this \(what) out of the query" : "Put this \(what) back in the query")
            .accessibilityLabel("Use this \(what)")
    }
}
