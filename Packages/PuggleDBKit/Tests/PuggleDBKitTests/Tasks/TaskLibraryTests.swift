import Foundation
import Testing
@testable import PuggleDBKit

/// The task library: saving, duplicating and removing tasks, keeping their runs, what's due when, what tasks say they
/// do, and the library's file.
@Suite("Task library")
struct TaskLibraryTests {
    private static let local = TaskTest.id("local")
    private static let analytics = TaskTest.id("analytics")
    private static let orders = CollectionNamespace(database: "shop", collection: "orders")
    private static let created = TaskTest.utc("2026-11-01T12:00:00Z")

    private func folder(_ path: String) throws -> TaskLocation {
        try TaskTest.storedLocation(path, isFolder: true)
    }

    private func file(_ path: String) throws -> TaskLocation {
        try TaskTest.storedLocation(path, isFolder: false)
    }

    private func scriptTask(_ name: String, schedule: TaskSchedule? = nil) -> TaskDefinition {
        TaskDefinition(name: name, job: .script(ScriptTask(connectionID: Self.local, database: "shop", script: "print(1)")), schedule: schedule, created: Self.created)
    }

    private func run(of task: TaskDefinition, at started: String, outcome: TaskRun.Outcome = .succeeded) -> TaskRun {
        let date = TaskTest.utc(started)
        return TaskRun(taskID: task.id, started: date, finished: date.addingTimeInterval(5), outcome: outcome, wasScheduled: true)
    }

    // MARK: Saving, duplicating, removing

    @Test("Saving a task with the same ID replaces it where it is, keeping when it was made: catches a re-saved task moving or losing its creation date")
    func saving() {
        var library = TaskLibrary()
        var first = scriptTask("Nightly cleanup")
        let second = scriptTask("Report")
        library.save(first)
        library.save(second)
        first.name = "Nightly cleanup v2"
        first.created = TaskTest.utc("2026-11-20T00:00:00Z")
        library.save(first, now: TaskTest.utc("2026-11-27T10:00:00Z"))
        #expect(library.tasks.map(\.name) == ["Nightly cleanup v2", "Report"])
        #expect(library[first.id]?.created == Self.created)
        #expect(library[first.id]?.modified == TaskTest.utc("2026-11-27T10:00:00Z"))
        #expect(library[second.id]?.modified == Self.created)
    }

    @Test("Duplicates are named so no two tasks share a name, have no schedule or runs, and sit after the original")
    func duplicating() throws {
        var library = TaskLibrary()
        let daily = TaskSchedule(recurrence: .daily(hour: 3, minute: 0), start: Self.created)
        let original = scriptTask("Backup", schedule: daily)
        let other = scriptTask("Report")
        library.save(original)
        library.save(other)
        library.record(run(of: original, at: "2026-11-02T08:00:00Z"))
        let now = TaskTest.utc("2026-11-27T10:00:00Z")
        let firstCopy = library.duplicate(original.id, now: now)
        let secondCopy = library.duplicate(original.id, now: now)
        let copy = try #require(firstCopy)
        let second = try #require(secondCopy)
        #expect(library.tasks.map(\.name) == ["Backup", "Backup copy 2", "Backup copy", "Report"])
        #expect(copy.name == "Backup copy" && second.name == "Backup copy 2")
        #expect(copy.id != original.id && copy.schedule == nil && copy.job == original.job)
        #expect(copy.created == now && copy.modified == now)
        #expect(library.runs(of: copy.id).isEmpty && library.runs(of: original.id).count == 1)
        #expect(library.duplicate(UUID()) == nil)
        #expect(library.unusedName("Report") == "Report 2" && library.unusedName("Restore") == "Restore")
    }

    @Test("Removing tasks removes their runs and nothing else's")
    func removing() {
        var library = TaskLibrary()
        let first = scriptTask("First")
        let second = scriptTask("Second")
        library.save(first)
        library.save(second)
        library.record(run(of: first, at: "2026-11-02T08:00:00Z"))
        library.record(run(of: second, at: "2026-11-03T08:00:00Z"))
        library.remove([first.id])
        #expect(library.tasks.map(\.name) == ["Second"])
        #expect(library.runs.map(\.taskID) == [second.id])
    }

    // MARK: Runs

    @Test("Runs are kept newest first by when they started, at most runsKept for each task: catches one busy task pushing out another's history")
    func recordingRuns() throws {
        var library = TaskLibrary()
        let busy = scriptTask("Busy")
        let quiet = scriptTask("Quiet")
        library.save(busy)
        library.save(quiet)
        let quietRun = run(of: quiet, at: "2026-11-01T00:00:00Z")
        library.record(quietRun)
        let start = TaskTest.utc("2026-11-02T00:00:00Z")
        for minute in 0..<(TaskLibrary.runsKept + 5) {
            let date = start.addingTimeInterval(Double(minute) * 60)
            library.record(TaskRun(taskID: busy.id, started: date, finished: date, outcome: .succeeded, wasScheduled: true))
        }
        #expect(library.runs(of: busy.id).count == TaskLibrary.runsKept)
        #expect(library.runs(of: busy.id).first?.started == start.addingTimeInterval(Double(TaskLibrary.runsKept + 4) * 60))
        #expect(library.runs(of: busy.id).last?.started == start.addingTimeInterval(5 * 60))
        #expect(library.runs(of: quiet.id) == [quietRun])

        // A run recorded after runs that started later goes after them.
        let late = run(of: quiet, at: "2026-11-01T12:00:00Z")
        library.record(late)
        #expect(library.runs(of: quiet.id).map(\.started) == [late.started, quietRun.started])
        #expect(library.runs.map(\.started) == library.runs.map(\.started).sorted(by: >))

        // Recording a run again replaces it.
        var changed = late
        changed.outcome = .failed("Its connection was deleted.")
        library.record(changed)
        #expect(library.runs(of: quiet.id).count == 2 && library.lastRun(of: quiet.id)?.outcome == .failed("Its connection was deleted."))

        // A task removed while it ran keeps no run.
        library.remove([quiet.id])
        library.record(run(of: quiet, at: "2026-11-05T00:00:00Z"))
        #expect(library.runs(of: quiet.id).isEmpty)
    }

    // MARK: When tasks run

    @Test("A task never run runs once for a start in the past, then at its next time: catches every missed run since the start running")
    func nextRunNeverRun() throws {
        var library = TaskLibrary()
        let task = scriptTask("Nightly", schedule: TaskSchedule(recurrence: .daily(hour: 3, minute: 0), start: TaskTest.utc("2026-11-20T00:00:00Z")))
        library.save(task)
        let now = TaskTest.utc("2026-11-27T15:00:00Z")
        #expect(TaskTest.text(library.nextRun(of: task, calendar: TaskTest.newYork)) == "2026-11-20T08:00:00Z")
        #expect(library.due(at: now, calendar: TaskTest.newYork).map(\.id) == [task.id])
        library.record(run(of: task, at: "2026-11-27T15:00:00Z"))
        #expect(TaskTest.text(library.nextRun(of: task, calendar: TaskTest.newYork)) == "2026-11-28T08:00:00Z")
        #expect(library.due(at: now.addingTimeInterval(60), calendar: TaskTest.newYork).isEmpty)
    }

    @Test("A start at an occurrence counts it, and a run from Run counts as the last run too")
    func nextRunAfterRuns() {
        var library = TaskLibrary()
        let task = scriptTask("Every 30", schedule: TaskSchedule(recurrence: .every(minutes: 30), start: TaskTest.utc("2026-11-27T14:00:00Z")))
        library.save(task)
        #expect(TaskTest.text(library.nextRun(of: task, calendar: TaskTest.newYork)) == "2026-11-27T14:00:00Z")
        var manual = run(of: task, at: "2026-11-27T14:40:00Z")
        manual.wasScheduled = false
        library.record(manual)
        #expect(TaskTest.text(library.nextRun(of: task, calendar: TaskTest.newYork)) == "2026-11-27T15:00:00Z")
        // A failed run counts as much as one that succeeded: a failing task isn't retried every tick.
        library.record(run(of: task, at: "2026-11-27T15:00:01Z", outcome: .failed("Its connection was deleted.")))
        #expect(TaskTest.text(library.nextRun(of: task, calendar: TaskTest.newYork)) == "2026-11-27T15:30:00Z")
    }

    @Test("Due tasks come in the order they fell due; ones not due, off or unscheduled don't come: catches a disabled schedule running")
    func dueOrder() {
        var library = TaskLibrary()
        let now = TaskTest.utc("2026-11-27T15:00:00Z")
        let longAgo = TaskTest.utc("2026-01-01T00:00:00Z")
        let halfHourly = scriptTask("Half-hourly", schedule: TaskSchedule(recurrence: .every(minutes: 30), start: TaskTest.utc("2026-11-27T14:00:00Z")))
        let nightly = scriptTask("Nightly", schedule: TaskSchedule(recurrence: .daily(hour: 3, minute: 0), start: longAgo))
        let atNow = scriptTask("At now", schedule: TaskSchedule(recurrence: .once(now), start: longAgo))
        let sameTime = scriptTask("Same time", schedule: TaskSchedule(recurrence: .once(now), start: longAgo))
        let later = scriptTask("Later", schedule: TaskSchedule(recurrence: .once(now.addingTimeInterval(1)), start: longAgo))
        let off = scriptTask("Off", schedule: TaskSchedule(recurrence: .every(minutes: 1), start: longAgo, isEnabled: false))
        let unscheduled = scriptTask("Unscheduled")
        for task in [halfHourly, atNow, later, nightly, off, unscheduled, sameTime] { library.save(task) }
        library.record(run(of: halfHourly, at: "2026-11-27T14:31:00Z"))
        library.record(run(of: nightly, at: "2026-11-27T08:00:05Z"))
        #expect(library.due(at: now, calendar: TaskTest.newYork).map(\.name) == ["Half-hourly", "At now", "Same time"])
        #expect(library.nextRun(of: off, calendar: TaskTest.newYork) == nil && library.nextRun(of: unscheduled, calendar: TaskTest.newYork) == nil)
        #expect(library.due(at: TaskTest.utc("2026-11-28T09:00:00Z"), calendar: TaskTest.newYork).map(\.name) == ["Half-hourly", "At now", "Same time", "Later", "Nightly"])
    }

    // MARK: Summaries

    @Test("A task says what it does in a line, naming connections only where a job goes between them")
    func summaries() throws {
        let names: (ConnectionProfile.ID) -> String? = { id in
            [Self.local: "Local", Self.analytics: "Analytics"][id]
        }
        func both(_ job: TaskDefinition.Job) -> (plain: String, named: String) {
            let task = TaskDefinition(name: "Task", job: job)
            return (task.summary, task.summary(connectionName: names))
        }
        let exportFile = both(.export(ExportTask(connectionID: Self.local, source: .collection(Self.orders), format: .json(JSONExportOptions()),
                                                 destination: try file("/Users/pug/Exports/orders.json"))))
        #expect(exportFile.plain == "Export shop.orders as JSON to orders.json" && exportFile.named == exportFile.plain)
        let dump = both(.export(ExportTask(connectionID: Self.local, source: .collections([Self.orders, CollectionNamespace(database: "shop", collection: "people")]),
                                           format: .bsonDump, destination: try folder("/Users/pug/Backups"))))
        #expect(dump.plain == "Export 2 collections from shop as a dump to Backups")
        let query = both(.export(ExportTask(connectionID: Self.local, source: .query(Self.orders, QueryText(filter: "{ late: true }")), format: .csv(CSVExportOptions()),
                                            destination: try file("/Users/pug/late.csv"))))
        #expect(query.plain == "Export a query on shop.orders as CSV to late.csv")

        let importing = both(.importData(ImportTask(connectionID: Self.local, source: try file("/Users/pug/customers.csv"), format: .csv,
                                                     target: CollectionNamespace(database: "shop", collection: "customers"))))
        #expect(importing.plain == "Import customers.csv into shop.customers")

        let sources = ["orders", "people", "products"].map { CollectionNamespace(database: "shop", collection: $0) }
        let copy = both(.copy(CopyTask(sourceConnectionID: Self.local, targetConnectionID: Self.analytics, sources: sources, targetDatabase: "archive")))
        #expect(copy.plain == "Copy 3 collections into archive")
        #expect(copy.named == "Copy 3 collections from Local into Analytics · archive")
        let within = both(.copy(CopyTask(sourceConnectionID: Self.local, targetConnectionID: Self.local, sources: [Self.orders], targetDatabase: "archive")))
        #expect(within.named == "Copy shop.orders into Local · archive")
        let fromDeleted = TaskDefinition(name: "Task", job: .copy(CopyTask(sourceConnectionID: TaskTest.id("gone"), targetConnectionID: Self.analytics, sources: sources,
                                                                          targetDatabase: "archive")))
        #expect(fromDeleted.summary(connectionName: names) == "Copy 3 collections into Analytics · archive")

        let restore = both(.restore(RestoreTask(connectionID: Self.local, folder: try folder("/Users/pug/dump"))))
        #expect(restore.plain == "Restore dump" && restore.named == "Restore dump into Local")
        let restoreOne = both(.restore(RestoreTask(connectionID: Self.local, folder: try folder("/Users/pug/dump"),
                                                   items: [RestoreTask.Item(database: "shop", collection: "orders", target: Self.orders)])))
        #expect(restoreOne.named == "Restore shop.orders from dump into Local")

        let script = both(.script(ScriptTask(connectionID: Self.local, database: "shop", script: "print(1)")))
        #expect(script.plain == "Run a script on shop" && script.named == script.plain)

        let copyOrders = CollectionNamespace(database: "shop_copy", collection: "orders")
        let compare = both(.compare(CompareTask(sourceConnectionID: Self.local, source: Self.orders, targetConnectionID: Self.local, target: copyOrders)))
        #expect(compare.plain == "Compare shop.orders with shop_copy.orders" && compare.named == compare.plain)
        let compareTwo = both(.compare(CompareTask(sourceConnectionID: Self.local, source: Self.orders, targetConnectionID: Self.analytics, target: copyOrders)))
        #expect(compareTwo.named == "Compare shop.orders on Local with shop_copy.orders on Analytics")
    }

    // MARK: Coding

    /// A library holding every kind of job, schedule and outcome. Dates are whole seconds, as the file keeps them.
    private func everything() throws -> TaskLibrary {
        let start = TaskTest.utc("2026-11-01T00:00:00Z")
        let aggregation = AggregationQuery(stages: [PipelineStage(operatorName: "$match", body: "{ n: { $gt: 1 } }"), PipelineStage(operatorName: "$limit", body: "5", isEnabled: false)],
                                           options: AggregateOptions(allowDiskUse: true, collation: ["locale": .string("fr")], maxTimeMS: 5_000))
        let csv = CSVImportOptions(delimiter: ";", hasHeader: true, skippedLines: 1, emptyCells: .null, trimming: .both,
                                   columns: [CSVColumn(index: 0, name: "_id", type: .int32), CSVColumn(index: 1, name: "joined", type: .date(.dayMonthYear), isIncluded: false)])
        let jobs: [(TaskDefinition.Job, TaskSchedule.Recurrence)] = [
            (.export(ExportTask(connectionID: Self.local, source: .collection(Self.orders), format: .json(JSONExportOptions(flavor: .canonical, layout: .array, pretty: true)),
                                destination: try file("/Users/pug/orders.json"), datesFileNames: true)), .once(TaskTest.utc("2026-11-28T08:00:00Z"))),
            (.export(ExportTask(connectionID: Self.local, source: .query(Self.orders, QueryText(filter: "{ at: ISODate(\"2026-01-01T00:00:00Z\") }", sort: "{ at: -1 }", limit: "5")),
                                format: .csv(CSVExportOptions(fields: ["a", "b.c"], delimiter: "\t", lineEnding: .crlf)), destination: try file("/Users/pug/late.csv"))), .every(minutes: 15)),
            (.export(ExportTask(connectionID: Self.local, source: .aggregation(Self.orders, aggregation), format: .bsonDump, destination: try folder("/Users/pug/dumps"))),
             .daily(hour: 3, minute: 0)),
            (.export(ExportTask(connectionID: Self.local, source: .collections([Self.orders]), format: .json(JSONExportOptions()), destination: try folder("/Users/pug/x"))),
             .weekly(weekdays: [6, 2, 4], hour: 21, minute: 30)),
            (.importData(ImportTask(connectionID: Self.local, source: try file("/Users/pug/c.csv"), format: .csv, csv: csv, target: Self.orders, mode: .upsert, stopsAtFirstError: true)),
             .monthly(days: [31, 1, 15], hour: 6, minute: 0)),
            (.copy(CopyTask(sourceConnectionID: Self.local, targetConnectionID: Self.analytics, sources: [Self.orders], targetDatabase: "archive", renames: ["shop.orders": "orders_2026"],
                            existing: .replace, copiesIndexes: false, copiesOptions: false)), .every(minutes: 60)),
            (.restore(RestoreTask(connectionID: Self.local, folder: try folder("/Users/pug/dump"), items: [RestoreTask.Item(database: "shop", collection: "orders", target: Self.orders)],
                                  mode: .dropFirst, restoresIndexes: false, restoresOptions: false, stopsAtFirstError: true)), .daily(hour: 0, minute: 0)),
            (.script(ScriptTask(connectionID: Self.local, database: "shop", script: "db.orders.deleteMany({ old: true })\nprint(\"done\")", allowsChanges: true)), .every(minutes: 5)),
            (.compare(CompareTask(sourceConnectionID: Self.local, source: Self.orders, targetConnectionID: Self.analytics, target: Self.orders, matchFields: ["sku"],
                                  numbersAsEqual: true, ignoredFields: ["_id", "updated"])), .daily(hour: 23, minute: 59)),
        ]
        var library = TaskLibrary()
        for (index, (job, recurrence)) in jobs.enumerated() {
            let schedule = TaskSchedule(recurrence: recurrence, start: start, end: index.isMultiple(of: 2) ? TaskTest.utc("2027-01-01T00:00:00Z") : nil, isEnabled: index != 3)
            library.save(TaskDefinition(name: "Task \(index)", job: job, schedule: index == 0 ? nil : schedule, created: start, modified: start.addingTimeInterval(Double(index))))
        }
        let task = library.tasks[0].id
        for (index, outcome) in [TaskRun.Outcome.succeeded, .stopped, .failed("The folder “Exports” can’t be found. Choose it again in the task.")].enumerated() {
            let date = start.addingTimeInterval(Double(index) * 3600)
            library.record(TaskRun(taskID: task, started: date, finished: date.addingTimeInterval(3), outcome: outcome, wasScheduled: index == 0, documents: 10, skipped: 2,
                                   failed: 1, issues: ["line 3: Unexpected token"], output: index == 1 ? "done" : nil, outputPath: "/Users/pug/orders.json"))
        }
        return library
    }

    @Test("Every kind of task, schedule and outcome reads back the same: catches a job or a schedule that doesn't survive a restart")
    func roundTrip() throws {
        let library = try everything()
        let decoded = try JSONDecoder().decode(TaskLibrary.self, from: JSONEncoder().encode(library))
        #expect(decoded == library)
        #expect(decoded.tasks.count == 9 && decoded.runs.count == 3)
    }

    @Test("The library's file reads back as it was saved, each task with its schema version, choices by kind and sets in order")
    func storeRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDBTests-\(UUID().uuidString)", isDirectory: true).appendingPathComponent("Tasks.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let library = try everything()
        try LibraryFileStore.tasks(at: url).save(library)
        let loaded = LibraryFileStore.tasks(at: url).load()
        #expect(loaded.problem == nil)
        #expect(loaded.contents == library)
        #expect(LibraryFileStore.tasks().fileURL.lastPathComponent == "Tasks.json")

        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let contents = try #require(json["contents"] as? [String: Any])
        let tasks = try #require(contents["tasks"] as? [[String: Any]])
        #expect(tasks.allSatisfy { $0["schemaVersion"] as? Int == 1 })
        #expect(tasks.compactMap { ($0["job"] as? [String: Any])?["kind"] as? String } == ["export", "export", "export", "export", "import", "copy", "restore", "script", "compare"])
        let weekly = try #require((tasks[3]["schedule"] as? [String: Any])?["recurrence"] as? [String: Any])
        #expect(weekly["kind"] as? String == "weekly" && weekly["weekdays"] as? [Int] == [2, 4, 6])
        let runs = try #require(contents["runs"] as? [[String: Any]])
        #expect(runs.compactMap { ($0["outcome"] as? [String: Any])?["kind"] as? String } == ["failed", "stopped", "succeeded"])
    }

    @Test("A task this version can't read is kept and written back as it was: catches an older PuggleDB deleting a newer one's tasks")
    func unreadableTasksAreKept() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDBTests-\(UUID().uuidString)", isDirectory: true).appendingPathComponent("Tasks.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var library = TaskLibrary()
        let task = scriptTask("Readable")
        library.save(task)
        let store = LibraryFileStore.tasks(at: url)
        try store.save(library)
        // A task from a newer schema and one of a kind this version doesn't know, added beside it.
        var file = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var contents = try #require(file["contents"] as? [String: Any])
        var tasks = try #require(contents["tasks"] as? [[String: Any]])
        tasks.append(["schemaVersion": 2, "id": UUID().uuidString, "name": "From the future", "somethingNew": true])
        tasks.append(["schemaVersion": 1, "id": UUID().uuidString, "name": "SQL", "created": "2026-11-01T00:00:00Z", "modified": "2026-11-01T00:00:00Z",
                      "job": ["kind": "sql", "sql": ["query": "SELECT 1"]]])
        contents["tasks"] = tasks
        file["contents"] = contents
        try JSONSerialization.data(withJSONObject: file).write(to: url)

        var loaded = try #require(store.load().contents)
        #expect(loaded.tasks.map(\.name) == ["Readable"])
        loaded.save(scriptTask("Added"))
        try store.save(loaded)
        let written = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let names = ((written["contents"] as? [String: Any])?["tasks"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
        #expect(names == ["Readable", "Added", "From the future", "SQL"])
        #expect(store.load().contents?.tasks.map(\.name) == ["Readable", "Added"])
    }

    @Test("A task saved by a newer schema throws rather than being misread")
    func newerTask() throws {
        let json = #"{"schemaVersion":2,"id":"\#(UUID().uuidString)","name":"Later","created":0,"modified":0,"job":{"kind":"script"}}"#
        #expect(throws: TaskDefinition.NewerSchemaError(schemaVersion: 2)) {
            try JSONDecoder().decode(TaskDefinition.self, from: Data(json.utf8))
        }
    }
}
