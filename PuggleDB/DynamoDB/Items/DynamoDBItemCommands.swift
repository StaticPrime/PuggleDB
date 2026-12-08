import AppKit
import PuggleDBKit
import UniformTypeIdentifiers

/// A value in a table tab's items: its row, where it is in the item (nil for the item itself), and the value.
struct DynamoDBItemCell {
    var rowID: String
    var path: DynamoDBAttributePath?
    var value: DynamoDBValue

    var isItem: Bool { path == nil }
}

/// What the tree, the table and the JSON view do with what's selected in them: copying, changing values and items, and
/// giving attributes to the builder. The views build their context menus from `menu()` and send the menu bar's item
/// commands (`ResultActions`) here. Items of a `DynamoDBItemList` can only be viewed and copied.
@MainActor
final class DynamoDBItemCommands: NSObject, NSMenuItemValidation {
    let source: any DynamoDBItemsSource
    /// The cells the next command acts on: the clicked ones for a context menu, otherwise the selection.
    var cells: [DynamoDBItemCell] = []

    init(source: any DynamoDBItemsSource) {
        self.source = source
    }

    /// The table's tab, which the commands that change items and the request go to.
    private var tab: DynamoDBTableTabModel? { source.itemsTab }
    private var window: NSWindow? { source.hostWindow }
    private var attributeCell: DynamoDBItemCell? { cells.first { !$0.isItem } }
    private var writable: Bool { source.allowsChanges }

    /// The rows the cells belong to, each once, in the view's order.
    var rows: [DynamoDBItemRow] {
        let ids = Set(cells.map(\.rowID))
        return source.rows.filter { ids.contains($0.id) }
    }

    /// Whether a path names a key attribute of the table, which every item keeps.
    private func isKey(_ path: DynamoDBAttributePath?) -> Bool {
        guard let path, path.isTopLevel else { return false }
        return source.keyNames.contains(path.attributeName)
    }

    // MARK: Menus

    /// The context menu: Attribute, Item and Copy submenus, Paste Items, the builder, and Refresh; for a list's items,
    /// View Item and Copy.
    func menu() -> NSMenu {
        guard let tab else { return listMenu() }
        let menu = NSMenu()
        let attribute = attributeCell
        let rows = rows
        let single = rows.count == 1 ? rows.first : nil
        menu.addItem(submenu("Attribute", [
            item("Edit Value…", #selector(editValue(_:)), "e", enabled: writable && attribute != nil && single?.state != .deleted),
            item("Add Attribute…", #selector(addField(_:)), "k", enabled: writable && single != nil && single?.state != .deleted),
            item("Rename Attribute…", #selector(renameField(_:)), enabled: writable && attribute.map { !isKey($0.path) && isNamed($0.path) } == true),
            item("Remove Attribute", #selector(removeField(_:)), enabled: writable && attribute.map { !isKey($0.path) } == true),
        ]))
        menu.addItem(submenu("Item", [
            item("Add Item…", #selector(addItem(_:)), "d", enabled: writable),
            item("Duplicate Item", #selector(duplicateDocument(_:)), enabled: writable && single != nil),
            item(rows.count > 1 ? "Delete \(rows.count) Items" : "Delete Item", #selector(deleteDocuments(_:)),
                 enabled: writable && !rows.isEmpty && rows.contains { $0.state != .deleted }),
            item("Revert Changes to Item", #selector(revertItems(_:)), enabled: rows.contains { $0.changeID != nil }),
            .separator(),
            item("View Item (JSON)…", #selector(viewDocument(_:)), enabled: single != nil),
            item("Edit Item (JSON)…", #selector(editDocument(_:)), "j", enabled: writable && single != nil && single?.state != .deleted),
        ]))
        menu.addItem(copySubmenu(attribute: attribute, rows: rows))
        menu.addItem(item("Paste Items", #selector(pasteDocuments(_:)), enabled: writable && Self.pastedItems() != nil))
        menu.addItem(.separator())
        let pathText = attribute?.path.map(DynamoDBPathText.text)
        menu.addItem(item(pathText.map { "Add “\($0)” to the Filter" } ?? "Add to the Filter", #selector(addFieldToQuery(_:)), enabled: attribute != nil))
        menu.addItem(item("Add to the Projection", #selector(addFieldToProjection(_:)), enabled: attribute != nil))
        menu.addItem(item(tab.showsBuilder ? "Hide Query Builder" : "Show Query Builder", #selector(toggleBuilder(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Refresh", #selector(refresh(_:))))
        return menu
    }

    /// A list's items can be viewed and copied.
    private func listMenu() -> NSMenu {
        let menu = NSMenu()
        let rows = rows
        menu.addItem(item("View Item (JSON)…", #selector(viewDocument(_:)), enabled: rows.count == 1))
        menu.addItem(.separator())
        menu.addItem(copySubmenu(attribute: attributeCell, rows: rows))
        return menu
    }

    private func copySubmenu(attribute: DynamoDBItemCell?, rows: [DynamoDBItemRow]) -> NSMenuItem {
        submenu("Copy", [
            item("Copy Value", #selector(copyValue(_:)), enabled: !cells.isEmpty),
            item("Copy Value as DynamoDB JSON", #selector(copyValueAsDynamoDBJSON(_:)), enabled: !cells.isEmpty),
            item("Copy Attribute", #selector(copyField(_:)), enabled: attribute != nil),
            item("Copy Attribute Path", #selector(copyFieldPath(_:)), enabled: attribute != nil),
            .separator(),
            item(rows.count > 1 ? "Copy \(rows.count) Items" : "Copy Item", #selector(copyDocuments(_:)), enabled: !rows.isEmpty),
            item("Copy as Plain JSON", #selector(copyItemsAsPlainJSON(_:)), enabled: !rows.isEmpty),
        ])
    }

    private func isNamed(_ path: DynamoDBAttributePath?) -> Bool {
        if case .name? = path?.elements.last { return true }
        return false
    }

    private func item(_ title: String, _ action: Selector, _ key: String = "", enabled: Bool = true) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: enabled ? action : nil, keyEquivalent: key)
        menuItem.target = self
        menuItem.isEnabled = enabled
        return menuItem
    }

    private func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        items.forEach(menu.addItem)
        parent.submenu = menu
        return parent
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { menuItem.action != nil }

    // MARK: Copying

    private func put(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Copy Value: strings and numbers as their text, everything else as plain JSON; one line per cell.
    @objc func copyValue(_ sender: Any?) {
        guard !cells.isEmpty else { return }
        put(cells.map { cell in
            switch cell.value {
            case .string(let text): text
            case .number(let number): number.text
            default: DynamoDBPlainJSON.text(cell.value)
            }
        }.joined(separator: "\n"))
    }

    @objc func copyValueAsDynamoDBJSON(_ sender: Any?) {
        guard !cells.isEmpty else { return }
        put(cells.map { DynamoDBJSON.text($0.value, pretty: cells.count == 1) }.joined(separator: "\n"))
    }

    /// Copy Attribute: `"name": {"S": "value"}`, as it sits in the item's DynamoDB JSON.
    @objc func copyField(_ sender: Any?) {
        let lines = cells.compactMap { cell -> String? in
            guard let path = cell.path, case .name(let name)? = path.elements.last else { return nil }
            return DynamoDBValueText.quoted(name) + ": " + DynamoDBJSON.text(cell.value)
        }
        if !lines.isEmpty { put(lines.joined(separator: ",\n")) }
    }

    @objc func copyFieldPath(_ sender: Any?) {
        let paths = cells.compactMap { $0.path.map(DynamoDBPathText.text) }
        if !paths.isEmpty { put(paths.joined(separator: "\n")) }
    }

    /// Copy Item: DynamoDB JSON, one item per line for several.
    @objc func copyDocuments(_ sender: Any?) {
        let items = rows.map(\.item)
        guard !items.isEmpty else { return }
        put(items.count == 1 ? DynamoDBJSON.text(items[0], pretty: true) : items.map { DynamoDBJSON.text($0) }.joined(separator: "\n"))
    }

    @objc func copyItemsAsPlainJSON(_ sender: Any?) {
        let items = rows.map(\.item)
        guard !items.isEmpty else { return }
        put(items.count == 1 ? DynamoDBPlainJSON.text(items[0], pretty: true) : items.map { DynamoDBPlainJSON.text($0) }.joined(separator: "\n"))
    }

    /// Items on the pasteboard: one DynamoDB JSON item, an array of them, or one per line.
    static func pastedItems() -> [DynamoDBItem]? {
        guard let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              text.first == "{" || text.first == "[" else { return nil }
        if let item = try? DynamoDBJSON.item(from: text), !item.isEmpty { return [item] }
        if text.first == "[", case .list(let values)? = try? DynamoDBJSON.value(from: "{\"L\": " + text + "}") {
            let items = values.compactMap(\.mapValue)
            return items.count == values.count && !items.isEmpty ? items : nil
        }
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let items = lines.compactMap { try? DynamoDBJSON.item(from: $0) }
        return items.count == lines.count && !items.isEmpty ? items : nil
    }

    /// Paste Items: each pasted item added as a pending change.
    @objc func pasteDocuments(_ sender: Any?) {
        guard writable, let tab else { return }
        guard let items = Self.pastedItems() else {
            tab.notice = .init(text: "The pasteboard has no items in DynamoDB JSON.", isError: true)
            return
        }
        for item in items { tab.addItem(item) }
        tab.notice = .init(text: items.count == 1 ? "1 item added. Submit to write it." : "\(items.count) items added. Submit to write them.",
                             isError: false)
    }

    // MARK: Items

    @objc func addItem(_ sender: Any?) { tab?.requestAdd() }

    @objc func viewDocument(_ sender: Any?) {
        guard let row = rows.first else { return }
        source.requestView(row)
    }

    @objc func editDocument(_ sender: Any?) {
        guard let row = rows.first else { return }
        source.requestEdit(row)
    }

    @objc func duplicateDocument(_ sender: Any?) {
        guard writable, let tab, let row = rows.first else { return }
        tab.selectedRowIDs = [row.id]
        tab.requestDuplicate()
    }

    /// Delete Item: the rows marked deleted, sent with the other changes.
    @objc func deleteDocuments(_ sender: Any?) {
        let targets = rows.filter { $0.state != .deleted }
        guard writable, let tab, !targets.isEmpty else { return }
        tab.deleteRows(targets)
    }

    @objc func revertItems(_ sender: Any?) {
        guard let tab else { return }
        for row in rows { tab.revert(row) }
    }

    // MARK: Attributes

    /// Edit Value: the value's type and text in a sheet.
    @objc func editValue(_ sender: Any?) {
        guard writable, let tab, let cell = attributeCell, let path = cell.path, let row = tab.row(cell.rowID) else { return }
        DynamoDBValueSheet.show(title: "Edit “\(DynamoDBPathText.text(path))”", name: nil, value: cell.value, keyType: keyType(path), over: window) { result in
            guard let value = result.value else { return }
            tab.setValue(value, at: path, in: row)
        }
    }

    /// Add Attribute: a new attribute of the item, or of the map or list selected.
    @objc func addField(_ sender: Any?) {
        guard writable, let tab, let row = rows.first else { return }
        var parent: DynamoDBAttributePath?
        if let cell = attributeCell, cell.rowID == row.id {
            switch cell.value {
            case .map, .list: parent = cell.path
            default: parent = cell.path.flatMap { DynamoDBAttributePath(elements: Array($0.elements.dropLast())) }
            }
        }
        let parentValue = parent.flatMap { DynamoDBExpressionEvaluator.value(at: $0, in: row.item) }
        let isList = if case .list? = parentValue { true } else { false }
        let place = parent.map { " to “\(DynamoDBPathText.text($0))”" } ?? ""
        DynamoDBValueSheet.show(title: isList ? "Add an Element" + place : "Add an Attribute" + place, name: isList ? nil : "",
                                value: .string(""), keyType: nil, over: window) { result in
            guard let value = result.value else { return }
            var path: DynamoDBAttributePath
            if case .list(let list)? = parentValue, let parent {
                path = parent.appending(index: list.count)
            } else {
                let name = result.name ?? ""
                path = parent.map { $0.appending(name) } ?? DynamoDBAttributePath(name)
                if DynamoDBExpressionEvaluator.value(at: path, in: row.item) != nil {
                    tab.notice = .init(text: "The item already has “\(DynamoDBPathText.text(path))”. Edit its value instead.", isError: true)
                    return
                }
            }
            tab.setValue(value, at: path, in: row)
        }
    }

    @objc func renameField(_ sender: Any?) {
        guard writable, let tab, let cell = attributeCell, let path = cell.path, !isKey(path), case .name(let name)? = path.elements.last,
              let row = tab.row(cell.rowID) else { return }
        Task {
            guard let newName = await askForText("Rename “\(name)”", "The attribute keeps its value under its new name.", value: name,
                                                 action: "Rename", over: window), !newName.isEmpty, newName != name else { return }
            tab.renameValue(at: path, to: newName, in: row)
        }
    }

    @objc func removeField(_ sender: Any?) {
        guard writable, let tab else { return }
        for cell in cells {
            guard let path = cell.path, !isKey(path), let row = tab.row(cell.rowID) else { continue }
            tab.removeValue(at: path, in: row)
        }
    }

    private func keyType(_ path: DynamoDBAttributePath) -> DynamoDBValueType? {
        guard isKey(path) else { return nil }
        return tab?.description?.type(ofAttribute: path.attributeName)
    }

    // MARK: The builder

    @objc func addFieldToQuery(_ sender: Any?) {
        for cell in cells {
            guard let path = cell.path else { continue }
            tab?.addFilterRow(path: DynamoDBPathText.text(path), value: cell.value)
        }
    }

    @objc func addFieldToProjection(_ sender: Any?) {
        for cell in cells {
            guard let path = cell.path else { continue }
            tab?.addProjection(path: DynamoDBPathText.text(path))
        }
    }

    @objc func toggleBuilder(_ sender: Any?) { tab?.showsBuilder.toggle() }

    @objc func refresh(_ sender: Any?) { tab?.refresh() }
}

// MARK: - Dragging attributes

extension QueryPartDrag {
    /// The prefix of a DynamoDB attribute's value in `valueJSON`, which keeps it apart from MongoDB's Extended JSON.
    nonisolated static let dynamoDBValuePrefix = "dynamodb:"

    /// An attribute dragged from a table tab's items: its path as `DynamoDBPathText` writes it, and its value in DynamoDB
    /// JSON.
    nonisolated static func dynamoDBAttribute(_ path: String, value: DynamoDBValue?) -> QueryPartDrag {
        QueryPartDrag(kind: .field, field: path, valueJSON: value.map { dynamoDBValuePrefix + DynamoDBJSON.text($0) })
    }

    /// The DynamoDB value dragged with an attribute.
    nonisolated var dynamoDBValue: DynamoDBValue? {
        guard let valueJSON, valueJSON.hasPrefix(Self.dynamoDBValuePrefix) else { return nil }
        return try? DynamoDBJSON.value(from: String(valueJSON.dropFirst(Self.dynamoDBValuePrefix.count)))
    }
}
