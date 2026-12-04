import Foundation

/// Every kind of node in MySQL’s explorer tree. A node’s `kind` is one of these raw values, which pick its menu;
/// `RelationalDefinitionTarget.other` uses the same words for the objects it names (`.other(kind: "event", …)`). The
/// shared menus rely on "database", "table", "view" and "column", and treat "foreignKey" and "checkConstraint" as
/// constraints of the table they belong to.
public enum MySQLExplorerKind: String, Hashable, Sendable, Codable, CaseIterable {
    // MARK: Server

    /// Databases, and System Databases inside it when system databases show.
    case databases, systemDatabases
    case database
    /// The server’s accounts: users and roles (the admin screens hang off these folders).
    case users, roles
    case user, role
    /// An Aurora cluster, as the instance the session reached sees it, and its instances.
    case cluster, instance

    // MARK: Database

    case tables, views, storedProcedures, functions, events
    case table, view, storedProcedure, function, event
    /// MariaDB’s sequences.
    case sequences, sequence

    // MARK: Table and routine

    /// A table’s or view’s folders.
    case columns, indexes, foreignKeys, checks, triggers, partitions
    case column, index, foreignKey, checkConstraint, trigger, partition
    /// A partition’s subpartition.
    case subpartition
    /// A procedure’s or function’s parameters, and a function’s return value (its last row).
    case parameters
    case parameter, returnValue

    /// Whether nodes of this kind hold other nodes by kind alone (folders), rather than standing for something.
    public var isFolder: Bool {
        switch self {
        case .databases, .systemDatabases, .users, .roles, .tables, .views, .storedProcedures, .functions, .events, .columns, .indexes, .foreignKeys,
             .checks, .triggers, .partitions, .parameters, .sequences:
            true
        default:
            false
        }
    }

    /// A folder’s title: "Stored Procedures", "Foreign Keys".
    public var title: String {
        switch self {
        case .databases: "Databases"
        case .systemDatabases: "System Databases"
        case .users: "Users"
        case .roles: "Roles"
        case .cluster: "Cluster"
        case .tables: "Tables"
        case .views: "Views"
        case .storedProcedures: "Stored Procedures"
        case .functions: "Functions"
        case .events: "Events"
        case .sequences: "Sequences"
        case .columns: "Columns"
        case .indexes: "Indexes"
        case .foreignKeys: "Foreign Keys"
        case .checks: "Checks"
        case .triggers: "Triggers"
        case .partitions: "Partitions"
        case .parameters: "Parameters"
        default: rawValue
        }
    }
}
