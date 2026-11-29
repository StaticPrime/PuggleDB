import AppKit
import PuggleDBKit

/// A SQL window's toolbar: Connect and the sidebar button over the sidebar; then Disconnect, Console and Refresh; the
/// buttons the areas add (`toolbarButtons`: Import, Export, Server Status…) on the right; and over the inspector, its
/// button and Operations. It can be customized, like the other windows' toolbars. Each button is a menu command's, so
/// it's enabled when the command is (`validateToolbarItem`).
extension RelationalWindowController {
    enum ToolbarItem {
        static let connect = NSToolbarItem.Identifier("Connect")
        static let disconnect = NSToolbarItem.Identifier("Disconnect")
        static let newConsole = NSToolbarItem.Identifier("NewConsole")
        static let refresh = NSToolbarItem.Identifier("Refresh")
        static let inspector = NSToolbarItem.Identifier("Inspector")
        static let operations = NSToolbarItem.Identifier("Operations")
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [ToolbarItem.connect, .toggleSidebar, .sidebarTrackingSeparator, ToolbarItem.disconnect, ToolbarItem.newConsole, ToolbarItem.refresh,
         .flexibleSpace] + toolbarButtons.map(\.identifier) + [.inspectorTrackingSeparator, ToolbarItem.inspector, ToolbarItem.operations]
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
            return toolbarButton(identifier, "Disconnect", "eject", "Disconnect the Selected Connection (⌃⌥D)", #selector(disconnectSelected(_:)))
        case ToolbarItem.newConsole:
            return toolbarButton(identifier, "Console", "terminal", "New Console on the Selected Database (⌥⌘N)", #selector(newConsole(_:)))
        case ToolbarItem.refresh:
            return toolbarButton(identifier, "Refresh", "arrow.clockwise", "Refresh (⌘R)", #selector(refreshSelected(_:)))
        case ToolbarItem.inspector:
            return toolbarButton(identifier, "Inspector", "sidebar.right", "Show or Hide the Inspector (⌃⌘I)", #selector(toggleInspector(_:)))
        case ToolbarItem.operations:
            return makeOperationsItem(identifier, willBeInserted: flag)
        default:
            guard let button = toolbarButtons.first(where: { $0.identifier == identifier }) else { return nil }
            return toolbarButton(identifier, button.label, button.symbol, button.toolTip, button.action)
        }
    }

    private func toolbarButton(_ identifier: NSToolbarItem.Identifier, _ label: String, _ symbol: String, _ tooltip: String,
                               _ action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = label
        item.paletteLabel = label
        item.toolTip = tooltip
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.target = self
        item.action = action
        item.isBordered = true
        return item
    }
}
