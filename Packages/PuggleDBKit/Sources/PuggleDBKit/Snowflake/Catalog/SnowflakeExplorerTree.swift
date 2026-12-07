import Foundation

/// The explorer's tree for a Snowflake account, read with SHOW and DESCRIBE (no warehouse wakes for it):
///
/// - Databases: each with its schemas, each schema with Tables (permanent, transient, temporary, dynamic, external,
///   Iceberg, hybrid and event tables, badged by kind), Views (secure and materialized ones badged), Stages, File
///   Formats, Sequences, Streams, Tasks, Pipes, Functions, Procedures and Alerts; a table with its Columns and Keys (and
///   a hybrid table's Indexes), a view with its Columns. `SNOWFLAKE` and shared and app databases are in System and
///   Shared Databases.
/// - Warehouses, Roles and Users: the account's own.
///
/// Node ids are paths whose every ancestor's id is a prefix of them at a "/"
/// (`databases/database:SHOP/schema:PUBLIC/tables/table:ORDERS/columns/column:ID`), so a search result is revealed by
/// expanding its ancestors. A node's `kind` is a `SnowflakeExplorerKind` raw value; `values` holds what SHOW said of it
/// (a table's `tableKind`, a warehouse's `state` and `size`…).
public struct SnowflakeExplorerTree: RelationalExplorerTree {
    public init() {}

    public func roots(session: any RelationalSession) async throws -> [RelationalExplorerNode] {
        [Self.folder(.databases, under: nil), Self.folder(.warehouses, under: nil), Self.folder(.roles, under: nil), Self.folder(.users, under: nil)]
    }

    public func children(of node: RelationalExplorerNode, session: any RelationalSession) async throws -> [RelationalExplorerNode] {
        guard let kind = SnowflakeExplorerKind(rawValue: node.kind) else { return [] }
        switch kind {
        case .schema:
            let folders = node.values["schema"] == "INFORMATION_SCHEMA" ? [.views] : SnowflakeExplorerKind.schemaFolders
            return folders.map { Self.folder($0, under: node) }
        case .table:
            return [Self.folder(.columns, under: node), Self.folder(.keys, under: node)]
                + (node.values["tableKind"] == SnowflakeTableKind.hybrid.rawValue ? [Self.folder(.indexes, under: node)] : [])
        case .view:
            return [Self.folder(.columns, under: node)]
        default:
            return try await session.withConnection(to: "") { connection in
                try await Self.children(of: node, kind: kind, on: connection)
            }
        }
    }

    /// Databases, schemas, tables, views and warehouses whose names contain `text` (`*` and `%` stand for any run, case
    /// ignored), across the account, with the ids the tree gives them: at most `limit` of them.
    public func search(_ text: String, session: any RelationalSession, limit: Int) async throws -> [RelationalExplorerNode] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }
        return try await session.withConnection(to: "") { connection in
            try await Self.search(trimmed, limit: limit, on: connection)
        }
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

    /// What a table node's DROP and rename name: a dynamic or Iceberg table as one (`DROP DYNAMIC TABLE`), since its
    /// node's target is a table's so it opens like one; the node's own target otherwise.
    public static func ddlTarget(of node: RelationalExplorerNode) -> RelationalDefinitionTarget? {
        guard case .object(let ref, .table)? = node.target else { return node.target }
        switch node.values["tableKind"] {
        case SnowflakeTableKind.dynamic.rawValue: return .other(kind: "dynamic table", database: ref.database, schema: ref.schema, name: ref.name, parent: nil)
        case SnowflakeTableKind.iceberg.rawValue: return .other(kind: "iceberg table", database: ref.database, schema: ref.schema, name: ref.name, parent: nil)
        default: return node.target
        }
    }

    // MARK: Reading

    private static func children(of node: RelationalExplorerNode, kind: SnowflakeExplorerKind, on connection: any RelationalConnection) async throws
        -> [RelationalExplorerNode] {
        let database = node.database ?? ""
        let schema = node.values["schema"] ?? ""
        let inSchema = " IN " + SnowflakeShowCommands.schemaScope(database, schema)
        switch kind {
        case .databases, .systemDatabases:
            let rows = try await SnowflakeShowCommands.pagedRows("SHOW DATABASES", on: connection)
            let system = kind == .systemDatabases
            var nodes = rows.filter { SnowflakeCatalogRows.isSystemDatabase($0) == system }.map { databaseNode($0, under: node) }
            if !system, rows.contains(where: SnowflakeCatalogRows.isSystemDatabase) { nodes.append(folder(.systemDatabases, under: node)) }
            return nodes
        case .database:
            let rows = try await SnowflakeShowCommands.pagedRows("SHOW SCHEMAS IN " + SnowflakeShowCommands.databaseScope(database), on: connection)
            let schemas = rows.filter { $0.name != "INFORMATION_SCHEMA" } + rows.filter { $0.name == "INFORMATION_SCHEMA" }
            return schemas.map { schemaNode($0, database: database, under: node) }
        case .tables:
            let tables = try await SnowflakeShowCommands.pagedRows("SHOW TABLES" + inSchema, on: connection)
            let objects = try await SnowflakeShowCommands.pagedRows("SHOW OBJECTS" + inSchema, on: connection)
            return SnowflakeCatalogRows.objects(tables: tables, objects: objects, views: [], database: database, schema: schema).map { object, tableKind in
                tableNode(object, kind: tableKind ?? .permanent, row: tables.first { SnowflakeNames.same($0.name, object.ref.name) }, under: node)
            }
        case .views:
            let rows = try await SnowflakeShowCommands.pagedRows("SHOW VIEWS" + inSchema, on: connection)
            return rows.map { viewNode($0, database: database, schema: schema, under: node) }
        case .stages, .fileFormats, .sequences, .streams, .tasks, .pipes, .alerts:
            let command: String = switch kind {
            case .stages: "SHOW STAGES"
            case .fileFormats: "SHOW FILE FORMATS"
            case .sequences: "SHOW SEQUENCES"
            case .streams: "SHOW STREAMS"
            case .tasks: "SHOW TASKS"
            case .pipes: "SHOW PIPES"
            default: "SHOW ALERTS"
            }
            let pages = [.streams, .tasks, .alerts].contains(kind)
            let rows = pages ? try await SnowflakeShowCommands.pagedRows(command + inSchema, on: connection)
                : try await SnowflakeShowCommands.rows(command + inSchema, on: connection)
            return rows.map { schemaObjectNode($0, folder: kind, database: database, schema: schema, under: node) }
        case .functions, .procedures:
            let procedure = kind == .procedures
            let rows = try await SnowflakeShowCommands.rows((procedure ? "SHOW PROCEDURES" : "SHOW FUNCTIONS") + inSchema, on: connection)
            return rows.compactMap { row in
                SnowflakeCatalogRows.routine(row, procedure: procedure, database: database, schema: schema).map { routineNode($0, row: row, under: node) }
            }
        case .columns:
            guard let object = node.object else { return [] }
            let rows = try await SnowflakeShowCommands.rows("DESCRIBE TABLE " + SnowflakeNames.qualified(object), on: connection)
            return SnowflakeCatalogRows.describedColumns(rows).map { columnNode($0, of: object, under: node) }
        case .keys:
            guard let object = node.object else { return [] }
            let table = " IN TABLE " + SnowflakeNames.qualified(object)
            let primary = SnowflakeCatalogRows.keys(try await SnowflakeShowCommands.optionalRows("SHOW PRIMARY KEYS" + table, on: connection),
                                                    kind: .primaryKey, enforced: false)
            let unique = SnowflakeCatalogRows.keys(try await SnowflakeShowCommands.optionalRows("SHOW UNIQUE KEYS" + table, on: connection),
                                                   kind: .unique, enforced: false)
            let foreign = SnowflakeCatalogRows.foreignKeys(try await SnowflakeShowCommands.optionalRows("SHOW IMPORTED KEYS" + table, on: connection),
                                                           enforced: false)
            return (primary + unique + foreign).map { keyNode($0, of: object, under: node) }
        case .indexes:
            guard let object = node.object else { return [] }
            let rows = try await SnowflakeShowCommands.rows("SHOW INDEXES IN TABLE " + SnowflakeNames.qualified(object), on: connection)
            return SnowflakeCatalogRows.indexes(rows).map { index in
                item(.index, index.name, under: node, title: index.name, detail: index.keys.map(\.column).joined(separator: ", "),
                     badges: index.isUnique ? [RelationalExplorerBadge("Unique")] : [], target: .index(object, index.name))
            }
        case .warehouses:
            return try await SnowflakeShowCommands.rows("SHOW WAREHOUSES", on: connection).map { warehouseNode($0, under: node) }
        case .roles:
            return try await SnowflakeShowCommands.rows("SHOW ROLES", on: connection).map { roleNode($0, under: node) }
        case .users:
            return try await SnowflakeShowCommands.pagedRows("SHOW USERS", on: connection).map { userNode($0, under: node) }
        default:
            return []
        }
    }

    private static func search(_ text: String, limit: Int, on connection: any RelationalConnection) async throws -> [RelationalExplorerNode] {
        let like = " " + SnowflakeShowCommands.likeContaining(text)
        let databases = try await SnowflakeShowCommands.pagedRows("SHOW DATABASES", on: connection)
        let system = Set(databases.filter(SnowflakeCatalogRows.isSystemDatabase).map(\.name))
        let root = folder(.databases, under: nil)
        func node(ofDatabase name: String) -> RelationalExplorerNode {
            let row = databases.first { $0.name == name } ?? SnowflakeShowRow(["name": name])
            return databaseNode(row, under: system.contains(name) ? folder(.systemDatabases, under: root) : root)
        }
        var found: [RelationalExplorerNode] = []
        for row in try await SnowflakeShowCommands.rows("SHOW DATABASES" + like, on: connection) where found.count < limit {
            found.append(node(ofDatabase: row.name))
        }
        for row in try await SnowflakeShowCommands.firstPage("SHOW SCHEMAS" + like + " IN ACCOUNT", on: connection).rows where found.count < limit {
            guard let database = row["database_name"] else { continue }
            found.append(schemaNode(row, database: database, under: node(ofDatabase: database)))
        }
        for row in try await SnowflakeShowCommands.firstPage("SHOW OBJECTS" + like + " IN ACCOUNT", on: connection).rows where found.count < limit {
            guard let database = row["database_name"], let schema = row["schema_name"] else { continue }
            let schemaParent = schemaNode(SnowflakeShowRow(["name": schema]), database: database, under: node(ofDatabase: database))
            if (row["kind"] ?? "").uppercased() == "VIEW" {
                found.append(viewNode(row, database: database, schema: schema, under: folder(.views, under: schemaParent)))
            } else {
                let kind = SnowflakeCatalogRows.tableKind(nil, object: row)
                let object = SnowflakeCatalogRows.table(row, kind: kind, database: database, schema: schema)
                found.append(tableNode(object, kind: kind, row: row, under: folder(.tables, under: schemaParent)))
            }
        }
        for row in try await SnowflakeShowCommands.rows("SHOW WAREHOUSES" + like, on: connection) where found.count < limit {
            found.append(warehouseNode(row, under: folder(.warehouses, under: nil)))
        }
        return found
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

    static func folder(_ kind: SnowflakeExplorerKind, under parent: RelationalExplorerNode?) -> RelationalExplorerNode {
        RelationalExplorerNode(id: (parent.map { $0.id + "/" } ?? "") + kind.rawValue, kind: kind.rawValue, title: kind.title ?? kind.rawValue, symbol: kind.symbol,
                               isExpandable: true, database: parent?.database, object: parent?.object, values: parent.map { schemaValues($0) } ?? [:])
    }

    static func item(_ kind: SnowflakeExplorerKind, _ name: String, under parent: RelationalExplorerNode, title: String, detail: String? = nil,
                     badges: [RelationalExplorerBadge] = [], isExpandable: Bool = false, isDimmed: Bool = false, database: String? = nil,
                     object: RelationalObjectRef? = nil, target: RelationalDefinitionTarget?, values: [String: String] = [:]) -> RelationalExplorerNode {
        RelationalExplorerNode(id: parent.id + "/" + kind.rawValue + ":" + escape(name), kind: kind.rawValue, title: title, detail: detail, symbol: kind.symbol,
                               badges: badges, isExpandable: isExpandable, isDimmed: isDimmed, database: database ?? parent.database,
                               object: object ?? parent.object, target: target, values: schemaValues(parent).merging(values) { _, new in new })
    }

    /// The schema a node is in (`values["schema"]`), which its children keep.
    private static func schemaValues(_ node: RelationalExplorerNode) -> [String: String] {
        node.values["schema"].map { ["schema": $0] } ?? [:]
    }

    /// The row's values for these columns, by their names, and its name.
    private static func values(_ row: SnowflakeShowRow, _ columns: [String]) -> [String: String] {
        var values = ["name": row.name]
        for column in columns { if let value = row[column] { values[column] = value } }
        return values
    }

    static func databaseNode(_ row: SnowflakeShowRow, under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        var badges: [RelationalExplorerBadge] = []
        if row.flag("is_current") { badges.append(RelationalExplorerBadge("Current", style: .accent)) }
        if SnowflakeCatalogRows.isSharedDatabase(row) { badges.append(RelationalExplorerBadge("Shared", style: .info)) }
        if (row["kind"] ?? "").uppercased() == "APPLICATION" { badges.append(RelationalExplorerBadge("App", style: .info)) }
        if (row["options"] ?? "").uppercased().contains("TRANSIENT") { badges.append(RelationalExplorerBadge("Transient")) }
        var node = item(.database, row.name, under: parent, title: row.name, badges: badges, isExpandable: true, database: row.name,
                        target: .other(kind: "database", database: row.name, schema: nil, name: row.name, parent: nil),
                        values: values(row, ["kind", "origin", "owner", "comment", "options", "retention_time", "is_current", "is_default", "created_on"]))
        node.values["system"] = SnowflakeCatalogRows.isSystemDatabase(row) ? "true" : "false"
        node.values.removeValue(forKey: "schema")
        return node
    }

    static func schemaNode(_ row: SnowflakeShowRow, database: String, under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        var badges: [RelationalExplorerBadge] = []
        let options = (row["options"] ?? "").uppercased()
        if options.contains("MANAGED ACCESS") { badges.append(RelationalExplorerBadge("Managed Access")) }
        if options.contains("TRANSIENT") { badges.append(RelationalExplorerBadge("Transient")) }
        if row.name == "INFORMATION_SCHEMA" { badges.append(RelationalExplorerBadge("System")) }
        var values = values(row, ["owner", "comment", "options", "retention_time", "created_on"])
        values["schema"] = row.name
        return item(.schema, row.name, under: parent, title: row.name, badges: badges, isExpandable: true, database: database,
                    target: .schema(database: database, name: row.name), values: values)
    }

    static func tableNode(_ object: RelationalObject, kind: SnowflakeTableKind, row: SnowflakeShowRow?, under parent: RelationalExplorerNode)
        -> RelationalExplorerNode {
        var values = row.map { values($0, ["rows", "bytes", "owner", "comment", "cluster_by", "retention_time", "change_tracking", "created_on"]) }
            ?? ["name": object.ref.name]
        values["tableKind"] = kind.rawValue
        values["traits"] = String(object.traits.rawValue)
        let badges = kind == .permanent ? [] : [RelationalExplorerBadge(kind.rawValue, style: kind == .dynamic || kind == .hybrid ? .info : .neutral)]
        let detail = object.estimatedRows >= 0 && kind.holdsOwnRows ? object.estimatedRows.formatted() + (object.estimatedRows == 1 ? " row" : " rows") : nil
        return item(.table, object.ref.name, under: parent, title: object.ref.name, detail: detail, badges: badges, isExpandable: true, database: object.ref.database,
                    object: object.ref, target: .object(object.ref, object.kind), values: values)
    }

    static func viewNode(_ row: SnowflakeShowRow, database: String, schema: String, under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        let object = SnowflakeCatalogRows.view(row, database: database, schema: schema)
        var badges: [RelationalExplorerBadge] = []
        if object.kind == .materializedView { badges.append(RelationalExplorerBadge("Materialized", style: .info)) }
        if row.flag("is_secure") { badges.append(RelationalExplorerBadge("Secure")) }
        return item(.view, row.name, under: parent, title: row.name, badges: badges, isExpandable: true, database: object.ref.database, object: object.ref,
                    target: .object(object.ref, object.kind), values: values(row, ["owner", "comment", "is_secure", "is_materialized", "created_on"]))
    }

    /// A stage, file format, sequence, stream, task, pipe or alert.
    static func schemaObjectNode(_ row: SnowflakeShowRow, folder: SnowflakeExplorerKind, database: String, schema: String,
                                 under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        let ref = RelationalObjectRef(database: row["database_name"] ?? database, schema: row["schema_name"] ?? schema, name: row.name)
        var detail: String?
        var badges: [RelationalExplorerBadge] = []
        var columns = ["owner", "comment", "created_on"]
        let kind: SnowflakeExplorerKind
        switch folder {
        case .stages:
            kind = .stage
            let type = (row["type"] ?? "").uppercased()
            detail = row.text("url")
            badges.append(RelationalExplorerBadge(type.contains("EXTERNAL") ? "External" : "Internal"))
            if type.contains("TEMPORARY") { badges.append(RelationalExplorerBadge("Temporary")) }
            columns += ["url", "type", "cloud", "region", "storage_integration", "directory_enabled"]
        case .fileFormats:
            kind = .fileFormat
            detail = row.text("type")
            columns += ["type", "format_options"]
        case .sequences:
            kind = .sequence
            detail = row.text("next_value").map { "next " + $0 + (row.text("interval").map { ", step " + $0 } ?? "") }
            columns += ["next_value", "interval", "ordered"]
        case .streams:
            kind = .stream
            detail = row.text("table_name")
            if row.flag("stale") { badges.append(RelationalExplorerBadge("Stale", style: .warning)) }
            if let mode = row.text("mode"), mode.uppercased() != "DEFAULT" { badges.append(RelationalExplorerBadge(mode.replacingOccurrences(of: "_", with: " ").capitalized)) }
            columns += ["table_name", "source_type", "type", "mode", "stale", "stale_after"]
        case .tasks, .alerts:
            kind = folder == .tasks ? .task : .alert
            detail = row.text("schedule")
            if let state = row.text("state") {
                badges.append(RelationalExplorerBadge(state.capitalized, style: state.uppercased() == "STARTED" || state.uppercased() == "RESUMED" ? .accent : .neutral))
            }
            columns += ["warehouse", "schedule", "state", "predecessors", "condition", "definition", "action"]
        default:
            kind = .pipe
            if row.text("notification_channel") != nil { badges.append(RelationalExplorerBadge("Auto-ingest", style: .info)) }
            columns += ["definition", "notification_channel", "integration", "pattern"]
        }
        let target: RelationalDefinitionTarget = kind == .sequence ? .object(ref, .sequence)
            : .other(kind: kind.targetKind ?? kind.rawValue, database: ref.database, schema: ref.schema, name: ref.name, parent: nil)
        return item(kind, row.name, under: parent, title: row.name, detail: detail, badges: badges, database: ref.database,
                    object: kind == .sequence ? ref : nil, target: target, values: values(row, columns))
    }

    static func routineNode(_ routine: RelationalRoutine, row: SnowflakeShowRow, under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        var badges: [RelationalExplorerBadge] = []
        if row.flag("is_secure") { badges.append(RelationalExplorerBadge("Secure")) }
        if row.flag("is_external_function") { badges.append(RelationalExplorerBadge("External")) }
        if routine.kind == .tableFunction { badges.append(RelationalExplorerBadge("Table")) }
        if routine.kind == .aggregate { badges.append(RelationalExplorerBadge("Aggregate")) }
        let kind: SnowflakeExplorerKind = routine.kind == .procedure ? .procedure : .function
        var values = values(row, ["arguments", "language", "is_secure", "is_external_function", "description", "created_on"])
        values["argumentTypes"] = routine.arguments
        return item(kind, routine.signature, under: parent, title: routine.signature, detail: routine.result.isEmpty ? nil : routine.result, badges: badges,
                    database: routine.database, target: .routine(routine), values: values)
    }

    static func columnNode(_ column: RelationalColumnInfo, of object: RelationalObjectRef, under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        var detail = column.type.name
        if !column.isNullable { detail += ", not null" }
        var badges: [RelationalExplorerBadge] = []
        if column.isPrimaryKey { badges.append(RelationalExplorerBadge("Primary Key", style: .accent)) }
        if column.identity != .none { badges.append(RelationalExplorerBadge("Identity")) }
        var values = ["name": column.name, "type": column.type.name, "nullable": column.isNullable ? "true" : "false"]
        if let value = column.defaultExpression { values["default"] = value }
        if let value = column.comment { values["comment"] = value }
        if let value = column.computedExpression { values["expression"] = value }
        return item(.column, column.name, under: parent, title: column.name, detail: detail, badges: badges, object: object,
                    target: .other(kind: "column", database: object.database, schema: object.schema, name: column.name, parent: object), values: values)
    }

    static func keyNode(_ key: RelationalConstraint, of object: RelationalObjectRef, under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        let kind: SnowflakeExplorerKind = key.kind == .primaryKey ? .primaryKey : key.kind == .unique ? .uniqueKey : .foreignKey
        return item(kind, key.name, under: parent, title: key.name, detail: key.columns.joined(separator: ", "), object: object,
                    target: .other(kind: kind.rawValue, database: object.database, schema: object.schema, name: key.name, parent: object),
                    values: ["name": key.name, "definition": key.definition])
    }

    static func warehouseNode(_ row: SnowflakeShowRow, under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        var badges: [RelationalExplorerBadge] = []
        if let state = row.text("state") {
            let upper = state.uppercased()
            badges.append(RelationalExplorerBadge(state.capitalized, style: upper == "STARTED" ? .accent : upper == "SUSPENDED" ? .neutral : .info))
        }
        if row.flag("is_current") { badges.append(RelationalExplorerBadge("Current", style: .accent)) }
        let columns = ["state", "type", "size", "min_cluster_count", "max_cluster_count", "started_clusters", "running", "queued", "auto_suspend",
                       "auto_resume", "is_current", "is_default", "owner", "comment", "resource_monitor", "scaling_policy", "created_on"]
        var node = item(.warehouse, row.name, under: parent, title: row.name, detail: row.text("size"), badges: badges, database: nil,
                        target: .other(kind: "warehouse", database: nil, schema: nil, name: row.name, parent: nil), values: values(row, columns))
        node.database = nil
        return node
    }

    static func roleNode(_ row: SnowflakeShowRow, under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        var badges: [RelationalExplorerBadge] = []
        if row.flag("is_current") { badges.append(RelationalExplorerBadge("Current", style: .accent)) }
        if row.flag("is_default") { badges.append(RelationalExplorerBadge("Default")) }
        let columns = ["is_current", "is_default", "is_inherited", "assigned_to_users", "granted_to_roles", "granted_roles", "owner", "comment", "created_on"]
        return item(.role, row.name, under: parent, title: row.name, detail: row.text("comment"), badges: badges,
                    target: .other(kind: "role", database: nil, schema: nil, name: row.name, parent: nil), values: values(row, columns))
    }

    static func userNode(_ row: SnowflakeShowRow, under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        var badges: [RelationalExplorerBadge] = []
        let disabled = row.flag("disabled")
        if disabled { badges.append(RelationalExplorerBadge("Disabled", style: .warning)) }
        if row.flag("snowflake_lock") { badges.append(RelationalExplorerBadge("Locked", style: .critical)) }
        if let type = row.text("type"), type.uppercased() == "SERVICE" || type.uppercased() == "LEGACY_SERVICE" { badges.append(RelationalExplorerBadge("Service")) }
        let columns = ["login_name", "display_name", "email", "disabled", "default_warehouse", "default_role", "default_namespace", "has_password",
                       "has_rsa_public_key", "type", "owner", "comment", "last_success_login", "created_on"]
        return item(.user, row.name, under: parent, title: row.name, detail: row.text("display_name").flatMap { $0 == row.name ? nil : $0 }, badges: badges,
                    isDimmed: disabled, target: .other(kind: "user", database: nil, schema: nil, name: row.name, parent: nil), values: values(row, columns))
    }
}
