import Foundation

/// A SQL statement read into what MongoDB runs: a find for a simple SELECT, an aggregation for anything a find can't
/// do (GROUP BY, JOIN, DISTINCT, aggregate functions, computed columns).
public struct SQLTranslation: Hashable, Sendable {
    public enum Query: Hashable, Sendable {
        /// Its filter, projection, sort, skip and limit.
        case find(QuerySpec)
        case aggregate(pipeline: [BSONDocument], options: AggregateOptions)
    }

    /// The collection in FROM (the first one, for a join).
    public var collection: String
    public var query: Query
    /// A find whose results keep `_id`, so they can be edited.
    public var isEditable: Bool

    public init(collection: String, query: Query, isEditable: Bool) {
        self.collection = collection
        self.query = query
        self.isEditable = isEditable
    }

    /// The translation as Query Code writes it out.
    public func queryCodeInput(database: String) -> QueryCodeInput {
        let namespace = CollectionNamespace(database: database, collection: collection)
        switch query {
        case .find(let spec): return .find(namespace, spec)
        case .aggregate(let pipeline, let options): return .aggregate(namespace, pipeline: pipeline, options: options)
        }
    }
}

/// Why a statement can't be translated, with where in its text.
public struct SQLError: Error, Hashable, Sendable, LocalizedError {
    public var message: String
    /// The UTF-16 range in the statement's text that's wrong (empty at the place, when it's something missing).
    public var range: NSRange
    /// 1-based line and column of `range`'s start.
    public var line: Int
    public var column: Int

    public init(message: String, range: NSRange, line: Int, column: Int) {
        self.message = message
        self.range = range
        self.line = line
        self.column = column
    }

    public var errorDescription: String? { "Line \(line), column \(column): \(message)" }
}

/// One statement of a script of several, separated by semicolons.
public struct SQLStatement: Hashable, Sendable {
    /// UTF-16 range in the script.
    public var range: NSRange
    public var text: String
    /// 1-based line of its first character.
    public var line: Int

    public init(range: NSRange, text: String, line: Int) {
        self.range = range
        self.text = text
        self.line = line
    }
}

/// SQL for MongoDB: SELECT statements read into finds and aggregations, the statements of a script, completions, and
/// the statement a new SQL tab starts with.
///
/// The SQL is standard SQL's SELECT:
///
///     SELECT [DISTINCT] columns FROM collection [[AS] alias]
///       [[INNER] JOIN | LEFT [OUTER] JOIN | CROSS JOIN | , collection [[AS] alias] [ON condition]]…
///       [WHERE condition] [GROUP BY expressions] [HAVING condition] [ORDER BY expression [ASC | DESC], …]
///       [LIMIT n [OFFSET m] | LIMIT m, n | OFFSET m [ROWS] [FETCH FIRST n ROWS ONLY]]
///
/// Keywords and functions read in any case. A column is a field's path (`address.city`, `items.0.sku` for an array
/// position), a part quoted in backticks, double quotes or brackets when it has spaces, dots or dashes; in a join it
/// starts with its collection's alias, or name. Values are text in single quotes, numbers (Int32 when they fit, then
/// Int64; with a point or an exponent, a Double), TRUE, FALSE, NULL, the shell's constructors (`ObjectId('…')`,
/// `ISODate('…')`, `NumberLong(…)`, `NumberDecimal('…')`, `UUID('…')`, `Timestamp(…)`, `BinData(…)`…) and
/// `date('2024-03-01')`. A MongoDB query document in braces is a condition, or what a field is compared with. The
/// functions are COUNT, SUM, AVG, MIN and MAX; CONCAT (and `||`), UPPER, LOWER, SUBSTRING, LENGTH and TRIM; ABS, ROUND,
/// CEIL and FLOOR; COALESCE, IFNULL and NULLIF; YEAR, MONTH, DAY, HOUR, MINUTE, SECOND, EXTRACT and NOW; with CASE and
/// CAST. Subqueries, UNION, window functions, RIGHT and FULL joins, and statements other than SELECT are refused,
/// saying what to do instead.
///
/// `SQLTranslator` says how a statement becomes a find or a pipeline, and `SQLExpressionWriter` how conditions keep
/// SQL's rules for NULL.
public enum SQLQuery {
    /// Translates one SELECT statement. Throws `SQLError` for what doesn't read or isn't supported, saying what is.
    ///
    /// The statement may end with a semicolon. The error's range, line and column are in `sql`: for a statement of a
    /// script, add its `SQLStatement.range.location` (and its line, less one) to place them in the script.
    public static func translate(_ sql: String) throws(SQLError) -> SQLTranslation {
        try SQLTranslator.translate(sql)
    }

    /// The statements of a script, for running the one at the cursor.
    ///
    /// A statement ends at a semicolon outside strings, comments, quoted names and documents, and its range takes the
    /// semicolon in. Comments before a statement belong to none; statements that are only a semicolon are skipped.
    public static func statements(in script: String) -> [SQLStatement] {
        let source = SQLSource(script)
        let lines = SQLLineTable(source.units)
        var statements: [SQLStatement] = []
        var first: SQLToken?
        var last: SQLToken?
        func close() {
            guard let first, let last else { return }
            let range = NSRange(location: first.range.location, length: NSMaxRange(last.range) - first.range.location)
            statements.append(SQLStatement(range: range, text: source.text(of: range), line: lines.line(of: first.range.location)))
        }
        for token in source.tokens where token.kind != .comment {
            let isSemicolon = token.kind == .punctuation && token.text == ";"
            if first == nil {
                if isSemicolon { continue }
                first = token
            }
            last = token
            if isSemicolon {
                close()
                first = nil
                last = nil
            }
        }
        close()
        return statements
    }

    /// Completions for the text before `cursor` (UTF-16): keywords and functions, collection names after FROM and
    /// JOIN, and the fields of the statement's collections elsewhere (`fields` gives a collection's).
    ///
    /// Fields are offered as they're written in the statement: bare for one collection without an alias, otherwise
    /// after their collection's alias (or name), and after `c.` as c's own. Keywords and functions come in capitals,
    /// or in lowercase when the word being typed is lowercase.
    public static func completions(in script: String, cursor: Int, collections: [String],
                                   fields: @Sendable (String) -> [String]) -> ShellCompletions {
        // The completer lives only for this call, so it can hold `fields` without it escaping.
        withoutActuallyEscaping(fields) { fields in
            SQLCompleter(script: script, cursor: cursor, collections: collections, fields: fields).completions()
        }
    }

    /// `SELECT * FROM orders`, the collection's name quoted when it needs to be.
    public static func selectAll(from collection: String) -> String {
        "SELECT * FROM " + quotedName(collection)
    }

    /// A name as a statement writes it: bare when it's a plain identifier, otherwise in backticks (a backtick in it
    /// doubled).
    static func quotedName(_ name: String) -> String {
        if isPlainIdentifier(name) { return name }
        return "`" + name.replacingOccurrences(of: "`", with: "``") + "`"
    }

    /// ASCII letters, digits and `_`, not starting with a digit, and not a word that reads as something else: a
    /// reserved word (`order`), or `CURRENT_TIMESTAMP`.
    static func isPlainIdentifier(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first == "_" || ("a"..."z").contains(first) || ("A"..."Z").contains(first) else {
            return false
        }
        let allowed = name.unicodeScalars.allSatisfy { $0 == "_" || ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) }
        let word = name.uppercased()
        return allowed && !SQLVocabulary.reserved.contains(word) && word != "CURRENT_TIMESTAMP"
    }
}

/// Tokens for coloring SQL in the editor.
///
/// Any text gets tokens, even text that isn't SQL, and ranges are UTF-16, so an emoji counts as two. Words are
/// keywords, functions (a known function before its `(`), constructors (`ObjectId` before its `(`) or identifiers; a
/// word after a dot is always an identifier, a field's name. A constructor's parentheses hold shell syntax, where
/// double quotes make strings. Whitespace isn't a token.
public enum SQLTokenizer {
    public enum Kind: Hashable, Sendable {
        case keyword
        case identifier
        /// `name`, "name" or [name].
        case quotedIdentifier
        case string
        case number
        case `operator`
        case punctuation
        case comment
        /// COUNT, SUM, date(…), UPPER…
        case function
        /// ObjectId(…), ISODate(…), NumberLong(…)…
        case constructor
        /// A MongoDB query document written inside WHERE: `{ status: "A" }`.
        case json
    }

    public struct Token: Hashable, Sendable {
        public var kind: Kind
        public var range: NSRange

        public init(kind: Kind, range: NSRange) {
            self.kind = kind
            self.range = range
        }
    }

    public static func tokens(in text: String) -> [Token] {
        let lexed = SQLLexer.tokens(in: text)
        let significant = lexed.indices.filter { lexed[$0].kind != .comment }
        var position: [Int: Int] = [:]
        for (order, index) in significant.enumerated() { position[index] = order }
        func neighbor(of index: Int, _ step: Int) -> SQLToken? {
            guard let order = position[index] else { return nil }
            let target = order + step
            return significant.indices.contains(target) ? lexed[significant[target]] : nil
        }
        var castDepths: [Int] = []
        var depth = 0
        var tokens: [Token] = []
        for (index, token) in lexed.enumerated() {
            let kind: Kind
            switch token.kind {
            case .word:
                kind = wordKind(token, previous: neighbor(of: index, -1), next: neighbor(of: index, 1),
                                inCast: castDepths.last == depth)
                if token.text.uppercased() == "CAST", let next = neighbor(of: index, 1), next.text == "(", !token.isShellSyntax {
                    castDepths.append(depth + 1)
                }
            case .quotedName: kind = .quotedIdentifier
            case .string: kind = .string
            case .number: kind = .number
            case .operator: kind = .operator
            case .punctuation, .unknown:
                kind = .punctuation
                if token.text == "(" { depth += 1 }
                if token.text == ")" {
                    if castDepths.last == depth { castDepths.removeLast() }
                    depth = max(depth - 1, 0)
                }
            case .comment: kind = .comment
            case .document: kind = .json
            }
            tokens.append(Token(kind: kind, range: token.range))
        }
        return tokens
    }

    private static func wordKind(_ token: SQLToken, previous: SQLToken?, next: SQLToken?, inCast: Bool) -> Kind {
        let word = token.text.uppercased()
        if token.startsConstructor { return .constructor }
        if token.isShellSyntax { return ["TRUE", "FALSE", "NULL"].contains(word) ? .keyword : .identifier }
        if let previous, previous.kind == .punctuation, previous.text == ".", NSMaxRange(previous.range) == token.range.location {
            return .identifier
        }
        let previousWord = previous?.kind == .word ? previous?.text.uppercased() : nil
        if let next, next.kind == .punctuation, next.text == "(" {
            if SQLVocabulary.function(named: word) != nil { return .function }
            return SQLVocabulary.keywords.contains(word) ? .keyword : .identifier
        }
        if word == "CURRENT_TIMESTAMP" { return .function }
        if (word == "DATE" || word == "TIMESTAMP"), next?.kind == .string { return .keyword }
        if inCast, previousWord == "AS" || (previousWord == "DOUBLE" && word == "PRECISION") {
            return .keyword
        }
        if SQLVocabulary.keywords.contains(word) { return .keyword }
        switch word {
        case "FIRST", "NEXT": if previousWord == "FETCH" || previousWord == "NULLS" { return .keyword }
        case "LAST": if previousWord == "NULLS" { return .keyword }
        case "ROW", "ROWS": if previous?.kind == .number || previousWord == "FIRST" || previousWord == "NEXT" { return .keyword }
        case "ONLY": if previousWord == "ROW" || previousWord == "ROWS" { return .keyword }
        case "NULLS": if let next, ["FIRST", "LAST"].contains(next.text.uppercased()) { return .keyword }
        default: break
        }
        return .identifier
    }
}

/// Where each line of a text starts, for numbering lines without walking the text each time. Line breaks are what
/// `Character.isNewline` counts, `\r\n` as one.
struct SQLLineTable {
    private var starts: [Int] = [0]

    init(_ units: [UInt16]) {
        var index = 0
        while index < units.count {
            let unit = units[index]
            index += 1
            switch unit {
            case 0x0D:
                if index < units.count, units[index] == 0x0A { index += 1 }
                starts.append(index)
            case 0x0A, 0x0B, 0x0C, 0x85, 0x2028, 0x2029:
                starts.append(index)
            default:
                break
            }
        }
    }

    /// The 1-based line of a UTF-16 offset.
    func line(of offset: Int) -> Int {
        var low = 0
        var high = starts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= offset { low = middle } else { high = middle - 1 }
        }
        return low + 1
    }
}
