#if DEBUG
import AppKit
import PuggleDBKit

/// The PartiQL console's offline checks, on the made-up account (`SampleDynamoDB`, whose PartiQL is
/// SampleDynamoDB+Console.swift): opening consoles, queries and scans with the warning, exact numbers, pages and Load
/// More, `?` parameters, reviews of what changes data, DynamoDB's refusals in its words, batches and transactions,
/// read-only connections, completions, the menu bar, saved queries and history; then Query Code's
/// (SelfTest+DynamoDBCode.swift).
extension SelfTest {
    /// Checks the area in a DynamoDB window on the made-up account, as part of `-DBSelfTestOnly dynamodb`
    /// (SelfTest+DynamoDB.swift) when `-DBSelfTestDynamoDBAreas` names "console" or isn't given. Check names start
    /// "dynamodb console".
    static func checkDynamoDBConsole(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        typealias D = DynamoDBWindowController
        let workspace = controller.workspace
        let account = SampleDynamoDB.account
        let app = workspace.app!
        let pageSize = app.settings.pageSize
        defer {
            app.settings.pageSize = pageSize
            workspace.closeTabs(where: { $0.model is DynamoDBConsoleModel })
            account.reset()
        }
        for table in ["orders", "customers", "products", "events"] { _ = await open.description(of: table) }

        // Opening.
        workspace.treeSelection = .table(open.id, table: "orders")
        controller.newConsole(nil)
        guard let console = controller.selectedConsole else {
            check("dynamodb console: New PartiQL Console opens a console tab", false, "\(workspace.tabs.map(\.title))")
            return
        }
        check("dynamodb console: New PartiQL Console on a table opens a PartiQL tab starting from a SELECT of it, the caret after it",
              console.script == "SELECT * FROM \"orders\"" && console.tableName == "orders" && workspace.selectedTab?.title == "PartiQL"
                  && console.editorSelection.location == (console.script as NSString).length,
              "\(console.script) \(console.editorSelection)")
        workspace.treeSelection = .index(open.id, table: "orders", index: "status-index")
        controller.newConsole(nil)
        check("dynamodb console: …and on an index, from a SELECT of the index",
              controller.selectedConsole?.script == "SELECT * FROM \"orders\".\"status-index\"" && controller.selectedConsole !== console,
              controller.selectedConsole?.script ?? "")
        if let indexConsole = controller.selectedConsole, let tab = workspace.tab(of: indexConsole) { workspace.closeTab(tab.id) }
        workspace.selectedTabID = workspace.tab(of: console)?.id

        let menu = DynamoDBExplorerMenu(window: controller, rows: [.table(open.id, table: "orders")])
        controller.addDynamoDBConsoleItems(for: [.table(open.id, table: "orders")], connection: open, to: menu)
        let connectionMenu = DynamoDBExplorerMenu(window: controller, rows: [.connection(open.id)])
        controller.addDynamoDBConsoleItems(for: [.connection(open.id)], connection: open, to: connectionMenu)
        check("dynamodb console: a table’s and a connection’s context menus have New PartiQL Console",
              menu.contains(#selector(D.newConsole(_:))) && connectionMenu.contains(#selector(D.newConsole(_:))))

        // A query: the partition key with =.
        await run(console, "SELECT * FROM \"orders\" WHERE customerId = 'c-103'")
        let query = console.results.first
        let total = query.flatMap { result in result.grid.columnIndex(named: "total").flatMap { column in
            (0..<result.grid.rows.count).compactMap { result.grid.value(row: $0, column: column) } } } ?? []
        check("dynamodb console: a SELECT by its partition key runs with ExecuteStatement and opens its items in a result tab, the keys first",
              query?.items.count == 2 && query?.title == "orders" && query?.grid.columns.prefix(2).map(\.name) == ["customerId", "orderDate"]
                  && query?.grid.columns.first?.isPrimaryKey == true && console.pane == query.map { .result($0.id) },
              "\(query?.items.count ?? -1) \(query?.grid.columns.map(\.name) ?? [])")
        check("dynamodb console: numbers keep every digit DynamoDB keeps, in the grid and as JSON",
              total.contains("12345678901234567890.12345678901234567")
                  && query?.text(.json).contains("12345678901234567890.12345678901234567") == true, total.joined(separator: ", "))
        check("dynamodb console: the items are there for the Tree and JSON views too, read-only, the keys marked",
              query.map { $0.list.rows.count == $0.items.count && $0.list.keyNames == ["customerId", "orderDate"] && !$0.list.allowsChanges } == true,
              "\(query?.list.rows.count ?? -1) \(query?.list.keyNames ?? [])")
        check("dynamodb console: …and a query isn’t warned about",
              console.log.last?.warnings.isEmpty == true && console.scanWarningAtCursor == nil, "\(console.log.last?.details ?? [])")

        // A scan: the warning before it runs and in Output.
        console.script = "SELECT * FROM \"orders\" WHERE total > 50"
        console.editorSelection = NSRange(location: 0, length: 0)
        let warning = console.scanWarningAtCursor ?? ""
        await run(console, console.script)
        let entry = console.log.last
        check("dynamodb console: a SELECT that doesn’t give the partition key is warned about at the cursor and in Output, as reading the whole table",
              warning.contains("customerId") && warning.contains("every item of orders")
                  && entry.map { $0.warnings.count == 1 && $0.details.first == warning } == true && console.results.first?.items.count == 3,
              "\(warning) | \(entry?.details ?? [])")
        let rendered = entry.map { DynamoDBConsoleOutputView.render($0, first: true).string } ?? ""
        check("dynamodb console: Output shows the statement, the warning, what it read and the result tab",
              rendered.contains("SELECT * FROM \"orders\" WHERE total > 50") && rendered.contains("⚠︎ Its WHERE clause")
                  && rendered.contains("3 items") && rendered.contains("→ orders"), rendered)

        // Pages: Limit, empty pages read on, Load More with the NextToken.
        app.settings.pageSize = 2
        account.clearSent()
        await run(console, "SELECT * FROM \"orders\"")
        guard let paged = console.results.first else {
            check("dynamodb console: a SELECT reads a page", false)
            return
        }
        check("dynamodb console: a SELECT reads a page of Settings’ page size, and says there’s more",
              paged.items.count == 2 && paged.hasMore && account.sent.filter { $0.hasSuffix(".ExecuteStatement") }.count == 1
                  && paged.readout.hasPrefix("2 items, more to load"), paged.readout)
        console.loadMore(paged)
        _ = await waitFor(5) { !console.isBusy }
        console.loadMore(paged)
        _ = await waitFor(5) { !console.isBusy }
        check("dynamodb console: Load More reads the next pages with the NextToken until there are no more",
              paged.items.count == 6 && !paged.hasMore && paged.grid.rows.count == 6 && account.sent.filter { $0.hasSuffix(".ExecuteStatement") }.count == 3,
              "\(paged.items.count) \(paged.hasMore) \(account.sent)")
        account.clearSent()
        await run(console, "SELECT * FROM \"orders\" WHERE status = 'CANCELLED'")
        check("dynamodb console: pages that come back empty with a NextToken are read on until items come",
              console.results.first?.items.count == 1 && console.results.first?.hasMore == false
                  && account.sent.filter { $0.hasSuffix(".ExecuteStatement") }.count == 3,
              "\(console.results.first?.items.count ?? -1) \(account.sent)")
        app.settings.pageSize = pageSize

        // Parameters.
        var asked: [DynamoDBParameterSlot] = []
        console.parameterPrompt = { slots, _ in
            asked = slots
            return ["?1": "'c-101'"]
        }
        await run(console, "SELECT * FROM \"customers\" WHERE customerId = ?")
        check("dynamodb console: ? parameters are asked for, sent apart from the statement, and written as PartiQL values",
              asked.map(\.label) == ["?1"] && console.results.first?.items.first?["name"] == .string("Noodle"),
              "\(asked.map(\.label)) \(console.results.first?.items ?? [])")
        console.parameterPrompt = { _, _ in ["?1": "{\"S\": \"c-102\"}"] }
        await run(console, "SELECT * FROM \"customers\" WHERE customerId = ?")
        check("dynamodb console: …or in DynamoDB JSON", console.results.first?.items.first?["name"] == .string("Pickle"))
        account.clearSent()
        console.parameterPrompt = { _, _ in nil }
        console.script = "SELECT * FROM \"customers\" WHERE customerId = ?"
        console.runAtCursor()
        try? await Task.sleep(for: .milliseconds(200))
        check("dynamodb console: cancelling the parameters sends nothing", account.sent.isEmpty, "\(account.sent)")
        console.parameterPrompt = nil

        // Writes are reviewed first.
        account.clearSent()
        let insert = "INSERT INTO \"products\" VALUE {'sku': 'TOY-04', 'name': 'Squeaky toy', 'price': 3.25}"
        let review = await reviewed(console, insert)
        check("dynamodb console: a statement that changes data is reviewed first, as PartiQL, and nothing is sent until Run",
              review?.connection.changeLanguage == "PartiQL" && review?.change.statements == [insert] && account.sent.isEmpty
                  && review?.title == "Run INSERT",
              "\(review?.title ?? "no review") \(review?.change.statements ?? []) \(account.sent)")
        let ran = await review?.run() ?? false
        check("dynamodb console: Run in the review runs it in the console, and Output logs it",
              ran && account.items(of: "products").count == 4 && console.log.last?.status == .succeeded("Done"),
              "\(ran) \(account.items(of: "products").count) \(String(describing: console.log.last?.status))")
        let again = await reviewed(console, insert)
        let refused = await again?.run() ?? true
        check("dynamodb console: DynamoDB’s refusal shows in the review and in Output in its words, the statement underlined",
              !refused && again?.problem?.contains("already exists") == true
                  && console.log.last?.status == .failed("An item with that key already exists (AWS said: “Duplicate primary key exists in table”).",
                                                         code: "DuplicateItemException")
                  && console.problem?.range == NSRange(location: 0, length: (insert as NSString).length),
              "\(again?.problem ?? "") \(String(describing: console.log.last?.status))")
        again?.close()

        // A failed condition brings the item back; RETURNING opens items.
        let failing = await reviewed(console, "UPDATE \"products\" SET price = 5 WHERE sku = 'TRT-03' AND price > 100")
        _ = await failing?.run()
        failing?.close()
        check("dynamodb console: a failed condition says so, with the item as it is",
              console.log.last?.details.first?.hasPrefix("The item as it is: {") == true && console.log.last?.details.first?.contains("'TRT-03'") == true,
              "\(console.log.last?.details ?? [])")
        let returning = await reviewed(console, "UPDATE \"products\" SET price = 5 WHERE sku = 'TRT-03' RETURNING ALL NEW *")
        _ = await returning?.run()
        check("dynamodb console: RETURNING’s items open in a result tab",
              console.results.first?.items.first?["price"] == DynamoDBValue.number("5") && console.log.last?.status == .succeeded("Done · 1 item returned"),
              "\(console.results.first?.items ?? [])")

        // Items without an attribute, and copies.
        await run(console, "SELECT * FROM \"products\"")
        if let products = console.results.first, let sizes = products.grid.columnIndex(named: "sizes"),
           let row = (0..<products.grid.rows.count).first(where: { products.grid.value(row: $0, column: 0) == "TOY-04" }) {
            check("dynamodb console: an item without an attribute shows an empty cell, not NULL",
                  products.grid.value(row: row, column: sizes) == nil && products.grid.missingText.isEmpty && products.grid.insertsTitle == "PartiQL INSERT")
            let inserts = products.grid.text(rows: IndexSet(integer: row), format: .sqlInsert)
            check("dynamodb console: rows copy as PartiQL INSERTs, without the attributes an item hasn’t",
                  inserts == "INSERT INTO \"products\" VALUE {'sku': 'TOY-04', 'name': 'Squeaky toy', 'price': 3.25};", inserts)
        } else {
            check("dynamodb console: an item without an attribute shows an empty cell, not NULL", false, "\(console.results.first?.grid.columns.map(\.name) ?? [])")
        }

        // Batches.
        account.clearSent()
        console.script = "SELECT * FROM \"customers\" WHERE customerId = 'c-100';\nSELECT * FROM \"customers\" WHERE customerId = 'c-999';"
        console.editorSelection = NSRange(location: 0, length: 0)
        let beforeBatch = console.log.count
        console.runAsBatch()
        _ = await waitFor(5) { !console.isStarting && !console.isBusy && console.log.count > beforeBatch && console.log.last?.status != .running }
        check("dynamodb console: Run as Batch sends the statements in one BatchExecuteStatement and logs each one’s answer",
              account.sent.filter { $0.hasSuffix(".BatchExecuteStatement") }.count == 1 && console.results.first?.title == "Batch"
                  && console.results.first?.items.count == 1
                  && console.log.suffix(2).map(\.status) == [.succeeded("1 item"), .succeeded("No item")],
              "\(account.sent) \(console.log.suffix(2).map(\.status))")
        account.clearSent()
        console.script = "SELECT * FROM \"customers\" WHERE customerId = 'c-100';\nDELETE FROM \"customers\" WHERE customerId = 'c-100';"
        console.runAsBatch()
        check("dynamodb console: a batch of reads and writes is refused before it’s sent",
              account.sent.isEmpty && console.problem?.message.contains("all reads or all writes") == true, console.problem?.message ?? "")

        // Transactions.
        console.script = "EXISTS(SELECT * FROM \"customers\" WHERE customerId = 'c-101' AND contains(tags, 'vip'));\n"
            + "UPDATE \"customers\" SET tier = 'gold' WHERE customerId = 'c-100';"
        let cancelled = await reviewed(console, nil) { console.runAsTransaction() }
        _ = await cancelled?.run()
        cancelled?.close()
        let customer = account.items(of: "customers").first { ($0["customerId"] as? [String: Any])?["S"] as? String == "c-100" }
        check("dynamodb console: a cancelled transaction says which statement cancelled it and why, and applies none",
              console.log.suffix(2).map(\.status) == [.failed("Its EXISTS check found no item that meets its condition.", code: "ConditionalCheckFailed"), .notApplied]
                  && customer?["tier"] == nil && console.problem?.message.hasPrefix("DynamoDB cancelled the transaction") == true,
              "\(console.log.suffix(2).map(\.status)) \(console.problem?.message ?? "")")
        console.script = "EXISTS(SELECT * FROM \"customers\" WHERE customerId = 'c-101' AND contains(tags, 'newsletter'));\n"
            + "UPDATE \"customers\" SET tier = 'gold' WHERE customerId = 'c-100';"
        let applied = await reviewed(console, nil) { console.runAsTransaction() }
        _ = await applied?.run()
        let updated = account.items(of: "customers").first { ($0["customerId"] as? [String: Any])?["S"] as? String == "c-100" }
        check("dynamodb console: a transaction that goes through applies every statement",
              (updated?["tier"] as? [String: Any])?["S"] as? String == "gold" && console.log.suffix(2).map(\.status) == [.succeeded("Held"), .succeeded("Done")],
              "\(console.log.suffix(2).map(\.status))")
        console.script = "EXISTS(SELECT * FROM \"customers\" WHERE customerId = 'c-101');\n"
            + "UPDATE \"customers\" SET tier = 'silver' WHERE customerId = 'c-100';"
        let keyOnly = await reviewed(console, nil) { console.runAsTransaction() }
        _ = await keyOnly?.run()
        keyOnly?.close()
        let unchanged = account.items(of: "customers").first { ($0["customerId"] as? [String: Any])?["S"] as? String == "c-100" }
        check("dynamodb console: an EXISTS check with only the key is refused in DynamoDB’s words, and nothing is applied",
              (unchanged?["tier"] as? [String: Any])?["S"] as? String == "gold"
                  && console.problem?.message.contains("EXISTS() must contain a single item read with additional condition") == true,
              console.problem?.message ?? "")

        // Completions.
        console.script = "SELECT * FROM \"orders\" WHERE "
        let completions = console.completions(cursor: (console.script as NSString).length).items.map(\.text)
        console.script = "SELECT * FROM "
        let tables = console.completions(cursor: (console.script as NSString).length).items.map(\.text)
        check("dynamodb console: completions offer the tables, and a table’s key attributes and the attributes seen in its items",
              tables.contains("\"orders\"") && tables.contains("\"customers\"") && completions.contains("\"customerId\"") && completions.contains("\"gift\""),
              "\(tables) | \(completions.prefix(12))")

        // The menu bar.
        MenuBuilder.follow(.dynamoDB)
        let formatItem = NSMenuItem(title: "Format SQL", action: #selector(D.formatSQL(_:)), keyEquivalent: "")
        let runItem = NSMenuItem(title: "Run", action: #selector(D.runQuery(_:)), keyEquivalent: "")
        _ = controller.validateMenuItem(formatItem)
        _ = controller.validateMenuItem(runItem)
        check("dynamodb console: the menu bar runs the console’s statement, as a batch or a transaction, and formats PartiQL",
              controller.canPerform(#selector(D.runPartiQLBatch(_:))) && controller.canPerform(#selector(D.runPartiQLTransaction(_:)))
                  && controller.canPerform(#selector(D.runQuery(_:))) && formatItem.title == "Format PartiQL" && runItem.title == "Run Statement",
              "\(formatItem.title) \(runItem.title)")

        // History and saved queries.
        let history = app.queries.history.entries(kind: .dynamoDBPartiQL, database: open.place)
        check("dynamodb console: what runs goes to the PartiQL history",
              history.contains { $0.body == .dynamoDBPartiQL("SELECT * FROM \"products\"") }, "\(history.prefix(3).map(\.body.text))")
        let saved = SavedQuery(name: "Self-Test PartiQL", body: .dynamoDBPartiQL("SELECT * FROM \"events\""),
                               target: QueryTarget(connectionID: open.id, connectionName: open.name, database: open.place, collection: "events"))
        app.queries.save(saved)
        let problem = app.load(saved)
        let loaded = controller.selectedConsole
        check("dynamodb console: a saved PartiQL query opens in a console on its connection, ready to save again",
              problem == nil && loaded !== console && loaded?.script == "SELECT * FROM \"events\"" && loaded?.savedQueryID == saved.id
                  && loaded?.hasChanges == false && loaded?.tableName == "events",
              problem ?? "\(loaded?.script ?? "no console")")
        app.queries.edit { $0.remove([saved.id]) }
        if let loaded {
            await run(loaded, loaded.script)
            let note = loaded.results.first.flatMap { result in result.grid.columnIndex(named: "note").map { result.grid.value(row: 0, column: $0) } } ?? nil
            check("dynamodb console: an attribute set to NULL shows NULL, apart from one an item hasn’t", note == "NULL", note ?? "nil")
        }

        // Save as Task.
        if let window = console.hostWindow {
            console.script = "SELECT * FROM \"orders\" WHERE customerId = ?"
            console.saveAsTask()
            let refused = console.problem?.message ?? ""
            console.script = "UPDATE \"customers\" SET tier = 'silver' WHERE customerId = 'c-102';\nSELECT * FROM \"customers\""
            let before = Set(app.tasks.library.tasks.map(\.id))
            console.saveAsTask()
            let words = await answerDynamoDBConsoleAlert(on: window)
            _ = await waitFor(5) { app.tasks.library.tasks.contains { !before.contains($0.id) } }
            NSApp.windows.first { $0.identifier?.rawValue == "PuggleDBTasks" }?.close()
            let task = app.tasks.library.tasks.first { !before.contains($0.id) }
            var kept = false
            if case .dynamoDBPartiQL(let job)? = task?.job {
                kept = job.connectionID == open.id && job.statements == console.script && job.allowsChanges
                    && job.stopsAtFirstError == !app.settings.dynamoDB.continuesAfterError
            }
            check("dynamodb console: Save as Task… asks for a name, then keeps the console’s statements as a PartiQL task on its connection, "
                  + "allowed the changes they make; a script with ? parameters isn’t saved, saying why",
                  refused.contains("? parameters") && words?.contains("Save as Task") == true && task?.name == "orders PartiQL" && kept,
                  "\(refused) | \(task?.name ?? "no task") | \(words ?? "no question asked")")
            if let task {
                app.tasks.run(task)
                _ = await waitFor(20) { app.tasks.library.lastRun(of: task.id) != nil }
                let last = app.tasks.library.lastRun(of: task.id)
                let customer = account.items(of: "customers").first { ($0["customerId"] as? [String: Any])?["S"] as? String == "c-102" }
                check("dynamodb console: …and the task runs its statements on the connection",
                      last?.outcome == .succeeded && (customer?["tier"] as? [String: Any])?["S"] as? String == "silver",
                      "\(String(describing: last?.outcome)) \(last?.issues ?? [])")
                app.tasks.edit { $0.remove([task.id]) }
            }
        } else {
            check("dynamodb console: Save as Task… asks for a name over the console’s window", false, "the console has no window")
        }

        await checkDynamoDBCode(controller, console: console, open: open)
        await checkDynamoDBConsoleReadOnly(controller, app: app)
    }

    /// Answers the alert over `window` with its first button (Save Task), returning its words; nil when none came.
    private static func answerDynamoDBConsoleAlert(on window: NSWindow) async -> String? {
        var alert: NSWindow?
        _ = await waitFor(5) {
            var front = window
            while let sheet = front.attachedSheet { front = sheet }
            if front !== window, front is NSPanel { alert = front }
            return alert != nil
        }
        guard let alert, let parent = alert.sheetParent else { return nil }
        func texts(in view: NSView?) -> [String] {
            guard let view else { return [] }
            return ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap { texts(in: $0) }
        }
        let words = texts(in: alert.contentView).joined(separator: "\n")
        parent.endSheet(alert, returnCode: .alertFirstButtonReturn)
        _ = await waitFor(2) { parent.attachedSheet !== alert }
        return words
    }

    /// A read-only connection's console runs SELECTs and refuses what changes data before it's sent.
    private static func checkDynamoDBConsoleReadOnly(_ controller: DynamoDBWindowController, app: AppModel) async {
        let saved = SampleDynamoDB.connection("Self-Test DynamoDB (read-only)", readOnly: true)
        try? await app.library.save(saved, secrets: SampleDynamoDB.secrets)
        let open = controller.workspace.connect(saved)
        _ = await waitFor(10) { open.session != nil }
        let console = controller.openConsole(on: open, table: "orders")
        SampleDynamoDB.account.clearSent()
        await run(console, "UPDATE \"orders\" SET status = 'SHIPPED' WHERE customerId = 'c-100' AND orderDate = '2026-05-20T08:01:00Z'")
        check("dynamodb console: a read-only connection’s console refuses what changes data before it’s sent",
              SampleDynamoDB.account.sent.isEmpty && console.log.last?.status == .refused("This connection is read-only, so it can’t run UPDATE.")
                  && RelationalChangeState.shown == nil,
              "\(SampleDynamoDB.account.sent) \(String(describing: console.log.last?.status))")
        await run(console, "SELECT * FROM \"orders\" WHERE customerId = 'c-100'")
        check("dynamodb console: …and still reads", console.results.first?.items.count == 2)
        controller.workspace.disconnect(saved.id)
        await app.library.delete([saved.id])
    }

    // MARK: Helpers

    /// Puts `text` in the console and runs it (⌘↩), then waits for it to finish.
    private static func run(_ console: DynamoDBConsoleModel, _ text: String) async {
        console.script = text
        console.editorSelection = NSRange(location: 0, length: 0)
        let before = console.log.count
        console.runAtCursor()
        _ = await waitFor(5) { !console.isStarting && !console.isBusy && console.log.count > before && console.log.last?.status != .running }
    }

    /// Runs `text` (or does `command`) and returns the review that comes up, once it's shown.
    private static func reviewed(_ console: DynamoDBConsoleModel, _ text: String?, command: (() -> Void)? = nil) async -> RelationalChangeState? {
        RelationalChangeState.shown = nil
        if let text {
            console.script = text
            console.editorSelection = NSRange(location: 0, length: 0)
            console.runAtCursor()
        }
        command?()
        _ = await waitFor(3) { RelationalChangeState.shown != nil }
        return RelationalChangeState.shown
    }
}
#endif
