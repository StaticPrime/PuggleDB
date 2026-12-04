import Foundation

/// T-SQL’s names, literals and parameters as text: what the dialect’s quoting, literal and parameter members do.
enum TSQLText {
    // MARK: Names

    /// `name` as T-SQL refers to it: as it is when it’s a regular identifier (a letter, `_` or `#` first, then letters,
    /// digits and `@ $ # _`, and not a reserved keyword), otherwise in brackets with any `]` doubled: `orders`,
    /// `#recent`, `[Order Lines]`, `[order]`, `[2024]`.
    static func quoteIdentifier(_ name: String) -> String {
        isRegularIdentifier(name) ? name : "[" + ScalarText.doubling("]", in: name) + "]"
    }

    /// Whether `name` can be written without brackets. Its ASCII is checked scalar by scalar: a letter can join the `;`
    /// or `]` after it into one character, which is a letter to Swift and two to the server.
    static func isRegularIdentifier(_ name: String) -> Bool {
        guard let first = name.first, first.isLetter || first == "_" || first == "#" else { return false }
        guard name.allSatisfy({ $0.isLetter || $0.isNumber || "@$#_".contains($0) }), name.unicodeScalars.allSatisfy(isRegular) else { return false }
        return !TSQLVocabulary.reservedKeywords.contains(name.lowercased())
    }

    /// Whether a scalar can be part of a name without brackets, as far as that shows in it alone: no white space, and of
    /// ASCII only letters, digits and `@ $ # _`.
    private static func isRegular(_ scalar: Unicode.Scalar) -> Bool {
        guard scalar.isASCII else { return !scalar.properties.isWhitespace }
        return scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || scalar == "@" || scalar == "$" || scalar == "#" || scalar == "_"
    }

    /// An object’s name with its schema (and database, when asked), each part quoted as needed: `dbo.orders`,
    /// `[Sales Data].[Order Lines]`, `shop.dbo.orders`.
    static func qualifiedName(_ object: RelationalObjectRef, includingDatabase: Bool = false) -> String {
        var parts: [String] = []
        if includingDatabase, !object.database.isEmpty { parts.append(quoteIdentifier(object.database)) }
        if !object.schema.isEmpty { parts.append(quoteIdentifier(object.schema)) } else if includingDatabase, !object.database.isEmpty { parts.append("") }
        parts.append(quoteIdentifier(object.name))
        return parts.joined(separator: ".")
    }

    // MARK: Literals

    /// A Unicode string literal that’s always safe in a statement: `N'it''s'` (`'it''s'`, of the database’s code page,
    /// when not `national`, for ASCII text). A NUL character, and a line break right after a backslash (which T-SQL would
    /// take for a line continuation, dropping both), are joined on as `NCHAR(…)` (`CHAR(…)`), and the first piece is made
    /// a max type when the text is longer than the server keeps of joined pieces that aren’t (4,000 characters, or 8,000
    /// of a code page). Characters beyond the Basic Multilingual Plane (emoji) stay whole, as the surrogate pair the
    /// server stores. Where only a constant may stand, such as a procedure’s argument, text that `needsJoining` goes
    /// through a variable.
    static func stringLiteral(_ text: String, national: Bool = true) -> String {
        let prefix = national ? "N'" : "'"
        let character = national ? "NCHAR" : "CHAR"
        var pieces: [String] = []
        var current = ""
        var previousWasBackslash = false
        func close() {
            if !current.isEmpty || pieces.isEmpty { pieces.append(prefix + current + "'") }
            current = ""
        }
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value == 0 || ((value == 0x0A || value == 0x0D) && previousWasBackslash) {
                close()
                pieces.append("\(character)(\(value))")
                previousWasBackslash = false
                continue
            }
            if value == 0x27 {
                current += "''"
            } else {
                current.unicodeScalars.append(scalar)
            }
            previousWasBackslash = value == 0x5C
        }
        if !current.isEmpty || pieces.isEmpty { close() }
        if pieces.count > 1, text.utf16.count > (national ? 4_000 : 8_000) {
            pieces[0] = "CAST(" + pieces[0] + (national ? " AS nvarchar(max))" : " AS varchar(max))")
        }
        return pieces.joined(separator: " + ")
    }

    /// Whether `stringLiteral` writes the text as pieces joined with `+` rather than as one literal: it has a NUL
    /// character, or a line break right after a backslash.
    static func needsJoining(_ text: String) -> Bool {
        var previousWasBackslash = false
        for scalar in text.unicodeScalars {
            if scalar.value == 0 || ((scalar == "\n" || scalar == "\r") && previousWasBackslash) { return true }
            previousWasBackslash = scalar == "\\"
        }
        return false
    }

    /// Why `text` can’t go where T-SQL takes only quoted text, not even a variable (a password, a file’s path in CREATE
    /// DATABASE, an event session’s filter), as a sentence naming it `subject` (“The password”) and what the place takes
    /// (“a password”); nil when it can. Text that `needsJoining` can only be written as an expression.
    static func quotedOnlyProblem(_ text: String, _ subject: String, takes what: String) -> String? {
        guard needsJoining(text) else { return nil }
        if text.unicodeScalars.contains("\u{0}") {
            return "\(subject) can’t hold a NUL character: SQL Server takes \(what) only as quoted text, which can’t hold one."
        }
        return lineEndProblem(subject, takes: what)
    }

    /// The sentence for text with a backslash right before a line break where T-SQL takes only quoted text.
    static func lineEndProblem(_ subject: String, takes what: String) -> String {
        "\(subject) can’t end a line with a backslash: SQL Server takes \(what) only as quoted text, where it drops a backslash at the end of a line "
            + "along with the line break."
    }

    /// A value written for T-SQL with its type: numbers as they are (`42`, `12.50`), `1`/`0` for bit, text as `N'…'`
    /// (`'…'` for ASCII in a non-Unicode type), binary as `0x…`, `NULL`, and anything else cast from text with the
    /// column’s type: `CAST(N'2024-03-01T10:00:00' AS datetime2(0))`. datetime and smalldatetime go through
    /// `CONVERT(…, 126)`, so the session’s date format can’t misread them.
    static func typedLiteral(_ text: String?, type: RelationalColumnType) -> String {
        guard let text else { return "NULL" }
        let name = type.name.trimmingCharacters(in: .whitespaces)
        let lowered = name.lowercased()
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        func cast() -> String { name.isEmpty ? stringLiteral(text) : "CAST(\(stringLiteral(text)) AS \(name))" }
        switch type.category {
        case .boolean:
            switch trimmed.lowercased() {
            case "1", "true", "t", "yes", "y": return "1"
            case "0", "false", "f", "no", "n": return "0"
            default: return cast()
            }
        case .integer:
            return isInteger(trimmed) ? trimmed : cast()
        case .decimal, .money:
            return isDecimal(trimmed) ? trimmed : cast()
        case .floatingPoint:
            return isFloat(trimmed) ? trimmed : cast()
        case .binary:
            if trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X"), trimmed.dropFirst(2).utf8.allSatisfy(SQLServerQueryText.isHexDigit) {
                return "0x" + trimmed.dropFirst(2).uppercased()
            }
            return cast()
        case .text:
            let unicode = lowered.hasPrefix("n") || lowered == "sysname" || lowered.isEmpty || lowered.contains("utf8")
            if !unicode, text.unicodeScalars.allSatisfy({ $0.isASCII }) { return stringLiteral(text, national: false) }
            return stringLiteral(text)
        case .date, .time, .timestamp, .timestampWithTimeZone:
            let isOldDateTime = lowered.hasPrefix("smalldatetime")
                || (lowered.hasPrefix("datetime") && !lowered.hasPrefix("datetime2") && !lowered.hasPrefix("datetimeoffset"))
            guard isOldDateTime else { return cast() }
            // datetime reads `yyyymmdd` and `yyyy-mm-ddThh:mi:ss` the same whatever the session’s date format.
            if trimmed.count == 10, trimmed.dropFirst(4).first == "-" { return "CAST(\(stringLiteral(trimmed.replacingOccurrences(of: "-", with: ""))) AS \(name))" }
            return "CONVERT(\(name), \(stringLiteral(isoDateTime(trimmed))), 126)"
        case .spatial:
            if trimmed.uppercased().hasPrefix("SRID="), let semicolon = trimmed.firstIndex(of: ";"),
               let srid = Int(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 5)..<semicolon]) {
                let kind = lowered.hasPrefix("geography") ? "geography" : "geometry"
                return "\(kind)::STGeomFromText(\(stringLiteral(String(trimmed[trimmed.index(after: semicolon)...]))), \(srid))"
            }
            return cast()
        default:
            return cast()
        }
    }

    /// `2024-03-01 10:00:00.123` as `2024-03-01T10:00:00.123`, the form datetime reads the same in every language.
    private static func isoDateTime(_ text: String) -> String {
        guard text.count > 10, text.dropFirst(10).first == " " else { return text }
        return String(text.prefix(10)) + "T" + text.dropFirst(11)
    }

    private static func isInteger(_ text: String) -> Bool {
        let digits = text.hasPrefix("-") || text.hasPrefix("+") ? text.dropFirst() : Substring(text)
        return !digits.isEmpty && digits.allSatisfy(\.isASCIIDigit) && digits.count <= 38
    }

    private static func isDecimal(_ text: String) -> Bool {
        let body = text.hasPrefix("-") || text.hasPrefix("+") ? text.dropFirst() : Substring(text)
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, parts.contains(where: { !$0.isEmpty }) else { return false }
        return parts.allSatisfy { $0.allSatisfy(\.isASCIIDigit) }
    }

    private static func isFloat(_ text: String) -> Bool {
        let parts = text.lowercased().split(separator: "e", omittingEmptySubsequences: false)
        guard parts.count <= 2, let mantissa = parts.first, isDecimal(String(mantissa)) else { return false }
        return parts.count == 1 || isInteger(String(parts[1]))
    }

    // MARK: Parameters

    /// The `@names` a script uses without declaring, in order of first use: not `@@globals`, not variables its batch
    /// declares (or a module’s parameters), not the parameter names of an EXEC (`@objname = …`).
    static func parameterNames(in sql: String) -> [String] {
        let list = TSQLTokenList(TSQLSource(sql))
        let parser = TSQLStatementParser(list: list)
        var names: [String] = []
        var seen: Set<String> = []
        for batch in list.batches {
            let statements = parser.statements(in: batch)
            let declared = TSQLTokenClassifier.declaredVariables(in: statements, list: list)
            let argumentNames = execArgumentNames(in: statements, list: list)
            for position in batch where list.token(position)?.kind == .variable && !argumentNames.contains(position) {
                let name = list.text(position..<(position + 1))
                let key = name.lowercased()
                guard !declared.contains(key), seen.insert(key).inserted else { continue }
                names.append(name)
            }
        }
        return names
    }

    /// The positions of the parameter names an EXEC passes values to (`@name =` in its arguments).
    private static func execArgumentNames(in statements: [TSQLStatement], list: TSQLTokenList) -> Set<Int> {
        var positions: Set<Int> = []
        for statement in statements.flatMap(\.simpleStatements) {
            let range = statement.positions
            guard let exec = range.first(where: { list.isWord($0, "exec") || list.isWord($0, "execute") }) else { continue }
            var depth = 0
            for position in (exec + 1)..<range.upperBound {
                if list.isMark(position, "(") { depth += 1 } else if list.isMark(position, ")") { depth -= 1 }
                guard depth == 0, list.token(position)?.kind == .variable, list.isMark(position + 1, "=") else { continue }
                // `EXEC @rc = name` stores the return status: that one is a variable, not an argument’s name.
                if position == exec + 1 { continue }
                positions.insert(position)
            }
        }
        return positions
    }

    /// The SQL to send with the values of its undeclared parameters (by name, with or without `@`, in any case; nil for
    /// NULL), and the parameters in the order they’re used. The SQL doesn’t change: sp_executesql takes `@names` as they
    /// are. Whole numbers go as int (bigint when they’re larger), other exact numbers as decimal(38, scale), and the rest
    /// as nvarchar(max), which SQL Server converts where the statement needs another type.
    static func prepare(_ sql: String, values: [String: String?]) -> (sql: String, parameters: [RelationalParameter]) {
        var lookup: [String: String?] = [:]
        for (key, value) in values {
            let bare = key.hasPrefix("@") ? String(key.dropFirst()) : key
            lookup[bare.lowercased()] = value
        }
        let parameters = parameterNames(in: sql).map { name -> RelationalParameter in
            let value = lookup[String(name.dropFirst()).lowercased()] ?? nil
            return RelationalParameter(name: name, value: value, type: value.map(parameterType))
        }
        return (sql, parameters)
    }

    /// The type a parameter’s value is sent as.
    private static func parameterType(_ value: String) -> RelationalColumnType {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if isInteger(trimmed), let number = Int64(trimmed) {
            return Int32(exactly: number) != nil ? RelationalColumnType(name: "int", category: .integer) : RelationalColumnType(name: "bigint", category: .integer)
        }
        if isDecimal(trimmed), trimmed.contains("."), trimmed.filter(\.isASCIIDigit).count <= 38 {
            let scale = trimmed.split(separator: ".", omittingEmptySubsequences: false).last?.count ?? 0
            return RelationalColumnType(name: "decimal(38,\(min(scale, 38)))", category: .decimal)
        }
        return RelationalColumnType(name: "nvarchar(max)", category: .text)
    }

    // MARK: Filter clauses

    /// The first thing in a WHERE or ORDER BY clause’s text that keeps it from being sent: an unclosed string, name or
    /// comment, an unbalanced parenthesis, a semicolon, or a word that would start a statement of its own.
    static func clauseProblem(in text: String) -> (message: String, range: NSRange)? {
        let source = TSQLSource(text, clientCommands: false)
        let list = TSQLTokenList(source)
        var problems: [(String, NSRange)] = []
        for token in source.tokens where token.isUnterminated {
            switch token.kind {
            case .string, .nationalString:
                problems.append(("This string isn’t closed: it needs a ' at its end.", NSRange(location: token.range.location, length: token.kind == .string ? 1 : 2)))
            case .quoted:
                problems.append(("This quoted name isn’t closed: it needs a \" at its end.", NSRange(location: token.range.location, length: 1)))
            case .bracketed:
                problems.append(("This name in brackets isn’t closed: it needs a ] at its end.", NSRange(location: token.range.location, length: 1)))
            case .comment:
                problems.append(("This comment isn’t closed: it needs */ at its end.", NSRange(location: token.range.location, length: 2)))
            default:
                break
            }
        }
        var open: [Int] = []
        let parser = TSQLStatementParser(list: list)
        var state = TSQLStatementParser.SimpleState(kind: "select", start: 0)
        state.sourceStarted = true
        for position in 0..<list.count {
            guard let token = list.token(position) else { continue }
            if list.isMark(position, "(") {
                open.append(position)
            } else if list.isMark(position, ")") {
                if open.popLast() == nil { problems.append(("This parenthesis closes nothing.", token.range)) }
            } else if list.isMark(position, ";") {
                problems.append(("A semicolon would end the statement here.", token.range))
            } else if open.isEmpty, position > 0, list.word(position) != nil, parser.startsStatement(at: position, state: &state) {
                problems.append(("“\(source.text(of: token))” would start a statement of its own here: the filter can only hold a condition or an order.",
                                 token.range))
            }
        }
        for position in open {
            if let token = list.token(position) { problems.append(("This parenthesis isn’t closed.", token.range)) }
        }
        return problems.min { $0.1.location < $1.1.location }.map { (message: $0.0, range: $0.1) }
    }
}

/// Text for the places in a statement that take a constant or a variable but no expression: a procedure’s argument,
/// BACKUP’s and RESTORE’s options and devices, DBCC’s arguments. Text whose literal would be an expression (for the
/// dialect’s literal, text that `TSQLText.needsJoining`) is set in a variable declared before the statement (`@text1`
/// and on), of the type one literal of it would have had (`nvarchar(4000)`, or `nvarchar(max)` past 4,000
/// characters); the rest is written in place as one literal.
struct TSQLVariables {
    /// The DECLAREs to put before the statement, each ending with a line break; empty when nothing needed one.
    private(set) var declarations = ""
    /// The number of the last variable the batch declared, an earlier statement’s included: the next is
    /// `@text<count + 1>`, or the first number after it that names nothing in `taken`.
    private(set) var count: Int
    /// Variables the batch declares itself (a procedure’s output parameters), folded as `folded` folds them.
    private let taken: Set<String>
    /// How text is written as a literal: the dialect’s by default, a script’s in scripts.
    private let literal: (String) -> String
    /// Whether `literal` would write the text as an expression, so it needs a variable.
    private let needsVariable: (String) -> Bool

    /// Variables for a batch that has declared `count` of them already and declares `avoiding` itself.
    init(after count: Int = 0, avoiding taken: [String] = [], literal: @escaping (String) -> String = { TSQLText.stringLiteral($0) },
         needsVariable: @escaping (String) -> Bool = { TSQLText.needsJoining($0) }) {
        self.count = count
        self.taken = Set(taken.map(Self.folded))
        self.literal = literal
        self.needsVariable = needsVariable
    }

    /// `text` as one literal, or as the variable it’s set in.
    mutating func text(_ text: String) -> String {
        guard needsVariable(text) else { return literal(text) }
        repeat { count += 1 } while taken.contains(Self.folded("@text\(count)"))
        declarations += "DECLARE @text\(count) nvarchar(\(text.utf16.count > 4_000 ? "max" : "4000")) = \(literal(text));\n"
        return "@text\(count)"
    }

    /// `statement` after the DECLAREs it needs.
    func statement(_ statement: String) -> String {
        declarations + statement
    }

    /// A batch of its own: `write` gets the variables, and the ones it uses are declared before what it writes.
    static func declaring(_ write: (inout TSQLVariables) -> String) -> String {
        var variables = TSQLVariables()
        let statement = write(&variables)
        return variables.statement(statement)
    }

    /// A variable’s name as loosely as any collation compares names (case, width and accents ignored), so a name a
    /// batch declares is skipped whatever the server’s collation.
    private static func folded(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: nil)
    }
}
