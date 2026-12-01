import AppKit
import PuggleDBKit

/// The Browser and the window's transfers: File ▸ Export Keys… and Copy Keys To… start from the Browser's selection,
/// else its filter (`RedisTransferKeySource`), and the key list's context menus and a file dropped on it open them
/// with the keys (or the folder, or the file) at hand.
extension RedisBrowserModel: RedisTransferKeySource {
    /// The Browser's pattern and type in its database, or in search-by-values mode the keys found; nil when it filters
    /// nothing.
    var transferFilter: RedisTransferFilter? {
        if searchMode == .values {
            guard searchPage != nil, !keys.isEmpty else { return nil }
            return RedisTransferFilter(database: database, keys: keys)
        }
        guard filter.isFiltering else { return nil }
        return RedisTransferFilter(database: database, patternBytes: filter.pattern.bytes, types: filter.type.map { [$0] } ?? [])
    }

    /// The keys selected in the list or the tree, in order.
    var selectedTransferKeys: [RedisKey] { selectedKeys }

    /// Export…: the keys in the Export Keys sheet.
    func exportKeys(_ keys: [RedisKey]) {
        guard !keys.isEmpty else { return }
        windowController?.exportKeys(keys, in: connection, database: database)
    }

    /// Copy To…: the keys in the Copy Keys sheet.
    func copyKeys(_ keys: [RedisKey]) {
        guard !keys.isEmpty else { return }
        windowController?.copyKeys(keys, from: connection, database: database)
    }

    /// The transfers' filter for a folder of the tree: its pattern, with the Browser's type.
    func transferFilter(for folder: RedisKeyTree.FolderID) -> RedisTransferFilter? {
        guard let pattern = pattern(for: folder) else { return nil }
        return RedisTransferFilter(database: database, patternBytes: pattern.bytes, types: filter.type.map { [$0] } ?? [])
    }

    /// Export Keys Matching…: a folder's keys in the Export Keys sheet.
    func exportKeys(in folder: RedisKeyTree.FolderID) {
        guard let filter = transferFilter(for: folder) else { return }
        windowController?.exportKeys(matching: filter, in: connection)
    }

    /// Copy Keys Matching To…: a folder's keys in the Copy Keys sheet.
    func copyKeys(in folder: RedisKeyTree.FolderID) {
        guard let filter = transferFilter(for: folder) else { return }
        windowController?.copyKeys(matching: filter, from: connection)
    }

    /// Files dropped on the key list: key files or files of commands, in the Import Keys sheet for this database.
    func importDropped(_ files: [URL]) {
        windowController?.importKeys(from: files, into: connection, database: database)
    }
}

/// The Workbench and the CLI complete key names from the keys the Browser has listed (never scanning for them).
extension RedisBrowserModel: RedisKeyNameSource {
    var loadedKeyNames: [RedisKey] { keys }
}

/// Database Analysis opens its top keys and namespaces in the Browser, and Search's Browse Keys and the tutorials' links
/// their keys.
extension RedisBrowserModel: RedisKeyRevealing {
    /// A top key: selected and opened when the list has it, else listed by its exact name first.
    func reveal(key: Data) {
        let key = RedisKey(key)
        if searchMode == .keyName, lists(key) {
            open(key)
        } else {
            show(RedisKeyFilter(pattern: .literal(key)), selecting: [key])
        }
    }

    /// A namespace, an index's prefix or a tutorial's pattern: the keys it matches (of one type, when given).
    func showKeys(matching pattern: Data, type: RedisKeyType?) {
        show(RedisKeyFilter(pattern: RedisPattern(pattern), type: type))
    }
}
