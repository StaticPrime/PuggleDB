import AppKit
import PuggleDBKit

/// The DDL area of a Redshift window. The structure tab, its plans (ALTER TABLE in place, or a rebuild that keeps the
/// rows), Script As, Generate Scripts and Show Dependencies are the shared areas', with Redshift's parts in
/// `RedshiftStructureDialect.swift` and the Kit's DDL; drops, renames, TRUNCATE, comments, New Schema… and New
/// Database… are the shared explorer's, written by the Kit's dialect and run as `RedshiftDDLChanges.swift` says.
///
/// What Redshift adds of its own is a schema's disk quota: Connection ▸ Schema Quota… and a local schema's context menu
/// set it with ALTER SCHEMA … QUOTA, through the review sheet.
///
/// Its menu items, commands and explorer items join the window's through these hooks: `kindMenuItems` and
/// `canPerformAreaCommand` (RedshiftWindowController.swift), and `openExplorerNode` and `addExplorerItems` (`+Explorer`).
extension RedshiftWindowController {
    /// What the area adds to the menu bar.
    static var redshiftDDLMenuItems: [MenuBuilder.Extra] {
        [MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Schema Quota…", #selector(RedshiftWindowController.setRedshiftSchemaQuota(_:)),
                                                                     symbol: "internaldrive"))]
    }

    /// Whether one of the area's commands can run now; nil for a command that isn't the area's.
    func canPerformRedshiftDDLCommand(_ action: Selector) -> Bool? {
        guard action == #selector(setRedshiftSchemaQuota(_:)) else { return nil }
        return redshiftQuotaTarget != nil
    }

    /// Opens a node the area shows in a tool of its own (the explorer's double-click or Return); true when it did.
    func openRedshiftDDLNode(_ node: RelationalExplorerNode, connection: RelationalOpenConnection) -> Bool { false }

    /// Adds the area's items to a node's context menu: Schema Quota… on a local schema.
    func addRedshiftDDLItems(for node: RelationalExplorerNode, connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {
        guard Self.isWritable(connection), Self.quotaSchema(of: node) != nil else { return }
        menu.command("Schema Quota…", #selector(setRedshiftSchemaQuota(_:)), symbol: "internaldrive", in: .manage)
    }

    /// The local schema the explorer has selected, its database and its connection: connected and not read-only. Nil for
    /// an external schema, one made from a datashare, and Redshift's own.
    var redshiftQuotaTarget: (connection: RelationalOpenConnection, database: String, schema: String)? {
        guard let (connection, node) = explorerNode, Self.isWritable(connection), let (database, schema) = Self.quotaSchema(of: node) else { return nil }
        return (connection, database, schema)
    }

    /// A schema node's database and name, when the schema can have a quota: a local one that isn't Redshift's own.
    static func quotaSchema(of node: RelationalExplorerNode) -> (database: String, schema: String)? {
        guard node.kind == "schema", case .schema(let database, let name)? = node.target, (node.values["schemaOrigin"] ?? "local") == "local",
              name != "information_schema", !name.hasPrefix("pg_") else { return nil }
        return (database, name)
    }

    /// Connection ▸ Schema Quota…: the most disk space the selected schema's tables may take, typed (“50 GB”, “2 TB”,
    /// “UNLIMITED”), then set with ALTER SCHEMA … QUOTA through the review sheet. A schema over its new quota takes no
    /// more rows until it's back under.
    @objc func setRedshiftSchemaQuota(_ sender: Any?) {
        guard let (connection, database, schema) = redshiftQuotaTarget, let dialect = connection.dialect as? RedshiftDialect,
              let runner = RelationalExplorerChangeRunner(connection) else { return }
        let window = window
        Task {
            var message = "The most disk space the tables in “\(schema)” may take, such as 50 GB or 2 TB, or UNLIMITED."
            var typed = ""
            var quota: RedshiftSchemaDDL.Quota?
            while quota == nil {
                guard let text = await askForText("Quota for “\(schema)”", message, value: typed, placeholder: "50 GB", action: "Continue", over: window)
                else { return }
                typed = text
                quota = RedshiftSchemaDDL.Quota(text)
                message = "“\(text)” isn’t a size Redshift takes. Type one such as 512 MB, 50 GB or 2 TB, or UNLIMITED."
            }
            guard let quota else { return }
            let statement = RedshiftSchemaDDL.quota(quota, on: schema, names: RedshiftDDLNames(dialect))
            let limit = quota == .unlimited ? "as much disk space as they need" : "at most \(quota.sql) of disk space"
            let state = RelationalChangeState(
                title: "Set the quota of “\(schema)”?", message: "The tables in \(database).\(schema) may take \(limit).",
                actionTitle: "Set Quota", connection: runner,
                change: RelationalChange(statements: [statement], database: database, dialect: dialect),
                notes: ["A schema over its quota takes no more rows until it’s back under, and the transaction that took it over fails."])
            state.present(over: window)
        }
    }
}
