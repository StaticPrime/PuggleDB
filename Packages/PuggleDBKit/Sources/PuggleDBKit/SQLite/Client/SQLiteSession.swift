import Foundation

// MARK: Sessions and connections

/// An open SQLite database file: everything a `RelationalSession` does, with SQLite's facts and its own kind of
/// connection.
///
/// **Databases are SQLite's schema names**: `main` (the file), `temp`, and each attached database's name (`archive`).
/// `databases()` lists them (`temp` as a system one), `defaultDatabase` is `main`, and an object in one is
/// `RelationalObjectRef(database: schemaName, schema: "", name: …)`: SQLite has no schemas inside a database. Every
/// connection sees every attached database, so the database a connection is opened "to" picks no file: it's only the
/// connection's `database`, the one its explorer or console works in.
///
/// Connections: the session pools a few for short work (the explorer, catalog reads, a table's pages), each lent to one
/// caller at a time (one given back in a transaction is closed, which rolls it back), and opens one of its own for each
/// `openConnection` (a console, an import, a restore), all on the same file and with the profile's settings (busy
/// timeout, foreign keys, read-only, attachments). Each runs on a serial executor of its own. In WAL mode readers go on
/// beside a writer; otherwise a writer waits for readers, up to the busy timeout. A connection's temporary tables are
/// its own: `temp` on the explorer's connections never shows a console's.
///
/// The session keeps PuggleDB's access to the file (its security scope, and the folder's when the profile has one) for
/// as long as it's open.
public protocol SQLiteSession: RelationalSession {
    /// The profile the session opened, with a refreshed bookmark when the one it had was stale (the app saves it back
    /// when it differs from the saved one).
    var profile: SQLiteProfile { get }
    /// The database file, where its bookmark found it.
    var fileURL: URL { get }
    /// SQLite's own version, the bundled library's: "3.54.1".
    var sqliteVersion: String { get }
    /// The databases attached to every connection, in order.
    var attachments: [SQLiteAttachment] { get async }

    /// Attaches another database file to every connection the session has, and every one it opens later
    /// (`ATTACH DATABASE … AS schemaName`), keeping PuggleDB's access to the file while it's attached. Throws
    /// `SQLiteError` (a name in use, a file that isn't a SQLite database, no access).
    func attach(_ attachment: SQLiteAttachment) async throws

    /// Detaches an attached database from every connection.
    func detach(_ schemaName: String) async throws

    /// A connection of its own, outside the session's shared one, for the caller to keep and close: a console, an
    /// import, a restore. `openConnection(to:)` gives the same connection as a `RelationalConnection`.
    func openSQLiteConnection(to database: String) async throws -> any SQLiteConnection
}

/// One connection to a SQLite database (one `sqlite3` handle), with what SQLite adds to a `RelationalConnection`.
///
/// A run prepares its SQL statement by statement and reports each one's result set (`.columns`, `.rows`,
/// `.resultEnded`) or changes (`.rowsAffected`), then `.transactionStatus` when a statement began or ended a
/// transaction. A failing statement ends the run with its error as a `.message`. Columns carry their declared type
/// (`RelationalColumnType.name`, "" for an expression) and, for a table's columns, their origin.
public protocol SQLiteConnection: RelationalConnection {
    /// The rowid of the last row an INSERT put in on this connection (`sqlite3_last_insert_rowid`); 0 before any.
    var lastInsertRowID: Int64 { get async }
    /// Rows changed by INSERT, UPDATE and DELETE statements on this connection since it opened (`sqlite3_total_changes64`).
    var totalChanges: Int64 { get async }
    /// No transaction is open: each statement commits by itself (`sqlite3_get_autocommit`).
    var isAutocommit: Bool { get async }

    /// Runs one statement once for each row of parameters, prepared once (the fast way to load many rows: inside a
    /// transaction the caller opens), and returns the rows changed. A throw stops it at the failing row, whose index is
    /// in the error's detail.
    func executeMany(_ sql: String, parameterRows: [[RelationalParameter]]) async throws -> Int

    /// Prepares SQL statement by statement with SQLite's scan status collected, for plans: each statement's steps as
    /// EXPLAIN QUERY PLAN lists them, with the planner's estimates. With `running`, each statement also runs to its end
    /// (its rows read, up to `options.maxRows` kept) and its steps say what SQLite counted (loops, rows, cycles), behind
    /// a savepoint that's rolled back to afterwards, so nothing it changes stays; a statement that begins or ends a
    /// transaction is refused. A failing statement ends the measurement with its error as the last event. Throws
    /// `CancellationError` when stopped.
    func measure(_ sql: String, parameters: [RelationalParameter], running: Bool, options: RelationalExecuteOptions) async throws -> SQLiteMeasurement

    /// Copies one database of the connection (`main`, `temp` or an attached one) into a new file at `path`, which mustn't
    /// exist, with SQLite's backup API, reporting pages copied out of the database's pages as it goes. The file is
    /// written without a journal, so a copy that fails or is stopped (`CancellationError`) leaves it unfinished: write
    /// it somewhere of your own and move it into place afterwards (`SQLiteBackup` does).
    func backup(_ schema: String, toPath path: String, progress: @escaping @Sendable (_ copied: Int, _ total: Int) -> Void) async throws
}
