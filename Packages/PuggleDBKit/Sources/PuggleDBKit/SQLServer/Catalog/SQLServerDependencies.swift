import Foundation

/// One dependency: an object another uses, or one that uses it, and how.
public struct SQLServerDependency: Hashable, Sendable {
    /// How one object depends on the other.
    public enum Kind: String, Hashable, Sendable, Codable, CaseIterable {
        /// Bound to it (SCHEMABINDING, a computed column, a CHECK or DEFAULT): it can’t be changed or dropped first.
        case schemaBound
        /// Named in a module’s text.
        case reference
        /// A foreign key.
        case foreignKey
        /// A trigger on the table or view.
        case trigger
        /// A column or parameter of the type.
        case type
        /// A synonym and the object it names.
        case synonym
        /// Named in the text, but nothing by that name is there (yet): deferred name resolution.
        case unresolved
        /// Named with its schema left to the caller (`EXEC proc` without a schema), so which object it is depends on
        /// who runs it.
        case callerDependent
        /// Named in a way the server can’t resolve to one object (a column or an object of the same name).
        case ambiguous
        /// In another database on the same server.
        case crossDatabase
        /// On another server, through a linked server.
        case crossServer
    }

    /// What it is, when it can be named: nil for something on another server.
    public var target: RelationalDefinitionTarget?
    /// Its name as written for showing: “dbo.Orders”, “sales.dbo.Orders”, “LINKED.sales.dbo.Orders”.
    public var name: String
    /// What kind of object it is, in words: “Table”, “View”, “Stored procedure”; empty when unknown.
    public var objectType: String
    /// How it depends.
    public var kind: Kind
    /// The columns the reference names, when the server knows them.
    public var columns: [String]
    /// The object of a table’s that holds the reference (a trigger or a constraint), when it isn’t the table itself.
    public var via: String?
    /// The object’s id in its database, for following it further; nil for what isn’t an object there.
    var objectID: Int?

    public init(target: RelationalDefinitionTarget?, name: String, objectType: String = "", kind: Kind, columns: [String] = [], via: String? = nil) {
        self.target = target
        self.name = name
        self.objectType = objectType
        self.kind = kind
        self.columns = columns
        self.via = via
    }
}

/// A dependency with the dependencies it has in turn, for the transitive tree.
public struct SQLServerDependencyNode: Hashable, Sendable {
    /// The dependency itself.
    public var dependency: SQLServerDependency
    /// Its own dependencies in the same direction; empty at the tree’s depth limit and for repeats.
    public var children: [SQLServerDependencyNode]
    /// Already shown higher up the tree (a cycle, or an object reached two ways): its children aren’t repeated.
    public var isRepeated: Bool

    public init(dependency: SQLServerDependency, children: [SQLServerDependencyNode] = [], isRepeated: Bool = false) {
        self.dependency = dependency
        self.children = children
        self.isRepeated = isRepeated
    }
}

/// What an object uses, and what uses it: from the server’s record of references in module text, computed columns
/// and constraints (`sys.sql_expression_dependencies`), foreign keys, triggers, the types columns and parameters use,
/// and synonyms. References made in dynamic SQL aren’t recorded anywhere, so they can’t be found.
public enum SQLServerDependencies {
    /// Which way to follow references.
    public enum Direction: String, Hashable, Sendable, Codable, CaseIterable {
        /// What the object refers to.
        case uses
        /// What refers to the object.
        case usedBy
    }

    /// The sentence the dependencies view shows, because lists like these look complete when they aren’t.
    public static let note = "References made in dynamic SQL (EXEC or sp_executesql with a string) and inside CLR code aren’t recorded by the server, so they aren’t listed."

    // MARK: Reading

    /// What a target uses and what uses it, one level each, with `note`.
    public static func dependencies(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> RelationalDependencies {
        async let uses = list(.uses, of: target, session: session)
        async let usedBy = list(.usedBy, of: target, session: session)
        return RelationalDependencies(uses: try await uses.compactMap(\.target), usedBy: try await usedBy.compactMap(\.target), note: note)
    }

    /// One level of dependencies of a target, in one direction, by name.
    public static func list(_ direction: Direction, of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> [SQLServerDependency] {
        guard let database = target.database else { return [] }
        switch target {
        case .object, .routine, .trigger:
            guard let id = try await objectID(of: target, session: session) else { throw SQLServerCatalogErrors.missing("“\(target.name)”") }
            return try await level(direction, of: [id], database: database, session: session)[id] ?? []
        case .other(let kind, _, let schema, let name, _):
            switch SQLServerExplorerKind(rawValue: kind) {
            case .userDefinedDataType, .userDefinedTableType, .userDefinedType:
                guard direction == .usedBy else { return [] }
                return try await typeUsers(RelationalObjectRef(database: database, schema: schema ?? "dbo", name: name), session: session)
            case .table, .externalTable, .view, .storedProcedure, .function, .synonym, .sequence, .rule, .default:
                let ref = RelationalObjectRef(database: database, schema: schema ?? "dbo", name: name)
                return try await list(direction, of: .object(ref, .table), session: session)
            default:
                return []
            }
        case .schema, .index:
            return []
        }
    }

    /// The dependencies of a target followed `depth` levels deep, at most `limit` objects in all; an object met again
    /// is marked `isRepeated` and not followed again.
    public static func tree(_ direction: Direction, of target: RelationalDefinitionTarget, depth: Int = 8, limit: Int = 500,
                            session: any RelationalSession) async throws -> [SQLServerDependencyNode] {
        guard let database = target.database else { return [] }
        guard case .other = target else {
            guard let rootID = try await objectID(of: target, session: session) else { throw SQLServerCatalogErrors.missing("“\(target.name)”") }
            var levels: [[Int: [SQLServerDependency]]] = []
            var seen: Set<Int> = [rootID]
            var frontier = [rootID]
            var count = 0
            while !frontier.isEmpty, levels.count < max(depth, 1), count < limit {
                let found = try await level(direction, of: frontier, database: database, session: session)
                levels.append(found)
                var next: [Int] = []
                for id in frontier {
                    for dependency in found[id] ?? [] {
                        count += 1
                        if let childID = dependency.objectID, seen.insert(childID).inserted { next.append(childID) }
                    }
                }
                frontier = next
            }
            var shown: Set<Int> = [rootID]
            func build(_ id: Int, depth: Int) -> [SQLServerDependencyNode] {
                guard depth < levels.count else { return [] }
                return (levels[depth][id] ?? []).map { dependency in
                    guard let childID = dependency.objectID else { return SQLServerDependencyNode(dependency: dependency) }
                    guard shown.insert(childID).inserted else { return SQLServerDependencyNode(dependency: dependency, isRepeated: true) }
                    return SQLServerDependencyNode(dependency: dependency, children: build(childID, depth: depth + 1))
                }
            }
            return build(rootID, depth: 0)
        }
        return try await list(direction, of: target, session: session).map { SQLServerDependencyNode(dependency: $0) }
    }

    // MARK: Queries

    /// The object id of a table, view, routine or trigger; nil when it isn’t there.
    static func objectID(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> Int? {
        guard let database = target.database else { return nil }
        let ref: RelationalObjectRef
        switch target {
        case .object(let object, _): ref = object
        case .routine(let routine): ref = RelationalObjectRef(database: routine.database, schema: routine.schema, name: routine.name)
        case .trigger(let table, let name): ref = RelationalObjectRef(database: table.database, schema: table.schema, name: name)
        default: return nil
        }
        return try await session.query("SELECT OBJECT_ID(@name) AS object_id", parameters: [SQLServerCatalogText.objectName(ref)], in: database)
            .catalogRows.first?.int("object_id")
    }

    /// `IN (…)`’s list for object ids (numbers, so safe in the text).
    static func idList(_ ids: [Int]) -> String {
        ids.map(String.init).joined(separator: ", ")
    }

    /// What the objects use: references in their text (and in their triggers’ and constraints’), unbound names
    /// looked up the way the server would (the name’s schema, else dbo, else the object’s own), foreign keys, the
    /// types their columns and parameters use, and a synonym’s object. Each row says which object it’s for
    /// (`source_id`).
    static func usesSQL(_ ids: [Int]) -> String {
        let list = idList(ids)
        return """
            SELECT COALESCE(ch.parent_object_id, d.referencing_id) AS source_id, CASE WHEN ch.parent_object_id IS NOT NULL THEN ch.name END AS via,
                   d.referenced_server_name, d.referenced_database_name, d.referenced_class,
                   COALESCE(d.referenced_schema_name, OBJECT_SCHEMA_NAME(r.resolved_id)) AS referenced_schema, d.referenced_entity_name,
                   r.resolved_id, RTRIM(o.type) AS referenced_type, OBJECT_SCHEMA_NAME(o.parent_object_id) AS parent_schema,
                   OBJECT_NAME(o.parent_object_id) AS parent_name, COL_NAME(d.referenced_id, NULLIF(d.referenced_minor_id, 0)) AS column_name,
                   d.is_schema_bound_reference, d.is_caller_dependent, d.is_ambiguous, rt.is_table_type, rt.is_assembly_type
            FROM sys.sql_expression_dependencies AS d
            LEFT JOIN sys.objects AS ch ON ch.object_id = d.referencing_id AND ch.parent_object_id <> 0 AND ch.type IN ('TR', 'C', 'D')
            CROSS APPLY (SELECT CASE WHEN d.referenced_class <> 1 OR d.referenced_server_name IS NOT NULL OR d.referenced_database_name IS NOT NULL
                                     THEN d.referenced_id
                                     ELSE COALESCE(d.referenced_id,
                                                   OBJECT_ID(QUOTENAME(COALESCE(d.referenced_schema_name, N'dbo')) + N'.' + QUOTENAME(d.referenced_entity_name)),
                                                   CASE WHEN d.referenced_schema_name IS NULL
                                                        THEN OBJECT_ID(QUOTENAME(OBJECT_SCHEMA_NAME(d.referencing_id)) + N'.' + QUOTENAME(d.referenced_entity_name)) END)
                                END AS resolved_id) AS r
            LEFT JOIN sys.objects AS o ON d.referenced_class = 1 AND o.object_id = r.resolved_id
            LEFT JOIN sys.types AS rt ON d.referenced_class = 6 AND rt.user_type_id = d.referenced_id
            WHERE (d.referencing_id IN (\(list)) OR ch.parent_object_id IN (\(list)))
              AND NOT (d.referenced_class = 1 AND r.resolved_id = COALESCE(ch.parent_object_id, d.referencing_id));
            SELECT fk.parent_object_id AS source_id, fk.name AS constraint_name, SCHEMA_NAME(rt.schema_id) AS referenced_schema, rt.name AS referenced_name,
                   fk.referenced_object_id
            FROM sys.foreign_keys AS fk
            JOIN sys.objects AS rt ON rt.object_id = fk.referenced_object_id
            WHERE fk.parent_object_id IN (\(list)) AND fk.referenced_object_id <> fk.parent_object_id
            ORDER BY fk.parent_object_id, rt.name;
            SELECT DISTINCT u.object_id AS source_id, SCHEMA_NAME(t.schema_id) AS type_schema, t.name AS type_name, t.is_table_type, t.is_assembly_type
            FROM (SELECT c.object_id, c.user_type_id FROM sys.columns AS c WHERE c.object_id IN (\(list))
                  UNION SELECT p.object_id, p.user_type_id FROM sys.parameters AS p WHERE p.object_id IN (\(list))) AS u
            JOIN sys.types AS t ON t.user_type_id = u.user_type_id
            WHERE t.is_user_defined = 1;
            SELECT sn.object_id AS source_id, sn.base_object_name, PARSENAME(sn.base_object_name, 4) AS base_server, PARSENAME(sn.base_object_name, 3) AS base_database,
                   PARSENAME(sn.base_object_name, 2) AS base_schema, PARSENAME(sn.base_object_name, 1) AS base_name,
                   CASE WHEN PARSENAME(sn.base_object_name, 4) IS NULL AND (PARSENAME(sn.base_object_name, 3) IS NULL OR PARSENAME(sn.base_object_name, 3) = DB_NAME())
                        THEN OBJECT_ID(sn.base_object_name) END AS base_id,
                   RTRIM(bo.type) AS base_type
            FROM sys.synonyms AS sn
            LEFT JOIN sys.objects AS bo ON bo.object_id = CASE WHEN PARSENAME(sn.base_object_name, 4) IS NULL
                                                                AND (PARSENAME(sn.base_object_name, 3) IS NULL OR PARSENAME(sn.base_object_name, 3) = DB_NAME())
                                                               THEN OBJECT_ID(sn.base_object_name) END
            WHERE sn.object_id IN (\(list));
            """
    }

    /// What uses the objects: modules, computed columns and constraints that name them (folded into their tables),
    /// foreign keys that point at them, their triggers, and synonyms that name them. Each row says which object it’s
    /// about (`source_id`).
    static func usedBySQL(_ ids: [Int]) -> String {
        let list = idList(ids)
        return """
            SELECT DISTINCT d.referenced_id AS source_id, COALESCE(ch.parent_object_id, d.referencing_id) AS user_id,
                   CASE WHEN ch.parent_object_id IS NOT NULL THEN ch.name END AS via, RTRIM(u.type) AS user_type,
                   SCHEMA_NAME(u.schema_id) AS user_schema, u.name AS user_name, OBJECT_SCHEMA_NAME(u.parent_object_id) AS parent_schema,
                   OBJECT_NAME(u.parent_object_id) AS parent_name, d.is_schema_bound_reference, d.is_caller_dependent
            FROM sys.sql_expression_dependencies AS d
            LEFT JOIN sys.objects AS ch ON ch.object_id = d.referencing_id AND ch.parent_object_id <> 0 AND ch.type IN ('C', 'D')
            JOIN sys.objects AS u ON u.object_id = COALESCE(ch.parent_object_id, d.referencing_id)
            WHERE d.referenced_class = 1 AND d.referenced_id IN (\(list)) AND d.referencing_class = 1
              AND COALESCE(ch.parent_object_id, d.referencing_id) <> d.referenced_id;
            SELECT fk.referenced_object_id AS source_id, fk.name AS constraint_name, fk.parent_object_id AS user_id,
                   SCHEMA_NAME(pt.schema_id) AS user_schema, pt.name AS user_name
            FROM sys.foreign_keys AS fk
            JOIN sys.objects AS pt ON pt.object_id = fk.parent_object_id
            WHERE fk.referenced_object_id IN (\(list)) AND fk.parent_object_id <> fk.referenced_object_id
            ORDER BY fk.referenced_object_id, pt.name;
            SELECT tr.parent_id AS source_id, tr.object_id AS user_id, tr.name AS user_name, OBJECT_SCHEMA_NAME(tr.parent_id) AS parent_schema,
                   OBJECT_NAME(tr.parent_id) AS parent_name
            FROM sys.triggers AS tr
            WHERE tr.parent_class = 1 AND tr.parent_id IN (\(list));
            SELECT b.base_id AS source_id, sn.object_id AS user_id, SCHEMA_NAME(sn.schema_id) AS user_schema, sn.name AS user_name
            FROM sys.synonyms AS sn
            CROSS APPLY (SELECT CASE WHEN PARSENAME(sn.base_object_name, 4) IS NULL
                                      AND (PARSENAME(sn.base_object_name, 3) IS NULL OR PARSENAME(sn.base_object_name, 3) = DB_NAME())
                                     THEN OBJECT_ID(sn.base_object_name) END AS base_id) AS b
            WHERE b.base_id IN (\(list));
            """
    }

    /// One level of dependencies for several objects at once, by object id.
    static func level(_ direction: Direction, of ids: [Int], database: String, session: any RelationalSession) async throws -> [Int: [SQLServerDependency]] {
        guard !ids.isEmpty else { return [:] }
        let sql = direction == .uses ? usesSQL(ids) : usedBySQL(ids)
        let results = try await session.execute(sql, in: database).filter(\.hasResultSet)
        guard results.count >= 4 else { throw DatabaseError.invalidReply(InvalidReplyError(field: "dependencies")) }
        let found = direction == .uses ? uses(results, database: database) : usedBy(results, database: database)
        var byObject: [Int: [SQLServerDependency]] = [:]
        for (source, dependency) in found where !(byObject[source] ?? []).contains(dependency) {
            byObject[source, default: []].append(dependency)
        }
        for key in byObject.keys {
            byObject[key]?.sort { ($0.name.lowercased(), $0.kind.rawValue) < ($1.name.lowercased(), $1.kind.rawValue) }
        }
        return byObject
    }

    static func uses(_ results: [RelationalResult], database: String) -> [(Int, SQLServerDependency)] {
        var found: [(Int, SQLServerDependency)] = []
        for row in results[0].catalogRows {
            guard let source = row.int("source_id"), let entity = row.optional("referenced_entity_name") else { continue }
            let server = row.optional("referenced_server_name")
            let otherDatabase = row.optional("referenced_database_name")
            let schema = row.optional("referenced_schema")
            let columns = row.optional("column_name").map { [$0] } ?? []
            let via = row.optional("via")
            let shown = [server, otherDatabase, schema, entity].compactMap { $0 }.joined(separator: ".")
            if server != nil {
                found.append((source, SQLServerDependency(target: nil, name: shown, kind: .crossServer, columns: columns, via: via)))
                continue
            }
            if let otherDatabase, otherDatabase.caseInsensitiveCompare(database) != .orderedSame {
                let target = RelationalDefinitionTarget.other(kind: "object", database: otherDatabase, schema: schema, name: entity, parent: nil)
                found.append((source, SQLServerDependency(target: target, name: shown, kind: .crossDatabase, columns: columns, via: via)))
                continue
            }
            switch row.int("referenced_class") {
            case 6:
                let kind: SQLServerExplorerKind = row.bool("is_table_type") ? .userDefinedTableType : row.bool("is_assembly_type") ? .userDefinedType : .userDefinedDataType
                let target = RelationalDefinitionTarget.other(kind: kind.rawValue, database: database, schema: schema, name: entity, parent: nil)
                found.append((source, SQLServerDependency(target: target, name: shown, objectType: "Type", kind: .type, via: via)))
            case 10:
                let target = RelationalDefinitionTarget.other(kind: SQLServerExplorerKind.xmlSchemaCollection.rawValue, database: database, schema: schema,
                                                              name: entity, parent: nil)
                found.append((source, SQLServerDependency(target: target, name: shown, objectType: "XML schema collection", kind: .reference, via: via)))
            case 21:
                let target = RelationalDefinitionTarget.other(kind: SQLServerExplorerKind.partitionFunction.rawValue, database: database, schema: nil,
                                                              name: entity, parent: nil)
                found.append((source, SQLServerDependency(target: target, name: entity, objectType: "Partition function", kind: .reference, via: via)))
            default:
                guard let type = row.optional("referenced_type"), let resolvedSchema = schema else {
                    found.append((source, SQLServerDependency(target: nil, name: shown, kind: .unresolved, columns: columns, via: via)))
                    continue
                }
                let ref = RelationalObjectRef(database: database, schema: resolvedSchema, name: entity)
                let parent = row.optional("parent_name").map { RelationalObjectRef(database: database, schema: row.optional("parent_schema") ?? resolvedSchema, name: $0) }
                let kind: SQLServerDependency.Kind = row.bool("is_schema_bound_reference") ? .schemaBound
                    : row.bool("is_ambiguous") ? .ambiguous : row.bool("is_caller_dependent") ? .callerDependent : .reference
                var dependency = SQLServerDependency(target: target(type: type, ref: ref, parent: parent), name: shown, objectType: objectType(type),
                                                     kind: kind, columns: columns, via: via)
                dependency.objectID = row.int("resolved_id")
                found.append((source, dependency))
            }
        }
        for row in results[1].catalogRows {
            guard let source = row.int("source_id"), let schema = row.optional("referenced_schema"), let name = row.optional("referenced_name") else { continue }
            let ref = RelationalObjectRef(database: database, schema: schema, name: name)
            var dependency = SQLServerDependency(target: .object(ref, .table), name: ref.displayName, objectType: "Table", kind: .foreignKey,
                                                 via: row.optional("constraint_name"))
            dependency.objectID = row.int("referenced_object_id")
            found.append((source, dependency))
        }
        for row in results[2].catalogRows {
            guard let source = row.int("source_id"), let schema = row.optional("type_schema"), let name = row.optional("type_name") else { continue }
            let kind: SQLServerExplorerKind = row.bool("is_table_type") ? .userDefinedTableType : row.bool("is_assembly_type") ? .userDefinedType : .userDefinedDataType
            let target = RelationalDefinitionTarget.other(kind: kind.rawValue, database: database, schema: schema, name: name, parent: nil)
            found.append((source, SQLServerDependency(target: target, name: schema + "." + name, objectType: "Type", kind: .type)))
        }
        for row in results[3].catalogRows {
            guard let source = row.int("source_id"), let baseName = row.optional("base_name") else { continue }
            let shown = [row.optional("base_server"), row.optional("base_database"), row.optional("base_schema"), baseName].compactMap { $0 }.joined(separator: ".")
            if row.optional("base_server") != nil {
                found.append((source, SQLServerDependency(target: nil, name: shown, kind: .crossServer)))
            } else if let otherDatabase = row.optional("base_database"), otherDatabase.caseInsensitiveCompare(database) != .orderedSame {
                let target = RelationalDefinitionTarget.other(kind: "object", database: otherDatabase, schema: row.optional("base_schema"), name: baseName, parent: nil)
                found.append((source, SQLServerDependency(target: target, name: shown, kind: .crossDatabase)))
            } else if let type = row.optional("base_type") {
                let ref = RelationalObjectRef(database: database, schema: row.optional("base_schema") ?? "dbo", name: baseName)
                var dependency = SQLServerDependency(target: target(type: type, ref: ref, parent: nil), name: ref.displayName, objectType: objectType(type),
                                                     kind: .synonym)
                dependency.objectID = row.int("base_id")
                found.append((source, dependency))
            } else {
                found.append((source, SQLServerDependency(target: nil, name: shown, kind: .unresolved)))
            }
        }
        return found
    }

    static func usedBy(_ results: [RelationalResult], database: String) -> [(Int, SQLServerDependency)] {
        var found: [(Int, SQLServerDependency)] = []
        for row in results[0].catalogRows {
            guard let source = row.int("source_id"), let type = row.optional("user_type"), let schema = row.optional("user_schema"),
                  let name = row.optional("user_name") else { continue }
            let ref = RelationalObjectRef(database: database, schema: schema, name: name)
            let parent = row.optional("parent_name").map { RelationalObjectRef(database: database, schema: row.optional("parent_schema") ?? schema, name: $0) }
            let kind: SQLServerDependency.Kind = row.bool("is_schema_bound_reference") ? .schemaBound : row.bool("is_caller_dependent") ? .callerDependent : .reference
            var dependency = SQLServerDependency(target: target(type: type, ref: ref, parent: parent), name: (parent ?? ref).displayName + (parent == nil ? "" : " › " + name),
                                                 objectType: objectType(type), kind: kind, via: row.optional("via"))
            dependency.objectID = row.int("user_id")
            found.append((source, dependency))
        }
        for row in results[1].catalogRows {
            guard let source = row.int("source_id"), let schema = row.optional("user_schema"), let name = row.optional("user_name") else { continue }
            let ref = RelationalObjectRef(database: database, schema: schema, name: name)
            var dependency = SQLServerDependency(target: .object(ref, .table), name: ref.displayName, objectType: "Table", kind: .foreignKey,
                                                 via: row.optional("constraint_name"))
            dependency.objectID = row.int("user_id")
            found.append((source, dependency))
        }
        for row in results[2].catalogRows {
            guard let source = row.int("source_id"), let name = row.optional("user_name"), let parentName = row.optional("parent_name") else { continue }
            let parent = RelationalObjectRef(database: database, schema: row.optional("parent_schema") ?? "dbo", name: parentName)
            var dependency = SQLServerDependency(target: .trigger(parent, name), name: parent.displayName + " › " + name, objectType: "Trigger", kind: .trigger)
            dependency.objectID = row.int("user_id")
            found.append((source, dependency))
        }
        for row in results[3].catalogRows {
            guard let source = row.int("source_id"), let schema = row.optional("user_schema"), let name = row.optional("user_name") else { continue }
            let ref = RelationalObjectRef(database: database, schema: schema, name: name)
            var dependency = SQLServerDependency(target: .object(ref, .synonym), name: ref.displayName, objectType: "Synonym", kind: .synonym)
            dependency.objectID = row.int("user_id")
            found.append((source, dependency))
        }
        return found
    }

    /// The columns, parameters and modules that use a user-defined type.
    static func typeUsers(_ type: RelationalObjectRef, session: any RelationalSession) async throws -> [SQLServerDependency] {
        let sql = """
            DECLARE @type_id int = TYPE_ID(@name);
            SELECT DISTINCT RTRIM(o.type) AS user_type, SCHEMA_NAME(o.schema_id) AS user_schema, o.name AS user_name, c.name AS column_name
            FROM sys.columns AS c JOIN sys.objects AS o ON o.object_id = c.object_id
            WHERE c.user_type_id = @type_id AND o.type <> 'TT'
            UNION ALL
            SELECT DISTINCT RTRIM(o.type), SCHEMA_NAME(o.schema_id), o.name, p.name
            FROM sys.parameters AS p JOIN sys.objects AS o ON o.object_id = p.object_id
            WHERE p.user_type_id = @type_id
            ORDER BY 2, 3
            """
        let rows = try await session.query(sql, parameters: [SQLServerCatalogText.objectName(type)], in: type.database).catalogRows
        var found: [SQLServerDependency] = []
        for row in rows {
            guard let kind = row.optional("user_type"), let schema = row.optional("user_schema"), let name = row.optional("user_name") else { continue }
            let ref = RelationalObjectRef(database: type.database, schema: schema, name: name)
            let column = row.optional("column_name").map { [$0] } ?? []
            if let index = found.firstIndex(where: { $0.name == ref.displayName }) {
                found[index].columns += column
            } else {
                found.append(SQLServerDependency(target: target(type: kind, ref: ref, parent: nil), name: ref.displayName, objectType: objectType(kind), kind: .type,
                                                 columns: column))
            }
        }
        return found
    }

    // MARK: Naming

    /// The target for an object by its `sys.objects.type` code.
    static func target(type: String, ref: RelationalObjectRef, parent: RelationalObjectRef?) -> RelationalDefinitionTarget {
        func routine(_ kind: RelationalRoutine.Kind) -> RelationalDefinitionTarget {
            .routine(RelationalRoutine(database: ref.database, schema: ref.schema, name: ref.name, kind: kind))
        }
        switch type {
        case "U": return .object(ref, .table)
        case "ET": return .object(ref, .externalTable)
        case "V": return .object(ref, .view)
        case "SN": return .object(ref, .synonym)
        case "SO": return .object(ref, .sequence)
        case "P", "PC", "RF", "X": return routine(.procedure)
        case "FN", "FS": return routine(.function)
        case "IF", "TF", "FT": return routine(.tableFunction)
        case "AF": return routine(.aggregate)
        case "TR", "TA":
            if let parent { return .trigger(parent, ref.name) }
            return .other(kind: SQLServerExplorerKind.databaseTrigger.rawValue, database: ref.database, schema: nil, name: ref.name, parent: nil)
        case "C": return .other(kind: SQLServerExplorerKind.checkConstraint.rawValue, database: ref.database, schema: ref.schema, name: ref.name, parent: parent)
        case "D":
            if parent == nil { return .other(kind: SQLServerExplorerKind.default.rawValue, database: ref.database, schema: ref.schema, name: ref.name, parent: nil) }
            return .other(kind: SQLServerExplorerKind.defaultConstraint.rawValue, database: ref.database, schema: ref.schema, name: ref.name, parent: parent)
        case "R": return .other(kind: SQLServerExplorerKind.rule.rawValue, database: ref.database, schema: ref.schema, name: ref.name, parent: nil)
        case "SQ": return .other(kind: SQLServerExplorerKind.queue.rawValue, database: ref.database, schema: ref.schema, name: ref.name, parent: nil)
        default: return .other(kind: "object", database: ref.database, schema: ref.schema, name: ref.name, parent: parent)
        }
    }

    /// An object’s kind in words, by its `sys.objects.type` code.
    static func objectType(_ type: String) -> String {
        switch type {
        case "U": "Table"
        case "ET": "External table"
        case "V": "View"
        case "SN": "Synonym"
        case "SO": "Sequence"
        case "P", "RF": "Stored procedure"
        case "PC": "CLR stored procedure"
        case "X": "Extended stored procedure"
        case "FN": "Scalar function"
        case "FS": "CLR scalar function"
        case "IF": "Inline table-valued function"
        case "TF": "Table-valued function"
        case "FT": "CLR table-valued function"
        case "AF": "Aggregate function"
        case "TR", "TA": "Trigger"
        case "C": "Check constraint"
        case "D": "Default"
        case "R": "Rule"
        case "SQ": "Queue"
        case "TT": "Table type"
        default: ""
        }
    }
}
