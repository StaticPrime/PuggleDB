import AppKit
import PuggleDBKit
import SwiftUI

/// A list's elements by index, 500 at a time (LRANGE), from the start or from an index jumped to: elements edited in
/// place by index (LSET), pushed at the head or the tail, taken off either end, and removed by value (LREM). Removing
/// the last elements deletes the key.
@Observable
final class RedisListValueModel: RedisCoreValueModel {
    nonisolated struct Row: Identifiable, Hashable, Sendable {
        let index: Int
        var value: Data
        var text: String
        var id: Int { index }
    }

    let context: RedisKeyContext
    private(set) var rows: [Row] = []
    /// The list's elements when the page was read.
    private(set) var length = 0
    /// The index the rows start at.
    private(set) var offset = 0
    var jumpText = ""
    var selection = Set<Int>()
    private(set) var isLoading = false
    var problem: String?
    /// The index being edited in place.
    var editing: Int?
    var editText = ""
    @ObservationIgnored private var task: Task<Void, Never>?

    init(context: RedisKeyContext) {
        self.context = context
        load()
    }

    private var service: RedisListKey? {
        context.session.map { RedisListKey(session: $0, database: context.database, key: context.key) }
    }

    var isEditing: Bool { editing != nil }
    var hasMore: Bool { offset + rows.count < length }

    // MARK: Reading

    /// The elements from an index (the start unless given).
    func load(from start: Int? = nil) {
        guard let service else { return }
        let from = max(start ?? offset, 0)
        isLoading = true
        task?.cancel()
        task = Task { [weak self] in
            do {
                let page = try await service.elements(from: from)
                self?.received(page, replacing: true)
            } catch {
                self?.failed(error)
            }
        }
    }

    /// Load More: the elements after the ones shown.
    func loadMore() {
        guard let service, hasMore, !isLoading else { return }
        isLoading = true
        let from = offset + rows.count
        task = Task { [weak self] in
            do {
                let page = try await service.elements(from: from)
                self?.received(page, replacing: false)
            } catch {
                self?.failed(error)
            }
        }
    }

    /// Jumps to the index typed (negative counts from the end): the elements from there.
    func jump() {
        let text = jumpText.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "")
        guard !text.isEmpty else {
            load(from: 0)
            return
        }
        guard let index = Int(text) else {
            problem = "“\(jumpText)” isn’t an index. Enter a number: 0 is the first element, -1 the last."
            return
        }
        let start = index < 0 ? max(length + index, 0) : index
        if start >= length, length > 0 {
            problem = "The list has \(length.formatted()) elements, so its last index is \((length - 1).formatted())."
            return
        }
        selection = [start]
        load(from: start)
    }

    private func received(_ page: RedisListPage, replacing: Bool) {
        isLoading = false
        problem = nil
        length = page.length
        let new = page.elements.map(makeRow)
        if replacing {
            offset = page.offset
            rows = new
            selection = selection.intersection(Set(new.map(\.index)))
        } else {
            rows += new
        }
    }

    private func failed(_ error: any Error) {
        isLoading = false
        if case RedisKeyError.keyNotFound = error {
            context.changed(.deleted)
            return
        }
        problem = context.message(for: error)
    }

    private func makeRow(_ element: RedisListElement) -> Row {
        Row(index: element.index, value: element.value, text: context.formatted(element.value, role: .listElement).summary(limit: 300))
    }

    func reload() {
        editing = nil
        load()
    }

    func formatChanged() {
        rows = rows.map { makeRow(RedisListElement(index: $0.index, value: $0.value)) }
    }

    func close() { task?.cancel() }

    var selectedValue: RedisFormattedValue? {
        guard selection.count == 1, let row = rows.first(where: { selection.contains($0.index) }) else { return nil }
        return context.formatted(row.value, role: .listElement)
    }

    // MARK: Editing

    /// Edits the element at an index: in place when it's short, else in the bigger editor.
    func beginEditing(_ index: Int) {
        guard let row = rows.first(where: { $0.index == index }) else { return }
        Task {
            guard let text = await RedisValueEditing.editText(for: row.value, role: .listElement, context: context) else { return }
            if text.count > 120 || text.contains(where: \.isNewline) || context.format.showsTree {
                openEditor(index, text: text)
            } else {
                editText = text
                editing = index
            }
        }
    }

    func openEditor(_ index: Int, text: String? = nil) {
        guard let row = rows.first(where: { $0.index == index }) else { return }
        Task {
            var initial = text
            if initial == nil { initial = await RedisValueEditing.editText(for: row.value, role: .listElement, context: context) }
            guard let initial else { return }
            RedisValueEditorSheet.show(title: "Edit Element \(index.formatted())", subtitle: "Element \(index.formatted()) of “\(context.key.quotedForMessage)”, "
                                       + "edited as \(context.format.displayName).", text: initial, over: redisPresentingWindow(context.hostWindow)) { text in
                await self.save(text, at: index)
            }
        }
    }

    func commitEdit() {
        guard let index = editing else { return }
        let text = editText
        Task {
            if let problem = await save(text, at: index) { self.problem = problem } else { editing = nil }
        }
    }

    func cancelEdit() { editing = nil }

    /// Sets the element at an index (LSET); returns what went wrong.
    func save(_ text: String, at index: Int) async -> String? {
        guard let service else { return "The connection isn’t connected." }
        guard let data = await RedisValueEditing.bytes(for: text, context: context) else { return nil }
        guard await context.confirm(.edit, "Save element \(index.formatted())?", "Its new value replaces the old one in “\(context.key.quotedForMessage)”.",
                                    "Save") else { return nil }
        do {
            try await service.set(data, at: index)
            if let position = rows.firstIndex(where: { $0.index == index }) {
                rows[position] = makeRow(RedisListElement(index: index, value: data))
            }
            context.changed(.valueChanged)
            return nil
        } catch {
            return context.message(for: error) ?? "The element wasn’t saved."
        }
    }

    // MARK: Adding

    /// Add Element… (⌘D): rows of elements, pushed at the tail or the head.
    func addElements() {
        guard context.readOnlyReason == nil else { return }
        let options = RedisListPushOptions()
        RedisElementsSheet.show(title: "Add Elements", message: "Elements pushed onto “\(context.key.quotedForMessage)”, in the order they’re listed. "
                                + RedisElementInput.note(for: context),
                                columns: [RedisRowsState.Column(title: "Element", placeholder: "value")], addTitle: "Push", over: redisPresentingWindow(context.hostWindow),
                                options: { RedisListPushOptionsView(options: options) }) { [weak self] rows in
            await self?.push(rows.map { $0[0] }, to: options.end) ?? nil
        }
    }

    /// Pushes elements at one end (LPUSHX or RPUSHX); returns what went wrong.
    func push(_ texts: [String], to end: RedisListEnd) async -> String? {
        guard let service else { return "The connection isn’t connected." }
        var values: [Data] = []
        for text in texts {
            guard let value = RedisElementInput.bytes(text, context: context) else { return "“\(text)” has an escape ASCII doesn’t read." }
            values.append(value)
        }
        guard await context.confirm(.edit, "Push \(values.count == 1 ? "an element" : "\(values.count) elements") onto “\(context.key.quotedForMessage)”?",
                                    end == .head ? "They go at the head, before index 0." : "They go at the tail, after the last element.", "Push") else { return nil }
        do {
            length = try await service.push(values, to: end)
            context.changed(.valueChanged)
            load(from: end == .head ? 0 : offset)
            return nil
        } catch {
            return context.message(for: error) ?? "The elements weren’t added."
        }
    }

    // MARK: Removing

    /// Remove Elements…: a number of elements taken off the head or the tail (LPOP or RPOP with a count).
    func removeFromEnd() {
        guard let service, context.readOnlyReason == nil else { return }
        Task {
            guard let (count, end) = await askForEnds() else { return }
            let removesAll = count >= length
            let title = "Remove \(count == 1 ? "an element" : "\(count.formatted()) elements") from the \(end == .head ? "head" : "tail")?"
            var message = "They’ll be taken off “\(context.key.quotedForMessage)”."
            if removesAll { message += " That’s every element, so Redis deletes the key too." }
            guard await context.confirm(.delete, title, message, "Remove") else { return }
            do {
                let popped = try await service.pop(count, from: end)
                if popped.keyDeleted {
                    context.changed(.deleted)
                    return
                }
                context.changed(.valueChanged)
                load(from: 0)
            } catch {
                problem = context.message(for: error)
            }
        }
    }

    private func askForEnds() async -> (Int, RedisListEnd)? {
        let alert = NSAlert()
        alert.messageText = "Remove Elements"
        alert.informativeText = "How many elements, from which end of “\(context.key.quotedForMessage)”?"
        let count = NSTextField(string: "1")
        count.frame = NSRect(x: 0, y: 0, width: 80, height: 24)
        let end = NSPopUpButton(frame: NSRect(x: 90, y: 0, width: 170, height: 26), pullsDown: false)
        end.addItems(withTitles: ["from the tail", "from the head"])
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 270, height: 26))
        accessory.addSubview(count)
        accessory.addSubview(end)
        alert.accessoryView = accessory
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = count
        guard await CollectionTabModel.confirm(alert, over: redisPresentingWindow(context.hostWindow)) else { return nil }
        guard let number = Int(count.stringValue.trimmingCharacters(in: .whitespaces)), number >= 1 else {
            problem = "Enter how many elements to remove: 1 or more."
            return nil
        }
        return (number, end.indexOfSelectedItem == 1 ? .head : .tail)
    }

    /// Delete Element… (and the Delete key): the selected element's value removed from the list (LREM): every element
    /// equal to it, or the first one only. Lists have no way to remove an element by its index.
    func deleteSelected() {
        guard let service, selection.count == 1, let row = rows.first(where: { selection.contains($0.index) }), context.readOnlyReason == nil else { return }
        Task {
            let choice = await RedisValueEditing.choose("Remove “\(row.text.prefix(68))” from the list?",
                                                        "Redis removes list elements by value: every element equal to this one, or the first from the head.",
                                                        buttons: ["Remove All Equal", "Remove the First", "Cancel"], over: redisPresentingWindow(context.hostWindow))
            guard let choice, choice < 2 else { return }
            guard await context.confirm(.delete, "Remove the element?", "It will be removed from “\(context.key.quotedForMessage)”.", "Remove") else { return }
            do {
                let removal = try await service.remove(row.value, count: choice == 0 ? 0 : 1)
                if removal.keyDeleted {
                    context.changed(.deleted)
                    return
                }
                selection = []
                context.changed(.valueChanged)
                load()
            } catch {
                problem = context.message(for: error)
            }
        }
    }

    func selectedText() -> String? {
        let chosen = rows.filter { selection.contains($0.index) }
        guard !chosen.isEmpty else { return nil }
        return chosen.map { context.formatted($0.value, role: .listElement).copyText }.joined(separator: "\n")
    }

    // MARK: The Value menu

    func canPerform(_ command: RedisValueCommand) -> Bool {
        let writable = context.readOnlyReason == nil && context.session != nil
        switch command {
        case .addElement: return writable
        case .deleteElements: return writable && selection.count == 1
        case .editValue:
            guard writable, selection.count == 1, let row = rows.first(where: { selection.contains($0.index) }) else { return false }
            return RedisValueEditing.whyNotEditable(row.value, role: .listElement, context: context) == nil
        case .copyValue: return !selection.isEmpty
        case .loadWholeValue, .saveValueToFile: return false
        }
    }

    func perform(_ command: RedisValueCommand) {
        switch command {
        case .addElement: addElements()
        case .deleteElements: deleteSelected()
        case .editValue: if let index = selection.first, selection.count == 1 { beginEditing(index) }
        case .copyValue: if let text = selectedText() { copyToPasteboard(text) }
        case .loadWholeValue, .saveValueToFile: break
        }
    }

    func title(for command: RedisValueCommand) -> String? {
        command == .deleteElements ? "Remove Element…" : nil
    }
}

/// Where Add Elements… pushes: the tail (after the last element) or the head.
@Observable
final class RedisListPushOptions {
    var end = RedisListEnd.tail
}

private struct RedisListPushOptionsView: View {
    @Bindable var options: RedisListPushOptions

    var body: some View {
        Picker("Push to", selection: $options.end) {
            Text("The tail (the end)").tag(RedisListEnd.tail)
            Text("The head (the start)").tag(RedisListEnd.head)
        }
        .pickerStyle(.radioGroup)
        .horizontalRadioGroupLayout()
    }
}

/// A list's elements as a table of index and element, with the selected one whole below it.
struct RedisListValueView: View {
    @Bindable var model: RedisListValueModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            RedisCollectionBar(count: RedisCollectionText.count(shown: model.rows.count, total: model.length, noun: "element", filtered: false)
                               + (model.offset > 0 ? ", from index \(model.offset.formatted())" : ""),
                               isLoading: model.isLoading) {
                TextField("Go to index", text: $model.jumpText)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .font(.code(11.5))
                    .frame(width: 96)
                    .onSubmit { model.jump() }
                    .help("Jump to an index: 0 is the first element, -1 the last. Return goes there.")
                    .accessibilityLabel("Go to index")
                BarButton(title: "Push", symbol: "plus", help: model.context.readOnlyReason ?? "Add Element… (⌘D)",
                          isDisabled: !model.canPerform(.addElement)) { model.addElements() }
                BarButton(symbol: "arrow.down.right.and.arrow.up.left", help: model.context.readOnlyReason ?? "Remove elements from the head or the tail…",
                          isDisabled: !model.canPerform(.addElement)) { model.removeFromEnd() }
                BarButton(symbol: "trash", help: model.context.readOnlyReason ?? "Remove Element…", isDisabled: !model.canPerform(.deleteElements)) {
                    model.deleteSelected()
                }
            }
            Divider()
            if let problem = model.problem {
                NoticeBar(text: problem) { model.problem = nil }
            }
            VSplitView {
                VStack(spacing: 0) {
                    table
                    if model.hasMore {
                        RedisLoadMoreBar(text: "Load More Elements", isLoading: model.isLoading) { model.loadMore() }
                    }
                }
                .frame(minHeight: 120, idealHeight: 420)
                RedisElementDetail(value: model.selectedValue, selectedCount: model.selection.count, noun: "element", settings: app.settings)
            }
        }
    }

    private var table: some View {
        Table(model.rows, selection: $model.selection) {
            TableColumn("Index") { row in
                Text(row.index.formatted()).font(.code(12)).foregroundStyle(Theme.textSecondary)
            }
            .width(min: 50, ideal: 70, max: 120)
            TableColumn("Element") { row in
                RedisInlineEditCell(text: row.text, isEditing: model.editing == row.index, editText: $model.editText,
                                    commit: model.commitEdit, cancel: model.cancelEdit)
            }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .contextMenu(forSelectionType: Int.self) { indexes in
            let writable = model.context.readOnlyReason == nil
            Button("Copy") {
                model.selection = indexes
                if let text = model.selectedText() { copyToPasteboard(text) }
            }
            if indexes.count == 1, let index = indexes.first {
                Divider()
                Button("Edit Element") { model.beginEditing(index) }.disabled(!writable)
                Button("Edit in Editor…") { model.openEditor(index) }.disabled(!writable)
                Divider()
                Button("Remove Element…") {
                    model.selection = indexes
                    model.deleteSelected()
                }
                .disabled(!writable)
            }
        } primaryAction: { indexes in
            if let index = indexes.first, indexes.count == 1, model.context.readOnlyReason == nil { model.beginEditing(index) }
        }
        .onDeleteCommand { model.deleteSelected() }
        .onCopyCommand { model.selectedText().map { [NSItemProvider(object: $0 as NSString)] } ?? [] }
        .accessibilityLabel("Elements")
    }
}
