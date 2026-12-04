import Foundation

// MARK: Columns

/// What SQL Server says about a column beyond `RelationalColumnInfo`: the type it was declared with, its special
/// storage, how the server fills it, masking, Always Encrypted and graph roles.
public struct SQLServerColumnFacts: Hashable, Sendable, Codable {
    /// Which value the server writes into a GENERATED ALWAYS column.
    public enum GeneratedAlways: String, Hashable, Sendable, Codable, CaseIterable {
        /// A temporal table’s period start (AS ROW START).
        case rowStart
        /// A temporal table’s period end (AS ROW END).
        case rowEnd
        /// A ledger table’s transaction that made the row version (AS TRANSACTION_ID START).
        case transactionIDStart
        /// A ledger table’s transaction that replaced it (AS TRANSACTION_ID END).
        case transactionIDEnd
        /// The statement’s sequence number in that transaction (AS SEQUENCE_NUMBER START).
        case sequenceNumberStart
        /// … and in the transaction that replaced it (AS SEQUENCE_NUMBER END).
        case sequenceNumberEnd

        /// The kind for `sys.columns.generated_always_type`; nil for 0 and for values PuggleDB doesn’t know.
        init?(code: Int) {
            switch code {
            case 1: self = .rowStart
            case 2: self = .rowEnd
            case 5: self = .transactionIDStart
            case 6: self = .transactionIDEnd
            case 7: self = .sequenceNumberStart
            case 8: self = .sequenceNumberEnd
            default: return nil
            }
        }

        /// The clause after GENERATED ALWAYS AS: "ROW START", "TRANSACTION_ID END".
        public var clause: String {
            switch self {
            case .rowStart: "ROW START"
            case .rowEnd: "ROW END"
            case .transactionIDStart: "TRANSACTION_ID START"
            case .transactionIDEnd: "TRANSACTION_ID END"
            case .sequenceNumberStart: "SEQUENCE_NUMBER START"
            case .sequenceNumberEnd: "SEQUENCE_NUMBER END"
            }
        }
    }

    /// The column a graph table shows for each row’s identity and an edge’s ends.
    public enum GraphColumn: String, Hashable, Sendable, Codable, CaseIterable {
        /// A node’s `$node_id` or an edge’s `$edge_id`: the server makes it.
        case id
        /// An edge’s `$from_id`: the node it starts at, given when the edge is added.
        case fromID
        /// An edge’s `$to_id`: the node it ends at.
        case toID

        /// The column for `sys.columns.graph_type`’s user-visible values; nil for the internal ones.
        init?(code: Int) {
            switch code {
            case 2: self = .id
            case 5: self = .fromID
            case 8: self = .toID
            default: return nil
            }
        }
    }

    /// The column’s name.
    public var name: String
    /// The alias or CLR type the column was declared with, schema-qualified (“dbo.Phone”), or `sysname`; nil for a
    /// plain system type. `RelationalColumnInfo.type` holds the base type, as result sets describe the column.
    public var userType: String?
    /// The schema of a user’s type in `userType`, whose name may have a dot in it.
    public var userTypeSchema: String?
    /// The table’s ROWGUIDCOL.
    public var isRowGUID: Bool
    /// Stored as FILESTREAM data.
    public var isFileStream: Bool
    /// The column set that gathers a table’s sparse columns as XML.
    public var isColumnSet: Bool
    /// The XML schema collection a typed `xml` column is checked against (“dbo.Invoices”).
    public var xmlSchemaCollection: String?
    /// The schema of `xmlSchemaCollection`, whose name may have a dot in it.
    public var xmlSchemaCollectionSchema: String?
    /// A typed `xml` column takes only whole documents (DOCUMENT), not fragments (CONTENT).
    public var isXMLDocument: Bool
    /// What the server writes into it, for GENERATED ALWAYS columns.
    public var generatedAlways: GeneratedAlways?
    /// Dynamic data masking’s function (“email()”, “partial(1, "xxx", 0)”).
    public var maskingFunction: String?
    /// Always Encrypted’s kind (“DETERMINISTIC”, “RANDOMIZED”), key and algorithm.
    public var encryptionType: String?
    public var encryptionKey: String?
    public var encryptionAlgorithm: String?
    /// The graph role of a graph table’s column.
    public var graphColumn: GraphColumn?
    /// The last identity value handed out, as text; nil before the first row or for other columns.
    public var identityLastValue: String?
    /// The identity isn’t advanced by replication agents’ inserts (NOT FOR REPLICATION).
    public var isIdentityNotForReplication: Bool
    /// A default or rule bound with `sp_bindefault` or `sp_bindrule` (“dbo.Zero”).
    public var boundDefault: String?
    public var boundRule: String?
    /// What a ledger view’s column shows (“TRANSACTION_ID”, “OPERATION_TYPE_DESC”).
    public var ledgerViewColumn: String?

    public init(name: String, userType: String? = nil, isRowGUID: Bool = false, isFileStream: Bool = false, isColumnSet: Bool = false,
                xmlSchemaCollection: String? = nil, isXMLDocument: Bool = false, generatedAlways: GeneratedAlways? = nil, maskingFunction: String? = nil,
                encryptionType: String? = nil, encryptionKey: String? = nil, encryptionAlgorithm: String? = nil, graphColumn: GraphColumn? = nil,
                identityLastValue: String? = nil, isIdentityNotForReplication: Bool = false, boundDefault: String? = nil, boundRule: String? = nil,
                ledgerViewColumn: String? = nil, userTypeSchema: String? = nil, xmlSchemaCollectionSchema: String? = nil) {
        self.name = name
        self.userType = userType
        self.userTypeSchema = userTypeSchema
        self.xmlSchemaCollectionSchema = xmlSchemaCollectionSchema
        self.isRowGUID = isRowGUID
        self.isFileStream = isFileStream
        self.isColumnSet = isColumnSet
        self.xmlSchemaCollection = xmlSchemaCollection
        self.isXMLDocument = isXMLDocument
        self.generatedAlways = generatedAlways
        self.maskingFunction = maskingFunction
        self.encryptionType = encryptionType
        self.encryptionKey = encryptionKey
        self.encryptionAlgorithm = encryptionAlgorithm
        self.graphColumn = graphColumn
        self.identityLastValue = identityLastValue
        self.isIdentityNotForReplication = isIdentityNotForReplication
        self.boundDefault = boundDefault
        self.boundRule = boundRule
        self.ledgerViewColumn = ledgerViewColumn
    }
}

// MARK: Indexes and constraints

/// What SQL Server says about an index beyond `RelationalIndex`: its options, storage and kind-specific settings.
public struct SQLServerIndexFacts: Hashable, Sendable, Codable {
    /// The index’s name.
    public var name: String
    /// `sys.indexes.type`: 1 clustered, 2 nonclustered, 3 XML, 4 spatial, 5 clustered columnstore, 6 nonclustered
    /// columnstore, 7 hash, 8 vector, 9 JSON.
    public var type: Int
    /// The fill factor (1–100); nil for the server’s default (0).
    public var fillFactor: Int?
    /// PAD_INDEX, IGNORE_DUP_KEY, ALLOW_ROW_LOCKS, ALLOW_PAGE_LOCKS and OPTIMIZE_FOR_SEQUENTIAL_KEY.
    public var isPadded: Bool
    public var ignoresDuplicateKeys: Bool
    public var allowsRowLocks: Bool
    public var allowsPageLocks: Bool
    public var optimizesForSequentialKey: Bool
    /// The filegroup or partition scheme it’s stored on.
    public var dataSpace: String?
    /// Partitioned: stored on a partition scheme.
    public var isPartitioned: Bool
    /// Data compression: “NONE”, “ROW”, “PAGE”, “COLUMNSTORE”, “COLUMNSTORE_ARCHIVE”, or “MIXED” when partitions differ.
    public var compression: String?
    /// A columnstore index’s delay, in minutes, before closed row groups are compressed.
    public var compressionDelay: Int?
    /// A secondary XML index’s kind (“PATH”, “VALUE”, “PROPERTY”) and the primary XML index it’s built on.
    public var xmlSecondaryType: String?
    public var primaryXMLIndex: String?
    /// A hash index’s bucket count.
    public var bucketCount: Int64?
    /// A spatial index’s tessellation scheme (“GEOMETRY_AUTO_GRID”…).
    public var tessellationScheme: String?
    /// A vector index’s kind and distance metric.
    public var vectorIndexType: String?
    public var distanceMetric: String?
    /// A JSON index optimized for searching arrays.
    public var optimizesForArraySearch: Bool
    /// Columns an ordered columnstore index sorts by, in order.
    public var columnstoreOrder: [String]

    public init(name: String, type: Int, fillFactor: Int? = nil, isPadded: Bool = false, ignoresDuplicateKeys: Bool = false, allowsRowLocks: Bool = true,
                allowsPageLocks: Bool = true, optimizesForSequentialKey: Bool = false, dataSpace: String? = nil, isPartitioned: Bool = false,
                compression: String? = nil, compressionDelay: Int? = nil, xmlSecondaryType: String? = nil, primaryXMLIndex: String? = nil,
                bucketCount: Int64? = nil, tessellationScheme: String? = nil, vectorIndexType: String? = nil, distanceMetric: String? = nil,
                optimizesForArraySearch: Bool = false, columnstoreOrder: [String] = []) {
        self.name = name
        self.type = type
        self.fillFactor = fillFactor
        self.isPadded = isPadded
        self.ignoresDuplicateKeys = ignoresDuplicateKeys
        self.allowsRowLocks = allowsRowLocks
        self.allowsPageLocks = allowsPageLocks
        self.optimizesForSequentialKey = optimizesForSequentialKey
        self.dataSpace = dataSpace
        self.isPartitioned = isPartitioned
        self.compression = compression
        self.compressionDelay = compressionDelay
        self.xmlSecondaryType = xmlSecondaryType
        self.primaryXMLIndex = primaryXMLIndex
        self.bucketCount = bucketCount
        self.tessellationScheme = tessellationScheme
        self.vectorIndexType = vectorIndexType
        self.distanceMetric = distanceMetric
        self.optimizesForArraySearch = optimizesForArraySearch
        self.columnstoreOrder = columnstoreOrder
    }
}

/// A graph edge table’s edge constraint: which node tables its edges may connect.
public struct SQLServerEdgeConstraint: Hashable, Sendable, Codable {
    /// One allowed connection: edges from a node in `from` to a node in `to`.
    public struct Clause: Hashable, Sendable, Codable {
        /// The node tables an edge may start and end at.
        public var from: RelationalObjectRef
        public var to: RelationalObjectRef

        public init(from: RelationalObjectRef, to: RelationalObjectRef) {
            self.from = from
            self.to = to
        }
    }

    /// The constraint’s name, and the connections it allows.
    public var name: String
    public var clauses: [Clause]
    /// What happens to edges when a node they connect is deleted: NO ACTION or CASCADE.
    public var onDelete: RelationalConstraint.Action
    /// Checked on writes, known to hold for every row, and its description.
    public var isEnabled: Bool
    public var isTrusted: Bool
    public var comment: String?

    public init(name: String, clauses: [Clause], onDelete: RelationalConstraint.Action = .noAction, isEnabled: Bool = true, isTrusted: Bool = true,
                comment: String? = nil) {
        self.name = name
        self.clauses = clauses
        self.onDelete = onDelete
        self.isEnabled = isEnabled
        self.isTrusted = isTrusted
        self.comment = comment
    }

    /// The constraint’s clause as T-SQL writes it: `CONNECTION ([dbo].[Person] TO [dbo].[City], …)`.
    public var definition: String {
        "CONNECTION (" + clauses.map { SQLServerCatalogText.qualified($0.from) + " TO " + SQLServerCatalogText.qualified($0.to) }.joined(separator: ", ") + ")"
    }
}

// MARK: Tables

/// SQL Server’s whole picture of a table or view: the shared details, with what SQL Server adds about its columns,
/// indexes, storage, system versioning, ledger, graph, external data and change tracking.
public struct SQLServerTableDetails: Hashable, Sendable {
    /// What every kind’s details have.
    public var details: RelationalTableDetails
    /// Each column’s facts, in the order of `details.columns`.
    public var columns: [SQLServerColumnFacts]
    /// Each index’s facts, in the order of `details.indexes`.
    public var indexes: [SQLServerIndexFacts]
    /// A graph edge table’s edge constraints (they aren’t in `details.constraints`, which has no kind for them).
    public var edgeConstraints: [SQLServerEdgeConstraint]
    /// A temporal table’s period columns: its row start and end.
    public var periodStart: String?
    public var periodEnd: String?
    /// How long a temporal table keeps history (“6 MONTHS”), or nil for always.
    public var historyRetention: String?
    /// The temporal table this table is the history of.
    public var historyOf: RelationalObjectRef?
    /// The filegroup the table’s rows are on, or nil when they’re on a partition scheme.
    public var filegroup: String?
    /// The partition scheme and column, and how many partitions there are.
    public var partitionScheme: String?
    public var partitionColumn: String?
    public var partitionCount: Int
    /// The filegroups of large values (TEXTIMAGE_ON) and FILESTREAM data.
    public var largeValueFilegroup: String?
    public var fileStreamFilegroup: String?
    /// Data compression of the rows: “NONE”, “ROW”, “PAGE”, “COLUMNSTORE”…, or “MIXED” when partitions differ.
    public var compression: String?
    /// “TABLE”, “AUTO” or “DISABLE”.
    public var lockEscalation: String?
    /// A memory-optimized table’s durability: “SCHEMA_AND_DATA” or “SCHEMA_ONLY”.
    public var durability: String?
    /// Memory a memory-optimized table and its indexes use, in kilobytes, when the user may read it.
    public var memoryUsedKB: Int64?
    public var indexMemoryUsedKB: Int64?
    /// A ledger table’s kind: “UPDATABLE” (with a history table) or “APPEND_ONLY”; nil for other tables.
    public var ledgerKind: String?
    /// The ledger view that shows a ledger table’s history.
    public var ledgerView: RelationalObjectRef?
    /// An external table’s location, data source and file format.
    public var externalLocation: String?
    public var externalDataSource: String?
    public var externalFileFormat: String?
    /// Change tracking is on for the table, and whether it tracks which columns changed.
    public var isChangeTracked: Bool
    public var tracksColumnsUpdated: Bool
    /// Change data capture is on for the table.
    public var isTrackedByCDC: Bool
    /// Published for replication.
    public var isReplicated: Bool
    /// A view bound to the schema of what it uses (SCHEMABINDING), with CHECK OPTION, or with a clustered index.
    public var isSchemaBound: Bool
    public var hasCheckOption: Bool
    public var isIndexed: Bool
    /// When it was made and last changed, as the server’s text.
    public var created: String?
    public var modified: String?
    /// The database’s default collation, which columns without a COLLATE clause have.
    public var databaseCollation: String?

    public init(details: RelationalTableDetails, columns: [SQLServerColumnFacts] = [], indexes: [SQLServerIndexFacts] = [],
                edgeConstraints: [SQLServerEdgeConstraint] = [], periodStart: String? = nil, periodEnd: String? = nil, historyRetention: String? = nil,
                historyOf: RelationalObjectRef? = nil, filegroup: String? = nil, partitionScheme: String? = nil, partitionColumn: String? = nil,
                partitionCount: Int = 1, largeValueFilegroup: String? = nil, fileStreamFilegroup: String? = nil, compression: String? = nil,
                lockEscalation: String? = nil, durability: String? = nil, memoryUsedKB: Int64? = nil, indexMemoryUsedKB: Int64? = nil,
                ledgerKind: String? = nil, ledgerView: RelationalObjectRef? = nil, externalLocation: String? = nil, externalDataSource: String? = nil,
                externalFileFormat: String? = nil, isChangeTracked: Bool = false, tracksColumnsUpdated: Bool = false, isTrackedByCDC: Bool = false,
                isReplicated: Bool = false, isSchemaBound: Bool = false, hasCheckOption: Bool = false, isIndexed: Bool = false, created: String? = nil,
                modified: String? = nil, databaseCollation: String? = nil) {
        self.details = details
        self.columns = columns
        self.indexes = indexes
        self.edgeConstraints = edgeConstraints
        self.periodStart = periodStart
        self.periodEnd = periodEnd
        self.historyRetention = historyRetention
        self.historyOf = historyOf
        self.filegroup = filegroup
        self.partitionScheme = partitionScheme
        self.partitionColumn = partitionColumn
        self.partitionCount = partitionCount
        self.largeValueFilegroup = largeValueFilegroup
        self.fileStreamFilegroup = fileStreamFilegroup
        self.compression = compression
        self.lockEscalation = lockEscalation
        self.durability = durability
        self.memoryUsedKB = memoryUsedKB
        self.indexMemoryUsedKB = indexMemoryUsedKB
        self.ledgerKind = ledgerKind
        self.ledgerView = ledgerView
        self.externalLocation = externalLocation
        self.externalDataSource = externalDataSource
        self.externalFileFormat = externalFileFormat
        self.isChangeTracked = isChangeTracked
        self.tracksColumnsUpdated = tracksColumnsUpdated
        self.isTrackedByCDC = isTrackedByCDC
        self.isReplicated = isReplicated
        self.isSchemaBound = isSchemaBound
        self.hasCheckOption = hasCheckOption
        self.isIndexed = isIndexed
        self.created = created
        self.modified = modified
        self.databaseCollation = databaseCollation
    }

    /// A column’s facts by name.
    public func facts(of column: String) -> SQLServerColumnFacts? {
        columns.first { $0.name == column }
    }
}
