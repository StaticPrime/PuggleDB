import PuggleDBKit
import SwiftUI

/// The editor for a Bloom or cuckoo filter, count-min sketch, top-k list or t-digest: its summary, adding items and
/// checking them with the type's answers, a top-k's items with their counts, and a t-digest's quantiles, fractions
/// below a value, and ranks.
struct RedisProbabilisticValueView: View {
    let context: RedisKeyContext

    var body: some View {
        RedisModuleHost(context: context, make: RedisProbabilisticModel.init) { model in
            RedisProbabilisticEditor(model: model)
        }
    }
}

private struct RedisProbabilisticEditor: View {
    @Bindable var model: RedisProbabilisticModel

    var body: some View {
        if model.phase != .ready {
            RedisModulePhaseView(phase: model.phase, noun: model.kind.noun) { Task { await model.reload() } }
        } else {
            VStack(spacing: 0) {
                RedisModuleBar {
                    Picker("Action", selection: $model.action) {
                        ForEach(model.actions) { Text(title(of: $0)).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Spacer(minLength: 8)
                    BarButton(symbol: "arrow.clockwise", help: "Read the \(model.kind.noun) again") { Task { await model.reload() } }
                }
                RedisModuleNoticeLine(notice: $model.notice)
                RedisModuleSummary(facts: model.facts)
                    .padding(10)
                Divider()
                if model.action == .topItems {
                    topItems
                } else {
                    actionPane
                }
            }
            .background(Theme.canvas)
        }
    }

    private func title(of action: RedisProbabilisticModel.Action) -> String {
        switch action {
        case .add: model.kind == .tDigest ? "Add Values" : "Add"
        case .check: model.kind == .countMin ? "Counts" : "Check"
        default: action.rawValue
        }
    }

    private var explanation: String {
        switch (model.kind, model.action) {
        case (.bloom, .add): "Items added can’t be removed. A filter that’s full grows, unless it was made not to."
        case (.bloom, .check): "A Bloom filter’s “not added” is certain; its “probably added” can, rarely, be wrong."
        case (.cuckoo, .add): "A cuckoo filter counts copies: adding an item twice adds two copies, unless only missing items are added."
        case (.cuckoo, .check): "“Not added” is certain; “probably added” can, rarely, be wrong."
        case (.cuckoo, .delete): "Delete only items that were added: deleting one that wasn’t can delete another item that shares its fingerprint."
        case (.countMin, .increment), (.topK, .increment): "Each line is an item, then a space and how much to add to its count."
        case (.countMin, .check): "An estimate is never below the true count, and is above it by at most the sketch’s error."
        case (.topK, .add): "Each item adds 1 to its count; an item whose count climbs high enough pushes the least frequent one out of the list."
        case (.topK, .check): "Whether each item is among the items the list keeps."
        case (.tDigest, .add): "Values are numbers; the digest keeps a summary of them, not the values themselves."
        case (.tDigest, .quantiles): "The value below which a fraction of the values fall: 0.5 is the median, 0.99 the 99th percentile."
        case (.tDigest, .cumulative): "The fraction of the values at or below each value."
        case (.tDigest, .ranks): "How many values are below each value, counted from the smallest and from the largest."
        default: ""
        }
    }

    private var actionPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !explanation.isEmpty {
                Text(explanation).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            RedisModuleTextArea(text: $model.input, placeholder: model.placeholder, minHeight: 90)
                .frame(maxHeight: 160)
            HStack(spacing: 10) {
                if model.kind == .cuckoo, model.action == .add {
                    Toggle("Only items that probably aren’t there", isOn: $model.onlyIfMissing).toggleStyle(.checkbox)
                }
                Spacer()
                if model.action.changes {
                    Button(model.runTitle) { Task { await model.run() } }
                        .disabled(!model.canEdit || model.isWorking || model.inputProblem != nil)
                        .help(model.readOnlyHelp ?? model.inputProblem ?? "")
                        .keyboardShortcut(.return, modifiers: .command)
                } else {
                    Button(model.runTitle) { Task { await model.run() } }
                        .disabled(model.inputProblem != nil)
                        .help(model.inputProblem ?? "")
                        .keyboardShortcut(.return, modifiers: .command)
                }
            }
            .font(.db(12))
            answersTable
        }
        .padding(10)
    }

    @ViewBuilder private var answersTable: some View {
        if model.answers.isEmpty {
            Text(model.action.changes ? "What each item did shows here." : "The answers show here.")
                .font(.db(12))
                .foregroundStyle(Theme.textTertiary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.surface))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.divider))
        } else {
            Table(model.answers) {
                TableColumn(model.kind == .tDigest ? "Asked" : "Item") { answer in
                    Text(answer.subject).font(.code(12)).lineLimit(1).help(answer.subject)
                }
                .width(min: 120, ideal: 220)
                TableColumn("Answer") { answer in
                    Label {
                        Text(answer.answer)
                    } icon: {
                        if let yes = answer.isYes {
                            Image(systemName: yes ? "checkmark.circle.fill" : "xmark.circle")
                                .foregroundStyle(yes ? Theme.success : Theme.textTertiary)
                        }
                    }
                    .lineLimit(1)
                    .help(answer.answer)
                }
                .width(min: 160, ideal: 320)
            }
            .font(.db(12))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.divider))
        }
    }

    private struct ItemRow: Identifiable {
        let id: Int
        let item: RedisTopKItem
    }

    @ViewBuilder private var topItems: some View {
        if model.topItems.isEmpty {
            EmptyStateView(symbol: "list.number", title: "No Items Yet", message: "Items show here, most frequent first, as they’re added.")
                .background(Theme.surface)
        } else {
            Table(model.topItems.enumerated().map { ItemRow(id: $0.offset, item: $0.element) }) {
                TableColumn("#") { row in Text("\(row.id + 1)").monospacedDigit().foregroundStyle(Theme.textTertiary) }
                    .width(min: 24, ideal: 36, max: 50)
                TableColumn("Item") { row in Text(model.shownItem(row.item)).font(.code(12)).lineLimit(1) }
                    .width(min: 120, ideal: 260)
                TableColumn("Estimated Count") { row in Text(row.item.count.map { $0.formatted() } ?? "—").monospacedDigit() }
                    .width(min: 80, ideal: 120)
            }
            .font(.db(12))
            .contextMenu(forSelectionType: Int.self) { rows in
                if let row = rows.first, model.topItems.indices.contains(row) {
                    Button("Copy Item") { model.copy(model.shownItem(model.topItems[row]), saying: "the item") }
                }
            }
        }
    }
}
