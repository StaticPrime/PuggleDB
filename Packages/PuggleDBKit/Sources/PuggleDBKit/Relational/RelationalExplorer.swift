import Foundation

/// One node of the explorer's tree: a database, a folder, an object, a column, a login, a job… Each kind's catalog
/// supplies the tree (`RelationalExplorerTree`); the shared explorer shows it, and picks menus by `kind`.
public struct RelationalExplorerNode: Hashable, Sendable, Identifiable, Codable {
    /// A path that names the node and stays the same across refreshes, so selection and expansion survive them:
    /// "db:shop/schema:dbo/table:Orders/columns".
    public var id: String
    /// What the node is, in the kind's own words, which picks its menu: "database", "tables", "table", "column", "login",
    /// "job"… Shared menus rely on "database", "schema", "table", "view" and "column"; the rest are the kind's.
    public var kind: String
    public var title: String
    /// Secondary text shown after the title: a column's type, a table's row count.
    public var detail: String?
    /// An SF Symbol's name.
    public var symbol: String
    public var badges: [RelationalExplorerBadge]
    /// Whether it has children to ask for (they're read when it's expanded).
    public var isExpandable: Bool
    /// Shown dimmed: an offline database, a disabled job or login.
    public var isDimmed: Bool
    /// The database it belongs to; nil for server-level nodes.
    public var database: String?
    /// The table-like object it is, or belongs to.
    public var object: RelationalObjectRef?
    /// What it stands for when its definition can be written out or it can be acted on by name.
    public var target: RelationalDefinitionTarget?
    /// The kind's own identifiers for it, by name: "object_id", "job_id", "principal_id".
    public var values: [String: String]

    public init(id: String, kind: String, title: String, detail: String? = nil, symbol: String, badges: [RelationalExplorerBadge] = [],
                isExpandable: Bool = false, isDimmed: Bool = false, database: String? = nil, object: RelationalObjectRef? = nil,
                target: RelationalDefinitionTarget? = nil, values: [String: String] = [:]) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.symbol = symbol
        self.badges = badges
        self.isExpandable = isExpandable
        self.isDimmed = isDimmed
        self.database = database
        self.object = object
        self.target = target
        self.values = values
    }
}

/// A short label beside a node's title: "Offline", "Read-only", "Primary".
public struct RelationalExplorerBadge: Hashable, Sendable, Codable {
    /// How it's colored.
    public enum Style: String, Hashable, Sendable, Codable, CaseIterable {
        case neutral
        case info
        case warning
        /// Something wrong: a suspect database.
        case critical
        /// The app's accent color: the primary replica, the current database.
        case accent
    }

    public var text: String
    public var style: Style

    public init(_ text: String, style: Style = .neutral) {
        self.text = text
        self.style = style
    }
}

/// A kind's explorer tree: its top nodes, each node's children, and a search across databases.
public protocol RelationalExplorerTree: Sendable {
    /// The nodes at the top of the tree: the server's databases and server-level folders.
    func roots(session: any RelationalSession) async throws -> [RelationalExplorerNode]

    /// A node's children, read when it's expanded.
    func children(of node: RelationalExplorerNode, session: any RelationalSession) async throws -> [RelationalExplorerNode]

    /// Nodes whose names match `text` (objects, columns, schemas, principals…) in any database, at most `limit` of
    /// them, for the explorer's search field. Each comes with what it needs to be shown and opened without its parents.
    func search(_ text: String, session: any RelationalSession, limit: Int) async throws -> [RelationalExplorerNode]
}
