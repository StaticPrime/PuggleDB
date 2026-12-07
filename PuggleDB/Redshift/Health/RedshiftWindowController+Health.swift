import AppKit
import PuggleDBKit

/// What the Health area's commands work on: a database, and in it a table or materialized view, or none for the whole
/// database (`RedshiftWindowController.redshiftHealthTarget`).
struct RedshiftHealthTarget {
    let connection: RelationalOpenConnection
    let database: String
    /// A local table or materialized view; nil for the whole database.
    var table: RelationalObjectRef?
    var isMaterializedView = false
    /// The schema whose tables Table Health shows, when the target is a schema.
    var schema: String?
}

/// The Health area of a Redshift window: Table Health, a tab for each database (`RedshiftHealthModel`) with its tables'
/// problems and what to do about each, Redshift's recommendations, VACUUM, ANALYZE and ANALYZE COMPRESSION with their
/// history, and storage use.
///
/// Connection ▸ Table Health opens it. Table ▸ Analyze Table…, Vacuum Table… and Analyze Compression… open their
/// sheets for the selected table, from its database's Table Health, which shows the maintenance while it runs. The
/// explorer's databases, schemas, tables and materialized views have the same commands in their context menus. Nothing
/// is read until the person asks for it: on Serverless every query is billed.
///
/// Its menu items, commands and explorer items join the window's through these hooks: `kindMenuItems` and
/// `canPerformAreaCommand` (RedshiftWindowController.swift), and `openExplorerNode` and `addExplorerItems` (`+Explorer`).
extension RedshiftWindowController {
    /// What the area adds to the menu bar: Table ▸ Vacuum Table… and Analyze Compression…. Connection ▸ Table Health and
    /// Table ▸ Analyze Table… are shared items, shown in a Redshift window since it answers them.
    static var redshiftHealthMenuItems: [MenuBuilder.Extra] {
        [
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Vacuum Table…", #selector(vacuumRedshiftTable(_:)), symbol: "wind")),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Analyze Compression…", #selector(analyzeRedshiftCompression(_:)),
                                                                        symbol: "archivebox")),
        ]
    }

    /// Whether one of the area's commands can run now; nil for a command that isn't the area's. VACUUM, ANALYZE and
    /// ANALYZE COMPRESSION need a connection that isn't read-only; ANALYZE COMPRESSION doesn't take a materialized view.
    func canPerformRedshiftHealthCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(showTableHealth(_:)):
            return redshiftHealthTarget != nil
        case #selector(vacuumRedshiftTable(_:)), #selector(analyzeTables(_:)):
            guard let target = redshiftHealthTarget, target.table != nil else { return false }
            return Self.isWritable(target.connection)
        case #selector(analyzeRedshiftCompression(_:)):
            guard let target = redshiftHealthTarget, target.table != nil, !target.isMaterializedView else { return false }
            return Self.isWritable(target.connection)
        case #selector(vacuumRedshiftDatabase(_:)), #selector(analyzeRedshiftDatabase(_:)):
            guard let target = redshiftHealthTarget else { return false }
            return Self.isWritable(target.connection)
        default:
            return nil
        }
    }

    /// Table Health opens from the explorer's context menus, not from a double-click: a database's double-click shows
    /// what's in it.
    func openRedshiftHealthNode(_ node: RelationalExplorerNode, connection: RelationalOpenConnection) -> Bool { false }

    /// Adds Table Health, Vacuum…, Analyze… and Analyze Compression… to a local table's context menu (Vacuum… and
    /// Analyze… to a materialized view's), Table Health with Vacuum Database… and Analyze Database… to a database's, and
    /// Table Health to a schema's.
    func addRedshiftHealthItems(for node: RelationalExplorerNode, connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {
        guard let target = Self.redshiftHealthTarget(of: node, on: connection) else { return }
        typealias A = RedshiftWindowController
        switch RedshiftExplorerKind(rawValue: node.kind) {
        case .database?:
            menu.command("Table Health", #selector(A.showTableHealth(_:)), symbol: "stethoscope", in: .manage)
            menu.command("Vacuum Database…", #selector(A.vacuumRedshiftDatabase(_:)), symbol: "wind", in: .manage)
            menu.command("Analyze Database…", #selector(A.analyzeRedshiftDatabase(_:)), symbol: "chart.bar", in: .manage)
        case .schema?:
            menu.command("Table Health", #selector(A.showTableHealth(_:)), symbol: "stethoscope", in: .manage)
        case .table?, .view?:
            guard target.table != nil else { return }
            if !target.isMaterializedView {
                menu.command("Table Health", #selector(A.showTableHealth(_:)), symbol: "stethoscope", in: .manage)
            }
            menu.command("Vacuum…", #selector(A.vacuumRedshiftTable(_:)), symbol: "wind", in: .manage)
            menu.command("Analyze…", #selector(A.analyzeTables(_:)), symbol: "chart.bar", in: .manage)
            if !target.isMaterializedView {
                menu.command("Analyze Compression…", #selector(A.analyzeRedshiftCompression(_:)), symbol: "archivebox", in: .manage)
            }
        default:
            break
        }
    }

    // MARK: Targets

    /// What the commands work on: the one row selected in the explorer (a database, or anything in one) unless the
    /// keyboard is in a tab; else the tab in front (Table Health's selected table, a table or structure tab's table or
    /// materialized view, a console's database); else the selected connection's database. None while several rows are
    /// selected in the explorer, and none for a database made from a datashare, which Redshift maintains where it's shared
    /// from.
    var redshiftHealthTarget: RedshiftHealthTarget? {
        let explorerLeads = !isTabContentFocused || workspace.selectedTab == nil
        if explorerLeads {
            if explorerSelections.count > 1 { return nil }
            if let (connection, node) = explorerNode, node.database != nil {
                return Self.redshiftHealthTarget(of: node, on: connection)
            }
        }
        if !explorerLeads || workspace.treeSelection == nil, let tab = workspace.selectedTab, let database = tab.database {
            guard tab.connection.redshiftSession != nil else { return nil }
            return Self.redshiftHealthTarget(of: tab, database: database)
        }
        guard let connection = selectedConnection, connection.redshiftSession != nil, let database = selectedDatabase else { return nil }
        return RedshiftHealthTarget(connection: connection, database: database)
    }

    /// An explorer node's target: its database, and the node itself when it's a local table (not a temporary or external
    /// one) or a local materialized view. Nil for a system database, and for a database or schema made from a datashare.
    static func redshiftHealthTarget(of node: RelationalExplorerNode, on connection: RelationalOpenConnection) -> RedshiftHealthTarget? {
        guard connection.redshiftSession != nil, let database = node.database ?? node.object?.database else { return nil }
        let local = RedshiftObjectOrigin.local.rawValue
        let datashare = RedshiftObjectOrigin.datashare.rawValue
        if node.kind == RedshiftExplorerKind.database.rawValue {
            guard node.values["origin"] ?? local != datashare, node.values["system"] != "true" else { return nil }
            return RedshiftHealthTarget(connection: connection, database: database)
        }
        if node.values["schemaOrigin"] == datashare || node.values["origin"] == datashare { return nil }
        var target = RedshiftHealthTarget(connection: connection, database: database)
        if node.kind == RedshiftExplorerKind.schema.rawValue, node.values["schemaOrigin"] ?? local == local {
            target.schema = node.values["schema"] ?? node.title
        }
        if case .object(let ref, let kind)? = node.target, kind == .table || kind == .materializedView, node.values["origin"] ?? local == local,
           node.values["redshiftKind"] != RedshiftObjectKind.temporaryTable.rawValue {
            target.table = ref
            target.isMaterializedView = kind == .materializedView
        }
        return target
    }

    /// A tab's target: its database, with Table Health's selected table, or a table or structure tab's table or
    /// materialized view once its details are read.
    private static func redshiftHealthTarget(of tab: RelationalTab, database: String) -> RedshiftHealthTarget {
        var target = RedshiftHealthTarget(connection: tab.connection, database: database)
        if let health = tab.model as? RedshiftHealthModel {
            target.table = health.selectedTable?.object
            return target
        }
        let object = tab.table.map { ($0.object, $0.details?.object.kind) } ?? tab.structure.map { ($0.object, $0.details?.object.kind) }
        if let (ref, kind) = object, let kind, kind == .table || kind == .materializedView {
            target.table = ref
            target.isMaterializedView = kind == .materializedView
        }
        return target
    }

    // MARK: Opening Table Health

    /// A database's Table Health tab, opened or brought forward.
    @discardableResult
    func openRedshiftHealth(of database: String, on connection: RelationalOpenConnection) -> RedshiftHealthModel {
        workspace.openTool(RedshiftHealthModel.identity(database: database), in: connection) {
            RedshiftHealthModel(connection: connection, database: database)
        }
    }

    /// The target's Table Health, its table shown in Tables (a materialized view isn't listed there: SVV_TABLE_INFO lists
    /// the table under it), or its schema's tables found.
    @discardableResult
    func openRedshiftHealth(for target: RedshiftHealthTarget) -> RedshiftHealthModel {
        let model = openRedshiftHealth(of: target.database, on: target.connection)
        if let table = target.table, !target.isMaterializedView {
            model.show(table)
        } else if let schema = target.schema {
            model.pane = .tables
            model.search = schema + "."
        }
        return model
    }

    /// Connection ▸ Table Health: the database's Table Health, with the selected table shown.
    @objc func showTableHealth(_ sender: Any?) {
        guard let target = redshiftHealthTarget else { return }
        openRedshiftHealth(for: target)
    }

    /// Table ▸ Vacuum Table…: the Vacuum sheet for the selected table or materialized view.
    @objc func vacuumRedshiftTable(_ sender: Any?) {
        guard let target = redshiftHealthTarget, let table = target.table, Self.isWritable(target.connection) else { return }
        openRedshiftHealth(for: target).showVacuum(for: table, isMaterializedView: target.isMaterializedView)
    }

    /// Table ▸ Analyze Table…: the Analyze sheet for the selected table or materialized view.
    @objc func analyzeTables(_ sender: Any?) {
        guard let target = redshiftHealthTarget, let table = target.table, Self.isWritable(target.connection) else { return }
        openRedshiftHealth(for: target).showAnalyze(for: table, isMaterializedView: target.isMaterializedView)
    }

    /// Table ▸ Analyze Compression…: the Analyze Compression sheet for the selected table.
    @objc func analyzeRedshiftCompression(_ sender: Any?) {
        guard let target = redshiftHealthTarget, let table = target.table, !target.isMaterializedView, Self.isWritable(target.connection) else { return }
        openRedshiftHealth(for: target).showCompression(for: table)
    }

    /// Vacuum Database… (a database's context menu): the Vacuum sheet for every table in it.
    @objc func vacuumRedshiftDatabase(_ sender: Any?) {
        guard let target = redshiftHealthTarget, Self.isWritable(target.connection) else { return }
        openRedshiftHealth(of: target.database, on: target.connection).showVacuum(for: nil)
    }

    /// Analyze Database… (a database's context menu): the Analyze sheet for every table in it.
    @objc func analyzeRedshiftDatabase(_ sender: Any?) {
        guard let target = redshiftHealthTarget, Self.isWritable(target.connection) else { return }
        openRedshiftHealth(of: target.database, on: target.connection).showAnalyze(for: nil)
    }
}
