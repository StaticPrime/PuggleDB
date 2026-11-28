import AppKit
import PuggleDBKit
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var app: AppModel!
    private(set) var windowController: MainWindowController?

    func applicationWillFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: ["NSFullScreenMenuItemEverywhere": false])
        app = makeAppModel()
        NSApp.mainMenu = MenuBuilder.makeMainMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "DBDark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if UserDefaults.standard.bool(forKey: "DBLight") { NSApp.appearance = NSAppearance(named: .aqua) }
        #endif
        // The splash screen and the update check come first; the window waits for them (see UpdateController), so an
        // update that restarts PuggleDB as it opens doesn't cut anything off as it starts.
        let updates = UpdateController.shared
        updates.onLaunch = { [weak self] in self?.finishOpening() }
        updates.onHandoff = { [weak self] handoff in
            if let handoff = LaunchHandoff(handoff) { self?.perform(handoff) }
        }
        updates.settleBeforeRestart = { [weak self] ready in
            self?.app.disconnectAll()
            ready(true)
        }
        updates.start()
        stopOpeningAtLogin()
    }

    /// PuggleDB never opens by itself when you log in: if it was ever added to the apps that open at login, it's taken
    /// back out. (Sample runs leave the Mac's login items alone.)
    private func stopOpeningAtLogin() {
        #if DEBUG
        if DebugLaunchOptions.usesSampleData { return }
        #endif
        Task.detached(priority: .utility) {
            let service = SMAppService.mainApp
            guard service.status == .enabled || service.status == .requiresApproval else { return }
            try? await service.unregister()
        }
    }

    /// What opening PuggleDB does once the splash screen is gone: the window opens, with the Connection Manager in
    /// front of it when nothing is connected yet.
    private func finishOpening() {
        showMainWindow(nil)
        #if DEBUG
        DebugLaunchOptions.runIfRequested(self)
        SelfTest.runIfRequested(self)
        if DebugLaunchOptions.isAutomated { return }
        #endif
        if app.settings.showsConnectionManagerAtLaunch {
            windowController?.showConnectionManager(nil)
        }
        // Scheduled tasks run while PuggleDB is open; one missed while it was closed runs now.
        app.tasks.startScheduler()
    }

    /// The saved connections with the real servers and keychain, or (in debug runs that ask for them) the sample
    /// connections and the in-memory sample server.
    private func makeAppModel() -> AppModel {
        #if DEBUG
        if DebugLaunchOptions.usesSampleData { return DebugLaunchOptions.makeSampleAppModel() }
        #endif
        return AppModel(store: ConnectionLibraryStore(fileURL: ConnectionLibraryStore.defaultFileURL()),
                        secrets: KeychainSecretStore(service: "com.pugglesoft.PuggleDB.connections"),
                        connector: AppModel.liveConnector(),
                        defaults: .standard,
                        queries: .onDisk(),
                        tasks: .onDisk())
    }

    // MARK: Windows

    @objc func showMainWindow(_ sender: Any?) {
        // Not while PuggleDB is still opening (or updating as it opens): the window opens once it has.
        guard UpdateController.shared.hasLaunched else { return }
        if windowController == nil {
            windowController = MainWindowController(app: app)
            windowController?.window?.center()
            windowController?.window?.setFrameAutosaveName("PuggleDBMainWindow")
        }
        windowController?.showWindow(nil)
        windowController?.window?.makeKeyAndOrderFront(nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow(nil) }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Never while macOS's installer is changing PuggleDB (see UpdateController).
        if UpdateController.shared.isInstalling { return .terminateCancel }
        #if DEBUG
        if DebugLaunchOptions.isAutomated { return .terminateNow }
        #endif
        let running = app.operations.running
        guard !running.isEmpty else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = running.count == 1 ? "“\(running[0].title)” is still running." : "\(running.count) operations are still running."
        alert.informativeText = "Quitting stops them where they are: an import or copy keeps what it has written so far, and an export leaves no file."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        app.disconnectAll()
    }

    // MARK: Links

    /// `mongodb://` and `mongodb+srv://` links from other apps open a new connection with those settings, once
    /// PuggleDB has opened (in the new version, should PuggleDB restart to finish updating first).
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where ["mongodb", "mongodb+srv"].contains(url.scheme?.lowercased() ?? "") {
            let handoff = LaunchHandoff.connectionString(url.absoluteString)
            UpdateController.shared.whenLaunched(handoff: handoff.encoded) { [weak self] in self?.perform(handoff) }
        }
    }

    /// Opens what a link asked for, here or in the copy before this one, which handed it over.
    private func perform(_ handoff: LaunchHandoff) {
        switch handoff {
        case let .connectionString(text):
            showMainWindow(nil)
            windowController?.newConnection(fromConnectionString: text)
        }
    }

    @objc func showAboutWindow(_ sender: Any?) { AboutWindowController.show() }

    @objc func showSettings(_ sender: Any?) { SettingsWindowController.show(app) }
}

/// Something PuggleDB was asked to open as it started, kept for the new version should PuggleDB restart to finish
/// updating first (see UpdateController): a connection string to make a connection from.
enum LaunchHandoff: Codable {
    case connectionString(String)

    var encoded: String { (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "" }

    init?(_ encoded: String) {
        guard let handoff = try? JSONDecoder().decode(LaunchHandoff.self, from: Data(encoded.utf8)) else { return nil }
        self = handoff
    }
}
