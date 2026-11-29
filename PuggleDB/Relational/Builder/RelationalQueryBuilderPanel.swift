import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// What the visual query builder works on: a table tab’s builder, its columns, and the kind’s SQL and values. Every
/// SQL kind’s table model conforms.
@MainActor
protocol RelationalQueryBuilderHost: AnyObject {
    var builder: RelationalQueryBuilder { get }
    /// Changes the builder and writes its WHERE and ORDER BY into the filter bar at once.
    func editBuilder(_ change: (inout RelationalQueryBuilder) -> Void)
    /// Why the builder couldn’t follow the filter bar just now, or nil.
    var builderNote: String? { get }
    var showsBuilder: Bool { get set }
    /// The condition whose value field takes the keyboard when it appears: one just dropped in.
    var focusConditionID: UUID? { get set }
    /// Clear: empties the WHERE, the ORDER BY and the builder.
    func clearFilter()
    /// Runs the query from the first page.
    func run()
    /// Adds an empty condition to a group, ready to have its column chosen.
    func addEmptyCondition(to groupID: UUID)
    /// Something dropped on the builder: columns, or the builder’s own items being moved.
    func drop(_ parts: [RelationalBuilderPart], on target: RelationalBuilderDropTarget)
    /// The table’s columns and their types, in order, for the column menus.
    var builderColumns: [RelationalBuilderColumn] { get }
    /// The columns’ types by name, for writing conditions and fitting value fields to them.
    var builderTypes: [String: RelationalColumnType] { get }
    /// The kind’s SQL: the operators it offers, and each condition’s SQL.
    var builderDialect: any RelationalQueryWriting { get }
    /// The kind’s values, for checking what’s typed.
    var builderValues: any RelationalValueSemantics { get }
    /// The rows stay editable when only some columns are shown, because the key columns come along.
    var builderAddsKeyColumns: Bool { get }
}

/// A table’s column as the builder’s menus list it.
struct RelationalBuilderColumn: Hashable {
    var name: String
    var type: RelationalColumnType
}

/// The visual query builder beside a table tab’s rows: conditions in AND, OR and NOT groups that write the WHERE,
/// columns to sort by that write the ORDER BY, and the columns to show. Columns are dragged in from the grid’s headers
/// and cells (a cell brings its value) and from the explorer; conditions, groups and sorts are dragged around inside
/// it. Every change is written into the filter bar as it’s made, and typing in the filter bar changes the builder. The
/// operators are those the kind’s dialect offers.
struct RelationalQueryBuilderPanel: View {
    let model: any RelationalQueryBuilderHost

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let note = model.builderNote {
                        NoteView(text: note)
                    }
                    SectionCard(title: "Where", isOn: binding(\.isWhereEnabled)) {
                        RootGroupView(model: model)
                    }
                    SectionCard(title: "Order By", isOn: binding(\.isSortEnabled)) {
                        SortList(model: model)
                    }
                    SectionCard(title: "Columns", isOn: nil) {
                        ColumnList(model: model)
                    }
                }
                .padding(12)
            }
        }
        .background(Theme.surface)
    }

    private func binding(_ keyPath: WritableKeyPath<RelationalQueryBuilder, Bool>) -> Binding<Bool> {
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
            Button("Clear") { model.clearFilter() }
                .controlSize(.small)
                .disabled(model.builder.isEmpty)
                .help("Remove every condition, sort and column")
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

/// A section of the builder (Where, Order By, Columns): a header with its switch, then its rows.
private struct SectionCard<Content: View>: View {
    let title: String
    let isOn: Binding<Bool>?
    @ViewBuilder let content: Content

    private var on: Bool { isOn?.wrappedValue ?? true }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title)
                    .font(.db(11.5, .semibold))
                    .foregroundStyle(Theme.onSelection)
                Spacer()
                if let isOn {
                    Toggle(isOn: isOn) { EmptyView() }
                        .toggleStyle(.checkbox)
                        .labelsHidden()
                        .help(on ? "Leave the whole \(title.uppercased()) out of the query" : "Put the \(title.uppercased()) back in the query")
                        .accessibilityLabel("Use the \(title.uppercased())")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(Theme.selection.opacity(0.7))
            content
                .padding(10)
                .opacity(on ? 1 : 0.45)
        }
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.canvas))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.divider))
    }
}

/// Why the builder couldn’t follow the filter bar, in a warning box.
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

extension RelationalConditionGroup.Match {
    /// How the match menu names it.
    var title: String {
        switch self {
        case .all: "Match all (AND)"
        case .any: "Match any (OR)"
        case .none: "Match none (NOT … OR …)"
        }
    }

    /// The word before a group’s row at `index`.
    func label(at index: Int) -> String {
        switch self {
        case .all: index == 0 ? "Where" : "And"
        case .any: index == 0 ? "Either" : "Or"
        case .none: index == 0 ? "Neither" : "Nor"
        }
    }
}

/// The Where section: the root group’s match, its rows, and a place to drop more.
private struct RootGroupView: View {
    let model: any RelationalQueryBuilderHost

    var body: some View {
        let root = model.builder.root
        VStack(alignment: .leading, spacing: 6) {
            MatchPicker(group: root, model: model)
            GroupRows(group: root, model: model)
        }
    }
}

/// How a group’s rows combine: all, any or none of them.
private struct MatchPicker: View {
    let group: RelationalConditionGroup
    let model: any RelationalQueryBuilderHost

    var body: some View {
        Picker("Match", selection: Binding(get: { group.match }, set: { match in
            model.editBuilder { $0.updateGroup(group.id) { $0.match = match } }
        })) {
            ForEach(RelationalConditionGroup.Match.allCases, id: \.self) { match in
                Text(match.title).tag(match)
            }
        }
        .labelsHidden()
        .fixedSize()
        .help("Match all: every condition must hold (AND). Match any: at least one (OR). Match none: no condition may hold (NOT).")
    }
}

/// A group’s rows, then its drop zone and “Add AND/OR group”.
private struct GroupRows: View {
    let group: RelationalConditionGroup
    let model: any RelationalQueryBuilderHost
    @State private var isTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(group.items.enumerated()), id: \.element.id) { index, item in
                HStack(alignment: .top, spacing: 4) {
                    Text(group.match.label(at: index))
                        .font(.db(10.5, .medium))
                        .foregroundStyle(Theme.textTertiary)
                        .frame(width: 46, alignment: .trailing)
                        .padding(.top, 8)
                    switch item {
                    case .condition(let condition):
                        ConditionRow(condition: condition, model: model)
                            .onDrop(of: [.queryPart], delegate: BuilderDropDelegate(model: model, target: .onto(condition: condition.id, group: group.id,
                                                                                                                   index: index)))
                    case .group(let inner):
                        NestedGroupView(group: inner, model: model)
                            .onDrop(of: [.queryPart], delegate: BuilderDropDelegate(model: model, target: .before(group: group.id, index: index)))
                    }
                }
            }
            HStack(spacing: 8) {
                DropZone(text: "Drag a column or a cell here, or double-click", isTargeted: isTargeted)
                    .onTapGesture(count: 2) { model.addEmptyCondition(to: group.id) }
                    .onDrop(of: [.queryPart], delegate: BuilderDropDelegate(model: model, target: .end(group: group.id), isTargeted: $isTargeted))
                Button("Add AND/OR group") {
                    model.editBuilder { $0.addGroup(group.match == .any ? .all : .any, to: group.id) }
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
    let group: RelationalConditionGroup
    let model: any RelationalQueryBuilderHost

    private var tint: Color {
        switch group.match {
        case .all: Theme.groupAll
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

/// One condition: a handle to drag it, the column, the operator, Duplicate and Remove; under them the value (or
/// values) in a field fit for the column’s type, and the switch that leaves it out of the WHERE.
private struct ConditionRow: View {
    let condition: RelationalCondition
    let model: any RelationalQueryBuilderHost

    private var type: RelationalColumnType? { model.builderTypes[condition.column] }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                DragHandle()
                    .onDrag { QueryPartDrag.item(condition.id).itemProvider() }
                if condition.op != .custom {
                    ColumnField(column: condition.column, model: model) { column in
                        model.editBuilder { $0.updateCondition(condition.id) { $0.column = column } }
                    }
                }
                OperatorMenu(condition: condition, type: type, offered: model.builderDialect.conditionOperators) { op in
                    model.editBuilder { builder in
                        let types = model.builderTypes
                        let dialect = model.builderDialect
                        builder.updateCondition(condition.id) { $0.change(to: op, types: types, using: dialect) }
                    }
                }
                Spacer(minLength: 0)
                SmallButton(symbol: "plus.square.on.square", help: "Duplicate this condition") {
                    model.editBuilder { builder in
                        guard let location = builder.location(of: condition.id) else { return }
                        var copy = condition
                        copy.id = UUID()
                        builder.add(copy, to: location.group, at: location.index + 1)
                    }
                }
                SmallButton(symbol: "trash", help: "Remove this condition") { model.editBuilder { $0.remove(condition.id) } }
                EnableBox(isOn: condition.isEnabled, what: "condition") { on in
                    model.editBuilder { $0.updateCondition(condition.id) { $0.isEnabled = on } }
                }
            }
            if condition.op == .custom {
                CustomSQLEditor(sql: condition.values.first ?? "") { sql in
                    model.editBuilder { $0.updateCondition(condition.id) { $0.values = [sql] } }
                }
                .padding(.leading, 19)
            } else if condition.op.valueCount != 0 {
                ValueEditor(condition: condition, type: type, model: model)
                    .padding(.leading, 19)
            }
        }
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Theme.divider))
        .opacity(condition.isEnabled ? 1 : 0.5)
        .help(condition.sql(types: model.builderTypes, using: model.builderDialect).map { "WHERE " + $0 } ?? "Not complete yet: it’s left out of the WHERE until it is.")
    }
}

/// A column: chosen from the table’s columns, or typed.
private struct ColumnField: View {
    let column: String
    let model: any RelationalQueryBuilderHost
    let onChange: (String) -> Void
    @State private var text = ""

    private var columns: [RelationalBuilderColumn] { model.builderColumns }

    var body: some View {
        HStack(spacing: 2) {
            TextField("column", text: $text)
                .textFieldStyle(.plain)
                .font(.code(12, .semibold))
                .foregroundStyle(Theme.onFieldChip)
                .frame(minWidth: 50, maxWidth: 160)
                .fixedSize(horizontal: text.count < 16, vertical: false)
                .onSubmit { onChange(text) }
                .onChange(of: text) { _, value in if value != column { onChange(value) } }
            if !columns.isEmpty {
                Menu {
                    ForEach(columns, id: \.name) { info in
                        Button {
                            text = info.name
                            onChange(info.name)
                        } label: {
                            Text(info.name + "  " + info.type.name)
                        }
                    }
                } label: {
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Choose one of the table’s columns")
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(Theme.fieldChip))
        .onAppear { text = column }
        .onChange(of: column) { _, value in if value != text { text = value } }
        .accessibilityLabel("Column")
    }
}

/// The operator of a condition, chosen from those that suit its column and that the kind writes.
private struct OperatorMenu: View {
    let condition: RelationalCondition
    let type: RelationalColumnType?
    /// The operators the kind writes.
    let offered: [RelationalConditionOperator]
    let onChange: (RelationalConditionOperator) -> Void

    var body: some View {
        Menu {
            ForEach(Array(RelationalConditionOperator.sections(for: type, offered: offered).enumerated()), id: \.offset) { index, section in
                if index > 0 { Divider() }
                ForEach(section, id: \.self) { op in
                    Button {
                        onChange(op)
                    } label: {
                        if op == condition.op { Label(op.title, systemImage: "checkmark") } else { Text(op.title) }
                    }
                }
            }
            Divider()
            Button {
                onChange(.custom)
            } label: {
                if condition.op == .custom { Label(RelationalConditionOperator.custom.title, systemImage: "checkmark") } else { Text(RelationalConditionOperator.custom.title) }
            }
        } label: {
            Text(condition.op.shortTitle).font(.db(12, .medium))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(condition.op.title)
        .accessibilityLabel("Operator: \(condition.op.title)")
    }
}

/// A condition’s value, in a field fit for the column’s type: true or false for a boolean, a menu of an enum’s
/// labels, two values for BETWEEN, a list for IN, text checked as the column’s type otherwise. “SQL” makes the value
/// an expression written as it is (`now() - interval '7 days'`).
private struct ValueEditor: View {
    let condition: RelationalCondition
    let type: RelationalColumnType?
    let model: any RelationalQueryBuilderHost
    @State private var text = ""
    @State private var secondText = ""
    @FocusState private var isFocused: Bool

    /// Whether the value is checked as the column’s type (comparisons, not patterns).
    private var checksType: Bool {
        guard !condition.valuesAreExpressions, type != nil else { return false }
        switch condition.op {
        case .equals, .notEquals, .less, .lessOrEqual, .greater, .greaterOrEqual, .isIn, .notIn, .between, .notBetween: return true
        default: return false
        }
    }

    private var problem: String? {
        guard checksType, let type else { return nil }
        let values: [String] = switch condition.op.valueCount {
        case nil: BuilderValue.splitList(text)
        case 2?: [text, secondText]
        default: [text]
        }
        for value in values where !value.isEmpty {
            if let problem = model.builderValues.problem(with: value, for: type) { return problem }
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if !condition.valuesAreExpressions, type?.category == .boolean, condition.op.valueCount == 1 {
                    Picker("Value", selection: Binding(get: { condition.values.first?.lowercased() != "false" }, set: { flag in
                        model.editBuilder { $0.updateCondition(condition.id) { $0.values = [flag ? "true" : "false"] } }
                    })) {
                        Text("true").tag(true)
                        Text("false").tag(false)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                } else if !condition.valuesAreExpressions, let labels = type?.enumLabels, !labels.isEmpty, condition.op.valueCount == 1 {
                    Picker("Value", selection: Binding(get: { condition.values.first ?? "" }, set: { label in
                        model.editBuilder { $0.updateCondition(condition.id) { $0.values = [label] } }
                    })) {
                        if !labels.contains(condition.values.first ?? "") {
                            Text(condition.values.first.map { $0.isEmpty ? "Choose…" : $0 } ?? "Choose…").tag(condition.values.first ?? "")
                        }
                        ForEach(labels, id: \.self) { label in Text(label).tag(label) }
                    }
                    .labelsHidden()
                    .fixedSize()
                } else if condition.op.valueCount == 2 {
                    field(placeholder: placeholder, width: 110)
                    Text("and").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    TextField(placeholder, text: $secondText)
                        .textFieldStyle(.roundedBorder)
                        .font(.code(12))
                        .frame(width: 110)
                        .onChange(of: secondText) { _, _ in commit() }
                } else {
                    field(placeholder: condition.op.valueCount == nil ? "values, separated by commas" : placeholder, width: nil)
                }
                Toggle(isOn: Binding(get: { condition.valuesAreExpressions }, set: { on in
                    model.editBuilder { $0.updateCondition(condition.id) { $0.valuesAreExpressions = on } }
                })) {
                    Text("SQL").font(.code(10.5, .semibold))
                }
                .toggleStyle(.button)
                .controlSize(.mini)
                .help(condition.valuesAreExpressions ? "The value is SQL, written as it is: click to make it a value again"
                      : "Write the value as SQL instead, such as now() - interval '7 days'")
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
        .onChange(of: condition.op) { _, _ in load() }
        .onChange(of: condition.values) { _, _ in if !isFocused { load() } }
    }

    private var placeholder: String {
        if condition.valuesAreExpressions { return "SQL, such as now()" }
        switch condition.op {
        case .like, .notLike, .iLike, .notILike: return "pattern: % any text, _ one character"
        case .matchesRegex, .matchesRegexIgnoringCase: return "regular expression"
        case .contains, .startsWith, .endsWith: return "text"
        case .containsValue: return type?.category == .array ? "element" : #"{"key": "value"}"#
        case .hasKey: return "key"
        default: break
        }
        return switch type?.category {
        case .integer?: "42"
        case .decimal?, .floatingPoint?, .money?: "19.99"
        case .date?: "2026-11-28"
        case .timestamp?, .timestampWithTimeZone?: "2026-11-28 14:30"
        case .time?: "14:30"
        case .interval?: "1 day"
        case .uuid?: "UUID"
        case .json?: #"{"key": "value"}"#
        case .network?: "192.0.2.1"
        default: "value"
        }
    }

    private func field(placeholder: String, width: CGFloat?) -> some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.roundedBorder)
            .font(.code(12))
            .frame(minWidth: width ?? 120, maxWidth: width ?? .infinity)
            .focused($isFocused)
            .onChange(of: text) { _, _ in commit() }
    }

    /// Fills the fields from the condition.
    private func load() {
        switch condition.op.valueCount {
        case nil:
            text = condition.values.map { $0.contains(",") ? "\"" + $0 + "\"" : $0 }.joined(separator: ", ")
        case 2?:
            text = condition.values.first ?? ""
            secondText = condition.values.count > 1 ? condition.values[1] : ""
        default:
            text = condition.values.first ?? ""
        }
    }

    /// Puts the fields’ text in the condition.
    private func commit() {
        let values: [String] = switch condition.op.valueCount {
        case nil: BuilderValue.splitList(text)
        case 2?: [text, secondText]
        default: [text]
        }
        if values != condition.values {
            model.editBuilder { $0.updateCondition(condition.id) { $0.values = values } }
        }
    }
}

/// A custom row’s SQL: a condition the builder shows as written in the filter bar.
private struct CustomSQLEditor: View {
    let sql: String
    let commit: (String) -> Void
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            TextField("SQL condition", text: $text, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .font(.code(12))
                .lineLimit(1...5)
                .onChange(of: text) { _, newText in if newText != sql { commit(newText) } }
            Text("SQL, as written in the filter bar: the builder has no row of its own for it.")
                .font(.db(10.5))
                .foregroundStyle(Theme.textTertiary)
        }
        .onAppear { text = sql }
        .onChange(of: sql) { _, value in if value != text { text = value } }
    }
}

extension RelationalConditionOperator {
    /// How the operator menu writes it.
    var title: String {
        switch self {
        case .equals: "equals (=)"
        case .notEquals: "doesn’t equal (<>)"
        case .less: "is less than (<)"
        case .lessOrEqual: "is at most (<=)"
        case .greater: "is greater than (>)"
        case .greaterOrEqual: "is at least (>=)"
        case .like: "is like (LIKE)"
        case .notLike: "isn’t like (NOT LIKE)"
        case .iLike: "is like, ignoring case (ILIKE)"
        case .notILike: "isn’t like, ignoring case (NOT ILIKE)"
        case .contains: "contains"
        case .startsWith: "starts with"
        case .endsWith: "ends with"
        case .matchesRegex: "matches regex (~)"
        case .matchesRegexIgnoringCase: "matches regex, ignoring case (~*)"
        case .isIn: "is one of (IN)"
        case .notIn: "isn’t one of (NOT IN)"
        case .between: "is between (BETWEEN)"
        case .notBetween: "isn’t between (NOT BETWEEN)"
        case .isNull: "is NULL"
        case .isNotNull: "isn’t NULL"
        case .isTrue: "is true"
        case .isFalse: "is false"
        case .containsValue: "contains (@>)"
        case .hasKey: "has key (?)"
        case .custom: "SQL (as written)"
        }
    }

    /// The operator button’s short form.
    var shortTitle: String {
        switch self {
        case .equals: "="
        case .notEquals: "≠"
        case .less: "<"
        case .lessOrEqual: "≤"
        case .greater: ">"
        case .greaterOrEqual: "≥"
        case .contains: "contains"
        case .startsWith: "starts with"
        case .endsWith: "ends with"
        case .custom: "SQL"
        case .isNull: "is NULL"
        case .isNotNull: "isn’t NULL"
        case .isTrue: "is true"
        case .isFalse: "is false"
        case .containsValue: "contains @>"
        case .hasKey: "has key ?"
        default: rawValue
        }
    }

    /// The operators that suit a column’s type, in sections, keeping only those the kind writes (`offered`); comparing
    /// as text comes last for types that aren’t text.
    static func sections(for type: RelationalColumnType?, offered: [RelationalConditionOperator]) -> [[RelationalConditionOperator]] {
        let writes = Set(offered)
        return allSections(for: type).map { $0.filter(writes.contains) }.filter { !$0.isEmpty }
    }

    /// Every operator that suits a column’s type, in sections.
    private static func allSections(for type: RelationalColumnType?) -> [[RelationalConditionOperator]] {
        let compare: [RelationalConditionOperator] = [.equals, .notEquals, .less, .lessOrEqual, .greater, .greaterOrEqual]
        let lists: [RelationalConditionOperator] = [.isIn, .notIn, .between, .notBetween]
        let nulls: [RelationalConditionOperator] = [.isNull, .isNotNull]
        let text: [RelationalConditionOperator] = [.contains, .startsWith, .endsWith, .like, .notLike, .iLike, .notILike, .matchesRegex,
                                           .matchesRegexIgnoringCase]
        switch type?.category {
        case .boolean?:
            return [[.isTrue, .isFalse], [.equals, .notEquals], nulls]
        case .json?:
            return [[.containsValue, .hasKey], [.equals, .notEquals], [.contains, .matchesRegex], nulls]
        case .array?:
            return [[.containsValue], [.equals, .notEquals], [.contains], nulls]
        case .range?:
            return [[.containsValue], [.equals, .notEquals], nulls]
        case .integer?, .decimal?, .floatingPoint?, .money?, .date?, .time?, .timestamp?, .timestampWithTimeZone?, .interval?:
            return [compare, lists, nulls, [.contains, .startsWith, .endsWith]]
        case .uuid?, .enumeration?:
            return [[.equals, .notEquals, .isIn, .notIn], nulls, [.contains, .startsWith, .endsWith]]
        default:
            return [compare, text, lists, nulls]
        }
    }
}

extension RelationalCondition {
    /// The condition’s SQL as the WHERE writes it in the dialect, or nil when it writes nothing (incomplete, switched
    /// off).
    func sql(types: [String: RelationalColumnType], using dialect: any RelationalQueryWriting) -> String? {
        let text = dialect.whereClause(RelationalConditionGroup(items: [.condition(self)]), types: types)
        return text.isEmpty ? nil : text
    }

    /// Changes the operator, keeping the values where they still make sense: one value becomes a one-item list (or
    /// both ends of a range) and back; SQL (custom) takes the condition as the dialect writes it.
    mutating func change(to newOperator: RelationalConditionOperator, types: [String: RelationalColumnType], using dialect: any RelationalQueryWriting) {
        guard newOperator != op else { return }
        if newOperator == .custom {
            values = [sql(types: types, using: dialect) ?? ""]
            valuesAreExpressions = false
            op = .custom
            return
        }
        if op == .custom {
            values = []
            valuesAreExpressions = false
        }
        let first = values.first ?? ""
        op = newOperator
        switch newOperator.valueCount {
        case 0?: values = []
        case 2?: values = [first, values.count > 1 ? values[1] : ""]
        case nil: values = values.filter { !$0.isEmpty }
        default: values = first.isEmpty ? [] : [first]
        }
    }
}

// MARK: - Sort and columns

/// The Order By section: the sort columns, each with its direction and NULLs, and a place to drop more.
private struct SortList: View {
    let model: any RelationalQueryBuilderHost
    @State private var isTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(model.builder.sort.enumerated()), id: \.element.id) { index, item in
                HStack(spacing: 6) {
                    DragHandle()
                        .onDrag { QueryPartDrag.sort(item.id).itemProvider() }
                    if item.isExpression {
                        Text(item.column)
                            .font(.code(11.5))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                            .help("SQL, as written in the filter bar")
                    } else {
                        ColumnField(column: item.column, model: model) { column in
                            model.editBuilder { $0.updateSort(item.id) { $0.column = column } }
                        }
                    }
                    Picker("Direction", selection: Binding(get: { item.ascending }, set: { ascending in
                        model.editBuilder { $0.updateSort(item.id) { $0.ascending = ascending } }
                    })) {
                        Text("ascending").tag(true)
                        Text("descending").tag(false)
                    }
                    .labelsHidden()
                    .fixedSize()
                    Menu {
                        ForEach([(nil, "NULLs where they fall"), (true, "NULLs first"), (false, "NULLs last")], id: \.1) { choice in
                            Button {
                                model.editBuilder { $0.updateSort(item.id) { $0.nullsFirst = choice.0 } }
                            } label: {
                                if item.nullsFirst == choice.0 { Label(choice.1, systemImage: "checkmark") } else { Text(choice.1) }
                            }
                        }
                    } label: {
                        Text(item.nullsFirst == nil ? "NULLs" : item.nullsFirst == true ? "NULLs first" : "NULLs last")
                            .font(.db(11))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Where NULLs go: by default, last when ascending and first when descending")
                    Spacer(minLength: 0)
                    SmallButton(symbol: "trash", help: "Remove from the ORDER BY") {
                        model.editBuilder { $0.sort.removeAll { $0.id == item.id } }
                    }
                }
                .onDrop(of: [.queryPart], delegate: BuilderDropDelegate(model: model, target: .sort(index)))
            }
            DropZone(text: "Drag columns here to sort by them, or double-click", isTargeted: isTargeted)
                .onTapGesture(count: 2) { model.editBuilder { $0.sort.append(RelationalSortColumn(column: "")) } }
                .onDrop(of: [.queryPart], delegate: BuilderDropDelegate(model: model, target: .sort(nil), isTargeted: $isTargeted))
        }
    }
}

/// The Columns section: the columns to show, and a place to drop more.
private struct ColumnList: View {
    let model: any RelationalQueryBuilderHost
    @State private var isTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.builderDialect.selectList(model.builder.columns).isEmpty {
                Text("Every column (*)")
                    .font(.db(11.5))
                    .foregroundStyle(Theme.textTertiary)
            }
            ForEach(Array(model.builder.columns.enumerated()), id: \.element.id) { index, item in
                HStack(spacing: 6) {
                    DragHandle()
                        .onDrag { QueryPartDrag.projection(item.id).itemProvider() }
                    ColumnField(column: item.column, model: model) { column in
                        model.editBuilder { $0.updateColumn(item.id) { $0.column = column } }
                    }
                    if let type = model.builderTypes[item.column] {
                        Text(type.name).font(.code(11)).foregroundStyle(Theme.textTertiary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    SmallButton(symbol: "trash", help: "Stop showing this column") {
                        model.editBuilder { $0.columns.removeAll { $0.id == item.id } }
                    }
                }
                .onDrop(of: [.queryPart], delegate: BuilderDropDelegate(model: model, target: .columns(index)))
            }
            DropZone(text: "Drag columns here to show only them, or double-click", isTargeted: isTargeted)
                .onTapGesture(count: 2) { model.editBuilder { $0.columns.append(RelationalSelectColumn(column: "")) } }
                .onDrop(of: [.queryPart], delegate: BuilderDropDelegate(model: model, target: .columns(nil), isTargeted: $isTargeted))
            if !model.builderDialect.selectList(model.builder.columns).isEmpty, model.builderAddsKeyColumns {
                Text("The key columns come along too, so the rows can still be edited.")
                    .font(.db(10.5))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
    }
}

// MARK: - Dropping

/// Takes what’s dropped on a place in the builder and hands it to the host.
private struct BuilderDropDelegate: DropDelegate {
    let model: any RelationalQueryBuilderHost
    let target: RelationalBuilderDropTarget
    var isTargeted: Binding<Bool>?

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.queryPart]) }

    func dropEntered(info: DropInfo) { isTargeted?.wrappedValue = true }
    func dropExited(info: DropInfo) { isTargeted?.wrappedValue = false }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted?.wrappedValue = false
        let model = model
        let target = target
        return RelationalBuilderParts.load(from: info.itemProviders(for: [.queryPart])) { parts in
            model.drop(parts, on: target)
        }
    }
}

/// Something that goes onto the builder.
enum RelationalBuilderPart {
    /// A column from a header, a cell (with its value) or the explorer.
    case column(RelationalColumnDrag)
    /// A condition or group already in the builder.
    case item(UUID)
    /// A sort column already in the builder.
    case sort(UUID)
    /// A shown column already in the builder.
    case selectColumn(UUID)
}

/// Where something is dropped in the builder.
enum RelationalBuilderDropTarget: Equatable {
    /// Before the item at `index` in a group.
    case before(group: UUID, index: Int)
    /// Onto a condition: a column takes it over (a cell’s value too, when it has none); a moved item goes before it.
    case onto(condition: UUID, group: UUID, index: Int)
    /// At the end of a group.
    case end(group: UUID)
    /// In the ORDER BY, before the sort at an index (nil: at the end).
    case sort(Int?)
    /// In the columns shown, before the one at an index (nil: at the end).
    case columns(Int?)
}

/// Reads what was dropped on the builder: columns (from the grid, the explorer, or a MongoDB window’s results), and
/// the builder’s own conditions, groups, sorts and columns being moved.
enum RelationalBuilderParts {
    /// The part one dropped item’s data stands for.
    static func part(from data: Data) -> RelationalBuilderPart? {
        guard let drag = QueryPartDrag(data: data) else { return nil }
        switch drag.kind {
        case .field: return RelationalColumnDrag(data: data).map(RelationalBuilderPart.column)
        case .item: return drag.id.map(RelationalBuilderPart.item)
        case .sort: return drag.id.map(RelationalBuilderPart.sort)
        case .projection: return drag.id.map(RelationalBuilderPart.selectColumn)
        }
    }

    /// Reads every dropped part from the drop’s item providers, in order, and hands them over together.
    static func load(from providers: [NSItemProvider], completion: @escaping @MainActor ([RelationalBuilderPart]) -> Void) -> Bool {
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.queryPart.identifier) }
        guard !matching.isEmpty else { return false }
        let collector = PartCollector(count: matching.count, completion: completion)
        for (index, provider) in matching.enumerated() {
            provider.loadDataRepresentation(forTypeIdentifier: UTType.queryPart.identifier) { data, _ in
                Task { @MainActor in collector.add(data, at: index) }
            }
        }
        return true
    }
}

/// Gathers the parts of one drop as they load, and hands them over once every one has.
@MainActor
private final class PartCollector {
    private var parts: [RelationalBuilderPart?]
    private var remaining: Int
    private let completion: @MainActor ([RelationalBuilderPart]) -> Void

    init(count: Int, completion: @escaping @MainActor ([RelationalBuilderPart]) -> Void) {
        parts = Array(repeating: nil, count: count)
        remaining = count
        self.completion = completion
    }

    func add(_ data: Data?, at index: Int) {
        parts[index] = data.flatMap(RelationalBuilderParts.part(from:))
        remaining -= 1
        if remaining == 0 { completion(parts.compactMap { $0 }) }
    }
}

/// A dashed place to drop a column, which lights up while something is dragged over it.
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

/// The handle a row is dragged by.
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

/// A small icon button on a builder row: Duplicate, Remove.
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

/// The checkbox that leaves a row out of the WHERE without deleting it.
private struct EnableBox: View {
    let isOn: Bool
    let what: String
    let onChange: (Bool) -> Void

    var body: some View {
        Toggle(isOn: Binding(get: { isOn }, set: { onChange($0) })) { EmptyView() }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .help(isOn ? "Leave this \(what) out of the WHERE" : "Put this \(what) back in the WHERE")
            .accessibilityLabel("Use this \(what)")
    }
}
