import AppKit
import PuggleDBKit

/// A DynamoDB window's toolbar: Connect and the sidebar button over the sidebar; then Disconnect, Console (a PartiQL
/// console on the selected connection) and Refresh; on the right the buttons the areas add (`toolbarButtons`: Import,
/// Export, Metrics…) and Operations. It can be customized, like the other windows' toolbars. Each button is a menu
/// command's, so it's enabled when the command is (`validateToolbarItem`). When the window runs short of room,
/// Disconnect goes to the » menu first.
extension DynamoDBWindowController {
    enum ToolbarItem {
        static let connect = NSToolbarItem.Identifier("Connect")
        static let disconnect = NSToolbarItem.Identifier("Disconnect")
        static let newConsole = NSToolbarItem.Identifier("NewConsole")
        static let refresh = NSToolbarItem.Identifier("Refresh")
        static let operations = NSToolbarItem.Identifier("Operations")
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [ToolbarItem.connect, .toggleSidebar, .sidebarTrackingSeparator, ToolbarItem.disconnect, ToolbarItem.newConsole, ToolbarItem.refresh,
         .flexibleSpace] + toolbarButtons.map(\.identifier) + [ToolbarItem.operations]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.space, .flexibleSpace]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch identifier {
        case ToolbarItem.connect:
            return toolbarButton(identifier, "Connect", "powerplug", "Connection Manager (⌘N)", #selector(showConnectionManager(_:)))
        case ToolbarItem.disconnect:
            return toolbarButton(identifier, "Disconnect", "eject", "Disconnect the Selected Connection (⌃⌥D)", #selector(disconnectSelected(_:)),
                                 priority: .low)
        case ToolbarItem.newConsole:
            return toolbarButton(identifier, "Console", "terminal", "New PartiQL Console on the Selected Connection (⌥⌘N)", #selector(newConsole(_:)))
        case ToolbarItem.refresh:
            return toolbarButton(identifier, "Refresh", "arrow.clockwise", "Refresh (⌘R)", #selector(refreshSelected(_:)))
        case ToolbarItem.operations:
            return makeOperationsItem(identifier, willBeInserted: flag)
        default:
            guard let button = toolbarButtons.first(where: { $0.identifier == identifier }) else { return nil }
            return toolbarButton(identifier, button.label, button.symbol, button.toolTip, button.action, priority: button.visibilityPriority)
        }
    }

    /// A toolbar button for a menu command, enabled when the command is. `priority` says how readily it goes to the »
    /// menu when the window runs short of room.
    func toolbarButton(_ identifier: NSToolbarItem.Identifier, _ label: String, _ symbol: String, _ tooltip: String,
                       _ action: Selector, priority: NSToolbarItem.VisibilityPriority = .standard) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = label
        item.paletteLabel = label
        item.toolTip = tooltip
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.target = self
        item.action = action
        item.isBordered = true
        item.visibilityPriority = priority
        return item
    }
}
