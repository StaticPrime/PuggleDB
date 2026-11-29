import AppKit
import PuggleDBKit
import SwiftUI

/// A set's members, 500 at a time (SSCAN, with a pattern to find members): members added and removed. A set's members
/// can't be changed in place; removing the last member deletes the key.
@Observable
final class RedisSetValueModel: RedisCoreValueModel {
    nonisolated struct Row: Identifiable, Hashable, Sendable {
        let member: Data
        var text: String
        var id: Data { member }
    }

    let context: RedisKeyContext
    private(set) var rows: [Row] = []
    private(set) var length = 0
    private(set) var nextCursor: String?
    var filterText = ""
    private(set) var appliedFilter = RedisPattern.all
    var selection = Set<Data>()
    private(set) var isLoading = false
    var problem: String?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(context: RedisKeyContext) {
        self.context = context
        load()
    }

    private var service: RedisSetKey? {
        context.session.map { RedisSetKey(session: $0, database: context.database, key: context.key) }
    }

    var isEditing: Bool { false }

    // MARK: Reading

    func load() {
        guard let service else { return }
        isLoading = true
        task?.cancel()
        let pattern = appliedFilter
        task = Task { [weak self] in
            do {
                let page = try await service.members(matching: pattern)
                self?.received(page, replacing: true)
            } catch {
                self?.failed(error)
            }
        }
    }

    func loadMore() {
        guard let service, let cursor = nextCursor, !isLoading else { return }
        isLoading = true
        let pattern = appliedFilter
        task = Task { [weak self] in
            do {
                let page = try await service.members(matching: pattern, after: cursor)
                self?.received(page, replacing: false)
            } catch {
                self?.failed(error)
            }
        }
    }

    private func received(_ page: RedisSetPage, replacing: Bool) {
        isLoading = false
        problem = nil
        length = page.length
        nextCursor = page.nextCursor
        let new = page.members.map(makeRow)
        if replacing {
            rows = new
            selection = selection.intersection(Set(new.map(\.member)))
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

    private func makeRow(_ member: Data) -> Row {
        Row(member: member, text: context.formatted(member, role: .setMember).summary(limit: 300))
    }

    func applyFilter() {
        let text = filterText.trimmingCharacters(in: .whitespaces)
        appliedFilter = text.isEmpty ? .all : RedisPattern(text: text)
        load()
    }

    func reload() { load() }

    func formatChanged() {
        rows = rows.map { makeRow($0.member) }
    }

    func close() { task?.cancel() }

    var selectedValue: RedisFormattedValue? {
        guard selection.count == 1, let member = selection.first else { return nil }
        return context.formatted(member, role: .setMember)
    }

    // MARK: Adding and removing

    /// Add Member… (⌘D): rows of members.
    func addMembers() {
        guard context.readOnlyReason == nil else { return }
        RedisElementsSheet.show(title: "Add Members", message: "Members added to “\(context.key.quotedForMessage)”; ones it has already stay as they are. "
                                + RedisElementInput.note(for: context),
                                columns: [RedisRowsState.Column(title: "Member", placeholder: "value")], addTitle: "Add", over: redisPresentingWindow(context.hostWindow),
                                options: { EmptyView() }) { [weak self] rows in
            await self?.add(rows.map { $0[0] }) ?? nil
        }
    }

    /// Adds members (SADD); returns what went wrong.
    func add(_ texts: [String]) async -> String? {
        guard let service else { return "The connection isn’t connected." }
        var members: [Data] = []
        for text in texts {
            guard let member = RedisElementInput.bytes(text, context: context) else { return "“\(text)” has an escape ASCII doesn’t read." }
            members.append(member)
        }
        guard await context.confirm(.edit, "Add \(members.count == 1 ? "a member" : "\(members.count) members") to “\(context.key.quotedForMessage)”?",
                                    "Members it has already stay as they are.", "Add") else { return nil }
        do {
            let added = try await service.add(members)
            context.changed(.valueChanged)
            load()
            if added < members.count {
                problem = added == 0 ? "The set had those members already." : "\(members.count - added) of them were members already."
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
                let removed = Set(members.map(\.member))
                rows.removeAll { removed.contains($0.member) }
                length -= removal.removed
                selection = []
                context.changed(.valueChanged)
            } catch {
                problem = context.message(for: error)
            }
        }
    }

    func selectedText() -> String? {
        let chosen = rows.filter { selection.contains($0.member) }
        guard !chosen.isEmpty else { return nil }
        return chosen.map { context.formatted($0.member, role: .setMember).copyText }.joined(separator: "\n")
    }

    // MARK: The Value menu

    func canPerform(_ command: RedisValueCommand) -> Bool {
        let writable = context.readOnlyReason == nil && context.session != nil
        switch command {
        case .addElement: return writable
        case .deleteElements: return writable && !selection.isEmpty
        case .copyValue: return !selection.isEmpty
        case .editValue, .loadWholeValue, .saveValueToFile: return false
        }
    }

    func perform(_ command: RedisValueCommand) {
        switch command {
        case .addElement: addMembers()
        case .deleteElements: deleteSelected()
        case .copyValue: if let text = selectedText() { copyToPasteboard(text) }
        case .editValue, .loadWholeValue, .saveValueToFile: break
        }
    }

    func title(for command: RedisValueCommand) -> String? {
        switch command {
        case .addElement: "Add Member…"
        case .deleteElements: selection.count > 1 ? "Delete \(selection.count) Members…" : "Delete Member…"
        default: nil
        }
    }
}

/// A set's members as a table, with the selected one whole below it.
struct RedisSetValueView: View {
    @Bindable var model: RedisSetValueModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            RedisCollectionBar(filterPlaceholder: "Filter members", filterText: $model.filterText, applyFilter: model.applyFilter,
                               count: RedisCollectionText.count(shown: model.rows.count, total: model.length, noun: "member",
                                                                filtered: !model.appliedFilter.matchesEverything),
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
                    Table(model.rows, selection: $model.selection) {
                        TableColumn("Member") { row in
                            Text(row.text).font(.code(12)).lineLimit(1).truncationMode(.tail)
                        }
                    }
                    .tableStyle(.inset(alternatesRowBackgrounds: true))
                    .contextMenu(forSelectionType: Data.self) { members in
                        Button("Copy") {
                            model.selection = members
                            if let text = model.selectedText() { copyToPasteboard(text) }
                        }
                        Divider()
                        Button(members.count > 1 ? "Delete \(members.count) Members…" : "Delete Member…") {
                            model.selection = members
                            model.deleteSelected()
                        }
                        .disabled(model.context.readOnlyReason != nil)
                    }
                    .onDeleteCommand { model.deleteSelected() }
                    .onCopyCommand { model.selectedText().map { [NSItemProvider(object: $0 as NSString)] } ?? [] }
                    .accessibilityLabel("Members")
                    if model.nextCursor != nil {
                        RedisLoadMoreBar(text: "Load More Members", isLoading: model.isLoading) { model.loadMore() }
                    }
                }
                .frame(minHeight: 120, idealHeight: 420)
                RedisElementDetail(value: model.selectedValue, selectedCount: model.selection.count, noun: "member", settings: app.settings)
            }
        }
    }
}
