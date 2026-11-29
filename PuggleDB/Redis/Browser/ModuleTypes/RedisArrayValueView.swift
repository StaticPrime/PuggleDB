import PuggleDBKit
import SwiftUI

/// The editor for an array (Redis 8.8 and later): its values by index, with the empty slots (at most 1,000,000
/// indexes at a time) or only the filled ones, searching and aggregating, and setting, appending and deleting values.
struct RedisArrayValueView: View {
    let context: RedisKeyContext

    var body: some View {
        RedisModuleHost(context: context, make: RedisArrayModel.init) { model in
            RedisArrayEditor(model: model)
        }
    }
}

private struct RedisArrayEditor: View {
    @Bindable var model: RedisArrayModel

    var body: some View {
        if model.phase != .ready {
            RedisModulePhaseView(phase: model.phase, noun: "array") { Task { await model.reload() } }
        } else {
            VStack(spacing: 0) {
                RedisModuleBar {
                    Picker("Show", selection: $model.pane) {
                        ForEach(RedisArrayModel.Pane.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Spacer(minLength: 8)
                    RedisModuleEditButton(title: "Set…", symbol: "square.and.pencil", help: "Write values from an index", editor: model) {
                        RedisArraySheets.set(model)
                    }
                    RedisModuleEditButton(title: "Add…", symbol: "plus", help: "Add a value after the array’s last", editor: model) {
                        RedisArraySheets.append(model)
                    }
                    RedisModuleEditButton(title: "Delete", symbol: "trash", help: "Delete the selected values", editor: model,
                                          isDisabled: model.pane != .values || !model.slots.contains { model.selection.contains($0.index) && $0.value != nil }) {
                        Task { await model.delete(model.selection.sorted()) }
                    }
                    RedisModuleEditButton(title: "Delete Range…", symbol: "trash.square", help: "Delete every value in a range of indexes", editor: model) {
                        RedisArraySheets.deleteRange(model)
                    }
                    BarDivider()
                    BarButton(symbol: "arrow.clockwise", help: "Read the array again") { Task { await model.reload() } }
                }
                RedisModuleNoticeLine(notice: $model.notice)
                RedisModuleSummary(facts: model.facts)
                    .padding(10)
                Divider()
                switch model.pane {
                case .values: RedisArrayValues(model: model)
                case .search: RedisArraySearch(model: model)
                case .aggregate: RedisArrayAggregate(model: model)
                }
            }
            .background(Theme.canvas)
        }
    }
}

// MARK: Values

private struct RedisArrayValues: View {
    @Bindable var model: RedisArrayModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Indexes").foregroundStyle(Theme.textSecondary)
                TextField("From", text: $model.startText).frame(width: 110).onSubmit { Task { await model.showRange() } }
                    .accessibilityLabel("First index")
                Text("to").foregroundStyle(Theme.textSecondary)
                TextField("To", text: $model.endText).frame(width: 110).onSubmit { Task { await model.showRange() } }
                    .accessibilityLabel("Last index")
                Toggle("Show empty slots", isOn: $model.showsEmpty).toggleStyle(.checkbox)
                Button("Show") { Task { await model.showRange() } }
                    .disabled(model.rangeProblem != nil)
                    .help(model.rangeProblem ?? "Show the slots in this range")
                Spacer()
            }
            .font(.db(12))
            .controlSize(.small)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(Theme.surface)
            Text(model.showsEmpty ? "With its empty slots, a range can cover at most 1,000,000 indexes at a time." : "Only filled slots show, \(RedisArrayModel.filledPage.formatted()) at a time.")
                .font(.db(11))
                .foregroundStyle(model.rangeProblem == nil ? Theme.textTertiary : Theme.danger)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
                .background(Theme.surface)
            Divider()
            if model.slots.isEmpty {
                EmptyStateView(symbol: "square.stack.3d.down.right", title: "No Values in This Range", message: "Choose other indexes, or add a value.")
                    .background(Theme.surface)
            } else {
                Table(model.slots, selection: $model.selection) {
                    TableColumn("Index") { slot in Text(slot.index.formatted()).monospacedDigit().foregroundStyle(Theme.textSecondary) }
                        .width(min: 60, ideal: 100, max: 200)
                    TableColumn("Value") { slot in
                        if let value = slot.value {
                            Text(model.shown(value)).font(.code(12)).lineLimit(1).help(model.shown(value))
                        } else {
                            Text("empty").font(.db(11.5)).italic().foregroundStyle(Theme.textTertiary)
                        }
                    }
                    .width(min: 120, ideal: 400)
                }
                .font(.db(12))
                .contextMenu(forSelectionType: UInt64.self) { indexes in
                    if let index = indexes.first {
                        Button("Edit Value…") { RedisArraySheets.edit(index, in: model) }
                            .disabled(!model.canEdit || indexes.count != 1)
                        Button(indexes.count == 1 ? "Copy Value" : "Copy Values") {
                            model.selection = indexes
                            model.perform(.copyValue)
                        }
                        Divider()
                        Button(indexes.count == 1 ? "Delete Value…" : "Delete \(indexes.count.formatted()) Values…") {
                            Task { await model.delete(indexes.sorted()) }
                        }
                        .disabled(!model.canEdit)
                    }
                } primaryAction: { indexes in
                    if model.canEdit, indexes.count == 1, let index = indexes.first { RedisArraySheets.edit(index, in: model) }
                }
                .onDeleteCommand { if model.canEdit, !model.selection.isEmpty { Task { await model.delete(model.selection.sorted()) } } }
            }
            RedisModuleStatusBar {
                Text(model.slotsSummary).monospacedDigit()
                Spacer()
                if model.nextFilledStart != nil {
                    Button("Load \(RedisArrayModel.filledPage.formatted()) More") { Task { await model.loadMoreFilled() } }.buttonStyle(.link)
                }
            }
        }
    }
}

// MARK: Search

private struct RedisArraySearch: View {
    @Bindable var model: RedisArrayModel

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach($model.conditions) { $condition in
                    HStack(spacing: 6) {
                        Picker("Test", selection: $condition.test) {
                            ForEach(RedisArrayModel.Test.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                        TextField("Value", text: $condition.text).font(.code(12)).onSubmit { Task { await model.search() } }
                            .accessibilityLabel("Value to test for")
                        IconButton(symbol: "minus.circle", help: "Remove this condition", size: 22, iconSize: 11, isDisabled: model.conditions.count == 1) {
                            model.conditions.removeAll { $0.id == condition.id }
                        }
                    }
                }
                HStack(spacing: 8) {
                    Button {
                        model.conditions.append(RedisArrayModel.Condition())
                    } label: {
                        Label("Add Condition", systemImage: "plus")
                    }
                    if model.conditions.count > 1 {
                        Picker("Combine", selection: $model.matchesAll) {
                            Text("Any condition").tag(false)
                            Text("Every condition").tag(true)
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    Toggle("Ignore case", isOn: $model.ignoresCase).toggleStyle(.checkbox)
                    Spacer()
                }
                HStack(spacing: 8) {
                    Text("Indexes").foregroundStyle(Theme.textSecondary)
                    TextField("From", text: $model.searchStartText, prompt: Text("0")).frame(width: 100).accessibilityLabel("First index")
                    Text("to").foregroundStyle(Theme.textSecondary)
                    TextField("To", text: $model.searchEndText, prompt: Text("the end")).frame(width: 100).accessibilityLabel("Last index")
                    Text("At most").foregroundStyle(Theme.textSecondary)
                    TextField("Limit", text: $model.searchLimitText, prompt: Text("no limit")).frame(width: 80).accessibilityLabel("Most matches")
                    Spacer()
                    Button("Search") { Task { await model.search() } }
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(model.searchProblem != nil)
                        .help(model.searchProblem ?? "Find the slots whose values pass")
                }
            }
            .font(.db(12))
            .controlSize(.small)
            .padding(10)
            .background(Theme.surface)
            Divider()
            if let results = model.searchResults {
                if results.isEmpty {
                    EmptyStateView(symbol: "magnifyingglass", title: "No Matches", message: "No value in the range passes.")
                        .background(Theme.surface)
                } else {
                    Table(results) {
                        TableColumn("Index") { slot in Text(slot.index.formatted()).monospacedDigit().foregroundStyle(Theme.textSecondary) }
                            .width(min: 60, ideal: 100, max: 200)
                        TableColumn("Value") { slot in Text(slot.value.map(model.shown) ?? "").font(.code(12)).lineLimit(1) }
                            .width(min: 120, ideal: 400)
                    }
                    .font(.db(12))
                    RedisModuleStatusBar { Text(RedisModuleFormat.count(results.count, "match", "matches")).monospacedDigit(); Spacer() }
                }
            } else {
                EmptyStateView(symbol: "magnifyingglass", title: "Search the Values",
                               message: "Find the slots whose values are, contain or match what you give: exactly, as a substring, a glob pattern or a regular expression.")
                    .background(Theme.surface)
            }
        }
    }
}

// MARK: Aggregate

private struct RedisArrayAggregate: View {
    @Bindable var model: RedisArrayModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                Picker("Compute:", selection: $model.operation) {
                    ForEach(RedisArrayModel.Operation.allCases) { Text($0.rawValue).tag($0) }
                }
                .fixedSize()
                if model.operation == .matching {
                    TextField("Equal to:", text: $model.matchText).font(.code(12)).frame(width: 260)
                }
                LabeledContent("Over indexes:") {
                    HStack(spacing: 6) {
                        TextField("From", text: $model.aggregateStartText).frame(width: 100).labelsHidden()
                        Text("to").foregroundStyle(Theme.textSecondary)
                        TextField("To", text: $model.aggregateEndText, prompt: Text("the end")).frame(width: 100).labelsHidden()
                    }
                }
            }
            .formStyle(.columns)
            HStack {
                Text("An aggregate covers at most 1,000,000 indexes at a time; values that aren’t numbers are skipped.")
                    .font(.db(11)).foregroundStyle(Theme.textTertiary)
                Spacer()
                Button("Compute") { Task { await model.aggregate() } }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(model.aggregateProblem != nil)
                    .help(model.aggregateProblem ?? "")
            }
            if let result = model.aggregateResult {
                HStack(spacing: 10) {
                    Text(result ?? "No values it could use")
                        .font(result == nil ? .db(13) : .code(18, .semibold))
                        .foregroundStyle(result == nil ? Theme.textSecondary : Color(nsColor: Theme.numberNS))
                        .textSelection(.enabled)
                    Spacer()
                    if let result {
                        BarButton(title: "Copy", symbol: "doc.on.doc", help: "Copy the result") { model.copy(result, saying: "the result") }
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 9).fill(Theme.surface))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.divider))
            }
            Spacer()
        }
        .font(.db(12))
        .padding(12)
    }
}
