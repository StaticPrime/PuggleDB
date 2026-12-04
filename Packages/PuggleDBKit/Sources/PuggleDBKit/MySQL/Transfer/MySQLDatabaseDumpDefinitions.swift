import Foundation

/// An object a dump makes again.
enum MySQLDatabaseDumpObject: Hashable, Sendable {
    case table(RelationalObjectRef)
    case view(RelationalObjectRef)
    /// A function or procedure (`kind` "FUNCTION" or "PROCEDURE").
    case routine(database: String, name: String, kind: String)
    case trigger(table: RelationalObjectRef, name: String)
    case event(database: String, name: String)
    /// A MariaDB sequence.
    case sequence(RelationalObjectRef)

    /// The database it’s in.
    var database: String {
        switch self {
        case .table(let ref), .view(let ref), .sequence(let ref): ref.database
        case .routine(let database, _, _), .event(let database, _): database
        case .trigger(let table, _): table.database
        }
    }

    /// `SHOW CREATE …`, which gives the statement that makes it.
    var showCreate: String {
        let name = switch self {
        case .table(let ref), .view(let ref), .sequence(let ref): ref.name
        case .routine(_, let name, _), .trigger(_, let name), .event(_, let name): name
        }
        return "SHOW CREATE " + keyword + " " + MySQLTransferSQL.qualifiedName(RelationalObjectRef(database: database, schema: "", name: name))
    }

    /// "shop.orders": how progress and issues name it.
    var displayName: String {
        switch self {
        case .table(let ref), .view(let ref), .sequence(let ref): ref.database + "." + ref.name
        case .routine(let database, let name, _), .event(let database, let name): database + "." + name
        case .trigger(let table, let name): table.database + "." + name
        }
    }

    /// The word its DROP takes: "TABLE", "VIEW", "FUNCTION", "PROCEDURE", "TRIGGER", "EVENT", "SEQUENCE".
    var keyword: String {
        switch self {
        case .table: "TABLE"
        case .view: "VIEW"
        case .routine(_, _, let kind): kind == "FUNCTION" ? "FUNCTION" : "PROCEDURE"
        case .trigger: "TRIGGER"
        case .event: "EVENT"
        case .sequence: "SEQUENCE"
        }
    }

    /// A routine’s, trigger’s or event’s body may hold statements, so it’s written between DELIMITER lines.
    var isCompound: Bool {
        switch self {
        case .routine, .trigger, .event: true
        case .table, .view, .sequence: false
        }
    }

    /// Its name as a DROP writes it (unqualified: a dump restores into the database it’s in).
    var dropName: String {
        switch self {
        case .table(let ref), .view(let ref), .sequence(let ref): MySQLTransferSQL.quote(ref.name)
        case .routine(_, let name, _), .trigger(_, let name), .event(_, let name): MySQLTransferSQL.quote(name)
        }
    }
}

/// Where a dump gets the statements that make an object.
protocol MySQLDatabaseDumpDefinitions: Sendable {
    /// The statements that make the object, each without its delimiter, read on the dump’s connection, whose default
    /// database is the object’s.
    func statements(for object: MySQLDatabaseDumpObject, on connection: any RelationalConnection) async throws -> [String]
}

/// The statements `SHOW CREATE` gives, as the server wrote them: on the dump’s own connection, so they’re written for the
/// settings the dump restores in, whatever the connection’s own (backticks though `sql_mode` has ANSI_QUOTES, TIMESTAMP
/// defaults in UTC), and never split again (a body made under NO_BACKSLASH_ESCAPES splits otherwise in another mode).
struct MySQLShownDefinitions: MySQLDatabaseDumpDefinitions {
    func statements(for object: MySQLDatabaseDumpObject, on connection: any RelationalConnection) async throws -> [String] {
        let what = "the \(object.keyword.lowercased()) \(TransferText.quoted(object.displayName, limit: 120))"
        return [try MySQLCreateStatement(result: try await connection.query(object.showCreate), what: what).text]
    }
}
