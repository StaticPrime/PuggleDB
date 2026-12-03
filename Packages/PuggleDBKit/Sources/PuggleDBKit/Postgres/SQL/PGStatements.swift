import Foundation

/// A script's statements, their parameters, and whether they change anything.
enum PGStatements {
    // MARK: Statements

    static func statements(in script: String) -> [SQLStatement] {
        let source = PGSource(script)
        let lines = SQLLineTable(source.units)
        var statements: [SQLStatement] = []
        var first: PGToken?
        var last: PGToken?
        func make(from start: Int, to end: Int) -> SQLStatement {
            let range = NSRange(location: start, length: end - start)
            return SQLStatement(range: range, text: source.text(range), line: lines.line(of: start))
        }
        func close() {
            if let first, let last { statements.append(make(from: first.range.location, to: last.end)) }
            first = nil
            last = nil
        }
        for token in source.tokens where token.kind != .comment {
            if token.kind == .copyData {
                // COPY's data belongs to the COPY statement that just ended.
                close()
                if let copy = statements.popLast() {
                    statements.append(make(from: copy.range.location, to: token.end))
                }
                continue
            }
            if first == nil {
                if token.endsStatement { continue }
                first = token
            }
            last = token
            if token.endsStatement { close() }
        }
        close()
        return statements
    }

    static func statement(at location: Int, in script: String) -> SQLStatement? {
        let all = statements(in: script)
        return all.first { NSLocationInRange(location, $0.range) || NSMaxRange($0.range) == location }
            ?? all.last { $0.range.location <= location } ?? all.first
    }

    // MARK: Parameters

    static func parameters(in statement: String) -> (positional: Int, named: [String]) {
        let source = PGSource(statement)
        var highest = 0
        var names: [String] = []
        for token in source.tokens {
            switch token.kind {
            case .positionalParameter:
                highest = max(highest, Int(source.text(of: token).dropFirst()) ?? 0)
            case .namedParameter:
                let name = parameterName(token, in: source)
                if !names.contains(name.name) { names.append(name.name) }
            default:
                break
            }
        }
        return (highest, names)
    }

    static func numberingNamedParameters(_ statement: String) -> (sql: String, names: [String]) {
        let source = PGSource(statement)
        let positional = parameters(in: statement).positional
        var names: [String] = []
        let sql = replacing(in: source) { token in
            let name = parameterName(token, in: source)
            guard !name.isIdentifier else { return nil }
            let index = names.firstIndex(of: name.name) ?? {
                names.append(name.name)
                return names.count - 1
            }()
            return "$\(positional + index + 1)"
        }
        return (sql, names)
    }

    static func substitutingIdentifierParameters(_ statement: String, values: [String: String]) -> String {
        let source = PGSource(statement)
        return replacing(in: source) { token in
            let name = parameterName(token, in: source)
            guard name.isIdentifier, let value = values[name.name] else { return nil }
            return PostgresSQL.quoteIdentifier(value)
        }
    }

    /// A named parameter's name, and whether it stands for an identifier (`:"name"`).
    private static func parameterName(_ token: PGToken, in source: PGSource) -> (name: String, isIdentifier: Bool) {
        // After the colon, its quote if it has one.
        let quote = source.units[token.range.location + 1]
        let isQuoted = quote == 0x27 || quote == 0x22
        let name = NSRange(location: token.range.location + (isQuoted ? 2 : 1), length: token.range.length - (isQuoted ? 3 : 1))
        return (source.text(name), quote == 0x22)
    }

    /// The text with each named parameter `replacement` gives text for replaced by it, a space added where the new
    /// text would run into a name beside it.
    private static func replacing(in source: PGSource, _ replacement: (PGToken) -> String?) -> String {
        var output = ""
        var cursor = 0
        for token in source.tokens where token.kind == .namedParameter {
            guard let text = replacement(token) else { continue }
            output += source.text(NSRange(location: cursor, length: token.range.location - cursor))
            if token.range.location > 0, PGLexer.isVariableCharacter(source.units[token.range.location - 1]) || source.units[token.range.location - 1] == 0x24 {
                output += " "
            }
            output += text
            if token.end < source.units.count, PGLexer.isVariableCharacter(source.units[token.end]) || source.units[token.end] == 0x24 {
                output += " "
            }
            cursor = token.end
        }
        output += source.text(NSRange(location: cursor, length: source.units.count - cursor))
        return output
    }

    // MARK: Changing data

    static func changesData(_ statement: String) -> Bool {
        let list = PGTokenList(PGSource(statement))
        let detector = PGChangeDetector(list: list)
        return list.statementRanges.contains { detector.changes($0) }
    }
}

/// Reads whether a statement changes data or the schema.
struct PGChangeDetector {
    let list: PGTokenList

    func changes(_ range: Range<Int>) -> Bool {
        var position = range.lowerBound
        while position < range.upperBound, list.isMark(position, "(") { position += 1 }
        guard position < range.upperBound, let first = list.word(position) else { return false }
        switch first {
        case "select", "values", "table":
            return selectChanges(position..<range.upperBound)
        case "with":
            return withChanges(position..<range.upperBound)
        case "show", "fetch", "move", "close", "listen", "unlisten", "deallocate", "lock", "savepoint", "release", "abort", "end":
            return false
        case "commit", "rollback":
            // COMMIT PREPARED makes a prepared transaction's changes, and ROLLBACK PREPARED throws them away.
            return list.isWord(position + 1, "prepared")
        case "prepare":
            // PREPARE TRANSACTION leaves one on the server, its locks held; a prepared statement isn't run.
            return list.isWord(position + 1, "transaction")
        case "declare":
            // FETCH runs the cursor's query.
            guard let query = (position..<range.upperBound).first(where: { list.isWord($0, "for") }) else { return true }
            return changes((query + 1)..<range.upperBound)
        case "explain":
            return explainChanges(position..<range.upperBound)
        case "set", "reset", "begin", "start", "discard":
            return turnsOffReadOnly(position..<range.upperBound)
        case "copy":
            return copyChanges(position..<range.upperBound)
        default:
            return true
        }
    }

    /// SELECT … INTO makes a table; a function that changes data (nextval, setval, set_config…) changes it.
    private func selectChanges(_ range: Range<Int>) -> Bool {
        for position in range {
            if callsChangingFunction(at: position) { return true }
            guard let word = list.word(position) else { continue }
            if word == "into" { return true }
            if word == "with", list.isMark(position - 1, "(") {
                // A WITH inside parentheses is a query of its own.
                let close = list.closing(position - 1, limit: range.upperBound)
                if withChanges(position..<close) { return true }
            }
        }
        return false
    }

    /// Whether a function that changes data is called here, by its name, quoted or not: PostgreSQL's alone or after
    /// `pg_catalog`, an extension's after any schema. A name with Unicode escapes may be any function's.
    private func callsChangingFunction(at position: Int) -> Bool {
        guard let token = list.token(position), let name = list.source.name(token) else { return false }
        let isUnread = list.source.mayHoldEscapes(token)
        // U&"…" may be followed by UESCAPE and its character.
        guard list.isMark(isUnread && list.isWord(position + 1, "uescape") ? position + 3 : position + 1, "(") else { return false }
        if PGVocabulary.changingExtensionFunctions.contains(name) { return true }
        guard isUnread || PGVocabulary.changingFunctions.contains(name) else { return false }
        guard list.isMark(position - 1, "."), let schema = list.token(position - 2), !list.source.mayHoldEscapes(schema),
              let schemaName = list.source.name(schema) else { return true }
        return schemaName == "pg_catalog"
    }

    /// `WITH name AS (…), … main`: changes when a query of its own (INSERT, UPDATE, DELETE, MERGE) or the main
    /// statement does.
    private func withChanges(_ range: Range<Int>) -> Bool {
        let end = range.upperBound
        var position = range.lowerBound + 1
        if list.isWord(position, "recursive") { position += 1 }
        while position < end {
            guard list.isName(position) else { break }
            position += 1
            if list.isMark(position, "(") { position = list.closing(position, limit: end) + 1 }
            guard list.isWord(position, "as") else { return true }
            position += 1
            if list.isWord(position, "not") { position += 1 }
            if list.isWord(position, "materialized") { position += 1 }
            guard list.isMark(position, "(") else { return true }
            let close = list.closing(position, limit: end)
            if changes((position + 1)..<close) { return true }
            position = close + 1
            // SEARCH and CYCLE clauses, up to the next query or the main statement.
            while position < end, !list.isMark(position, ","), !startsQuery(position) { position += 1 }
            guard list.isMark(position, ",") else { break }
            position += 1
        }
        return changes(position..<end)
    }

    private func startsQuery(_ position: Int) -> Bool {
        if list.isMark(position, "(") { return true }
        guard let word = list.word(position) else { return false }
        return ["select", "insert", "update", "delete", "merge", "values", "table", "with"].contains(word)
    }

    /// EXPLAIN runs the statement only with ANALYZE.
    private func explainChanges(_ range: Range<Int>) -> Bool {
        let end = range.upperBound
        var position = range.lowerBound + 1
        var analyze = false
        if list.isMark(position, "(") {
            let close = list.closing(position, limit: end)
            var option = position + 1
            while option < close {
                var next = option
                var depth = 0
                while next < close, depth > 0 || !list.isMark(next, ",") {
                    if list.isMark(next, "(") { depth += 1 }
                    if list.isMark(next, ")") { depth -= 1 }
                    next += 1
                }
                if let name = list.word(option), name == "analyze" || name == "analyse" {
                    analyze = next == option + 1 || isTrue(option + 1)
                }
                option = next + 1
            }
            position = close + 1
        } else {
            while let word = list.word(position), ["analyze", "analyse", "verbose"].contains(word) {
                if word != "verbose" { analyze = true }
                position += 1
            }
        }
        return analyze && changes(position..<end)
    }

    /// Whether an option's value says true: TRUE, ON, YES, 1 (as a word, number or string).
    private func isTrue(_ position: Int) -> Bool {
        guard let token = list.token(position) else { return true }
        var text = list.source.text(of: token).lowercased()
        if token.kind == .string { text = String(text.dropFirst().dropLast()) }
        return ["true", "on", "yes", "1", "t", "y"].contains(text)
    }

    /// SET, RESET, BEGIN, START TRANSACTION and DISCARD change no data, unless they make the session writable:
    /// `READ WRITE`, a change to `transaction_read_only` or `default_transaction_read_only` that isn't to on,
    /// `RESET ALL` or `DISCARD ALL`. Nor may `standard_conforming_strings` be anything but on: with it off, a string ends
    /// elsewhere than where it's read to, and the rest of it may be a statement. A setting's name is the same one quoted
    /// and in any case; one with Unicode escapes may be any setting's.
    private func turnsOffReadOnly(_ range: Range<Int>) -> Bool {
        for position in range {
            if list.isWord(position, "read"), list.isWord(position + 1, "write") { return true }
            if list.isWord(position, "all"), list.isWord(range.lowerBound, "reset") || list.isWord(range.lowerBound, "discard") { return true }
            guard let token = list.token(position), let name = list.source.name(token) else { continue }
            if list.source.mayHoldEscapes(token) { return true }
            guard ["transaction_read_only", "default_transaction_read_only", "standard_conforming_strings"].contains(name.lowercased()) else { continue }
            if list.isWord(range.lowerBound, "reset") { return true }
            var value = position + 1
            if list.isWord(value, "to") || list.isMark(value, "=") { value += 1 }
            return !isTrue(value) || list.token(value) == nil
        }
        return false
    }

    /// COPY … FROM writes rows; COPY … TO STDOUT only reads, but TO a file or a program writes on the server.
    private func copyChanges(_ range: Range<Int>) -> Bool {
        var position = range.lowerBound + 1
        if list.isMark(position, "(") {
            let close = list.closing(position, limit: range.upperBound)
            if changes((position + 1)..<close) { return true }
            position = close + 1
        }
        var depth = 0
        while position < range.upperBound {
            if list.isMark(position, "(") { depth += 1 }
            if list.isMark(position, ")") { depth -= 1 }
            if depth == 0 {
                if list.isWord(position, "from") { return true }
                if list.isWord(position, "to") { return !list.isWord(position + 1, "stdout") }
            }
            position += 1
        }
        return true
    }
}
