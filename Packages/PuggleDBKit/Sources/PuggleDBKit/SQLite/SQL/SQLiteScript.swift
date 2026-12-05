import Foundation

/// A script split into statements as SQLite reads it: a statement ends at a semicolon outside strings, quoted names
/// and comments, except inside a CREATE TRIGGER's BEGIN … END, whose own statements end with semicolons too. (SQLite's
/// own test for a whole statement works the same way, word by word: CREATE, TEMP and TRIGGER start a trigger, and END
/// right after a semicolon, then a semicolon, finishes it.)
struct SQLiteScript {
    struct Statement: Hashable, Sendable {
        /// From its first token to its last, comments before it and its semicolon left out.
        var range: NSRange
        /// Its semicolon's location, when it has one.
        var semicolon: Int?
        /// The 1-based line it starts on.
        var line: Int
        /// The indexes of its tokens in the script's (`first...last`, comments between them included).
        var tokens: ClosedRange<Int>

        /// Where it ends, with its semicolon.
        var end: Int { semicolon.map { $0 + 1 } ?? NSMaxRange(range) }
    }

    let source: SQLiteSource
    let statements: [Statement]
    /// Where each line starts, from line 1.
    private let lineStarts: [Int]

    init(_ text: String) {
        self.init(source: SQLiteSource(text))
    }

    init(source: SQLiteSource) {
        self.source = source
        var starts = [0]
        let units = source.units
        for index in units.indices {
            if units[index] == 10 || (units[index] == 13 && (index + 1 == units.count || units[index + 1] != 10)) { starts.append(index + 1) }
        }
        lineStarts = starts
        var found: [Statement] = []
        // The states of SQLite's word-by-word test: 1 start, 2 normal, 3 after EXPLAIN, 4 after CREATE (and TEMP),
        // 5 in a trigger, 6 in a trigger after a semicolon, 7 after that semicolon and END.
        let transitions: [[Int]] = [
            [], [1, 2, 3, 4, 2, 2, 2], [1, 2, 2, 2, 2, 2, 2], [1, 3, 2, 4, 2, 2, 2], [1, 2, 2, 2, 4, 5, 2],
            [6, 5, 5, 5, 5, 5, 5], [6, 5, 5, 5, 5, 5, 7], [1, 5, 5, 5, 5, 5, 5],
        ]
        var state = 1
        var first: Int?
        var last: Int?
        let tokens = source.tokens
        func close(semicolon: Int?) {
            guard let first, let last else { return }
            let start = tokens[first].location
            found.append(Statement(range: NSRange(location: start, length: tokens[last].end - start), semicolon: semicolon,
                                   line: Self.line(at: start, starts: starts), tokens: first...last))
        }
        for (index, token) in tokens.enumerated() where token.kind != .comment {
            // Semicolon, other, EXPLAIN, CREATE, TEMP, TRIGGER, END.
            let word = token.kind == .word ? source.word(token) : nil
            let isSemicolon = source.isMark(token, ";")
            let kind: Int = switch word {
            case _ where isSemicolon: 0
            case "explain": 2
            case "create": 3
            case "temp", "temporary": 4
            case "trigger": 5
            case "end": 6
            default: 1
            }
            let next = transitions[state][kind]
            if isSemicolon, next == 1 {
                close(semicolon: token.location)
                first = nil
                last = nil
            } else {
                if first == nil { first = index }
                last = index
            }
            state = next
        }
        close(semicolon: nil)
        statements = found
    }

    /// The 1-based line of a location.
    func line(at location: Int) -> Int { Self.line(at: location, starts: lineStarts) }

    private static func line(at location: Int, starts: [Int]) -> Int {
        var low = 0
        var high = starts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= location { low = middle } else { high = middle - 1 }
        }
        return low + 1
    }

    var sqlStatements: [SQLStatement] {
        statements.map { SQLStatement(range: $0.range, text: source.text($0.range), line: $0.line) }
    }

    /// The code tokens of a statement.
    func codeTokens(of statement: Statement) -> [SQLiteSource.Token] {
        source.tokens[statement.tokens].filter { $0.kind != .comment }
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

    // MARK: Parameters

    /// The parameters in order of first use, as SQLite numbers them: `?` and `?NNN` as `?1`, `?2`… counted on across
    /// statements (each statement's numbers follow the last one the statement before used), `:name`, `@name` and
    /// `$name` as written.
    var parameterNames: [String] {
        var names: [String] = []
        var seen: Set<String> = []
        var base = 0
        for statement in statements {
            var largest = 0
            var largestPositional = 0
            var named: Set<String> = []
            for token in codeTokens(of: statement) where token.kind == .parameter {
                let text = source.text(of: token)
                let name: String
                if text == "?" {
                    largest += 1
                    largestPositional = max(largestPositional, largest)
                    name = "?\(base + largest)"
                } else if text.hasPrefix("?"), let number = Int(text.dropFirst()) {
                    largest = max(largest, number)
                    largestPositional = max(largestPositional, number)
                    name = "?\(base + number)"
                } else {
                    if named.insert(text).inserted { largest += 1 }
                    name = text
                }
                if seen.insert(name).inserted { names.append(name) }
            }
            base += largestPositional
        }
        return names
    }

    /// The values to send for the script's parameters, from values by name: one for each number up to the largest
    /// (`?n` takes the value given for "?n"), then each named one (`:name` takes the value given for ":name", else for
    /// "name"). A whole number written as SQLite writes it goes as an INTEGER, the rest as text for SQLite's affinity.
    func parameters(values: [String: String?]) -> [RelationalParameter] {
        let names = parameterNames
        let positional = names.compactMap { $0.hasPrefix("?") ? Int($0.dropFirst()) : nil }.max() ?? 0
        func value(_ name: String) -> String? {
            if let given = values[name] { return given }
            if let first = name.first, ":@$".contains(first), let given = values[String(name.dropFirst())] { return given }
            return nil
        }
        func parameter(_ name: String?, _ value: String?) -> RelationalParameter {
            let isWhole = value.flatMap { Int64($0) }.map { String($0) == value } ?? false
            return RelationalParameter(name: name, value: value, type: isWhole ? SQLiteValueModel.columnType(declared: "INTEGER") : nil)
        }
        var parameters = positional > 0 ? (1...positional).map { parameter(nil, value("?\($0)")) } : []
        for name in names where !name.hasPrefix("?") { parameters.append(parameter(name, value(name))) }
        return parameters
    }

    // MARK: Changing data

    /// The first statement that would change the database (or an attached one), in a sentence for a read-only
    /// connection; nil when every statement only reads. Transactions, savepoints, ATTACH and DETACH, PRAGMAs that set
    /// a connection's own options, and temporary objects don't count; EXPLAIN doesn't run what it explains.
    var readOnlyRefusal: String? {
        for statement in statements {
            if let verb = changingVerb(codeTokens(of: statement)) { return "This connection is read-only, so it can’t run \(verb)." }
        }
        return nil
    }

    /// What a statement that changes the database does, in capitals ("UPDATE", "CREATE TABLE", "PRAGMA user_version"); nil
    /// for one that only reads.
    func changingVerb(_ tokens: [SQLiteSource.Token]) -> String? {
        guard var index = tokens.firstIndex(where: { $0.kind == .word }) else { return nil }
        func word(_ at: Int) -> String? { at < tokens.count ? source.word(tokens[at]) : nil }
        /// Whether the name at `at` is in `temp` (`temp.name`).
        func isTemp(_ at: Int) -> Bool {
            at + 1 < tokens.count && source.isMark(tokens[at + 1], ".") && source.name(tokens[at]).map { SQLiteNames.same($0, "temp") } == true
        }
        if word(index) == "explain" { return nil }
        if word(index) == "with" {
            var depth = 0
            index += 1
            while index < tokens.count {
                let token = tokens[index]
                if source.isMark(token, "(") { depth += 1 } else if source.isMark(token, ")") { depth -= 1 }
                if depth == 0, let verb = word(index), ["select", "values", "insert", "replace", "update", "delete"].contains(verb) { break }
                index += 1
            }
        }
        guard let verb = word(index) else { return nil }
        switch verb {
        case "insert", "replace", "update", "delete":
            var target = index + 1
            while let next = word(target), ["or", "into", "from", "replace", "rollback", "abort", "fail", "ignore"].contains(next) { target += 1 }
            return isTemp(target) ? nil : verb.uppercased()
        case "create", "drop":
            var position = index + 1
            if verb == "create", let next = word(position), next == "temp" || next == "temporary" { return nil }
            var words: [String] = [verb.uppercased()]
            while let next = word(position), ["unique", "virtual", "table", "view", "index", "trigger"].contains(next) {
                words.append(next.uppercased())
                position += 1
            }
            while let next = word(position), ["if", "not", "exists"].contains(next) { position += 1 }
            return isTemp(position) ? nil : words.joined(separator: " ")
        case "alter":
            return isTemp(index + 2) ? nil : "ALTER TABLE"
        case "analyze", "vacuum", "reindex":
            return verb.uppercased()
        case "pragma":
            var position = index + 1
            if position + 1 < tokens.count, source.isMark(tokens[position + 1], ".") { position += 2 }
            guard position < tokens.count, let name = source.name(tokens[position])?.lowercased() else { return nil }
            let setsValue = position + 1 < tokens.count && (source.isMark(tokens[position + 1], "=") || source.isMark(tokens[position + 1], "("))
            let alwaysWrites: Set<String> = ["incremental_vacuum", "optimize", "wal_checkpoint"]
            guard SQLiteVocabulary.writingPragmas.contains(name), setsValue || alwaysWrites.contains(name) else { return nil }
            return "PRAGMA " + name
        default:
            return nil
        }
    }

    // MARK: Filter clauses

    /// Why a filter's WHERE or ORDER BY text can't go into a statement as it is; nil when it may.
    static func clauseProblem(in text: String) -> (message: String, range: NSRange)? {
        let source = SQLiteSource(text)
        var open: [SQLiteSource.Token] = []
        for token in source.tokens {
            if token.isUnterminated {
                let what = switch token.kind {
                case .comment: "comment"
                case .quoted: "quoted name"
                default: "string"
                }
                return ("This \(what) isn’t closed.", token.range)
            }
            if token.kind == .comment, source.text(of: token).hasPrefix("--") {
                return ("A comment that runs to the line’s end would hide the rest of the statement: write /* … */ instead.", token.range)
            }
            if source.isMark(token, ";") { return ("A semicolon would end the statement here.", token.range) }
            if source.isMark(token, "(") { open.append(token) }
            if source.isMark(token, ")") {
                guard open.popLast() != nil else { return ("This parenthesis closes nothing.", token.range) }
            }
        }
        if let unclosed = open.last { return ("This parenthesis isn’t closed.", unclosed.range) }
        return nil
    }
}
