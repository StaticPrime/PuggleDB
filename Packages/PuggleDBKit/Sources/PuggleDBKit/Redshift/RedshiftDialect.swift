import Foundation

/// Amazon Redshift's SQL and the cluster's or workgroup's facts, for the shared relational code that Redshift windows,
/// consoles, grids, structure editing, transfers and tasks use.
///
/// Its members live in one extension file per area:
/// - `SQL/RedshiftDialect+Syntax.swift`: quoting, tokens, statements, parameters, read-only checks, formatting and
///   completions (rs-sql).
/// - `Query/RedshiftDialect+Query.swift`: filters, sorting, paging, row changes and INSERTs (rs-query), with plans in
///   `Query/Plans/RedshiftDialect+Plans.swift`.
/// - `DDL/RedshiftDialect+DDL.swift` and `DDL/RedshiftDialect+Scripting.swift`: structure changes, in place or by a
///   rebuild, and scripts (rs-ddl).
/// - `Catalog/`: the catalog reader and the explorer's tree (rs-catalog).
/// - `Values/RedshiftValueSemantics.swift`: how values show, compare, check and edit (rs-core).
/// - `Transfer/`: the transfers' optional conformances (rs-transfer).
///
/// **Literals:** Redshift reads a backslash in a `'…'` string as an escape, so every literal comes from
/// `RedshiftLiterals`, never from PostgreSQL's writers.
///
/// Objects are `RelationalObjectRef(database:, schema:, name:)`. A connection reaches one database; names in other
/// databases are read across with three-part names where the cluster allows it.
public struct RedshiftDialect: RelationalDialect, RelationalScripting {
    /// Redshift's version ("1.0.77467"), as `version()` gave it; empty when unknown.
    public let serverVersion: String
    /// A provisioned cluster or a Serverless workgroup, where every query is billed.
    public let deployment: RedshiftDeployment
    /// The session keeps the case of names in double quotes (`enable_case_sensitive_identifier` is on). Off, as it is by
    /// default, Redshift folds every name to lower case, quoted or not.
    public let isCaseSensitiveIdentifier: Bool

    public init(serverVersion: String = "", deployment: RedshiftDeployment = .provisioned, isCaseSensitiveIdentifier: Bool = false) {
        self.serverVersion = serverVersion
        self.deployment = deployment
        self.isCaseSensitiveIdentifier = isCaseSensitiveIdentifier
    }

    public var kind: DatabaseKind { .redshift }

    /// Schemas, materialized views, users, groups and roles, structure changes in transactions, IDENTITY columns,
    /// reading across databases, and actual plans, which come from the statement's own run, read back from the SYS
    /// views (SYS_QUERY_EXPLAIN and SYS_QUERY_DETAIL). Not sequences, not bulk loading from the client (COPY reads only
    /// from S3 and the like), and not switching databases on a connection.
    public var capabilities: RelationalCapabilities {
        [.schemas, .materializedViews, .roles, .transactionalDDL, .identityColumns, .crossDatabaseQueries, .explainAnalyze]
    }
}
