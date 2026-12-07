import Foundation

/// What a node of Redshift's explorer tree is: its `RelationalExplorerNode.kind`. Folders hold items; databases,
/// schemas, tables, views and columns use the words the shared menus know ("database", "schema", "table", "view",
/// "column"), and keys the shared constraint words ("primaryKey", "uniqueKey", "foreignKey").
public enum RedshiftExplorerKind: String, Hashable, Sendable, CaseIterable {
    // The cluster's or workgroup's databases
    case databases
    case database
    case schema
    // A schema's folders and what they hold
    case tables, views, functions, procedures
    case table, view, function, procedure
    // A table's or view's folders and what they hold
    case columns, keys
    case column, primaryKey, uniqueKey, foreignKey
    /// A sentence beside a list: a warning Redshift sent while reading it (a datashare it couldn't read), or how the
    /// list was read when SHOW couldn't list it.
    case notice
    /// The provisioned cluster the session signed in to, after the databases; its tools are the Cluster area's.
    case cluster
    /// The Serverless workgroup the session signed in to, after the databases; its tools are the Cluster area's.
    case workgroup

    /// It's a folder: it holds items and stands for nothing itself.
    public var isFolder: Bool { title != nil }

    /// A folder's title: "Databases", "Procedures"; nil for an item.
    public var title: String? {
        switch self {
        case .databases: "Databases"
        case .tables: "Tables"
        case .views: "Views"
        case .functions: "Functions"
        case .procedures: "Procedures"
        case .columns: "Columns"
        case .keys: "Keys"
        default: nil
        }
    }

    /// The folders under a local schema, or one made from a datashare, in order. An external schema holds only Tables.
    static let schemaFolders: [RedshiftExplorerKind] = [.tables, .views, .functions, .procedures]

    /// An SF Symbol's name.
    public var symbol: String {
        switch self {
        case .databases: "cylinder.split.1x2"
        case .database: "cylinder"
        case .schema: "square.stack.3d.up"
        case .table: "tablecells"
        case .view: "eye"
        case .function: "function"
        case .procedure: "gearshape"
        case .column: "circle.dashed"
        case .primaryKey: "key"
        case .uniqueKey: "key.horizontal"
        case .foreignKey: "link"
        case .notice: "exclamationmark.triangle"
        case .cluster: "server.rack"
        case .workgroup: "cloud"
        default: "folder"
        }
    }
}
