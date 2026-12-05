import Foundation

/// SQLite's SQL and the library's facts, for the shared relational code that SQLite windows, consoles, grids, structure
/// editing, transfers and tasks use.
///
/// Its members live in one extension file per area:
/// - `SQL/SQLiteDialect+Syntax.swift`: quoting, tokens, statements, parameters, read-only checks, formatting and
///   completions (sq-catalog).
/// - `Query/SQLiteDialect+Query.swift`: filters, sorting, paging, row changes by rowid or key, INSERTs (sq-catalog).
/// - `Catalog/SQLiteDialect+Catalog.swift`: structure changes (ALTER TABLE where SQLite can, else a rebuild) and
///   scripting (sq-catalog), with the catalog reader and the explorer's tree beside it.
/// - `Values/SQLiteValueSemantics.swift`: how values show, compare, check and edit (sq-catalog).
/// - `Query/Plans/SQLiteDialect+Plans.swift`: plans from EXPLAIN QUERY PLAN (sq-tools). The transfers' optional
///   conformances (dump, restore, copy, imports, bulk loading) go in `Transfer/` (sq-tools).
///
/// Databases are SQLite's schema names (`main`, `temp`, attached ones) and objects have no schema:
/// `RelationalObjectRef(database: "main", schema: "", name: "orders")` (see `SQLiteSession`).
public struct SQLiteDialect: RelationalDialect, RelationalScripting {
    /// The SQLite version SQL is written for: the bundled library's.
    public let sqliteVersion: String

    public init(sqliteVersion: String = SQLiteLibrary.version) {
        self.sqliteVersion = sqliteVersion
    }

    public var kind: DatabaseKind { .sqlite }

    /// What SQLite has: structure changes inside transactions, attached databases named in statements, several
    /// statements' results from one run, generated columns, partial indexes and indexes on expressions, AUTOINCREMENT,
    /// and plans measured by running the statement. Not schemas (a database file is the schema: `main`, `temp`, attached ones), sequences, roles,
    /// identity columns with a seed and increment, materialized views, or full-text indexes (FTS tables are virtual
    /// tables, made with SQL).
    public var capabilities: RelationalCapabilities {
        [.transactionalDDL, .crossDatabaseQueries, .multipleResultSets, .computedColumns, .filteredIndexes, .functionalIndexes, .autoIncrementColumns,
         .explainAnalyze, .bulkLoad]
    }

    /// The catalog reader (sq-catalog).
    public var catalog: any RelationalCatalogReader { SQLiteCatalogReader() }

    /// The explorer's tree (sq-catalog).
    public var explorer: any RelationalExplorerTree { SQLiteExplorerTree() }

    /// How values show, compare, check and edit (sq-catalog).
    public var values: any RelationalValueSemantics { SQLiteValueSemantics() }
}
