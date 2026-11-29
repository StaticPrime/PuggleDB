import AppKit
import PuggleDBKit
import SwiftUI

/// A hash's fields, 500 at a time (HSCAN, with a pattern to find fields by name), with each field's own time to live on
/// Redis 7.4 and later: values edited in place (a long one in the bigger editor) keeping the field's time to live, times
/// to live set and removed, fields added and deleted. Deleting the last field deletes the key.
@Observable
final class RedisHashValueModel: RedisCoreValueModel {
    nonisolated struct Row: Identifiable, Hashable, Sendable {
        let field: Data
        var value: Data
        var ttl: RedisTTL?
        var fieldText: String
        var valueText: String
        var id: Data { field }
    }

    /// What's being edited in place.
    enum Edit: Equatable {
        case value(Data)
        case ttl(Data)
    }

    let context: RedisKeyContext
    private(set) var rows: [Row] = []
    /// The hash's fields when the page was read.
    private(set) var length = 0
    private(set) var nextCursor: String?
    var filterText = ""
    private(set) var appliedFilter = RedisPattern.all
    var selection = Set<Data>()
    private(set) var isLoading = false
    var problem: String?
    var editing: Edit?
    var editText = ""
    @ObservationIgnored private var task: Task<Void, Never>?

    init(context: RedisKeyContext) {
        self.context = context
        load()
    }

    private var service: RedisHashKey? {
        context.session.map { RedisHashKey(session: $0, database: context.database, key: context.key) }
    }

    /// Whether the server keeps a time to live for each field (Redis 7.4 and later).
    var supportsFieldTTL: Bool { context.connection.capabilities.hashFieldExpiration }
    var isEditing: Bool { editing != nil }

    // MARK: Reading

    /// The first page of fields (that match the filter).
    func load() {
        guard let service else { return }
        isLoading = true
        task?.cancel()
        let pattern = appliedFilter
        task = Task { [weak self] in
            do {
                let page = try await service.fields(matching: pattern)
                self?.received(page, replacing: true)
            } catch {
                self?.failed(error)
            }
        }
    }

    /// Load More: the next page.
    func loadMore() {
        guard let service, let cursor = nextCursor, !isLoading else { return }
        isLoading = true
        let pattern = appliedFilter
        task = Task { [weak self] in
            do {
                let page = try await service.fields(matching: pattern, after: cursor)
                self?.received(page, replacing: false)
            } catch {
                self?.failed(error)
            }
        }
    }

    private func received(_ page: RedisHashPage, replacing: Bool) {
        isLoading = false
        problem = nil
        length = page.length
        nextCursor = page.nextCursor
        let new = page.fields.map(makeRow)
        if replacing {
            rows = new
            selection = selection.intersection(Set(new.map(\.field)))
        } else {
            let known = Set(rows.map(\.field))
            rows += new.filter { !known.contains($0.field) }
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

    private func makeRow(_ field: RedisHashField) -> Row {
        Row(field: field.field, value: field.value, ttl: field.ttl,
            fieldText: context.formatted(field.field, role: .hashField).summary(limit: 200),
            valueText: context.formatted(field.value, role: .hashValue).summary(limit: 300))
    }

    func applyFilter() {
        let text = filterText.trimmingCharacters(in: .whitespaces)
        appliedFilter = text.isEmpty ? .all : RedisPattern(text: text)
        load()
    }

    func reload() {
        editing = nil
        load()
    }

    func formatChanged() {
        rows = rows.map { makeRow(RedisHashField(field: $0.field, value: $0.value, ttl: $0.ttl)) }
    }

    func close() { task?.cancel() }

    /// The selected field's value, whole, in the window's format.
    var selectedValue: RedisFormattedValue? {
        guard selection.count == 1, let row = rows.first(where: { selection.contains($0.field) }) else { return nil }
        return context.formatted(row.value, role: .hashValue)
    }

    // MARK: Editing values

    /// Edits a field's value: in place when it's short and on one line, else in the bigger editor.
    func beginEditing(_ field: Data) {
        guard let row = rows.first(where: { $0.field == field }) else { return }
        Task {
            guard let text = await RedisValueEditing.editText(for: row.value, role: .hashValue, context: context) else { return }
            if text.count > 120 || text.contains(where: \.isNewline) || context.format.showsTree {
                openEditor(field, text: text)
            } else {
                editText = text
                editing = .value(field)
            }
        }
    }

    /// Edit in Editor…: the field's value in the bigger editor.
    func openEditor(_ field: Data, text: String? = nil) {
        guard let row = rows.first(where: { $0.field == field }) else { return }
        Task {
            var initial = text
            if initial == nil { initial = await RedisValueEditing.editText(for: row.value, role: .hashValue, context: context) }
            guard let initial else { return }
            RedisValueEditorSheet.show(title: "Edit “\(row.fieldText)”", subtitle: "A field of “\(context.key.quotedForMessage)”, edited as "
                                       + "\(context.format.displayName). Its time to live is kept.", text: initial, over: redisPresentingWindow(context.hostWindow)) { text in
                await self.save(text, of: field)
            }
        }
    }

    /// Return in the cell: saves what's in the field.
    func commitEdit() {
        switch editing {
        case .value(let field)?:
            let text = editText
            Task {
                if let problem = await save(text, of: field) { self.problem = problem } else { editing = nil }
            }
        case .ttl(let field)?:
            commitTTL(field)
        case nil:
            break
        }
    }

    func cancelEdit() {
        editing = nil
    }

    /// Saves a field's new value (as the window's format writes it), keeping its time to live; returns what went wrong.
    func save(_ text: String, of field: Data) async -> String? {
        guard let service else { return "The connection isn’t connected." }
        guard let data = await RedisValueEditing.bytes(for: text, context: context) else { return nil }
        let name = rows.first { $0.field == field }?.fieldText ?? ""
        guard await context.confirm(.edit, "Save the field “\(name)”?", "Its new value replaces the old one in “\(context.key.quotedForMessage)”.",
                                    "Save") else { return nil }
        do {
            try await service.setValue(data, of: field)
            if let index = rows.firstIndex(where: { $0.field == field }) {
                rows[index].value = data
                rows[index].valueText = context.formatted(data, role: .hashValue).summary(limit: 300)
            }
            context.changed(.valueChanged)
            return nil
        } catch {
            return context.message(for: error) ?? "The value wasn’t saved."
        }
    }

    // MARK: Times to live

    /// Edits a field's time to live in place.
    func beginTTLEdit(_ field: Data) {
        guard supportsFieldTTL, let row = rows.first(where: { $0.field == field }) else { return }
        editText = row.ttl?.seconds.map(String.init) ?? ""
        editing = .ttl(field)
    }

    /// Saves the time-to-live field: empty for no limit, else seconds (0 deletes the field).
    private func commitTTL(_ field: Data) {
        guard let service else { return }
        let text = editText.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "")
        let name = rows.first { $0.field == field }?.fieldText ?? ""
        Task {
            do {
                let update: RedisHashTTLUpdate
                if text.isEmpty {
                    guard await context.confirm(.edit, "Make the field “\(name)” never expire?", "Its time to live will be removed.", "Remove") else { return }
                    update = try await service.removeTTL(of: [field])
                } else if let seconds = Int64(text), (0...RedisKeyOperations.maximumTTLSeconds).contains(seconds) {
                    if seconds == 0 {
                        guard await context.confirm(.delete, "Delete the field “\(name)” now?", "A time to live of 0 expires the field at once.",
                                                    "Delete Field") else { return }
                    } else {
                        guard await context.confirm(.edit, "Change the field’s time to live?",
                                                    "“\(name)” will expire in \(RedisBrowserText.duration(seconds: seconds, short: false)).", "Change") else { return }
                    }
                    update = try await service.setTTL(seconds: seconds, of: [field])
                } else {
                    problem = "A field’s time to live is a number of seconds from 1 to 2,147,483,647, or empty for no limit."
                    return
                }
                editing = nil
                if update.keyDeleted {
                    context.changed(.deleted)
                    return
                }
                if !update.deleted.isEmpty || !update.missing.isEmpty {
                    rows.removeAll { update.deleted.contains($0.field) || update.missing.contains($0.field) }
                    length -= update.deleted.count
                    context.changed(.valueChanged)
                }
                if let ttl = try await service.ttls(of: [field]).first, let index = rows.firstIndex(where: { $0.field == field }) {
                    rows[index].ttl = ttl
                }
            } catch {
                problem = context.message(for: error)
            }
        }
    }

    // MARK: Adding and deleting

    /// Add Field… (⌘D): rows of field, value and (on 7.4 and later) a time to live.
    func addFields() {
        guard context.readOnlyReason == nil else { return }
        var columns = [RedisRowsState.Column(title: "Field", placeholder: "name"), RedisRowsState.Column(title: "Value", placeholder: "value")]
        if supportsFieldTTL { columns.append(RedisRowsState.Column(title: "TTL (s)", placeholder: "none", width: 80)) }
        RedisElementsSheet.show(title: "Add Fields", message: "Fields added to “\(context.key.quotedForMessage)”. A field that’s there already gets the new value. "
                                + RedisElementInput.note(for: context),
                                columns: columns, addTitle: "Add", over: redisPresentingWindow(context.hostWindow), options: { EmptyView() }) { [weak self] rows in
            await self?.add(rows) ?? nil
        }
    }

    /// Adds the sheet's rows; returns what went wrong.
    func add(_ rows: [[String]]) async -> String? {
        guard let service else { return "The connection isn’t connected." }
        var fields: [RedisHashField] = []
        for row in rows {
            guard let field = RedisElementInput.bytes(row[0], context: context), let value = RedisElementInput.bytes(row[1], context: context) else {
                return "“\(row[0])” or its value has an escape ASCII doesn’t read."
            }
            var ttl: RedisTTL?
            if row.count > 2, !row[2].trimmingCharacters(in: .whitespaces).isEmpty {
                guard let seconds = Int64(row[2].trimmingCharacters(in: .whitespaces)), seconds >= 1, seconds <= RedisKeyOperations.maximumTTLSeconds else {
                    return "A field’s time to live is a number of seconds from 1 to 2,147,483,647, or empty for none."
                }
                ttl = .expires(milliseconds: seconds * 1000)
            }
            fields.append(RedisHashField(field: field, value: value, ttl: ttl))
        }
        guard await context.confirm(.edit, "Add \(fields.count == 1 ? "a field" : "\(fields.count) fields") to “\(context.key.quotedForMessage)”?",
                                    "Fields that are there already get the new values.", "Add") else { return nil }
        do {
            try await service.set(fields)
            context.changed(.valueChanged)
            load()
            return nil
        } catch {
            return context.message(for: error) ?? "The fields weren’t added."
        }
    }

    /// Delete Field… (and the Delete key): the selected fields deleted, after asking.
    func deleteSelected() {
        guard let service, !selection.isEmpty, context.readOnlyReason == nil else { return }
        let fields = rows.filter { selection.contains($0.field) }
        Task {
            let (title, message) = RedisCollectionText.deleteQuestion(noun: "field", names: fields.map(\.fieldText),
                                                                       removesAll: fields.count >= length, key: context.key)
            guard await context.confirm(.delete, title, message, fields.count == 1 ? "Delete Field" : "Delete Fields") else { return }
            do {
                let removal = try await service.delete(fields.map(\.field))
                if removal.keyDeleted {
                    context.changed(.deleted)
                    return
                }
                let removed = Set(fields.map(\.field))
                rows.removeAll { removed.contains($0.field) }
                length -= removal.removed
                selection = []
                context.changed(.valueChanged)
            } catch {
                problem = context.message(for: error)
            }
        }
    }

    // MARK: Copying

    /// The selected fields' values as shown (with their names, tab-separated), one per line; nil when none is selected.
    func selectedText(fieldsToo: Bool) -> String? {
        let chosen = rows.filter { selection.contains($0.field) }
        guard !chosen.isEmpty else { return nil }
        return chosen.map { row in
            let value = context.formatted(row.value, role: .hashValue).copyText
            return fieldsToo ? context.formatted(row.field, role: .hashField).copyText + "\t" + value : value
        }.joined(separator: "\n")
    }

    func copySelected(fieldsToo: Bool) {
        if let text = selectedText(fieldsToo: fieldsToo) { copyToPasteboard(text) }
    }

    // MARK: The Value menu

    func canPerform(_ command: RedisValueCommand) -> Bool {
        let writable = context.readOnlyReason == nil && context.session != nil
        switch command {
        case .addElement: return writable
        case .deleteElements: return writable && !selection.isEmpty
        case .editValue:
            guard writable, selection.count == 1, let row = rows.first(where: { selection.contains($0.field) }) else { return false }
            return RedisValueEditing.whyNotEditable(row.value, role: .hashValue, context: context) == nil
        case .copyValue: return !selection.isEmpty
        case .loadWholeValue, .saveValueToFile: return false
        }
    }

    func perform(_ command: RedisValueCommand) {
        switch command {
        case .addElement: addFields()
        case .deleteElements: deleteSelected()
        case .editValue: if let field = selection.first, selection.count == 1 { beginEditing(field) }
        case .copyValue: copySelected(fieldsToo: false)
        case .loadWholeValue, .saveValueToFile: break
        }
    }

    func title(for command: RedisValueCommand) -> String? {
        switch command {
        case .addElement: "Add Field…"
        case .deleteElements: selection.count > 1 ? "Delete \(selection.count) Fields…" : "Delete Field…"
        default: nil
        }
    }
}

/// A hash's fields as a table (field, value and, on Redis 7.4 and later, time to live), with the selected field's
/// value whole below it.
struct RedisHashValueView: View {
    @Bindable var model: RedisHashValueModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            RedisCollectionBar(filterPlaceholder: "Filter fields", filterText: $model.filterText, applyFilter: model.applyFilter,
                               count: RedisCollectionText.count(shown: model.rows.count, total: model.length, noun: "field",
                                                                filtered: !model.appliedFilter.matchesEverything),
                               isLoading: model.isLoading) {
                BarButton(title: "Add Field", symbol: "plus", help: model.context.readOnlyReason ?? "Add Field… (⌘D)",
                          isDisabled: !model.canPerform(.addElement)) { model.addFields() }
                BarButton(symbol: "trash", help: model.context.readOnlyReason ?? "Delete Field…", isDisabled: !model.canPerform(.deleteElements)) {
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
                    if model.nextCursor != nil {
                        RedisLoadMoreBar(text: "Load More Fields", isLoading: model.isLoading) { model.loadMore() }
                    }
                }
                .frame(minHeight: 120, idealHeight: 420)
                RedisElementDetail(value: model.selectedValue, selectedCount: model.selection.count, noun: "field", settings: app.settings)
            }
        }
    }

    /// The table, with a TTL column on servers that keep fields' times to live.
    @ViewBuilder private var table: some View {
        if model.supportsFieldTTL {
            Table(model.rows, selection: $model.selection) {
                fieldColumn
                valueColumn
                TableColumn("TTL") { row in
                    RedisInlineEditCell(text: RedisBrowserText.ttl(row.ttl), isEditing: model.editing == .ttl(row.field), editText: $model.editText,
                                        alignment: .trailing, font: .db(12), color: Theme.textSecondary,
                                        commit: model.commitEdit, cancel: model.cancelEdit)
                }
                .width(min: 56, ideal: 76, max: 120)
            }
            .modifier(RedisHashTableBehavior(model: model, menu: menu(for:)))
        } else {
            Table(model.rows, selection: $model.selection) {
                fieldColumn
                valueColumn
            }
            .modifier(RedisHashTableBehavior(model: model, menu: menu(for:)))
        }
    }

    private var fieldColumn: some TableColumnContent<RedisHashValueModel.Row, Never> {
        TableColumn("Field") { (row: RedisHashValueModel.Row) in
            Text(row.fieldText).font(.code(12)).lineLimit(1).truncationMode(.middle)
        }
        .width(min: 80, ideal: 140)
    }

    private var valueColumn: some TableColumnContent<RedisHashValueModel.Row, Never> {
        TableColumn("Value") { (row: RedisHashValueModel.Row) in
            RedisInlineEditCell(text: row.valueText, isEditing: model.editing == .value(row.field), editText: $model.editText,
                                commit: model.commitEdit, cancel: model.cancelEdit)
        }
        .width(min: 120, ideal: 240)
    }

    @ViewBuilder private func menu(for fields: Set<Data>) -> some View {
        let writable = model.context.readOnlyReason == nil
        Button("Copy Value") { model.selection = fields; model.copySelected(fieldsToo: false) }
        Button("Copy Field and Value") { model.selection = fields; model.copySelected(fieldsToo: true) }
        if fields.count == 1, let field = fields.first {
            Divider()
            Button("Edit Value") { model.beginEditing(field) }.disabled(!writable)
            Button("Edit in Editor…") { model.openEditor(field) }.disabled(!writable)
            if model.supportsFieldTTL {
                Button("Set Time to Live…") { model.beginTTLEdit(field) }.disabled(!writable)
            }
        }
        Divider()
        Button(fields.count > 1 ? "Delete \(fields.count) Fields…" : "Delete Field…") {
            model.selection = fields
            model.deleteSelected()
        }
        .disabled(!writable)
    }
}

/// The hash table's context menu, double-click, Delete key and ⌘C.
private struct RedisHashTableBehavior<Menu: View>: ViewModifier {
    let model: RedisHashValueModel
    let menu: (Set<Data>) -> Menu

    func body(content: Content) -> some View {
        content
            .tableStyle(.inset(alternatesRowBackgrounds: true))
            .contextMenu(forSelectionType: Data.self) { fields in
                menu(fields)
            } primaryAction: { fields in
                if let field = fields.first, fields.count == 1, model.context.readOnlyReason == nil { model.beginEditing(field) }
            }
            .onDeleteCommand { model.deleteSelected() }
            .onCopyCommand {
                model.selectedText(fieldsToo: false).map { [NSItemProvider(object: $0 as NSString)] } ?? []
            }
            .accessibilityLabel("Fields")
    }
}
