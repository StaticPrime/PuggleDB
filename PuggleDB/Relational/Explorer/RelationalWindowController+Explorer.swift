import AppKit
import PuggleDBKit
import SwiftUI

/// The SQL window's commands for what the explorer has selected (Explorer area): opening a table (⌘T), making and
/// dropping databases, schemas, tables, views and other objects (New Object ▸, with the kinds in `newObjectKinds`),
/// renaming, truncating and duplicating tables, Select Top Rows, Modify in Console, Show Dependencies and Copy
/// Qualified Name. Those PostgreSQL's windows have too share their selectors. The explorer's inspector pane ("Details":
/// the selected node's properties) is the area's too. Until the Explorer area builds them, the commands are disabled.
extension RelationalWindowController {
    /// The kinds of object New Object ▸ makes, in its order: each item's `representedObject` is the kind's ID, which
    /// `newObject` reads.
    static let newObjectKinds: [(id: String, title: String)] = [
        ("procedure", "Stored Procedure…"), ("function", "Function…"), ("trigger", "Trigger…"), ("sequence", "Sequence…"),
        ("synonym", "Synonym…"), ("type", "Type…"),
    ]

    /// Whether an explorer command can run now; nil for a command that isn't the area's.
    func canPerformExplorerCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(openSelectedCollection(_:)), #selector(addDatabase(_:)), #selector(dropDatabase(_:)), #selector(newSchema(_:)),
             #selector(dropSchema(_:)), #selector(newTable(_:)), #selector(addView(_:)), #selector(newObject(_:)), #selector(renameTable(_:)),
             #selector(dropTable(_:)), #selector(truncateTable(_:)), #selector(duplicateTable(_:)), #selector(selectTopRows(_:)),
             #selector(modifyInConsole(_:)), #selector(showDependencies(_:)), #selector(copyQualifiedName(_:)):
            return false
        default:
            return nil
        }
    }

    /// Sets an explorer command's item's title just before it shows ("Drop Procedure…" for a procedure). The title starts
    /// as the menu bar's (`MenuBuilder.followedTitle`).
    func updateExplorerItem(_ menuItem: NSMenuItem) {}

    /// File ▸ Open Table in New Tab (⌘T): the selected table's or view's rows (`RelationalWorkspaceModel.openTable`).
    @objc func openSelectedCollection(_ sender: Any?) {}

    /// Connection ▸ New Database….
    @objc func addDatabase(_ sender: Any?) {}

    @objc func dropDatabase(_ sender: Any?) {}

    @objc func newSchema(_ sender: Any?) {}

    @objc func dropSchema(_ sender: Any?) {}

    @objc func newTable(_ sender: Any?) {}

    /// Table ▸ New View….
    @objc func addView(_ sender: Any?) {}

    /// Table ▸ New Object ▸ Stored Procedure…, Function…: a new object of the kind in the item's `representedObject`
    /// (see `newObjectKinds`), in the selected schema.
    @objc func newObject(_ sender: Any?) {}

    @objc func renameTable(_ sender: Any?) {}

    @objc func dropTable(_ sender: Any?) {}

    @objc func truncateTable(_ sender: Any?) {}

    @objc func duplicateTable(_ sender: Any?) {}

    /// Table ▸ Select Top Rows: a new console with the selected table's first rows' SELECT, run.
    @objc func selectTopRows(_ sender: Any?) {}

    /// Table ▸ Modify in Console: the selected procedure's, function's, view's or trigger's ALTER, in a new console.
    @objc func modifyInConsole(_ sender: Any?) {}

    /// Table ▸ Show Dependencies: what the selected object uses and what uses it.
    @objc func showDependencies(_ sender: Any?) {}

    /// Table ▸ Copy Qualified Name: the selected object's quoted, schema-qualified name.
    @objc func copyQualifiedName(_ sender: Any?) {}

    // MARK: What the area adds to the window

    /// The explorer's inspector pane: the selected node's details.
    var explorerPanels: [RelationalPanel] {
        [RelationalPanel(id: "explorer.details", place: .inspector, title: "Details", symbol: "info.circle") { workspace, _ in
            AnyView(RelationalDetailsPane(workspace: workspace))
        }]
    }

    /// Menu items the explorer adds beyond the menu bar's own (they go at the end of their menus).
    static var explorerMenuItems: [MenuBuilder.Extra] { [] }

    /// Toolbar buttons the explorer adds.
    var explorerToolbarButtons: [RelationalToolbarButton] { [] }
}

/// The inspector's Details pane (Explorer area): what the explorer has selected. Until the Explorer area builds it, it
/// names the selection and where it is.
struct RelationalDetailsPane: View {
    let workspace: RelationalWorkspaceModel

    var body: some View {
        if let selection = workspace.treeSelection, let connection = workspace.connection(selection.connectionID) {
            VStack(alignment: .leading, spacing: 10) {
                Text(selection.node?.title ?? connection.name)
                    .font(.db(15, .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .textSelection(.enabled)
                detail("Kind", selection.node?.kind.capitalized ?? "Connection")
                if let database = selection.database { detail("Database", database) }
                detail("Server", connection.serverDescription)
                Spacer()
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            EmptyStateView(symbol: "info.circle", title: "No Selection", message: "Select something in the sidebar to see its details here.")
        }
    }

    private func detail(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.db(11)).foregroundStyle(Theme.textTertiary)
            Text(value).font(.db(12.5)).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
        }
    }
}
