import Foundation

/// Everything a dump writes, read before it writes anything: the objects from the catalog (through the transfer
/// services), and what the contract's catalog doesn't say, read with queries of its own: sequences' settings and
/// owners, partitions, extensions' members, what depends on functions, owners and privileges.
struct PGDumpPlan {
    struct Sequence {
        var schema: String
        var name: String
        var dataType: String
        var start: String
        var increment: String
        var minimum: String
        var maximum: String
        var cache: String
        var cycles: Bool
        /// The column that owns it: `serial`'s (`a`), or an identity column's (`i`), whose sequence the column makes.
        var ownedBy: (table: PGRelationRef, column: String)?
        var isIdentity: Bool
        var comment: String?
        var owner: String

        var qualifiedName: String { PGTransferNames.qualified(schema, name) }
    }

    struct Table {
        var details: PGTableDetails
        /// For a partitioned table: `RANGE (k)`.
        var partitionKey: String?
        /// For a partition: its parent (qualified) and bound (`FOR VALUES FROM (…) TO (…)`).
        var partitionOf: (parent: String, bound: String)?
        var depth = 0

        var ref: PGRelationRef { details.relation.ref }
        var name: String { ref.qualifiedName }
        var isPartitioned: Bool { details.relation.kind == .partitionedTable }
        /// Plain tables and partitions hold rows; a partitioned table's are its partitions'.
        var holdsRows: Bool { details.relation.kind == .table }
    }

    /// A view, a materialized view or a function, made after the rows in an order their dependencies allow.
    enum Late {
        case view(PGTableDetails)
        case function(PGFunction, statements: [String])
    }

    /// A table's part that depends on a function the dump makes, so it's made after the functions.
    enum Deferred {
        case defaultValue(table: PGRelationRef, column: String, expression: String)
        case constraint(table: Table, PGConstraint)
        case index(table: Table, PGIndex)
    }

    struct Grant {
        var grantee: String
        var privilege: String
        var isGrantable: Bool
    }

    var database: String
    var searchPath: String
    var schemas: [PGSchema] = []
    /// Schemas made only if missing: those of a dump of chosen relations.
    var schemasIfMissing: [String] = []
    var extensions: [PGExtension] = []
    var types: [(type: PGUserType, statements: [String])] = []
    var sequences: [Sequence] = []
    var tables: [Table] = []
    var late: [Late] = []
    var deferred: [Deferred] = []
    /// Relations, functions and types by OID, with their owners and privileges, when the dump writes them.
    var owners: [UInt32: String] = [:]
    var grants: [UInt32: [Grant]] = [:]
    /// Objects whose privileges were changed from their defaults.
    var hasACL: Set<UInt32> = []
    /// Schemas' grants, by the schema's name.
    var schemaGrants: [ScalarName: [Grant]] = [:]
    /// The schemas whose privileges were changed from their defaults, by name.
    var schemaACL: Set<ScalarName> = []
    /// Constraints, indexes and triggers a partition takes from its parent, by the partition, which aren't written
    /// for it.
    var inherited: [PGRelationRef: Set<ScalarName>] = [:]
}

/// Reads what a dump writes.
struct PGDumpPlanner {
    let job: PGDumpJob
    let session: any PostgresSession
    let connection: any PostgresConnection
    let services: PGTransferServices
    var issues: [TransferIssue] = []

    static let systemSchemas: Set<String> = ["pg_catalog", "information_schema", "pg_toast"]

    static func isSystem(_ schema: PGSchema) -> Bool {
        schema.isSystem || systemSchemas.contains(schema.name) || schema.name.hasPrefix("pg_temp_") || schema.name.hasPrefix("pg_toast_temp_")
    }

    /// The one database a dump reads. Relations from several databases can't share a script.
    static func database(of scope: PGDumpJob.Scope) throws -> String {
        switch scope {
        case .database(let database), .schemas(let database, _):
            guard !database.isEmpty else { throw TransferError("Choose a database to dump.") }
            return database
        case .relations(let refs):
            guard let first = refs.first else { throw TransferError("Choose at least one table to dump.") }
            guard refs.allSatisfy({ ScalarName.same($0.database, first.database) }) else {
                throw TransferError("A dump holds one database’s objects. Choose tables from one database.")
            }
            return first.database
        }
    }

    mutating func plan() async throws -> PGDumpPlan {
        let database = try Self.database(of: job.scope)
        var plan = PGDumpPlan(database: database, searchPath: try await searchPath())
        var relations: [PGRelation] = []
        var functions: [PGFunction] = []
        var types: [PGUserType] = []
        var schemaNames: [String] = []
        let members = try await extensionMembers()

        switch job.scope {
        case .database, .schemas:
            var schemas = try await services.schemas(database, session).filter { !Self.isSystem($0) }
            if case .schemas(_, let names) = job.scope {
                let wanted = Set(names.map(ScalarName.init))
                schemas = schemas.filter { wanted.contains(ScalarName($0.name)) }
                for name in names where !schemas.contains(where: { ScalarName.same($0.name, name) }) {
                    issues.append(TransferIssue(location: name, message: "This schema isn’t there, so it wasn’t dumped."))
                }
            }
            plan.schemas = schemas
            schemaNames = schemas.map(\.name)
            if job.includesDefinitions {
                plan.extensions = try await services.extensions(database, session).filter {
                    schemaNames.containsByScalars($0.schema) && !Self.systemSchemas.contains($0.schema)
                }
            }
            for schema in schemas {
                relations += try await services.relations(schema.name, database, session).filter { !members.relations.contains($0.oid) }
                if job.includesDefinitions {
                    functions += try await services.functions(schema.name, database, session).filter { !members.functions.contains($0.oid) }
                    types += try await services.types(schema.name, database, session).filter { !members.types.contains($0.oid) }
                }
            }
        case .relations(let refs):
            var seen = Set<PGRelationRef>()
            for ref in refs where seen.insert(ref).inserted {
                let listed = try await services.relations(ref.schema, database, session)
                guard let relation = listed.first(where: { ScalarName.same($0.ref.schema, ref.schema) && ScalarName.same($0.ref.name, ref.name) }) else {
                    issues.append(TransferIssue(location: ref.qualifiedName, message: "This relation isn’t there any more, so it wasn’t dumped."))
                    continue
                }
                relations.append(relation)
            }
            schemaNames = relations.map(\.ref.schema).uniqueByScalars().sorted()
            plan.schemasIfMissing = schemaNames.filter { $0 != "public" }
        }

        let partitions = try await partitionFacts()
        if case .relations = job.scope {
            // A partitioned table's rows are its partitions', which come along.
            var added = Set(relations.map(\.ref))
            var queue = relations.filter { $0.kind == .partitionedTable }.map(\.ref)
            while let parent = queue.popLast() {
                for (child, fact) in partitions where fact.parent == parent && !added.contains(child) {
                    added.insert(child)
                    relations.append(PGRelation(ref: child, kind: fact.isPartitioned ? .partitionedTable : .table))
                    if fact.isPartitioned { queue.append(child) }
                }
            }
        }

        // Tables, views and materialized views with their details.
        var views: [PGTableDetails] = []
        for relation in relations {
            switch relation.kind {
            case .table, .partitionedTable:
                guard let details = try await details(relation.ref) else { continue }
                var table = PGDumpPlan.Table(details: details)
                if let fact = partitions[relation.ref] {
                    table.partitionKey = fact.key
                    if let parent = fact.parent, let bound = fact.bound { table.partitionOf = (parent.qualifiedName, bound) }
                    table.depth = fact.depth
                }
                plan.tables.append(table)
            case .view, .materializedView:
                guard job.includesDefinitions, let details = try await details(relation.ref) else { continue }
                views.append(details)
            case .foreignTable:
                issues.append(TransferIssue(location: relation.ref.qualifiedName, message: "A foreign table’s rows are on another server, so it wasn’t dumped."))
            case .sequence:
                break
            }
        }
        // Parents before their partitions; otherwise as listed.
        plan.tables = plan.tables.enumerated().sorted { ($0.element.depth, $0.offset) < ($1.element.depth, $1.offset) }.map(\.element)

        let tableRefs = Set(plan.tables.map(\.ref))
        let listedSequences = Set(relations.filter { $0.kind == .sequence }.map(\.ref))
        plan.sequences = try await sequences(in: schemaNames.isEmpty ? tableRefs.map(\.schema).uniqueByScalars() : schemaNames).filter { sequence in
            if let owner = sequence.ownedBy { return tableRefs.contains(owner.table) }
            if case .relations = job.scope {
                return listedSequences.contains(PGRelationRef(database: database, schema: sequence.schema, name: sequence.name))
            }
            return true
        }
        plan.inherited = try await inheritedParts()

        if job.includesDefinitions {
            plan.types = try await typeStatements(types)
            var functionStatements: [(PGFunction, [String])] = []
            for function in functions {
                do {
                    let definition = try await services.definition(.function(database: database, oid: function.oid), session)
                    functionStatements.append((function, PGDumpStatements.definitions(definition)))
                } catch let error where PGTransferErrors.isServerRefusal(error) {
                    issues.append(TransferIssue(location: function.schema + "." + function.signature, message: "It couldn’t be written: " + PGTransferErrors.message(error)))
                }
            }
            let dependencies = try await dependencyFacts()
            plan.late = PGDumpOrder.late(views: views, functions: functionStatements, dependencies: dependencies.objects)
            let dumpedFunctions = Set(functionStatements.map(\.0.oid))
            plan.deferred = deferredParts(plan.tables, dependsOnFunctions: dependencies.tableParts.filter { dumpedFunctions.contains($0.function) })
            if job.includesOwnersAndPrivileges {
                try await readOwnersAndPrivileges(into: &plan, schemas: schemaNames)
            }
        }
        return plan
    }

    private mutating func details(_ ref: PGRelationRef) async throws -> PGTableDetails? {
        do {
            return try await services.details(ref, session)
        } catch let error where PGTransferErrors.isServerRefusal(error) {
            issues.append(TransferIssue(location: ref.qualifiedName, message: "It couldn’t be read, so it wasn’t dumped: " + PGTransferErrors.message(error)))
            return nil
        }
    }

    private mutating func typeStatements(_ types: [PGUserType]) async throws -> [(type: PGUserType, statements: [String])] {
        let order: [PGUserType.Kind] = [.enumeration, .domain, .range, .composite]
        var result: [(type: PGUserType, statements: [String])] = []
        for kind in order {
            for type in types where type.kind == kind {
                do {
                    let definition = try await services.definition(.type(database: try Self.database(of: job.scope), oid: type.oid), session)
                    result.append((type, PGDumpStatements.definitions(definition)))
                } catch let error where PGTransferErrors.isServerRefusal(error) {
                    issues.append(TransferIssue(location: type.schema + "." + type.name, message: "It couldn’t be written: " + PGTransferErrors.message(error)))
                }
            }
        }
        for type in types where type.kind == .base {
            issues.append(TransferIssue(location: type.schema + "." + type.name, message: "A base type is made from C functions, so it wasn’t dumped."))
        }
        return result
    }

    /// The table parts that wait for the functions: defaults (not generated columns'), checks and indexes that call a
    /// function the dump makes.
    private func deferredParts(_ tables: [PGDumpPlan.Table], dependsOnFunctions parts: [PGDumpFacts.TablePart]) -> [PGDumpPlan.Deferred] {
        var deferred: [PGDumpPlan.Deferred] = []
        for table in tables {
            let mine = parts.filter { ScalarName.same($0.table.schema, table.ref.schema) && ScalarName.same($0.table.name, table.ref.name) }
            for part in mine {
                switch part.kind {
                case "default":
                    if let column = table.details.columns.first(where: { ScalarName.same($0.name, part.name) }), column.generatedExpression == nil,
                       let expression = column.defaultExpression,
                       !deferred.contains(where: { if case .defaultValue(let t, let c, _) = $0 { t == table.ref && ScalarName.same(c, column.name) } else { false } }) {
                        deferred.append(.defaultValue(table: table.ref, column: column.name, expression: expression))
                    }
                case "constraint":
                    if let constraint = table.details.constraints.first(where: { ScalarName.same($0.name, part.name) && $0.kind == .check }),
                       !deferred.contains(where: {
                           if case .constraint(let t, let c) = $0 { t.ref == table.ref && ScalarName.same(c.name, constraint.name) } else { false }
                       }) {
                        deferred.append(.constraint(table: table, constraint))
                    }
                case "index":
                    if let index = PGTableDefinition.standaloneIndexes(table.details).first(where: { ScalarName.same($0.name, part.name) }),
                       !deferred.contains(where: { if case .index(let t, let i) = $0 { t.ref == table.ref && ScalarName.same(i.name, index.name) } else { false } }) {
                        deferred.append(.index(table: table, index))
                    }
                default:
                    break
                }
            }
        }
        return deferred
    }

    // MARK: Queries

    private func rows(_ sql: String, _ parameters: [String?] = []) async throws -> [PGRow] {
        try await connection.query(sql, parameters: parameters).rows
    }

    private static func text(_ row: PGRow, _ index: Int) -> String {
        index < row.count ? row[index] ?? "" : ""
    }

    private static func optional(_ row: PGRow, _ index: Int) -> String? {
        index < row.count ? row[index] : nil
    }

    private func searchPath() async throws -> String {
        let rows = try await rows("SHOW search_path")
        return rows.first.map { Self.text($0, 0) } ?? "public"
    }

    private func extensionMembers() async throws -> (relations: Set<UInt32>, functions: Set<UInt32>, types: Set<UInt32>) {
        let rows = try await rows(PGDumpFacts.extensionMembersSQL)
        var result: (relations: Set<UInt32>, functions: Set<UInt32>, types: Set<UInt32>) = ([], [], [])
        for row in rows {
            guard let oid = UInt32(Self.text(row, 1)) else { continue }
            switch Self.text(row, 0) {
            case "pg_class": result.relations.insert(oid)
            case "pg_proc": result.functions.insert(oid)
            case "pg_type": result.types.insert(oid)
            default: break
            }
        }
        return result
    }

    private struct PartitionFact {
        var key: String?
        var parent: PGRelationRef?
        var bound: String?
        var isPartitioned: Bool
        var depth: Int
    }

    private func partitionFacts() async throws -> [PGRelationRef: PartitionFact] {
        let database = try Self.database(of: job.scope)
        var facts: [PGRelationRef: PartitionFact] = [:]
        for row in try await rows(PGDumpFacts.partitionsSQL) {
            let ref = PGRelationRef(database: database, schema: Self.text(row, 0), name: Self.text(row, 1))
            let parent = Self.optional(row, 4).map { PGRelationRef(database: database, schema: $0, name: Self.text(row, 5)) }
            facts[ref] = PartitionFact(key: Self.optional(row, 3).flatMap { $0.isEmpty ? nil : $0 }, parent: parent, bound: Self.optional(row, 6),
                                       isPartitioned: Self.text(row, 2) == "p", depth: Int(Self.text(row, 7)) ?? 0)
        }
        return facts
    }

    private func sequences(in schemas: [String]) async throws -> [PGDumpPlan.Sequence] {
        let database = try Self.database(of: job.scope)
        return try await rows(PGDumpFacts.sequencesSQL, [PGDumpFacts.arrayText(schemas)]).map { row in
            let owner = Self.optional(row, 10).map { (table: PGRelationRef(database: database, schema: $0, name: Self.text(row, 11)), column: Self.text(row, 12)) }
            return PGDumpPlan.Sequence(
                schema: Self.text(row, 0), name: Self.text(row, 1), dataType: Self.text(row, 2), start: Self.text(row, 3), increment: Self.text(row, 4),
                minimum: Self.text(row, 5), maximum: Self.text(row, 6), cache: Self.text(row, 7), cycles: Self.text(row, 8) == "true",
                ownedBy: owner, isIdentity: Self.text(row, 9) == "i", comment: Self.optional(row, 13), owner: Self.text(row, 14)
            )
        }
    }

    private func inheritedParts() async throws -> [PGRelationRef: Set<ScalarName>] {
        let database = try Self.database(of: job.scope)
        let sql = session.serverVersion.number >= 130_000 ? PGDumpFacts.inheritedSQL + PGDumpFacts.inheritedTriggersSQL : PGDumpFacts.inheritedSQL
        var result: [PGRelationRef: Set<ScalarName>] = [:]
        for row in try await rows(sql) {
            result[PGRelationRef(database: database, schema: Self.text(row, 0), name: Self.text(row, 1)), default: []].insert(ScalarName(Self.text(row, 2)))
        }
        return result
    }

    private func dependencyFacts() async throws -> (objects: [PGDumpOrder.Dependency], tableParts: [PGDumpFacts.TablePart]) {
        let objects = try await rows(PGDumpFacts.dependenciesSQL).compactMap { row -> PGDumpOrder.Dependency? in
            guard let object = UInt32(Self.text(row, 1)), let referenced = UInt32(Self.text(row, 3)), referenced != 0 else { return nil }
            return PGDumpOrder.Dependency(objectIsFunction: Self.text(row, 0) == "f", object: object, referencedIsFunction: Self.text(row, 2) == "f", referenced: referenced)
        }
        let database = try Self.database(of: job.scope)
        let parts = try await rows(PGDumpFacts.tablePartsSQL).compactMap { row -> PGDumpFacts.TablePart? in
            guard let function = UInt32(Self.text(row, 4)) else { return nil }
            return PGDumpFacts.TablePart(kind: Self.text(row, 0), table: PGRelationRef(database: database, schema: Self.text(row, 1), name: Self.text(row, 2)),
                                         name: Self.text(row, 3), function: function)
        }
        return (objects, parts)
    }

    private func readOwnersAndPrivileges(into plan: inout PGDumpPlan, schemas: [String]) async throws {
        for row in try await rows(PGDumpFacts.ownersSQL, [PGDumpFacts.arrayText(schemas)]) {
            guard let oid = UInt32(Self.text(row, 0)) else { continue }
            plan.owners[oid] = Self.text(row, 1)
            if Self.optional(row, 2) != nil { plan.hasACL.insert(oid) }
        }
        for row in try await rows(PGDumpFacts.grantsSQL, [PGDumpFacts.arrayText(schemas)]) {
            guard let oid = UInt32(Self.text(row, 0)) else { continue }
            plan.grants[oid, default: []].append(PGDumpPlan.Grant(grantee: Self.text(row, 1), privilege: Self.text(row, 2), isGrantable: Self.text(row, 3) == "true"))
        }
        for row in try await rows(PGDumpFacts.schemaGrantsSQL, [PGDumpFacts.arrayText(schemas)]) {
            let schema = ScalarName(Self.text(row, 0))
            plan.schemaACL.insert(schema)
            guard let grantee = Self.optional(row, 1) else { continue }
            plan.schemaGrants[schema, default: []].append(PGDumpPlan.Grant(grantee: grantee, privilege: Self.text(row, 2), isGrantable: Self.text(row, 3) == "true"))
        }
    }
}

/// The catalog queries a dump runs itself. Each works on PostgreSQL 12 and later.
enum PGDumpFacts {
    /// A table's part that calls a function: a column's default (`default`), a check (`constraint`) or an index.
    struct TablePart {
        var kind: String
        var table: PGRelationRef
        var name: String
        var function: UInt32
    }

    /// Names as a text array's literal for a `$1::text[]` parameter: `{"public","sales"}`.
    static func arrayText(_ names: [String]) -> String {
        "{" + names.map(PGArrayText.quoted).joined(separator: ",") + "}"
    }

    static let extensionMembersSQL = """
        SELECT d.classid::regclass::text, d.objid::text FROM pg_catalog.pg_depend d WHERE d.deptype = 'e'
        """

    static let partitionsSQL = """
        WITH RECURSIVE tree AS (
            SELECT c.oid, 0 AS depth FROM pg_catalog.pg_class c WHERE c.relkind = 'p' AND NOT c.relispartition
            UNION ALL
            SELECT i.inhrelid, tree.depth + 1 FROM pg_catalog.pg_inherits i JOIN tree ON tree.oid = i.inhparent
        )
        SELECT n.nspname, c.relname, c.relkind::text, CASE WHEN c.relkind = 'p' THEN pg_catalog.pg_get_partkeydef(c.oid) END,
               pn.nspname, p.relname, pg_catalog.pg_get_expr(c.relpartbound, c.oid), tree.depth::text
        FROM tree
        JOIN pg_catalog.pg_class c ON c.oid = tree.oid
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        LEFT JOIN pg_catalog.pg_inherits i ON i.inhrelid = c.oid AND c.relispartition
        LEFT JOIN pg_catalog.pg_class p ON p.oid = i.inhparent
        LEFT JOIN pg_catalog.pg_namespace pn ON pn.oid = p.relnamespace
        WHERE c.relkind IN ('r', 'p')
        """

    static let sequencesSQL = """
        SELECT n.nspname, c.relname, pg_catalog.format_type(s.seqtypid, NULL), s.seqstart::text, s.seqincrement::text, s.seqmin::text, s.seqmax::text,
               s.seqcache::text, s.seqcycle::text, d.deptype::text, tn.nspname, t.relname, a.attname,
               pg_catalog.obj_description(c.oid, 'pg_class'), pg_catalog.pg_get_userbyid(c.relowner)
        FROM pg_catalog.pg_sequence s
        JOIN pg_catalog.pg_class c ON c.oid = s.seqrelid
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        LEFT JOIN pg_catalog.pg_depend d ON d.classid = 'pg_catalog.pg_class'::regclass AND d.objid = c.oid
            AND d.refclassid = 'pg_catalog.pg_class'::regclass AND d.deptype IN ('a', 'i')
        LEFT JOIN pg_catalog.pg_class t ON t.oid = d.refobjid
        LEFT JOIN pg_catalog.pg_namespace tn ON tn.oid = t.relnamespace
        LEFT JOIN pg_catalog.pg_attribute a ON a.attrelid = d.refobjid AND a.attnum = d.refobjsubid
        WHERE n.nspname = ANY($1::text[])
        ORDER BY n.nspname, c.relname
        """

    static let inheritedSQL = """
        SELECT n.nspname, c.relname, con.conname
        FROM pg_catalog.pg_constraint con
        JOIN pg_catalog.pg_class c ON c.oid = con.conrelid
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE NOT con.conislocal AND c.relispartition
        UNION ALL
        SELECT n.nspname, c.relname, ic.relname
        FROM pg_catalog.pg_inherits i
        JOIN pg_catalog.pg_class ic ON ic.oid = i.inhrelid AND ic.relkind IN ('i', 'I')
        JOIN pg_catalog.pg_index x ON x.indexrelid = ic.oid
        JOIN pg_catalog.pg_class c ON c.oid = x.indrelid
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        """

    static let inheritedTriggersSQL = """

        UNION ALL
        SELECT n.nspname, c.relname, t.tgname
        FROM pg_catalog.pg_trigger t
        JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE t.tgparentid <> 0
        """

    /// What views, materialized views and functions depend on: functions, and relations (a function on a
    /// relation's row type depends on the relation).
    static let dependenciesSQL = """
        SELECT 'r', r.ev_class::text, CASE WHEN d.refclassid = 'pg_catalog.pg_proc'::regclass THEN 'f' ELSE 'r' END, d.refobjid::text
        FROM pg_catalog.pg_rewrite r
        JOIN pg_catalog.pg_depend d ON d.classid = 'pg_catalog.pg_rewrite'::regclass AND d.objid = r.oid
        WHERE d.refclassid IN ('pg_catalog.pg_proc'::regclass, 'pg_catalog.pg_class'::regclass) AND d.refobjid <> r.ev_class
        UNION
        SELECT 'f', d.objid::text, CASE WHEN d.refclassid = 'pg_catalog.pg_proc'::regclass THEN 'f' ELSE 'r' END,
               (CASE WHEN d.refclassid = 'pg_catalog.pg_type'::regclass
                     THEN (SELECT t.typrelid FROM pg_catalog.pg_type t WHERE t.oid = d.refobjid) ELSE d.refobjid END)::text
        FROM pg_catalog.pg_depend d
        WHERE d.classid = 'pg_catalog.pg_proc'::regclass AND d.objid <> d.refobjid
          AND d.refclassid IN ('pg_catalog.pg_proc'::regclass, 'pg_catalog.pg_class'::regclass, 'pg_catalog.pg_type'::regclass)
        """

    /// Defaults, checks and indexes that call functions.
    static let tablePartsSQL = """
        SELECT 'default', n.nspname, c.relname, a.attname, d.refobjid::text
        FROM pg_catalog.pg_attrdef ad
        JOIN pg_catalog.pg_depend d ON d.classid = 'pg_catalog.pg_attrdef'::regclass AND d.objid = ad.oid AND d.refclassid = 'pg_catalog.pg_proc'::regclass
        JOIN pg_catalog.pg_class c ON c.oid = ad.adrelid
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        JOIN pg_catalog.pg_attribute a ON a.attrelid = ad.adrelid AND a.attnum = ad.adnum
        UNION ALL
        SELECT 'constraint', n.nspname, c.relname, con.conname, d.refobjid::text
        FROM pg_catalog.pg_constraint con
        JOIN pg_catalog.pg_depend d ON d.classid = 'pg_catalog.pg_constraint'::regclass AND d.objid = con.oid AND d.refclassid = 'pg_catalog.pg_proc'::regclass
        JOIN pg_catalog.pg_class c ON c.oid = con.conrelid
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        UNION ALL
        SELECT 'index', n.nspname, c.relname, ic.relname, d.refobjid::text
        FROM pg_catalog.pg_index x
        JOIN pg_catalog.pg_class ic ON ic.oid = x.indexrelid
        JOIN pg_catalog.pg_depend d ON d.classid = 'pg_catalog.pg_class'::regclass AND d.objid = ic.oid AND d.refclassid = 'pg_catalog.pg_proc'::regclass
        JOIN pg_catalog.pg_class c ON c.oid = x.indrelid
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        """

    /// Each relation's, function's and type's owner, and its privileges when they were changed from the defaults.
    static let ownersSQL = """
        SELECT c.oid::text, pg_catalog.pg_get_userbyid(c.relowner), c.relacl::text FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = ANY($1::text[])
        UNION ALL
        SELECT p.oid::text, pg_catalog.pg_get_userbyid(p.proowner), p.proacl::text FROM pg_catalog.pg_proc p
        JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = ANY($1::text[])
        UNION ALL
        SELECT t.oid::text, pg_catalog.pg_get_userbyid(t.typowner), t.typacl::text FROM pg_catalog.pg_type t
        JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace WHERE n.nspname = ANY($1::text[])
        """

    /// Privileges granted to roles other than the owner, from changed privileges.
    static let grantsSQL = """
        SELECT c.oid::text, CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_catalog.pg_get_userbyid(a.grantee) END, a.privilege_type, a.is_grantable::text
        FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        CROSS JOIN LATERAL pg_catalog.aclexplode(c.relacl) a
        WHERE n.nspname = ANY($1::text[]) AND a.grantee <> c.relowner
        UNION ALL
        SELECT p.oid::text, CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_catalog.pg_get_userbyid(a.grantee) END, a.privilege_type, a.is_grantable::text
        FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
        CROSS JOIN LATERAL pg_catalog.aclexplode(p.proacl) a
        WHERE n.nspname = ANY($1::text[]) AND a.grantee <> p.proowner
        UNION ALL
        SELECT t.oid::text, CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_catalog.pg_get_userbyid(a.grantee) END, a.privilege_type, a.is_grantable::text
        FROM pg_catalog.pg_type t JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
        CROSS JOIN LATERAL pg_catalog.aclexplode(t.typacl) a
        WHERE n.nspname = ANY($1::text[]) AND a.grantee <> t.typowner
        """

    /// The schemas whose privileges were changed, with their grants to roles other than the owner.
    static let schemaGrantsSQL = """
        SELECT n.nspname, CASE WHEN a.grantee IS NULL THEN NULL WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_catalog.pg_get_userbyid(a.grantee) END,
               a.privilege_type, a.is_grantable::text
        FROM pg_catalog.pg_namespace n
        LEFT JOIN LATERAL pg_catalog.aclexplode(n.nspacl) a ON a.grantee <> n.nspowner
        WHERE n.nspname = ANY($1::text[]) AND n.nspacl IS NOT NULL
        """
}

/// The order views, materialized views and functions are made in: views first and then functions, as the dump's
/// order has them, moved later where they depend on one another (a view calling a function, a function on a view's
/// row type).
enum PGDumpOrder {
    struct Dependency {
        var objectIsFunction: Bool
        var object: UInt32
        var referencedIsFunction: Bool
        var referenced: UInt32
    }

    static func late(views: [PGTableDetails], functions: [(PGFunction, [String])], dependencies: [Dependency]) -> [PGDumpPlan.Late] {
        let items: [PGDumpPlan.Late] = views.map(PGDumpPlan.Late.view) + functions.map { .function($0.0, statements: $0.1) }
        func key(_ item: PGDumpPlan.Late) -> (Bool, UInt32) {
            switch item {
            case .view(let details): (false, details.relation.oid)
            case .function(let function, _): (true, function.oid)
            }
        }
        var position: [String: Int] = [:]
        for (index, item) in items.enumerated() {
            let (isFunction, oid) = key(item)
            position["\(isFunction)/\(oid)"] = index
        }
        // Each item's prerequisites among the items.
        var needs = Array(repeating: Set<Int>(), count: items.count)
        for dependency in dependencies {
            guard let object = position["\(dependency.objectIsFunction)/\(dependency.object)"],
                  let referenced = position["\(dependency.referencedIsFunction)/\(dependency.referenced)"], object != referenced else { continue }
            needs[object].insert(referenced)
        }
        var ordered: [PGDumpPlan.Late] = []
        var done = Set<Int>()
        var visiting = Set<Int>()
        func place(_ index: Int) {
            guard !done.contains(index), visiting.insert(index).inserted else { return }
            for need in needs[index].sorted() { place(need) }
            done.insert(index)
            ordered.append(items[index])
        }
        for index in items.indices { place(index) }
        return ordered
    }
}

/// The statements of DDL the catalog writes, ready for a dump.
enum PGDumpStatements {
    /// The statements of `text`, each ending in `;`, without OWNER TO, GRANT and REVOKE (a dump writes those itself,
    /// when asked).
    static func definitions(_ text: String) -> [String] {
        var reader = PGScriptReader(MemoryChunkSource(Array(text.utf8)))
        var statements: [String] = []
        while let item = try? reader.next() {
            guard case .statement(var statement, _) = item else { continue }
            let upper = statement.uppercased()
            if upper.hasPrefix("GRANT ") || upper.hasPrefix("REVOKE ") || changesOwner(statement) { continue }
            if !statement.hasSuffix(";") { statement += ";" }
            statements.append(statement)
        }
        return statements
    }

    /// Whether the statement is an `ALTER … OWNER TO role`, by its words: a name or a check that holds OWNER TO
    /// doesn't make one.
    static func changesOwner(_ statement: String) -> Bool {
        let source = PGSource(statement)
        var tokens = source.tokens.filter { $0.kind != .comment }
        if source.isMark(tokens.last, ";") { tokens.removeLast() }
        guard tokens.count >= 4, source.isWord(tokens.first, "alter"), !tokens.contains(where: { source.isWord($0, "rename") }) else { return false }
        let last = Array(tokens.suffix(3))
        return source.isWord(last[0], "owner") && source.isWord(last[1], "to") && (last[2].kind == .word || last[2].kind == .quotedIdentifier)
    }
}
