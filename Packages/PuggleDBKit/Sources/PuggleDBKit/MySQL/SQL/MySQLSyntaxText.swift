import Foundation

/// MySQL’s names, literals and parameters as text: what the dialect’s quoting, literal, parameter and filter members do.
enum MySQLSyntaxText {
    // MARK: Names

    /// `name` as MySQL refers to it: as it is when it’s a plain name (ASCII letters, digits, `_` and `$`, not starting
    /// with a digit or `$`, not a reserved word, and not a character set’s introducer like `_utf8mb4`), otherwise in
    /// backticks with any backtick doubled: `orders`, `` `Order Lines` ``, `` `order` ``, `` `2024` ``. Backticks quote
    /// names whatever the SQL mode.
    static func quoteIdentifier(_ name: String) -> String {
        isPlainIdentifier(name) ? name : MySQLQuoting.name(name)
    }

    /// Whether `name` can be written without backticks.
    static func isPlainIdentifier(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first == "_" || isASCIILetter(first) else { return false }
        guard name.unicodeScalars.allSatisfy({ $0 == "_" || $0 == "$" || isASCIILetter($0) || ("0"..."9").contains($0) }) else { return false }
        let lowered = name.lowercased()
        if MySQLVocabulary.reservedKeywords.contains(lowered) { return false }
        if lowered.hasPrefix("_"), MySQLVocabulary.characterSets.contains(String(lowered.dropFirst())) { return false }
        return true
    }

    private static func isASCIILetter(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
    }

    /// An object’s name with its database, each part quoted as needed: `shop.orders`, `` `my shop`.`Order Lines` ``; the
    /// name alone without a database. (MySQL’s database is its schema, so a reference that names a schema rather than a
    /// database uses it.)
    static func qualifiedName(_ object: RelationalObjectRef) -> String {
        let database = object.database.isEmpty ? object.schema : object.database
        return database.isEmpty ? quoteIdentifier(object.name) : quoteIdentifier(database) + "." + quoteIdentifier(object.name)
    }

    // MARK: Literals

    /// A string literal that’s safe in a statement: `'it''s'`. Unless `NO_BACKSLASH_ESCAPES` is on, a backslash is
    /// written `\\` and a NUL `\0`, so the server reads the text back exactly; with it on, a backslash is plain text and
    /// stays one.
    static func stringLiteral(_ text: String, backslashEscapes: Bool = true) -> String {
        MySQLQuoting.string(text, backslashEscapes: backslashEscapes)
    }

    /// A value written for MySQL with its type: numbers as they are (`42`, `12.50`, `18446744073709551615`; one a FLOAT
    /// doesn’t hold exactly as the FLOAT it is, `CAST(1.1 AS FLOAT)`, so it equals the column’s value), `1` or `0` for
    /// booleans, `0x…` for binary (`X''` when empty), `b'…'` for bit strings, `CAST('…' AS JSON)` for JSON,
    /// `ST_GeomFromText('…', srid)` for spatial values (WKT, with an `SRID=n;` prefix when it has one, in the axis order
    /// `ST_AsText` writes), `NULL`, and anything else (dates, times, text, ENUM and SET labels) as a string literal,
    /// which MySQL converts to the column’s type. For MariaDB (`isMariaDB`), JSON as its string literal and vectors
    /// through `VEC_FromText`.
    static func typedLiteral(_ text: String?, type: RelationalColumnType, backslashEscapes: Bool = true, castsToFloat: Bool = true,
                             isMariaDB: Bool = false) -> String {
        guard let text else { return "NULL" }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        func literal() -> String { stringLiteral(text, backslashEscapes: backslashEscapes) }
        switch type.category {
        case .boolean:
            switch trimmed.lowercased() {
            case "1", "true", "t", "yes", "y", "on": return "1"
            case "0", "false", "f", "no", "n", "off": return "0"
            default: return isInteger(trimmed) ? trimmed : literal()
            }
        case .integer:
            return isInteger(trimmed) ? trimmed : literal()
        case .decimal, .money:
            return isDecimal(trimmed) ? trimmed : literal()
        case .floatingPoint:
            guard isFloat(trimmed) else { return literal() }
            return MySQLQueryText.valueKind(type) == .float ? MySQLNumberText.floatLiteral(trimmed, castsToFloat: castsToFloat) : trimmed
        case .binary:
            if trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X") {
                let digits = trimmed.dropFirst(2)
                if digits.unicodeScalars.allSatisfy(\.properties.isASCIIHexDigit), digits.count.isMultiple(of: 2) {
                    return digits.isEmpty ? "X''" : "0x" + digits.uppercased()
                }
            }
            return literal()
        case .bitString:
            if !trimmed.isEmpty, trimmed.allSatisfy({ $0 == "0" || $0 == "1" }) { return "b'" + trimmed + "'" }
            return isInteger(trimmed) ? trimmed : literal()
        case .json:
            return isMariaDB ? literal() : "CAST(" + literal() + " AS JSON)"
        case .vector where isMariaDB:
            // MariaDB’s results give a vector as its bytes (`0x…`), which are the vector.
            return MySQLQueryText.binaryLiteral(trimmed) ?? "VEC_FromText(" + literal() + ")"
        case .spatial:
            if trimmed.uppercased().hasPrefix("SRID="), let semicolon = trimmed.firstIndex(of: ";"),
               let srid = Int(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 5)..<semicolon]) {
                let wkt = String(trimmed[trimmed.index(after: semicolon)...])
                return "ST_GeomFromText(" + stringLiteral(wkt, backslashEscapes: backslashEscapes) + ", \(srid))"
            }
            return "ST_GeomFromText(" + literal() + ")"
        default:
            return literal()
        }
    }

    /// Digits with an optional minus sign: a whole number MySQL takes as it is (BIGINT UNSIGNED included).
    static func isInteger(_ text: String) -> Bool {
        let digits = text.hasPrefix("-") ? text.dropFirst() : Substring(text)
        return !digits.isEmpty && digits.count <= 65 && digits.allSatisfy(\.isASCIIDigit)
    }

    /// Digits with an optional point and minus sign: an exact number.
    static func isDecimal(_ text: String) -> Bool {
        let body = text.hasPrefix("-") ? text.dropFirst() : Substring(text)
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, parts.contains(where: { !$0.isEmpty }), body.count <= 67 else { return false }
        return parts.allSatisfy { $0.allSatisfy(\.isASCIIDigit) }
    }

    /// A decimal with an optional exponent: `1.5`, `-2e10`, `6.02E+23`.
    static func isFloat(_ text: String) -> Bool {
        let parts = text.lowercased().split(separator: "e", omittingEmptySubsequences: false)
        guard parts.count <= 2, let mantissa = parts.first, isDecimal(String(mantissa)) else { return false }
        guard parts.count == 2 else { return true }
        let exponent = parts[1].hasPrefix("+") ? parts[1].dropFirst() : parts[1]
        return isInteger(String(exponent))
    }

    // MARK: Parameters

    /// The parameters a statement uses, in order of first use: `?1`, `?2`… for each `?` (by position), and `:name` for
    /// each name (a name used again, in any case, counts once). `?` and `:name` inside strings, names and comments are
    /// text.
    static func parameterNames(in sql: String, mode: MySQLSyntaxMode) -> [String] {
        var names: [String] = []
        var seen: Set<String> = []
        var positional = 0
        for placeholder in placeholders(in: sql, mode: mode) {
            switch placeholder {
            case .positional:
                positional += 1
                names.append("?\(positional)")
            case .named(let name):
                if seen.insert(name.lowercased()).inserted { names.append(":" + name) }
            }
        }
        return names
    }

    /// The statement as it’s sent, every `:name` written as `?` (MySQL’s prepared statements take parameters only by
    /// position), and a value for each `?`, in order: `?n` takes the value for `"?n"`, `:name` the value for `":name"`
    /// (or `"name"`, in any case); nil for NULL or a value not given. Whole numbers written plainly (no leading zero or
    /// plus sign) go as BIGINT (BIGINT UNSIGNED above its range), other exact numbers as DECIMAL, and the rest as text,
    /// which MySQL converts where the statement needs another type.
    static func prepare(_ sql: String, values: [String: String?], mode: MySQLSyntaxMode) -> (sql: String, parameters: [RelationalParameter]) {
        var named: [String: String?] = [:]
        for (key, value) in values {
            let bare = key.hasPrefix(":") ? String(key.dropFirst()) : key
            named[bare.lowercased()] = value
        }
        let split = MySQLSplit(sql, mode: mode)
        var output = ""
        var cursor = 0
        var parameters: [RelationalParameter] = []
        var positional = 0
        for token in split.source.tokens where MySQLTokenList.isCode(token) {
            switch token.kind {
            case .placeholder:
                positional += 1
                let value = values["?\(positional)"] ?? nil
                parameters.append(RelationalParameter(value: value, type: value.flatMap(parameterType)))
            case .namedParameter:
                let name = String(split.source.text(of: token).dropFirst())
                let value = named[name.lowercased()] ?? nil
                parameters.append(RelationalParameter(name: ":" + name, value: value, type: value.flatMap(parameterType)))
                output += split.source.text(NSRange(location: cursor, length: token.range.location - cursor)) + "?"
                cursor = token.end
            default:
                break
            }
        }
        guard cursor > 0 else { return (sql, parameters) }
        output += split.source.text(NSRange(location: cursor, length: split.source.units.count - cursor))
        return (output, parameters)
    }

    /// The type a parameter’s value is sent as; nil for text.
    static func parameterType(_ value: String) -> RelationalColumnType? {
        let digits = value.hasPrefix("-") ? value.dropFirst() : Substring(value)
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCIIDigit || $0 == "." }) else { return nil }
        let whole = digits.split(separator: ".", omittingEmptySubsequences: false).first ?? ""
        // A leading zero (`007`) is text that only looks like a number.
        if whole.count > 1, whole.hasPrefix("0") { return nil }
        if !digits.contains(".") {
            if Int64(value) != nil { return RelationalColumnType(name: "bigint", category: .integer) }
            if !value.hasPrefix("-"), UInt64(value) != nil { return RelationalColumnType(name: "bigint unsigned", category: .integer) }
            return isDecimal(value) ? RelationalColumnType(name: "decimal", category: .decimal) : nil
        }
        return isDecimal(value) && !whole.isEmpty ? RelationalColumnType(name: "decimal", category: .decimal) : nil
    }

    /// A parameter where a statement uses one.
    private enum Placeholder {
        case positional
        case named(String)
    }

    /// The statement’s `?` and `:name` parameters, in order.
    private static func placeholders(in sql: String, mode: MySQLSyntaxMode) -> [Placeholder] {
        let split = MySQLSplit(sql, mode: mode)
        return split.source.tokens.compactMap { token in
            guard MySQLTokenList.isCode(token) else { return nil }
            switch token.kind {
            case .placeholder: return .positional
            case .namedParameter: return .named(String(split.source.text(of: token).dropFirst()))
            default: return nil
            }
        }
    }

    // MARK: Filter clauses

    /// Words that would start a statement, or bring in another query, in a filter: anything but a condition or an order.
    private static let foreignWords: Set<String> = [
        "select", "insert", "update", "delete", "replace", "create", "alter", "drop", "rename", "truncate", "call", "do", "handler", "load", "import",
        "show", "describe", "explain", "analyze", "optimize", "repair", "use", "set", "start", "begin", "commit", "rollback", "savepoint", "release",
        "lock", "unlock", "xa", "prepare", "execute", "deallocate", "grant", "revoke", "flush", "kill", "reset", "purge", "change", "stop", "install",
        "uninstall", "clone", "shutdown", "restart", "help", "cache", "binlog", "signal", "resignal", "union", "intersect", "except", "into",
    ]

    /// The first thing in a WHERE or ORDER BY clause’s text that keeps it from being sent: an unclosed string, name or
    /// comment, an unbalanced parenthesis, a semicolon or a delimiter, a comment to the line’s end (which would hide
    /// what PuggleDB adds after the filter), a version comment (whose text runs or not by the server’s version), a client
    /// command, or a word that would start a statement of its own or bring in another query. The text is read as it’s
    /// typed, and exactly as the server reads it.
    static func clauseProblem(in text: String, mode: MySQLSyntaxMode) -> (message: String, range: NSRange)? {
        let problems = clauseProblems(MySQLSplit(text, mode: mode, clientCommands: false)) + clauseProblems(MySQLSplit(text, mode: mode, reading: MySQLServerReading()))
        return problems.min { $0.1.location < $1.1.location }.map { (message: $0.0, range: $0.1) }
    }

    /// What keeps a clause from being sent, as one way of reading it finds it.
    private static func clauseProblems(_ split: MySQLSplit) -> [(String, NSRange)] {
        let source = split.source
        var problems: [(String, NSRange)] = []
        for token in source.tokens {
            if token.isUnterminated {
                let first = source.text(NSRange(location: token.range.location, length: 1))
                switch token.kind {
                case .string, .userVariable:
                    let quote = token.kind == .userVariable ? source.text(NSRange(location: token.range.location + 1, length: 1)) : first
                    problems.append(("This string isn’t closed: it needs a \(quote) at its end.", NSRange(location: token.range.location, length: 1)))
                case .nationalString, .hexLiteral, .bitLiteral:
                    problems.append(("This string isn’t closed: it needs a ' at its end.", NSRange(location: token.range.location, length: 2)))
                case .quotedName:
                    problems.append(("This quoted name isn’t closed: it needs a \(first) at its end.", NSRange(location: token.range.location, length: 1)))
                case .comment:
                    problems.append(("This comment isn’t closed: it needs */ at its end.", NSRange(location: token.range.location, length: 2)))
                default:
                    break
                }
            }
            switch token.kind {
            case .comment where !source.isBlockComment(token):
                problems.append(("A comment to the end of the line would hide what PuggleDB adds after the filter: use /* … */ instead.", token.range))
            case .delimiter:
                problems.append(("A delimiter would end the statement here.", token.range))
            case .directive:
                problems.append(("“\(source.text(of: token))” is a client command, which a filter can’t hold.", token.range))
            case .conditionalStart:
                problems.append(("The server runs the text of a /*! … */ comment or skips it, by its version: write the condition itself.", token.range))
            case .hintStart:
                if !source.tokens.contains(where: { $0.kind == .commentEnd && $0.range.location > token.range.location }) {
                    problems.append(("This comment isn’t closed: it needs */ at its end.", NSRange(location: token.range.location, length: 2)))
                }
            default:
                break
            }
        }
        let list = MySQLTokenList(split)
        var open: [Int] = []
        for position in 0..<list.count {
            guard let token = list.token(position) else { continue }
            if list.isMark(position, "(") {
                open.append(position)
            } else if list.isMark(position, ")") {
                if open.popLast() == nil { problems.append(("This parenthesis closes nothing.", token.range)) }
            } else if list.isMark(position, ";") {
                problems.append(("A semicolon would end the statement here.", token.range))
            } else if open.isEmpty, let word = list.word(position), foreignWords.contains(word), !(list.isMark(position + 1, "(") && callsFunction(word)),
                      !list.isMark(position - 1, ".") {
                let what = source.text(of: token)
                if ["union", "intersect", "except"].contains(word) {
                    problems.append(("“\(what)” would bring in another query here: the filter can only hold a condition or an order.", token.range))
                } else if word == "into" {
                    problems.append(("“\(what)” would send the rows somewhere else: the filter can only hold a condition or an order.", token.range))
                } else {
                    problems.append(("“\(what)” would start a statement of its own here: the filter can only hold a condition or an order.", token.range))
                }
            }
        }
        for position in open {
            if let token = list.token(position) { problems.append(("This parenthesis isn’t closed.", token.range)) }
        }
        return problems
    }

    /// Whether a word right before `(` calls a function: one of MySQL’s (REPLACE, INSERT, TRUNCATE), or a stored one, which
    /// no reserved word names (UNION, SELECT).
    private static func callsFunction(_ word: String) -> Bool {
        MySQLVocabulary.functionsByName[word] != nil || !MySQLVocabulary.reservedKeywords.contains(word)
    }
}
