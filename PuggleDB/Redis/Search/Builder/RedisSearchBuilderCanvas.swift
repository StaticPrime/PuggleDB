import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Groups

extension RedisQueryBuilderGroup.Match {
    /// How the match menu names it.
    var title: String {
        switch self {
        case .all: "All of these (AND)"
        case .any: "Any of these (OR)"
        }
    }

    /// The word before a group's item at `index`.
    func label(at index: Int) -> String {
        switch self {
        case .all: index == 0 ? "Where" : "and"
        case .any: index == 0 ? "Either" : "or"
        }
    }
}

/// The query's clause tree: the root group's match, its items, and a place to drop more.
struct RedisSearchBuilderRoot: View {
    let model: RedisSearchBuilderModel

    var body: some View {
        let root = model.builder.root
        VStack(alignment: .leading, spacing: 6) {
            if root.items.count > 1 {
                RedisSearchMatchPicker(group: root, model: model)
            }
            RedisSearchGroupItems(group: root, model: model)
        }
    }
}

/// A group's match: All (AND) or Any (OR).
private struct RedisSearchMatchPicker: View {
    let group: RedisQueryBuilderGroup
    let model: RedisSearchBuilderModel

    var body: some View {
        Picker("Match", selection: Binding(get: { group.match }, set: { match in
            model.edit("Change Match") { $0.updateGroup(group.id) { $0.match = match } }
        })) {
            ForEach(RedisQueryBuilderGroup.Match.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .labelsHidden()
        .fixedSize()
        .help("All: every clause must match (written with spaces). Any: at least one (written with |).")
    }
}

/// A group's items, then its drop zone.
private struct RedisSearchGroupItems: View {
    let group: RedisQueryBuilderGroup
    let model: RedisSearchBuilderModel
    @State private var isTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(group.items.enumerated()), id: \.element.id) { index, item in
                HStack(alignment: .top, spacing: 4) {
                    Text(group.match.label(at: index))
                        .font(.db(10.5, .medium))
                        .foregroundStyle(Theme.textTertiary)
                        .frame(width: 40, alignment: .trailing)
                        .padding(.top, 8)
                    switch item {
                    case .clause(let clause):
                        RedisSearchClauseRow(clause: clause, model: model)
                    case .group(let inner):
                        RedisSearchNestedGroup(group: inner, model: model)
                    }
                }
            }
            RedisSearchDropZone(text: group.items.isEmpty ? "Drag fields here, or double-click one" : "Drag fields or clauses here", isTargeted: isTargeted)
                .onDrop(of: [.queryPart], delegate: RedisSearchBuilderDropDelegate(model: model, target: { _ in .end(group: group.id) },
                                                                                    hint: { isTargeted = $0 != nil }))
        }
    }
}

/// A group inside a group: its handle, match, Not and Optional, switch and menu, then its items.
private struct RedisSearchNestedGroup: View {
    let group: RedisQueryBuilderGroup
    let model: RedisSearchBuilderModel
    @State private var hint: RedisSearchDropHint?
    @State private var width: CGFloat = 300

    private var tint: Color { group.match == .all ? Theme.groupAll : Theme.groupAny }
    private var isSelected: Bool { model.selection.contains(group.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                RedisSearchDragHandle()
                    .onDrag { QueryPartDrag.item(group.id).itemProvider() }
                RedisSearchMatchPicker(group: group, model: model)
                RedisSearchModifierCapsules(isNegated: group.isNegated, isOptional: group.isOptional, weight: group.weight)
                Spacer(minLength: 0)
                RedisSearchEnableBox(isOn: group.isEnabled, what: "group") { on in
                    model.edit(on ? "Use Group" : "Leave Out Group") { $0.updateGroup(group.id) { $0.isEnabled = on } }
                }
                RedisSearchItemMenu(id: group.id, model: model, isGroup: true)
            }
            RedisSearchGroupItems(group: group, model: model)
                .opacity(group.isEnabled ? 1 : 0.45)
            ForEach(Array(model.problems(for: group.id).enumerated()), id: \.offset) { _, problem in
                RedisSearchProblemLine(problem: problem)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? Theme.selection.opacity(0.55) : tint.opacity(0.05))
                .overlay(alignment: .leading) {
                    UnevenRoundedRectangle(topLeadingRadius: 8, bottomLeadingRadius: 8, style: .continuous)
                        .fill(tint.opacity(0.8))
                        .frame(width: 3)
                }
        )
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(isSelected ? Theme.accent : Theme.divider))
        .overlay(RedisSearchDropHintView(hint: hint))
        .background(GeometryReader { proxy in Color.clear.onAppear { width = proxy.size.width }.onChange(of: proxy.size.width) { _, new in width = new } })
        .contentShape(Rectangle())
        .onTapGesture { model.select(group.id, extending: NSEvent.modifierFlags.contains(.command) || NSEvent.modifierFlags.contains(.shift)) }
        .contextMenu { RedisSearchItemMenuItems(id: group.id, model: model, isGroup: true) }
        .onDrop(of: [.queryPart], delegate: RedisSearchBuilderDropDelegate(model: model, target: { location in
            location.x > width * 0.72 ? .wrap(item: group.id) : .before(item: group.id)
        }, hint: { hint = $0 }, width: { width }))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(group.match == .all ? "Group: all of these" : "Group: any of these")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Clauses

/// One clause: a handle to drag it, its field, what it matches, its modifiers, its switch and its menu; under them
/// the editor for its field's type, and what the checks say about it.
struct RedisSearchClauseRow: View {
    let clause: RedisQueryBuilderClause
    let model: RedisSearchBuilderModel
    @State private var hint: RedisSearchDropHint?
    @State private var width: CGFloat = 300

    private var field: RedisQueryBuilderField? { model.field(named: clause.field) }
    private var isSelected: Bool { model.selection.contains(clause.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                RedisSearchDragHandle()
                    .onDrag { QueryPartDrag.item(clause.id).itemProvider() }
                if let field {
                    RedisFieldTypeBadge(type: field.type, compact: true, short: true)
                }
                RedisSearchFieldMenu(clause: clause, model: model)
                RedisSearchConditionMenu(clause: clause, field: field, model: model)
                RedisSearchModifierCapsules(isNegated: clause.isNegated, isOptional: clause.isOptional, weight: clause.isNegated ? nil : clause.weight)
                Spacer(minLength: 0)
                RedisSearchEnableBox(isOn: clause.isEnabled, what: "clause") { on in
                    model.edit(on ? "Use Clause" : "Leave Out Clause") { $0.updateClause(clause.id) { $0.isEnabled = on } }
                }
                RedisSearchItemMenu(id: clause.id, model: model, isGroup: false)
            }
            RedisSearchConditionEditor(clause: clause, field: field, model: model)
                .padding(.leading, 19)
            ForEach(Array(model.problems(for: clause.id).enumerated()), id: \.offset) { _, problem in
                RedisSearchProblemLine(problem: problem)
                    .padding(.leading, 19)
            }
        }
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(isSelected ? Theme.selection.opacity(0.55) : Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(isSelected ? Theme.accent : Theme.divider))
        .overlay(RedisSearchDropHintView(hint: hint))
        .opacity(clause.isEnabled ? 1 : 0.5)
        .background(GeometryReader { proxy in Color.clear.onAppear { width = proxy.size.width }.onChange(of: proxy.size.width) { _, new in width = new } })
        .contentShape(Rectangle())
        .onTapGesture { model.select(clause.id, extending: NSEvent.modifierFlags.contains(.command) || NSEvent.modifierFlags.contains(.shift)) }
        .contextMenu { RedisSearchItemMenuItems(id: clause.id, model: model, isGroup: false) }
        .onDrop(of: [.queryPart], delegate: RedisSearchBuilderDropDelegate(model: model, target: { location in
            location.x > width * 0.72 ? .wrap(item: clause.id) : .before(item: clause.id)
        }, hint: { hint = $0 }, width: { width }))
        .help(helpText)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Clause on \(clause.field.map { "@" + $0 } ?? "any text field")")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var helpText: String {
        var single = RedisQueryBuilder(index: model.builder.index)
        single.root.items = [.clause(clause)]
        let query = single.query
        return query == "*" ? "Not complete yet: it’s left out of the query until it is." : "Writes \(query)"
    }
}

/// The clause's field: chosen from the index's fields (or any TEXT field, for words in every one).
private struct RedisSearchFieldMenu: View {
    let clause: RedisQueryBuilderClause
    let model: RedisSearchBuilderModel

    var body: some View {
        Menu {
            Button("Any TEXT field") {
                model.edit("Change Field") { $0.updateClause(clause.id) { $0.field = nil; $0.condition = RedisQueryBuilder.defaultCondition(for: nil) } }
            }
            Divider()
            ForEach(model.palette) { section in
                Section(section.type.displayName) {
                    ForEach(section.fields) { field in
                        Button("@" + field.name) {
                            model.edit("Change Field") { builder in
                                builder.updateClause(clause.id) { clause in
                                    let keepsCondition = clause.condition.fieldType == field.type
                                    clause.field = field.name
                                    if !keepsCondition { clause.condition = RedisQueryBuilder.defaultCondition(for: field) }
                                }
                            }
                        }
                    }
                }
            }
        } label: {
            Text(clause.field.map { "@" + $0 } ?? "any text")
                .font(.code(12, .semibold))
                .foregroundStyle(Theme.onFieldChip)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(Theme.fieldChip))
        .help("The field it searches; click to choose another")
        .accessibilityLabel("Field: \(clause.field ?? "any text field")")
    }
}

/// What the clause matches: its type's own condition, or empty or missing values where the field indexes them.
private struct RedisSearchConditionMenu: View {
    let clause: RedisQueryBuilderClause
    let field: RedisQueryBuilderField?
    let model: RedisSearchBuilderModel

    private var choices: [RedisQueryBuilderCondition] {
        guard let field else { return [RedisQueryBuilder.defaultCondition(for: nil)] }
        return RedisQueryBuilder.conditionChoices(for: field)
    }

    var body: some View {
        if choices.count > 1 {
            Menu {
                ForEach(Array(choices.enumerated()), id: \.offset) { _, choice in
                    Button(Self.title(choice)) {
                        guard Self.kind(choice) != Self.kind(clause.condition) else { return }
                        model.edit("Change Condition") { $0.updateClause(clause.id) { $0.condition = choice } }
                    }
                }
            } label: {
                Text(Self.title(clause.condition)).font(.db(11.5, .medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("What it matches")
        } else {
            Text(Self.title(clause.condition))
                .font(.db(11.5, .medium))
                .foregroundStyle(Theme.textSecondary)
        }
    }

    static func title(_ condition: RedisQueryBuilderCondition) -> String {
        switch condition {
        case .text: "contains"
        case .tag: "is"
        case .numeric: "is between"
        case .geo: "is within"
        case .geoShape: "relates to"
        case .vectorRange: "is near"
        case .missing: "is missing"
        case .empty: "is empty"
        }
    }

    static func kind(_ condition: RedisQueryBuilderCondition) -> Int {
        switch condition {
        case .missing: 1
        case .empty: 2
        default: 0
        }
    }
}

/// NOT, OPTIONAL and a weight, as small capsules.
private struct RedisSearchModifierCapsules: View {
    let isNegated: Bool
    let isOptional: Bool
    let weight: Double?

    var body: some View {
        HStack(spacing: 3) {
            if isNegated { capsule("NOT", Theme.danger, "Documents that match are left out (-)") }
            if isOptional && !isNegated { capsule("OPTIONAL", Theme.groupAny, "Adds to the score without being required (~)") }
            if let weight { capsule("×\(RedisArgument.text(weight))", Theme.accentText, "Counts \(RedisArgument.text(weight)) times toward the score") }
        }
    }

    private func capsule(_ text: String, _ color: Color, _ help: String) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.13)))
            .help(help)
    }
}

/// An item's "…" menu.
private struct RedisSearchItemMenu: View {
    let id: UUID
    let model: RedisSearchBuilderModel
    let isGroup: Bool

    var body: some View {
        Menu {
            RedisSearchItemMenuItems(id: id, model: model, isGroup: isGroup)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.textTertiary)
                .frame(width: 18, height: 18)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(isGroup ? "The group’s commands" : "The clause’s commands")
        .accessibilityLabel(isGroup ? "The group’s commands" : "The clause’s commands")
    }
}

/// What can be done to a clause or group, for its menu and its context menu: Not, Optional, weight, Duplicate, Group,
/// Ungroup, Move Up, Move Down and Delete.
struct RedisSearchItemMenuItems: View {
    let id: UUID
    let model: RedisSearchBuilderModel
    let isGroup: Bool

    private func setWeight(_ value: Double?) {
        model.edit("Change Weight") { builder in
            if isGroup { builder.updateGroup(id) { $0.weight = value } } else { builder.updateClause(id) { $0.weight = value } }
        }
    }

    var body: some View {
        let item = model.builder.item(id)
        let isNegated = item?.clause?.isNegated ?? item?.group?.isNegated ?? false
        let isOptional = item?.clause?.isOptional ?? item?.group?.isOptional ?? false
        let weight = item?.clause?.weight ?? item?.group?.weight
        Toggle("Not (Leave Out Matches)", isOn: Binding(get: { isNegated }, set: { on in
            model.edit(on ? "Exclude" : "Include") { builder in
                if isGroup { builder.updateGroup(id) { $0.isNegated = on; if on { $0.isOptional = false } } }
                else { builder.updateClause(id) { $0.isNegated = on; if on { $0.isOptional = false } } }
            }
        }))
        Toggle("Optional (Adds to the Score)", isOn: Binding(get: { isOptional }, set: { on in
            model.edit(on ? "Make Optional" : "Make Required") { builder in
                if isGroup { builder.updateGroup(id) { $0.isOptional = on; if on { $0.isNegated = false } } }
                else { builder.updateClause(id) { $0.isOptional = on; if on { $0.isNegated = false } } }
            }
        }))
        Menu("Weight") {
            ForEach([nil, 0.5, 2, 5, 10] as [Double?], id: \.self) { value in
                Button {
                    setWeight(value)
                } label: {
                    let title = value.map { "×\(RedisArgument.text($0))" } ?? "Normal"
                    if weight == value { Label(title, systemImage: "checkmark") } else { Text(title) }
                }
            }
            Divider()
            Button("Other…") {
                Task {
                    let text = await askForText("Weight", "How much matches count toward the score: 1 is normal, 2 counts twice.",
                                                value: weight.map { RedisArgument.text($0) } ?? "1", action: "Set Weight", over: NSApp.keyWindow)
                    guard let text, let value = Double(text.trimmingCharacters(in: .whitespaces)), value > 0 else { return }
                    setWeight(value == 1 ? nil : value)
                }
            }
        }
        Divider()
        Button("Duplicate") {
            var copy: UUID?
            model.edit("Duplicate") { copy = $0.duplicate(id) }
            if let copy { model.selection = [copy] }
        }
        Button(model.selection.count > 1 && model.selection.contains(id) ? "Group Selected" : "Put in a Group") {
            if !model.selection.contains(id) { model.selection = [id] }
            model.groupSelection()
        }
        if isGroup {
            Button("Ungroup") { model.edit("Ungroup") { $0.ungroup(id) } }
        }
        Divider()
        Button("Move Up") { model.edit("Move Up") { $0.moveUp(id) } }
            .disabled((model.builder.location(of: id)?.index ?? 0) == 0)
        Button("Move Down") { model.edit("Move Down") { $0.moveDown(id) } }
        Divider()
        Button("Delete", role: .destructive) {
            model.edit(isGroup ? "Delete Group" : "Delete Clause") { $0.remove(id) }
            model.selection.remove(id)
        }
    }
}

// MARK: - Condition editors

/// The editor for a clause's condition, by its kind.
private struct RedisSearchConditionEditor: View {
    let clause: RedisQueryBuilderClause
    let field: RedisQueryBuilderField?
    let model: RedisSearchBuilderModel

    var body: some View {
        switch clause.condition {
        case .text(let match): RedisSearchTextEditor(clause: clause, match: match, model: model)
        case .tag(let match): RedisSearchTagEditor(clause: clause, match: match, field: field, model: model)
        case .numeric(let range): RedisSearchRangeEditor(clause: clause, range: range, model: model)
        case .geo(let radius): RedisSearchGeoEditor(clause: clause, radius: radius, model: model)
        case .geoShape(let shape): RedisSearchShapeEditor(clause: clause, shape: shape, model: model)
        case .vectorRange(let range): RedisSearchVectorRangeEditor(clause: clause, range: range, field: field, model: model)
        case .missing:
            Text("Documents without the field (ismissing).").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
        case .empty:
            Text("Documents whose value is empty.").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
        }
    }
}

extension RedisSearchBuilderModel {
    /// Changes a clause's condition.
    func updateCondition(_ id: UUID, _ actionName: String, _ condition: RedisQueryBuilderCondition) {
        edit(actionName) { $0.updateClause(id) { $0.condition = condition } }
    }

    /// Changes a clause's condition.
    func updateCondition(_ id: UUID, _ condition: RedisQueryBuilderCondition) {
        updateCondition(id, "Change Clause", condition)
    }
}

/// TEXT: how the words match, the text, and how many edits a fuzzy match allows.
private struct RedisSearchTextEditor: View {
    let clause: RedisQueryBuilderClause
    let match: RedisQueryBuilderTextMatch
    let model: RedisSearchBuilderModel
    @State private var text = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Picker("Match", selection: Binding(get: { match.mode }, set: { mode in
                var changed = match
                changed.mode = mode
                model.updateCondition(clause.id, "Change Match", .text(changed))
            })) {
                ForEach(RedisQueryBuilderTextMatch.Mode.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .help("Words: every word. Phrase: the words together. Starts with, ends with, contains: parts of words. Fuzzy: words within a few edits. Pattern: * any run of characters, ? one.")
            TextField(placeholder, text: $text)
                .textFieldStyle(.roundedBorder)
                .font(.code(12))
                .focused($isFocused)
                .onChange(of: text) { _, value in
                    guard value != match.text else { return }
                    var changed = match
                    changed.text = value
                    model.updateCondition(clause.id, "Typing", .text(changed))
                }
            if match.mode == .fuzzy {
                Stepper(value: Binding(get: { match.fuzziness }, set: { value in
                    var changed = match
                    changed.fuzziness = value
                    model.updateCondition(clause.id, "Change Edits", .text(changed))
                }), in: 1...3) {
                    Text(match.fuzziness == 1 ? "1 edit" : "\(match.fuzziness) edits").font(.db(11.5))
                }
                .fixedSize()
                .help("How many letters may differ, 1 to 3")
            }
        }
        .onAppear {
            text = match.text
            if model.focusID == clause.id {
                isFocused = true
                model.focusID = nil
            }
        }
        .onChange(of: match.text) { _, value in if !isFocused, value != text { text = value } }
    }

    private var placeholder: String {
        switch match.mode {
        case .words: "words"
        case .phrase: "a phrase"
        case .prefix: "the start of words"
        case .suffix: "the end of words"
        case .contains: "part of words"
        case .fuzzy: "a word"
        case .wildcard: "a pattern, such as bisc?it*"
        }
    }
}

/// TAG: the values as chips (typed, or chosen from the field's values), any or all of them, as prefixes or whole.
private struct RedisSearchTagEditor: View {
    let clause: RedisQueryBuilderClause
    let match: RedisQueryBuilderTagMatch
    let field: RedisQueryBuilderField?
    let model: RedisSearchBuilderModel
    @State private var newValue = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            RedisSearchFlow(spacing: 4) {
                ForEach(Array(match.values.enumerated()), id: \.offset) { index, value in
                    RedisSearchChip(text: value, tint: RedisSearchStyle.color(.tag), background: RedisSearchStyle.color(.tag).opacity(0.13)) {
                        var changed = match
                        changed.values.remove(at: index)
                        model.updateCondition(clause.id, "Remove Value", .tag(changed))
                    }
                }
                TextField("add a value", text: $newValue)
                    .textFieldStyle(.roundedBorder)
                    .font(.code(11.5))
                    .frame(width: 120)
                    .focused($isFocused)
                    .onSubmit { add(newValue) }
                if let field {
                    Menu {
                        let values = model.tagValues[field.name] ?? []
                        if values.isEmpty {
                            Text("Reading the field’s values…")
                        }
                        ForEach(values.filter { !match.values.contains($0) }.prefix(200), id: \.self) { value in
                            Button(value) { add(value) }
                        }
                    } label: {
                        Text("Values").font(.db(11))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .simultaneousGesture(TapGesture().onEnded { model.loadTagValues(for: field.name) })
                    .onAppear { model.loadTagValues(for: field.name) }
                    .help("Choose from the values the field holds (FT.TAGVALS)")
                }
            }
            HStack(spacing: 10) {
                Picker("Match", selection: Binding(get: { match.matchesAll }, set: { all in
                    var changed = match
                    changed.matchesAll = all
                    model.updateCondition(clause.id, "Change Match", .tag(changed))
                })) {
                    Text("Any of them").tag(false)
                    Text("All of them").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .controlSize(.small)
                .disabled(match.nonEmptyValues.count < 2)
                .help("Any: a document with one of the values matches. All: it must have every one.")
                Toggle("As prefixes", isOn: Binding(get: { match.isPrefix }, set: { on in
                    var changed = match
                    changed.isPrefix = on
                    model.updateCondition(clause.id, "Change Match", .tag(changed))
                }))
                .toggleStyle(.checkbox)
                .font(.db(11.5))
                .help("Each value matches the values starting with it (bea*)")
            }
        }
        .onAppear {
            if model.focusID == clause.id {
                isFocused = true
                model.focusID = nil
            }
        }
    }

    private func add(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !match.values.contains(trimmed) else {
            newValue = ""
            return
        }
        var changed = match
        changed.values.append(trimmed)
        model.updateCondition(clause.id, "Add Value", .tag(changed))
        newValue = ""
    }
}

/// NUMERIC: the lowest and highest values, each included or not, blank for no limit (±∞).
private struct RedisSearchRangeEditor: View {
    let clause: RedisQueryBuilderClause
    let range: RedisQueryBuilderRange
    let model: RedisSearchBuilderModel
    @State private var minimum = ""
    @State private var maximum = ""
    @FocusState private var focus: Bool

    var body: some View {
        HStack(spacing: 5) {
            RedisSearchNumberField(placeholder: "−∞", text: $minimum, width: 74) { commit() }
                .focused($focus)
            bound(excludes: range.excludesMinimum) { excludes in
                var changed = range
                changed.excludesMinimum = excludes
                model.updateCondition(clause.id, "Change Range", .numeric(changed))
            }
            Text("@" + (clause.field ?? "value"))
                .font(.code(11.5))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
            bound(excludes: range.excludesMaximum) { excludes in
                var changed = range
                changed.excludesMaximum = excludes
                model.updateCondition(clause.id, "Change Range", .numeric(changed))
            }
            RedisSearchNumberField(placeholder: "+∞", text: $maximum, width: 74) { commit() }
            Spacer(minLength: 0)
        }
        .onAppear {
            load()
            if model.focusID == clause.id {
                focus = true
                model.focusID = nil
            }
        }
        .onChange(of: range) { _, _ in if !focus { load() } }
        .onChange(of: minimum) { _, _ in commit() }
        .onChange(of: maximum) { _, _ in commit() }
    }

    private func bound(excludes: Bool, set: @escaping (Bool) -> Void) -> some View {
        Button {
            set(!excludes)
        } label: {
            Text(excludes ? "<" : "≤").font(.code(12, .semibold)).frame(width: 18)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .help(excludes ? "Not included: click to include the limit" : "Included: click to leave the limit out")
        .accessibilityLabel(excludes ? "Less than" : "Less than or equal to")
    }

    private func load() {
        minimum = range.minimum.map { RedisSearchSyntax.number($0) } ?? ""
        maximum = range.maximum.map { RedisSearchSyntax.number($0) } ?? ""
    }

    private func commit() {
        var changed = range
        changed.minimum = RedisSearchNumberField.value(minimum)
        changed.maximum = RedisSearchNumberField.value(maximum)
        guard changed != range else { return }
        model.updateCondition(clause.id, "Change Range", .numeric(changed))
    }
}

/// GEO: a point and a radius around it.
private struct RedisSearchGeoEditor: View {
    let clause: RedisQueryBuilderClause
    let radius: RedisQueryBuilderGeoRadius
    let model: RedisSearchBuilderModel
    @State private var longitude = ""
    @State private var latitude = ""
    @State private var distance = ""
    @FocusState private var focus: Bool

    var body: some View {
        RedisSearchFlow(spacing: 6) {
            labeled("Longitude") { RedisSearchNumberField(placeholder: "-122.68", text: $longitude, width: 80) { commit() }.focused($focus) }
            labeled("Latitude") { RedisSearchNumberField(placeholder: "45.52", text: $latitude, width: 80) { commit() } }
            labeled("Radius") {
                HStack(spacing: 3) {
                    RedisSearchNumberField(placeholder: "50", text: $distance, width: 60) { commit() }
                    Picker("Unit", selection: Binding(get: { radius.unit }, set: { unit in
                        var changed = radius
                        changed.unit = unit
                        model.updateCondition(clause.id, "Change Unit", .geo(changed))
                    })) {
                        ForEach(RedisGeoUnit.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
        }
        .onAppear {
            load()
            if model.focusID == clause.id {
                focus = true
                model.focusID = nil
            }
        }
        .onChange(of: radius) { _, _ in if !focus { load() } }
        .onChange(of: longitude) { _, _ in commit() }
        .onChange(of: latitude) { _, _ in commit() }
        .onChange(of: distance) { _, _ in commit() }
    }

    private func labeled<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.db(10)).foregroundStyle(Theme.textTertiary)
            content()
        }
    }

    private func load() {
        longitude = radius.longitude.map { RedisSearchSyntax.number($0) } ?? ""
        latitude = radius.latitude.map { RedisSearchSyntax.number($0) } ?? ""
        distance = radius.radius.map { RedisSearchSyntax.number($0) } ?? ""
    }

    private func commit() {
        var changed = radius
        changed.longitude = RedisSearchNumberField.value(longitude)
        changed.latitude = RedisSearchNumberField.value(latitude)
        changed.radius = RedisSearchNumberField.value(distance)
        guard changed != radius else { return }
        model.updateCondition(clause.id, "Change Place", .geo(changed))
    }
}

/// GEOSHAPE: how documents' shapes relate to a shape written as WKT.
private struct RedisSearchShapeEditor: View {
    let clause: RedisQueryBuilderClause
    let shape: RedisQueryBuilderGeoShape
    let model: RedisSearchBuilderModel
    @State private var wkt = ""
    @FocusState private var focus: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Picker("Relation", selection: Binding(get: { shape.relation }, set: { relation in
                var changed = shape
                changed.relation = relation
                model.updateCondition(clause.id, "Change Relation", .geoShape(changed))
            })) {
                Text("Within the shape").tag(RedisQueryBuilderGeoShape.Relation.within)
                Text("Containing the shape").tag(RedisQueryBuilderGeoShape.Relation.contains)
                Text("Intersecting the shape").tag(RedisQueryBuilderGeoShape.Relation.intersects)
                Text("Apart from the shape").tag(RedisQueryBuilderGeoShape.Relation.disjoint)
            }
            .labelsHidden()
            .fixedSize()
            TextField("POLYGON((0 0, 0 1, 1 1, 0 0))", text: $wkt, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .font(.code(11.5))
                .lineLimit(1...4)
                .focused($focus)
                .onChange(of: wkt) { _, value in
                    guard value != shape.wkt else { return }
                    var changed = shape
                    changed.wkt = value
                    model.updateCondition(clause.id, "Typing", .geoShape(changed))
                }
        }
        .onAppear {
            wkt = shape.wkt
            if model.focusID == clause.id {
                focus = true
                model.focusID = nil
            }
        }
        .onChange(of: shape.wkt) { _, value in if !focus, value != wkt { wkt = value } }
    }
}

/// VECTOR (range): documents within a distance of a vector.
private struct RedisSearchVectorRangeEditor: View {
    let clause: RedisQueryBuilderClause
    let range: RedisQueryBuilderVectorRange
    let field: RedisQueryBuilderField?
    let model: RedisSearchBuilderModel
    @State private var radius = ""
    @State private var alias = ""
    @State private var epsilon = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Distance up to").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                RedisSearchNumberField(placeholder: "0.2", text: $radius, width: 70) { commit() }
                Text("as").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                TextField("distance name", text: $alias)
                    .textFieldStyle(.roundedBorder)
                    .font(.code(11.5))
                    .frame(width: 110)
                    .help("The distance's name in results ($YIELD_DISTANCE_AS)")
                if let algorithm = field?.vector?.algorithm, algorithm != .flat {
                    Text("ε").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    RedisSearchNumberField(placeholder: "0.01", text: $epsilon, width: 56) { commit() }
                        .help("How far past the radius to look ($EPSILON)")
                }
            }
            RedisSearchVectorEditor(vector: range.vector, owner: clause.id, field: field, model: model)
        }
        .onAppear(perform: load)
        .onChange(of: radius) { _, _ in commit() }
        .onChange(of: alias) { _, _ in commit() }
        .onChange(of: epsilon) { _, _ in commit() }
    }

    private func load() {
        radius = range.radius.map { RedisSearchSyntax.number($0) } ?? ""
        alias = range.distanceAlias ?? ""
        epsilon = range.epsilon.map { RedisSearchSyntax.number($0) } ?? ""
    }

    private func commit() {
        var changed = range
        changed.radius = RedisSearchNumberField.value(radius)
        changed.distanceAlias = alias.isEmpty ? nil : alias
        changed.epsilon = RedisSearchNumberField.value(epsilon)
        guard changed != range else { return }
        model.updateCondition(clause.id, "Change Vector Range", .vectorRange(changed))
    }
}

// MARK: - Vectors

/// A vector to search with: numbers pasted or typed, a blob pasted (escaped as a command line writes it, or as hex),
/// or taken from another document's field.
struct RedisSearchVectorEditor: View {
    let vector: RedisQueryBuilderVector
    /// The clause it belongs to, or the root's ID for the vector search.
    let owner: UUID
    let field: RedisQueryBuilderField?
    let model: RedisSearchBuilderModel
    @State private var source = Source.numbers
    @State private var text = ""
    @State private var key = ""
    @State private var problem: String?

    enum Source: String, CaseIterable {
        case numbers = "Numbers"
        case blob = "Blob"
        case key = "From a Key"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Picker("Vector", selection: $source) {
                ForEach(Source.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            .help("Where the vector comes from")
            switch source {
            case .numbers, .blob:
                TextField(source == .numbers ? "0.12, 0.5, -0.3, …" : "\"\\x00\\x00\\x80?…\" or hex", text: $text, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(.code(11))
                    .lineLimit(1...4)
                    .onChange(of: text) { _, value in commitText(value) }
            case .key:
                HStack(spacing: 5) {
                    TextField("a document’s key, such as dog:1", text: $key)
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11.5))
                        .onSubmit(fetch)
                    if model.fetchingVector == owner {
                        ProgressView().controlSize(.mini)
                    }
                    Button("Take Vector", action: fetch)
                        .controlSize(.small)
                        .disabled(key.isEmpty || field == nil || model.fetchingVector != nil)
                        .help("Read the document's \(field.map { "@" + $0.name } ?? "vector field") and search with it")
                }
                if let error = model.vectorError, model.fetchingVector == nil {
                    Text(error).font(.db(11)).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 6) {
                Text(summary).font(.db(10.5)).foregroundStyle(problem == nil ? Theme.textTertiary : Theme.danger)
                if case .key(let reference) = vector.source {
                    Text("from \(String(decoding: reference.key, as: UTF8.self))").font(.code(10.5)).foregroundStyle(Theme.textTertiary).lineLimit(1)
                }
            }
        }
        .onAppear(perform: load)
    }

    private var summary: String {
        if let problem { return problem }
        guard let count = vector.count, let bytes = vector.bytes else { return "No vector yet." }
        let expected = field?.vector?.dimensions.map { " of \($0)" } ?? ""
        return "\(count)\(expected) × \(vector.dataType.rawValue) (\(bytes.count.formatted()) bytes)"
    }

    private func load() {
        switch vector.source {
        case .numbers(let numbers):
            source = .numbers
            text = numbers.map { RedisSearchSyntax.number($0) }.joined(separator: ", ")
        case .blob(let data):
            source = .blob
            text = RedisCommandLine.quote(data)
        case .key(let reference):
            source = .key
            key = String(decoding: reference.key, as: UTF8.self)
        }
    }

    private func commitText(_ value: String) {
        var changed = vector
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch source {
        case .numbers:
            guard !trimmed.isEmpty else {
                problem = nil
                changed.source = .numbers([])
                break
            }
            guard let numbers = RedisQueryBuilderVectorEncoding.numbers(in: trimmed) else {
                problem = "Numbers separated by commas or spaces, perhaps in brackets."
                return
            }
            problem = nil
            changed.source = .numbers(numbers)
        case .blob:
            guard !trimmed.isEmpty else {
                problem = nil
                changed.source = .blob(Data())
                break
            }
            guard let data = Self.blob(trimmed) else {
                problem = "Paste the blob in double quotes with \\x escapes, or as hex digits."
                return
            }
            problem = nil
            changed.source = .blob(data)
        case .key:
            return
        }
        guard changed != vector else { return }
        model.setVector(changed, for: owner)
    }

    private func fetch() {
        guard let field else { return }
        model.fetchVector(key: key, for: owner, fieldName: field.name)
    }

    /// Bytes from pasted text: a quoted string with escapes (as a command line writes it), or hex digits.
    static func blob(_ text: String) -> Data? {
        if text.hasPrefix("\"") || text.hasPrefix("'"), let arguments = try? RedisCommandLine.split(text), arguments.count == 1 {
            return arguments[0]
        }
        let digits = text.replacingOccurrences(of: "0x", with: "").filter { !$0.isWhitespace }
        guard !digits.isEmpty, digits.count.isMultiple(of: 2), digits.allSatisfy(\.isHexDigit) else { return nil }
        var data = Data()
        var index = digits.startIndex
        while index < digits.endIndex {
            let next = digits.index(index, offsetBy: 2)
            guard let byte = UInt8(digits[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }
}

/// The vector search (KNN): the k documents nearest to a vector, among those the clauses let through.
struct RedisSearchVectorSearchCard: View {
    let search: RedisQueryBuilderVectorSearch
    let model: RedisSearchBuilderModel
    @State private var k = ""
    @State private var alias = ""
    @State private var efRuntime = ""

    private var field: RedisQueryBuilderField? { model.field(named: search.field) }
    private var vectorFields: [RedisQueryBuilderField] { model.fields.filter { $0.type == .vector } }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "point.3.connected.trianglepath.dotted").foregroundStyle(RedisSearchStyle.color(.vector)).accessibilityHidden(true)
                Text("Nearest").font(.db(11.5, .semibold))
                RedisSearchNumberField(placeholder: "10", text: $k, width: 46) { commit() }
                    .help("How many neighbors (K)")
                Text("by").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                Menu {
                    ForEach(vectorFields) { field in
                        Button("@" + field.name) { model.edit("Change Vector Field") { $0.setVectorSearch(field: field) } }
                    }
                } label: {
                    Text("@" + search.field).font(.code(12, .semibold)).foregroundStyle(Theme.onFieldChip)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Theme.fieldChip))
                Spacer(minLength: 0)
                RedisSearchEnableBox(isOn: search.isEnabled, what: "vector search") { on in
                    model.edit(on ? "Use Vector Search" : "Leave Out Vector Search") { $0.vectorSearch?.isEnabled = on }
                }
                Button {
                    model.edit("Remove Vector Search") { $0.vectorSearch = nil }
                } label: {
                    Image(systemName: "trash").font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.textTertiary)
                .help("Remove the vector search")
                .accessibilityLabel("Remove the vector search")
            }
            HStack(spacing: 6) {
                Text("Distance as").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                TextField(search.scoreName, text: $alias)
                    .textFieldStyle(.roundedBorder)
                    .font(.code(11.5))
                    .frame(width: 120)
                    .help("The distance's name in results, for RETURN and SORTBY (AS)")
                if field?.vector?.algorithm == .hnsw {
                    Text("EF_RUNTIME").font(.code(10.5)).foregroundStyle(Theme.textSecondary)
                    RedisSearchNumberField(placeholder: "10", text: $efRuntime, width: 50) { commit() }
                        .help("How many candidates the search considers")
                }
            }
            RedisSearchVectorEditor(vector: search.vector, owner: model.builder.root.id, field: field, model: model)
            Text("The clauses below filter the documents first; then the nearest ones come back, sorted by distance.")
                .font(.db(10.5))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Array(model.problems.filter { $0.itemID == model.builder.root.id || ($0.itemID == nil && $0.message.contains("vector")) }.enumerated()),
                    id: \.offset) { _, problem in
                RedisSearchProblemLine(problem: problem)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(RedisSearchStyle.color(.vector).opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(RedisSearchStyle.color(.vector).opacity(0.35)))
        .opacity(search.isEnabled ? 1 : 0.5)
        .onAppear(perform: load)
        .onChange(of: search) { _, _ in load() }
        .onChange(of: k) { _, _ in commit() }
        .onChange(of: alias) { _, _ in commit() }
        .onChange(of: efRuntime) { _, _ in commit() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Vector search")
    }

    private func load() {
        if Int(k) != search.k { k = String(search.k) }
        if alias != (search.scoreAlias ?? "") { alias = search.scoreAlias ?? "" }
        if Int(efRuntime) != search.efRuntime { efRuntime = search.efRuntime.map(String.init) ?? "" }
    }

    private func commit() {
        guard var changed = model.builder.vectorSearch else { return }
        changed.k = Int(k) ?? changed.k
        changed.scoreAlias = alias.isEmpty ? nil : alias
        changed.efRuntime = Int(efRuntime)
        guard changed != model.builder.vectorSearch else { return }
        model.edit("Change Vector Search") { $0.vectorSearch = changed }
    }
}

// MARK: - Small parts

/// A text field for a number; blank is no number.
struct RedisSearchNumberField: View {
    let placeholder: String
    @Binding var text: String
    var width: CGFloat = 70
    var commit: () -> Void = {}

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.roundedBorder)
            .font(.code(11.5))
            .frame(width: width)
            .onSubmit(commit)
            .foregroundStyle(text.isEmpty || Self.value(text) != nil ? Theme.textPrimary : Theme.danger)
    }

    /// The number in a field's text: `inf` and `-inf` too; nil when blank or not a number.
    static func value(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        switch trimmed.lowercased() {
        case "inf", "+inf", "∞", "+∞": return .infinity
        case "-inf", "−inf", "-∞", "−∞": return -.infinity
        default: return Double(trimmed.replacingOccurrences(of: "−", with: "-"))
        }
    }
}

/// A problem the checks found, as a line.
struct RedisSearchProblemLine: View {
    let problem: RedisQueryBuilderProblem

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: symbol).font(.system(size: 10)).foregroundStyle(color).accessibilityHidden(true)
            Text(problem.message)
                .font(.db(11))
                .foregroundStyle(problem.severity == .note ? Theme.textSecondary : color)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var symbol: String {
        switch problem.severity {
        case .error: "xmark.octagon.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .note: "info.circle"
        }
    }

    private var color: Color {
        switch problem.severity {
        case .error: Theme.danger
        case .warning: Theme.warning
        case .note: Theme.textTertiary
        }
    }
}

/// The handle a clause, group or step is dragged by.
struct RedisSearchDragHandle: View {
    var body: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Theme.textTertiary)
            .frame(width: 14, height: 18)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.openHand.push() } else { NSCursor.pop() }
            }
            .help("Drag to move, or onto another clause’s right edge to group them")
            .accessibilityHidden(true)
    }
}

/// The checkbox that leaves an item out of the query without deleting it.
struct RedisSearchEnableBox: View {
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

/// A dashed place to drop fields and clauses, lit while something is dragged over it.
struct RedisSearchDropZone: View {
    let text: String
    let isTargeted: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "plus").font(.system(size: 10, weight: .bold))
            Text(text).lineLimit(1)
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
    }
}

// MARK: - Dropping

/// Where something dragged over a clause would go: before it, or into a group with it.
enum RedisSearchDropHint: Equatable {
    case before
    case wrap
}

/// A line over the item (for "before") or a lit right edge (for "into a group with it").
struct RedisSearchDropHintView: View {
    let hint: RedisSearchDropHint?

    var body: some View {
        GeometryReader { proxy in
            switch hint {
            case .before?:
                Rectangle().fill(Theme.accent).frame(height: 2.5).offset(y: -4)
            case .wrap?:
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Theme.dropTarget)
                    .overlay(alignment: .trailing) {
                        Label("Group", systemImage: "rectangle.stack.badge.plus")
                            .font(.db(10.5, .semibold))
                            .foregroundStyle(Theme.accentText)
                            .padding(.trailing, 6)
                    }
                    .frame(width: proxy.size.width * 0.32)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            case nil:
                EmptyView()
            }
        }
        .allowsHitTesting(false)
    }
}

/// Drops on the builder's canvas: fields from the palette (or other windows), and its own clauses and groups.
struct RedisSearchBuilderDropDelegate: DropDelegate {
    let model: RedisSearchBuilderModel
    /// Where a drop at a point goes.
    let target: (CGPoint) -> RedisSearchBuilderModel.DropTarget
    var hint: (RedisSearchDropHint?) -> Void = { _ in }
    var width: () -> CGFloat = { 0 }

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.queryPart]) }

    func dropEntered(info: DropInfo) { show(info) }
    func dropExited(info: DropInfo) { hint(nil) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        show(info)
        return DropProposal(operation: .move)
    }

    private func show(_ info: DropInfo) {
        switch target(info.location) {
        case .wrap: hint(.wrap)
        case .before: hint(.before)
        case .end: hint(.before)
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        hint(nil)
        let destination = target(info.location)
        let model = model
        return QueryPartDrag.load(from: info.itemProviders(for: [.queryPart])) { parts in
            model.drop(parts, on: destination)
        }
    }
}
