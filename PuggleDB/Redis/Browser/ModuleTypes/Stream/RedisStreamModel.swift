import AppKit
import Observation
import PuggleDBKit

/// The stream editor's model: the stream's entries in pages of 500 (newest first unless asked otherwise), in a range
/// by ID or by time, as a grid with a column per field name; adding, deleting and trimming entries; and its consumer
/// groups, a group's consumers and pending entries, with claiming and acknowledging.
@MainActor
@Observable
final class RedisStreamModel: RedisModuleEditor {
    /// What the editor shows: the entries, or the consumer groups.
    enum Pane: String, CaseIterable, Identifiable {
        case entries = "Entries"
        case groups = "Consumer Groups"
        var id: Self { self }
    }

    /// How the entries are narrowed.
    enum RangeKind: String, CaseIterable, Identifiable {
        case all = "Whole Stream"
        case ids = "By ID"
        case times = "By Time"
        var id: Self { self }
    }

    /// What a group's lower pane shows.
    enum GroupPane: String, CaseIterable, Identifiable {
        case consumers = "Consumers"
        case pending = "Pending Entries"
        var id: Self { self }
    }

    let context: RedisKeyContext
    var phase: RedisModulePhase = .loading
    var notice: RedisModuleNotice?
    var isWorking = false
    private(set) var pane: Pane = .entries

    /// What `XINFO STREAM` said last.
    private(set) var info: RedisStreamInfo?

    // MARK: Entries

    /// Entries per page: 500 (the self-test makes it smaller to see paging).
    var pageSize = RedisStreams.pageSize
    /// Which way the grid lists entries; changing it reads the range again.
    private(set) var order: RedisStreamOrder = .descending
    var rangeKind: RangeKind = .all
    /// The range's ends by ID: an ID, or empty (or - and +) for the stream's ends.
    var startID = ""
    var endID = ""
    /// The range's ends by time.
    var startTime = Date().addingTimeInterval(-3600)
    var endTime = Date()
    /// The range the grid shows.
    private(set) var range = RedisStreamRange.all
    private(set) var entries: [RedisStreamEntry] = []
    private(set) var columns: [RedisStreamColumn] = []
    /// The range of the next page; nil when the range has nothing more.
    private(set) var nextRange: RedisStreamRange?
    private(set) var isLoadingMore = false
    /// Bumped whenever the entries or columns change, so the grid knows to reload.
    private(set) var entriesRevision = 0
    var selection: Set<RedisStreamID> = []

    // MARK: Groups

    private(set) var groups: [RedisStreamGroup] = []
    private(set) var groupsLoaded = false
    /// The selected group's name.
    private(set) var selectedGroup: Data?
    private(set) var groupPane: GroupPane = .consumers
    private(set) var consumers: [RedisStreamConsumer] = []
    var selectedConsumers: Set<Data> = []
    private(set) var pending: [RedisStreamPendingEntry] = []
    /// Where the next page of pending entries starts; nil when there's no more.
    private(set) var pendingNext: RedisStreamID?
    /// Only this consumer's pending entries; nil for every consumer's.
    private(set) var pendingConsumer: Data?
    var selectedPending: Set<RedisStreamID> = []

    init(context: RedisKeyContext) {
        self.context = context
    }

    private func streams(_ session: any RedisSession) -> RedisStreams {
        RedisStreams(session: session, database: context.database)
    }

    // MARK: Choosing what shows

    /// Shows the entries or the consumer groups (reading the groups as they show).
    func show(_ pane: Pane) async {
        guard pane != self.pane else { return }
        self.pane = pane
        if pane == .groups { await loadGroups() }
    }

    /// Selects a group, and reads its consumers or pending entries.
    func selectGroup(_ name: Data?) async {
        guard name != selectedGroup else { return }
        selectedGroup = name
        selectedConsumers = []
        selectedPending = []
        pendingConsumer = nil
        await loadGroupDetails()
    }

    /// Shows the selected group's consumers or its pending entries.
    func showGroupPane(_ pane: GroupPane) async {
        guard pane != groupPane else { return }
        groupPane = pane
        await loadGroupDetails()
    }

    /// Lists only one consumer's pending entries, or (nil) every consumer's.
    func filterPending(by consumer: Data?) async {
        guard consumer != pendingConsumer else { return }
        pendingConsumer = consumer
        selectedPending = []
        await loadPending()
    }

    // MARK: Reading

    func reload() async {
        await read(replacing: phase != .ready) { session in
            try await self.readInfo(session)
            try await self.readFirstPage(session)
            if self.pane == .groups { try await self.readGroups(session) }
        }
        if pane == .groups, phase == .ready { await loadGroupDetails() }
    }

    private func readInfo(_ session: any RedisSession) async throws {
        do {
            info = try await streams(session).info(of: context.key)
        } catch let error as RedisError where error.message.lowercased().contains("no such key") {
            throw RedisModuleMissingKey()
        }
    }

    private func readFirstPage(_ session: any RedisSession) async throws {
        let page = try await streams(session).entries(of: context.key, in: range, count: pageSize)
        entries = page.entries
        columns = page.columns
        nextRange = page.nextRange
        let ids = Set(entries.map(\.id))
        selection = selection.intersection(ids)
        entriesRevision += 1
    }

    /// The next page of the range, after the last entry shown.
    func loadMore() async {
        guard let next = nextRange, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        await read(replacing: false) { session in
            let page = try await self.streams(session).entries(of: self.context.key, in: next, count: self.pageSize)
            let known = Set(self.entries.map(\.id))
            self.entries += page.entries.filter { !known.contains($0.id) }
            self.columns = RedisStreamColumn.columns(for: self.entries)
            self.nextRange = page.nextRange
            self.entriesRevision += 1
        }
    }

    /// Lists the entries the other way round, reading the range again.
    func setOrder(_ order: RedisStreamOrder) async {
        guard order != self.order else { return }
        self.order = order
        range.order = order
        selection = []
        await read(replacing: false) { session in try await self.readFirstPage(session) }
    }

    /// Why the typed range can't be read, or nil.
    var rangeProblem: String? {
        switch rangeKind {
        case .all:
            return nil
        case .ids:
            guard let start = Self.bound(startID, isStart: true) else { return "“\(startID)” isn’t an entry ID. Enter one such as 1700000000000-0, or - for the first entry." }
            guard let end = Self.bound(endID, isStart: false) else { return "“\(endID)” isn’t an entry ID. Enter one such as 1700000000000-0, or + for the last entry." }
            if case .id(let low) = start, case .id(let high) = end, low > high { return "The range’s first ID is after its last." }
            return nil
        case .times:
            return startTime > endTime ? "The range starts after it ends." : nil
        }
    }

    /// Reads the range typed (or chosen) from its start.
    func applyRange() async {
        if let problem = rangeProblem {
            notice = .error(problem)
            return
        }
        switch rangeKind {
        case .all: range = RedisStreamRange(order: order)
        case .ids:
            range = RedisStreamRange(start: Self.bound(startID, isStart: true) ?? .minimum, end: Self.bound(endID, isStart: false) ?? .maximum, order: order)
        case .times:
            // The pickers show minutes: the range takes in the whole of its first and last minutes.
            let start = (startTime.timeIntervalSince1970 / 60).rounded(.down) * 60
            let end = (endTime.timeIntervalSince1970 / 60).rounded(.down) * 60 + 59.999
            range = RedisStreamRange(start: .time(Date(timeIntervalSince1970: start)), end: .time(Date(timeIntervalSince1970: end)), order: order)
        }
        notice = nil
        selection = []
        await read(replacing: false) { session in try await self.readFirstPage(session) }
    }

    /// Shows the whole stream again.
    func resetRange() async {
        rangeKind = .all
        startID = ""
        endID = ""
        if let first = info?.firstEntry?.id.date, let last = info?.lastEntry?.id.date {
            startTime = first
            endTime = last
        }
        await applyRange()
    }

    /// Whether the grid shows a part of the stream rather than all of it.
    var isRangeNarrowed: Bool { range.start != .minimum || range.end != .maximum }

    /// An end of a range as typed: an ID, `-` or `+`, or nothing for the stream's end.
    static func bound(_ text: String, isStart: Bool) -> RedisStreamBound? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return isStart ? .minimum : .maximum }
        if trimmed == "-" { return .minimum }
        if trimmed == "+" { return .maximum }
        return RedisStreamID(trimmed).map { .id($0) }
    }

    /// The range's ends as times, set from the stream's first and last entries (for the time pickers).
    func prepareTimes() {
        if let first = info?.firstEntry?.id.date { startTime = first }
        if let last = info?.lastEntry?.id.date { endTime = last }
    }

    // MARK: Editing entries

    /// The entries selected in the grid, in the grid's order.
    var selectedEntries: [RedisStreamEntry] { entries.filter { selection.contains($0.id) } }

    /// Adds an entry with an ID (`*` lets Redis choose) and its fields; says whether it was added.
    @discardableResult
    func addEntry(id: RedisStreamNewID, fields: [RedisStreamField]) async -> Bool {
        var added: RedisStreamID?
        let lastID = info?.lastGeneratedID
        let made = await change(.edit, title: "Add an entry to “\(context.key.text)”?", message: "The entry is added to the production stream.",
                                action: "Add Entry") { session in
            added = try await self.streams(session).add(to: self.context.key, id: id, fields: fields, lastID: lastID)
            return .saying("Added entry \(added?.description ?? id.description).")
        }
        if made {
            await reload()
            if let added { selection = [added] }
        }
        return made
    }

    /// Deletes entries by ID, after asking; the stream stays, even when it's left empty.
    @discardableResult
    func deleteEntries(_ ids: [RedisStreamID]) async -> Bool {
        guard !ids.isEmpty else { return false }
        let what = ids.count == 1 ? "the entry \(ids[0])" : "\(ids.count.formatted()) entries"
        let made = await change(.delete, title: "Delete \(what)?", message: "Deleted entries can’t be brought back. The stream stays, even when it’s left empty.",
                                action: "Delete") { session in
            let count = try await self.streams(session).delete(ids, from: self.context.key)
            return .saying(count == 1 ? "Deleted 1 entry." : "Deleted \(count.formatted()) entries.")
        }
        if made {
            selection.subtract(ids)
            await reload()
        }
        return made
    }

    /// Removes the oldest entries as a trim says, after asking.
    @discardableResult
    func trim(_ trim: RedisStreamTrim) async -> Bool {
        let rule: String
        switch trim.strategy {
        case .maximumLength(let length): rule = "keeps the newest \(RedisModuleFormat.count(length, "entry", "entries"))"
        case .minimumID(let id): rule = "removes every entry before \(id)"
        }
        let made = await change(.delete, title: "Trim “\(context.key.text)”?",
                                message: "Trimming \(rule)\(trim.approximate ? ", roughly" : ""). Removed entries can’t be brought back.",
                                action: "Trim") { session in
            let count = try await self.streams(session).trim(self.context.key, trim)
            return .saying(count == 1 ? "Trimmed 1 entry." : "Trimmed \(count.formatted()) entries.")
        }
        if made { await reload() }
        return made
    }

    // MARK: Groups

    /// Reads the consumer groups (with their pending summaries), and the selected group's consumers or pending entries.
    func loadGroups() async {
        await read(replacing: false) { session in try await self.readGroups(session) }
        await loadGroupDetails()
    }

    private func readGroups(_ session: any RedisSession) async throws {
        groups = try await streams(session).groups(of: context.key, pendingSummaries: true)
        groupsLoaded = true
        if let selected = selectedGroup, !groups.contains(where: { $0.name == selected }) {
            selectedGroup = nil
            pendingConsumer = nil
        }
        if selectedGroup == nil { selectedGroup = groups.first?.name }
    }

    /// The selected group.
    var group: RedisStreamGroup? { groups.first { $0.name == selectedGroup } }

    /// Reads the selected group's consumers, or its pending entries, as its lower pane shows.
    func loadGroupDetails() async {
        guard selectedGroup != nil else {
            consumers = []
            pending = []
            pendingNext = nil
            return
        }
        await loadConsumers()
        if groupPane == .pending { await loadPending() }
    }

    func loadConsumers() async {
        guard let group = selectedGroup else { return }
        await read(replacing: false) { session in
            let list = try await self.streams(session).consumers(of: group, on: self.context.key)
            guard self.selectedGroup == group else { return }
            self.consumers = list
            self.selectedConsumers = self.selectedConsumers.intersection(Set(list.map(\.name)))
        }
    }

    func loadPending() async {
        guard let group = selectedGroup else { return }
        let filter = RedisStreamPendingFilter(consumer: pendingConsumer)
        await read(replacing: false) { session in
            let page = try await self.streams(session).pendingEntries(of: group, on: self.context.key, filter: filter, count: self.pageSize)
            guard self.selectedGroup == group else { return }
            self.pending = page.entries
            self.pendingNext = page.nextStart
            self.selectedPending = self.selectedPending.intersection(Set(page.entries.map(\.id)))
        }
    }

    func loadMorePending() async {
        guard let group = selectedGroup, let start = pendingNext else { return }
        let filter = RedisStreamPendingFilter(consumer: pendingConsumer)
        await read(replacing: false) { session in
            let page = try await self.streams(session).pendingEntries(of: group, on: self.context.key, from: start, filter: filter, count: self.pageSize)
            let known = Set(self.pending.map(\.id))
            self.pending += page.entries.filter { !known.contains($0.id) }
            self.pendingNext = page.nextStart
        }
    }

    /// Makes a consumer group starting after an ID (`$` for new entries only); says whether it was made.
    @discardableResult
    func createGroup(_ name: Data, start: RedisStreamGroupStart, entriesRead: Int? = nil) async -> Bool {
        let shown = RedisKey(name).text
        let made = await change(.edit, title: "Create the group “\(shown)”?", message: "The consumer group is added to the production stream.",
                                action: "Create Group") { session in
            try await self.streams(session).createGroup(name, on: self.context.key, startingAfter: start, entriesRead: entriesRead)
            return .saying("Created the group “\(shown)”.")
        }
        if made {
            selectedGroup = name
            selectedConsumers = []
            selectedPending = []
            pendingConsumer = nil
            await loadGroups()
        }
        return made
    }

    /// Moves a group's last delivered ID; says whether it moved.
    @discardableResult
    func setLastDeliveredID(of name: Data, to start: RedisStreamGroupStart, entriesRead: Int? = nil) async -> Bool {
        let shown = RedisKey(name).text
        let made = await change(.edit, title: "Move the group “\(shown)”?",
                                message: "Its consumers will read on from \(start.description == "$" ? "new entries only" : "after \(start.description)").",
                                action: "Set ID") { session in
            try await self.streams(session).setLastDeliveredID(of: name, on: self.context.key, to: start, entriesRead: entriesRead)
            return .saying("The group “\(shown)” reads on from \(start.description).")
        }
        if made { await loadGroups() }
        return made
    }

    /// Deletes a group and its consumers, after asking.
    @discardableResult
    func deleteGroup(_ name: Data) async -> Bool {
        let shown = RedisKey(name).text
        let made = await change(.delete, title: "Delete the group “\(shown)”?",
                                message: "Its consumers and their pending entries go with it. The stream’s entries stay.", action: "Delete Group") { session in
            try await self.streams(session).deleteGroup(name, on: self.context.key)
            return .saying("Deleted the group “\(shown)”.")
        }
        if made {
            if selectedGroup == name {
                selectedGroup = nil
                pendingConsumer = nil
            }
            await loadGroups()
        }
        return made
    }

    /// Removes a consumer from the selected group, after asking.
    @discardableResult
    func deleteConsumer(_ name: Data) async -> Bool {
        guard let group = selectedGroup else { return false }
        let shown = RedisKey(name).text
        let pendingCount = consumers.first { $0.name == name }?.pendingCount ?? 0
        let message = pendingCount == 0 ? "It has no pending entries."
            : "Its \(RedisModuleFormat.count(pendingCount, "pending entry", "pending entries")) will no longer be pending for anyone."
        let made = await change(.delete, title: "Remove the consumer “\(shown)”?", message: message, action: "Remove Consumer") { session in
            let count = try await self.streams(session).deleteConsumer(name, in: group, on: self.context.key)
            return .saying("Removed the consumer “\(shown)”" + (count > 0 ? ", with \(RedisModuleFormat.count(count, "pending entry", "pending entries"))." : "."))
        }
        if made {
            if pendingConsumer == name { pendingConsumer = nil }
            await loadGroups()
        }
        return made
    }

    /// Gives pending entries idle at least `minimumIdle` milliseconds to a consumer; says whether the claim was sent.
    @discardableResult
    func claim(_ ids: [RedisStreamID], to consumer: Data, minimumIdle: Int64) async -> Bool {
        guard let group = selectedGroup, !ids.isEmpty else { return false }
        let shown = RedisKey(consumer).text
        let what = ids.count == 1 ? "the entry \(ids[0])" : "\(ids.count.formatted()) entries"
        let made = await change(.edit, title: "Give \(what) to “\(shown)”?", message: "The entries become “\(shown)”’s to process.",
                                action: "Claim") { session in
            let claimed = try await self.streams(session).claimIDs(ids, in: group, on: self.context.key, for: consumer,
                                                                    minimumIdleMilliseconds: minimumIdle)
            if claimed.isEmpty {
                return .saying("Nothing was claimed: no entry was idle for long enough, or still pending.")
            }
            return .saying("Gave \(RedisModuleFormat.count(claimed.count, "entry", "entries")) to “\(shown)”.")
        }
        if made {
            selectedPending = []
            await loadGroups()
        }
        return made
    }

    /// Acknowledges pending entries, taking them off the selected group's pending list.
    @discardableResult
    func acknowledge(_ ids: [RedisStreamID]) async -> Bool {
        guard let group = selectedGroup, !ids.isEmpty else { return false }
        let what = ids.count == 1 ? "the entry \(ids[0])" : "\(ids.count.formatted()) entries"
        let made = await change(.edit, title: "Acknowledge \(what)?", message: "Acknowledged entries are no longer pending for the group.",
                                action: "Acknowledge") { session in
            let count = try await self.streams(session).acknowledge(ids, in: group, on: self.context.key)
            return .saying("Acknowledged \(RedisModuleFormat.count(count, "entry", "entries")).")
        }
        if made {
            selectedPending = []
            await loadGroups()
        }
        return made
    }

    // MARK: Text

    /// An entry as JSON text: its ID and its fields as the Format menu shows them.
    func text(of entry: RedisStreamEntry) -> String {
        var members = [RedisJSONDocumentMember(name: "id", value: .string(entry.id.description))]
        for field in entry.fields {
            members.append(RedisJSONDocumentMember(name: context.formatted(field.name, role: .streamField).copyText,
                                                   value: .string(context.formatted(field.value, role: .streamValue).copyText)))
        }
        return RedisJSONDocumentValue.object(members).pretty(indent: 2)
    }

    /// A column's header: the field name as the Format menu shows it, with which occurrence for repeated names.
    func title(of column: RedisStreamColumn) -> String {
        let name = context.formatted(column.name, role: .streamField).summary(limit: 60)
        return column.occurrence == 0 ? name : "\(name) (\(column.occurrence + 1))"
    }

    /// What the status bar says about the entries shown.
    var entriesSummary: String {
        let total = info?.length ?? entries.count
        if entries.isEmpty { return isRangeNarrowed ? "No entries in this range" : "No entries" }
        let shown = RedisModuleFormat.count(entries.count, "entry", "entries")
        if isRangeNarrowed { return "\(shown) in this range" + (nextRange == nil ? "" : " so far") }
        return nextRange == nil && entries.count == total ? shown : "\(entries.count.formatted()) of \(RedisModuleFormat.count(total, "entry", "entries"))"
    }
}

// MARK: The Value menu

extension RedisStreamModel: RedisModuleValueCommands {
    func canPerform(_ command: RedisModuleValueCommand) -> Bool {
        switch command {
        case .addElement: canEdit && phase == .ready
        case .deleteElement: canEdit && phase == .ready && pane == .entries && !selection.isEmpty
        case .copyValue: phase == .ready && pane == .entries && !selection.isEmpty
        case .refresh: true
        case .editValue, .loadWholeValue, .saveValueToFile: false
        }
    }

    func perform(_ command: RedisModuleValueCommand) {
        switch command {
        case .addElement: RedisStreamSheets.addEntry(self)
        case .deleteElement: Task { await deleteEntries(selectedEntries.map(\.id)) }
        case .copyValue: copy(selectedEntries.map(text(of:)).joined(separator: "\n"), saying: selection.count == 1 ? "the entry" : "the entries")
        case .refresh: Task { await reload() }
        case .editValue, .loadWholeValue, .saveValueToFile: break
        }
    }

    func title(for command: RedisModuleValueCommand) -> String? {
        switch command {
        case .addElement: "Add Entry…"
        case .deleteElement: selection.count > 1 ? "Delete Entries…" : "Delete Entry…"
        case .copyValue: selection.count > 1 ? "Copy Entries" : "Copy Entry"
        default: nil
        }
    }
}
