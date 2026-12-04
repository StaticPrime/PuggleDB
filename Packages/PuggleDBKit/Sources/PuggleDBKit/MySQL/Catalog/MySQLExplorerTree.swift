import Foundation

/// How the explorer draws a MySQL server: which databases, and whether the system’s show. A connection’s profile gives
/// them.
public struct MySQLExplorerOptions: Hashable, Sendable, Codable {
    /// Lists every database the account can see; otherwise only `database`.
    public var showsAllDatabases: Bool
    /// The one database listed when `showsAllDatabases` is off; empty lists every database anyway.
    public var database: String
    /// Shows `mysql`, `information_schema`, `performance_schema` and `sys` (in a System Databases folder) and the
    /// server’s own accounts.
    public var showsSystemDatabases: Bool

    public init(showsAllDatabases: Bool = true, database: String = "", showsSystemDatabases: Bool = false) {
        self.showsAllDatabases = showsAllDatabases
        self.database = database
        self.showsSystemDatabases = showsSystemDatabases
    }

    /// The options a connection’s profile asks for.
    public init(profile: MySQLProfile) {
        self.init(showsAllDatabases: profile.showsAllDatabases, database: profile.database, showsSystemDatabases: profile.showsSystemDatabases)
    }

    /// Whether the tree lists only one database.
    var listsOneDatabase: Bool { !showsAllDatabases && !database.isEmpty }
}

/// MySQL’s explorer tree: databases with their tables (columns, indexes, foreign keys, checks, triggers, partitions),
/// views, stored procedures, functions and events; the server’s users and roles (the admin screens hang off those
/// folders); and for Aurora a Cluster node with its instances, badged writer or reader, from what the instance the
/// session reached sees. Children are read when a node expands, one query (or two) on the node’s database; search runs
/// across every database the tree shows.
///
/// Node ids are paths whose every ancestor’s id is a prefix of them at a "/" (`databases/database:shop/tables/table:orders/columns/column:id`),
/// so a search result is revealed by expanding its ancestors. A node’s `kind` is a `MySQLExplorerKind` raw value.
public struct MySQLExplorerTree: RelationalExplorerTree {
    /// What the server said about itself; nil before connecting.
    public var server: MySQLServerInfo?
    /// How the tree is drawn; nil takes it from the session’s profile.
    public var options: MySQLExplorerOptions?

    /// The tree for a server, drawn as the session’s profile asks.
    public init(server: MySQLServerInfo?) {
        self.server = server
    }

    /// The tree for a server, drawn with `options` (nil: as the session’s profile asks).
    public init(server: MySQLServerInfo?, options: MySQLExplorerOptions?) {
        self.server = server
        self.options = options
    }

    /// What a read needs to know about the server and how to draw it.
    func context(_ session: any RelationalSession) -> MySQLExplorerContext {
        let mySQL = session as? any MySQLSession
        let options = options ?? mySQL.map { MySQLExplorerOptions(profile: $0.profile) } ?? MySQLExplorerOptions()
        return MySQLExplorerContext(session: session, server: server ?? mySQL?.server, options: options)
    }

    // MARK: Reading

    /// Databases, Users and Roles, and for Aurora the Cluster.
    public func roots(session: any RelationalSession) async throws -> [RelationalExplorerNode] {
        let context = context(session)
        var roots = [MySQLExplorerNodes.databasesFolder, MySQLExplorerNodes.folder(.users, under: nil), MySQLExplorerNodes.folder(.roles, under: nil)]
        if context.server?.isAurora == true { roots.append(clusterNode(context)) }
        return roots
    }

    /// A node’s children, read in one query (or two) on the node’s database.
    public func children(of node: RelationalExplorerNode, session: any RelationalSession) async throws -> [RelationalExplorerNode] {
        guard let kind = MySQLExplorerKind(rawValue: node.kind) else { return [] }
        let context = context(session)
        switch kind {
        case .databases: return try await databases(under: node, system: false, context)
        case .systemDatabases: return try await databases(under: node, system: true, context)
        case .users: return try await accounts(under: node, roles: false, context)
        case .roles: return try await accounts(under: node, roles: true, context)
        case .cluster: return await instances(under: node, context)
        case .database: return try await databaseFolders(node, context)
        case .tables: return try await objects(under: node, views: false, context)
        case .views: return try await objects(under: node, views: true, context)
        case .sequences: return try await sequences(under: node, context)
        case .table: return tableFolders(node, context)
        case .view: return [MySQLExplorerNodes.folder(.columns, under: node)]
        case .columns: return try await columns(under: node, context)
        case .indexes: return try await indexes(under: node, context)
        case .foreignKeys: return try await foreignKeys(under: node, context)
        case .checks: return try await checks(under: node, context)
        case .triggers: return try await triggers(under: node, context)
        case .partitions: return try await partitions(under: node, context)
        case .partition: return try await subpartitions(under: node, context)
        case .storedProcedures: return try await routines(under: node, kind: .procedure, context)
        case .functions: return try await routines(under: node, kind: .function, context)
        case .storedProcedure, .function: return try await parameters(under: node, context)
        case .events: return try await events(under: node, context)
        default: return []
        }
    }

    /// Databases, tables, views, columns, routines, triggers and events whose names contain `text` (`*` and `%` stand
    /// for any run, case ignored), in every database the tree shows, with the ids the tree gives them.
    public func search(_ text: String, session: any RelationalSession, limit: Int) async throws -> [RelationalExplorerNode] {
        try await search(text, limit: limit, context: context(session))
    }

    // MARK: Paths

    /// The ids of a node’s ancestors, from the top of the tree down: every prefix of its id that ends before a "/".
    public static func ancestorIDs(of id: String) -> [String] {
        var ancestors: [String] = []
        var index = id.startIndex
        while let slash = id[index...].firstIndex(of: "/") {
            ancestors.append(String(id[..<slash]))
            index = id.index(after: slash)
        }
        return ancestors
    }

    /// A table’s or view’s traits, from its node (`values["traits"]`).
    public static func traits(of node: RelationalExplorerNode) -> RelationalObjectTraits {
        RelationalObjectTraits(rawValue: node.values["traits"].flatMap(UInt32.init) ?? 0)
    }

    // MARK: Errors

    /// Runs a read, saying what was being listed when it fails (“PuggleDB couldn’t list the users: …”).
    func listing<T: Sendable>(_ what: String, _ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as MySQLCatalogError {
            throw error
        } catch {
            throw MySQLCatalogErrors.listing(what, error)
        }
    }
}

/// What a read needs to know: the session, the server’s facts and the tree’s options.
struct MySQLExplorerContext: Sendable {
    let session: any RelationalSession
    let server: MySQLServerInfo?
    let options: MySQLExplorerOptions

    var showsSystem: Bool { options.showsSystemDatabases }

    /// The reader for this server.
    var reader: MySQLCatalogReader { MySQLCatalogReader(server: server) }

    /// The SQL condition that keeps a query to the databases the tree shows, on `column`; "" for all of them.
    func databaseFilter(_ column: String) -> String {
        if options.listsOneDatabase { return "\(column) = " + MySQLCatalogText.literal(options.database) }
        guard !showsSystem else { return "" }
        return "\(column) NOT IN (" + MySQLDatabaseInfo.systemNames.sorted().map(MySQLCatalogText.literal).joined(separator: ", ") + ")"
    }
}
