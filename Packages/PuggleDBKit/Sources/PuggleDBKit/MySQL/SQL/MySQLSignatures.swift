import Foundation

// MARK: Signatures

/// One way a function or procedure is called, for Parameter Info: the call on one line as the server’s help, the catalog
/// or PuggleDB’s own list of functions writes it (`SUBSTRING(str FROM pos FOR len)`,
/// `order_total(wanted_order int unsigned) → decimal(12,2)`), with each argument’s place in it and what comes between the
/// arguments.
public struct MySQLSignature: Hashable, Sendable {
    /// The function’s or procedure’s name.
    public var name: String
    /// The call on one line.
    public var text: String
    /// Each argument’s UTF-16 range in `text`, in order; empty for a call without arguments.
    public var parameters: [NSRange]
    /// What comes before each argument after the first: a comma, or one of the words some functions put between their
    /// arguments (`FROM`, `FOR`, `AS`, `USING`…), in capitals.
    public var separators: [String]
    /// The arguments that may be given again and again (`[, path, val] ...`), each run by its first and last.
    public var repeating: [ClosedRange<Int>]
    /// One sentence about what it does; nil when there’s none.
    public var summary: String?

    /// The words functions put between their arguments.
    static let separatorWords: Set<String> = ["FROM", "FOR", "AS", "USING", "IN", "SEPARATOR", "ORDER", "RETURNING", "COLUMNS"]

    /// A call as help texts and PuggleDB’s own list write it: a name, its arguments in parentheses (what may be left out
    /// in brackets, `...` after what repeats), and whatever follows. `part` is which of its parentheses holds the
    /// arguments, from 0 (`MATCH (…) AGAINST (…)` has two). Nil when it isn’t a call.
    public init?(form: String, part: Int = 0, summary: String? = nil) {
        let text = form.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let name = String(text.prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" })
        guard let first = name.first, !first.isNumber, text.dropFirst(name.count).drop(while: { $0 == " " }).first == "(" else { return nil }
        let units = Array(text.utf16)
        guard let arguments = Self.parentheses(in: units, part: part) else { return nil }
        self.name = name
        self.text = text
        self.summary = summary
        var reader = MySQLSignatureReader(units: units, range: arguments)
        reader.read()
        parameters = reader.parameters
        separators = reader.separators
        repeating = reader.repeating
    }

    /// A stored procedure’s or function’s call, with its parameters as the catalog writes them, what a function returns,
    /// and its comment.
    public init(_ routine: RelationalRoutine) {
        name = routine.name
        var text = MySQLSyntaxText.quoteIdentifier(routine.name) + "("
        var parameters: [NSRange] = []
        for argument in Self.arguments(of: routine.arguments) {
            if !parameters.isEmpty { text += ", " }
            parameters.append(NSRange(location: text.utf16.count, length: argument.utf16.count))
            text += argument
        }
        text += ")"
        if routine.kind != .procedure, !routine.result.isEmpty { text += " → " + routine.result }
        self.text = text
        self.parameters = parameters
        separators = Array(repeating: ",", count: max(parameters.count - 1, 0))
        repeating = []
        let comment = routine.comment?.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        summary = comment.isEmpty ? nil : comment
    }

    /// The arguments in the call’s `part`th parentheses, when it has that many.
    func part(_ part: Int) -> MySQLSignature? {
        part == 0 ? self : MySQLSignature(form: text, part: part, summary: summary)
    }

    /// Which argument the cursor is on after `typed`, what separates the arguments typed before it (commas, and the words
    /// functions put between arguments, in order): an index into `parameters`, and how many of `typed` the call has.
    /// Words that don’t separate this call’s arguments don’t count. Nil when the call doesn’t take that many arguments.
    func argument(after typed: [String]) -> (index: Int, matched: Int)? {
        let known = Set(separators)
        let typed = typed.filter { $0 == "," || known.contains($0) }
        guard !parameters.isEmpty else { return typed.isEmpty ? (0, 0) : nil }
        var index = 0
        for separator in typed {
            if separators.indices.contains(index), separators[index] == separator {
                index += 1
            } else if separator == ",", let group = repeating.first(where: { $0.upperBound == index }) {
                index = group.lowerBound
            } else if separator != ",", let later = separators.indices.first(where: { $0 > index && separators[$0] == separator }) {
                // A word past arguments that were left out.
                index = later + 1
            } else {
                return nil
            }
        }
        return (index, typed.count)
    }

    // MARK: Reading

    /// The range inside the `part`th of a text’s outermost parentheses, when they’re closed.
    private static func parentheses(in units: [UInt16], part: Int) -> Range<Int>? {
        var depth = 0
        var open = 0
        var found = 0
        var index = 0
        while index < units.count {
            switch units[index] {
            case 0x28: // (
                if depth == 0 { open = index + 1 }
                depth += 1
            case 0x29: // )
                depth -= 1
                if depth < 0 { return nil }
                if depth == 0 {
                    if found == part { return open..<index }
                    found += 1
                }
            case 0x27: // '
                index = units[(index + 1)...].firstIndex(of: 0x27) ?? units.count
            default:
                break
            }
            index += 1
        }
        return nil
    }

    /// A routine’s arguments as the catalog writes them (`IN pid int, OUT total decimal(10,2)`), split at the commas
    /// outside their types’ parentheses and labels’ quotes.
    static func arguments(of text: String) -> [String] {
        var arguments: [String] = []
        var current = ""
        var depth = 0
        var isQuoted = false
        for character in text {
            switch character {
            case "'": isQuoted.toggle()
            case "(" where !isQuoted: depth += 1
            case ")" where !isQuoted: depth -= 1
            case "," where !isQuoted && depth == 0:
                arguments.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
                continue
            default: break
            }
            current.append(character)
        }
        let last = current.trimmingCharacters(in: .whitespaces)
        if !last.isEmpty || !arguments.isEmpty { arguments.append(last) }
        return arguments
    }
}

/// Reads a call’s arguments from the text between its parentheses: where each is, what separates them, and which repeat.
private struct MySQLSignatureReader {
    let units: [UInt16]
    let range: Range<Int>
    private(set) var parameters: [NSRange] = []
    private(set) var separators: [String] = []
    private(set) var repeating: [ClosedRange<Int>] = []
    /// Where the argument being read starts.
    private var start: Int

    init(units: [UInt16], range: Range<Int>) {
        self.units = units
        self.range = range
        start = range.lowerBound
    }

    /// A bracket that’s open: the argument it opened in, and whether a comma comes right after it, so that what it holds
    /// starts with the next argument.
    private struct Bracket {
        var argument: Int
        var startsWithComma: Bool
    }

    mutating func read() {
        guard range.contains(where: { !isSpace(units[$0]) }) else { return }
        var depth = 0
        var brackets: [Bracket] = []
        /// The bracket that closed last, and where.
        var closed: (bracket: Bracket, at: Int)?
        var index = range.lowerBound
        while index < range.upperBound {
            let unit = units[index]
            switch unit {
            case 0x28, 0x7B: // ( {
                depth += 1
            case 0x29, 0x7D: // ) }
                depth -= 1
            case 0x27: // '
                index = units[(index + 1)..<range.upperBound].firstIndex(of: 0x27) ?? range.upperBound - 1
            case 0x5B: // [
                let next = ((index + 1)..<range.upperBound).first { !isSpace(units[$0]) }
                brackets.append(Bracket(argument: parameters.count, startsWithComma: next.map { units[$0] == 0x2C } ?? false))
            case 0x5D: // ]
                closed = brackets.popLast().map { (bracket: $0, at: index) }
            case 0x2C where depth == 0: // ,
                finish(at: index)
                separators.append(",")
                start = index + 1
            case 0x2E, 0x2026: // . …
                let isDots = unit == 0x2E && index + 2 < range.upperBound && units[index + 1] == 0x2E && units[index + 2] == 0x2E
                guard isDots || unit == 0x2026 else { break }
                if depth == 0 {
                    let previous = (range.lowerBound..<index).last { !isSpace(units[$0]) }
                    if let closed, closed.at == previous {
                        repeating.append(min(closed.bracket.argument + (closed.bracket.startsWithComma ? 1 : 0), parameters.count)...parameters.count)
                    } else {
                        repeating.append(parameters.count...parameters.count)
                    }
                }
                if isDots { index += 2 }
            default:
                guard isLetter(unit) else { break }
                var end = index
                while end < range.upperBound, isLetter(units[end]) || units[end] == 0x5F || isDigit(units[end]) { end += 1 }
                let word = String(decoding: units[index..<end], as: UTF16.self)
                if depth == 0, MySQLSignature.separatorWords.contains(word), (start..<index).contains(where: { !isSpace(units[$0]) }) {
                    finish(at: index)
                    separators.append(word)
                    start = end
                    // ORDER BY is one separator.
                    if word == "ORDER", Array(units[end..<min(end + 3, range.upperBound)]) == [0x20, 0x42, 0x59] {
                        end += 3
                        start = end
                    }
                }
                index = end - 1
            }
            index += 1
        }
        finish(at: range.upperBound)
    }

    /// Ends the argument that started at `start`: its text without the spaces, unmatched brackets and dots around it.
    private mutating func finish(at end: Int) {
        var lower = start
        var upper = end
        var changed = true
        while changed, lower < upper {
            changed = false
            while lower < upper, isSpace(units[lower]) { lower += 1 }
            while lower < upper, isSpace(units[upper - 1]) { upper -= 1 }
            guard lower < upper else { break }
            let unmatched = unmatchedBrackets(lower..<upper)
            if isBracketed(lower..<upper) {
                lower += 1
                upper -= 1
                changed = true
            } else if unmatched.contains(upper - 1) {
                upper -= 1
                changed = true
            } else if unmatched.contains(lower) {
                lower += 1
                changed = true
            } else if upper - lower > 3, units[(upper - 3)..<upper].allSatisfy({ $0 == 0x2E }) {
                upper -= 3
                changed = true
            } else if upper - lower > 1, units[upper - 1] == 0x2026 {
                upper -= 1
                changed = true
            }
        }
        parameters.append(NSRange(location: lower, length: max(upper - lower, 0)))
    }

    /// Whether a range is one pair of brackets and what they hold.
    private func isBracketed(_ range: Range<Int>) -> Bool {
        guard units[range.lowerBound] == 0x5B else { return false }
        var depth = 0
        for index in range {
            if units[index] == 0x5B { depth += 1 } else if units[index] == 0x5D { depth -= 1 }
            if depth == 0 { return index == range.upperBound - 1 }
        }
        return false
    }

    /// The brackets in a range without their partners in it.
    private func unmatchedBrackets(_ range: Range<Int>) -> Set<Int> {
        var open: [Int] = []
        var unmatched: Set<Int> = []
        for index in range {
            if units[index] == 0x5B {
                open.append(index)
            } else if units[index] == 0x5D, open.popLast() == nil {
                unmatched.insert(index)
            }
        }
        return unmatched.union(open)
    }

    private func isSpace(_ unit: UInt16) -> Bool { unit == 0x20 || unit == 0x09 }

    private func isDigit(_ unit: UInt16) -> Bool { (0x30...0x39).contains(unit) }

    private func isLetter(_ unit: UInt16) -> Bool { (0x41...0x5A).contains(unit) || (0x61...0x7A).contains(unit) }
}

// MARK: Calls

/// A call of a function or procedure the cursor is in, as far as the text says: what’s called, and what separates the
/// arguments typed before the cursor.
public struct MySQLCall: Hashable, Sendable {
    /// The database the name is qualified with (`shop.order_total(`), or chosen by a `USE` before it; nil for neither.
    public var database: String?
    /// Whether the name itself is qualified, so it can only be a stored routine.
    public var isQualified: Bool
    /// The name as it’s written, without its quotes.
    public var name: String
    /// CALL names it, so it’s a procedure.
    public var isProcedure: Bool
    /// Which of the call’s parentheses the cursor is in: 1 for `MATCH (…) AGAINST (`, otherwise 0.
    public var part: Int
    /// What separates the arguments typed before the cursor, at the call’s own level: commas, and the words some
    /// functions put between their arguments (`FROM`, `AS`…), in capitals.
    public var separators: [String]
    /// UTF-16 range of the arguments typed so far, from after `(` to the cursor.
    public var range: NSRange

    public init(database: String? = nil, isQualified: Bool = false, name: String, isProcedure: Bool = false, part: Int = 0, separators: [String] = [],
                range: NSRange = NSRange(location: 0, length: 0)) {
        self.database = database
        self.isQualified = isQualified
        self.name = name
        self.isProcedure = isProcedure
        self.part = part
        self.separators = separators
        self.range = range
    }
}

/// Parameter Info: the signature of the call the cursor is in, and the argument it’s on.
public struct MySQLSignatureHelp: Hashable, Sendable {
    public var signature: MySQLSignature
    /// The argument the cursor is on, an index into the signature’s `parameters`; nil when the call has more arguments
    /// than the signature, or none.
    public var activeParameter: Int?

    public init(signature: MySQLSignature, activeParameter: Int?) {
        self.signature = signature
        self.activeParameter = activeParameter
    }
}

/// Parameter Info for MySQL: the call the cursor is in, the signatures PuggleDB knows by itself (built-in functions’
/// arguments, and stored routines’ from the catalog), and which of a function’s signatures fits what’s typed. What the
/// server’s help says about a function comes from `MySQLFunctionHelp`.
public enum MySQLSignatures {
    /// The innermost function call whose parentheses hold the cursor, or the procedure a CALL calls; nil anywhere else (a
    /// table’s columns in an INSERT, a list after IN, a type’s length), and inside a comment. `sqlMode` is the session’s.
    public static func call(in text: String, cursor: Int, sqlMode: String = "") -> MySQLCall? {
        MySQLCallFinder(text: text, cursor: cursor, mode: MySQLSyntaxMode(sqlMode: sqlMode)).call()
    }

    /// The signatures PuggleDB knows for a built-in function by itself, from its own list; empty for one it doesn’t know.
    public static func builtIn(_ name: String) -> [MySQLSignature] {
        guard let function = MySQLVocabulary.functionsByName[name.lowercased()] else { return [] }
        return MySQLFunctionHelp.forms(in: function.detail, named: function.name).compactMap { MySQLSignature(form: $0) }
    }

    /// Whether PuggleDB knows a built-in function of this name.
    public static func isBuiltIn(_ name: String) -> Bool {
        MySQLVocabulary.functionsByName[name.lowercased()] != nil
    }

    /// The stored routine a call names, among the catalog’s: of the call’s database, or the catalog’s own when it names
    /// none. A bare name that’s a built-in function’s is the built-in one.
    public static func routine(called call: MySQLCall, in catalog: RelationalCompletionCatalog) -> RelationalRoutine? {
        if !call.isProcedure, !call.isQualified, isBuiltIn(call.name) { return nil }
        let database = call.database ?? catalog.database
        return catalog.routines.first { routine in
            (routine.kind == .procedure) == call.isProcedure && routine.name.caseInsensitiveCompare(call.name) == .orderedSame
                && (routine.database.isEmpty || routine.database.caseInsensitiveCompare(database) == .orderedSame)
        }
    }

    /// Which of a function’s signatures fits what’s typed, with the argument the cursor is on: the one that has the most
    /// of what separates the arguments typed, the first of those; past every signature’s arguments, the one with the most
    /// arguments, with none of them the cursor’s. Nil without signatures.
    public static func help(for call: MySQLCall, in signatures: [MySQLSignature]) -> MySQLSignatureHelp? {
        let candidates = signatures.compactMap { $0.part(call.part) }
        var best: (signature: MySQLSignature, index: Int, matched: Int)?
        for signature in candidates {
            guard let (index, matched) = signature.argument(after: call.separators), matched > best?.matched ?? -1 else { continue }
            best = (signature, index, matched)
        }
        if let best { return MySQLSignatureHelp(signature: best.signature, activeParameter: best.signature.parameters.isEmpty ? nil : best.index) }
        return candidates.max { $0.parameters.count < $1.parameters.count }.map { MySQLSignatureHelp(signature: $0, activeParameter: nil) }
    }
}

// MARK: - Finding the call

/// Finds the call the cursor is in: the work behind `MySQLSignatures.call`.
struct MySQLCallFinder {
    private let split: MySQLSplit
    private let list: MySQLTokenList
    private let cursor: Int
    private let kinds: [RelationalTokenKind]

    init(text: String, cursor: Int, mode: MySQLSyntaxMode) {
        split = MySQLSplit(text, mode: mode)
        list = MySQLTokenList(split)
        self.cursor = min(max(cursor, 0), split.source.units.count)
        kinds = MySQLTokenClassifier.tokens(in: split).map(\.kind)
    }

    /// Words an expression’s operand comes after, where a name with parentheses is a call.
    private static let operandStarters: Set<String> = [
        "select", "distinct", "all", "where", "and", "or", "not", "xor", "on", "by", "having", "when", "then", "else", "elseif", "if", "while", "until",
        "case", "return", "between", "like", "div", "mod", "interval", "do", "regexp", "rlike", "binary",
    ]

    /// The functions whose INTERVAL is a date’s, not the function INTERVAL.
    private static let dateArithmetic: Set<String> = ["date_add", "date_sub", "adddate", "subdate"]

    func call() -> MySQLCall? {
        guard !isInComment, let last = lastPosition, let number = list.statementIndex(of: last) else { return nil }
        // Past the statement’s delimiter, the cursor is in none.
        if let terminator = split.statements[number].terminator, split.source.tokens[terminator].range.location < cursor { return nil }
        let lower = list.statements[number].lowerBound
        var depth = 0
        var position = last
        while position >= lower {
            if list.isMark(position, ")") {
                depth += 1
            } else if list.isMark(position, "(") {
                if depth > 0 {
                    depth -= 1
                } else if let call = call(openedAt: position, through: last, from: lower) {
                    return call
                }
            } else if list.isMark(position, ";") {
                // The statement before, in a stored program’s body.
                break
            }
            position -= 1
        }
        return nil
    }

    /// Whether the cursor is inside a comment or a client command’s line.
    private var isInComment: Bool {
        guard let token = split.source.tokens.last(where: { $0.range.location < cursor }), token.kind == .comment || token.kind == .directive else {
            return false
        }
        let runsOn = token.isUnterminated || !split.source.text(of: token).hasPrefix("/*")
        return cursor < token.end || (cursor == token.end && runsOn)
    }

    /// The last code token that ends at or before the cursor, by position.
    private var lastPosition: Int? {
        var low = 0
        var high = list.count - 1
        var found: Int?
        while low <= high {
            let middle = (low + high) / 2
            if let token = list.token(middle), token.end <= cursor {
                found = middle
                low = middle + 1
            } else {
                high = middle - 1
            }
        }
        return found
    }

    /// The call whose arguments the `(` at `open` starts, with what’s typed through `last`; nil when it isn’t a call.
    private func call(openedAt open: Int, through last: Int, from lower: Int) -> MySQLCall? {
        guard open > lower, let token = list.token(open - 1), token.kind == .word || token.kind == .quotedName, let name = list.name(open - 1) else { return nil }
        // The database before the name.
        var first = open - 1
        var qualifier: String?
        if list.isMark(first - 1, "."), first - 2 >= lower, let found = list.name(first - 2) {
            qualifier = found
            first -= 2
        }
        var call = MySQLCall(database: qualifier ?? chosenDatabase(before: lower), isQualified: qualifier != nil, name: name,
                             separators: separators(from: open + 1, through: last),
                             range: NSRange(location: list.token(open)!.end, length: cursor - list.token(open)!.end))
        if first > lower, list.isWord(first - 1, "call") {
            call.isProcedure = true
            return call
        }
        guard qualifier == nil, let word = list.word(open - 1) else { return startsOperand(first, from: lower) ? call : nil }
        if word == "against" {
            // MATCH (…) AGAINST (…): the second of MATCH’s parentheses.
            guard let match = matchName(before: open - 1, from: lower) else { return nil }
            call.name = match
            call.part = 1
            return call
        }
        if kinds[list.significant[open - 1]] == .function {
            return word == "interval" && isDateInterval(first, from: lower) ? nil : call
        }
        // A name PuggleDB doesn’t know, where an operand goes: a stored function, or one it hasn’t heard of.
        guard !MySQLVocabulary.keywords.contains(word), !MySQLVocabulary.typeNames.contains(word), MySQLVocabulary.functionsByName[word] == nil else { return nil }
        return startsOperand(first, from: lower) ? call : nil
    }

    /// Whether an expression’s operand starts at `position`: after an operator, a comma, a parenthesis, or a word that
    /// comes before one.
    private func startsOperand(_ position: Int, from lower: Int) -> Bool {
        guard position > lower, let before = list.token(position - 1) else { return false }
        if before.kind == .operator || list.isMark(position - 1, ",") || list.isMark(position - 1, "(") { return true }
        guard let word = list.word(position - 1) else { return false }
        // CREATE INDEX’s and GRANT’s ON comes before a table’s name.
        if word == "on", let statement = list.statementIndex(of: position), !split.statements[statement].isProgram,
           ["create", "drop", "alter", "grant", "revoke"].contains(list.word(lower) ?? "") {
            return false
        }
        return Self.operandStarters.contains(word)
    }

    /// The name MATCH as it’s written before `AGAINST` at `position`, when its parentheses come right before.
    private func matchName(before position: Int, from lower: Int) -> String? {
        guard list.isMark(position - 1, ")") else { return nil }
        var depth = 0
        var current = position - 1
        while current >= lower {
            if list.isMark(current, ")") { depth += 1 } else if list.isMark(current, "(") { depth -= 1 }
            if depth == 0 { return list.isWord(current - 1, "match") ? list.name(current - 1) : nil }
            current -= 1
        }
        return nil
    }

    /// Whether `INTERVAL (` at `position` is a date’s interval (`d + INTERVAL (1 + 1) DAY`, `DATE_ADD(d, INTERVAL (…) DAY)`).
    private func isDateInterval(_ position: Int, from lower: Int) -> Bool {
        if list.isMark(position - 1, "+") || list.isMark(position - 1, "-") { return true }
        guard list.isMark(position - 1, ",") else { return false }
        var depth = 0
        var current = position - 1
        while current > lower {
            if list.isMark(current, ")") {
                depth += 1
            } else if list.isMark(current, "(") {
                if depth == 0 { return list.word(current - 1).map(Self.dateArithmetic.contains) ?? false }
                depth -= 1
            }
            current -= 1
        }
        return false
    }

    /// The commas, and the words functions put between arguments, at the call’s own level from `start` through `end`.
    private func separators(from start: Int, through end: Int) -> [String] {
        guard start <= end else { return [] }
        var found: [String] = []
        var depth = 0
        for position in start...end {
            if list.isMark(position, "(") {
                depth += 1
            } else if list.isMark(position, ")") {
                depth -= 1
            } else if depth == 0 {
                if list.isMark(position, ",") {
                    found.append(",")
                } else if let word = list.word(position)?.uppercased(), MySQLSignature.separatorWords.contains(word) {
                    found.append(word)
                }
            }
        }
        return found
    }

    /// The database the last `USE` before the statement at `position` chose; nil without one.
    private func chosenDatabase(before position: Int) -> String? {
        var database: String?
        for statement in list.statements where statement.upperBound <= position && !statement.isEmpty {
            if list.isWord(statement.lowerBound, "use"), let name = list.name(statement.lowerBound + 1) { database = name }
        }
        return database
    }
}
