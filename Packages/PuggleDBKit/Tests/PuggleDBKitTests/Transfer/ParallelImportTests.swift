import Foundation
import Testing
@testable import PuggleDBKit

/// Imports of several files at once: how many run together (from the files' sizes, the Mac and the connections), the
/// order they start in, the first file of a target preparing it for the others, and reports put together.
@Suite("Importing several files at once", .timeLimit(.minutes(1)))
struct ParallelImportTests {
    private static let mac = ImportConcurrency.Machine(processors: 16, memory: 64 << 30)
    private static let mb: Int64 = 1 << 20

    private static func item(_ name: String, _ megabytes: Int64, target: String? = nil, prepares: Bool = false) -> ParallelImport.Item {
        ParallelImport.Item(name: name, bytes: megabytes * mb, target: target ?? name, preparesTarget: prepares)
    }

    // MARK: How many at once

    @Test("The limits come from the connections the kind can spare, the Mac's cores and memory: catches a pool emptied by imports or a small Mac swamped")
    func limits() {
        let mongo = ImportConcurrency.mongoDB(maxConnections: 10, machine: Self.mac)
        #expect(mongo.maxRunning == 8 && mongo.byteBudget == 2 << 30)
        // Two of the pool's connections stay for browsing, and one import always runs.
        #expect(ImportConcurrency.mongoDB(maxConnections: 5, machine: Self.mac).maxRunning == 3)
        #expect(ImportConcurrency.mongoDB(maxConnections: 1, machine: Self.mac).maxRunning == 1)
        #expect(ImportConcurrency.redis(machine: Self.mac).maxRunning == 3)
        #expect(ImportConcurrency.relational(machine: Self.mac).maxRunning == ImportConcurrency.ceiling)
        // Two cores stay for the app and the Mac.
        let small = ImportConcurrency.relational(machine: .init(processors: 4, memory: 8 << 30))
        #expect(small.maxRunning == 2)
        // A thirty-second of the memory, kept between 256 MB and 2 GB.
        #expect(small.byteBudget == 256 << 20)
        #expect(ImportConcurrency.relational(machine: .init(processors: 8, memory: 16 << 30)).byteBudget == 512 << 20)
        #expect(ImportConcurrency.relational(machine: .init(processors: 1, memory: 1 << 30)).maxRunning == 1)
    }

    @Test("Many small files start together up to the slots; large files only as many as fit the budget; one too large for it runs alone")
    func startingTogether() {
        let limits = ImportConcurrency(maxRunning: 4, byteBudget: 1000 * Self.mb)
        #expect(limits.startingTogether((1...12).map { Self.item("f\($0).csv", 5) }) == 4)
        #expect(limits.startingTogether((1...6).map { Self.item("f\($0).csv", 400) }) == 2)
        #expect(limits.startingTogether([Self.item("huge.json", 5000), Self.item("big.json", 600)]) == 1)
        #expect(limits.startingTogether([]) == 0)
    }

    @Test("The largest file starts first and smaller ones fill what the budget leaves: catches the largest file left to run alone at the end")
    func largestFirstWithBackfill() {
        let items = [Self.item("a", 100), Self.item("b", 700), Self.item("c", 400), Self.item("d", 200), Self.item("e", 50)]
        var schedule = ImportSchedule(items: items, concurrency: ImportConcurrency(maxRunning: 4, byteBudget: 1000 * Self.mb))
        // b (700) first; c (400) doesn't fit beside it, d (200) does, then a (100): 1,000, so e (50) waits too.
        #expect(schedule.nextToStart() == 1)
        #expect(schedule.nextToStart() == 3)
        #expect(schedule.nextToStart() == 0)
        #expect(schedule.nextToStart() == nil)
        schedule.finished(1, readied: true)
        #expect(schedule.nextToStart() == 2)
        #expect(schedule.nextToStart() == 4)
        #expect(schedule.nextToStart() == nil)
    }

    @Test("Files going into the same target wait for the first of them when it empties or makes the target, and only then: catches a table made twice or dropped under another file")
    func waitingForTheFirstOfATarget() {
        let items = [Self.item("orders-1", 10, target: "orders", prepares: true), Self.item("orders-2", 500, target: "orders", prepares: true),
                     Self.item("people", 20, target: "people"), Self.item("people-2", 20, target: "people")]
        var schedule = ImportSchedule(items: items, concurrency: ImportConcurrency(maxRunning: 8, byteBudget: 1 << 40))
        #expect(schedule.isFirstOfTarget(0) && !schedule.isFirstOfTarget(1) && schedule.isFirstOfTarget(2) && !schedule.isFirstOfTarget(3))
        var started: [Int] = []
        while let index = schedule.nextToStart() { started.append(index) }
        // orders-2 is the largest but waits; people's files don't, as people-1 doesn't prepare its target.
        #expect(started == [2, 3, 0])
        schedule.finished(0, readied: true)
        #expect(schedule.nextToStart() == 1)
    }

    @Test("When the first file of a target fails, the others of that target are taken out instead of running into a target that isn't ready")
    func blockedByAFailedFirst() {
        let items = [Self.item("orders-1", 10, target: "orders", prepares: true), Self.item("orders-2", 10, target: "orders", prepares: true)]
        var schedule = ImportSchedule(items: items, concurrency: ImportConcurrency(maxRunning: 8, byteBudget: 1 << 40))
        #expect(schedule.nextToStart() == 0)
        #expect(schedule.nextToStart() == nil)
        schedule.finished(0, readied: false)
        #expect(schedule.blocked().map(\.index) == [1])
        #expect(schedule.isDone)
    }

    @Test("A file that comes after two targets whose names differ only in how an accent is written waits for both, whichever finishes first: catches one of them dropped from its list, and the file started before the rows it refers to are in")
    func afterTwoTargetsWrittenTwoWays() {
        let composed = "shop.caf\u{E9}", decomposed = "shop.cafe\u{301}"
        let menus = ParallelImport.Item(name: "menus.csv", bytes: 1, target: "shop.menus", after: [ScalarName(composed), ScalarName(decomposed)])
        #expect(menus.after.count == 2)
        let items = [menus, Self.item("caf\u{E9}.csv", 5, target: composed), Self.item("cafe\u{301}.csv", 5, target: decomposed)]
        for first in [1, 2] {
            var schedule = ImportSchedule(items: items, concurrency: ImportConcurrency(maxRunning: 8, byteBudget: 1 << 40))
            #expect(schedule.isFirstOfTarget(1) && schedule.isFirstOfTarget(2))
            #expect(schedule.nextToStart() == 1 && schedule.nextToStart() == 2 && schedule.nextToStart() == nil)
            schedule.finished(first, readied: true)
            #expect(schedule.nextToStart() == nil && schedule.waiting(for: 0) == 3 - first, "after \(first)")
            schedule.finished(3 - first, readied: true)
            #expect(schedule.waiting(for: 0) == nil && schedule.nextToStart() == 0, "after \(first)")
        }
    }

    // MARK: Running

    /// Work that takes a moment and counts how many run at once.
    private final class Gauge: Sendable {
        private let state = LockedValue((running: 0, most: 0, order: [Int](), firsts: [Int: Bool]()))
        var most: Int { state.value.most }
        var order: [Int] { state.value.order }
        var firsts: [Int: Bool] { state.value.firsts }

        /// `untilStopped`: each runs until it's stopped.
        func work(failing: Set<Int> = [], failingDocuments: Set<Int> = [], untilStopped: Bool = false) -> ParallelImport.Work {
            { [state] index, isFirst, stop, progress in
                state.withLock { state in
                    state.running += 1
                    state.most = max(state.most, state.running)
                    state.order.append(index)
                    state.firsts[index] = isFirst
                }
                defer { state.withLock { $0.running -= 1 } }
                while untilStopped {
                    try await Task.sleep(for: .milliseconds(2))
                    if stop.isStopped { return TransferReport(documents: 1, wasStopped: true) }
                }
                for step in 1...5 {
                    try await Task.sleep(for: .milliseconds(4))
                    progress(TransferProgress(documents: step * 10, bytes: Int64(step)))
                    if stop.isStopped { return TransferReport(documents: step * 10, wasStopped: true) }
                }
                if failing.contains(index) { throw TransferError("File \(index) can’t be read.") }
                if failingDocuments.contains(index) {
                    return TransferReport(documents: 0, failed: 1, issues: [TransferIssue(location: "line 2", message: "Bad.")])
                }
                return TransferReport(documents: 50, skipped: 1, issues: [TransferIssue(location: "line \(index + 1)", message: "Odd.")])
            }
        }
    }

    @Test("No more run at once than allowed, and the report adds up the files, keeps each file's issues under its name and has a part per file in the list's order")
    func runningTogether() async throws {
        let gauge = Gauge()
        let items = (0..<9).map { Self.item("f\($0).json", 1) }
        let log = ProgressLog()
        let report = try await ParallelImport.run(items, concurrency: ImportConcurrency(maxRunning: 3, byteBudget: 1 << 40), progress: log.callback,
                                                  work: gauge.work())
        #expect(gauge.most == 3)
        #expect(report.documents == 450 && report.skipped == 9 && report.failed == 0)
        #expect(report.parts.map(\.name) == items.map(\.name))
        #expect(report.parts.allSatisfy { $0.documents == 50 && $0.problem == nil })
        #expect(report.issues.first == TransferIssue(location: "f0.json, line 1", message: "Odd."))
        #expect(!report.wasStopped)
        #expect(log.last?.item == "9 of 9 files")
        #expect(log.last?.bytes == 9 * Self.mb && log.last?.expectedBytes == 9 * Self.mb)
    }

    @Test("A file that can't be imported doesn't end the others: it's a part with its problem; when none could be, the first one's error is thrown")
    func failuresStayWithTheirFile() async throws {
        let items = (0..<4).map { Self.item("f\($0).csv", 1) }
        let report = try await ParallelImport.run(items, concurrency: ImportConcurrency(maxRunning: 2, byteBudget: 1 << 40), work: Gauge().work(failing: [1]))
        #expect(report.documents == 150)
        #expect(report.parts[1].problem == "File 1 can’t be read.")
        #expect(report.issues.contains(TransferIssue(location: "f1.csv", message: "File 1 can’t be read.")))
        await #expect(throws: TransferError("File 0 can’t be read.")) {
            _ = try await ParallelImport.run(items, concurrency: ImportConcurrency(maxRunning: 2, byteBudget: 1 << 40), work: Gauge().work(failing: [0, 1, 2, 3]))
        }
    }

    @Test("Stopping at the first error stops the files running and starts no more: catches files imported after the one that failed")
    func stopsAtFirstError() async throws {
        let gauge = Gauge()
        let items = (0..<6).map { Self.item("f\($0).csv", Int64(10 - $0)) }
        let report = try await ParallelImport.run(items, concurrency: ImportConcurrency(maxRunning: 2, byteBudget: 1 << 40), stopsAtFirstError: true,
                                                  work: gauge.work(failingDocuments: [0]))
        #expect(report.failed == 1)
        #expect(gauge.order.count < 6)
        let notRun = report.parts.filter { $0.problem == "It wasn’t imported: the import stopped at the first failure, in f0.csv." }
        #expect(notRun.count == 6 - gauge.order.count)
    }

    @Test("Stop ends the files running after their batches and starts no more, and the report says it was stopped")
    func stopping() async throws {
        let stop = TransferStopSignal()
        let items = (0..<6).map { Self.item("f\($0).csv", 1) }
        let gauge = Gauge()
        async let report = ParallelImport.run(items, concurrency: ImportConcurrency(maxRunning: 2, byteBudget: 1 << 40), stop: stop,
                                              work: gauge.work(untilStopped: true))
        while gauge.order.count < 2 { try await Task.sleep(for: .milliseconds(1)) }
        stop.stop()
        let finished = try await report
        #expect(finished.wasStopped)
        #expect(gauge.order.count == 2)
        #expect(finished.parts.filter { $0.problem == "It was cancelled before it started." && $0.wasCancelled }.count == 4)
        #expect(finished.parts.filter { $0.problem == "It was cancelled part-way." && $0.wasCancelled }.count == 2)
    }

    @Test("A file cancelled on its own ends there, keeping what it wrote, while the others go on; one cancelled before it started never starts: catches Cancel on one file stopping them all")
    func cancellingOneFile() async throws {
        let stop = TransferStopSignal()
        let items = (0..<4).map { Self.item("f\($0).csv", Int64(10 - $0)) }
        let gauge = Gauge()
        let log = ProgressLog()
        async let report = ParallelImport.run(items, concurrency: ImportConcurrency(maxRunning: 2, byteBudget: 1 << 40), stop: stop, progress: log.callback,
                                              work: gauge.work(untilStopped: true))
        while gauge.order.count < 2 { try await Task.sleep(for: .milliseconds(1)) }
        // f3 is waiting, f1 is running.
        stop.stop(part: 3)
        stop.stop(part: 1)
        while gauge.order.count < 3 { try await Task.sleep(for: .milliseconds(1)) }
        // The first two start side by side, so either may be the first to say so.
        #expect(!stop.isStopped && Set(gauge.order.prefix(2)) == [0, 1] && gauge.order.dropFirst(2) == [2], "\(gauge.order)")
        stop.stop(part: 0)
        stop.stop(part: 2)
        let finished = try await report
        #expect(!finished.wasStopped)
        #expect(!gauge.order.contains(3))
        #expect(finished.parts.map(\.problem) == ["It was cancelled part-way.", "It was cancelled part-way.", "It was cancelled part-way.",
                                                   "It was cancelled before it started."])
        #expect(finished.parts.allSatisfy(\.wasCancelled) && finished.documents == 3)
        #expect(log.last?.parts.map(\.state) == [.cancelled(started: true), .cancelled(started: true), .cancelled(started: true), .cancelled(started: false)])
    }

    @Test("Cancelling the file that empties or makes a target first leaves the others of that target out, saying it was cancelled")
    func cancellingTheFirstOfATarget() async throws {
        let stop = TransferStopSignal()
        stop.stop(part: 0)
        let items = [Self.item("a-1", 1, target: "shop.a", prepares: true), Self.item("a-2", 1, target: "shop.a", prepares: true), Self.item("b", 1)]
        let gauge = Gauge()
        let report = try await ParallelImport.run(items, concurrency: ImportConcurrency(maxRunning: 8, byteBudget: 1 << 40), stop: stop, work: gauge.work())
        #expect(gauge.order == [2])
        #expect(report.parts.map(\.problem) == ["It was cancelled before it started.",
                                                 "It wasn’t imported, as a-1, which empties or makes shop.a first, was cancelled.", nil])
    }

    @Test("Only the first file of a target is told it's first; the others start after it has finished")
    func firstOfTarget() async throws {
        let gauge = Gauge()
        let items = [Self.item("a-1", 1, target: "a", prepares: true), Self.item("a-2", 9, target: "a", prepares: true), Self.item("b", 5)]
        _ = try await ParallelImport.run(items, concurrency: ImportConcurrency(maxRunning: 8, byteBudget: 1 << 40), work: gauge.work())
        #expect(gauge.firsts == [0: true, 1: false, 2: true])
        #expect(gauge.order.firstIndex(of: 0)! < gauge.order.firstIndex(of: 1)!)
    }

    @Test("When the first file of a target couldn't be imported, the others of that target aren't, and say why")
    func othersOfAFailedTarget() async throws {
        let items = [Self.item("a-1", 1, target: "shop.a", prepares: true), Self.item("a-2", 1, target: "shop.a", prepares: true), Self.item("b", 1)]
        let log = ProgressLog()
        let report = try await ParallelImport.run(items, concurrency: ImportConcurrency(maxRunning: 8, byteBudget: 1 << 40), progress: log.callback,
                                                  work: Gauge().work(failing: [0]))
        let reason = "It wasn’t imported, as a-1, which empties or makes shop.a first, couldn’t be."
        #expect(report.parts[1].problem == reason)
        #expect(report.parts[2].problem == nil)
        #expect(log.last?.parts.map(\.state) == [.failed("File 0 can’t be read."), .notRun(reason), .finished])
    }

    @Test("Each file's progress is a part of the job's: one waiting for the first of its target says which, then each runs and finishes with its own numbers: catches a file's details stuck or lost")
    func partsProgress() async throws {
        let items = [Self.item("a-1", 1, target: "a", prepares: true), Self.item("a-2", 9, target: "a", prepares: true), Self.item("b", 5)]
        let log = ProgressLog()
        _ = try await ParallelImport.run(items, concurrency: ImportConcurrency(maxRunning: 8, byteBudget: 1 << 40), progress: log.callback, work: Gauge().work())
        let first = try #require(log.all.first)
        #expect(first.parts.map(\.name) == ["a-1", "a-2", "b"])
        #expect(first.parts.map(\.state) == [.waiting(after: nil), .waiting(after: "a-1"), .waiting(after: nil)])
        #expect(log.all.contains { $0.parts[0].state == .running && $0.parts[1].state == .waiting(after: "a-1") && $0.parts[2].state == .running })
        // Once a-1 is done, a-2 waits for nothing but a slot, and here starts at once.
        #expect(log.all.contains { $0.parts[0].state == .finished && $0.parts[1].state == .running })
        let last = try #require(log.last)
        #expect(last.parts.map(\.state) == Array(repeating: .finished, count: 3))
        #expect(last.parts.map(\.documents) == [50, 50, 50] && last.parts.allSatisfy { $0.skipped == 1 && $0.failed == 0 })
        #expect(last.parts.map(\.expectedBytes) == [Self.mb, 9 * Self.mb, 5 * Self.mb] && last.parts.map(\.fraction) == [1, 1, 1])
        // The reports leave in the order they were made: no file goes from finished back to running.
        for (index, part) in items.indices.map({ ($0, items[$0]) }) {
            let states = log.all.map { $0.parts[index].state }
            let finished = try #require(states.firstIndex(of: .finished), "\(part.name)")
            #expect(states[finished...].allSatisfy { $0 == .finished }, "\(part.name)")
        }
    }

    @Test("One file runs as it would alone: its own report and progress")
    func oneFile() async throws {
        let report = try await ParallelImport.run([Self.item("only.csv", 1)], concurrency: ImportConcurrency(maxRunning: 4, byteBudget: 1 << 40),
                                                  work: Gauge().work())
        #expect(report == TransferReport(documents: 50, skipped: 1, issues: [TransferIssue(location: "line 1", message: "Odd.")]))
    }

    // MARK: MongoDB

    @Test("Several MongoDB files go in side by side; with Drop First, a collection two files share is dropped once, by the first: catches the second file dropping the first's documents")
    func mongoFiles() async throws {
        let server = TransferTest.server("shop", [SampleCollection(name: "orders", documents: TransferTest.numbered(3, from: 100))])
        let session = try await TransferTest.session(server)
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        func file(_ name: String, _ text: String) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try Data(text.utf8).write(to: url)
            return url
        }
        let orders = CollectionNamespace(database: "shop", collection: "orders")
        let people = CollectionNamespace(database: "shop", collection: "people")
        let jobs: [(name: String, job: ImportJob)] = [
            ("orders-1.json", ImportJob(input: .file(try file("orders-1.json", "{\"_id\": 1}\n{\"_id\": 2}\n")), format: .json, target: orders, mode: .dropFirst)),
            ("orders-2.json", ImportJob(input: .file(try file("orders-2.json", "[{\"_id\": 3}, {\"_id\": 4}, {\"_id\": 5}]")), format: .json, target: orders, mode: .dropFirst)),
            ("people.csv", ImportJob(input: .file(try file("people.csv", "_id,name\n1,Ann\n2,Bob\n")), format: .csv, target: people, mode: .dropFirst)),
        ]
        let report = try await ImportJob.run(jobs, session: session, concurrency: ImportConcurrency(maxRunning: 3, byteBudget: 1 << 30))
        #expect(report.documents == 7 && report.failed == 0, "\(report.issues)")
        #expect(report.parts.map(\.name) == ["orders-1.json", "orders-2.json", "people.csv"])
        #expect(try await TransferTest.documents(session, orders).compactMap { $0["_id"] } == [.int32(1), .int32(2), .int32(3), .int32(4), .int32(5)])
        #expect(try await TransferTest.documents(session, people).count == 2)
    }

    @Test("A Drop First import that follows another file of its collection only adds to it; other modes stay as they are")
    func addingToPreparedTarget() {
        let target = CollectionNamespace(database: "shop", collection: "orders")
        #expect(ImportJob(input: .text("{}"), format: .json, target: target, mode: .dropFirst).addingToPreparedTarget().mode == .insert)
        #expect(ImportJob(input: .text("{}"), format: .json, target: target, mode: .upsert).addingToPreparedTarget().mode == .upsert)
        #expect(ImportJob(input: .text("{}"), format: .json, target: target, mode: .dropFirst).preparesTarget)
        #expect(!ImportJob(input: .text("{}"), format: .json, target: target, mode: .insert).preparesTarget)

        let table = PGRelationRef(database: "pugshop", schema: "public", name: "orders")
        let pg = PGImportJob(file: URL(fileURLWithPath: "/o.csv"), format: .json, target: table, createsTable: true, createColumns: [("id", "integer")],
                             mapping: ["id"], truncatesFirst: true)
        let following = pg.addingToPreparedTarget()
        #expect(pg.preparesTarget && !following.preparesTarget && following.createColumns.isEmpty && following.mapping == ["id"])

        let relational = RelationalImportJob(file: URL(fileURLWithPath: "/o.csv"), format: .json, target: RelationalObjectRef(database: "shop", schema: "dbo", name: "o"),
                                             createsTable: true, createColumns: [.init(name: "id", type: "int")], mapping: ["id"])
        #expect(relational.preparesTarget && !relational.addingToPreparedTarget().preparesTarget)
        #expect(relational.addingToPreparedTarget().mapping == ["id"])
    }
}
