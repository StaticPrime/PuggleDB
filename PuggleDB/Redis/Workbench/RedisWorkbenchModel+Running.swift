import AppKit
import PuggleDBKit

/// Running a Workbench's commands: Run (the selection, or the command at the caret), Run All, re-running a card,
/// Explain and Profile, and a tutorial's block. Commands run in order on the Workbench's own connection; on a
/// production connection, commands that change data are asked about first, and dangerous ones confirmed by typing the
/// connection's name.
extension RedisWorkbenchModel {
    /// The options a run starts from: the pipeline's size and the reply timeout from Settings ▸ Queries, and the
    /// Workbench's toggles.
    var baseOptions: RedisWorkbenchOptions {
        var options = app?.settings.redisWorkbenchOptions ?? RedisWorkbenchOptions()
        options.resultsMode = groupResults ? .group : .separate
        options.replyMode = rawOutput ? .raw : .escaped
        options.runsOnEveryPrimary = runsOnEveryPrimary && connection.isCluster
        return options
    }

    // MARK: Run and Run All

    /// Run (⌘↩): the selected commands, or the one at the caret. Run All (⇧⌘↩): every command in the editor.
    @discardableResult
    func run(all: Bool) -> Task<RedisWorkbenchRun?, Never>? {
        let parsed = RedisScript(script)
        let commands = all ? parsed.commands : commandsToRun
        guard !commands.isEmpty else {
            notice = ("There’s no command to run. Type one, such as PING, then press ⌘↩.", false)
            return nil
        }
        let text = all ? script : source(of: commands)
        return start(commands, text: text, parameters: parsed.parameters, fromEditor: true)
    }

    /// The editor's text the commands were written in, from the first one's start to the last one's end.
    func source(of commands: [RedisScriptCommand]) -> String {
        Self.source(of: commands, in: script)
    }

    /// The part of an editor's text that commands read from it were written in, from the first one's start to the last
    /// one's end (Search's query editor uses it too).
    static func source(of commands: [RedisScriptCommand], in script: String) -> String {
        guard let first = commands.first, let last = commands.last else { return "" }
        let text = script as NSString
        let start = first.range.location
        let end = min(NSMaxRange(last.range), text.length)
        guard end >= start else { return commands.map(\.text).joined(separator: "\n") }
        return text.substring(with: NSRange(location: start, length: end - start))
    }

    /// Runs a card's command again (a grouped run's commands), as a new card on top.
    @discardableResult
    func rerun(_ card: RedisWorkbenchCard) -> Task<RedisWorkbenchRun?, Never>? {
        switch card.content {
        case .result(let result):
            let command = RedisScriptCommand(id: 0, text: result.text, arguments: result.arguments, lines: 1...1, range: NSRange(location: 0, length: 0))
            var options = baseOptions
            options.resultsMode = .separate
            return start([command], text: result.text, parameters: nil, fromEditor: false, options: options)
        case .run(let run):
            let parsed = RedisScript(run.script)
            var options = baseOptions
            options.resultsMode = run.resultsMode
            return start(parsed.commands, text: run.script, parameters: parsed.parameters, fromEditor: false, options: options)
        }
    }

    /// Whether the command at the caret is a search Explain and Profile can rewrite (`FT.SEARCH`, `FT.AGGREGATE`).
    var canExplain: Bool {
        guard let command = commandsToRun.first?.command else { return false }
        return RedisCommandTraits.explainCommand(for: command) != nil
    }

    /// Explain (⇧⌘E) or Profile (⌥⇧⌘E): the search at the caret explained or profiled, as a new card.
    func explain(profile: Bool, command: RedisCommand? = nil) {
        guard let original = command ?? commandsToRun.first?.command,
              let derived = profile ? RedisCommandTraits.profileCommand(for: original) : RedisCommandTraits.explainCommand(for: original) else {
            notice = ("Explain and Profile work on a search: put the caret in an FT.SEARCH or FT.AGGREGATE command.", false)
            return
        }
        let text = derived.description
        let scriptCommand = RedisScriptCommand(id: 0, text: text, arguments: derived.arguments, lines: 1...1, range: NSRange(location: 0, length: 0))
        var options = baseOptions
        options.resultsMode = .separate
        start([scriptCommand], text: text, parameters: nil, fromEditor: false, options: options)
    }

    /// A tutorial's block: its commands run here with the block's settings, their results as cards (the editor keeps
    /// its text).
    @discardableResult
    func runTutorialBlock(_ block: RedisTutorialCodeBlock) -> Task<RedisWorkbenchRun?, Never>? {
        let parsed = block.script
        return start(parsed.commands, text: block.code, parameters: nil, fromEditor: false, options: block.options(base: baseOptions))
    }

    // MARK: Running

    /// Starts a run unless one is going: the production question first, then the commands, their cards appearing as
    /// replies come. Runs from the editor underline the command that failed and go in the query history.
    @discardableResult
    func start(_ commands: [RedisScriptCommand], text: String, parameters: RedisScriptParameters?, fromEditor: Bool,
               options: RedisWorkbenchOptions? = nil) -> Task<RedisWorkbenchRun?, Never>? {
        guard !isRunning else { return nil }
        guard let session = connection.session else {
            notice = ("“\(connection.name)” isn’t connected. Reconnect it, then run the commands again.", true)
            return nil
        }
        if fromEditor { problem = nil }
        notice = nil
        isRunning = true
        let options = (options ?? baseOptions).applying(parameters)
        let task = Task { [weak self] () -> RedisWorkbenchRun? in
            guard let self else { return nil }
            return await self.perform(commands, text: text, options: options, session: session, fromEditor: fromEditor)
        }
        runTask = task
        return task
    }

    /// Stop (⌘.): the running commands are cancelled; their connection closes, and the next run opens a new one.
    func stop() {
        guard isRunning, let runner else { return }
        Task { await runner.cancel() }
    }

    private func perform(_ commands: [RedisScriptCommand], text: String, options: RedisWorkbenchOptions, session: any RedisSession,
                         fromEditor: Bool) async -> RedisWorkbenchRun? {
        defer {
            isRunning = false
            progress = nil
            if runnerNeedsReset { resetRunner() }
        }
        if let question = await productionQuestion(for: commands.filter { $0.problem == nil }.map(\.command)) {
            guard await askProductionQuestion(question) else { return nil }
        }
        let runner = runner(for: session)
        let total = commands.reduce(0) { $0 + ($1.problem == nil ? $1.repeatCount : 1) }
        progress = Progress(total: total, done: 0, current: commands.first?.text ?? "", startedAt: Date())
        runCards = []
        runInsertIndex = 0
        let grouped = options.resultsMode != .separate
        let (stream, continuation) = AsyncStream.makeStream(of: RedisWorkbenchResult.self)
        let consumer = Task { [weak self] in
            for await result in stream {
                guard let self else { continue }
                self.progress?.done += 1
                if let next = commands.first(where: { $0.id > result.commandID }) { self.progress?.current = next.text }
                guard !grouped else { continue }
                let card = RedisWorkbenchCard(content: .result(result), replyMode: options.replyMode, prefersChart: self.prefersChart(in: result.database))
                self.cards.insert(card, at: min(self.runInsertIndex, self.cards.count))
                self.runInsertIndex += 1
                self.runCards.append(card)
            }
        }
        let run = await runner.run(commands, script: text, options: options) { continuation.yield($0) }
        continuation.finish()
        await consumer.value
        if grouped, !run.results.isEmpty || run.commandCount > 0 {
            let card = RedisWorkbenchCard(content: .run(run), replyMode: options.replyMode)
            cards.insert(card, at: 0)
            runCards.append(card)
        }
        if cards.count > Self.maximumCards { cards.removeLast(cards.count - Self.maximumCards) }
        store(runCards)
        runCards = []
        finish(run, commands: commands, text: text, fromEditor: fromEditor)
        return run
    }

    /// After a run: the tab follows a SELECT, the explorer's key counts follow writes, a run from the editor goes in the
    /// query history and underlines the first command that failed, and a stopped run says so.
    private func finish(_ run: RedisWorkbenchRun, commands: [RedisScriptCommand], text: String, fromEditor: Bool) {
        if let runner, !runnerNeedsReset, runner.database != database, !connection.isCluster {
            database = runner.database
        }
        if commands.contains(where: { $0.problem == nil && RedisCommandSafety.isWrite($0.command) }) || run.results.contains(where: { $0.command.name == "SELECT" }) {
            Task { await connection.refreshKeyspace() }
        }
        if fromEditor {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { app?.queries.record(.redis(trimmed), target: target) }
            if let failed = run.results.first(where: { !$0.outcome.isSuccess && $0.outcome != .cancelled }),
               let command = commands.first(where: { $0.id == failed.commandID }) {
                let line = RedisScript(script).line(atOffset: command.range.location)
                problem = Problem(range: command.range, message: "Line \(line): " + (failed.outcome.problem ?? "The command failed."))
            }
        }
        if run.wasCancelled {
            notice = ("The run was stopped. Commands it hadn’t sent yet didn’t run; one it was waiting on may or may not have.", false)
        }
    }

    /// The runner for the connection's session: a new one after a reconnect, in the tab's database.
    func runner(for session: any RedisSession) -> RedisWorkbenchRunner {
        let id = ObjectIdentifier(session)
        if let runner, runnerSession == id { return runner }
        if let old = runner { Task { await old.close() } }
        let fresh = RedisWorkbenchRunner(session: session, database: database)
        runner = fresh
        runnerSession = id
        return fresh
    }

    // MARK: Production connections

    /// What a production connection asks before running commands (see `RedisProductionGuard`).
    func productionQuestion(for commands: [RedisCommand]) async -> RedisProductionQuestion? {
        await RedisProductionGuard.question(for: commands, on: connection)
    }

    private func askProductionQuestion(_ question: RedisProductionQuestion) async -> Bool {
        await RedisProductionGuard.ask(question, on: connection, over: hostWindow)
    }
}

/// What a production connection asks before commands run, in the Workbench and the CLI.
struct RedisProductionQuestion: Equatable {
    var title: String
    var message: String
    /// Dangerous commands are confirmed by typing the connection's name; other changes with a button.
    var isDangerous: Bool
}

/// The questions a production connection asks before commands run: dangerous ones (`ACL CAT dangerous`, or
/// PuggleDB's own list before Redis 6) are confirmed by typing the connection's name, other commands that change data
/// with a button. Other connections ask nothing (a read-only one refuses writes anyway).
enum RedisProductionGuard {
    static func question(for commands: [RedisCommand], on connection: RedisOpenConnection) async -> RedisProductionQuestion? {
        guard connection.isProduction, !commands.isEmpty else { return nil }
        let name = connection.name
        let dangerous = await RedisCommandKnowledge.shared.dangerousCommands(for: connection)
        let risky = RedisCommandTraits.dangerousCommands(in: commands, dangerous: dangerous)
        if !risky.isEmpty {
            let list = ListFormatter.localizedString(byJoining: risky)
            var message = "“\(name)” is a production connection, and \(risky.count == 1 ? "this command" : "these commands") can delete data, stop the server or slow it down for everyone."
            if connection.capabilities.search, risky.contains("FLUSHDB") || risky.contains("FLUSHALL") {
                message += " On this server, emptying any database also drops every search index, in every database."
            }
            return RedisProductionQuestion(title: "Run \(list) on “\(name)”?", message: message, isDangerous: true)
        }
        var seen: Set<String> = []
        let writes = commands.filter { RedisCommandSafety.isWrite($0) }.map { RedisCommandTraits.name(of: $0) }.filter { seen.insert($0).inserted }
        guard !writes.isEmpty else { return nil }
        let list = ListFormatter.localizedString(byJoining: writes)
        return RedisProductionQuestion(title: "Change data on “\(name)”?",
                                       message: "“\(name)” is a production connection, and \(list) will change its data.", isDangerous: false)
    }

    /// Asks over the connection's window (by typing its name, for dangerous commands); true to go ahead.
    static func ask(_ question: RedisProductionQuestion, on connection: RedisOpenConnection, over window: NSWindow?) async -> Bool {
        if let controller = window?.windowController as? RedisWindowController {
            return await controller.confirm(question.isDangerous ? .bulk : .edit, on: connection, title: question.title, message: question.message,
                                            action: "Run")
        }
        return await PuggleDB.ask(question.title, question.message, action: "Run", destructive: question.isDangerous, over: window)
    }
}
