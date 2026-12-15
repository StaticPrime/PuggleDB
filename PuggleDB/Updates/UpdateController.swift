import AppKit
import CryptoKit
import os
import PuggleUpdate

/// Keeps PuggleDB up to date.
///
/// As PuggleDB opens it shows its splash screen while it asks GitHub whether there's a newer version (a copy from the
/// App Store asks the App Store instead), giving up after five seconds. With Automatic Updates on (the default), a newer
/// version is downloaded and installed straight away, with its progress in the splash screen's place, and the new
/// version opens in place of this one. With it off, or for a copy from the App Store (which installs its own updates),
/// a banner at the top of the main window says there's a newer version, and installs it when clicked.
///
/// What opening PuggleDB does (`onLaunch`: the main window and the Connection Manager) waits until then, and so do
/// connection links that ask PuggleDB to open something while it's still opening (`whenLaunched`), which are handed to
/// the new version if PuggleDB restarts to finish updating first.
final class UpdateController {
    static let shared = UpdateController()

    /// The setting, on by default.
    static let automaticUpdatesKey = "AutomaticUpdates"
    /// A version whose installation the person stopped, or that failed to install: it isn't installed again by itself.
    private static let declinedKey = "UpdateDeclinedVersion"
    /// What the old copy asked the new one to open after restarting to finish updating.
    private static let handoffsKey = "UpdateHandoffs"
    /// How long the splash screen stays up, at least, so it never just flickers.
    private static let minimumSplash: TimeInterval = 0.8

    /// What this copy can do about updates.
    enum Capability {
        /// It downloads and installs its own updates, described by the release's `update.json` at `manifest`.
        case updatesItself(manifest: URL, trustedHosts: Set<String>)
        /// It came from the App Store, which updates it.
        case appStore(bundleIdentifier: String)
        /// It doesn't update itself, for this reason.
        case none(String)
    }

    let capability: Capability
    /// The banner the main window shows when there's a newer version.
    let banner = UpdateBanner()
    /// Where the setting and what updating remembers between launches are kept: PuggleDB's own settings, or in sample runs
    /// the sample data's (a debug build shares the installed copy's settings, which a sample run must never change).
    let defaults: UserDefaults

    /// What opening PuggleDB does once the splash screen is gone: its window and the Connection Manager. It runs before
    /// anything that waited for PuggleDB to open. Set by the app.
    var onLaunch: (() -> Void)?
    /// Performs something a previous copy handed over (see `whenLaunched`), once this one has opened. Set by the app.
    var onHandoff: ((String) -> Void)?
    /// Gets PuggleDB ready to quit for the new version it has just installed, then says whether it can go ahead. Set by the
    /// app.
    var settleBeforeRestart: ((@escaping @MainActor (Bool) -> Void) -> Void)?

    var automaticUpdates: Bool {
        get { defaults.bool(forKey: Self.automaticUpdatesKey) }
        set { defaults.set(newValue, forKey: Self.automaticUpdatesKey) }
    }

    /// True while macOS's installer may be changing the app: the app mustn't quit then.
    private(set) var isInstalling = false
    /// PuggleDB has finished opening: the splash screen is gone and what waited for it has happened.
    private(set) var hasLaunched = false

    private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.pugglesoft", category: "Updates")
    private let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? ProcessInfo.processInfo.processName
    private let currentVersion = AppVersion(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") ?? AppVersion("0")!
    private var startedAt = Date()
    private var isFinishingLaunch = false
    private var waitsForCheck = false
    private var waiting: [() -> Void] = []
    private var waitingHandoffs: [String] = []
    /// What the copy before this one handed over, done once this one has opened its window.
    private var inheritedHandoffs: [String] = []
    private var window: UpdateWindowController?
    private var download: PackageDownload?
    private var connection: NSXPCConnection?
    private var installReplied = false
    private var updating: (update: AvailableUpdate, automatic: Bool)?
    /// A check is on its way to GitHub (or the App Store).
    private var isChecking = false
    /// PuggleDB ▸ Check for Updates… is waiting for the check's answer, which it tells.
    private var tellsWhenChecked = false
    /// The window that was in front when Check for Updates… was chosen, where its answer shows.
    private weak var requestWindow: NSWindow?

    private init() {
        capability = Self.findCapability()
        #if DEBUG
        defaults = DebugLaunchOptions.usesSampleData ? DebugLaunchOptions.sampleDefaults : .standard
        #else
        defaults = .standard
        #endif
    }

    // MARK: Opening

    /// Called once PuggleDB has finished launching, before it opens any windows.
    func start() {
        defaults.register(defaults: [Self.automaticUpdatesKey: true])
        startedAt = Date()
        removeOldDownloads()
        if let handoffs = defaults.stringArray(forKey: Self.handoffsKey) {
            defaults.removeObject(forKey: Self.handoffsKey)
            // Done once this copy has opened its window; kept as handoffs, should this copy restart to finish updating too.
            inheritedHandoffs = handoffs
            waitingHandoffs += handoffs
        }
        #if DEBUG
        if let demo = UserDefaults.standard.string(forKey: "UpdateDemo") {
            startDemo(demo)
            return
        }
        #endif
        let showsSplash = Self.showsSplash
        if showsSplash { showSplash() }
        switch capability {
        case let .updatesItself(manifest, trustedHosts):
            waitsForCheck = showsSplash && UpdatePolicy.waitsForCheck(updatesItself: true, automatic: automaticUpdates)
            checkGitHub(manifest, trustedHosts: trustedHosts)
            if waitsForCheck {
                DispatchQueue.main.asyncAfter(deadline: .now() + UpdatePolicy.checkTimeout + 0.2) { [weak self] in
                    guard let self, waitsForCheck, updating == nil else { return }
                    log.info("No answer from GitHub in time: opening without it")
                    finishLaunch()
                }
            } else {
                finishLaunch()
            }
        case let .appStore(bundleIdentifier):
            checkAppStore(bundleIdentifier)
            finishLaunch()
        case let .none(reason):
            log.info("\(reason, privacy: .public)")
            finishLaunch()
        }
    }

    /// Runs `action` once PuggleDB has finished opening: at once if it has, otherwise after the splash screen (and after
    /// `onLaunch`). Should PuggleDB restart to finish updating first, `handoff` (if any) is given to the new copy's
    /// `onHandoff` instead.
    func whenLaunched(handoff: String? = nil, _ action: @escaping () -> Void) {
        if hasLaunched {
            action()
            return
        }
        waiting.append(action)
        if let handoff { waitingHandoffs.append(handoff) }
    }

    /// Takes the splash screen away (once it's been up long enough) and lets PuggleDB open.
    private func finishLaunch() {
        guard !hasLaunched, !isFinishingLaunch else { return }
        isFinishingLaunch = true
        waitsForCheck = false
        let remaining = Self.minimumSplash - Date().timeIntervalSince(startedAt)
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, window == nil ? 0 : remaining)) { [weak self] in
            guard let self else { return }
            if let window, updating == nil {
                self.window = nil
                window.fadeOut { [self] in open() }
            } else {
                open()
            }
        }
    }

    /// PuggleDB has opened: `onLaunch` (its window), then what waited for it in the order it came, then what the copy before
    /// this one handed over.
    private func open() {
        hasLaunched = true
        isFinishingLaunch = false
        let actions = waiting
        let inherited = inheritedHandoffs
        waiting = []
        waitingHandoffs = []
        inheritedHandoffs = []
        onLaunch?()
        actions.forEach { $0() }
        inherited.forEach { onHandoff?($0) }
    }

    private static var showsSplash: Bool {
        // Launch arguments, which every set of settings sees.
        let arguments = UserDefaults.standard
        if arguments.object(forKey: "ShowsSplash") != nil, !arguments.bool(forKey: "ShowsSplash") { return false }
        #if DEBUG
        // Automated runs (the self-tests, snapshots) open straight away. The sample data on its own still shows it.
        if DebugLaunchOptions.isAutomated { return false }
        #endif
        return true
    }

    private func showSplash() {
        let window = UpdateWindowController()
        self.window = window
        window.present()
    }

    // MARK: Checking

    private static func findCapability() -> Capability {
        let bundle = Bundle.main
        #if DEBUG
        let defaults = UserDefaults.standard
        if let identifier = defaults.string(forKey: "UpdateAppStoreBundleID") { return .appStore(bundleIdentifier: identifier) }
        if let feed = defaults.string(forKey: "UpdateFeedURL").flatMap(URL.init(string:)), let host = feed.host() {
            return .updatesItself(manifest: feed, trustedHosts: [host.lowercased(), "github.com"])
        }
        #endif
        if let receipt = bundle.appStoreReceiptURL, FileManager.default.fileExists(atPath: receipt.path) {
            return .appStore(bundleIdentifier: bundle.bundleIdentifier ?? "")
        }
        #if DEBUG
        return .none("Copies built for debugging don’t update themselves.")
        #else
        guard CodeSigning.teamID != nil else { return .none("This copy wasn’t signed by its developer, so it doesn’t update itself.") }
        guard let feed = (bundle.object(forInfoDictionaryKey: "PuggleUpdateURL") as? String).flatMap(URL.init(string:)) else {
            return .none("This copy doesn’t know where its updates come from.")
        }
        return .updatesItself(manifest: feed, trustedHosts: ["github.com"])
        #endif
    }

    /// A session that gives up after the check's five seconds, keeping nothing (no cache, no cookies).
    private lazy var checkSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = UpdatePolicy.checkTimeout
        configuration.timeoutIntervalForResource = UpdatePolicy.checkTimeout
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    private func checkGitHub(_ manifest: URL, trustedHosts: Set<String>) {
        let current = currentVersion
        let log = log
        isChecking = true
        checkSession.dataTask(with: manifest) { @Sendable [weak self] data, response, error in
            var update: AvailableUpdate?
            var answered = false
            let status = (response as? HTTPURLResponse)?.statusCode
            if let data, status == 200 {
                do {
                    update = try UpdateManifest.decode(data).update(over: current, trustedHosts: trustedHosts)
                    answered = true
                } catch {
                    log.error("Update information unusable: \(String(describing: error), privacy: .public)")
                }
            } else {
                log.info("No update information (\(error?.localizedDescription ?? "HTTP \(status ?? 0)", privacy: .public))")
            }
            DispatchQueue.main.async { self?.checked(update, answered: answered) }
        }.resume()
    }

    private func checkAppStore(_ bundleIdentifier: String) {
        let url = AppStoreLookup.url(bundleIdentifier: bundleIdentifier, country: Locale.current.region?.identifier)
        let current = currentVersion
        isChecking = true
        checkSession.dataTask(with: url) { @Sendable [weak self] data, response, _ in
            let release = (response as? HTTPURLResponse)?.statusCode == 200 ? data.flatMap { try? AppStoreLookup.parse($0) } : nil
            let update = AppStoreLookup.update(from: release, over: current)
            DispatchQueue.main.async { self?.checked(update, answered: release != nil) }
        }.resume()
    }

    private func checked(_ update: AvailableUpdate?, answered: Bool) {
        isChecking = false
        if let update { log.info("Version \(update.version.description, privacy: .public) is available") }
        if tellsWhenChecked {
            tellsWhenChecked = false
            if let update {
                banner.show(update)
                offer(update)
            } else if answered {
                tell("\(appName) is up to date", "You have the newest version, \(currentVersion).")
            } else {
                let source = if case .appStore = capability { "The App Store" } else { "GitHub" }
                tell("\(appName) couldn’t check for a new version", "\(source) didn’t answer just now. Try again in a little while.")
            }
            return
        }
        let declined = defaults.string(forKey: Self.declinedKey).flatMap(AppVersion.init)
        let action = UpdatePolicy.action(for: update, automatic: automaticUpdates, declined: declined)
        if action == .install, waitsForCheck, let update {
            waitsForCheck = false
            begin(update, automatic: true)
            return
        }
        // Too late to install it as PuggleDB opens (or not wanted now): the banner says it's there.
        if action != .none, let update { banner.show(update) }
        if waitsForCheck { finishLaunch() }
    }

    /// PuggleDB ▸ Check for Updates…: asks GitHub (or the App Store) now. A newer version shows in the banner, and
    /// PuggleDB asks whether to install it; otherwise it says PuggleDB is up to date, or that the check went
    /// unanswered. An update already underway is brought forward instead. What PuggleDB has to say shows on `window`.
    func checkForUpdates(in window: NSWindow?) {
        guard hasLaunched else { return }
        requestWindow = window
        if updating != nil {
            self.window?.present()
            return
        }
        if case let .none(reason) = capability {
            tell("\(appName) can’t check for updates", reason)
            return
        }
        tellsWhenChecked = true
        // A check on its way already (the one made as PuggleDB opened) answers this too.
        if isChecking { return }
        switch capability {
        case let .updatesItself(manifest, trustedHosts):
            checkGitHub(manifest, trustedHosts: trustedHosts)
        case let .appStore(bundleIdentifier):
            checkAppStore(bundleIdentifier)
        case .none:
            break
        }
    }

    /// Asks whether to install `update`, which Check for Updates… found: Update installs it as the banner's Click Here does.
    private func offer(_ update: AvailableUpdate) {
        log.info("Asking whether to install \(update.version.description, privacy: .public)")
        let alert = NSAlert()
        alert.messageText = "\(appName) \(update.version) is available"
        let how = if case .appStore = update.source { "The App Store installs it." } else { "macOS asks for your password to install it." }
        alert.informativeText = "You have \(appName) \(currentVersion). \(how)"
        alert.addButton(withTitle: "Update")
        let later = alert.addButton(withTitle: "Not Now")
        later.keyEquivalent = "\u{1b}"
        let answer = { [weak self] (response: NSApplication.ModalResponse) in
            guard response == .alertFirstButtonReturn, let self, self.updating == nil else { return }
            installFromBanner()
        }
        if let window = requestWindow, window.isVisible {
            alert.beginSheetModal(for: window, completionHandler: answer)
        } else {
            NSApp.activate()
            answer(alert.runModal())
        }
    }

    /// Says what Check for Updates… found: on the window that was in front, or by itself.
    private func tell(_ title: String, _ text: String) {
        log.info("\(title, privacy: .public): \(text, privacy: .public)")
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        if let window = requestWindow, window.isVisible {
            alert.beginSheetModal(for: window)
        } else {
            NSApp.activate()
            alert.runModal()
        }
    }

    // MARK: Updating

    /// The banner's Click Here: installs the newer version, or opens its page in the App Store.
    func installFromBanner() {
        guard let update = banner.update, updating == nil else { return }
        switch update.source {
        case let .appStore(page):
            NSWorkspace.shared.open(page)
        case .github:
            begin(update, automatic: false)
        }
    }

    private func begin(_ update: AvailableUpdate, automatic: Bool) {
        guard case let .github(package, size, sha256) = update.source else { return }
        log.info("Updating to \(update.version.description, privacy: .public)")
        updating = (update, automatic)
        banner.isBusy = true
        let window = window ?? UpdateWindowController()
        self.window = window
        window.model.version = update.version.description
        window.model.total = size
        window.model.received = 0
        window.model.stage = .downloading
        window.model.canCancel = true
        window.model.onCancel = { [weak self] in self?.cancel() }
        window.present()

        let destination = Self.downloadsFolder.appendingPathComponent("\(update.version).pkg")
        // Only this version's download is worth keeping.
        for file in (try? FileManager.default.contentsOfDirectory(at: Self.downloadsFolder, includingPropertiesForKeys: nil)) ?? []
        where file.lastPathComponent != destination.lastPathComponent {
            try? FileManager.default.removeItem(at: file)
        }
        if PackageDownload.matches(destination, size: size, sha256: sha256) {
            window.model.received = size
            install(destination, update: update)
            return
        }
        download = PackageDownload(from: package, to: destination, size: size, sha256: sha256, progress: { [weak window] received in
            window?.model.received = received
        }, completion: { [weak self] result in
            guard let self, updating?.update == update else { return }
            download = nil
            switch result {
            case let .success(file):
                install(file, update: update)
            case let .failure(error):
                failed("\(appName) couldn’t download the update. \(error.localizedDescription)", decline: false)
            }
        })
        download?.start()
    }

    private func cancel() {
        guard let updating, !isInstalling else { return }
        log.info("Update to \(updating.update.version.description, privacy: .public) cancelled")
        download?.cancel()
        download = nil
        stopped(declining: updating.automatic)
    }

    private func install(_ file: URL, update: AvailableUpdate) {
        guard let window else { return }
        window.model.stage = .installing
        window.model.canCancel = false
        window.model.installStarted = false
        window.model.installFraction = 0
        isInstalling = true
        installReplied = false

        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: file)
        } catch {
            installFinished(nil, error: UpdateInstallError.unavailable.rawValue, message: "The downloaded update couldn’t be read.")
            return
        }
        let service = UpdateInstallerService.name(forApp: Bundle.main.bundleIdentifier ?? "")
        let connection = NSXPCConnection(serviceName: service)
        connection.remoteObjectInterface = UpdateInstallerService.installingInterface
        connection.exportedInterface = UpdateInstallerService.observingInterface
        connection.exportedObject = InstallObserver { [weak self] fraction, phase, started in
            DispatchQueue.main.async { self?.installProgressed(fraction, phase: phase, started: started) }
        }
        let lost: @Sendable () -> Void = { [weak self] in
            DispatchQueue.main.async {
                self?.installFinished(nil, error: UpdateInstallError.unavailable.rawValue, message: "The update installer stopped unexpectedly.")
            }
        }
        connection.interruptionHandler = lost
        connection.invalidationHandler = lost
        connection.resume()
        self.connection = connection
        let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable error in
            let message = error.localizedDescription
            DispatchQueue.main.async {
                self.installFinished(nil, error: UpdateInstallError.unavailable.rawValue, message: "The update installer couldn’t be reached. \(message)")
            }
        } as? UpdateInstalling
        guard let proxy else {
            installFinished(nil, error: UpdateInstallError.unavailable.rawValue, message: "The update installer couldn’t be reached.")
            return
        }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "UpdateDryRun") {
            proxy.verifyPackage(handle, appName: appName) { @Sendable error, message in
                DispatchQueue.main.async { self.dryRunVerified(error: error, message: message) }
            }
            return
        }
        #endif
        let prompt = "\(appName) is updating to version \(update.version). Enter an administrator’s password to install it."
        proxy.installPackage(handle, version: update.version.description, appName: appName, prompt: prompt) { @Sendable installed, error, message in
            DispatchQueue.main.async { self.installFinished(installed, error: error, message: message) }
        }
    }

    private func installProgressed(_ fraction: Double, phase: String, started: Bool) {
        guard isInstalling, let window else { return }
        window.model.installStarted = started
        window.model.installFraction = max(window.model.installFraction, fraction)
        if !phase.isEmpty { window.model.phase = phase }
    }

    private func installFinished(_ installed: String?, error: Int, message: String?) {
        guard isInstalling, !installReplied, let updating else { return }
        installReplied = true
        isInstalling = false
        connection?.invalidationHandler = nil
        connection?.interruptionHandler = nil
        connection?.invalidate()
        connection = nil
        let code = UpdateInstallError(rawValue: error) ?? .failed
        if code == .none, let installed {
            log.info("Installed \(updating.update.version.description, privacy: .public) at \(installed, privacy: .public)")
            try? FileManager.default.removeItem(at: Self.downloadsFolder)
            restart(into: URL(fileURLWithPath: installed), version: updating.update.version)
        } else if code == .cancelled {
            log.info("Administrator’s password not given: update not installed")
            stopped(declining: updating.automatic)
        } else {
            log.error("Update not installed: \(message ?? "no reason given", privacy: .public)")
            failed(message ?? "The update couldn’t be installed.", decline: true)
        }
    }

    /// The update didn't go ahead: PuggleDB carries on as it is, and the banner offers the update again.
    private func stopped(declining: Bool) {
        guard let updating else { return }
        if declining { defaults.set(updating.update.version.description, forKey: Self.declinedKey) }
        self.updating = nil
        banner.isBusy = false
        banner.show(updating.update)
        if let window {
            self.window = nil
            window.fadeOut {}
        }
        finishLaunch()
    }

    private func failed(_ message: String, decline: Bool) {
        let alert = NSAlert()
        alert.messageText = "\(appName) couldn’t be updated"
        alert.informativeText = message + (hasLaunched ? "" : " \(appName) opens as it is.")
        alert.addButton(withTitle: "OK")
        window?.window?.orderOut(nil)
        alert.runModal()
        stopped(declining: decline && updating?.automatic == true)
    }

    /// Opens the new version in place of this one, once PuggleDB is ready to quit (see `settleBeforeRestart`), handing it
    /// the connection links that were waiting to open.
    private func restart(into app: URL, version: AppVersion) {
        guard let window else { return }
        window.model.stage = .restarting
        let settle: (@escaping @MainActor (Bool) -> Void) -> Void = settleBeforeRestart ?? { ready in ready(true) }
        settle { [weak self] ready in
            guard let self else { return }
            guard ready else {
                // Something couldn't be finished first: the new version is installed, and opens next time.
                updating = nil
                banner.isBusy = false
                self.window = nil
                window.fadeOut {}
                let alert = NSAlert()
                alert.messageText = "\(appName) \(version) is installed"
                alert.informativeText = "It opens the next time you open \(appName)."
                alert.runModal()
                finishLaunch()
                return
            }
            #if DEBUG
            if DebugLaunchOptions.usesSampleData {
                // macOS gives a copy opened by a sandboxed app none of its launch arguments, so a new copy would open
                // the real connections: a sample run quits instead.
                log.info("Sample run: quitting rather than opening a new copy, which would open the real connections")
                print("UpdateController: a sample run, so PuggleDB quits rather than opening a new copy")
                fflush(stdout)
                NSApp.terminate(nil)
                return
            }
            #endif
            defaults.set(waitingHandoffs, forKey: Self.handoffsKey)
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            configuration.activates = true
            let appName = appName
            NSWorkspace.shared.openApplication(at: app, configuration: configuration) { @Sendable _, error in
                let problem = error?.localizedDescription
                DispatchQueue.main.async {
                    if let problem {
                        let alert = NSAlert()
                        alert.messageText = "\(appName) \(version) is installed"
                        alert.informativeText = "It couldn’t be opened just now (\(problem)). Open \(appName) again to use it."
                        alert.runModal()
                    }
                    NSApp.terminate(nil)
                }
            }
        }
    }

    // MARK: Downloads

    /// Where downloaded updates are kept until they're installed (in the app's own container).
    static var downloadsFolder: URL {
        #if DEBUG
        // Sample runs keep theirs with the sample data's files, out of the caches the installed copy shares.
        if DebugLaunchOptions.usesSampleData { return DebugLaunchOptions.sampleStorage.appendingPathComponent("Updates", isDirectory: true) }
        #endif
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Updates", isDirectory: true)
    }

    /// Downloads for this version or older are no longer needed.
    private func removeOldDownloads() {
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.downloadsFolder, includingPropertiesForKeys: nil)) ?? []
        for file in files {
            let version = AppVersion(file.deletingPathExtension().lastPathComponent)
            if version == nil || version! <= currentVersion { try? FileManager.default.removeItem(at: file) }
        }
    }

    // MARK: Demo

    #if DEBUG
    /// `-UpdateDryRun YES` (with `-UpdateFeedURL`): the update installer only checks the downloaded package, the way it
    /// does before asking for a password. Then the installation is acted out, without the password dialog: the steps
    /// macOS's installer goes through, at about its pace, with nothing installed. PuggleDB then finishes as it does after a
    /// real update, opening a new copy of itself (the same version, here) and quitting; a sample run only quits.
    private func dryRunVerified(error: Int, message: String?) {
        guard isInstalling else { return }
        log.info("Dry run: the update installer answered \(error) \(message ?? "", privacy: .public)")
        guard error == UpdateInstallError.none.rawValue else {
            installFinished(nil, error: error, message: message)
            return
        }
        let steps: [(at: Double, fraction: Double, phase: String)] = [
            (1.5, 0.00, "Preparing for installation…"),
            (2.0, 0.04, "Preparing the disk…"),
            (2.4, 0.07, "Preparing \(appName)…"),
            (2.8, 0.09, "Waiting for other installations to complete…"),
            (3.2, 0.11, "Configuring the installation…"),
            (3.6, 0.22, "Writing files…"),
            (4.0, 0.39, "Writing files…"),
            (4.4, 0.56, "Writing files…"),
            (4.8, 0.73, "Writing files…"),
            (5.2, 0.86, "Writing files…"),
            (5.6, 0.93, "Registering updated applications…"),
            (6.0, 0.97, "Finishing the Installation…"),
            (6.4, 1.00, "The software was successfully installed."),
        ]
        for step in steps {
            DispatchQueue.main.asyncAfter(deadline: .now() + step.at) { [weak self] in
                self?.installProgressed(step.fraction, phase: step.phase, started: true)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 7.2) { [weak self] in
            self?.log.info("Dry run: acting as if it installed, so opening a new copy of this one")
            self?.installFinished(Bundle.main.bundlePath, error: UpdateInstallError.none.rawValue, message: nil)
        }
    }

    /// `-UpdateDemo splash|downloading|waiting|installing|restarting|banner|appstore` shows that part of updating with
    /// made-up values and no network, for screenshots. `-UpdateDemo relaunch` opens a new copy of PuggleDB and quits this
    /// one, as the end of an update does (a sample run only quits: the new copy would open the real connections).
    private func startDemo(_ demo: String) {
        let update = AvailableUpdate(version: AppVersion("1.2.0")!, source: .github(package: URL(string: "https://github.com/")!, size: 16_412_839, sha256: ""))
        switch demo {
        case "banner":
            banner.show(update)
        case "appstore":
            banner.show(AvailableUpdate(version: AppVersion("1.2.0")!, source: .appStore(page: URL(string: "macappstore://apps.apple.com/")!)))
        case "relaunch":
            finishLaunch()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                if DebugLaunchOptions.usesSampleData {
                    print("UpdateDemo relaunch: a sample run, so PuggleDB quits rather than opening a new copy")
                    fflush(stdout)
                    NSApp.terminate(nil)
                    return
                }
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.createsNewApplicationInstance = true
                NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { @Sendable app, error in
                    print("UpdateDemo relaunch: \(app?.processIdentifier ?? 0) \(error?.localizedDescription ?? "ok")")
                    DispatchQueue.main.async { NSApp.terminate(nil) }
                }
            }
            return
        default:
            let window = UpdateWindowController()
            self.window = window
            window.model.version = "1.2.0"
            window.model.total = 16_412_839
            switch demo {
            case "downloading":
                window.model.stage = .downloading
                window.model.received = 6_215_000
                window.model.canCancel = true
            case "installing":
                window.model.stage = .installing
                window.model.installStarted = true
                window.model.installFraction = 0.62
                window.model.phase = "Writing files…"
            case "waiting":
                window.model.stage = .installing
            case "restarting":
                window.model.stage = .restarting
            default:
                break
            }
            window.present()
        }
        // The main window opens behind the demo's window.
        open()
    }
    #endif
}

/// The banner the main window shows when there's a newer version.
@Observable
final class UpdateBanner {
    private(set) var update: AvailableUpdate?
    var isDismissed = false
    /// An update is underway (in its own window), so the banner keeps out of the way.
    var isBusy = false

    var visibleUpdate: AvailableUpdate? { isDismissed || isBusy ? nil : update }

    func show(_ update: AvailableUpdate) {
        self.update = update
        isDismissed = false
    }
}

/// Downloads an update's installer package, reporting how much has arrived, and checks it's the file the release
/// describes before it's used.
nonisolated final class PackageDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let source: URL
    private let destination: URL
    private let size: Int64
    private let sha256: String
    private let progress: @MainActor (Int64) -> Void
    private let completion: @MainActor (Result<URL, Error>) -> Void
    private var session: URLSession?
    private var lastReport = Date.distantPast
    /// Set once, by whichever ends it first: the download (on its queue) or Cancel (on the main thread).
    private let lock = NSLock()
    private var finished = false

    init(from source: URL, to destination: URL, size: Int64, sha256: String,
         progress: @escaping @MainActor (Int64) -> Void, completion: @escaping @MainActor (Result<URL, Error>) -> Void) {
        self.source = source
        self.destination = destination
        self.size = size
        self.sha256 = sha256
        self.progress = progress
        self.completion = completion
    }

    func start() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60 * 60
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session
        session.downloadTask(with: source).resume()
    }

    func cancel() {
        lock.withLock { finished = true }
        session?.invalidateAndCancel()
    }

    /// The file at `url` is the package described: the right size, with the right checksum.
    static func matches(_ url: URL, size: Int64, sha256: String) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.size] as? NSNumber)?.int64Value == size,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined() == sha256.lowercased()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let now = Date()
        guard now.timeIntervalSince(lastReport) > 0.05 else { return }
        lastReport = now
        let progress = progress
        DispatchQueue.main.async { progress(totalBytesWritten) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            finish(.failure(DownloadProblem("GitHub answered with an error (HTTP \(status)).")))
            return
        }
        // The file at `location` goes when this returns, so it's moved first.
        do {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            finish(.failure(error))
            return
        }
        let progress = progress, size = size
        DispatchQueue.main.async { progress(size) }
        if Self.matches(destination, size: size, sha256: sha256) {
            finish(.success(destination))
        } else {
            try? FileManager.default.removeItem(at: destination)
            finish(.failure(DownloadProblem("The download wasn’t the file it should have been.")))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error { finish(.failure(error)) }
        session.finishTasksAndInvalidate()
    }

    private func finish(_ result: Result<URL, Error>) {
        let first = lock.withLock {
            defer { finished = true }
            return !finished
        }
        guard first else { return }
        let completion = completion
        DispatchQueue.main.async { completion(result) }
    }

    struct DownloadProblem: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}

/// Receives the update installer's progress reports.
nonisolated final class InstallObserver: NSObject, UpdateInstallObserving, @unchecked Sendable {
    private let report: @Sendable (Double, String, Bool) -> Void

    init(_ report: @escaping @Sendable (Double, String, Bool) -> Void) {
        self.report = report
    }

    func installProgressed(_ fraction: Double, phase: String, started: Bool) {
        report(fraction, phase, started)
    }
}
