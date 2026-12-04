import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The CLI panel's state (Workbench area): a command line on a connection of its own for each connection it has
/// followed, with its output and history. One per window (`RedisDrawerModel.cli`).
@Observable
final class RedisCLIModel {
    /// Each connection's command line, made the first time the panel shows it.
    @ObservationIgnored private var sessions: [ConnectionProfile.ID: RedisCLISession] = [:]
    /// The drawer it's in, through which the window's tips hear what the command line ran.
    @ObservationIgnored weak var drawer: RedisDrawerModel?

    /// The command line for a connection, made on first use (in the database in front then).
    func session(for connection: RedisOpenConnection, database: Int? = nil) -> RedisCLISession {
        if let session = sessions[connection.id], session.connection === connection { return session }
        let session = RedisCLISession(connection: connection, database: database ?? connection.profile.database)
        session.ranCommands = { [weak self] connection, commands in
            guard let tips = self?.drawer?.workspace?.inspector.tips else { return }
            for command in commands { tips.noteCommand(command.arguments, inCLI: true, on: connection) }
        }
        sessions[connection.id] = session
        return session
    }

    /// The command line for a connection, when it has one.
    func existingSession(for connection: RedisOpenConnection) -> RedisCLISession? {
        sessions[connection.id].flatMap { $0.connection === connection ? $0 : nil }
    }

    /// A connection was disconnected: the CLI closes its own connection to it and forgets its output, and what was read
    /// about its server goes too.
    func disconnected(_ connection: RedisOpenConnection) {
        sessions.removeValue(forKey: connection.id)?.close()
        RedisCommandKnowledge.shared.forget(connection.id)
    }

    /// The window is closing: the CLI closes its connections.
    func close() {
        for session in sessions.values { session.close() }
        sessions = [:]
    }
}

/// One connection's command line: commands typed one line at a time (a repeat count allowed, `3 INCR visits`), run
/// one at a time and without a time limit on a connection of its own (so SELECT, MULTI…EXEC and blocking commands
/// work as in a terminal; ⌃C stops one), with replies written as Redis's own command line writes them. Its typed lines
/// are kept per connection (`RedisCommandHistories.cli`).
@Observable
final class RedisCLISession {
    /// One line of output.
    struct Line: Identifiable, Equatable {
        enum Kind: Equatable {
            /// The prompt and the command typed at it.
            case echo
            case reply
            case error
            /// A sentence from PuggleDB, perhaps with a place to go.
            case notice
        }

        /// Where a notice can take you.
        enum Link: String, Equatable {
            case profiler, pubSub
        }

        let id: Int
        var kind: Kind
        var text: String
        var link: Link?
    }

    let connection: RedisOpenConnection
    private(set) var lines: [Line] = []
    /// Bumped when the output is cleared, so the view starts again rather than adding to it.
    private(set) var generation = 0
    private(set) var isRunning = false
    /// The logical database the connection is in (after any SELECT).
    private(set) var database: Int
    private(set) var isInTransaction = false
    /// The server's address, as the prompt shows it.
    private(set) var address: String
    @ObservationIgnored private var runner: RedisWorkbenchRunner?
    @ObservationIgnored private var runnerSession: ObjectIdentifier?
    @ObservationIgnored private var historyCursor: RedisCLIHistoryCursor?
    @ObservationIgnored private var nextLineID = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Told the commands each line ran, for the window's tips.
    @ObservationIgnored var ranCommands: ((RedisOpenConnection, [RedisCommand]) -> Void)?
    /// The most lines the output keeps; older ones go.
    static let maximumLines = 10_000

    init(connection: RedisOpenConnection, database: Int) {
        self.connection = connection
        self.database = connection.isCluster ? 0 : database
        let host = connection.profile.hosts.first
        address = host.map { RedisNode(host: $0.host, port: $0.port).address } ?? "localhost:\(RedisHost.defaultPort)"
    }

    /// `127.0.0.1:6379> `, `127.0.0.1:6379[2]> ` in database 2, and `(TX)` inside a transaction.
    var prompt: String {
        address + (database == 0 ? "" : "[\(database)]") + (isInTransaction ? "(TX)" : "") + "> "
    }

    // MARK: Output

    func append(_ kind: Line.Kind, _ text: String, link: Line.Link? = nil) {
        lines.append(Line(id: nextLineID, kind: kind, text: text, link: link))
        nextLineID += 1
        if lines.count > Self.maximumLines {
            lines.removeFirst(lines.count - Self.maximumLines)
            generation += 1
        }
    }

    /// `clear` and ⌘K: the output empties (the connection and history stay).
    func clear() {
        lines = []
        generation += 1
    }

    /// The output as text, for Copy.
    var transcript: String { lines.map(\.text).joined(separator: "\n") }

    // MARK: Running

    /// Runs a typed line: blank does nothing, `clear` clears, anything else runs (asking first on a production
    /// connection, as the Workbench does).
    func submit(_ line: String, over window: NSWindow?) {
        guard !isRunning else {
            NSSound.beep()
            return
        }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        historyCursor = nil
        if !trimmed.isEmpty { RedisCommandHistories.cli.add(trimmed, for: connection.id) }
        append(.echo, prompt + trimmed)
        switch RedisCLI.interpret(line) {
        case .empty:
            return
        case .clear:
            clear()
            return
        case .script(let script):
            guard let session = connection.session else {
                append(.error, "“\(connection.name)” isn’t connected. Reconnect it, then try again.")
                return
            }
            isRunning = true
            task = Task { [weak self] in await self?.run(script, line: trimmed, session: session, window: window) }
        }
    }

    private func run(_ script: RedisScript, line: String, session: any RedisSession, window: NSWindow?) async {
        defer { isRunning = false }
        let commands = script.commands.filter { $0.problem == nil }.map(\.command)
        if let question = await RedisProductionGuard.question(for: commands, on: connection) {
            guard await RedisProductionGuard.ask(question, on: connection, over: window) else {
                append(.notice, "Not run.")
                return
            }
        }
        let runner = runner(for: session)
        let (stream, continuation) = AsyncStream.makeStream(of: RedisWorkbenchResult.self)
        let printer = Task { [weak self] in
            for await result in stream { self?.show(result) }
        }
        let run = await runner.run(script.commands, script: line, options: RedisCLI.options) { continuation.yield($0) }
        continuation.finish()
        await printer.value
        ranCommands?(connection, commands)
        database = runner.database
        isInTransaction = runner.isInTransaction
        if let node = runner.node { address = node.address }
        if run.wasCancelled { append(.notice, "Stopped.") }
        if commands.contains(where: { RedisCommandSafety.isWrite($0) || $0.name == "SELECT" }) {
            Task { await connection.refreshKeyspace() }
        }
    }

    /// A result as Redis's own command line prints it; a command the CLI doesn't send points where to go instead.
    private func show(_ result: RedisWorkbenchResult) {
        let text = result.text(mode: .escaped)
        append(result.outcome.isSuccess ? .reply : .error, text)
        if case .refused = result.outcome, let refusal = RedisCommandTraits.refusal(for: result.command) {
            switch refusal.reason {
            case .useProfiler: append(.notice, "Show the Profiler", link: .profiler)
            case .usePubSub: append(.notice, "Open Pub/Sub", link: .pubSub)
            default: break
            }
        }
    }

    /// ⌃C: the running command stops; its connection closes, and the next command opens a new one (in the same
    /// database; a transaction is lost).
    func cancel() {
        guard isRunning, let runner else { return }
        Task { await runner.cancel() }
    }

    private func runner(for session: any RedisSession) -> RedisWorkbenchRunner {
        let id = ObjectIdentifier(session)
        if let runner, runnerSession == id { return runner }
        if let old = runner { Task { await old.close() } }
        let fresh = RedisCLI.runner(session: session, database: database)
        runner = fresh
        runnerSession = id
        return fresh
    }

    func close() {
        task?.cancel()
        let runner = runner
        self.runner = nil
        Task { await runner?.close() }
    }

    // MARK: History

    /// ↑: the next older line typed on this connection.
    func olderLine(typing current: String) -> String? {
        if historyCursor == nil { historyCursor = RedisCLIHistoryCursor(lines: RedisCommandHistories.cli.lines(for: connection.id)) }
        return historyCursor?.older(typing: current)
    }

    /// ↓: the next newer line, then what was being typed.
    func newerLine() -> String? {
        historyCursor?.newer()
    }

    /// Typing starts the walk over.
    func resetHistoryWalk() {
        historyCursor = nil
    }
}

/// The drawer's CLI panel (Workbench area): commands typed one line at a time on the connection in front
/// (`drawer.connection`, starting in `drawer.database`), with their replies.
struct RedisCLIPanel: View {
    let drawer: RedisDrawerModel
    let app: AppModel

    var body: some View {
        if let connection = drawer.connection, connection.session != nil {
            RedisCLIConsole(session: drawer.cli.session(for: connection, database: drawer.database), drawer: drawer)
                .id(ObjectIdentifier(connection))
                .task(id: connection.session.map { ObjectIdentifier($0) }) {
                    await RedisCommandKnowledge.shared.loadCatalog(for: connection)
                }
        } else {
            EmptyStateView(symbol: "terminal", title: "CLI",
                           message: drawer.connection.map { "“\($0.name)” isn’t connected. Once it is, commands typed here run on it." }
                               ?? "Connect to a Redis server to type commands here.")
        }
    }
}

/// A command line: the output above, and the prompt with the line being typed at the bottom, with Clear and Stop.
private struct RedisCLIConsole: View {
    let session: RedisCLISession
    let drawer: RedisDrawerModel

    var body: some View {
        VStack(spacing: 0) {
            RedisCLIOutput(session: session) { link in
                switch link {
                case .profiler: drawer.show(.profiler)
                case .pubSub: drawer.workspace?.openPubSub(in: session.connection)
                }
            }
            .overlay(alignment: .topTrailing) {
                HStack(spacing: 2) {
                    if session.isRunning {
                        ProgressView().controlSize(.mini).padding(.trailing, 2)
                        IconButton(symbol: "stop.fill", help: "Stop the running command (⌃C)", size: 22, iconSize: 10, tint: Theme.danger) { session.cancel() }
                    }
                    IconButton(symbol: "trash", help: "Clear the output (⌘K)", size: 22, iconSize: 11) { session.clear() }
                }
                .padding(4)
            }
            Rectangle().fill(Theme.divider).frame(height: 1)
            HStack(spacing: 0) {
                Text(session.prompt)
                    .font(.code(12, .semibold))
                    .foregroundStyle(Theme.accentText)
                    .lineLimit(1)
                    .fixedSize()
                    .accessibilityHidden(true)
                RedisCLIInput(session: session, drawer: drawer)
            }
            .padding(.leading, 8)
            .frame(height: 28)
        }
        .background(Theme.surface)
    }
}

/// The output: echoed commands in the secondary color, replies, errors in red, and notices with a place to go.
private struct RedisCLIOutput: NSViewRepresentable {
    let session: RedisCLISession
    let open: (RedisCLISession.Line.Link) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(open: open) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.clipsToBounds = true
        if let textView = scroll.documentView as? NSTextView {
            textView.isEditable = false
            textView.isSelectable = true
            textView.isRichText = true
            textView.drawsBackground = false
            textView.textContainerInset = NSSize(width: 6, height: 6)
            textView.delegate = context.coordinator
            textView.setAccessibilityLabel("CLI output")
            textView.linkTextAttributes = [.foregroundColor: Theme.accentTextNS, .underlineStyle: NSUnderlineStyle.single.rawValue,
                                           .cursor: NSCursor.pointingHand]
            context.coordinator.textView = textView
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.open = open
        context.coordinator.render(session.lines, generation: session.generation)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        weak var textView: NSTextView?
        var open: (RedisCLISession.Line.Link) -> Void
        private var shownGeneration = -1
        private var shownLastID = -1

        init(open: @escaping (RedisCLISession.Line.Link) -> Void) {
            self.open = open
        }

        /// Adds the lines it hasn't shown yet (or starts again after a clear), keeping the view at the bottom when it was.
        func render(_ lines: [RedisCLISession.Line], generation: Int) {
            guard let textView, let storage = textView.textStorage else { return }
            let atBottom = (textView.enclosingScrollView.map { $0.documentVisibleRect.maxY >= textView.bounds.maxY - 4 }) ?? true
            if generation != shownGeneration {
                storage.setAttributedString(NSAttributedString())
                shownGeneration = generation
                shownLastID = -1
            }
            let fresh = lines.filter { $0.id > shownLastID }
            guard !fresh.isEmpty else { return }
            storage.beginEditing()
            for line in fresh {
                storage.append(Self.attributed(line, first: storage.length == 0))
            }
            storage.endEditing()
            shownLastID = fresh.last?.id ?? shownLastID
            if atBottom { textView.scrollToEndOfDocument(nil) }
        }

        static func attributed(_ line: RedisCLISession.Line, first: Bool) -> NSAttributedString {
            let font = Theme.codeFont(12)
            var attributes: [NSAttributedString.Key: Any] = [.font: font]
            switch line.kind {
            case .echo: attributes[.foregroundColor] = Theme.textSecondaryNS
            case .reply: attributes[.foregroundColor] = Theme.textPrimaryNS
            case .error: attributes[.foregroundColor] = Theme.dangerNS
            case .notice:
                attributes[.foregroundColor] = Theme.textSecondaryNS
                attributes[.font] = NSFont.systemFont(ofSize: 11.5)
                if let link = line.link { attributes[.link] = URL(string: "puggledb-cli:" + link.rawValue) }
            }
            return NSAttributedString(string: (first ? "" : "\n") + line.text, attributes: attributes)
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL, url.scheme == "puggledb-cli", let target = RedisCLISession.Line.Link(rawValue: url.absoluteString.replacingOccurrences(of: "puggledb-cli:", with: "")) else {
                return false
            }
            open(target)
            return true
        }
    }
}

/// The line being typed: Return runs it, ↑ and ↓ walk the history, Tab cycles through command names, the arguments
/// still to type show in gray after the caret, ⌘K clears the output and ⌃C stops a running command.
private struct RedisCLIInput: NSViewRepresentable {
    let session: RedisCLISession
    let drawer: RedisDrawerModel

    func makeNSView(context: Context) -> RedisCLIInputTextView {
        let textView = RedisCLIInputTextView()
        textView.session = session
        textView.drawer = drawer
        textView.font = Theme.codeFont(12)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.drawsBackground = false
        textView.insertionPointColor = Theme.accentNS
        textView.textContainerInset = NSSize(width: 2, height: 6)
        textView.textContainer?.maximumNumberOfLines = 1
        textView.textContainer?.lineBreakMode = .byClipping
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = false
        textView.setAccessibilityLabel("Command")
        textView.setAccessibilityHelp("Type a command and press Return. Up and down arrows walk the history; Tab completes command names.")
        return textView
    }

    func updateNSView(_ textView: RedisCLIInputTextView, context: Context) {
        textView.session = session
        textView.drawer = drawer
    }
}

/// The CLI's input line (see `RedisCLIInput`).
final class RedisCLIInputTextView: NSTextView, RedisCommandTarget {
    weak var session: RedisCLISession?
    weak var drawer: RedisDrawerModel?
    /// Tab's choices and where it's at, until something else is typed.
    private var tabChoices: (names: [String], index: Int)?
    /// The gray text after the caret: the arguments still to type.
    private var hint: String?
    /// The hint's color: the quietest text's, which reads at 4.5:1 or more.
    static let hintColor = Theme.textTertiaryNS

    private var catalog: RedisCommandCatalog? { session.flatMap { RedisCommandKnowledge.shared.catalog(for: $0.connection) } }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { drawer?.commandHelper.target = self }
        return became
    }

    override func insertNewline(_ sender: Any?) {
        guard let session else { return }
        let line = string
        if session.isRunning {
            NSSound.beep()
            return
        }
        session.submit(line, over: window)
        setLine("")
    }

    override func insertTab(_ sender: Any?) { cycle(by: 1) }
    override func insertBacktab(_ sender: Any?) { cycle(by: -1) }

    override func moveUp(_ sender: Any?) {
        guard let older = session?.olderLine(typing: string) else { return NSSound.beep() }
        setLine(older)
    }

    override func moveDown(_ sender: Any?) {
        guard let newer = session?.newerLine() else { return }
        setLine(newer)
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers == .control, event.charactersIgnoringModifiers == "c" {
            session?.cancel()
            return
        }
        if modifiers == .command, event.charactersIgnoringModifiers == "k" {
            session?.clear()
            return
        }
        super.keyDown(with: event)
    }

    /// ⌘K belongs to the CLI while its line has the keyboard (the menu bar's ⌘K is another kind of window's).
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if window?.firstResponder === self, modifiers == .command, event.charactersIgnoringModifiers == "k" {
            session?.clear()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func didChangeText() {
        super.didChangeText()
        tabChoices = nil
        session?.resetHistoryWalk()
        update()
    }

    override func setSelectedRange(_ charRange: NSRange, affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool) {
        super.setSelectedRange(charRange, affinity: affinity, stillSelecting: stillSelectingFlag)
        needsDisplay = true
    }

    /// Replaces the line (from the history, or Tab), caret at the end.
    func setLine(_ text: String) {
        string = text
        setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        update()
    }

    /// The hint and the Command Helper follow the line.
    private func update() {
        guard let catalog else {
            hint = nil
            needsDisplay = true
            return
        }
        hint = RedisCLI.hint(for: string, catalog: catalog)
        if let help = RedisCompletion.signatureHelp(in: string, cursor: (string as NSString).length, catalog: catalog) {
            drawer?.commandHelper.follow(help.command)
        }
        needsDisplay = true
    }

    private func cycle(by step: Int) {
        guard let catalog else { return NSSound.beep() }
        if tabChoices == nil {
            let names = RedisCLI.tabCompletions(for: string, catalog: catalog)
            guard names.count > 1 else { return NSSound.beep() }
            tabChoices = (names, 0)
        }
        guard var choices = tabChoices else { return }
        choices.index = (choices.index + step + choices.names.count) % choices.names.count
        let text = choices.names[choices.index]
        string = text
        setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        tabChoices = choices
        session?.resetHistoryWalk()
        hint = RedisCLI.hint(for: text, catalog: catalog)
        needsDisplay = true
    }

    /// The Command Helper's Insert: the command takes the line, its first placeholder selected.
    func insert(_ template: RedisCommandDoc.Template) {
        window?.makeFirstResponder(self)
        string = template.text
        if let first = template.placeholders.first {
            setSelectedRange(first.range)
        } else {
            setSelectedRange(NSRange(location: (template.text as NSString).length, length: 0))
        }
        update()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let hint, !hint.isEmpty, selectedRange().location == (string as NSString).length, let layoutManager, let textContainer else { return }
        let used = layoutManager.usedRect(for: textContainer)
        let origin = NSPoint(x: textContainerOrigin.x + (string.isEmpty ? 0 : used.maxX), y: textContainerOrigin.y)
        (hint as NSString).draw(at: origin, withAttributes: [.font: font ?? Theme.codeFont(12), .foregroundColor: Self.hintColor])
    }
}
