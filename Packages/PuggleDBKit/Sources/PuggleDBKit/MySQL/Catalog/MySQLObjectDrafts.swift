import Foundation

/// A view as a New View or Edit View form describes it. The statement makes it for whoever runs it
/// (`DEFINER = CURRENT_USER`), which needs no SET_USER_ID or SET_ANY_DEFINER.
public struct MySQLViewDraft: Hashable, Sendable {
    public var view: RelationalObjectRef
    /// "UNDEFINED", "MERGE" or "TEMPTABLE".
    public var algorithm: String
    /// "DEFINER" or "INVOKER": whose rights the view runs with.
    public var securityType: String
    /// The view’s column names, when they aren’t the query’s; empty for the query’s own.
    public var columns: [String]
    /// The SELECT, as written.
    public var query: String
    /// "NONE", "LOCAL" or "CASCADED": whether writes through the view must satisfy its WHERE.
    public var checkOption: String
    /// CREATE OR REPLACE, for an edit.
    public var replaces: Bool

    public init(view: RelationalObjectRef, algorithm: String = "UNDEFINED", securityType: String = "DEFINER", columns: [String] = [], query: String,
                checkOption: String = "NONE", replaces: Bool = false) {
        self.view = view
        self.algorithm = algorithm
        self.securityType = securityType
        self.columns = columns
        self.query = query
        self.checkOption = checkOption
        self.replaces = replaces
    }

    /// A draft of an existing view, for an edit, from its details.
    public init(_ details: MySQLTableDetails) {
        let view = details.view ?? MySQLViewInfo()
        var query = view.query
        var checkOption = view.checkOption
        for option in ["CASCADED", "LOCAL"] where query.hasSuffix(" WITH \(option) CHECK OPTION") {
            query = String(query.dropLast(" WITH \(option) CHECK OPTION".count))
            checkOption = option
        }
        self.init(view: details.details.object.ref, algorithm: view.algorithm, securityType: view.securityType, query: query, checkOption: checkOption,
                  replaces: true)
    }

    /// `CREATE [OR REPLACE] ALGORITHM=… DEFINER = CURRENT_USER SQL SECURITY … VIEW … AS … [WITH … CHECK OPTION]`.
    public var statement: String {
        var text = "CREATE " + (replaces ? "OR REPLACE " : "") + "ALGORITHM = " + algorithm.uppercased() + " DEFINER = CURRENT_USER SQL SECURITY "
            + securityType.uppercased() + " VIEW " + MySQLCatalogText.qualified(view)
        if !columns.isEmpty { text += " (" + columns.map(MySQLCatalogText.quote).joined(separator: ", ") + ")" }
        text += " AS " + MySQLCreateStatement.withoutSemicolon(query)
        let option = checkOption.uppercased()
        if option == "LOCAL" || option == "CASCADED" { text += " WITH \(option) CHECK OPTION" }
        return text
    }
}

/// A procedure or function as a New Routine form describes it, made for whoever runs the statement.
public struct MySQLRoutineDraft: Hashable, Sendable {
    public var database: String
    public var name: String
    public var kind: RelationalRoutine.Kind
    /// The parameters in order; a function’s are always IN, so their `mode` is ignored.
    public var parameters: [MySQLRoutineParameter]
    /// What a function returns ("int", "varchar(20)"); ignored for a procedure.
    public var returns: String
    public var isDeterministic: Bool
    /// "CONTAINS SQL", "NO SQL", "READS SQL DATA" or "MODIFIES SQL DATA".
    public var dataAccess: String
    /// "DEFINER" or "INVOKER".
    public var securityType: String
    public var comment: String
    /// The body as written: one statement, or a `BEGIN … END` block.
    public var body: String

    public init(database: String, name: String, kind: RelationalRoutine.Kind = .procedure, parameters: [MySQLRoutineParameter] = [], returns: String = "int",
                isDeterministic: Bool = false, dataAccess: String = "CONTAINS SQL", securityType: String = "DEFINER", comment: String = "", body: String) {
        self.database = database
        self.name = name
        self.kind = kind
        self.parameters = parameters
        self.returns = returns
        self.isDeterministic = isDeterministic
        self.dataAccess = dataAccess
        self.securityType = securityType
        self.comment = comment
        self.body = body
    }

    /// `CREATE DEFINER = CURRENT_USER PROCEDURE …(IN a int, …) … body` or `… FUNCTION …(a int) RETURNS … body`, one
    /// statement however many semicolons its body holds (scripts put DELIMITER lines around it).
    public func statement(server: MySQLServerInfo?) -> String {
        let isProcedure = kind == .procedure
        let parameterList = parameters.sorted { $0.position < $1.position }.map { parameter in
            [isProcedure ? (parameter.mode ?? "IN") : nil, parameter.name.map(MySQLCatalogText.quote), parameter.type].compactMap { $0 }.joined(separator: " ")
        }.joined(separator: ", ")
        var lines = ["CREATE DEFINER = CURRENT_USER " + (isProcedure ? "PROCEDURE " : "FUNCTION ") + MySQLCatalogText.qualified(database, name)
            + "(" + parameterList + ")" + (isProcedure ? "" : " RETURNS " + returns)]
        if !comment.isEmpty { lines.append("COMMENT " + MySQLCatalogText.scriptLiteral(comment, noBackslashEscapes: MySQLCatalogText.noBackslashEscapes(server))) }
        lines.append(isDeterministic ? "DETERMINISTIC" : "NOT DETERMINISTIC")
        lines.append(dataAccess.uppercased())
        lines.append("SQL SECURITY " + securityType.uppercased())
        lines.append(MySQLCreateStatement.withoutSemicolon(body))
        return lines.joined(separator: "\n")
    }
}

/// A trigger as a New Trigger form describes it, made for whoever runs the statement.
public struct MySQLTriggerDraft: Hashable, Sendable {
    /// Where it fires among the table’s triggers of the same timing and event.
    public enum Order: Hashable, Sendable {
        /// After this trigger (`FOLLOWS`).
        case follows(String)
        /// Before this trigger (`PRECEDES`).
        case precedes(String)
    }

    public var table: RelationalObjectRef
    public var name: String
    /// "BEFORE" or "AFTER".
    public var timing: String
    /// "INSERT", "UPDATE" or "DELETE".
    public var event: String
    /// Where it fires among the table’s other triggers; nil for after them all.
    public var order: Order?
    /// The body as written: one statement, or a `BEGIN … END` block.
    public var body: String

    public init(table: RelationalObjectRef, name: String, timing: String = "BEFORE", event: String = "INSERT", order: Order? = nil, body: String) {
        self.table = table
        self.name = name
        self.timing = timing
        self.event = event
        self.order = order
        self.body = body
    }

    /// `CREATE DEFINER = CURRENT_USER TRIGGER … BEFORE INSERT ON … FOR EACH ROW [FOLLOWS …] body`.
    public var statement: String {
        var text = "CREATE DEFINER = CURRENT_USER TRIGGER " + MySQLCatalogText.qualified(table.database, name) + " " + timing.uppercased() + " "
            + event.uppercased() + " ON " + MySQLCatalogText.qualified(table) + " FOR EACH ROW"
        switch order {
        case .follows(let trigger)?: text += " FOLLOWS " + MySQLCatalogText.quote(trigger)
        case .precedes(let trigger)?: text += " PRECEDES " + MySQLCatalogText.quote(trigger)
        case nil: break
        }
        return text + "\n" + MySQLCreateStatement.withoutSemicolon(body)
    }
}

/// An event as a New Event form describes it, made for whoever runs the statement.
public struct MySQLEventDraft: Hashable, Sendable {
    public var database: String
    public var name: String
    public var schedule: MySQLEventSchedule
    /// It stays after its last run (`ON COMPLETION PRESERVE`).
    public var preservesOnCompletion: Bool
    public var isEnabled: Bool
    public var comment: String
    /// The body as written: one statement, or a `BEGIN … END` block.
    public var body: String

    public init(database: String, name: String, schedule: MySQLEventSchedule, preservesOnCompletion: Bool = false, isEnabled: Bool = true,
                comment: String = "", body: String) {
        self.database = database
        self.name = name
        self.schedule = schedule
        self.preservesOnCompletion = preservesOnCompletion
        self.isEnabled = isEnabled
        self.comment = comment
        self.body = body
    }

    /// `CREATE DEFINER = CURRENT_USER EVENT … ON SCHEDULE … ON COMPLETION … ENABLE|DISABLE [COMMENT …] DO body`.
    public func statement(server: MySQLServerInfo?) -> String {
        var lines = ["CREATE DEFINER = CURRENT_USER EVENT " + MySQLCatalogText.qualified(database, name), "ON SCHEDULE " + schedule.clause,
                     "ON COMPLETION " + (preservesOnCompletion ? "PRESERVE" : "NOT PRESERVE"), isEnabled ? "ENABLE" : "DISABLE"]
        if !comment.isEmpty { lines.append("COMMENT " + MySQLCatalogText.scriptLiteral(comment, noBackslashEscapes: MySQLCatalogText.noBackslashEscapes(server))) }
        lines.append("DO " + MySQLCreateStatement.withoutSemicolon(body))
        return lines.joined(separator: "\n")
    }

    /// `ALTER EVENT … ENABLE` or `DISABLE`, for turning an event on or off without making it again.
    public static func enable(_ enabled: Bool, database: String, name: String) -> String {
        "ALTER EVENT " + MySQLCatalogText.qualified(database, name) + (enabled ? " ENABLE" : " DISABLE")
    }
}

extension MySQLDialect {
    /// CREATE VIEW (or CREATE OR REPLACE VIEW) for a draft.
    public func createView(_ draft: MySQLViewDraft) -> [String] {
        [draft.statement]
    }

    /// CREATE PROCEDURE or CREATE FUNCTION for a draft (one statement, its body whole).
    public func createRoutine(_ draft: MySQLRoutineDraft) -> [String] {
        [draft.statement(server: server)]
    }

    /// CREATE TRIGGER for a draft.
    public func createTrigger(_ draft: MySQLTriggerDraft) -> [String] {
        [draft.statement]
    }

    /// CREATE EVENT for a draft.
    public func createEvent(_ draft: MySQLEventDraft) -> [String] {
        [draft.statement(server: server)]
    }
}
