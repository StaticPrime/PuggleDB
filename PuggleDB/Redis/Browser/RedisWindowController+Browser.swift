import AppKit
import PuggleDBKit

/// The Redis window's Browser commands (Browser area): the Key and Value menus, the key list's view (as a tree or a
/// list), and Connection ▸ Flush Database…. They act on the selected Browser tab (`workspace.selectedTab?.browser`) and
/// its selected key. The commands a MongoDB window has too share its selectors: Add Element… is Insert Document…'s
/// (⌘D), Edit Value is Edit Value / Type…'s (⌘E), Delete Element… is Delete Document…'s, Copy Value is Edit ▸ Copy
/// Value (⌥⌘C), and Show Keys as Tree and as List are the Tree View's and Table View's (⌥⌘1, ⌥⌘2).
///
/// The Value menu's commands go to the editor on screen (`RedisKeyContext.valueCommands`): the Browser's own for
/// strings, hashes, lists, sets and sorted sets, and the module types' editors when they answer them.
extension RedisWindowController {
    /// The value formats Value ▸ Format offers, in its order: each item's `representedObject` is the format's `id`
    /// (`setValueFormat(_:)` reads it). MenuBuilder builds the submenu from this list, with a separator between
    /// `RedisValueFormat.menuGroups`.
    static let valueFormats: [(id: String, title: String)] = RedisValueFormat.menuOrder.map { ($0.id, $0.displayName) }

    /// The selected tab's Browser.
    var browser: RedisBrowserModel? { workspace.selectedTab?.browser }

    /// The editor of the key on screen, for the Value menu: the Browser's own (strings, hashes, lists, sets, sorted
    /// sets), or a module type's (streams, JSON, time series…, through `RedisModuleTypeCommands`).
    private var valueTarget: (any RedisValueCommandTarget)? {
        guard let context = browser?.details?.context else { return nil }
        if let own = context.valueCommands { return own }
        return RedisModuleTypeCommands.editor(for: context).map(RedisModuleCommandBridge.init)
    }

    /// The one key selected in the Browser.
    private var selectedKey: RedisKey? {
        guard let browser, browser.selectedKeys.count == 1 else { return nil }
        return browser.selectedKeys.first
    }

    /// Whether a Browser command can run now; nil for a command that isn't the Browser's.
    func canPerformBrowserCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(newKey(_:)), #selector(deleteKeysMatching(_:)):
            return browser?.canChange ?? false
        case #selector(renameKey(_:)), #selector(duplicateKey(_:)), #selector(setKeyTTL(_:)):
            return selectedKey != nil && browser?.canChange == true
        case #selector(persistKey(_:)):
            guard let key = selectedKey, let browser, browser.canChange else { return false }
            let ttl = browser.infos[key]?.ttl ?? browser.details?.info?.ttl
            if case .expires? = ttl { return true }
            return false
        case #selector(deleteKey(_:)):
            return !(browser?.selectedKeys.isEmpty ?? true) && browser?.canChange == true
        case #selector(copyKeyName(_:)):
            return !(browser?.selectedKeys.isEmpty ?? true)
        case #selector(refreshKey(_:)), #selector(toggleKeyAutoRefresh(_:)):
            return browser?.details != nil && browser?.session != nil
        case #selector(scanMore(_:)), #selector(scanToEnd(_:)):
            return browser?.canScanMore ?? false
        case #selector(showTree(_:)), #selector(showTable(_:)):
            return browser != nil
        case #selector(flushDatabase(_:)):
            guard let connection = selectedConnection, connection.session != nil, !connection.isReadOnly else { return false }
            return selectedDatabase != nil
        case #selector(setValueFormat(_:)):
            return true
        case #selector(insertDocument(_:)):
            return valueTarget?.canPerform(.addElement) ?? false
        case #selector(deleteDocuments(_:)):
            return valueTarget?.canPerform(.deleteElements) ?? false
        case #selector(editValue(_:)):
            return valueTarget?.canPerform(.editValue) ?? false
        case #selector(copyValue(_:)):
            return valueTarget?.canPerform(.copyValue) ?? false
        case #selector(loadWholeValue(_:)):
            return valueTarget?.canPerform(.loadWholeValue) ?? false
        case #selector(saveValueToFile(_:)):
            return valueTarget?.canPerform(.saveValueToFile) ?? false
        default:
            return nil
        }
    }

    /// Sets a Browser item's title and checkmark as the window has them, just before it shows (Auto-Refresh, Show Keys
    /// as Tree and as List, the format in use, the Value menu's words for the key's type). The title starts as the
    /// menu bar's; set the state each time.
    func updateBrowserItem(_ menuItem: NSMenuItem) {
        switch menuItem.action {
        case #selector(toggleKeyAutoRefresh(_:)):
            menuItem.state = browser?.details?.isAutoRefreshing == true ? .on : .off
        case #selector(showTree(_:)):
            menuItem.state = browser?.viewMode == .tree ? .on : .off
        case #selector(showTable(_:)):
            menuItem.state = browser?.viewMode == .list ? .on : .off
        case #selector(setValueFormat(_:)):
            menuItem.state = (menuItem.representedObject as? String) == workspace.valueFormat.id ? .on : .off
        case #selector(deleteKey(_:)):
            let count = browser?.selectedKeys.count ?? 0
            if count > 1 { menuItem.title = "Delete \(count.formatted()) Keys…" }
        case #selector(insertDocument(_:)):
            if let title = valueTarget?.title(for: .addElement) { menuItem.title = title }
        case #selector(deleteDocuments(_:)):
            if let title = valueTarget?.title(for: .deleteElements) { menuItem.title = title }
        case #selector(editValue(_:)):
            if let title = valueTarget?.title(for: .editValue) { menuItem.title = title }
        default:
            break
        }
    }

    // MARK: Key

    /// Key ▸ New Key… (⇧⌘K).
    @objc func newKey(_ sender: Any?) {
        guard let browser, browser.canChange else { return }
        RedisNewKeySheet.show(browser: browser)
    }

    /// Key ▸ Rename Key….
    @objc func renameKey(_ sender: Any?) {
        guard let browser, let key = selectedKey else { return }
        browser.promptRename(key)
    }

    /// Key ▸ Duplicate Key….
    @objc func duplicateKey(_ sender: Any?) {
        guard let browser, let key = selectedKey else { return }
        browser.duplicate(key)
    }

    /// Key ▸ Delete Key….
    @objc func deleteKey(_ sender: Any?) {
        guard let browser else { return }
        browser.deleteKeys(browser.selectedKeys)
    }

    /// Key ▸ Set Time to Live….
    @objc func setKeyTTL(_ sender: Any?) {
        guard let browser, let key = selectedKey else { return }
        browser.promptTTL(key)
    }

    /// Key ▸ Remove Time to Live.
    @objc func persistKey(_ sender: Any?) {
        browser?.persistSelected()
    }

    /// Key ▸ Copy Key Name.
    @objc func copyKeyName(_ sender: Any?) {
        guard let browser else { return }
        browser.copyNames(browser.selectedKeys)
    }

    /// Key ▸ Refresh Key (⌥⌘R): the selected key's value read again.
    @objc func refreshKey(_ sender: Any?) {
        browser?.details?.refresh()
    }

    /// Key ▸ Auto-Refresh: the selected key's value read again every few seconds.
    @objc func toggleKeyAutoRefresh(_ sender: Any?) {
        guard let details = browser?.details else { return }
        details.setAutoRefresh(!details.isAutoRefreshing)
    }

    /// Key ▸ Scan More.
    @objc func scanMore(_ sender: Any?) {
        browser?.scanMore()
    }

    /// Key ▸ Scan to the End.
    @objc func scanToEnd(_ sender: Any?) {
        browser?.scanToEnd()
    }

    /// Key ▸ Delete Keys Matching….
    @objc func deleteKeysMatching(_ sender: Any?) {
        browser?.deleteKeysMatching()
    }

    /// View ▸ Show Keys as Tree (the Tree View's place, ⌥⌘1).
    @objc func showTree(_ sender: Any?) {
        browser?.setViewMode(.tree)
    }

    /// View ▸ Show Keys as List (the Table View's place, ⌥⌘2).
    @objc func showTable(_ sender: Any?) {
        browser?.setViewMode(.list)
    }

    /// Connection ▸ Flush Database…: every key in the selected database deleted (the explorer's selection, else the
    /// selected tab's), after asking; on a production connection, by typing its name. Several databases selected in the
    /// explorer are flushed together, after asking once.
    @objc func flushDatabase(_ sender: Any?) {
        if workspace.treeSelections.count > 1 {
            if let (connection, databases) = severalDatabases { RedisFlushDatabase.run(in: self, connection: connection, databases: databases) }
            return
        }
        guard let connection = selectedConnection, let database = selectedDatabase else { return }
        RedisFlushDatabase.run(in: self, connection: connection, database: database)
    }

    // MARK: Value

    /// Value ▸ Add Element… (Insert Document…'s place, ⌘D): a field, an element or a member added to the selected key.
    @objc func insertDocument(_ sender: Any?) {
        valueTarget?.perform(.addElement)
    }

    /// Value ▸ Delete Element… (Delete Document…'s place).
    @objc func deleteDocuments(_ sender: Any?) {
        valueTarget?.perform(.deleteElements)
    }

    /// Value ▸ Edit Value (Edit Value / Type…'s place, ⌘E).
    @objc func editValue(_ sender: Any?) {
        valueTarget?.perform(.editValue)
    }

    /// Edit ▸ Copy Value (⌥⌘C).
    @objc func copyValue(_ sender: Any?) {
        valueTarget?.perform(.copyValue)
    }

    /// Value ▸ Format ▸ one of `valueFormats` (the item's `representedObject` is its id).
    @objc func setValueFormat(_ sender: Any?) {
        guard let id = (sender as? NSMenuItem)?.representedObject as? String, let format = RedisValueFormat(rawValue: id) else { return }
        setFormat(format)
    }

    /// Shows the window's values in a format, and remembers it for new windows.
    func setFormat(_ format: RedisValueFormat) {
        workspace.valueFormat = format
        app.settings.redisValueFormat = format
        for tab in workspace.tabs { tab.browser?.formatChanged() }
    }

    /// Value ▸ Load Whole Value: a value too big to read at once, read whole.
    @objc func loadWholeValue(_ sender: Any?) {
        valueTarget?.perform(.loadWholeValue)
    }

    /// Value ▸ Save Value to File….
    @objc func saveValueToFile(_ sender: Any?) {
        valueTarget?.perform(.saveValueToFile)
    }
}

/// A module type's editor answering the Value menu the way the Browser's own editors do.
private final class RedisModuleCommandBridge: RedisValueCommandTarget {
    let editor: any RedisModuleValueCommands

    init(_ editor: any RedisModuleValueCommands) {
        self.editor = editor
    }

    static func command(_ command: RedisValueCommand) -> RedisModuleValueCommand {
        switch command {
        case .addElement: .addElement
        case .deleteElements: .deleteElement
        case .editValue: .editValue
        case .copyValue: .copyValue
        case .loadWholeValue: .loadWholeValue
        case .saveValueToFile: .saveValueToFile
        }
    }

    func canPerform(_ command: RedisValueCommand) -> Bool { editor.canPerform(Self.command(command)) }
    func perform(_ command: RedisValueCommand) { editor.perform(Self.command(command)) }
    func title(for command: RedisValueCommand) -> String? { editor.title(for: Self.command(command)) }
}
