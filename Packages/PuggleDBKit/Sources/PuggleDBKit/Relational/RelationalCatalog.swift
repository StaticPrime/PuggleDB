import Foundation

// MARK: Objects

/// A table, view or other object, by name: what tabs, drags and tasks refer to. Names are as the database stores them,
/// never quoted; the dialect quotes them (`RelationalSyntax.qualifiedName`). Two refs are one object only when their
/// database, schema and name are the same scalar by scalar, as PostgreSQL and MySQL compare names: Swift’s own `==`
/// takes canonically equivalent names (`é`, and `e` with U+0301) for one, which those servers keep apart.
public struct RelationalObjectRef: Hashable, Sendable, Codable {
    public var database: String
    /// The schema it’s in; empty for kinds without schemas (MySQL’s database is its schema).
    public var schema: String
    public var name: String

    public init(database: String, schema: String, name: String) {
        self.database = database
        self.schema = schema
        self.name = name
    }

    /// Whether the two are one object: database, schema and name each the same scalar by scalar.
    public static func == (lhs: RelationalObjectRef, rhs: RelationalObjectRef) -> Bool {
        ScalarName.same(lhs.name, rhs.name) && ScalarName.same(lhs.schema, rhs.schema) && ScalarName.same(lhs.database, rhs.database)
    }

    /// Hashes the three names’ scalars, as `==` compares them.
    public func hash(into hasher: inout Hasher) {
        ScalarName.hash(database, into: &hasher)
        ScalarName.hash(schema, into: &hasher)
        ScalarName.hash(name, into: &hasher)
    }

    /// "schema.name" (or the name alone without a schema), unquoted: for showing, never for SQL.
    public var displayName: String { schema.isEmpty ? name : schema + "." + name }
}

/// What kind of object a table-like object is. Variations a kind has more of (SQL Server’s temporal, ledger, graph or
/// memory-optimized tables) are `RelationalObjectTraits`, so this stays small.
public enum RelationalObjectKind: String, Hashable, Sendable, Codable, CaseIterable {
    case table
    /// PostgreSQL’s partitioned table, the parent of its partitions. SQL Server’s partitioned tables are tables with
    /// the `.partitioned` trait.
    case partitionedTable
    case view
    case materializedView
    /// A table another server holds, reached through a foreign data wrapper.
    case foreignTable
    /// A table over data outside the database (SQL Server’s PolyBase external tables).
    case externalTable
    case sequence
    /// Another name for an object, maybe on another server.
    case synonym

    /// What the explorer and menus call it: "Table", "Materialized View".
    public var displayName: String {
        switch self {
        case .table: "Table"
        case .partitionedTable: "Partitioned Table"
        case .view: "View"
        case .materializedView: "Materialized View"
        case .foreignTable: "Foreign Table"
        case .externalTable: "External Table"
        case .sequence: "Sequence"
        case .synonym: "Synonym"
        }
    }

    /// Whether its rows can be browsed in a table tab (a synonym’s are its target’s).
    public var hasRows: Bool { self != .sequence }
}

/// Variations on an object’s kind that change what PuggleDB shows and allows.
public struct RelationalObjectTraits: OptionSet, Hashable, Sendable, Codable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    /// The system’s own (`sys`, `pg_catalog`, `information_schema`), shown only when asked for.
    public static let system = RelationalObjectTraits(rawValue: 1 << 0)
    /// A system-versioned temporal table, with a history table.
    public static let temporal = RelationalObjectTraits(rawValue: 1 << 1)
    /// The history table of a temporal table: the server writes it.
    public static let historyTable = RelationalObjectTraits(rawValue: 1 << 2)
    /// A ledger table, whose rows can be verified.
    public static let ledger = RelationalObjectTraits(rawValue: 1 << 3)
    /// A graph’s node table.
    public static let graphNode = RelationalObjectTraits(rawValue: 1 << 4)
    /// A graph’s edge table.
    public static let graphEdge = RelationalObjectTraits(rawValue: 1 << 5)
    /// A memory-optimized table.
    public static let memoryOptimized = RelationalObjectTraits(rawValue: 1 << 6)
    /// A FileTable.
    public static let fileTable = RelationalObjectTraits(rawValue: 1 << 7)
    /// Data outside the database (`.externalTable` and `.foreignTable` objects have it too).
    public static let external = RelationalObjectTraits(rawValue: 1 << 8)
    /// Partitioned (`.partitionedTable` objects have it too).
    public static let partitioned = RelationalObjectTraits(rawValue: 1 << 9)
    /// A module whose definition is encrypted, so it can’t be shown or scripted.
    public static let encryptedModule = RelationalObjectTraits(rawValue: 1 << 10)
    /// A virtual table: its rows come from a module's code (SQLite's FTS5, R*Tree), which keeps them in shadow tables.
    public static let virtual = RelationalObjectTraits(rawValue: 1 << 11)
    /// A table a virtual table keeps its data in (SQLite's shadow tables): changed through the virtual table, never on its
    /// own.
    public static let shadow = RelationalObjectTraits(rawValue: 1 << 12)
}

/// A schema in a database.
public struct RelationalSchema: Hashable, Sendable, Identifiable, Codable {
    public var name: String
    public var owner: String
    public var comment: String?
    /// The system’s own (`sys`, `INFORMATION_SCHEMA`, `pg_catalog`…).
    public var isSystem: Bool

    public var id: String { name }

    public init(name: String, owner: String = "", comment: String? = nil, isSystem: Bool = false) {
        self.name = name
        self.owner = owner
        self.comment = comment
        self.isSystem = isSystem
    }
}

/// A table, view or other table-like object as a schema lists it.
public struct RelationalObject: Hashable, Sendable, Identifiable, Codable {
    public var ref: RelationalObjectRef
    public var kind: RelationalObjectKind
    public var traits: RelationalObjectTraits
    /// The kind’s own identity for it (an OID, an `object_id`), as text.
    public var objectID: String
    public var owner: String
    /// The server’s estimate of its rows; -1 when it has none.
    public var estimatedRows: Int64
    /// The table with its indexes, in bytes, when the user may read it.
    public var totalSize: Int64?
    public var comment: String?
    /// The table it’s a partition of (it’s listed under it), as a name to show.
    public var partitionOf: String?

    public var id: RelationalObjectRef { ref }

    public init(ref: RelationalObjectRef, kind: RelationalObjectKind, traits: RelationalObjectTraits = [], objectID: String = "", owner: String = "",
                estimatedRows: Int64 = -1, totalSize: Int64? = nil, comment: String? = nil, partitionOf: String? = nil) {
        self.ref = ref
        self.kind = kind
        self.traits = traits
        self.objectID = objectID
        self.owner = owner
        self.estimatedRows = estimatedRows
        self.totalSize = totalSize
        self.comment = comment
        self.partitionOf = partitionOf
    }
}

// MARK: Columns and constraints

/// Where a foreign key points.
public struct RelationalForeignKeyTarget: Hashable, Sendable, Codable {
    public var table: RelationalObjectRef
    public var columns: [String]

    public init(table: RelationalObjectRef, columns: [String]) {
        self.table = table
        self.columns = columns
    }
}

/// A column of a table or view, with everything the structure tab and row editing need.
public struct RelationalColumnInfo: Hashable, Sendable, Identifiable, Codable {
    /// Whether the server numbers the column’s values.
    public enum Identity: String, Hashable, Sendable, Codable {
        case none
        /// The server always picks the value: PostgreSQL’s GENERATED ALWAYS, and SQL Server’s IDENTITY (an explicit
        /// value needs OVERRIDING SYSTEM VALUE or IDENTITY_INSERT, and an identity column is never updated).
        case always
        /// The server picks a value only when none is given: PostgreSQL’s GENERATED BY DEFAULT.
        case byDefault
    }

    public var name: String
    /// Its position, from 1.
    public var position: Int
    public var type: RelationalColumnType
    public var isNullable: Bool
    /// The default’s expression (`now()`, `(getdate())`); nil without one.
    public var defaultExpression: String?
    /// The name of the default constraint that holds the default (SQL Server); nil when it has none or the kind doesn’t
    /// name defaults.
    public var defaultConstraintName: String?
    public var identity: Identity
    /// An identity column’s first value and step, as text ("1"); nil when it isn’t one or the kind doesn’t say.
    public var identitySeed: String?
    public var identityIncrement: String?
    /// A computed (generated) column’s expression; nil for a stored column.
    public var computedExpression: String?
    /// A computed column whose values are stored (SQL Server’s PERSISTED, PostgreSQL’s STORED).
    public var isPersisted: Bool
    /// A row version (`rowversion`, `timestamp`): the server writes it on every change.
    public var isRowVersion: Bool
    /// The server fills it in and never takes a value: a temporal table’s period columns, a ledger table’s columns.
    public var isGeneratedAlways: Bool
    /// Left out of `SELECT *` (a HIDDEN period column).
    public var isHidden: Bool
    /// Stored as a sparse column.
    public var isSparse: Bool
    public var collation: String?
    public var comment: String?
    /// Part of the primary key.
    public var isPrimaryKey: Bool
    /// The table it refers to through a single-column foreign key, if any.
    public var references: RelationalForeignKeyTarget?

    public var id: String { name }

    public init(name: String, position: Int, type: RelationalColumnType, isNullable: Bool = true, defaultExpression: String? = nil,
                defaultConstraintName: String? = nil, identity: Identity = .none, identitySeed: String? = nil, identityIncrement: String? = nil,
                computedExpression: String? = nil, isPersisted: Bool = false, isRowVersion: Bool = false, isGeneratedAlways: Bool = false,
                isHidden: Bool = false, isSparse: Bool = false, collation: String? = nil, comment: String? = nil, isPrimaryKey: Bool = false,
                references: RelationalForeignKeyTarget? = nil) {
        self.name = name
        self.position = position
        self.type = type
        self.isNullable = isNullable
        self.defaultExpression = defaultExpression
        self.defaultConstraintName = defaultConstraintName
        self.identity = identity
        self.identitySeed = identitySeed
        self.identityIncrement = identityIncrement
        self.computedExpression = computedExpression
        self.isPersisted = isPersisted
        self.isRowVersion = isRowVersion
        self.isGeneratedAlways = isGeneratedAlways
        self.isHidden = isHidden
        self.isSparse = isSparse
        self.collation = collation
        self.comment = comment
        self.isPrimaryKey = isPrimaryKey
        self.references = references
    }

    /// Whether edits may write it: not a computed, row-version or generated-always column, nor an `.always` identity
    /// (a new row that gives one a value needs IDENTITY_INSERT or OVERRIDING SYSTEM VALUE, which the row-change writer
    /// handles).
    public var isWritable: Bool {
        computedExpression == nil && !isRowVersion && !isGeneratedAlways && identity != .always
    }

    /// Whether an INSERT may leave it out: it has a default, the server fills it in, or it may be NULL.
    public var mayBeOmitted: Bool {
        defaultExpression != nil || identity != .none || computedExpression != nil || isRowVersion || isGeneratedAlways || isNullable
    }
}

/// A constraint on a table.
public struct RelationalConstraint: Hashable, Sendable, Identifiable, Codable {
    /// What a constraint enforces.
    public enum Kind: String, Hashable, Sendable, Codable, CaseIterable {
        case primaryKey, unique, foreignKey, check, exclusion, notNull
        /// A named default (SQL Server’s default constraints).
        case `default`
    }

    /// What a foreign key does when the row it points at changes or goes.
    public enum Action: String, Hashable, Sendable, Codable, CaseIterable {
        case noAction = "NO ACTION"
        case restrict = "RESTRICT"
        case cascade = "CASCADE"
        case setNull = "SET NULL"
        case setDefault = "SET DEFAULT"
    }

    public var name: String
    public var kind: Kind
    public var columns: [String]
    /// The constraint as the database writes it: "FOREIGN KEY (customer_id) REFERENCES customers(id)", a check’s or a
    /// default’s expression.
    public var definition: String
    public var foreignKey: RelationalForeignKeyTarget?
    public var onUpdate: Action?
    public var onDelete: Action?
    /// PostgreSQL’s DEFERRABLE.
    public var isDeferrable: Bool
    /// Checked on writes (SQL Server can disable foreign keys and checks).
    public var isEnabled: Bool
    /// Known to hold for every row: PostgreSQL’s validated constraint, SQL Server’s trusted one (WITH CHECK).
    public var isTrusted: Bool
    /// The index that enforces a primary key or unique constraint.
    public var index: String?
    public var comment: String?

    public var id: String { name }

    public init(name: String, kind: Kind, columns: [String], definition: String = "", foreignKey: RelationalForeignKeyTarget? = nil, onUpdate: Action? = nil,
                onDelete: Action? = nil, isDeferrable: Bool = false, isEnabled: Bool = true, isTrusted: Bool = true, index: String? = nil,
                comment: String? = nil) {
        self.name = name
        self.kind = kind
        self.columns = columns
        self.definition = definition
        self.foreignKey = foreignKey
        self.onUpdate = onUpdate
        self.onDelete = onDelete
        self.isDeferrable = isDeferrable
        self.isEnabled = isEnabled
        self.isTrusted = isTrusted
        self.index = index
        self.comment = comment
    }
}

/// One key of an index: a column, or an expression, in its order.
public struct RelationalIndexKey: Hashable, Sendable, Codable {
    /// A column’s name, or with `isExpression` the expression as written.
    public var column: String
    public var isDescending: Bool
    public var isExpression: Bool

    public init(column: String, isDescending: Bool = false, isExpression: Bool = false) {
        self.column = column
        self.isDescending = isDescending
        self.isExpression = isExpression
    }
}

/// An index on a table or view.
public struct RelationalIndex: Hashable, Sendable, Identifiable, Codable {
    public var name: String
    public var keys: [RelationalIndexKey]
    /// Columns carried at the leaf level without being keys (SQL Server’s and PostgreSQL’s INCLUDE).
    public var includedColumns: [String]
    /// How it’s built, in the kind’s words: "btree", "gin", "nonclustered", "clustered columnstore", "spatial".
    public var method: String
    public var isUnique: Bool
    public var isPrimary: Bool
    /// The table’s rows are stored in this index’s order (SQL Server).
    public var isClustered: Bool
    /// A filtered or partial index’s WHERE, without the word.
    public var predicate: String?
    /// The statement that creates it, as the database writes it; may be empty.
    public var definition: String
    /// Bytes on disk, when the user may read it.
    public var size: Int64?
    /// Reads that used it since the server’s statistics were reset.
    public var scans: Int64?
    /// False for an index that can’t be used: disabled (SQL Server), or a failed concurrent build (PostgreSQL).
    public var isValid: Bool
    public var comment: String?
    /// The primary key or unique constraint it enforces: it’s made and dropped with the constraint.
    public var constraint: String?

    public var id: String { name }

    public init(name: String, keys: [RelationalIndexKey], includedColumns: [String] = [], method: String = "", isUnique: Bool = false, isPrimary: Bool = false,
                isClustered: Bool = false, predicate: String? = nil, definition: String = "", size: Int64? = nil, scans: Int64? = nil, isValid: Bool = true,
                comment: String? = nil, constraint: String? = nil) {
        self.name = name
        self.keys = keys
        self.includedColumns = includedColumns
        self.method = method
        self.isUnique = isUnique
        self.isPrimary = isPrimary
        self.isClustered = isClustered
        self.predicate = predicate
        self.definition = definition
        self.size = size
        self.scans = scans
        self.isValid = isValid
        self.comment = comment
        self.constraint = constraint
    }
}

/// A trigger on a table or view.
public struct RelationalTrigger: Hashable, Sendable, Identifiable, Codable {
    public var name: String
    /// When it fires: "AFTER", "BEFORE", "INSTEAD OF".
    public var timing: String
    /// What it fires on: "INSERT", "UPDATE", "DELETE".
    public var events: [String]
    /// The statement that creates it, as the database writes it.
    public var definition: String
    /// The function it runs (PostgreSQL); nil when the trigger holds its own body.
    public var function: String?
    public var isEnabled: Bool
    public var comment: String?

    public var id: String { name }

    public init(name: String, timing: String = "", events: [String] = [], definition: String = "", function: String? = nil, isEnabled: Bool = true,
                comment: String? = nil) {
        self.name = name
        self.timing = timing
        self.events = events
        self.definition = definition
        self.function = function
        self.isEnabled = isEnabled
        self.comment = comment
    }
}

/// A foreign key in another table that points at this one.
public struct RelationalConstraintReference: Hashable, Sendable, Codable {
    public var table: RelationalObjectRef
    public var constraint: String
    public var columns: [String]
    public var referencedColumns: [String]

    public init(table: RelationalObjectRef, constraint: String, columns: [String], referencedColumns: [String]) {
        self.table = table
        self.constraint = constraint
        self.columns = columns
        self.referencedColumns = referencedColumns
    }
}

/// Everything about one table or view at once: what its structure tab and row editing need.
public struct RelationalTableDetails: Hashable, Sendable, Codable {
    public var object: RelationalObject
    public var columns: [RelationalColumnInfo]
    public var constraints: [RelationalConstraint]
    public var indexes: [RelationalIndex]
    public var triggers: [RelationalTrigger]
    /// Foreign keys in other tables that point at this one.
    public var referencedBy: [RelationalConstraintReference]
    /// A view’s definition.
    public var viewDefinition: String?
    /// A temporal table’s history table.
    public var historyTable: RelationalObjectRef?
    /// The table’s data and its indexes, in bytes, when the user may read them.
    public var tableSize: Int64?
    public var indexesSize: Int64?
    /// Facts the kind knows that the shared views list as they are, by title (“Filegroup”: “PRIMARY”).
    public var properties: [String: String]
    /// The name a kind's own row identifier is read by, for a table whose rows are found by it rather than by a key:
    /// SQLite's `rowid` (or `_rowid_`, `oid`) of a table without an INTEGER PRIMARY KEY. Nil for every other kind.
    public var rowIDName: String?
    /// The statement that creates the object, as the database keeps it (SQLite's CREATE TABLE as written); nil for kinds
    /// that don't keep one.
    public var definition: String?

    public init(object: RelationalObject, columns: [RelationalColumnInfo], constraints: [RelationalConstraint] = [], indexes: [RelationalIndex] = [],
                triggers: [RelationalTrigger] = [], referencedBy: [RelationalConstraintReference] = [], viewDefinition: String? = nil,
                historyTable: RelationalObjectRef? = nil, tableSize: Int64? = nil, indexesSize: Int64? = nil, properties: [String: String] = [:],
                rowIDName: String? = nil, definition: String? = nil) {
        self.object = object
        self.columns = columns
        self.constraints = constraints
        self.indexes = indexes
        self.triggers = triggers
        self.referencedBy = referencedBy
        self.viewDefinition = viewDefinition
        self.historyTable = historyTable
        self.tableSize = tableSize
        self.indexesSize = indexesSize
        self.properties = properties
        self.rowIDName = rowIDName
        self.definition = definition
    }

    /// The columns that identify a row for editing: the kind's own row identifier when it has one (`rowIDName`), else the
    /// primary key’s, else a unique, not-null key’s; empty when there’s none (rows can then be added, but not changed or
    /// deleted). Columns are told apart scalar by scalar: of two whose
    /// names differ only in how an accent is written, a key on the one that may be NULL doesn’t identify rows.
    public var rowIdentity: [String] {
        if let rowIDName { return [rowIDName] }
        if let primary = constraints.first(where: { $0.kind == .primaryKey }) { return primary.columns }
        let notNull = Set(columns.filter { !$0.isNullable }.map { ScalarName($0.name) })
        if let unique = constraints.first(where: { $0.kind == .unique && !$0.columns.isEmpty && $0.columns.allSatisfy { notNull.contains(ScalarName($0)) } }) {
            return unique.columns
        }
        // A unique index that isn’t a constraint identifies rows too (SQL Server often has these).
        let index = indexes.first { $0.isUnique && $0.isValid && $0.predicate == nil && !$0.keys.isEmpty
            && $0.keys.allSatisfy { !$0.isExpression && notNull.contains(ScalarName($0.column)) } }
        return index?.keys.map(\.column) ?? []
    }
}

// MARK: Routines and definitions

/// A function, procedure or aggregate.
public struct RelationalRoutine: Hashable, Sendable, Identifiable, Codable {
    /// What kind of routine it is.
    public enum Kind: String, Hashable, Sendable, Codable, CaseIterable {
        /// Returns a value.
        case function
        /// Returns a table (SQL Server’s inline and multi-statement table-valued functions, PostgreSQL’s RETURNS TABLE).
        case tableFunction
        case procedure
        case aggregate
        case window
    }

    public var database: String
    public var schema: String
    public var name: String
    /// The kind’s own identity for it (an OID, an `object_id`), as text.
    public var routineID: String
    public var kind: Kind
    /// The arguments as the database writes them: "customer_id integer, since date", "@id int, @since date = NULL".
    public var arguments: String
    /// What it returns: "integer", "TABLE(id integer, …)"; empty for procedures.
    public var result: String
    /// "SQL", "CLR", "plpgsql"…
    public var language: String
    public var comment: String?

    public var id: String { database + "\u{0}" + schema + "\u{0}" + name + "\u{0}" + routineID }

    /// Whether the two are one routine: its names and identity the same scalar by scalar (`ScalarName`: MySQL and
    /// PostgreSQL keep two names that differ only in how an accent is written apart), and the rest the same.
    public static func == (lhs: RelationalRoutine, rhs: RelationalRoutine) -> Bool {
        ScalarName.same(lhs.name, rhs.name) && ScalarName.same(lhs.schema, rhs.schema) && ScalarName.same(lhs.database, rhs.database)
            && ScalarName.same(lhs.routineID, rhs.routineID) && lhs.kind == rhs.kind && lhs.arguments == rhs.arguments && lhs.result == rhs.result
            && lhs.language == rhs.language && lhs.comment == rhs.comment
    }

    /// Hashes the names’ and identity’s scalars, as `==` compares them, and the rest.
    public func hash(into hasher: inout Hasher) {
        ScalarName.hash(database, into: &hasher)
        ScalarName.hash(schema, into: &hasher)
        ScalarName.hash(name, into: &hasher)
        ScalarName.hash(routineID, into: &hasher)
        hasher.combine(kind)
        hasher.combine(arguments)
        hasher.combine(result)
        hasher.combine(language)
        hasher.combine(comment)
    }

    public init(database: String, schema: String, name: String, routineID: String = "", kind: Kind = .function, arguments: String = "",
                result: String = "", language: String = "", comment: String? = nil) {
        self.database = database
        self.schema = schema
        self.name = name
        self.routineID = routineID
        self.kind = kind
        self.arguments = arguments
        self.result = result
        self.language = language
        self.comment = comment
    }

    /// "name(arguments)", as the explorer shows it.
    public var signature: String { name + "(" + arguments + ")" }
}

/// Anything whose definition can be written out as SQL, or acted on by name.
public enum RelationalDefinitionTarget: Hashable, Sendable, Codable {
    case object(RelationalObjectRef, RelationalObjectKind)
    case routine(RelationalRoutine)
    case schema(database: String, name: String)
    case index(RelationalObjectRef, String)
    case trigger(RelationalObjectRef, String)
    /// Any other kind of object, in the kind’s own words: a login, a job, a type, a user, a database ("login", "job",
    /// "type", "user", "database"…). `parent` is the table it belongs to, when it belongs to one.
    case other(kind: String, database: String?, schema: String?, name: String, parent: RelationalObjectRef?)

    /// Whether the two are one target: their names the same scalar by scalar (`ScalarName`: MySQL and PostgreSQL keep two
    /// names that differ only in how an accent is written apart).
    public static func == (lhs: RelationalDefinitionTarget, rhs: RelationalDefinitionTarget) -> Bool {
        func same(_ lhs: String?, _ rhs: String?) -> Bool {
            switch (lhs, rhs) {
            case let (lhs?, rhs?): ScalarName.same(lhs, rhs)
            case (nil, nil): true
            default: false
            }
        }
        switch (lhs, rhs) {
        case let (.object(one, oneKind), .object(other, otherKind)): return one == other && oneKind == otherKind
        case let (.routine(one), .routine(other)): return one == other
        case let (.schema(oneDatabase, one), .schema(otherDatabase, other)): return same(oneDatabase, otherDatabase) && same(one, other)
        case let (.index(oneTable, one), .index(otherTable, other)), let (.trigger(oneTable, one), .trigger(otherTable, other)):
            return oneTable == otherTable && same(one, other)
        case let (.other(oneKind, oneDatabase, oneSchema, one, oneParent), .other(otherKind, otherDatabase, otherSchema, other, otherParent)):
            return oneKind == otherKind && same(oneDatabase, otherDatabase) && same(oneSchema, otherSchema) && same(one, other) && oneParent == otherParent
        default:
            return false
        }
    }

    /// Hashes the case and its names’ scalars, as `==` compares them.
    public func hash(into hasher: inout Hasher) {
        func hash(_ text: String?) {
            hasher.combine(text == nil)
            if let text { ScalarName.hash(text, into: &hasher) }
        }
        switch self {
        case .object(let ref, let kind):
            hasher.combine(0)
            hasher.combine(ref)
            hasher.combine(kind)
        case .routine(let routine):
            hasher.combine(1)
            hasher.combine(routine)
        case .schema(let database, let name):
            hasher.combine(2)
            hash(database)
            hash(name)
        case .index(let table, let name), .trigger(let table, let name):
            hasher.combine(isTrigger ? 4 : 3)
            hasher.combine(table)
            hash(name)
        case .other(let kind, let database, let schema, let name, let parent):
            hasher.combine(5)
            hasher.combine(kind)
            hash(database)
            hash(schema)
            hash(name)
            hasher.combine(parent)
        }
    }

    private var isTrigger: Bool {
        if case .trigger = self { true } else { false }
    }

    /// Its name, unquoted.
    public var name: String {
        switch self {
        case .object(let ref, _): ref.name
        case .routine(let routine): routine.name
        case .schema(_, let name): name
        case .index(_, let name), .trigger(_, let name): name
        case .other(_, _, _, let name, _): name
        }
    }

    /// The database it’s in; nil for server-level objects (a login, a job).
    public var database: String? {
        switch self {
        case .object(let ref, _), .index(let ref, _), .trigger(let ref, _): ref.database
        case .routine(let routine): routine.database
        case .schema(let database, _): database
        case .other(_, let database, _, _, let parent): database ?? parent?.database
        }
    }
}

/// A folder the explorer shows under a schema, in order: "Tables", "Views", "Functions"…
public struct RelationalObjectFolder: Hashable, Sendable, Identifiable {
    public var id: String
    public var title: String
    /// An SF Symbol’s name.
    public var symbol: String
    /// The kinds of object it holds.
    public var kinds: [RelationalObjectKind]
    /// It holds routines rather than objects.
    public var holdsRoutines: Bool

    public init(id: String, title: String, symbol: String, kinds: [RelationalObjectKind] = [], holdsRoutines: Bool = false) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.kinds = kinds
        self.holdsRoutines = holdsRoutines
    }
}

/// Reads a kind’s catalog: what’s in a database, and each object’s structure and definition. Every call runs on the
/// session’s pooled connections.
public protocol RelationalCatalogReader: Sendable {
    /// What the explorer shows under a schema, in order.
    var folders: [RelationalObjectFolder] { get }

    /// Every schema in name order, the system’s included (`isSystem`).
    func schemas(in database: String, session: any RelationalSession) async throws -> [RelationalSchema]

    /// A schema’s tables, views and other table-like objects, in name order (partitions after their parents).
    func objects(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalObject]

    /// Every table-like object in the database, schema by schema, without sizes: for completions and choosers.
    func allObjects(in database: String, session: any RelationalSession) async throws -> [RelationalObject]

    /// An object’s columns in order. One that isn’t there throws the server’s error.
    func columns(of object: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalColumnInfo]

    /// The columns of every table and view in a schema at once, by object: for completions.
    func columnsByObject(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalObjectRef: [RelationalColumnInfo]]

    /// The object with its columns, constraints, indexes, triggers, the foreign keys that point at it, its view
    /// definition and sizes. One that isn’t there throws the server’s error.
    func details(of object: RelationalObjectRef, session: any RelationalSession) async throws -> RelationalTableDetails

    /// A schema’s functions, procedures and aggregates, by name.
    func routines(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalRoutine]

    /// The SQL that creates the target as it is now, ending with a newline.
    func definition(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> String

    /// The exact number of rows, within `timeout` (it’s cancelled then, and throws a timeout).
    func exactRowCount(of object: RelationalObjectRef, session: any RelationalSession, timeout: Duration) async throws -> Int64
}

// MARK: Completions

/// What completions know of a database: its schemas, objects, columns and routines, as far as they’ve been read.
public struct RelationalCompletionCatalog: Hashable, Sendable {
    /// The database the editor works in.
    public var database: String
    /// Every database on the server, for three-part names.
    public var databases: [String]
    public var schemas: [String]
    /// The schemas a bare name is looked up in, in order (PostgreSQL’s search path, SQL Server’s default schema).
    public var defaultSchemas: [String]
    public var objects: [RelationalObject]
    /// Columns of the objects read so far; an object without an entry hasn’t been read yet.
    public var columns: [RelationalObjectRef: [RelationalColumnInfo]]
    public var routines: [RelationalRoutine]

    public init(database: String = "", databases: [String] = [], schemas: [String] = [], defaultSchemas: [String] = [], objects: [RelationalObject] = [],
                columns: [RelationalObjectRef: [RelationalColumnInfo]] = [:], routines: [RelationalRoutine] = []) {
        self.database = database
        self.databases = databases
        self.schemas = schemas
        self.defaultSchemas = defaultSchemas
        self.objects = objects
        self.columns = columns
        self.routines = routines
    }
}
