import Foundation
import PuggleDBKit

extension RelationalTransferChoices {
    /// Snowflake's: the types a new table's columns can be given, no server versions, PUBLIC for a new table's schema, the
    /// catalog's objects for Generate Scripts (GET_DDL's statements), the Kit's bulk load by array binding, the shared
    /// runner for Run SQL File… (one statement at a time), and AUTOINCREMENT.
    static let snowflake = RelationalTransferChoices(
        columnTypes: ["NUMBER(38,0)", "NUMBER(18,2)", "FLOAT", "BOOLEAN", "DATE", "TIME", "TIMESTAMP_NTZ", "TIMESTAMP_TZ", "VARCHAR", "BINARY", "VARIANT"],
        serverVersions: [], defaultSchema: "PUBLIC", serverDatabase: "", importSupport: SnowflakeTableImportSupport(),
        transactionNote: "Without one transaction, each statement is kept as it runs. Snowflake commits CREATE, ALTER, DROP and other DDL statements "
            + "on their own, even inside one.",
        copyNote: "Each table is made with its columns, defaults, AUTOINCREMENT and keys (which Snowflake records but doesn’t enforce). Between "
            + "databases of one account, rows go from table to table in one INSERT … SELECT inside Snowflake; from another account they’re read "
            + "and sent with array binding.",
        identityName: "AUTOINCREMENT")
}

/// What Snowflake adds to the Import sheet: how its rows go in.
nonisolated struct SnowflakeTableImportSupport: RelationalImportSupport {
    @MainActor
    func bulkLoadNote(on connection: RelationalOpenConnection) async -> String? {
        "Rows go in with one INSERT sent with Snowflake’s array binding, up to 10,000 rows a request. A table with VARIANT, OBJECT, ARRAY, "
            + "GEOGRAPHY, GEOMETRY or VECTOR columns takes INSERT statements that convert its values instead."
    }
}
