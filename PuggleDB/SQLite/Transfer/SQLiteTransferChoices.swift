import Foundation
import PuggleDBKit

extension RelationalTransferChoices {
    /// SQLite's: the types an imported table's columns are given (each keeps its values by its affinity), no server
    /// versions, schemas or server database, the catalog's objects for Generate Scripts, the Kit's bulk load and the
    /// shared runner for Run SQL File… (on a connection of its own, one statement at a time), and AUTOINCREMENT.
    static let sqlite = RelationalTransferChoices(
        columnTypes: ["INTEGER", "REAL", "NUMERIC", "DECIMAL(18,2)", "BOOLEAN", "DATE", "DATETIME", "TEXT", "JSON", "BLOB"],
        serverVersions: [], defaultSchema: "", serverDatabase: "", importSupport: SQLiteTableImportSupport(),
        transactionNote: "Without one transaction, each statement is kept as it runs. A script that begins and commits its own (a dump does), and "
            + "VACUUM, ATTACH and DETACH, which can’t run inside one, need it off.",
        copyNote: "Each table is made from its own CREATE TABLE, with its keys, checks, AUTOINCREMENT and indexes, and foreign keys to tables "
            + "copied too, pointing at their copies; full-text and R*Tree tables are made again with their module, and a view becomes a table "
            + "of its rows; triggers stay behind. Rows go from table to table in one statement when the copy’s connection reaches the source’s "
            + "file, and are read as SQL values otherwise.",
        identityName: "AUTOINCREMENT")
}

/// What SQLite adds to the Import sheet: how its rows go in.
nonisolated struct SQLiteTableImportSupport: RelationalImportSupport {
    @MainActor
    func bulkLoadNote(on connection: RelationalOpenConnection) async -> String? {
        "Rows go in with one INSERT, prepared once and run for each row behind a savepoint: a part with a row SQLite refuses is taken back, "
            + "and sent again in smaller parts to find it."
    }
}
