#if DEBUG
import AppKit
import PuggleDBKit

/// The self-test's checks of SQL, the Schema Explorer, Compare, the Query Profiler and Tasks. They work in collections
/// of their own (`selftest_…`), dropped at the end, and close the tabs they open.
extension SelfTest {
    static func checkInsight(app: AppModel, open: OpenConnection, window: NSWindow) async {
        guard let session = open.session, let workspace = open.workspace else { return }
        let tabsBefore = Set(workspace.tabs.map(\.id))
        let customers = CollectionNamespace(database: "shop", collection: "customers")

        // MARK: SQL
        if let sql = workspace.openSQL(in: open, database: "shop",
                                       script: "SELECT name, email, vip FROM customers WHERE vip = true ORDER BY name LIMIT 5;\nSELECT FROM customers") {
            sql.runStatement(selection: NSRange(location: 0, length: 0))
            _ = await waitFor(20) { sql.results?.page != nil && sql.results?.isRunning == false }
            let found = sql.results?.documents ?? []
            var isFind = false
            if case .find? = sql.translation?.query { isFind = true }
            check("SQL runs a simple SELECT as a find", isFind && !found.isEmpty && found.count <= 5 && found.allSatisfy { $0["vip"] == .bool(true) },
                  sql.problem?.message ?? "\(found.count) documents")
            check("SQL's runs go in the history", app.queries.history.entries(kind: .sql).first?.body.text.hasPrefix("SELECT name") == true)
            let second = (sql.script as NSString).range(of: "SELECT FROM")
            sql.runStatement(selection: NSRange(location: second.location + 2, length: 0))
            check("a SQL mistake says what and where", sql.problem != nil && (sql.problem?.range?.location ?? 0) >= second.location, sql.problem?.message ?? "")
            sql.script = "SELECT address.city AS city, COUNT(*) AS customers FROM customers GROUP BY address.city ORDER BY customers DESC"
            sql.runStatement(selection: NSRange(location: 0, length: 0))
            _ = await waitFor { sql.results?.isRunning == false && sql.results?.page != nil }
            var isAggregate = false
            if case .aggregate? = sql.translation?.query { isAggregate = true }
            let groups = sql.results?.documents ?? []
            let counts = groups.compactMap { group -> Double? in
                switch group["customers"] {
                case .int32(let value)?: Double(value)
                case .int64(let value)?: Double(value)
                case .double(let value)?: value
                default: nil
                }
            }
            check("SQL's GROUP BY runs as an aggregation, sorted as asked", isAggregate && !groups.isEmpty && counts == counts.sorted(by: >),
                  sql.problem?.message ?? "\(groups)")
            sql.script = "SELECT o.orderNumber, c.name FROM orders o LEFT JOIN customers c ON o.customerId = c._id ORDER BY o.orderNumber LIMIT 3"
            sql.runStatement(selection: NSRange(location: 0, length: 0))
            _ = await waitFor { sql.results?.isRunning == false && sql.results?.namespace.collection == "orders" }
            check("SQL joins collections", sql.results?.documents.count == 3 && sql.problem == nil, sql.problem?.message ?? "")
        } else {
            check("a SQL tab opens", false)
        }

        // MARK: Schema Explorer
        if let schema = workspace.openSchema(customers, in: open) {
            schema.run()
            _ = await waitFor(10) { schema.analysis != nil || schema.problem != nil }
            let email = schema.analysis?.fields.first { $0.path == "email" }
            check("the Schema Explorer describes each field, how often it's there and its types",
                  email?.probability == 1 && email?.types.first?.type == .string && (schema.analysis?.documentCount ?? 0) > 0, schema.problem ?? "")
            let csv = schema.analysis?.csv() ?? ""
            check("the schema exports as CSV", csv.contains("email"))
        } else {
            check("the Schema Explorer opens", false)
        }

        // MARK: Compare
        let copy = CollectionNamespace(database: "shop", collection: "selftest_compare")
        do {
            _ = try await CollectionCopy(source: .collection(customers), target: copy).run(from: session, to: session)
            let all = try await session.page(of: copy, spec: QuerySpec(sort: ["_id": .int32(1)]), window: PageWindow(skip: 0, limit: 3)).documents
            if all.count == 3, let changed = all[0]["_id"], let removed = all[1]["_id"] {
                _ = try await session.update([UpdateStatement(filter: ["_id": changed], update: .operators(["$set": .document(["name": .string("Changed")])]))],
                                             in: copy, options: WriteOptions())
                _ = try await session.delete([DeleteStatement(filter: ["_id": removed], limit: .one)], in: copy, options: WriteOptions())
                _ = try await session.insert(RawDocumentBatch([["_id": .string("selftest-extra"), "name": .string("Extra")]]), into: copy, options: WriteOptions())
            }
            if let compare = workspace.openCompare(CompareModel.Side(connectionID: open.id, namespace: customers),
                                                   target: CompareModel.Side(connectionID: open.id, namespace: copy)) {
                compare.run()
                _ = await waitFor(10) { compare.result != nil || compare.problem != nil }
                let result = compare.result
                check("Compare finds documents that differ, and those on one side only",
                      result?.different == 1 && result?.onlyInSource == 1 && result?.onlyInTarget == 1, compare.problem ?? "\(String(describing: result))")
                if let different = result?.differences.first(where: { $0.kind == .different }) {
                    check("and the fields that differ", different.fields.map(\.path) == ["name"])
                    compare.copy(different, .toTarget)
                    _ = await waitFor { compare.result?.different == 0 }
                    check("copying a document across makes the two the same", compare.result?.different == 0 && compare.result?.identical == (result?.identical ?? 0) + 1)
                }
            }
        } catch {
            check("Compare's collections are made", false, OpenConnection.message(error))
        }

        // MARK: Query Profiler
        if let profiler = workspace.openProfiler("shop", in: open) {
            profiler.level = .all
            profiler.applyLevel()
            // The waits are long enough for a busy Mac, and cover what's checked.
            _ = await waitFor(15) { profiler.status?.level == 2 }
            _ = try? await session.page(of: customers, spec: QuerySpec(filter: ["vip": .bool(true)]), window: PageWindow(skip: 0, limit: 5))
            _ = try? await session.page(of: customers, spec: QuerySpec(filter: ["vip": .bool(false)]), window: PageWindow(skip: 0, limit: 5))
            profiler.load()
            profiler.grouping = .shape
            _ = await waitFor(15) { profiler.groups.contains { $0.namespace == "shop.customers" && $0.kind == "find" && $0.count >= 2 } }
            let shapes = profiler.groups.filter { $0.namespace == "shop.customers" && $0.kind == "find" }
            check("the Query Profiler records queries and groups them by shape",
                  profiler.status?.level == 2 && shapes.contains { $0.count >= 2 }, profiler.notice?.text ?? "\(profiler.groups.map(\.count))")
            profiler.level = .off
            profiler.applyLevel()
            _ = await waitFor(15) { profiler.status?.level == 0 }
            check("and is switched off again", profiler.status?.level == 0)
        } else {
            check("the Query Profiler opens", false)
        }

        // MARK: Tasks
        let script = TaskDefinition(name: "Self-test script", job: .script(ScriptTask(connectionID: open.id, database: "shop",
                                                                                      script: "print('customers: ' + db.customers.countDocuments({}))")))
        app.tasks.save(script)
        app.tasks.run(script)
        _ = await waitFor(10) { app.tasks.library.lastRun(of: script.id) != nil }
        let run = app.tasks.library.lastRun(of: script.id)
        check("a script task runs and keeps what it printed", run?.outcome == .succeeded && run?.output?.contains("customers: ") == true,
              "\(String(describing: run))")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB Self-Test Tasks \(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        if let location = try? TaskLocation(url: folder, isFolder: true) {
            let export = TaskDefinition(name: "Self-test export", job: .export(ExportTask(connectionID: open.id, source: .collection(customers),
                                                                                          format: .json(JSONExportOptions()), destination: location)))
            app.tasks.save(export)
            app.tasks.run(export)
            _ = await waitFor(10) { app.tasks.library.lastRun(of: export.id) != nil }
            let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            check("an export task writes its file", app.tasks.library.lastRun(of: export.id)?.outcome == .succeeded && files.contains("customers.json"),
                  "\(files)")
        } else {
            check("a task keeps where it writes", false)
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        let start = Date(timeIntervalSince1970: 1_798_761_600) // 2027-01-01 00:00 UTC
        let daily = TaskSchedule(recurrence: .daily(hour: 3, minute: 0), start: start)
        check("a daily schedule's next run is the next 3 AM", daily.nextRun(after: start, calendar: calendar) == start.addingTimeInterval(3 * 3600))
        // A task that has never run, on an hourly schedule that began two hours ago, is overdue. (Not the script above:
        // its run a moment ago counts, so its next is the first hour after that run, which may not have come yet.)
        var overdue = TaskDefinition(name: "Self-test schedule", job: script.job)
        overdue.schedule = TaskSchedule(recurrence: .every(minutes: 60), start: Date().addingTimeInterval(-7200))
        app.tasks.save(overdue)
        check("a task whose run is due is found by the scheduler", app.tasks.library.due(at: Date()).contains { $0.id == overdue.id })
        app.tasks.edit { $0.remove([script.id, overdue.id]) }
        app.tasks.edit { library in for task in library.tasks where task.name == "Self-test export" { library.remove([task.id]) } }

        // MARK: Cleaning up
        try? await session.dropCollection(copy)
        workspace.closeTabs { !tabsBefore.contains($0.id) }
        app.operations.clearFinished()
        await open.database("shop")?.loadCollections()
        check("the tools' tabs close", workspace.tabs.allSatisfy { tabsBefore.contains($0.id) })
    }
}
#endif
