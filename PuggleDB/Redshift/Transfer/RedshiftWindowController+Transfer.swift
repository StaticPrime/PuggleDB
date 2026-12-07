import AppKit
import PuggleDBKit

/// The Transfer area of a Redshift window: COPY from Amazon S3 and UNLOAD to Amazon S3. (Import, export, copies,
/// dumps and tasks are the shared Transfer area's, with Redshift's choices in `RelationalTransferChoices.redshift`.)
///
/// COPY from Amazon S3… loads files in S3 into a table, and UNLOAD to Amazon S3… writes a table's rows, or a query's,
/// to files in S3 (`RedshiftS3Sheets`): each sheet shows its statement for review before it runs, then a tab shows
/// what it did. Both are in the Table menu, and in the explorer's menus for tables (and, for UNLOAD, views); each
/// starts from the table selected in the explorer, else the table tab in front, else the connection in front.
///
/// Its menu items, commands and explorer items join the window's through these hooks: `kindMenuItems` and
/// `canPerformAreaCommand` (RedshiftWindowController.swift), and `openExplorerNode` and `addExplorerItems` (`+Explorer`).
extension RedshiftWindowController {
    /// What the area adds to the menu bar: the Table menu's COPY and UNLOAD.
    static var redshiftTransferMenuItems: [MenuBuilder.Extra] {
        [
            MenuBuilder.item("COPY from Amazon S3…", #selector(copyRedshiftFromS3(_:)), symbol: "tray.and.arrow.down"),
            MenuBuilder.item("UNLOAD to Amazon S3…", #selector(unloadRedshiftToS3(_:)), symbol: "tray.and.arrow.up"),
        ].map { MenuBuilder.Extra(menu: .collection, item: $0) }
    }

    /// Whether one of the area's commands can run now; nil for a command that isn't the area's.
    func canPerformRedshiftTransferCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(copyRedshiftFromS3(_:)):
            return redshiftS3Target(unloading: false).map { Self.isWritable($0.connection) } ?? false
        case #selector(unloadRedshiftToS3(_:)):
            return redshiftS3Target(unloading: true).map { Self.isWritable($0.connection) } ?? false
        default:
            return nil
        }
    }

    /// Opens a node the area shows in a tool of its own (the explorer's double-click or Return); true when it did. None
    /// of its nodes open a tool.
    func openRedshiftTransferNode(_ node: RelationalExplorerNode, connection: RelationalOpenConnection) -> Bool { false }

    /// Adds the area's items to a node's context menu: COPY for a table, UNLOAD for a table or view.
    func addRedshiftTransferItems(for node: RelationalExplorerNode, connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {
        guard connection.redshiftSession != nil, case .object(_, let kind)? = node.target else { return }
        if Self.redshiftCopyKinds.contains(kind) {
            menu.command("COPY from Amazon S3…", #selector(copyRedshiftFromS3(_:)), symbol: "tray.and.arrow.down", in: .transfer)
        }
        if Self.redshiftUnloadKinds.contains(kind) {
            menu.command("UNLOAD to Amazon S3…", #selector(unloadRedshiftToS3(_:)), symbol: "tray.and.arrow.up", in: .transfer)
        }
    }

    /// What COPY loads into: tables (not views, or Redshift Spectrum's external tables, whose rows are files already).
    static let redshiftCopyKinds: Set<RelationalObjectKind> = [.table]
    /// What UNLOAD reads: tables, views and external tables.
    static let redshiftUnloadKinds: Set<RelationalObjectKind> = [.table, .view, .materializedView, .externalTable]

    // MARK: Targets

    /// What COPY and UNLOAD start from: the table (or, unloading, view) selected in the explorer, the schema or database
    /// it's in, or the connection; else the table tab in front; else the connection in front. Nil without a Redshift
    /// connection that's signed in.
    func redshiftS3Target(unloading: Bool) -> RedshiftS3Target? {
        let kinds = unloading ? Self.redshiftUnloadKinds : Self.redshiftCopyKinds
        if workspace.selectedTab == nil || !isTabContentFocused, let (connection, node) = explorerNode, connection.redshiftSession != nil {
            let fallback = connection.session?.defaultDatabase ?? ""
            switch node.target {
            case .object(let ref, let kind)? where kinds.contains(kind):
                return RedshiftS3Target(connection: connection, database: ref.database, schema: ref.schema, table: ref)
            case .object(let ref, _)?:
                return RedshiftS3Target(connection: connection, database: ref.database, schema: ref.schema, table: nil)
            case .schema(let database, let name)?:
                return RedshiftS3Target(connection: connection, database: database, schema: name, table: nil)
            default:
                return RedshiftS3Target(connection: connection, database: node.database ?? node.object?.database ?? fallback, schema: "public", table: nil)
            }
        }
        if let table = workspace.selectedTab?.table, table.connection.redshiftSession != nil {
            let ref = table.object
            return RedshiftS3Target(connection: table.connection, database: ref.database, schema: ref.schema, table: ref)
        }
        if let connection = workspace.frontConnection, connection.redshiftSession != nil {
            return RedshiftS3Target(connection: connection, database: connection.session?.defaultDatabase ?? "", schema: "public", table: nil)
        }
        return nil
    }

    // MARK: Commands

    /// Table ▸ COPY from Amazon S3…, and the explorer's: files in S3 into a table.
    @objc func copyRedshiftFromS3(_ sender: Any?) {
        guard let target = redshiftS3Target(unloading: false), Self.isWritable(target.connection) else { return }
        RedshiftS3Sheets.copy(into: target.table, database: target.database, schema: target.schema, on: target.connection, over: window)
    }

    /// Table ▸ UNLOAD to Amazon S3…, and the explorer's: a table's or view's rows, or a query's, into files in S3.
    @objc func unloadRedshiftToS3(_ sender: Any?) {
        guard let target = redshiftS3Target(unloading: true), Self.isWritable(target.connection) else { return }
        RedshiftS3Sheets.unload(from: target.table, database: target.database, schema: target.schema, on: target.connection, over: window)
    }
}

/// What a COPY or UNLOAD sheet starts from: the connection, the database it runs in, the schema names resolve in, and
/// the table, when one was chosen.
struct RedshiftS3Target {
    let connection: RelationalOpenConnection
    let database: String
    let schema: String
    let table: RelationalObjectRef?
}
