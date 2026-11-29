import AppKit
import Observation
import PuggleDBKit

/// The vector set editor's model: what `VINFO` says, the elements in pages (in order with `VRANGE`, or a random sample
/// on servers without it), an element's vector and attributes (editable JSON), similarity searches by an element or a
/// pasted vector with a count and a filter, adding elements (the Kit repeats the set's quantization) and removing them
/// (the last removal deletes the key).
@MainActor
@Observable
final class RedisVectorSetModel: RedisModuleEditor {
    enum Pane: String, CaseIterable, Identifiable {
        case elements = "Elements"
        case search = "Similarity Search"
        var id: Self { self }
    }

    enum SearchMode: String, CaseIterable, Identifiable {
        case element = "By Element"
        case vector = "By Vector"
        var id: Self { self }
    }

    /// Elements per page.
    static let pageSize = 50

    let context: RedisKeyContext
    var phase: RedisModulePhase = .loading
    var notice: RedisModuleNotice?
    var isWorking = false
    var pane: Pane = .elements

    private(set) var info: RedisVectorSetInfo?

    // MARK: Elements

    private(set) var elements: [RedisVectorSetElement] = []
    private(set) var nextCursor: Data?
    /// Whether the elements are a random sample (servers without `VRANGE`).
    private(set) var isSample = false
    var selection: Set<Data> = []

    /// The element whose vector and attributes show.
    private(set) var detailName: Data?
    private(set) var vector: [Double]?
    private(set) var storedAttributes: String?
    var attributesDraft = ""
    private(set) var isLoadingDetail = false

    // MARK: Similarity search

    var searchMode = SearchMode.element
    var searchElement = "" {
        didSet { if searchElement != oldValue, searchElementData.map({ shownName($0) != searchElement }) == true { searchElementData = nil } }
    }
    /// The element searched for, as bytes, when it was chosen rather than typed.
    private(set) var searchElementData: Data?
    var searchVector = ""
    var searchCountText = "10"
    var searchFilter = ""
    /// The last search's results; nil before a search.
    private(set) var matches: [RedisVectorSetMatch]?

    init(context: RedisKeyContext) {
        self.context = context
    }

    private func sets(_ session: any RedisSession) -> RedisVectorSets {
        RedisVectorSets(session: session, database: context.database)
    }

    // MARK: Reading

    func reload() async {
        await read(replacing: phase != .ready) { session in
            guard let info = try await self.sets(session).info(of: self.context.key) else { throw RedisModuleMissingKey() }
            self.info = info
            let page = try await self.sets(session).elements(of: self.context.key, count: Self.pageSize)
            self.elements = page.elements
            self.nextCursor = page.nextCursor
            self.isSample = page.isSample
            self.selection = self.selection.intersection(Set(page.elements.map(\.name)))
        }
        if let name = detailName {
            if elements.contains(where: { $0.name == name }) || selection.contains(name) { await showDetail(of: name) } else { clearDetail() }
        }
    }

    func loadMore() async {
        guard let cursor = nextCursor else { return }
        await read(replacing: false) { session in
            let page = try await self.sets(session).elements(of: self.context.key, after: cursor, count: Self.pageSize)
            let known = Set(self.elements.map(\.name))
            self.elements += page.elements.filter { !known.contains($0.name) }
            self.nextCursor = page.nextCursor
        }
    }

    /// Shows the selected element's vector and attributes (when one element is selected).
    func selectionChanged() async {
        if selection.count == 1, let name = selection.first {
            if name != detailName { await showDetail(of: name) }
        } else {
            clearDetail()
        }
    }

    func showDetail(of name: Data) async {
        detailName = name
        isLoadingDetail = true
        defer { isLoadingDetail = false }
        await read(replacing: false) { session in
            let sets = self.sets(session)
            let values = try await sets.vector(of: name, in: self.context.key)
            let attributes = try await sets.attributes(of: name, in: self.context.key)
            guard self.detailName == name else { return }
            self.vector = values
            self.storedAttributes = attributes.map { String(decoding: $0, as: UTF8.self) }
            self.attributesDraft = Self.laidOut(self.storedAttributes ?? "")
        }
    }

    private func clearDetail() {
        detailName = nil
        vector = nil
        storedAttributes = nil
        attributesDraft = ""
    }

    /// Attributes laid out for editing: JSON with two spaces, or the text as it is.
    static func laidOut(_ text: String) -> String {
        guard !text.isEmpty, let value = try? RedisJSONDocumentValue(parsing: text) else { return text }
        return value.pretty(indent: 2)
    }

    // MARK: Attributes

    /// Why the attributes typed can't be saved, or nil.
    var attributesProblem: String? { Self.attributesProblem(attributesDraft) }

    static func attributesProblem(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        guard let value = try? RedisJSONDocumentValue(parsing: trimmed) else {
            return RedisJSONText.problem(trimmed).map { $0 + " Attributes must be a JSON object, such as {\"year\": 1999}." }
        }
        if case .object = value { return nil }
        return "Attributes must be a JSON object, such as {\"year\": 1999}, so filters can read them."
    }

    var hasAttributeChanges: Bool { attributesDraft != Self.laidOut(storedAttributes ?? "") }

    /// Saves the attributes typed for the element shown (empty removes them).
    @discardableResult
    func saveAttributes() async -> Bool {
        guard let name = detailName, attributesProblem == nil else { return false }
        let trimmed = attributesDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let compact = trimmed.isEmpty ? nil : (try? RedisJSONDocumentValue(parsing: trimmed))?.text ?? trimmed
        let shown = shownName(name)
        let made = await change(.edit, title: "Change the attributes of “\(shown)”?", message: "The element’s attributes change in the production set.",
                                action: "Save") { session in
            guard try await self.sets(session).setAttributes(compact, of: name, in: self.context.key) else {
                throw RedisError(message: "ERR The element “\(shown)” is no longer in the set.")
            }
            return .saying(compact == nil ? "Removed the attributes of “\(shown)”." : "Saved the attributes of “\(shown)”.")
        }
        if made { await reload() }
        return made
    }

    func revertAttributes() {
        attributesDraft = Self.laidOut(storedAttributes ?? "")
    }

    // MARK: Similarity search

    var searchCount: Int? {
        guard let count = RedisModuleInput.integer(searchCountText), (1...Int64(RedisVectorSetQuery.maximumCount)).contains(count) else { return nil }
        return Int(count)
    }

    var searchProblem: String? {
        if searchCount == nil { return "The number of results must be from 1 to 1,000." }
        if searchFilter.count > RedisVectorSetQuery.maximumFilterLength { return "A filter can be at most 2,048 characters long." }
        switch searchMode {
        case .element: if searchElement.isEmpty, searchElementData == nil { return "Enter the element to find similar elements to." }
        case .vector:
            do {
                let vector = try RedisVectorSetVector(parsing: searchVector)
                if let info, vector.dimension != (info.projectionInputDimension ?? info.dimension) {
                    return RedisVectorSetError.dimensionMismatch(expected: info.projectionInputDimension ?? info.dimension, found: vector.dimension).localizedDescription
                }
            } catch {
                return searchVector.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Paste the vector’s numbers." : error.localizedDescription
            }
        }
        return nil
    }

    /// Finds the elements most similar to the element or vector given.
    func search() async {
        if let problem = searchProblem {
            notice = .error(problem)
            return
        }
        let target: RedisVectorSetQuery.Target
        switch searchMode {
        case .element:
            do {
                target = .element(try searchElementData ?? RedisModuleInput.bytes(searchElement, format: context.format))
            } catch {
                notice = .error(OpenConnection.message(error))
                return
            }
        case .vector:
            guard let vector = try? RedisVectorSetVector(parsing: searchVector) else { return }
            target = .vector(vector)
        }
        let filter = searchFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = RedisVectorSetQuery(target: target, count: searchCount ?? 10, withScores: true, withAttributes: true,
                                        filter: filter.isEmpty ? nil : filter)
        notice = nil
        await read(replacing: false) { session in
            self.matches = try await self.sets(session).similar(in: self.context.key, query)
        }
    }

    /// Searches for the elements most similar to one of the set's.
    func findSimilar(to name: Data) async {
        pane = .search
        searchMode = .element
        searchElement = shownName(name)
        searchElementData = name
        await search()
    }

    func clearSearch() {
        matches = nil
    }

    // MARK: Adding and removing

    /// Adds an element (or changes one there already); says whether it was sent.
    @discardableResult
    func addElement(name: Data, vector: RedisVectorSetVector, attributes: String?) async -> Bool {
        let shown = shownName(name)
        let made = await change(.edit, title: "Add “\(shown)” to “\(context.key.text)”?", message: "The element is added to the production set.",
                                action: "Add Element") { session in
            let added = try await self.sets(session).add(RedisVectorSetNewElement(name: name, vector: vector, attributes: attributes), to: self.context.key)
            return .saying(added ? "Added “\(shown)”." : "“\(shown)” was in the set already; its vector and attributes changed.")
        }
        if made {
            await reload()
            selection = [name]
            await showDetail(of: name)
        }
        return made
    }

    /// Removes elements, after asking; the last removal deletes the key.
    @discardableResult
    func remove(_ names: [Data]) async -> Bool {
        guard !names.isEmpty else { return false }
        let what = names.count == 1 ? "“\(shownName(names[0]))”" : "\(names.count.formatted()) elements"
        let last = (info?.size ?? 0) <= names.count
        let made = await change(.delete, title: "Remove \(what)?",
                                message: last ? "These are the set’s last elements, so the key “\(context.key.text)” is deleted too." : "Removed elements can’t be brought back.",
                                action: "Remove") { session in
            let removal = try await self.sets(session).remove(names, from: self.context.key)
            if removal.keyDeleted { return .saying("Removed the last elements, so the key “\(self.context.key.text)” is gone.", keyDeleted: true) }
            return .saying("Removed \(RedisModuleFormat.count(removal.removed, "element", "elements")).")
        }
        if made, phase == .ready {
            selection.subtract(names)
            if let detail = detailName, names.contains(detail) { clearDetail() }
            await reload()
        }
        return made
    }

    // MARK: Describing

    /// An element's name as the Format menu shows it.
    func shownName(_ name: Data) -> String {
        context.formatted(name, role: .vectorSetElement).summary(limit: 200)
    }

    /// Attributes on one line, for a cell.
    static func attributesSummary(_ data: Data?) -> String {
        guard let data else { return "" }
        let text = String(decoding: data, as: UTF8.self)
        return (try? RedisJSONDocumentValue(parsing: text))?.text ?? text
    }

    var facts: [RedisModuleFact] {
        guard let info else { return [] }
        var facts = [RedisModuleFact("Elements", info.size.formatted()),
                     RedisModuleFact("Dimensions", info.projectionInputDimension.map { "\($0.formatted()), stored as \(info.dimension.formatted())" } ?? info.dimension.formatted(),
                                     help: info.projectionInputDimension == nil ? "Numbers in each vector" : "Vectors are projected down to fewer dimensions as they’re added"),
                     RedisModuleFact("Quantization", Self.name(of: info), help: "How each vector is stored")]
        if let links = info.hnswM { facts.append(RedisModuleFact("Links", links.formatted(), help: "Links per node in the set’s HNSW graph (M)")) }
        if let level = info.maxLevel { facts.append(RedisModuleFact("Graph Levels", (level + 1).formatted())) }
        if let attributes = info.attributesCount { facts.append(RedisModuleFact("With Attributes", attributes.formatted())) }
        return facts
    }

    static func name(of info: RedisVectorSetInfo) -> String {
        switch info.quantization {
        case .none?: "32-bit floats (none)"
        case .int8?: "8-bit integers"
        case .binary?: "Binary, a bit a dimension"
        case nil: info.quantizationName
        }
    }

    /// What the status bar says about the elements shown.
    var elementsSummary: String {
        let total = info?.size ?? elements.count
        if isSample { return "\(elements.count.formatted()) of \(RedisModuleFormat.count(total, "element", "elements")), picked at random" }
        return elements.count >= total ? RedisModuleFormat.count(total, "element", "elements") : "\(elements.count.formatted()) of \(RedisModuleFormat.count(total, "element", "elements"))"
    }

    /// The vector shown, as text: `[0.1, 0.2, …]`.
    var vectorText: String {
        guard let vector else { return "" }
        return "[" + vector.map { RedisArgument.text($0) }.joined(separator: ", ") + "]"
    }

    /// Writes the shown vector to a file the person chooses.
    func saveVector() async {
        guard let name = detailName, vector != nil, let window = context.hostWindow ?? NSApp.mainWindow else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = shownName(name).replacingOccurrences(of: "/", with: "-") + " vector.json"
        guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return }
        do {
            try Data(vectorText.utf8).write(to: url, options: .atomic)
            notice = .done("Saved the vector to “\(url.lastPathComponent)”.")
        } catch {
            notice = .error("Couldn’t save the vector: \(error.localizedDescription)")
        }
    }
}

// MARK: The Value menu

extension RedisVectorSetModel: RedisModuleValueCommands {
    func canPerform(_ command: RedisModuleValueCommand) -> Bool {
        guard phase == .ready else { return command == .refresh }
        switch command {
        case .addElement: return canEdit
        case .deleteElement: return canEdit && !selection.isEmpty
        case .editValue: return canEdit && detailName != nil
        case .copyValue, .saveValueToFile: return vector != nil
        case .refresh: return true
        case .loadWholeValue: return false
        }
    }

    func perform(_ command: RedisModuleValueCommand) {
        switch command {
        case .addElement: RedisVectorSetSheets.addElement(self)
        case .deleteElement: Task { await remove(elements.filter { selection.contains($0.name) }.map(\.name)) }
        case .editValue: pane = .elements
        case .copyValue: copy(vectorText, saying: "the vector")
        case .saveValueToFile: Task { await saveVector() }
        case .refresh: Task { await reload() }
        case .loadWholeValue: break
        }
    }

    func title(for command: RedisModuleValueCommand) -> String? {
        switch command {
        case .addElement: "Add Element…"
        case .deleteElement: selection.count > 1 ? "Remove Elements…" : "Remove Element…"
        case .editValue: "Edit Attributes"
        case .copyValue: "Copy Vector"
        case .saveValueToFile: "Save Vector to File…"
        default: nil
        }
    }
}
