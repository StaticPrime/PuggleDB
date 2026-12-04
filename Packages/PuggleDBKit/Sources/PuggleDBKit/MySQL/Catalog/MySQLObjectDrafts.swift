import Foundation

/// A view as a New View or Edit View form describes it. The statement makes a new one for whoever runs it
/// (`DEFINER = CURRENT_USER`), which needs no SET_USER_ID or SET_ANY_DEFINER, and an existing one for its definer, whose
/// rights it goes on running with.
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
    /// The account the view is made for, which it runs as with `SQL SECURITY DEFINER`: "admin@%"; nil for whoever runs the
    /// statement.
    public var definer: String?

    public init(view: RelationalObjectRef, algorithm: String = "UNDEFINED", securityType: String = "DEFINER", columns: [String] = [], query: String,
                checkOption: String = "NONE", replaces: Bool = false, definer: String? = nil) {
        self.view = view
        self.algorithm = algorithm
        self.securityType = securityType
        self.columns = columns
        self.query = query
        self.checkOption = checkOption
        self.replaces = replaces
        self.definer = definer
    }

    /// A draft of an existing view, for an edit, from its details: its given column names and its definer kept.
    public init(_ details: MySQLTableDetails) {
        let view = details.view ?? MySQLViewInfo()
        var query = view.query
        var checkOption = view.checkOption
        for option in ["CASCADED", "LOCAL"] where query.hasSuffix(" WITH \(option) CHECK OPTION") {
            query = String(query.dropLast(" WITH \(option) CHECK OPTION".count))
            checkOption = option
        }
        self.init(view: details.details.object.ref, algorithm: view.algorithm, securityType: view.securityType,
                  columns: MySQLCreateStatement(text: details.createStatement).viewColumns, query: query, checkOption: checkOption, replaces: true,
                  definer: view.definer.isEmpty ? nil : view.definer)
    }

    /// `CREATE [OR REPLACE] ALGORITHM=… DEFINER = … SQL SECURITY … VIEW … AS … [WITH … CHECK OPTION]`, made for its definer,
    /// or for CURRENT_USER.
    public var statement: String {
        var text = "CREATE " + (replaces ? "OR REPLACE " : "") + "ALGORITHM = " + algorithm.uppercased() + " DEFINER = " + definerAccount + " SQL SECURITY "
            + securityType.uppercased() + " VIEW " + MySQLCatalogText.qualified(view)
        if !columns.isEmpty { text += " (" + columns.map(MySQLCatalogText.quote).joined(separator: ", ") + ")" }
        text += " AS " + MySQLCreateStatement.withoutSemicolon(query)
        let option = checkOption.uppercased()
        if option == "LOCAL" || option == "CASCADED" { text += " WITH \(option) CHECK OPTION" }
        return text
    }

    /// The definer as a statement names it: `` `admin`@`%` `` (the host is what follows the last `@`), or CURRENT_USER.
    private var definerAccount: String {
        guard let definer, let at = definer.unicodeScalars.lastIndex(of: "@") else { return "CURRENT_USER" }
        return MySQLCatalogText.account(user: String(definer.unicodeScalars[..<at]), host: String(definer.unicodeScalars[at...].dropFirst()))
    }
}

/// A procedure or function as a New Routine or Edit Routine form describes it, made for whoever runs the statement.
public struct MySQLRoutineDraft: Hashable, Sendable {
    /// A parameter list as the server has it written, comments included, with the parameters it reads as.
    public struct WrittenParameters: Hashable, Sendable {
        /// The text between the parentheses.
        public var text: String
        /// What it reads as.
        public var parameters: [MySQLRoutineParameter]

        public init(text: String, parameters: [MySQLRoutineParameter]) {
            self.text = text
            self.parameters = parameters
        }
    }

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
    /// An existing routine’s parameter list as it’s written: the statement keeps it (and its comments) as long as
    /// `parameters` are the ones it reads as.
    public var written: WrittenParameters?

    public init(database: String, name: String, kind: RelationalRoutine.Kind = .procedure, parameters: [MySQLRoutineParameter] = [], returns: String = "int",
                isDeterministic: Bool = false, dataAccess: String = "CONTAINS SQL", securityType: String = "DEFINER", comment: String = "", body: String,
                written: WrittenParameters? = nil) {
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
        self.written = written
    }

    /// `CREATE DEFINER = CURRENT_USER PROCEDURE …(IN a int, …) … body` or `… FUNCTION …(a int) RETURNS … body`, one
    /// statement however many semicolons its body holds (scripts put DELIMITER lines around it).
    public func statement(server: MySQLServerInfo?) -> String {
        header(server: server) + MySQLCreateStatement.withoutSemicolon(body)
    }

    /// The statement up to its body: its name, parameters, return type and characteristics, ending with a line break.
    /// Body text after it reads as it does in the statement, so an editor can color and complete it.
    public func header(server: MySQLServerInfo?) -> String {
        header(server: server, name: name, ifNotExists: false)
    }

    /// The header of a statement that makes the routine as `name`, or makes nothing while one of that name is there.
    func header(server: MySQLServerInfo?, name: String, ifNotExists: Bool) -> String {
        let isProcedure = kind == .procedure
        var lines = ["CREATE DEFINER = CURRENT_USER " + (isProcedure ? "PROCEDURE " : "FUNCTION ") + (ifNotExists ? "IF NOT EXISTS " : "")
            + MySQLCatalogText.qualified(database, name) + "(" + parameterList + ")" + (isProcedure ? "" : " RETURNS " + returns)]
        if !comment.isEmpty { lines.append("COMMENT " + MySQLCatalogText.scriptLiteral(comment, noBackslashEscapes: MySQLCatalogText.noBackslashEscapes(server))) }
        lines.append(isDeterministic ? "DETERMINISTIC" : "NOT DETERMINISTIC")
        lines.append(dataAccess.uppercased())
        lines.append("SQL SECURITY " + securityType.uppercased())
        return lines.joined(separator: "\n") + "\n"
    }

    /// The parameters as the statement lists them: as they’re written, while they’re still the ones the list reads as
    /// (with a line break after them when a comment could end their last line).
    var parameterList: String {
        if let written, written.parameters == parameters {
            let lastLine = written.text.components(separatedBy: "\n").last ?? ""
            return written.text + (lastLine.contains("--") || MySQLQuoting.contains("#", in: lastLine) ? "\n" : "")
        }
        return parameters.sorted { $0.position < $1.position }.map { parameter in
            [kind == .procedure ? (parameter.mode ?? "IN") : nil, parameter.name.map(MySQLCatalogText.quote), parameter.type].compactMap { $0 }.joined(separator: " ")
        }.joined(separator: ", ")
    }

    /// Why MySQL wouldn’t take the routine as drafted, in a sentence; nil when there’s nothing to say before it’s sent.
    public func problem(server: MySQLServerInfo?) -> String? {
        let what = kind == .procedure ? "procedure" : "function"
        if let problem = MySQLStoredProgramText.nameProblem(name, of: what, server: server) ?? MySQLQuoting.commentProblem(comment, server: server) {
            return problem
        }
        // Names are compared as they are (forms trim what’s typed): a parameter that begins with a space is another than the one
        // without it.
        let names = parameters.map { $0.name ?? "" }
        if names.contains(where: { $0.allSatisfy(\.isWhitespace) }) { return "Enter each parameter’s name." }
        if names.contains(where: { $0.count > 64 }) { return "\(mySQLOrMariaDB(server)) names are at most 64 characters long." }
        if parameters.contains(where: { $0.type.trimmingCharacters(in: .whitespaces).isEmpty }) { return "Enter each parameter’s type." }
        var seen: Set<String> = []
        if let twice = names.first(where: { !seen.insert($0.lowercased()).inserted }) { return "Two parameters are named “\(twice)”." }
        if kind != .procedure, returns.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter the type of the value the function returns." }
        return MySQLStoredProgramText.bodyProblem(body, after: "CREATE PROCEDURE p()\n", of: what, returns: kind != .procedure, server: server)
    }

    /// ALTER PROCEDURE or ALTER FUNCTION, when the draft differs from `old` only in what MySQL changes in place (the
    /// comment, the data it says it reads or changes, and whose privileges it runs with); nil when it has to be made
    /// again, or when nothing differs.
    public func alterStatement(from old: MySQLRoutineDraft, server: MySQLServerInfo?) -> String? {
        var same = old
        same.comment = comment
        same.dataAccess = dataAccess
        same.securityType = securityType
        guard same == self, old != self else { return nil }
        if comment != old.comment, let problem = MySQLQuoting.commentProblem(comment, server: server) { return MySQLDDLStatements.refusal(problem) }
        var words = ["ALTER " + (kind == .procedure ? "PROCEDURE " : "FUNCTION ") + MySQLCatalogText.qualified(database, name)]
        if comment != old.comment {
            words.append("COMMENT " + MySQLCatalogText.scriptLiteral(comment, noBackslashEscapes: MySQLCatalogText.noBackslashEscapes(server)))
        }
        if dataAccess != old.dataAccess { words.append(dataAccess.uppercased()) }
        if securityType != old.securityType { words.append("SQL SECURITY " + securityType.uppercased()) }
        return words.joined(separator: " ")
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
        header + MySQLCreateStatement.withoutSemicolon(body)
    }

    /// The statement up to its body, ending with a line break. Body text after it reads as it does in the statement.
    public var header: String { header(name: name, ifNotExists: false) }

    /// The header of a statement that makes the trigger as `name`, or makes nothing while one of that name is there.
    func header(name: String, ifNotExists: Bool) -> String {
        "CREATE DEFINER = CURRENT_USER TRIGGER " + (ifNotExists ? "IF NOT EXISTS " : "") + MySQLCatalogText.qualified(table.database, name) + " "
            + timing.uppercased() + " " + event.uppercased() + " ON " + MySQLCatalogText.qualified(table) + " FOR EACH ROW" + orderClause + "\n"
    }

    /// ` FOLLOWS …` or ` PRECEDES …`; empty for a trigger that fires after the others.
    var orderClause: String {
        switch order {
        case .follows(let trigger)?: " FOLLOWS " + MySQLCatalogText.quote(trigger)
        case .precedes(let trigger)?: " PRECEDES " + MySQLCatalogText.quote(trigger)
        case nil: ""
        }
    }

    /// Why MySQL wouldn’t take the trigger as drafted, in a sentence; nil when there’s nothing to say before it’s sent.
    public func problem(server: MySQLServerInfo?) -> String? {
        if table.name.isEmpty { return "Choose the table the trigger is on." }
        if let problem = MySQLStoredProgramText.nameProblem(name, of: "trigger", server: server) { return problem }
        return MySQLStoredProgramText.bodyProblem(body, after: "CREATE TRIGGER t BEFORE INSERT ON t FOR EACH ROW\n", of: "trigger", returns: false, server: server)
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

    /// Why MySQL can’t make the event as drafted (its name or its comment), in a sentence; nil when it can.
    public var problem: String? { problem(server: nil) }

    /// `problem`, naming the server the sentence is about.
    public func problem(server: MySQLServerInfo?) -> String? {
        MySQLStoredProgramText.nameProblem(name, of: "event", server: server) ?? MySQLQuoting.commentProblem(comment, server: server)
    }

    /// `ALTER EVENT … ENABLE` or `DISABLE`, for turning an event on or off without making it again.
    public static func enable(_ enabled: Bool, database: String, name: String) -> String {
        "ALTER EVENT " + MySQLCatalogText.qualified(database, name) + (enabled ? " ENABLE" : " DISABLE")
    }
}

extension MySQLDialect {
    /// CREATE VIEW (or CREATE OR REPLACE VIEW) for a draft.
    public func createView(_ draft: MySQLViewDraft) -> [String] {
        MySQLDDLStatements.naming([draft.view.name] + draft.columns, server: server) { [draft.statement] }
    }

    /// CREATE PROCEDURE or CREATE FUNCTION for a draft (one statement, its body whole).
    public func createRoutine(_ draft: MySQLRoutineDraft) -> [String] {
        MySQLDDLStatements.naming([draft.name], comments: [draft.comment], server: server) { [draft.statement(server: server)] }
    }

    /// CREATE TRIGGER for a draft.
    public func createTrigger(_ draft: MySQLTriggerDraft) -> [String] {
        MySQLDDLStatements.naming(draft.name, server: server) { [draft.statement] }
    }

    /// CREATE EVENT for a draft.
    public func createEvent(_ draft: MySQLEventDraft) -> [String] {
        MySQLDDLStatements.naming([draft.name], comments: [draft.comment], server: server) { [draft.statement(server: server)] }
    }
}
