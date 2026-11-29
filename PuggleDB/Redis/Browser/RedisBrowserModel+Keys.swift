import AppKit
import PuggleDBKit

/// What can be done to keys from the Browser: the Key menu's commands, the key list's context menu and a key's header
/// all come here. Every change is asked about as the connection's environment wants (`confirm`), and refused on a
/// read-only connection.
extension RedisBrowserModel {
    // MARK: Asking

    /// Asks before a change, the way the window does for this connection (production connections ask about every
    /// change, bulk ones by typing the connection's name).
    func confirm(_ risk: RedisChangeRisk, title: String, message: String, action: String) async -> Bool {
        if let controller = windowController {
            return await controller.confirm(risk, on: connection, title: title, message: message, action: action)
        }
        return await ask(title, message, action: action, destructive: risk != .edit, over: redisPresentingWindow(hostWindow))
    }

    private var operations: RedisKeyOperations? {
        session.map { RedisKeyOperations(session: $0, database: database) }
    }

    /// The error's sentence for a notice, or nil when the connection was lost (it says so itself) or the work stopped.
    func failureMessage(_ error: any Error) -> String? {
        if error is CancellationError { return nil }
        if connection.noteFailure(error) { return nil }
        return OpenConnection.message(error)
    }

    private func report(_ error: any Error) {
        if let message = failureMessage(error) { showNotice(message, isError: true) }
    }

    // MARK: Deleting

    /// Delete Key… (and the list's Delete key): the keys deleted, after asking.
    func deleteKeys(_ targets: [RedisKey]) {
        guard !targets.isEmpty, canChange, let operations else { return }
        Task {
            let title = targets.count == 1 ? "Delete “\(targets[0].quotedForMessage)”?" : "Delete \(targets.count.formatted()) keys?"
            let message = targets.count == 1
                ? "The key and its value will be deleted from db\(database). This can’t be undone."
                : "These keys and their values will be deleted from db\(database). This can’t be undone."
            guard await confirm(.delete, title: title, message: message, action: targets.count == 1 ? "Delete Key" : "Delete Keys") else { return }
            do {
                let result = try await operations.delete(targets)
                removeKeys(result.deleted + result.missing, deleted: true)
                if let failure = result.failures.first {
                    showNotice("“\(failure.key.quotedForMessage)” wasn’t deleted: \(failure.message)", isError: true)
                } else if result.deleted.count == 1 {
                    showNotice("Deleted “\(result.deleted[0].quotedForMessage)”.", isError: false)
                } else if !result.deleted.isEmpty {
                    showNotice("Deleted \(result.deleted.count.formatted()) keys.", isError: false)
                } else {
                    showNotice(targets.count == 1 ? "The key was gone already." : "The keys were gone already.", isError: false)
                }
            } catch {
                report(error)
            }
        }
    }

    // MARK: Renaming

    /// Renames a key to a name typed as names show (`\xHH` for a byte): RENAMENX, which refuses a name that's taken.
    /// Returns what went wrong, as a sentence; nil when it was renamed (or nothing changed).
    func rename(_ key: RedisKey, to text: String) async -> String? {
        guard let newName = RedisKey(typed: text) else {
            return "That name has a backslash that isn’t \\xHH (a byte) or \\\\ (a backslash). Write a backslash as \\\\."
        }
        guard !newName.bytes.isEmpty else { return "Enter a name for the key." }
        guard newName != key else { return nil }
        guard canChange, let operations else { return readOnlyReason ?? "The connection isn’t connected." }
        guard await confirm(.edit, title: "Rename “\(key.quotedForMessage)”?",
                            message: "It will be called “\(newName.quotedForMessage)”.", action: "Rename") else { return nil }
        do {
            try await operations.rename(key, to: newName)
            keyRenamed(key, to: newName)
            return nil
        } catch {
            return failureMessage(error)
        }
    }

    /// Rename Key… (the menu and the context menu): asks for the new name.
    func promptRename(_ key: RedisKey) {
        guard canChange else { return }
        Task {
            guard let text = await askForText("Rename Key", "Enter a new name for “\(key.quotedForMessage)”. Write a byte as \\xHH and a backslash as \\\\.",
                                              value: key.text, action: "Rename", over: redisPresentingWindow(hostWindow)) else { return }
            if let problem = await rename(key, to: text) { showNotice(problem, isError: true) }
        }
    }

    // MARK: Time to live

    /// Gives a key a time to live in seconds (0 deletes it at once, after asking); returns what went wrong.
    func setTTL(_ key: RedisKey, seconds: Int64) async -> String? {
        guard (0...RedisKeyOperations.maximumTTLSeconds).contains(seconds) else {
            return "A time to live is a number of seconds from 1 to 2,147,483,647."
        }
        guard canChange, let operations else { return readOnlyReason ?? "The connection isn’t connected." }
        if seconds == 0 {
            guard await confirm(.delete, title: "Delete “\(key.quotedForMessage)” now?",
                                message: "A time to live of 0 expires the key at once, which deletes it.", action: "Delete Key") else { return nil }
        } else {
            guard await confirm(.edit, title: "Change the time to live of “\(key.quotedForMessage)”?",
                                message: "It will expire in \(RedisBrowserText.duration(seconds: seconds, short: false)).", action: "Change") else { return nil }
        }
        do {
            let ttl = try await operations.setTTL(key, seconds: seconds)
            if ttl == .missing {
                removeKeys([key], deleted: true)
            } else {
                ttlChanged(key, ttl: ttl)
            }
            return nil
        } catch {
            return failureMessage(error)
        }
    }

    /// Remove Time to Live: the key never expires (PERSIST); returns what went wrong.
    func removeTTL(_ key: RedisKey) async -> String? {
        guard canChange, let operations else { return readOnlyReason ?? "The connection isn’t connected." }
        guard await confirm(.edit, title: "Make “\(key.quotedForMessage)” never expire?", message: "Its time to live will be removed.",
                            action: "Remove Time to Live") else { return nil }
        do {
            try await operations.removeTTL(key)
            ttlChanged(key, ttl: .persistent)
            return nil
        } catch {
            return failureMessage(error)
        }
    }

    /// Set Time to Live… (the menu and the context menu): asks for the seconds.
    func promptTTL(_ key: RedisKey) {
        guard canChange else { return }
        let current = infos[key]?.ttl?.seconds ?? details.flatMap { $0.key == key ? $0.info?.ttl?.seconds : nil }
        Task {
            guard let text = await askForText("Set Time to Live", "Seconds until “\(key.quotedForMessage)” expires, from 1 to 2,147,483,647. "
                                              + "Leave it empty for a key that never expires.",
                                              value: current.map(String.init) ?? "", placeholder: "No limit", action: "Set", over: redisPresentingWindow(hostWindow)) else { return }
            let trimmed = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "")
            let problem: String?
            if trimmed.isEmpty {
                problem = await removeTTL(key)
            } else if let seconds = Int64(trimmed) {
                problem = await setTTL(key, seconds: seconds)
            } else {
                problem = "“\(text)” isn’t a number of seconds."
            }
            if let problem { showNotice(problem, isError: true) }
        }
    }

    /// Remove Time to Live (the menu): the selected key never expires.
    func persistSelected() {
        guard let key = selectedKeys.first, selectedKeys.count == 1 else { return }
        Task {
            if let problem = await removeTTL(key) { showNotice(problem, isError: true) }
        }
    }

    /// A key's time to live changed: its row and its details show the new one.
    private func ttlChanged(_ key: RedisKey, ttl: RedisTTL) {
        if var info = infos[key] {
            info.ttl = ttl
            updateInfo(info)
        }
        if let details, details.key == key { details.refresh() }
    }

    // MARK: Duplicating

    /// Duplicate Key…: asks for a name, then copies the key with its value and time to live.
    func duplicate(_ key: RedisKey) {
        guard canChange else { return }
        Task {
            guard let text = await askForText("Duplicate Key", "Enter a name for the copy of “\(key.quotedForMessage)”.",
                                              value: key.text + ":copy", action: "Duplicate", over: redisPresentingWindow(hostWindow)) else { return }
            if let problem = await duplicate(key, to: text) { showNotice(problem, isError: true) }
        }
    }

    /// Copies a key with its value and time to live to a name typed as names show (COPY, refused when a key has the name);
    /// returns what went wrong.
    func duplicate(_ key: RedisKey, to text: String) async -> String? {
        guard let newName = RedisKey(typed: text), !newName.bytes.isEmpty else {
            return "Enter a name for the copy. Write a byte as \\xHH and a backslash as \\\\."
        }
        guard canChange, let operations else { return readOnlyReason ?? "The connection isn’t connected." }
        guard await confirm(.edit, title: "Duplicate “\(key.quotedForMessage)”?", message: "The copy will be called “\(newName.quotedForMessage)”.",
                            action: "Duplicate") else { return nil }
        do {
            try await operations.copy(key, to: newName)
            keyAppeared(newName, type: type(of: key) ?? .string)
            showNotice("Duplicated “\(key.quotedForMessage)” as “\(newName.quotedForMessage)”.", isError: false)
            return nil
        } catch {
            return failureMessage(error)
        }
    }

    // MARK: Copying names

    /// Copy Key Name: the names as text (bytes that aren't UTF-8 as `\xHH`), one per line; or in hex.
    func copyNames(_ targets: [RedisKey], hex: Bool = false) {
        guard !targets.isEmpty else { return }
        copyToPasteboard(targets.map { hex ? $0.hex : $0.text }.joined(separator: "\n"))
    }

    // MARK: Showing a key

    /// Show in Tree / Show in List: the other view, with the key selected.
    func show(_ key: RedisKey, in mode: RedisBrowserViewMode) {
        setViewMode(mode)
        listController.select([key])
        listController.reveal(key)
    }

    // MARK: Bulk deletes

    /// Delete Keys Matching…: the sheet, with the current filter, or a folder's pattern (and how many of its keys the
    /// tree holds, for the estimate).
    func deleteKeysMatching(filter given: RedisKeyFilter? = nil, folderKeys: Int? = nil) {
        guard canChange else { return }
        RedisBulkDeleteSheet.show(browser: self, filter: given ?? filter, folderKeys: folderKeys)
    }

    /// The pattern that matches every key in a folder (`user:1:*`), for filtering on it or deleting its keys.
    func pattern(for folder: RedisKeyTree.FolderID) -> RedisPattern? {
        treeSnapshot.tree.pattern(for: folder)
    }

    /// Shows only the keys in a folder (its pattern in the filter bar).
    func filter(on folder: RedisKeyTree.FolderID) {
        guard let pattern = pattern(for: folder) else { return }
        setFilter(RedisKeyFilter(pattern: pattern, type: filter.type))
    }
}
