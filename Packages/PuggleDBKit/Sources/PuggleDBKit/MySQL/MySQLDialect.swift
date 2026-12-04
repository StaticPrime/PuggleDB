import Foundation

/// MySQL’s SQL and the server’s facts, for the shared relational code: built from what the server said about itself
/// once connected (or without it, for an editor that isn’t connected yet), so what it offers can depend on the version
/// and on whether the server is Aurora.
///
/// Its members live in one extension file per area: syntax in `SQL/MySQLDialect+Syntax.swift`, query writing and plans
/// in `Query/MySQLDialect+Query.swift`, structure changes and scripting in `Catalog/MySQLDialect+Catalog.swift`, and
/// value semantics in `Values/MySQLDialect+Values.swift`.
///
/// MySQL has no schemas inside a database: an object’s `RelationalObjectRef.schema` is empty and its database is the
/// MySQL database (what MySQL also calls a schema).
public struct MySQLDialect: RelationalDialect, RelationalScripting {
    /// What the server said about itself; nil before connecting.
    public let server: MySQLServerInfo?

    public init(server: MySQLServerInfo?) {
        self.server = server
    }

    /// `.auroraMySQL` when the server is Aurora, `.mariaDB` when it’s MariaDB, otherwise `.mySQL`. A session’s own `kind`
    /// is its profile’s.
    public var kind: DatabaseKind { server?.isAurora == true ? .auroraMySQL : server?.isMariaDB == true ? .mariaDB : .mySQL }

    /// The catalog reader for this server.
    public var catalog: any RelationalCatalogReader { MySQLCatalogReader(server: server) }

    /// The explorer’s tree for this server.
    public var explorer: any RelationalExplorerTree { MySQLExplorerTree(server: server) }

    /// What MySQL always has (roles, generated columns, several result sets, `USE`, naming other databases,
    /// AUTO_INCREMENT, full-text and spatial indexes, events, UNSIGNED, ENUM and SET), and what this server adds:
    /// `EXPLAIN ANALYZE` from 8.0.18, indexes on expressions from 8.0.13, INVISIBLE columns from 8.0.23, and the bulk load
    /// (`LOAD DATA LOCAL INFILE`) when the server allows local files. Before connecting, a current server is assumed.
    /// Structure changes aren’t transactional, and objects don’t live in schemas.
    public var capabilities: RelationalCapabilities {
        var capabilities: RelationalCapabilities = [
            .roles, .crossDatabaseQueries, .multipleResultSets, .computedColumns, .switchesDatabases, .autoIncrementColumns, .fullTextIndexes,
            .spatialIndexes, .events, .unsignedIntegers, .enumTypes,
        ]
        guard let server else { return capabilities.union([.explainAnalyze, .functionalIndexes, .invisibleColumns, .bulkLoad]) }
        if server.isMariaDB {
            // MariaDB (10.11 and later) has INVISIBLE columns but no index parts on expressions, and its ANALYZE
            // statement isn’t MySQL’s EXPLAIN ANALYZE.
            capabilities.insert(.invisibleColumns)
            if server.localInfile { capabilities.insert(.bulkLoad) }
            return capabilities
        }
        if server.supportsExplainAnalyze { capabilities.insert(.explainAnalyze) }
        if server.supportsFunctionalIndexes { capabilities.insert(.functionalIndexes) }
        if server.supportsInvisibleColumns { capabilities.insert(.invisibleColumns) }
        if server.localInfile { capabilities.insert(.bulkLoad) }
        return capabilities
    }
}
