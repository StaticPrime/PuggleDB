import Foundation
import Testing
@testable import PuggleDBKit

/// The key tree: folders from delimiters, hash tags, ignored prefixes, order, counts, adding and removing keys, folder
/// patterns, and speed with a hundred thousand keys.
@Suite("Redis key tree", .timeLimit(.minutes(1)))
struct RedisKeyTreeTests {
    private func names(_ nodes: [RedisKeyTree.Node]) -> [String] {
        nodes.map { node in
            switch node {
            case .folder(let folder): "[" + RedisKey(folder.name).text + "]"
            case .key(let leaf): RedisKey(leaf.name).text
            }
        }
    }

    private func folder(_ parts: String...) -> RedisKeyTree.FolderID {
        RedisKeyTree.FolderID(segments: parts.map { Data($0.utf8) })
    }

    private func tree(_ keys: [String], _ settings: RedisKeyTree.Settings = .init()) -> RedisKeyTree {
        RedisKeyTree(keys: keys.map { RedisKey($0) }, settings: settings)
    }

    @Test("Names split on the delimiter into folders with leaves, folders first: catches keys shown flat")
    func grouping() {
        let tree = tree(["user:1:cart", "user:1:orders", "user:2:cart", "session:abc", "plain"])
        #expect(names(tree.children()) == ["[session]", "[user]", "plain"])
        #expect(names(tree.children(of: folder("user"))) == ["[1]", "[2]"])
        #expect(names(tree.children(of: folder("user", "1"))) == ["cart", "orders"])
        #expect(tree.keyCount == 5)
        #expect(tree.folderCount == 4)
        #expect(tree.folder(folder("user"))?.keyCount == 3)
        #expect(tree.folder(folder("user"))?.fraction == 0.6)
        #expect(tree.folder(folder("user", "1"))?.depth == 1)
        #expect(tree.leaf(RedisKey("user:1:cart"))?.folder == folder("user", "1"))
        #expect(tree.leaf(RedisKey("user:1:cart"))?.depth == 2)
        #expect(tree.childCount(of: folder("user")) == 2)
        #expect(tree.children(of: folder("nope")).isEmpty)
    }

    @Test("A key that is also a folder’s name shows as both: catches the key a hiding its folder a:b or the other way round")
    func keyAndFolder() {
        let tree = tree(["a", "a:b", "a:c"])
        #expect(names(tree.children()) == ["[a]", "a"])
        #expect(tree.folder(folder("a"))?.keyCount == 2)
    }

    @Test("Delimiters inside a hash tag don’t split: catches {user:1}:cart split at the colon inside the braces")
    func hashTags() {
        let tree = tree(["{user:1}:cart", "{user:1}:orders", "{}:a:b", "{x"])
        #expect(names(tree.children()) == ["[{user:1}]", "[{}]", "{x"])
        #expect(tree.folder(folder("{user:1}"))?.keyCount == 2)
        #expect(names(tree.children(of: folder("{}"))) == ["[a]"])
    }

    @Test("Delimiters in the first characters can be ignored, counting characters, not bytes: catches prefixes like ab:cd split too early")
    func ignoredPrefix() {
        let tree = tree(["ab:cd:ef", "ab:cd:gh"], RedisKeyTree.Settings(ignoredPrefixLength: 4))
        #expect(names(tree.children()) == ["[ab:cd]"])
        #expect(names(tree.children(of: folder("ab:cd"))) == ["ef", "gh"])
        // “éé:” is three characters but five bytes: the colon is the third character, so it doesn’t split.
        let accented = self.tree(["éé:x:y"], RedisKeyTree.Settings(ignoredPrefixLength: 3))
        #expect(accented.folder(folder("éé:x")) != nil)
        #expect(accented.folder(folder("éé")) == nil)
        let everything = self.tree(["a:b:c"], RedisKeyTree.Settings(ignoredPrefixLength: 512))
        #expect(names(everything.children()) == ["a:b:c"])
    }

    @Test("Several delimiters split together, the longest that matches winning: catches a::b split as an empty part")
    func severalDelimiters() {
        let tree = tree(["a::b", "a:c", "x/y/z"], RedisKeyTree.Settings(delimiters: [":", "::", "/", ""]))
        #expect(names(tree.children(of: folder("a"))) == ["b", "c"])
        #expect(names(tree.children(of: folder("x", "y"))) == ["z"])
        #expect(RedisKeyTree.Settings(delimiters: ["", ""]).effectiveDelimiters == [":"])
        #expect(RedisKeyTree.Settings(delimiters: ["/", "/", ":"]).effectiveDelimiters == ["/", ":"])
    }

    @Test("Names go in reading order, numbers by value, without regard to case, or reversed: catches user:10 before user:2")
    func order() {
        let keys = ["item:10", "item:2", "item:1", "Item:3", "item:b", "item:A", "item:002"]
        let ascending = tree(keys)
        #expect(names(ascending.children(of: folder("item"))) == ["1", "002", "2", "10", "A", "b"])
        #expect(names(ascending.children()) == ["[Item]", "[item]"])
        let descending = tree(keys, RedisKeyTree.Settings(sortsDescending: true))
        #expect(names(descending.children(of: folder("item"))) == ["b", "A", "10", "2", "002", "1"])
        let folders = tree(["b:1", "a:1", "c", "a2:1"], RedisKeyTree.Settings(sortsDescending: true))
        #expect(names(folders.children()) == ["[b]", "[a2]", "[a]", "c"])
    }

    @Test("Adding keys puts them in place, skips keys it has, and says which folders changed: catches Scan more rebuilding or doubling keys")
    func adding() {
        var tree = tree(["user:1", "user:3"])
        let changed = tree.add([RedisKey("user:2"), RedisKey("user:1"), RedisKey("order:9"), RedisKey("user:2")])
        #expect(changed == [folder("user"), folder("order"), .root])
        #expect(tree.keyCount == 4)
        #expect(names(tree.children(of: folder("user"))) == ["1", "2", "3"])
        #expect(names(tree.children()) == ["[order]", "[user]"])
        #expect(tree.contains(RedisKey("order:9")))
    }

    @Test("Removing keys lowers counts and takes away folders left empty: catches deleted keys’ folders lingering")
    func removing() {
        var tree = tree(["a:b:c", "a:b:d", "a:e", "f"])
        let changed = tree.remove([RedisKey("a:b:c"), RedisKey("a:b:d"), RedisKey("missing")])
        #expect(changed == [folder("a")])
        #expect(tree.folder(folder("a", "b")) == nil)
        #expect(tree.folder(folder("a"))?.keyCount == 1)
        #expect(names(tree.children(of: folder("a"))) == ["e"])
        #expect(tree.keyCount == 2)
        tree.remove([RedisKey("a:e")])
        #expect(names(tree.children()) == ["f"])
        tree.add([RedisKey("a:b:x")])
        #expect(tree.folder(folder("a", "b"))?.keyCount == 1)
        tree.removeAll()
        #expect(tree.keyCount == 0)
        #expect(tree.children().isEmpty)
    }

    @Test("A folder’s pattern escapes its name and ends with the delimiter and a star: catches a folder named user[1] deleting other keys")
    func folderPatterns() {
        let tree = tree(["user[1]:a", "user[1]:b:c", "user1:z", "plain"])
        let pattern = tree.pattern(for: folder("user[1]"))
        #expect(pattern?.text == #"user\[1\]:*"#)
        #expect(tree.pattern(for: folder("user[1]", "b"))?.text == #"user\[1\]:b:*"#)
        #expect(tree.pattern(for: .root) == .all)
        for key in tree.keys {
            #expect(pattern?.matches(key) == tree.ancestors(of: key).contains(folder("user[1]")), "\(key)")
        }
    }

    @Test("With several one-byte delimiters a folder’s pattern takes any of them; with a longer one there’s none: catches patterns that match too little")
    func severalDelimiterPatterns() {
        let tree = tree(["a:b", "a/c", "a-d:e"], RedisKeyTree.Settings(delimiters: [":", "/", "-"]))
        let pattern = tree.pattern(for: folder("a"))
        #expect(pattern?.text == #"a[\:\/\-]*"#)
        #expect(pattern?.matches(RedisKey("a/c")) == true)
        #expect(pattern?.matches(RedisKey("a-d:e")) == true)
        #expect(pattern?.matches(RedisKey("ab")) == false)
        let long = self.tree(["a::b"], RedisKeyTree.Settings(delimiters: ["::", ":"]))
        #expect(long.pattern(for: folder("a")) == nil)
    }

    @Test("A folder whose name opens a hash tag it doesn’t close has no pattern: catches deleting {a:b} with the folder {a")
    func unclosedTagPatterns() {
        let tree = tree(["{a:b", "{a:c", "{a:b}"])
        #expect(tree.folder(folder("{a")) != nil)
        #expect(tree.pattern(for: folder("{a")) == nil)
        let closed = self.tree(["{a}:x:y"])
        #expect(closed.pattern(for: folder("{a}"))?.text == "{a}:*")
    }

    @Test("Single folders open down to the first level with a choice, and a key’s folders are its ancestors: catches the tree opening nowhere")
    func expanding() {
        let tree = tree(["app:cache:1", "app:cache:2", "app:cache:sub:3"])
        #expect(tree.foldersToExpand == [folder("app"), folder("app", "cache")])
        #expect(tree.ancestors(of: RedisKey("app:cache:sub:3")) == [folder("app"), folder("app", "cache"), folder("app", "cache", "sub")])
        #expect(tree.ancestors(of: RedisKey("nope")).isEmpty)
        #expect(tree.keys(in: folder("app", "cache")) == [RedisKey("app:cache:sub:3"), RedisKey("app:cache:1"), RedisKey("app:cache:2")])
        #expect(self.tree(["a:1", "b"]).foldersToExpand.isEmpty)
    }

    @Test("Names that aren’t UTF-8 are grouped by their bytes: catches binary keys all in one bucket")
    func binaryNames() {
        let first = RedisKey(Data([0xFF, 0x3A, 0x01]))
        let second = RedisKey(Data([0xFF, 0x3A, 0x02]))
        let tree = RedisKeyTree(keys: [first, second])
        let id = RedisKeyTree.FolderID(segments: [Data([0xFF])])
        #expect(tree.folder(id)?.keyCount == 2)
        #expect(tree.pattern(for: id)?.matches(first) == true)
        #expect(id.description == #"\xff"#)
    }

    @Test("Changing the settings rebuilds the tree from its keys: catches a new delimiter that only applies to keys loaded later")
    func changingSettings() {
        var tree = tree(["a:b/c", "a:b/d"])
        #expect(tree.folder(folder("a")) != nil)
        tree.settings = RedisKeyTree.Settings(delimiters: ["/"])
        #expect(tree.folder(folder("a")) == nil)
        #expect(tree.folder(folder("a:b"))?.keyCount == 2)
        #expect(tree.keyCount == 2)
    }

    @Test("Settings decode with defaults for missing fields: catches saved settings lost after a new field")
    func settingsDecoding() throws {
        let decoded = try JSONDecoder().decode(RedisKeyTree.Settings.self, from: Data(#"{"delimiters":["/"]}"#.utf8))
        #expect(decoded == RedisKeyTree.Settings(delimiters: ["/"], ignoredPrefixLength: 0, sortsDescending: false))
        let all = RedisKeyTree.Settings(delimiters: [":", "-"], ignoredPrefixLength: 3, sortsDescending: true)
        #expect(try JSONDecoder().decode(RedisKeyTree.Settings.self, from: JSONEncoder().encode(all)) == all)
    }

    @Test("A hundred thousand keys build, and ten thousand more add, in well under the time limit: catches a tree too slow for big databases")
    func speed() {
        var keys: [RedisKey] = []
        keys.reserveCapacity(110_000)
        for index in 0..<40_000 { keys.append(RedisKey("user:\(index % 4_000):session:\(index)")) }
        for index in 0..<40_000 { keys.append(RedisKey("cache:item:\(index)")) }
        for index in 0..<30_000 { keys.append(RedisKey("event:\(index % 7):\(UUID().uuidString)")) }
        let clock = ContinuousClock()
        let started = clock.now
        var tree = RedisKeyTree(keys: keys[..<100_000])
        let built = clock.now - started
        #expect(tree.keyCount == 100_000)
        #expect(tree.folder(folder("cache", "item"))?.keyCount == 40_000)
        let addStarted = clock.now
        tree.add(keys[100_000...])
        let added = clock.now - addStarted
        #expect(tree.keyCount == 110_000)
        #expect(built < .seconds(20), "built in \(built)")
        #expect(added < .seconds(10), "added in \(added)")
        let leaves = tree.children(of: folder("cache", "item"))
        #expect(leaves.count == 40_000)
        #expect(names(Array(leaves.prefix(3))) == ["0", "1", "2"])
    }
}
