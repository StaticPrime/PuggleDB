import AppKit
import PuggleDBKit

/// A row an area adds to the DynamoDB explorer (`dynamoDB<Area>ExplorerRows(under:connection:)`), under a connection
/// (Backups, Global Tables, the DAX cluster…), under a table (Streams, Metrics…), or under another of its rows. Its
/// selection is `.areaRow(connection, table:, area:, id:)`: double-clicking it asks the areas to open it
/// (`openDynamoDB<Area>Node`), and its context menu has what they add for it (`addDynamoDB<Area>Items`).
struct DynamoDBExplorerRow: Equatable {
    /// The area's name, as its selection carries it ("ops").
    var area: String
    /// The row's ID among the area's rows under the same row.
    var id: String
    var title: String
    /// An SF Symbol's name.
    var symbol: String
    /// What the row shows on its right: a count, a status.
    var detail: String = ""
    var toolTip: String?
    /// Whether it has rows under it (the areas are asked for them with the row as their parent).
    var isExpandable: Bool = false
    /// A spinner on the right while the area reads it.
    var isLoading: Bool = false
    /// The text it drags out as; nil when it doesn't drag.
    var dragText: String?
}

/// A DynamoDB explorer context menu as it's put together: items go into groups (`RelationalExplorerMenuGroup`), and
/// `fill` lays the groups out in order. The window's commands go to the window the explorer is in (`window`), even when
/// another window is key, since a right-click doesn't make a window key; they act on the explorer's selection, which the
/// row clicked joins first (several rows when the click was on one of several selected: `rows`), and are enabled as the
/// window says.
@MainActor
final class DynamoDBExplorerMenu {
    /// The window whose commands the menu's items send.
    let window: DynamoDBWindowController?
    /// The rows the menu is for: the one clicked, or every row selected when it was one of them. They're all on one
    /// connection.
    let rows: [DynamoDBTreeSelection]
    private var groups: [RelationalExplorerMenuGroup: [NSMenuItem]] = [:]

    init(window: DynamoDBWindowController?, rows: [DynamoDBTreeSelection]) {
        self.window = window
        self.rows = rows
    }

    /// The tables the rows are (a table's own row), in order; empty when one isn't a table.
    var tables: [String] {
        let names = rows.compactMap { row -> String? in if case .table(_, let table) = row { table } else { nil } }
        return names.count == rows.count ? names : []
    }

    /// A window command: `action` sent to the window, with an optional represented object or tag.
    func command(_ title: String, _ action: Selector, symbol: String? = nil, in group: RelationalExplorerMenuGroup, representedObject: Any? = nil,
                 tag: Int = 0) {
        let item = Self.item(title, action, symbol)
        item.target = window
        item.representedObject = representedObject
        item.tag = tag
        add(item, in: group)
    }

    /// An item another object acts on (the explorer's own: Copy Name, Refresh).
    func local(_ title: String, _ action: Selector, target: AnyObject, symbol: String? = nil, in group: RelationalExplorerMenuGroup,
               representedObject: Any? = nil) {
        let item = Self.item(title, action, symbol)
        item.target = target
        item.representedObject = representedObject
        add(item, in: group)
    }

    /// A submenu of items.
    func submenu(_ title: String, symbol: String? = nil, in group: RelationalExplorerMenuGroup, items: [NSMenuItem]) {
        guard !items.isEmpty else { return }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        let menu = NSMenu(title: title)
        for child in items { menu.addItem(child) }
        item.submenu = menu
        add(item, in: group)
    }

    func add(_ item: NSMenuItem, in group: RelationalExplorerMenuGroup) {
        groups[group, default: []].append(item)
    }

    /// Whether the menu has an item sending `action`.
    func contains(_ action: Selector) -> Bool {
        groups.values.contains { $0.contains { $0.action == action || $0.submenu?.items.contains { $0.action == action } == true } }
    }

    /// Every item, group by group.
    var items: [NSMenuItem] {
        RelationalExplorerMenuGroup.allCases.flatMap { groups[$0] ?? [] }
    }

    /// Puts the items in a menu, the groups in order with a separator between them.
    func fill(_ menu: NSMenu) {
        for group in RelationalExplorerMenuGroup.allCases {
            guard let items = groups[group], !items.isEmpty else { continue }
            if menu.numberOfItems > 0 { menu.addItem(.separator()) }
            for item in items { menu.addItem(item) }
        }
    }

    /// A menu item with an SF Symbol.
    static func item(_ title: String, _ action: Selector?, _ symbol: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return item
    }
}
