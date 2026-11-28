import Foundation

/// Works out what's being typed at the cursor from the statement's tokens: which clause it's in, and whether a name or
/// a keyword fits there.
struct SQLCompleter {
    /// A collection in the statement's FROM or JOIN, and what its columns start with.
    private struct Table {
        var collection: String
        var alias: String?
        var qualifier: String { alias ?? collection }
    }

    private let units: [UInt16]
    private let cursor: Int
    private let collections: [String]
    private let fields: @Sendable (String) -> [String]
    /// The statement the cursor is in, every token of it.
    private let statement: [SQLToken]

    init(script: String, cursor: Int, collections: [String], fields: @escaping @Sendable (String) -> [String]) {
        let units = Array(script.utf16)
        let cursor = min(max(cursor, 0), units.count)
        self.units = units
        self.cursor = cursor
        self.collections = collections
        self.fields = fields
        var lexer = SQLLexer(units)
        let tokens = lexer.run()
        // The statement holding the cursor: after the last `;` before it, up to the next one.
        let start = tokens.lastIndex { $0.isSemicolon && NSMaxRange($0.range) <= cursor }.map { $0 + 1 } ?? 0
        let end = tokens[start...].firstIndex { $0.isSemicolon && $0.range.location >= cursor } ?? tokens.count
        statement = Array(tokens[start..<end])
    }

    func completions() -> ShellCompletions {
        let empty = ShellCompletions(range: NSRange(location: cursor, length: 0), items: [])
        let significant = statement.filter { $0.kind != .comment }
        func tokens(before location: Int) -> [SQLToken] {
            significant.filter { NSMaxRange($0.range) <= location }
        }
        // The token the cursor is in, or at the end of when it's left open (a `--` comment runs on to the line's end).
        let inside = statement.first { token in
            let isOpen = token.isUnterminated || (token.kind == .comment && token.text.hasPrefix("--"))
            return (token.range.location < cursor && cursor < NSMaxRange(token.range))
                || (isOpen && token.range.location < cursor && NSMaxRange(token.range) == cursor)
        }
        if let inside {
            switch inside.kind {
            case .quotedName where inside.isUnterminated:
                // A name being typed in quotes: names that fit, without quotes of their own.
                let partial = inside.text
                let range = NSRange(location: inside.range.location + 1, length: cursor - inside.range.location - 1)
                let candidates = self.candidates(before: tokens(before: inside.range.location), partial: partial, quoted: true)
                return ShellCompletions(range: range, items: ShellCompleter.filter(candidates, by: partial))
            case .word:
                // The cursor in a word: complete what's typed before it.
                let range = NSRange(location: inside.range.location, length: cursor - inside.range.location)
                let partial = String(decoding: units[range.location..<cursor], as: UTF16.self)
                let candidates = self.candidates(before: tokens(before: inside.range.location), partial: partial, quoted: false)
                return ShellCompletions(range: range, items: ShellCompleter.filter(candidates, by: partial))
            default:
                // Nothing inside a comment, a string, a number or a document.
                return empty
            }
        }
        var before = tokens(before: cursor)
        var partial = ""
        var range = NSRange(location: cursor, length: 0)
        if let last = before.last, NSMaxRange(last.range) == cursor {
            switch last.kind {
            case .word:
                partial = last.text
                range = last.range
                before.removeLast()
            case .punctuation, .operator:
                break
            default:
                return empty
            }
        }
        let candidates = self.candidates(before: before, partial: partial, quoted: false)
        return ShellCompletions(range: range, items: ShellCompleter.filter(candidates, by: partial))
    }

    // MARK: Context

    private func candidates(before: [SQLToken], partial: String, quoted: Bool) -> [ShellCompletion] {
        let lowercase = !partial.isEmpty && partial == partial.lowercased() && partial != partial.uppercased()
        func keywords(_ words: [String]) -> [ShellCompletion] {
            words.map { ShellCompletion(text: lowercase ? $0.lowercased() : $0, kind: .keyword) }
        }
        // After a dot that follows a name: the fields of that collection, or under that field.
        if let dot = before.last, dot.kind == .punctuation, dot.text == ".", before.count >= 2,
           NSMaxRange(before[before.count - 2].range) == dot.range.location {
            return memberCandidates(path: pathBefore(dot: before.count - 1, in: before))
        }
        guard let previous = before.last else { return keywords(["SELECT"]) }
        let clause = self.clause(of: before)
        let expressionStart = self.isExpressionStart(previous)

        switch clause {
        case .none:
            return keywords(["SELECT"])
        case .select:
            if expressionStart {
                let distinct = previous.isKeyword("SELECT") ? keywords(["DISTINCT"]) : []
                return fieldCandidates(quoted: quoted) + distinct + functionCandidates(lowercase) + constructorCandidates()
                    + keywords(["CASE", "CAST", "NOT", "NULL", "TRUE", "FALSE"])
            }
            return keywords(["FROM", "AS"])
        case .from:
            if previous.isKeyword("FROM") || previous.isKeyword("JOIN") || (previous.kind == .punctuation && previous.text == ",") {
                return collections.map { ShellCompletion(text: quoted ? $0 : SQLQuery.quotedName($0), kind: .collection) }
            }
            if previous.isKeyword("AS") { return [] }
            // After a joined collection, ON comes first (but not after CROSS JOIN).
            var needsOn = false
            if let join = before.lastIndex(where: { $0.isKeyword("JOIN") }) {
                needsOn = !(join > 0 && before[join - 1].isKeyword("CROSS"))
            }
            return keywords((needsOn ? ["ON"] : []) + ["AS", "WHERE", "JOIN", "LEFT JOIN", "INNER JOIN", "CROSS JOIN", "GROUP BY",
                                                        "ORDER BY", "LIMIT"])
        case .condition(let keyword):
            if previous.isKeyword("IS") { return keywords(["NULL", "NOT NULL"]) }
            if expressionStart {
                return fieldCandidates(quoted: quoted) + functionCandidates(lowercase) + constructorCandidates()
                    + keywords(["NOT", "NULL", "TRUE", "FALSE", "CASE", "CAST"])
            }
            let next: [String]
            switch keyword {
            case "ON": next = ["AND", "OR", "JOIN", "LEFT JOIN", "WHERE", "GROUP BY", "ORDER BY", "LIMIT"]
            case "HAVING": next = ["AND", "OR", "ORDER BY", "LIMIT"]
            default: next = ["AND", "OR", "IS", "IN", "NOT", "LIKE", "BETWEEN", "GROUP BY", "ORDER BY", "LIMIT"]
            }
            return keywords(next)
        case .groupBy, .orderBy:
            if previous.isKeyword("GROUP") || previous.isKeyword("ORDER") { return keywords(["BY"]) }
            if expressionStart {
                return fieldCandidates(quoted: quoted) + functionCandidates(lowercase) + keywords(["CASE", "CAST"])
            }
            if case .groupBy = clause { return keywords(["HAVING", "ORDER BY", "LIMIT"]) }
            return keywords(["ASC", "DESC", "LIMIT", "OFFSET"])
        case .limit:
            return previous.kind == .number ? keywords(["OFFSET"]) : []
        case .castType:
            return keywords(SQLVocabulary.castTypeNames)
        case .caseExpression:
            if expressionStart {
                return fieldCandidates(quoted: quoted) + functionCandidates(lowercase) + constructorCandidates()
                    + keywords(["WHEN", "NOT", "NULL", "TRUE", "FALSE", "CASE", "CAST"])
            }
            return keywords(["WHEN", "THEN", "ELSE", "END", "AND", "OR", "IS", "IN", "NOT", "LIKE", "BETWEEN"])
        }
    }

    private enum Clause {
        case none
        case select
        case from
        /// WHERE, ON or HAVING.
        case condition(String)
        case groupBy
        case orderBy
        case limit
        /// After `CAST(value AS`.
        case castType
        /// Inside CASE … END.
        case caseExpression
    }

    /// The clause the end of `tokens` is in: the last clause keyword outside the parentheses closed before it.
    private func clause(of tokens: [SQLToken]) -> Clause {
        var depth = 0
        var caseDepth = 0
        for (index, token) in tokens.enumerated().reversed() {
            if token.kind == .punctuation {
                if token.text == ")" { depth += 1 }
                if token.text == "(" {
                    if depth == 0 {
                        // Inside parentheses: CAST's type after AS, otherwise what the clause around them takes.
                        if index >= 1, tokens[index - 1].isKeyword("CAST"), let last = tokens.last, last.isKeyword("AS") { return .castType }
                        continue
                    }
                    depth -= 1
                }
                continue
            }
            guard depth == 0, token.kind == .word, !token.isShellSyntax else { continue }
            switch token.text.uppercased() {
            case "END": caseDepth += 1
            case "CASE":
                if caseDepth == 0 { return .caseExpression }
                caseDepth -= 1
            case "SELECT": return .select
            case "FROM", "JOIN": return .from
            case "WHERE", "ON", "HAVING": return .condition(token.text.uppercased())
            case "GROUP": return .groupBy
            case "ORDER": return .orderBy
            case "LIMIT", "OFFSET", "FETCH": return .limit
            default: break
            }
        }
        return .none
    }

    /// Whether a value can start after this token: after a keyword that takes one, an operator, `(` or `,`.
    private func isExpressionStart(_ token: SQLToken) -> Bool {
        switch token.kind {
        case .operator: return true
        case .punctuation: return token.text == "(" || token.text == ","
        case .word:
            return ["SELECT", "DISTINCT", "ALL", "WHERE", "ON", "HAVING", "AND", "OR", "NOT", "BY", "WHEN", "THEN", "ELSE", "IN",
                    "BETWEEN", "LIKE", "CASE"].contains(token.text.uppercased()) && !token.isShellSyntax
        default: return false
        }
    }

    // MARK: Names

    /// The statement's collections, from its FROM and JOINs wherever the cursor is.
    private var tables: [Table] {
        let tokens = statement.filter { $0.kind != .comment }
        var tables: [Table] = []
        var index = 0
        var inFrom = false
        while index < tokens.count {
            let token = tokens[index]
            let word = token.kind == .word ? token.text.uppercased() : ""
            let startsTable = word == "FROM" || word == "JOIN" || (inFrom && token.kind == .punctuation && token.text == ",")
            if word == "FROM" { inFrom = true }
            if ["WHERE", "GROUP", "ORDER", "HAVING", "LIMIT", "ON"].contains(word) { inFrom = false }
            index += 1
            guard startsTable, index < tokens.count, tokens[index].kind == .word || tokens[index].kind == .quotedName,
                  !(tokens[index].kind == .word && SQLVocabulary.reserved.contains(tokens[index].text.uppercased())) else { continue }
            var name = tokens[index].text
            index += 1
            while index + 1 < tokens.count, tokens[index].text == ".", tokens[index].kind == .punctuation,
                  tokens[index + 1].kind == .word || tokens[index + 1].kind == .quotedName {
                name += "." + tokens[index + 1].text
                index += 2
            }
            var alias: String?
            if index < tokens.count, tokens[index].isKeyword("AS") { index += 1 }
            if index < tokens.count, tokens[index].kind == .quotedName
                || (tokens[index].kind == .word && !SQLVocabulary.keywords.contains(tokens[index].text.uppercased())) {
                alias = tokens[index].text
                index += 1
            }
            tables.append(Table(collection: name, alias: alias))
        }
        return tables
    }

    /// Every field of the statement's collections, as a column is written: bare for one collection without an alias,
    /// otherwise after its collection's alias or name.
    private func fieldCandidates(quoted: Bool) -> [ShellCompletion] {
        let tables = self.tables
        if tables.count == 1, tables[0].alias == nil {
            return fields(tables[0].collection).map { ShellCompletion(text: quoted ? $0 : Self.written($0), kind: .field) }
        }
        return tables.flatMap { table in
            fields(table.collection).map { field in
                ShellCompletion(text: SQLQuery.quotedName(table.qualifier) + "." + Self.written(field), kind: .field)
            }
        }
    }

    /// After `c.` or `address.`: a collection's fields, or the fields under a field.
    private func memberCandidates(path: [String]) -> [ShellCompletion] {
        guard let first = path.first else { return [] }
        let tables = self.tables
        var collection: String?
        var under = path
        if let table = tables.first(where: { $0.qualifier.lowercased() == first.lowercased() }) {
            collection = table.collection
            under = Array(path.dropFirst())
        } else if tables.count == 1 {
            collection = tables[0].collection
        }
        guard let collection else { return [] }
        let prefix = under.isEmpty ? "" : under.joined(separator: ".") + "."
        var seen: Set<String> = []
        var items: [ShellCompletion] = []
        for field in fields(collection) where field.hasPrefix(prefix) && field.count > prefix.count {
            let rest = String(field.dropFirst(prefix.count))
            if seen.insert(rest).inserted { items.append(ShellCompletion(text: Self.written(rest), kind: .field)) }
        }
        return items
    }

    /// The names before the dot at `dot`: `c`, `address` in `c.address.`.
    private func pathBefore(dot: Int, in tokens: [SQLToken]) -> [String] {
        var path: [String] = []
        var index = dot - 1
        while index >= 0 {
            let token = tokens[index]
            guard token.kind == .word || token.kind == .quotedName || (token.kind == .number && token.isPathIndex) else { break }
            path.insert(token.text, at: 0)
            guard index >= 2, tokens[index - 1].kind == .punctuation, tokens[index - 1].text == ".",
                  NSMaxRange(tokens[index - 2].range) == tokens[index - 1].range.location else { break }
            index -= 2
        }
        return path
    }

    /// A field's path as a column writes it, each part quoted when it needs to be.
    private static func written(_ field: String) -> String {
        field.split(separator: ".", omittingEmptySubsequences: false).map { part in
            let part = String(part)
            return part.allSatisfy(\.isNumber) && !part.isEmpty ? part : SQLQuery.quotedName(part)
        }.joined(separator: ".")
    }

    private func functionCandidates(_ lowercase: Bool) -> [ShellCompletion] {
        SQLVocabulary.functions.map { function in
            ShellCompletion(text: lowercase ? function.name.lowercased() : function.name, kind: .method, detail: function.detail)
        }
    }

    private func constructorCandidates() -> [ShellCompletion] {
        SQLVocabulary.constructors.map { ShellCompletion(text: $0.name, kind: .constructor, detail: $0.detail) }
    }
}

extension SQLToken {
    var isSemicolon: Bool { kind == .punctuation && text == ";" }

    func isKeyword(_ keyword: String) -> Bool {
        kind == .word && !isShellSyntax && text.uppercased() == keyword
    }
}
