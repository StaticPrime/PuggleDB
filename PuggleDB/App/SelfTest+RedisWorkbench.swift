#if DEBUG
import AppKit
import PuggleDBKit

/// The Workbench area's checks: the Workbench, the CLI, the Command Helper, the tutorials, Query Code and the histories.
/// The main self-test runs them against the in-memory sample Redis (`checkRedisWorkbenchSample`); the Redis self-test
/// runs the ones that need search, JSON and time series against the real server (`checkRedisWorkbench`). Check names start
/// with "redis workbench: ". Keys are named `puggledb:selftest:wb:…` and deleted; only the main self-test runs a tutorial,
/// whose `tutorial:greeting` it writes to the in-memory sample, and deletes.
extension SelfTest {
    // MARK: The main self-test, against the sample

    static func checkRedisWorkbenchSample(app: AppModel) async {
        guard let saved = app.library.connections.first(where: { $0.kind == .redis }),
              let controller = app.connect(saved, from: nil, inNewWindow: true) as? RedisWindowController,
              let connection = controller.workspace.connection(saved.id), let window = controller.window else {
            check("redis workbench: the sample Redis opens in a Redis window", false)
            return
        }
        let workspace = controller.workspace
        let connected = await waitFor(10) { connection.session != nil }
        check("redis workbench: the sample Redis connects", connected, "\(connection.state)")
        guard connected else { return }
        let savedRawOutput = UserDefaults.standard.object(forKey: RedisWorkbenchModel.rawOutputKey)
        let savedGroupResults = UserDefaults.standard.object(forKey: RedisWorkbenchModel.groupResultsKey)
        UserDefaults.standard.set(false, forKey: RedisWorkbenchModel.rawOutputKey)
        UserDefaults.standard.set(false, forKey: RedisWorkbenchModel.groupResultsKey)
        try? RedisCommandHistories.workbench.clear(connection.id)

        // MARK: The server's commands
        let catalog = await RedisCommandKnowledge.shared.loadCatalog(for: connection)
        check("redis workbench: the server's own commands are read, and commands it lacks aren't offered",
              catalog?.contains("HSET") == true && catalog?.contains("CLIENT LIST") == true && catalog?.contains("FT.SEARCH") == false,
              RedisCommandKnowledge.shared.catalogError(for: connection) ?? "\(catalog?.commands.count ?? 0) commands")
        let tokens = RedisCommandSyntax.tokens(in: "3 SET k \"a b\" 12 EX 5 // note\n  NX", catalog: catalog).map(\.kind)
        check("redis workbench: the editor colors commands, keywords, strings, numbers, repeat counts and comments",
              tokens == [.repeatCount, .command, .string, .number, .keyword, .number, .comment, .keyword], "\(tokens)")

        // MARK: Running
        workspace.treeSelection = .database(connection.id, 0)
        controller.newConsole(nil)
        guard let workbench = workspace.selectedTab?.workbench else {
            check("redis workbench: New Workbench opens a Workbench", false)
            return
        }
        _ = await waitFor { !workbench.isLoadingHistory }
        _ = await waitFor { workbench.editor != nil }
        func run(_ script: String, all: Bool = true, selecting selection: NSRange? = nil) async -> RedisWorkbenchRun? {
            workbench.script = script
            workbench.editorSelection = selection ?? NSRange(location: (script as NSString).length, length: 0)
            return await workbench.run(all: all)?.value
        }
        let ping = await run("PING", all: false)
        check("redis workbench: Run runs the command at the caret, its reply in a card on top",
              ping?.succeeded == 1 && workbench.cards.first?.title == "PING" && workbench.cards.first?.text(in: .escaped) == "PONG",
              workbench.cards.first?.text(in: .escaped) ?? "no card")
        let script = "SET puggledb:selftest:wb:a 1\nINCR puggledb:selftest:wb:a\nGET puggledb:selftest:wb:a"
        let all = await run(script)
        let top = Array(workbench.cards.prefix(3))
        check("redis workbench: Run All runs every command, in order, a card each in the order they ran",
              all?.commandCount == 3 && top.map(\.title) == script.components(separatedBy: "\n") && top.last?.text(in: .escaped) == "\"2\"",
              top.map { $0.title + " → " + ($0.text(in: .escaped) ?? "") }.joined(separator: " | "))
        check("redis workbench: commands sent together share a pipeline, and each card says where and when it ran",
              top.allSatisfy { $0.batchCount == 3 && $0.database == 0 && $0.node != nil } && top.first?.executedAt != nil,
              top.map { "\($0.batchCount)" }.joined(separator: ","))
        let second = ("SET a 1\nGET puggledb:selftest:wb:a\nDEL x" as NSString).range(of: "GET")
        let cardsBefore = workbench.cards.count
        let selected = await run("SET a 1\nGET puggledb:selftest:wb:a\nDEL x", all: false, selecting: NSRange(location: second.location, length: 3))
        check("redis workbench: with a selection, Run runs only the commands it touches",
              selected?.commandCount == 1 && workbench.cards.count == cardsBefore + 1 && workbench.cards.first?.title == "GET puggledb:selftest:wb:a")
        let runItem = NSMenuItem(title: "Run", action: #selector(RedisWindowController.runQuery(_:)), keyEquivalent: "")
        workbench.editorSelection = NSRange(location: second.location, length: 3)
        _ = controller.validateMenuItem(runItem)
        let selectionTitle = runItem.title
        workbench.editorSelection = NSRange(location: 0, length: 0)
        runItem.title = "Run"
        _ = controller.validateMenuItem(runItem)
        check("redis workbench: Run is titled Run Selection while text is selected", selectionTitle == "Run Selection" && runItem.title == "Run",
              selectionTitle + " / " + runItem.title)
        let failing = "SET puggledb:selftest:wb:s hello\nINCR puggledb:selftest:wb:s\nGET puggledb:selftest:wb:s"
        let mixed = await run(failing)
        let mixedCards = Array(workbench.cards.prefix(3))
        check("redis workbench: a failing command in a pipeline fails alone, its card red, the others' fine",
              mixed?.failed == 1 && mixedCards.map(\.isSuccess) == [true, false, true] && mixedCards[1].text(in: .escaped)?.hasPrefix("(error)") == true,
              mixedCards.map { $0.text(in: .escaped) ?? "" }.joined(separator: " | "))
        let underlined = workbench.problem.flatMap { $0.range.map { (failing as NSString).substring(with: $0) } }
        check("redis workbench: the command that failed is underlined in the editor, with what went wrong",
              underlined == "INCR puggledb:selftest:wb:s" && workbench.problem?.message.hasPrefix("Line 2:") == true,
              (underlined ?? "none") + " — " + (workbench.problem?.message ?? ""))
        _ = await run("SELECT 2\nSET puggledb:selftest:wb:db2 here")
        check("redis workbench: SELECT moves the Workbench to that database, and its cards say so",
              workbench.database == 2 && workbench.cards.first?.database == 0 && workbench.cards.dropFirst().first?.database == 2
                  && workspace.frontDatabase == 2, "db\(workbench.database)")
        _ = await run("DEL puggledb:selftest:wb:db2\nSELECT 0")
        let transaction = await run("MULTI\nINCR puggledb:selftest:wb:tx\nINCR puggledb:selftest:wb:tx\nEXEC")
        // A run's cards keep the order its commands ran in: EXEC's is the fourth.
        let exec = workbench.cards.dropFirst(3).first
        check("redis workbench: MULTI…EXEC runs as one transaction on the Workbench's own connection",
              transaction?.failed == 0 && workbench.cards.dropFirst().first?.text(in: .escaped) == "QUEUED"
                  && exec?.text(in: .escaped) == "1) (integer) 1\n2) (integer) 2",
              exec?.text(in: .escaped) ?? "")
        _ = await run("SET puggledb:selftest:wb:text \"Gr\\xc3\\xbc\\xc3\\x9fe\"\nGET puggledb:selftest:wb:text")
        let textCard = workbench.cards.dropFirst().first
        workbench.rawOutput = true
        let raw = textCard?.text(in: textCard?.replyMode ?? .escaped)
        workbench.rawOutput = false
        let escaped = textCard?.text(in: textCard?.replyMode ?? .raw)
        check("redis workbench: Raw Output shows text as it is, and escaped output every byte",
              raw == "\"Grüße\"" && escaped == "\"Gr\\xc3\\xbc\\xc3\\x9fe\"", (raw ?? "") + " / " + (escaped ?? ""))
        let clients = await run("CLIENT LIST", all: false)
        let clientCard = workbench.cards.first
        check("redis workbench: CLIENT LIST opens as a table of connections, the Workbench's own among them",
              clients?.succeeded == 1 && clientCard?.view == .clients && clientCard?.clients.contains { $0.name == "puggledb-workbench" } == true,
              clientCard?.clients.map(\.name).joined(separator: ", ") ?? "")

        // MARK: Views from recorded replies
        let chartCard = RedisWorkbenchCard(content: .result(RedisWorkbenchSamples.timeSeries), replyMode: .escaped, prefersChart: workbench.prefersChart(in: 0))
        check("redis workbench: a time series opens as a chart of its samples",
              chartCard.view == .chart && chartCard.choice.views == [.text, .chart] && chartCard.chartSeries?.first?.samples.count == 8,
              "\(chartCard.choice.views)")
        workbench.show(.text, in: chartCard)
        let remembersText = !workbench.prefersChart(in: 0)
            && RedisWorkbenchCard(content: .result(RedisWorkbenchSamples.timeSeries), replyMode: .escaped, prefersChart: workbench.prefersChart(in: 0)).view == .text
        workbench.show(.chart, in: chartCard)
        check("redis workbench: chart or text is remembered for the database", remembersText && workbench.prefersChart(in: 0))
        let views = RedisWorkbenchSamples.results().map { RedisWorkbenchCard(content: .result($0), replyMode: .escaped) }
        check("redis workbench: each recorded reply opens in its view: search table, plan, index, JSON, places",
              views.map(\.view) == [.text, .chart, .clients, .searchResults, .planTree, .indexInfo, .json, .geoPoints, .text],
              views.map(\.view.rawValue).joined(separator: ", "))
        var table: RedisSearchTable?
        if case .search(let result)? = views[3].searchReply { table = result.table }
        var planKinds: [RedisSearchPlanNode.Kind] = []
        if case .plan(let root)? = views[4].searchReply { planKinds = root.allNodes.map(\.kind) }
        check("redis workbench: a search's reply reads as a table, and a plan as a tree",
              table?.rows.count == 2 && table?.total == 2 && planKinds.first == .intersect && planKinds.contains(.tag) && planKinds.contains(.numeric),
              "\(table?.rows.count ?? -1) rows, \(planKinds)")
        let documents = RedisJSONDocument.documents(in: views[6])
        var exactNumber = false
        if case .object(let members)? = documents.first?.tree, case .number(let digits)? = members.first(where: { $0.key == "barcode" })?.value {
            exactNumber = digits == "12345678901234567890"
        }
        check("redis workbench: JSON opens as a tree that keeps every digit", documents.count == 1 && exactNumber)
        check("redis workbench: places come with their coordinates for the plot", views[7].points?.filter(\.hasCoordinates).count == 4)

        // MARK: Cancel
        let slow = SavedConnection(redis: RedisProfile(name: "Self-Test Slow Redis", hosts: [RedisHost(host: "slow.selftest.example")]))
        let slowConnection = workspace.connect(slow, using: SelfTestSlowRedisConnector())
        if await waitFor(5, { slowConnection.session != nil }) {
            let slowWorkbench = workspace.openWorkbench(in: slowConnection, database: 0, script: "DEBUG SLEEP 30")
            let started = Date()
            let task = slowWorkbench.run(all: true)
            _ = await waitFor { slowWorkbench.progress != nil }
            try? await Task.sleep(for: .milliseconds(200))
            slowWorkbench.stop()
            let stopped = await task?.value
            check("redis workbench: Stop cancels a command that's still waiting for its reply",
                  stopped?.wasCancelled == true && Date().timeIntervalSince(started) < 5 && slowWorkbench.cards.first?.result?.outcome == .cancelled
                      && slowWorkbench.notice != nil,
                  "\(String(describing: stopped?.wasCancelled)) after \(Date().timeIntervalSince(started)) s")
        } else {
            check("redis workbench: Stop cancels a command that's still waiting for its reply", false, "the slow server didn't connect")
        }
        workspace.disconnect(slow.id)

        // MARK: Production
        let production = SavedConnection(redis: RedisProfile(name: "Self-Test Production Cache", hosts: [RedisHost(host: "prod.selftest.example")],
                                                             environment: .production))
        try? await app.library.save(production, secrets: ConnectionSecrets())
        let careful = workspace.connect(production)
        if await waitFor(5, { careful.session != nil }) {
            let carefulWorkbench = RedisWorkbenchModel(connection: careful, database: 0)
            let flush = await carefulWorkbench.productionQuestion(for: [RedisCommand("FLUSHDB")])
            let change = await carefulWorkbench.productionQuestion(for: [RedisCommand("SET", "a", "1")])
            let read = await carefulWorkbench.productionQuestion(for: [RedisCommand("GET", "a")])
            check("redis workbench: on a production connection, dangerous commands are confirmed by typing, other changes asked about, reads not",
                  flush?.isDangerous == true && flush?.title.contains("FLUSHDB") == true && change?.isDangerous == false && read == nil,
                  "\(flush?.title ?? "none") / \(change?.title ?? "none")")
            check("redis workbench: tutorials don't run on production connections", RedisTutorialsModel.reasonNotToRun(on: careful, needs: nil) != nil)
            carefulWorkbench.close()
        }
        workspace.disconnect(production.id)
        await app.library.delete([production.id])

        // MARK: Menus
        workspace.selectedTabID = workspace.tab(of: workbench)?.id
        let rawItem = NSMenuItem(title: "Raw Output", action: #selector(RedisWindowController.toggleRawOutput(_:)), keyEquivalent: "")
        workbench.rawOutput = true
        _ = controller.validateMenuItem(rawItem)
        let rawChecked = rawItem.state == .on
        workbench.rawOutput = false
        check("redis workbench: the Query menu's commands follow the Workbench",
              isEnabled(#selector(RedisWindowController.runQuery(_:)), in: window) && !isEnabled(#selector(RedisWindowController.stopQuery(_:)), in: window)
                  && isEnabled(#selector(RedisWindowController.showQueryCode(_:)), in: window) && rawChecked
                  && isEnabled(#selector(RedisWindowController.toggleQueryBuilder(_:)), in: window))

        // MARK: The editor
        if let editor = workbench.editor {
            workbench.script = "PING\nDBSIZE"
            try? await Task.sleep(for: .milliseconds(100))
            editor.setSelectedRange(NSRange(location: 0, length: (editor.string as NSString).length))
            editor.toggleComment()
            let commented = editor.string
            workbench.editorUndoManager.undo()
            check("redis workbench: Comment puts // before the lines, and the editor's own Undo takes it back",
                  commented == "// PING\n// DBSIZE" && editor.string == "PING\nDBSIZE", commented)
        } else {
            check("redis workbench: Comment puts // before the lines, and the editor's own Undo takes it back", false, "no editor")
        }
        if let context = workbench.completionContext() {
            let names = RedisCompletion.completions(in: "HGE", cursor: 3, context: context).items.map(\.label)
            let help = RedisCompletion.signatureHelp(in: "SET k ", cursor: 6, catalog: context.catalog)
            check("redis workbench: completions offer the server's commands, and the argument hint follows the caret",
                  names.contains("HGET") && names.contains("HGETALL") && help?.activeRange.map { (help!.syntax as NSString).substring(with: $0) } == "value",
                  names.joined(separator: ", "))
        } else {
            check("redis workbench: completions offer the server's commands, and the argument hint follows the caret", false, "no catalog")
        }

        // MARK: History
        // The history is written in the background: wait for the newest card's own entry, not just for ten of them.
        let stored = await waitFor(5) {
            let entries = (try? RedisCommandHistories.workbench.entries(for: connection.id)) ?? []
            return entries.count >= 10 && entries.first?.id == workbench.cards.first?.id
        }
        let reopened = workspace.openWorkbench(in: connection, database: 0)
        _ = await waitFor { !reopened.isLoadingHistory }
        let newest = reopened.cards.first
        check("redis workbench: results come back when a Workbench opens on the connection again, closed, newest first",
              stored && reopened.cards.count >= 10 && newest?.title == workbench.cards.first?.title && newest?.isExpanded == false && newest?.isFromHistory == true,
              "\(reopened.cards.count) cards, newest \(newest?.title ?? "none")")
        let big = RedisWorkbenchSamples.result(0, "GET puggledb:selftest:wb:big", .bulk(Data(repeating: 0x61, count: 1_200_000)))
        let bigCard = RedisWorkbenchCard(content: .result(big), replyMode: .escaped)
        let bigEntry = try? RedisCommandHistories.workbench.add(bigCard.historyRun, for: connection.id)
        let bigBack = bigEntry.flatMap { try? RedisCommandHistories.workbench.run($0, for: connection.id) }
        let notStored: Bool = if case .notStored? = bigBack?.results.first?.outcome { true } else { false }
        check("redis workbench: a result over 1 MB says it won't be kept, and the history keeps a note instead",
              bigCard.isTooLargeToStore && notStored && bigBack?.results.first?.text(mode: .escaped).contains("1 MB") == true)
        workspace.closeTab(workspace.tab(of: reopened)?.id ?? UUID())
        let recorded = app.queries.history.entries(kind: .redis, database: "0").contains { $0.body.text == script }
        check("redis workbench: runs from the editor go in the query history, with their database", recorded && workbench.target.database == "0")

        // MARK: The CLI
        workspace.drawer.show(.cli)
        let cli = workspace.drawer.cli.session(for: connection, database: 0)
        func type(_ line: String) async {
            cli.submit(line, over: window)
            _ = await waitFor { !cli.isRunning }
        }
        await type("PING")
        check("redis workbench: the CLI runs a line and prints the reply as Redis's own command line does",
              cli.lines.suffix(2).first?.text.hasSuffix("> PING") == true && cli.lines.last?.text == "PONG", cli.lines.suffix(2).map(\.text).joined(separator: " | "))
        await type("SELECT 3")
        let selectPrompt = cli.prompt
        await type("MULTI")
        let transactionPrompt = cli.prompt
        await type("INCR puggledb:selftest:wb:cli")
        let queued = cli.lines.last?.text
        await type("EXEC")
        check("redis workbench: SELECT shows in the CLI's prompt, and MULTI…EXEC works on its own connection",
              selectPrompt.hasSuffix("[3]> ") && transactionPrompt.hasSuffix("[3](TX)> ") && queued == "QUEUED" && cli.lines.last?.text == "1) (integer) 1",
              selectPrompt + " / " + transactionPrompt + " / " + (cli.lines.last?.text ?? ""))
        await type("DEL puggledb:selftest:wb:cli")
        await type("SELECT 0")
        await type("SUBSCRIBE news")
        let pubSubLink = cli.lines.last?.link
        await type("MONITOR")
        check("redis workbench: SUBSCRIBE and MONITOR are refused in the CLI, pointing to Pub/Sub and the Profiler",
              pubSubLink == .pubSub && cli.lines.last?.link == .profiler && cli.lines.contains { $0.kind == .error && $0.text.contains("Pub/Sub") })
        check("redis workbench: the CLI's history walks back through what was typed", cli.olderLine(typing: "") == "MONITOR" && cli.olderLine(typing: "") == "SUBSCRIBE news")
        if let catalog {
            check("redis workbench: Tab cycles through command names, and the arguments still to type show after the caret",
                  RedisCLI.tabCompletions(for: "CLIENT LI", catalog: catalog).contains("CLIENT LIST") && RedisCLI.hint(for: "SET ", catalog: catalog)?.hasPrefix("key value") == true)
        }
        await type("clear")
        check("redis workbench: clear empties the CLI's output", cli.lines.isEmpty)

        // MARK: The Command Helper
        let helper = workspace.drawer.commandHelper
        if let catalog {
            helper.searchText = "integer"
            let found = helper.results(in: catalog).map(\.name)
            helper.searchText = ""
            helper.groupID = "hash"
            let hashes = helper.results(in: catalog)
            helper.groupID = nil
            check("redis workbench: the Command Helper searches names and summaries, and filters by group",
                  found.contains("INCR") && found.contains("HINCRBY") && !hashes.isEmpty && hashes.allSatisfy { $0.group.id == "hash" }, found.prefix(6).joined(separator: ", "))
            helper.follow("HSET")
            check("redis workbench: the Command Helper follows the command being typed", helper.shownCommand == "HSET")
            workspace.selectedTabID = workspace.tab(of: workbench)?.id
            workbench.script = ""
            try? await Task.sleep(for: .milliseconds(100))
            helper.target = workbench.editor
            if let doc = catalog.doc(named: "SET") { helper.insert(doc, workspace: workspace) }
            let selectedText = workbench.editor.map { ($0.string as NSString).substring(with: $0.selectedRange()) }
            check("redis workbench: Insert writes the command's template where the keyboard was, its first placeholder selected",
                  workbench.script.hasPrefix("SET key value") && selectedText == "key", workbench.script + " / " + (selectedText ?? ""))
        }

        // MARK: Tutorials
        let tutorials = RedisTutorialLibrary.entries.compactMap { RedisTutorialLibrary.tutorial($0.id) }
        let badBlocks = tutorials.flatMap { tutorial in tutorial.codeBlocks.filter { !$0.script.errors.isEmpty }.map { tutorial.title + ": " + ($0.label ?? "") } }
        check("redis workbench: every tutorial is bundled, a few pages each, and its commands read cleanly",
              tutorials.count == RedisTutorialLibrary.entries.count && tutorials.allSatisfy { $0.pages.count >= 3 && !$0.codeBlocks.isEmpty } && badBlocks.isEmpty,
              badBlocks.joined(separator: "; "))
        let model = workspace.inspector.tutorials
        workspace.inspector.show(.tutorials)
        model.open("redis-tutorial-strings")
        if let block = RedisTutorialLibrary.tutorial("redis-tutorial-strings")?.pages.first?.codeBlocks.first {
            model.agreedDatabases.insert(RedisTutorialsModel.agreementKey(connection, database: 0))
            let key = RedisTutorialsModel.blockKey(tutorial: "redis-tutorial-strings", page: 0, block: 3)
            workspace.selectedTabID = workspace.tab(of: workbench)?.id
            model.run(block, key: key, needs: nil, workspace: workspace)
            let ran = await waitFor { model.runStates[key] == .done }
            check("redis workbench: a tutorial's Run runs its block in the Workbench showing",
                  ran && workspace.selectedTab?.workbench === workbench && workbench.cards.dropFirst().first?.title == "GET tutorial:greeting"
                      && workbench.cards.dropFirst().first?.text(in: .escaped) == "\"Hello from the pug house\"",
                  "\(String(describing: model.runStates[key]))")

            // Links into the app keep what they say: the Browser filtered, Pub/Sub's form filled in.
            if let link = RedisTutorialAppLink("puggledb:browser?pattern=tutorial:*") {
                model.follow(link, workspace: workspace)
            }
            let linkedBrowser = workspace.selectedTab?.browser
            let listed = await waitFor { linkedBrowser?.isScanning == false && linkedBrowser?.scanState != nil }
            check("redis workbench: a tutorial's link to the Browser opens it showing the keys of its pattern",
                  listed && linkedBrowser?.database == 0 && linkedBrowser?.patternText == "tutorial:*"
                      && linkedBrowser?.keys == [RedisKey("tutorial:greeting")],
                  "\(linkedBrowser?.patternText ?? "no Browser"): \(linkedBrowser?.keys.map(\.text) ?? [])")
            if let link = RedisTutorialAppLink("puggledb:browser?pattern=tutorial:*&type=hash") {
                model.follow(link, workspace: workspace)
            }
            let reread = await waitFor { linkedBrowser?.isScanning == false && linkedBrowser?.keys.isEmpty == true }
            check("redis workbench: …and, with the Browser open, its type too, the keys read again",
                  reread && workspace.selectedTab?.browser === linkedBrowser && linkedBrowser?.filter.type == .hash,
                  "\(String(describing: linkedBrowser?.filter.type)): \(linkedBrowser?.keys.map(\.text) ?? [])")
            if let link = RedisTutorialAppLink("puggledb:pubsub?channel=tutorial:barks") {
                model.follow(link, workspace: workspace)
            }
            let pubSub = workspace.selectedTab?.pubSub
            check("redis workbench: a tutorial's link to a Pub/Sub channel fills in the subscribe form, without subscribing",
                  pubSub?.subscribeKind == .channel && pubSub?.subscribeNames == "tutorial:barks" && pubSub?.isSubscribed == false,
                  "\(String(describing: pubSub?.subscribeKind)) \(pubSub?.subscribeNames ?? "no Pub/Sub tab")")
            workspace.closeTabs { $0.browser === linkedBrowser || $0.pubSub === pubSub }
            workspace.selectedTabID = workspace.tab(of: workbench)?.id
            _ = await run("DEL tutorial:greeting")
        }

        // MARK: Query Code
        let state = RedisQueryCodeState(script: RedisScript("SET puggledb:selftest:wb:a 1\n2 INCR puggledb:selftest:wb:a"), profile: connection.profile, database: 3,
                                        settings: app.settings, scope: "Every command")
        let language = app.settings.redisQueryCodeLanguage
        state.language = .python
        let python = state.code
        state.language = .go
        check("redis workbench: Query Code writes the commands as a program, and remembers the language",
              python.contains("puggledb:selftest:wb:a") && python.contains("db=3") && app.settings.redisQueryCodeLanguage == .go && state.code.contains("go-redis"),
              python)
        app.settings.redisQueryCodeLanguage = language

        // MARK: Clearing and deleting
        _ = await run("DEL puggledb:selftest:wb:a puggledb:selftest:wb:s puggledb:selftest:wb:tx puggledb:selftest:wb:text")
        workbench.clearResults()
        let cleared = await waitFor { ((try? RedisCommandHistories.workbench.entries(for: connection.id)) ?? []).isEmpty }
        check("redis workbench: Clear Results deletes the results and the connection's Workbench history", workbench.cards.isEmpty && cleared)
        RedisCommandHistories.cli.add("PING", for: connection.id)
        _ = try? RedisCommandHistories.workbench.add(bigCard.historyRun, for: connection.id)
        RedisCommandHistories.deleteHistory(of: connection.id)
        check("redis workbench: deleting a connection deletes its Workbench and CLI histories",
              ((try? RedisCommandHistories.workbench.entries(for: connection.id)) ?? []).isEmpty
                  && RedisCommandHistories.cli.lines(for: connection.id).isEmpty)

        // MARK: Cleaning up
        restore(savedRawOutput, forKey: RedisWorkbenchModel.rawOutputKey)
        restore(savedGroupResults, forKey: RedisWorkbenchModel.groupResultsKey)
        UserDefaults.standard.removeObject(forKey: RedisWorkbenchModel.chartKey(connection: connection.id, database: 0))
        window.close()
    }

    private static func restore(_ value: Any?, forKey key: String) {
        if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
    }

    // MARK: The Redis self-test, against a real server

    static func checkRedisWorkbench(app: AppModel, controller: RedisWindowController, connection: RedisOpenConnection) async {
        let workspace = controller.workspace
        guard let catalog = await RedisCommandKnowledge.shared.loadCatalog(for: connection) else {
            check("redis workbench: the server's commands are read from COMMAND DOCS", false, RedisCommandKnowledge.shared.catalogError(for: connection) ?? "")
            return
        }
        check("redis workbench: the server's commands are read from COMMAND DOCS, modules' too",
              catalog.contains("HEXPIRE") && catalog.contains("FT.SEARCH") == connection.capabilities.search
                  && catalog.contains("TS.RANGE") == connection.capabilities.timeSeries && !catalog.doc(named: "SET")!.summary.isEmpty)
        let workbench = workspace.openWorkbench(in: connection, database: 0)
        _ = await waitFor { !workbench.isLoadingHistory }
        func run(_ script: String) async -> RedisWorkbenchRun? {
            workbench.script = script
            return await workbench.run(all: true)?.value
        }
        /// The card of a run's last command: a run's cards are on top, in the order its commands ran.
        func lastCard(of run: RedisWorkbenchRun?) -> RedisWorkbenchCard? {
            guard let count = run?.results.count, count > 0, workbench.cards.count >= count else { return nil }
            return workbench.cards[count - 1]
        }
        let prefix = "puggledb:selftest:wb:"
        let basics = await run("SET \(prefix)a 1\nINCR \(prefix)a\nGET \(prefix)a")
        check("redis workbench: a script runs on the real server", basics?.failed == 0 && lastCard(of: basics)?.text(in: .escaped) == "\"2\"")
        if connection.capabilities.timeSeries {
            let series = await run("TS.CREATE \(prefix)temperature\nTS.MADD \(prefix)temperature 1000 1 \(prefix)temperature 2000 3 \(prefix)temperature 3000 2\nTS.RANGE \(prefix)temperature - +")
            let chart = lastCard(of: series)
            check("redis workbench: TS.RANGE opens as a chart of its samples", chart?.view == .chart && chart?.chartSeries?.first?.samples.count == 3,
                  chart?.text(in: .escaped) ?? "")
        }
        if connection.capabilities.json {
            let documents = await run("JSON.SET \(prefix)doc $ '{\"name\":\"Biscuit\",\"big\":9007199254740993}'\nJSON.GET \(prefix)doc")
            let card = lastCard(of: documents)
            var digits = ""
            if case .object(let members)? = card.flatMap({ RedisJSONDocument.documents(in: $0).first?.tree }),
               case .number(let text)? = members.first(where: { $0.key == "big" })?.value { digits = text }
            // 2^53 + 1: the server keeps it exactly, as a 64-bit integer; a Double would make it …992.
            check("redis workbench: JSON.GET opens as a tree that keeps every digit", card?.view == .json && digits == "9007199254740993", digits)
        }
        if connection.capabilities.search {
            _ = await run("""
                HSET \(prefix)pug:1 name Biscuit age 3 city Portland
                HSET \(prefix)pug:2 name Waffles age 5 city Seattle
                FT.CREATE \(prefix)idx ON HASH PREFIX 1 \(prefix)pug: SCHEMA name TEXT age NUMERIC SORTABLE city TAG
                """)
            // The index reads the two hashes in the background.
            try? await Task.sleep(for: .seconds(1))
            _ = await run("FT.SEARCH \(prefix)idx \"@city:{Portland}\"")
            let search = workbench.cards.first
            var rows = -1
            if case .search(let result)? = search?.searchReply { rows = result.table.rows.count }
            check("redis workbench: FT.SEARCH opens as a table of what it found", search?.view == .searchResults && rows == 1, search?.text(in: .escaped) ?? "")
            _ = await run("FT.EXPLAIN \(prefix)idx \"@city:{Portland} @age:[0 4]\"\nFT.PROFILE \(prefix)idx SEARCH QUERY \"@city:{Portland}\"\nFT.INFO \(prefix)idx")
            let cards = Array(workbench.cards.prefix(3))
            let plan: Bool = if case .plan? = cards.first?.searchReply { true } else { false }
            let profile: Bool = if case .profile(let read)? = cards.dropFirst().first?.searchReply { !read.shards.isEmpty } else { false }
            let info: Bool = if case .info(let read)? = cards.last?.searchReply { read.fields.count == 3 } else { false }
            check("redis workbench: FT.EXPLAIN, FT.PROFILE and FT.INFO open as a plan, a profile and an index",
                  plan && profile && info && cards.map(\.view) == [.planTree, .planTree, .indexInfo], cards.map(\.view.rawValue).joined(separator: ", "))
            _ = await run("FT.DROPINDEX \(prefix)idx\nDEL \(prefix)pug:1 \(prefix)pug:2")
        }
        let places = await run("GEOADD \(prefix)parks -122.6805 45.5187 director -122.6250 45.5213 laurelhurst\nGEOSEARCH \(prefix)parks FROMLONLAT -122.67 45.52 BYRADIUS 10 km WITHCOORD WITHDIST")
        check("redis workbench: a GEO search with WITHCOORD opens as places", lastCard(of: places)?.view == .geoPoints && lastCard(of: places)?.points?.count == 2)
        _ = await run("CLIENT LIST")
        check("redis workbench: CLIENT LIST opens as a table, the Workbench's own connection among them",
              workbench.cards.first?.clients.contains { $0.name == "puggledb-workbench" } == true)
        workbench.script = "BLPOP \(prefix)nothing 20"
        let started = Date()
        let task = workbench.run(all: true)
        _ = await waitFor { workbench.progress != nil }
        try? await Task.sleep(for: .milliseconds(300))
        workbench.stop()
        let stopped = await task?.value
        check("redis workbench: Stop cancels a blocking command on the real server",
              stopped?.wasCancelled == true && Date().timeIntervalSince(started) < 5, "\(Date().timeIntervalSince(started)) s")
        let after = await run("PING")
        check("redis workbench: the next run opens a new connection", after?.succeeded == 1)
        let cli = workspace.drawer.cli.session(for: connection, database: 0)
        cli.submit("SELECT 1", over: controller.window)
        _ = await waitFor { !cli.isRunning }
        cli.submit("MULTI", over: controller.window)
        _ = await waitFor { !cli.isRunning }
        cli.submit("PING", over: controller.window)
        _ = await waitFor { !cli.isRunning }
        cli.submit("EXEC", over: controller.window)
        _ = await waitFor { !cli.isRunning }
        check("redis workbench: the CLI keeps SELECT and transactions on its own connection",
              cli.prompt.hasSuffix("[1]> ") && cli.lines.last?.text == "1) PONG", cli.prompt + " " + (cli.lines.last?.text ?? ""))
        cli.close()
        _ = await run("DEL \(prefix)a \(prefix)temperature \(prefix)doc \(prefix)parks")
        workbench.clearResults()
        workspace.closeTabs { $0.workbench === workbench }
    }
}

/// A made-up server for checking Stop: the sample Redis, except that `DEBUG SLEEP` on a connection of its own takes as
/// long as it says.
nonisolated struct SelfTestSlowRedisConnector: RedisConnector {
    func test(_ request: RedisConnectionRequest, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws -> RedisTestResult {
        try await SampleRedis.connector.test(request, progress: progress)
    }

    func connect(_ request: RedisConnectionRequest) async throws -> any RedisSession {
        SelfTestSlowRedisSession(base: try await SampleRedis.connector.connect(request))
    }

    func sentinelGroups(_ request: RedisConnectionRequest) async throws -> [RedisSentinelGroup] { [] }
}

nonisolated final class SelfTestSlowRedisSession: RedisSession {
    let base: any RedisSession

    init(base: any RedisSession) { self.base = base }

    var profile: RedisProfile { base.profile }
    var server: RedisServerInfo { base.server }
    var topology: RedisTopology { get async { await base.topology } }
    var primaries: [RedisNode] { get async { await base.primaries } }
    func send(_ command: RedisCommand, database: Int) async throws -> RedisValue { try await base.send(command, database: database) }
    func pipeline(_ commands: [RedisCommand], database: Int) async throws -> [RedisValue] { try await base.pipeline(commands, database: database) }
    func send(_ command: RedisCommand, database: Int, on node: RedisNode) async throws -> RedisValue { try await base.send(command, database: database, on: node) }
    func pipeline(_ commands: [RedisCommand], database: Int, on node: RedisNode) async throws -> [RedisValue] {
        try await base.pipeline(commands, database: database, on: node)
    }
    func openConnection(database: Int, on node: RedisNode?, name: String) async throws -> any RedisConnection {
        SelfTestSlowRedisConnection(base: try await base.openConnection(database: database, on: node, name: name))
    }
    func refreshTopology() async throws { try await base.refreshTopology() }
    func disconnect() async { await base.disconnect() }
}

nonisolated final class SelfTestSlowRedisConnection: RedisConnection {
    let base: any RedisConnection

    init(base: any RedisConnection) { self.base = base }

    var node: RedisNode { base.node }
    var protocolVersion: RedisProtocolVersion { base.protocolVersion }
    var clientID: Int64? { base.clientID }
    var database: Int { get async { await base.database } }
    var isClosed: Bool { base.isClosed }
    func send(_ command: RedisCommand) async throws -> RedisValue {
        if command.name == "DEBUG", command.arguments.count > 2, let seconds = Double(String(decoding: command.arguments[2], as: UTF8.self)) {
            try await Task.sleep(for: .seconds(seconds))
            return .simple("OK")
        }
        return try await base.send(command)
    }
    func pipeline(_ commands: [RedisCommand]) async throws -> [RedisValue] { try await base.pipeline(commands) }
    func sendWithoutReply(_ command: RedisCommand) async throws { try await base.sendWithoutReply(command) }
    func messages() -> AsyncThrowingStream<RedisValue, any Error> { base.messages() }
    func close() async { await base.close() }
}
#endif
