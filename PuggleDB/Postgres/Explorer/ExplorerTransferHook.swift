import AppKit
import PuggleDBKit

extension PostgresWindowController {
    /// The explorer's hook: the row's transfer and administration items, for the row's selection (a table's columns,
    /// keys, indexes and triggers stand for their table). Rows with no selection (messages) get none.
    func addTransferItems(to menu: NSMenu, for item: PostgresTreeItem) {
        guard let selection = item.selection else { return }
        addTransferItems(to: menu, for: selection)
    }

    /// Adds the transfer and administration items for the row clicked to the explorer's context menu: Export and Import,
    /// copying and pasting tables, Dump and Restore, Privileges, Table Health and the server's tools. Each acts on that
    /// row, whatever is selected, and is enabled as its command would be.
    func addTransferItems(to menu: NSMenu, for selection: PostgresTreeSelection) {
        var items: [NSMenuItem] = []
        func add(_ title: String, symbol: String? = nil, enabled: @escaping (PostgresWindowController, PostgresTreeSelection) -> Bool = { _, _ in true },
                 perform: @escaping (PostgresWindowController, PostgresTreeSelection) -> Void) {
            items.append(PostgresContextAction.item(title, symbol: symbol, controller: self, selection: selection, enabled: enabled, perform: perform))
        }
        func separator() {
            if let last = items.last, !last.isSeparatorItem { items.append(.separator()) }
        }
        let hasCopiedTables = PostgresTableClipboard.read() != nil
        let pasteTitle = PostgresTableClipboard.read().map { $0.tables.count == 1 ? "Paste “\($0.tables[0].name)”…" : "Paste \($0.tables.count) Tables…" }
            ?? "Paste Tables…"

        switch selection {
        case .connection:
            add("Roles", symbol: "person.badge.key") { $0.openRoles(for: $1) }
            add("Server Status", symbol: "gauge.with.dots.needle.33percent") { $0.openServerStatus(.charts, for: $1) }
            add("Server Activity", symbol: "bolt.horizontal") { $0.openServerStatus(.activity, for: $1) }
            add("Server Settings", symbol: "slider.horizontal.3") { $0.openServerStatus(.settings, for: $1) }
            separator()
            add("Restore from SQL File…", symbol: "square.and.arrow.down.on.square", enabled: { $0.writableConnection(for: $1) != nil }) { $0.restore(into: $1) }
            if hasCopiedTables {
                add(pasteTitle, symbol: "doc.on.clipboard", enabled: { $0.pastePlace($1) != nil }) { $0.pasteTables(onto: $1) }
            }
        case .database:
            add("Export Tables…", symbol: "square.and.arrow.up", enabled: { $0.canExport($1) }) { $0.export($1) }
            add("Import…", symbol: "square.and.arrow.down", enabled: { $0.writableConnection(for: $1) != nil }) { $0.importRows(into: $1) }
            if hasCopiedTables {
                add(pasteTitle, symbol: "doc.on.clipboard", enabled: { $0.pastePlace($1) != nil }) { $0.pasteTables(onto: $1) }
            }
            separator()
            add("Dump to SQL File…", symbol: "externaldrive", enabled: { $0.dumpScope(for: $1) != nil }) { $0.dump($1) }
            add("Restore from SQL File…", symbol: "square.and.arrow.down.on.square", enabled: { $0.writableConnection(for: $1) != nil }) { $0.restore(into: $1) }
            separator()
            add("Table Health", symbol: "stethoscope") { $0.openTableHealth(for: $1) }
            add("Query Profiler", symbol: "stopwatch") { $0.openProfiler(for: $1) }
            add("Privileges", symbol: "lock.shield", enabled: { $0.privilegeTarget(for: $1) != nil }) { $0.openPrivileges(for: $1) }
        case .schema:
            add("Export Tables…", symbol: "square.and.arrow.up", enabled: { $0.canExport($1) }) { $0.export($1) }
            add("Import…", symbol: "square.and.arrow.down", enabled: { $0.writableConnection(for: $1) != nil }) { $0.importRows(into: $1) }
            separator()
            add("Copy Tables", symbol: "doc.on.doc", enabled: { $0.tablesToCopy($1) != nil }) { $0.copyTables(from: $1) }
            if hasCopiedTables {
                add(pasteTitle, symbol: "doc.on.clipboard", enabled: { $0.pastePlace($1) != nil }) { $0.pasteTables(onto: $1) }
            }
            separator()
            add("Dump to SQL File…", symbol: "externaldrive", enabled: { $0.dumpScope(for: $1) != nil }) { $0.dump($1) }
            add("Table Health", symbol: "stethoscope") { $0.openTableHealth(for: $1) }
            add("Privileges", symbol: "lock.shield", enabled: { $0.privilegeTarget(for: $1) != nil }) { $0.openPrivileges(for: $1) }
        case .folder(_, _, _, let folder):
            guard folder != .functions, folder != .sequences else { break }
            add("Export…", symbol: "square.and.arrow.up", enabled: { $0.canExport($1) }) { $0.export($1) }
            add(folder == .tables ? "Copy Tables" : "Copy as Tables", symbol: "doc.on.doc", enabled: { $0.tablesToCopy($1) != nil }) { $0.copyTables(from: $1) }
            if hasCopiedTables {
                add(pasteTitle, symbol: "doc.on.clipboard", enabled: { $0.pastePlace($1) != nil }) { $0.pasteTables(onto: $1) }
            }
            if folder == .tables {
                add("Dump to SQL File…", symbol: "externaldrive", enabled: { $0.dumpScope(for: $1) != nil }) { $0.dump($1) }
            }
        case .relation(let id, let ref):
            let kind = workspace.connection(id)?.database(ref.database)?.schema(ref.schema)?.relations?.first { $0.ref == ref }?.kind
            if kind?.hasRows ?? true {
                add("Export…", symbol: "square.and.arrow.up", enabled: { $0.canExport($1) }) { $0.export($1) }
                if [.table, .partitionedTable, .foreignTable].contains(kind ?? .table) {
                    add("Import into “\(ref.name)”…", symbol: "square.and.arrow.down", enabled: { $0.writableConnection(for: $1) != nil }) { $0.importRows(into: $1) }
                }
                separator()
                add(kind == .view || kind == .materializedView ? "Copy as Table" : "Copy Table", symbol: "doc.on.doc",
                    enabled: { $0.tablesToCopy($1) != nil }) { $0.copyTables(from: $1) }
                if [.table, .partitionedTable].contains(kind ?? .table) {
                    add("Duplicate Table…", symbol: "plus.square.on.square", enabled: { $0.tableToDuplicate($1) != nil }) { $0.duplicateTable(at: $1) }
                }
                if hasCopiedTables {
                    add(pasteTitle, symbol: "doc.on.clipboard", enabled: { $0.pastePlace($1) != nil }) { $0.pasteTables(onto: $1) }
                }
                separator()
                add("Dump to SQL File…", symbol: "externaldrive", enabled: { $0.dumpScope(for: $1) != nil }) { $0.dump($1) }
            }
            if [.table, .partitionedTable, .materializedView].contains(kind ?? .table) {
                add("Table Health", symbol: "stethoscope") { $0.openTableHealth(for: $1) }
            }
            add("Privileges", symbol: "lock.shield", enabled: { $0.privilegeTarget(for: $1) != nil }) { $0.openPrivileges(for: $1) }
        case .function:
            add("Privileges", symbol: "lock.shield", enabled: { $0.privilegeTarget(for: $1) != nil }) { $0.openPrivileges(for: $1) }
        }
        while items.last?.isSeparatorItem == true { items.removeLast() }
        guard !items.isEmpty else { return }
        if let last = menu.items.last, !last.isSeparatorItem { menu.addItem(.separator()) }
        items.forEach(menu.addItem)
    }
}

/// A context menu item's action on one row of the explorer: it keeps the row, and asks the window whether it can act
/// on it. The item holds it (`representedObject`), since a menu item's target isn't kept.
final class PostgresContextAction: NSObject, NSMenuItemValidation {
    private weak var controller: PostgresWindowController?
    private let selection: PostgresTreeSelection
    private let enabled: (PostgresWindowController, PostgresTreeSelection) -> Bool
    private let perform: (PostgresWindowController, PostgresTreeSelection) -> Void

    init(controller: PostgresWindowController, selection: PostgresTreeSelection, enabled: @escaping (PostgresWindowController, PostgresTreeSelection) -> Bool,
         perform: @escaping (PostgresWindowController, PostgresTreeSelection) -> Void) {
        self.controller = controller
        self.selection = selection
        self.enabled = enabled
        self.perform = perform
    }

    static func item(_ title: String, symbol: String?, controller: PostgresWindowController, selection: PostgresTreeSelection,
                     enabled: @escaping (PostgresWindowController, PostgresTreeSelection) -> Bool,
                     perform: @escaping (PostgresWindowController, PostgresTreeSelection) -> Void) -> NSMenuItem {
        let action = PostgresContextAction(controller: controller, selection: selection, enabled: enabled, perform: perform)
        let item = NSMenuItem(title: title, action: #selector(run(_:)), keyEquivalent: "")
        item.target = action
        item.representedObject = action
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return item
    }

    @objc func run(_ sender: Any?) {
        guard let controller else { return }
        perform(controller, selection)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let controller, controller.adminConnection(for: selection) != nil else { return false }
        return enabled(controller, selection)
    }
}
