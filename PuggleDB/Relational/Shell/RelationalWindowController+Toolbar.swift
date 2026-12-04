import AppKit
import PuggleDBKit

/// A SQL window's toolbar: Connect and the sidebar button over the sidebar; then Disconnect, the kind's own items
/// (`kindLeadingToolbarItems`: a MySQL window's database picker, Run and Explain), Console and Refresh; on the right the
/// kind's trailing items (a MySQL window's Aurora badge) and the buttons the areas add (`toolbarButtons`: Import,
/// Export, Server Status…); and over the inspector, its button and Operations. It can be customized, like the other
/// windows' toolbars. Each button is a menu command's, so it's enabled when the command is (`validateToolbarItem`). When
/// the window runs short of room, Disconnect goes to the » menu first and the main tools (Export, the server's) last.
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
        [ToolbarItem.connect, .toggleSidebar, .sidebarTrackingSeparator, ToolbarItem.disconnect] + kindLeadingToolbarItems
            + [ToolbarItem.newConsole, ToolbarItem.refresh, .flexibleSpace] + kindTrailingToolbarItems + toolbarButtons.map(\.identifier)
            + [.inspectorTrackingSeparator, ToolbarItem.inspector, ToolbarItem.operations]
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
            return toolbarButton(identifier, "Console", "terminal", "New Console on the Selected Database (⌥⌘N)", #selector(newConsole(_:)))
        case ToolbarItem.refresh:
            return toolbarButton(identifier, "Refresh", "arrow.clockwise", "Refresh (⌘R)", #selector(refreshSelected(_:)))
        case ToolbarItem.inspector:
            return toolbarButton(identifier, "Inspector", "sidebar.right", "Show or Hide the Inspector (⌃⌘I)", #selector(toggleInspector(_:)))
        case ToolbarItem.operations:
            return makeOperationsItem(identifier, willBeInserted: flag)
        default:
            if let item = makeKindToolbarItem(identifier, willBeInserted: flag) { return item }
            guard let button = toolbarButtons.first(where: { $0.identifier == identifier }) else { return nil }
            return toolbarButton(identifier, button.label, button.symbol, button.toolTip, button.action, priority: button.visibilityPriority)
        }
    }

    /// A toolbar button for a menu command, enabled when the command is; a kind's window makes its own with it too.
    /// `priority` says how readily it goes to the » menu when the window runs short of room.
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
