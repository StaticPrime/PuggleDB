import Foundation

/// What a node of Snowflake's explorer tree is: its `RelationalExplorerNode.kind`. Folders hold items; databases,
/// schemas, tables, views and columns use the words the shared menus know ("database", "schema", "table", "view",
/// "column"), and keys the shared constraint words ("primaryKey", "uniqueKey", "foreignKey").
public enum SnowflakeExplorerKind: String, Hashable, Sendable, CaseIterable {
    // The account
    case databases, systemDatabases, warehouses, roles, users
    case database, warehouse, role, user
    case schema
    // A schema's folders and what they hold
    case tables, views, stages, fileFormats, sequences, streams, tasks, pipes, functions, procedures, alerts
    case table, view, stage, fileFormat, sequence, stream, task, pipe, function, procedure, alert
    // A table's or view's folders and what they hold
    case columns, keys, indexes
    case column, primaryKey, uniqueKey, foreignKey, index

    /// It's a folder: it holds items and has no target of its own.
    public var isFolder: Bool { title != nil }

    /// A folder's title: "File Formats", "System Databases"; nil for an item.
    public var title: String? {
        switch self {
        case .databases: "Databases"
        case .systemDatabases: "System and Shared Databases"
        case .warehouses: "Warehouses"
        case .roles: "Roles"
        case .users: "Users"
        case .tables: "Tables"
        case .views: "Views"
        case .stages: "Stages"
        case .fileFormats: "File Formats"
        case .sequences: "Sequences"
        case .streams: "Streams"
        case .tasks: "Tasks"
        case .pipes: "Pipes"
        case .functions: "Functions"
        case .procedures: "Procedures"
        case .alerts: "Alerts"
        case .columns: "Columns"
        case .keys: "Keys"
        case .indexes: "Indexes"
        default: nil
        }
    }

    /// The folders under a schema, in order.
    static let schemaFolders: [SnowflakeExplorerKind] = [.tables, .views, .stages, .fileFormats, .sequences, .streams, .tasks, .pipes, .functions, .procedures, .alerts]

    /// The `.other` target kind of a schema's object that isn't a table, view or sequence, in the words DDL takes
    /// ("file format" is `FILE FORMAT`).
    var targetKind: String? {
        switch self {
        case .stage: "stage"
        case .fileFormat: "file format"
        case .stream: "stream"
        case .task: "task"
        case .pipe: "pipe"
        case .alert: "alert"
        case .warehouse: "warehouse"
        case .role: "role"
        case .user: "user"
        case .database: "database"
        default: nil
        }
    }

    /// An SF Symbol's name.
    var symbol: String {
        switch self {
        case .databases, .systemDatabases: "cylinder.split.1x2"
        case .warehouses: "server.rack"
        case .roles: "person.2.badge.key"
        case .users: "person.2"
        case .database: "cylinder"
        case .warehouse: "cpu"
        case .role: "person.badge.key"
        case .user: "person"
        case .schema: "square.stack.3d.up"
        case .table: "tablecells"
        case .view: "eye"
        case .stage: "tray.full"
        case .fileFormat: "doc.text"
        case .sequence: "number.circle"
        case .stream: "arrow.triangle.branch"
        case .task: "clock.arrow.circlepath"
        case .pipe: "arrow.down.to.line"
        case .function: "function"
        case .procedure: "gearshape"
        case .alert: "bell"
        case .column: "circle.dashed"
        case .primaryKey: "key"
        case .uniqueKey: "key.horizontal"
        case .foreignKey: "link"
        case .index: "list.number"
        default: "folder"
        }
    }
}
