import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// FT.AGGREGATE's pipeline: its steps in order (LOAD, GROUPBY with its reducers, APPLY, FILTER, SORTBY, LIMIT), each
/// with its editor, reordered by dragging (or Move Up and Move Down), switched off or deleted.
struct RedisSearchBuilderPipeline: View {
    let model: RedisSearchBuilderModel
    @State private var endTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.builder.pipeline.isEmpty {
                Text("Without steps, the aggregation returns the matching documents’ sortable fields.")
                    .font(.db(11.5))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(model.builder.pipeline.enumerated()), id: \.element.id) { index, step in
                RedisSearchStepCard(step: step, index: index, model: model)
            }
            HStack(spacing: 8) {
                RedisSearchAddStepMenu(model: model)
                RedisSearchDropZone(text: "Drop a step here to move it last", isTargeted: endTargeted)
                    .onDrop(of: [.queryPart], isTargeted: $endTargeted) { providers in
                        QueryPartDrag.load(from: providers) { parts in
                            for part in parts where part.kind == .item { if let id = part.id { model.dropStep(id, before: nil) } }
                        }
                    }
            }
        }
    }
}

/// Add Step ▾.
private struct RedisSearchAddStepMenu: View {
    let model: RedisSearchBuilderModel

    var body: some View {
        Menu {
            Button("Load Fields") { add(.load(RedisAggregateLoad())) }
            Button("Group and Reduce") { add(.groupBy(RedisAggregateGroupBy(reducers: [RedisAggregateReducer(function: .count, alias: "count")]))) }
            Button("Apply an Expression") { add(.apply(RedisAggregateApply())) }
            Button("Filter Rows") { add(.filter("")) }
            Button("Sort Rows") { add(.sortBy(RedisAggregateSortBy(keys: [RedisAggregateSortKey(property: "")]))) }
            Button("Limit Rows") { add(.limit(offset: 0, count: 10)) }
        } label: {
            Label("Add Step", systemImage: "plus")
        }
        .menuStyle(.borderedButton)
        .controlSize(.small)
        .fixedSize()
        .help("Add a step to the end of the pipeline")
    }

    private func add(_ operation: RedisAggregateOperation) {
        model.edit("Add Step") { $0.addStep(operation) }
    }
}

/// One step: its handle, name, switch, Move Up, Move Down and Delete, then its editor.
private struct RedisSearchStepCard: View {
    let step: RedisAggregateStep
    let index: Int
    let model: RedisSearchBuilderModel
    @State private var isTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                RedisSearchDragHandle()
                    .onDrag { QueryPartDrag.item(step.id).itemProvider() }
                Text("\(index + 1)")
                    .font(.db(10, .bold).monospacedDigit())
                    .foregroundStyle(Theme.onAccent)
                    .frame(width: 16, height: 16)
                    .background(Circle().fill(Theme.accentFill))
                Text(step.operation.displayName.uppercased())
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(Theme.accentText)
                Text(Self.keyword(step.operation)).font(.code(10.5)).foregroundStyle(Theme.textTertiary)
                Spacer(minLength: 0)
                RedisSearchEnableBox(isOn: step.isEnabled, what: "step") { on in
                    model.edit(on ? "Use Step" : "Leave Out Step") { $0.updateStep(step.id) { $0.isEnabled = on } }
                }
                Button { model.edit("Move Up") { $0.moveStep(step.id, by: -1) } } label: { Image(systemName: "chevron.up") }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.textTertiary)
                    .disabled(index == 0)
                    .help("Move Up")
                    .accessibilityLabel("Move the step up")
                Button { model.edit("Move Down") { $0.moveStep(step.id, by: 1) } } label: { Image(systemName: "chevron.down") }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.textTertiary)
                    .disabled(index == model.builder.pipeline.count - 1)
                    .help("Move Down")
                    .accessibilityLabel("Move the step down")
                Button { model.edit("Delete Step") { $0.removeStep(step.id) } } label: { Image(systemName: "trash").font(.system(size: 11)) }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.textTertiary)
                    .help("Delete the step")
                    .accessibilityLabel("Delete the step")
            }
            RedisSearchStepEditor(step: step, index: index, model: model)
                .padding(.leading, 19)
                .opacity(step.isEnabled ? 1 : 0.45)
            ForEach(Array(model.problems(for: step.id).enumerated()), id: \.offset) { _, problem in
                RedisSearchProblemLine(problem: problem).padding(.leading, 19)
            }
        }
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(isTargeted ? Theme.dropTarget : Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Theme.divider))
        .overlay(alignment: .top) {
            if isTargeted { Rectangle().fill(Theme.accent).frame(height: 2.5).offset(y: -4) }
        }
        .onDrop(of: [.queryPart], isTargeted: $isTargeted) { providers in
            QueryPartDrag.load(from: providers) { parts in
                for part in parts where part.kind == .item { if let id = part.id { model.dropStep(id, before: step.id) } }
            }
        }
        .contextMenu {
            Button("Move Up") { model.edit("Move Up") { $0.moveStep(step.id, by: -1) } }.disabled(index == 0)
            Button("Move Down") { model.edit("Move Down") { $0.moveStep(step.id, by: 1) } }.disabled(index == model.builder.pipeline.count - 1)
            Divider()
            Button("Delete", role: .destructive) { model.edit("Delete Step") { $0.removeStep(step.id) } }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Step \(index + 1): \(step.operation.displayName)")
    }

    static func keyword(_ operation: RedisAggregateOperation) -> String {
        switch operation {
        case .load: "LOAD"
        case .groupBy: "GROUPBY · REDUCE"
        case .apply: "APPLY"
        case .filter: "FILTER"
        case .sortBy: "SORTBY"
        case .limit: "LIMIT"
        }
    }
}

/// A step's editor, by what it does.
private struct RedisSearchStepEditor: View {
    let step: RedisAggregateStep
    let index: Int
    let model: RedisSearchBuilderModel

    private var properties: [String] { model.builder.properties(beforeStep: index, fields: model.fields) }

    private func update(_ operation: RedisAggregateOperation, _ name: String = "Change Step") {
        model.edit(name) { $0.updateStep(step.id) { $0.operation = operation } }
    }

    var body: some View {
        switch step.operation {
        case .load(let load):
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Every field", isOn: Binding(get: { load.all }, set: { on in
                    var changed = load
                    changed.all = on
                    update(.load(changed))
                }))
                .toggleStyle(.checkbox)
                .font(.db(11.5))
                if !load.all {
                    RedisSearchFlow(spacing: 4) {
                        ForEach(Array(load.fields.enumerated()), id: \.offset) { position, field in
                            RedisSearchChip(text: field.alias.map { "\(field.property) as \($0)" } ?? field.property) {
                                var changed = load
                                changed.fields.remove(at: position)
                                update(.load(changed))
                            }
                        }
                        RedisSearchPropertyMenu(title: "Field", choices: model.fields.map(\.name).filter { name in !load.fields.contains { $0.property == name } }) { name in
                            var changed = load
                            changed.fields.append(RedisAggregateLoadField(property: name))
                            update(.load(changed))
                        }
                    }
                }
            }
        case .groupBy(let group):
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("By").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    RedisSearchFlow(spacing: 4) {
                        if group.properties.isEmpty { Text("every row together").font(.db(11)).foregroundStyle(Theme.textTertiary) }
                        ForEach(group.properties, id: \.self) { property in
                            RedisSearchChip(text: "@" + property) {
                                var changed = group
                                changed.properties.removeAll { $0 == property }
                                update(.groupBy(changed))
                            }
                        }
                        RedisSearchPropertyMenu(title: "Property", choices: groupChoices(group)) { name in
                            var changed = group
                            changed.properties.append(name)
                            update(.groupBy(changed))
                        }
                    }
                }
                ForEach(group.reducers) { reducer in
                    RedisSearchReducerRow(reducer: reducer, properties: groupChoices(group, including: true), model: model)
                }
                Button {
                    model.edit("Add Reducer") { $0.addReducer(RedisAggregateReducer(function: .count, alias: "count"), toStep: step.id) }
                } label: {
                    Label("Add Reducer", systemImage: "plus")
                }
                .buttonStyle(.link)
                .font(.db(11.5))
            }
        case .apply(let apply):
            RedisSearchExpressionEditor(expression: apply.expression, alias: apply.alias, showsAlias: true, properties: properties) { expression, alias in
                update(.apply(RedisAggregateApply(expression: expression, alias: alias ?? "")), "Typing")
            }
        case .filter(let expression):
            RedisSearchExpressionEditor(expression: expression, alias: nil, showsAlias: false, properties: properties) { expression, _ in
                update(.filter(expression), "Typing")
            }
        case .sortBy(let sort):
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(sort.keys.enumerated()), id: \.offset) { position, key in
                    HStack(spacing: 6) {
                        Picker("Property", selection: Binding(get: { key.property }, set: { value in
                            var changed = sort
                            changed.keys[position].property = value
                            update(.sortBy(changed))
                        })) {
                            Text("Choose…").tag("")
                            ForEach(Self.unique(properties + [key.property].filter { !$0.isEmpty }), id: \.self) { Text("@" + $0).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                        Picker("Order", selection: Binding(get: { key.ascending }, set: { ascending in
                            var changed = sort
                            changed.keys[position].ascending = ascending
                            update(.sortBy(changed))
                        })) {
                            Text("Ascending").tag(true)
                            Text("Descending").tag(false)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .fixedSize()
                        if sort.keys.count > 1 {
                            Button {
                                var changed = sort
                                changed.keys.remove(at: position)
                                update(.sortBy(changed))
                            } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.plain)
                            .foregroundStyle(Theme.textTertiary)
                            .accessibilityLabel("Remove this sort key")
                        }
                    }
                }
                HStack(spacing: 8) {
                    Button {
                        var changed = sort
                        changed.keys.append(RedisAggregateSortKey(property: ""))
                        update(.sortBy(changed))
                    } label: { Label("Then By", systemImage: "plus") }
                    .buttonStyle(.link)
                    .font(.db(11.5))
                    Text("keep").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    TextField("10", text: Binding(get: { sort.max.map(String.init) ?? "" }, set: { value in
                        var changed = sort
                        changed.max = Int(value)
                        update(.sortBy(changed))
                    }))
                    .textFieldStyle(.roundedBorder)
                    .font(.code(11))
                    .frame(width: 56)
                    .help("How many sorted rows to keep (MAX)")
                    Text("rows").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                }
            }
        case .limit(let offset, let count):
            HStack(spacing: 5) {
                Text("from").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                TextField("0", text: Binding(get: { String(offset) }, set: { value in update(.limit(offset: Int(value) ?? 0, count: count)) }))
                    .textFieldStyle(.roundedBorder).font(.code(11)).frame(width: 56)
                Text("keep").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                TextField("10", text: Binding(get: { String(count) }, set: { value in update(.limit(offset: offset, count: Int(value) ?? 10)) }))
                    .textFieldStyle(.roundedBorder).font(.code(11)).frame(width: 56)
                Text("rows").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
            }
        }
    }

    /// What a GROUPBY can group by (and its reducers read): the properties the rows have before it.
    private func groupChoices(_ group: RedisAggregateGroupBy, including: Bool = false) -> [String] {
        let all = Self.unique(properties + model.fields.map(\.name))
        return including ? all : all.filter { !group.properties.contains($0) }
    }

    static func unique(_ names: [String]) -> [String] {
        var seen: Set<String> = []
        return names.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

/// One reducer: its function, the property it reads, its extra arguments, and its result's name.
private struct RedisSearchReducerRow: View {
    let reducer: RedisAggregateReducer
    let properties: [String]
    let model: RedisSearchBuilderModel

    private func update(_ change: @escaping (inout RedisAggregateReducer) -> Void) {
        model.edit("Change Reducer") { $0.updateReducer(reducer.id, change) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Text("Reduce").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                Picker("Function", selection: Binding(get: { reducer.function }, set: { function in update { $0.function = function } })) {
                    ForEach(RedisAggregateFunction.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .frame(width: 150)
                .help(reducer.function.summary)
                if reducer.function.takesProperty {
                    Text("of").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    Picker("Property", selection: Binding(get: { reducer.property ?? "" }, set: { value in update { $0.property = value.isEmpty ? nil : value } })) {
                        Text("Choose…").tag("")
                        ForEach(RedisSearchStepEditorChoices.unique(properties + [reducer.property ?? ""]), id: \.self) { Text("@" + $0).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 120)
                }
                Spacer(minLength: 0)
                Button {
                    model.edit("Delete Reducer") { $0.removeReducer(reducer.id) }
                } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.textTertiary)
                .help("Remove the reducer")
                .accessibilityLabel("Remove the reducer")
            }
            HStack(spacing: 5) {
                Text("as").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                TextField("name", text: Binding(get: { reducer.alias ?? "" }, set: { value in update { $0.alias = value.isEmpty ? nil : value } }))
                    .textFieldStyle(.roundedBorder).font(.code(11)).frame(width: 120)
                if reducer.function == .quantile {
                    Text("share").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    TextField("0.5", text: Binding(get: { reducer.quantile.map { RedisArgument.text($0) } ?? "" }, set: { value in update { $0.quantile = Double(value) } }))
                        .textFieldStyle(.roundedBorder).font(.code(11)).frame(width: 50)
                        .help("The share, 0 to 1 (0.5 is the median)")
                }
                if reducer.function == .randomSample {
                    Text("size").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    TextField("10", text: Binding(get: { reducer.sampleSize.map(String.init) ?? "" }, set: { value in update { $0.sampleSize = Int(value) } }))
                        .textFieldStyle(.roundedBorder).font(.code(11)).frame(width: 50)
                }
            }
            if reducer.function == .firstValue {
                HStack(spacing: 5) {
                    Text("ordered by").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    Picker("Order by", selection: Binding(get: { reducer.orderBy ?? "" }, set: { value in update { $0.orderBy = value.isEmpty ? nil : value } })) {
                        Text("Nothing").tag("")
                        ForEach(properties, id: \.self) { Text("@" + $0).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    if reducer.orderBy != nil {
                        Picker("Order", selection: Binding(get: { reducer.orderAscending ?? true }, set: { value in update { $0.orderAscending = value } })) {
                            Text("Ascending").tag(true)
                            Text("Descending").tag(false)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .fixedSize()
                    }
                }
            }
            ForEach(Array(model.problems(for: reducer.id).enumerated()), id: \.offset) { _, problem in
                RedisSearchProblemLine(problem: problem)
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.canvas))
    }
}

/// Removes repeats and blanks, keeping the order.
private enum RedisSearchStepEditorChoices {
    static func unique(_ names: [String]) -> [String] {
        var seen: Set<String> = []
        return names.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

/// An APPLY or FILTER expression, with a menu of functions and properties to insert, and APPLY's result name.
private struct RedisSearchExpressionEditor: View {
    let expression: String
    let alias: String?
    let showsAlias: Bool
    let properties: [String]
    let commit: (String, String?) -> Void
    @State private var text = ""
    @State private var name = ""
    @FocusState private var focus: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                TextField(showsAlias ? "@age * 7" : "@age > 2", text: $text, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(.code(11.5))
                    .lineLimit(1...3)
                    .focused($focus)
                Menu {
                    Section("Properties") {
                        ForEach(properties, id: \.self) { property in
                            Button("@" + property) { insert("@" + property) }
                        }
                    }
                    Section("Functions") {
                        ForEach(RedisAggregateExpressionFunction.all) { function in
                            Button(function.signature) { insert(function.name + "()") }
                                .help(function.summary)
                        }
                    }
                } label: {
                    Text("ƒ").font(.system(size: 12, weight: .semibold, design: .serif))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Insert a property or a function")
                .accessibilityLabel("Insert a property or a function")
            }
            if showsAlias {
                HStack(spacing: 5) {
                    Text("as").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    TextField("name", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11.5))
                        .frame(width: 120)
                }
            }
        }
        .onAppear {
            text = expression
            name = alias ?? ""
        }
        .onChange(of: expression) { _, value in if !focus, value != text { text = value } }
        .onChange(of: text) { _, value in if value != expression { commit(value, showsAlias ? name : nil) } }
        .onChange(of: name) { _, value in if value != (alias ?? "") { commit(text, value) } }
    }

    private func insert(_ piece: String) {
        text += (text.isEmpty || text.hasSuffix(" ") || text.hasSuffix("(") ? "" : " ") + piece
    }
}

/// A "+" menu of properties to add.
private struct RedisSearchPropertyMenu: View {
    let title: String
    let choices: [String]
    let add: (String) -> Void

    var body: some View {
        Menu {
            ForEach(choices, id: \.self) { name in
                Button("@" + name) { add(name) }
            }
        } label: {
            Image(systemName: "plus")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(choices.isEmpty)
        .help("Add a \(title.lowercased())")
        .accessibilityLabel("Add a \(title.lowercased())")
    }
}
