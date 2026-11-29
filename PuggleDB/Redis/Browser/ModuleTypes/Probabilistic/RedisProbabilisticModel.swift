import AppKit
import Observation
import PuggleDBKit

/// The probabilistic types' editor model: a Bloom or cuckoo filter, a count-min sketch, a top-k list or a t-digest. It
/// shows the type's summary, adds items (or values, or amounts), checks them with the type's answers (a Bloom filter's
/// “no” is certain, its “yes” probable), lists a top-k's items with their counts, and asks a t-digest for quantiles,
/// cumulative fractions and ranks.
@MainActor
@Observable
final class RedisProbabilisticModel: RedisModuleEditor {
    /// Which of the five types the key is.
    enum Kind {
        case bloom, cuckoo, countMin, topK, tDigest

        init?(_ type: RedisKeyType) {
            switch type {
            case .bloomFilter: self = .bloom
            case .cuckooFilter: self = .cuckoo
            case .countMinSketch: self = .countMin
            case .topK: self = .topK
            case .tDigest: self = .tDigest
            default: return nil
            }
        }

        var noun: String {
            switch self {
            case .bloom: "Bloom filter"
            case .cuckoo: "cuckoo filter"
            case .countMin: "count-min sketch"
            case .topK: "top-k list"
            case .tDigest: "t-digest"
            }
        }
    }

    /// What the editor's lower pane does.
    enum Action: String, CaseIterable, Identifiable {
        case topItems = "Top Items"
        case add = "Add"
        case increment = "Add to Counts"
        case check = "Check"
        case delete = "Delete"
        case quantiles = "Quantiles"
        case cumulative = "Fractions Below"
        case ranks = "Ranks"
        var id: Self { self }

        /// Whether it changes the key.
        var changes: Bool { self == .add || self == .increment || self == .delete }
    }

    /// One answer in the results.
    struct Answer: Identifiable, Equatable {
        let id = UUID()
        /// The item or value asked about, as shown.
        var subject: String
        var answer: String
        /// Whether the answer is a yes (or a success), for its color.
        var isYes: Bool?
    }

    let context: RedisKeyContext
    let kind: Kind
    var phase: RedisModulePhase = .loading
    var notice: RedisModuleNotice?
    var isWorking = false

    private(set) var bloom: RedisBloomInfo?
    private(set) var cuckoo: RedisCuckooInfo?
    private(set) var countMin: RedisCountMinInfo?
    private(set) var topK: RedisTopKInfo?
    private(set) var tDigest: RedisTDigestInfo?
    private(set) var tDigestRange: (minimum: Double?, maximum: Double?) = (nil, nil)
    private(set) var topItems: [RedisTopKItem] = []

    var action: Action
    /// What's typed: items one per line (with an amount after the last space, to add to counts), or numbers.
    var input = ""
    /// For a cuckoo filter: add only items that probably aren't there.
    var onlyIfMissing = false
    private(set) var answers: [Answer] = []

    init(context: RedisKeyContext) {
        self.context = context
        kind = Kind(context.type) ?? .bloom
        action = kind == .topK ? .topItems : .add
    }

    /// The actions the type offers, in order.
    var actions: [Action] {
        switch kind {
        case .bloom: [.add, .check]
        case .cuckoo: [.add, .check, .delete]
        case .countMin: [.increment, .check]
        case .topK: [.topItems, .add, .increment, .check]
        case .tDigest: [.add, .quantiles, .cumulative, .ranks]
        }
    }

    // MARK: Reading

    func reload() async {
        await read(replacing: phase != .ready) { session in try await self.readInfo(session) }
    }

    private func readInfo(_ session: any RedisSession) async throws {
        let key = context.key, database = context.database
        do {
            switch kind {
            case .bloom: bloom = try await RedisBloomFilters(session: session, database: database).info(of: key)
            case .cuckoo: cuckoo = try await RedisCuckooFilters(session: session, database: database).info(of: key)
            case .countMin: countMin = try await RedisCountMinSketches(session: session, database: database).info(of: key)
            case .topK:
                let service = RedisTopK(session: session, database: database)
                topK = try await service.info(of: key)
                topItems = try await service.items(of: key)
            case .tDigest:
                let service = RedisTDigests(session: session, database: database)
                tDigest = try await service.info(of: key)
                tDigestRange = (try await service.minimum(of: key), try await service.maximum(of: key))
            }
        } catch let error as RedisError where Self.saysMissing(error) {
            throw RedisModuleMissingKey()
        }
    }

    /// Whether a module's error reply says the key isn't there.
    private static func saysMissing(_ error: RedisError) -> Bool {
        let text = error.message.lowercased()
        return text.contains("not found") || text.contains("does not exist") || text.contains("key does not exist")
    }

    // MARK: Running the action

    /// The text the action's button shows.
    var runTitle: String {
        switch action {
        case .topItems: "Refresh"
        case .add: kind == .tDigest ? "Add Values" : "Add Items"
        case .increment: "Add to Counts"
        case .check: kind == .countMin ? "Estimate Counts" : "Check Items"
        case .delete: "Delete Items"
        case .quantiles: "Estimate Values"
        case .cumulative: "Estimate Fractions"
        case .ranks: "Estimate Ranks"
        }
    }

    /// What the input field asks for.
    var placeholder: String {
        switch action {
        case .topItems: ""
        case .add: kind == .tDigest ? "Numbers, separated by spaces, commas or lines" : "One item per line"
        case .increment: "One item per line, then a space and the amount to add: pug 3"
        case .check: "One item per line"
        case .delete: "One item per line (one copy of each is deleted)"
        case .quantiles: "Fractions from 0 to 1, such as 0.5 0.9 0.99"
        case .cumulative, .ranks: "Values, such as 10 25.5 100"
        }
    }

    /// Why the input can't be run, or nil.
    var inputProblem: String? {
        switch action {
        case .topItems:
            return nil
        case .add where kind == .tDigest, .cumulative, .ranks:
            guard let numbers = RedisModuleInput.numbers(input), !numbers.isEmpty else { return "Enter numbers, separated by spaces, commas or lines." }
            return nil
        case .quantiles:
            guard let numbers = RedisModuleInput.numbers(input), !numbers.isEmpty else { return "Enter fractions from 0 to 1." }
            return numbers.allSatisfy { (0...1).contains($0) } ? nil : "Quantiles are fractions from 0 to 1."
        case .increment:
            let lines = RedisModuleInput.lines(input)
            if lines.isEmpty { return "Enter an item and an amount on each line." }
            return lines.allSatisfy { Self.increment($0) != nil } ? nil : "Write each line as the item, a space and a whole amount above 0: pug 3."
        default:
            return RedisModuleInput.lines(input).isEmpty ? "Enter at least one item." : nil
        }
    }

    /// A line of “item amount”.
    static func increment(_ line: String) -> (String, Int64)? {
        guard let space = line.lastIndex(of: " ") else { return nil }
        let item = String(line[..<space]).trimmingCharacters(in: .whitespaces)
        guard !item.isEmpty, let amount = RedisModuleInput.integer(String(line[line.index(after: space)...])), amount > 0 else { return nil }
        return (item, amount)
    }

    /// Runs the action on what's typed.
    func run() async {
        if action == .topItems {
            await reload()
            return
        }
        if let problem = inputProblem {
            notice = .error(problem)
            return
        }
        notice = nil
        switch action {
        case .add: await add()
        case .increment: await incrementCounts()
        case .check: await check()
        case .delete: await deleteItems()
        case .quantiles, .cumulative, .ranks: await estimate()
        case .topItems: break
        }
    }

    private func items(_ lines: [String]) throws -> [Data] {
        try lines.map { try RedisModuleInput.bytes($0, format: context.format) }
    }

    private func shown(_ item: Data) -> String { context.formatted(item).summary(limit: 120) }

    private func add() async {
        let key = context.key, database = context.database, kind = kind, onlyIfMissing = onlyIfMissing
        var results: [Answer] = []
        if kind == .tDigest {
            let values = RedisModuleInput.numbers(input) ?? []
            let made = await change(.edit, title: "Add \(RedisModuleFormat.count(values.count, "value", "values")) to “\(key.text)”?",
                                    message: "The values are added to the production t-digest.", action: "Add") { session in
                try await RedisTDigests(session: session, database: database).add(values, to: key)
                return .saying("Added \(RedisModuleFormat.count(values.count, "value", "values")).")
            }
            if made { await afterChange([]) }
            return
        }
        let lines = RedisModuleInput.lines(input)
        let data: [Data]
        do { data = try items(lines) } catch {
            notice = .error(OpenConnection.message(error))
            return
        }
        let made = await change(.edit, title: "Add \(RedisModuleFormat.count(data.count, "item", "items")) to “\(key.text)”?",
                                message: "The items are added to the production \(kind.noun).", action: "Add") { session in
            switch kind {
            case .bloom:
                let flags = try await RedisBloomFilters(session: session, database: database).add(data, to: key)
                results = zip(data, flags).map { Answer(subject: self.shown($0), answer: $1 ? "Added" : "Probably added before", isYes: $1) }
            case .cuckoo:
                let service = RedisCuckooFilters(session: session, database: database)
                for item in data {
                    let added = onlyIfMissing ? try await service.addIfMissing(item, to: key) : try await service.add(item, to: key)
                    results.append(Answer(subject: self.shown(item), answer: added ? "Added" : "Probably there already, so not added", isYes: added))
                }
            case .topK:
                let expelled = try await RedisTopK(session: session, database: database).add(data, to: key)
                results = zip(data, expelled).map { item, out in
                    Answer(subject: self.shown(item), answer: out.map { "Added, pushing “\(self.shown($0))” out of the list" } ?? "Added", isYes: true)
                }
            case .countMin, .tDigest:
                break
            }
            return .saying("Added \(RedisModuleFormat.count(data.count, "item", "items")).")
        }
        if made { await afterChange(results) }
    }

    private func incrementCounts() async {
        let key = context.key, database = context.database, kind = kind
        let pairs = RedisModuleInput.lines(input).compactMap(Self.increment)
        let data: [Data]
        do { data = try items(pairs.map(\.0)) } catch {
            notice = .error(OpenConnection.message(error))
            return
        }
        var results: [Answer] = []
        let made = await change(.edit, title: "Add to the counts of \(RedisModuleFormat.count(pairs.count, "item", "items")) in “\(key.text)”?",
                                message: "The counts change in the production \(kind.noun).", action: "Add") { session in
            if kind == .countMin {
                let increments = zip(data, pairs).map { RedisCountMinIncrement(item: $0, amount: $1.1) }
                let counts = try await RedisCountMinSketches(session: session, database: database).increment(increments, in: key)
                results = zip(data, counts).map { Answer(subject: self.shown($0), answer: "About \($1.formatted()) now", isYes: true) }
            } else {
                let increments = zip(data, pairs).map { RedisTopKIncrement(item: $0, amount: $1.1) }
                let expelled = try await RedisTopK(session: session, database: database).increment(increments, in: key)
                results = zip(data, expelled).map { item, out in
                    Answer(subject: self.shown(item), answer: out.map { "Counted, pushing “\(self.shown($0))” out of the list" } ?? "Counted", isYes: true)
                }
            }
            return .saying("Added to \(RedisModuleFormat.count(pairs.count, "count", "counts")).")
        }
        if made { await afterChange(results) }
    }

    private func check() async {
        let key = context.key, database = context.database, kind = kind
        let data: [Data]
        do { data = try items(RedisModuleInput.lines(input)) } catch {
            notice = .error(OpenConnection.message(error))
            return
        }
        var results: [Answer] = []
        let ok = await read(replacing: false) { session in
            switch kind {
            case .bloom:
                let flags = try await RedisBloomFilters(session: session, database: database).contains(data, in: key)
                results = zip(data, flags).map { Answer(subject: self.shown($0), answer: $1 ? "Probably added" : "Not added (certain)", isYes: $1) }
            case .cuckoo:
                let service = RedisCuckooFilters(session: session, database: database)
                for item in data {
                    let found = try await service.contains(item, in: key)
                    let copies = found ? try await service.count(of: item, in: key) : 0
                    let answer = found ? "Probably added" + (copies > 1 ? ", about \(copies.formatted()) copies" : "") : "Not added (certain)"
                    results.append(Answer(subject: self.shown(item), answer: answer, isYes: found))
                }
            case .countMin:
                let counts = try await RedisCountMinSketches(session: session, database: database).counts(of: data, in: key)
                results = zip(data, counts).map { Answer(subject: self.shown($0), answer: "About \($1.formatted()) (never fewer)", isYes: $1 > 0) }
            case .topK:
                let flags = try await RedisTopK(session: session, database: database).contains(data, in: key)
                results = zip(data, flags).map { Answer(subject: self.shown($0), answer: $1 ? "Among the top items" : "Not among the top items", isYes: $1) }
            case .tDigest:
                break
            }
        }
        if ok { answers = results }
    }

    private func deleteItems() async {
        let key = context.key, database = context.database
        let data: [Data]
        do { data = try items(RedisModuleInput.lines(input)) } catch {
            notice = .error(OpenConnection.message(error))
            return
        }
        var results: [Answer] = []
        let made = await change(.delete, title: "Delete \(RedisModuleFormat.count(data.count, "item", "items")) from “\(key.text)”?",
                                message: "One copy of each item is deleted. The filter stays, even when it’s left empty.", action: "Delete") { session in
            let service = RedisCuckooFilters(session: session, database: database)
            for item in data {
                let deleted = try await service.delete(item, from: key)
                results.append(Answer(subject: self.shown(item), answer: deleted ? "Deleted one copy" : "Not found", isYes: deleted))
            }
            return .saying("Deleted \(RedisModuleFormat.count(results.filter { $0.isYes == true }.count, "item", "items")).")
        }
        if made { await afterChange(results) }
    }

    private func estimate() async {
        let key = context.key, database = context.database, action = action
        let numbers = RedisModuleInput.numbers(input) ?? []
        var results: [Answer] = []
        let ok = await read(replacing: false) { session in
            let service = RedisTDigests(session: session, database: database)
            switch action {
            case .quantiles:
                let values = try await service.quantiles(numbers, in: key)
                results = zip(numbers, values).map { Answer(subject: "Quantile \(RedisModuleFormat.number($0))", answer: Self.estimate($1), isYes: nil) }
            case .cumulative:
                let fractions = try await service.cumulativeFractions(of: numbers, in: key)
                results = zip(numbers, fractions).map { value, fraction in
                    Answer(subject: "At or below \(RedisModuleFormat.number(value))",
                           answer: fraction.isNaN ? "No values yet" : "\(RedisModuleFormat.estimate(fraction)) (\((fraction * 100).formatted(.number.precision(.fractionLength(0...2))))%)",
                           isYes: nil)
                }
            case .ranks:
                let ranks = try await service.ranks(of: numbers, in: key)
                let reverse = try await service.reverseRanks(of: numbers, in: key)
                results = zip(numbers, zip(ranks, reverse)).map { value, pair in
                    Answer(subject: "Value \(RedisModuleFormat.number(value))", answer: Self.rank(pair.0, reverse: pair.1), isYes: nil)
                }
            default:
                break
            }
        }
        if ok { answers = results }
    }

    private static func estimate(_ value: Double) -> String {
        value.isNaN ? "No values yet" : "About \(RedisModuleFormat.estimate(value))"
    }

    private static func rank(_ rank: Int64, reverse: Int64) -> String {
        switch rank {
        case -2: "No values yet"
        case -1: "Below the smallest value"
        default: "Rank \(rank.formatted()) from the smallest, \(reverse.formatted()) from the largest"
        }
    }

    private func afterChange(_ results: [Answer]) async {
        answers = results
        await read(replacing: false) { session in try await self.readInfo(session) }
    }

    // MARK: Describing

    var facts: [RedisModuleFact] {
        func count(_ value: Int64) -> String { value.formatted() }
        switch kind {
        case .bloom:
            guard let info = bloom else { return [] }
            return [RedisModuleFact("Capacity", count(info.capacity), help: "Items it was made for before it grows"),
                    RedisModuleFact("Items Added", count(info.itemCount)),
                    RedisModuleFact("Size", RedisModuleFormat.bytes(info.size)),
                    RedisModuleFact("Sub-Filters", count(info.filterCount), help: "A filter adds one each time it grows"),
                    RedisModuleFact("Grows By", info.expansionRate.map { "×\($0)" } ?? "Doesn’t grow")]
        case .cuckoo:
            guard let info = cuckoo else { return [] }
            return [RedisModuleFact("Items Added", count(info.insertedCount)),
                    RedisModuleFact("Items Deleted", count(info.deletedCount)),
                    RedisModuleFact("Size", RedisModuleFormat.bytes(info.size)),
                    RedisModuleFact("Buckets", count(info.bucketCount)),
                    RedisModuleFact("Bucket Size", count(info.bucketSize), help: "Items per bucket"),
                    RedisModuleFact("Sub-Filters", count(info.filterCount)),
                    RedisModuleFact("Grows By", info.expansionRate.map { "×\($0)" } ?? "—"),
                    RedisModuleFact("Max Iterations", info.maxIterations.map(count) ?? "—", help: "How many times an item is moved to make room before the filter grows")]
        case .countMin:
            guard let info = countMin else { return [] }
            return [RedisModuleFact("Total Count", count(info.count), help: "Every amount added, together"),
                    RedisModuleFact("Width", count(info.width), help: "Counters per row"),
                    RedisModuleFact("Depth", count(info.depth), help: "Rows of counters")]
        case .topK:
            guard let info = topK else { return [] }
            return [RedisModuleFact("Keeps", "The top \(count(info.k))"),
                    RedisModuleFact("Width", count(info.width), help: "Counters per row"),
                    RedisModuleFact("Depth", count(info.depth), help: "Rows of counters"),
                    RedisModuleFact("Decay", RedisModuleFormat.number(info.decay), help: "The chance a colliding counter goes down")]
        case .tDigest:
            guard let info = tDigest else { return [] }
            var facts = [RedisModuleFact("Values Added", info.observations.map(count) ?? RedisModuleFormat.number(info.mergedWeight + info.unmergedWeight)),
                         RedisModuleFact("Smallest", tDigestRange.minimum.map(RedisModuleFormat.number) ?? "—"),
                         RedisModuleFact("Largest", tDigestRange.maximum.map(RedisModuleFormat.number) ?? "—"),
                         RedisModuleFact("Compression", count(info.compression), help: "More is more accurate and takes more memory"),
                         RedisModuleFact("Capacity", count(info.capacity)),
                         RedisModuleFact("Nodes", "\(count(info.mergedNodes)) merged, \(count(info.unmergedNodes)) waiting"),
                         RedisModuleFact("Compressions", count(info.totalCompressions))]
            if let memory = info.memoryUsage { facts.append(RedisModuleFact("Memory", RedisModuleFormat.bytes(memory))) }
            return facts
        }
    }

    /// A top-k item as shown.
    func shownItem(_ item: RedisTopKItem) -> String { shown(item.item) }
}

// MARK: The Value menu

extension RedisProbabilisticModel: RedisModuleValueCommands {
    func canPerform(_ command: RedisModuleValueCommand) -> Bool {
        switch command {
        case .addElement: canEdit && phase == .ready
        case .refresh: true
        case .copyValue: phase == .ready && !answers.isEmpty
        default: false
        }
    }

    func perform(_ command: RedisModuleValueCommand) {
        switch command {
        case .addElement: action = .add
        case .refresh: Task { await reload() }
        case .copyValue: copy(answers.map { "\($0.subject)\t\($0.answer)" }.joined(separator: "\n"), saying: "the answers")
        default: break
        }
    }

    func title(for command: RedisModuleValueCommand) -> String? {
        switch command {
        case .addElement: kind == .tDigest ? "Add Values…" : "Add Items…"
        case .copyValue: "Copy Answers"
        default: nil
        }
    }
}
