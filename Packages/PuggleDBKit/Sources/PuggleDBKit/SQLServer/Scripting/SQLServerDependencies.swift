import Foundation

// MARK: The computed order

/// The order Generate Scripts writes objects in, and what it noticed while working it out: references to objects that
/// aren’t in the database, references to other databases, and objects that refer to each other.
public struct SQLServerScriptOrder: Hashable, Sendable {
    /// The targets, what’s used first.
    public var targets: [RelationalDefinitionTarget]
    /// Sentences about references the order can’t honor or that point elsewhere ("“dbo.v_sales” refers to
    /// “archive.dbo.sales” in another database.").
    public var notes: [String]

    /// An order of targets, and notes about them.
    public init(targets: [RelationalDefinitionTarget] = [], notes: [String] = []) {
        self.targets = targets
        self.notes = notes
    }
}

// MARK: The database’s graph

/// A database’s objects and how they refer to one another, read once for ordering and for the delete sheet.
struct SQLServerDependencyIndex: Sendable {
    /// An object as `sys.objects` lists it.
    struct Object: Hashable, Sendable {
        var id: Int
        var name: SQLServerQualifiedName
        /// `sys.objects.type`, trimmed.
        var type: String
        var parent: SQLServerQualifiedName?
        var parentID: Int?
    }

    /// A reference that didn’t resolve to an object in this database.
    struct Unresolved: Hashable, Sendable {
        var referencing: Int
        var database: String?
        var schema: String?
        var name: String
    }

    var database: String
    var objects: [Int: Object] = [:]
    var ids: [SQLServerQualifiedName: Int] = [:]
    /// What each object refers to (its children’s references folded into it, triggers left out): create order puts
    /// these first.
    var references: [Int: Set<Int>] = [:]
    /// Which tables each table’s foreign keys point at.
    var foreignKeys: [Int: Set<Int>] = [:]
    /// Schema-bound references: the referenced object can’t be dropped or changed while these exist.
    var schemaBound: Set<Pair> = []
    /// Each system-versioned table’s history table.
    var historyTables: [Int: Int] = [:]
    var unresolved: [Unresolved] = []
    /// User-defined types: whether each is a table type or a CLR type.
    var typeKinds: [SQLServerQualifiedName: SQLServerObjectScripts.TypeKind] = [:]

    /// A referencing object and the object it refers to.
    struct Pair: Hashable, Sendable {
        var referencing: Int
        var referenced: Int
    }

    static func read(database: String, session: any RelationalSession) async throws -> SQLServerDependencyIndex {
        let sets = try await SQLServerScriptCatalog.named([
            ("objects", """
                SELECT o.object_id, SCHEMA_NAME(o.schema_id) AS schema_name, o.name, o.type, NULLIF(o.parent_object_id, 0) AS parent_id,
                    OBJECT_SCHEMA_NAME(NULLIF(o.parent_object_id, 0)) AS parent_schema, OBJECT_NAME(NULLIF(o.parent_object_id, 0)) AS parent_name
                FROM sys.objects AS o
                WHERE o.is_ms_shipped = 0;
                """),
            ("references", """
                SELECT DISTINCT CASE WHEN ro.type IN ('C', 'D', 'F', 'PK', 'UQ') THEN ro.parent_object_id ELSE d.referencing_id END AS referencing_id,
                    d.referenced_id, d.is_schema_bound_reference
                FROM sys.sql_expression_dependencies AS d
                JOIN sys.objects AS ro ON ro.object_id = d.referencing_id
                WHERE d.referenced_id IS NOT NULL AND d.referencing_class = 1 AND d.referenced_class = 1 AND d.referenced_database_name IS NULL
                    AND d.referenced_server_name IS NULL AND ro.type NOT IN ('TR', 'TA');
                """),
            ("unresolved", """
                SELECT DISTINCT d.referencing_id, d.referenced_database_name, d.referenced_schema_name, d.referenced_entity_name
                FROM sys.sql_expression_dependencies AS d
                WHERE d.referencing_class = 1 AND d.referenced_class = 1 AND d.referenced_server_name IS NULL
                    AND (d.referenced_database_name IS NOT NULL OR (d.referenced_id IS NULL AND d.is_ambiguous = 0))
                    AND d.referenced_entity_name IS NOT NULL;
                """),
            ("history", "SELECT t.object_id, t.history_table_id FROM sys.tables AS t WHERE t.history_table_id IS NOT NULL;"),
            ("foreignKeys", "SELECT DISTINCT fk.parent_object_id, fk.referenced_object_id FROM sys.foreign_keys AS fk WHERE fk.parent_object_id <> fk.referenced_object_id;"),
            ("types", "SELECT SCHEMA_NAME(tp.schema_id) AS schema_name, tp.name, tp.is_table_type, tp.is_assembly_type FROM sys.types AS tp WHERE tp.is_user_defined = 1;"),
        ], prologue: "", in: database, session: session)
        var index = SQLServerDependencyIndex(database: database)
        for row in sets["objects"] ?? [] {
            guard let id = row.int("object_id") else { continue }
            let parent = row.optional("parent_name").map { SQLServerQualifiedName(schema: row.text("parent_schema"), name: $0) }
            let object = Object(id: id, name: SQLServerQualifiedName(schema: row.text("schema_name"), name: row.text("name")),
                                type: row.text("type").trimmingCharacters(in: .whitespaces), parent: parent, parentID: row.int("parent_id"))
            index.objects[id] = object
            if object.parentID == nil { index.ids[object.name] = id }
        }
        for row in sets["references"] ?? [] {
            guard let referencing = row.int("referencing_id"), let referenced = row.int("referenced_id"), referencing != referenced else { continue }
            index.references[referencing, default: []].insert(referenced)
            if row.bool("is_schema_bound_reference") { index.schemaBound.insert(Pair(referencing: referencing, referenced: referenced)) }
        }
        for row in sets["history"] ?? [] {
            guard let current = row.int("object_id"), let history = row.int("history_table_id") else { continue }
            index.references[current, default: []].insert(history)
            index.historyTables[current] = history
        }
        for row in sets["foreignKeys"] ?? [] {
            guard let parent = row.int("parent_object_id"), let referenced = row.int("referenced_object_id") else { continue }
            index.foreignKeys[parent, default: []].insert(referenced)
        }
        index.unresolved = (sets["unresolved"] ?? []).compactMap { row in
            guard let referencing = row.int("referencing_id"), let name = row.optional("referenced_entity_name") else { return nil }
            return Unresolved(referencing: referencing, database: row.optional("referenced_database_name"), schema: row.optional("referenced_schema_name"),
                              name: name)
        }
        for row in sets["types"] ?? [] {
            index.typeKinds[SQLServerQualifiedName(schema: row.text("schema_name"), name: row.text("name"))] =
                row.bool("is_table_type") ? .table : row.bool("is_assembly_type") ? .clr : .alias
        }
        return index
    }

    /// The order to create objects in (what’s referenced first), among all of them: ready objects go by kind (tables,
    /// functions, views, procedures) then name, and a cycle is broken at the object that sorts first.
    func createOrder(edges: [Int: Set<Int>]? = nil) -> [Int] {
        let graph = edges ?? references
        let nodes = Set(objects.keys.filter { objects[$0]?.parentID == nil })
        func key(_ id: Int) -> SortKey {
            let object = objects[id]
            return SortKey(rank: Self.kindRank(object?.type ?? ""), schema: object?.name.schema ?? "", name: object?.name.name ?? "", id: id)
        }
        // Kahn’s algorithm: an object is ready once everything it refers to is out.
        var waiting: [Int: Int] = [:]
        var dependents: [Int: [Int]] = [:]
        for id in nodes {
            let needs = (graph[id] ?? []).filter { $0 != id && nodes.contains($0) }
            waiting[id] = needs.count
            for need in needs { dependents[need, default: []].append(id) }
        }
        var ready = SortKeyHeap()
        for id in nodes where waiting[id] == 0 { ready.push(key(id)) }
        var remaining = nodes
        var order: [Int] = []
        order.reserveCapacity(nodes.count)
        while !remaining.isEmpty {
            let next: Int
            if let key = ready.pop() {
                next = key.id
                guard remaining.contains(next) else { continue }
            } else if let breaker = remaining.min(by: { key($0) < key($1) }) {
                // A cycle: break it at the object that sorts first.
                next = breaker
            } else {
                break
            }
            order.append(next)
            remaining.remove(next)
            for dependent in dependents[next] ?? [] where remaining.contains(dependent) {
                waiting[dependent, default: 1] -= 1
                if waiting[dependent] == 0 { ready.push(key(dependent)) }
            }
        }
        return order
    }

    /// How ready objects sort: by kind, then schema and name.
    struct SortKey: Comparable, Sendable {
        var rank: Int
        var schema: String
        var name: String
        var id: Int

        static func < (lhs: SortKey, rhs: SortKey) -> Bool {
            (lhs.rank, lhs.schema, lhs.name, lhs.id) < (rhs.rank, rhs.schema, rhs.name, rhs.id)
        }
    }

    /// A small binary heap of sort keys, smallest first.
    struct SortKeyHeap {
        private var items: [SortKey] = []

        mutating func push(_ key: SortKey) {
            items.append(key)
            var child = items.count - 1
            while child > 0 {
                let parent = (child - 1) / 2
                guard items[child] < items[parent] else { break }
                items.swapAt(child, parent)
                child = parent
            }
        }

        mutating func pop() -> SortKey? {
            guard !items.isEmpty else { return nil }
            items.swapAt(0, items.count - 1)
            let smallest = items.removeLast()
            var parent = 0
            while true {
                let left = parent * 2 + 1
                let right = left + 1
                var best = parent
                if left < items.count, items[left] < items[best] { best = left }
                if right < items.count, items[right] < items[best] { best = right }
                guard best != parent else { break }
                items.swapAt(parent, best)
                parent = best
            }
            return smallest
        }
    }

    /// Tables, then functions, views, procedures and the rest, when the graph doesn’t decide.
    static func kindRank(_ type: String) -> Int {
        switch type {
        case "U": 0
        case "FN", "FS", "IF", "TF", "FT", "AF": 1
        case "V": 2
        case "P", "PC", "RF", "X": 3
        default: 4
        }
    }

    /// Every object that refers to `id`, directly or through others.
    func dependents(of id: Int) -> Set<Int> {
        var referencedBy: [Int: [Int]] = [:]
        for (referencing, referenced) in references {
            for target in referenced { referencedBy[target, default: []].append(referencing) }
        }
        var found: Set<Int> = []
        var queue = [id]
        while let next = queue.popLast() {
            for referencing in referencedBy[next] ?? [] where referencing != id && found.insert(referencing).inserted {
                queue.append(referencing)
            }
        }
        return found
    }

    /// The target an object stands for.
    func target(for id: Int) -> RelationalDefinitionTarget? {
        guard let object = objects[id] else { return nil }
        return Self.target(type: object.type, name: object.name, parent: object.parent, id: id, database: database)
    }

    /// The definition target for an object of a `sys.objects` type.
    static func target(type: String, name: SQLServerQualifiedName, parent: SQLServerQualifiedName?, id: Int?, database: String) -> RelationalDefinitionTarget {
        let ref = RelationalObjectRef(database: database, schema: name.schema, name: name.name)
        let routineID = id.map(String.init) ?? ""
        switch type {
        case "U": return .object(ref, .table)
        case "V": return .object(ref, .view)
        case "SO": return .object(ref, .sequence)
        case "SN": return .object(ref, .synonym)
        case "P", "PC", "RF", "X":
            return .routine(RelationalRoutine(database: database, schema: name.schema, name: name.name, routineID: routineID, kind: .procedure,
                                              language: type == "PC" ? "CLR" : "SQL"))
        case "FN", "FS":
            return .routine(RelationalRoutine(database: database, schema: name.schema, name: name.name, routineID: routineID, kind: .function,
                                              language: type == "FS" ? "CLR" : "SQL"))
        case "IF", "TF", "FT":
            return .routine(RelationalRoutine(database: database, schema: name.schema, name: name.name, routineID: routineID, kind: .tableFunction,
                                              language: type == "FT" ? "CLR" : "SQL"))
        case "AF":
            return .routine(RelationalRoutine(database: database, schema: name.schema, name: name.name, routineID: routineID, kind: .aggregate, language: "CLR"))
        case "TR", "TA":
            if let parent { return .trigger(RelationalObjectRef(database: database, schema: parent.schema, name: parent.name), name.name) }
            return SQLServerScriptTargetKind.databaseTrigger.target(database: database, name: name.name)
        case "R":
            return SQLServerScriptTargetKind.rule.target(database: database, schema: name.schema, name: name.name)
        case "D" where parent == nil:
            return SQLServerScriptTargetKind.default.target(database: database, schema: name.schema, name: name.name)
        case "C", "D", "F", "PK", "UQ", "EC":
            let parentRef = parent.map { RelationalObjectRef(database: database, schema: $0.schema, name: $0.name) }
            return SQLServerScriptTargetKind.constraint.target(database: database, schema: name.schema, name: name.name, parent: parentRef)
        default:
            return SQLServerScriptTargetKind.object.target(database: database, schema: name.schema, name: name.name)
        }
    }
}

// MARK: Ordering targets

/// Puts Generate Scripts’ targets in the order they can be created in: principals and schemas first, then assemblies,
/// XML schema collections, types, partition functions and schemes, rules and defaults, sequences and synonyms; tables,
/// functions, views and procedures in the order their references need; then their parts and triggers.
enum SQLServerScriptOrdering {
    /// A target with what it is.
    struct Item: Sendable {
        var target: RelationalDefinitionTarget
        var subject: SQLServerScriptSubject
        /// A history table the script brings along with its system-versioned table, rather than one asked for.
        var isAddedHistory = false
    }

    /// The bucket an item goes in, and its place within the bucket when the graph doesn’t decide.
    static func bucket(_ item: Item, index: SQLServerDependencyIndex?) -> (Int, Int) {
        switch item.subject {
        case .database: return (0, 0)
        case .serverPrincipal(_, let isRole): return (1, isRole ? 0 : 1)
        case .databasePrincipal:
            if case .other(let word, _, _, _, _) = item.target {
                switch SQLServerScriptTargetKind(word: word) {
                case .user?: return (2, 0)
                case .role?: return (2, 1)
                default: return (2, 2)
                }
            }
            return (2, 0)
        case .schema: return (3, 0)
        case .assembly: return (4, 0)
        case .xmlSchemaCollection: return (5, 0)
        case .type(let name):
            switch index?.typeKinds[name] {
            case .alias?: return (6, 0)
            case .clr?: return (6, 1)
            default: return (6, 2)
            }
        case .partitionFunction: return (7, 0)
        case .partitionScheme: return (8, 0)
        case .sequence: return (10, 0)
        case .synonym: return (11, 0)
        case .table, .view: return (12, 0)
        case .module(let name):
            if let id = index?.ids[name], let type = index?.objects[id]?.type {
                if type == "R" || type == "D" { return (9, 0) }
                if type == "TR" || type == "TA" { return (13, 0) }
            }
            if case .trigger = item.target { return (13, 0) }
            return (12, 0)
        case .databaseTrigger: return (13, 1)
        case .index, .statistics, .constraint, .column: return (14, 0)
        case .serverTrigger: return (15, 0)
        }
    }

    /// The items in create order.
    static func order(_ items: [Item], index: SQLServerDependencyIndex?) -> [Item] {
        var position: [Int: Int] = [:]
        if let index {
            for (offset, id) in index.createOrder().enumerated() { position[id] = offset }
        }
        func objectPosition(_ item: Item) -> Int {
            guard let index else { return 0 }
            switch item.subject {
            case .table(let name), .view(let name), .module(let name):
                return index.ids[name].flatMap { position[$0] } ?? Int.max
            default:
                return 0
            }
        }
        return items.enumerated().sorted { lhs, rhs in
            let left = bucket(lhs.element, index: index)
            let right = bucket(rhs.element, index: index)
            if left != right { return left < right }
            let leftPosition = objectPosition(lhs.element)
            let rightPosition = objectPosition(rhs.element)
            if leftPosition != rightPosition { return leftPosition < rightPosition }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// Tables in the order their rows can go in with their foreign keys in force: referenced tables first.
    static func dataOrder(_ tables: [SQLServerQualifiedName], index: SQLServerDependencyIndex?) -> [SQLServerQualifiedName] {
        guard let index else { return tables }
        var position: [Int: Int] = [:]
        for (offset, id) in index.createOrder(edges: index.foreignKeys).enumerated() { position[id] = offset }
        return tables.enumerated().sorted { lhs, rhs in
            let left = index.ids[lhs.element].flatMap { position[$0] } ?? Int.max
            let right = index.ids[rhs.element].flatMap { position[$0] } ?? Int.max
            return left != right ? left < right : lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// Sentences about the targets’ references to other databases and to objects that aren’t there.
    static func notes(_ items: [Item], index: SQLServerDependencyIndex?) -> [String] {
        guard let index else { return [] }
        var ids: [Int: String] = [:]
        for item in items {
            switch item.subject {
            case .table(let name), .view(let name), .module(let name):
                if let id = index.ids[name] { ids[id] = name.display }
            default:
                break
            }
        }
        var notes: [String] = []
        var seen: Set<String> = []
        for reference in index.unresolved {
            guard let object = index.objects[reference.referencing] else { continue }
            let ownerObject = object.parentID.flatMap { index.objects[$0] } ?? object
            let owner = ownerObject.name.display
            guard ids.values.contains(owner) else { continue }
            let referenced = [reference.database, reference.schema, reference.name].compactMap { $0 }.joined(separator: ".")
            let note: String
            if let database = reference.database, database.caseInsensitiveCompare(index.database) != .orderedSame {
                note = "“\(owner)” refers to “\(referenced)” in another database, which the script doesn’t make."
            } else {
                // A name the server couldn’t bind when the module was made may be there now.
                let schemas = reference.schema.map { [$0] } ?? ["dbo", ownerObject.name.schema]
                if schemas.contains(where: { index.ids[SQLServerQualifiedName(schema: $0, name: reference.name)] != nil }) { continue }
                if reference.name.hasPrefix("#") || reference.name.hasPrefix("@") { continue }
                note = "“\(owner)” refers to “\(referenced)”, which isn’t in the database."
            }
            if seen.insert(note).inserted { notes.append(note) }
        }
        return notes
    }
}

// MARK: View Dependencies

/// What an object uses and what uses it: SQL references (`sys.sql_expression_dependencies`), foreign keys, triggers,
/// types, XML schema collections, partition schemes and synonyms.
enum SQLServerDependencyReader {
    static func dependencies(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> RelationalDependencies {
        let database = target.database ?? session.defaultDatabase
        let subject = try await SQLServerScriptBuilder.subject(of: target, session: session)
        let note = "References made in dynamic SQL (EXEC or sp_executesql with a string) aren’t found, nor what CLR code uses."
        switch subject {
        case .table(let name), .view(let name), .module(let name), .sequence(let name), .synonym(let name):
            return try await objectDependencies(name, database: database, session: session, note: note)
        case .type(let name):
            return try await typeDependencies(name, database: database, session: session, note: note)
        default:
            return RelationalDependencies(note: "PuggleDB finds dependencies for tables, views, procedures, functions, sequences, synonyms and types.")
        }
    }

    private static func objectDependencies(_ name: SQLServerQualifiedName, database: String, session: any RelationalSession, note: String) async throws
        -> RelationalDependencies {
        let schemaLiteral = SQLServerScriptText.literal(name.schema)
        let nameLiteral = SQLServerScriptText.literal(name.name)
        let prologue = "DECLARE @id int = (SELECT o.object_id FROM sys.objects AS o WHERE o.schema_id = SCHEMA_ID(\(schemaLiteral)) AND o.name = \(nameLiteral) AND o.parent_object_id = 0);"
        let objectColumns = """
            o.type, SCHEMA_NAME(o.schema_id) AS schema_name, o.name, OBJECT_SCHEMA_NAME(NULLIF(o.parent_object_id, 0)) AS parent_schema,
                OBJECT_NAME(NULLIF(o.parent_object_id, 0)) AS parent_name, o.object_id
            """
        let sets = try await SQLServerScriptCatalog.named([
            ("exists", "SELECT @id AS id WHERE @id IS NOT NULL;"),
            ("uses", """
                SELECT DISTINCT \(objectColumns), d.referenced_database_name, d.referenced_schema_name, d.referenced_entity_name
                FROM sys.sql_expression_dependencies AS d
                LEFT JOIN sys.objects AS o ON o.object_id = d.referenced_id
                WHERE d.referenced_class = 1 AND d.referenced_server_name IS NULL AND d.referenced_entity_name IS NOT NULL
                    AND (d.referencing_id = @id OR d.referencing_id IN (SELECT c.object_id FROM sys.objects AS c WHERE c.parent_object_id = @id AND c.type IN ('C', 'D')))
                    AND (d.referenced_id IS NULL OR d.referenced_id <> @id);
                """),
            ("usesTables", """
                SELECT DISTINCT \(objectColumns), NULL AS referenced_database_name, NULL AS referenced_schema_name, NULL AS referenced_entity_name
                FROM sys.foreign_keys AS fk JOIN sys.objects AS o ON o.object_id = fk.referenced_object_id
                WHERE fk.parent_object_id = @id AND fk.referenced_object_id <> @id
                UNION
                SELECT DISTINCT \(objectColumns), NULL, NULL, NULL
                FROM sys.synonyms AS sn JOIN sys.objects AS o ON o.object_id = OBJECT_ID(sn.base_object_name)
                WHERE sn.object_id = @id;
                """),
            ("usesTypes", """
                SELECT DISTINCT SCHEMA_NAME(tp.schema_id) AS schema_name, tp.name FROM sys.columns AS c JOIN sys.types AS tp ON tp.user_type_id = c.user_type_id
                WHERE c.object_id = @id AND tp.is_user_defined = 1
                UNION
                SELECT DISTINCT SCHEMA_NAME(tp.schema_id), tp.name FROM sys.parameters AS p JOIN sys.types AS tp ON tp.user_type_id = p.user_type_id
                WHERE p.object_id = @id AND tp.is_user_defined = 1;
                """),
            ("usesOther", """
                SELECT DISTINCT 'xmlSchemaCollection' AS kind, SCHEMA_NAME(x.schema_id) AS schema_name, x.name
                FROM sys.columns AS c JOIN sys.xml_schema_collections AS x ON x.xml_collection_id = c.xml_collection_id
                WHERE c.object_id = @id AND c.xml_collection_id <> 0
                UNION
                SELECT DISTINCT 'partitionScheme', NULL, ps.name
                FROM sys.indexes AS i JOIN sys.partition_schemes AS ps ON ps.data_space_id = i.data_space_id
                WHERE i.object_id = @id AND i.index_id < 2;
                """),
            ("usedBy", """
                SELECT DISTINCT \(objectColumns)
                FROM sys.sql_expression_dependencies AS d
                JOIN sys.objects AS r ON r.object_id = d.referencing_id
                JOIN sys.objects AS o ON o.object_id = CASE WHEN r.type IN ('C', 'D') THEN r.parent_object_id ELSE r.object_id END
                WHERE d.referencing_class = 1 AND o.object_id <> @id
                    AND ((d.referenced_class = 1 AND d.referenced_id = @id)
                        OR (d.referenced_id IS NULL AND d.referenced_database_name IS NULL AND d.referenced_entity_name = \(nameLiteral)
                            AND (d.referenced_schema_name IS NULL OR d.referenced_schema_name = \(schemaLiteral))));
                """),
            ("usedByTables", """
                SELECT DISTINCT \(objectColumns)
                FROM sys.foreign_keys AS fk JOIN sys.objects AS o ON o.object_id = fk.parent_object_id
                WHERE fk.referenced_object_id = @id AND fk.parent_object_id <> @id
                UNION
                SELECT \(objectColumns) FROM sys.objects AS o WHERE o.parent_object_id = @id AND o.type IN ('TR', 'TA')
                UNION
                SELECT \(objectColumns) FROM sys.synonyms AS sn JOIN sys.objects AS o ON o.object_id = sn.object_id WHERE OBJECT_ID(sn.base_object_name) = @id;
                """),
        ], prologue: prologue, in: database, session: session)
        guard sets["exists"]?.isEmpty == false else { throw SQLServerScriptingError.notFound("“\(name.display)”", database: database) }
        var uses: [RelationalDefinitionTarget] = []
        for row in (sets["uses"] ?? []) + (sets["usesTables"] ?? []) {
            if let target = objectTarget(row, database: database) {
                uses.append(target)
            } else if let entity = row.optional("referenced_entity_name") {
                // Not in this database: another database’s object, or one that isn’t there.
                let otherDatabase = row.optional("referenced_database_name")
                uses.append(SQLServerScriptTargetKind.object.target(database: otherDatabase ?? database, schema: row.optional("referenced_schema_name"),
                                                                    name: entity))
            }
        }
        for row in sets["usesTypes"] ?? [] {
            uses.append(SQLServerScriptTargetKind.type.target(database: database, schema: row.text("schema_name"), name: row.text("name")))
        }
        for row in sets["usesOther"] ?? [] {
            let kind: SQLServerScriptTargetKind = row.text("kind") == "xmlSchemaCollection" ? .xmlSchemaCollection : .partitionScheme
            uses.append(kind.target(database: database, schema: row.optional("schema_name"), name: row.text("name")))
        }
        let usedBy = ((sets["usedBy"] ?? []) + (sets["usedByTables"] ?? [])).compactMap { objectTarget($0, database: database) }
        return RelationalDependencies(uses: unique(uses), usedBy: unique(usedBy), note: note)
    }

    private static func typeDependencies(_ name: SQLServerQualifiedName, database: String, session: any RelationalSession, note: String) async throws
        -> RelationalDependencies {
        let schemaLiteral = SQLServerScriptText.literal(name.schema)
        let nameLiteral = SQLServerScriptText.literal(name.name)
        let prologue = "DECLARE @type int = (SELECT tp.user_type_id FROM sys.types AS tp WHERE tp.schema_id = SCHEMA_ID(\(schemaLiteral)) AND tp.name = \(nameLiteral) AND tp.is_user_defined = 1);"
        let objectColumns = """
            o.type, SCHEMA_NAME(o.schema_id) AS schema_name, o.name, OBJECT_SCHEMA_NAME(NULLIF(o.parent_object_id, 0)) AS parent_schema,
                OBJECT_NAME(NULLIF(o.parent_object_id, 0)) AS parent_name, o.object_id
            """
        let sets = try await SQLServerScriptCatalog.named([
            ("exists", "SELECT @type AS id WHERE @type IS NOT NULL;"),
            ("usedBy", """
                SELECT DISTINCT \(objectColumns) FROM sys.columns AS c JOIN sys.objects AS o ON o.object_id = c.object_id
                WHERE c.user_type_id = @type AND o.is_ms_shipped = 0
                UNION
                SELECT DISTINCT \(objectColumns) FROM sys.parameters AS p JOIN sys.objects AS o ON o.object_id = p.object_id
                WHERE p.user_type_id = @type AND o.is_ms_shipped = 0
                UNION
                SELECT DISTINCT \(objectColumns) FROM sys.sql_expression_dependencies AS d JOIN sys.objects AS o ON o.object_id = d.referencing_id
                WHERE d.referenced_class = 6 AND d.referenced_id = @type;
                """),
        ], prologue: prologue, in: database, session: session)
        guard sets["exists"]?.isEmpty == false else { throw SQLServerScriptingError.notFound("The type “\(name.display)”", database: database) }
        return RelationalDependencies(uses: [], usedBy: unique((sets["usedBy"] ?? []).compactMap { objectTarget($0, database: database) }), note: note)
    }

    /// The target for a row that names an object (`type`, `schema_name`, `name`, its parent); nil when the row names
    /// none.
    static func objectTarget(_ row: SQLServerScriptRow, database: String) -> RelationalDefinitionTarget? {
        guard let type = row.optional("type")?.trimmingCharacters(in: .whitespaces), let name = row.optional("name") else { return nil }
        let parent = row.optional("parent_name").map { SQLServerQualifiedName(schema: row.text("parent_schema"), name: $0) }
        return SQLServerDependencyIndex.target(type: type, name: SQLServerQualifiedName(schema: row.text("schema_name"), name: name), parent: parent,
                                               id: row.int("object_id"), database: database)
    }

    static func unique(_ targets: [RelationalDefinitionTarget]) -> [RelationalDefinitionTarget] {
        var seen: Set<RelationalDefinitionTarget> = []
        return targets.filter { seen.insert($0).inserted }
    }
}
