import Foundation

/// How the explorer draws a server: which databases, whether system objects show, and whether objects are grouped by
/// schema. A connection’s profile gives the first two.
public struct SQLServerExplorerOptions: Hashable, Sendable, Codable {
    /// Lists every database the login can see; otherwise only `database`.
    public var showsAllDatabases: Bool
    /// The one database listed when `showsAllDatabases` is off; empty means the session’s default database.
    public var database: String
    /// Hides system databases and the System folders (system tables, views, procedures, functions, data types and
    /// the broker’s and endpoints’ system objects).
    public var hidesSystemObjects: Bool
    /// Draws each schema as a node holding its tables, views, synonyms and programmability, rather than one folder of
    /// each kind for the whole database.
    public var groupsBySchema: Bool

    public init(showsAllDatabases: Bool = true, database: String = "", hidesSystemObjects: Bool = true, groupsBySchema: Bool = false) {
        self.showsAllDatabases = showsAllDatabases
        self.database = database
        self.hidesSystemObjects = hidesSystemObjects
        self.groupsBySchema = groupsBySchema
    }

    /// The options a connection’s profile asks for.
    public init(profile: SQLServerProfile, groupsBySchema: Bool = false) {
        self.init(showsAllDatabases: profile.showsAllDatabases, database: profile.database, hidesSystemObjects: profile.hidesSystemObjects,
                  groupsBySchema: groupsBySchema)
    }
}

/// A folder’s filter, applied by the server so only matching objects are read: a name match, and where the folder has
/// them, a schema, an owner, a creation date range, memory-optimized and natively compiled. Each folder keeps its own
/// filter; it doesn’t reach into subfolders.
public struct SQLServerExplorerFilter: Hashable, Sendable, Codable {
    /// How the name is matched.
    public enum Match: String, Hashable, Sendable, Codable, CaseIterable {
        case contains
        case startsWith
        case equals
        case doesNotContain
        case doesNotEqual
    }

    /// Text the names are matched against, ignoring case as the database’s collation does; empty matches every name.
    public var name: String
    /// How `name` is compared.
    public var nameMatch: Match
    /// Only objects in this schema.
    public var schema: String?
    /// Only objects this user owns.
    public var owner: String?
    /// Only objects made on or after, and before, these moments.
    public var createdAfter: Date?
    public var createdBefore: Date?
    /// Only memory-optimized tables (or only disk-based ones, for false).
    public var isMemoryOptimized: Bool?
    /// Only natively compiled procedures and functions (or only interpreted ones).
    public var isNativelyCompiled: Bool?
    /// Only columns in the primary key (or only those outside it).
    public var inPrimaryKey: Bool?

    public init(name: String = "", nameMatch: Match = .contains, schema: String? = nil, owner: String? = nil, createdAfter: Date? = nil,
                createdBefore: Date? = nil, isMemoryOptimized: Bool? = nil, isNativelyCompiled: Bool? = nil, inPrimaryKey: Bool? = nil) {
        self.name = name
        self.nameMatch = nameMatch
        self.schema = schema
        self.owner = owner
        self.createdAfter = createdAfter
        self.createdBefore = createdBefore
        self.isMemoryOptimized = isMemoryOptimized
        self.isNativelyCompiled = isNativelyCompiled
        self.inPrimaryKey = inPrimaryKey
    }

    /// Whether it lets everything through.
    public var isEmpty: Bool {
        name.isEmpty && schema == nil && owner == nil && createdAfter == nil && createdBefore == nil && isMemoryOptimized == nil
            && isNativelyCompiled == nil && inPrimaryKey == nil
    }
}

/// SQL Server’s explorer tree: databases and their folders and objects, server security, server objects, Always On,
/// management and SQL Server Agent, with state badges, lazy children and a search across databases.
///
/// Node ids are paths whose every ancestor’s id is a prefix of them at a "/" (`ancestorIDs(of:)`), so a search result
/// can be revealed by expanding its ancestors. Children are read when a node expands, one query per folder, on the
/// session’s pooled connection to the node’s database, so on Azure SQL Database each database is read on a connection
/// of its own. Folders and nodes that don’t exist on the server’s platform or version are left out.
public struct SQLServerExplorerTree: RelationalExplorerTree {
    /// What the server said about itself; nil before connecting.
    public var server: SQLServerServerInfo?
    /// How the tree is drawn; nil takes them from the session’s profile.
    public var options: SQLServerExplorerOptions?

    /// The tree for a server, drawn as the session’s profile asks.
    public init(server: SQLServerServerInfo?) {
        self.server = server
    }

    /// The tree for a server, drawn with `options` (nil: as the session’s profile asks).
    public init(server: SQLServerServerInfo?, options: SQLServerExplorerOptions?) {
        self.server = server
        self.options = options
    }

    /// What a read needs to know about the server and how to draw it.
    func context(_ session: any RelationalSession, database: String? = nil) async -> SQLServerExplorerContext {
        let sqlServer = session as? any SQLServerSession
        let features = await SQLServerCatalogFeatures.of(session, in: database ?? session.defaultDatabase)
        let options = options ?? sqlServer.map { SQLServerExplorerOptions(profile: $0.profile) } ?? SQLServerExplorerOptions()
        return SQLServerExplorerContext(session: session, server: server ?? sqlServer?.server, features: features, options: options)
    }

    // MARK: Reading

    /// Databases and Security, and where the server has them Server Objects, Always On (dimmed until it’s enabled),
    /// Management and SQL Server Agent (badged when its procedures are off or it isn’t running).
    public func roots(session: any RelationalSession) async throws -> [RelationalExplorerNode] {
        try await serverRoots(context(session))
    }

    /// A node’s children, read in one query (or batch) on the node’s database.
    public func children(of node: RelationalExplorerNode, session: any RelationalSession) async throws -> [RelationalExplorerNode] {
        try await children(of: node, filter: nil, session: session)
    }

    /// A node’s children, the folder’s own objects narrowed by `filter` on the server (nil or empty for all). Folders
    /// of folders ignore it.
    public func children(of node: RelationalExplorerNode, filter: SQLServerExplorerFilter?, session: any RelationalSession) async throws
        -> [RelationalExplorerNode] {
        guard let kind = SQLServerExplorerKind(rawValue: node.kind) else { return [] }
        let context = await context(session, database: node.database)
        let filter = filter.flatMap { $0.isEmpty ? nil : $0 }
        return try await children(of: node, kind: kind, filter: filter, context: context)
    }

    /// Objects, columns, schemas, users, roles and logins whose names contain `text` (`*` and `%` stand for any run),
    /// in every database the tree shows, with the ids the tree gives them.
    public func search(_ text: String, session: any RelationalSession, limit: Int) async throws -> [RelationalExplorerNode] {
        try await search(text, limit: limit, context: context(session))
    }

    // MARK: Paths

    /// The ids of a node’s ancestors, from the top of the tree down: every prefix of its id that ends before a "/".
    public static func ancestorIDs(of id: String) -> [String] {
        let scalars = id.unicodeScalars
        return scalars.indices.filter { scalars[$0] == "/" }.map { String(scalars[..<$0]) }
    }

    /// A table’s or view’s traits, from its node (`values["traits"]`).
    public static func traits(of node: RelationalExplorerNode) -> RelationalObjectTraits {
        RelationalObjectTraits(rawValue: node.values["traits"].flatMap(UInt32.init) ?? 0)
    }
}

/// What a read needs to know: the session, the server’s facts and catalog features, and the tree’s options.
struct SQLServerExplorerContext: Sendable {
    let session: any RelationalSession
    let server: SQLServerServerInfo?
    let features: SQLServerCatalogFeatures
    let options: SQLServerExplorerOptions

    var engine: SQLServerEngineEdition? { server?.engineEdition ?? features.engineEdition }
    var isAzureSQLDatabase: Bool { engine == .sqlDatabase }
    var isManagedInstance: Bool { engine == .managedInstance }
    /// SQL Server someone installed, on Windows or Linux.
    var isInstalled: Bool { !(engine?.isCloud ?? false) }
    var isLinux: Bool { server?.hostPlatform.caseInsensitiveCompare("Linux") == .orderedSame }
    var isWindows: Bool { server?.hostPlatform.caseInsensitiveCompare("Windows") == .orderedSame }
    var showsSystem: Bool { !options.hidesSystemObjects }
    var hasAgent: Bool {
        if let server { return server.hasAgent }
        switch engine {
        case .standard, .enterprise, .managedInstance: return true
        default: return false
        }
    }

    /// The database server-level folders are read in: master.
    var master: String { "master" }

    /// The values the tree’s roots carry: the server’s collation, which compares databases’ and server objects’ names
    /// (`SQLServerExplorerNodes.nameCollation`).
    var rootValues: [String: String] { SQLServerExplorerNodes.rootValues(collation: server?.collation) }
}
