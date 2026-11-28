import Foundation

// swiftlint:disable file_length type_body_length

/// Reads one SELECT statement into an `SQLSelect`, or throws an `SQLError` that names what's wrong, where.
///
/// Conditions are expressions: `AND`, `OR` and `NOT` bind loosest, in that order, then comparisons, `IN`, `BETWEEN`,
/// `LIKE` and `IS NULL`, then `+`, `-` and `||`, then `*`, `/` and `%`, then unary minus. A shell constructor
/// (`ObjectId('…')`) and a document in braces are read with `ShellSyntax`; `date('…')` and `DATE '…'` become dates.
struct SQLParser {
    let source: SQLSource
    private let tokens: [SQLToken]
    private var position = 0

    init(source: SQLSource) {
        self.source = source
        tokens = source.significantTokens
    }

    static func parse(_ source: SQLSource) throws(SQLError) -> SQLSelect {
        var parser = SQLParser(source: source)
        return try parser.parseStatement()
    }

    // MARK: Statements

    mutating func parseStatement() throws(SQLError) -> SQLSelect {
        guard let first = current, !isPunctuation(first, ";") else {
            throw source.error("Write a SELECT statement, like SELECT * FROM orders.", at: NSRange(location: 0, length: 0))
        }
        try refuseOtherStatements(first)
        let select = try parseSelect()
        if let token = current, isPunctuation(token, ";") {
            advance()
            if let next = current {
                throw source.error("Run one statement at a time: this text holds more than one.", at: next.range)
            }
        }
        if let extra = current { throw trailingError(extra) }
        return select
    }

    private func refuseOtherStatements(_ first: SQLToken) throws(SQLError) {
        if isKeyword(first, "SELECT") { return }
        let word = first.kind == .word ? first.text.uppercased() : ""
        switch word {
        case "INSERT", "UPDATE", "DELETE", "REPLACE", "MERGE", "UPSERT", "TRUNCATE":
            throw source.error("\(word) isn't supported: SQL here only reads. Edit the results in the table instead.", at: first.range)
        case "WITH":
            throw source.error("WITH isn't supported: write the query as one SELECT.", at: first.range)
        case "CREATE", "DROP", "ALTER", "GRANT", "REVOKE", "RENAME", "USE", "SHOW", "EXPLAIN", "DESCRIBE", "SET":
            throw source.error("Only SELECT statements can run here.", at: first.range)
        default:
            if isPunctuation(first, "("), let next = peek(1), isKeyword(next, "SELECT") {
                throw source.error("Take away the parentheses around the statement: write SELECT … on its own.", at: first.range)
            }
            throw source.error("Expected SELECT at the start of the statement.", at: first.range)
        }
    }

    /// What's wrong with a token left over after the statement.
    private func trailingError(_ token: SQLToken) -> SQLError {
        let word = token.kind == .word ? token.text.uppercased() : ""
        switch word {
        case "UNION", "INTERSECT", "EXCEPT", "MINUS":
            return source.error("\(word) isn't supported: run each SELECT on its own.", at: token.range)
        case "WHERE", "GROUP", "HAVING", "ORDER", "LIMIT", "OFFSET", "FETCH", "JOIN", "INNER", "LEFT", "CROSS", "FROM":
            return source.error("\(word) can't come here: a statement's clauses go in the order SELECT, FROM, JOIN, WHERE, GROUP BY, "
                                + "HAVING, ORDER BY, LIMIT.", at: token.range)
        default:
            return source.error("Expected the end of the statement, not \(describe(token)).", at: token.range)
        }
    }

    private mutating func parseSelect() throws(SQLError) -> SQLSelect {
        advance()
        var isDistinct = false
        if consumeKeyword("DISTINCT") != nil {
            isDistinct = true
        } else {
            _ = consumeKeyword("ALL")
        }
        if let token = current, isKeyword(token, "TOP") {
            throw source.error("TOP isn't supported: put LIMIT at the end of the statement, like LIMIT 10.", at: token.range)
        }
        let items = try parseSelectList()
        guard consumeKeyword("FROM") != nil else { throw expected("FROM after the select list") }
        var select = SQLSelect(isDistinct: isDistinct, items: items, from: try parseTable(after: "FROM"))
        select.joins = try parseJoins()
        if consumeKeyword("WHERE") != nil {
            select.filter = try parseExpression()
        }
        if consumeKeyword("GROUP") != nil {
            guard consumeKeyword("BY") != nil else { throw expected("BY after GROUP") }
            if let token = current, ["ROLLUP", "CUBE", "GROUPING"].contains(token.text.uppercased()), token.kind == .word {
                throw source.error("\(token.text.uppercased()) isn't supported: GROUP BY takes columns and expressions.", at: token.range)
            }
            repeat {
                select.groupBy.append(try parseExpression())
            } while consumePunctuation(",")
        }
        if consumeKeyword("HAVING") != nil {
            select.having = try parseExpression()
        }
        if consumeKeyword("ORDER") != nil {
            guard consumeKeyword("BY") != nil else { throw expected("BY after ORDER") }
            repeat {
                select.orderBy.append(try parseOrdering())
            } while consumePunctuation(",")
        }
        try parseLimitAndOffset(into: &select)
        return select
    }

    // MARK: The select list

    private mutating func parseSelectList() throws(SQLError) -> [SQLSelectItem] {
        var items: [SQLSelectItem] = []
        repeat {
            items.append(try parseSelectItem())
        } while consumePunctuation(",")
        return items
    }

    private mutating func parseSelectItem() throws(SQLError) -> SQLSelectItem {
        if let token = current, isOperator(token, "*") {
            advance()
            return SQLSelectItem(kind: .all, range: token.range)
        }
        if let item = parseQualifiedStar() { return item }
        let expression = try parseExpression()
        var alias: SQLName?
        if consumeKeyword("AS") != nil {
            alias = try parseAlias()
        } else if let token = current, token.kind == .quotedName || (token.kind == .word && !isAnyKeyword(token)) {
            alias = try parseAlias()
        } else if let token = current, token.kind == .string {
            throw aliasAsTextError(token)
        }
        let end = alias.map { NSMaxRange($0.range) } ?? NSMaxRange(expression.range)
        return SQLSelectItem(kind: .expression(expression, alias: alias),
                             range: NSRange(location: expression.range.location, length: end - expression.range.location))
    }

    /// `c.*` (or `"fs.files".*`): names joined by dots, then `.*`.
    private mutating func parseQualifiedStar() -> SQLSelectItem? {
        var offset = 0
        var parts: [SQLToken] = []
        while let token = peek(offset), token.kind == .word || token.kind == .quotedName, !token.isUnterminated,
              let dot = peek(offset + 1), isPunctuation(dot, ".") {
            parts.append(token)
            offset += 2
            if let star = peek(offset), isOperator(star, "*") {
                let range = NSRange(location: parts[0].range.location, length: NSMaxRange(star.range) - parts[0].range.location)
                let qualifierRange = NSRange(location: parts[0].range.location, length: NSMaxRange(token.range) - parts[0].range.location)
                let qualifier = SQLName(text: parts.map(\.text).joined(separator: "."), range: qualifierRange,
                                        isQuoted: parts.contains { $0.kind == .quotedName })
                position += offset + 1
                return SQLSelectItem(kind: .allOf(qualifier), range: range)
            }
        }
        return nil
    }

    private mutating func parseAlias() throws(SQLError) -> SQLName {
        guard let token = current else { throw expected("a name after AS") }
        if token.kind == .string { throw aliasAsTextError(token) }
        if isReserved(token) { throw keywordAsNameError(token) }
        guard token.kind == .quotedName || token.kind == .word else {
            throw source.error("Expected a name after AS, not \(describe(token)).", at: token.range)
        }
        let name = try self.name(token)
        advance()
        if name.text.contains(".") || name.text.hasPrefix("$") || name.text.isEmpty {
            throw source.error("A column's name can't be empty, hold a dot or start with $: rename \(describe(token)).", at: token.range)
        }
        return name
    }

    private func keywordAsNameError(_ token: SQLToken) -> SQLError {
        source.error("\(token.text.uppercased()) is a keyword: to use it as a name, quote it, like \(SQLQuery.quotedName(token.text)).",
                     at: token.range)
    }

    private func aliasAsTextError(_ token: SQLToken) -> SQLError {
        source.error("Write a column's name as a name, like AS total or AS \"total\", not as text in single quotes.", at: token.range)
    }

    // MARK: FROM and JOIN

    private mutating func parseTable(after keyword: String) throws(SQLError) -> SQLTable {
        guard let token = current else { throw expected("a collection's name after \(keyword)") }
        if isPunctuation(token, "("), let next = peek(1), isKeyword(next, "SELECT") {
            throw source.error("Subqueries aren't supported: \(keyword) takes a collection's name.", at: next.range)
        }
        if isReserved(token), !["WHERE", "LIMIT", "OFFSET", "JOIN", "ON", "HAVING"].contains(token.text.uppercased()) {
            throw keywordAsNameError(token)
        }
        guard token.kind == .quotedName || (token.kind == .word && !isReserved(token)) else {
            throw source.error("Expected a collection's name after \(keyword), not \(describe(token)).", at: token.range)
        }
        var parts = [try name(token)]
        advance()
        while let dot = current, isPunctuation(dot, "."), let next = peek(1), next.kind == .word || next.kind == .quotedName,
              NSMaxRange(dot.range) == next.range.location {
            parts.append(try name(next))
            position += 2
        }
        let first = parts[0].range
        let last = parts[parts.count - 1].range
        let collection = SQLName(text: parts.map(\.text).joined(separator: "."),
                                 range: NSRange(location: first.location, length: NSMaxRange(last) - first.location),
                                 isQuoted: parts.contains(where: \.isQuoted))
        var alias: SQLName?
        if consumeKeyword("AS") != nil {
            alias = try parseAlias()
        } else if let next = current, next.kind == .quotedName || (next.kind == .word && !isAnyKeyword(next)) {
            alias = try parseAlias()
        }
        return SQLTable(name: collection, alias: alias)
    }

    private mutating func parseJoins() throws(SQLError) -> [SQLJoin] {
        var joins: [SQLJoin] = []
        while let token = current {
            let kind: SQLJoin.Kind
            var last = token
            if isPunctuation(token, ",") {
                kind = .comma
                advance()
            } else if token.kind == .word {
                switch token.text.uppercased() {
                case "JOIN":
                    kind = .inner
                    advance()
                case "INNER":
                    advance()
                    last = try expectKeyword("JOIN", after: token)
                    kind = .inner
                case "LEFT":
                    advance()
                    if let outer = consumeKeyword("OUTER") { last = outer }
                    last = try expectKeyword("JOIN", after: last)
                    kind = .left
                case "CROSS":
                    advance()
                    last = try expectKeyword("JOIN", after: token)
                    kind = .cross
                case "RIGHT":
                    throw source.error("RIGHT JOIN isn't supported: swap the collections and use LEFT JOIN.", at: token.range)
                case "FULL":
                    throw source.error("FULL JOIN isn't supported: swap the collections and use LEFT JOIN, which keeps every row of "
                                       + "the collection before it.", at: token.range)
                case "NATURAL":
                    throw source.error("NATURAL JOIN isn't supported: write JOIN … ON with the columns that match.", at: token.range)
                default:
                    return joins
                }
            } else {
                return joins
            }
            let range = NSRange(location: token.range.location, length: NSMaxRange(last.range) - token.range.location)
            let table = try parseTable(after: kind == .comma ? "the comma" : "JOIN")
            var join = SQLJoin(kind: kind, table: table, condition: nil, range: range)
            switch kind {
            case .inner, .left:
                if let using = current, isKeyword(using, "USING") {
                    throw source.error("USING isn't supported: write ON a.x = b.x.", at: using.range)
                }
                guard consumeKeyword("ON") != nil else {
                    throw expected("ON after the joined collection, like JOIN customers c ON o.customerId = c._id")
                }
                join.condition = try parseExpression()
            case .cross, .comma:
                if let on = current, isKeyword(on, "ON") {
                    let message = kind == .cross ? "CROSS JOIN doesn't take ON: write JOIN … ON instead."
                        : "A collection after a comma doesn't take ON: write JOIN … ON instead, or put the condition in WHERE."
                    throw source.error(message, at: on.range)
                }
            }
            joins.append(join)
        }
        return joins
    }

    // MARK: ORDER BY, LIMIT and OFFSET

    private mutating func parseOrdering() throws(SQLError) -> SQLOrdering {
        let expression = try parseExpression()
        var isDescending = false
        if consumeKeyword("DESC") != nil {
            isDescending = true
        } else {
            _ = consumeKeyword("ASC")
        }
        if let token = current, isKeyword(token, "NULLS") {
            throw source.error("NULLS FIRST and NULLS LAST aren't supported: MongoDB sorts missing and null values first going up, "
                               + "and last going down.", at: token.range)
        }
        if let token = current, isKeyword(token, "COLLATE") {
            throw source.error("COLLATE isn't supported: text sorts by its characters' codes.", at: token.range)
        }
        return SQLOrdering(expression: expression, isDescending: isDescending)
    }

    private mutating func parseLimitAndOffset(into select: inout SQLSelect) throws(SQLError) {
        while let token = current, token.kind == .word {
            switch token.text.uppercased() {
            case "LIMIT":
                advance()
                guard select.limit == nil else { throw source.error("LIMIT appears twice.", at: token.range) }
                let first = try parseCount(after: token, keyword: "LIMIT")
                if consumePunctuation(",") {
                    guard select.offset == nil else { throw source.error("OFFSET appears twice.", at: first.range) }
                    select.offset = first
                    select.limit = try parseCount(after: token, keyword: "LIMIT")
                } else {
                    select.limit = first
                }
            case "OFFSET":
                advance()
                guard select.offset == nil else { throw source.error("OFFSET appears twice.", at: token.range) }
                select.offset = try parseCount(after: token, keyword: "OFFSET", allowsZero: true)
                if let rows = current, isKeyword(rows, "ROW") || isKeyword(rows, "ROWS") { advance() }
            case "FETCH":
                advance()
                guard select.limit == nil else { throw source.error("FETCH can't go with LIMIT: use one of them.", at: token.range) }
                guard consumeKeyword("FIRST") != nil || consumeKeyword("NEXT") != nil else {
                    throw expected("FIRST after FETCH, like FETCH FIRST 10 ROWS ONLY")
                }
                if let number = current, number.kind == .number {
                    select.limit = try parseCount(after: token, keyword: "FETCH FIRST")
                } else {
                    select.limit = SQLCount(value: 1, range: token.range)
                }
                guard consumeKeyword("ROW") != nil || consumeKeyword("ROWS") != nil else {
                    throw expected("ROWS ONLY to end FETCH FIRST, like FETCH FIRST 10 ROWS ONLY")
                }
                guard consumeKeyword("ONLY") != nil else { throw expected("ONLY to end FETCH FIRST, like FETCH FIRST 10 ROWS ONLY") }
            default:
                return
            }
        }
    }

    private mutating func parseCount(after keyword: SQLToken, keyword name: String, allowsZero: Bool = false) throws(SQLError) -> SQLCount {
        let example = name == "OFFSET" ? "OFFSET 20" : "\(name) 10"
        guard let token = current, token.kind == .number else {
            throw expected("a whole number of rows after \(name), like \(example)")
        }
        guard token.text.allSatisfy(\.isASCII), token.text.allSatisfy(\.isNumber), let value = Int(token.text) else {
            throw source.error("\(name) needs a whole number of rows, like \(example).", at: token.range)
        }
        if value == 0, !allowsZero {
            throw source.error("\(name) 0 would give no rows: use a number above 0.", at: token.range)
        }
        advance()
        return SQLCount(value: value, range: token.range)
    }

    // MARK: Expressions

    mutating func parseExpression() throws(SQLError) -> SQLExpression {
        try parseOr()
    }

    private mutating func parseOr() throws(SQLError) -> SQLExpression {
        var lhs = try parseAnd()
        while consumeKeyword("OR") != nil {
            let rhs = try parseAnd()
            lhs = SQLExpression(kind: .or(lhs, rhs), range: Self.union(lhs.range, rhs.range))
        }
        return lhs
    }

    private mutating func parseAnd() throws(SQLError) -> SQLExpression {
        var lhs = try parseNot()
        while consumeKeyword("AND") != nil {
            let rhs = try parseNot()
            lhs = SQLExpression(kind: .and(lhs, rhs), range: Self.union(lhs.range, rhs.range))
        }
        return lhs
    }

    private mutating func parseNot() throws(SQLError) -> SQLExpression {
        if let not = consumeKeyword("NOT") {
            if let exists = current, isKeyword(exists, "EXISTS") {
                throw source.error("Subqueries aren't supported, so neither is EXISTS.", at: exists.range)
            }
            let operand = try parseNot()
            return SQLExpression(kind: .not(operand), range: Self.union(not.range, operand.range))
        }
        return try parsePredicate()
    }

    private mutating func parsePredicate() throws(SQLError) -> SQLExpression {
        let lhs = try parseAdditive()
        guard let token = current else { return lhs }
        if token.kind == .operator, let comparison = Self.comparison(token.text) {
            advance()
            if let quantifier = current, ["ANY", "ALL", "SOME"].contains(quantifier.text.uppercased()), quantifier.kind == .word {
                throw source.error("Subqueries aren't supported, so neither is \(quantifier.text.uppercased()).", at: quantifier.range)
            }
            let rhs = try parseAdditive()
            if let next = current, next.kind == .operator, Self.comparison(next.text) != nil || next.text == "==" {
                throw source.error("Comparisons can't be chained: write a < b AND b < c.", at: next.range)
            }
            return SQLExpression(kind: .comparison(comparison, lhs, rhs), range: Self.union(lhs.range, rhs.range))
        }
        if isOperator(token, "==") {
            throw source.error("Use = to compare, not ==.", at: token.range)
        }
        guard token.kind == .word else { return lhs }
        switch token.text.uppercased() {
        case "IS":
            advance()
            let negated = consumeKeyword("NOT") != nil
            if let null = consumeKeyword("NULL") {
                return SQLExpression(kind: .isNull(lhs, negated: negated), range: Self.union(lhs.range, null.range))
            }
            if let next = current, next.kind == .word, ["TRUE", "FALSE", "UNKNOWN"].contains(next.text.uppercased()) {
                let value = next.text.uppercased()
                let instead = value == "UNKNOWN" ? "IS NULL" : "= \(value)"
                throw source.error("IS \(value) isn't supported: write \(instead) instead.", at: next.range)
            }
            if let next = current, isKeyword(next, "DISTINCT") {
                throw source.error("IS DISTINCT FROM isn't supported: compare with = or <>, and IS NULL.", at: next.range)
            }
            throw expected("NULL or NOT NULL after IS")
        case "NOT":
            guard let next = peek(1), next.kind == .word, ["IN", "BETWEEN", "LIKE"].contains(next.text.uppercased()) else {
                throw source.error("Expected IN, BETWEEN or LIKE after NOT here; to negate a condition, put NOT before it.", at: token.range)
            }
            advance()
            return try parseListOrRangeOrPattern(lhs, negated: true)
        case "IN", "BETWEEN", "LIKE":
            return try parseListOrRangeOrPattern(lhs, negated: false)
        case "ILIKE", "REGEXP", "RLIKE", "SIMILAR", "GLOB", "MATCH":
            throw source.error("\(token.text.uppercased()) isn't supported: use LIKE, or compare with a query document, like "
                               + "name = { $regex: '^pug', $options: 'i' }.", at: token.range)
        default:
            return lhs
        }
    }

    /// IN, BETWEEN or LIKE, at the current token.
    private mutating func parseListOrRangeOrPattern(_ lhs: SQLExpression, negated: Bool) throws(SQLError) -> SQLExpression {
        let keyword = advance()
        switch keyword.text.uppercased() {
        case "IN":
            guard let open = current, isPunctuation(open, "(") else {
                throw expected("( after IN, like IN ('A', 'B')")
            }
            advance()
            if let select = current, isKeyword(select, "SELECT") {
                throw source.error("Subqueries aren't supported: IN takes a list of values, like IN ('A', 'B').", at: select.range)
            }
            if let close = current, isPunctuation(close, ")") {
                throw source.error("IN needs at least one value, like IN ('A', 'B').", at: close.range)
            }
            var values: [SQLExpression] = []
            repeat {
                values.append(try parseExpression())
            } while consumePunctuation(",")
            let close = try expectPunctuation(")", closing: open)
            return SQLExpression(kind: .inList(lhs, values, negated: negated), range: Self.union(lhs.range, close.range))
        case "BETWEEN":
            let low = try parseAdditive()
            guard consumeKeyword("AND") != nil else { throw expected("AND in BETWEEN, like BETWEEN 1 AND 10") }
            let high = try parseAdditive()
            return SQLExpression(kind: .between(lhs, low: low, high: high, negated: negated), range: Self.union(lhs.range, high.range))
        default:
            let pattern = try parseAdditive()
            var escape: SQLExpression?
            if consumeKeyword("ESCAPE") != nil { escape = try parseAdditive() }
            let end = escape?.range ?? pattern.range
            return SQLExpression(kind: .like(lhs, pattern: pattern, escape: escape, negated: negated), range: Self.union(lhs.range, end))
        }
    }

    private mutating func parseAdditive() throws(SQLError) -> SQLExpression {
        var lhs = try parseMultiplicative()
        while let token = current, token.kind == .operator, ["+", "-", "||"].contains(token.text) {
            advance()
            let rhs = try parseMultiplicative()
            let range = Self.union(lhs.range, rhs.range)
            switch token.text {
            case "+": lhs = SQLExpression(kind: .arithmetic(.add, lhs, rhs), range: range)
            case "-": lhs = SQLExpression(kind: .arithmetic(.subtract, lhs, rhs), range: range)
            default: lhs = SQLExpression(kind: .concatenation(lhs, rhs), range: range)
            }
        }
        return lhs
    }

    private mutating func parseMultiplicative() throws(SQLError) -> SQLExpression {
        var lhs = try parseUnary()
        while let token = current, token.kind == .operator, ["*", "/", "%"].contains(token.text) {
            advance()
            let rhs = try parseUnary()
            let operation: SQLArithmetic = token.text == "*" ? .multiply : token.text == "/" ? .divide : .modulo
            lhs = SQLExpression(kind: .arithmetic(operation, lhs, rhs), range: Self.union(lhs.range, rhs.range))
        }
        return lhs
    }

    private mutating func parseUnary() throws(SQLError) -> SQLExpression {
        guard let token = current, token.kind == .operator, token.text == "-" || token.text == "+" else { return try parsePrimary() }
        advance()
        // A number written with its sign is one value, so -2147483648 is an Int32.
        if token.text == "-", let number = current, number.kind == .number {
            advance()
            return SQLExpression(kind: .literal(try numberValue(number, negative: true)), range: Self.union(token.range, number.range))
        }
        let operand = try parseUnary()
        if token.text == "+" { return operand }
        return SQLExpression(kind: .negative(operand), range: Self.union(token.range, operand.range))
    }

    // MARK: Values

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private mutating func parsePrimary() throws(SQLError) -> SQLExpression {
        guard let token = current else { throw expected("a column or value" + afterPrevious) }
        switch token.kind {
        case .number:
            advance()
            return SQLExpression(kind: .literal(try numberValue(token, negative: false)), range: token.range)
        case .string:
            if token.isUnterminated { throw source.error("This text is missing its closing quote.", at: token.range) }
            advance()
            return SQLExpression(kind: .literal(.string(token.text)), range: token.range)
        case .quotedName:
            return try parseColumn()
        case .document:
            advance()
            return SQLExpression(kind: .document(try document(token)), range: token.range)
        case .punctuation where token.text == "(":
            advance()
            if let select = current, isKeyword(select, "SELECT") {
                throw source.error("Subqueries aren't supported.", at: select.range)
            }
            let inner = try parseExpression()
            let close = try expectPunctuation(")", closing: token)
            return SQLExpression(kind: inner.kind, range: Self.union(token.range, close.range))
        case .operator where token.text == "*":
            throw source.error("* stands for every column only in the select list, and in COUNT(*).", at: token.range)
        case .word:
            break
        default:
            throw expected("a column or value" + afterPrevious)
        }
        if token.startsConstructor { return try parseConstructor() }
        let word = token.text.uppercased()
        let next = peek(1)
        let callsFunction = next.map { isPunctuation($0, "(") } ?? false
        switch word {
        case "NULL":
            advance()
            return SQLExpression(kind: .literal(.null), range: token.range)
        case "TRUE", "FALSE":
            advance()
            return SQLExpression(kind: .literal(.bool(word == "TRUE")), range: token.range)
        case "CASE":
            return try parseCase()
        case "CURRENT_TIMESTAMP":
            advance()
            return SQLExpression(kind: .function(SQLFunctionCall(name: "NOW", nameRange: token.range, arguments: [])), range: token.range)
        case "EXISTS" where callsFunction:
            throw source.error("Subqueries aren't supported, so neither is EXISTS.", at: token.range)
        case "SELECT":
            throw source.error("Subqueries aren't supported.", at: token.range)
        case "DATE", "TIMESTAMP":
            if let text = next, text.kind == .string {
                advance()
                advance()
                return SQLExpression(kind: .literal(try dateValue(text)), range: Self.union(token.range, text.range))
            }
        default:
            break
        }
        if callsFunction { return try parseFunction() }
        if isReserved(token) { throw expected("a column or value" + afterPrevious) }
        return try parseColumn()
    }

    /// A column: names joined by dots, where a number after a dot is an array position (`items.0.sku`).
    private mutating func parseColumn() throws(SQLError) -> SQLExpression {
        let first = advance()
        var parts = [try name(first)]
        while let dot = current, isPunctuation(dot, "."), NSMaxRange(dot.range) == peek(1)?.range.location ?? -1 {
            guard let next = peek(1) else { break }
            if next.kind == .word || next.kind == .quotedName {
                parts.append(try name(next))
            } else if next.kind == .number, next.isPathIndex {
                guard let index = Int(next.text), index <= Int(Int32.max) else {
                    throw source.error("\(next.text) is too large for an array position.", at: next.range)
                }
                parts.append(SQLName(text: next.text, range: next.range, isIndex: index >= 0))
            } else if isOperator(next, "*") {
                throw source.error("\(source.text(of: Self.union(first.range, next.range))) can only be in the select list.", at: next.range)
            } else {
                break
            }
            position += 2
        }
        let range = Self.union(first.range, parts[parts.count - 1].range)
        return SQLExpression(kind: .column(parts), range: range)
    }

    private mutating func parseFunction() throws(SQLError) -> SQLExpression {
        let nameToken = advance()
        let open = advance()
        let name = nameToken.text.uppercased()
        switch name {
        case "CAST": return try parseCast(nameToken, open: open)
        case "EXTRACT": return try parseExtract(nameToken, open: open)
        case "DATE": return try parseDate(nameToken, open: open)
        default: break
        }
        guard let function = SQLVocabulary.function(named: name) else {
            throw source.error("Unknown function \(name).", at: nameToken.range)
        }
        var call = SQLFunctionCall(name: function.name, nameRange: nameToken.range, arguments: [])
        if function.isAggregate {
            if name == "COUNT", let star = current, isOperator(star, "*"), let close = peek(1), isPunctuation(close, ")") {
                position += 2
                call.isStar = true
                return try finishCall(call, nameToken: nameToken, close: close)
            }
            if let distinct = consumeKeyword("DISTINCT") {
                call.isDistinct = true
                if let star = current, isOperator(star, "*") {
                    throw source.error("COUNT(DISTINCT *) isn't supported: count the distinct values of a column.", at: distinct.range)
                }
            } else {
                _ = consumeKeyword("ALL")
            }
        } else if let distinct = current, isKeyword(distinct, "DISTINCT") {
            throw source.error("DISTINCT only goes in COUNT, SUM, AVG, MIN and MAX.", at: distinct.range)
        }
        if let close = current, isPunctuation(close, ")") {
            advance()
            return try finishCall(call, nameToken: nameToken, close: close)
        }
        var arguments: [SQLExpression] = [try parseExpression()]
        if name == "SUBSTRING" || name == "SUBSTR", consumeKeyword("FROM") != nil {
            arguments.append(try parseExpression())
            if consumeKeyword("FOR") != nil { arguments.append(try parseExpression()) }
        } else {
            while consumePunctuation(",") { arguments.append(try parseExpression()) }
        }
        call.arguments = arguments
        let close = try expectPunctuation(")", closing: open)
        return try finishCall(call, nameToken: nameToken, close: close)
    }

    private mutating func finishCall(_ call: SQLFunctionCall, nameToken: SQLToken, close: SQLToken) throws(SQLError) -> SQLExpression {
        let range = Self.union(nameToken.range, close.range)
        if let over = current, over.kind == .word, ["OVER", "FILTER", "WITHIN"].contains(over.text.uppercased()) {
            throw source.error("Window functions and \(over.text.uppercased()) aren't supported.", at: over.range)
        }
        if let function = SQLVocabulary.function(named: call.name), !call.isStar, !function.arguments.contains(call.arguments.count) {
            throw source.error("Wrong number of values for \(call.name): write \(function.detail).", at: range)
        }
        return SQLExpression(kind: .function(call), range: range)
    }

    private mutating func parseCast(_ nameToken: SQLToken, open: SQLToken) throws(SQLError) -> SQLExpression {
        let value = try parseExpression()
        guard consumeKeyword("AS") != nil else { throw expected("AS and a type in CAST, like CAST(price AS INT)") }
        guard let typeToken = current, typeToken.kind == .word else {
            throw expected("a type after AS, like CAST(price AS INT)")
        }
        advance()
        var typeName = typeToken.text.uppercased()
        if typeName == "DOUBLE", let precision = current, isKeyword(precision, "PRECISION") {
            advance()
        }
        if typeName == "CHARACTER", let varying = current, isKeyword(varying, "VARYING") {
            advance()
            typeName = "VARCHAR"
        }
        guard let type = SQLVocabulary.castTypes[typeName] else {
            throw source.error("CAST can't convert to \(typeName): use INT, BIGINT, DOUBLE, DECIMAL, VARCHAR, TEXT, DATE, "
                               + "TIMESTAMP, BOOLEAN or OBJECTID.", at: typeToken.range)
        }
        if let length = current, isPunctuation(length, "(") {
            throw source.error("\(typeName)(…) isn't supported: CAST(value AS \(typeName)) converts without a length or precision"
                               + (type == "decimal" ? "; ROUND(value, places) rounds." : "."), at: length.range)
        }
        let close = try expectPunctuation(")", closing: open)
        return SQLExpression(kind: .cast(value, type: type), range: Self.union(nameToken.range, close.range))
    }

    private mutating func parseExtract(_ nameToken: SQLToken, open: SQLToken) throws(SQLError) -> SQLExpression {
        guard let partToken = current, partToken.kind == .word,
              let function = SQLVocabulary.datePartFunctions[partToken.text.uppercased()] else {
            throw expected("YEAR, MONTH, DAY, HOUR, MINUTE or SECOND in EXTRACT, like EXTRACT(YEAR FROM orderedAt)")
        }
        advance()
        guard consumeKeyword("FROM") != nil else { throw expected("FROM in EXTRACT, like EXTRACT(YEAR FROM orderedAt)") }
        let date = try parseExpression()
        let close = try expectPunctuation(")", closing: open)
        let call = SQLFunctionCall(name: function, nameRange: nameToken.range, arguments: [date])
        return SQLExpression(kind: .function(call), range: Self.union(nameToken.range, close.range))
    }

    /// `date('2024-03-01')`: a date written as text, made a UTC date when the statement is read.
    private mutating func parseDate(_ nameToken: SQLToken, open: SQLToken) throws(SQLError) -> SQLExpression {
        guard let text = current, text.kind == .string, let close = peek(1), isPunctuation(close, ")") else {
            throw source.error("date(…) needs a date written as text, like date('2024-03-01') or date('2024-03-01 14:05').",
                               at: Self.union(nameToken.range, current?.range ?? open.range))
        }
        position += 2
        return SQLExpression(kind: .literal(try dateValue(text)), range: Self.union(nameToken.range, close.range))
    }

    private func dateValue(_ token: SQLToken) throws(SQLError) -> BSONValue {
        if token.isUnterminated { throw source.error("This text is missing its closing quote.", at: token.range) }
        guard let date = BSONDate(iso8601: token.text) else {
            throw source.error("'\(token.text)' isn't a date: write it like '2024-03-01', '2024-03-01 14:05' or '2024-03-01T14:05:00Z'.",
                               at: token.range)
        }
        return .date(date)
    }

    private mutating func parseCase() throws(SQLError) -> SQLExpression {
        let caseToken = advance()
        var operand: SQLExpression?
        if let token = current, !["WHEN", "THEN", "ELSE", "END"].contains(where: { isKeyword(token, $0) }) {
            operand = try parseExpression()
        }
        var branches: [SQLCase.Branch] = []
        while consumeKeyword("WHEN") != nil {
            var condition = try parseExpression()
            if let operand {
                condition = SQLExpression(kind: .comparison(.equal, operand, condition), range: condition.range)
            }
            guard consumeKeyword("THEN") != nil else { throw expected("THEN after the WHEN condition") }
            branches.append(SQLCase.Branch(condition: condition, result: try parseExpression()))
        }
        guard !branches.isEmpty else { throw expected("WHEN after CASE, like CASE WHEN total > 100 THEN 'big' END") }
        var otherwise: SQLExpression?
        if consumeKeyword("ELSE") != nil { otherwise = try parseExpression() }
        guard let end = consumeKeyword("END") else { throw expected("END to close CASE") }
        return SQLExpression(kind: .caseWhen(SQLCase(operand: operand, branches: branches, otherwise: otherwise)),
                             range: Self.union(caseToken.range, end.range))
    }

    /// `ObjectId('…')` and the other shell constructors: the call's text, read as shell syntax.
    private mutating func parseConstructor() throws(SQLError) -> SQLExpression {
        let nameToken = advance()
        var depth = 0
        var end: SQLToken?
        while let token = current {
            advance()
            if isPunctuation(token, "(") { depth += 1 }
            if isPunctuation(token, ")") {
                depth -= 1
                if depth == 0 {
                    end = token
                    break
                }
            }
        }
        let canonical = SQLVocabulary.constructor(named: nameToken.text) ?? nameToken.text
        guard let end else {
            throw source.error("\(canonical)( is missing its closing ).", at: nameToken.range)
        }
        let range = Self.union(nameToken.range, end.range)
        let text = canonical + source.text(of: NSRange(location: NSMaxRange(nameToken.range), length: NSMaxRange(end.range) - NSMaxRange(nameToken.range)))
        do {
            return SQLExpression(kind: .literal(try ShellSyntax.parseValue(text)), range: range)
        } catch {
            let offset = range.location + error.utf16Offset
            throw source.error(Self.sentence(error.message), at: NSRange(location: offset, length: max(NSMaxRange(range) - offset, 0)))
        }
    }

    private func document(_ token: SQLToken) throws(SQLError) -> BSONDocument {
        if token.isUnterminated {
            throw source.error("This document is missing its closing }.", at: NSRange(location: token.range.location, length: 1))
        }
        do {
            return try ShellSyntax.parseDocument(token.text)
        } catch {
            let offset = token.range.location + error.utf16Offset
            throw source.error(Self.sentence(error.message), at: NSRange(location: offset, length: offset < NSMaxRange(token.range) ? 1 : 0))
        }
    }

    /// A number written out: Int32 when it fits, then Int64; with a point or an exponent, a Double.
    private func numberValue(_ token: SQLToken, negative: Bool) throws(SQLError) -> BSONValue {
        let text = (negative ? "-" : "") + token.text
        if !token.text.contains(where: { $0 == "." || $0 == "e" || $0 == "E" }) {
            if let value = Int32(text) { return .int32(value) }
            if let value = Int64(text) { return .int64(value) }
            throw source.error("\(text) is too large for a whole number: write NumberDecimal('\(text)') for an exact value, or "
                               + "\(text).0 for a Double.", at: token.range)
        }
        guard let value = Double(text), value.isFinite else {
            throw source.error("\(text) is too large for a number.", at: token.range)
        }
        return .double(value)
    }

    // MARK: Names

    private func name(_ token: SQLToken) throws(SQLError) -> SQLName {
        if token.isUnterminated {
            let closing = source.text(of: NSRange(location: token.range.location, length: 1)) == "[" ? "]" : source.text(of: NSRange(location: token.range.location, length: 1))
            throw source.error("This name is missing its closing \(closing).", at: token.range)
        }
        return SQLName(text: token.text, range: token.range, isQuoted: token.kind == .quotedName)
    }

    // MARK: Tokens

    private var current: SQLToken? { position < tokens.count ? tokens[position] : nil }

    private var previous: SQLToken? { position > 0 && position - 1 < tokens.count ? tokens[position - 1] : nil }

    private func peek(_ offset: Int) -> SQLToken? {
        position + offset < tokens.count ? tokens[position + offset] : nil
    }

    @discardableResult
    private mutating func advance() -> SQLToken {
        let token = tokens[position]
        position += 1
        return token
    }

    private func isKeyword(_ token: SQLToken, _ keyword: String) -> Bool {
        token.kind == .word && token.text.uppercased() == keyword
    }

    private func isReserved(_ token: SQLToken) -> Bool {
        token.kind == .word && SQLVocabulary.reserved.contains(token.text.uppercased())
    }

    /// A word that can't be a bare alias: any keyword.
    private func isAnyKeyword(_ token: SQLToken) -> Bool {
        token.kind == .word && SQLVocabulary.keywords.contains(token.text.uppercased())
    }

    private func isPunctuation(_ token: SQLToken, _ text: String) -> Bool {
        token.kind == .punctuation && token.text == text
    }

    private func isOperator(_ token: SQLToken, _ text: String) -> Bool {
        token.kind == .operator && token.text == text
    }

    private mutating func consumeKeyword(_ keyword: String) -> SQLToken? {
        guard let token = current, isKeyword(token, keyword) else { return nil }
        return advance()
    }

    private mutating func consumePunctuation(_ text: String) -> Bool {
        guard let token = current, isPunctuation(token, text) else { return false }
        advance()
        return true
    }

    private mutating func expectKeyword(_ keyword: String, after token: SQLToken) throws(SQLError) -> SQLToken {
        guard let found = consumeKeyword(keyword) else { throw expected("\(keyword) after \(token.text.uppercased())") }
        return found
    }

    private mutating func expectPunctuation(_ text: String, closing open: SQLToken) throws(SQLError) -> SQLToken {
        guard let token = current, isPunctuation(token, text) else {
            let (line, column) = source.position(of: open.range.location)
            let place = "the ( on line \(line), column \(column)"
            if let token = current {
                throw source.error("Expected \(text) to close \(place), not \(describe(token)).", at: token.range)
            }
            throw source.error("Expected \(text) to close \(place).", after: previous)
        }
        return advance()
    }

    /// "Expected …, not …." at the current token, or "Expected …." just after the last token when the text has ended.
    private func expected(_ what: String) -> SQLError {
        if let current {
            return source.error("Expected \(what), not \(describe(current)).", at: current.range)
        }
        return source.error("Expected \(what).", after: previous)
    }

    /// " after =", naming the token before the current one.
    private var afterPrevious: String {
        previous.map { " after \(describe($0))" } ?? ""
    }

    /// A token as a message names it: keywords in capitals, text in quotes, a name as written.
    private func describe(_ token: SQLToken) -> String {
        switch token.kind {
        case .word: SQLVocabulary.keywords.contains(token.text.uppercased()) ? token.text.uppercased() : token.text
        case .string: "'\(token.text)'"
        case .punctuation where token.text == ",": "the comma"
        case .punctuation where token.text == ";": "the semicolon"
        case .quotedName: source.text(of: token.range)
        case .document: "a document"
        default: token.text
        }
    }

    // MARK: Helpers

    private static func comparison(_ text: String) -> SQLComparison? {
        switch text {
        case "=": .equal
        case "<>", "!=": .notEqual
        case "<": .less
        case "<=": .lessOrEqual
        case ">": .greater
        case ">=": .greaterOrEqual
        default: nil
        }
    }

    static func union(_ lhs: NSRange, _ rhs: NSRange) -> NSRange {
        let start = min(lhs.location, rhs.location)
        return NSRange(location: start, length: max(NSMaxRange(lhs), NSMaxRange(rhs)) - start)
    }

    /// A shell syntax error's fragment as a sentence: "string values need quotes" becomes "String values need quotes.".
    static func sentence(_ fragment: String) -> String {
        guard let first = fragment.first else { return fragment }
        return first.uppercased() + fragment.dropFirst() + (fragment.hasSuffix(".") ? "" : ".")
    }
}

// swiftlint:enable file_length type_body_length
