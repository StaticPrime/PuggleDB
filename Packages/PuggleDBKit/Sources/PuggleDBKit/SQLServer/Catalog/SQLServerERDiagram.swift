import Foundation

/// What an entity-relationship diagram draws, read from the catalog: tables with their columns, and the foreign keys
/// between them with how many rows each end has. PuggleDB lays it out and keeps layouts itself; it never reads or
/// writes the diagrams other tools keep in `dbo.sysdiagrams`.
public struct SQLServerERDiagram: Hashable, Sendable {
    /// A column as a diagram shows it.
    public struct Column: Hashable, Sendable, Codable, Identifiable {
        /// The column’s name.
        public var name: String
        /// The type as it was declared (“nvarchar(40)”, “dbo.Phone”).
        public var typeName: String
        /// It may be NULL, is part of the primary key, of a foreign key, an identity, or computed: what its row in the
        /// drawing marks.
        public var isNullable: Bool
        public var isPrimaryKey: Bool
        public var isForeignKey: Bool
        public var isIdentity: Bool
        public var isComputed: Bool

        public var id: String { name }

        public init(name: String, typeName: String, isNullable: Bool = true, isPrimaryKey: Bool = false, isForeignKey: Bool = false, isIdentity: Bool = false,
                    isComputed: Bool = false) {
            self.name = name
            self.typeName = typeName
            self.isNullable = isNullable
            self.isPrimaryKey = isPrimaryKey
            self.isForeignKey = isForeignKey
            self.isIdentity = isIdentity
            self.isComputed = isComputed
        }
    }

    /// A table as a diagram shows it.
    public struct Table: Hashable, Sendable, Identifiable {
        /// The table, its traits (temporal, ledger, graph, memory-optimized…) and its columns in order.
        public var ref: RelationalObjectRef
        public var traits: RelationalObjectTraits
        public var columns: [Column]
        /// The server’s row estimate; -1 when it has none.
        public var estimatedRows: Int64
        /// Its description (MS_Description).
        public var comment: String?
        /// Brought in only because a table in the diagram’s scope has a foreign key to or from it.
        public var isNeighbor: Bool

        public var id: RelationalObjectRef { ref }

        public init(ref: RelationalObjectRef, traits: RelationalObjectTraits = [], columns: [Column] = [], estimatedRows: Int64 = -1, comment: String? = nil,
                    isNeighbor: Bool = false) {
            self.ref = ref
            self.traits = traits
            self.columns = columns
            self.estimatedRows = estimatedRows
            self.comment = comment
            self.isNeighbor = isNeighbor
        }
    }

    /// How many rows an end of a relationship has for one row at the other end.
    public enum Cardinality: String, Hashable, Sendable, Codable, CaseIterable {
        /// Exactly one: a referenced row a NOT NULL foreign key always has.
        case exactlyOne
        /// None or one: the referenced row of a nullable foreign key, or the referencing row of a one-to-one key.
        case zeroOrOne
        /// Any number.
        case many
    }

    /// A foreign key drawn as a line from the referencing table to the referenced one.
    public struct Relationship: Hashable, Sendable, Identifiable {
        /// The foreign key’s name.
        public var name: String
        /// The referencing table and its columns.
        public var from: RelationalObjectRef
        public var fromColumns: [String]
        /// The referenced table and its columns.
        public var to: RelationalObjectRef
        public var toColumns: [String]
        /// Rows at the referencing end per referenced row: many, or zero or one when the key’s columns are unique.
        public var fromCardinality: Cardinality
        /// Rows at the referenced end per referencing row: exactly one when the key’s columns are NOT NULL, else zero or
        /// one.
        public var toCardinality: Cardinality
        /// Checked on writes (drawn solid); a disabled key is drawn dotted.
        public var isEnforced: Bool
        /// Known to hold for every row (WITH CHECK).
        public var isTrusted: Bool
        /// What deleting or changing a referenced row does to the referencing ones.
        public var onDelete: RelationalConstraint.Action
        public var onUpdate: RelationalConstraint.Action

        public var id: String { from.schema + "\u{0}" + from.name + "\u{0}" + name }
        /// A table that points at itself.
        public var isSelfReference: Bool { from == to }

        public init(name: String, from: RelationalObjectRef, fromColumns: [String], to: RelationalObjectRef, toColumns: [String], fromCardinality: Cardinality = .many,
                    toCardinality: Cardinality = .exactlyOne, isEnforced: Bool = true, isTrusted: Bool = true, onDelete: RelationalConstraint.Action = .noAction,
                    onUpdate: RelationalConstraint.Action = .noAction) {
            self.name = name
            self.from = from
            self.fromColumns = fromColumns
            self.to = to
            self.toColumns = toColumns
            self.fromCardinality = fromCardinality
            self.toCardinality = toCardinality
            self.isEnforced = isEnforced
            self.isTrusted = isTrusted
            self.onDelete = onDelete
            self.onUpdate = onUpdate
        }
    }

    /// Which tables a diagram shows.
    public enum Scope: Hashable, Sendable {
        /// Every user table in the database.
        case database
        /// A schema’s tables.
        case schema(String)
        /// These tables, and with `includingNeighbors` the tables their foreign keys point to and from.
        case tables([RelationalObjectRef], includingNeighbors: Bool)
    }

    /// The database the diagram is of.
    public var database: String
    /// In schema and name order.
    public var tables: [Table]
    /// Foreign keys whose two ends are both in `tables`.
    public var relationships: [Relationship]

    public init(database: String, tables: [Table] = [], relationships: [Relationship] = []) {
        self.database = database
        self.tables = tables
        self.relationships = relationships
    }

    // MARK: Reading

    /// The user tables a scope picks, as a subquery of object ids. System tables, history tables (shown with their
    /// tables’ details instead), dropped ledger tables and external tables are left out.
    static func scopeIDs(_ scope: Scope, features: SQLServerCatalogFeatures) -> (sql: String, parameters: [RelationalParameter]) {
        var conditions = ["st.is_ms_shipped = 0", "st.is_external = 0", "ISNULL(st.temporal_type, 0) <> 1",
                          "NOT EXISTS (SELECT 1 FROM sys.extended_properties AS tp WHERE tp.class = 1 AND tp.major_id = st.object_id AND tp.minor_id = 0 AND tp.name = N'microsoft_database_tools_support')"]
        if features.ledger { conditions += ["ISNULL(st.ledger_type, 0) <> 1", "st.is_dropped_ledger_table = 0"] }
        var parameters: [RelationalParameter] = []
        switch scope {
        case .database:
            break
        case .schema(let schema):
            conditions.append("st.schema_id = SCHEMA_ID(@schema)")
            parameters.append(SQLServerCatalogText.name("@schema", schema))
        case .tables(let refs, _):
            let names = refs.enumerated().map { index, ref in
                parameters.append(SQLServerCatalogText.text("@t\(index)", SQLServerCatalogText.qualified(ref)))
                return "OBJECT_ID(@t\(index))"
            }
            conditions.append("st.object_id IN (" + (names.isEmpty ? "NULL" : names.joined(separator: ", ")) + ")")
        }
        let scoped = "SELECT st.object_id FROM sys.tables AS st WHERE " + conditions.joined(separator: " AND ")
        guard case .tables(_, true) = scope else { return (scoped, parameters) }
        let neighbors = """
            \(scoped)
            UNION SELECT fk.referenced_object_id FROM sys.foreign_keys AS fk WHERE fk.parent_object_id IN (\(scoped))
            UNION SELECT fk.parent_object_id FROM sys.foreign_keys AS fk WHERE fk.referenced_object_id IN (\(scoped))
            """
        return (neighbors, parameters)
    }

    static func sql(_ scope: Scope, features: SQLServerCatalogFeatures) -> (sql: String, parameters: [RelationalParameter]) {
        let (ids, parameters) = scopeIDs(scope, features: features)
        let (core, _) = scopeIDs(stripNeighbors(scope), features: features)
        let sql = """
            SELECT t.object_id, SCHEMA_NAME(t.schema_id) AS schema_name, t.name, t.is_memory_optimized, t.temporal_type, t.is_node, t.is_edge,
                   t.is_filetable, \(features.ledger ? "t.ledger_type" : "CAST(NULL AS tinyint) AS ledger_type"), CAST(ep.value AS nvarchar(max)) AS comment,
                   (SELECT SUM(p.rows) FROM sys.partitions AS p WHERE p.object_id = t.object_id AND p.index_id IN (0, 1)) AS row_count,
                   CAST(CASE WHEN t.object_id IN (\(core)) THEN 0 ELSE 1 END AS bit) AS is_neighbor
            FROM sys.tables AS t
            \(SQLServerCatalogSQL.description("ep", objectClass: 1, major: "t.object_id"))
            WHERE t.object_id IN (\(ids))
            ORDER BY SCHEMA_NAME(t.schema_id), t.name;
            SELECT c.object_id, c.column_id, c.name, \(SQLServerCatalogSQL.typeColumns(features: features)), c.is_nullable, c.is_identity, c.is_computed,
                   CAST(CASE WHEN EXISTS (SELECT 1 FROM sys.index_columns AS pic
                                          JOIN sys.indexes AS pix ON pix.object_id = pic.object_id AND pix.index_id = pic.index_id
                                          WHERE pix.is_primary_key = 1 AND pic.object_id = c.object_id AND pic.column_id = c.column_id AND pic.key_ordinal > 0)
                             THEN 1 ELSE 0 END AS bit) AS in_primary_key,
                   CAST(CASE WHEN EXISTS (SELECT 1 FROM sys.foreign_key_columns AS fkc WHERE fkc.parent_object_id = c.object_id AND fkc.parent_column_id = c.column_id)
                             THEN 1 ELSE 0 END AS bit) AS in_foreign_key
            FROM sys.columns AS c
            JOIN sys.types AS ut ON ut.user_type_id = c.user_type_id
            WHERE c.object_id IN (\(ids)) AND ISNULL(c.graph_type, 0) NOT IN (1, 3, 4, 6, 7)
            ORDER BY c.object_id, c.column_id;
            SELECT fk.object_id, fk.name, SCHEMA_NAME(pt.schema_id) AS from_schema, pt.name AS from_table, SCHEMA_NAME(rt.schema_id) AS to_schema,
                   rt.name AS to_table, fk.parent_object_id, fk.is_disabled, fk.is_not_trusted, fk.delete_referential_action_desc, fk.update_referential_action_desc
            FROM sys.foreign_keys AS fk
            JOIN sys.objects AS pt ON pt.object_id = fk.parent_object_id
            JOIN sys.objects AS rt ON rt.object_id = fk.referenced_object_id
            WHERE fk.parent_object_id IN (\(ids)) AND fk.referenced_object_id IN (\(ids))
            ORDER BY SCHEMA_NAME(pt.schema_id), pt.name, fk.name;
            SELECT fkc.constraint_object_id, fkc.constraint_column_id, pc.name AS from_column, pc.is_nullable AS from_nullable, rc.name AS to_column
            FROM sys.foreign_key_columns AS fkc
            JOIN sys.columns AS pc ON pc.object_id = fkc.parent_object_id AND pc.column_id = fkc.parent_column_id
            JOIN sys.columns AS rc ON rc.object_id = fkc.referenced_object_id AND rc.column_id = fkc.referenced_column_id
            WHERE fkc.parent_object_id IN (\(ids)) AND fkc.referenced_object_id IN (\(ids))
            ORDER BY fkc.constraint_object_id, fkc.constraint_column_id;
            SELECT i.object_id, i.index_id, c.name AS column_name
            FROM sys.indexes AS i
            JOIN sys.index_columns AS ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.key_ordinal > 0
            JOIN sys.columns AS c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
            WHERE i.is_unique = 1 AND i.has_filter = 0 AND i.is_disabled = 0 AND i.object_id IN (\(ids))
            ORDER BY i.object_id, i.index_id, ic.key_ordinal;
            """
        return (sql, parameters)
    }

    /// The scope without its neighbors: the tables it names.
    static func stripNeighbors(_ scope: Scope) -> Scope {
        if case .tables(let refs, true) = scope { return .tables(refs, includingNeighbors: false) }
        return scope
    }

    /// The diagram of a scope in a database: its tables and columns, and the foreign keys among them.
    public static func read(_ scope: Scope, in database: String, session: any RelationalSession) async throws -> SQLServerERDiagram {
        let features = await SQLServerCatalogFeatures.of(session, in: database)
        let (sql, parameters) = self.sql(scope, features: features)
        let results = try await session.execute(sql, parameters: parameters, in: database).filter(\.hasResultSet)
        guard results.count >= 5 else { throw DatabaseError.invalidReply(InvalidReplyError(field: "diagram")) }
        return try diagram(results, database: database)
    }

    static func diagram(_ results: [RelationalResult], database: String) throws -> SQLServerERDiagram {
        var columnsByTable: [String: [Column]] = [:]
        for row in results[1].catalogRows {
            guard let name = row.optional("name") else { continue }
            columnsByTable[row.optional("object_id") ?? "", default: []].append(Column(
                name: name, typeName: SQLServerCatalogReader.declaredType(row), isNullable: row.bool("is_nullable"), isPrimaryKey: row.bool("in_primary_key"),
                isForeignKey: row.bool("in_foreign_key"), isIdentity: row.bool("is_identity"), isComputed: row.bool("is_computed")))
        }
        let tables = try results[0].catalogRows.map { row in
            var traits: RelationalObjectTraits = []
            if row.int("temporal_type") == 2 { traits.insert(.temporal) }
            if let ledger = row.int("ledger_type"), ledger == 2 || ledger == 3 { traits.insert(.ledger) }
            if row.bool("is_node") { traits.insert(.graphNode) }
            if row.bool("is_edge") { traits.insert(.graphEdge) }
            if row.bool("is_memory_optimized") { traits.insert(.memoryOptimized) }
            if row.bool("is_filetable") { traits.insert(.fileTable) }
            return Table(ref: RelationalObjectRef(database: database, schema: try row.text("schema_name"), name: try row.text("name")), traits: traits,
                         columns: columnsByTable[row.optional("object_id") ?? ""] ?? [], estimatedRows: row.int64("row_count") ?? -1,
                         comment: row.optional("comment"), isNeighbor: row.bool("is_neighbor"))
        }
        var pairs: [String: [SQLServerCatalogRow]] = [:]
        for row in results[3].catalogRows { pairs[row.optional("constraint_object_id") ?? "", default: []].append(row) }
        var uniqueKeys: [String: [Set<String>]] = [:]
        var keyColumns: [String: [String]] = [:]
        for row in results[4].catalogRows {
            let key = (row.optional("object_id") ?? "") + "/" + (row.optional("index_id") ?? "")
            if let column = row.optional("column_name") { keyColumns[key, default: []].append(column) }
        }
        for (key, columns) in keyColumns {
            let table = String(key.prefix { $0 != "/" })
            uniqueKeys[table, default: []].append(Set(columns))
        }
        let relationships = try results[2].catalogRows.map { row in
            let columns = pairs[row.optional("object_id") ?? ""] ?? []
            let from = columns.compactMap { $0.optional("from_column") }
            let isUnique = (uniqueKeys[row.optional("parent_object_id") ?? ""] ?? []).contains(Set(from))
            let allNotNull = !columns.isEmpty && columns.allSatisfy { !$0.bool("from_nullable") }
            return Relationship(
                name: try row.text("name"), from: RelationalObjectRef(database: database, schema: try row.text("from_schema"), name: try row.text("from_table")),
                fromColumns: from, to: RelationalObjectRef(database: database, schema: try row.text("to_schema"), name: try row.text("to_table")),
                toColumns: columns.compactMap { $0.optional("to_column") }, fromCardinality: isUnique ? .zeroOrOne : .many,
                toCardinality: allNotNull ? .exactlyOne : .zeroOrOne, isEnforced: !row.bool("is_disabled"), isTrusted: !row.bool("is_not_trusted"),
                onDelete: SQLServerTableDetailsReader.action(row.optional("delete_referential_action_desc")),
                onUpdate: SQLServerTableDetailsReader.action(row.optional("update_referential_action_desc")))
        }
        return SQLServerERDiagram(database: database, tables: tables, relationships: relationships)
    }
}

/// A diagram another tool saved in the database (`dbo.sysdiagrams`), listed by name so people know it’s there.
/// PuggleDB doesn’t open or change these.
public struct SQLServerSavedDiagram: Hashable, Sendable, Codable, Identifiable {
    /// `dbo.sysdiagrams.diagram_id`.
    public var id: Int
    public var name: String
    /// The user it belongs to.
    public var owner: String
    /// The format version the other tool saved it in.
    public var version: Int?

    public init(id: Int, name: String, owner: String = "", version: Int? = nil) {
        self.id = id
        self.name = name
        self.owner = owner
        self.version = version
    }

    /// Only their owner and members of db_owner may see diagrams.
    static let listSQL = """
        IF OBJECT_ID(N'dbo.sysdiagrams', N'U') IS NOT NULL
            SELECT d.diagram_id, d.name, USER_NAME(d.principal_id) AS owner, d.version
            FROM dbo.sysdiagrams AS d
            WHERE d.principal_id = DATABASE_PRINCIPAL_ID() OR IS_MEMBER(N'db_owner') = 1
            ORDER BY d.name;
        ELSE
            SELECT CAST(NULL AS int) AS diagram_id, CAST(NULL AS sysname) AS name, CAST(NULL AS sysname) AS owner, CAST(NULL AS int) AS version WHERE 1 = 0;
        """

    /// The saved diagrams the user may see in a database; none when the database has no diagram table.
    public static func list(in database: String, session: any RelationalSession) async throws -> [SQLServerSavedDiagram] {
        try await session.query(listSQL, in: database).catalogRows.compactMap { row in
            guard let id = row.int("diagram_id"), let name = row.optional("name") else { return nil }
            return SQLServerSavedDiagram(id: id, name: name, owner: row.optional("owner") ?? "", version: row.int("version"))
        }
    }
}
