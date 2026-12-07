import Foundation

// MARK: Context

/// Where a Snowflake session works: its database, schema, warehouse and role. Empty parts are the user's defaults, or
/// none (a session may have no warehouse, and then can't run anything that needs one).
public struct SnowflakeSessionContext: Hashable, Sendable, Codable {
    public var database: String
    public var schema: String
    public var warehouse: String
    public var role: String

    public init(database: String = "", schema: String = "", warehouse: String = "", role: String = "") {
        self.database = database
        self.schema = schema
        self.warehouse = warehouse
        self.role = role
    }
}

/// One part of a session's context to change with USE. Names are as SQL writes them: unquoted names fold to upper case,
/// so pass a name as Snowflake keeps it ("SALES", "My Db") and PuggleDB quotes it where it must.
public enum SnowflakeContextChange: Hashable, Sendable {
    /// `USE DATABASE`.
    case database(String)
    /// `USE SCHEMA`, in the session's database unless the name is qualified with `database`.
    case schema(String, database: String?)
    /// `USE WAREHOUSE`.
    case warehouse(String)
    /// `USE ROLE`.
    case role(String)
}

// MARK: Sessions and connections

/// A signed-in Snowflake account: everything a `RelationalSession` does, with Snowflake's facts and its own kind of
/// connection.
///
/// **Databases are Snowflake's databases** and objects are `RelationalObjectRef(database:, schema:, name:)`; SQL that
/// PuggleDB writes always names them fully (`DB.SCHEMA.NAME`), so a session's USE never changes what it means.
///
/// **Every connection is one Snowflake session** (its own USE context, transaction and variables). The session pools a
/// few for short work (the explorer, catalog reads, a table's pages): each is lent to one caller at a time, the pool
/// starts with one and signs in another only when work waits for one, and one given back in a transaction is closed
/// (which rolls it back). `openConnection` signs in a session of its own for each console, import or restore. Every one
/// works in `context`, which the window's pickers change.
public protocol SnowflakeSession: RelationalSession {
    /// The profile the session signed in with.
    var profile: SnowflakeProfile { get }
    /// The account's name as sign-ins give it: "MYORG-MYACCOUNT", "XY12345".
    var accountName: String { get }
    /// The context pooled connections work in and new connections start in: the profile's, the user's defaults for
    /// the parts it leaves empty, then what `setContext` chose.
    var context: SnowflakeSessionContext { get async }

    /// Changes the context of every pooled connection (each one as it's next lent) and of connections opened later. The
    /// first one is changed at once, so a warehouse or role that doesn't exist, or that the user may not use, throws the
    /// server's error and nothing changes.
    func setContext(_ context: SnowflakeSessionContext) async throws

    /// A connection of its own, outside the pool, for the caller to keep and close: a console, an import, a restore.
    /// `openConnection(to:)` gives the same connection as a `RelationalConnection`.
    func openSnowflakeConnection(to database: String) async throws -> any SnowflakeConnection
}

/// One Snowflake session, with what Snowflake adds to a `RelationalConnection`.
///
/// A run sends its SQL as one request (several statements run one by one) and reports each statement's result set
/// (`.columns`, `.rows`, `.resultEnded`) or count (`.rowsAffected`), then `.transactionStatus` when a statement began
/// or ended a transaction, and `.databaseChanged` when USE changed the database. A failing statement ends the run with
/// its error as a `.message` (`SnowflakeError` as the conveniences throw it). Columns carry their type as SQL writes it
/// (`NUMBER(38,0)`, `VARCHAR(16777216)`, `TIMESTAMP_NTZ(9)`); rows are canonical text.
public protocol SnowflakeConnection: RelationalConnection {
    /// Where the session works now, as Snowflake's last reply said.
    var context: SnowflakeSessionContext { get async }
    /// The query ID of the last statement the connection ran ("01b2c3d4-0000-…"), for query history and plans; nil before
    /// any.
    var lastQueryID: String? { get async }

    /// Changes one part of the session's context with USE. Throws the server's error when the object doesn't exist or the
    /// role may not use it.
    func use(_ change: SnowflakeContextChange) async throws

    /// Runs one statement once for each row of values, sent together with Snowflake's array binding (the fast way to load
    /// many rows), and returns the rows it changed. `types` are the parameters' types as SQL writes them
    /// (`RelationalColumnType.name`, "NUMBER(38,2)", "TIMESTAMP_TZ"), one per `?`; values are canonical text, nil for NULL.
    func executeMany(_ sql: String, types: [RelationalColumnType], rows: [RelationalRow]) async throws -> Int

    /// Sends one statement without waiting for it to end (Snowflake runs it on), and returns its query ID. Throws the
    /// server's error when Snowflake refuses it at once.
    func submit(_ sql: String, parameters: [RelationalParameter]) async throws -> String

    /// A query's result by its ID (a submitted statement's, or one from query history), once it has ended, polled while
    /// it runs: its events as a run gives them.
    func result(ofQuery queryID: String, options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error>
}
