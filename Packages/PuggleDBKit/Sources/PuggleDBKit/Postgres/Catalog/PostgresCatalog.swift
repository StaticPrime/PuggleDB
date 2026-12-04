import Foundation

/// A schema in a database.
public struct PGSchema: Hashable, Sendable, Identifiable {
    public var name: String
    public var owner: String
    public var comment: String?
    /// `pg_catalog`, `information_schema`, `pg_toast` and the like.
    public var isSystem: Bool

    /// The name by its scalars: of two whose names differ only in how an accent is written, each is a row of its own.
    public var id: ScalarName { ScalarName(name) }

    public init(name: String, owner: String = "", comment: String? = nil, isSystem: Bool = false) {
        self.name = name
        self.owner = owner
        self.comment = comment
        self.isSystem = isSystem
    }
}

/// What kind of relation (`pg_class.relkind`).
public enum PGRelationKind: String, Hashable, Sendable, Codable, CaseIterable {
    case table
    case partitionedTable
    case view
    case materializedView
    case foreignTable
    case sequence

    /// What the tree and menus call it: "Table", "Materialized View".
    public var displayName: String {
        switch self {
        case .table: "Table"
        case .partitionedTable: "Partitioned Table"
        case .view: "View"
        case .materializedView: "Materialized View"
        case .foreignTable: "Foreign Table"
        case .sequence: "Sequence"
        }
    }

    /// Whether its rows can be browsed in a table tab.
    public var hasRows: Bool { self != .sequence }
}

/// A table, view, materialized view, foreign table or sequence, by name: what tabs, drags and tasks refer to. Two are
/// the same when their names are, scalar by scalar, as PostgreSQL compares them: `é` and `e` with U+0301 are two tables.
public struct PGRelationRef: Hashable, Sendable, Codable, CustomStringConvertible {
    public var database: String
    public var schema: String
    public var name: String

    public init(database: String, schema: String, name: String) {
        self.database = database
        self.schema = schema
        self.name = name
    }

    /// Whether the two name one relation, scalar by scalar.
    public static func == (lhs: PGRelationRef, rhs: PGRelationRef) -> Bool {
        ScalarName.same(lhs.database, rhs.database) && ScalarName.same(lhs.schema, rhs.schema) && ScalarName.same(lhs.name, rhs.name)
    }

    /// Hashes the names' scalars, as `==` compares them.
    public func hash(into hasher: inout Hasher) {
        ScalarName.hash(database, into: &hasher)
        ScalarName.hash(schema, into: &hasher)
        ScalarName.hash(name, into: &hasher)
    }

    /// `schema.name`, each quoted when it needs it: `public.orders`, `"Sales"."Order Lines"`.
    public var qualifiedName: String { PostgresSQL.quoteIdentifier(schema) + "." + PostgresSQL.quoteIdentifier(name) }

    public var description: String { qualifiedName }
}

/// A relation as a schema lists it.
public struct PGRelation: Hashable, Sendable, Identifiable {
    public var ref: PGRelationRef
    public var kind: PGRelationKind
    public var oid: UInt32
    public var owner: String
    /// `pg_class.reltuples`: the planner's estimate, -1 when never analyzed.
    public var estimatedRows: Int64
    /// Table, indexes and TOAST, in bytes (`pg_total_relation_size`).
    public var totalSize: Int64?
    public var comment: String?
    /// The table it's a partition of (it's shown under it): the parent's name, or `schema.name` when the parent is in
    /// another schema.
    public var partitionOf: String?

    public var id: PGRelationRef { ref }

    public init(ref: PGRelationRef, kind: PGRelationKind, oid: UInt32 = 0, owner: String = "", estimatedRows: Int64 = -1,
                totalSize: Int64? = nil, comment: String? = nil, partitionOf: String? = nil) {
        self.ref = ref
        self.kind = kind
        self.oid = oid
        self.owner = owner
        self.estimatedRows = estimatedRows
        self.totalSize = totalSize
        self.comment = comment
        self.partitionOf = partitionOf
    }
}

/// A column of a table or view.
public struct PGColumnInfo: Hashable, Sendable, Identifiable {
    public enum Identity: String, Hashable, Sendable { case none, always, byDefault }

    public var name: String
    /// 1-based position (`attnum`).
    public var position: Int
    public var type: PGType
    public var isNullable: Bool
    /// The default's expression (`nextval('orders_id_seq'::regclass)`, `now()`), nil without one.
    public var defaultExpression: String?
    public var identity: Identity
    /// A generated column's expression (`GENERATED ALWAYS AS (…) STORED`).
    public var generatedExpression: String?
    public var collation: String?
    public var comment: String?
    /// Part of the primary key.
    public var isPrimaryKey: Bool
    /// The table it refers to through a single-column foreign key, if any.
    public var references: PGForeignKeyTarget?

    /// The name by its scalars: of two whose names differ only in how an accent is written, each is a row of its own.
    public var id: ScalarName { ScalarName(name) }

    public init(name: String, position: Int, type: PGType, isNullable: Bool = true, defaultExpression: String? = nil, identity: Identity = .none,
                generatedExpression: String? = nil, collation: String? = nil, comment: String? = nil, isPrimaryKey: Bool = false,
                references: PGForeignKeyTarget? = nil) {
        self.name = name
        self.position = position
        self.type = type
        self.isNullable = isNullable
        self.defaultExpression = defaultExpression
        self.identity = identity
        self.generatedExpression = generatedExpression
        self.collation = collation
        self.comment = comment
        self.isPrimaryKey = isPrimaryKey
        self.references = references
    }

    /// Whether an INSERT may leave it out (it has a default, is an identity or generated, or may be NULL).
    public var mayBeOmitted: Bool { defaultExpression != nil || identity != .none || generatedExpression != nil || isNullable }
}

/// Where a foreign key points.
public struct PGForeignKeyTarget: Hashable, Sendable {
    public var table: PGRelationRef
    public var columns: [String]

    public init(table: PGRelationRef, columns: [String]) {
        self.table = table
        self.columns = columns
    }
}

/// A constraint on a table.
public struct PGConstraint: Hashable, Sendable, Identifiable {
    public enum Kind: String, Hashable, Sendable { case primaryKey, foreignKey, unique, check, exclusion, notNull }
    public enum Action: String, Hashable, Sendable { case noAction = "NO ACTION", restrict = "RESTRICT", cascade = "CASCADE", setNull = "SET NULL", setDefault = "SET DEFAULT" }

    public var name: String
    public var kind: Kind
    public var columns: [String]
    /// `pg_get_constraintdef`: "FOREIGN KEY (customer_id) REFERENCES customers(id) ON DELETE CASCADE".
    public var definition: String
    public var foreignKey: PGForeignKeyTarget?
    public var onUpdate: Action?
    public var onDelete: Action?
    public var isDeferrable: Bool
    public var isValidated: Bool
    public var comment: String?

    /// The name by its scalars: of two whose names differ only in how an accent is written, each is a row of its own.
    public var id: ScalarName { ScalarName(name) }

    public init(name: String, kind: Kind, columns: [String], definition: String, foreignKey: PGForeignKeyTarget? = nil, onUpdate: Action? = nil,
                onDelete: Action? = nil, isDeferrable: Bool = false, isValidated: Bool = true, comment: String? = nil) {
        self.name = name
        self.kind = kind
        self.columns = columns
        self.definition = definition
        self.foreignKey = foreignKey
        self.onUpdate = onUpdate
        self.onDelete = onDelete
        self.isDeferrable = isDeferrable
        self.isValidated = isValidated
        self.comment = comment
    }
}

/// An index on a table or materialized view.
public struct PGIndex: Hashable, Sendable, Identifiable {
    public var name: String
    /// Column names, or the expression for expression keys.
    public var keys: [String]
    /// "btree", "hash", "gin", "gist", "brin", "spgist".
    public var method: String
    public var isUnique: Bool
    public var isPrimary: Bool
    /// A partial index's WHERE.
    public var predicate: String?
    /// `pg_get_indexdef`: the CREATE INDEX statement.
    public var definition: String
    public var size: Int64?
    /// Index scans since the statistics were reset (`pg_stat_user_indexes.idx_scan`).
    public var scans: Int64?
    /// False while a CREATE INDEX CONCURRENTLY is unfinished or failed.
    public var isValid: Bool
    public var comment: String?
    /// The primary key, unique or exclusion constraint the index enforces: it's made and dropped with the constraint.
    public var constraint: String?

    /// The name by its scalars: of two whose names differ only in how an accent is written, each is a row of its own.
    public var id: ScalarName { ScalarName(name) }

    public init(name: String, keys: [String], method: String = "btree", isUnique: Bool = false, isPrimary: Bool = false, predicate: String? = nil,
                definition: String = "", size: Int64? = nil, scans: Int64? = nil, isValid: Bool = true, comment: String? = nil,
                constraint: String? = nil) {
        self.name = name
        self.keys = keys
        self.method = method
        self.isUnique = isUnique
        self.isPrimary = isPrimary
        self.predicate = predicate
        self.definition = definition
        self.size = size
        self.scans = scans
        self.isValid = isValid
        self.comment = comment
        self.constraint = constraint
    }
}

/// A trigger on a table.
public struct PGTrigger: Hashable, Sendable, Identifiable {
    public var name: String
    /// `pg_get_triggerdef`: the CREATE TRIGGER statement.
    public var definition: String
    /// The function it runs, schema-qualified unless it's in `pg_catalog`: `public.set_updated_at`.
    public var function: String
    public var isEnabled: Bool
    public var comment: String?

    /// The name by its scalars: of two whose names differ only in how an accent is written, each is a row of its own.
    public var id: ScalarName { ScalarName(name) }

    public init(name: String, definition: String, function: String, isEnabled: Bool = true, comment: String? = nil) {
        self.name = name
        self.definition = definition
        self.function = function
        self.isEnabled = isEnabled
        self.comment = comment
    }
}

/// Everything about one table (or view, or materialized view) at once: its structure tab and editing need it.
public struct PGTableDetails: Hashable, Sendable {
    public var relation: PGRelation
    public var columns: [PGColumnInfo]
    public var constraints: [PGConstraint]
    public var indexes: [PGIndex]
    public var triggers: [PGTrigger]
    /// Tables that point at this one through foreign keys (for "Referenced By").
    public var referencedBy: [PGConstraintReference]
    /// For views and materialized views: `pg_get_viewdef`.
    public var viewDefinition: String?
    /// Exact row count only when asked; the estimate is `relation.estimatedRows`.
    public var tableSize: Int64?
    public var indexesSize: Int64?

    public init(relation: PGRelation, columns: [PGColumnInfo], constraints: [PGConstraint] = [], indexes: [PGIndex] = [], triggers: [PGTrigger] = [],
                referencedBy: [PGConstraintReference] = [], viewDefinition: String? = nil, tableSize: Int64? = nil, indexesSize: Int64? = nil) {
        self.relation = relation
        self.columns = columns
        self.constraints = constraints
        self.indexes = indexes
        self.triggers = triggers
        self.referencedBy = referencedBy
        self.viewDefinition = viewDefinition
        self.tableSize = tableSize
        self.indexesSize = indexesSize
    }

    /// The columns that identify a row for editing: the primary key's, else a unique, not-null key's; empty when
    /// there's none (then rows can't be edited, only added). Columns are told apart by their names' scalars: a column
    /// that can be NULL isn't taken for another whose name differs only in how an accent is written.
    public var rowIdentity: [String] {
        if let primary = constraints.first(where: { $0.kind == .primaryKey }) { return primary.columns }
        let notNull = Set(columns.filter { !$0.isNullable }.map { ScalarName($0.name) })
        return constraints.first { $0.kind == .unique && $0.columns.allSatisfy { notNull.contains(ScalarName($0)) } }?.columns ?? []
    }
}

/// A foreign key in another table that points here.
public struct PGConstraintReference: Hashable, Sendable {
    public var table: PGRelationRef
    public var constraint: String
    public var columns: [String]
    public var referencedColumns: [String]

    public init(table: PGRelationRef, constraint: String, columns: [String], referencedColumns: [String]) {
        self.table = table
        self.constraint = constraint
        self.columns = columns
        self.referencedColumns = referencedColumns
    }
}

/// A function, procedure or aggregate.
public struct PGFunction: Hashable, Sendable, Identifiable {
    public enum Kind: String, Hashable, Sendable { case function, procedure, aggregate, window }

    public var schema: String
    public var name: String
    public var oid: UInt32
    public var kind: Kind
    /// `pg_get_function_identity_arguments`: "customer_id integer, since date".
    public var arguments: String
    /// "integer", "SETOF orders", "TABLE(id integer, …)", "trigger"; empty for procedures.
    public var result: String
    public var language: String
    public var comment: String?

    public var id: UInt32 { oid }

    public init(schema: String, name: String, oid: UInt32, kind: Kind, arguments: String, result: String, language: String, comment: String? = nil) {
        self.schema = schema
        self.name = name
        self.oid = oid
        self.kind = kind
        self.arguments = arguments
        self.result = result
        self.language = language
        self.comment = comment
    }

    /// "name(arguments)" as the tree shows it.
    public var signature: String { name + "(" + arguments + ")" }
}

/// A user-defined type: enum, domain, composite or range.
public struct PGUserType: Hashable, Sendable, Identifiable {
    public enum Kind: String, Hashable, Sendable { case enumeration, domain, composite, range, base }

    public var schema: String
    public var name: String
    public var oid: UInt32
    public var kind: Kind
    /// Enum labels, a domain's base type and constraints, a composite's attributes, as text lines.
    public var details: [String]
    public var comment: String?

    public var id: UInt32 { oid }

    public init(schema: String, name: String, oid: UInt32, kind: Kind, details: [String] = [], comment: String? = nil) {
        self.schema = schema
        self.name = name
        self.oid = oid
        self.kind = kind
        self.details = details
        self.comment = comment
    }
}

/// An installed extension.
public struct PGExtension: Hashable, Sendable, Identifiable {
    public var name: String
    public var version: String
    public var schema: String
    public var comment: String?

    /// The name by its scalars: of two whose names differ only in how an accent is written, each is a row of its own.
    public var id: ScalarName { ScalarName(name) }

    public init(name: String, version: String, schema: String, comment: String? = nil) {
        self.name = name
        self.version = version
        self.schema = schema
        self.comment = comment
    }
}

/// Anything the tree shows whose definition can be written out as SQL.
public enum PGObjectRef: Hashable, Sendable {
    case database(String)
    case schema(database: String, name: String)
    case relation(PGRelationRef)
    case function(database: String, oid: UInt32)
    case type(database: String, oid: UInt32)
    case index(PGRelationRef, name: String)
    case trigger(PGRelationRef, name: String)
    case constraint(PGRelationRef, name: String)
    case role(String)
    case extensionNamed(database: String, name: String)

    /// Whether the two name one object, scalar by scalar: two names that differ only in how an accent is written are two
    /// to PostgreSQL.
    public static func == (lhs: PGObjectRef, rhs: PGObjectRef) -> Bool {
        let same = ScalarName.same
        return switch (lhs, rhs) {
        case (.database(let a), .database(let b)), (.role(let a), .role(let b)): same(a, b)
        case (.schema(let a, let x), .schema(let b, let y)), (.extensionNamed(let a, let x), .extensionNamed(let b, let y)): same(a, b) && same(x, y)
        case (.relation(let a), .relation(let b)): a == b
        case (.function(let a, let x), .function(let b, let y)), (.type(let a, let x), .type(let b, let y)): same(a, b) && x == y
        case (.index(let a, let x), .index(let b, let y)), (.trigger(let a, let x), .trigger(let b, let y)),
             (.constraint(let a, let x), .constraint(let b, let y)):
            a == b && same(x, y)
        default: false
        }
    }

    /// Hashes the kind and the names' scalars, as `==` compares them.
    public func hash(into hasher: inout Hasher) {
        switch self {
        case .database(let name): hasher.combine(0); ScalarName.hash(name, into: &hasher)
        case .schema(let database, let name): hasher.combine(1); ScalarName.hash(database, into: &hasher); ScalarName.hash(name, into: &hasher)
        case .relation(let relation): hasher.combine(2); hasher.combine(relation)
        case .function(let database, let oid): hasher.combine(3); ScalarName.hash(database, into: &hasher); hasher.combine(oid)
        case .type(let database, let oid): hasher.combine(4); ScalarName.hash(database, into: &hasher); hasher.combine(oid)
        case .index(let relation, let name): hasher.combine(5); hasher.combine(relation); ScalarName.hash(name, into: &hasher)
        case .trigger(let relation, let name): hasher.combine(6); hasher.combine(relation); ScalarName.hash(name, into: &hasher)
        case .constraint(let relation, let name): hasher.combine(7); hasher.combine(relation); ScalarName.hash(name, into: &hasher)
        case .role(let name): hasher.combine(8); ScalarName.hash(name, into: &hasher)
        case .extensionNamed(let database, let name): hasher.combine(9); ScalarName.hash(database, into: &hasher); ScalarName.hash(name, into: &hasher)
        }
    }
}

/// Reads the catalog: what's in a database, and each object's structure and definition. Every call runs on the
/// session's pooled connections, and works on PostgreSQL 12 and later.
public enum PostgresCatalog {
    /// Every schema in name order, the system's included (`isSystem`).
    public static func schemas(in database: String, session: any PostgresSession) async throws -> [PGSchema] {
        try await PGCatalogReader.schemas(in: database, session: session)
    }

    /// A schema's tables, views, materialized views, foreign tables and sequences, in name order (partitions after
    /// their parents, with `partitionOf` set).
    public static func relations(in schema: String, database: String, session: any PostgresSession) async throws -> [PGRelation] {
        try await PGCatalogReader.relations(in: schema, database: database, session: session)
    }

    /// Every relation in the database's schemas, at once (for completions and the Open Table chooser), by schema and
    /// then as `relations(in:)` orders them. Without sizes (they'd cost a look at every relation's files) and without
    /// temporary tables.
    public static func allRelations(in database: String, session: any PostgresSession) async throws -> [PGRelation] {
        try await PGCatalogReader.allRelations(in: database, session: session)
    }

    /// A table's, view's, materialized view's or foreign table's columns in order. A relation that isn't there throws
    /// the server's "does not exist" (42P01).
    public static func columns(of relation: PGRelationRef, session: any PostgresSession) async throws -> [PGColumnInfo] {
        try await PGCatalogReader.columns(of: relation, session: session)
    }

    /// Columns of every table and view in `schema` at once, keyed by relation name, scalar by scalar (completions): two
    /// tables whose names differ only in how an accent is written each keep their own.
    public static func columnsByRelation(in schema: String, database: String, session: any PostgresSession) async throws -> [ScalarName: [PGColumnInfo]] {
        try await PGCatalogReader.columnsByRelation(in: schema, database: database, session: session)
    }

    /// The relation with its columns, constraints (primary key, unique, foreign keys, checks, exclusions; NOT NULL
    /// ones on PostgreSQL 18), indexes, triggers, the foreign keys pointing at it, its view definition and sizes. A
    /// relation that isn't there throws the server's "does not exist" (42P01).
    public static func details(of relation: PGRelationRef, session: any PostgresSession) async throws -> PGTableDetails {
        try await PGCatalogReader.details(of: relation, session: session)
    }

    /// A schema's functions, procedures, aggregates and window functions, by name and then arguments. An extension's
    /// own functions are left out (the extension stands for them), and so are those a range type makes for itself.
    public static func functions(in schema: String, database: String, session: any PostgresSession) async throws -> [PGFunction] {
        try await PGCatalogReader.functions(in: schema, database: database, session: session)
    }

    /// A schema's enums, domains, composite types, ranges and base types in name order, with their details. Arrays,
    /// tables' row types, the multiranges ranges come with, and an extension's own types are left out.
    public static func types(in schema: String, database: String, session: any PostgresSession) async throws -> [PGUserType] {
        try await PGCatalogReader.types(in: schema, database: database, session: session)
    }

    /// The installed extensions in name order (`plpgsql` among them).
    public static func extensions(in database: String, session: any PostgresSession) async throws -> [PGExtension] {
        try await PGCatalogReader.extensions(in: database, session: session)
    }

    /// The types of these OIDs (result columns' types): names from `format_type`, categories, enum labels, array
    /// elements; a domain has its base type's category. Built-in types need no query; user types are looked up in
    /// `database`, and an OID it doesn't have is left out.
    public static func types(oids: Set<UInt32>, database: String, session: any PostgresSession) async throws -> [UInt32: PGType] {
        try await PGCatalogReader.types(oids: oids, database: database, session: session)
    }

    /// The exact number of rows (`count(*)`), within `timeout` (the server cancels it then: `PGError` 57014).
    public static func exactRowCount(of relation: PGRelationRef, session: any PostgresSession, timeout: Duration) async throws -> Int64 {
        try await PGCatalogReader.exactRowCount(of: relation, session: session, timeout: timeout)
    }
}

/// SQL that creates objects: what the DDL tab shows and dumps write.
public enum PostgresDDL {
    /// The statement(s) that create `object` as it is now: a table with its columns, constraints, indexes, triggers,
    /// comments and owner; a view (`CREATE OR REPLACE VIEW`), a function (`pg_get_functiondef`), a type, a sequence,
    /// a schema, a role, an index. Ends with a newline.
    ///
    /// Every name is schema-qualified, so the script runs the same whatever the search path. A table's serial
    /// columns bring their sequences (created first, `OWNED BY` after), and row security, policies and its replica
    /// identity come along; a partitioned table's partitions are objects of their own (`PARTITION OF … FOR VALUES`),
    /// and its indexes are written to reach them. An identity column's sequence reads as the `ALTER TABLE … ADD
    /// GENERATED` that makes it. Roles never carry passwords; a database is made from `template0` with its encoding
    /// and locale. Throws `PGError` when the object isn't there.
    public static func definition(of object: PGObjectRef, session: any PostgresSession) async throws -> String {
        try await PGDDLWriter.definition(of: object, session: session)
    }
}
