import Foundation

/// An object a dump makes again.
enum MySQLDatabaseDumpObject: Hashable, Sendable {
    case table(RelationalObjectRef)
    case view(RelationalObjectRef)
    /// A function or procedure (`kind` "FUNCTION" or "PROCEDURE").
    case routine(database: String, name: String, kind: String)
    case trigger(table: RelationalObjectRef, name: String)
    case event(database: String, name: String)

    /// The target the scripting writes it for.
    var target: RelationalDefinitionTarget {
        switch self {
        case .table(let ref): .object(ref, .table)
        case .view(let ref): .object(ref, .view)
        case .routine(let database, let name, let kind):
            .routine(RelationalRoutine(database: database, schema: "", name: name, kind: kind == "FUNCTION" ? .function : .procedure, language: "SQL"))
        case .trigger(let table, let name): .trigger(table, name)
        case .event(let database, let name): .other(kind: "event", database: database, schema: "", name: name, parent: nil)
        }
    }

    /// "shop.orders": how progress and issues name it.
    var displayName: String {
        switch self {
        case .table(let ref), .view(let ref): ref.database + "." + ref.name
        case .routine(let database, let name, _), .event(let database, let name): database + "." + name
        case .trigger(let table, let name): table.database + "." + name
        }
    }

    /// The word its DROP takes: "TABLE", "VIEW", "FUNCTION", "PROCEDURE", "TRIGGER", "EVENT".
    var keyword: String {
        switch self {
        case .table: "TABLE"
        case .view: "VIEW"
        case .routine(_, _, let kind): kind == "FUNCTION" ? "FUNCTION" : "PROCEDURE"
        case .trigger: "TRIGGER"
        case .event: "EVENT"
        }
    }

    /// A routine’s, trigger’s or event’s body may hold statements, so it’s written between DELIMITER lines.
    var isCompound: Bool {
        switch self {
        case .routine, .trigger, .event: true
        case .table, .view: false
        }
    }

    /// Its name as a DROP writes it (unqualified: a dump restores into the database it’s in).
    var dropName: String {
        switch self {
        case .table(let ref), .view(let ref): MySQLTransferSQL.quote(ref.name)
        case .routine(_, let name, _), .trigger(_, let name), .event(_, let name): MySQLTransferSQL.quote(name)
        }
    }
}

/// Where a dump gets the statements that make an object.
protocol MySQLDatabaseDumpDefinitions: Sendable {
    /// The statements that make the object, each without its delimiter; DEFINER clauses kept only with `keepsDefiner`.
    func statements(for object: MySQLDatabaseDumpObject, keepsDefiner: Bool, session: any RelationalSession) async throws -> [String]
}

/// The statements the kind’s scripting writes (`RelationalScripting.script(.create, …)`, from `SHOW CREATE`), split by
/// the dialect: everything but `USE`, `DROP`, `SET` and `DELIMITER`, which the dump writes itself.
struct MySQLScriptedDefinitions: MySQLDatabaseDumpDefinitions {
    func statements(for object: MySQLDatabaseDumpObject, keepsDefiner: Bool, session: any RelationalSession) async throws -> [String] {
        guard let scripting = session.dialect as? any RelationalScripting else {
            throw TransferError("PuggleDB can’t script \(session.kind.displayName) objects yet.")
        }
        let options = RelationalScriptOptions(includeUse: false, checkExistence: false, includeExtendedProperties: true, includePermissions: false,
                                              includeIndexes: true, includeTriggers: false, includeStatistics: false, includeCollation: false,
                                              includeOwner: keepsDefiner, data: .none)
        let script = try await scripting.script(.create, for: object.target, options: options, session: session)
        let statements = Self.statements(in: script, dialect: session.dialect)
        guard !statements.isEmpty else {
            throw TransferError("PuggleDB couldn’t script \(object.displayName), so the dump would be missing it.")
        }
        return statements
    }

    /// The script’s statements that make the object.
    static func statements(in script: String, dialect: any RelationalDialect) -> [String] {
        dialect.statements(in: script).map { MySQLTransferSQL.trimmedStatement($0.text) }.filter { statement in
            guard !statement.isEmpty else { return false }
            return !["USE", "DROP", "SET", "DELIMITER", ""].contains(MySQLTransferSQL.firstWord(of: statement))
        }
    }
}
