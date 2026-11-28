import Foundation

// swiftlint:disable file_length type_body_length

/// Writes SQL conditions as query documents and SQL expressions as aggregation expressions, at one point of a
/// translation: `access` says how fields are read there.
///
/// **NULL.** A missing field reads as NULL, as MongoDB's `{ field: null }` treats it, and conditions follow SQL's rules:
/// a comparison with NULL is never true, so `total <> 5` and `NOT total = 5` don't match a document without a total,
/// and `x NOT IN (…)` doesn't match a missing x. `IS NULL` matches a field that's null or missing; `IS NOT NULL` one
/// that's there and isn't null. In a query, `<>` is `$nin: [value, null]` and NOT LIKE adds `$ne: null`. In an
/// aggregation expression, where MongoDB orders null below every value, comparisons that could take a NULL for true are
/// guarded with `{ $gt: [value, null] }`, which is true for anything but null and missing. Writing NULL itself in a
/// comparison (`x = NULL`) is refused, since it's never true.
///
/// **Queries first.** A condition on a field and a value written out is a query operator; `$expr` is used only for what
/// a query can't say, such as two fields compared, or an expression. A query document written in braces is used as
/// written, with MongoDB's own rules. In an expression (CASE, or LIKE on a computed value), LIKE is `$regexMatch`,
/// which MongoDB refuses for a value that isn't text, where a query's regular expression just doesn't match it.
struct SQLExpressionWriter {
    enum Access {
        /// The collection's documents, a joined collection's under its prefix (nil for FROM's).
        case documents(prefixes: [String?])
        /// Inside a `$lookup`'s pipeline: the joined collection's documents at the top, and the other collections'
        /// fields in the `let` variables named here.
        case lookup(foreign: Int, variables: [SQLField: String])
        /// After a `$group`: its keys and aggregates.
        case grouped(SQLGroupedColumns)
    }

    let source: SQLSource
    let access: Access

    // MARK: Conditions as query documents

    /// The condition as a query filter.
    func filter(_ condition: SQLExpression) throws(SQLError) -> SQLFilter {
        try filterClauses(Self.normalized(condition))
    }

    private func filterClauses(_ condition: SQLExpression) throws(SQLError) -> SQLFilter {
        switch condition.kind {
        case .and:
            var filter = SQLFilter()
            for part in Self.conjuncts(condition) { filter = filter + (try filterClauses(part)) }
            return filter
        case .or:
            var branches: [SQLFilter] = []
            for part in Self.disjuncts(condition) { branches.append(try filterClauses(part)) }
            return SQLFilter([.or(branches)])
        case .not(let inner):
            guard case .document(let document) = inner.kind else { return SQLFilter([.expression(try self.condition(condition))]) }
            return SQLFilter([.field("$nor", .array([.document(document)]))])
        case .document(let document):
            return SQLFilter([.document(document)])
        case .comparison(let comparison, let lhs, let rhs):
            try refuseNull(lhs, rhs, comparison: comparison, at: condition.range)
            if case .document(let document) = rhs.kind {
                return SQLFilter([try documentComparison(comparison, lhs, document, at: condition.range)])
            }
            if case .document = lhs.kind {
                throw source.error("Put the query document after the column: name = { $regex: '^pug' }.", at: lhs.range)
            }
            if let key = queryKey(lhs), let value = rhs.literalValue {
                return SQLFilter([.field(key, Self.queryCondition(comparison, value))])
            }
            if let key = queryKey(rhs), let value = lhs.literalValue {
                return SQLFilter([.field(key, Self.queryCondition(comparison.swapped, value))])
            }
            return SQLFilter([.expression(try comparisonExpression(comparison, lhs, rhs))])
        case .isNull(let value, let negated):
            guard let key = queryKey(Self.nullSource(of: value)) else { return SQLFilter([.expression(try self.condition(condition))]) }
            return SQLFilter([.field(key, negated ? .document(["$ne": .null]) : .null)])
        case .inList(let value, let list, let negated):
            try refuseNull(in: list)
            guard let key = queryKey(value), let values = Self.literalValues(list) else {
                return SQLFilter([.expression(try self.condition(condition))])
            }
            return SQLFilter([.field(key, .document(negated ? ["$nin": .array(values + [.null])] : ["$in": .array(values)]))])
        case .between(let value, let low, let high, let negated):
            try refuseNull(value, low, comparison: .greaterOrEqual, at: condition.range)
            try refuseNull(value, high, comparison: .lessOrEqual, at: condition.range)
            guard let key = queryKey(value), let lowValue = low.literalValue, let highValue = high.literalValue else {
                return SQLFilter([.expression(try self.condition(condition))])
            }
            if negated {
                return SQLFilter([.or([SQLFilter([.field(key, .document(["$lt": lowValue]))]), SQLFilter([.field(key, .document(["$gt": highValue]))])])])
            }
            return SQLFilter([.field(key, .document(["$gte": lowValue, "$lte": highValue]))])
        case .like(let value, let patternExpression, let escape, let negated):
            let pattern = try likePattern(patternExpression, escape: escape)
            guard let key = queryKey(value) else { return SQLFilter([.expression(try self.condition(condition))]) }
            switch (pattern, negated) {
            case (.equal(let text), false): return SQLFilter([.field(key, .string(text))])
            case (.equal(let text), true): return SQLFilter([.field(key, .document(["$nin": .array([.string(text), .null])]))])
            case (.regex(let regex), false): return SQLFilter([.field(key, .regex(regex))])
            case (.regex(let regex), true): return SQLFilter([.field(key, .document(["$not": .regex(regex), "$ne": .null]))])
            }
        case .literal(let value):
            switch value {
            case .bool(true): return SQLFilter()
            case .bool(false), .null: return SQLFilter([.expression(value)])
            default: throw notACondition(condition)
            }
        default:
            // A boolean column on its own: `WHERE vip` is `vip = TRUE`.
            if let key = queryKey(condition) { return SQLFilter([.field(key, .bool(true))]) }
            return SQLFilter([.expression(try self.condition(condition))])
        }
    }

    /// `name = { $regex: … }`: the document as the field's condition, as written.
    private func documentComparison(_ comparison: SQLComparison, _ lhs: SQLExpression, _ document: BSONDocument,
                                    at range: NSRange) throws(SQLError) -> SQLFilter.Clause {
        guard let key = queryKey(lhs) else {
            throw source.error("A query document can only be compared with a column, like name = { $regex: '^pug' }.", at: range)
        }
        switch comparison {
        case .equal: return .field(key, .document(document))
        case .notEqual: return .field(key, .document([SQLFilter.isOperatorDocument(document) ? "$not" : "$ne": .document(document)]))
        default:
            throw source.error("Compare with a query document using = or <>, like name = { $regex: '^pug' }.", at: range)
        }
    }

    /// A field's query condition for a comparison with a value that isn't NULL.
    private static func queryCondition(_ comparison: SQLComparison, _ value: BSONValue) -> BSONValue {
        switch comparison {
        case .equal: value
        case .notEqual: .document(["$nin": .array([value, .null])])
        default: .document([comparison.mongoOperator: value])
        }
    }

    // MARK: Conditions as aggregation expressions

    /// The condition as an aggregation expression that's true exactly when SQL's condition is true.
    func condition(_ condition: SQLExpression) throws(SQLError) -> BSONValue {
        let condition = Self.normalized(condition)
        switch condition.kind {
        case .and:
            var parts: [BSONValue] = []
            for part in Self.conjuncts(condition) { parts += Self.parts(of: try self.condition(part)) }
            return .document(["$and": .array(parts)])
        case .or:
            var parts: [BSONValue] = []
            for part in Self.disjuncts(condition) { parts += Self.parts(of: try self.condition(part), joinedBy: "$or") }
            return .document(["$or": .array(parts)])
        case .comparison(let comparison, let lhs, let rhs):
            try refuseNull(lhs, rhs, comparison: comparison, at: condition.range)
            return try comparisonExpression(comparison, lhs, rhs)
        case .isNull(let value, let negated):
            return .document([negated ? "$gt" : "$lte": .array([try self.value(Self.nullSource(of: value)), .null])])
        case .inList(let value, let list, let negated):
            try refuseNull(in: list)
            let needle = try self.value(value)
            var values: [BSONValue] = []
            for element in list { values.append(try self.value(element)) }
            let test = BSONValue.document(["$in": .array([needle, .array(values)])])
            var guards: [BSONValue] = []
            let source = Self.nullSource(of: value)
            if canBeNull(source), negated || list.contains(where: canBeNull) { guards.append(Self.isNotNull(try self.value(source))) }
            if negated {
                for (element, written) in zip(list, values) where canBeNull(element) { guards.append(Self.isNotNull(written)) }
            }
            return Self.all([negated ? .document(["$not": .array([test])]) : test] + guards)
        case .between(let value, let low, let high, let negated):
            try refuseNull(value, low, comparison: .greaterOrEqual, at: condition.range)
            try refuseNull(value, high, comparison: .lessOrEqual, at: condition.range)
            if negated {
                return .document(["$or": .array([try comparisonExpression(.less, value, low), try comparisonExpression(.greater, value, high)])])
            }
            return Self.all(Self.parts(of: try comparisonExpression(.greaterOrEqual, value, low))
                            + Self.parts(of: try comparisonExpression(.lessOrEqual, value, high)))
        case .like(let value, let patternExpression, let escape, let negated):
            switch try likePattern(patternExpression, escape: escape) {
            case .equal(let text):
                return try comparisonExpression(negated ? .notEqual : .equal, value, SQLExpression(kind: .literal(.string(text)), range: patternExpression.range))
            case .regex(let regex):
                let input = try self.value(value)
                let match = BSONValue.document(["$regexMatch": .document(["input": input, "regex": .regex(regex)])])
                guard negated else { return match }
                let source = Self.nullSource(of: value)
                return Self.all([.document(["$not": .array([match])])] + (canBeNull(source) ? [Self.isNotNull(try self.value(source))] : []))
            }
        case .not(let inner):
            if case .document = inner.kind { throw documentInExpression(inner) }
            return .document(["$not": .array([try self.condition(inner)])])
        case .document:
            throw documentInExpression(condition)
        case .literal(let value):
            switch value {
            case .bool, .null: return value
            default: throw notACondition(condition)
            }
        default:
            return .document(["$eq": .array([try value(condition), .bool(true)])])
        }
    }

    /// A comparison of two values, guarded so that a NULL on a side that could make it true makes it false instead.
    private func comparisonExpression(_ comparison: SQLComparison, _ lhs: SQLExpression, _ rhs: SQLExpression) throws(SQLError) -> BSONValue {
        if case .document = lhs.kind { throw documentInExpression(lhs) }
        if case .document = rhs.kind { throw documentInExpression(rhs) }
        let left = try value(lhs)
        let right = try value(rhs)
        var guarded: [SQLExpression] = []
        switch comparison {
        case .equal:
            // Equal to a value that isn't NULL is never true for NULL; two NULLs are equal in MongoDB, but not in SQL.
            if canBeNull(lhs), canBeNull(rhs) { guarded.append(lhs) }
        case .notEqual:
            if canBeNull(lhs) { guarded.append(lhs) }
            if canBeNull(rhs) { guarded.append(rhs) }
        case .less, .lessOrEqual:
            // NULL sorts below every value, so it's less than anything.
            if canBeNull(lhs) { guarded.append(lhs) }
        case .greater, .greaterOrEqual:
            if canBeNull(rhs) { guarded.append(rhs) }
        }
        var parts: [BSONValue] = [.document([comparison.mongoOperator: .array([left, right])])]
        for side in guarded { parts.append(Self.isNotNull(try value(Self.nullSource(of: side)))) }
        return Self.all(parts)
    }

    /// What an expression is NULL exactly when: the argument of a function that's NULL only for a NULL argument
    /// (`UPPER(name)` is NULL when name is), so a guard can test it rather than the whole expression.
    static func nullSource(of expression: SQLExpression) -> SQLExpression {
        switch expression.kind {
        case .function(let call) where call.arguments.count >= 1 && !call.isAggregate:
            let single: Set<String> = ["UPPER", "LOWER", "LENGTH", "CHAR_LENGTH", "CHARACTER_LENGTH", "TRIM", "LTRIM", "RTRIM", "ABS",
                                       "CEIL", "CEILING", "FLOOR", "YEAR", "MONTH", "DAY", "HOUR", "MINUTE", "SECOND", "SUBSTRING",
                                       "SUBSTR", "ROUND"]
            guard single.contains(call.name), call.arguments.dropFirst().allSatisfy(\.isNonNullLiteral) else { return expression }
            return nullSource(of: call.arguments[0])
        case .cast(let inner, _), .negative(let inner):
            return nullSource(of: inner)
        default:
            return expression
        }
    }

    /// `{ $gt: [value, null] }`: true unless the value is null or missing.
    static func isNotNull(_ value: BSONValue) -> BSONValue {
        .document(["$gt": .array([value, .null])])
    }

    private static func all(_ parts: [BSONValue]) -> BSONValue {
        parts.count == 1 ? parts[0] : .document(["$and": .array(parts)])
    }

    /// The parts of an `$and` (or `$or`), or the expression alone.
    private static func parts(of expression: BSONValue, joinedBy name: String = "$and") -> [BSONValue] {
        if case .document(let document) = expression, document.count == 1, case .array(let parts)? = document[name] { return parts }
        return [expression]
    }

    /// Whether an expression could be NULL: anything but a value written out, or a count.
    private func canBeNull(_ expression: SQLExpression) -> Bool {
        if expression.isNonNullLiteral { return false }
        if case .function(let call) = expression.kind, call.name == "COUNT" { return false }
        return true
    }

    // MARK: Values

    /// The expression as an aggregation expression.
    func value(_ expression: SQLExpression) throws(SQLError) -> BSONValue {
        if case .grouped(let columns) = access, let grouped = columns.value(of: expression) { return grouped }
        switch expression.kind {
        case .column:
            throw source.error("\(source.text(of: expression.range)) wasn't matched to a collection.", at: expression.range)
        case .field(let field):
            return try fieldValue(field, at: expression.range)
        case .literal(let value):
            return Self.literal(value)
        case .document:
            throw documentInExpression(expression)
        case .negative(let inner):
            return .document(["$multiply": .array([.int32(-1), try value(inner)])])
        case .arithmetic(let operation, _, _):
            var operands: [BSONValue] = []
            for operand in Self.chain(expression, operation) { operands.append(try value(operand)) }
            return .document([operation.mongoOperator: .array(operands)])
        case .concatenation:
            var operands: [BSONValue] = []
            for operand in Self.concatenationChain(expression) { operands.append(try value(operand)) }
            return .document(["$concat": .array(operands)])
        case .comparison, .and, .or, .not, .isNull, .inList, .between, .like:
            return try condition(expression)
        case .function(let call):
            return try function(call, at: expression.range)
        case .caseWhen(let caseWhen):
            return try caseValue(caseWhen)
        case .cast(let inner, let type):
            return .document(["$convert": .document(["input": try value(inner), "to": .string(type)])])
        }
    }

    /// A value written out, as an expression: `$literal` keeps text starting with `$` from reading as a field.
    static func literal(_ value: BSONValue) -> BSONValue {
        if case .string(let text) = value, text.hasPrefix("$") { return .document(["$literal": value]) }
        return value
    }

    /// A field's value: `"$address.city"`, or for paths an aggregation path can't say, `$getField` and `$arrayElemAt`
    /// (a name with a dot or a leading `$`, and an array position).
    func fieldValue(_ field: SQLField, at range: NSRange) throws(SQLError) -> BSONValue {
        let prefix: String?
        switch access {
        case .documents(let prefixes):
            prefix = prefixes[field.source]
        case .lookup(let foreign, let variables):
            if field.source != foreign {
                guard let name = variables[field] else {
                    throw source.error("\(source.text(of: range)) can't be read here.", at: range)
                }
                return .string("$$" + name)
            }
            prefix = nil
        case .grouped(let columns):
            throw source.error(columns.ungroupedMessage(source.text(of: range)), at: range)
        }
        var plain: [String] = prefix.map { [$0] } ?? []
        var rest = field.path[...]
        while let part = rest.first, case .field(let name) = part, SQLField.isPlainName(name) {
            plain.append(name)
            rest = rest.dropFirst()
        }
        var current: BSONValue? = plain.isEmpty ? nil : .string("$" + plain.joined(separator: "."))
        for part in rest {
            switch part {
            case .index(let index):
                current = .document(["$arrayElemAt": .array([current ?? .string("$$CURRENT"), .integer(index)])])
            case .field(let name):
                let fieldName = Self.literal(.string(name))
                if let input = current {
                    current = .document(["$getField": .document(["field": fieldName, "input": input])])
                } else {
                    current = .document(["$getField": fieldName])
                }
            }
        }
        return current ?? .string("$$CURRENT")
    }

    /// The query key for a field (or a group's key or aggregate), when a query can name it.
    func queryKey(_ expression: SQLExpression) -> String? {
        switch access {
        case .documents(let prefixes):
            guard case .field(let field) = expression.kind, field.isQueryPath else { return nil }
            return (prefixes[field.source].map { $0 + "." } ?? "") + field.dotted
        case .lookup(let foreign, _):
            guard case .field(let field) = expression.kind, field.source == foreign, field.isQueryPath else { return nil }
            return field.dotted
        case .grouped(let columns):
            return columns.queryKey(of: expression)
        }
    }

    // MARK: Functions

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func function(_ call: SQLFunctionCall, at range: NSRange) throws(SQLError) -> BSONValue {
        if call.isAggregate {
            throw source.error("\(call.name)(…) can only be in the select list, HAVING or ORDER BY.", at: range)
        }
        var arguments: [BSONValue] = []
        for argument in call.arguments { arguments.append(try value(argument)) }
        func first() -> BSONValue { arguments[0] }
        switch call.name {
        case "CONCAT":
            return .document(["$concat": .array(arguments)])
        case "UPPER", "LOWER":
            return try nullable(call.arguments[0], first(), .document([call.name == "UPPER" ? "$toUpper" : "$toLower": first()]))
        case "SUBSTRING", "SUBSTR":
            return try substring(call, arguments)
        case "LENGTH", "CHAR_LENGTH", "CHARACTER_LENGTH":
            return try nullable(call.arguments[0], first(), .document(["$strLenCP": first()]))
        case "TRIM", "LTRIM", "RTRIM":
            let name = call.name == "TRIM" ? "$trim" : call.name == "LTRIM" ? "$ltrim" : "$rtrim"
            return .document([name: .document(["input": first(), "chars": .string(" ")])])
        case "ABS": return .document(["$abs": first()])
        case "CEIL", "CEILING": return .document(["$ceil": first()])
        case "FLOOR": return .document(["$floor": first()])
        case "ROUND":
            if let places = call.arguments.dropFirst().first, places.literalValue?.exactInteger == nil, places.isNonNullLiteral {
                throw source.error("ROUND's places must be a whole number, like ROUND(price, 2).", at: places.range)
            }
            return .document(["$round": .array([first(), arguments.count > 1 ? arguments[1] : .int32(0)])])
        case "COALESCE", "IFNULL":
            return .document(["$ifNull": .array(arguments)])
        case "NULLIF":
            return .document(["$cond": .array([.document(["$eq": .array([arguments[0], arguments[1]])]), .null, arguments[0]])])
        case "YEAR": return .document(["$year": first()])
        case "MONTH": return .document(["$month": first()])
        case "DAY": return .document(["$dayOfMonth": first()])
        case "HOUR": return .document(["$hour": first()])
        case "MINUTE": return .document(["$minute": first()])
        case "SECOND": return .document(["$second": first()])
        case "NOW": return .string("$$NOW")
        default:
            throw source.error("Unknown function \(call.name).", at: call.nameRange)
        }
    }

    /// SUBSTRING counts from 1, `$substrCP` from 0; without a length, it takes the rest of the text.
    private func substring(_ call: SQLFunctionCall, _ arguments: [BSONValue]) throws(SQLError) -> BSONValue {
        let text = arguments[0]
        let start: BSONValue
        if let position = call.arguments[1].literalValue?.exactInteger, call.arguments[1].literalValue?.type != .double {
            guard position >= 1 else {
                throw source.error("SUBSTRING counts from 1: the first character is at 1.", at: call.arguments[1].range)
            }
            start = .integer(position - 1)
        } else {
            start = .document(["$subtract": .array([arguments[1], .int32(1)])])
        }
        var length = BSONValue.document(["$strLenCP": text])
        if arguments.count > 2 {
            if let count = call.arguments[2].literalValue?.exactInteger, count < 0 {
                throw source.error("SUBSTRING's length can't be negative.", at: call.arguments[2].range)
            }
            length = arguments[2]
        }
        return try nullable(call.arguments[0], text, .document(["$substrCP": .array([text, start, length])]))
    }

    /// The result, or NULL when the argument is: for operators that make NULL something else (`$toUpper` gives "",
    /// `$strLenCP` fails).
    private func nullable(_ argument: SQLExpression, _ argumentValue: BSONValue, _ result: BSONValue) throws(SQLError) -> BSONValue {
        let source = Self.nullSource(of: argument)
        guard canBeNull(source) else { return result }
        let tested = source == argument ? argumentValue : try value(source)
        return .document(["$cond": .array([Self.isNotNull(tested), result, .null])])
    }

    /// CASE: `$cond` for one WHEN, `$switch` for several; no ELSE gives NULL.
    private func caseValue(_ caseWhen: SQLCase) throws(SQLError) -> BSONValue {
        let otherwise = try caseWhen.otherwise.map { expression throws(SQLError) in try value(expression) } ?? .null
        if caseWhen.branches.count == 1, let branch = caseWhen.branches.first {
            return .document(["$cond": .document(["if": try condition(branch.condition), "then": try value(branch.result), "else": otherwise])])
        }
        var branches: [BSONValue] = []
        for branch in caseWhen.branches {
            branches.append(.document(["case": try condition(branch.condition), "then": try value(branch.result)]))
        }
        return .document(["$switch": .document(["branches": .array(branches), "default": otherwise])])
    }

    // MARK: LIKE

    private func likePattern(_ pattern: SQLExpression, escape: SQLExpression?) throws(SQLError) -> SQLLikePattern {
        guard case .string(let text)? = pattern.literalValue else {
            throw source.error("LIKE needs its pattern written as text, like name LIKE 'pug%'.", at: pattern.range)
        }
        guard let escape else { return SQLLikePattern(text) }
        guard case .string(let escapeText)? = escape.literalValue, escapeText.count == 1, let character = escapeText.first else {
            throw source.error("ESCAPE needs one character, like ESCAPE '!'.", at: escape.range)
        }
        return SQLLikePattern(text, escape: character)
    }

    // MARK: Errors

    /// `x = NULL` is never true: say what to write instead.
    private func refuseNull(_ lhs: SQLExpression, _ rhs: SQLExpression, comparison: SQLComparison, at range: NSRange) throws(SQLError) {
        let null = [lhs, rhs].first { $0.literalValue == .null }
        guard let null else { return }
        let other = null.range.location == lhs.range.location ? rhs : lhs
        let text = source.text(of: other.range)
        switch comparison {
        case .equal: throw source.error("Comparing with NULL is never true: write \(text) IS NULL.", at: range)
        case .notEqual: throw source.error("Comparing with NULL is never true: write \(text) IS NOT NULL.", at: range)
        default: throw source.error("Comparing with NULL is never true: use IS NULL or IS NOT NULL.", at: range)
        }
    }

    private func refuseNull(in list: [SQLExpression]) throws(SQLError) {
        if let null = list.first(where: { $0.literalValue == .null }) {
            throw source.error("NULL in a list never matches: use IS NULL for missing values.", at: null.range)
        }
    }

    private func documentInExpression(_ expression: SQLExpression) -> SQLError {
        source.error("A query document can only be a condition on its own or compared with a column, in WHERE, ON or HAVING.",
                     at: expression.range)
    }

    private func notACondition(_ expression: SQLExpression) -> SQLError {
        source.error("Expected a condition, like status = 'A', not \(source.text(of: expression.range)).", at: expression.range)
    }

    // MARK: Shapes

    /// The condition with NOT taken down to its comparisons, by SQL's rules: `NOT (a = 1 AND b > 2)` is
    /// `a <> 1 OR b <= 2`, NOT of IN, BETWEEN, LIKE and IS NULL is their NOT form, and NOT of a column alone is
    /// `= FALSE`. What's left of NOT is NOT of a query document.
    static func normalized(_ condition: SQLExpression, negated: Bool = false) -> SQLExpression {
        var result = condition
        switch condition.kind {
        case .not(let inner):
            return normalized(inner, negated: !negated)
        case .and(let lhs, let rhs):
            result.kind = negated ? .or(normalized(lhs, negated: true), normalized(rhs, negated: true))
                : .and(normalized(lhs), normalized(rhs))
        case .or(let lhs, let rhs):
            result.kind = negated ? .and(normalized(lhs, negated: true), normalized(rhs, negated: true))
                : .or(normalized(lhs), normalized(rhs))
        case .comparison(let comparison, let lhs, let rhs):
            if negated { result.kind = .comparison(comparison.inverted, lhs, rhs) }
        case .isNull(let value, let wasNegated):
            result.kind = .isNull(value, negated: wasNegated != negated)
        case .inList(let value, let list, let wasNegated):
            result.kind = .inList(value, list, negated: wasNegated != negated)
        case .between(let value, let low, let high, let wasNegated):
            result.kind = .between(value, low: low, high: high, negated: wasNegated != negated)
        case .like(let value, let pattern, let escape, let wasNegated):
            result.kind = .like(value, pattern: pattern, escape: escape, negated: wasNegated != negated)
        case .literal(.bool(let flag)):
            if negated { result.kind = .literal(.bool(!flag)) }
        case .literal, .document:
            if negated, case .document = condition.kind { result.kind = .not(condition) }
        default:
            if negated { result.kind = .comparison(.equal, condition, SQLExpression(kind: .literal(.bool(false)), range: condition.range)) }
        }
        return result
    }

    /// The conditions an AND joins, flattened.
    static func conjuncts(_ condition: SQLExpression) -> [SQLExpression] {
        if case .and(let lhs, let rhs) = condition.kind { return conjuncts(lhs) + conjuncts(rhs) }
        return [condition]
    }

    static func disjuncts(_ condition: SQLExpression) -> [SQLExpression] {
        if case .or(let lhs, let rhs) = condition.kind { return disjuncts(lhs) + disjuncts(rhs) }
        return [condition]
    }

    /// `a + b + c` as one `$add` of three.
    private static func chain(_ expression: SQLExpression, _ operation: SQLArithmetic) -> [SQLExpression] {
        guard case .arithmetic(let found, let lhs, let rhs) = expression.kind, found == operation else { return [expression] }
        guard operation == .add || operation == .multiply else { return [lhs, rhs] }
        return chain(lhs, operation) + [rhs]
    }

    private static func concatenationChain(_ expression: SQLExpression) -> [SQLExpression] {
        guard case .concatenation(let lhs, let rhs) = expression.kind else { return [expression] }
        return concatenationChain(lhs) + [rhs]
    }

    /// The values of a list written out, or nil when anything in it isn't.
    private static func literalValues(_ list: [SQLExpression]) -> [BSONValue]? {
        var values: [BSONValue] = []
        for element in list {
            guard let value = element.literalValue else { return nil }
            values.append(value)
        }
        return values
    }
}

/// What a grouping makes: its keys and aggregates, by where they are in the grouped documents.
struct SQLGroupedColumns {
    struct Aggregate {
        var call: SQLFunctionCall
        /// The accumulator's field.
        var field: String
        /// Its value after the group: `"$count"`, or `{ $size: "$names" }` for COUNT(DISTINCT).
        var value: BSONValue
    }

    /// Each key and its path in the grouped documents: `_id`, or `_id.status` when there are several.
    var keys: [(expression: SQLExpression, path: String)]
    var aggregates: [Aggregate]
    /// What a column that's neither a key nor in an aggregate is told, given its text.
    var ungroupedMessage: (String) -> String

    func value(of expression: SQLExpression) -> BSONValue? {
        if let key = keys.first(where: { $0.expression == expression }) { return .string("$" + key.path) }
        if case .function(let call) = expression.kind, call.isAggregate,
           let aggregate = aggregates.first(where: { $0.call == call }) {
            return aggregate.value
        }
        return nil
    }

    func queryKey(of expression: SQLExpression) -> String? {
        if let key = keys.first(where: { $0.expression == expression }) { return key.path }
        if case .function(let call) = expression.kind, let aggregate = aggregates.first(where: { $0.call == call }),
           aggregate.value == .string("$" + aggregate.field) {
            return aggregate.field
        }
        return nil
    }
}

// swiftlint:enable file_length type_body_length
