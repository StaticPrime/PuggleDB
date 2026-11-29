import AppKit
import Observation
import PuggleDBKit

/// The JSON editor's model: the document as an outline whose containers load as they're opened when the document is
/// big (over 1 KB, or over 200 members or items: the Kit's `content` sends a level at a time), numbers kept as the
/// server wrote them; editing a value at a path, adding a member or an item, deleting a path (deleting the root deletes
/// the key), copying a path or a value, and the whole document as text.
@MainActor
@Observable
final class RedisJSONModel: RedisModuleEditor {
    /// How the document shows: as an outline, or as text.
    enum Mode: String, CaseIterable, Identifiable {
        case tree = "Outline"
        case text = "Text"
        var id: Self { self }
    }

    /// A value in the outline: its type, its length, its value (a scalar, or a container loaded whole), and for a
    /// container the paths of the children loaded so far (nil until it's opened).
    struct Node: Equatable {
        var path: RedisJSONPath
        var type: RedisJSONDocumentType
        var length: Int?
        var value: RedisJSONDocumentValue?
        var children: [RedisJSONPath]?
    }

    /// A row of the outline.
    struct Row: Identifiable, Equatable {
        enum Kind: Equatable {
            case node(Node)
            /// A container's children still to load: “Show 500 more…”.
            case more(RedisJSONPath, remaining: Int)
            /// A container being opened.
            case loading(RedisJSONPath)
        }

        let kind: Kind
        let depth: Int

        var id: String {
            switch kind {
            case .node(let node): "n" + node.path.description
            case .more(let path, _): "m" + path.description
            case .loading(let path): "l" + path.description
            }
        }

        var path: RedisJSONPath {
            switch kind {
            case .node(let node): node.path
            case .more(let path, _), .loading(let path): path
            }
        }
    }

    /// The most children one opening of a container loads; more load with “Show more”.
    static let childPage = 500

    let context: RedisKeyContext
    var phase: RedisModulePhase = .loading
    var notice: RedisModuleNotice?
    var isWorking = false
    private(set) var mode: Mode = .tree

    /// The values loaded, by path.
    private(set) var nodes: [RedisJSONPath: Node] = [:]
    /// The containers open in the outline.
    private(set) var expanded: Set<RedisJSONPath> = [.root]
    /// Containers being opened.
    private(set) var loading: Set<RedisJSONPath> = []
    /// Whether the document came a level at a time (it's big), rather than whole.
    private(set) var isLazy = false
    /// Whether Load Whole Value was chosen: the document is read whole from then on.
    @ObservationIgnored private var readsWhole = false
    var selection: RedisJSONPath?

    /// The document as text, for the text view, and what's typed there.
    private(set) var documentText = ""
    var draftText = ""
    private(set) var isLoadingText = false

    /// The path syntax the server reads, for paths copied.
    private(set) var syntax = RedisJSONPathSyntax.jsonPath

    init(context: RedisKeyContext) {
        self.context = context
    }

    private func documents(_ session: any RedisSession) -> RedisJSONDocuments {
        let documents = RedisJSONDocuments(session: session, database: context.database)
        syntax = documents.syntax
        return documents
    }

    // MARK: Reading

    var root: Node? { nodes[.root] }

    func reload() async {
        let keep = expanded
        await read(replacing: phase != .ready) { session in
            try await self.readRoot(session, whole: self.readsWhole)
            // Containers that were open and came back unloaded open again, parents first.
            for path in keep.sorted(by: { $0.components.count < $1.components.count }) where path != .root {
                guard let node = self.nodes[path], node.type.isContainer else { continue }
                if node.children == nil { try await self.readChildren(of: path, session) }
            }
            self.expanded = keep.filter { self.nodes[$0] != nil }.union([.root])
            if let selection = self.selection, self.nodes[selection] == nil { self.selection = nil }
        }
        if mode == .text { await loadText() }
    }

    /// Loads the whole document at once, however big (Value ▸ Load Whole Value).
    func loadWhole() async {
        readsWhole = true
        await read(replacing: false) { session in
            try await self.readRoot(session, whole: true)
        }
    }

    private func readRoot(_ session: any RedisSession, whole: Bool) async throws {
        let content: RedisJSONDocumentContent
        do {
            content = try await documents(session).content(of: context.key, at: .root, loadWhole: whole)
        } catch RedisJSONDocumentError.notFound(let path) where path.isRoot {
            throw RedisModuleMissingKey()
        }
        nodes = [:]
        switch content {
        case .whole(let value):
            isLazy = false
            insert(value, at: .root)
        case .level(let level):
            isLazy = true
            insert(level)
        }
    }

    /// Adds a value loaded whole, and everything in it, to the outline.
    private func insert(_ value: RedisJSONDocumentValue, at path: RedisJSONPath) {
        var stack: [(RedisJSONDocumentValue, RedisJSONPath)] = [(value, path)]
        while let (value, path) = stack.popLast() {
            var node = Node(path: path, type: value.type, length: value.count, value: value)
            switch value {
            case .object(let members):
                node.children = members.map { path.appending(member: $0.name) }
                for member in members.reversed() { stack.append((member.value, path.appending(member: member.name))) }
            case .array(let items):
                node.children = items.indices.map { path.appending(index: $0) }
                for (index, item) in items.enumerated().reversed() { stack.append((item, path.appending(index: index))) }
            default:
                break
            }
            nodes[path] = node
        }
    }

    /// Adds one level of a container to the outline: its children, scalars with their values, containers unopened.
    private func insert(_ level: RedisJSONDocumentLevel, appending: Bool = false) {
        var parent = nodes[level.path] ?? Node(path: level.path, type: level.type, length: level.childCount)
        parent.type = level.type
        parent.length = level.childCount
        parent.value = nil
        let paths = level.children.map(\.path)
        parent.children = appending ? (parent.children ?? []) + paths : paths
        nodes[level.path] = parent
        for child in level.children {
            nodes[child.path] = Node(path: child.path, type: child.type, length: child.length, value: child.value,
                                     children: child.type.isContainer ? nil : [])
        }
    }

    private func readChildren(of path: RedisJSONPath, _ session: any RedisSession) async throws {
        guard let node = nodes[path] else { return }
        if (node.length ?? 0) > Self.childPage {
            let level = try await documents(session).level(of: context.key, at: path, range: 0..<Self.childPage)
            insert(level)
            return
        }
        switch try await documents(session).content(of: context.key, at: path) {
        case .whole(let value): insert(value, at: path)
        case .level(let level): insert(level)
        }
    }

    /// Opens or closes a container, loading its children the first time.
    func toggle(_ path: RedisJSONPath) async {
        if expanded.contains(path) {
            expanded.remove(path)
            return
        }
        await expand(path)
    }

    /// Opens a container, loading its children when they aren't loaded yet.
    func expand(_ path: RedisJSONPath) async {
        guard let node = nodes[path], node.type.isContainer else { return }
        expanded.insert(path)
        guard node.children == nil, !loading.contains(path) else { return }
        loading.insert(path)
        defer { loading.remove(path) }
        let loaded = await read(replacing: false) { session in try await self.readChildren(of: path, session) }
        if !loaded { expanded.remove(path) }
    }

    func collapse(_ path: RedisJSONPath) {
        expanded.remove(path)
    }

    /// Loads the next children of a container shown in part.
    func loadMoreChildren(of path: RedisJSONPath) async {
        guard let node = nodes[path], let loaded = node.children?.count, let total = node.length, loaded < total, !loading.contains(path) else { return }
        loading.insert(path)
        defer { loading.remove(path) }
        await read(replacing: false) { session in
            let level = try await self.documents(session).level(of: self.context.key, at: path, range: loaded..<min(total, loaded + Self.childPage))
            self.insert(level, appending: true)
        }
    }

    /// The outline's rows: the root, and the children of every open container, depth first, with a “Show more” row
    /// after a container shown in part.
    var rows: [Row] {
        guard let root else { return [] }
        enum Step {
            case node(RedisJSONPath, Int)
            case more(RedisJSONPath, remaining: Int, depth: Int)
        }
        var rows: [Row] = []
        var stack: [Step] = [.node(root.path, 0)]
        while let step = stack.popLast() {
            switch step {
            case .more(let path, let remaining, let depth):
                rows.append(Row(kind: .more(path, remaining: remaining), depth: depth))
            case .node(let path, let depth):
                guard let node = nodes[path] else { continue }
                rows.append(Row(kind: .node(node), depth: depth))
                guard node.type.isContainer, expanded.contains(path) else { continue }
                guard let children = node.children else {
                    if loading.contains(path) { rows.append(Row(kind: .loading(path), depth: depth + 1)) }
                    continue
                }
                if let total = node.length, total > children.count {
                    stack.append(.more(path, remaining: total - children.count, depth: depth + 1))
                }
                for child in children.reversed() { stack.append(.node(child, depth + 1)) }
            }
        }
        return rows
    }

    // MARK: Text

    /// Shows the outline or the text.
    func show(_ mode: Mode) async {
        guard mode != self.mode else { return }
        self.mode = mode
        if mode == .text { await loadText() }
    }

    /// Reads the whole document as text, laid out with two spaces (numbers as the server wrote them).
    func loadText() async {
        isLoadingText = true
        defer { isLoadingText = false }
        await read(replacing: false) { session in
            guard let text = try await self.documents(session).documentText(of: self.context.key) else { throw RedisModuleMissingKey() }
            let pretty = (try? RedisJSONDocumentValue(parsing: text))?.pretty(indent: 2) ?? text
            self.documentText = pretty
            self.draftText = pretty
        }
    }

    /// Why the text typed can't be saved, or nil (also nil when it's unchanged).
    var draftProblem: String? {
        guard draftText != documentText else { return nil }
        do {
            _ = try RedisJSONDocumentValue(parsing: draftText)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    var hasDraftChanges: Bool { draftText != documentText }

    /// Saves the text typed as the whole document.
    @discardableResult
    func saveDraft() async -> Bool {
        guard hasDraftChanges, draftProblem == nil else { return false }
        let saved = await setValue(at: .root, json: draftText)
        if saved { await loadText() }
        return saved
    }

    func revertDraft() {
        draftText = documentText
    }

    // MARK: Editing

    /// The value at a path, whole: from what's loaded, or read from the server when it came a level at a time.
    func wholeValue(at path: RedisJSONPath) async -> RedisJSONDocumentValue? {
        if let value = nodes[path]?.value { return value }
        var found: RedisJSONDocumentValue?
        await read(replacing: false) { session in
            found = try await self.documents(session).value(of: self.context.key, at: path)
            if found == nil { throw RedisJSONDocumentError.notFound(path) }
        }
        return found
    }

    /// Writes JSON text at a path (the root replaces the whole document); says whether it was written.
    @discardableResult
    func setValue(at path: RedisJSONPath, json text: String) async -> Bool {
        let value: RedisJSONDocumentValue
        do {
            value = try RedisJSONDocumentValue(parsing: text)
        } catch {
            notice = .error(error.localizedDescription)
            return false
        }
        let place = path.isRoot ? "the whole document" : path.description
        let made = await change(.edit, title: "Change \(place)?", message: "The new value is written to the production document.",
                                action: "Save") { session in
            guard try await self.documents(session).set(value, at: path, in: self.context.key) else {
                throw RedisJSONDocumentError.notFound(path.parent ?? .root)
            }
            return .saying(path.isRoot ? "Saved the document." : "Saved \(path.description).")
        }
        if made { await reload() }
        return made
    }

    /// Adds a member to the object at a path; refuses a name the object has already.
    @discardableResult
    func addMember(to path: RedisJSONPath, name: String, json text: String) async -> Bool {
        let value: RedisJSONDocumentValue
        do {
            value = try RedisJSONDocumentValue(parsing: text)
        } catch {
            notice = .error(error.localizedDescription)
            return false
        }
        if let node = nodes[path], let children = node.children, children.contains(path.appending(member: name)) {
            notice = .error(RedisJSONDocumentError.memberExists(name).localizedDescription)
            return false
        }
        let target = path.appending(member: name)
        let made = await change(.edit, title: "Add “\(name)” to \(path.isRoot ? "the document" : path.description)?",
                                message: "The member is added to the production document.", action: "Add") { session in
            guard try await self.documents(session).set(value, at: target, in: self.context.key, condition: .ifMissing) else {
                throw RedisJSONDocumentError.memberExists(name)
            }
            return .saying("Added \(target.description).")
        }
        if made {
            expanded.insert(path)
            await reload()
            selection = target
        }
        return made
    }

    /// Adds an item to the end of the array at a path.
    @discardableResult
    func appendItem(to path: RedisJSONPath, json text: String) async -> Bool {
        let value: RedisJSONDocumentValue
        do {
            value = try RedisJSONDocumentValue(parsing: text)
        } catch {
            notice = .error(error.localizedDescription)
            return false
        }
        var length = 0
        let made = await change(.edit, title: "Add an item to \(path.isRoot ? "the document" : path.description)?",
                                message: "The item is added to the end of the production array.", action: "Add") { session in
            length = try await self.documents(session).append([value], toArrayAt: path, in: self.context.key)
            return .saying("Added item \(max(0, length - 1)) to \(path.isRoot ? "the document" : path.description).")
        }
        if made {
            expanded.insert(path)
            await reload()
            selection = path.appending(index: max(0, length - 1))
        }
        return made
    }

    /// Deletes the value at a path, after asking; deleting the root deletes the key.
    @discardableResult
    func delete(_ path: RedisJSONPath) async -> Bool {
        let title = path.isRoot ? "Delete the whole document?" : "Delete \(path.description)?"
        let message = path.isRoot ? "Deleting the root deletes the key “\(context.key.text)”. It can’t be brought back." : "The value and everything in it can’t be brought back."
        let made = await change(.delete, title: title, message: message, action: "Delete") { session in
            let removal = try await self.documents(session).delete(at: path, in: self.context.key)
            if removal.keyDeleted { return .saying("Deleted the key “\(self.context.key.text)”.", keyDeleted: true) }
            if removal.removed == 0 { throw RedisJSONDocumentError.notFound(path) }
            return .saying("Deleted \(path.description).")
        }
        if made, phase == .ready {
            if selection.map({ $0 == path || $0.components.starts(with: path.components) }) == true { selection = path.parent }
            await reload()
        }
        return made
    }

    // MARK: Copying

    /// A path as the server reads it, for copying: JSONPath (`$.stock.count`) or a legacy path on JSON 1.
    func pathText(_ path: RedisJSONPath) -> String { path.text(syntax) }

    func copyPath(_ path: RedisJSONPath) {
        copy(pathText(path), saying: "the path")
    }

    /// Copies the value at a path as JSON laid out with two spaces (read whole first when it came a level at a time).
    func copyValue(_ path: RedisJSONPath) async {
        guard let value = await wholeValue(at: path) else { return }
        copy(value.type.isContainer ? value.pretty(indent: 2) : value.text, saying: "the value")
    }

    /// Writes the whole document to a file the person chooses.
    func saveToFile() async {
        guard let window = context.hostWindow ?? NSApp.mainWindow else { return }
        var text = ""
        let ok = await read(replacing: false) { session in
            guard let document = try await self.documents(session).documentText(of: self.context.key) else { throw RedisModuleMissingKey() }
            text = (try? RedisJSONDocumentValue(parsing: document))?.pretty(indent: 2) ?? document
        }
        guard ok else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = context.key.text.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-") + ".json"
        guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return }
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
            notice = .done("Saved the document to “\(url.lastPathComponent)”.")
        } catch {
            notice = .error("Couldn’t save the document: \(error.localizedDescription)")
        }
    }

    // MARK: Describing

    /// What a node's row says after its name: a scalar's value, or a container's size.
    func summary(of node: Node) -> String {
        switch node.type {
        case .object:
            let count = node.length ?? node.children?.count ?? 0
            return count == 0 ? "{}" : "{…}  " + RedisModuleFormat.count(count, "member", "members")
        case .array:
            let count = node.length ?? node.children?.count ?? 0
            return count == 0 ? "[]" : "[…]  " + RedisModuleFormat.count(count, "item", "items")
        default:
            guard let value = node.value else { return node.length.map { "string of \(RedisModuleFormat.count($0, "character", "characters"))" } ?? "" }
            let text = value.text
            return text.count > 300 ? String(text.prefix(300)) + "…" : text
        }
    }

    /// The selected node.
    var selectedNode: Node? { selection.flatMap { nodes[$0] } }

    /// What the status bar says about the document.
    var documentSummary: String {
        guard let root else { return "" }
        let kind: String
        switch root.type {
        case .object: kind = "An object of " + RedisModuleFormat.count(root.length ?? 0, "member", "members")
        case .array: kind = "An array of " + RedisModuleFormat.count(root.length ?? 0, "item", "items")
        default: kind = "A single \(root.type.rawValue)"
        }
        return kind + (isLazy ? ", loaded a level at a time as you open it" : "")
    }
}

// MARK: The Value menu

extension RedisJSONModel: RedisModuleValueCommands {
    func canPerform(_ command: RedisModuleValueCommand) -> Bool {
        guard phase == .ready else { return command == .refresh }
        switch command {
        case .addElement: return canEdit && (selectedNode ?? root).map { $0.type.isContainer } == true
        case .deleteElement, .editValue: return canEdit && selectedNode != nil
        case .copyValue: return selectedNode != nil
        case .loadWholeValue: return isLazy
        case .saveValueToFile, .refresh: return true
        }
    }

    func perform(_ command: RedisModuleValueCommand) {
        switch command {
        case .addElement:
            if let node = selectedNode ?? root, node.type.isContainer { RedisJSONSheets.add(to: node, in: self) }
        case .deleteElement:
            if let path = selection { Task { await delete(path) } }
        case .editValue:
            if let path = selection { Task { await RedisJSONSheets.edit(path, in: self) } }
        case .copyValue:
            if let path = selection { Task { await copyValue(path) } }
        case .loadWholeValue:
            Task { await loadWhole() }
        case .saveValueToFile:
            Task { await saveToFile() }
        case .refresh:
            Task { await reload() }
        }
    }

    func title(for command: RedisModuleValueCommand) -> String? {
        switch command {
        case .addElement: (selectedNode ?? root)?.type == .array ? "Add Item…" : "Add Member…"
        case .deleteElement: selection?.isRoot == true ? "Delete Document…" : "Delete Value…"
        case .editValue: "Edit Value…"
        case .saveValueToFile: "Save Document to File…"
        case .loadWholeValue: "Load Whole Document"
        default: nil
        }
    }
}
