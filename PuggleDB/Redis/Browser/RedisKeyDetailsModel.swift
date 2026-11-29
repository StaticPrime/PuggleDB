import AppKit
import Observation
import PuggleDBKit

/// The selected key's details: its header (type, name, time to live, length, memory, when it was read) and the editor
/// for its value. The header's name and time to live can be edited in place; Refresh reads both again, and
/// Auto-Refresh does so every few seconds while the window shows (but never while something is being edited).
@Observable
final class RedisKeyDetailsModel {
    /// The editor for one of Redis's own types; module types' editors are views that take the context.
    enum CoreValue {
        case string(RedisStringValueModel)
        case hash(RedisHashValueModel)
        case list(RedisListValueModel)
        case set(RedisSetValueModel)
        case sortedSet(RedisSortedSetValueModel)

        var target: any RedisCoreValueModel {
            switch self {
            case .string(let model): model
            case .hash(let model): model
            case .list(let model): model
            case .set(let model): model
            case .sortedSet(let model): model
            }
        }
    }

    @ObservationIgnored private weak var browser: RedisBrowserModel?
    let connection: RedisOpenConnection
    let database: Int
    let key: RedisKey
    /// The key's type: as the list knew it, then as its information says.
    private(set) var type: RedisKeyType?
    /// What's known about the key: its type, time to live, length and memory.
    private(set) var info: RedisKeyInfo?
    /// What the value's editor works with; nil until the type is known.
    private(set) var context: RedisKeyContext?
    /// The editor of a core type's value.
    private(set) var value: CoreValue?
    private(set) var isLoading = false
    /// Why the key couldn't be read.
    private(set) var problem: String?
    /// Whether the key turned out to be gone.
    private(set) var isGone = false
    /// When the key was last read.
    private(set) var lastRefreshed: Date?

    // MARK: Editing the header

    /// Whether the name is being edited in place.
    var isEditingName = false
    var nameText = ""
    /// Whether the time to live is being edited in place.
    var isEditingTTL = false
    var ttlText = ""
    /// What went wrong with the last rename or time to live, under the header.
    var headerProblem: String?

    // MARK: Auto-refresh

    private(set) var isAutoRefreshing = false
    /// Seconds between automatic refreshes (1 to 999.9).
    private(set) var autoRefreshInterval: Double = 5
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(browser: RedisBrowserModel, key: RedisKey, type: RedisKeyType?, info: RedisKeyInfo?) {
        self.browser = browser
        connection = browser.connection
        database = browser.database
        self.key = key
        self.type = info?.type ?? type
        self.info = info
        load()
    }

    /// Stops the timer and what's loading, as another key is selected or the tab closes.
    func close() {
        timer?.invalidate()
        timer = nil
        task?.cancel()
        value?.target.close()
    }

    var isReadOnly: Bool { connection.isReadOnly }
    var canChange: Bool { connection.session != nil && !connection.isReadOnly }

    /// Whether something is being edited (the header, or the value), which holds auto-refresh off.
    var isEditing: Bool {
        isEditingName || isEditingTTL || (value?.target.isEditing ?? false)
    }

    // MARK: Loading

    /// Reads the key's information, then sets up its value's editor for its type.
    private func load() {
        guard let session = connection.session else { return }
        isLoading = true
        let operations = RedisKeyOperations(session: session, database: database)
        let memory = !connection.isProduction
        let key = key
        task = Task { [weak self] in
            do {
                let info = try await operations.info(for: key, memoryUsage: memory)
                self?.loaded(info)
            } catch {
                self?.failed(error)
            }
        }
    }

    private func loaded(_ newInfo: RedisKeyInfo) {
        isLoading = false
        problem = nil
        isGone = false
        lastRefreshed = Date()
        let typeChanged = context != nil && newInfo.type != context?.type
        info = newInfo
        type = newInfo.type
        browser?.updateInfo(newInfo)
        if context == nil, let type = newInfo.type {
            connection.workspace?.inspector.tips.noteKey(.keyOpened(key: key.bytes, type: type, length: newInfo.length.map(Int64.init),
                                                                    memory: newInfo.memoryUsage.bytes), on: connection)
        }
        if context == nil || typeChanged {
            makeEditor(for: newInfo.type ?? RedisKeyType(rawValue: "unknown"))
        } else {
            context?.info = newInfo
        }
    }

    private func failed(_ error: any Error) {
        isLoading = false
        if error is CancellationError { return }
        if case RedisKeyError.keyNotFound = error {
            isGone = true
            problem = "The key “\(key.quotedForMessage)” no longer exists. It may have expired, or been deleted or renamed."
            value?.target.close()
            value = nil
            context = nil
            browser?.removeKeys([key], deleted: false)
            return
        }
        if connection.noteFailure(error) { return }
        problem = OpenConnection.message(error)
    }

    /// The value's context, and the editor of a core type.
    private func makeEditor(for type: RedisKeyType) {
        value?.target.close()
        let context = RedisKeyContext(connection: connection, database: database, key: key, type: type, format: browser?.format ?? .unicode, info: info)
        context.hostWindow = browser?.hostWindow
        context.confirm = { [weak self] risk, title, message, action in
            guard let browser = self?.browser else { return false }
            return await browser.confirm(risk, title: title, message: message, action: action)
        }
        context.changed = { [weak self] change in self?.valueChanged(change) }
        context.chooseFormat = { [weak self] format in
            guard let browser = self?.browser else { return }
            if let controller = browser.windowController {
                controller.setFormat(format)
            } else {
                browser.connection.workspace?.valueFormat = format
                browser.formatChanged()
            }
        }
        self.context = context
        switch type {
        case .string: value = .string(RedisStringValueModel(context: context))
        case .hash: value = .hash(RedisHashValueModel(context: context))
        case .list: value = .list(RedisListValueModel(context: context))
        case .set: value = .set(RedisSetValueModel(context: context))
        case .sortedSet: value = .sortedSet(RedisSortedSetValueModel(context: context))
        default: value = nil
        }
        if let target = value?.target { context.valueCommands = target }
    }

    /// What an editor said changed.
    private func valueChanged(_ change: RedisKeyChange) {
        switch change {
        case .deleted:
            browser?.removeKeys([key], deleted: true)
        case .valueChanged, .ttlChanged:
            refreshInfo()
        }
    }

    /// Reads the key's information again (after an edit), without reading the value.
    func refreshInfo() {
        guard let session = connection.session else { return }
        let operations = RedisKeyOperations(session: session, database: database)
        let memory = !connection.isProduction
        let key = key
        Task { [weak self] in
            do {
                let info = try await operations.info(for: key, memoryUsage: memory)
                self?.loaded(info)
            } catch {
                self?.failed(error)
            }
        }
    }

    /// Refresh Key (⌥⌘R): the information and the value read again.
    func refresh() {
        guard connection.session != nil else { return }
        refreshInfo()
        value?.target.reload()
        if let context {
            context.reload()
            RedisModuleTypeCommands.perform(.refresh, for: context)
        }
        lastRefreshed = Date()
    }

    /// The window's format changed.
    func formatChanged(_ format: RedisValueFormat) {
        context?.format = format
        value?.target.formatChanged()
    }

    // MARK: Auto-refresh

    func setAutoRefresh(_ on: Bool) {
        isAutoRefreshing = on
        timer?.invalidate()
        timer = nil
        guard on else { return }
        let timer = Timer(timeInterval: autoRefreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func setAutoRefreshInterval(_ seconds: Double) {
        autoRefreshInterval = min(max((seconds * 10).rounded() / 10, 1), 999.9)
        if isAutoRefreshing { setAutoRefresh(true) }
    }

    private func tick() {
        guard !isEditing, browser?.isFront == true, let window = browser?.hostWindow, window.isVisible,
              window.occlusionState.contains(.visible) else { return }
        refresh()
    }

    // MARK: The header

    /// Starts editing the name in place.
    func beginRename() {
        guard canChange, !isGone else { return }
        nameText = key.text
        headerProblem = nil
        isEditingName = true
    }

    /// Return in the name field: renames the key (RENAMENX).
    func commitRename() {
        guard isEditingName, let browser else { return }
        let text = nameText
        Task {
            if let problem = await browser.rename(key, to: text) {
                headerProblem = problem
            } else {
                isEditingName = false
                headerProblem = nil
            }
        }
    }

    func cancelRename() {
        isEditingName = false
        headerProblem = nil
    }

    /// Starts editing the time to live in place.
    func beginTTLEdit() {
        guard canChange, !isGone else { return }
        ttlText = info?.ttl?.seconds.map(String.init) ?? ""
        headerProblem = nil
        isEditingTTL = true
    }

    /// Return in the time-to-live field: an empty field removes the time to live, a number sets it.
    func commitTTL() {
        guard isEditingTTL, let browser else { return }
        let text = ttlText.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "")
        Task {
            let problem: String?
            if text.isEmpty {
                problem = info?.ttl == .persistent ? nil : await browser.removeTTL(key)
            } else if let seconds = Int64(text), seconds >= 0 {
                problem = seconds > RedisKeyOperations.maximumTTLSeconds
                    ? "A time to live can be at most 2,147,483,647 seconds." : await browser.setTTL(key, seconds: seconds)
            } else {
                problem = "“\(ttlText)” isn’t a number of seconds."
            }
            if let problem {
                headerProblem = problem
            } else {
                isEditingTTL = false
                headerProblem = nil
            }
        }
    }

    func cancelTTLEdit() {
        isEditingTTL = false
        headerProblem = nil
    }

    /// Remove Time to Live, from the header.
    func removeTTL() {
        guard let browser else { return }
        Task {
            if let problem = await browser.removeTTL(key) { headerProblem = problem }
        }
    }

    /// Delete Key…, from the header.
    func delete() {
        browser?.deleteKeys([key])
    }

    /// Copy Key Name, from the header.
    func copyName() {
        copyToPasteboard(key.text)
    }

    /// Hides or shows the key list, so a wide value has the whole tab.
    func toggleList() {
        browser?.isListCollapsed.toggle()
    }

    var isListCollapsed: Bool { browser?.isListCollapsed ?? false }
}

/// What the Browser asks of its own editors (strings, hashes, lists, sets and sorted sets), beyond the Value menu.
protocol RedisCoreValueModel: RedisValueCommandTarget {
    /// Whether something is being edited, which holds auto-refresh off.
    var isEditing: Bool { get }
    /// Reads the value again (Refresh Key, auto-refresh).
    func reload()
    /// Shows the value in the window's new format.
    func formatChanged()
    /// Stops what's loading.
    func close()
}
