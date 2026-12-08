import Foundation

// MARK: Operands and conditions

/// A member of a map an operand writes, `'name': value`.
public struct DynamoDBPartiQLMember: Hashable, Sendable {
    public var name: String
    public var value: DynamoDBPartiQLOperand

    public init(name: String, value: DynamoDBPartiQLOperand) {
        self.name = name
        self.value = value
    }
}

/// Something a PartiQL statement reads, compares or writes: an attribute's path, a value, a `?` parameter, a list, map
/// or set with parameters in it, a function's result or arithmetic. A list, map or set of values alone is a value.
public indirect enum DynamoDBPartiQLOperand: Hashable, Sendable {
    case path(DynamoDBAttributePath)
    case value(DynamoDBValue)
    /// The `?` at this position among the statement's parameters, from 0.
    case parameter(Int)
    case list([DynamoDBPartiQLOperand])
    case map([DynamoDBPartiQLMember])
    case set([DynamoDBPartiQLOperand])
    /// `MISSING`.
    case missing
    /// A function by its name in lower case (`size`, `list_append`, `set_add`…) and its arguments.
    case function(String, [DynamoDBPartiQLOperand])
    /// `+` or `-` between two operands.
    case arithmetic(String, DynamoDBPartiQLOperand, DynamoDBPartiQLOperand)
    /// Text PuggleDB doesn't read further.
    case unknown(String)

    /// Whether it names no attribute: a value, a parameter, or what's made of them.
    public var isConstant: Bool {
        switch self {
        case .value, .parameter, .missing: true
        case .path, .unknown: false
        case .list(let items), .set(let items): items.allSatisfy(\.isConstant)
        case .map(let members): members.allSatisfy(\.value.isConstant)
        case .function(_, let arguments): arguments.allSatisfy(\.isConstant)
        case .arithmetic(_, let left, let right): left.isConstant && right.isConstant
        }
    }

    /// The value it stands for with the statement's parameters (by position), for an operand that names no attribute;
    /// nil for one that does, for a parameter not given, and for arithmetic and functions.
    public func value(parameters: [DynamoDBValue]) -> DynamoDBValue? {
        switch self {
        case .value(let value):
            return value
        case .parameter(let index):
            return parameters.indices.contains(index) ? parameters[index] : nil
        case .list(let items):
            var values: [DynamoDBValue] = []
            for item in items {
                guard let value = item.value(parameters: parameters) else { return nil }
                values.append(value)
            }
            return .list(values)
        case .map(let members):
            var attributes: [DynamoDBAttribute] = []
            for member in members {
                guard let value = member.value.value(parameters: parameters) else { return nil }
                attributes.append(DynamoDBAttribute(name: member.name, value: value))
            }
            return .map(DynamoDBItem(attributes))
        case .set(let items):
            var values: [DynamoDBValue] = []
            for item in items {
                guard let value = item.value(parameters: parameters) else { return nil }
                values.append(value)
            }
            return DynamoDBPartiQLReader.set(values)
        case .path, .missing, .function, .arithmetic, .unknown:
            return nil
        }
    }

    /// The path, when it's an attribute's.
    public var path: DynamoDBAttributePath? {
        if case .path(let path) = self { path } else { nil }
    }
}

/// A WHERE clause (or a condition inside one), read into its parts.
public indirect enum DynamoDBPartiQLCondition: Hashable, Sendable {
    case and([DynamoDBPartiQLCondition])
    case or([DynamoDBPartiQLCondition])
    case not(DynamoDBPartiQLCondition)
    case comparison(DynamoDBPartiQLOperand, DynamoDBComparator, DynamoDBPartiQLOperand)
    /// `operand IN [a, b, …]`.
    case `in`(DynamoDBPartiQLOperand, [DynamoDBPartiQLOperand])
    /// `operand BETWEEN low AND high`.
    case between(DynamoDBPartiQLOperand, DynamoDBPartiQLOperand, DynamoDBPartiQLOperand)
    /// `operand IS MISSING`.
    case isMissing(DynamoDBPartiQLOperand)
    /// `operand IS NULL`.
    case isNull(DynamoDBPartiQLOperand)
    /// `begins_with`, `contains`, `attribute_type`, `exists`… by name in lower case, with their arguments.
    case function(String, [DynamoDBPartiQLOperand])
    /// Text PuggleDB doesn't read further.
    case unknown(String)
}

/// A SET action of an UPDATE: `path = operand`.
public struct DynamoDBPartiQLAssignment: Hashable, Sendable {
    public var path: DynamoDBAttributePath
    public var value: DynamoDBPartiQLOperand

    public init(path: DynamoDBAttributePath, value: DynamoDBPartiQLOperand) {
        self.path = path
        self.value = value
    }
}

/// An ORDER BY key.
public struct DynamoDBPartiQLOrder: Hashable, Sendable {
    public var path: DynamoDBAttributePath
    public var ascending: Bool

    public init(path: DynamoDBAttributePath, ascending: Bool = true) {
        self.path = path
        self.ascending = ascending
    }
}

/// How DynamoDB reads a SELECT: by the partitions its WHERE clause names (a query), or every item of the table or index
/// (a full scan). (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ql-reference.select.html)
public enum DynamoDBPartiQLReadPlan: Hashable, Sendable {
    /// It reads only the partitions its WHERE clause names with `=` or `IN` on the partition key.
    case query
    /// It reads every item of the table or index: why, in a sentence.
    case scan(String)
    /// It isn't a SELECT, or its table isn't known.
    case notARead

    /// Whether it reads the whole table or index.
    public var scans: Bool {
        if case .scan = self { true } else { false }
    }
}

// MARK: The statement

/// One PartiQL statement, read into its parts as far as PuggleDB needs them: what it does, the table (and index) it
/// works on, its WHERE clause, an INSERT's item, an UPDATE's SET and REMOVE actions, ORDER BY and RETURNING, and how many
/// `?` parameters it has. Text it can't read is kept as `.unknown` parts, and `problem` says where reading stopped;
/// DynamoDB has the last word.
///
///     SELECT expr[, …] FROM table[."index"] [WHERE condition] [ORDER BY key [ASC | DESC][, …]]
///     INSERT INTO table VALUE {'attr': value, …}
///     UPDATE table [SET path = value | REMOVE path] […] WHERE condition [RETURNING …]
///     DELETE FROM table WHERE condition [RETURNING ALL OLD *]
///     EXISTS(SELECT * FROM table WHERE …)
///
/// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ql-reference.statements.html)
public struct DynamoDBPartiQLStatement: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable {
        case select, insert, update, delete, exists, unknown

        /// The statement's verb as written in capitals: "SELECT", "INSERT"; "" for one PuggleDB doesn't know.
        public var verb: String { self == .unknown ? "" : rawValue.uppercased() }
    }

    public var kind: Kind
    /// The table it names.
    public var table: String?
    /// The index a SELECT reads, `FROM "table"."index"`.
    public var index: String?
    /// What a SELECT returns; nil for `*`.
    public var projection: [DynamoDBPartiQLOperand]?
    /// The WHERE clause (an EXISTS's subquery's).
    public var condition: DynamoDBPartiQLCondition?
    /// An INSERT's item.
    public var item: DynamoDBPartiQLOperand?
    public var assignments: [DynamoDBPartiQLAssignment] = []
    public var removals: [DynamoDBAttributePath] = []
    public var orderBy: [DynamoDBPartiQLOrder] = []
    /// What follows RETURNING, in capitals ("ALL OLD *").
    public var returning: String?
    /// How many `?` parameters it has.
    public var parameterCount: Int
    /// Where reading it stopped, in a sentence; nil when it read to its end.
    public var problem: String?

    /// Reads one statement (without a `;` after it, or with one at its end).
    public init(_ text: String) {
        let source = DynamoDBPartiQLSource(text)
        var tokens = source.code
        if source.isMark(tokens.last, ";") { tokens.removeLast() }
        var reader = DynamoDBPartiQLReader(source: source, tokens: tokens)
        kind = .unknown
        parameterCount = 0
        read(&reader)
        parameterCount = tokens.filter { $0.kind == .parameter }.count
        if problem == nil, !reader.isAtEnd, kind != .unknown {
            problem = "PuggleDB didn’t read past “\(source.text(of: reader.tokens[reader.position]))”."
        }
    }

    /// Whether it changes data: INSERT, UPDATE and DELETE, and statements PuggleDB doesn't know.
    public var changesData: Bool { kind != .select && kind != .exists }

    private mutating func read(_ reader: inout DynamoDBPartiQLReader) {
        guard let first = reader.peekWord() else { return }
        switch first {
        case "select":
            kind = .select
            readSelect(&reader)
        case "insert":
            kind = .insert
            reader.advance()
            guard reader.take("into") else { return note(reader, "INSERT goes on with INTO and the table.") }
            readTarget(&reader)
            guard reader.take("value") else { return note(reader, "An INSERT gives its item after VALUE.") }
            item = reader.operand()
        case "update":
            kind = .update
            reader.advance()
            readTarget(&reader)
            while true {
                if reader.take("set") {
                    repeat {
                        guard case .path(let path) = reader.operand(), reader.takeMark("=") else { return note(reader, "A SET action is path = value.") }
                        assignments.append(DynamoDBPartiQLAssignment(path: path, value: reader.operand()))
                    } while reader.takeMark(",")
                } else if reader.take("remove") {
                    repeat {
                        guard case .path(let path) = reader.operand() else { return note(reader, "REMOVE names an attribute's path.") }
                        removals.append(path)
                    } while reader.takeMark(",")
                } else {
                    break
                }
            }
            readWhereAndReturning(&reader)
        case "delete":
            kind = .delete
            reader.advance()
            guard reader.take("from") else { return note(reader, "DELETE goes on with FROM and the table.") }
            readTarget(&reader)
            readWhereAndReturning(&reader)
        case "exists":
            kind = .exists
            reader.advance()
            guard reader.takeMark("("), reader.peekWord() == "select" else { return note(reader, "EXISTS takes a SELECT in parentheses.") }
            readSelect(&reader)
            guard reader.takeMark(")") else { return note(reader, "EXISTS’s parenthesis isn’t closed.") }
        default:
            return
        }
    }

    private mutating func readSelect(_ reader: inout DynamoDBPartiQLReader) {
        reader.advance()
        if reader.takeMark("*") {
            projection = nil
        } else {
            var items: [DynamoDBPartiQLOperand] = []
            repeat { items.append(reader.operand()) } while reader.takeMark(",")
            projection = items
        }
        guard reader.take("from") else { return note(reader, "SELECT names its table after FROM.") }
        readTarget(&reader)
        if reader.take("where") { condition = reader.condition() }
        if reader.take("order") {
            guard reader.take("by") else { return note(reader, "ORDER goes on with BY.") }
            repeat {
                guard case .path(let path) = reader.operand() else { return note(reader, "ORDER BY takes key attributes.") }
                var ascending = true
                if reader.take("desc") { ascending = false } else { _ = reader.take("asc") }
                orderBy.append(DynamoDBPartiQLOrder(path: path, ascending: ascending))
            } while reader.takeMark(",")
        }
    }

    private mutating func readTarget(_ reader: inout DynamoDBPartiQLReader) {
        guard let name = reader.takeName() else { return note(reader, "PuggleDB couldn’t find the table’s name.") }
        table = name
        if reader.takeMark("."), let index = reader.takeName() { self.index = index }
    }

    private mutating func readWhereAndReturning(_ reader: inout DynamoDBPartiQLReader) {
        if reader.take("where") { condition = reader.condition() }
        if reader.take("returning") {
            var words: [String] = []
            while !reader.isAtEnd {
                words.append(reader.source.text(of: reader.tokens[reader.position]).uppercased())
                reader.advance()
            }
            returning = words.joined(separator: " ")
        }
    }

    private mutating func note(_ reader: DynamoDBPartiQLReader, _ message: String) {
        if problem == nil { problem = message }
    }

    // MARK: Reading a table whole

    /// How DynamoDB reads it, given the partition key of the table, or of the index it reads: a SELECT runs as a query
    /// when its WHERE clause gives the partition key with `=` or `IN` in every case it can match (ANDed with anything,
    /// or ORed with other such conditions), and reads every item otherwise.
    public func readPlan(partitionKey: String) -> DynamoDBPartiQLReadPlan {
        guard kind == .select, let table else { return .notARead }
        let what = index.map { "the index \($0) of \(table)" } ?? table
        guard let condition else {
            return .scan("It has no WHERE clause, so DynamoDB reads every item of \(what).")
        }
        if Self.pins(condition, partitionKey) { return .query }
        return .scan("Its WHERE clause doesn’t give the partition key, \(partitionKey), with = or IN, so DynamoDB reads every item of \(what) "
            + "and keeps those that match.")
    }

    /// Whether a condition holds only for items whose partition key is one of the values it gives.
    static func pins(_ condition: DynamoDBPartiQLCondition, _ key: String) -> Bool {
        func isKey(_ operand: DynamoDBPartiQLOperand) -> Bool {
            guard case .path(let path) = operand else { return false }
            return path.isTopLevel && path.attributeName == key
        }
        switch condition {
        case .and(let parts): return parts.contains { pins($0, key) }
        case .or(let parts): return !parts.isEmpty && parts.allSatisfy { pins($0, key) }
        case .comparison(let left, .equal, let right): return isKey(left) && right.isConstant || isKey(right) && left.isConstant
        case .in(let operand, let values): return isKey(operand) && !values.isEmpty && values.allSatisfy(\.isConstant)
        default: return false
        }
    }
}

// MARK: Reading

/// Reads operands and conditions from a statement's tokens (comments left out), forgiving: what it can't read becomes
/// an `.unknown` part, and it always moves on.
struct DynamoDBPartiQLReader {
    let source: DynamoDBPartiQLSource
    let tokens: [DynamoDBPartiQLSource.Token]
    private(set) var position = 0
    /// The parameters read so far, so each `?` gets its position.
    private var parameters = 0

    init(source: DynamoDBPartiQLSource, tokens: [DynamoDBPartiQLSource.Token]) {
        self.source = source
        self.tokens = tokens
    }

    var isAtEnd: Bool { position >= tokens.count }

    private var current: DynamoDBPartiQLSource.Token? { isAtEnd ? nil : tokens[position] }

    private func peek(_ offset: Int = 0) -> DynamoDBPartiQLSource.Token? {
        position + offset < tokens.count ? tokens[position + offset] : nil
    }

    mutating func advance() { position += 1 }

    func peekWord() -> String? { source.word(current) }

    /// Takes the word (lower case) when it's next.
    mutating func take(_ word: String) -> Bool {
        guard source.isWord(current, word) else { return false }
        position += 1
        return true
    }

    mutating func takeMark(_ mark: String) -> Bool {
        guard source.isMark(current, mark) else { return false }
        position += 1
        return true
    }

    /// Takes a name, bare or quoted.
    mutating func takeName() -> String? {
        guard let name = source.name(current) else { return nil }
        position += 1
        return name
    }

    // MARK: Conditions

    mutating func condition() -> DynamoDBPartiQLCondition {
        var parts = [conjunction()]
        while take("or") { parts.append(conjunction()) }
        return parts.count == 1 ? parts[0] : .or(parts)
    }

    private mutating func conjunction() -> DynamoDBPartiQLCondition {
        var parts = [negation()]
        while take("and") { parts.append(negation()) }
        return parts.count == 1 ? parts[0] : .and(parts)
    }

    private mutating func negation() -> DynamoDBPartiQLCondition {
        if take("not") { return .not(negation()) }
        return predicate()
    }

    private mutating func predicate() -> DynamoDBPartiQLCondition {
        // A parenthesis may open a condition or an operand: a condition when what's in it reads as one.
        if source.isMark(current, "(") {
            let start = position
            let saved = parameters
            advance()
            let inner = condition()
            if takeMark(")") {
                if case .unknown = inner {} else if !startsComparison() { return inner }
            }
            position = start
            parameters = saved
        }
        if let word = peekWord(), ["begins_with", "contains", "attribute_type", "exists"].contains(word), source.isMark(peek(1), "(") {
            advance()
            advance()
            var arguments: [DynamoDBPartiQLOperand] = []
            if word == "exists", peekWord() == "select" {
                // EXISTS(SELECT …) inside a condition: its text, kept whole.
                let start = position
                var depth = 1
                while let token = current {
                    if source.isMark(token, "(") { depth += 1 }
                    if source.isMark(token, ")") {
                        depth -= 1
                        if depth == 0 { break }
                    }
                    advance()
                }
                arguments = [.unknown(text(from: start, to: position))]
            } else if !source.isMark(current, ")") {
                repeat { arguments.append(operand()) } while takeMark(",")
            }
            _ = takeMark(")")
            return .function(word, arguments)
        }
        let left = operand()
        if let comparator = takeComparator() {
            return .comparison(left, comparator, operand())
        }
        let negated = take("not")
        if take("in") {
            var values: [DynamoDBPartiQLOperand] = []
            let closer = takeMark("[") ? "]" : takeMark("(") ? ")" : nil
            if let closer {
                if !source.isMark(current, closer) {
                    repeat { values.append(operand()) } while takeMark(",")
                }
                _ = takeMark(closer)
            } else {
                // `IN ?`: a list given as a parameter.
                values = [operand()]
            }
            let condition = DynamoDBPartiQLCondition.in(left, values)
            return negated ? .not(condition) : condition
        }
        if take("between") {
            let low = operand()
            _ = take("and")
            let condition = DynamoDBPartiQLCondition.between(left, low, operand())
            return negated ? .not(condition) : condition
        }
        if take("is") {
            let isNot = take("not")
            let condition: DynamoDBPartiQLCondition
            if take("missing") {
                condition = .isMissing(left)
            } else if take("null") {
                condition = .isNull(left)
            } else {
                condition = .unknown("IS")
            }
            return isNot ? .not(condition) : condition
        }
        if negated { return .unknown("NOT") }
        if case .function(let name, let arguments) = left { return .function(name, arguments) }
        return .unknown(describe(left))
    }

    /// Whether a comparator comes next (so a parenthesis just read was an operand's).
    private func startsComparison() -> Bool {
        guard let token = current, token.kind == .operator else { return false }
        return ["=", "<>", "!=", "<", "<=", ">", ">=", "+", "-"].contains(source.text(of: token))
    }

    private mutating func takeComparator() -> DynamoDBComparator? {
        guard let token = current, token.kind == .operator else { return nil }
        let comparator: DynamoDBComparator? = switch source.text(of: token) {
        case "=": .equal
        case "<>", "!=": .notEqual
        case "<": .less
        case "<=": .lessOrEqual
        case ">": .greater
        case ">=": .greaterOrEqual
        default: nil
        }
        if comparator != nil { advance() }
        return comparator
    }

    // MARK: Operands

    mutating func operand() -> DynamoDBPartiQLOperand {
        var left = term()
        while let token = current, token.kind == .operator, ["+", "-"].contains(source.text(of: token)) {
            advance()
            left = .arithmetic(source.text(of: token), left, term())
        }
        return left
    }

    private mutating func term() -> DynamoDBPartiQLOperand {
        guard let token = current else { return .unknown("") }
        switch token.kind {
        case .string:
            advance()
            return .value(.string(source.string(token) ?? ""))
        case .number:
            advance()
            return number(source.text(of: token))
        case .parameter:
            advance()
            parameters += 1
            return .parameter(parameters - 1)
        case .operator where source.text(of: token) == "-":
            if let next = peek(1), next.kind == .number {
                advance()
                advance()
                return number("-" + source.text(of: next))
            }
            advance()
            return .arithmetic("-", .value(.number(DynamoDBNumber(0))), term())
        case .punctuation:
            let mark = source.text(of: token)
            switch mark {
            case "[":
                advance()
                return Self.collapsed(.list(items(until: "]")))
            case "<<":
                advance()
                return Self.collapsed(.set(items(until: ">>")))
            case "{":
                advance()
                var members: [DynamoDBPartiQLMember] = []
                while let key = current, !source.isMark(key, "}") {
                    guard let name = source.string(key) ?? source.name(key) else { break }
                    advance()
                    guard takeMark(":") else { break }
                    members.append(DynamoDBPartiQLMember(name: name, value: operand()))
                    guard takeMark(",") else { break }
                }
                _ = takeMark("}")
                return Self.collapsed(.map(members))
            case "(":
                advance()
                let inner = operand()
                _ = takeMark(")")
                return inner
            default:
                advance()
                return .unknown(mark)
            }
        case .word:
            let word = source.word(token) ?? ""
            if source.isMark(peek(1), "(") {
                advance()
                advance()
                var arguments: [DynamoDBPartiQLOperand] = []
                if !source.isMark(current, ")") {
                    repeat { arguments.append(operand()) } while takeMark(",")
                }
                _ = takeMark(")")
                return .function(word, arguments)
            }
            switch word {
            case "true", "false":
                advance()
                return .value(.bool(word == "true"))
            case "null":
                advance()
                return .value(.null)
            case "missing":
                advance()
                return .missing
            default:
                return path()
            }
        case .quoted:
            return path()
        default:
            advance()
            return .unknown(source.text(of: token))
        }
    }

    private mutating func items(until closer: String) -> [DynamoDBPartiQLOperand] {
        var items: [DynamoDBPartiQLOperand] = []
        if !source.isMark(current, closer) {
            repeat {
                guard !isAtEnd, !source.isMark(current, closer) else { break }
                items.append(operand())
            } while takeMark(",")
        }
        _ = takeMark(closer)
        return items
    }

    /// A path: a name, then `.name`, `."name"` and `[n]` steps.
    private mutating func path() -> DynamoDBPartiQLOperand {
        guard let first = takeName() else { return .unknown("") }
        var path = DynamoDBAttributePath(first)
        while true {
            if source.isMark(current, "."), let name = source.name(peek(1)) {
                advance()
                advance()
                path = path.appending(name)
            } else if source.isMark(current, "["), let number = peek(1), number.kind == .number, source.isMark(peek(2), "]"),
                      let index = Int(source.text(of: number)) {
                advance()
                advance()
                advance()
                path = path.appending(index: index)
            } else {
                break
            }
        }
        return .path(path)
    }

    private func number(_ text: String) -> DynamoDBPartiQLOperand {
        DynamoDBNumber(text).map { .value(.number($0)) } ?? .unknown(text)
    }

    /// A list, map or set of values alone, as a value.
    private static func collapsed(_ operand: DynamoDBPartiQLOperand) -> DynamoDBPartiQLOperand {
        guard operand.isConstant, !containsParameter(operand), let value = operand.value(parameters: []) else { return operand }
        return .value(value)
    }

    private static func containsParameter(_ operand: DynamoDBPartiQLOperand) -> Bool {
        switch operand {
        case .parameter: true
        case .list(let items), .set(let items): items.contains(where: containsParameter)
        case .map(let members): members.contains { containsParameter($0.value) }
        case .function(_, let arguments): arguments.contains(where: containsParameter)
        case .arithmetic(_, let left, let right): containsParameter(left) || containsParameter(right)
        default: false
        }
    }

    /// A set's values as one set: all strings, all numbers or all binary; nil for anything else (an empty set
    /// included).
    static func set(_ values: [DynamoDBValue]) -> DynamoDBValue? {
        guard !values.isEmpty else { return nil }
        if case .string = values[0] {
            let texts = values.compactMap(\.stringValue)
            return texts.count == values.count ? .stringSet(texts) : nil
        }
        if case .number = values[0] {
            let numbers = values.compactMap(\.numberValue)
            return numbers.count == values.count ? .numberSet(numbers) : nil
        }
        if case .binary = values[0] {
            let blobs = values.compactMap { value -> Data? in if case .binary(let data) = value { data } else { nil } }
            return blobs.count == values.count ? .binarySet(blobs) : nil
        }
        return nil
    }

    private func text(from start: Int, to end: Int) -> String {
        guard start < end, start < tokens.count else { return "" }
        let first = tokens[start].location
        let last = tokens[min(end, tokens.count) - 1].end
        return source.text(NSRange(location: first, length: last - first))
    }

    private func describe(_ operand: DynamoDBPartiQLOperand) -> String {
        switch operand {
        case .path(let path): path.description
        case .unknown(let text): text
        default: ""
        }
    }
}
