import AppKit
import Observation
import PuggleDBKit

/// The array editor's model (Redis 8.8's preview type of values at whole-number indexes): its length and count, a range
/// of slots with the empty ones (at most 1,000,000 indexes a time) or only the filled ones, searching and aggregating,
/// and setting, appending and deleting values (the last value's removal deletes the key).
@MainActor
@Observable
final class RedisArrayModel: RedisModuleEditor {
    enum Pane: String, CaseIterable, Identifiable {
        case values = "Values"
        case search = "Search"
        case aggregate = "Aggregate"
        var id: Self { self }
    }

    /// How a search tests values.
    enum Test: String, CaseIterable, Identifiable {
        case exact = "Is exactly"
        case contains = "Contains"
        case glob = "Matches the pattern"
        case regex = "Matches the expression"
        var id: Self { self }
    }

    /// One condition of a search.
    struct Condition: Identifiable {
        let id = UUID()
        var test = Test.contains
        var text = ""
    }

    /// What Aggregate computes.
    enum Operation: String, CaseIterable, Identifiable {
        case sum = "Sum"
        case minimum = "Smallest"
        case maximum = "Largest"
        case and = "Bitwise AND"
        case or = "Bitwise OR"
        case xor = "Bitwise XOR"
        case matching = "Count Equal To"
        case used = "Count Filled Slots"
        var id: Self { self }
    }

    /// Filled slots read at a time when the empty ones are left out.
    static let filledPage = 1000

    let context: RedisKeyContext
    var phase: RedisModulePhase = .loading
    var notice: RedisModuleNotice?
    var isWorking = false
    var pane: Pane = .values

    private(set) var length: UInt64 = 0
    private(set) var count: UInt64 = 0

    // MARK: Values

    var startText = "0"
    var endText = "99"
    var showsEmpty = true
    private(set) var slots: [RedisArrayKeySlot] = []
    /// Where the next filled slots start, when the empty ones are left out and there may be more.
    private(set) var nextFilledStart: UInt64?
    private(set) var shownRange: ClosedRange<UInt64>?
    var selection: Set<UInt64> = []

    // MARK: Search

    var conditions = [Condition()]
    var matchesAll = false
    var searchStartText = ""
    var searchEndText = ""
    var ignoresCase = false
    var searchLimitText = "100"
    private(set) var searchResults: [RedisArrayKeySlot]?

    // MARK: Aggregate

    var aggregateStartText = "0"
    var aggregateEndText = ""
    var operation = Operation.sum
    var matchText = ""
    /// The last aggregate: its text, or nil when the range had no values it could use; nil before one runs.
    private(set) var aggregateResult: String??

    init(context: RedisKeyContext) {
        self.context = context
    }

    private func arrays(_ session: any RedisSession) -> RedisArrayKeys {
        RedisArrayKeys(session: session, database: context.database)
    }

    // MARK: Reading

    func reload() async {
        let first = phase != .ready
        await read(replacing: first) { session in
            let arrays = self.arrays(session)
            if first, await !arrays.isAvailable() { throw RedisArrayKeyError.unavailable }
            try await self.readCounts(session)
            if first {
                self.endText = String(min(99, self.length > 0 ? self.length - 1 : 0))
            }
            try await self.readSlots(session)
        }
    }

    private func readCounts(_ session: any RedisSession) async throws {
        let arrays = self.arrays(session)
        length = try await arrays.length(of: context.key)
        count = try await arrays.count(of: context.key)
        if length == 0 {
            let exists = try await session.send(RedisCommand("EXISTS", RedisArgument(context.key.bytes)), database: context.database)
            if (exists.int ?? 0) == 0 { throw RedisModuleMissingKey() }
        }
    }

    /// The range typed, when it's one: indexes from 0, the first at most the last when the empty slots show.
    var range: ClosedRange<UInt64>? {
        guard let start = RedisModuleInput.index(startText), let end = RedisModuleInput.index(endText), start <= end else { return nil }
        return start...end
    }

    var rangeProblem: String? {
        guard let start = RedisModuleInput.index(startText) else { return "The first index must be a whole number from 0." }
        guard let end = RedisModuleInput.index(endText) else { return "The last index must be a whole number from 0." }
        if start > end { return "The first index is after the last." }
        if showsEmpty, end - start >= RedisArrayKeys.maximumSpan {
            return "A range with its empty slots can cover at most 1,000,000 indexes; this one covers \((end - start).addingReportingOverflow(1).partialValue.formatted()). Narrow it, or show only filled slots."
        }
        return nil
    }

    private func readSlots(_ session: any RedisSession) async throws {
        guard let range else { return }
        if showsEmpty {
            slots = try await arrays(session).range(of: context.key, from: range.lowerBound, to: range.upperBound)
            nextFilledStart = nil
        } else {
            let page = try await arrays(session).populatedSlots(of: context.key, from: range.lowerBound, to: range.upperBound, limit: Self.filledPage)
            slots = page
            nextFilledStart = page.count >= Self.filledPage ? page.last.flatMap { $0.index < range.upperBound ? $0.index + 1 : nil } : nil
        }
        shownRange = range
        selection = selection.intersection(Set(slots.map(\.index)))
    }

    /// Shows the range typed.
    func showRange() async {
        if let problem = rangeProblem {
            notice = .error(problem)
            return
        }
        notice = nil
        await read(replacing: false) { session in try await self.readSlots(session) }
    }

    /// The next filled slots of the range.
    func loadMoreFilled() async {
        guard let start = nextFilledStart, let range = shownRange else { return }
        await read(replacing: false) { session in
            let page = try await self.arrays(session).populatedSlots(of: self.context.key, from: start, to: range.upperBound, limit: Self.filledPage)
            self.slots += page
            self.nextFilledStart = page.count >= Self.filledPage ? page.last.flatMap { $0.index < range.upperBound ? $0.index + 1 : nil } : nil
        }
    }

    // MARK: Editing

    /// Writes values in a run from an index, replacing any there.
    @discardableResult
    func setValues(_ values: [Data], from start: UInt64) async -> Bool {
        let what = values.count == 1 ? "index \(start.formatted())" : "indexes \(start.formatted()) to \((start + UInt64(values.count - 1)).formatted())"
        let made = await change(.edit, title: "Set \(what)?", message: "Values there already are replaced.", action: "Set") { session in
            try await self.arrays(session).set(values, from: start, in: self.context.key)
            return .saying("Set \(what).")
        }
        if made { await reload() }
        return made
    }

    /// Puts a value after the array's last.
    @discardableResult
    func append(_ value: Data) async -> Bool {
        var index: UInt64 = 0
        let made = await change(.edit, title: "Add a value to the end of “\(context.key.text)”?", message: "The value is added after the array’s last.",
                                action: "Add") { session in
            index = try await self.arrays(session).append(value, to: self.context.key)
            return .saying("Added the value at index \(index.formatted()).")
        }
        if made {
            if let range, !range.contains(index) {
                startText = String(index >= 99 ? index - 99 : 0)
                endText = String(index)
            }
            await reload()
            selection = [index]
        }
        return made
    }

    /// Empties slots, after asking; the last value's removal deletes the key.
    @discardableResult
    func delete(_ indexes: [UInt64]) async -> Bool {
        let filled = indexes.filter { index in slots.first { $0.index == index }?.value != nil }
        guard !filled.isEmpty else { return false }
        let what = filled.count == 1 ? "the value at index \(filled[0].formatted())" : "\(filled.count.formatted()) values"
        let made = await change(.delete, title: "Delete \(what)?", message: deletionMessage(UInt64(filled.count)), action: "Delete") { session in
            let removal = try await self.arrays(session).delete(at: filled, from: self.context.key)
            if removal.keyDeleted { return .saying("Deleted the last values, so the key “\(self.context.key.text)” is gone.", keyDeleted: true) }
            return .saying("Deleted \(RedisModuleFormat.count(Int64(removal.removed), "value", "values")).")
        }
        if made, phase == .ready {
            selection = []
            await reload()
        }
        return made
    }

    /// Empties every slot in a range, after asking.
    @discardableResult
    func deleteRange(_ range: ClosedRange<UInt64>) async -> Bool {
        let made = await change(.delete, title: "Delete every value from index \(range.lowerBound.formatted()) to \(range.upperBound.formatted())?",
                                message: deletionMessage(nil), action: "Delete") { session in
            let removal = try await self.arrays(session).delete(ranges: [range], from: self.context.key)
            if removal.keyDeleted { return .saying("Deleted the last values, so the key “\(self.context.key.text)” is gone.", keyDeleted: true) }
            return .saying("Deleted \(RedisModuleFormat.count(Int64(removal.removed), "value", "values")).")
        }
        if made, phase == .ready {
            selection = []
            await reload()
        }
        return made
    }

    private func deletionMessage(_ removing: UInt64?) -> String {
        if let removing, removing >= count { return "These are the array’s last values, so the key “\(context.key.text)” is deleted too." }
        return "Deleted values can’t be brought back. When the last value goes, the key goes too."
    }

    // MARK: Search and aggregate

    var searchProblem: String? {
        if conditions.allSatisfy({ $0.text.isEmpty }) { return "Enter something to search for." }
        let start = searchStartText.trimmingCharacters(in: .whitespaces), end = searchEndText.trimmingCharacters(in: .whitespaces)
        if !start.isEmpty || !end.isEmpty {
            guard let low = RedisModuleInput.index(start.isEmpty ? "0" : start), let high = RedisModuleInput.index(end.isEmpty ? String(RedisArrayKeys.maximumIndex) : end), low <= high else {
                return "The range must be whole numbers from 0, the first at most the last; leave both empty to search the whole array."
            }
        }
        if !searchLimitText.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let limit = RedisModuleInput.integer(searchLimitText), (1...Int64(RedisArrayKeys.maximumSpan)).contains(limit) else {
                return "The limit must be from 1 to 1,000,000, or empty for no limit."
            }
        }
        return nil
    }

    func search() async {
        if let problem = searchProblem {
            notice = .error(problem)
            return
        }
        var predicates: [RedisArrayKeySearch.Predicate] = []
        do {
            for condition in conditions where !condition.text.isEmpty {
                let bytes = try RedisModuleInput.bytes(condition.text, format: context.format)
                switch condition.test {
                case .exact: predicates.append(.exact(bytes))
                case .contains: predicates.append(.contains(bytes))
                case .glob: predicates.append(.glob(bytes))
                case .regex: predicates.append(.regex(bytes))
                }
            }
        } catch {
            notice = .error(OpenConnection.message(error))
            return
        }
        let start = searchStartText.trimmingCharacters(in: .whitespaces), end = searchEndText.trimmingCharacters(in: .whitespaces)
        var range: ClosedRange<UInt64>?
        if !start.isEmpty || !end.isEmpty, let low = RedisModuleInput.index(start.isEmpty ? "0" : start),
           let high = RedisModuleInput.index(end.isEmpty ? String(RedisArrayKeys.maximumIndex) : end) {
            range = low...high
        }
        let limit = RedisModuleInput.integer(searchLimitText).map(Int.init)
        let query = RedisArrayKeySearch(predicates, matchesAll: matchesAll, range: range, ignoresCase: ignoresCase, withValues: true, limit: limit)
        notice = nil
        await read(replacing: false) { session in
            self.searchResults = try await self.arrays(session).search(self.context.key, query)
        }
    }

    var aggregateProblem: String? {
        guard let start = RedisModuleInput.index(aggregateStartText) else { return "The first index must be a whole number from 0." }
        let endText = aggregateEndText.trimmingCharacters(in: .whitespaces)
        let end = endText.isEmpty ? (length > 0 ? length - 1 : 0) : RedisModuleInput.index(endText)
        guard let end else { return "The last index must be a whole number from 0." }
        if start > end { return "The first index is after the last." }
        if end - start >= RedisArrayKeys.maximumSpan { return "An aggregate can cover at most 1,000,000 indexes at a time." }
        if operation == .matching, matchText.isEmpty { return "Enter the value to count." }
        return nil
    }

    func aggregate() async {
        if let problem = aggregateProblem {
            notice = .error(problem)
            return
        }
        guard let start = RedisModuleInput.index(aggregateStartText) else { return }
        let endText = aggregateEndText.trimmingCharacters(in: .whitespaces)
        let end = endText.isEmpty ? (length > 0 ? length - 1 : 0) : (RedisModuleInput.index(endText) ?? 0)
        let kitOperation: RedisArrayKeyOperation
        switch operation {
        case .sum: kitOperation = .sum
        case .minimum: kitOperation = .minimum
        case .maximum: kitOperation = .maximum
        case .and: kitOperation = .and
        case .or: kitOperation = .or
        case .xor: kitOperation = .xor
        case .used: kitOperation = .used
        case .matching:
            do { kitOperation = .matching(try RedisModuleInput.bytes(matchText, format: context.format)) } catch {
                notice = .error(OpenConnection.message(error))
                return
            }
        }
        notice = nil
        await read(replacing: false) { session in
            self.aggregateResult = .some(try await self.arrays(session).aggregate(self.context.key, from: start, to: end, kitOperation))
        }
    }

    // MARK: Describing

    func shown(_ value: Data) -> String {
        context.formatted(value, role: .arrayValue).summary(limit: 300)
    }

    var facts: [RedisModuleFact] {
        [RedisModuleFact("Length", length.formatted(), help: "Slots the array can address: its highest filled index plus one"),
         RedisModuleFact("Filled Slots", count.formatted(), help: "Slots with a value"),
         RedisModuleFact("Empty Slots", (length >= count ? length - count : 0).formatted())]
    }

    var slotsSummary: String {
        guard let range = shownRange else { return "" }
        let filled = slots.filter { $0.value != nil }.count
        let place = "indexes \(range.lowerBound.formatted()) to \(range.upperBound.formatted())"
        if showsEmpty { return "\(RedisModuleFormat.count(filled, "value", "values")) in \(place)" }
        return "\(RedisModuleFormat.count(slots.count, "filled slot", "filled slots")) in \(place)" + (nextFilledStart == nil ? "" : " so far")
    }
}

// MARK: The Value menu

extension RedisArrayModel: RedisModuleValueCommands {
    func canPerform(_ command: RedisModuleValueCommand) -> Bool {
        guard phase == .ready else { return command == .refresh }
        switch command {
        case .addElement: return canEdit
        case .deleteElement: return canEdit && pane == .values && slots.contains { selection.contains($0.index) && $0.value != nil }
        case .editValue: return canEdit && pane == .values && selection.count == 1
        case .copyValue: return pane == .values && slots.contains { selection.contains($0.index) && $0.value != nil }
        case .refresh: return true
        case .loadWholeValue, .saveValueToFile: return false
        }
    }

    func perform(_ command: RedisModuleValueCommand) {
        switch command {
        case .addElement: RedisArraySheets.append(self)
        case .deleteElement: Task { await delete(selection.sorted()) }
        case .editValue: if let index = selection.first { RedisArraySheets.edit(index, in: self) }
        case .copyValue:
            let values = slots.filter { selection.contains($0.index) }.compactMap { slot in slot.value.map { context.formatted($0, role: .arrayValue).copyText } }
            copy(values.joined(separator: "\n"), saying: values.count == 1 ? "the value" : "the values")
        case .refresh: Task { await reload() }
        case .loadWholeValue, .saveValueToFile: break
        }
    }

    func title(for command: RedisModuleValueCommand) -> String? {
        switch command {
        case .addElement: "Add Value at the End…"
        case .deleteElement: selection.count > 1 ? "Delete Values…" : "Delete Value…"
        case .editValue: "Edit Value…"
        default: nil
        }
    }
}
