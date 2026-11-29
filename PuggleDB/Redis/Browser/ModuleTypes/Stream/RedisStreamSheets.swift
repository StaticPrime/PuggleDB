import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The stream editor's sheets: Add Entry, Trim, New Group and Set Last Delivered ID, Claim, and an entry in full.
@MainActor
enum RedisStreamSheets {
    static func addEntry(_ model: RedisStreamModel) {
        let state = RedisStreamAddEntryState(model: model)
        RedisModuleSheet.show("Add Entry", over: model.context.hostWindow) { closer in
            RedisStreamAddEntryView(state: state, close: closer.close)
        }
    }

    static func trim(_ model: RedisStreamModel) {
        let state = RedisStreamTrimState(model: model)
        RedisModuleSheet.show("Trim Stream", over: model.context.hostWindow) { closer in
            RedisStreamTrimView(state: state, close: closer.close)
        }
    }

    static func newGroup(_ model: RedisStreamModel) {
        let state = RedisStreamGroupState(model: model, group: nil)
        RedisModuleSheet.show("New Consumer Group", over: model.context.hostWindow) { closer in
            RedisStreamGroupView(state: state, close: closer.close)
        }
    }

    static func setLastDeliveredID(_ model: RedisStreamModel) {
        guard let group = model.group else { return }
        let state = RedisStreamGroupState(model: model, group: group)
        RedisModuleSheet.show("Set Last Delivered ID", over: model.context.hostWindow) { closer in
            RedisStreamGroupView(state: state, close: closer.close)
        }
    }

    static func claim(_ model: RedisStreamModel) {
        let ids = model.pending.filter { model.selectedPending.contains($0.id) }.map(\.id)
        guard !ids.isEmpty else { return }
        let state = RedisStreamClaimState(model: model, ids: ids)
        RedisModuleSheet.show("Claim Entries", over: model.context.hostWindow) { closer in
            RedisStreamClaimView(state: state, close: closer.close)
        }
    }

    static func show(_ entry: RedisStreamEntry, of model: RedisStreamModel) {
        RedisModuleSheet.show("Entry \(entry.id)", over: model.context.hostWindow) { closer in
            RedisStreamEntryView(model: model, entry: entry, close: closer.close)
        }
    }
}

// MARK: Add Entry

/// Add Entry's form: the ID (`*`, `ms`, `ms-seq` or `ms-*`) checked against the stream's last ID, and field and value
/// rows.
@MainActor
@Observable
final class RedisStreamAddEntryState {
    struct Row: Identifiable {
        let id = UUID()
        var name = ""
        var value = ""
    }

    let model: RedisStreamModel
    var idText = "*"
    var rows = [Row()]
    private(set) var isWorking = false

    init(model: RedisStreamModel) {
        self.model = model
    }

    /// The ID as typed, when it's one `XADD` takes.
    var newID: RedisStreamNewID? { RedisStreamNewID(idText) }

    /// Why the entry can't be added yet, or nil.
    var problem: String? {
        guard let id = newID else {
            return idText.trimmingCharacters(in: .whitespaces).isEmpty ? "Enter an ID, or * to let Redis choose one."
                : RedisStreamError.invalidID(idText).localizedDescription
        }
        if let problem = id.problem(after: model.info?.lastGeneratedID, version: model.context.session?.server.version) {
            return problem.localizedDescription
        }
        let filled = rows.filter { !$0.name.isEmpty || !$0.value.isEmpty }
        if filled.isEmpty { return RedisStreamError.noFields.localizedDescription }
        if filled.contains(where: { $0.name.isEmpty }) { return "Every field needs a name." }
        return nil
    }

    /// The fields to add, as bytes (with the ASCII format, `\xHH` stands for other bytes).
    func fields() throws -> [RedisStreamField] {
        let format = model.context.format
        return try rows.filter { !$0.name.isEmpty || !$0.value.isEmpty }.map { row in
            RedisStreamField(name: try RedisModuleInput.bytes(row.name, format: format), value: try RedisModuleInput.bytes(row.value, format: format))
        }
    }

    /// Adds the entry; true when it was added.
    func save() async -> Bool {
        guard problem == nil, let id = newID else { return false }
        let fields: [RedisStreamField]
        do {
            fields = try self.fields()
        } catch {
            model.notice = .error(OpenConnection.message(error))
            return false
        }
        isWorking = true
        defer { isWorking = false }
        return await model.addEntry(id: id, fields: fields)
    }
}

private struct RedisStreamAddEntryView: View {
    @Bindable var state: RedisStreamAddEntryState
    let close: () -> Void

    var body: some View {
        RedisModuleForm(title: "Add an Entry to “\(state.model.context.key.text)”",
                        problem: state.problem, action: "Add Entry", canSave: state.problem == nil, isWorking: state.isWorking, width: 560,
                        cancel: close, save: { Task { if await state.save() { close() } } }) {
            Form {
                TextField("Entry ID:", text: $state.idText, prompt: Text("*"))
                    .font(.code(12))
                Text("* lets Redis choose the ID from its clock. An ID you choose, such as 1700000000000-0, must be greater than the stream’s last"
                     + (state.model.info?.lastGeneratedID.map { ", \($0)." } ?? "."))
                    .font(.db(11))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .formStyle(.columns)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Field").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Value").frame(maxWidth: .infinity, alignment: .leading)
                    Color.clear.frame(width: 24)
                }
                .font(.db(11, .medium))
                .foregroundStyle(Theme.textSecondary)
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach($state.rows) { $row in
                            HStack {
                                TextField("Name", text: $row.name).font(.code(12))
                                TextField("Value", text: $row.value).font(.code(12))
                                IconButton(symbol: "minus.circle", help: "Remove this field", size: 24, iconSize: 12, isDisabled: state.rows.count == 1) {
                                    state.rows.removeAll { $0.id == row.id }
                                }
                            }
                        }
                    }
                }
                .frame(minHeight: 60, maxHeight: 220)
                Button {
                    state.rows.append(RedisStreamAddEntryState.Row())
                } label: {
                    Label("Add Field", systemImage: "plus")
                }
                if state.model.context.format == .ascii {
                    RedisModuleNote(text: "With the ASCII format, write other bytes as \\xHH.")
                }
            }
        }
    }
}

// MARK: Trim

/// Trim's form: keep the newest entries (`MAXLEN`) or remove those before an ID (`MINID`), exactly or roughly, with a
/// limit for a rough trim.
@MainActor
@Observable
final class RedisStreamTrimState {
    enum Strategy: String, CaseIterable, Identifiable {
        case length = "Keep the newest entries"
        case id = "Remove entries before an ID"
        var id: Self { self }
    }

    let model: RedisStreamModel
    var strategy = Strategy.length
    var lengthText = ""
    var idText = ""
    var approximate = false
    var limitText = ""
    private(set) var isWorking = false

    init(model: RedisStreamModel) {
        self.model = model
        lengthText = String(max(0, (model.info?.length ?? 0) / 2))
    }

    /// Whether the server takes `MINID` and `LIMIT` (6.2 and later).
    var takesNewerOptions: Bool { (model.context.session?.server.version ?? RedisVersion(0)) >= RedisVersion(6, 2) }

    /// The trim, when what's typed makes one.
    var trim: RedisStreamTrim? {
        let limit = approximate ? RedisModuleInput.integer(limitText).map(Int.init) : nil
        switch strategy {
        case .length:
            guard let length = RedisModuleInput.integer(lengthText), length >= 0 else { return nil }
            return RedisStreamTrim(.maximumLength(Int(length)), approximate: approximate, limit: limit)
        case .id:
            guard let id = RedisStreamID(idText) else { return nil }
            return RedisStreamTrim(.minimumID(id), approximate: approximate, limit: limit)
        }
    }

    var problem: String? {
        switch strategy {
        case .length:
            guard let length = RedisModuleInput.integer(lengthText), length >= 0 else { return "Enter how many entries to keep: 0 or more." }
        case .id:
            if !takesNewerOptions { return "Trimming by ID needs Redis 6.2 or later." }
            guard RedisStreamID(idText) != nil else { return "Enter an entry ID, such as 1700000000000-0." }
        }
        if approximate, !limitText.trimmingCharacters(in: .whitespaces).isEmpty {
            if !takesNewerOptions { return "A limit needs Redis 6.2 or later." }
            guard let limit = RedisModuleInput.integer(limitText), limit > 0 else { return "A limit must be at least 1." }
        }
        return nil
    }

    func save() async -> Bool {
        guard problem == nil, let trim else { return false }
        isWorking = true
        defer { isWorking = false }
        return await model.trim(trim)
    }
}

private struct RedisStreamTrimView: View {
    @Bindable var state: RedisStreamTrimState
    let close: () -> Void

    var body: some View {
        RedisModuleForm(title: "Trim “\(state.model.context.key.text)”",
                        message: "Trimming removes the oldest entries. The stream has \(RedisModuleFormat.count(state.model.info?.length ?? 0, "entry", "entries")).",
                        problem: state.problem, action: "Trim", isDestructive: true, canSave: state.problem == nil, isWorking: state.isWorking,
                        cancel: close, save: { Task { if await state.save() { close() } } }) {
            Form {
                Picker("Trim:", selection: $state.strategy) {
                    ForEach(RedisStreamTrimState.Strategy.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.radioGroup)
                switch state.strategy {
                case .length: TextField("Entries to keep:", text: $state.lengthText).frame(width: 260)
                case .id: TextField("Before ID:", text: $state.idText, prompt: Text("1700000000000-0")).font(.code(12)).frame(width: 320)
                }
                Toggle("Trim roughly, which is much faster (whole internal nodes only, so a few more entries may stay)", isOn: $state.approximate)
                    .toggleStyle(.checkbox)
                if state.approximate {
                    TextField("At most:", text: $state.limitText, prompt: Text("No limit")).frame(width: 260)
                        .help("The most entries one trim removes (Redis 6.2 and later).")
                }
            }
            .formStyle(.columns)
        }
    }
}

// MARK: Groups

/// New Group's form (a name, where it starts reading) and Set Last Delivered ID's (where it reads on from), each with
/// how many entries the group has read, so its lag is right (Redis 7.0 and later).
@MainActor
@Observable
final class RedisStreamGroupState {
    let model: RedisStreamModel
    /// The group whose ID is set; nil for a new group.
    let group: RedisStreamGroup?
    var name = ""
    var startText: String
    var entriesReadText = ""
    private(set) var isWorking = false

    init(model: RedisStreamModel, group: RedisStreamGroup?) {
        self.model = model
        self.group = group
        startText = group.map { $0.lastDeliveredID.description } ?? "$"
    }

    /// Whether the server takes `ENTRIESREAD` (7.0 and later).
    var takesEntriesRead: Bool { (model.context.session?.server.version ?? RedisVersion(0)) >= RedisVersion(7) }

    var problem: String? {
        if group == nil {
            if name.isEmpty { return "Enter the group’s name." }
            if model.groups.contains(where: { $0.name == Data(name.utf8) }) { return "The stream already has a group named “\(name)”." }
        }
        if RedisStreamGroupStart(startText) == nil { return "Enter $ for new entries only, 0 for the whole stream, or an entry ID." }
        if !entriesReadText.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let count = RedisModuleInput.integer(entriesReadText), count >= 0 else { return "Entries read must be 0 or more." }
        }
        return nil
    }

    func save() async -> Bool {
        guard problem == nil, let start = RedisStreamGroupStart(startText) else { return false }
        let entriesRead = takesEntriesRead ? RedisModuleInput.integer(entriesReadText).map(Int.init) : nil
        isWorking = true
        defer { isWorking = false }
        if let group {
            return await model.setLastDeliveredID(of: group.name, to: start, entriesRead: entriesRead)
        }
        return await model.createGroup(Data(name.utf8), start: start, entriesRead: entriesRead)
    }
}

private struct RedisStreamGroupView: View {
    @Bindable var state: RedisStreamGroupState
    let close: () -> Void

    var body: some View {
        RedisModuleForm(title: state.group.map { "Set the Last Delivered ID of “\(RedisKey($0.name).text)”" } ?? "New Consumer Group",
                        message: state.group == nil ? "A consumer group delivers each entry to one of its consumers, and remembers what they’ve acknowledged." : "The group’s consumers read on from after this ID.",
                        problem: state.problem, action: state.group == nil ? "Create Group" : "Set ID", canSave: state.problem == nil, isWorking: state.isWorking,
                        cancel: close, save: { Task { if await state.save() { close() } } }) {
            Form {
                if state.group == nil {
                    TextField("Name:", text: $state.name, prompt: Text("billing"))
                }
                TextField(state.group == nil ? "Start after:" : "Read on after:", text: $state.startText).font(.code(12)).frame(width: 320)
                Text("$ delivers only entries added from now on; 0 delivers the whole stream; an ID delivers the entries after it.")
                    .font(.db(11))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if state.takesEntriesRead {
                    TextField("Entries read:", text: $state.entriesReadText, prompt: Text("Optional")).frame(width: 260)
                        .help("How many entries the group has read, so its lag is right. Leave it empty if you don’t know.")
                }
            }
            .formStyle(.columns)
        }
    }
}

// MARK: Claim

/// Claim's form: the consumer to give the selected pending entries to, and how long they must have been idle.
@MainActor
@Observable
final class RedisStreamClaimState {
    let model: RedisStreamModel
    let ids: [RedisStreamID]
    var consumer: String
    var minimumIdleText = "0"
    private(set) var isWorking = false

    init(model: RedisStreamModel, ids: [RedisStreamID]) {
        self.model = model
        self.ids = ids
        // The consumer with the fewest pending entries that doesn't hold them all already.
        let owners = Set(model.pending.filter { ids.contains($0.id) }.map(\.consumer))
        let others = model.consumers.filter { owners.count != 1 || !owners.contains($0.name) }
        let choice = others.min { ($0.pendingCount, RedisKey($0.name)) < ($1.pendingCount, RedisKey($1.name)) } ?? model.consumers.first
        consumer = choice.map { RedisKey($0.name).text } ?? ""
    }

    var problem: String? {
        if consumer.isEmpty { return "Enter the consumer to give the entries to." }
        guard let idle = RedisModuleInput.integer(minimumIdleText), idle >= 0 else { return "The minimum idle time must be 0 or more milliseconds." }
        return nil
    }

    func save() async -> Bool {
        guard problem == nil, let idle = RedisModuleInput.integer(minimumIdleText) else { return false }
        isWorking = true
        defer { isWorking = false }
        return await model.claim(ids, to: Data(consumer.utf8), minimumIdle: idle)
    }
}

private struct RedisStreamClaimView: View {
    @Bindable var state: RedisStreamClaimState
    let close: () -> Void

    var body: some View {
        RedisModuleForm(title: state.ids.count == 1 ? "Claim the Entry \(state.ids[0])" : "Claim \(state.ids.count.formatted()) Entries",
                        message: "Claiming gives pending entries to another consumer of the group, to process them instead.",
                        problem: state.problem, action: "Claim", canSave: state.problem == nil, isWorking: state.isWorking,
                        cancel: close, save: { Task { if await state.save() { close() } } }) {
            Form {
                LabeledContent("To consumer:") {
                    HStack(spacing: 4) {
                        TextField("Consumer", text: $state.consumer).labelsHidden()
                        Menu {
                            ForEach(state.model.consumers) { consumer in
                                Button("\(RedisKey(consumer.name).text) (\(RedisModuleFormat.count(consumer.pendingCount, "pending", "pending")))") {
                                    state.consumer = RedisKey(consumer.name).text
                                }
                            }
                        } label: {
                            Image(systemName: "person.2")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help("Choose one of the group’s consumers")
                        .accessibilityLabel("Choose a consumer")
                    }
                    .frame(width: 300)
                }
                TextField("Idle at least:", text: $state.minimumIdleText).frame(width: 200)
                Text("Milliseconds. Entries delivered more recently than this stay with their consumer.")
                    .font(.db(11))
                    .foregroundStyle(Theme.textSecondary)
            }
            .formStyle(.columns)
        }
    }
}

// MARK: An entry in full

/// An entry's fields and whole values, as the Format menu shows them, with copying.
private struct RedisStreamEntryView: View {
    let model: RedisStreamModel
    let entry: RedisStreamEntry
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.id.description).font(.code(14, .semibold)).textSelection(.enabled)
                if let date = entry.id.date {
                    Text(RedisModuleFormat.timestamp(date, in: model.context)).font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                }
            }
            ScrollView {
                Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 8) {
                    ForEach(Array(entry.fields.enumerated()), id: \.offset) { _, field in
                        GridRow {
                            Text(model.context.formatted(field.name, role: .streamField).summary(limit: 80))
                                .font(.code(12, .semibold))
                                .foregroundStyle(Color(nsColor: Theme.keyNS))
                                .gridColumnAlignment(.trailing)
                            Text(model.context.formatted(field.value, role: .streamValue).copyText)
                                .font(.code(12))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(10)
            }
            .frame(minHeight: 120, maxHeight: 420)
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
            HStack {
                Button("Copy as JSON") { model.copy(model.text(of: entry), saying: "the entry") }
                Spacer()
                Button("Done", action: close).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}
