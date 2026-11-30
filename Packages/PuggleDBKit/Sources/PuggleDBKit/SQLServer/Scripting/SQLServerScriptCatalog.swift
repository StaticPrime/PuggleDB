import Foundation

// MARK: Rows

/// A catalog row read by column name. Missing columns read as NULL, so a query that leaves out a column an older server
/// lacks reads the same way.
struct SQLServerScriptRow: Sendable {
    let names: [String: Int]
    let values: RelationalRow

    /// The value, nil for NULL or a column the row doesn’t have.
    func optional(_ name: String) -> String? {
        guard let index = names[name], values.indices.contains(index) else { return nil }
        return values[index]
    }

    /// The value, or "" for NULL.
    func text(_ name: String) -> String {
        optional(name) ?? ""
    }

    /// The value as a whole number; nil for NULL or text that isn’t one.
    func int(_ name: String) -> Int? {
        optional(name).flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// A `bit` or a 0/1 number as true or false; NULL is false.
    func bool(_ name: String) -> Bool {
        guard let value = optional(name)?.trimmingCharacters(in: .whitespaces).lowercased() else { return false }
        return value == "1" || value == "true"
    }
}

extension RelationalResult {
    /// The rows, each readable by column name.
    var scriptRows: [SQLServerScriptRow] {
        var names: [String: Int] = [:]
        for (index, column) in columns.enumerated() where names[column.name] == nil {
            names[column.name] = index
        }
        return rows.map { SQLServerScriptRow(names: names, values: $0) }
    }
}

// MARK: Running catalog reads

/// Runs the catalog reads scripting needs, on the session’s pooled connections.
enum SQLServerScriptCatalog {
    /// Runs a batch of SELECTs in `database` and returns each result set’s rows, in order. Counts the batch may send are
    /// left out, so only SELECTs count.
    static func resultSets(_ sql: String, in database: String, session: any RelationalSession) async throws -> [[SQLServerScriptRow]] {
        try await session.execute(sql, in: database).filter(\.hasResultSet).map(\.scriptRows)
    }

    /// The rows of a batch’s only (or first) SELECT.
    static func rows(_ sql: String, in database: String, session: any RelationalSession) async throws -> [SQLServerScriptRow] {
        try await resultSets(sql, in: database, session: session).first ?? []
    }

    /// The result sets of a batch built from named parts, by name: a part an older server can’t run is left out of the
    /// batch, and reads as empty.
    static func named(_ parts: [(String, String)], prologue: String, in database: String, session: any RelationalSession) async throws
        -> [String: [SQLServerScriptRow]] {
        let sql = ([prologue] + parts.map(\.1)).filter { !$0.isEmpty }.joined(separator: "\n")
        let sets = try await resultSets(sql, in: database, session: session)
        var named: [String: [SQLServerScriptRow]] = [:]
        for (index, part) in parts.enumerated() {
            named[part.0] = index < sets.count ? sets[index] : []
        }
        return named
    }

    /// The database server-level objects (logins, server roles, server triggers) are read in.
    static let serverDatabase = "master"
}

// MARK: Version-dependent catalog columns

/// The catalog columns and views only some servers have, found by asking rather than trusting the version: a Managed
/// Instance on an older update policy reports a new version but lacks the newest columns, and a query that names a
/// missing column fails as a whole.
struct SQLServerCatalogFeatures: Hashable, Sendable {
    /// `sys.tables.ledger_type` and the ledger columns (SQL Server 2022, Azure).
    var ledger = false
    /// `sys.columns.vector_dimensions` (SQL Server 2025, Azure SQL Database).
    var vectorColumns = false
    /// `sys.columns.vector_base_type_desc`.
    var vectorBaseType = false
    /// `sys.indexes.optimize_for_sequential_key` (SQL Server 2019).
    var sequentialKey = false
    /// `sys.partitions.xml_compression` (SQL Server 2022).
    var xmlCompression = false
    /// `sys.index_columns.column_store_order_ordinal` (SQL Server 2022).
    var columnstoreOrder = false
    /// `sys.stats.auto_drop` (SQL Server 2022).
    var statisticsAutoDrop = false
    /// `sys.vector_indexes` and `sys.json_indexes` (SQL Server 2025).
    var vectorIndexes = false
    var jsonIndexes = false
    /// `sys.json_index_paths`, the paths a JSON index covers.
    var jsonIndexPaths = false
    /// `sys.edge_constraints` (SQL Server 2019).
    var edgeConstraints = false
    /// `sys.filetables` (not on Azure SQL Database).
    var fileTables = false
    /// `sys.external_tables` (PolyBase and elastic queries).
    var externalTables = false
    /// `sys.sensitivity_classifications` (SQL Server 2019, Azure).
    var sensitivityClassifications = false

    /// Every feature present: what tests and the newest servers have.
    static let all = SQLServerCatalogFeatures(ledger: true, vectorColumns: true, vectorBaseType: true, sequentialKey: true, xmlCompression: true,
                                              columnstoreOrder: true, statisticsAutoDrop: true, vectorIndexes: true, jsonIndexes: true, jsonIndexPaths: true,
                                              edgeConstraints: true, fileTables: true, externalTables: true, sensitivityClassifications: true)

    /// The query that finds them, one 0/1 column each.
    static let probeSQL = """
        SELECT
            CASE WHEN COL_LENGTH(N'sys.tables', N'ledger_type') IS NULL THEN 0 ELSE 1 END AS ledger,
            CASE WHEN COL_LENGTH(N'sys.columns', N'vector_dimensions') IS NULL THEN 0 ELSE 1 END AS vector_columns,
            CASE WHEN COL_LENGTH(N'sys.columns', N'vector_base_type_desc') IS NULL THEN 0 ELSE 1 END AS vector_base_type,
            CASE WHEN COL_LENGTH(N'sys.indexes', N'optimize_for_sequential_key') IS NULL THEN 0 ELSE 1 END AS sequential_key,
            CASE WHEN COL_LENGTH(N'sys.partitions', N'xml_compression') IS NULL THEN 0 ELSE 1 END AS xml_compression,
            CASE WHEN COL_LENGTH(N'sys.index_columns', N'column_store_order_ordinal') IS NULL THEN 0 ELSE 1 END AS columnstore_order,
            CASE WHEN COL_LENGTH(N'sys.stats', N'auto_drop') IS NULL THEN 0 ELSE 1 END AS statistics_auto_drop,
            CASE WHEN OBJECT_ID(N'sys.vector_indexes') IS NULL THEN 0 ELSE 1 END AS vector_indexes,
            CASE WHEN OBJECT_ID(N'sys.json_indexes') IS NULL THEN 0 ELSE 1 END AS json_indexes,
            CASE WHEN OBJECT_ID(N'sys.json_index_paths') IS NULL THEN 0 ELSE 1 END AS json_index_paths,
            CASE WHEN OBJECT_ID(N'sys.edge_constraints') IS NULL THEN 0 ELSE 1 END AS edge_constraints,
            CASE WHEN OBJECT_ID(N'sys.filetables') IS NULL THEN 0 ELSE 1 END AS file_tables,
            CASE WHEN OBJECT_ID(N'sys.external_tables') IS NULL THEN 0 ELSE 1 END AS external_tables,
            CASE WHEN OBJECT_ID(N'sys.sensitivity_classifications') IS NULL THEN 0 ELSE 1 END AS sensitivity_classifications;
        """

    /// The features a probe row reports.
    init(row: SQLServerScriptRow) {
        ledger = row.bool("ledger")
        vectorColumns = row.bool("vector_columns")
        vectorBaseType = row.bool("vector_base_type")
        sequentialKey = row.bool("sequential_key")
        xmlCompression = row.bool("xml_compression")
        columnstoreOrder = row.bool("columnstore_order")
        statisticsAutoDrop = row.bool("statistics_auto_drop")
        vectorIndexes = row.bool("vector_indexes")
        jsonIndexes = row.bool("json_indexes")
        jsonIndexPaths = row.bool("json_index_paths")
        edgeConstraints = row.bool("edge_constraints")
        fileTables = row.bool("file_tables")
        externalTables = row.bool("external_tables")
        sensitivityClassifications = row.bool("sensitivity_classifications")
    }

    init(ledger: Bool = false, vectorColumns: Bool = false, vectorBaseType: Bool = false, sequentialKey: Bool = false, xmlCompression: Bool = false,
         columnstoreOrder: Bool = false, statisticsAutoDrop: Bool = false, vectorIndexes: Bool = false, jsonIndexes: Bool = false, jsonIndexPaths: Bool = false,
         edgeConstraints: Bool = false, fileTables: Bool = false, externalTables: Bool = false, sensitivityClassifications: Bool = false) {
        self.ledger = ledger
        self.vectorColumns = vectorColumns
        self.vectorBaseType = vectorBaseType
        self.sequentialKey = sequentialKey
        self.xmlCompression = xmlCompression
        self.columnstoreOrder = columnstoreOrder
        self.statisticsAutoDrop = statisticsAutoDrop
        self.vectorIndexes = vectorIndexes
        self.jsonIndexes = jsonIndexes
        self.jsonIndexPaths = jsonIndexPaths
        self.edgeConstraints = edgeConstraints
        self.fileTables = fileTables
        self.externalTables = externalTables
        self.sensitivityClassifications = sensitivityClassifications
    }

    /// Asks the server, in `database`.
    static func probe(in database: String, session: any RelationalSession) async throws -> SQLServerCatalogFeatures {
        guard let row = try await SQLServerScriptCatalog.rows(probeSQL, in: database, session: session).first else { return SQLServerCatalogFeatures() }
        return SQLServerCatalogFeatures(row: row)
    }
}

// MARK: The scripting context

/// What one scripting run knows: the server it reads, the server it writes for, the options and the catalog’s
/// version-dependent columns.
struct SQLServerScriptContext: Sendable {
    /// What the server read said about itself; nil when the session didn’t say.
    var source: SQLServerServerInfo?
    var target: SQLServerScriptTarget
    var options: RelationalScriptOptions
    var features: SQLServerCatalogFeatures

    init(source: SQLServerServerInfo?, options: RelationalScriptOptions, features: SQLServerCatalogFeatures) {
        self.source = source
        target = SQLServerScriptTarget(options: options, server: source)
        self.options = options
        self.features = features
    }

    /// Whether the session reads Azure SQL Database, whose connections each hold one database.
    var readsAzureSQLDatabase: Bool { source?.isAzureSQLDatabase == true }

    /// Whether a script may say `USE`: neither the server read nor the target is Azure SQL Database.
    var allowsUse: Bool { !readsAzureSQLDatabase && !target.isAzureSQLDatabase }

    /// The context for a session: its server facts (the dialect’s, else the session’s own) and the probed features.
    static func make(options: RelationalScriptOptions, server: SQLServerServerInfo?, session: any RelationalSession, database: String) async throws
        -> SQLServerScriptContext {
        let source = server ?? (session as? any SQLServerSession)?.server
        let features = try await SQLServerCatalogFeatures.probe(in: database, session: session)
        return SQLServerScriptContext(source: source, options: options, features: features)
    }
}
