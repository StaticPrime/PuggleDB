import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// The query builder, docked beside a table tab's items: a Query's key (the partition key's value and a sort key test),
/// the filter's rows and groups, and the projection's attributes. Attributes dragged from the tree or the table land
/// with their values; rows, groups and projected attributes are dragged around inside it. Every change is written into
/// the request's text as it's made, and text typed there changes the builder.
struct DynamoDBBuilderPanel: View {
    let model: DynamoDBTableTabModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let problem = model.builderProblem {
                        DynamoDBBuilderNote(text: "The builder can’t show this request: \(problem)", isWarning: true)
                    } else if let incomplete = model.builderIncomplete {
                        DynamoDBBuilderNote(text: incomplete, isWarning: false)
                    }
                    if model.request.operation == .query {
                        DynamoDBBuilderSection(title: "Key Condition", isOn: nil) {
                            DynamoDBKeyEditor(model: model)
                        }
                    }
                    DynamoDBBuilderSection(title: "Filter", isOn: Binding(get: { model.builder.isFilterEnabled }, set: { on in
                        model.changeBuilder { $0.isFilterEnabled = on }
                    })) {
                        DynamoDBFilterGroupView(group: model.builder.filter, model: model, isRoot: true)
                    }
                    DynamoDBBuilderSection(title: "Projection", isOn: Binding(get: { model.builder.isProjectionEnabled }, set: { on in
                        model.changeBuilder { $0.isProjectionEnabled = on }
                    })) {
                        DynamoDBProjectionList(model: model)
                    }
                }
                .padding(12)
            }
        }
        .background(Theme.surface)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "rectangle.righthalf.inset.filled").foregroundStyle(Theme.accent)
            Text("Query Builder").font(.db(13, .semibold)).foregroundStyle(Theme.textPrimary)
            Spacer()
            Button("Clear") { model.clearRequest() }
                .controlSize(.small)
                .disabled(model.builder.isEmpty)
                .help("Empty the key condition, the filter and the projection")
            Button {
                model.run()
            } label: {
                Label("Run", systemImage: "play.fill")
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
            .disabled(!model.canRun)
            .help("Run (⌘↩)")
            IconButton(symbol: "xmark", help: "Hide the Query Builder (⌘B)", size: 22, iconSize: 10) {
                model.showsBuilder = false
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 38)
        .background(Theme.bar)
    }
}

/// A section of the builder: a header with its switch (when it has one), then its rows.
private struct DynamoDBBuilderSection<Content: View>: View {
    let title: String
    let isOn: Binding<Bool>?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title).font(.db(11.5, .semibold)).foregroundStyle(Theme.onSelection)
                Spacer()
                if let isOn {
                    Toggle(isOn: isOn) { EmptyView() }
                        .toggleStyle(.checkbox)
                        .labelsHidden()
                        .help(isOn.wrappedValue ? "Leave the \(title.lowercased()) out of the request" : "Put the \(title.lowercased()) back in the request")
                        .accessibilityLabel("Use the \(title.lowercased())")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(Theme.selection.opacity(0.7))
            content
                .padding(10)
                .opacity(isOn?.wrappedValue ?? true ? 1 : 0.45)
        }
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.canvas))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.divider))
    }
}

private struct DynamoDBBuilderNote: View {
    let text: String
    let isWarning: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: isWarning ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundStyle(isWarning ? Theme.warning : Theme.accent)
            Text(text).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill((isWarning ? Theme.warning : Theme.accent).opacity(0.1)))
    }
}

// MARK: - The key

/// A Query's key condition: each partition key attribute's value, then each sort key attribute's test.
private struct DynamoDBKeyEditor: View {
    let model: DynamoDBTableTabModel
    @State private var isTargeted = false

    var body: some View {
        let keys = model.target.keys
        VStack(alignment: .leading, spacing: 8) {
            ForEach(keys.partition, id: \.name) { key in
                HStack(spacing: 6) {
                    KeyChip(name: key.name, type: key.type ?? .string, role: "partition key")
                    Text("=").font(.db(12, .medium)).foregroundStyle(Theme.textSecondary)
                    DynamoDBDraftField(placeholder: "value", text: model.builder.partitionValues[key.name] ?? "") { text in
                        model.changeBuilder { $0.partitionValues[key.name] = text }
                    }
                }
            }
            ForEach(Array(keys.sort.enumerated()), id: \.element.name) { offset, key in
                SortKeyRow(key: key, isLast: offset == keys.sort.count - 1, model: model)
            }
            Picker("Order", selection: Binding(get: { model.request.scanIndexForward }, set: { model.setDescending(!$0) })) {
                Text("Ascending").tag(true)
                Text("Descending").tag(false)
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .help("The order a Query returns items in, by the sort key")
            DynamoDBDropZone(text: "Drop a key attribute’s value here", isTargeted: isTargeted)
                .onDrop(of: [.queryPart], delegate: DynamoDBBuilderDropDelegate(model: model, target: .key, isTargeted: $isTargeted))
        }
    }
}

private struct KeyChip: View {
    let name: String
    let type: DynamoDBValueType
    let role: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "key.horizontal").font(.system(size: 9))
            Text(name).font(.code(12, .semibold))
            Text(type.rawValue).font(.code(10)).foregroundStyle(Theme.textTertiary)
        }
        .foregroundStyle(Theme.onFieldChip)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(Theme.fieldChip))
        .help("\(name), the \(role) (\(type.displayName.lowercased()))")
    }
}

private struct SortKeyRow: View {
    let key: DynamoDBExpressionKeys.Key
    let isLast: Bool
    let model: DynamoDBTableTabModel

    private var draft: DynamoDBSortKeyDraft { model.builder.sortKeys[key.name] ?? DynamoDBSortKeyDraft() }

    var body: some View {
        HStack(spacing: 6) {
            KeyChip(name: key.name, type: key.type ?? .string, role: "sort key")
            Menu {
                ForEach(DynamoDBSortKeyTest.allCases.filter { isLast || $0 == .none || $0 == .equal }, id: \.self) { test in
                    if test != .beginsWith || key.type != .number {
                        Button(test.title) { change { $0.test = test } }
                    }
                }
            } label: {
                Text(draft.test.title).font(.db(12, .medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("Test of \(key.name): \(draft.test.title)")
            if draft.test != .none {
                DynamoDBDraftField(placeholder: draft.test == .between ? "from" : "value", text: draft.value) { text in change { $0.value = text } }
                if draft.test == .between {
                    Text("and").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    DynamoDBDraftField(placeholder: "to", text: draft.upper) { text in change { $0.upper = text } }
                }
            }
        }
    }

    private func change(_ edit: (inout DynamoDBSortKeyDraft) -> Void) {
        var updated = draft
        edit(&updated)
        model.changeBuilder { $0.sortKeys[key.name] = updated }
    }
}

/// A value typed into the builder: kept as typed, written to the builder as it changes.
private struct DynamoDBDraftField: View {
    let placeholder: String
    let text: String
    let onChange: (String) -> Void
    @State private var value = ""

    var body: some View {
        TextField(placeholder, text: $value)
            .textFieldStyle(.roundedBorder)
            .font(.code(12))
            .frame(minWidth: 70, maxWidth: 220)
            .onAppear { value = text }
            .onChange(of: text) { _, newValue in if newValue != value { value = newValue } }
            .onChange(of: value) { _, newValue in if newValue != text { onChange(newValue) } }
            .accessibilityLabel(placeholder)
    }
}

// MARK: - The filter

private struct DynamoDBFilterGroupView: View {
    let group: DynamoDBFilterGroup
    let model: DynamoDBTableTabModel
    let isRoot: Bool
    @State private var isTargeted = false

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
                if !isRoot {
                    DynamoDBDragHandle().onDrag { QueryPartDrag.item(group.id).itemProvider() }
                }
                Picker("Match", selection: Binding(get: { group.match }, set: { match in
                    model.changeBuilder { $0.filter.updateGroup(group.id) { $0.match = match } }
                })) {
                    ForEach(DynamoDBFilterGroup.Match.allCases, id: \.self) { match in
                        Text(match.title).tag(match)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .help("Match all: every row must match. Match any: at least one. Match none: no row may match.")
                Spacer(minLength: 0)
                if !isRoot {
                    DynamoDBSmallButton(symbol: "plus.square.on.square", help: "Duplicate this group") {
                        model.changeBuilder { _ = $0.filter.duplicate(group.id) }
                    }
                    DynamoDBSmallButton(symbol: "trash", help: "Remove this group") { model.changeBuilder { $0.filter.remove(group.id) } }
                    DynamoDBEnableBox(isOn: group.isEnabled, what: "group") { on in
                        model.changeBuilder { $0.filter.updateGroup(group.id) { $0.isEnabled = on } }
                    }
                }
            }
            ForEach(Array(group.items.enumerated()), id: \.element.id) { index, item in
                HStack(alignment: .top, spacing: 4) {
                    Text(group.match.label(at: index))
                        .font(.db(10.5, .medium))
                        .foregroundStyle(Theme.textTertiary)
                        .frame(width: 44, alignment: .trailing)
                        .padding(.top, 8)
                    switch item {
                    case .condition(let row):
                        DynamoDBFilterRowView(row: row, model: model)
                            .onDrop(of: [.queryPart], delegate: DynamoDBBuilderDropDelegate(model: model, target: .onto(row: row.id, group: group.id, index: index)))
                    case .group(let inner):
                        DynamoDBFilterGroupView(group: inner, model: model, isRoot: false)
                            .onDrop(of: [.queryPart], delegate: DynamoDBBuilderDropDelegate(model: model, target: .before(group: group.id, index: index)))
                    }
                }
            }
            HStack(spacing: 8) {
                DynamoDBDropZone(text: "Drag an attribute here or double-click", isTargeted: isTargeted)
                    .onTapGesture(count: 2) { model.changeBuilder { $0.filter.add(DynamoDBFilterCondition(), to: group.id) } }
                    .onDrop(of: [.queryPart], delegate: DynamoDBBuilderDropDelegate(model: model, target: .end(group: group.id), isTargeted: $isTargeted))
                Button("Add AND/OR group") { model.changeBuilder { $0.filter.addGroup(.any, to: group.id) } }
                    .buttonStyle(.link)
                    .font(.db(11.5))
                    .fixedSize()
            }
        }
        .padding(isRoot ? 0 : 8)
        .background {
            if !isRoot {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(tint.opacity(0.05))
            }
        }
        .overlay {
            if !isRoot { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.divider) }
        }
        .opacity(group.isEnabled ? 1 : 0.45)
    }
}

/// One filter row: a handle, the attribute, the operator, Duplicate, Remove and its switch; under them the value's type
/// and the value (two for "is between", a list for "is one of", a type for "has type").
private struct DynamoDBFilterRowView: View {
    let row: DynamoDBFilterCondition
    let model: DynamoDBTableTabModel

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                DynamoDBDragHandle().onDrag { QueryPartDrag.item(row.id).itemProvider() }
                if row.op == .custom {
                    Text(row.custom.map(DynamoDBReadableExpressions.display) ?? "")
                        .font(.code(11.5))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(3)
                        .textSelection(.enabled)
                        .help("A condition the builder has no row for, kept as it was written")
                } else {
                    DynamoDBPathField(path: row.path, suggestions: model.knownAttributes) { path in
                        model.changeBuilder { $0.filter.updateCondition(row.id) { $0.path = path } }
                    }
                    Menu {
                        ForEach(Array(DynamoDBFilterOperator.menuSections.enumerated()), id: \.offset) { index, section in
                            if index > 0 { Divider() }
                            ForEach(section, id: \.self) { op in
                                Button(op.title) { model.changeBuilder { $0.filter.updateCondition(row.id) { $0.changeOperator(to: op) } } }
                            }
                        }
                    } label: {
                        Text(row.op.shortTitle).font(.db(12, .medium))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel("Operator: \(row.op.title)")
                }
                Spacer(minLength: 0)
                DynamoDBSmallButton(symbol: "plus.square.on.square", help: "Duplicate this row") {
                    model.changeBuilder { _ = $0.filter.duplicate(row.id) }
                }
                DynamoDBSmallButton(symbol: "trash", help: "Remove this row") { model.changeBuilder { $0.filter.remove(row.id) } }
                DynamoDBEnableBox(isOn: row.isEnabled, what: "row") { on in
                    model.changeBuilder { $0.filter.updateCondition(row.id) { $0.isEnabled = on } }
                }
            }
            if row.op != .custom {
                DynamoDBRowValues(row: row, model: model).padding(.leading, 19)
                if let problem = row.problem, !row.path.isEmpty {
                    Text(problem).font(.db(11)).foregroundStyle(Theme.danger).padding(.leading, 19)
                }
            }
        }
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Theme.divider))
        .opacity(row.isEnabled ? 1 : 0.5)
        .help(row.condition.map(DynamoDBReadableExpressions.display) ?? "")
    }
}

private struct DynamoDBRowValues: View {
    let row: DynamoDBFilterCondition
    let model: DynamoDBTableTabModel

    private static let types: [DynamoDBValueType] = [.string, .number, .binary, .bool, .null, .stringSet, .numberSet, .binarySet, .map, .list]

    var body: some View {
        HStack(spacing: 6) {
            if row.op.testsType || !row.op.comparesSize {
                Picker("Type", selection: Binding(get: { row.valueType }, set: { type in
                    model.changeBuilder { $0.filter.updateCondition(row.id) { $0.valueType = type } }
                })) {
                    ForEach(Self.types, id: \.self) { type in
                        Text(row.op.testsType ? type.displayName : type.rawValue).tag(type)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .help(row.op.testsType ? "The type tested" : "The type the value is read as")
            } else {
                Text("N").font(.code(11)).foregroundStyle(Theme.textTertiary)
            }
            switch row.op.arity {
            case .none:
                EmptyView()
            case .one, .list:
                if row.valueType == .bool, row.op.arity == .one {
                    Picker("Value", selection: value(0)) {
                        Text("true").tag("true")
                        Text("false").tag("false")
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                } else if row.valueType == .null, !row.op.testsType {
                    Text("null").font(.code(12)).foregroundStyle(Theme.textTertiary)
                } else {
                    DynamoDBDraftField(placeholder: row.op.arity == .list ? "a, b, c" : "value", text: row.values.first ?? "") { text in
                        setValue(0, text)
                    }
                }
            case .range:
                DynamoDBDraftField(placeholder: "from", text: row.values.first ?? "") { setValue(0, $0) }
                Text("and").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                DynamoDBDraftField(placeholder: "to", text: row.values.count > 1 ? row.values[1] : "") { setValue(1, $0) }
            }
        }
    }

    private func value(_ index: Int) -> Binding<String> {
        Binding(get: { index < row.values.count ? row.values[index] : "" }, set: { setValue(index, $0) })
    }

    private func setValue(_ index: Int, _ text: String) {
        model.changeBuilder {
            $0.filter.updateCondition(row.id) { row in
                while row.values.count <= index { row.values.append("") }
                row.values[index] = text
            }
        }
    }
}

/// An attribute's path: typed, or picked from the attributes the page's items have.
private struct DynamoDBPathField: View {
    let path: String
    let suggestions: [String]
    let onChange: (String) -> Void
    @State private var text = ""

    var body: some View {
        HStack(spacing: 2) {
            TextField("attribute", text: $text)
                .textFieldStyle(.plain)
                .font(.code(12, .semibold))
                .foregroundStyle(Theme.onFieldChip)
                .frame(minWidth: 50, maxWidth: 160)
                .fixedSize(horizontal: text.count < 16, vertical: false)
                .onChange(of: text) { _, value in if value != path { onChange(value) } }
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
                .help("Choose an attribute the items have")
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(Theme.fieldChip))
        .onAppear { text = path }
        .onChange(of: path) { _, value in if value != text { text = value } }
        .accessibilityLabel("Attribute")
    }
}

// MARK: - The projection

private struct DynamoDBProjectionList: View {
    let model: DynamoDBTableTabModel
    @State private var isTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(model.builder.projection.enumerated()), id: \.element.id) { index, field in
                HStack(spacing: 6) {
                    DynamoDBDragHandle().onDrag { QueryPartDrag.projection(field.id).itemProvider() }
                    DynamoDBPathField(path: field.path, suggestions: model.knownAttributes) { path in
                        model.changeBuilder { builder in
                            if let position = builder.projection.firstIndex(where: { $0.id == field.id }) { builder.projection[position].path = path }
                        }
                    }
                    Spacer(minLength: 0)
                    DynamoDBSmallButton(symbol: "trash", help: "Remove from the projection") {
                        model.changeBuilder { $0.projection.removeAll { $0.id == field.id } }
                    }
                    DynamoDBEnableBox(isOn: field.isEnabled, what: "attribute") { on in
                        model.changeBuilder { builder in
                            if let position = builder.projection.firstIndex(where: { $0.id == field.id }) { builder.projection[position].isEnabled = on }
                        }
                    }
                }
                .opacity(field.isEnabled ? 1 : 0.5)
                .onDrop(of: [.queryPart], delegate: DynamoDBBuilderDropDelegate(model: model, target: .projection(index)))
            }
            DynamoDBDropZone(text: "Drag attributes here or double-click", isTargeted: isTargeted)
                .onTapGesture(count: 2) { model.changeBuilder { $0.projection.append(DynamoDBProjectionField(path: "")) } }
                .onDrop(of: [.queryPart], delegate: DynamoDBBuilderDropDelegate(model: model, target: .projection(nil), isTargeted: $isTargeted))
            Text("Without a projection every attribute comes back (on an index, every attribute it projects).")
                .font(.db(11)).foregroundStyle(Theme.textTertiary)
        }
    }
}

// MARK: - Dropping

/// Where something is dropped in the builder.
enum DynamoDBBuilderDropTarget: Equatable {
    /// The key condition: a key attribute's value.
    case key
    /// Before the item at `index` in a group.
    case before(group: UUID, index: Int)
    /// Onto a row: an attribute takes its place (keeping the operator); a moved item goes before it.
    case onto(row: UUID, group: UUID, index: Int)
    case end(group: UUID)
    /// In the projection, before the attribute at an index (nil: at the end).
    case projection(Int?)
}

extension DynamoDBTableTabModel {
    /// The attributes the page's items have, top-level, for the builder's menus.
    var knownAttributes: [String] {
        var names = changes.keyNames
        for item in items {
            for name in item.names where !names.contains(name) { names.append(name) }
        }
        return names.map(DynamoDBPathText.quotedIfNeeded)
    }

    /// Dragged parts dropped on the builder.
    func drop(_ drags: [QueryPartDrag], on target: DynamoDBBuilderDropTarget) {
        for drag in drags {
            switch drag.kind {
            case .field:
                guard let path = drag.field else { continue }
                let value = drag.dynamoDBValue
                switch target {
                case .key:
                    if let value { changeBuilder { $0.setKeyValue(path, value: value, target: self.target) } }
                case .before(let group, let index):
                    addFilterRow(path: path, value: value, to: group, at: index)
                case .end(let group):
                    addFilterRow(path: path, value: value, to: group)
                case .onto(let row, _, _):
                    changeBuilder { builder in
                        builder.filter.updateCondition(row) { condition in
                            condition.path = path
                            if let value, condition.op.arity == .one, !condition.op.comparesSize, value.type.isKeyType || value.type == .bool {
                                condition.values = [DynamoDBValueText.editing(value)]
                                condition.valueType = value.type
                            }
                        }
                    }
                case .projection(let index):
                    changeBuilder { $0.project(path, at: index) }
                }
            case .item:
                guard let id = drag.id else { continue }
                switch target {
                case .before(let group, let index), .onto(_, let group, let index):
                    changeBuilder { builder in
                        let from = builder.filter.location(of: id)
                        let adjusted = from.map { $0.group == group && $0.index < index ? index - 1 : index } ?? index
                        builder.filter.move(id, to: group, at: adjusted)
                    }
                case .end(let group):
                    changeBuilder { builder in
                        let count = builder.filter.group(group)?.items.count ?? 0
                        builder.filter.move(id, to: group, at: count)
                    }
                default:
                    continue
                }
            case .projection:
                guard let id = drag.id, case .projection(let index) = target else { continue }
                changeBuilder { $0.moveProjectionField(id, to: index ?? $0.projection.count) }
            case .sort:
                continue
            }
        }
    }
}

private struct DynamoDBBuilderDropDelegate: DropDelegate {
    let model: DynamoDBTableTabModel
    let target: DynamoDBBuilderDropTarget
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

/// A dashed place to drop an attribute, lit while something is dragged over it.
private struct DynamoDBDropZone: View {
    let text: String
    let isTargeted: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "plus").font(.system(size: 10, weight: .bold))
            Text(text).lineLimit(1)
        }
        .font(.db(11.5))
        .foregroundStyle(isTargeted ? Theme.accentText : Theme.textTertiary)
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

private struct DynamoDBDragHandle: View {
    var body: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Theme.textTertiary)
            .frame(width: 14, height: 18)
            .contentShape(Rectangle())
            .help("Drag to move")
            .accessibilityHidden(true)
    }
}

private struct DynamoDBSmallButton: View {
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

private struct DynamoDBEnableBox: View {
    let isOn: Bool
    let what: String
    let onChange: (Bool) -> Void

    var body: some View {
        Toggle(isOn: Binding(get: { isOn }, set: { onChange($0) })) { EmptyView() }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .help(isOn ? "Leave this \(what) out of the request" : "Put this \(what) back in the request")
            .accessibilityLabel("Use this \(what)")
    }
}
