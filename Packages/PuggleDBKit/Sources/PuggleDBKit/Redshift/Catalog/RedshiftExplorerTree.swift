import Foundation

/// The explorer's tree for an Amazon Redshift cluster or Serverless workgroup:
///
/// - Databases: local ones, those made from datashares and the data catalog Redshift mounts, each with its schemas
///   (local, external and datashare ones, Redshift's own last), each local or datashare schema with Tables, Views,
///   Functions and Procedures, and an external schema with its Tables; a table with its Columns and Keys, a view or
///   an external table with its Columns.
/// - What other areas add after the databases (`branches`): the Sharing area's Datashares, the datashares this
///   namespace shares and those it's given (`RedshiftSharingExplorer`).
/// - The cluster or workgroup the session signed in to, which needs no SQL.
///
/// Every list is read when its node is expanded, with SHOW on the session's own database (which reads every database
/// without signing in again), and the SVV views when Redshift refuses SHOW; a warning Redshift sends while reading a
/// list, and a note when SHOW couldn't list it, follow the list as nodes of their own (`notice`). Nothing reads on
/// its own: a Serverless workgroup bills every query, so each expansion and Find in Explorer is one or two reads, and
/// the explorer keeps what it read until a refresh.
///
/// Node ids are paths whose every ancestor's id is a prefix of them at a "/"
/// (`databases/database:dev/schema:public/tables/table:sales/columns/column:id`), so a search result is revealed by
/// expanding its ancestors. A node's `kind` is a `RedshiftExplorerKind` raw value; `values` holds what Redshift said
/// of it (a database's and a schema's `type` as SHOW gives it, a table's `redshiftKind`, `origin` and `distStyle`).
public struct RedshiftExplorerTree: RelationalExplorerTree {
    public init() {}

    /// A part of the tree another area reads: the node it adds after the databases, and the nodes whose children it
    /// reads.
    public struct Branch: Sendable {
        public var root: @Sendable () -> RelationalExplorerNode
        public var handles: @Sendable (RelationalExplorerNode) -> Bool
        public var children: @Sendable (RelationalExplorerNode, any RelationalSession) async throws -> [RelationalExplorerNode]

        public init(root: @escaping @Sendable () -> RelationalExplorerNode, handles: @escaping @Sendable (RelationalExplorerNode) -> Bool,
                    children: @escaping @Sendable (RelationalExplorerNode, any RelationalSession) async throws -> [RelationalExplorerNode]) {
            self.root = root
            self.handles = handles
            self.children = children
        }
    }

    /// The parts of the tree other areas read, in the order their nodes follow the databases.
    static let branches: [Branch] = [
        Branch(root: { RedshiftSharingExplorer.folder }, handles: RedshiftSharingExplorer.handles, children: RedshiftSharingExplorer.children),
    ]

    public func roots(session: any RelationalSession) async throws -> [RelationalExplorerNode] {
        [Self.folder(.databases, under: nil)] + Self.branches.map { $0.root() } + [Self.deploymentNode(of: session)].compactMap { $0 }
    }

    public func children(of node: RelationalExplorerNode, session: any RelationalSession) async throws -> [RelationalExplorerNode] {
        if let branch = Self.branches.first(where: { $0.handles(node) }) { return try await branch.children(node, session) }
        guard let kind = RedshiftExplorerKind(rawValue: node.kind) else { return [] }
        let database = node.database ?? ""
        let schema = node.values["schema"] ?? ""
        switch kind {
        case .databases:
            let listing = try await RedshiftCatalogReader.databases(session: session)
            let current = session.defaultDatabase
            let ordered = listing.items.filter { !$0.isSystem } + listing.items.filter(\.isSystem)
            return ordered.map { Self.databaseNode($0, isCurrent: ScalarName.same($0.name, current), under: node) } + Self.notices(listing.notes, under: node)
        case .database:
            let listing = try await RedshiftCatalogReader.schemaInfos(in: database, session: session)
            let ordered = listing.items.filter { !$0.isSystem } + listing.items.filter(\.isSystem)
            return ordered.map { Self.schemaNode($0, under: node) } + Self.notices(listing.notes, under: node)
        case .schema:
            let folders: [RedshiftExplorerKind] = node.values["schemaOrigin"] == RedshiftObjectOrigin.external.rawValue ? [.tables]
                : RedshiftExplorerKind.schemaFolders
            return folders.map { Self.folder($0, under: node) }
        case .tables, .views:
            let origin = node.values["schemaOrigin"].flatMap(RedshiftObjectOrigin.init(rawValue:)) ?? .local
            let listing = try await RedshiftCatalogReader.catalogObjects(in: schema, database: database, origin: origin, session: session)
            if kind == .tables {
                let tables = listing.items.filter { !$0.kind.isView }
                return tables.map { Self.tableNode($0, under: node) } + Self.notices(listing.notes, under: node)
            }
            let views = listing.items.filter(\.kind.isView)
            var notes = listing.notes
            var states: [ScalarName: RedshiftMaterializedViewInfo] = [:]
            if views.contains(where: { $0.kind == .materializedView }) {
                do {
                    for info in try await RedshiftCatalogReader.materializedViews(in: database, schema: schema, session: session) {
                        states[ScalarName(info.ref.name)] = info
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    notes.append("Materialized views’ state couldn’t be read: " + error.localizedDescription)
                }
            }
            return views.map { Self.viewNode($0, state: states[ScalarName($0.ref.name)], under: node) } + Self.notices(notes, under: node)
        case .functions, .procedures:
            let listing = try await RedshiftCatalogReader.routineList(in: schema, database: database, functions: kind == .functions,
                                                                      procedures: kind == .procedures, session: session)
            return listing.items.map { Self.routineNode($0, under: node) } + Self.notices(listing.notes, under: node)
        case .table:
            let isExternal = node.values["redshiftKind"] == RedshiftObjectKind.externalTable.rawValue
            return isExternal ? [Self.folder(.columns, under: node)] : [Self.folder(.columns, under: node), Self.folder(.keys, under: node)]
        case .view:
            return [Self.folder(.columns, under: node)]
        case .columns:
            guard let object = node.object else { return [] }
            return try await RedshiftCatalogReader.columnFacts(of: object, session: session).map { Self.columnNode($0, of: object, under: node) }
        case .keys:
            guard let object = node.object else { return [] }
            let listing = try await RedshiftCatalogReader.keys(of: object, session: session)
            return listing.items.map { Self.keyNode($0, of: object, under: node) } + Self.notices(listing.notes, under: node)
        default:
            return []
        }
    }

    /// Databases, schemas, tables and views whose names contain `text` (`*` and `%` stand for any run, case ignored),
    /// across the cluster, with the ids the tree gives them: at most `limit` of them. Databases come from SHOW
    /// DATABASES; schemas from SVV_ALL_SCHEMAS and tables and views from SVV_ALL_TABLES, which reach every database
    /// (`pg_namespace` and `pg_class` in the session's own database when Redshift refuses them). Three reads, each
    /// billed on Serverless.
    public func search(_ text: String, session: any RelationalSession, limit: Int) async throws -> [RelationalExplorerNode] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }
        let pattern = Self.likePattern(trimmed)
        let databases = try await RedshiftCatalogReader.databases(session: session).items
        let root = Self.folder(.databases, under: nil)
        let current = session.defaultDatabase
        func node(ofDatabase name: String) -> RelationalExplorerNode {
            let info = databases.first { ScalarName.same($0.name, name) } ?? RedshiftDatabaseInfo(name: name)
            return Self.databaseNode(info, isCurrent: ScalarName.same(name, current), under: root)
        }
        var found: [RelationalExplorerNode] = []
        for database in databases where found.count < limit && Self.matches(database.name, trimmed) {
            found.append(node(ofDatabase: database.name))
        }
        guard found.count < limit else { return found }
        let schemaRows = try await Self.searchRows([
            "SELECT * FROM svv_all_schemas WHERE schema_name ILIKE " + pattern + " ORDER BY database_name, schema_name LIMIT \(limit)",
            "SELECT current_database() AS database_name, nspname AS schema_name FROM pg_namespace WHERE nspname ILIKE " + pattern
                + " ORDER BY nspname LIMIT \(limit)",
        ], session: session)
        for row in schemaRows where found.count < limit {
            let info = RedshiftCatalogRows.schema(row, database: current)
            found.append(Self.schemaNode(info, under: node(ofDatabase: info.database)))
        }
        guard found.count < limit else { return found }
        let tableRows = try await Self.searchRows([
            "SELECT * FROM svv_all_tables WHERE table_name ILIKE " + pattern + " ORDER BY database_name, schema_name, table_name LIMIT \(limit)",
            "SELECT current_database() AS database_name, n.nspname AS schema_name, c.relname AS table_name,"
                + " CASE c.relkind WHEN 'v' THEN 'VIEW' ELSE 'TABLE' END AS table_type FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace"
                + " WHERE c.relkind IN ('r', 'v') AND c.relname ILIKE " + pattern + " ORDER BY n.nspname, c.relname LIMIT \(limit)",
        ], session: session)
        for row in tableRows where found.count < limit {
            let object = RedshiftCatalogRows.object(row, database: current, schema: "", origin: .local)
            guard !object.ref.name.isEmpty, !RedshiftCatalogRows.isMaterializedViewStorage(object) else { continue }
            let schemaInfo = RedshiftSchemaInfo(database: object.ref.database, name: object.ref.schema,
                                                type: object.origin == .external ? "external" : "local")
            let schemaNode = Self.schemaNode(schemaInfo, under: node(ofDatabase: object.ref.database))
            found.append(object.kind.isView ? Self.viewNode(object, state: nil, under: Self.folder(.views, under: schemaNode))
                : Self.tableNode(object, under: Self.folder(.tables, under: schemaNode)))
        }
        return found
    }

    /// The ids of a node's ancestors, from the top of the tree down: every prefix of its id that ends before a "/".
    public static func ancestorIDs(of id: String) -> [String] {
        var ancestors: [String] = []
        var index = id.startIndex
        while let slash = id[index...].firstIndex(of: "/") {
            ancestors.append(String(id[..<slash]))
            index = id.index(after: slash)
        }
        return ancestors
    }

    // MARK: Reading

    /// The rows of the first read Redshift answers, on the session's own database; none when it refuses them all.
    private static func searchRows(_ reads: [String], session: any RelationalSession) async throws -> [RedshiftCatalogRow] {
        try await RedshiftCatalogReader.onSessionDatabase(session) { connection in
            for read in reads {
                if let rows = try await RedshiftCatalogQueries.optionalRows(read, on: connection) { return rows }
            }
            return []
        }
    }

    /// A LIKE pattern for names that contain `text`: `*` and `%` stand for any run, `_` and `\` are themselves.
    static func likePattern(_ text: String) -> String {
        var pattern = String.UnicodeScalarView(["%"])
        for scalar in text.unicodeScalars {
            switch scalar {
            case "*", "%": pattern.append("%")
            case "_", "\\":
                pattern.append("\\")
                pattern.append(scalar)
            default: pattern.append(scalar)
            }
        }
        pattern.append("%")
        return RedshiftLiterals.string(String(pattern))
    }

    /// Whether a name contains `text`, case ignored, `*` and `%` standing for any run.
    static func matches(_ name: String, _ text: String) -> Bool {
        let parts = text.lowercased().split(whereSeparator: { $0 == "*" || $0 == "%" }).map(String.init)
        var rest = Substring(name.lowercased())
        for part in parts {
            guard let range = rest.range(of: part) else { return false }
            rest = rest[range.upperBound...]
        }
        return true
    }

    // MARK: Nodes

    /// A name made safe for an id's component: `%`, `/`, `:`, `.` and every scalar past ASCII as its UTF-8 bytes
    /// (`%2F`, `%C3%A9`), so two quoted names that differ only in how an accent is written stay two.
    static func escape(_ name: String) -> String {
        var escaped = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            guard !scalar.isASCII || ["%", "/", ":", "."].contains(scalar) else {
                escaped.append(scalar)
                continue
            }
            for byte in String(scalar).utf8 { escaped.append(contentsOf: String(format: "%%%02X", byte).unicodeScalars) }
        }
        return String(escaped)
    }

    /// What a node's children keep of the schema they're in: its name and origin.
    private static func inherited(_ node: RelationalExplorerNode?) -> [String: String] {
        var values: [String: String] = [:]
        if let schema = node?.values["schema"] { values["schema"] = schema }
        if let origin = node?.values["schemaOrigin"] { values["schemaOrigin"] = origin }
        return values
    }

    static func folder(_ kind: RedshiftExplorerKind, under parent: RelationalExplorerNode?) -> RelationalExplorerNode {
        RelationalExplorerNode(id: (parent.map { $0.id + "/" } ?? "") + kind.rawValue, kind: kind.rawValue, title: kind.title ?? kind.rawValue,
                               symbol: kind.symbol, isExpandable: true, database: parent?.database, object: parent?.object, values: inherited(parent))
    }

    static func item(_ kind: RedshiftExplorerKind, _ name: String, under parent: RelationalExplorerNode, title: String, detail: String? = nil,
                     badges: [RelationalExplorerBadge] = [], isExpandable: Bool = false, isDimmed: Bool = false, database: String? = nil,
                     object: RelationalObjectRef? = nil, target: RelationalDefinitionTarget?, values: [String: String] = [:]) -> RelationalExplorerNode {
        RelationalExplorerNode(id: parent.id + "/" + kind.rawValue + ":" + escape(name), kind: kind.rawValue, title: title, detail: detail,
                               symbol: kind.symbol, badges: badges, isExpandable: isExpandable, isDimmed: isDimmed, database: database ?? parent.database,
                               object: object ?? parent.object, target: target, values: inherited(parent).merging(values) { _, new in new })
    }

    /// The values that have text, by their names.
    private static func present(_ values: [String: String?]) -> [String: String] {
        values.compactMapValues { $0.flatMap { $0.isEmpty ? nil : $0 } }
    }

    /// The cluster or workgroup the session signed in to, from its profile; nil for a session that isn't Redshift's.
    static func deploymentNode(of session: any RelationalSession) -> RelationalExplorerNode? {
        guard let profile = (session as? any RedshiftSession)?.profile else { return nil }
        switch profile.deployment {
        case .provisioned:
            let name = profile.effectiveClusterIdentifier
            return RelationalExplorerNode(id: RedshiftExplorerKind.cluster.rawValue, kind: RedshiftExplorerKind.cluster.rawValue, title: "Cluster",
                                          detail: name.isEmpty ? nil : name, symbol: RedshiftExplorerKind.cluster.symbol)
        case .serverless:
            let name = profile.effectiveWorkgroupName
            return RelationalExplorerNode(id: RedshiftExplorerKind.workgroup.rawValue, kind: RedshiftExplorerKind.workgroup.rawValue, title: "Workgroup",
                                          detail: name.isEmpty ? nil : name, symbol: RedshiftExplorerKind.workgroup.symbol)
        }
    }

    /// Sentences Redshift sent while reading a list, or about how it was read, after the list.
    static func notices(_ notes: [String], under parent: RelationalExplorerNode) -> [RelationalExplorerNode] {
        notes.enumerated().map { index, note in
            RelationalExplorerNode(id: parent.id + "/" + RedshiftExplorerKind.notice.rawValue + ":\(index + 1)", kind: RedshiftExplorerKind.notice.rawValue,
                                   title: note, symbol: RedshiftExplorerKind.notice.symbol, database: parent.database, object: parent.object,
                                   values: ["notice": note])
        }
    }

    static func databaseNode(_ info: RedshiftDatabaseInfo, isCurrent: Bool, under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        var badges: [RelationalExplorerBadge] = []
        if isCurrent { badges.append(RelationalExplorerBadge("Current", style: .accent)) }
        if info.origin != .local { badges.append(RelationalExplorerBadge(info.origin.displayName, style: .info)) }
        if info.isSystem { badges.append(RelationalExplorerBadge("System")) }
        var node = item(.database, info.name, under: parent, title: info.name, badges: badges, isExpandable: true, isDimmed: info.isSystem,
                        database: info.name, target: .other(kind: "database", database: info.name, schema: nil, name: info.name, parent: nil),
                        values: present(["name": info.name, "type": info.type, "origin": info.origin.rawValue, "owner": info.ownerID, "acl": info.acl,
                                         "isolation": info.isolationLevel, "parameters": info.parameters, "current": isCurrent ? "true" : "false",
                                         "system": info.isSystem ? "true" : "false"]))
        node.values.removeValue(forKey: "schema")
        node.values.removeValue(forKey: "schemaOrigin")
        return node
    }

    static func schemaNode(_ info: RedshiftSchemaInfo, under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        var badges: [RelationalExplorerBadge] = []
        if info.origin != .local { badges.append(RelationalExplorerBadge(info.origin.displayName, style: .info)) }
        if info.isSystem { badges.append(RelationalExplorerBadge("System")) }
        return item(.schema, info.name, under: parent, title: info.name, detail: info.origin == .external ? info.sourceDatabase : nil, badges: badges,
                    isExpandable: true, database: info.database, target: .schema(database: info.database, name: info.name),
                    values: present(["schema": info.name, "schemaOrigin": info.origin.rawValue, "name": info.name, "type": info.type,
                                     "origin": info.origin.rawValue, "owner": info.ownerID, "acl": info.acl, "sourceDatabase": info.sourceDatabase,
                                     "options": info.options, "system": info.isSystem ? "true" : "false"]))
    }

    /// A table, temporary table or external table: the kind the shared menus know as a table, its target an external
    /// table's for one.
    static func tableNode(_ object: RedshiftCatalogObject, under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        var badges: [RelationalExplorerBadge] = []
        if object.kind == .temporaryTable { badges.append(RelationalExplorerBadge("Temporary")) }
        if object.kind == .externalTable { badges.append(RelationalExplorerBadge("External", style: .info)) }
        return item(.table, object.ref.name, under: parent, title: object.ref.name, detail: object.distribution?.styleDescription, badges: badges,
                    isExpandable: true, database: object.ref.database, object: object.ref, target: .object(object.ref, object.kind.relationalKind),
                    values: objectValues(object))
    }

    /// A view, late-binding view or materialized view, with a materialized view's state when SVV_MV_INFO gave it.
    static func viewNode(_ object: RedshiftCatalogObject, state: RedshiftMaterializedViewInfo?, under parent: RelationalExplorerNode)
        -> RelationalExplorerNode {
        var badges: [RelationalExplorerBadge] = []
        if object.kind == .lateBindingView { badges.append(RelationalExplorerBadge("Late-Binding")) }
        if object.kind == .materializedView { badges.append(RelationalExplorerBadge("Materialized", style: .info)) }
        var values = objectValues(object)
        if let state {
            if state.refreshProblem != nil {
                badges.append(RelationalExplorerBadge("Can’t Refresh", style: .critical))
            } else if state.isStale == true {
                badges.append(RelationalExplorerBadge("Stale", style: .warning))
            }
            values.merge(present(["stale": state.isStale.map { $0 ? "true" : "false" }, "state": state.state.map(String.init),
                                  "refresh": state.refreshProblem ?? state.refreshMethod, "autoRefresh": state.autoRefresh ? "true" : "false"])) { _, new in new }
        }
        return item(.view, object.ref.name, under: parent, title: object.ref.name, badges: badges, isExpandable: true, database: object.ref.database,
                    object: object.ref, target: .object(object.ref, object.kind.relationalKind), values: values)
    }

    private static func objectValues(_ object: RedshiftCatalogObject) -> [String: String] {
        present(["name": object.ref.name, "redshiftKind": object.kind.rawValue, "origin": object.origin.rawValue, "owner": object.object.owner,
                 "comment": object.object.comment, "distStyle": object.distribution?.description, "acl": object.acl, "lastAltered": object.lastAltered,
                 "lastModified": object.lastModified])
    }

    static func routineNode(_ routine: RelationalRoutine, under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        let kind: RedshiftExplorerKind = routine.kind == .procedure ? .procedure : .function
        var badges: [RelationalExplorerBadge] = []
        if routine.kind == .aggregate { badges.append(RelationalExplorerBadge("Aggregate")) }
        return item(kind, routine.signature, under: parent, title: routine.signature, detail: routine.result.isEmpty ? nil : routine.result, badges: badges,
                    database: routine.database, target: .routine(routine),
                    values: present(["name": routine.name, "arguments": routine.arguments, "result": routine.result, "language": routine.language,
                                     "comment": routine.comment]))
    }

    static func columnNode(_ column: RedshiftColumnFacts, of object: RelationalObjectRef, under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        let info = column.column
        var detail = info.type.name
        if !info.isNullable { detail += ", not null" }
        var badges: [RelationalExplorerBadge] = []
        if column.isDistributionKey { badges.append(RelationalExplorerBadge("Dist Key", style: .accent)) }
        if let position = column.sortKeyPosition { badges.append(RelationalExplorerBadge("Sort Key \(position)", style: .info)) }
        if info.identity != .none { badges.append(RelationalExplorerBadge("Identity")) }
        let identity: String? = switch info.identity {
        case .always: "IDENTITY(\(info.identitySeed ?? "1"), \(info.identityIncrement ?? "1"))"
        case .byDefault: "GENERATED BY DEFAULT AS IDENTITY(\(info.identitySeed ?? "1"), \(info.identityIncrement ?? "1"))"
        default: nil
        }
        return item(.column, info.name, under: parent, title: info.name, detail: detail, badges: badges, object: object,
                    target: .other(kind: "column", database: object.database, schema: object.schema, name: info.name, parent: object),
                    values: present(["name": info.name, "type": info.type.name, "nullable": info.isNullable ? "true" : "false",
                                     "default": info.defaultExpression, "comment": info.comment, "encoding": column.encoding,
                                     "distKey": column.isDistributionKey ? "true" : nil, "sortKey": column.sortKeyPosition.map(String.init),
                                     "collation": info.collation, "identity": identity]))
    }

    static func keyNode(_ key: RelationalConstraint, of object: RelationalObjectRef, under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        let kind: RedshiftExplorerKind = key.kind == .primaryKey ? .primaryKey : key.kind == .unique ? .uniqueKey : .foreignKey
        return item(kind, key.name, under: parent, title: key.name, detail: key.columns.joined(separator: ", "), object: object,
                    target: .other(kind: kind.rawValue, database: object.database, schema: object.schema, name: key.name, parent: object),
                    values: ["name": key.name, "definition": key.definition])
    }
}
