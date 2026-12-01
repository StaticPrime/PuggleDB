import Foundation

/// What a read-only Amazon Aurora MySQL or MySQL connection refuses before anything is sent: every statement except the
/// ones known to only read. Allowed: SELECT (but not `… INTO OUTFILE`, `INTO DUMPFILE` or `INTO @variable`; locking
/// reads are fine), TABLE, VALUES, SHOW, DESCRIBE and DESC, EXPLAIN (but not `EXPLAIN ANALYZE` of a statement that
/// writes), USE, HELP, `SET SESSION` and `SET @variable` of the session’s own state, DO, and CALL only of the short list
/// of procedures known to only read. Everything else is refused with a sentence.
public enum MySQLStatementSafety {
    /// The sentence that refuses a statement on a read-only connection ("This connection is read-only, so it can’t run
    /// UPDATE."), or nil when the statement only reads.
    public static func refusal(forStatement sql: String) -> String? {
        fatalError("MySQLStatementSafety.refusal isn't built yet")
    }

    /// The procedures known to only read, which a read-only connection may CALL (in lower case, schema-qualified; they
    /// may be written in any case). Every other procedure is refused, since what it does can’t be known.
    public static let readOnlyProcedures: Set<String> = [
        "sys.ps_setup_show_disabled", "sys.ps_setup_show_disabled_consumers", "sys.ps_setup_show_disabled_instruments",
        "sys.ps_setup_show_enabled", "sys.ps_setup_show_enabled_consumers", "sys.ps_setup_show_enabled_instruments",
        "sys.ps_statement_avg_latency_histogram", "mysql.rds_show_configuration",
    ]
}
