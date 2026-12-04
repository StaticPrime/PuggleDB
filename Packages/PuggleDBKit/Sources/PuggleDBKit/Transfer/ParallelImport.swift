import Foundation

// MARK: How many at once

/// How many files an import of several runs at once, worked out from the files' sizes, the Mac, and the connections the
/// database can give it.
///
/// Every import reads its file a chunk at a time, so what a running import costs isn't its file in memory: it's a
/// connection, a core to read and convert the file, and the server's work to write it. Small files spend most of their
/// time on what every file costs (opening it, finding its columns, making or checking the target, the round trips of
/// its few batches), so many of them run at once. Large files keep the server and its disk busy, where loads side by
/// side stop going faster and slow everything else on the server, so fewer of them run at once: the files running
/// together may hold at most `byteBudget` bytes between them. One file always runs, however large.
public struct ImportConcurrency: Hashable, Sendable {
    /// What the Mac has to give.
    public struct Machine: Hashable, Sendable {
        /// Cores macOS lets the app use.
        public var processors: Int
        /// Bytes of memory.
        public var memory: UInt64

        public init(processors: Int, memory: UInt64) {
            self.processors = processors
            self.memory = memory
        }

        /// This Mac.
        public static var current: Machine {
            Machine(processors: ProcessInfo.processInfo.activeProcessorCount, memory: ProcessInfo.processInfo.physicalMemory)
        }
    }

    /// The most files imported at once, whatever their sizes.
    public static let ceiling = 8
    /// The bytes the running files may hold between them: a thirty-second of the Mac's memory, kept between these.
    public static let smallestBudget: Int64 = 256 << 20
    public static let largestBudget: Int64 = 2 << 30
    /// Cores left for the app itself and the rest of the Mac.
    public static let sparedProcessors = 2

    /// The most files imported at once.
    public var maxRunning: Int
    /// The most bytes the files being imported at once may hold between them. A file larger than this still runs,
    /// alone.
    public var byteBudget: Int64

    public init(maxRunning: Int, byteBudget: Int64) {
        self.maxRunning = max(maxRunning, 1)
        self.byteBudget = max(byteBudget, 0)
    }

    /// The limits for a database that can give an import of several files `connections` connections at once.
    public init(connections: Int, machine: Machine = .current) {
        let processors = max(machine.processors - Self.sparedProcessors, 1)
        let budget = Int64(clamping: machine.memory / 32)
        self.init(maxRunning: min(connections, processors, Self.ceiling), byteBudget: min(max(budget, Self.smallestBudget), Self.largestBudget))
    }

    /// MongoDB: imports write through the connection pool the window browses with, so two of its connections are left
    /// for that.
    public static func mongoDB(maxConnections: Int, machine: Machine = .current) -> ImportConcurrency {
        ImportConcurrency(connections: max(maxConnections - 2, 1), machine: machine)
    }

    /// PostgreSQL and SQL Server: each import opens a connection of its own, outside the pool the window uses.
    public static func relational(machine: Machine = .current) -> ImportConcurrency {
        ImportConcurrency(connections: ceiling, machine: machine)
    }

    /// Redis: key files are written through the connection pool, of four, one left for browsing.
    public static func redis(machine: Machine = .current) -> ImportConcurrency {
        ImportConcurrency(connections: 3, machine: machine)
    }

    /// How many of these files start together, for the Import sheet to say: the first files the schedule starts, before
    /// any has finished.
    public func startingTogether(_ items: [ParallelImport.Item]) -> Int {
        var schedule = ImportSchedule(items: items, concurrency: self)
        var started = 0
        while schedule.nextToStart() != nil { started += 1 }
        return started
    }
}

// MARK: Running several

/// Runs the imports of several files (or a dump's collections) side by side, as many at once as `ImportConcurrency`
/// allows, and puts their reports together.
public enum ParallelImport {
    /// One file of the import.
    public struct Item: Hashable, Sendable {
        /// What a person calls it: "orders.csv", "shop.orders".
        public var name: String
        /// Its size, for the schedule and the progress.
        public var bytes: Int64
        /// What it goes into, such as "shop.orders": items with the same target share it.
        public var target: String
        /// It empties or makes its target first (Drop First, Truncate First, a new table). Only the first item of a
        /// target does: the others with that target wait for it and then only add to it (their job is told so), so
        /// the target is emptied or made once.
        public var preparesTarget: Bool
        /// Targets whose items are done before this one starts: those its rows refer to (a MySQL table's foreign keys).
        /// Targets that wait for each other in a circle don't wait. Told apart scalar by scalar, as targets are: an item
        /// whose rows refer to two tables whose names differ only in how an accent is written waits for both.
        public var after: Set<ScalarName>
        /// The target whose first item empties this item’s target too, with its own (MySQL tables whose rows refer to one
        /// another): this item waits for that one and then only adds, as if they had one target. Nil when its own target’s
        /// first item prepares it.
        public var preparedBy: String?

        public init(name: String, bytes: Int64, target: String, preparesTarget: Bool = false, after: Set<ScalarName> = [], preparedBy: String? = nil) {
            self.name = name
            self.bytes = max(bytes, 0)
            self.target = target
            self.preparesTarget = preparesTarget
            self.after = after
            self.preparedBy = preparedBy
        }
    }

    /// What the items are, in progress and in the reasons a part wasn't done.
    public struct Noun: Hashable, Sendable {
        public var singular: String
        public var plural: String

        public init(singular: String, plural: String) {
            self.singular = singular
            self.plural = plural
        }

        public static let file = Noun(singular: "file", plural: "files")
        public static let collection = Noun(singular: "collection", plural: "collections")
    }

    /// Runs one item: `index` is its place in the list, and `isFirstOfTarget` says whether it's the first with its
    /// target (only that one empties or makes the target). It reads `stop` between batches.
    public typealias Work = @Sendable (_ index: Int, _ isFirstOfTarget: Bool, _ stop: TransferStopSignal,
                                       _ progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> TransferReport

    /// Runs every item, the largest first, as many at once as `concurrency` allows; smaller ones fill what the larger
    /// leave. A file that can't be imported (its job throws) doesn't end the others: it's a part with its problem and
    /// an issue. With `stopsAtFirstError`, the first item that fails or counts a failure stops the rest: those running
    /// end after their batch, and those not started aren't. Stop ends them all after their batches. The report adds
    /// up the items' numbers, keeps each one's issues under its name, and has a part per item, in the list's order.
    /// Throws when no item could be imported, with the first one's error. One item runs as it would alone.
    public static func run(_ items: [Item], concurrency: ImportConcurrency, noun: Noun = .file, stopsAtFirstError: Bool = false,
                           stop: TransferStopSignal = TransferStopSignal(), progress: @escaping @Sendable (TransferProgress) -> Void = { _ in },
                           work: @escaping Work) async throws -> TransferReport {
        if items.count == 1 { return try await work(0, true, stop, progress) }
        var runner = ParallelImportRunner(items: items, concurrency: concurrency, noun: noun, stopsAtFirstError: stopsAtFirstError, stop: stop,
                                          progress: progress, work: work)
        return try await runner.run()
    }
}

// MARK: The schedule

/// Which item starts next: the largest that fits, once a slot is free and what it waits for is done. A plain value, so
/// the runner and the Import sheet's count share it, and tests step through it.
struct ImportSchedule {
    let items: [ParallelImport.Item]
    let concurrency: ImportConcurrency
    /// Not started yet, the largest first (the list's order between equal sizes).
    private(set) var pending: [Int]
    /// Started and not finished, with their sizes.
    private(set) var running: [Int: Int64] = [:]
    /// For each item whose target another prepares, that item: the first of its target (or of `preparedBy`'s).
    private let firstOfTarget: [Int: Int]
    /// First items that finished, and whether they left their target ready for the others.
    private var readied: [Int: Bool] = [:]
    /// For each item that waits for others' targets, those targets' items.
    private let preceding: [Int: [Int]]
    /// Items that finished, or never will start.
    private var done = Set<Int>()

    init(items: [ParallelImport.Item], concurrency: ImportConcurrency) {
        self.items = items
        self.concurrency = concurrency
        pending = items.indices.sorted { lhs, rhs in
            items[lhs].bytes != items[rhs].bytes ? items[lhs].bytes > items[rhs].bytes : lhs < rhs
        }
        // Targets are the same when their names are, scalar by scalar: `é` and `e` with U+0301 are two tables.
        var firsts: [ScalarName: Int] = [:]
        for index in items.indices where firsts[ScalarName(items[index].target)] == nil { firsts[ScalarName(items[index].target)] = index }
        var firstOfTarget: [Int: Int] = [:]
        for index in items.indices {
            let first = items[index].preparedBy.flatMap { firsts[ScalarName($0)] } ?? firsts[ScalarName(items[index].target)]
            if let first, first != index { firstOfTarget[index] = first }
        }
        self.firstOfTarget = firstOfTarget
        preceding = Self.preceding(items)
    }

    /// For each item, the items of the targets it waits for, its own left out; a target that would wait for itself
    /// through others doesn't wait for those.
    private static func preceding(_ items: [ParallelImport.Item]) -> [Int: [Int]] {
        guard items.contains(where: { !$0.after.isEmpty }) else { return [:] }
        let indexes = Dictionary(grouping: items.indices, by: { ScalarName(items[$0].target) })
        var waits: [ScalarName: Set<ScalarName>] = [:]
        for item in items {
            let own = ScalarName(item.target)
            for target in item.after where target != own && indexes[target] != nil { waits[own, default: []].insert(target) }
        }
        /// Whether `target` waits for `other`, straight or through others.
        func reaches(_ target: ScalarName, _ other: ScalarName) -> Bool {
            var seen: Set<ScalarName> = [target]
            var next = [target]
            while let current = next.popLast() {
                for waited in waits[current] ?? [] {
                    if waited == other { return true }
                    if seen.insert(waited).inserted { next.append(waited) }
                }
            }
            return false
        }
        var result: [Int: [Int]] = [:]
        for index in items.indices {
            let own = ScalarName(items[index].target)
            let targets = (waits[own] ?? []).filter { !reaches($0, own) }
            let found = targets.flatMap { indexes[$0] ?? [] }.sorted()
            if !found.isEmpty { result[index] = found }
        }
        return result
    }

    func isFirstOfTarget(_ index: Int) -> Bool { firstOfTarget[index] == nil }

    /// The first item of `index`'s target, when `index` must wait for it: it empties or makes the target.
    func awaited(by index: Int) -> Int? {
        guard let first = firstOfTarget[index], items[first].preparesTarget else { return nil }
        return first
    }

    /// The item `index` still waits for, if any: the first of its target, when that one empties or makes it and hasn't left
    /// it ready, else an item of a target it comes after.
    func waiting(for index: Int) -> Int? {
        if let first = awaited(by: index), readied[first] != true { return first }
        return preceding[index]?.first { !done.contains($0) }
    }

    var runningBytes: Int64 { running.values.reduce(0, +) }
    var isDone: Bool { pending.isEmpty && running.isEmpty }

    /// Starts the next item and says which, or nil when none can start now: every slot is taken, the largest that
    /// waits for nothing doesn't fit the bytes left, or all wait for an item still running.
    mutating func nextToStart() -> Int? {
        guard running.count < concurrency.maxRunning else { return nil }
        let used = runningBytes
        for (position, index) in pending.enumerated() {
            if waiting(for: index) != nil { continue }
            guard running.isEmpty || used + items[index].bytes <= concurrency.byteBudget else { continue }
            pending.remove(at: position)
            running[index] = items[index].bytes
            return index
        }
        return nil
    }

    /// An item ended. `readied` says whether, as the first of its target, it left the target ready for the others:
    /// false when it failed or was stopped, and then they don't run (`blocked()`).
    mutating func finished(_ index: Int, readied: Bool) {
        running[index] = nil
        done.insert(index)
        if isFirstOfTarget(index) { self.readied[index] = readied }
    }

    /// Takes out the items that can't run because the first of their target ended without readying it, with that item.
    mutating func blocked() -> [(index: Int, first: Int)] {
        var taken: [(index: Int, first: Int)] = []
        var kept: [Int] = []
        for index in pending {
            if let first = awaited(by: index), readied[first] == false {
                taken.append((index, first))
                done.insert(index)
            } else {
                kept.append(index)
            }
        }
        pending = kept
        return taken
    }

    /// Takes out every item not started: the import was stopped.
    mutating func takePending() -> [Int] {
        defer { pending = [] }
        return pending
    }

    /// Takes out the items not started that `isTaken` picks (those cancelled on their own), in the order they'd have
    /// started.
    mutating func takePending(where isTaken: (Int) -> Bool) -> [Int] {
        let taken = pending.filter(isTaken)
        pending.removeAll(where: isTaken)
        done.formUnion(taken)
        return taken
    }
}

// MARK: The runner

private struct ParallelImportRunner {
    private enum Outcome {
        case finished(TransferReport)
        case failed(any Error)
        /// Not started, and why.
        case notRun(String)
        /// Cancelled before it started, on its own or with the whole job.
        case cancelledFirst
    }

    /// The progress of every item, added up and sent at most every `ProgressReporter.interval` (and at once when an
    /// item starts or ends), with each item's own as a part.
    private struct Progress: Sendable {
        /// A finished item's numbers.
        struct Final: Sendable {
            var documents: Int
            var skipped: Int
            var failed: Int
        }

        var items: [TransferProgress]
        var states: [TransferProgress.Part.State]
        var finals: [Int: Final] = [:]
        var done = 0
        var lastSent: ContinuousClock.Instant?
    }

    let items: [ParallelImport.Item]
    let concurrency: ImportConcurrency
    let noun: ParallelImport.Noun
    let stopsAtFirstError: Bool
    let stop: TransferStopSignal
    let progress: @Sendable (TransferProgress) -> Void
    let work: ParallelImport.Work
    private var outcomes: [Int: Outcome] = [:]
    /// Items that ended part-way because they were cancelled (on their own, or with the whole job).
    private var cancelled = Set<Int>()
    /// The item whose failure stopped the others, with Stop at the First Error.
    private var stoppedBy: Int?

    init(items: [ParallelImport.Item], concurrency: ImportConcurrency, noun: ParallelImport.Noun, stopsAtFirstError: Bool, stop: TransferStopSignal,
         progress: @escaping @Sendable (TransferProgress) -> Void, work: @escaping ParallelImport.Work) {
        self.items = items
        self.concurrency = concurrency
        self.noun = noun
        self.stopsAtFirstError = stopsAtFirstError
        self.stop = stop
        self.progress = progress
        self.work = work
    }

    /// Whether the person cancelled `index`: the whole job, or that item on its own.
    private func isCancelled(_ index: Int) -> Bool { stop.isStopped || stop.isStopped(part: index) }

    mutating func run() async throws -> TransferReport {
        let clock = ContinuousClock()
        let start = clock.now
        // Stopped by the person (through `stop`) or by the first failure.
        let signal = TransferStopSignal(following: stop)
        var schedule = ImportSchedule(items: items, concurrency: concurrency)
        // An item that waits for the first of its target says so until that one has finished.
        let waits: [TransferProgress.Part.State] = items.indices.map { .waiting(after: schedule.waiting(for: $0).map { items[$0].name }) }
        let tracker = LockedValue(Progress(items: Array(repeating: TransferProgress(), count: items.count), states: waits))
        let names = items.map(\.name)
        let sizes = items.map(\.bytes)
        let total = sizes.reduce(0, +)
        let noun = noun
        let deliver = progress
        // Sent while the progress is locked, so reports leave in the order they were made and a file never looks as if it
        // went back.
        let send = { @Sendable (force: Bool) in
            tracker.withLock { state in
                let now = ContinuousClock.now
                if !force, let last = state.lastSent, last.duration(to: now) < ProgressReporter.interval { return }
                state.lastSent = now
                var sum = TransferProgress(expectedBytes: total > 0 ? total : nil)
                for item in state.items {
                    sum.documents += item.documents
                    sum.bytes += item.bytes
                }
                sum.item = "\(TransferText.number(state.done)) of \(TransferText.number(names.count)) \(noun.plural)"
                sum.parts = names.indices.map { index in
                    let item = state.items[index]
                    var part = TransferProgress.Part(id: index, name: names[index], state: state.states[index], documents: item.documents,
                                                     bytes: item.bytes, expectedBytes: item.expectedBytes ?? (sizes[index] > 0 ? sizes[index] : nil))
                    if let final = state.finals[index] {
                        part.documents = final.documents
                        part.skipped = final.skipped
                        part.failed = final.failed
                    }
                    return part
                }
                deliver(sum)
            }
        }
        send(true)

        try await withThrowingTaskGroup(of: (Int, Result<TransferReport, any Error>).self) { group in
            while !schedule.isDone {
                var changed = false
                // Items cancelled on their own before they started never do; one that would have emptied or made its
                // target leaves the others of that target out too.
                let stop = stop
                for index in schedule.takePending(where: { stop.isStopped(part: $0) }) {
                    markCancelledFirst(index, in: &schedule, tracker: tracker)
                    changed = true
                }
                for (index, first) in schedule.blocked() {
                    let why = cancelled.contains(first) || { if case .cancelledFirst? = outcomes[first] { true } else { false } }()
                        ? "was cancelled" : "couldn’t be"
                    let reason = "It wasn’t imported, as \(items[first].name), which \(Self.prepares(items[index].target)), \(why)."
                    outcomes[index] = .notRun(reason)
                    tracker.withLock { $0.states[index] = .notRun(reason) }
                    changed = true
                }
                if signal.isStopped {
                    for index in schedule.takePending() {
                        if let stoppedBy, !stop.isStopped {
                            let reason = "It wasn’t imported: the import stopped at the first failure, in \(items[stoppedBy].name)."
                            outcomes[index] = .notRun(reason)
                            tracker.withLock { $0.states[index] = .notRun(reason) }
                        } else {
                            outcomes[index] = .cancelledFirst
                            tracker.withLock { $0.states[index] = .cancelled(started: false) }
                        }
                        changed = true
                    }
                } else {
                    while let index = schedule.nextToStart() {
                        // Cancelled just now, between the sweep above and here.
                        if stop.isStopped(part: index) {
                            markCancelledFirst(index, in: &schedule, tracker: tracker)
                            changed = true
                            continue
                        }
                        let isFirst = schedule.isFirstOfTarget(index)
                        let work = work
                        let itemSignal = TransferStopSignal(following: signal, part: index)
                        tracker.withLock { $0.states[index] = .running }
                        changed = true
                        group.addTask {
                            let report = await Result(catching: {
                                try await work(index, isFirst, itemSignal) { itemProgress in
                                    tracker.withLock { $0.items[index] = itemProgress }
                                    send(false)
                                }
                            })
                            return (index, report)
                        }
                    }
                }
                if changed { send(true) }
                guard let (index, result) = try await group.next() else { break }
                let readied: Bool
                let ended: TransferProgress.Part.State
                var final: Progress.Final?
                switch result {
                case .success(let report):
                    outcomes[index] = .finished(report)
                    readied = !report.wasStopped && !(report.documents == 0 && report.failed > 0)
                    if report.wasStopped, isCancelled(index) {
                        cancelled.insert(index)
                        ended = .cancelled(started: true)
                    } else if report.wasStopped, let stoppedBy {
                        ended = .stopped(atFailureIn: items[stoppedBy].name)
                    } else {
                        ended = .finished
                    }
                    if stopsAtFirstError, report.failed > 0, stoppedBy == nil { stoppedBy = index }
                    final = Progress.Final(documents: report.documents, skipped: report.skipped, failed: report.failed)
                case .failure(let error):
                    if error is CancellationError || Task.isCancelled { throw CancellationError() }
                    outcomes[index] = .failed(error)
                    readied = false
                    if stopsAtFirstError, stoppedBy == nil { stoppedBy = index }
                    ended = .failed(Self.message(error))
                }
                if stoppedBy != nil { signal.stop() }
                schedule.finished(index, readied: readied)
                // A finished item counts all of its file, whatever it last reported.
                let fileBytes: Int64 = if case .success = result { items[index].bytes } else { 0 }
                // Items that waited for this one now wait for another, or only for a free slot.
                let waiting = waiting(in: schedule)
                let finalNumbers = final
                tracker.withLock { state in
                    state.done += 1
                    state.items[index].bytes = max(state.items[index].bytes, fileBytes)
                    state.states[index] = ended
                    if let finalNumbers { state.finals[index] = finalNumbers }
                    for item in waiting { state.states[item.index] = .waiting(after: item.after) }
                }
                send(true)
            }
        }
        return try report(duration: start.duration(to: clock.now))
    }

    /// An item cancelled on its own before it started: it ends there, and the others of its target, if it was to empty
    /// or make it first, are left out (`ImportSchedule.blocked()`).
    private mutating func markCancelledFirst(_ index: Int, in schedule: inout ImportSchedule, tracker: LockedValue<Progress>) {
        outcomes[index] = .cancelledFirst
        schedule.finished(index, readied: false)
        let waiting = waiting(in: schedule)
        tracker.withLock { state in
            for item in waiting { state.states[item.index] = .waiting(after: item.after) }
            state.states[index] = .cancelled(started: false)
        }
    }

    /// The items not started, each with the one it waits for.
    private func waiting(in schedule: ImportSchedule) -> [(index: Int, after: String?)] {
        schedule.pending.map { (index: $0, after: schedule.waiting(for: $0).map { items[$0].name }) }
    }

    /// The items' reports put together, in the list's order. It was stopped only when the whole job was cancelled: an
    /// item cancelled on its own, or stopped at another's failure, says so in its part.
    private func report(duration: Duration) throws -> TransferReport {
        var report = TransferReport(wasStopped: stop.isStopped, duration: duration)
        var finishedAny = false
        var firstError: (any Error)?
        for (index, item) in items.enumerated() {
            switch outcomes[index] {
            case .finished(let part):
                finishedAny = true
                report.documents += part.documents
                report.skipped += part.skipped
                report.failed += part.failed
                for issue in part.issues { report.record(Self.issue(issue, in: item.name)) }
                var problem: String?
                if cancelled.contains(index) {
                    problem = "It was cancelled part-way."
                } else if part.wasStopped {
                    problem = stoppedBy.map { "It was stopped at the first failure, in \(items[$0].name)." } ?? "It was stopped part-way."
                }
                report.parts.append(TransferReport.Part(name: item.name, documents: part.documents, skipped: part.skipped, failed: part.failed,
                                                        problem: problem, wasCancelled: cancelled.contains(index)))
            case .failed(let error):
                if firstError == nil { firstError = error }
                let message = Self.message(error)
                report.record(TransferIssue(location: item.name, message: message))
                report.parts.append(TransferReport.Part(name: item.name, problem: message))
            case .notRun(let reason):
                report.parts.append(TransferReport.Part(name: item.name, problem: reason))
            case .cancelledFirst:
                report.parts.append(TransferReport.Part(name: item.name, problem: "It was cancelled before it started.", wasCancelled: true))
            case nil:
                report.parts.append(TransferReport.Part(name: item.name, problem: "It wasn’t imported."))
            }
        }
        if !finishedAny, let firstError { throw firstError }
        return report
    }

    /// An item's issue, under the item's name unless it already names it ("orders.bson, document 7").
    static func issue(_ issue: TransferIssue, in name: String) -> TransferIssue {
        if issue.location.isEmpty { return TransferIssue(location: name, message: issue.message) }
        if issue.location.hasPrefix(name) { return issue }
        return TransferIssue(location: name + ", " + issue.location, message: issue.message)
    }

    /// "empties or makes shop.orders first".
    static func prepares(_ target: String) -> String {
        "empties or makes \(target) first"
    }

    static func message(_ error: any Error) -> String {
        if let error = error as? TransferError { return error.message }
        if let description = (error as? any LocalizedError)?.errorDescription { return description }
        return error.localizedDescription
    }
}

private extension Result where Failure == any Error {
    init(catching body: () async throws -> Success) async {
        do {
            self = .success(try await body())
        } catch {
            self = .failure(error)
        }
    }
}
