import PuggleDBKit
import SwiftUI

/// The editor for a stream: its entries in pages of 500 (newest first), in a range by ID or by time, with a column per
/// field name; adding, deleting and trimming entries; and its consumer groups, their consumers and pending entries,
/// with claiming and acknowledging.
struct RedisStreamValueView: View {
    let context: RedisKeyContext

    var body: some View {
        RedisModuleHost(context: context, make: RedisStreamModel.init) { model in
            RedisStreamEditor(model: model)
        }
    }
}

private struct RedisStreamEditor: View {
    @Bindable var model: RedisStreamModel

    var body: some View {
        if model.phase != .ready {
            RedisModulePhaseView(phase: model.phase, noun: "stream") { Task { await model.reload() } }
        } else {
            VStack(spacing: 0) {
                RedisModuleBar {
                    Picker("Show", selection: Binding(get: { model.pane }, set: { pane in Task { await model.show(pane) } })) {
                        ForEach(RedisStreamModel.Pane.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Spacer(minLength: 8)
                    switch model.pane {
                    case .entries:
                        RedisModuleEditButton(title: "Add Entry…", symbol: "plus", help: "Add an entry to the stream", editor: model) {
                            RedisStreamSheets.addEntry(model)
                        }
                        RedisModuleEditButton(title: "Delete", symbol: "trash", help: "Delete the selected entries", editor: model,
                                              isDisabled: model.selection.isEmpty) {
                            Task { await model.deleteEntries(model.selectedEntries.map(\.id)) }
                        }
                        RedisModuleEditButton(title: "Trim…", symbol: "scissors", help: "Remove the oldest entries", editor: model) {
                            RedisStreamSheets.trim(model)
                        }
                    case .groups:
                        RedisModuleEditButton(title: "New Group…", symbol: "plus", help: "Make a consumer group", editor: model) {
                            RedisStreamSheets.newGroup(model)
                        }
                        RedisModuleEditButton(title: "Set ID…", symbol: "arrow.uturn.backward", help: "Move the selected group’s last delivered ID",
                                              editor: model, isDisabled: model.group == nil) {
                            RedisStreamSheets.setLastDeliveredID(model)
                        }
                        RedisModuleEditButton(title: "Delete Group", symbol: "trash", help: "Delete the selected group and its consumers", editor: model,
                                              isDisabled: model.group == nil) {
                            if let name = model.selectedGroup { Task { await model.deleteGroup(name) } }
                        }
                    }
                    BarDivider()
                    BarButton(symbol: "arrow.clockwise", help: "Read the stream again") { Task { await model.reload() } }
                }
                RedisModuleNoticeLine(notice: $model.notice)
                switch model.pane {
                case .entries: RedisStreamEntriesPane(model: model)
                case .groups: RedisStreamGroupsPane(model: model)
                }
            }
            .background(Theme.surface)
        }
    }
}

// MARK: Entries

private struct RedisStreamEntriesPane: View {
    @Bindable var model: RedisStreamModel

    var body: some View {
        VStack(spacing: 0) {
            rangeBar
            Divider()
            if model.entries.isEmpty {
                EmptyStateView(symbol: "list.bullet.rectangle", title: model.isRangeNarrowed ? "No Entries in This Range" : "No Entries",
                               message: model.isRangeNarrowed ? "Widen the range, or show the whole stream." : "The stream is empty. Entries you add show here.")
                    .background(Theme.surface)
            } else {
                RedisStreamEntriesTable(model: model, revision: model.entriesRevision, format: model.context.format, selection: model.selection)
            }
            RedisModuleStatusBar {
                Text(model.entriesSummary).monospacedDigit()
                if let last = model.info?.lastGeneratedID {
                    Text("Last ID \(last.description)").foregroundStyle(Theme.textTertiary).help("The ID of the last entry ever added: a new entry’s ID must be greater.")
                }
                Spacer()
                if model.isLoadingMore { ProgressView().controlSize(.mini) }
                if model.nextRange != nil {
                    Button("Load \(model.pageSize.formatted()) More") { Task { await model.loadMore() } }
                        .buttonStyle(.link)
                        .disabled(model.isLoadingMore)
                }
            }
        }
    }

    private var rangeBar: some View {
        HStack(spacing: 8) {
            Picker("Range", selection: $model.rangeKind) {
                ForEach(RedisStreamModel.RangeKind.allCases) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .onChange(of: model.rangeKind) { _, kind in
                if kind == .times { model.prepareTimes() }
                if kind == .all { Task { await model.applyRange() } }
            }
            switch model.rangeKind {
            case .all:
                EmptyView()
            case .ids:
                TextField("From", text: $model.startID, prompt: Text("- (first)"))
                    .font(.code(11.5))
                    .frame(minWidth: 110, maxWidth: 180)
                    .onSubmit { Task { await model.applyRange() } }
                    .accessibilityLabel("From entry ID")
                Text("to").foregroundStyle(Theme.textSecondary)
                TextField("To", text: $model.endID, prompt: Text("+ (last)"))
                    .font(.code(11.5))
                    .frame(minWidth: 110, maxWidth: 180)
                    .onSubmit { Task { await model.applyRange() } }
                    .accessibilityLabel("To entry ID")
                Button("Show") { Task { await model.applyRange() } }
            case .times:
                DatePicker("From", selection: $model.startTime, displayedComponents: [.date, .hourAndMinute])
                    .labelsHidden()
                    .environment(\.timeZone, RedisModuleFormat.timeZone(for: model.context))
                    .accessibilityLabel("From")
                Text("to").foregroundStyle(Theme.textSecondary)
                DatePicker("To", selection: $model.endTime, displayedComponents: [.date, .hourAndMinute])
                    .labelsHidden()
                    .environment(\.timeZone, RedisModuleFormat.timeZone(for: model.context))
                    .accessibilityLabel("To")
                Button("Show") { Task { await model.applyRange() } }
            }
            Spacer(minLength: 8)
            if model.isRangeNarrowed {
                Button("Show All") { Task { await model.resetRange() } }
                    .buttonStyle(.link)
            }
            Picker("Order", selection: Binding(get: { model.order }, set: { order in Task { await model.setOrder(order) } })) {
                Text("Newest First").tag(RedisStreamOrder.descending)
                Text("Oldest First").tag(RedisStreamOrder.ascending)
            }
            .labelsHidden()
            .fixedSize()
        }
        .font(.db(12))
        .controlSize(.small)
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(Theme.surface)
    }
}

// MARK: Consumer groups

private struct RedisStreamGroupsPane: View {
    @Bindable var model: RedisStreamModel

    var body: some View {
        if !model.groupsLoaded {
            VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Reading the consumer groups…").font(.db(12)).foregroundStyle(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.surface)
        } else if model.groups.isEmpty {
            EmptyStateView(symbol: "person.3", title: "No Consumer Groups",
                           message: "A consumer group shares out the stream’s entries among its consumers and remembers what they’ve acknowledged.",
                           buttonTitle: model.canEdit ? "New Group…" : nil, action: model.canEdit ? { RedisStreamSheets.newGroup(model) } : nil)
                .background(Theme.surface)
        } else {
            // A stream has few groups: their table is as tall as five of them at most, and the selected group's
            // consumers or pending entries have the rest.
            VStack(spacing: 0) {
                groupsTable
                    .frame(height: 34 + 36 * CGFloat(min(max(model.groups.count, 1), 5)))
                Divider()
                RedisStreamGroupDetails(model: model)
            }
        }
    }

    private var groupsTable: some View {
        Table(model.groups, selection: Binding(get: { model.selectedGroup }, set: { name in Task { await model.selectGroup(name) } })) {
            TableColumn("Group") { group in
                Text(RedisKey(group.name).text).font(.code(12, .medium)).lineLimit(1)
            }
            .width(min: 90, ideal: 140)
            TableColumn("Consumers") { group in Text(group.consumerCount.formatted()).monospacedDigit() }
                .width(min: 60, ideal: 75)
            TableColumn("Pending") { group in
                Text(group.pendingCount.formatted())
                    .monospacedDigit()
                    .foregroundStyle(group.pendingCount > 0 ? Theme.warning : Theme.textPrimary)
                    .help(pendingHelp(group))
            }
            .width(min: 50, ideal: 70)
            TableColumn("Last Delivered") { group in
                RedisStreamIDLabel(id: group.lastDeliveredID, context: model.context)
            }
            .width(min: 120, ideal: 180)
            TableColumn("Entries Read") { group in
                Text(group.entriesRead.map { $0.formatted() } ?? "—").monospacedDigit().foregroundStyle(Theme.textSecondary)
                    .help(group.entriesRead == nil ? "The server can’t tell (it needs Redis 7.0 or later)." : "How many entries the group has read.")
            }
            .width(min: 60, ideal: 90)
            TableColumn("Lag") { group in
                Text(group.lag.map { $0.formatted() } ?? "—").monospacedDigit()
                    .foregroundStyle((group.lag ?? 0) > 0 ? Theme.warning : Theme.textSecondary)
                    .help(group.lag == nil ? "The server can’t tell how many entries are still to be delivered." : "Entries still to be delivered to the group.")
            }
            .width(min: 40, ideal: 60)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: Data.self) { names in
            if let name = names.first {
                Button("Set Last Delivered ID…") {
                    Task {
                        await model.selectGroup(name)
                        RedisStreamSheets.setLastDeliveredID(model)
                    }
                }
                .disabled(!model.canEdit)
                Button("Copy Group Name") { model.copy(RedisKey(name).text, saying: "the group’s name") }
                Divider()
                Button("Delete Group…") { Task { await model.deleteGroup(name) } }
                    .disabled(!model.canEdit)
            }
        }
        .onDeleteCommand {
            if model.canEdit, let name = model.selectedGroup { Task { await model.deleteGroup(name) } }
        }
    }

    private func pendingHelp(_ group: RedisStreamGroup) -> String {
        guard let summary = group.pending, let low = summary.smallestID, let high = summary.greatestID else {
            return group.pendingCount == 0 ? "Nothing is pending." : "\(group.pendingCount.formatted()) pending"
        }
        let span = [low.date, high.date].compactMap { $0.map { RedisModuleFormat.timestamp($0, in: model.context) } }.joined(separator: " to ")
        return "\(RedisModuleFormat.count(summary.count, "pending entry", "pending entries")): \(low) to \(high)" + (span.isEmpty ? "" : " (\(span))")
    }
}

/// An entry ID with its time above it, written as Settings write Redis timestamps.
private struct RedisStreamIDLabel: View {
    let id: RedisStreamID
    let context: RedisKeyContext

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let date = id.date, id != .zero {
                Text(RedisModuleFormat.timestamp(date, in: context)).font(.db(10.5)).foregroundStyle(Theme.textSecondary)
            }
            Text(id == .zero ? "0-0 (nothing yet)" : id.description).font(.code(11.5))
        }
        .lineLimit(1)
        .help(id.date.map { "\(id), added \(RedisModuleFormat.timestamp($0, in: context))" } ?? id.description)
    }
}

/// The selected group's consumers, or its pending entries.
private struct RedisStreamGroupDetails: View {
    @Bindable var model: RedisStreamModel

    var body: some View {
        VStack(spacing: 0) {
            RedisModuleBar(height: 34) {
                Picker("Show", selection: Binding(get: { model.groupPane }, set: { pane in Task { await model.showGroupPane(pane) } })) {
                    ForEach(RedisStreamModel.GroupPane.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .controlSize(.small)
                if let group = model.group {
                    Text("of “\(RedisKey(group.name).text)”").font(.db(12)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                switch model.groupPane {
                case .consumers:
                    RedisModuleEditButton(title: "Remove", symbol: "person.badge.minus", help: "Remove the selected consumer from the group", editor: model,
                                          isDisabled: model.selectedConsumers.count != 1) {
                        if let name = model.selectedConsumers.first { Task { await model.deleteConsumer(name) } }
                    }
                case .pending:
                    Picker("Consumer", selection: Binding(get: { model.pendingConsumer }, set: { name in Task { await model.filterPending(by: name) } })) {
                        Text("Every Consumer").tag(Data?.none)
                        ForEach(model.consumers) { consumer in
                            Text(RedisKey(consumer.name).text).tag(Optional(consumer.name))
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .controlSize(.small)
                    RedisModuleEditButton(title: "Claim…", symbol: "arrow.right.circle", help: "Give the selected entries to another consumer",
                                          editor: model, isDisabled: model.selectedPending.isEmpty) {
                        RedisStreamSheets.claim(model)
                    }
                    RedisModuleEditButton(title: "Acknowledge", symbol: "checkmark.circle", help: "Take the selected entries off the pending list",
                                          editor: model, isDisabled: model.selectedPending.isEmpty) {
                        Task { await model.acknowledge(model.pending.filter { model.selectedPending.contains($0.id) }.map(\.id)) }
                    }
                }
            }
            switch model.groupPane {
            case .consumers: consumersTable
            case .pending: pendingTable
            }
        }
    }

    @ViewBuilder private var consumersTable: some View {
        if model.consumers.isEmpty {
            EmptyStateView(symbol: "person", title: "No Consumers", message: "A consumer joins the group the first time it reads from it.")
                .background(Theme.surface)
        } else {
            Table(model.consumers, selection: $model.selectedConsumers) {
                TableColumn("Consumer") { consumer in Text(RedisKey(consumer.name).text).font(.code(12, .medium)).lineLimit(1) }
                    .width(min: 90, ideal: 160)
                TableColumn("Pending") { consumer in
                    Text(consumer.pendingCount.formatted()).monospacedDigit()
                        .foregroundStyle(consumer.pendingCount > 0 ? Theme.warning : Theme.textPrimary)
                }
                .width(min: 50, ideal: 70)
                TableColumn("Idle") { consumer in
                    Text(RedisModuleFormat.duration(milliseconds: consumer.idleMilliseconds)).monospacedDigit().foregroundStyle(Theme.textSecondary)
                        .help("Since it last read, claimed or was added.")
                }
                .width(min: 60, ideal: 90)
                TableColumn("Inactive") { consumer in
                    Text(inactive(consumer)).monospacedDigit().foregroundStyle(Theme.textSecondary)
                        .help("Since it last read successfully" + (consumer.inactivity == nil ? " (Redis 7.2 and later say)." : "."))
                }
                .width(min: 60, ideal: 90)
            }
            .font(.db(12))
            .contextMenu(forSelectionType: Data.self) { names in
                if let name = names.first {
                    Button("Show Its Pending Entries") {
                        Task {
                            await model.showGroupPane(.pending)
                            await model.filterPending(by: name)
                        }
                    }
                    Button("Copy Consumer Name") { model.copy(RedisKey(name).text, saying: "the consumer’s name") }
                    Divider()
                    Button("Remove Consumer…") { Task { await model.deleteConsumer(name) } }
                        .disabled(!model.canEdit)
                }
            }
            .onDeleteCommand {
                if model.canEdit, model.selectedConsumers.count == 1, let name = model.selectedConsumers.first { Task { await model.deleteConsumer(name) } }
            }
        }
    }

    private func inactive(_ consumer: RedisStreamConsumer) -> String {
        switch consumer.inactivity {
        case .neverRead?: "Never read"
        case .milliseconds(let value)?: RedisModuleFormat.duration(milliseconds: value)
        case nil: "—"
        }
    }

    @ViewBuilder private var pendingTable: some View {
        if model.pending.isEmpty {
            EmptyStateView(symbol: "checkmark.circle", title: "Nothing Pending",
                           message: model.pendingConsumer == nil ? "Every entry delivered to the group has been acknowledged." : "This consumer has acknowledged every entry delivered to it.")
                .background(Theme.surface)
        } else {
            VStack(spacing: 0) {
                Table(model.pending, selection: $model.selectedPending) {
                    TableColumn("Entry ID") { entry in RedisStreamIDLabel(id: entry.id, context: model.context) }
                        .width(min: 120, ideal: 180)
                    TableColumn("Consumer") { entry in Text(RedisKey(entry.consumer).text).font(.code(12)).lineLimit(1) }
                        .width(min: 80, ideal: 120)
                    TableColumn("Last Delivered") { entry in
                        Text(RedisModuleFormat.timestamp(entry.lastDelivered(), in: model.context)).monospacedDigit().foregroundStyle(Theme.textSecondary)
                            .help("Counted back from now by how long it has been idle.")
                    }
                    .width(min: 110, ideal: 170)
                    TableColumn("Idle") { entry in
                        Text(RedisModuleFormat.duration(milliseconds: entry.idleMilliseconds)).monospacedDigit()
                            .help("Since it was last delivered.")
                    }
                    .width(min: 50, ideal: 80)
                    TableColumn("Deliveries") { entry in
                        Text(entry.deliveryCount.formatted()).monospacedDigit()
                            .foregroundStyle(entry.deliveryCount > 1 ? Theme.warning : Theme.textPrimary)
                            .help("How many times it has been delivered.")
                    }
                    .width(min: 50, ideal: 70)
                }
                .font(.db(12))
                .contextMenu(forSelectionType: RedisStreamID.self) { ids in
                    if !ids.isEmpty {
                        Button(ids.count == 1 ? "Claim…" : "Claim \(ids.count.formatted()) Entries…") {
                            model.selectedPending = ids
                            RedisStreamSheets.claim(model)
                        }
                        .disabled(!model.canEdit)
                        Button(ids.count == 1 ? "Acknowledge" : "Acknowledge \(ids.count.formatted()) Entries") {
                            Task { await model.acknowledge(Array(ids).sorted()) }
                        }
                        .disabled(!model.canEdit)
                        Divider()
                        Button(ids.count == 1 ? "Copy Entry ID" : "Copy Entry IDs") {
                            model.copy(ids.sorted().map(\.description).joined(separator: "\n"), saying: ids.count == 1 ? "the entry ID" : "the entry IDs")
                        }
                    }
                }
                RedisModuleStatusBar {
                    Text("\(RedisModuleFormat.count(model.pending.count, "pending entry", "pending entries"))" + (model.pendingNext == nil ? "" : " so far"))
                        .monospacedDigit()
                    Spacer()
                    if model.pendingNext != nil {
                        Button("Load \(model.pageSize.formatted()) More") { Task { await model.loadMorePending() } }
                            .buttonStyle(.link)
                    }
                }
            }
        }
    }
}
