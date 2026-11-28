import Foundation

/// The statements Maintenance runs: VACUUM and ANALYZE, REINDEX, TRUNCATE and REFRESH MATERIALIZED VIEW.
enum PGMaintenanceStatements {
    /// `VACUUM (FULL, FREEZE, VERBOSE, ANALYZE) public.orders`: the options in parentheses, and no parentheses when
    /// none is chosen; the whole database without a table.
    static func vacuum(_ table: PGRelationRef?, full: Bool, analyze: Bool, freeze: Bool, verbose: Bool) -> String {
        let options = [(full, "FULL"), (freeze, "FREEZE"), (verbose, "VERBOSE"), (analyze, "ANALYZE")].filter(\.0).map(\.1)
        var statement = "VACUUM"
        if !options.isEmpty { statement += " (" + options.joined(separator: ", ") + ")" }
        if let table { statement += " " + table.qualifiedName }
        return statement
    }

    static func analyze(_ table: PGRelationRef?) -> String {
        table.map { "ANALYZE " + $0.qualifiedName } ?? "ANALYZE"
    }

    /// REINDEX TABLE (which takes materialized views too), INDEX, SCHEMA or DATABASE. Other objects have no indexes
    /// of their own to rebuild, so their statement is empty.
    static func reindex(_ target: PGObjectRef, concurrently: Bool) -> String {
        let object: String
        switch target {
        case .relation(let relation):
            object = "TABLE " + concurrent(concurrently) + relation.qualifiedName
        case .index(let table, let name):
            object = "INDEX " + concurrent(concurrently) + PGRelationRef(database: table.database, schema: table.schema, name: name).qualifiedName
        case .schema(_, let name):
            object = "SCHEMA " + concurrent(concurrently) + PostgresSQL.quoteIdentifier(name)
        case .database(let name):
            object = "DATABASE " + concurrent(concurrently) + PostgresSQL.quoteIdentifier(name)
        case .function, .type, .trigger, .constraint, .role, .extensionNamed:
            return ""
        }
        return "REINDEX " + object
    }

    private static func concurrent(_ concurrently: Bool) -> String {
        concurrently ? "CONCURRENTLY " : ""
    }

    /// `TRUNCATE public.orders, public.order_lines RESTART IDENTITY CASCADE`; empty without tables.
    static func truncate(_ tables: [PGRelationRef], restartIdentity: Bool, cascade: Bool) -> String {
        guard !tables.isEmpty else { return "" }
        var statement = "TRUNCATE " + tables.map(\.qualifiedName).joined(separator: ", ")
        if restartIdentity { statement += " RESTART IDENTITY" }
        if cascade { statement += " CASCADE" }
        return statement
    }

    static func refresh(_ view: PGRelationRef, concurrently: Bool) -> String {
        "REFRESH MATERIALIZED VIEW " + concurrent(concurrently) + view.qualifiedName
    }
}
