import Foundation
import PuggleDBKit

/// The key tree, kept and changed off the main thread: the Browser hands it the keys a scan finds and the keys that go
/// away, and gets back a snapshot to show, with the rows of the tree's top and of every open folder worked out here
/// too, so even a hundred thousand keys in one folder never hold up the window.
actor RedisKeyTreeStore {
    /// The tree as it was after a change, ready to show.
    nonisolated struct Snapshot: Sendable {
        /// The tree itself.
        let tree: RedisKeyTree
        /// Counts up with every change, so an older snapshot arriving late is never shown over a newer one.
        let generation: Int
        /// The rows of the top and of each open folder (that the tree has), folders first.
        let children: [RedisKeyTree.FolderID: [RedisKeyTree.Node]]

        /// An empty tree, before anything is scanned.
        static let empty = Snapshot(tree: RedisKeyTree(), generation: 0, children: [.root: []])
    }

    private var tree = RedisKeyTree()
    private var generation = 0

    /// Starts again from these keys, split as `settings` say.
    func reset(_ keys: [RedisKey], settings: RedisKeyTree.Settings, expanded: Set<RedisKeyTree.FolderID>) -> Snapshot {
        tree = RedisKeyTree(keys: keys, settings: settings)
        return snapshot(expanded)
    }

    /// Adds keys a scan found (keys it has already are skipped).
    func add(_ keys: [RedisKey], expanded: Set<RedisKeyTree.FolderID>) -> Snapshot {
        tree.add(keys)
        return snapshot(expanded)
    }

    /// Takes out keys that were deleted, renamed or expired.
    func remove(_ keys: [RedisKey], expanded: Set<RedisKeyTree.FolderID>) -> Snapshot {
        tree.remove(keys)
        return snapshot(expanded)
    }

    /// The rows of folders just opened, for a snapshot that didn't have them.
    func children(of folders: [RedisKeyTree.FolderID]) -> [RedisKeyTree.FolderID: [RedisKeyTree.Node]] {
        var result: [RedisKeyTree.FolderID: [RedisKeyTree.Node]] = [:]
        for folder in folders { result[folder] = tree.children(of: folder) }
        return result
    }

    private func snapshot(_ expanded: Set<RedisKeyTree.FolderID>) -> Snapshot {
        generation += 1
        var children: [RedisKeyTree.FolderID: [RedisKeyTree.Node]] = [.root: tree.children(of: .root)]
        for folder in expanded where tree.folder(folder) != nil {
            children[folder] = tree.children(of: folder)
        }
        return Snapshot(tree: tree, generation: generation, children: children)
    }
}
