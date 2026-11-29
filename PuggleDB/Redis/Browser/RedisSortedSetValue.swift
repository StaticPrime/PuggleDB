import AppKit
import PuggleDBKit
import SwiftUI

/// A sorted set's members by rank, 500 at a time, lowest score first or highest (or found by a pattern with ZSCAN),
/// each with its score exactly as the server wrote it: members added, scores edited in place (ZADD XX, so a member
/// removed meanwhile never comes back) and incremented, members removed. Removing the last member deletes the key.
@Observable
final class RedisSortedSetValueModel: RedisCoreValueModel {
    nonisolated struct Row: Identifiable, Hashable, Sendable {
        let member: Data
        var score: Double
        var scoreText: String
        var text: String
        /// Its rank in the order shown; nil for members found by a pattern.
        var rank: Int?
        var id: Data { member }
    }

    let context: RedisKeyContext
    private(set) var rows: [Row] = []
    private(set) var length = 0
    /// Whether the members go from the highest score down.
    private(set) var descending = false
    /// Where a pattern search continues; nil when it has reached the end (or there's no pattern).
    private(set) var nextCursor: String?
    var filterText = ""
    private(set) var appliedFilter = RedisPattern.all
    var selection = Set<Data>()
    private(set) var isLoading = false
    var problem: String?
    /// The member whose score is being edited in place.
    var editing: Data?
    var editText = ""
    @ObservationIgnored private var task: Task<Void, Never>?

    init(context: RedisKeyContext) {
        self.context = context
        load()
    }

    private var service: RedisSortedSetKey? {
        context.session.map { RedisSortedSetKey(session: $0, database: context.database, key: context.key) }
    }

    var isEditing: Bool { editing != nil }
    var isFiltered: Bool { !appliedFilter.matchesEverything }
    var hasMore: Bool { isFiltered ? nextCursor != nil : rows.count < length }

    // MARK: Reading

    func load() {
        guard let service else { return }
        isLoading = true
        task?.cancel()
        let pattern = appliedFilter
        let descending = descending
        task = Task { [weak self] in
            do {
                if pattern.matchesEverything {
                    let page = try await service.members(from: 0, descending: descending)
                    self?.received(page.members, offset: 0, length: page.length, cursor: nil, replacing: true)
                } else {
                    let page = try await service.search(matching: pattern)
                    self?.received(page.members, offset: nil, length: page.length, cursor: page.nextCursor, replacing: true)
                }
            } catch {
                self?.failed(error)
            }
        }
    }

    func loadMore() {
        guard let service, hasMore, !isLoading else { return }
        isLoading = true
        let pattern = appliedFilter
        let descending = descending
        let from = rows.count
        let cursor = nextCursor
        task = Task { [weak self] in
            do {
                if pattern.matchesEverything {
                    let page = try await service.members(from: from, descending: descending)
                    self?.received(page.members, offset: from, length: page.length, cursor: nil, replacing: false)
                } else {
                    let page = try await service.search(matching: pattern, after: cursor)
                    self?.received(page.members, offset: nil, length: page.length, cursor: page.nextCursor, replacing: false)
                }
            } catch {
                self?.failed(error)
            }
        }
    }

    private func received(_ members: [RedisSortedSetMember], offset: Int?, length: Int, cursor: String?, replacing: Bool) {
        isLoading = false
        problem = nil
        self.length = length
        nextCursor = cursor
        let new = members.enumerated().map { position, member in makeRow(member, rank: offset.map { $0 + position }) }
        if replacing {
            rows = new
            selection = selection.intersection(Set(new.map(\.member)))
            context.connection.workspace?.inspector.tips.noteKey(.sortedSetLoaded(key: context.key.bytes, members: members.map(\.member),
                                                                                  scores: members.map(\.score)), on: context.connection)
        } else {
            let known = Set(rows.map(\.member))
            rows += new.filter { !known.contains($0.member) }
        }
    }

    private func failed(_ error: any Error) {
        isLoading = false
        if case RedisKeyError.keyNotFound = error {
            context.changed(.deleted)
            return
        }
        problem = context.message(for: error)
    }

    private func makeRow(_ member: RedisSortedSetMember, rank: Int?) -> Row {
        Row(member: member.member, score: member.score, scoreText: member.scoreText,
            text: context.formatted(member.member, role: .sortedSetMember).summary(limit: 300), rank: rank)
    }

    /// Sorts by score the other way (the Score column's header), from the first rank.
    func setDescending(_ value: Bool) {
        guard value != descending, !isFiltered else { return }
        descending = value
        load()
    }

    func applyFilter() {
        let text = filterText.trimmingCharacters(in: .whitespaces)
        appliedFilter = text.isEmpty ? .all : RedisPattern(text: text)
        load()
    }

    func reload() {
        editing = nil
        load()
    }

    func formatChanged() {
        rows = rows.map { row in
            var copy = row
            copy.text = context.formatted(row.member, role: .sortedSetMember).summary(limit: 300)
            return copy
        }
    }

    func close() { task?.cancel() }

    var selectedValue: RedisFormattedValue? {
        guard selection.count == 1, let member = selection.first else { return nil }
        return context.formatted(member, role: .sortedSetMember)
    }

    // MARK: Scores

    /// Edits a member's score in place.
    func beginEditing(_ member: Data) {
        guard context.readOnlyReason == nil, let row = rows.first(where: { $0.member == member }) else { return }
        editText = row.scoreText
        editing = member
    }

    func commitEdit() {
        guard let member = editing, let service else { return }
        let text = editText.trimmingCharacters(in: .whitespaces)
        let name = rows.first { $0.member == member }?.text ?? ""
        guard RedisSortedSetMember.score(from: text) != nil else {
            problem = "“\(editText)” isn’t a score. A score is a number, like 3, -1.5 or 2e10, or inf or -inf."
            return
        }
        Task {
            guard await context.confirm(.edit, "Change the score of “\(name.prefix(68))”?", "Its score becomes \(text).", "Change") else { return }
            do {
                let updated = try await service.setScore(text, of: member)
                editing = nil
                update(updated)
                context.changed(.valueChanged)
            } catch {
                problem = context.message(for: error)
            }
        }
    }

    func cancelEdit() { editing = nil }

    /// Increment Score…: adds a number to the member's score (ZADD XX INCR).
    func increment(_ member: Data) {
        guard let service, context.readOnlyReason == nil else { return }
        let name = rows.first { $0.member == member }?.text ?? ""
        Task {
            guard let text = await askForText("Increment Score", "Add to the score of “\(name.prefix(68))”. A negative number subtracts.", value: "1",
                                              action: "Increment", over: redisPresentingWindow(context.hostWindow)) else { return }
            guard let delta = Double(text.trimmingCharacters(in: .whitespaces)), delta.isFinite else {
                problem = "“\(text)” isn’t a number."
                return
            }
            guard await context.confirm(.edit, "Increment the score of “\(name.prefix(68))”?", "\(text) is added to its score.", "Increment") else { return }
            do {
                update(try await service.increment(member, by: delta))
                context.changed(.valueChanged)
            } catch {
                problem = context.message(for: error)
            }
        }
    }

    private func update(_ member: RedisSortedSetMember) {
        guard let index = rows.firstIndex(where: { $0.member == member.member }) else { return }
        rows[index].score = member.score
        rows[index].scoreText = member.scoreText
    }

    // MARK: Adding and removing

    /// Add Member… (⌘D): rows of member and score.
    func addMembers() {
        guard context.readOnlyReason == nil else { return }
        let options = RedisSortedSetAddOptions()
        RedisElementsSheet.show(title: "Add Members", message: "Members added to “\(context.key.quotedForMessage)”, each with a score: a number like 3, "
                                + "-1.5 or 2e10, or inf or -inf. " + RedisElementInput.note(for: context),
                                columns: [RedisRowsState.Column(title: "Member", placeholder: "value"),
                                          RedisRowsState.Column(title: "Score", placeholder: "0", width: 110)],
                                addTitle: "Add", over: redisPresentingWindow(context.hostWindow),
                                options: { RedisSortedSetAddOptionsView(options: options) }) { [weak self] rows in
            await self?.add(rows, replacingScores: options.replacesScores) ?? nil
        }
    }

    /// Adds members with their scores (ZADD, NX unless replacing); returns what went wrong.
    func add(_ rows: [[String]], replacingScores: Bool) async -> String? {
        guard let service else { return "The connection isn’t connected." }
        var members: [RedisSortedSetMember] = []
        for row in rows {
            guard let member = RedisElementInput.bytes(row[0], context: context) else { return "“\(row[0])” has an escape ASCII doesn’t read." }
            guard let entry = RedisSortedSetMember(member: member, scoreText: row[1]) else {
                return "“\(row[1])” isn’t a score. A score is a number, like 3, -1.5 or 2e10, or inf or -inf."
            }
            members.append(entry)
        }
        guard await context.confirm(.edit, "Add \(members.count == 1 ? "a member" : "\(members.count) members") to “\(context.key.quotedForMessage)”?",
                                    replacingScores ? "Members it has already get the new scores." : "Members it has already keep their scores.",
                                    "Add") else { return nil }
        do {
            let addition = try await service.add(members, replacingScores: replacingScores)
            context.changed(.valueChanged)
            load()
            if !addition.existing.isEmpty, !replacingScores {
                problem = "\(addition.existing.count) of them were members already, and kept their scores."
            }
            return nil
        } catch {
            return context.message(for: error) ?? "The members weren’t added."
        }
    }

    /// Delete Member… (and the Delete key): the selected members removed, after asking.
    func deleteSelected() {
        guard let service, !selection.isEmpty, context.readOnlyReason == nil else { return }
        let members = rows.filter { selection.contains($0.member) }
        Task {
            let (title, message) = RedisCollectionText.deleteQuestion(noun: "member", names: members.map(\.text), removesAll: members.count >= length,
                                                                       key: context.key)
            guard await context.confirm(.delete, title, message, members.count == 1 ? "Delete Member" : "Delete Members") else { return }
            do {
                let removal = try await service.remove(members.map(\.member))
                if removal.keyDeleted {
                    context.changed(.deleted)
                    return
                }
                selection = []
                context.changed(.valueChanged)
                load()
            } catch {
                problem = context.message(for: error)
            }
        }
    }

    func selectedText(scoresToo: Bool) -> String? {
        let chosen = rows.filter { selection.contains($0.member) }
        guard !chosen.isEmpty else { return nil }
        return chosen.map { row in
            let member = context.formatted(row.member, role: .sortedSetMember).copyText
            return scoresToo ? member + "\t" + row.scoreText : member
        }.joined(separator: "\n")
    }

    // MARK: The Value menu

    func canPerform(_ command: RedisValueCommand) -> Bool {
        let writable = context.readOnlyReason == nil && context.session != nil
        switch command {
        case .addElement: return writable
        case .deleteElements: return writable && !selection.isEmpty
        case .editValue: return writable && selection.count == 1
        case .copyValue: return !selection.isEmpty
        case .loadWholeValue, .saveValueToFile: return false
        }
    }

    func perform(_ command: RedisValueCommand) {
        switch command {
        case .addElement: addMembers()
        case .deleteElements: deleteSelected()
        case .editValue: if let member = selection.first, selection.count == 1 { beginEditing(member) }
        case .copyValue: if let text = selectedText(scoresToo: false) { copyToPasteboard(text) }
        case .loadWholeValue, .saveValueToFile: break
        }
    }

    func title(for command: RedisValueCommand) -> String? {
        switch command {
        case .addElement: "Add Member…"
        case .deleteElements: selection.count > 1 ? "Delete \(selection.count) Members…" : "Delete Member…"
        case .editValue: "Edit Score"
        default: nil
        }
    }
}

/// Whether Add Members… gives members that are there already the new score.
@Observable
final class RedisSortedSetAddOptions {
    var replacesScores = true
}

private struct RedisSortedSetAddOptionsView: View {
    @Bindable var options: RedisSortedSetAddOptions

    var body: some View {
        Toggle("Give members it has already the new score", isOn: $options.replacesScores)
    }
}

/// A sorted set's members as a table of rank, member and score (click Score to sort the other way), with the selected
/// member whole below it.
struct RedisSortedSetValueView: View {
    @Bindable var model: RedisSortedSetValueModel
    let app: AppModel
    @State private var sortOrder = [KeyPathComparator(\RedisSortedSetValueModel.Row.score)]

    var body: some View {
        VStack(spacing: 0) {
            RedisCollectionBar(filterPlaceholder: "Filter members", filterText: $model.filterText, applyFilter: model.applyFilter,
                               count: RedisCollectionText.count(shown: model.rows.count, total: model.length, noun: "member", filtered: model.isFiltered)
                                   + (model.isFiltered ? "" : model.descending ? ", highest score first" : ", lowest score first"),
                               isLoading: model.isLoading) {
                BarButton(title: "Add Member", symbol: "plus", help: model.context.readOnlyReason ?? "Add Member… (⌘D)",
                          isDisabled: !model.canPerform(.addElement)) { model.addMembers() }
                BarButton(symbol: "trash", help: model.context.readOnlyReason ?? "Delete Member…", isDisabled: !model.canPerform(.deleteElements)) {
                    model.deleteSelected()
                }
            }
            Divider()
            if let problem = model.problem {
                NoticeBar(text: problem) { model.problem = nil }
            }
            VSplitView {
                VStack(spacing: 0) {
                    table
                    if model.hasMore {
                        RedisLoadMoreBar(text: "Load More Members", isLoading: model.isLoading) { model.loadMore() }
                    }
                }
                .frame(minHeight: 120, idealHeight: 420)
                RedisElementDetail(value: model.selectedValue, selectedCount: model.selection.count, noun: "member", settings: app.settings)
            }
        }
        .onChange(of: sortOrder) { _, order in
            model.setDescending(order.first?.order == .reverse)
        }
    }

    private var table: some View {
        Table(model.rows, selection: $model.selection, sortOrder: $sortOrder) {
            TableColumn("Rank") { row in
                Text(row.rank.map { $0.formatted() } ?? "–").font(.code(12)).foregroundStyle(Theme.textSecondary)
            }
            .width(min: 40, ideal: 56, max: 100)
            TableColumn("Member") { row in
                Text(row.text).font(.code(12)).lineLimit(1).truncationMode(.tail)
            }
            .width(min: 120, ideal: 240)
            TableColumn("Score", value: \.score) { row in
                RedisInlineEditCell(text: row.scoreText, isEditing: model.editing == row.member, editText: $model.editText, alignment: .trailing,
                                    color: Color(nsColor: Theme.numberNS), commit: model.commitEdit, cancel: model.cancelEdit)
            }
            .width(min: 70, ideal: 100, max: 200)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .contextMenu(forSelectionType: Data.self) { members in
            let writable = model.context.readOnlyReason == nil
            Button("Copy Member") {
                model.selection = members
                if let text = model.selectedText(scoresToo: false) { copyToPasteboard(text) }
            }
            Button("Copy Member and Score") {
                model.selection = members
                if let text = model.selectedText(scoresToo: true) { copyToPasteboard(text) }
            }
            if members.count == 1, let member = members.first {
                Divider()
                Button("Edit Score") { model.beginEditing(member) }.disabled(!writable)
                Button("Increment Score…") { model.increment(member) }.disabled(!writable)
            }
            Divider()
            Button(members.count > 1 ? "Delete \(members.count) Members…" : "Delete Member…") {
                model.selection = members
                model.deleteSelected()
            }
            .disabled(!writable)
        } primaryAction: { members in
            if let member = members.first, members.count == 1 { model.beginEditing(member) }
        }
        .onDeleteCommand { model.deleteSelected() }
        .onCopyCommand { model.selectedText(scoresToo: false).map { [NSItemProvider(object: $0 as NSString)] } ?? [] }
        .accessibilityLabel("Members")
    }
}
