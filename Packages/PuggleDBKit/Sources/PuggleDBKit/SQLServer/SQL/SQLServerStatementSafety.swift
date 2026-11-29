import Foundation

/// What a read-only SQL Server connection refuses before anything is sent: statements that change data, structure,
/// permissions or the server, and EXEC of any procedure except SQL Server's own procedures that only read.
public enum SQLServerStatementSafety {
    /// The sentence that refuses a batch on a read-only connection ("This connection is read-only, so it can’t run
    /// UPDATE."), or nil when every statement in it only reads.
    public static func refusal(forBatch sql: String) -> String? {
        fatalError("SQLServerStatementSafety.refusal isn't built yet")
    }

    /// SQL Server's own procedures that only read, which a read-only connection may EXEC (in lower case; they may be
    /// written schema-qualified, `sys.sp_help`, in any case). Every other procedure is refused, since what it does
    /// can't be known. `sp_spaceused` is allowed except with `@updateusage = 'true'`, which updates the server's counts.
    public static let readOnlyProcedures: Set<String> = [
        "sp_column_privileges", "sp_columns", "sp_databases", "sp_datatype_info", "sp_depends", "sp_describe_first_result_set",
        "sp_describe_undeclared_parameters", "sp_fkeys", "sp_help", "sp_helpconstraint", "sp_helpdb", "sp_helpdbfixedrole", "sp_helpfile",
        "sp_helpfilegroup", "sp_helpindex", "sp_helplogins", "sp_helprole", "sp_helprolemember", "sp_helpserver", "sp_helpsort", "sp_helpsrvrole",
        "sp_helpsrvrolemember", "sp_helpstats", "sp_helptext", "sp_helptrigger", "sp_helpuser", "sp_lock", "sp_monitor", "sp_pkeys",
        "sp_readerrorlog", "sp_server_info", "sp_spaceused", "sp_special_columns", "sp_sproc_columns", "sp_statistics", "sp_stored_procedures",
        "sp_table_privileges", "sp_tables", "sp_who", "sp_who2", "xp_readerrorlog",
    ]
}
