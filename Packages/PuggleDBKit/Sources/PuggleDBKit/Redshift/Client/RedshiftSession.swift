import Foundation

/// A signed-in Amazon Redshift cluster or Serverless workgroup: everything a `RelationalSession` does, with Redshift's
/// facts and its own kind of connection.
///
/// **A connection reaches one database.** Objects are `RelationalObjectRef(database:, schema:, name:)`; a pooled
/// connection to another database signs in again, and a console that switches databases reconnects.
///
/// **Running SQL:** `execute(_:parameters:in:)` and `run(_:parameters:in:options:)` borrow a pooled connection for one
/// call; `withConnection(to:_:)` lends one for several calls; `openRedshiftConnection(to:)` opens one for the caller to
/// keep (a console, an import). Statements that Redshift runs only on their own (VACUUM, CREATE DATABASE, ALTER TABLE
/// APPEND and others) go in a call of their own, outside a transaction block.
///
/// **Serverless bills every query**, so nothing here sends SQL that the person or a tool they opened didn't ask for: no
/// keep-alive or polling SQL.
public protocol RedshiftSession: RelationalSession {
    /// The profile the session signed in with.
    var profile: RedshiftProfile { get }

    /// A connection of its own, outside the pool, for the caller to keep and close: a console, an import, a restore.
    /// `openConnection(to:)` gives the same connection as a `RelationalConnection`.
    func openRedshiftConnection(to database: String) async throws -> any RedshiftConnection
}

extension RedshiftSession {
    /// The session reaches a Serverless workgroup, where every query is billed.
    public var isServerless: Bool { profile.deployment == .serverless }
}

/// One Amazon Redshift session, with what Redshift adds to a `RelationalConnection`.
///
/// A run sends its SQL in one request and reports each statement's result set (`.columns`, `.rows`, `.resultEnded`) or,
/// for a statement without one, exactly one `.rowsAffected`: its count ("3 rows inserted"), or 0 with Redshift's
/// command tag as it came ("ANALYZE SKIP", "VACUUM", "SET", "CREATE TABLE"). Then `.transactionStatus` follows when a
/// statement began or ended a transaction. A failing statement ends the run with its error as a `.message`, after the
/// INFO notices that came before it; when the error points at a character, it also gives that character's line and
/// column in the run's SQL. Columns carry their type as SQL writes it ("integer", "character varying(256)", "super");
/// rows are the server's text.
public protocol RedshiftConnection: RelationalConnection {
    /// The server's process ID for the session (`PG_BACKEND_PID()`): what running queries, locks and STV tables name it by.
    var processID: Int32 { get }
}
