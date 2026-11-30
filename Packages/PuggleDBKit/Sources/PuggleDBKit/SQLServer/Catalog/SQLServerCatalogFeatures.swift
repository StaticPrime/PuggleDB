import Foundation

/// What a server’s catalog views have, found by asking the server rather than trusting its version: a column that
/// isn’t there fails a whole batch, and Azure SQL Database and Managed Instance report version 12 while carrying newer
/// columns (or, on an older update policy, not all of them). Read once per session and kept.
struct SQLServerCatalogFeatures: Hashable, Sendable {
    /// `sys.tables.ledger_type`, `ledger_view_id`, `is_dropped_ledger_table`; `sys.views.ledger_view_type`;
    /// `sys.columns.ledger_view_column_type`, `is_dropped_ledger_column` (SQL Server 2022).
    var ledger = false
    /// `sys.columns.vector_dimensions` and `vector_base_type_desc` (SQL Server 2025).
    var vectorColumns = false
    /// `sys.edge_constraints` (SQL Server 2019).
    var edgeConstraints = false
    /// `sys.indexes.optimize_for_sequential_key` (SQL Server 2019).
    var sequentialKey = false
    /// `sys.stats.auto_drop` (SQL Server 2022).
    var statsAutoDrop = false
    /// `sys.sql_modules.is_inlineable` (SQL Server 2019).
    var inlineable = false
    /// `sys.external_languages` (SQL Server 2019).
    var externalLanguages = false
    /// `sys.external_libraries` (SQL Server 2017).
    var externalLibraries = false
    /// `sys.external_models` (SQL Server 2025).
    var externalModels = false
    /// `sys.json_indexes` (SQL Server 2025).
    var jsonIndexes = false
    /// `sys.vector_indexes` (SQL Server 2025).
    var vectorIndexes = false
    /// `sys.database_event_sessions` (Azure SQL Database).
    var databaseEventSessions = false
    /// `sys.dm_db_stats_histogram` (SQL Server 2016 SP1 CU2).
    var statsHistogram = false
    /// `sys.databases.is_ledger_on` (SQL Server 2022).
    var databaseLedger = false
    /// `sys.index_columns.column_store_order_ordinal` (SQL Server 2022).
    var orderedColumnstore = false
    /// `SERVERPROPERTY('EngineEdition')`; nil when the probe couldn’t say.
    var engineEdition: SQLServerEngineEdition?
    /// `SERVERPROPERTY('ProductMajorVersion')`; nil on Azure SQL Database and when unknown.
    var majorVersion: Int?
    /// Always On availability groups are enabled (`SERVERPROPERTY('IsHadrEnabled')`).
    var isHadrEnabled = false

    /// What every supported version (SQL Server 2017 and later) has, with nothing newer: the guess when the probe
    /// fails.
    static let baseline = SQLServerCatalogFeatures(externalLibraries: true, statsHistogram: true)

    /// The query that finds them; it reads only metadata, so it runs in any database.
    static let probeSQL = """
        SELECT CAST(CASE WHEN COL_LENGTH(N'sys.tables', N'ledger_type') IS NULL THEN 0 ELSE 1 END AS int) AS ledger,
               CAST(CASE WHEN COL_LENGTH(N'sys.columns', N'vector_dimensions') IS NULL THEN 0 ELSE 1 END AS int) AS vector_columns,
               CAST(CASE WHEN OBJECT_ID(N'sys.edge_constraints') IS NULL THEN 0 ELSE 1 END AS int) AS edge_constraints,
               CAST(CASE WHEN COL_LENGTH(N'sys.indexes', N'optimize_for_sequential_key') IS NULL THEN 0 ELSE 1 END AS int) AS sequential_key,
               CAST(CASE WHEN COL_LENGTH(N'sys.stats', N'auto_drop') IS NULL THEN 0 ELSE 1 END AS int) AS stats_auto_drop,
               CAST(CASE WHEN COL_LENGTH(N'sys.sql_modules', N'is_inlineable') IS NULL THEN 0 ELSE 1 END AS int) AS inlineable,
               CAST(CASE WHEN OBJECT_ID(N'sys.external_languages') IS NULL THEN 0 ELSE 1 END AS int) AS external_languages,
               CAST(CASE WHEN OBJECT_ID(N'sys.external_libraries') IS NULL THEN 0 ELSE 1 END AS int) AS external_libraries,
               CAST(CASE WHEN OBJECT_ID(N'sys.external_models') IS NULL THEN 0 ELSE 1 END AS int) AS external_models,
               CAST(CASE WHEN OBJECT_ID(N'sys.json_indexes') IS NULL THEN 0 ELSE 1 END AS int) AS json_indexes,
               CAST(CASE WHEN OBJECT_ID(N'sys.vector_indexes') IS NULL THEN 0 ELSE 1 END AS int) AS vector_indexes,
               CAST(CASE WHEN OBJECT_ID(N'sys.database_event_sessions') IS NULL THEN 0 ELSE 1 END AS int) AS database_event_sessions,
               CAST(CASE WHEN OBJECT_ID(N'sys.dm_db_stats_histogram') IS NULL THEN 0 ELSE 1 END AS int) AS stats_histogram,
               CAST(CASE WHEN COL_LENGTH(N'sys.databases', N'is_ledger_on') IS NULL THEN 0 ELSE 1 END AS int) AS database_ledger,
               CAST(CASE WHEN COL_LENGTH(N'sys.index_columns', N'column_store_order_ordinal') IS NULL THEN 0 ELSE 1 END AS int) AS ordered_columnstore,
               CAST(SERVERPROPERTY('EngineEdition') AS int) AS engine_edition,
               CAST(SERVERPROPERTY('ProductMajorVersion') AS int) AS major_version,
               CAST(SERVERPROPERTY('IsHadrEnabled') AS int) AS hadr_enabled
        """

    /// The features in the probe’s row.
    init(row: SQLServerCatalogRow) {
        ledger = row.bool("ledger")
        vectorColumns = row.bool("vector_columns")
        edgeConstraints = row.bool("edge_constraints")
        sequentialKey = row.bool("sequential_key")
        statsAutoDrop = row.bool("stats_auto_drop")
        inlineable = row.bool("inlineable")
        externalLanguages = row.bool("external_languages")
        externalLibraries = row.bool("external_libraries")
        externalModels = row.bool("external_models")
        jsonIndexes = row.bool("json_indexes")
        vectorIndexes = row.bool("vector_indexes")
        databaseEventSessions = row.bool("database_event_sessions")
        statsHistogram = row.bool("stats_histogram")
        databaseLedger = row.bool("database_ledger")
        orderedColumnstore = row.bool("ordered_columnstore")
        engineEdition = row.int("engine_edition").map(SQLServerEngineEdition.init(rawValue:))
        majorVersion = row.int("major_version")
        isHadrEnabled = row.bool("hadr_enabled")
    }

    init(ledger: Bool = false, vectorColumns: Bool = false, edgeConstraints: Bool = false, sequentialKey: Bool = false, statsAutoDrop: Bool = false,
         inlineable: Bool = false, externalLanguages: Bool = false, externalLibraries: Bool = false, externalModels: Bool = false,
         jsonIndexes: Bool = false, vectorIndexes: Bool = false, databaseEventSessions: Bool = false, statsHistogram: Bool = false,
         databaseLedger: Bool = false, orderedColumnstore: Bool = false, engineEdition: SQLServerEngineEdition? = nil, majorVersion: Int? = nil,
         isHadrEnabled: Bool = false) {
        self.ledger = ledger
        self.vectorColumns = vectorColumns
        self.edgeConstraints = edgeConstraints
        self.sequentialKey = sequentialKey
        self.statsAutoDrop = statsAutoDrop
        self.inlineable = inlineable
        self.externalLanguages = externalLanguages
        self.externalLibraries = externalLibraries
        self.externalModels = externalModels
        self.jsonIndexes = jsonIndexes
        self.vectorIndexes = vectorIndexes
        self.databaseEventSessions = databaseEventSessions
        self.statsHistogram = statsHistogram
        self.databaseLedger = databaseLedger
        self.orderedColumnstore = orderedColumnstore
        self.engineEdition = engineEdition
        self.majorVersion = majorVersion
        self.isHadrEnabled = isHadrEnabled
    }

    // MARK: Reading them

    /// One session’s features, kept while the session lives.
    private struct Entry: Sendable {
        weak var session: (any RelationalSession)?
        var features: SQLServerCatalogFeatures
    }

    private static let cache = LockedValue<[ObjectIdentifier: Entry]>([:])

    /// The session’s features: probed in `database` the first time, then kept for the session’s life. A probe that
    /// fails (a server that won’t answer it) gives the baseline, and is tried again next time.
    static func of(_ session: any RelationalSession, in database: String) async -> SQLServerCatalogFeatures {
        let key = ObjectIdentifier(session)
        if let entry = cache.withLock({ $0[key] }), entry.session === session { return entry.features }
        guard let row = try? await session.query(probeSQL, in: database).catalogRows.first else { return baseline }
        let features = SQLServerCatalogFeatures(row: row)
        cache.withLock { entries in
            entries = entries.filter { $0.value.session != nil }
            entries[key] = Entry(session: session, features: features)
        }
        return features
    }

    /// Forgets what was found for a session, so the next read probes again (after a server upgrade, for tests).
    static func forget(_ session: any RelationalSession) {
        let key = ObjectIdentifier(session)
        cache.withLock { _ = $0.removeValue(forKey: key) }
    }
}
