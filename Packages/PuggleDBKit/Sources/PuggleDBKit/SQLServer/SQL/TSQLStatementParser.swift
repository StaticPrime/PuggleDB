import Foundation

// MARK: Token lists

/// The tokens of a text that are T-SQL (not comments, nor lines for PuggleDB), split into batches at `GO` lines, with
/// helpers for walking them: what the parser, the classifier, the safety check, the formatter and the completer read.
struct TSQLTokenList: Sendable {
    let source: TSQLSource
    /// Indices into `source.tokens` of everything but comments and directives, in order.
    let significant: [Int]
    /// The positions of each batch’s tokens, in order: `GO` lines end batches.
    let batches: [Range<Int>]
    /// The bare words, in lower case, by position (nil for other tokens), worked out once.
    private let words: [String?]

    /// The list of a source’s tokens.
    init(_ source: TSQLSource) {
        self.source = source
        var significant: [Int] = []
        significant.reserveCapacity(source.tokens.count)
        var batches: [Range<Int>] = []
        var batchStart = 0
        for (index, token) in source.tokens.enumerated() {
            switch token.kind {
            case .comment:
                continue
            case .directive:
                if token.isGo {
                    batches.append(batchStart..<significant.count)
                    batchStart = significant.count
                }
            default:
                significant.append(index)
            }
        }
        batches.append(batchStart..<significant.count)
        self.significant = significant
        self.batches = batches.filter { !$0.isEmpty }
        words = significant.map { source.word(source.tokens[$0]) }
    }

    /// How many tokens there are.
    var count: Int { significant.count }

    /// The token at a position, nil past either end.
    func token(_ position: Int) -> TSQLToken? {
        significant.indices.contains(position) ? source.tokens[significant[position]] : nil
    }

    /// The bare word at a position, in lower case; nil when it’s another kind of token.
    func word(_ position: Int) -> String? {
        words.indices.contains(position) ? words[position] : nil
    }

    /// Whether the token at a position is the bare word `word`.
    func isWord(_ position: Int, _ word: String) -> Bool {
        self.word(position) == word
    }

    /// Whether the token at a position is punctuation or an operator written `mark`.
    func isMark(_ position: Int, _ mark: String) -> Bool {
        source.isMark(token(position), mark)
    }

    /// Whether the token at a position can be a name: a word that isn’t reserved, a bracketed or quoted name, a script
    /// variable standing for one.
    func isName(_ position: Int) -> Bool {
        guard let token = token(position) else { return false }
        switch token.kind {
        case .word: return !TSQLVocabulary.reservedKeywords.contains(word(position) ?? "")
        case .bracketed, .quoted, .scriptVariable: return true
        default: return false
        }
    }

    /// The position of the `)` that closes the `(` at `open`, or `limit` when it isn’t closed before it.
    func closing(_ open: Int, limit: Int) -> Int {
        var depth = 0
        var position = open
        while position < limit {
            if isMark(position, "(") {
                depth += 1
            } else if isMark(position, ")") {
                depth -= 1
                if depth == 0 { return position }
            }
            position += 1
        }
        return limit
    }

    /// The UTF-16 range from the first token of `positions` to the end of its last.
    func range(_ positions: Range<Int>) -> NSRange {
        guard let first = token(positions.lowerBound), let last = token(positions.upperBound - 1) else { return NSRange(location: 0, length: 0) }
        return NSRange(location: first.range.location, length: last.end - first.range.location)
    }

    /// The text of `positions`, as written (comments between included).
    func text(_ positions: Range<Int>) -> String {
        source.text(range(positions))
    }
}

// MARK: Statements

/// One statement of a batch, with the statements it holds when it’s compound.
struct TSQLStatement: Sendable {
    /// What shape a statement has.
    enum Kind: Sendable, Equatable {
        /// One statement: SELECT, UPDATE, DECLARE, EXEC…
        case simple
        /// `BEGIN … END`.
        case block
        /// `BEGIN TRY … END TRY BEGIN CATCH … END CATCH`.
        case tryCatch
        /// `IF condition statement [ELSE statement]`.
        case conditional
        /// `WHILE condition statement`.
        case loop
        /// `CREATE PROCEDURE`, `FUNCTION`, `TRIGGER`, `VIEW`, `SCHEMA`, `DEFAULT` or `RULE`, and their ALTERs: to the end
        /// of the batch.
        case module
        /// `name:`, a place GOTO goes to.
        case label
    }

    var kind: Kind
    /// The token positions it covers, its `;` included.
    var positions: Range<Int>
    /// Its first word in lower case (`select`, `if`, `create`); empty for a label or a statement that doesn’t start with a
    /// word.
    var keyword: String
    /// The statements it holds: a block’s, the TRY part’s, an IF’s (its THEN statement), a loop’s body, a module’s body.
    var children: [TSQLStatement] = []
    /// The CATCH part’s statements, or an IF’s ELSE statement.
    var otherChildren: [TSQLStatement] = []
    /// An IF’s or a WHILE’s condition.
    var condition: Range<Int>?
    /// Where an IF’s ELSE is; where a TRY’s CATCH begins (`BEGIN CATCH`).
    var elsePosition: Int?
    /// Where a block’s, a TRY’s or a CATCH’s END is (the TRY’s in `tryEndPosition`).
    var endPosition: Int?
    var tryEndPosition: Int?
    /// Where a module’s body starts (after its AS).
    var bodyStart: Int?
    /// For a statement that starts with WITH, the statement its common table expressions are for (`select`, `insert`,
    /// `update`, `delete`, `merge`) and where it starts.
    var mainKeyword: String?
    var mainPosition: Int?

    /// Every simple statement inside, in order, this one included when it’s simple.
    var simpleStatements: [TSQLStatement] {
        if kind == .simple || kind == .label { return [self] }
        return (children + otherChildren).flatMap(\.simpleStatements)
    }
}

/// Finds T-SQL’s statements where semicolons are optional.
///
/// A statement ends at a semicolon outside parentheses and CASE … END, or where the next one starts: at a word that
/// starts statements (SELECT, INSERT, SET, IF, BEGIN, EXEC…), when what came before could end a statement (not an
/// operator, a comma, or a word that needs more, like FROM or AND) and the word can’t carry the statement on there. Words
/// that carry one on: SELECT after UNION, EXCEPT or INTERSECT, as an INSERT’s rows, after a cursor’s FOR, or as the
/// statement a WITH’s common table expressions are for; INSERT, UPDATE and DELETE after MERGE’s THEN; UPDATE before
/// `(` (a trigger’s `UPDATE(column)`); SET right after UPDATE’s table and ALTER’s object; EXEC as an INSERT’s rows; an
/// ALTER TABLE’s `ALTER COLUMN` and `DROP COLUMN`; `ON DELETE`/`ON UPDATE` of a foreign key; `IF EXISTS` after DROP;
/// FETCH after OFFSET’s ROWS; WITH that isn’t a common table expression (table hints, options); the permissions of
/// GRANT, DENY and REVOKE.
///
/// Compound statements hold others whole: `BEGIN … END`, `BEGIN TRY … END TRY BEGIN CATCH … END CATCH`,
/// `IF … [ELSE …]` and `WHILE …`. CREATE (or ALTER) PROCEDURE, FUNCTION, TRIGGER, VIEW, SCHEMA, DEFAULT and RULE run to
/// the end of the batch, as SQL Server requires.
struct TSQLStatementParser {
    let list: TSQLTokenList

    /// The top-level statements of every batch, in order.
    func statements() -> [(batch: Range<Int>, statements: [TSQLStatement])] {
        list.batches.map { ($0, statements(in: $0)) }
    }

    /// The top-level statements of one batch.
    func statements(in batch: Range<Int>) -> [TSQLStatement] {
        var position = batch.lowerBound
        return parseList(&position, limit: batch.upperBound, inBlock: false)
    }

    // MARK: Lists and compounds

    /// Statements until `limit`, or (in a block) until the END that closes it, which is left for the block.
    private func parseList(_ position: inout Int, limit: Int, inBlock: Bool) -> [TSQLStatement] {
        var result: [TSQLStatement] = []
        while position < limit {
            if list.isMark(position, ";") {
                position += 1
                continue
            }
            if inBlock, list.isWord(position, "end"), !list.isWord(position + 1, "conversation") { return result }
            let before = position
            result.append(parseStatement(&position, limit: limit))
            if position <= before { position = before + 1 }
        }
        return result
    }

    private func parseStatement(_ position: inout Int, limit: Int) -> TSQLStatement {
        let start = position
        switch list.word(start) {
        case "begin":
            switch list.word(start + 1) {
            case "try":
                return parseTryCatch(&position, limit: limit)
            case "tran", "transaction", "distributed", "dialog", "conversation":
                return parseSimple(&position, limit: limit)
            default:
                return parseBlock(&position, limit: limit)
            }
        case "if":
            return parseConditional(&position, limit: limit, isLoop: false)
        case "while":
            return parseConditional(&position, limit: limit, isLoop: true)
        case "else":
            // An ELSE without its IF: it and its statement, as SQL Server will refuse them.
            position += 1
            var statement = TSQLStatement(kind: .simple, positions: start..<position, keyword: "else")
            if position < limit, !list.isWord(position, "end"), !list.isWord(position, "else") {
                let body = parseStatement(&position, limit: limit)
                statement.children = [body]
                statement.positions = start..<position
            }
            return statement
        case "end" where !list.isWord(start + 1, "conversation"):
            // An END that closes nothing.
            position += 1
            if list.isWord(position, "try") || list.isWord(position, "catch") { position += 1 }
            if list.isMark(position, ";") { position += 1 }
            return TSQLStatement(kind: .simple, positions: start..<position, keyword: "end")
        default:
            if let kind = moduleKind(at: start) { return parseModule(&position, limit: limit, kind: kind) }
            if list.token(start)?.kind == .word, list.isMark(start + 1, ":"), !TSQLVocabulary.reservedKeywords.contains(list.word(start) ?? "") {
                position += 2
                return TSQLStatement(kind: .label, positions: start..<position, keyword: "")
            }
            return parseSimple(&position, limit: limit)
        }
    }

    /// `BEGIN [ATOMIC [WITH (…)]] … END`.
    private func parseBlock(_ position: inout Int, limit: Int) -> TSQLStatement {
        let start = position
        position += 1
        if list.isWord(position, "atomic") {
            position += 1
            if list.isWord(position, "with"), list.isMark(position + 1, "(") { position = min(list.closing(position + 1, limit: limit) + 1, limit) }
        }
        var statement = TSQLStatement(kind: .block, positions: start..<position, keyword: "begin")
        statement.children = parseList(&position, limit: limit, inBlock: true)
        if list.isWord(position, "end") {
            statement.endPosition = position
            position += 1
        }
        if list.isMark(position, ";") { position += 1 }
        statement.positions = start..<position
        return statement
    }

    /// `BEGIN TRY … END TRY BEGIN CATCH … END CATCH`.
    private func parseTryCatch(_ position: inout Int, limit: Int) -> TSQLStatement {
        let start = position
        position += 2
        var statement = TSQLStatement(kind: .tryCatch, positions: start..<position, keyword: "begin")
        statement.children = parseList(&position, limit: limit, inBlock: true)
        if list.isWord(position, "end") {
            statement.tryEndPosition = position
            position += 1
            if list.isWord(position, "try") { position += 1 }
        }
        if list.isMark(position, ";"), list.isWord(position + 1, "begin"), list.isWord(position + 2, "catch") { position += 1 }
        if list.isWord(position, "begin"), list.isWord(position + 1, "catch") {
            statement.elsePosition = position
            position += 2
            statement.otherChildren = parseList(&position, limit: limit, inBlock: true)
            if list.isWord(position, "end") {
                statement.endPosition = position
                position += 1
                if list.isWord(position, "catch") { position += 1 }
            }
        }
        if list.isMark(position, ";") { position += 1 }
        statement.positions = start..<position
        return statement
    }

    /// `IF condition statement [ELSE statement]`, or `WHILE condition statement`.
    private func parseConditional(_ position: inout Int, limit: Int, isLoop: Bool) -> TSQLStatement {
        let start = position
        position += 1
        let conditionStart = position
        var state = SimpleState(kind: isLoop ? "while" : "if", start: start)
        var depth = 0
        var caseDepth = 0
        while position < limit {
            if list.isMark(position, "(") {
                depth += 1
            } else if list.isMark(position, ")") {
                depth = max(0, depth - 1)
            } else if depth == 0 {
                if list.isMark(position, ";") { break }
                if let word = list.word(position) {
                    if word == "case" {
                        caseDepth += 1
                    } else if word == "end" {
                        if caseDepth == 0 { break }
                        caseDepth -= 1
                    } else if caseDepth == 0, position > conditionStart {
                        if word == "else" || startsStatement(at: position, state: &state) { break }
                    }
                }
            }
            position += 1
        }
        var statement = TSQLStatement(kind: isLoop ? .loop : .conditional, positions: start..<position, keyword: isLoop ? "while" : "if")
        statement.condition = conditionStart..<position
        if position < limit, !list.isMark(position, ";"), !list.isWord(position, "end"), !list.isWord(position, "else") {
            statement.children = [parseStatement(&position, limit: limit)]
        }
        if !isLoop, list.isWord(position, "else") {
            statement.elsePosition = position
            position += 1
            if position < limit, !list.isWord(position, "end"), !list.isWord(position, "else") {
                statement.otherChildren = [parseStatement(&position, limit: limit)]
            }
        }
        statement.positions = start..<position
        return statement
    }

    // MARK: Modules

    /// What a module statement at `position` creates or alters (`procedure`, `function`…); nil when it isn’t one.
    func moduleKind(at position: Int) -> String? {
        switch list.word(position) {
        case "create":
            let kind = list.isWord(position + 1, "or") && list.isWord(position + 2, "alter") ? list.word(position + 3) : list.word(position + 1)
            guard let kind, ["proc", "procedure", "function", "trigger", "view", "schema", "default", "rule"].contains(kind) else { return nil }
            return kind == "proc" ? "procedure" : kind
        case "alter":
            guard let kind = list.word(position + 1), ["proc", "procedure", "function", "trigger", "view"].contains(kind) else { return nil }
            return kind == "proc" ? "procedure" : kind
        default:
            return nil
        }
    }

    /// A module, which runs to the end of the batch, with the statements of its body.
    private func parseModule(_ position: inout Int, limit: Int, kind: String) -> TSQLStatement {
        let start = position
        position = limit
        var statement = TSQLStatement(kind: .module, positions: start..<limit, keyword: list.word(start) ?? "")
        if kind == "schema" {
            // CREATE SCHEMA name [AUTHORIZATION owner] followed by the tables, views and permissions it holds.
            var body = start + 3
            while body < limit, !["create", "grant", "deny", "revoke"].contains(list.word(body) ?? "") { body += 1 }
            if body < limit {
                statement.bodyStart = body
                var inner = body
                statement.children = parseList(&inner, limit: limit, inBlock: false)
            }
            return statement
        }
        guard kind != "default", kind != "rule", let body = moduleBody(from: start, limit: limit) else { return statement }
        statement.bodyStart = body
        var inner = body
        statement.children = parseList(&inner, limit: limit, inBlock: false)
        return statement
    }

    /// Where a procedure’s, function’s, trigger’s or view’s body starts: after the AS that isn’t EXECUTE AS, at the top
    /// level.
    private func moduleBody(from start: Int, limit: Int) -> Int? {
        var position = start + 1
        while position < limit {
            if list.isMark(position, "(") {
                position = list.closing(position, limit: limit) + 1
                continue
            }
            if list.isWord(position, "as"), !list.isWord(position - 1, "execute"), !list.isWord(position - 1, "exec") {
                return position + 1 < limit ? position + 1 : nil
            }
            position += 1
        }
        return nil
    }

    // MARK: Simple statements

    /// What the parser keeps track of in a simple statement.
    struct SimpleState {
        /// The statement’s first word.
        var kind: String
        /// Where it starts.
        var start: Int
        /// For WITH, the statement its common table expressions are for, once it starts.
        var main: String?
        var mainPosition: Int?
        /// An UPDATE’s or an ALTER’s SET has been read.
        var seenSet = false
        /// An INSERT’s rows have started (VALUES, SELECT, EXEC, DEFAULT VALUES).
        var sourceStarted = false
        /// An ALTER’s action has been read (ADD, DROP, SET, ENABLE, DISABLE, REBUILD…).
        var alterActed = false
        /// In a GRANT, DENY or REVOKE before its TO or FROM: permissions are named there.
        var inPermissionList: Bool

        init(kind: String, start: Int) {
            self.kind = kind
            self.start = start
            inPermissionList = ["grant", "deny", "revoke"].contains(kind)
        }

        /// The statement the rules follow: a WITH’s main statement once it has started.
        var effective: String { main ?? kind }
    }

    /// One statement, to its semicolon or to where the next starts.
    private func parseSimple(_ position: inout Int, limit: Int) -> TSQLStatement {
        let start = position
        var state = SimpleState(kind: list.word(start) ?? "", start: start)
        var depth = 0
        var caseDepth = 0
        var current = start
        if list.isMark(current, "(") { depth = 1 }
        current += 1
        while current < limit {
            if list.isMark(current, "(") {
                depth += 1
            } else if list.isMark(current, ")") {
                depth = max(0, depth - 1)
            } else if depth == 0 {
                if list.isMark(current, ";") {
                    current += 1
                    break
                }
                if let word = list.word(current) {
                    if word == "case" {
                        caseDepth += 1
                    } else if word == "end" {
                        if caseDepth == 0 { break }
                        caseDepth -= 1
                    } else if caseDepth == 0 {
                        if word == "else" || startsStatement(at: current, state: &state) { break }
                        observe(word, at: current, state: &state)
                    }
                }
            }
            current += 1
        }
        position = current
        var statement = TSQLStatement(kind: .simple, positions: start..<current, keyword: state.kind)
        statement.mainKeyword = state.main
        statement.mainPosition = state.mainPosition
        return statement
    }

    /// Notes what a word that doesn’t start a statement says about the statement it’s in.
    private func observe(_ word: String, at position: Int, state: inout SimpleState) {
        switch word {
        case "values":
            if state.effective == "insert" { state.sourceStarted = true }
        case "to", "from":
            state.inPermissionList = false
        case "add", "drop", "alter", "set", "enable", "disable", "rebuild", "reorganize", "switch", "modify", "remove", "transfer":
            if state.kind == "alter", position > state.start + 2 { state.alterActed = true }
        default:
            break
        }
    }

    /// The words statements start with.
    static let starters: Set<String> = [
        "select", "insert", "update", "delete", "merge", "with", "declare", "set", "if", "while", "begin", "commit", "rollback", "save", "exec",
        "execute", "print", "raiserror", "throw", "return", "goto", "break", "continue", "waitfor", "use", "open", "fetch", "close", "deallocate",
        "truncate", "grant", "deny", "revoke", "create", "alter", "drop", "backup", "restore", "dbcc", "kill", "checkpoint", "shutdown",
        "reconfigure", "bulk", "readtext", "writetext", "updatetext", "setuser", "revert", "enable", "disable", "receive", "send", "move", "get",
        "add",
    ]

    /// Words a statement can’t end with: an operand or a name must follow them.
    static let operandExpected: Set<String> = [
        "select", "distinct", "top", "from", "where", "and", "or", "not", "on", "join", "inner", "outer", "cross", "full", "left", "right", "apply",
        "by", "group", "order", "having", "as", "into", "values", "set", "insert", "delete", "merge", "using", "when", "then", "else", "case",
        "between", "like", "in", "is", "exists", "escape", "union", "except", "intersect", "over", "partition", "within", "collate", "declare",
        "print", "exec", "execute", "use", "goto", "raiserror", "if", "while", "pivot", "unpivot", "tablesample", "offset", "fetch", "with", "for",
        "to", "at", "authorization", "references", "constraint", "primary", "foreign", "table", "view", "procedure", "proc", "function", "trigger",
        "index", "column", "grant", "deny", "revoke", "create", "alter", "drop", "truncate", "dbcc", "backup", "restore", "kill", "waitfor",
        "deallocate", "readtext", "writetext", "updatetext", "bulk", "save", "send", "receive", "open", "close", "check", "nocheck", "add", "some",
        "any",
    ]

    /// What can follow DROP inside an ALTER to make it a DROP statement of its own rather than part of the ALTER.
    private static let droppedKinds: Set<String> = [
        "table", "view", "procedure", "proc", "function", "trigger", "database", "schema", "login", "user", "role", "type", "synonym", "sequence",
        "assembly", "certificate", "default", "rule", "statistics", "partition", "fulltext", "xml", "external", "server", "master", "symmetric",
        "asymmetric", "credential", "queue", "service", "contract", "message", "route", "application", "availability", "endpoint", "aggregate",
        "security", "sensitivity", "signature", "counter", "workload", "resource", "search", "index",
    ]

    /// Whether the word at `position` starts a new statement inside the simple statement `state` describes (and notes what
    /// it learns when the word carries the statement on).
    func startsStatement(at position: Int, state: inout SimpleState) -> Bool {
        guard let word = list.word(position) else { return false }
        // `name:` is a label, a statement of its own.
        if list.isMark(position + 1, ":"), !TSQLVocabulary.reservedKeywords.contains(word) { return canEnd(at: position - 1, state: state) }
        guard Self.starters.contains(word), canEnd(at: position - 1, state: state) else { return false }
        let previous = list.word(position - 1)
        let next = list.word(position + 1)
        switch word {
        case "select":
            if previous == "all", list.isWord(position - 2, "union") { return false }
            if state.effective == "insert", !state.sourceStarted {
                state.sourceStarted = true
                return false
            }
            if beginsMain("select", at: position, state: &state) { return false }
            if previous == "as", ["create", "alter"].contains(state.kind) { return false }
            return !state.inPermissionList
        case "insert":
            if previous == "then" || previous == "bulk" || state.inPermissionList { return false }
            return !beginsMain("insert", at: position, state: &state)
        case "update":
            if previous == "then" || previous == "for" || list.isMark(position + 1, "(") || state.inPermissionList { return false }
            if previous == "on", ["alter", "create"].contains(state.kind) { return false }
            return !beginsMain("update", at: position, state: &state)
        case "delete":
            if previous == "then" || state.inPermissionList { return false }
            if previous == "on", ["alter", "create"].contains(state.kind) { return false }
            return !beginsMain("delete", at: position, state: &state)
        case "merge":
            if next == "range" { return false }
            return !beginsMain("merge", at: position, state: &state)
        case "with":
            return startsCommonTableExpression(at: position)
        case "set":
            if previous == "update" { return false }
            if previous == "delete", list.isWord(position - 2, "on") { return false }
            if ["update", "alter"].contains(state.effective), !state.seenSet {
                state.seenSet = true
                return false
            }
            return true
        case "if":
            return !(next == "exists" && followsDrop(position, state: state))
        case "fetch":
            return previous != "row" && previous != "rows"
        case "exec", "execute":
            if state.effective == "insert", !state.sourceStarted {
                state.sourceStarted = true
                return false
            }
            return !state.inPermissionList
        case "alter":
            if next == "column", state.kind == "alter" { return false }
            return !state.inPermissionList
        case "drop":
            if state.kind == "alter" {
                guard let next else { return false }
                if next == "event" { return ["session", "notification"].contains(list.word(position + 2) ?? "") }
                if next == "column" {
                    return ["encryption", "master"].contains(list.word(position + 2) ?? "") && list.isWord(position + 3, "key")
                }
                return Self.droppedKinds.contains(next)
            }
            return !state.inPermissionList
        case "add":
            guard let next, ["signature", "counter", "sensitivity"].contains(next) else { return false }
            return !["alter", "create"].contains(state.kind)
        case "enable", "disable":
            guard next == "trigger" else { return false }
            if state.kind == "alter", !state.alterActed {
                state.alterActed = true
                return false
            }
            return true
        case "move", "get":
            return next == "conversation"
        case "send":
            return next == "on"
        case "bulk":
            return next == "insert"
        default:
            return !state.inPermissionList
        }
    }

    /// Whether `word` at `position` is the statement a WITH’s common table expressions are for (and notes it).
    private func beginsMain(_ word: String, at position: Int, state: inout SimpleState) -> Bool {
        guard state.kind == "with", state.main == nil else { return false }
        state.main = word
        state.mainPosition = position
        return true
    }

    /// Whether a statement may end with the token at `position`.
    func canEnd(at position: Int, state: SimpleState) -> Bool {
        guard let token = list.token(position) else { return true }
        switch token.kind {
        case .word:
            let word = list.word(position) ?? ""
            if word == "on" { return state.kind == "set" || (state.kind == "alter" && state.seenSet) || list.isMark(position - 1, "=") }
            if word == "values" { return list.isWord(position - 1, "default") }
            return !Self.operandExpected.contains(word)
        case .punctuation:
            return list.isMark(position, ")") || list.isMark(position, "}")
        case .operator:
            return list.isMark(position, "*")
        default:
            return true
        }
    }

    /// Whether the WITH at `position` starts common table expressions (`WITH name [(columns)] AS (`), XML namespaces or a
    /// change tracking context, rather than hints or options.
    func startsCommonTableExpression(at position: Int) -> Bool {
        let name = position + 1
        if list.isWord(name, "xmlnamespaces") || list.isWord(name, "change_tracking_context") { return list.isMark(name + 1, "(") }
        guard list.isName(name) else { return false }
        var after = name + 1
        if list.isMark(after, "(") { after = list.closing(after, limit: list.count) + 1 }
        return list.isWord(after, "as") && list.isMark(after + 1, "(")
    }

    /// Whether an IF at `position` belongs to a `DROP … IF EXISTS` (a word or few after DROP).
    private func followsDrop(_ position: Int, state: SimpleState) -> Bool {
        var back = position - 1
        var steps = 0
        while back >= state.start, steps < 4 {
            if list.isWord(back, "drop") { return true }
            guard list.token(back)?.kind == .word else { return false }
            back -= 1
            steps += 1
        }
        return false
    }
}

// MARK: Script statements

/// The statements of a script, for ⌘↩.
enum TSQLStatements {
    /// The top-level statements of every batch, with their ranges and lines in the script.
    static func statements(in script: String) -> [SQLStatement] {
        let source = TSQLSource(script)
        let list = TSQLTokenList(source)
        let lines = TSQLLineTable(source.units)
        var result: [SQLStatement] = []
        for (_, statements) in TSQLStatementParser(list: list).statements() {
            for statement in statements {
                let range = list.range(statement.positions)
                result.append(SQLStatement(range: range, text: source.text(range), line: lines.line(of: range.location)))
            }
        }
        return result
    }

    /// The statement the cursor is in, or just after on its line (only spaces and a comment between), or just before on
    /// its line (only spaces before it); nil elsewhere.
    static func statement(at location: Int, in script: String) -> SQLStatement? {
        let all = statements(in: script)
        if let statement = all.first(where: { NSLocationInRange(location, $0.range) || NSMaxRange($0.range) == location }) { return statement }
        let units = Array(script.utf16)
        let location = min(max(location, 0), units.count)
        if let before = all.last(where: { NSMaxRange($0.range) <= location }), onlyCommentOrSpaces(units, from: NSMaxRange(before.range), to: location) {
            return before
        }
        if let after = all.first(where: { $0.range.location >= location }),
           units[location..<after.range.location].allSatisfy({ $0 == 0x20 || $0 == 0x09 }) {
            return after
        }
        return nil
    }

    /// Whether only spaces and a comment that stays on the line lie between two offsets.
    private static func onlyCommentOrSpaces(_ units: [UInt16], from start: Int, to end: Int) -> Bool {
        guard start <= end else { return false }
        let between = units[start..<end]
        if between.contains(0x0A) || between.contains(0x0D) { return false }
        var index = start
        while index < end {
            let unit = units[index]
            if unit == 0x20 || unit == 0x09 {
                index += 1
                continue
            }
            // A comment: `--` to the line’s end, or `/* … */` on this line.
            if unit == 0x2D, index + 1 < units.count, units[index + 1] == 0x2D { return true }
            if unit == 0x2F, index + 1 < units.count, units[index + 1] == 0x2A {
                var close = index + 2
                while close + 1 < units.count, !(units[close] == 0x2A && units[close + 1] == 0x2F) { close += 1 }
                if close + 1 >= units.count { return true }
                index = close + 2
                continue
            }
            return false
        }
        return true
    }
}
