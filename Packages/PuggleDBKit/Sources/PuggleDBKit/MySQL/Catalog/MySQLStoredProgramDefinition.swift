import Foundation

// MARK: Definitions

/// A procedure or function as the server has it, for an Edit form: its draft, read from `SHOW CREATE`, and what the
/// server keeps with it that a draft doesn’t hold.
public struct MySQLRoutineDefinition: Hashable, Sendable {
    /// Its name, parameters with their kinds, return type, characteristics and body, as they’re written.
    public var draft: MySQLRoutineDraft
    /// The account it was made for: "admin@%".
    public var definer: String
    /// The `sql_mode` it was made under, which it runs with.
    public var sqlMode: String
    /// The `collation_connection` it was made under, which its literals compare with; nil when the server didn’t say.
    public var collation: String?
    /// `SHOW CREATE PROCEDURE` (or `FUNCTION`) as the server wrote it, its DEFINER included, without a closing semicolon.
    public var createStatement: String
    /// The privileges granted on the routine itself, which go when it’s dropped; nil when the account can’t see them.
    public var grants: [MySQLGrant]?

    public init(draft: MySQLRoutineDraft, definer: String = "", sqlMode: String = "", collation: String? = nil, createStatement: String = "",
                grants: [MySQLGrant]? = nil) {
        self.draft = draft
        self.definer = definer
        self.sqlMode = sqlMode
        self.collation = collation
        self.createStatement = createStatement
        self.grants = grants
    }

    /// The routine, as the explorer and scripts name it.
    public var routine: RelationalRoutine {
        RelationalRoutine(database: draft.database, schema: "", name: draft.name, routineID: draft.kind == .procedure ? "PROCEDURE" : "FUNCTION", kind: draft.kind)
    }
}

/// A trigger as the server has it, for an Edit form: its draft (with the trigger it fires after, or before, so its place
/// stays), and what the server keeps with it that a draft doesn’t hold.
public struct MySQLTriggerDefinition: Hashable, Sendable {
    public var draft: MySQLTriggerDraft
    /// The account it was made for: "admin@%".
    public var definer: String
    /// The `sql_mode` it was made under, which it runs with.
    public var sqlMode: String
    /// The `collation_connection` it was made under, which its literals compare with; nil when the server didn’t say.
    public var collation: String?
    /// `SHOW CREATE TRIGGER` as the server wrote it, its DEFINER included, without a closing semicolon.
    public var createStatement: String
    /// The table’s other triggers, in firing order.
    public var others: [MySQLTriggerInfo]

    public init(draft: MySQLTriggerDraft, definer: String = "", sqlMode: String = "", collation: String? = nil, createStatement: String = "",
                others: [MySQLTriggerInfo] = []) {
        self.draft = draft
        self.definer = definer
        self.sqlMode = sqlMode
        self.collation = collation
        self.createStatement = createStatement
        self.others = others
    }
}

extension MySQLCatalogReader {
    /// A procedure or function as the server has it, ready to edit. Its parameters, return type and body come from `SHOW
    /// CREATE`, so types keep their character sets and the body is the one that was written; a session that’s MySQL’s
    /// also reads the privileges granted on it (nil when the account can’t). One that isn’t there throws MySQL’s
    /// “doesn’t exist” error; one the account may not see, or that isn’t written in SQL, throws a sentence.
    public func routineDefinition(_ routine: RelationalRoutine, session: any RelationalSession) async throws -> MySQLRoutineDefinition {
        let what = "the \(routine.kind == .procedure ? "procedure" : "function") “\(routine.name)”"
        let info = try await routineInfo(routine, session: session)
        guard info.routine.language.caseInsensitiveCompare("SQL") == .orderedSame else {
            throw MySQLCatalogError("PuggleDB edits routines written in SQL, and \(what) is written in \(info.routine.language). Script it with Script As ▸ Drop and Create to change it.")
        }
        let statement = try await createStatement(for: .routine(routine), session: session)
        let sqlMode = statement.sqlMode ?? info.sqlMode
        guard let text = MySQLStoredProgramText.routine(statement.text, sqlMode: sqlMode) else {
            throw MySQLCatalogError("PuggleDB couldn’t read \(what)’s definition. Script it with Script As ▸ Drop and Create to change it.")
        }
        let draft = MySQLRoutineDraft(database: routine.database, name: routine.name, kind: routine.kind, parameters: text.parameters,
                                      returns: text.returns ?? info.returns ?? "", isDeterministic: info.isDeterministic, dataAccess: info.dataAccess,
                                      securityType: info.securityType, comment: info.routine.comment ?? "", body: text.body,
                                      written: MySQLRoutineDraft.WrittenParameters(text: text.parameterList, parameters: text.parameters))
        var grants: [MySQLGrant]?
        if let session = session as? any MySQLSession {
            grants = try? await MySQLAccounts.grants(on: MySQLStoredProgramEdit.level(of: draft), session: session)
        }
        return MySQLRoutineDefinition(draft: draft, definer: info.definer, sqlMode: sqlMode, collation: statement.collationConnection,
                                      createStatement: statement.text, grants: grants)
    }

    /// A trigger as the server has it, ready to edit, with the table’s other triggers. One that isn’t there throws
    /// MySQL’s “doesn’t exist” error (1360).
    public func triggerDefinition(_ name: String, on table: RelationalObjectRef, session: any RelationalSession) async throws -> MySQLTriggerDefinition {
        let triggers = try await self.triggers(in: table.database, table: table.name, session: session)
        guard let info = triggers.first(where: { $0.name.utf8.elementsEqual(name.utf8) }) else {
            throw MySQLCatalogErrors.missing("The trigger “\(name)” on “\(table.name)”", number: 1360)
        }
        let statement = try await createStatement(for: .trigger(table, name), session: session)
        let sqlMode = statement.sqlMode ?? info.sqlMode
        guard let text = MySQLStoredProgramText.trigger(statement.text, sqlMode: sqlMode) else {
            throw MySQLCatalogError("PuggleDB couldn’t read the trigger “\(name)”’s definition. Script it with Script As ▸ Drop and Create to change it.")
        }
        // Its place among the table’s triggers of its timing and event: after the one before it, else before the one after it.
        let beside = triggers.filter { $0.timing.uppercased() == info.timing.uppercased() && $0.event.uppercased() == info.event.uppercased() }
            .sorted { $0.order < $1.order }
        var order: MySQLTriggerDraft.Order?
        if let place = beside.firstIndex(where: { $0.name.utf8.elementsEqual(name.utf8) }) {
            if place > 0 {
                order = .follows(beside[place - 1].name)
            } else if beside.count > 1 {
                order = .precedes(beside[1].name)
            }
        }
        let draft = MySQLTriggerDraft(table: table, name: name, timing: info.timing.uppercased(), event: info.event.uppercased(), order: order, body: text.body)
        return MySQLTriggerDefinition(draft: draft, definer: info.definer, sqlMode: sqlMode, collation: statement.collationConnection,
                                      createStatement: statement.text, others: triggers.filter { !$0.name.utf8.elementsEqual(name.utf8) })
    }
}

// MARK: Reading definitions

/// Reads the parts of a stored program’s `SHOW CREATE` text with MySQL’s own tokens, in the `sql_mode` it was made under.
enum MySQLStoredProgramText {
    /// A procedure’s or function’s parts.
    struct Routine: Hashable, Sendable {
        /// The text between the parentheses, as written.
        var parameterList: String
        var parameters: [MySQLRoutineParameter]
        /// What a function returns; nil for a procedure.
        var returns: String?
        /// The body, as written.
        var body: String
    }

    /// A trigger’s parts.
    struct Trigger: Hashable, Sendable {
        /// Everything through `FOR EACH ROW`, without a FOLLOWS or PRECEDES after it.
        var header: String
        /// The body, as written.
        var body: String
    }

    /// The parts of `CREATE [DEFINER = …] PROCEDURE|FUNCTION [IF NOT EXISTS] name (parameters) [RETURNS type]
    /// [characteristics] body`; nil for text that isn’t laid out so.
    static func routine(_ text: String, sqlMode: String) -> Routine? {
        let list = MySQLTokenList(text, mode: MySQLSyntaxMode(sqlMode: sqlMode))
        guard list.isWord(0, "create"), let kind = (1..<list.count).first(where: { list.isWord($0, "procedure") || list.isWord($0, "function") }) else { return nil }
        let isFunction = list.isWord(kind, "function")
        var position = kind + 1
        if list.isWord(position, "if"), list.isWord(position + 1, "not"), list.isWord(position + 2, "exists") { position += 3 }
        guard list.name(position) != nil else { return nil }
        position += 1
        if list.isMark(position, ".") { position += 2 }
        guard list.isMark(position, "("), let open = list.token(position) else { return nil }
        let closing = list.closing(position, limit: list.count)
        guard closing < list.count, let close = list.token(closing) else { return nil }
        let parameterList = list.source.text(NSRange(location: open.end, length: close.range.location - open.end)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parameters = parameters(list, positions: (position + 1)..<closing, isFunction: isFunction) else { return nil }
        position = closing + 1
        var returns: String?
        if isFunction {
            guard list.isWord(position, "returns") else { return nil }
            let end = typeEnd(list, from: position + 1)
            guard end > position + 1 else { return nil }
            returns = self.text(of: (position + 1)..<end, in: list)
            position = end
        }
        position = characteristicsEnd(list, from: position)
        guard let last = list.token(position - 1) else { return nil }
        let body = list.source.text(NSRange(location: last.end, length: list.source.units.count - last.end)).trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? nil : Routine(parameterList: parameterList, parameters: parameters, returns: returns, body: body)
    }

    /// The parts of `CREATE [DEFINER = …] TRIGGER [IF NOT EXISTS] name timing event ON table FOR EACH ROW [FOLLOWS|PRECEDES
    /// name] body`; nil for text that isn’t laid out so.
    static func trigger(_ text: String, sqlMode: String) -> Trigger? {
        let list = MySQLTokenList(text, mode: MySQLSyntaxMode(sqlMode: sqlMode))
        guard list.isWord(0, "create"), let kind = (1..<list.count).first(where: { list.isWord($0, "trigger") }),
              let row = (kind..<list.count).first(where: { list.isWord($0, "for") && list.isWord($0 + 1, "each") && list.isWord($0 + 2, "row") }),
              let rowToken = list.token(row + 2) else { return nil }
        var position = row + 3
        if list.isWord(position, "follows") || list.isWord(position, "precedes"), list.name(position + 1) != nil { position += 2 }
        guard let last = list.token(position - 1) else { return nil }
        let header = list.source.text(NSRange(location: 0, length: rowToken.end))
        let body = list.source.text(NSRange(location: last.end, length: list.source.units.count - last.end)).trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? nil : Trigger(header: header, body: body)
    }

    /// The body of `CREATE [DEFINER = …] EVENT [IF NOT EXISTS] name ON SCHEDULE … DO body`: what follows its first `DO`
    /// outside strings, names and comments; nil for text that isn’t laid out so.
    static func eventBody(_ text: String, sqlMode: String) -> String? {
        let list = MySQLTokenList(text, mode: MySQLSyntaxMode(sqlMode: sqlMode))
        guard list.isWord(0, "create"), let kind = (1..<list.count).first(where: { list.isWord($0, "event") }),
              let start = ((kind + 1)..<list.count).first(where: { list.isWord($0, "do") }), let word = list.token(start) else { return nil }
        let body = list.source.text(NSRange(location: word.end, length: list.source.units.count - word.end)).trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? nil : body
    }

    /// The parameters of a list: each its kind (a procedure’s `IN`, `OUT` or `INOUT`; IN without one, and for a
    /// function), name and type; nil when one has no name or type.
    private static func parameters(_ list: MySQLTokenList, positions: Range<Int>, isFunction: Bool) -> [MySQLRoutineParameter]? {
        guard !positions.isEmpty else { return [] }
        var items: [Range<Int>] = []
        var start = positions.lowerBound
        var depth = 0
        for position in positions {
            if list.isMark(position, "(") {
                depth += 1
            } else if list.isMark(position, ")") {
                depth -= 1
            } else if depth == 0, list.isMark(position, ",") {
                items.append(start..<position)
                start = position + 1
            }
        }
        items.append(start..<positions.upperBound)
        var parameters: [MySQLRoutineParameter] = []
        for item in items {
            var position = item.lowerBound
            var mode = "IN"
            if !isFunction, let word = list.word(position), ["in", "out", "inout"].contains(word) {
                mode = word.uppercased()
                position += 1
            }
            guard position + 1 < item.upperBound, let name = list.name(position) else { return nil }
            parameters.append(MySQLRoutineParameter(position: parameters.count + 1, mode: mode, name: name, type: text(of: (position + 1)..<item.upperBound, in: list)))
        }
        return parameters
    }

    /// Where a type ends: its name (`double precision`, `national varchar`), its size, and its attributes (UNSIGNED,
    /// CHARSET, CHARACTER SET, COLLATE, SRID…).
    private static func typeEnd(_ list: MySQLTokenList, from start: Int) -> Int {
        guard list.word(start) != nil else { return start }
        var position = start + 1
        let single: Set<String> = ["unsigned", "signed", "zerofill", "binary", "ascii", "unicode", "byte", "precision", "varying"]
        if ["national", "long"].contains(list.word(start) ?? ""), ["char", "character", "varchar", "varbinary"].contains(list.word(position) ?? "") { position += 1 }
        while position < list.count {
            if list.isMark(position, "(") {
                position = list.closing(position, limit: list.count) + 1
            } else if let word = list.word(position), single.contains(word) {
                position += 1
            } else if ["charset", "collate", "srid"].contains(list.word(position) ?? "") {
                position += 2
            } else if list.isWord(position, "character"), list.isWord(position + 1, "set") {
                position += 3
            } else {
                break
            }
        }
        return min(position, list.count)
    }

    /// Where a routine’s characteristics end and its body begins.
    private static func characteristicsEnd(_ list: MySQLTokenList, from start: Int) -> Int {
        var position = start
        while position < list.count {
            switch list.word(position) {
            case "deterministic": position += 1
            case "not" where list.isWord(position + 1, "deterministic"): position += 2
            case "no" where list.isWord(position + 1, "sql"), "contains" where list.isWord(position + 1, "sql"): position += 2
            case "reads" where list.isWord(position + 1, "sql"), "modifies" where list.isWord(position + 1, "sql"): position += 3
            case "sql" where list.isWord(position + 1, "security"): position += 3
            case "comment", "language": position += 2
            default: return position
            }
        }
        return min(position, list.count)
    }

    /// Tokens as one line of text: a space where the source has any space (or a comment) between two.
    private static func text(of positions: Range<Int>, in list: MySQLTokenList) -> String {
        var text = ""
        for position in positions {
            guard let token = list.token(position) else { continue }
            if position > positions.lowerBound, !list.touches(position - 1, position) { text += " " }
            text += list.source.text(of: token)
        }
        return text
    }

    // MARK: Problems

    /// Why a name can’t be a procedure’s, function’s or trigger’s, in a sentence; nil when it can.
    static func nameProblem(_ name: String, of what: String, server: MySQLServerInfo? = nil) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "Enter the \(what)’s name." }
        if let problem = MySQLQuoting.nameProblem(name, server: server) { return problem }
        return trimmed.count > 64 ? "\(mySQLOrMariaDB(server)) names are at most 64 characters long." : nil
    }

    /// Why a body can’t be the one a statement that begins with `header` runs, in a sentence: nothing there, several
    /// statements without BEGIN … END, DELIMITER lines, or (with `returns`) no RETURN. Nil leaves it to the server.
    static func bodyProblem(_ body: String, after header: String, of what: String, returns: Bool, server: MySQLServerInfo?) -> String? {
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "Enter what the \(what) does: one statement, or a BEGIN … END block."
        }
        let split = MySQLSplit(header + body, mode: MySQLSyntaxMode(sqlMode: server?.sqlMode ?? ""))
        let list = MySQLTokenList(split)
        if !split.problems.isEmpty || split.source.tokens.contains(where: { $0.kind == .directive }) || hasDelimiterLine(list) {
            return "Leave out DELIMITER lines and other client commands: the whole body is sent as one statement."
        }
        if split.statements.count > 1 { return "\(mySQLOrMariaDB(server)) takes one statement here: put several between BEGIN and END." }
        if returns, !(0..<list.count).contains(where: { list.isWord($0, "return") }) { return "A function ends with RETURN and the value it gives back." }
        return nil
    }

    /// Whether a line is a client’s DELIMITER command (`DELIMITER //`), which no statement holds: the word first on its
    /// line, with nothing after it but a delimiter.
    private static func hasDelimiterLine(_ list: MySQLTokenList) -> Bool {
        let units = list.source.units
        return (0..<list.count).contains { position in
            guard list.isWord(position, "delimiter"), let token = list.token(position) else { return false }
            var start = token.range.location - 1
            while start >= 0, units[start] == 0x20 || units[start] == 0x09 { start -= 1 }
            guard start < 0 || MySQLLexer.isLineBreak(units[start]) else { return false }
            var end = token.end
            while end < units.count, !MySQLLexer.isLineBreak(units[end]) { end += 1 }
            let rest = list.source.text(NSRange(location: token.end, length: end - token.end))
            let mark = rest.trimmingCharacters(in: .whitespaces)
            return rest.first?.isWhitespace == true && (1...4).contains(mark.count)
                && mark.allSatisfy { !$0.isLetter && !$0.isNumber && !"`'\",.=<>!+-*%()".contains($0) }
        }
    }
}
