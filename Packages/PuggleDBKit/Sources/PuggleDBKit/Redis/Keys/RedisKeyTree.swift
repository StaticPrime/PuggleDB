import Foundation

/// The keys loaded so far as a tree: each name is split where a delimiter (“:” unless set; several are allowed) occurs,
/// every part but the last becomes a folder, and the last part is the key’s leaf. `user:1:cart` is the leaf `cart` in
/// the folder `1` in the folder `user`. A key that is also a folder’s name (`a` beside `a:b`) shows as both.
///
/// Delimiters inside a name’s first non-empty `{…}` are ignored, so a hash tag such as `{user:1}:cart` stays one part,
/// and so are delimiters in a name’s first characters when `Settings.ignoredPrefixLength` says so. Names are split as
/// bytes, so names that aren’t UTF-8 are grouped too.
///
/// In every folder, folders come first, then keys, each in the order people read names (ignoring case, numbers by
/// value: `user:2` before `user:10`), or the reverse. Folders count the keys under them at any depth. Adding keys
/// changes only the folders they go in, so “Scan more” doesn’t rebuild the tree. It’s a value with no ties to a
/// thread, built fast enough for hundreds of thousands of keys; the app builds it off the main thread.
public struct RedisKeyTree: Sendable {
    // MARK: Settings

    /// How names are split and folders sorted; kept for each connection.
    public struct Settings: Hashable, Sendable, Codable {
        /// The most leading characters `ignoredPrefixLength` can keep whole.
        public static let maximumIgnoredPrefixLength = 512

        /// What separates the parts of names. Empty ones are ignored, and with none left, “:” is used.
        public var delimiters: [String]
        /// Delimiters that start in a name’s first this many characters don’t split it (0 to 512).
        public var ignoredPrefixLength: Int
        /// Whether each folder’s folders and keys go from Z to A rather than A to Z.
        public var sortsDescending: Bool

        public init(delimiters: [String] = [":"], ignoredPrefixLength: Int = 0, sortsDescending: Bool = false) {
            self.delimiters = delimiters
            self.ignoredPrefixLength = ignoredPrefixLength
            self.sortsDescending = sortsDescending
        }

        /// The delimiters the tree splits on: the non-empty ones, each once, or “:” when there are none.
        public var effectiveDelimiters: [String] {
            var seen = Set<String>()
            let usable = delimiters.filter { !$0.isEmpty && seen.insert($0).inserted }
            return usable.isEmpty ? [":"] : usable
        }

        private enum CodingKeys: String, CodingKey { case delimiters, ignoredPrefixLength, sortsDescending }

        /// Fields missing from older settings decode with their defaults.
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            delimiters = try container.decodeIfPresent([String].self, forKey: .delimiters) ?? [":"]
            ignoredPrefixLength = try container.decodeIfPresent(Int.self, forKey: .ignoredPrefixLength) ?? 0
            sortsDescending = try container.decodeIfPresent(Bool.self, forKey: .sortsDescending) ?? false
        }
    }

    // MARK: Identities

    /// A folder, by the parts of names it stands for, so it keeps its identity across rebuilds and scans: an outline
    /// view’s expanded folders stay expanded.
    public struct FolderID: Hashable, Sendable, CustomStringConvertible {
        /// The parts leading to it from the top, its own last.
        public let segments: [Data]

        public init(segments: [Data]) { self.segments = segments }

        /// The tree’s top, which holds the top-level folders and keys.
        public static let root = FolderID(segments: [])

        /// Whether it’s the tree’s top.
        public var isRoot: Bool { segments.isEmpty }
        /// The folder it’s in; nil for the top.
        public var parent: FolderID? { isRoot ? nil : FolderID(segments: Array(segments.dropLast())) }
        /// Its own part of names.
        public var name: Data { segments.last ?? Data() }
        /// The parts as text, joined with “ › ”.
        public var description: String { segments.map { RedisKey($0).text }.joined(separator: " › ") }
    }

    /// A row of the tree: a folder or a key.
    public enum NodeID: Hashable, Sendable {
        case folder(FolderID)
        case key(RedisKey)
    }

    // MARK: Nodes

    /// A folder as a row shows it.
    public struct Folder: Hashable, Sendable, Identifiable {
        /// The folder’s identity: the parts of names it stands for.
        public var id: FolderID
        /// Keys under it at any depth.
        public var keyCount: Int
        /// Its share of the tree’s keys, from 0 to 1.
        public var fraction: Double

        public init(id: FolderID, keyCount: Int, fraction: Double) {
            self.id = id
            self.keyCount = keyCount
            self.fraction = fraction
        }

        /// Its own part of names.
        public var name: Data { id.name }
        /// How deep it is: 0 for a top-level folder.
        public var depth: Int { max(id.segments.count - 1, 0) }
    }

    /// A key as a row shows it.
    public struct Leaf: Hashable, Sendable, Identifiable {
        /// The key’s name.
        public var key: RedisKey
        /// The last part of its name, which the row shows.
        public var name: Data
        /// The folder it’s in.
        public var folder: FolderID

        public init(key: RedisKey, name: Data, folder: FolderID) {
            self.key = key
            self.name = name
            self.folder = folder
        }

        /// The key’s name.
        public var id: RedisKey { key }
        /// How deep it is: 0 for a top-level key.
        public var depth: Int { folder.segments.count }
    }

    /// A row: a folder or a key.
    public enum Node: Hashable, Sendable, Identifiable {
        case folder(Folder)
        case key(Leaf)

        /// The row’s identity, for the outline view.
        public var id: NodeID {
            switch self {
            case .folder(let folder): .folder(folder.id)
            case .key(let leaf): .key(leaf.key)
            }
        }

        /// The part of names the row shows.
        public var name: Data {
            switch self {
            case .folder(let folder): folder.name
            case .key(let leaf): leaf.name
            }
        }

        /// How deep the row is: 0 at the top level.
        public var depth: Int {
            switch self {
            case .folder(let folder): folder.depth
            case .key(let leaf): leaf.depth
            }
        }
    }

    // MARK: Storage

    /// One folder’s contents. Folders refer to each other by index into `storage`; index 0 is the top.
    struct FolderStorage: Sendable {
        var id: FolderID
        var parent: Int
        var children: [Data: Int] = [:]
        var leaves: [RedisKey: Data] = [:]
        var keyCount = 0
        var sortedChildren: [Int] = []
        var sortedLeaves: [RedisKey] = []
        var isLive = true
    }

    /// How names are split and folders sorted. Changing them rebuilds the tree from its keys.
    public var settings: Settings {
        didSet {
            if settings != oldValue { rebuild() }
        }
    }

    private var storage: [FolderStorage]
    private var folderIndex: [FolderID: Int]
    private var keyFolders: [RedisKey: Int]
    private var splitter: RedisKeyTreeSplitter

    /// An empty tree.
    public init(settings: Settings = Settings()) {
        self.settings = settings
        storage = [FolderStorage(id: .root, parent: -1)]
        folderIndex = [.root: 0]
        keyFolders = [:]
        splitter = RedisKeyTreeSplitter(settings: settings)
    }

    /// A tree of these keys. A key given twice is in it once.
    public init(keys: some Sequence<RedisKey>, settings: Settings = Settings()) {
        self.init(settings: settings)
        add(keys)
    }

    // MARK: Reading

    /// How many keys it holds.
    public var keyCount: Int { storage[0].keyCount }

    /// How many folders it has, at any depth.
    public var folderCount: Int { folderIndex.count - 1 }

    /// Every key, in no particular order.
    public var keys: [RedisKey] { Array(keyFolders.keys) }

    /// Whether the tree holds the key.
    public func contains(_ key: RedisKey) -> Bool { keyFolders[key] != nil }

    /// A folder’s rows, folders first, each group sorted; empty for a folder the tree doesn’t have.
    public func children(of folder: FolderID = .root) -> [Node] {
        guard let index = folderIndex[folder] else { return [] }
        let contents = storage[index]
        var nodes: [Node] = []
        nodes.reserveCapacity(contents.sortedChildren.count + contents.sortedLeaves.count)
        for child in contents.sortedChildren { nodes.append(.folder(folderValue(child))) }
        for key in contents.sortedLeaves {
            nodes.append(.key(Leaf(key: key, name: contents.leaves[key] ?? Data(), folder: contents.id)))
        }
        return nodes
    }

    /// How many rows a folder has.
    public func childCount(of folder: FolderID = .root) -> Int {
        guard let index = folderIndex[folder] else { return 0 }
        return storage[index].sortedChildren.count + storage[index].sortedLeaves.count
    }

    /// A folder’s count and share, or nil when the tree doesn’t have it (any more).
    public func folder(_ id: FolderID) -> Folder? {
        folderIndex[id].map(folderValue)
    }

    /// A key’s row, or nil when the tree doesn’t have it.
    public func leaf(_ key: RedisKey) -> Leaf? {
        guard let index = keyFolders[key] else { return nil }
        return Leaf(key: key, name: storage[index].leaves[key] ?? Data(), folder: storage[index].id)
    }

    /// The folders a key is in, from the top down (the top itself left out): the ones to expand to show it.
    public func ancestors(of key: RedisKey) -> [FolderID] {
        guard let index = keyFolders[key] else { return [] }
        let segments = storage[index].id.segments
        return (0..<segments.count).map { FolderID(segments: Array(segments[...$0])) }
    }

    /// Every key under a folder, at any depth, in the order the rows show them (each folder’s folders, then its keys).
    public func keys(in folder: FolderID) -> [RedisKey] {
        guard let start = folderIndex[folder] else { return [] }
        var result: [RedisKey] = []
        result.reserveCapacity(storage[start].keyCount)
        appendKeys(of: start, to: &result)
        return result
    }

    private func appendKeys(of index: Int, to result: inout [RedisKey]) {
        for child in storage[index].sortedChildren { appendKeys(of: child, to: &result) }
        result += storage[index].sortedLeaves
    }

    /// The folders to expand when the tree is shown: from the top down, while a level holds a single folder and nothing
    /// else.
    public var foldersToExpand: [FolderID] {
        var result: [FolderID] = []
        var index = 0
        while storage[index].sortedLeaves.isEmpty, storage[index].sortedChildren.count == 1 {
            index = storage[index].sortedChildren[0]
            result.append(storage[index].id)
        }
        return result
    }

    /// The pattern that matches every key under a folder, for filtering on it or deleting its keys: its parts escaped
    /// (`*`, `?`, `[`, `]` and `\` get a backslash), each followed by the delimiter, then `*` (“user:1:*”). With
    /// several delimiters, all single bytes, the delimiter is a set of them (“user[:/]*”).
    ///
    /// Nil when no pattern matches exactly the folder’s keys: with several delimiters of which one is longer than a
    /// byte, or when the folder’s name opens a hash tag (`{`) it doesn’t close, so other keys’ tags could keep them out
    /// of the folder although the pattern matches them. The top’s pattern is `*`.
    public func pattern(for folder: FolderID) -> RedisPattern? {
        guard !folder.isRoot else { return .all }
        let delimiters = settings.effectiveDelimiters.map { Array($0.utf8) }
        let separator: [UInt8]
        if delimiters.count == 1 {
            separator = RedisPattern.escaped(Data(delimiters[0]))
        } else if delimiters.allSatisfy({ $0.count == 1 }) {
            separator = [RedisPattern.open] + delimiters.flatMap { [RedisPattern.backslash, $0[0]] } + [RedisPattern.close]
        } else {
            return nil
        }
        let joined = folder.segments.reduce(into: [UInt8]()) { $0 += $1 }
        if let open = joined.firstIndex(of: 0x7B), !joined[(open + 1)...].contains(0x7D) { return nil }
        var bytes: [UInt8] = []
        for segment in folder.segments {
            bytes += RedisPattern.escaped(segment)
            bytes += separator
        }
        bytes.append(RedisPattern.star)
        return RedisPattern(Data(bytes))
    }

    // MARK: Changing

    /// Adds keys, as a scan finds them; keys the tree has already are skipped (SCAN can return a key twice). Returns
    /// the folders whose rows changed, for the outline view to reload; every folder’s share changes too.
    @discardableResult
    public mutating func add(_ keys: some Sequence<RedisKey>) -> Set<FolderID> {
        var added: [Int: [RedisKey]] = [:]
        var grown = Set<Int>()
        for key in keys where keyFolders[key] == nil {
            insert(key, added: &added, grown: &grown)
        }
        let descending = settings.sortsDescending
        for (index, newKeys) in added {
            let names = storage[index].leaves
            var sorted = newKeys.map { ($0, names[$0] ?? Data()) }
            sorted.sort { Self.leafPrecedes($0, $1, descending) }
            storage[index].sortedLeaves = Self.merge(storage[index].sortedLeaves, names: names, with: sorted, descending: descending)
        }
        for index in grown { sortChildren(of: index) }
        return Set(added.keys.map { storage[$0].id }).union(grown.map { storage[$0].id })
    }

    /// Takes keys out, after they were deleted, renamed or expired; folders left empty go too. Returns the folders
    /// whose rows changed.
    @discardableResult
    public mutating func remove(_ keys: some Sequence<RedisKey>) -> Set<FolderID> {
        var removedLeaves: [Int: Set<RedisKey>] = [:]
        var shrunk = Set<Int>()
        for key in keys {
            guard let folder = keyFolders.removeValue(forKey: key) else { continue }
            storage[folder].leaves[key] = nil
            removedLeaves[folder, default: []].insert(key)
            var index = folder
            while index >= 0 {
                storage[index].keyCount -= 1
                let parent = storage[index].parent
                if index != 0, storage[index].keyCount <= 0 {
                    storage[parent].children[storage[index].id.name] = nil
                    folderIndex[storage[index].id] = nil
                    storage[index] = FolderStorage(id: storage[index].id, parent: parent, isLive: false)
                    shrunk.insert(parent)
                }
                index = parent
            }
        }
        var changed = Set<FolderID>()
        for (index, keys) in removedLeaves where storage[index].isLive {
            storage[index].sortedLeaves.removeAll { keys.contains($0) }
            changed.insert(storage[index].id)
        }
        for index in shrunk where storage[index].isLive {
            let live = storage[index].sortedChildren.filter { storage[$0].isLive }
            storage[index].sortedChildren = live
            changed.insert(storage[index].id)
        }
        return changed
    }

    /// Takes every key out.
    public mutating func removeAll() {
        storage = [FolderStorage(id: .root, parent: -1)]
        folderIndex = [.root: 0]
        keyFolders = [:]
    }

    // MARK: Building

    private mutating func insert(_ key: RedisKey, added: inout [Int: [RedisKey]], grown: inout Set<Int>) {
        let splitter = splitter
        key.bytes.withUnsafeBytes { buffer in
            let ranges = splitter.segments(of: buffer)
            var folder = 0
            storage[0].keyCount += 1
            for range in ranges.dropLast() {
                let name = Self.data(buffer, range)
                if let child = storage[folder].children[name] {
                    folder = child
                } else {
                    let child = storage.count
                    let id = FolderID(segments: storage[folder].id.segments + [name])
                    storage.append(FolderStorage(id: id, parent: folder))
                    storage[folder].children[name] = child
                    folderIndex[id] = child
                    grown.insert(folder)
                    folder = child
                }
                storage[folder].keyCount += 1
            }
            storage[folder].leaves[key] = Self.data(buffer, ranges[ranges.count - 1])
            keyFolders[key] = folder
            added[folder, default: []].append(key)
        }
    }

    private mutating func rebuild() {
        let keys = Array(keyFolders.keys)
        removeAll()
        splitter = RedisKeyTreeSplitter(settings: settings)
        add(keys)
    }

    private mutating func sortChildren(of index: Int) {
        let descending = settings.sortsDescending
        let children = storage[index].children.sorted { Self.namePrecedes($0.key, $1.key, descending) }
        storage[index].sortedChildren = children.map(\.value)
    }

    /// A folder’s sorted keys with more sorted keys merged in.
    private static func merge(_ old: [RedisKey], names: [RedisKey: Data], with new: [(RedisKey, Data)], descending: Bool) -> [RedisKey] {
        guard !old.isEmpty else { return new.map(\.0) }
        guard !new.isEmpty else { return old }
        let oldPairs = old.map { ($0, names[$0] ?? Data()) }
        var result: [RedisKey] = []
        result.reserveCapacity(old.count + new.count)
        var i = 0
        var j = 0
        while i < oldPairs.count, j < new.count {
            if leafPrecedes(new[j], oldPairs[i], descending) {
                result.append(new[j].0)
                j += 1
            } else {
                result.append(oldPairs[i].0)
                i += 1
            }
        }
        result += oldPairs[i...].map(\.0)
        result += new[j...].map(\.0)
        return result
    }

    private func folderValue(_ index: Int) -> Folder {
        let total = storage[0].keyCount
        let count = storage[index].keyCount
        return Folder(id: storage[index].id, keyCount: count, fraction: total > 0 ? Double(count) / Double(total) : 0)
    }

    private static func data(_ buffer: UnsafeRawBufferPointer, _ range: Range<Int>) -> Data {
        guard let base = buffer.baseAddress, !range.isEmpty else { return Data() }
        return Data(bytes: base + range.lowerBound, count: range.count)
    }

    // MARK: Order

    static func namePrecedes(_ a: Data, _ b: Data, _ descending: Bool) -> Bool {
        let order = RedisKeyTreeOrder.compare(a, b)
        return descending ? order > 0 : order < 0
    }

    static func leafPrecedes(_ a: (key: RedisKey, name: Data), _ b: (key: RedisKey, name: Data), _ descending: Bool) -> Bool {
        var order = RedisKeyTreeOrder.compare(a.name, b.name)
        if order == 0 { order = RedisKeyTreeOrder.compare(a.key.bytes, b.key.bytes) }
        return descending ? order > 0 : order < 0
    }
}

// MARK: Splitting

/// Splits names into the tree’s parts, as bytes.
struct RedisKeyTreeSplitter: Sendable {
    /// The delimiters’ bytes, longest first, so the longest one that matches wins.
    let delimiters: [[UInt8]]
    /// The delimiter, when there’s one and it’s a single byte (the usual “:”), for a faster search.
    let single: UInt8?
    let ignoredPrefixLength: Int

    init(settings: RedisKeyTree.Settings) {
        delimiters = settings.effectiveDelimiters.map { Array($0.utf8) }.sorted { $0.count > $1.count }
        single = delimiters.count == 1 && delimiters[0].count == 1 ? delimiters[0][0] : nil
        ignoredPrefixLength = min(max(settings.ignoredPrefixLength, 0), RedisKeyTree.Settings.maximumIgnoredPrefixLength)
    }

    /// The byte ranges of a name’s parts, at least one.
    func segments(of bytes: UnsafeRawBufferPointer) -> [Range<Int>] {
        let count = bytes.count
        // A hash tag: delimiters strictly between the first `{` and the first `}` after it don’t split, when there’s
        // something between them.
        var tagStart = -1
        var tagEnd = -1
        if let open = Self.firstIndex(of: 0x7B, in: bytes, from: 0), let close = Self.firstIndex(of: 0x7D, in: bytes, from: open + 1), close > open + 1 {
            tagStart = open
            tagEnd = close
        }
        var position = 0
        if ignoredPrefixLength > 0 {
            var characters = 0
            while position < count, characters < ignoredPrefixLength {
                position += 1
                while position < count, bytes[position] & 0xC0 == 0x80 { position += 1 }
                characters += 1
            }
        }
        var ranges: [Range<Int>] = []
        var start = 0
        while position < count {
            if position > tagStart, position < tagEnd {
                position = tagEnd
                continue
            }
            if let length = delimiterLength(in: bytes, at: position) {
                ranges.append(start..<position)
                start = position + length
                position = start
            } else {
                position += 1
            }
        }
        ranges.append(start..<count)
        return ranges
    }

    private func delimiterLength(in bytes: UnsafeRawBufferPointer, at position: Int) -> Int? {
        if let single { return bytes[position] == single ? 1 : nil }
        for delimiter in delimiters where position + delimiter.count <= bytes.count {
            var matches = true
            for (offset, byte) in delimiter.enumerated() where bytes[position + offset] != byte {
                matches = false
                break
            }
            if matches { return delimiter.count }
        }
        return nil
    }

    private static func firstIndex(of byte: UInt8, in bytes: UnsafeRawBufferPointer, from start: Int) -> Int? {
        var index = start
        while index < bytes.count {
            if bytes[index] == byte { return index }
            index += 1
        }
        return nil
    }
}

// MARK: Name order

/// The order people read names in, on bytes: letters without regard to case (ASCII), runs of digits by their value,
/// other bytes as they are; names that are the same to people go in byte order, so the order is total.
enum RedisKeyTreeOrder {
    /// -1, 0 or 1 as `a` comes before, is the same as, or comes after `b`.
    static func compare(_ a: Data, _ b: Data) -> Int {
        a.withUnsafeBytes { x in b.withUnsafeBytes { y in compare(x, y) } }
    }

    static func compare(_ x: UnsafeRawBufferPointer, _ y: UnsafeRawBufferPointer) -> Int {
        let n = x.count
        let m = y.count
        var i = 0
        var j = 0
        while i < n, j < m {
            let a = x[i]
            let b = y[j]
            if isDigit(a), isDigit(b) {
                var startA = i
                while startA < n, x[startA] == 0x30 { startA += 1 }
                var startB = j
                while startB < m, y[startB] == 0x30 { startB += 1 }
                var endA = startA
                while endA < n, isDigit(x[endA]) { endA += 1 }
                var endB = startB
                while endB < m, isDigit(y[endB]) { endB += 1 }
                let lengthA = endA - startA
                let lengthB = endB - startB
                if lengthA != lengthB { return lengthA < lengthB ? -1 : 1 }
                var k = 0
                while k < lengthA {
                    if x[startA + k] != y[startB + k] { return x[startA + k] < y[startB + k] ? -1 : 1 }
                    k += 1
                }
                i = endA
                j = endB
                continue
            }
            let foldedA = fold(a)
            let foldedB = fold(b)
            if foldedA != foldedB { return foldedA < foldedB ? -1 : 1 }
            i += 1
            j += 1
        }
        if i < n { return 1 }
        if j < m { return -1 }
        var k = 0
        while k < n, k < m {
            if x[k] != y[k] { return x[k] < y[k] ? -1 : 1 }
            k += 1
        }
        return n == m ? 0 : (n < m ? -1 : 1)
    }

    private static func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }

    private static func fold(_ byte: UInt8) -> UInt8 { byte >= 0x41 && byte <= 0x5A ? byte + 0x20 : byte }
}
