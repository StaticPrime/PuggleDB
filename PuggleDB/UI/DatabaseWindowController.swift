import AppKit
import PuggleDBKit

/// A window for one kind of database: its connections in the sidebar, their tabs beside it, under a unified toolbar.
/// Each window has connections and tabs of its own; `AppModel` keeps the open ones (`AppModel.windows`) and decides
/// which one a new connection goes to (see `WindowRouting`). MongoDB's is `MainWindowController`, PostgreSQL's
/// `PostgresWindowController`, Redis's `RedisWindowController`, SQL Server's (Azure SQL Database's too)
/// `SQLServerWindowController` and MySQL's (Amazon Aurora MySQL's too) `MySQLWindowController`, both
/// `RelationalWindowController`s.
///
/// Menu commands reach the key window's controller through the responder chain: the ones every kind has (the
/// Connection Manager, New Connection, Operations, Tasks, Saved Queries…) are here, the rest in each kind's controller,
/// so a command one kind doesn't have is disabled in the other's windows.
class DatabaseWindowController: NSWindowController, NSWindowDelegate {
    let app: AppModel
    /// The kind of database the window shows.
    let kind: DatabaseKind
    let split = NSSplitViewController()
    /// The toolbar's Operations button, which shows the background jobs' popover.
    private(set) var operationsItem: OperationsToolbarItem?
    /// Its connections' jobs were asked to stop so it could close: it closes without asking again.
    private var closesOnceStopped = false

    init(app: AppModel, kind: DatabaseKind) {
        self.app = app
        self.kind = kind
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "PuggleDB"
        window.minSize = NSSize(width: 900, height: 560)
        window.isRestorable = false
        window.tabbingMode = .disallowed
        // Closing a window ends it (its controller is let go of): AppKit mustn't release it a second time.
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Lays the window out: the sidebar and the content side by side (with an inspector on the right when one is given,
    /// as a Redis window has), under a toolbar whose items `toolbarDelegate` makes. The sidebar is as wide as it was
    /// last; the first time, `initialSidebarWidth` when it's given. The inspector shows as it did last.
    func install(sidebar: NSViewController, content: NSViewController, inspector: NSSplitViewItem? = nil, splitAutosaveName: String,
                 toolbarIdentifier: String, toolbarDelegate: any NSToolbarDelegate, initialSidebarWidth: CGFloat? = nil) {
        guard let window else { return }
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 200
        sidebarItem.maximumThickness = 420
        sidebarItem.preferredThicknessFraction = 0.21
        sidebarItem.canCollapse = true
        split.addSplitViewItem(sidebarItem)
        let contentItem = NSSplitViewItem(viewController: content)
        contentItem.minimumThickness = 600
        split.addSplitViewItem(contentItem)
        if let inspector { split.addSplitViewItem(inspector) }
        split.splitView.autosaveName = splitAutosaveName
        window.contentViewController = split
        window.setContentSize(NSSize(width: 1280, height: 820))
        if let initialSidebarWidth, UserDefaults.standard.object(forKey: "NSSplitView Subview Frames " + splitAutosaveName) == nil {
            split.splitView.layoutSubtreeIfNeeded()
            split.splitView.setPosition(initialSidebarWidth, ofDividerAt: 0)
        }

        let toolbar = NSToolbar(identifier: toolbarIdentifier)
        toolbar.delegate = toolbarDelegate
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = true
        window.toolbar = toolbar
        window.toolbarStyle = .unified
    }

    /// The Operations button for the toolbar. A job that starts shows its popover in the frontmost window only. It's
    /// among the last to go to the » menu when the window runs short of room, as the jobs running show there.
    func makeOperationsItem(_ identifier: NSToolbarItem.Identifier, willBeInserted: Bool) -> NSToolbarItem {
        let item = OperationsToolbarItem(identifier: identifier, model: app.operations)
        item.visibilityPriority = .high
        item.revealsHere = { [weak self] in self.map { $0.app.frontmostWindow === $0 } ?? false }
        if willBeInserted { operationsItem = item }
        return item
    }

    /// The name the first window of each kind keeps its frame under: "PuggleDBMainWindow" for MongoDB, as it always
    /// was, "PuggleDBPostgresWindow" for PostgreSQL, "PuggleDBRedisWindow" for Redis, "PuggleDBSQLServerWindow" for
    /// SQL Server (and Azure SQL Database), "PuggleDBMySQLWindow" for MySQL (and Amazon Aurora MySQL),
    /// "PuggleDBSQLiteWindow" for SQLite, "PuggleDBSnowflakeWindow" for Snowflake and "PuggleDBRedshiftWindow" for Amazon
    /// Redshift. The others cascade from the window they came from.
    static func frameAutosaveName(for kind: DatabaseKind) -> String {
        switch kind {
        case .postgreSQL: "PuggleDBPostgresWindow"
        case .redis: "PuggleDBRedisWindow"
        case .sqlServer, .azureSQL: "PuggleDBSQLServerWindow"
        case .mySQL, .auroraMySQL, .mariaDB: "PuggleDBMySQLWindow"
        case .sqlite: "PuggleDBSQLiteWindow"
        case .snowflake: "PuggleDBSnowflakeWindow"
        case .redshift: "PuggleDBRedshiftWindow"
        case .dynamoDB: "PuggleDBDynamoDBWindow"
        case .mongoDB: "PuggleDBMainWindow"
        }
    }

    /// The database window in front, for sheets that belong to no window in particular (an SSH server's key to trust,
    /// a job's report).
    static var frontmost: DatabaseWindowController? {
        (NSApp.delegate as? AppDelegate)?.app?.frontmostWindow
    }

    // MARK: What each kind tells the app (overridden)

    /// Whether the window has any connection at all: open, connecting or failed.
    var hasConnections: Bool { false }

    /// Whether the connection is in this window (open, connecting or failed).
    func hasConnection(_ id: ConnectionProfile.ID) -> Bool { false }

    /// Connects to a saved connection here (it's of this window's kind), or selects it when it's here already.
    func open(_ saved: SavedConnection) {}

    /// Disconnects every connection, closing their tabs: the window is closing, or PuggleDB quitting.
    func disconnectAll() {}

    /// What Disconnect asks before one of the window's connections goes (open transactions, changes not submitted,
    /// running tools), which deleting the connection asks too: `disconnect` runs once they're answered, and not when one
    /// is cancelled. With nothing to ask it runs at once.
    func askBeforeDisconnecting(_ id: ConnectionProfile.ID, then disconnect: @escaping () -> Void) { disconnect() }

    /// Puts the window in front, out of the Dock if it was minimized.
    func bringForward() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        app.windowCameForward(self)
    }

    // MARK: Window

    /// The commands the menu bar hides while this window is in front, beyond those its kind has no use for: none here; a
    /// MySQL window hides Amazon Aurora's while none of its connections is Aurora.
    var hiddenMenuCommands: Set<Selector> { [] }

    func windowDidBecomeMain(_ notification: Notification) {
        app.windowCameForward(self)
        MenuBuilder.follow(kind, hiding: hiddenMenuCommands)
    }

    func windowWillClose(_ notification: Notification) {
        app.windowWillClose(self)
    }

    /// A kind of window's own questions before it closes: true to go on closing, false when it asked (it closes itself
    /// with `performClose` once answered, so the running jobs are asked about after). Nothing to ask here.
    func asksBeforeClosing(_ sender: NSWindow) -> Bool { true }

    /// A window whose connections have jobs running (an import, an export, a copy, a task using one of them) asks before
    /// it closes, as quitting does: closing disconnects them, so the jobs are stopped first, and the window closes once
    /// they have (or after a few seconds).
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if closesOnceStopped { return true }
        // A kind of window's own questions come first (a PostgreSQL window's unsubmitted changes and open transactions).
        guard asksBeforeClosing(sender) else { return false }
        let running = app.operations.running(on: hasConnection)
        guard !running.isEmpty else { return true }
        #if DEBUG
        if DebugLaunchOptions.isAutomated {
            stopThenClose(running)
            return false
        }
        #endif
        let alert = NSAlert()
        alert.messageText = running.count == 1 ? "“\(running[0].title)” is still running." : "\(running.count) operations are still running."
        alert.informativeText = "Closing the window stops them where they are: an import or copy keeps what it has written so far, and an export leaves no file."
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: sender) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.stopThenClose(running)
        }
        return false
    }

    /// Asks the jobs to stop, waits for them (a few seconds at most), then closes.
    private func stopThenClose(_ operations: [OperationsModel.Operation]) {
        for operation in operations { operation.stop() }
        Task { [weak self] in
            let deadline = Date().addingTimeInterval(8)
            while operations.contains(where: \.isRunning), Date() < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let self else { return }
            closesOnceStopped = true
            window?.performClose(nil)
        }
    }

    // MARK: Commands every window has

    @objc func showConnectionManager(_ sender: Any?) {
        ConnectionManager.show(app: app, over: window)
    }

    @objc func newConnection(_ sender: Any?) {
        ConnectionManager.show(app: app, over: window, startingWith: .newConnection)
    }

    /// A connection string from a link: the connection editor opens with its settings, ready to save.
    func newConnection(fromConnectionString text: String) {
        ConnectionManager.show(app: app, over: window, startingWith: .connectionString(text))
    }

    /// The Operations list: the toolbar button's popover, or a small window when the button isn't in the toolbar.
    @objc func showOperations(_ sender: Any?) {
        if let item = operationsItem, item.view?.window != nil, window?.toolbar?.isVisible == true {
            item.togglePopover()
        } else {
            OperationsWindow.show(app.operations)
        }
    }

    @objc func showTasks(_ sender: Any?) {
        TasksWindowController.show(app.tasks)
    }

    @objc func showSavedQueries(_ sender: Any?) {
        QueryManagerWindowController.show(app)
    }

    @objc func showKeyboardShortcuts(_ sender: Any?) {
        KeyboardShortcutsSheet.show(over: window)
    }

    // MARK: Asking

    /// Where an alert goes: over the window, or over the sheet in front of it (a sheet already on the window would keep
    /// a new one waiting until it closes).
    var presentingWindow: NSWindow? {
        var front = window
        while let sheet = front?.attachedSheet { front = sheet }
        return front
    }

    func alert(_ title: String, _ message: String?, style: NSAlert.Style = .warning) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message ?? ""
        alert.alertStyle = style
        if let window = presentingWindow { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    /// Asks for one or more values in a sheet; `completion` gets them in order when the action button is clicked.
    func prompt(_ title: String, _ message: String, fields: [(String, String)], action: String,
                completion: @escaping ([String]) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        var textFields: [NSTextField] = []
        for (label, value) in fields {
            let caption = NSTextField(labelWithString: label + ":")
            caption.font = .systemFont(ofSize: 11)
            let field = NSTextField(string: value)
            field.placeholderString = label
            field.font = label == "Pipeline" ? Theme.codeFont(12) : .systemFont(ofSize: 13)
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: 300).isActive = true
            stack.addArrangedSubview(caption)
            stack.addArrangedSubview(field)
            textFields.append(field)
        }
        stack.frame = NSRect(x: 0, y: 0, width: 300, height: CGFloat(fields.count) * 46)
        alert.accessoryView = stack
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = textFields.first
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            if response == .alertFirstButtonReturn { completion(textFields.map(\.stringValue)) }
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
    }

    /// Asks before something that can't be undone: the action button only works once the name is typed. `otherwise`
    /// runs when it isn't done: cancelled, or the name typed wrong.
    func confirmByTyping(title: String, message: String, name: String, action: String, perform: @escaping () -> Void,
                         otherwise: (() -> Void)? = nil) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .critical
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = name
        alert.accessoryView = field
        let button = alert.addButton(withTitle: action)
        button.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else {
                otherwise?()
                return
            }
            guard field.stringValue == name else {
                self?.alert("Nothing was changed.", "The name typed wasn’t “\(name)”.", style: .informational)
                otherwise?()
                return
            }
            perform()
        }
        if let window = presentingWindow { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
    }
}
