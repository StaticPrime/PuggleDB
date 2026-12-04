import Foundation

/// T-SQL and SQL Server’s facts, for the shared relational code: built from what the server said about itself once
/// connected (or without it, for an editor that isn’t connected yet), so what it offers can depend on the version and
/// the edition.
///
/// Its members live in one extension file per area: syntax in `SQL/SQLServerDialect+Syntax.swift`, query writing and
/// plans in `Query/SQLServerDialect+Query.swift`, structure changes and scripting in
/// `Catalog/SQLServerDialect+Catalog.swift`, and value semantics in `Values/SQLServerDialect+Values.swift`.
public struct SQLServerDialect: RelationalDialect, RelationalScripting {
    /// What the server said about itself; nil before connecting.
    public let server: SQLServerServerInfo?

    public init(server: SQLServerServerInfo?) {
        self.server = server
    }

    /// `.azureSQL` for Azure SQL Database, otherwise `.sqlServer` (Managed Instance included).
    public var kind: DatabaseKind { server?.isAzureSQLDatabase == true ? .azureSQL : .sqlServer }

    /// The catalog reader for this server.
    public var catalog: any RelationalCatalogReader { SQLServerCatalogReader(server: server) }

    /// The explorer’s tree for this server.
    public var explorer: any RelationalExplorerTree { SQLServerExplorerTree(server: server) }

    /// What T-SQL always has, and what this server’s version and edition add: temporal tables from SQL Server 2016,
    /// graph tables from 2017, ledger tables from 2022; switching databases and naming other databases everywhere but
    /// Azure SQL Database.
    public var capabilities: RelationalCapabilities {
        var capabilities: RelationalCapabilities = [
            .schemas, .sequences, .roles, .explainAnalyze, .transactionalDDL, .bulkLoad, .multipleResultSets, .batches, .returnStatus,
            .identityColumns, .computedColumns, .filteredIndexes, .includedColumns, .clusteredIndexes, .rowVersion, .extendedProperties, .synonyms,
        ]
        guard let server else { return capabilities.union([.switchesDatabases, .crossDatabaseQueries]) }
        let cloud = server.engineEdition.isCloud
        if !server.isAzureSQLDatabase { capabilities.formUnion([.switchesDatabases, .crossDatabaseQueries]) }
        if cloud || server.majorVersion >= 13 { capabilities.formUnion([.temporalTables, .liveQueryStatistics]) }
        if cloud || server.majorVersion >= 14 { capabilities.insert(.graphTables) }
        if server.isAzureSQLDatabase || server.isManagedInstance || (!cloud && server.majorVersion >= 16) { capabilities.insert(.ledgerTables) }
        if server.isManagedInstance || (!cloud && server.majorVersion >= 13) { capabilities.insert(.memoryOptimizedTables) }
        return capabilities
    }
}

/// A dialect that knows the SQL Server it speaks to: SQL Server’s own, and one built on it. Its server’s collation says
/// how databases’ names compare (`RelationalDatabaseNames.areSame`).
public protocol SQLServerServerDescribing {
    /// What the server said about itself; nil before connecting.
    var server: SQLServerServerInfo? { get }
}

extension SQLServerDialect: SQLServerServerDescribing {}

extension RelationalDatabaseNames {
    /// Whether `one` and `other` name one database on `server`, as its collation compares names (`areSame`); by the
    /// usual collations’ rule while the server isn’t known.
    static func areSame(_ one: String, _ other: String, sqlServer server: SQLServerServerInfo?) -> Bool {
        areSame(one, other, kind: .sqlServer, dialect: server.map { SQLServerDialect(server: $0) })
    }
}
