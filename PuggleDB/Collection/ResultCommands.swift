import AppKit
import PuggleDBKit

/// A value in the results: its document (by index on the page), where it is in the document (an empty path is the
/// document itself), and the value.
struct ResultCell {
    var documentIndex: Int
    var path: FieldPath
    var value: BSONValue

    var isDocument: Bool { path.isEmpty }
}

/// What the tree and the table do with what's selected in them: copying, changing values and documents, and giving
/// fields to the visual query builder. Both views build their context menus from `menuItems(for:)`.
@MainActor
final class ResultCommands: NSObject, NSMenuItemValidation {
    let model: CollectionTabModel
    /// The cells the next command acts on: the clicked ones for a context menu, otherwise the selection.
    var cells: [ResultCell] = []

    init(model: CollectionTabModel) {
        self.model = model
    }

    private var window: NSWindow? { model.hostWindow }
    private var first: ResultCell? { cells.first }
    private var fieldCell: ResultCell? { cells.first { !$0.isDocument } }

    /// The documents the cells belong to, each once, in page order.
    var documents: [BSONDocument] {
        let indexes = Set(cells.map(\.documentIndex)).sorted()
        return indexes.compactMap { model.documents.indices.contains($0) ? model.documents[$0] : nil }
    }

    // MARK: Menus

    /// The context menu for the cells: Field, Document and Copy submenus, Paste, the query builder, and Refresh.
    func menu(includingColumns columnItems: [NSMenuItem] = []) -> NSMenu {
        let menu = NSMenu()
        let writable = !model.isReadOnly
        let field = submenu("Field", [
            item("Edit Value / Type…", #selector(editValue(_:)), "e", enabled: writable && fieldCell != nil),
            item("Remove Field…", #selector(removeField(_:)), enabled: writable && fieldCell.map { $0.path.dotted != "_id" } == true),
            item("Rename Field…", #selector(renameField(_:)), enabled: writable && fieldCell.map { $0.path.dotted != "_id" && Int($0.path.last ?? "") == nil } == true),
            item("Add Field / Value…", #selector(addField(_:)), "k", enabled: writable && first != nil),
        ])
        let document = submenu("Document", [
            item("Insert Document…", #selector(insertDocument(_:)), "d", enabled: writable),
            item("Duplicate Document", #selector(duplicateDocument(_:)), enabled: writable && documents.count == 1),
            item("Delete Document…", #selector(deleteDocuments(_:)), enabled: writable && !documents.isEmpty),
            .separator(),
            item("View Document (JSON)…", #selector(viewDocument(_:)), enabled: !documents.isEmpty),
            item("Edit Document (JSON)…", #selector(editDocument(_:)), "j", enabled: writable && documents.count == 1),
        ])
        let copy = submenu("Copy", [
            item("Copy Value", #selector(copyValue(_:)), enabled: first != nil),
            item("Copy Value as Text", #selector(copyValueAsText(_:)), enabled: cells.contains { CopyText.hasRawValue($0.value) }),
            item("Copy Field", #selector(copyField(_:)), enabled: fieldCell != nil),
            item("Copy Field Name", #selector(copyFieldName(_:)), enabled: fieldCell != nil),
            item("Copy Field Path", #selector(copyFieldPath(_:)), enabled: fieldCell != nil),
            .separator(),
            item(documents.count > 1 ? "Copy \(documents.count) Documents" : "Copy Document", #selector(copyDocuments(_:)),
                 enabled: !documents.isEmpty),
            item("Copy Documents as Extended JSON", #selector(copyDocumentsAsExtendedJSON(_:)), enabled: !documents.isEmpty),
        ])
        [field, document].forEach(menu.addItem)
        if !columnItems.isEmpty {
            menu.addItem(submenu("Column", columnItems))
        }
        menu.addItem(copy)
        menu.addItem(item("Paste Documents", #selector(pasteDocuments(_:)), enabled: writable && Self.pastedDocuments() != nil))
        menu.addItem(.separator())
        let path = fieldCell?.path.dotted
        menu.addItem(item(path.map { "Add “\($0)” to the Query" } ?? "Add to the Query", #selector(addFieldToQuery(_:)), enabled: fieldCell != nil))
        menu.addItem(item("Add to the Projection", #selector(addFieldToProjection(_:)), enabled: fieldCell != nil))
        menu.addItem(item("Sort by This Field", #selector(addFieldToSort(_:)), enabled: fieldCell != nil))
        menu.addItem(item(model.showsBuilder ? "Hide Visual Query Builder" : "Show Visual Query Builder", #selector(toggleBuilder(_:)), "b"))
        menu.addItem(.separator())
        menu.addItem(item("Refresh View", #selector(refreshView(_:)), "r"))
        menu.addItem(item("Refresh Document", #selector(refreshDocument(_:)), enabled: documents.count == 1))
        return menu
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

    @objc func copyValue(_ sender: Any?) {
        guard let text = CopyText.lines(cells.map(\.value), raw: false) else { return }
        put(text)
    }

    @objc func copyValueAsText(_ sender: Any?) {
        let text = CopyText.lines(cells.map(\.value), raw: true) ?? CopyText.lines(cells.map(\.value), raw: false)
        if let text { put(text) }
    }

    @objc func copyField(_ sender: Any?) {
        let lines = cells.filter { !$0.isDocument }.map { cell in
            ShellSyntax.format(.document(BSONDocument(elements: [BSONElement(key: cell.path.last ?? "", value: cell.value)])))
        }
        guard !lines.isEmpty else { return }
        put(lines.joined(separator: "\n"))
    }

    @objc func copyFieldName(_ sender: Any?) {
        let names = cells.compactMap { $0.path.last }
        guard !names.isEmpty else { return }
        put(names.joined(separator: "\n"))
    }

    @objc func copyFieldPath(_ sender: Any?) {
        let paths = cells.filter { !$0.isDocument }.map(\.path.dotted)
        guard !paths.isEmpty else { return }
        put(paths.joined(separator: "\n"))
    }

    @objc func copyDocuments(_ sender: Any?) {
        guard !documents.isEmpty else { return }
        put(CopyText.documents(documents))
    }

    /// Canonical Extended JSON, one document per line, for tools that read JSON rather than shell syntax.
    @objc func copyDocumentsAsExtendedJSON(_ sender: Any?) {
        guard !documents.isEmpty else { return }
        put(documents.map { ExtendedJSON.canonicalString($0) }.joined(separator: "\n"))
    }

    // MARK: Pasting

    /// Documents on the pasteboard: one document, or several in a list, in shell syntax or Extended JSON.
    static func pastedDocuments() -> [BSONDocument]? {
        guard let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              text.hasPrefix("{") || text.hasPrefix("[") else { return nil }
        if let document = try? ShellSyntax.parseDocument(text) { return [document] }
        if case .array(let elements)? = try? ShellSyntax.parseValue(text) {
            let documents = elements.compactMap(\.documentValue)
            return documents.count == elements.count && !documents.isEmpty ? documents : nil
        }
        // Documents one after another, as Copy Document writes several.
        let documents = text.components(separatedBy: "\n\n").compactMap { try? ShellSyntax.parseDocument($0) }
        return documents.isEmpty ? nil : documents
    }

    /// Inserts the pasted documents. One whose `_id` is already in the collection goes in with a new ObjectId instead.
    @objc func pasteDocuments(_ sender: Any?) {
        guard !model.isReadOnly, let documents = Self.pastedDocuments() else { return }
        Task { await model.paste(documents) }
    }

    // MARK: Documents

    @objc func insertDocument(_ sender: Any?) { model.requestInsert() }

    @objc func viewDocument(_ sender: Any?) {
        guard !documents.isEmpty else { return }
        DocumentEditorWindow.view(documents, of: model, over: window)
    }

    @objc func editDocument(_ sender: Any?) {
        guard let document = documents.first, documents.count == 1, !model.isReadOnly else { return }
        DocumentEditorWindow.edit(document, of: model, over: window)
    }

    @objc func duplicateDocument(_ sender: Any?) {
        guard let document = documents.first, !model.isReadOnly else { return }
        Task { await model.duplicate(document) }
    }

    @objc func deleteDocuments(_ sender: Any?) {
        model.selectedDocuments = documents
        model.requestDelete()
    }

    @objc func refreshView(_ sender: Any?) { model.refresh() }

    @objc func refreshDocument(_ sender: Any?) {
        guard let document = documents.first else { return }
        Task { await model.reloadDocument(document) }
    }

    // MARK: Fields

    @objc func editValue(_ sender: Any?) {
        guard let cell = fieldCell, !model.isReadOnly else { return }
        FieldOperationSheet.show(.editValue, cell: cell, model: model, over: window)
    }

    @objc func addField(_ sender: Any?) {
        guard let cell = first, !model.isReadOnly else { return }
        // A field goes in the object that was clicked, or beside the field that was clicked.
        var parent = cell
        if !cell.isDocument, cell.value.documentValue == nil {
            parent.path = FieldPath(Array(cell.path.keys.dropLast()))
        }
        FieldOperationSheet.show(.addField, cell: parent, model: model, over: window)
    }

    @objc func renameField(_ sender: Any?) {
        guard let cell = fieldCell, !model.isReadOnly else { return }
        FieldOperationSheet.show(.renameField, cell: cell, model: model, over: window)
    }

    @objc func removeField(_ sender: Any?) {
        guard let cell = fieldCell, !model.isReadOnly, cell.path.dotted != "_id" else { return }
        FieldOperationSheet.show(.removeField, cell: cell, model: model, over: window)
    }

    // MARK: The query builder

    /// The field's path as a query names it: array positions left out, so it matches inside any element.
    private func queryPath(_ cell: ResultCell) -> String {
        guard model.documents.indices.contains(cell.documentIndex) else { return cell.path.dotted }
        return cell.path.withoutArrayIndexes(in: model.documents[cell.documentIndex]).dotted
    }

    @objc func addFieldToQuery(_ sender: Any?) {
        let fields = cells.filter { !$0.isDocument }
        guard !fields.isEmpty else { return }
        model.showsBuilder = true
        for cell in fields {
            model.drop(.field(queryPath(cell), value: cell.value), on: .end(group: model.builder.root.id))
        }
    }

    @objc func addFieldToProjection(_ sender: Any?) {
        model.showsBuilder = true
        for cell in cells where !cell.isDocument {
            model.drop(.field(queryPath(cell), value: nil), on: .projection(nil))
        }
    }

    @objc func addFieldToSort(_ sender: Any?) {
        model.showsBuilder = true
        for cell in cells where !cell.isDocument {
            model.drop(.field(queryPath(cell), value: nil), on: .sort(nil))
        }
    }

    @objc func toggleBuilder(_ sender: Any?) {
        if !model.showsBuilder, model.builder.isEmpty { model.readQueryBarIntoBuilder() }
        model.showsBuilder.toggle()
    }

    // MARK: Editing in place

    /// The value typed into a cell, read as the type the value had (a number stays an Int64, a date stays a date), or
    /// as shell syntax for the other types. Nil, with a message, when it doesn't read.
    static func typedValue(_ text: String, replacing original: BSONValue) -> Result<BSONValue, BuilderValue.Problem> {
        let type = original.type
        if type.isScalarForBuilder, type != .null {
            switch BuilderValue.parse(text, as: type) {
            case .success(let value): return .success(value)
            case .failure:
                // Typed as another type on purpose ("NumberLong(5)", "null"): shell syntax decides.
                if let value = try? ShellSyntax.parseValue(text) { return .success(value) }
                return BuilderValue.parse(text, as: type)
            }
        }
        if let value = try? ShellSyntax.parseValue(text) { return .success(value) }
        return .failure(BuilderValue.Problem(message: "That isn’t a value PuggleDB can read. Write it in shell syntax, such as \"text\", 42, NumberLong(42) or ISODate(\"2026-11-27T00:00:00Z\")."))
    }

    /// How a value reads in its cell's editor: strings bare, the rest as their text without constructors where the
    /// type is kept anyway.
    static func editingText(for value: BSONValue) -> String {
        value.type.isScalarForBuilder ? BuilderValue.text(for: value) : ShellSyntax.format(value)
    }

    /// Whether a value can be edited in its cell (objects and arrays are edited as a document).
    static func isEditableInPlace(_ value: BSONValue) -> Bool {
        switch value {
        case .document, .array: false
        default: true
        }
    }
}
