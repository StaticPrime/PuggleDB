import Foundation

/// DynamoDB's PartiQL for the shared SQL editor, results grid and review sheets: coloring, statements split at `;`,
/// `?` parameters, which statements change data, Format, filter clauses and completions. Names are always written in
/// double quotes, which keeps their case and lets a name be a keyword (`"Order Lines"`, `"status"`).
///
/// DynamoDB runs one statement a request, so each statement is a batch of its own, sent without its comments or its
/// semicolon (`sentText`). (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ql-reference.html)
public struct DynamoDBPartiQLSyntax: RelationalSyntax {
    public init() {}

    /// The words PuggleDB colors as keywords, in lower case.
    public static let keywords: Set<String> = [
        "select", "from", "where", "and", "or", "not", "in", "between", "is", "null", "missing", "true", "false", "insert", "into", "value",
        "update", "set", "remove", "delete", "returning", "all", "modified", "old", "new", "order", "by", "asc", "desc", "exists",
    ]

    /// The functions DynamoDB's PartiQL has, in lower case.
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ql-functions.html)
    public static let functions: [String] = ["begins_with", "contains", "size", "attribute_type", "exists", "list_append", "set_add", "set_delete"]

    // MARK: Names and literals

    public func quoteIdentifier(_ name: String) -> String { DynamoDBPartiQLLiteral.name(name) }

    /// A table as PartiQL names it, `"orders"`; its index after it when `schema` is a table and `name` its index is
    /// meant, as `"orders"."status-index"` (the object's schema is the table).
    public func qualifiedName(_ object: RelationalObjectRef) -> String {
        object.schema.isEmpty ? quoteIdentifier(object.name) : quoteIdentifier(object.schema) + "." + quoteIdentifier(object.name)
    }

    public func stringLiteral(_ text: String) -> String { DynamoDBPartiQLLiteral.string(text) }

    /// Numbers bare when they're numbers, `TRUE` and `FALSE` for a Boolean column, NULL for nil, text in quotes.
    public func typedLiteral(_ text: String?, type: RelationalColumnType) -> String {
        guard let text else { return "NULL" }
        switch type.category {
        case .integer, .decimal, .floatingPoint, .money:
            if let number = DynamoDBNumber(text) { return number.text }
        case .boolean:
            if text.caseInsensitiveCompare("true") == .orderedSame { return "TRUE" }
            if text.caseInsensitiveCompare("false") == .orderedSame { return "FALSE" }
        default:
            break
        }
        return stringLiteral(text)
    }

    // MARK: Coloring

    public func tokens(in text: String) -> [RelationalToken] {
        let source = DynamoDBPartiQLSource(text)
        let tokens = source.tokens
        var result: [RelationalToken] = []
        result.reserveCapacity(tokens.count)
        for (index, token) in tokens.enumerated() {
            let kind: RelationalTokenKind
            switch token.kind {
            case .comment: kind = .comment
            case .string: kind = .string
            case .number: kind = .number
            case .parameter: kind = .parameter
            case .operator: kind = .operator
            case .punctuation: kind = .punctuation
            case .quoted: kind = .quotedIdentifier
            case .word:
                let word = source.word(token) ?? ""
                let next = tokens[(index + 1)...].first { $0.kind != .comment }
                if source.isMark(next, "("), Self.functions.contains(word) {
                    kind = .function
                } else if Self.keywords.contains(word) {
                    kind = .keyword
                } else {
                    kind = .identifier
                }
            }
            result.append(RelationalToken(kind: kind, range: token.range))
        }
        return result
    }

    // MARK: Statements

    public func statements(in script: String) -> [SQLStatement] {
        DynamoDBPartiQLScript(script).sqlStatements
    }

    public func statement(at location: Int, in script: String) -> SQLStatement? {
        let split = DynamoDBPartiQLScript(script)
        guard let index = split.statementIndex(at: location) else { return nil }
        return split.sqlStatements[index]
    }

    /// One batch per statement: DynamoDB runs one statement a request.
    public func batches(in script: String) throws -> [RelationalBatch] {
        statements(in: script).map { RelationalBatch(text: $0.text, range: $0.range, startLine: $0.line) }
    }

    public func batch(at location: Int, in script: String) -> RelationalBatch? {
        statement(at: location, in: script).map { RelationalBatch(text: $0.text, range: $0.range, startLine: $0.line) }
    }

    /// A statement as it's sent: its comments taken out (a line comment's line break kept), without a `;` at its end
    /// and the white space around it.
    public static func sentText(_ statement: String) -> String {
        let source = DynamoDBPartiQLSource(statement)
        var text = ""
        var position = 0
        var last: DynamoDBPartiQLSource.Token?
        for token in source.tokens {
            if token.kind == .comment {
                text += source.text(NSRange(location: position, length: token.location - position)) + " "
                position = token.end
                continue
            }
            last = token
        }
        text += source.text(NSRange(location: position, length: source.units.count - position))
        var sent = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if source.isMark(last, ";"), sent.hasSuffix(";") {
            sent.removeLast()
            sent = sent.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return sent
    }

    // MARK: Parameters

    /// `?1`, `?2`…: one for each `?`, in order.
    public func parameterNames(in sql: String) -> [String] {
        let count = DynamoDBPartiQLSource(sql).tokens.filter { $0.kind == .parameter }.count
        return count == 0 ? [] : (1...count).map { "?\($0)" }
    }

    /// The statement as written, with the values given for `?1`, `?2`… in order, as typed (nil for NULL).
    public func prepare(_ sql: String, values: [String: String?]) -> (sql: String, parameters: [RelationalParameter]) {
        let names = parameterNames(in: sql)
        return (sql, names.map { name in RelationalParameter(value: values[name] ?? nil) })
    }

    // MARK: Changing data

    /// Whether a statement (or any of a script's) changes data: INSERT, UPDATE and DELETE, and statements PuggleDB
    /// doesn't know; SELECT and EXISTS read.
    public func changesData(_ sql: String) -> Bool {
        statements(in: sql).contains { DynamoDBPartiQLStatement($0.text).changesData }
    }

    /// Why a read-only connection won't run the script: the first statement that changes data.
    public func readOnlyRefusal(_ sql: String) -> String? {
        guard let statement = statements(in: sql).map({ DynamoDBPartiQLStatement($0.text) }).first(where: \.changesData) else { return nil }
        return statement.kind == .unknown ? "This connection is read-only, so it runs only SELECT statements."
            : "This connection is read-only, so it can’t run \(statement.kind.verb)."
    }

    // MARK: Format

    /// The statements laid out: keywords in capitals, each clause (FROM, WHERE, ORDER BY, SET, REMOVE, VALUE,
    /// RETURNING) on a line of its own, single spaces between words, statements apart by a blank line, comments kept.
    /// Text with an unclosed quote or comment comes back as it was.
    public func format(_ sql: String) -> String {
        DynamoDBPartiQLFormatter.format(sql)
    }

    // MARK: Filter clauses

    /// Why a WHERE condition can't go into a statement as it is: an unclosed quote, comment or bracket, a bracket that
    /// closes nothing, a line comment that would hide the rest, or a semicolon.
    public func clauseProblem(in text: String) -> (message: String, range: NSRange)? {
        let source = DynamoDBPartiQLSource(text)
        var open: [DynamoDBPartiQLSource.Token] = []
        let pairs = [")": "(", "]": "[", "}": "{", ">>": "<<"]
        for token in source.tokens {
            if token.isUnterminated {
                let what = switch token.kind {
                case .comment: "comment"
                case .quoted: "quoted name"
                default: "string"
                }
                return ("This \(what) isn’t closed.", token.range)
            }
            if token.kind == .comment, !source.text(of: token).hasPrefix("/*") {
                return ("A comment that runs to the line’s end would hide the rest of the statement: write /* … */ instead.", token.range)
            }
            if source.isMark(token, ";") { return ("A semicolon would end the statement here.", token.range) }
            let mark = token.kind == .punctuation ? source.text(of: token) : ""
            if pairs.values.contains(mark) { open.append(token) }
            if let opener = pairs[mark] {
                guard let last = open.popLast() else { return ("This bracket closes nothing.", token.range) }
                if source.text(of: last) != opener { return ("This bracket doesn’t match.", token.range) }
            }
        }
        if let unclosed = open.last { return ("This bracket isn’t closed.", unclosed.range) }
        return nil
    }

    // MARK: Completions

    /// Completions from the shared catalog: its tables (objects without a schema), each table's indexes (objects whose
    /// schema is the table) and the attributes seen (its columns).
    public func completions(in text: String, cursor: Int, catalog: RelationalCompletionCatalog)
        -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        var own = DynamoDBPartiQLCatalog()
        for object in catalog.objects {
            if object.ref.schema.isEmpty {
                own.tables.append(object.ref.name)
            } else {
                own.indexes[object.ref.schema, default: []].append(object.ref.name)
            }
        }
        for (ref, columns) in catalog.columns { own.attributes[ref.name] = columns.map(\.name) }
        return (completions(in: text, cursor: cursor, catalog: own), [])
    }

    /// Completions at the cursor (UTF-16 offset): statement starts at a statement's start; tables after FROM, INTO and
    /// UPDATE; a table's indexes after `"table".`; elsewhere the attributes seen in the statement's table, the
    /// functions and the words a clause goes on with. Names come quoted.
    public func completions(in text: String, cursor: Int, catalog: DynamoDBPartiQLCatalog) -> ShellCompletions {
        DynamoDBPartiQLCompleter(script: text, cursor: cursor, catalog: catalog).completions()
    }
}

/// What completions know of a connection: its tables, each table's indexes, and the attributes seen in each table's
/// items so far.
public struct DynamoDBPartiQLCatalog: Hashable, Sendable {
    public var tables: [String]
    /// By table.
    public var indexes: [String: [String]]
    /// By table, in the order they were first seen.
    public var attributes: [String: [String]]

    public init(tables: [String] = [], indexes: [String: [String]] = [:], attributes: [String: [String]] = [:]) {
        self.tables = tables
        self.indexes = indexes
        self.attributes = attributes
    }
}

// MARK: Splitting a script

/// A script split at the semicolons outside strings, names and comments: each statement from its first token to its
/// last, comments before it and its semicolon left out.
struct DynamoDBPartiQLScript {
    struct Statement {
        var range: NSRange
        var semicolon: Int?
        var line: Int

        var end: Int { semicolon.map { $0 + 1 } ?? NSMaxRange(range) }
    }

    let source: DynamoDBPartiQLSource
    let statements: [Statement]

    init(_ text: String) {
        source = DynamoDBPartiQLSource(text)
        let lines = DynamoDBPartiQLLines(source.units)
        var found: [Statement] = []
        var first: DynamoDBPartiQLSource.Token?
        var last: DynamoDBPartiQLSource.Token?
        for token in source.tokens where token.kind != .comment {
            if source.isMark(token, ";") {
                if let first, let last {
                    found.append(Statement(range: NSRange(location: first.location, length: last.end - first.location), semicolon: token.location,
                                           line: lines.line(at: first.location)))
                }
                first = nil
                last = nil
                continue
            }
            if first == nil { first = token }
            last = token
        }
        if let first, let last {
            found.append(Statement(range: NSRange(location: first.location, length: last.end - first.location), semicolon: nil,
                                   line: lines.line(at: first.location)))
        }
        statements = found
    }

    var sqlStatements: [SQLStatement] {
        statements.map { SQLStatement(range: $0.range, text: source.text($0.range), line: $0.line) }
    }

    /// The statement the cursor is in (its semicolon included), or the one just before it on its line with only spaces
    /// and a comment between, or the one just after it with only spaces between; nil elsewhere.
    func statementIndex(at location: Int) -> Int? {
        if let index = statements.firstIndex(where: { location >= $0.range.location && location <= $0.end }) { return index }
        if let index = statements.lastIndex(where: { $0.end <= location }) {
            let end = statements[index].end
            let between = source.text(NSRange(location: end, length: location - end))
            let onlyComments = source.tokens.filter { $0.end > end && $0.location < location }.allSatisfy { $0.kind == .comment }
            if onlyComments, !between.contains(where: \.isNewline) { return index }
        }
        if let index = statements.firstIndex(where: { $0.range.location >= location }) {
            let between = source.text(NSRange(location: location, length: statements[index].range.location - location))
            if between.allSatisfy({ $0 == " " || $0 == "\t" }) { return index }
        }
        return nil
    }
}

// MARK: Formatting

/// Lays PartiQL out (`DynamoDBPartiQLSyntax.format`).
enum DynamoDBPartiQLFormatter {
    /// The words that start a clause on a line of its own, at the statement's top level.
    private static let clauses: Set<String> = ["from", "where", "order", "set", "remove", "value", "returning"]

    static func format(_ sql: String) -> String {
        let source = DynamoDBPartiQLSource(sql)
        guard !source.tokens.contains(where: \.isUnterminated) else { return sql }
        var output = ""
        var depth = 0
        var previous: DynamoDBPartiQLSource.Token?
        var lastEnd = 0
        var lineStart = true
        var statementStart = true
        var verb: String?
        func newline() {
            while output.last == " " { output.removeLast() }
            if !output.isEmpty, output.last != "\n" { output += "\n" }
            lineStart = true
        }
        func emit(_ text: String, spaced: Bool) {
            if spaced, !lineStart, !output.isEmpty, output.last != "\n" { output += " " }
            output += text
            lineStart = false
        }
        for token in source.tokens {
            let gap = source.text(NSRange(location: lastEnd, length: token.location - lastEnd))
            defer { lastEnd = token.end }
            if token.kind == .comment {
                let text = source.text(of: token)
                if !output.isEmpty, gap.contains(where: \.isNewline) {
                    newline()
                    // Comments above a statement have a blank line before them.
                    if statementStart, previous?.kind != .comment, !output.hasSuffix("\n\n") { output += "\n" }
                }
                emit(text, spaced: true)
                if !text.hasPrefix("/*") { newline() }
                previous = token
                continue
            }
            let mark = token.kind == .punctuation || token.kind == .operator ? source.text(of: token) : nil
            if mark == ";" {
                while output.last == " " || output.last == "\n" { output.removeLast() }
                output += ";"
                newline()
                output += "\n"
                depth = 0
                statementStart = true
                verb = nil
                previous = token
                continue
            }
            let word = source.word(token)
            if statementStart {
                verb = word
                if !output.isEmpty, !output.hasSuffix("\n\n") {
                    newline()
                    if previous?.kind != .comment { output += "\n" }
                }
            }
            if let word, depth == 0, !statementStart, clauses.contains(word),
               !(word == "set" && verb == "select"), !(word == "from" && verb == "delete" && source.isWord(previous, "delete")) {
                newline()
            }
            let text: String
            if let word, DynamoDBPartiQLSyntax.keywords.contains(word) {
                text = word.uppercased()
            } else {
                text = source.text(of: token)
            }
            var spaced = true
            if let mark, [",", ".", ")", "]", "}", ">>", ":"].contains(mark) { spaced = false }
            if let previous, previous.kind == .punctuation, ["(", "[", "{", "<<", "."].contains(source.text(of: previous)) { spaced = false }
            if mark == "(", previous?.kind == .word, let name = source.word(previous), DynamoDBPartiQLSyntax.functions.contains(name) { spaced = false }
            if token.kind == .number, let previous, source.isMark(previous, "-"), isUnaryMinus(at: previous, in: source) { spaced = false }
            if let mark, ["(", "[", "{", "<<"].contains(mark) { depth += 1 }
            if let mark, [")", "]", "}", ">>"].contains(mark) { depth = max(0, depth - 1) }
            emit(text, spaced: spaced)
            statementStart = false
            previous = token
        }
        while output.last == " " || output.last == "\n" { output.removeLast() }
        return output
    }

    /// Whether a `-` is a number's sign: at a statement's start, or after an operator, a keyword, an opening bracket or a
    /// comma.
    private static func isUnaryMinus(at token: DynamoDBPartiQLSource.Token, in source: DynamoDBPartiQLSource) -> Bool {
        let code = source.code
        guard let index = code.firstIndex(of: token) else { return false }
        guard index > 0 else { return true }
        let before = code[index - 1]
        switch before.kind {
        case .operator: return true
        case .punctuation: return ["(", "[", "{", "<<", ",", ":"].contains(source.text(of: before))
        case .word: return source.word(before).map(DynamoDBPartiQLSyntax.keywords.contains) ?? false
        default: return false
        }
    }
}

// MARK: Completions

/// Works out what's being typed at the cursor from the statement's tokens before it.
struct DynamoDBPartiQLCompleter {
    let script: String
    let cursor: Int
    let catalog: DynamoDBPartiQLCatalog

    /// What a statement may start with.
    static let statementStarts = ["SELECT", "INSERT INTO", "UPDATE", "DELETE FROM", "EXISTS"]
    /// The words a clause may go on with.
    static let clauseWords = ["FROM", "WHERE", "AND", "OR", "NOT", "IN", "BETWEEN", "IS MISSING", "IS NOT MISSING", "IS NULL", "IS NOT NULL",
                              "ORDER BY", "ASC", "DESC", "SET", "REMOVE", "VALUE", "RETURNING ALL OLD *", "RETURNING ALL NEW *",
                              "RETURNING MODIFIED OLD *", "RETURNING MODIFIED NEW *", "TRUE", "FALSE", "NULL", "MISSING"]

    func completions() -> ShellCompletions {
        let source = DynamoDBPartiQLSource(script)
        let units = source.units
        let cursor = max(0, min(cursor, units.count))
        var start = cursor
        while start > 0, DynamoDBPartiQLSource.isNameUnit(units[start - 1]) { start -= 1 }
        if start > 0, units[start - 1] == 34 { start -= 1 }
        let range = NSRange(location: start, length: cursor - start)
        let partial = Self.key(source.text(range))
        let split = DynamoDBPartiQLScript(script)
        let statement = split.statements.last { $0.range.location <= start && ($0.semicolon.map { start <= $0 } ?? true) }
        let all = statement.map { piece in source.code.filter { $0.location >= piece.range.location && $0.end <= NSMaxRange(piece.range) } } ?? []
        let before = all.filter { $0.end <= start }
        let last = before.last
        let lastWord = source.word(last)
        var items: [ShellCompletion] = []
        if source.isMark(last, "."), before.count >= 2, let table = source.name(before[before.count - 2]),
           let indexes = catalog.indexes.first(where: { $0.key == table })?.value {
            items = indexes.map { ShellCompletion(text: DynamoDBPartiQLLiteral.name($0), kind: .collection, detail: "index") }
        } else if let lastWord, ["from", "into", "update"].contains(lastWord) {
            items = catalog.tables.map { ShellCompletion(text: DynamoDBPartiQLLiteral.name($0), kind: .collection) }
        } else if before.isEmpty || source.isMark(last, ";") {
            items = Self.statementStarts.map { ShellCompletion(text: $0, kind: .keyword) }
        } else if before.count == 1, lastWord == "insert" {
            items = [ShellCompletion(text: "INTO", kind: .keyword)]
        } else if before.count == 1, lastWord == "delete" {
            items = [ShellCompletion(text: "FROM", kind: .keyword)]
        } else {
            let table = Self.table(in: all, source: source)
            for name in table.flatMap({ catalog.attributes[$0] }) ?? [] {
                items.append(ShellCompletion(text: DynamoDBPartiQLLiteral.name(name), kind: .field))
            }
            items += DynamoDBPartiQLSyntax.functions.map { ShellCompletion(text: $0, kind: .method, detail: Self.signatures[$0]) }
            items += Self.clauseWords.map { ShellCompletion(text: $0, kind: .keyword) }
        }
        var seen: Set<String> = []
        let matching = items.filter { Self.key($0.text).hasPrefix(partial) && seen.insert($0.text).inserted }
        return ShellCompletions(range: range, items: matching)
    }

    /// The table a statement names after FROM, INTO or UPDATE.
    static func table(in tokens: [DynamoDBPartiQLSource.Token], source: DynamoDBPartiQLSource) -> String? {
        for (index, token) in tokens.enumerated() where ["from", "into", "update"].contains(source.word(token) ?? "") {
            if index + 1 < tokens.count, let name = source.name(tokens[index + 1]) { return name }
        }
        return nil
    }

    /// A name or partial name compared without its quotes, in lower case.
    private static func key(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).lowercased()
    }

    /// What each function takes.
    static let signatures = [
        "begins_with": "begins_with(path, 'prefix')", "contains": "contains(path, value)", "size": "size(path)",
        "attribute_type": "attribute_type(path, 'S')", "exists": "EXISTS(SELECT … WHERE key AND condition)", "list_append": "list_append(list, [values])",
        "set_add": "set_add(set, <<values>>)", "set_delete": "set_delete(set, <<values>>)",
    ]
}
