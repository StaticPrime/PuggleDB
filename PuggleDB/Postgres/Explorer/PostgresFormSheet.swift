import Foundation
import PuggleDBKit

/// The types offered for a column: the common ones, then the database's own (enums, domains…), any of which can be
/// typed over.
enum PostgresColumnTypes {
    static let common = ["bigint", "integer", "smallint", "numeric", "numeric(10,2)", "real", "double precision", "boolean", "text",
                         "varchar(255)", "char(1)", "uuid", "date", "time", "timestamp", "timestamptz", "interval", "jsonb", "json",
                         "bytea", "inet", "text[]", "integer[]"]

    /// The common types and the user types of the relation's database that are in `schema` or on the search path.
    static func load(in schema: String, database: String, connection: PostgresOpenConnection) async -> [String] {
        guard let session = connection.session else { return common }
        let own = (try? await PostgresCatalog.types(in: schema, database: database, session: session)) ?? []
        let names = own.filter { $0.kind != .base }.map(name)
        return common + names.filter { !common.contains($0) }
    }

    /// A user type as a column's definition writes it: `mood`, `"Order Status"`, `sales.mood`.
    static func name(of type: PGUserType) -> String {
        let name = PostgresSQL.quoteIdentifier(type.name)
        return type.schema == "public" ? name : PostgresSQL.quoteIdentifier(type.schema) + "." + name
    }

    /// The server's roles that can own things (not PostgreSQL's own pg_ roles), the session's user first.
    static func owners(connection: PostgresOpenConnection, database: String) async -> [String] {
        guard let session = connection.session else { return [] }
        let result = try? await session.query("SELECT rolname FROM pg_catalog.pg_roles WHERE rolname !~ '^pg_' ORDER BY rolname", in: database)
        let roles = result?.rows.compactMap { $0.first ?? nil } ?? []
        return [session.user] + roles.filter { $0 != session.user }
    }
}
