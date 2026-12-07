import Foundation

/// Snowflake's SQL and the account's facts, for the shared relational code that Snowflake windows, consoles, grids,
/// structure editing, transfers and tasks use.
///
/// Its members live in one extension file per area:
/// - `SQL/SnowflakeDialect+Syntax.swift`: quoting, tokens, statements (with `$$` bodies and Snowflake Scripting blocks),
///   parameters, read-only checks, formatting and completions (sf-catalog).
/// - `Query/SnowflakeDialect+Query.swift`: filters, sorting, paging, row changes by primary key, INSERTs (sf-catalog).
/// - `Catalog/SnowflakeDialect+Catalog.swift`: structure changes (ALTER TABLE where Snowflake can, else a rebuild) and
///   scripting (sf-catalog), with the catalog reader and the explorer's tree beside it.
/// - `Values/SnowflakeValueSemantics.swift`: how values show, compare, check and edit (sf-catalog).
/// - `Query/Plans/SnowflakeDialect+Plans.swift`: plans from EXPLAIN USING JSON and GET_QUERY_OPERATOR_STATS (sf-tools).
///   The transfers' optional conformances (dump, restore, copy, imports, bulk loading) go in `Transfer/` (sf-tools).
///
/// Objects are `RelationalObjectRef(database:, schema:, name:)`, and SQL PuggleDB writes names them fully
/// (`DB.SCHEMA.NAME`); account-level things (warehouses, roles, users, integrations) are `.other` targets.
public struct SnowflakeDialect: RelationalDialect, RelationalScripting {
    /// The account's Snowflake version ("9.2.1"), as its sign-in said; empty when unknown.
    public let serverVersion: String

    public init(serverVersion: String = "") {
        self.serverVersion = serverVersion
    }

    public var kind: DatabaseKind { .snowflake }

    /// Schemas, sequences, materialized views, roles, actual plans (the operator statistics of a query that ran), bulk
    /// loading by array binding, queries across databases, identity columns (AUTOINCREMENT with its START and
    /// INCREMENT) and USE. Not structure changes in transactions (each DDL statement commits on its own), and not several
    /// result sets from a batch: a batch is one statement, a Snowflake Scripting block's included.
    public var capabilities: RelationalCapabilities {
        [.schemas, .sequences, .materializedViews, .roles, .explainAnalyze, .bulkLoad, .crossDatabaseQueries, .identityColumns, .switchesDatabases]
    }

    /// The catalog reader (sf-catalog).
    public var catalog: any RelationalCatalogReader { SnowflakeCatalogReader() }

    /// The explorer's tree (sf-catalog).
    public var explorer: any RelationalExplorerTree { SnowflakeExplorerTree() }

    /// How values show, compare, check and edit (sf-catalog).
    public var values: any RelationalValueSemantics { SnowflakeValueSemantics() }
}
