import Foundation

// PostgreSQL’s catalog and result types as the shared relational layer’s, and back, so PostgreSQL’s code can hand its
// rows, columns and tables to the shared views and read what they give back.

// MARK: Categories

extension RelationalValueCategory {
    /// PostgreSQL’s category as the shared one: they have the same names. A `timestamp with time zone` stays a
    /// `.timestamp`, as PostgreSQL files it.
    public init(_ category: PGTypeCategory) {
        self = RelationalValueCategory(rawValue: category.rawValue) ?? .other
    }
}

extension PGTypeCategory {
    /// The shared category as PostgreSQL’s: the same name, `.timestamp` for `.timestampWithTimeZone`, and `.other` for
    /// the categories PostgreSQL doesn’t have (spatial, hierarchy, vector).
    public init(_ category: RelationalValueCategory) {
        if category == .timestampWithTimeZone {
            self = .timestamp
        } else {
            self = PGTypeCategory(rawValue: category.rawValue) ?? .other
        }
    }
}

// MARK: Types

extension PGType {
    /// The type as the shared layer describes it. Its `nativeID` is the OID (`"23"`), and for an array the element’s
    /// OID after a slash (`"1007/23"`), so `PGType(relational:)` gives the same type back.
    public var relational: RelationalColumnType {
        RelationalColumnType(name: name, category: RelationalValueCategory(category), enumLabels: enumLabels,
                             elementName: elementOID.flatMap { PGType.builtin($0)?.name }, nativeID: Self.nativeID(oid: oid, elementOID: elementOID))
    }

    /// A type the shared layer describes, as PostgreSQL’s: its OIDs read from `nativeID` (0 when it isn’t one of
    /// PostgreSQL’s), its name, category and enum labels as they are.
    public init(relational type: RelationalColumnType) {
        let oids = Self.oids(in: type.nativeID)
        self.init(oid: oids.oid, name: type.name, category: PGTypeCategory(type.category), elementOID: oids.element, enumLabels: type.enumLabels)
    }

    /// `nativeID` for a type: its OID, and an array’s element OID after a slash.
    static func nativeID(oid: UInt32, elementOID: UInt32?) -> String {
        elementOID.map { "\(oid)/\($0)" } ?? "\(oid)"
    }

    /// The OIDs `nativeID` holds; 0 and nil for text that doesn’t hold them.
    static func oids(in nativeID: String) -> (oid: UInt32, element: UInt32?) {
        let parts = nativeID.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        let oid = parts.first.flatMap { UInt32($0) } ?? 0
        let element = parts.count > 1 ? UInt32(parts[1]) : nil
        return (oid, element)
    }
}

// MARK: Result columns

extension PGColumn {
    /// The column as the shared layer describes it: its name, and its type by name, OID and the built-in type’s
    /// category (`.other` for a type only the catalog knows; the caller has the catalog’s type when it read one). The
    /// table it comes from (`tableOID`, `columnNumber`) isn’t carried, and the type’s modifier is in its name
    /// (“numeric(10,2)”).
    public var relational: RelationalColumn {
        let builtin = PGType.builtin(typeOID)
        let type = RelationalColumnType(name: typeName, category: RelationalValueCategory(builtin?.category ?? .other), enumLabels: builtin?.enumLabels,
                                        elementName: builtin?.elementOID.flatMap { PGType.builtin($0)?.name },
                                        nativeID: PGType.nativeID(oid: typeOID, elementOID: builtin?.elementOID))
        return RelationalColumn(name: name, type: type)
    }

    /// A result column the shared layer describes, as PostgreSQL’s: its name, its type’s OID (from `nativeID`) and
    /// name.
    public init(relational column: RelationalColumn) {
        self.init(name: column.name, typeOID: PGType.oids(in: column.type.nativeID).oid, typeName: column.type.name)
    }
}

// MARK: Objects

extension PGRelationRef {
    /// The relation as the shared layer refers to it: the same database, schema and name.
    public var relational: RelationalObjectRef {
        RelationalObjectRef(database: database, schema: schema, name: name)
    }

    /// An object the shared layer refers to, as a PostgreSQL relation.
    public init(relational object: RelationalObjectRef) {
        self.init(database: object.database, schema: object.schema, name: object.name)
    }
}

extension PGRelationKind {
    /// The kind as the shared layer names it.
    public var relational: RelationalObjectKind {
        switch self {
        case .table: .table
        case .partitionedTable: .partitionedTable
        case .view: .view
        case .materializedView: .materializedView
        case .foreignTable: .foreignTable
        case .sequence: .sequence
        }
    }

    /// The shared kind as PostgreSQL’s: an external table is a foreign table, and a synonym (which PostgreSQL doesn’t
    /// have) a view.
    public init(_ kind: RelationalObjectKind) {
        switch kind {
        case .table: self = .table
        case .partitionedTable: self = .partitionedTable
        case .view, .synonym: self = .view
        case .materializedView: self = .materializedView
        case .foreignTable, .externalTable: self = .foreignTable
        case .sequence: self = .sequence
        }
    }
}

extension PGRelation {
    /// The relation as the shared layer lists it; its OID is the `objectID`.
    public var relational: RelationalObject {
        RelationalObject(ref: ref.relational, kind: kind.relational, objectID: oid == 0 ? "" : String(oid), owner: owner, estimatedRows: estimatedRows,
                         totalSize: totalSize, comment: comment, partitionOf: partitionOf)
    }

    /// An object the shared layer lists, as a PostgreSQL relation.
    public init(relational object: RelationalObject) {
        self.init(ref: PGRelationRef(relational: object.ref), kind: PGRelationKind(object.kind), oid: UInt32(object.objectID) ?? 0, owner: object.owner,
                  estimatedRows: object.estimatedRows, totalSize: object.totalSize, comment: object.comment, partitionOf: object.partitionOf)
    }
}

extension PGForeignKeyTarget {
    /// Where the foreign key points, as the shared layer says it.
    public var relational: RelationalForeignKeyTarget {
        RelationalForeignKeyTarget(table: table.relational, columns: columns)
    }

    /// A foreign key target the shared layer describes, as PostgreSQL’s.
    public init(relational target: RelationalForeignKeyTarget) {
        self.init(table: PGRelationRef(relational: target.table), columns: target.columns)
    }
}

// MARK: Columns, constraints and details

extension PGColumnInfo.Identity {
    /// The identity as the shared layer says it.
    public var relational: RelationalColumnInfo.Identity {
        switch self {
        case .none: .none
        case .always: .always
        case .byDefault: .byDefault
        }
    }

    /// A shared identity as PostgreSQL’s.
    public init(_ identity: RelationalColumnInfo.Identity) {
        switch identity {
        case .none: self = .none
        case .always: self = .always
        case .byDefault: self = .byDefault
        }
    }
}

extension PGColumnInfo {
    /// The column as the shared layer describes it: a generated column’s expression is its computed expression, which
    /// PostgreSQL always stores.
    public var relational: RelationalColumnInfo {
        RelationalColumnInfo(name: name, position: position, type: type.relational, isNullable: isNullable, defaultExpression: defaultExpression,
                             identity: identity.relational, computedExpression: generatedExpression, isPersisted: generatedExpression != nil,
                             collation: collation, comment: comment, isPrimaryKey: isPrimaryKey, references: references?.relational)
    }

    /// A column the shared layer describes, as PostgreSQL’s.
    public init(relational column: RelationalColumnInfo) {
        self.init(name: column.name, position: column.position, type: PGType(relational: column.type), isNullable: column.isNullable,
                  defaultExpression: column.defaultExpression, identity: PGColumnInfo.Identity(column.identity),
                  generatedExpression: column.computedExpression, collation: column.collation, comment: column.comment,
                  isPrimaryKey: column.isPrimaryKey, references: column.references.map(PGForeignKeyTarget.init(relational:)))
    }
}

extension PGConstraint {
    /// The constraint as the shared layer describes it; a validated constraint is a trusted one.
    public var relational: RelationalConstraint {
        let kind: RelationalConstraint.Kind = switch self.kind {
        case .primaryKey: .primaryKey
        case .foreignKey: .foreignKey
        case .unique: .unique
        case .check: .check
        case .exclusion: .exclusion
        case .notNull: .notNull
        }
        return RelationalConstraint(name: name, kind: kind, columns: columns, definition: definition, foreignKey: foreignKey?.relational,
                                    onUpdate: onUpdate.flatMap { RelationalConstraint.Action(rawValue: $0.rawValue) },
                                    onDelete: onDelete.flatMap { RelationalConstraint.Action(rawValue: $0.rawValue) }, isDeferrable: isDeferrable,
                                    isTrusted: isValidated, comment: comment)
    }

    /// A constraint the shared layer describes, as PostgreSQL’s; nil for a named default, which PostgreSQL keeps on
    /// the column instead.
    public init?(relational constraint: RelationalConstraint) {
        let kind: PGConstraint.Kind
        switch constraint.kind {
        case .primaryKey: kind = .primaryKey
        case .foreignKey: kind = .foreignKey
        case .unique: kind = .unique
        case .check: kind = .check
        case .exclusion: kind = .exclusion
        case .notNull: kind = .notNull
        case .default: return nil
        }
        self.init(name: constraint.name, kind: kind, columns: constraint.columns, definition: constraint.definition,
                  foreignKey: constraint.foreignKey.map(PGForeignKeyTarget.init(relational:)),
                  onUpdate: constraint.onUpdate.flatMap { PGConstraint.Action(rawValue: $0.rawValue) },
                  onDelete: constraint.onDelete.flatMap { PGConstraint.Action(rawValue: $0.rawValue) }, isDeferrable: constraint.isDeferrable,
                  isValidated: constraint.isTrusted, comment: constraint.comment)
    }
}

extension PGIndex {
    /// The index as the shared layer describes it: its keys are columns, or expressions when they aren’t plain names.
    public var relational: RelationalIndex {
        RelationalIndex(name: name, keys: keys.map { RelationalIndexKey(column: $0, isExpression: !PostgresSQL.isPlainIdentifier($0)) }, method: method,
                        isUnique: isUnique, isPrimary: isPrimary, predicate: predicate, definition: definition, size: size, scans: scans, isValid: isValid,
                        comment: comment, constraint: constraint)
    }
}

extension PGTrigger {
    /// The trigger as the shared layer describes it.
    public var relational: RelationalTrigger {
        RelationalTrigger(name: name, definition: definition, function: function, isEnabled: isEnabled, comment: comment)
    }
}

extension PGConstraintReference {
    /// The reference as the shared layer describes it.
    public var relational: RelationalConstraintReference {
        RelationalConstraintReference(table: table.relational, constraint: constraint, columns: columns, referencedColumns: referencedColumns)
    }
}

extension PGTableDetails {
    /// The table’s details as the shared layer describes them.
    public var relational: RelationalTableDetails {
        RelationalTableDetails(object: relation.relational, columns: columns.map(\.relational), constraints: constraints.map(\.relational),
                               indexes: indexes.map(\.relational), triggers: triggers.map(\.relational), referencedBy: referencedBy.map(\.relational),
                               viewDefinition: viewDefinition, tableSize: tableSize, indexesSize: indexesSize)
    }

    /// Details the shared layer describes, as PostgreSQL’s: what row changes need (the relation, its columns and
    /// constraints, the views’ definitions and sizes). Indexes, triggers and references aren’t carried back.
    public init(relational details: RelationalTableDetails) {
        self.init(relation: PGRelation(relational: details.object), columns: details.columns.map(PGColumnInfo.init(relational:)),
                  constraints: details.constraints.compactMap(PGConstraint.init(relational:)), viewDefinition: details.viewDefinition,
                  tableSize: details.tableSize, indexesSize: details.indexesSize)
    }
}

// MARK: Routines and completions

extension PGFunction {
    /// The function as the shared layer describes it; its OID is the `routineID`.
    public func relational(in database: String) -> RelationalRoutine {
        let kind: RelationalRoutine.Kind = switch self.kind {
        case .function: result.uppercased().hasPrefix("TABLE(") || result.uppercased().hasPrefix("SETOF ") ? .tableFunction : .function
        case .procedure: .procedure
        case .aggregate: .aggregate
        case .window: .window
        }
        return RelationalRoutine(database: database, schema: schema, name: name, routineID: String(oid), kind: kind, arguments: arguments, result: result,
                                 language: language, comment: comment)
    }

    /// A routine the shared layer describes, as PostgreSQL’s.
    public init(relational routine: RelationalRoutine) {
        let kind: PGFunction.Kind = switch routine.kind {
        case .function, .tableFunction: .function
        case .procedure: .procedure
        case .aggregate: .aggregate
        case .window: .window
        }
        self.init(schema: routine.schema, name: routine.name, oid: UInt32(routine.routineID) ?? 0, kind: kind, arguments: routine.arguments,
                  result: routine.result, language: routine.language, comment: routine.comment)
    }
}

extension PostgresSQL.CompletionCatalog {
    /// What the shared layer knows of a database, as PostgreSQL’s completions read it: the default schemas are the
    /// search path.
    public init(relational catalog: RelationalCompletionCatalog) {
        var columns: [PGRelationRef: [PGColumnInfo]] = [:]
        for (object, list) in catalog.columns { columns[PGRelationRef(relational: object)] = list.map(PGColumnInfo.init(relational:)) }
        self.init(schemas: catalog.schemas, searchPath: catalog.defaultSchemas, relations: catalog.objects.map(PGRelation.init(relational:)),
                  columns: columns, functions: catalog.routines.map(PGFunction.init(relational:)))
    }
}
