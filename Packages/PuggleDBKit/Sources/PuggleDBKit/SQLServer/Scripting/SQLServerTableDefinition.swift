import Foundation

/// A schema-qualified name, unquoted.
struct SQLServerQualifiedName: Hashable, Sendable {
    var schema: String
    var name: String

    /// `[schema].[name]`.
    var sql: String { SQLServerScriptText.qualified(schema, name) }
    /// "schema.name", for notes.
    var display: String { SQLServerScriptText.display(schema, name) }
}

/// Everything scripting reads about a table, a view’s table-like parts or a table type: columns with every property,
/// keys and indexes of every kind, foreign keys, checks, triggers, statistics, extended properties, permissions,
/// partitions and the table’s own options.
struct SQLServerTableDefinition: Sendable {
    /// Which object the definition is of: the batch finds its `object_id` differently for each.
    enum Source: Sendable {
        case table, view, tableType
        /// A table or a view, whichever the name is: for an index, statistics or constraint whose parent’s kind isn’t
        /// known.
        case tableOrView
    }

    // MARK: Parts

    /// A column, as `sys.columns` and its companions describe it.
    struct Column: Hashable, Sendable {
        var id: Int
        var name: String
        /// The type’s name in `sys.types`: a system type ("nvarchar", "sysname"), or a user-defined one.
        var typeName: String
        var typeSchema: String
        /// The system type the column’s type is built on (an alias type’s base, `nvarchar` for `sysname`); nil for CLR
        /// types.
        var systemTypeName: String?
        var isUserDefinedType: Bool
        var isAssemblyType: Bool
        var maxLength: Int
        var precision: Int
        var scale: Int
        var collation: String?
        var isNullable: Bool
        var isIdentity: Bool
        var isComputed: Bool
        var isRowGuidCol: Bool
        var isFileStream: Bool
        var isSparse: Bool
        var isColumnSet: Bool
        var xmlCollection: SQLServerQualifiedName?
        var isXMLDocument: Bool
        var identitySeed: String?
        var identityIncrement: String?
        var identityNotForReplication: Bool
        var computedDefinition: String?
        var isPersisted: Bool
        var defaultName: String?
        var defaultDefinition: String?
        var defaultIsSystemNamed: Bool
        /// The default constraint’s own object ID, which its extended properties hang on.
        var defaultObjectID: Int?
        var maskingFunction: String?
        /// `sys.columns.generated_always_type`: 1 and 2 a period’s start and end, 5 to 8 a ledger’s transaction and
        /// sequence columns; 0 for none.
        var generatedAlwaysType: Int
        var isHidden: Bool
        /// `sys.columns.graph_type`: nil or 0 for a column people declare; the rest are a graph table’s own.
        var graphType: Int
        var encryptionKey: String?
        var encryptionType: String?
        var encryptionAlgorithm: String?
        /// A rule or default object bound to the column (`sp_bindrule`, `sp_bindefault`).
        var boundRule: SQLServerQualifiedName?
        var boundDefault: SQLServerQualifiedName?
        var isDroppedLedgerColumn: Bool
        var vectorDimensions: Int?
        var vectorBaseType: String?

        /// The type as T-SQL writes it.
        var sqlType: String {
            SQLServerScriptText.typeName(typeName, schema: typeSchema, isUserDefined: isUserDefinedType, maxLength: maxLength, precision: precision,
                                         scale: scale, xmlCollection: xmlCollection.map { (schema: $0.schema, name: $0.name, isDocument: isXMLDocument) },
                                         vector: vectorDimensions.map { (dimensions: $0, baseType: vectorBaseType) })
        }

        /// A `rowversion` (`timestamp`) column, which the server writes.
        var isRowVersion: Bool { !isUserDefinedType && (typeName == "timestamp" || typeName == "rowversion") }
        /// A column a graph table keeps for itself; scripts leave them out (the server makes them).
        var isGraphColumn: Bool { graphType != 0 }
        /// A graph table’s pseudo-column people see: `$node_id`, `$from_id` or `$to_id`.
        var isGraphPseudoColumn: Bool { graphType == 2 || graphType == 5 || graphType == 8 }
        /// Spatial, `hierarchyid` and CLR types: their rows are scripted as their bytes, which keep everything.
        var isCLRType: Bool { isAssemblyType }
        /// Whether a collation may be written for the type.
        var takesCollation: Bool {
            guard !isUserDefinedType, collation != nil else { return false }
            return ["char", "varchar", "nchar", "nvarchar", "text", "ntext", "sysname"].contains(typeName.lowercased())
        }
    }

    /// An index, with what it enforces and how it’s stored.
    struct Index: Hashable, Sendable {
        var id: Int
        var name: String
        /// `sys.indexes.type`: 1 clustered, 2 nonclustered, 3 XML, 4 spatial, 5 clustered columnstore, 6 nonclustered
        /// columnstore, 7 nonclustered hash; others (vector, JSON) by `typeDescription`.
        var type: Int
        var typeDescription: String
        var isUnique: Bool
        var isPrimaryKey: Bool
        var isUniqueConstraint: Bool
        var isSystemNamed: Bool
        /// A primary key or unique constraint’s own object ID, which its extended properties hang on.
        var constraintObjectID: Int?
        var ignoreDuplicateKeys: Bool
        var fillFactor: Int
        var isPadded: Bool
        var allowsRowLocks: Bool
        var allowsPageLocks: Bool
        var filter: String?
        var compressionDelay: Int?
        var isDisabled: Bool
        var dataSpace: String?
        var dataSpaceType: String?
        var noRecompute: Bool
        var isIncremental: Bool
        var optimizeForSequentialKey: Bool
        var bucketCount: Int?
        /// XML indexes: 0 primary, 1 secondary, 2 selective, 3 secondary selective.
        var xmlIndexType: Int?
        var secondaryXMLType: String?
        var primaryXMLIndex: String?
        var tessellation: String?
        var boundingBox: [String]
        var gridLevels: [String]
        var cellsPerObject: Int?
        var columns: [IndexColumn] = []

        /// A primary key or unique constraint’s index, made and dropped with the constraint.
        var isConstraint: Bool { isPrimaryKey || isUniqueConstraint }
        var isClustered: Bool { type == 1 || type == 5 }
        var isColumnstore: Bool { type == 5 || type == 6 }
        var isHash: Bool { type == 7 }
        var isXML: Bool { type == 3 }
        var isSpatial: Bool { type == 4 }
        /// Key columns in key order.
        var keys: [IndexColumn] { columns.filter { $0.keyOrdinal > 0 }.sorted { $0.keyOrdinal < $1.keyOrdinal } }
        /// INCLUDE columns, in their order.
        var included: [IndexColumn] { columns.filter { $0.isIncluded && $0.keyOrdinal == 0 } }
        /// The column a partitioned index is partitioned on.
        var partitionColumn: String? { columns.first { $0.partitionOrdinal == 1 }?.name }
    }

    /// One column of an index.
    struct IndexColumn: Hashable, Sendable {
        var name: String
        var keyOrdinal: Int
        var isDescending: Bool
        var isIncluded: Bool
        var partitionOrdinal: Int
        var columnstoreOrder: Int
    }

    /// A foreign key of this table.
    struct ForeignKey: Hashable, Sendable {
        var objectID: Int
        var name: String
        var isSystemNamed: Bool
        var isDisabled: Bool
        var isNotTrusted: Bool
        var isNotForReplication: Bool
        /// `sys.foreign_keys` actions: 0 no action, 1 cascade, 2 set null, 3 set default.
        var deleteAction: Int
        var updateAction: Int
        var referenced: SQLServerQualifiedName
        var columns: [String] = []
        var referencedColumns: [String] = []
    }

    /// A check constraint.
    struct Check: Hashable, Sendable {
        var objectID: Int
        var name: String
        var definition: String
        var isDisabled: Bool
        var isNotTrusted: Bool
        var isNotForReplication: Bool
        var isSystemNamed: Bool
    }

    /// A trigger on the table or view.
    struct Trigger: Hashable, Sendable {
        var objectID: Int
        var name: String
        var isDisabled: Bool
        var isInsteadOf: Bool
        /// The module’s text; nil when it’s encrypted or a CLR trigger.
        var definition: String?
        var usesAnsiNulls: Bool
        var usesQuotedIdentifier: Bool
        /// A CLR trigger’s method: assembly, class and method.
        var assembly: String?
        var assemblyClass: String?
        var assemblyMethod: String?
        var events: [TriggerEvent] = []
    }

    /// An event a trigger fires on, and whether it’s set to fire first or last for it.
    struct TriggerEvent: Hashable, Sendable {
        var type: String
        var isFirst: Bool
        var isLast: Bool
    }

    /// Statistics made by hand (not an index’s, not auto-created).
    struct Statistic: Hashable, Sendable {
        var id: Int
        var name: String
        var noRecompute: Bool
        var filter: String?
        var isIncremental: Bool
        var autoDrop: Bool
        var columns: [String] = []
    }

    /// An extended property on the table or one of its parts.
    struct ExtendedProperty: Hashable, Sendable {
        /// `sys.extended_properties.class`: 1 an object or column, 7 an index.
        var classCode: Int
        var majorID: Int
        var minorID: Int
        var name: String
        var value: String?
    }

    /// A permission granted or denied on the table or one of its columns.
    struct Permission: Hashable, Sendable {
        /// G (grant), W (grant with grant option) or D (deny).
        var state: String
        var permission: String
        var column: String?
        var grantee: String
    }

    /// One partition’s compression.
    struct Partition: Hashable, Sendable {
        var indexID: Int
        var number: Int
        var compression: String
        var xmlCompression: String?
    }

    /// An edge table’s connection constraint.
    struct EdgeConstraint: Hashable, Sendable {
        /// One `node TO node` pair the edges may connect.
        struct Clause: Hashable, Sendable {
            var from: SQLServerQualifiedName
            var to: SQLServerQualifiedName
        }

        var name: String
        var deleteAction: Int
        var clauses: [Clause] = []
    }

    /// An external table’s source and format.
    struct External: Hashable, Sendable {
        var dataSource: String
        var location: String?
        var fileFormat: String?
        var rejectType: String?
        var rejectValue: String?
        var rejectSampleValue: String?
        var distribution: String?
        var remoteSchema: String?
        var remoteObject: String?
        var shardingColumn: String?
    }

    // MARK: The table

    var source: Source
    var objectID: Int
    var schema: String
    var name: String
    var usesAnsiNulls = true
    var quotedIdentifier = true
    var lockEscalation = "TABLE"
    var isMemoryOptimized = false
    var durability = "SCHEMA_AND_DATA"
    /// `sys.tables.temporal_type`: 0 none, 1 a history table, 2 system-versioned.
    var temporalType = 0
    var history: SQLServerQualifiedName?
    var historyRetention: Int?
    var historyRetentionUnit: String?
    var isNode = false
    var isEdge = false
    var isExternal = false
    var isFileTable = false
    /// `sys.tables.ledger_type`: 0 none, 1 a ledger’s history table, 2 updatable, 3 append-only.
    var ledgerType = 0
    var isDroppedLedgerTable = false
    var ledgerView: SQLServerQualifiedName?
    /// The ledger view’s column names by `ledger_view_column_type` (1 transaction ID, 2 sequence number, 3 operation
    /// type, 4 its description).
    var ledgerViewColumns: [Int: String] = [:]
    var dataSpace: String?
    var dataSpaceType: String?
    var lobSpace: String?
    var filestreamSpace: String?
    var periodStart: String?
    var periodEnd: String?
    var owner: String?
    var databaseCollation: String?
    var defaultFilegroup: String?
    var changeTracking = false
    var trackColumnsUpdated = false
    /// The last identity value the table handed out (`IDENT_CURRENT`), when it has an identity column.
    var identityCurrent: String?
    var isTrackedByCDC = false
    var fileTableDirectory: String?
    var fileTableCollation: String?
    var columns: [Column] = []
    var indexes: [Index] = []
    var foreignKeys: [ForeignKey] = []
    var checks: [Check] = []
    var triggers: [Trigger] = []
    var statistics: [Statistic] = []
    var properties: [ExtendedProperty] = []
    var permissions: [Permission] = []
    var partitions: [Partition] = []
    var edgeConstraints: [EdgeConstraint] = []
    var external: External?
    /// Vector and JSON indexes’ rows from their own catalog views, by index ID, as the server names their columns.
    var vectorIndexes: [Int: SQLServerScriptRow] = [:]
    var jsonIndexes: [Int: SQLServerScriptRow] = [:]
    var jsonIndexPaths: [Int: [String]] = [:]

    /// A partitioned heap’s partition column (a heap has no index row to hang it on).
    var heapPartitionColumn: String?
    /// The external table’s catalog row, read once the columns are.
    private var externalRow: SQLServerScriptRow?

    var qualifiedName: SQLServerQualifiedName { SQLServerQualifiedName(schema: schema, name: name) }

    /// The heap’s or clustered index’s row (index 0 or 1).
    var clusteredIndex: Index? { indexes.first { $0.isClustered } }
    var primaryKey: Index? { indexes.first { $0.isPrimaryKey } }
    /// Columns the CREATE statement declares: a graph table’s own columns and dropped ledger columns are left out.
    var declaredColumns: [Column] { columns.filter { !$0.isGraphColumn && !$0.isDroppedLedgerColumn } }
    var isSystemVersioned: Bool { temporalType == 2 }
    var isHistoryTable: Bool { temporalType == 1 || ledgerType == 1 }
    var isLedger: Bool { ledgerType == 2 || ledgerType == 3 }
}

// MARK: Reading

extension SQLServerTableDefinition {
    /// What to read beyond the columns.
    struct Parts: OptionSet, Sendable {
        let rawValue: Int
        static let header = Parts(rawValue: 1 << 0)
        static let indexes = Parts(rawValue: 1 << 1)
        static let constraints = Parts(rawValue: 1 << 2)
        static let triggers = Parts(rawValue: 1 << 3)
        static let statistics = Parts(rawValue: 1 << 4)
        static let properties = Parts(rawValue: 1 << 5)
        static let permissions = Parts(rawValue: 1 << 6)
        static let all: Parts = [.header, .indexes, .constraints, .triggers, .statistics, .properties, .permissions]
    }

    /// The batch’s first statement: `@id` set to the object’s ID (NULL when it isn’t there).
    static func prologue(_ source: Source, schema: String, name: String) -> String {
        let schemaLiteral = SQLServerScriptText.literal(schema)
        let nameLiteral = SQLServerScriptText.literal(name)
        switch source {
        case .table:
            return "DECLARE @id int = (SELECT o.object_id FROM sys.objects AS o WHERE o.schema_id = SCHEMA_ID(\(schemaLiteral)) AND o.name = \(nameLiteral) AND o.type = 'U');"
        case .view:
            return "DECLARE @id int = (SELECT o.object_id FROM sys.objects AS o WHERE o.schema_id = SCHEMA_ID(\(schemaLiteral)) AND o.name = \(nameLiteral) AND o.type = 'V');"
        case .tableType:
            return "DECLARE @id int = (SELECT tt.type_table_object_id FROM sys.table_types AS tt WHERE tt.schema_id = SCHEMA_ID(\(schemaLiteral)) AND tt.name = \(nameLiteral));"
        case .tableOrView:
            return "DECLARE @id int = (SELECT o.object_id FROM sys.objects AS o WHERE o.schema_id = SCHEMA_ID(\(schemaLiteral)) AND o.name = \(nameLiteral) AND o.type IN ('U', 'V'));"
        }
    }

    /// The batch’s SELECTs, by name, for the parts asked for and the columns the server has.
    static func queries(_ source: Source, parts: Parts, features: SQLServerScriptFeatures) -> [(String, String)] {
        var queries: [(String, String)] = []
        if parts.contains(.header), source == .table || source == .tableOrView {
            queries.append(("header", headerSQL(features)))
            if features.ledger { queries.append(("ledgerView", ledgerViewSQL)) }
            if features.externalTables { queries.append(("external", externalSQL)) }
            if features.fileTables { queries.append(("fileTable", fileTableSQL)) }
        }
        queries.append(("columns", columnsSQL(features)))
        if parts.contains(.indexes) {
            queries.append(("indexes", indexesSQL(features)))
            queries.append(("indexColumns", indexColumnsSQL(features)))
            queries.append(("partitions", partitionsSQL(features)))
            if features.vectorIndexes { queries.append(("vectorIndexes", "SELECT * FROM sys.vector_indexes WHERE object_id = @id;")) }
            if features.jsonIndexes { queries.append(("jsonIndexes", "SELECT * FROM sys.json_indexes WHERE object_id = @id;")) }
            if features.jsonIndexPaths { queries.append(("jsonIndexPaths", "SELECT * FROM sys.json_index_paths WHERE object_id = @id;")) }
        }
        if parts.contains(.constraints) {
            queries.append(("foreignKeys", foreignKeysSQL))
            queries.append(("foreignKeyColumns", foreignKeyColumnsSQL))
            queries.append(("checks", checksSQL))
            if features.edgeConstraints, source != .view, source != .tableType { queries.append(("edgeConstraints", edgeConstraintsSQL)) }
        }
        if parts.contains(.triggers) {
            queries.append(("triggers", triggersSQL))
            queries.append(("triggerEvents", triggerEventsSQL))
        }
        if parts.contains(.statistics) {
            queries.append(("statistics", statisticsSQL(features)))
            queries.append(("statisticsColumns", statisticsColumnsSQL))
        }
        if parts.contains(.properties) { queries.append(("properties", propertiesSQL)) }
        if parts.contains(.permissions) { queries.append(("permissions", permissionsSQL)) }
        return queries
    }

    /// Reads a table, a view’s table-like parts or a table type. Throws when it isn’t there.
    static func read(_ source: Source, schema: String, name: String, database: String, parts: Parts, context: SQLServerScriptContext,
                     session: any RelationalSession) async throws -> SQLServerTableDefinition {
        let sets = try await SQLServerScriptCatalog.named(queries(source, parts: parts, features: context.features),
                                                          prologue: prologue(source, schema: schema, name: name), in: database, session: session)
        let columns = sets["columns"] ?? []
        if parts.contains(.header), source == .table, sets["header"]?.isEmpty != false {
            throw SQLServerScriptingError.notFound("The table “\(SQLServerScriptText.display(schema, name))”", database: database)
        }
        if columns.isEmpty {
            let what = source == .view ? "The view" : source == .tableType ? "The table type" : "The table"
            throw SQLServerScriptingError.notFound("\(what) “\(SQLServerScriptText.display(schema, name))”", database: database)
        }
        return SQLServerTableDefinition(source: source, schema: schema, name: name, sets: sets)
    }

    /// The definition the result sets describe.
    init(source: Source, schema: String, name: String, sets: [String: [SQLServerScriptRow]]) {
        self.source = source
        self.schema = schema
        self.name = name
        objectID = 0
        if let header = sets["header"]?.first {
            readHeader(header)
        }
        if source == .tableOrView {
            // Only a table has a row in sys.tables.
            self.source = sets["header"]?.isEmpty == false ? .table : .view
        }
        for row in sets["ledgerView"] ?? [] {
            if let type = row.int("ledger_view_column_type") { ledgerViewColumns[type] = row.text("name") }
        }
        externalRow = sets["external"]?.first
        if let row = sets["fileTable"]?.first {
            fileTableDirectory = row.optional("directory_name")
            fileTableCollation = row.optional("filename_collation_name")
        }
        columns = (sets["columns"] ?? []).map(Self.column)
        if objectID == 0, let id = sets["columns"]?.first?.int("object_id") { objectID = id }
        if let row = externalRow {
            let sharding = row.int("sharding_col_id").flatMap { id in columns.first { $0.id == id }?.name }
            external = External(dataSource: row.text("data_source_name"), location: row.optional("location"), fileFormat: row.optional("file_format_name"),
                                rejectType: row.optional("reject_type"), rejectValue: row.optional("reject_value"),
                                rejectSampleValue: row.optional("reject_sample_value"), distribution: row.optional("distribution_desc"),
                                remoteSchema: row.optional("remote_schema_name"), remoteObject: row.optional("remote_object_name"), shardingColumn: sharding)
        }
        readIndexes(sets)
        readConstraints(sets)
        readTriggers(sets)
        readStatistics(sets)
        properties = (sets["properties"] ?? []).map {
            ExtendedProperty(classCode: $0.int("class") ?? 1, majorID: $0.int("major_id") ?? 0, minorID: $0.int("minor_id") ?? 0, name: $0.text("name"),
                             value: $0.optional("value"))
        }
        permissions = (sets["permissions"] ?? []).compactMap { row in
            guard let grantee = row.optional("grantee") else { return nil }
            return Permission(state: row.text("state"), permission: row.text("permission_name"), column: row.optional("column_name"), grantee: grantee)
        }
    }

    private mutating func readHeader(_ row: SQLServerScriptRow) {
        objectID = row.int("object_id") ?? 0
        usesAnsiNulls = row.bool("uses_ansi_nulls")
        quotedIdentifier = row.bool("quoted_identifier")
        lockEscalation = row.optional("lock_escalation_desc") ?? "TABLE"
        isMemoryOptimized = row.bool("is_memory_optimized")
        durability = row.optional("durability_desc") ?? "SCHEMA_AND_DATA"
        temporalType = row.int("temporal_type") ?? 0
        if let historyName = row.optional("history_name") {
            history = SQLServerQualifiedName(schema: row.text("history_schema"), name: historyName)
        }
        historyRetention = row.int("history_retention_period")
        historyRetentionUnit = row.optional("history_retention_period_unit_desc")
        isNode = row.bool("is_node")
        isEdge = row.bool("is_edge")
        isExternal = row.bool("is_external")
        isFileTable = row.bool("is_filetable")
        ledgerType = row.int("ledger_type") ?? 0
        isDroppedLedgerTable = row.bool("is_dropped_ledger_table")
        if let viewName = row.optional("ledger_view_name") {
            ledgerView = SQLServerQualifiedName(schema: row.text("ledger_view_schema"), name: viewName)
        }
        dataSpace = row.optional("data_space")
        dataSpaceType = row.optional("data_space_type")
        lobSpace = row.optional("lob_space")
        filestreamSpace = row.optional("filestream_space")
        periodStart = row.optional("period_start")
        periodEnd = row.optional("period_end")
        owner = row.optional("owner")
        databaseCollation = row.optional("database_collation")
        defaultFilegroup = row.optional("default_filegroup")
        changeTracking = row.bool("change_tracking")
        trackColumnsUpdated = row.bool("is_track_columns_updated_on")
        isTrackedByCDC = row.bool("is_tracked_by_cdc")
        identityCurrent = row.optional("identity_current")
    }

    private static func column(_ row: SQLServerScriptRow) -> Column {
        let xmlCollection = row.optional("xml_collection").map { SQLServerQualifiedName(schema: row.text("xml_collection_schema"), name: $0) }
        let rule = row.optional("rule_name").map { SQLServerQualifiedName(schema: row.text("rule_schema"), name: $0) }
        let boundDefault = row.optional("bound_default_name").map { SQLServerQualifiedName(schema: row.text("bound_default_schema"), name: $0) }
        // SQL Server 2025 keeps vector on varbinary’s system type; its rows are read and written as vectors, not bytes.
        let maxLength = row.int("max_length") ?? 0
        let isVector = row.int("vector_dimensions") != nil || (!row.bool("is_user_defined") && row.text("type_name").lowercased() == "vector")
        let vectorDimensions = row.int("vector_dimensions") ?? (isVector && maxLength > 8 ? (maxLength - 8) / 4 : nil)
        return Column(id: row.int("column_id") ?? 0, name: row.text("name"), typeName: row.text("type_name"), typeSchema: row.text("type_schema"),
                      systemTypeName: isVector ? "vector" : row.optional("system_type_name"), isUserDefinedType: row.bool("is_user_defined"),
                      isAssemblyType: row.bool("is_assembly_type"), maxLength: maxLength,
                      precision: row.int("precision") ?? 0, scale: row.int("scale") ?? 0, collation: row.optional("collation_name"),
                      isNullable: row.bool("is_nullable"), isIdentity: row.bool("is_identity"), isComputed: row.bool("is_computed"),
                      isRowGuidCol: row.bool("is_rowguidcol"), isFileStream: row.bool("is_filestream"), isSparse: row.bool("is_sparse"),
                      isColumnSet: row.bool("is_column_set"), xmlCollection: xmlCollection, isXMLDocument: row.bool("is_xml_document"),
                      identitySeed: row.optional("identity_seed"), identityIncrement: row.optional("identity_increment"),
                      identityNotForReplication: row.bool("identity_not_for_replication"), computedDefinition: row.optional("computed_definition"),
                      isPersisted: row.bool("is_persisted"), defaultName: row.optional("default_name"), defaultDefinition: row.optional("default_definition"),
                      defaultIsSystemNamed: row.bool("default_is_system_named"), defaultObjectID: row.int("default_object_id"),
                      maskingFunction: row.optional("masking_function"),
                      generatedAlwaysType: row.int("generated_always_type") ?? 0, isHidden: row.bool("is_hidden"), graphType: row.int("graph_type") ?? 0,
                      encryptionKey: row.optional("encryption_key"), encryptionType: row.optional("encryption_type_desc"),
                      encryptionAlgorithm: row.optional("encryption_algorithm_name"), boundRule: rule, boundDefault: boundDefault,
                      isDroppedLedgerColumn: row.bool("is_dropped_ledger_column"), vectorDimensions: vectorDimensions,
                      vectorBaseType: row.optional("vector_base_type_desc"))
    }

    private mutating func readIndexes(_ sets: [String: [SQLServerScriptRow]]) {
        var byID: [Int: Index] = [:]
        var order: [Int] = []
        for row in sets["indexes"] ?? [] {
            guard let id = row.int("index_id") else { continue }
            let box = [row.optional("bounding_box_xmin"), row.optional("bounding_box_ymin"), row.optional("bounding_box_xmax"),
                       row.optional("bounding_box_ymax")].compactMap { $0 }
            let grids = [row.optional("level_1_grid_desc"), row.optional("level_2_grid_desc"), row.optional("level_3_grid_desc"),
                         row.optional("level_4_grid_desc")].compactMap { $0 }
            byID[id] = Index(id: id, name: row.text("name"), type: row.int("type") ?? 2, typeDescription: row.text("type_desc"),
                             isUnique: row.bool("is_unique"), isPrimaryKey: row.bool("is_primary_key"), isUniqueConstraint: row.bool("is_unique_constraint"),
                             isSystemNamed: row.bool("is_system_named"), constraintObjectID: row.int("constraint_object_id"),
                             ignoreDuplicateKeys: row.bool("ignore_dup_key"), fillFactor: row.int("fill_factor") ?? 0,
                             isPadded: row.bool("is_padded"), allowsRowLocks: row.optional("allow_row_locks") == nil || row.bool("allow_row_locks"),
                             allowsPageLocks: row.optional("allow_page_locks") == nil || row.bool("allow_page_locks"),
                             filter: row.bool("has_filter") ? row.optional("filter_definition") : nil, compressionDelay: row.int("compression_delay"),
                             isDisabled: row.bool("is_disabled"), dataSpace: row.optional("data_space"), dataSpaceType: row.optional("data_space_type"),
                             noRecompute: row.bool("no_recompute"), isIncremental: row.bool("is_incremental"),
                             optimizeForSequentialKey: row.bool("optimize_for_sequential_key"), bucketCount: row.int("bucket_count"),
                             xmlIndexType: row.int("xml_index_type"), secondaryXMLType: row.optional("secondary_type_desc"),
                             primaryXMLIndex: row.optional("primary_xml_index"), tessellation: row.optional("tessellation_scheme"), boundingBox: box,
                             gridLevels: grids, cellsPerObject: row.int("cells_per_object"))
            order.append(id)
        }
        for row in sets["indexColumns"] ?? [] {
            guard let id = row.int("index_id") else { continue }
            let column = IndexColumn(name: row.text("name"), keyOrdinal: row.int("key_ordinal") ?? 0, isDescending: row.bool("is_descending_key"),
                                     isIncluded: row.bool("is_included_column"), partitionOrdinal: row.int("partition_ordinal") ?? 0,
                                     columnstoreOrder: row.int("column_store_order_ordinal") ?? 0)
            if id <= 1, column.partitionOrdinal == 1, byID[id] == nil {
                heapPartitionColumn = column.name
            }
            byID[id]?.columns.append(column)
        }
        indexes = order.compactMap { byID[$0] }
        partitions = (sets["partitions"] ?? []).map {
            Partition(indexID: $0.int("index_id") ?? 0, number: $0.int("partition_number") ?? 1, compression: $0.optional("data_compression_desc") ?? "NONE",
                      xmlCompression: $0.optional("xml_compression_desc"))
        }
        for row in sets["vectorIndexes"] ?? [] {
            if let id = row.int("index_id") { vectorIndexes[id] = row }
        }
        for row in sets["jsonIndexes"] ?? [] {
            if let id = row.int("index_id") { jsonIndexes[id] = row }
        }
        for row in sets["jsonIndexPaths"] ?? [] {
            if let id = row.int("index_id"), let path = row.optional("path") { jsonIndexPaths[id, default: []].append(path) }
        }
    }

    private mutating func readConstraints(_ sets: [String: [SQLServerScriptRow]]) {
        var keys: [Int: ForeignKey] = [:]
        var order: [Int] = []
        for row in sets["foreignKeys"] ?? [] {
            guard let id = row.int("object_id") else { continue }
            keys[id] = ForeignKey(objectID: id, name: row.text("name"), isSystemNamed: row.bool("is_system_named"), isDisabled: row.bool("is_disabled"),
                                  isNotTrusted: row.bool("is_not_trusted"), isNotForReplication: row.bool("is_not_for_replication"),
                                  deleteAction: row.int("delete_referential_action") ?? 0, updateAction: row.int("update_referential_action") ?? 0,
                                  referenced: SQLServerQualifiedName(schema: row.text("referenced_schema"), name: row.text("referenced_table")))
            order.append(id)
        }
        for row in sets["foreignKeyColumns"] ?? [] {
            guard let id = row.int("constraint_object_id") else { continue }
            keys[id]?.columns.append(row.text("column_name"))
            keys[id]?.referencedColumns.append(row.text("referenced_column"))
        }
        foreignKeys = order.compactMap { keys[$0] }
        checks = (sets["checks"] ?? []).map {
            Check(objectID: $0.int("object_id") ?? 0, name: $0.text("name"), definition: $0.text("definition"), isDisabled: $0.bool("is_disabled"),
                  isNotTrusted: $0.bool("is_not_trusted"), isNotForReplication: $0.bool("is_not_for_replication"), isSystemNamed: $0.bool("is_system_named"))
        }
        var edges: [String: EdgeConstraint] = [:]
        var edgeOrder: [String] = []
        for row in sets["edgeConstraints"] ?? [] {
            let name = row.text("name")
            if edges[name] == nil {
                edges[name] = EdgeConstraint(name: name, deleteAction: row.int("delete_referential_action") ?? 0)
                edgeOrder.append(name)
            }
            edges[name]?.clauses.append(EdgeConstraint.Clause(from: SQLServerQualifiedName(schema: row.text("from_schema"), name: row.text("from_table")),
                                                              to: SQLServerQualifiedName(schema: row.text("to_schema"), name: row.text("to_table"))))
        }
        edgeConstraints = edgeOrder.compactMap { edges[$0] }
    }

    private mutating func readTriggers(_ sets: [String: [SQLServerScriptRow]]) {
        var byID: [Int: Trigger] = [:]
        var order: [Int] = []
        for row in sets["triggers"] ?? [] {
            guard let id = row.int("object_id") else { continue }
            byID[id] = Trigger(objectID: id, name: row.text("name"), isDisabled: row.bool("is_disabled"), isInsteadOf: row.bool("is_instead_of_trigger"),
                               definition: row.optional("definition"), usesAnsiNulls: row.optional("uses_ansi_nulls") == nil || row.bool("uses_ansi_nulls"),
                               usesQuotedIdentifier: row.optional("uses_quoted_identifier") == nil || row.bool("uses_quoted_identifier"),
                               assembly: row.optional("assembly_name"), assemblyClass: row.optional("assembly_class"),
                               assemblyMethod: row.optional("assembly_method"))
            order.append(id)
        }
        for row in sets["triggerEvents"] ?? [] {
            guard let id = row.int("object_id") else { continue }
            byID[id]?.events.append(TriggerEvent(type: row.text("type_desc"), isFirst: row.bool("is_first"), isLast: row.bool("is_last")))
        }
        triggers = order.compactMap { byID[$0] }
    }

    private mutating func readStatistics(_ sets: [String: [SQLServerScriptRow]]) {
        var byID: [Int: Statistic] = [:]
        var order: [Int] = []
        for row in sets["statistics"] ?? [] {
            guard let id = row.int("stats_id") else { continue }
            byID[id] = Statistic(id: id, name: row.text("name"), noRecompute: row.bool("no_recompute"),
                                 filter: row.bool("has_filter") ? row.optional("filter_definition") : nil, isIncremental: row.bool("is_incremental"),
                                 autoDrop: row.bool("auto_drop"))
            order.append(id)
        }
        for row in sets["statisticsColumns"] ?? [] {
            guard let id = row.int("stats_id") else { continue }
            byID[id]?.columns.append(row.text("name"))
        }
        statistics = order.compactMap { byID[$0] }
    }
}

// MARK: The SQL

extension SQLServerTableDefinition {
    static func headerSQL(_ features: SQLServerScriptFeatures) -> String {
        let ledgerColumns = features.ledger
            ? "t.ledger_type, t.is_dropped_ledger_table, SCHEMA_NAME(lv.schema_id) AS ledger_view_schema, lv.name AS ledger_view_name,"
            : ""
        let ledgerJoin = features.ledger ? "LEFT JOIN sys.views AS lv ON lv.object_id = t.ledger_view_id" : ""
        return """
            SELECT t.object_id, t.uses_ansi_nulls, OBJECTPROPERTY(t.object_id, N'IsQuotedIdentOn') AS quoted_identifier, t.lock_escalation_desc,
                t.is_memory_optimized, t.durability_desc, t.temporal_type, SCHEMA_NAME(h.schema_id) AS history_schema, h.name AS history_name,
                t.history_retention_period, t.history_retention_period_unit_desc, t.is_node, t.is_edge, t.is_external, t.is_filetable, t.is_tracked_by_cdc,
                \(ledgerColumns)
                ds.name AS data_space, ds.type AS data_space_type, lob.name AS lob_space, fs.name AS filestream_space,
                COL_NAME(t.object_id, p.start_column_id) AS period_start, COL_NAME(t.object_id, p.end_column_id) AS period_end,
                USER_NAME(t.principal_id) AS owner, CAST(DATABASEPROPERTYEX(DB_NAME(), 'Collation') AS nvarchar(128)) AS database_collation,
                (SELECT TOP (1) f.name FROM sys.filegroups AS f WHERE f.is_default = 1) AS default_filegroup,
                CASE WHEN ct.object_id IS NULL THEN 0 ELSE 1 END AS change_tracking, ct.is_track_columns_updated_on,
                CONVERT(nvarchar(40), CONVERT(numeric(38, 0), IDENT_CURRENT(QUOTENAME(SCHEMA_NAME(t.schema_id)) + N'.' + QUOTENAME(t.name)))) AS identity_current
            FROM sys.tables AS t
            LEFT JOIN sys.indexes AS i ON i.object_id = t.object_id AND i.index_id < 2
            LEFT JOIN sys.data_spaces AS ds ON ds.data_space_id = i.data_space_id
            LEFT JOIN sys.data_spaces AS lob ON lob.data_space_id = t.lob_data_space_id
            LEFT JOIN sys.data_spaces AS fs ON fs.data_space_id = t.filestream_data_space_id
            LEFT JOIN sys.tables AS h ON h.object_id = t.history_table_id
            LEFT JOIN sys.periods AS p ON p.object_id = t.object_id
            LEFT JOIN sys.change_tracking_tables AS ct ON ct.object_id = t.object_id
            \(ledgerJoin)
            WHERE t.object_id = @id;
            """
    }

    static let ledgerViewSQL = """
        SELECT c.name, c.ledger_view_column_type FROM sys.columns AS c
        WHERE c.object_id = (SELECT t.ledger_view_id FROM sys.tables AS t WHERE t.object_id = @id) AND c.ledger_view_column_type IS NOT NULL;
        """

    /// An external table’s row, every column it has (the elastic-query ones aren’t on every server), with its data
    /// source’s and file format’s names.
    static let externalSQL = """
        SELECT et.*, eds.name AS data_source_name, eff.name AS file_format_name
        FROM sys.external_tables AS et
        JOIN sys.external_data_sources AS eds ON eds.data_source_id = et.data_source_id
        LEFT JOIN sys.external_file_formats AS eff ON eff.file_format_id = et.file_format_id
        WHERE et.object_id = @id;
        """

    static let fileTableSQL = "SELECT ft.directory_name, ft.filename_collation_name FROM sys.filetables AS ft WHERE ft.object_id = @id;"

    static func columnsSQL(_ features: SQLServerScriptFeatures) -> String {
        var extra: [String] = []
        if features.ledger { extra.append("c.is_dropped_ledger_column") }
        if features.vectorColumns { extra.append("c.vector_dimensions") }
        if features.vectorBaseType { extra.append("c.vector_base_type_desc") }
        let extraColumns = extra.isEmpty ? "" : ",\n    " + extra.joined(separator: ", ")
        return """
            SELECT c.object_id, c.column_id, c.name, tp.name AS type_name, SCHEMA_NAME(tp.schema_id) AS type_schema, st.name AS system_type_name,
                tp.is_user_defined, tp.is_assembly_type,
                c.max_length, c.precision, c.scale, c.collation_name, c.is_nullable, c.is_identity, c.is_computed, c.is_rowguidcol, c.is_filestream,
                c.is_sparse, c.is_column_set, c.is_xml_document, xsc.name AS xml_collection, SCHEMA_NAME(xsc.schema_id) AS xml_collection_schema,
                CONVERT(nvarchar(50), ic.seed_value) AS identity_seed, CONVERT(nvarchar(50), ic.increment_value) AS identity_increment,
                ic.is_not_for_replication AS identity_not_for_replication, cc.definition AS computed_definition, cc.is_persisted,
                dc.name AS default_name, dc.definition AS default_definition, dc.is_system_named AS default_is_system_named,
                dc.object_id AS default_object_id, mc.masking_function,
                c.generated_always_type, c.is_hidden, c.graph_type, cek.name AS encryption_key, c.encryption_type_desc, c.encryption_algorithm_name,
                OBJECT_SCHEMA_NAME(NULLIF(c.rule_object_id, 0)) AS rule_schema, OBJECT_NAME(NULLIF(c.rule_object_id, 0)) AS rule_name,
                SCHEMA_NAME(bd.schema_id) AS bound_default_schema, bd.name AS bound_default_name\(extraColumns)
            FROM sys.columns AS c
            JOIN sys.types AS tp ON tp.user_type_id = c.user_type_id
            LEFT JOIN sys.types AS st ON st.user_type_id = c.system_type_id
            LEFT JOIN sys.identity_columns AS ic ON ic.object_id = c.object_id AND ic.column_id = c.column_id
            LEFT JOIN sys.computed_columns AS cc ON cc.object_id = c.object_id AND cc.column_id = c.column_id
            LEFT JOIN sys.default_constraints AS dc ON dc.parent_object_id = c.object_id AND dc.parent_column_id = c.column_id
            LEFT JOIN sys.masked_columns AS mc ON mc.object_id = c.object_id AND mc.column_id = c.column_id
            LEFT JOIN sys.column_encryption_keys AS cek ON cek.column_encryption_key_id = c.column_encryption_key_id
            LEFT JOIN sys.xml_schema_collections AS xsc ON xsc.xml_collection_id = c.xml_collection_id AND c.xml_collection_id <> 0
            LEFT JOIN sys.objects AS bd ON bd.object_id = c.default_object_id AND bd.type = 'D' AND bd.parent_object_id = 0
            WHERE c.object_id = @id
            ORDER BY c.column_id;
            """
    }

    static func indexesSQL(_ features: SQLServerScriptFeatures) -> String {
        let sequentialKey = features.sequentialKey ? ", i.optimize_for_sequential_key" : ""
        return """
            SELECT i.index_id, i.name, i.type, i.type_desc, i.is_unique, i.is_primary_key, i.is_unique_constraint, kc.is_system_named,
                kc.object_id AS constraint_object_id, i.ignore_dup_key,
                i.fill_factor, i.is_padded, i.allow_row_locks, i.allow_page_locks, i.has_filter, i.filter_definition, i.compression_delay, i.is_disabled,
                ds.name AS data_space, ds.type AS data_space_type, st.no_recompute, st.is_incremental, hi.bucket_count, xi.xml_index_type,
                xi.secondary_type_desc, pxi.name AS primary_xml_index, si.tessellation_scheme,
                CONVERT(nvarchar(40), tess.bounding_box_xmin) AS bounding_box_xmin, CONVERT(nvarchar(40), tess.bounding_box_ymin) AS bounding_box_ymin,
                CONVERT(nvarchar(40), tess.bounding_box_xmax) AS bounding_box_xmax, CONVERT(nvarchar(40), tess.bounding_box_ymax) AS bounding_box_ymax,
                tess.level_1_grid_desc, tess.level_2_grid_desc, tess.level_3_grid_desc, tess.level_4_grid_desc, tess.cells_per_object\(sequentialKey)
            FROM sys.indexes AS i
            LEFT JOIN sys.key_constraints AS kc ON kc.parent_object_id = i.object_id AND kc.unique_index_id = i.index_id
            LEFT JOIN sys.data_spaces AS ds ON ds.data_space_id = i.data_space_id
            LEFT JOIN sys.stats AS st ON st.object_id = i.object_id AND st.stats_id = i.index_id
            LEFT JOIN sys.hash_indexes AS hi ON hi.object_id = i.object_id AND hi.index_id = i.index_id
            LEFT JOIN sys.xml_indexes AS xi ON xi.object_id = i.object_id AND xi.index_id = i.index_id
            LEFT JOIN sys.indexes AS pxi ON pxi.object_id = xi.object_id AND pxi.index_id = xi.using_xml_index_id
            LEFT JOIN sys.spatial_indexes AS si ON si.object_id = i.object_id AND si.index_id = i.index_id
            LEFT JOIN sys.spatial_index_tessellations AS tess ON tess.object_id = i.object_id AND tess.index_id = i.index_id
            WHERE i.object_id = @id AND i.index_id > 0 AND i.is_hypothetical = 0
            ORDER BY i.index_id;
            """
    }

    static func indexColumnsSQL(_ features: SQLServerScriptFeatures) -> String {
        let order = features.columnstoreOrder ? ", ic.column_store_order_ordinal" : ""
        return """
            SELECT ic.index_id, c.name, ic.key_ordinal, ic.is_descending_key, ic.is_included_column, ic.partition_ordinal\(order)
            FROM sys.index_columns AS ic
            JOIN sys.columns AS c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
            WHERE ic.object_id = @id
            ORDER BY ic.index_id, ic.key_ordinal, ic.index_column_id;
            """
    }

    static func partitionsSQL(_ features: SQLServerScriptFeatures) -> String {
        let xml = features.xmlCompression ? ", p.xml_compression_desc" : ""
        return "SELECT p.index_id, p.partition_number, p.data_compression_desc\(xml) FROM sys.partitions AS p WHERE p.object_id = @id ORDER BY p.index_id, p.partition_number;"
    }

    static let foreignKeysSQL = """
        SELECT fk.object_id, fk.name, fk.is_system_named, fk.is_disabled, fk.is_not_trusted, fk.is_not_for_replication, fk.delete_referential_action,
            fk.update_referential_action, OBJECT_SCHEMA_NAME(fk.referenced_object_id) AS referenced_schema, OBJECT_NAME(fk.referenced_object_id) AS referenced_table
        FROM sys.foreign_keys AS fk
        WHERE fk.parent_object_id = @id
        ORDER BY fk.name;
        """

    static let foreignKeyColumnsSQL = """
        SELECT fkc.constraint_object_id, COL_NAME(fkc.parent_object_id, fkc.parent_column_id) AS column_name,
            COL_NAME(fkc.referenced_object_id, fkc.referenced_column_id) AS referenced_column
        FROM sys.foreign_key_columns AS fkc
        WHERE fkc.parent_object_id = @id
        ORDER BY fkc.constraint_object_id, fkc.constraint_column_id;
        """

    static let checksSQL = """
        SELECT cc.object_id, cc.name, cc.definition, cc.is_disabled, cc.is_not_trusted, cc.is_not_for_replication, cc.is_system_named
        FROM sys.check_constraints AS cc
        WHERE cc.parent_object_id = @id
        ORDER BY cc.name;
        """

    /// Edge constraints with their clauses; `ec.*` because ON DELETE came after the first version that had them.
    static let edgeConstraintsSQL = """
        SELECT ec.*, OBJECT_SCHEMA_NAME(ecc.from_object_id) AS from_schema, OBJECT_NAME(ecc.from_object_id) AS from_table,
            OBJECT_SCHEMA_NAME(ecc.to_object_id) AS to_schema, OBJECT_NAME(ecc.to_object_id) AS to_table
        FROM sys.edge_constraints AS ec
        JOIN sys.edge_constraint_clauses AS ecc ON ecc.object_id = ec.object_id
        WHERE ec.parent_object_id = @id
        ORDER BY ec.name, ecc.clause_number;
        """

    static let triggersSQL = """
        SELECT tr.object_id, tr.name, tr.is_disabled, tr.is_instead_of_trigger, m.definition, m.uses_ansi_nulls, m.uses_quoted_identifier,
            a.name AS assembly_name, am.assembly_class, am.assembly_method
        FROM sys.triggers AS tr
        LEFT JOIN sys.sql_modules AS m ON m.object_id = tr.object_id
        LEFT JOIN sys.assembly_modules AS am ON am.object_id = tr.object_id
        LEFT JOIN sys.assemblies AS a ON a.assembly_id = am.assembly_id
        WHERE tr.parent_id = @id
        ORDER BY tr.name;
        """

    static let triggerEventsSQL = """
        SELECT te.object_id, te.type_desc, te.is_first, te.is_last
        FROM sys.trigger_events AS te
        JOIN sys.triggers AS tr ON tr.object_id = te.object_id
        WHERE tr.parent_id = @id
        ORDER BY te.object_id, te.type;
        """

    static func statisticsSQL(_ features: SQLServerScriptFeatures) -> String {
        let autoDrop = features.statisticsAutoDrop ? ", s.auto_drop" : ""
        return """
            SELECT s.stats_id, s.name, s.no_recompute, s.has_filter, s.filter_definition, s.is_incremental\(autoDrop)
            FROM sys.stats AS s
            WHERE s.object_id = @id AND s.user_created = 1
            ORDER BY s.name;
            """
    }

    static let statisticsColumnsSQL = """
        SELECT sc.stats_id, c.name
        FROM sys.stats_columns AS sc
        JOIN sys.stats AS s ON s.object_id = sc.object_id AND s.stats_id = sc.stats_id
        JOIN sys.columns AS c ON c.object_id = sc.object_id AND c.column_id = sc.column_id
        WHERE sc.object_id = @id AND s.user_created = 1
        ORDER BY sc.stats_id, sc.stats_column_id;
        """

    /// Extended properties on the object, its columns, its constraints and triggers (objects of their own), and its
    /// indexes. A value of a character type is read whole; others as text.
    static let propertiesSQL = """
        SELECT ep.class, ep.major_id, ep.minor_id, ep.name,
            CASE WHEN CAST(SQL_VARIANT_PROPERTY(ep.value, 'BaseType') AS sysname) IN (N'varchar', N'char')
                THEN CONVERT(nvarchar(max), CONVERT(varchar(8000), ep.value)) ELSE CONVERT(nvarchar(4000), ep.value) END AS value
        FROM sys.extended_properties AS ep
        WHERE (ep.class = 1 AND (ep.major_id = @id OR ep.major_id IN (SELECT o.object_id FROM sys.objects AS o WHERE o.parent_object_id = @id)))
            OR (ep.class = 7 AND ep.major_id = @id)
        ORDER BY ep.class, ep.major_id, ep.minor_id, ep.name;
        """

    static let permissionsSQL = """
        SELECT perm.state, perm.permission_name, COL_NAME(perm.major_id, perm.minor_id) AS column_name, USER_NAME(perm.grantee_principal_id) AS grantee
        FROM sys.database_permissions AS perm
        WHERE perm.class = 1 AND perm.major_id = @id AND perm.state IN ('G', 'W', 'D')
        ORDER BY perm.minor_id, grantee, perm.permission_name;
        """
}
