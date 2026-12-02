import Foundation

/// How a MySQL server answers as an Aurora instance: the stand-in rewrites the text of every statement a client sends
/// (COM_QUERY and COM_STMT_PREPARE) before passing it on.
///
/// - `@@aurora_version`, `@@aurora_server_id` and `@@innodb_read_only` (also with `global.`) and `aurora_version()`
///   become the instance’s values. As a select item they keep the column name MySQL would give them.
/// - `information_schema.replica_host_status` becomes the cluster’s topology table in the stand-in’s schema, and
///   `mysql.rds_kill`, `rds_kill_query`, `rds_show_configuration` and `rds_set_configuration` its procedures there.
/// - `SHOW [GLOBAL | SESSION] VARIABLES` that could list those three variables reads them from a query that adds them.
/// - On a reader, statements that would turn `transaction_read_only` off, or start a READ WRITE transaction, keep it
///   read-only, as Aurora’s readers always are.
///
/// Strings, quoted names and comments are never touched.
struct AuroraQueryRewriter: Sendable {
    /// What the connection’s instance answers.
    struct Instance: Hashable, Sendable {
        var auroraVersion: String
        var serverID: String
        var isReader: Bool
        /// The backend schema holding the cluster’s topology table and procedures.
        var schema: String

        init(auroraVersion: String, serverID: String, isReader: Bool, schema: String) {
            self.auroraVersion = auroraVersion
            self.serverID = serverID
            self.isReader = isReader
            self.schema = schema
        }
    }

    let instance: Instance

    init(_ instance: Instance) {
        self.instance = instance
    }

    /// The procedures the stand-in’s schema has in place of Aurora’s `mysql.rds_…` ones.
    static let procedures: Set<String> = ["rds_kill", "rds_kill_query", "rds_show_configuration", "rds_set_configuration"]
    /// The variables the stand-in answers itself.
    static let variables: Set<String> = ["aurora_version", "aurora_server_id", "innodb_read_only"]

    /// The statement as the backend should run it; the same text when nothing in it is Aurora’s.
    func rewrite(_ sql: String) -> String {
        guard let bytes = rewrite(bytes: Array(sql.utf8)) else { return sql }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The statement’s bytes as the backend should run them; nil when nothing changes.
    func rewrite(bytes: [UInt8]) -> [UInt8]? {
        let tokens = Self.tokens(bytes)
        guard tokens.contains(where: { $0.kind == .word || $0.kind == .systemVariable || $0.kind == .quotedName }) else { return nil }
        var replacements: [(range: Range<Int>, text: [UInt8])] = []
        var frames = [false]
        var statementStart = 0
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            if index == statementStart, let (end, text) = showVariables(tokens, at: index, bytes: bytes) {
                replacements.append((token.range.lowerBound..<tokens[end - 1].range.upperBound, Array(text.utf8)))
                index = end
                continue
            }
            if let (last, text, canAlias) = match(tokens, at: index, bytes: bytes, statementStart: statementStart) {
                let range = token.range.lowerBound..<tokens[last].range.upperBound
                var replacement = text
                if canAlias, frames[frames.count - 1], Self.startsItem(tokens, before: index, bytes: bytes),
                   Self.endsItem(tokens, after: last, bytes: bytes) {
                    let original = String(decoding: bytes[range], as: UTF8.self)
                    replacement += " AS `" + original.replacingOccurrences(of: "`", with: "``") + "`"
                }
                replacements.append((range, Array(replacement.utf8)))
                index = last + 1
                continue
            }
            switch token.kind {
            case .punctuation where bytes[token.range.lowerBound] == UInt8(ascii: "("):
                frames.append(false)
            case .punctuation where bytes[token.range.lowerBound] == UInt8(ascii: ")"):
                if frames.count > 1 { frames.removeLast() }
            case .punctuation where bytes[token.range.lowerBound] == UInt8(ascii: ";"):
                frames = [false]
                statementStart = index + 1
            case .word:
                let word = token.upper(bytes)
                if word == "SELECT" {
                    frames[frames.count - 1] = true
                } else if Self.clauseWords.contains(word) {
                    frames[frames.count - 1] = false
                }
            default:
                break
            }
            index += 1
        }
        guard !replacements.isEmpty else { return nil }
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count + 64)
        var cursor = 0
        for replacement in replacements {
            result.append(contentsOf: bytes[cursor..<replacement.range.lowerBound])
            result.append(contentsOf: replacement.text)
            cursor = replacement.range.upperBound
        }
        result.append(contentsOf: bytes[cursor...])
        return result
    }

    // MARK: Matches

    /// A match starting at `index`: the last token it covers, the text that replaces it, and whether it’s a value that
    /// keeps its column name when it’s a select item.
    private func match(_ tokens: [Token], at index: Int, bytes: [UInt8], statementStart: Int) -> (Int, String, Bool)? {
        let token = tokens[index]
        let previous = index > 0 ? tokens[index - 1] : nil
        let afterPeriod = previous.map { $0.isPunctuation(".", in: bytes) } ?? false
        switch token.kind {
        case .systemVariable:
            guard let (last, scope, name) = Self.systemVariable(tokens, at: index, bytes: bytes) else { return nil }
            if scope != "SESSION", let value = value(of: name) { return (last, value, true) }
            if instance.isReader, ["transaction_read_only", "tx_read_only"].contains(name), scope != "GLOBAL",
               let valueIndex = Self.assignedValue(tokens, after: last, bytes: bytes), Self.isOff(tokens[valueIndex], bytes: bytes) {
                // `@@transaction_read_only = 0` on a reader stays on: only the value changes.
                return replaceValue(tokens, valueIndex: valueIndex, from: index, bytes: bytes)
            }
            return nil
        case .word, .quotedName:
            guard !afterPeriod else { return nil }
            let name = token.name(bytes)
            if name == "aurora_version", token.kind == .word, index + 2 < tokens.count, tokens[index + 1].isPunctuation("(", in: bytes),
               tokens[index + 2].isPunctuation(")", in: bytes) {
                return (index + 2, Self.literal(instance.auroraVersion), true)
            }
            if index + 2 < tokens.count, tokens[index + 1].isPunctuation(".", in: bytes), tokens[index + 2].kind == .word || tokens[index + 2].kind == .quotedName {
                let member = tokens[index + 2].name(bytes)
                if name == "information_schema", member == "replica_host_status" {
                    return (index + 2, Self.quoted(instance.schema) + ".`replica_host_status`", false)
                }
                if name == "mysql", Self.procedures.contains(member) {
                    return (index + 2, Self.quoted(instance.schema) + "." + Self.quoted(member), false)
                }
            }
            if instance.isReader, token.kind == .word {
                let word = token.upper(bytes)
                let first = tokens[statementStart].upper(bytes)
                if ["TRANSACTION_READ_ONLY", "TX_READ_ONLY"].contains(word), first == "SET",
                   let valueIndex = Self.assignedValue(tokens, after: index, bytes: bytes), Self.isOff(tokens[valueIndex], bytes: bytes) {
                    return replaceValue(tokens, valueIndex: valueIndex, from: index, bytes: bytes)
                }
                if word == "WRITE", previous?.upper(bytes) == "READ", first == "SET" || first == "START" {
                    return (index, "ONLY", false)
                }
            }
            return nil
        default:
            return nil
        }
    }

    /// Replaces the tokens from `index` through an assigned value with themselves, the value made `ON`.
    private func replaceValue(_ tokens: [Token], valueIndex: Int, from index: Int, bytes: [UInt8]) -> (Int, String, Bool) {
        let head = String(decoding: bytes[tokens[index].range.lowerBound..<tokens[valueIndex].range.lowerBound], as: UTF8.self)
        return (valueIndex, head + "ON", false)
    }

    /// What one of the stand-in’s variables answers, as SQL; nil for any other variable.
    private func value(of name: String) -> String? {
        switch name {
        case "aurora_version": Self.literal(instance.auroraVersion)
        case "aurora_server_id": Self.literal(instance.serverID)
        case "innodb_read_only": instance.isReader ? "1" : "0"
        default: nil
        }
    }

    /// `SHOW [GLOBAL | SESSION | LOCAL] VARIABLES [LIKE '…' | WHERE …]` at `index`, when it could list one of the
    /// stand-in’s variables: the token after the statement, and the query that answers it.
    private func showVariables(_ tokens: [Token], at index: Int, bytes: [UInt8]) -> (Int, String)? {
        guard tokens[index].upper(bytes) == "SHOW" else { return nil }
        var cursor = index + 1
        var table = "session_variables"
        if cursor < tokens.count, ["GLOBAL", "SESSION", "LOCAL"].contains(tokens[cursor].upper(bytes)) {
            if tokens[cursor].upper(bytes) == "GLOBAL" { table = "global_variables" }
            cursor += 1
        }
        guard cursor < tokens.count, tokens[cursor].upper(bytes) == "VARIABLES" else { return nil }
        cursor += 1
        var end = cursor
        while end < tokens.count, !tokens[end].isPunctuation(";", in: bytes) { end += 1 }
        var filter = ""
        if cursor < end {
            guard cursor + 1 < end else { return nil }
            let keyword = tokens[cursor].upper(bytes)
            let rest = String(decoding: bytes[tokens[cursor + 1].range.lowerBound..<tokens[end - 1].range.upperBound], as: UTF8.self)
            if keyword == "LIKE", tokens[cursor + 1].kind == .string {
                let pattern = tokens[cursor + 1].stringValue(bytes)
                guard Self.variables.contains(where: { Self.like($0, pattern: pattern) }) else { return nil }
                filter = " WHERE Variable_name LIKE " + rest
            } else if keyword == "WHERE" {
                filter = " WHERE " + rest
            } else {
                return nil
            }
        }
        let names = Self.variables.sorted().map(Self.literal).joined(separator: ", ")
        let rows = [("aurora_server_id", instance.serverID), ("aurora_version", instance.auroraVersion), ("innodb_read_only", instance.isReader ? "ON" : "OFF")]
            .map { " UNION ALL SELECT \(Self.literal($0.0)), \(Self.literal($0.1))" }.joined()
        let query = "SELECT Variable_name, Value FROM (SELECT VARIABLE_NAME AS Variable_name, VARIABLE_VALUE AS Value FROM performance_schema.\(table)"
            + " WHERE VARIABLE_NAME NOT IN (\(names))\(rows)) AS aurora_standin_variables\(filter) ORDER BY Variable_name"
        return (end, query)
    }

    // MARK: Pieces of a match

    /// The words that end a select list.
    static let clauseWords: Set<String> = ["FROM", "INTO", "WHERE", "GROUP", "HAVING", "ORDER", "LIMIT", "WINDOW", "UNION", "EXCEPT", "INTERSECT", "FOR", "LOCK"]
    /// The words that may come right before a select item.
    static let itemStarts: Set<String> = ["SELECT", "DISTINCT", "ALL", "DISTINCTROW", "HIGH_PRIORITY", "STRAIGHT_JOIN", "SQL_SMALL_RESULT", "SQL_BIG_RESULT",
                                          "SQL_BUFFER_RESULT", "SQL_NO_CACHE", "SQL_CALC_FOUND_ROWS"]

    /// Whether the token before `index` starts a select item: SELECT (or one of its modifiers) or a comma.
    private static func startsItem(_ tokens: [Token], before index: Int, bytes: [UInt8]) -> Bool {
        guard index > 0 else { return false }
        let previous = tokens[index - 1]
        return previous.isPunctuation(",", in: bytes) || (previous.kind == .word && itemStarts.contains(previous.upper(bytes)))
    }

    /// Whether the token after `last` ends a select item: a comma, a closing parenthesis, a semicolon, the end, or a
    /// word that ends the select list.
    private static func endsItem(_ tokens: [Token], after last: Int, bytes: [UInt8]) -> Bool {
        guard last + 1 < tokens.count else { return true }
        let next = tokens[last + 1]
        if next.isPunctuation(",", in: bytes) || next.isPunctuation(")", in: bytes) || next.isPunctuation(";", in: bytes) { return true }
        return next.kind == .word && clauseWords.contains(next.upper(bytes))
    }

    /// The system variable at `index` (`@@name`, `@@global.name`, `@@session.name`): its last token, its scope in upper
    /// case (empty when none) and its name in lower case.
    private static func systemVariable(_ tokens: [Token], at index: Int, bytes: [UInt8]) -> (Int, String, String)? {
        guard index + 1 < tokens.count, tokens[index + 1].isAdjacent(to: tokens[index]),
              tokens[index + 1].kind == .word || tokens[index + 1].kind == .quotedName else { return nil }
        let first = tokens[index + 1]
        let scope = first.upper(bytes)
        if first.kind == .word, ["GLOBAL", "SESSION", "LOCAL"].contains(scope), index + 3 < tokens.count,
           tokens[index + 2].isPunctuation(".", in: bytes), tokens[index + 2].isAdjacent(to: first), tokens[index + 3].isAdjacent(to: tokens[index + 2]) {
            return (index + 3, scope == "LOCAL" ? "SESSION" : scope, tokens[index + 3].name(bytes))
        }
        return (index + 1, "", first.name(bytes))
    }

    /// The index of the value after `= ` or `:=` following the token at `index`.
    private static func assignedValue(_ tokens: [Token], after index: Int, bytes: [UInt8]) -> Int? {
        var cursor = index + 1
        if cursor < tokens.count, tokens[cursor].isPunctuation(":", in: bytes) { cursor += 1 }
        guard cursor < tokens.count, tokens[cursor].isPunctuation("=", in: bytes), cursor + 1 < tokens.count else { return nil }
        return cursor + 1
    }

    /// Whether a value turns a setting off: 0, OFF or FALSE, bare or quoted.
    private static func isOff(_ token: Token, bytes: [UInt8]) -> Bool {
        let text = token.kind == .string ? token.stringValue(bytes).uppercased() : token.upper(bytes)
        return ["0", "OFF", "FALSE"].contains(text)
    }

    /// A string literal of `text`, its quotes doubled.
    static func literal(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "''") + "'"
    }

    /// A quoted name, its backticks doubled.
    static func quoted(_ name: String) -> String {
        "`" + name.replacingOccurrences(of: "`", with: "``") + "`"
    }

    /// Whether `text` matches a LIKE pattern (`%`, `_`, `\` escapes), ignoring case.
    static func like(_ text: String, pattern: String) -> Bool {
        let text = Array(text.lowercased().utf8)
        let pattern = Array(pattern.lowercased().utf8)
        func matches(_ t: Int, _ p: Int) -> Bool {
            if p == pattern.count { return t == text.count }
            switch pattern[p] {
            case UInt8(ascii: "%"):
                return (t...text.count).contains { matches($0, p + 1) }
            case UInt8(ascii: "_"):
                return t < text.count && matches(t + 1, p + 1)
            case UInt8(ascii: "\\") where p + 1 < pattern.count:
                return t < text.count && text[t] == pattern[p + 1] && matches(t + 1, p + 2)
            default:
                return t < text.count && text[t] == pattern[p] && matches(t + 1, p + 1)
            }
        }
        return matches(0, 0)
    }

    // MARK: Tokens

    /// A piece of a statement.
    struct Token: Hashable, Sendable {
        enum Kind: Hashable, Sendable {
            /// A name or keyword, or a number.
            case word
            /// A name in backticks.
            case quotedName
            /// A string in single or double quotes.
            case string
            /// `@@`.
            case systemVariable
            /// `@name`.
            case userVariable
            /// One character of anything else.
            case punctuation
        }

        var kind: Kind
        var range: Range<Int>
        /// Where the token before it ended, to tell `@@name` from `@@ name`.
        var gapBefore: Bool

        func upper(_ bytes: [UInt8]) -> String {
            kind == .word ? String(decoding: bytes[range], as: UTF8.self).uppercased() : ""
        }

        /// A word or quoted name, in lower case and without its backticks.
        func name(_ bytes: [UInt8]) -> String {
            switch kind {
            case .word: String(decoding: bytes[range], as: UTF8.self).lowercased()
            case .quotedName: String(decoding: bytes[range.dropFirst().dropLast()], as: UTF8.self).replacingOccurrences(of: "``", with: "`").lowercased()
            default: ""
            }
        }

        /// A string’s value, without quotes and with escapes undone.
        func stringValue(_ bytes: [UInt8]) -> String {
            guard kind == .string, range.count >= 2 else { return "" }
            let quote = bytes[range.lowerBound]
            var value: [UInt8] = []
            var cursor = range.lowerBound + 1
            while cursor < range.upperBound - 1 {
                let byte = bytes[cursor]
                if byte == UInt8(ascii: "\\"), cursor + 1 < range.upperBound - 1 {
                    value.append(UInt8(ascii: "\\"))
                    value.append(bytes[cursor + 1])
                    cursor += 2
                } else if byte == quote, cursor + 1 < range.upperBound - 1, bytes[cursor + 1] == quote {
                    value.append(quote)
                    cursor += 2
                } else {
                    value.append(byte)
                    cursor += 1
                }
            }
            return String(decoding: value, as: UTF8.self)
        }

        func isPunctuation(_ character: Character, in bytes: [UInt8]) -> Bool {
            kind == .punctuation && character.asciiValue == bytes[range.lowerBound]
        }

        /// Whether it follows `other` with nothing between.
        func isAdjacent(to other: Token) -> Bool {
            !gapBefore && other.range.upperBound == range.lowerBound
        }
    }

    /// The statement’s tokens, without spaces and comments.
    static func tokens(_ bytes: [UInt8]) -> [Token] {
        var tokens: [Token] = []
        var index = 0
        var gap = false
        func isWordByte(_ byte: UInt8) -> Bool {
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A) || byte == 0x5F || byte == 0x24 || byte >= 0x80
        }
        func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (byte >= 0x09 && byte <= 0x0D) }
        while index < bytes.count {
            let byte = bytes[index]
            let start = index
            if isSpace(byte) {
                while index < bytes.count, isSpace(bytes[index]) { index += 1 }
                gap = true
                continue
            }
            if byte == UInt8(ascii: "#") || (byte == UInt8(ascii: "-") && index + 1 < bytes.count && bytes[index + 1] == UInt8(ascii: "-")
                && (index + 2 == bytes.count || isSpace(bytes[index + 2]) || bytes[index + 2] < 0x20)) {
                while index < bytes.count, bytes[index] != 0x0A { index += 1 }
                gap = true
                continue
            }
            if byte == UInt8(ascii: "/"), index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "*") {
                index += 2
                while index + 1 < bytes.count, !(bytes[index] == UInt8(ascii: "*") && bytes[index + 1] == UInt8(ascii: "/")) { index += 1 }
                index = min(index + 2, bytes.count)
                gap = true
                continue
            }
            var kind = Token.Kind.punctuation
            switch byte {
            case UInt8(ascii: "'"), UInt8(ascii: "\""):
                kind = .string
                index += 1
                while index < bytes.count {
                    if bytes[index] == UInt8(ascii: "\\") {
                        index += 2
                    } else if bytes[index] == byte {
                        if index + 1 < bytes.count, bytes[index + 1] == byte {
                            index += 2
                        } else {
                            index += 1
                            break
                        }
                    } else {
                        index += 1
                    }
                }
                index = min(index, bytes.count)
            case UInt8(ascii: "`"):
                kind = .quotedName
                index += 1
                while index < bytes.count {
                    if bytes[index] == UInt8(ascii: "`") {
                        if index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "`") {
                            index += 2
                        } else {
                            index += 1
                            break
                        }
                    } else {
                        index += 1
                    }
                }
            case UInt8(ascii: "@"):
                if index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "@") {
                    kind = .systemVariable
                    index += 2
                } else {
                    kind = .userVariable
                    index += 1
                    while index < bytes.count, isWordByte(bytes[index]) || bytes[index] == UInt8(ascii: ".") { index += 1 }
                }
            default:
                if isWordByte(byte) {
                    kind = .word
                    while index < bytes.count, isWordByte(bytes[index]) { index += 1 }
                } else {
                    index += 1
                }
            }
            tokens.append(Token(kind: kind, range: start..<index, gapBefore: gap))
            gap = false
        }
        return tokens
    }
}
