import Foundation

extension PostgresCatalog {
    /// Whether a schema is the system's: `pg_catalog`, `information_schema`, `pg_toast` and the other `pg_` schemas
    /// (temporary ones included).
    public static func isSystemSchema(_ name: String) -> Bool {
        name.hasPrefix("pg_") || name == "information_schema"
    }
}

/// What `PostgresCatalog` does: runs the catalog queries and reads their rows.
enum PGCatalogReader {
    // MARK: Schemas and relations

    static func schemas(in database: String, session: any PostgresSession) async throws -> [PGSchema] {
        try await session.query(PGCatalogSQL.schemas, in: database).catalogRows.map { row in
            let name = try row.text("name")
            return PGSchema(name: name, owner: row.optional("owner") ?? "", comment: row.optional("comment"),
                            isSystem: PostgresCatalog.isSystemSchema(name))
        }
    }

    static func relations(in schema: String, database: String, session: any PostgresSession) async throws -> [PGRelation] {
        let sql = PGCatalogSQL.relations(version: session.serverVersion.number, filter: "n.nspname = $1", sizes: true)
        let relations = try await session.query(sql, parameters: [schema], in: database).catalogRows.map { try relation($0, database: database) }
        return partitionsAfterParents(relations)
    }

    static func allRelations(in database: String, session: any PostgresSession) async throws -> [PGRelation] {
        let sql = PGCatalogSQL.relations(version: session.serverVersion.number, filter: "c.relpersistence <> 't'", sizes: false)
        let relations = try await session.query(sql, in: database).catalogRows.map { try relation($0, database: database) }
        // Grouped by schema, each in name order with its partitions after their parents.
        var result: [PGRelation] = []
        var start = relations.startIndex
        while start < relations.endIndex {
            let schema = relations[start].ref.schema
            let end = relations[start...].firstIndex { !ScalarName.same($0.ref.schema, schema) } ?? relations.endIndex
            result += partitionsAfterParents(Array(relations[start..<end]))
            start = end
        }
        return result
    }

    static func relationKind(_ code: String) -> PGRelationKind? {
        switch code {
        case "r": .table
        case "p": .partitionedTable
        case "v": .view
        case "m": .materializedView
        case "f": .foreignTable
        case "S": .sequence
        default: nil
        }
    }

    /// A relation from a row of `PGCatalogSQL.relations` or `.relation`.
    static func relation(_ row: PGCatalogRow, database: String) throws -> PGRelation {
        let schema = try row.text("schema")
        guard let kind = relationKind(try row.text("kind")) else {
            // An index or a composite type has a name like a table's.
            let name = PGRelationRef(database: database, schema: schema, name: try row.text("name")).qualifiedName
            throw PGError(PGNotice(severity: "ERROR", code: "42809",
                                   message: "“\(name)” isn’t a table, view, materialized view, foreign table or sequence."))
        }
        var partitionOf: String?
        if let parent = row.optional("parent_name") {
            let parentSchema = row.optional("parent_schema") ?? schema
            partitionOf = ScalarName.same(parentSchema, schema) ? parent : parentSchema + "." + parent
        }
        return PGRelation(ref: PGRelationRef(database: database, schema: schema, name: try row.text("name")), kind: kind,
                          oid: row.oid("oid") ?? 0, owner: row.optional("owner") ?? "", estimatedRows: row.int64("estimated_rows") ?? -1,
                          totalSize: row.int64("total_size"), comment: row.optional("comment"), partitionOf: partitionOf)
    }

    /// Relations of one schema in name order, each partition moved right after its parent (and its own partitions
    /// after it). A partition whose parent is elsewhere stays in name order.
    static func partitionsAfterParents(_ relations: [PGRelation]) -> [PGRelation] {
        // By the names' scalars, as PostgreSQL tells them apart.
        let names = Set(relations.map { ScalarName($0.ref.name) })
        var children: [ScalarName: [PGRelation]] = [:]
        var roots: [PGRelation] = []
        for relation in relations {
            if let parent = relation.partitionOf.map(ScalarName.init), names.contains(parent), parent != ScalarName(relation.ref.name) {
                children[parent, default: []].append(relation)
            } else {
                roots.append(relation)
            }
        }
        var result: [PGRelation] = []
        var visited: Set<ScalarName> = []
        func add(_ relation: PGRelation) {
            guard visited.insert(ScalarName(relation.ref.name)).inserted else { return }
            result.append(relation)
            for child in children[ScalarName(relation.ref.name)] ?? [] { add(child) }
        }
        roots.forEach(add)
        // Anything left (a cycle can't happen, but never lose a relation).
        relations.filter { !visited.contains(ScalarName($0.ref.name)) }.forEach(add)
        return result
    }

    // MARK: Columns

    static func columns(of relation: PGRelationRef, session: any PostgresSession) async throws -> [PGColumnInfo] {
        let rows = try await session.query(PGCatalogSQL.columns(filter: "a.attrelid = $1::pg_catalog.regclass"),
                                           parameters: [relation.qualifiedName], in: relation.database).catalogRows
        return try await columnInfos(rows, database: relation.database, session: session)
    }

    static func columnsByRelation(in schema: String, database: String, session: any PostgresSession) async throws -> [ScalarName: [PGColumnInfo]] {
        let filter = "n.nspname = $1 AND c.relkind IN ('r', 'p', 'v', 'm', 'f')"
        let rows = try await session.query(PGCatalogSQL.columns(filter: filter), parameters: [schema], in: database).catalogRows
        let columns = try await columnInfos(rows, database: database, session: session)
        var byRelation: [ScalarName: [PGColumnInfo]] = [:]
        for (row, column) in zip(rows, columns) {
            byRelation[ScalarName(try row.text("relation")), default: []].append(column)
        }
        return byRelation
    }

    /// Columns from rows of `PGCatalogSQL.columns`, their user types looked up in one more query.
    static func columnInfos(_ rows: [PGCatalogRow], database: String, session: any PostgresSession) async throws -> [PGColumnInfo] {
        let typeOIDs = Set(rows.compactMap { $0.oid("type_oid") })
        let types = try await resolvedTypes(typeOIDs, database: database, session: session)
        return try rows.map { row in
            let typeOID = row.oid("type_oid") ?? 0
            var type = types[typeOID] ?? PGType(oid: typeOID, name: "", category: .other)
            type.name = try row.text("type_name")
            let identity: PGColumnInfo.Identity = switch row.optional("identity") {
            case "a": .always
            case "d": .byDefault
            default: .none
            }
            var references: PGForeignKeyTarget?
            if let table = row.optional("references_relation"), let schema = row.optional("references_schema"),
               let column = row.optional("references_column") {
                references = PGForeignKeyTarget(table: PGRelationRef(database: database, schema: schema, name: table), columns: [column])
            }
            return PGColumnInfo(name: try row.text("name"), position: row.int("position") ?? 0, type: type, isNullable: !row.bool("not_null"),
                                defaultExpression: row.optional("default_expression"), identity: identity,
                                generatedExpression: row.optional("generated_expression"), collation: row.optional("collation"),
                                comment: row.optional("comment"), isPrimaryKey: row.bool("primary_key"), references: references)
        }
    }

    // MARK: Types

    static func types(oids: Set<UInt32>, database: String, session: any PostgresSession) async throws -> [UInt32: PGType] {
        try await resolvedTypes(oids, database: database, session: session)
    }

    /// Built-in types from PuggleDB's own table; the rest (user and extension types, and system types made when the
    /// cluster was set up) from the catalog in one query. OIDs the catalog doesn't have are left out.
    static func resolvedTypes(_ oids: Set<UInt32>, database: String, session: any PostgresSession) async throws -> [UInt32: PGType] {
        var types: [UInt32: PGType] = [:]
        var unknown: [UInt32] = []
        for oid in oids where oid != 0 {
            if let builtin = PGType.builtin(oid) { types[oid] = builtin } else { unknown.append(oid) }
        }
        guard !unknown.isEmpty else { return types }
        let list = "{" + unknown.sorted().map(String.init).joined(separator: ",") + "}"
        for row in try await session.query(PGCatalogSQL.types, parameters: [list], in: database).catalogRows {
            guard let oid = row.oid("oid") else { continue }
            types[oid] = type(row)
        }
        return types
    }

    /// A type from a row of `PGCatalogSQL.types`: a domain takes its base type's category, element and labels.
    static func type(_ row: PGCatalogRow) -> PGType {
        let oid = row.oid("oid") ?? 0
        let name = row.optional("name") ?? ""
        let baseOID = row.oid("base_oid") ?? oid
        if let builtin = PGType.builtin(baseOID) {
            return PGType(oid: oid, name: name, category: builtin.category, elementOID: builtin.elementOID)
        }
        let category = PGTypeCategory(typtype: row.optional("base_kind") ?? "", typcategory: row.optional("base_category") ?? "")
        let labels = category == .enumeration ? row.array("labels") : nil
        return PGType(oid: oid, name: name, category: category, elementOID: category == .array ? row.oid("element_oid") : nil, enumLabels: labels)
    }

    // MARK: Details

    static func details(of relationRef: PGRelationRef, session: any PostgresSession) async throws -> PGTableDetails {
        let database = relationRef.database
        let version = session.serverVersion.number
        guard let row = try await session.query(PGCatalogSQL.relation(version: version), parameters: [relationRef.qualifiedName],
                                                in: database).catalogRows.first else {
            throw PGError.missing("“\(relationRef.qualifiedName)”", code: "42P01")
        }
        let relation = try self.relation(row, database: database)
        let oid = String(relation.oid)
        async let columnRows = session.query(PGCatalogSQL.columns(filter: "a.attrelid = $1"), parameters: [oid], in: database)
        async let constraintRows = session.query(PGCatalogSQL.constraints, parameters: [oid], in: database)
        async let indexRows = session.query(PGCatalogSQL.indexes, parameters: [oid], in: database)
        async let triggerRows = session.query(PGCatalogSQL.triggers, parameters: [oid], in: database)
        async let referenceRows = session.query(PGCatalogSQL.referencedBy, parameters: [oid], in: database)
        let columns = try await columnInfos(columnRows.catalogRows, database: database, session: session)
        return PGTableDetails(relation: relation, columns: columns,
                              constraints: try await constraintRows.catalogRows.map { try constraint($0, database: database) },
                              indexes: try await indexRows.catalogRows.map(index),
                              triggers: try await triggerRows.catalogRows.map(trigger),
                              referencedBy: try await referenceRows.catalogRows.map { try reference($0, database: database) },
                              viewDefinition: row.optional("view_definition"), tableSize: row.int64("table_size"),
                              indexesSize: row.int64("indexes_size"))
    }

    static func constraint(_ row: PGCatalogRow, database: String) throws -> PGConstraint {
        let kind: PGConstraint.Kind = switch try row.text("kind") {
        case "p": .primaryKey
        case "f": .foreignKey
        case "u": .unique
        case "x": .exclusion
        case "n": .notNull
        default: .check
        }
        var foreignKey: PGForeignKeyTarget?
        if kind == .foreignKey, let table = row.optional("foreign_relation"), let schema = row.optional("foreign_schema") {
            foreignKey = PGForeignKeyTarget(table: PGRelationRef(database: database, schema: schema, name: table),
                                            columns: row.array("foreign_columns"))
        }
        return PGConstraint(name: try row.text("name"), kind: kind, columns: row.array("columns"), definition: try row.text("definition"),
                            foreignKey: foreignKey, onUpdate: kind == .foreignKey ? action(row.optional("on_update")) : nil,
                            onDelete: kind == .foreignKey ? action(row.optional("on_delete")) : nil, isDeferrable: row.bool("deferrable"),
                            isValidated: row.optional("validated") != "f", comment: row.optional("comment"))
    }

    /// `confupdtype`/`confdeltype`'s letter as an action.
    static func action(_ code: String?) -> PGConstraint.Action? {
        switch code {
        case "a": .noAction
        case "r": .restrict
        case "c": .cascade
        case "n": .setNull
        case "d": .setDefault
        default: nil
        }
    }

    static func index(_ row: PGCatalogRow) throws -> PGIndex {
        PGIndex(name: try row.text("name"), keys: row.array("keys"), method: row.optional("method") ?? "btree", isUnique: row.bool("is_unique"),
                isPrimary: row.bool("is_primary"), predicate: row.optional("predicate"), definition: row.optional("definition") ?? "",
                size: row.int64("size"), scans: row.int64("scans"), isValid: row.optional("is_valid") != "f", comment: row.optional("comment"),
                constraint: row.optional("constraint_name"))
    }

    static func trigger(_ row: PGCatalogRow) throws -> PGTrigger {
        let schema = row.optional("function_schema") ?? ""
        let name = try row.text("function_name")
        let function = schema.isEmpty || schema == "pg_catalog" ? PostgresSQL.quoteIdentifier(name)
            : PostgresSQL.quoteIdentifier(schema) + "." + PostgresSQL.quoteIdentifier(name)
        return PGTrigger(name: try row.text("name"), definition: try row.text("definition"), function: function,
                         isEnabled: row.optional("enabled") != "f", comment: row.optional("comment"))
    }

    static func reference(_ row: PGCatalogRow, database: String) throws -> PGConstraintReference {
        PGConstraintReference(table: PGRelationRef(database: database, schema: try row.text("schema"), name: try row.text("relation")),
                              constraint: try row.text("name"), columns: row.array("columns"), referencedColumns: row.array("referenced_columns"))
    }

    // MARK: Functions, user types, extensions

    static func functions(in schema: String, database: String, session: any PostgresSession) async throws -> [PGFunction] {
        try await session.query(PGCatalogSQL.functions, parameters: [schema], in: database).catalogRows.map { row in
            let kind: PGFunction.Kind = switch row.optional("kind") {
            case "p": .procedure
            case "a": .aggregate
            case "w": .window
            default: .function
            }
            return PGFunction(schema: schema, name: try row.text("name"), oid: row.oid("oid") ?? 0, kind: kind,
                              arguments: row.optional("arguments") ?? "", result: row.optional("result") ?? "",
                              language: row.optional("language") ?? "", comment: row.optional("comment"))
        }
    }

    static func types(in schema: String, database: String, session: any PostgresSession) async throws -> [PGUserType] {
        let sql = PGCatalogSQL.userTypes(version: session.serverVersion.number)
        return try await session.query(sql, parameters: [schema], in: database).catalogRows.map { row in
            let kind: PGUserType.Kind
            var details: [String] = []
            switch try row.text("kind") {
            case "e":
                kind = .enumeration
                details = row.array("labels")
            case "d":
                kind = .domain
                details.append(row.optional("base_type") ?? "")
                if let collation = row.optional("collation") { details.append("COLLATE " + PostgresSQL.quoteIdentifier(collation)) }
                if let defaultValue = row.optional("default_value") { details.append("DEFAULT " + defaultValue) }
                if row.bool("not_null") { details.append("NOT NULL") }
                for (name, definition) in zip(row.array("constraint_names"), row.array("constraint_definitions")) {
                    details.append("CONSTRAINT \(name) \(definition)")
                }
            case "c":
                kind = .composite
                details = row.array("attributes")
            case "r":
                kind = .range
                if let subtype = row.optional("subtype") { details.append("SUBTYPE = " + subtype) }
                if let multirange = row.optional("multirange") { details.append("MULTIRANGE_TYPE_NAME = " + multirange) }
            default:
                kind = .base
            }
            return PGUserType(schema: schema, name: try row.text("name"), oid: row.oid("oid") ?? 0, kind: kind, details: details,
                              comment: row.optional("comment"))
        }
    }

    static func extensions(in database: String, session: any PostgresSession) async throws -> [PGExtension] {
        try await session.query(PGCatalogSQL.extensions, in: database).catalogRows.map { row in
            PGExtension(name: try row.text("name"), version: row.optional("version") ?? "", schema: row.optional("schema") ?? "",
                        comment: row.optional("comment"))
        }
    }

    // MARK: Counting

    static func exactRowCount(of relation: PGRelationRef, session: any PostgresSession, timeout: Duration) async throws -> Int64 {
        let results = try await session.execute("SELECT pg_catalog.count(*) AS count FROM " + relation.qualifiedName, parameters: [],
                                                in: relation.database, options: PGExecuteOptions(timeout: timeout))
        guard let value = results.last?.catalogRows.first?.int64("count") else { throw DatabaseError.invalidReply(InvalidReplyError(field: "count")) }
        return value
    }
}
