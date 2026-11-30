import AppKit
import PuggleDBKit
import SwiftUI

/// The SQL window's commands for moving data (Transfer area): Import… (⇧⌘I) and Export… (⇧⌘X), Dump to SQL File… and
/// Run SQL File…, Copy Table and Paste Tables… between connections, and Generate Scripts…, each a sheet that runs as an
/// operation and can be saved as a task. They share PostgreSQL's selectors but Generate Scripts…, so one menu item
/// works in both windows. The toolbar's Import and Export buttons are the area's too. Until the Transfer area builds
/// them, the commands are disabled.
extension RelationalWindowController {
    /// Whether a transfer command can run now; nil for a command that isn't the area's.
    func canPerformTransferCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(importDocuments(_:)), #selector(exportDocuments(_:)), #selector(dumpToSQLFile(_:)), #selector(restoreSQLFile(_:)),
             #selector(copyTables(_:)), #selector(pasteTables(_:)), #selector(generateScripts(_:)):
            return false
        default:
            return nil
        }
    }

    /// Sets a transfer command's item's title just before it shows. The title starts as the menu bar's
    /// (`MenuBuilder.followedTitle`).
    func updateTransferItem(_ menuItem: NSMenuItem) {}

    /// File ▸ Import… (⇧⌘I): CSV or JSON into a table.
    @objc func importDocuments(_ sender: Any?) {}

    /// File ▸ Export… (⇧⌘X): a table's rows, or a result's, to a file.
    @objc func exportDocuments(_ sender: Any?) {}

    /// File ▸ Dump to SQL File…: the selected database's (or objects') structure and rows as a .sql file.
    @objc func dumpToSQLFile(_ sender: Any?) {}

    /// File ▸ Run SQL File…: a .sql file's batches, run on the selected database.
    @objc func restoreSQLFile(_ sender: Any?) {}

    /// Table ▸ Copy Table: the selected tables, to paste into a database on any connection of the same kind.
    @objc func copyTables(_ sender: Any?) {}

    /// Table ▸ Paste Tables…: the tables copied, into the selected database.
    @objc func pasteTables(_ sender: Any?) {}

    /// File ▸ Generate Scripts…: the selected objects' scripts in dependency order, with options, to a file or a console.
    @objc func generateScripts(_ sender: Any?) {}

    // MARK: What the area adds to the window

    /// The inspector panes and drawer panels the transfer area offers.
    var transferPanels: [RelationalPanel] { [] }

    /// Menu items the transfer area adds beyond the menu bar's own (they go at the end of their menus).
    static var transferMenuItems: [MenuBuilder.Extra] { [] }

    /// The toolbar's Import and Export buttons.
    var transferToolbarButtons: [RelationalToolbarButton] {
        [
            RelationalToolbarButton(identifier: NSToolbarItem.Identifier("Import"), label: "Import", symbol: "square.and.arrow.down",
                                    toolTip: "Import CSV or JSON into a Table (⇧⌘I)", action: #selector(importDocuments(_:))),
            RelationalToolbarButton(identifier: NSToolbarItem.Identifier("Export"), label: "Export", symbol: "square.and.arrow.up",
                                    toolTip: "Export Rows to a File (⇧⌘X)", action: #selector(exportDocuments(_:))),
        ]
    }
}
