import Foundation

/// An aggregation expression, parsed once and evaluated per document: field paths (`"$a.b"`), the `$$ROOT`,
/// `$$CURRENT`, `$$REMOVE` and `$$NOW` variables and those a `$lookup`'s `let` defines, literals, object and array
/// expressions, and these operators:
///
/// - arithmetic: `$add` (numbers and a date), `$subtract`, `$multiply`, `$divide`, `$mod`, `$abs`, `$ceil`, `$floor`,
///   `$round`, `$trunc`, `$sqrt`, `$pow`, `$exp`, `$ln`, `$log10`
/// - strings: `$concat`, `$toUpper`, `$toLower`, `$substr`, `$substrBytes`, `$substrCP`, `$strLenBytes`,
///   `$strLenCP`, `$split`, `$trim`, `$ltrim`, `$rtrim`, `$strcasecmp`, `$regexMatch`
/// - arrays: `$size`, `$arrayElemAt`, `$first`, `$last`, `$concatArrays`, `$in`, `$isArray`, `$slice`,
///   `$reverseArray`, `$objectToArray`, `$arrayToObject`
/// - comparison and logic: `$eq`, `$ne`, `$gt`, `$gte`, `$lt`, `$lte`, `$cmp`, `$and`, `$or`, `$not`
/// - conditions: `$cond`, `$ifNull`, `$switch`, `$literal`
/// - types: `$type`, `$isNumber`, `$toString`, `$toInt`, `$toLong`, `$toDouble`, `$toDecimal`, `$toBool`,
///   `$toObjectId`, `$toDate`, and `$convert` to those types (with `onError` and `onNull`)
/// - fields: `$getField`, for a name a path can't hold (a dot, a leading `$`)
/// - dates (UTC, a fixed offset or a time zone name): `$year`, `$month`, `$dayOfMonth`, `$hour`, `$minute`,
///   `$second`, `$millisecond`, `$dayOfWeek`, `$dayOfYear`, `$dateToString`
/// - over an array or several values: `$sum`, `$avg`, `$min`, `$max`; and `$mergeObjects`
///
/// Other MongoDB operators fail to parse with the server's "can't run" error.
indirect enum AggregationExpression: Sendable {
    case constant(BSONValue)
    case fieldPath([String])
    case variable(String, [String])
    case object([ExpressionField])
    case array([AggregationExpression])
    case call(String, [AggregationExpression])
    case cond(AggregationExpression, AggregationExpression, AggregationExpression)
    case switchCases([SwitchBranch], AggregationExpression?)
    case dateToString(date: AggregationExpression, format: String?, timezone: AggregationExpression?, onNull: AggregationExpression?)
    case datePart(String, date: AggregationExpression, timezone: AggregationExpression?)
    case trim(String, input: AggregationExpression, chars: AggregationExpression?)
    case regexMatch(input: AggregationExpression, regex: AggregationExpression, options: AggregationExpression?)
    case convert(input: AggregationExpression, to: AggregationExpression, onError: AggregationExpression?, onNull: AggregationExpression?)
    case getField(AggregationExpression, input: AggregationExpression?)
}

struct ExpressionField: Sendable {
    var name: String
    var expression: AggregationExpression
}

struct SwitchBranch: Sendable {
    var condition: AggregationExpression
    var result: AggregationExpression
}

/// What an expression is evaluated against.
struct ExpressionScope {
    var root: BSONDocument
    var current: BSONDocument
    var now: BSONDate
    /// The `$$name` variables bound where it's evaluated: a `$lookup`'s `let`.
    var variables: [String: BSONValue]

    init(_ document: BSONDocument, now: BSONDate) {
        root = document
        current = document
        self.now = now
        variables = AggregationVariables.bound
    }
}

/// The variables a `$lookup`'s `let` defines for its pipeline: their names while the pipeline is parsed, their values
/// while it runs for each document, and the pipeline's `$$NOW` for `$expr` in a `$match`. Task-local, so the stages,
/// filters and expressions inside it take no extra arguments.
enum AggregationVariables {
    @TaskLocal static var defined: Set<String> = []
    @TaskLocal static var bound: [String: BSONValue] = [:]
    @TaskLocal static var now: BSONDate?

    /// `body`'s result with `defined` holding `names` too.
    static func defining<Result>(_ names: [String], _ body: () throws(ServerError) -> Result) throws(ServerError) -> Result {
        let outcome = $defined.withValue(defined.union(names)) { Swift.Result { () throws(ServerError) in try body() } }
        return try outcome.get()
    }

    /// `body`'s result with the variables bound and `$$NOW` set.
    static func binding<Result>(_ variables: [String: BSONValue], now: BSONDate,
                                _ body: () throws(ServerError) -> Result) throws(ServerError) -> Result {
        let outcome = $bound.withValue(variables) {
            $now.withValue(now) { Swift.Result { () throws(ServerError) in try body() } }
        }
        return try outcome.get()
    }
}

// MARK: - Parsing

extension AggregationExpression {
    /// The operators, with how many arguments each takes.
    private static let arities: [String: ClosedRange<Int>] = [
        "$add": 0...Int.max, "$subtract": 2...2, "$multiply": 0...Int.max, "$divide": 2...2, "$mod": 2...2,
        "$abs": 1...1, "$ceil": 1...1, "$floor": 1...1, "$round": 1...2, "$trunc": 1...2, "$sqrt": 1...1, "$pow": 2...2,
        "$exp": 1...1, "$ln": 1...1, "$log10": 1...1,
        "$concat": 0...Int.max, "$toUpper": 1...1, "$toLower": 1...1, "$substr": 3...3, "$substrBytes": 3...3,
        "$substrCP": 3...3, "$strLenBytes": 1...1, "$strLenCP": 1...1, "$split": 2...2, "$strcasecmp": 2...2,
        "$size": 1...1, "$arrayElemAt": 2...2, "$first": 1...1, "$last": 1...1, "$concatArrays": 0...Int.max, "$in": 2...2,
        "$isArray": 1...1, "$slice": 2...3, "$reverseArray": 1...1, "$objectToArray": 1...1, "$arrayToObject": 1...1,
        "$eq": 2...2, "$ne": 2...2, "$gt": 2...2, "$gte": 2...2, "$lt": 2...2, "$lte": 2...2, "$cmp": 2...2,
        "$and": 0...Int.max, "$or": 0...Int.max, "$not": 1...1, "$ifNull": 2...Int.max,
        "$type": 1...1, "$isNumber": 1...1, "$toString": 1...1, "$toInt": 1...1, "$toLong": 1...1, "$toDouble": 1...1,
        "$toDecimal": 1...1, "$toBool": 1...1, "$toObjectId": 1...1, "$toDate": 1...1,
        "$sum": 0...Int.max, "$avg": 0...Int.max, "$min": 0...Int.max, "$max": 0...Int.max, "$mergeObjects": 0...Int.max,
    ]

    private static let dateParts: Set<String> = [
        "$year", "$month", "$dayOfMonth", "$hour", "$minute", "$second", "$millisecond", "$dayOfWeek", "$dayOfYear",
    ]

    /// MongoDB operators the sample server doesn't evaluate.
    private static let unsupported: Set<String> = [
        "$map", "$filter", "$reduce", "$let", "$function", "$accumulator", "$dateFromString", "$dateFromParts",
        "$dateToParts", "$dateAdd", "$dateSubtract", "$dateDiff", "$dateTrunc", "$setField", "$unsetField",
        "$regexFind", "$regexFindAll", "$replaceOne", "$replaceAll", "$zip", "$setUnion", "$setIntersection",
        "$setDifference", "$setEquals", "$setIsSubset", "$anyElementTrue", "$allElementsTrue", "$range", "$indexOfArray",
        "$indexOfBytes", "$indexOfCP", "$meta", "$rand", "$sampleRate", "$binarySize", "$bsonSize", "$toHashedIndexKey",
        "$tsIncrement", "$tsSecond", "$isoWeek", "$isoWeekYear", "$isoDayOfWeek", "$week", "$stdDevPop", "$stdDevSamp",
        "$median", "$percentile", "$firstN", "$lastN", "$maxN", "$minN", "$sortArray", "$top", "$bottom", "$topN",
        "$bottomN", "$acos", "$asin", "$atan", "$atan2", "$acosh", "$asinh", "$atanh", "$cos", "$cosh", "$sin", "$sinh",
        "$tan", "$tanh", "$degreesToRadians", "$radiansToDegrees", "$log", "$bitAnd", "$bitOr", "$bitXor", "$bitNot",
        "$createObjectId", "$encStrStartsWith",
    ]

    /// Parses an expression. `stage` names where it appears ("$project", "$group", …) for error messages; `$expr`'s is
    /// empty, as MongoDB names no stage there.
    static func parse(_ value: BSONValue, in stage: String) throws(ServerError) -> AggregationExpression {
        switch value {
        case .string(let string):
            return try parseString(string, in: stage)
        case .document(let document):
            guard let first = document.keys.first else { return .constant(.document([:])) }
            if first.hasPrefix("$") {
                guard document.count == 1 else {
                    throw .location(15983, "an expression specification must contain exactly one field, the name of the expression. Found \(document.count) fields in \(ServerText.compactDocument(document))")
                }
                return try parseOperator(first, document.elements[0].value, in: stage)
            }
            var fields: [ExpressionField] = []
            for element in document {
                if element.key.contains(".") {
                    throw .location(40181, caused(stage, "FieldPath field names may not contain '.'."))
                }
                fields.append(ExpressionField(name: element.key, expression: try parse(element.value, in: stage)))
            }
            return .object(fields)
        case .array(let elements):
            return .array(try elements.map { element throws(ServerError) in try parse(element, in: stage) })
        default:
            return .constant(value)
        }
    }

    private static func parseString(_ string: String, in stage: String) throws(ServerError) -> AggregationExpression {
        if string.hasPrefix("$$") {
            let parts = DocumentPath.components(String(string.dropFirst(2)))
            let name = parts[0]
            guard ["ROOT", "CURRENT", "REMOVE", "NOW"].contains(name) || AggregationVariables.defined.contains(name) else {
                throw .location(17276, caused(stage, "Use of undefined variable: \(name)"))
            }
            return .variable(name, Array(parts.dropFirst()))
        }
        if string.hasPrefix("$") {
            let path = DocumentPath.components(String(string.dropFirst()))
            guard !path.contains(where: \.isEmpty) else {
                throw .location(15998, caused(stage, "FieldPath field names may not be empty strings."))
            }
            return .fieldPath(path)
        }
        return .constant(.string(string))
    }

    private static func arguments(_ operand: BSONValue, in stage: String) throws(ServerError) -> [AggregationExpression] {
        if case .array(let elements) = operand {
            return try elements.map { element throws(ServerError) in try parse(element, in: stage) }
        }
        return [try parse(operand, in: stage)]
    }

    private static func parseOperator(_ name: String, _ operand: BSONValue, in stage: String) throws(ServerError) -> AggregationExpression {
        switch name {
        case "$literal":
            return .constant(operand)
        case "$cond":
            if case .document(let spec) = operand {
                for key in spec.keys where !["if", "then", "else"].contains(key) {
                    throw .location(17083, "Unrecognized parameter to $cond: \(key)")
                }
                guard let condition = spec["if"] else { throw .location(17080, "Missing 'if' parameter to $cond") }
                guard let then = spec["then"] else { throw .location(17081, "Missing 'then' parameter to $cond") }
                guard let otherwise = spec["else"] else { throw .location(17082, "Missing 'else' parameter to $cond") }
                return .cond(try parse(condition, in: stage), try parse(then, in: stage), try parse(otherwise, in: stage))
            }
            let parts = try arguments(operand, in: stage)
            guard parts.count == 3 else {
                throw .location(16020, "Expression $cond takes exactly 3 arguments. \(parts.count) were passed in.")
            }
            return .cond(parts[0], parts[1], parts[2])
        case "$switch":
            guard case .document(let spec) = operand else { throw .location(40060, "$switch requires an object as an argument, found: \(ServerText.typeName(operand))") }
            guard case .array(let branchValues)? = spec["branches"] else { throw .location(40061, "$switch expected an array for 'branches'") }
            var branches: [SwitchBranch] = []
            for branchValue in branchValues {
                guard case .document(let branch) = branchValue else { throw .location(40062, "$switch expected each branch to be an object") }
                guard let condition = branch["case"] else { throw .location(40064, "$switch requires each branch have a 'case' expression") }
                guard let result = branch["then"] else { throw .location(40065, "$switch requires each branch have a 'then' expression.") }
                branches.append(SwitchBranch(condition: try parse(condition, in: stage), result: try parse(result, in: stage)))
            }
            guard !branches.isEmpty else { throw .location(40068, "$switch requires at least one branch.") }
            return .switchCases(branches, try spec["default"].map { value throws(ServerError) in try parse(value, in: stage) })
        case "$dateToString":
            guard case .document(let spec) = operand, let date = spec["date"] else {
                throw .location(18628, "Missing 'date' parameter to $dateToString")
            }
            var format: String?
            if let formatValue = spec["format"] {
                guard case .string(let text) = formatValue else { throw .location(18533, "$dateToString requires that 'format' be a string, found: \(ServerText.typeName(formatValue))") }
                format = text
            }
            return .dateToString(
                date: try parse(date, in: stage),
                format: format,
                timezone: try spec["timezone"].map { value throws(ServerError) in try parse(value, in: stage) },
                onNull: try spec["onNull"].map { value throws(ServerError) in try parse(value, in: stage) }
            )
        case "$trim", "$ltrim", "$rtrim":
            guard case .document(let spec) = operand, let input = spec["input"] else {
                throw .location(50696, "\(name) requires an 'input' field")
            }
            return .trim(name, input: try parse(input, in: stage), chars: try spec["chars"].map { value throws(ServerError) in try parse(value, in: stage) })
        case "$convert":
            guard case .document(let spec) = operand else {
                throw .failedToParse("$convert expects an object of named arguments but found: \(ServerText.typeName(operand))")
            }
            for key in spec.keys where !["input", "to", "onError", "onNull"].contains(key) {
                throw .failedToParse("$convert found an unknown argument: \(key)")
            }
            guard let input = spec["input"] else { throw .failedToParse("Missing 'input' parameter to $convert") }
            guard let to = spec["to"] else { throw .failedToParse("Missing 'to' parameter to $convert") }
            return .convert(input: try parse(input, in: stage), to: try parse(to, in: stage),
                            onError: try spec["onError"].map { value throws(ServerError) in try parse(value, in: stage) },
                            onNull: try spec["onNull"].map { value throws(ServerError) in try parse(value, in: stage) })
        case "$getField":
            // `{ $getField: name }`, or `{ $getField: { field: name, input: document } }`; the name may be an expression.
            var field = operand
            var input: AggregationExpression?
            if case .document(let spec) = operand, spec.keys.first?.hasPrefix("$") != true {
                guard let named = spec["field"] else { throw .location(3041702, "$getField requires 'field' to be specified") }
                field = named
                input = try spec["input"].map { value throws(ServerError) in try parse(value, in: stage) }
            }
            return .getField(try parse(field, in: stage), input: input)
        case "$regexMatch":
            guard case .document(let spec) = operand, let input = spec["input"], let regex = spec["regex"] else {
                throw .location(51105, "$regexMatch requires 'input' and 'regex' parameters")
            }
            return .regexMatch(input: try parse(input, in: stage), regex: try parse(regex, in: stage),
                               options: try spec["options"].map { value throws(ServerError) in try parse(value, in: stage) })
        default:
            break
        }
        if dateParts.contains(name) {
            if case .document(let spec) = operand, let date = spec["date"] {
                return .datePart(name, date: try parse(date, in: stage),
                                 timezone: try spec["timezone"].map { value throws(ServerError) in try parse(value, in: stage) })
            }
            let parts = try arguments(operand, in: stage)
            guard parts.count == 1 else { throw .location(16020, "Expression \(name) takes exactly 1 arguments. \(parts.count) were passed in.") }
            return .datePart(name, date: parts[0], timezone: nil)
        }
        guard let arity = arities[name] else {
            if unsupported.contains(name) { throw .unsupported(name) }
            if stage == "$project" { throw .location(31325, "Invalid $project :: caused by :: Unknown expression \(name)") }
            throw .invalidPipelineOperator(caused(stage, "Unrecognized expression '\(name)'"))
        }
        let parts = try arguments(operand, in: stage)
        guard arity.contains(parts.count) else {
            let expected = arity.lowerBound == arity.upperBound ? "exactly \(arity.lowerBound)" : "at least \(arity.lowerBound), and at most \(arity.upperBound)"
            throw .location(16020, "Expression \(name) takes \(expected) arguments. \(parts.count) were passed in.")
        }
        return .call(name, parts)
    }
}

// MARK: - Evaluating

extension AggregationExpression {
    /// The expression's value for one document; nil means missing (a field that isn't there, or `$$REMOVE`).
    func evaluate(_ scope: ExpressionScope) throws(ServerError) -> BSONValue? {
        switch self {
        case .constant(let value):
            return value
        case .fieldPath(let path):
            return DocumentPath.aggregationValue(path[...], in: scope.current)
        case .variable(let name, let path):
            let base: BSONValue
            switch name {
            case "ROOT": base = .document(scope.root)
            case "CURRENT": base = .document(scope.current)
            case "NOW": base = .date(scope.now)
            case "REMOVE": return nil
            default:
                guard let bound = scope.variables[name] else { return nil }
                base = bound
            }
            guard !path.isEmpty else { return base }
            guard case .document(let document) = base else { return nil }
            return DocumentPath.aggregationValue(path[...], in: document)
        case .object(let fields):
            var document = BSONDocument()
            for field in fields {
                if let value = try field.expression.evaluate(scope) { document.append(field.name, value) }
            }
            return .document(document)
        case .array(let elements):
            return .array(try elements.map { element throws(ServerError) in try element.evaluate(scope) ?? .null })
        case .cond(let condition, let then, let otherwise):
            return try condition.evaluate(scope).isTruthyExpressionValue ? then.evaluate(scope) : otherwise.evaluate(scope)
        case .switchCases(let branches, let fallback):
            for branch in branches where try branch.condition.evaluate(scope).isTruthyExpressionValue {
                return try branch.result.evaluate(scope)
            }
            guard let fallback else {
                throw .location(40066, "$switch could not find a matching branch for an input, and no default was specified.")
            }
            return try fallback.evaluate(scope)
        case .dateToString(let date, let format, let timezone, let onNull):
            let value = try date.evaluate(scope)
            if value == nil || value == .null {
                return try onNull?.evaluate(scope) ?? .null
            }
            let parts = try DateParts(try Self.dateValue(value, name: "$dateToString"), offset: try Self.offset(timezone, at: value, scope))
            return .string(try parts.formatted(format ?? "%Y-%m-%dT%H:%M:%S.%LZ"))
        case .datePart(let name, let date, let timezone):
            let value = try date.evaluate(scope)
            if value == nil || value == .null { return .null }
            let parts = try DateParts(try Self.dateValue(value, name: name), offset: try Self.offset(timezone, at: value, scope))
            return .int32(Int32(parts.component(name)))
        case .trim(let name, let input, let chars):
            return try Self.trim(name, try input.evaluate(scope), try chars?.evaluate(scope))
        case .regexMatch(let input, let regex, let options):
            return try Self.regexMatch(try input.evaluate(scope), try regex.evaluate(scope), try options?.evaluate(scope))
        case .convert(let input, let to, let onError, let onNull):
            let value = try input.evaluate(scope)
            if value == nil || value == .null || value == .undefined { return try onNull?.evaluate(scope) ?? .null }
            let target = try Self.conversion(try to.evaluate(scope))
            do {
                return try Self.convert(value, name: target)
            } catch {
                guard let onError else { throw error }
                return try onError.evaluate(scope)
            }
        case .getField(let field, let input):
            let name = try field.evaluate(scope)
            guard case .string(let text)? = name else {
                throw .location(3041704, "$getField requires 'field' to evaluate to type String, but got \(ServerText.typeName(name))")
            }
            let source = try input.map { expression throws(ServerError) in try expression.evaluate(scope) } ?? .document(scope.current)
            // A missing input, or one that isn't a document, gives a missing value; null gives null.
            switch source {
            case .document(let document)?: return document[text]
            case .null?, .undefined?: return .null
            default: return nil
            }
        case .call(let name, let arguments):
            return try Self.call(name, arguments, scope)
        }
    }

    private static func call(_ name: String, _ arguments: [AggregationExpression], _ scope: ExpressionScope) throws(ServerError) -> BSONValue? {
        // Operators that don't evaluate every argument.
        switch name {
        case "$and":
            for argument in arguments where try !argument.evaluate(scope).isTruthyExpressionValue { return .bool(false) }
            return .bool(true)
        case "$or":
            for argument in arguments where try argument.evaluate(scope).isTruthyExpressionValue { return .bool(true) }
            return .bool(false)
        case "$ifNull":
            for argument in arguments.dropLast() {
                if let value = try argument.evaluate(scope), value != .null, value != .undefined { return value }
            }
            return try arguments[arguments.count - 1].evaluate(scope)
        default:
            break
        }
        let values = try arguments.map { argument throws(ServerError) in try argument.evaluate(scope) }
        switch name {
        case "$add": return try add(values)
        case "$subtract": return try subtract(values[0], values[1])
        case "$multiply": return try multiply(values)
        case "$divide": return try divide(values[0], values[1])
        case "$mod": return try modulo(values[0], values[1])
        case "$abs", "$ceil", "$floor", "$sqrt", "$exp", "$ln", "$log10": return try unaryMath(name, values[0])
        case "$round", "$trunc": return try round(name, values[0], values.count > 1 ? values[1] : nil)
        case "$pow": return try power(values[0], values[1])
        case "$concat": return try concat(values)
        case "$toUpper", "$toLower":
            guard let value = values[0], value != .null, value != .undefined else { return .string("") }
            let text = try coerceToString(value, name: name)
            return .string(name == "$toUpper" ? asciiUppercased(text) : asciiLowercased(text))
        case "$substr", "$substrBytes", "$substrCP": return try substring(name, values)
        case "$strLenBytes", "$strLenCP":
            guard case .string(let string)? = values[0] else {
                throw .location(name == "$strLenCP" ? 34471 : 34473, "\(name) requires a string argument, found: \(ServerText.typeName(values[0]))")
            }
            return .int32(Int32(clamping: name == "$strLenCP" ? string.unicodeScalars.count : string.utf8.count))
        case "$split": return try split(values[0], values[1])
        case "$strcasecmp":
            let left = try coerceToString(values[0] ?? .null, name: name)
            let right = try coerceToString(values[1] ?? .null, name: name)
            let order = BSONValue.compareUTF8(asciiUppercased(left), asciiUppercased(right))
            return .int32(order == .orderedSame ? 0 : (order == .orderedAscending ? -1 : 1))
        case "$size":
            guard case .array(let elements)? = values[0] else {
                throw .location(17124, "The argument to $size must be an array, but was of type: \(ServerText.typeName(values[0]))")
            }
            return .int32(Int32(clamping: elements.count))
        case "$arrayElemAt": return try arrayElement(values[0], values[1])
        case "$first", "$last":
            guard let value = values[0], value != .null, value != .undefined else { return .null }
            guard case .array(let elements) = value else {
                throw .location(28689, "\(name)'s argument must be an array, but is \(ServerText.typeName(value))")
            }
            return name == "$first" ? elements.first : elements.last
        case "$concatArrays":
            var result: [BSONValue] = []
            for value in values {
                guard let value, value != .null, value != .undefined else { return .null }
                guard case .array(let elements) = value else {
                    throw .location(28664, "$concatArrays only supports arrays, not \(ServerText.typeName(value))")
                }
                result.append(contentsOf: elements)
            }
            return .array(result)
        case "$in":
            guard case .array(let elements)? = values[1] else {
                throw .location(40081, "$in requires an array as a second argument, found: \(ServerText.typeName(values[1]))")
            }
            let needle = values[0] ?? .undefined
            return .bool(elements.contains { $0.isEquivalent(to: needle) })
        case "$isArray":
            if case .array? = values[0] { return .bool(true) }
            return .bool(false)
        case "$slice": return try slice(values)
        case "$reverseArray":
            guard let value = values[0], value != .null, value != .undefined else { return .null }
            guard case .array(let elements) = value else {
                throw .location(34435, "The argument to $reverseArray must be an array, but was of type: \(ServerText.typeName(value))")
            }
            return .array(elements.reversed())
        case "$objectToArray":
            guard let value = values[0], value != .null, value != .undefined else { return .null }
            guard case .document(let document) = value else {
                throw .location(40390, "$objectToArray requires a document input, found: \(ServerText.typeName(value))")
            }
            return .array(document.map { .document(["k": .string($0.key), "v": $0.value]) })
        case "$arrayToObject": return try arrayToObject(values[0])
        case "$eq", "$ne", "$gt", "$gte", "$lt", "$lte", "$cmp":
            let order = BSONValue.compare(values[0] ?? .undefined, values[1] ?? .undefined)
            switch name {
            case "$eq": return .bool(order == .orderedSame)
            case "$ne": return .bool(order != .orderedSame)
            case "$gt": return .bool(order == .orderedDescending)
            case "$gte": return .bool(order != .orderedAscending)
            case "$lt": return .bool(order == .orderedAscending)
            case "$lte": return .bool(order != .orderedDescending)
            default: return .int32(order == .orderedSame ? 0 : (order == .orderedAscending ? -1 : 1))
            }
        case "$not":
            return .bool(!values[0].isTruthyExpressionValue)
        case "$type":
            return .string(values[0].map { $0.type.queryAlias } ?? "missing")
        case "$isNumber":
            return .bool(values[0]?.isNumber ?? false)
        case "$toString", "$toInt", "$toLong", "$toDouble", "$toDecimal", "$toBool", "$toObjectId", "$toDate":
            return try convert(values[0], name: name)
        case "$sum", "$avg", "$min", "$max":
            return accumulate(name, values)
        case "$mergeObjects":
            var merged = BSONDocument()
            for value in values {
                guard let value, value != .null, value != .undefined else { continue }
                guard case .document(let document) = value else {
                    throw .location(40400, "$mergeObjects requires object inputs, but input \(ServerText.value(value)) is of type \(value.type.queryAlias)")
                }
                for element in document { merged[element.key] = element.value }
            }
            return .document(merged)
        default:
            throw .unsupported(name)
        }
    }
}

// MARK: - Operators

extension AggregationExpression {
    private static func isNullish(_ value: BSONValue?) -> Bool {
        guard let value else { return true }
        return value == .null || value == .undefined
    }

    private static func add(_ values: [BSONValue?]) throws(ServerError) -> BSONValue? {
        var total: BSONValue = .int32(0)
        var date: BSONDate?
        for value in values {
            if isNullish(value) { return .null }
            guard let value else { return .null }
            if case .date(let found) = value {
                guard date == nil else { throw .location(16612, "only one date allowed in an $add expression") }
                date = found
                continue
            }
            guard value.isNumber else {
                throw .typeMismatch("$add only supports numeric or date types, not \(value.type.queryAlias)")
            }
            switch BSONArithmetic.apply(.add, total, value) {
            case .value(let sum), .longOverflow(let sum): total = sum
            case .notNumeric: break
            }
        }
        if let date {
            return .date(BSONDate(millisecondsSinceEpoch: date.millisecondsSinceEpoch &+ (try Self.milliseconds(total))))
        }
        return total
    }

    private static func subtract(_ lhs: BSONValue?, _ rhs: BSONValue?) throws(ServerError) -> BSONValue? {
        if isNullish(lhs) || isNullish(rhs) { return .null }
        guard let lhs, let rhs else { return .null }
        switch (lhs, rhs) {
        case let (.date(left), .date(right)):
            return .int64(left.millisecondsSinceEpoch &- right.millisecondsSinceEpoch)
        case let (.date(left), _) where rhs.isNumber:
            return .date(BSONDate(millisecondsSinceEpoch: left.millisecondsSinceEpoch &- (try Self.milliseconds(rhs))))
        default:
            switch BSONArithmetic.apply(.subtract, lhs, rhs) {
            case .value(let difference), .longOverflow(let difference): return difference
            case .notNumeric:
                throw .typeMismatch("can't $subtract \(rhs.type.queryAlias) from \(lhs.type.queryAlias)")
            }
        }
    }

    /// A number of milliseconds to add to a date, rounded; refused when it can't be one.
    private static func milliseconds(_ value: BSONValue) throws(ServerError) -> Int64 {
        switch NumericValue(value) {
        case .integer(let integer)?:
            return integer
        case .double(let double)?:
            let rounded = double.rounded()
            guard rounded.isFinite, rounded > -9_223_372_036_854_775_808.0, rounded < 9_223_372_036_854_775_808.0 else {
                throw .badValue("Overflow adding \(ServerText.value(value)) to a date")
            }
            return Int64(rounded)
        case nil:
            return 0
        }
    }

    private static func multiply(_ values: [BSONValue?]) throws(ServerError) -> BSONValue? {
        var product: BSONValue = .int32(1)
        for value in values {
            if isNullish(value) { return .null }
            guard let value, value.isNumber else {
                throw .typeMismatch("$multiply only supports numeric types, not \(values.compactMap { $0 }.first { !$0.isNumber }?.type.queryAlias ?? "missing")")
            }
            switch BSONArithmetic.apply(.multiply, product, value) {
            case .value(let result), .longOverflow(let result): product = result
            case .notNumeric: break
            }
        }
        return product
    }

    private static func divide(_ lhs: BSONValue?, _ rhs: BSONValue?) throws(ServerError) -> BSONValue? {
        if isNullish(lhs) || isNullish(rhs) { return .null }
        guard let lhs, let rhs, lhs.isNumber, rhs.isNumber else {
            throw .typeMismatch("$divide only supports numeric types, not \(ServerText.typeName(lhs)) and \(ServerText.typeName(rhs))")
        }
        guard let quotient = BSONArithmetic.divide(lhs, rhs) else { throw .badValue("can't $divide by zero") }
        return quotient
    }

    private static func modulo(_ lhs: BSONValue?, _ rhs: BSONValue?) throws(ServerError) -> BSONValue? {
        if isNullish(lhs) || isNullish(rhs) { return .null }
        guard let lhs, let rhs, lhs.isNumber, rhs.isNumber, let left = NumericValue(lhs), let right = NumericValue(rhs) else {
            throw .location(16611, "$mod only supports numeric types, not \(ServerText.typeName(lhs)) and \(ServerText.typeName(rhs))")
        }
        guard !BSONArithmetic.isZero(rhs) else { throw .location(16610, "can't $mod by 0") }
        if case .integer(let a) = left, case .integer(let b) = right, lhs.type != .decimal128, rhs.type != .decimal128 {
            let remainder = a.remainderReportingOverflow(dividingBy: b).partialValue
            if lhs.type == .int32, rhs.type == .int32, let small = Int32(exactly: remainder) { return .int32(small) }
            return .int64(remainder)
        }
        let result = fmod(left.doubleValue, right.doubleValue)
        if lhs.type == .decimal128 || rhs.type == .decimal128 { return .decimal128(DecimalNumber(result).decimal128) }
        return .double(result)
    }

    private static func unaryMath(_ name: String, _ value: BSONValue?) throws(ServerError) -> BSONValue? {
        if isNullish(value) { return .null }
        guard let value, value.isNumber, let number = NumericValue(value) else {
            throw .location(28765, "\(name) only supports numeric types, not \(ServerText.typeName(value))")
        }
        switch name {
        case "$abs":
            switch value {
            case .int32(let int): return int == .min ? .int64(-Int64(int)) : .int32(abs(int))
            case .int64(let int):
                guard int != .min else { throw .location(28680, "can't take $abs of long long min") }
                return .int64(abs(int))
            case .decimal128(let decimal):
                var number = DecimalNumber(decimal)
                number.isNegative = false
                return .decimal128(number.decimal128)
            default: return .double(abs(number.doubleValue))
            }
        case "$ceil", "$floor":
            switch value {
            case .int32, .int64: return value
            case .decimal128(let decimal):
                return .decimal128(DecimalNumber(decimal).rounded(toPlaces: 0, mode: name == "$ceil" ? .up : .down).decimal128)
            default:
                return .double(name == "$ceil" ? number.doubleValue.rounded(.up) : number.doubleValue.rounded(.down))
            }
        case "$sqrt":
            guard number.doubleValue >= 0 || number.doubleValue.isNaN else { throw .location(28714, "$sqrt's argument must be greater than or equal to 0") }
            return .double(number.doubleValue.squareRoot())
        case "$exp": return .double(Foundation.exp(number.doubleValue))
        case "$ln":
            guard number.doubleValue > 0 || number.doubleValue.isNaN else { throw .location(28766, "$ln's argument must be a positive number, but is \(ServerText.value(value))") }
            return .double(Foundation.log(number.doubleValue))
        default:
            guard number.doubleValue > 0 || number.doubleValue.isNaN else { throw .location(28761, "$log10's argument must be a positive number, but is \(ServerText.value(value))") }
            return .double(Foundation.log10(number.doubleValue))
        }
    }

    private static func round(_ name: String, _ value: BSONValue?, _ placesValue: BSONValue?) throws(ServerError) -> BSONValue? {
        if isNullish(value) { return .null }
        guard let value, value.isNumber, let number = NumericValue(value) else {
            throw .location(51081, "\(name) only supports numeric types, not \(ServerText.typeName(value))")
        }
        var places = 0
        if let placesValue, !isNullish(placesValue) {
            guard let placesNumber = NumericValue(placesValue), let whole = QueryMatcher.truncatedInteger(placesNumber), (-20...100).contains(whole) else {
                throw .location(51083, "cannot apply \(name) with precision value \(ServerText.value(placesValue)) value must be in [-20, 100]")
            }
            places = Int(whole)
        }
        let mode: DecimalNumber.RoundingMode = name == "$round" ? .halfEven : .towardZero
        switch value {
        case .decimal128(let decimal):
            return .decimal128(DecimalNumber(decimal).rounded(toPlaces: places, mode: mode).decimal128)
        case .int32, .int64:
            guard places < 0, case .integer(let integer) = number else { return value }
            // Integers round exactly, in decimal.
            let rounded = DecimalNumber(integer).rounded(toPlaces: places, mode: mode)
            let whole = Int64(rounded.doubleValue)
            if case .int32 = value, let small = Int32(exactly: whole) { return .int32(small) }
            return .int64(whole)
        default:
            let scale = pow(10.0, Double(places))
            let scaled = number.doubleValue * scale
            return .double((name == "$round" ? scaled.rounded(.toNearestOrEven) : scaled.rounded(.towardZero)) / scale)
        }
    }

    private static func power(_ base: BSONValue?, _ exponent: BSONValue?) throws(ServerError) -> BSONValue? {
        if isNullish(base) || isNullish(exponent) { return .null }
        guard let base, let exponent, let left = NumericValue(base), let right = NumericValue(exponent) else {
            throw .location(28762, "$pow's base must be numeric, not \(ServerText.typeName(base))")
        }
        if BSONArithmetic.isZero(base), right.doubleValue < 0 { throw .location(28764, "$pow cannot take a base of 0 and a negative exponent") }
        let result = Foundation.pow(left.doubleValue, right.doubleValue)
        if case .integer = left, case .integer = right, right.doubleValue >= 0, base.type != .decimal128, exponent.type != .decimal128,
           result.magnitude < 9.0e15 {
            let whole = Int64(result)
            if base.type == .int32, exponent.type == .int32, let small = Int32(exactly: whole) { return .int32(small) }
            return .int64(whole)
        }
        if base.type == .decimal128 || exponent.type == .decimal128 { return .decimal128(DecimalNumber(result).decimal128) }
        return .double(result)
    }

    private static func concat(_ values: [BSONValue?]) throws(ServerError) -> BSONValue? {
        var result = ""
        for value in values {
            if isNullish(value) { return .null }
            guard case .string(let string)? = value else {
                throw .location(16702, "$concat only supports strings, not \(ServerText.typeName(value))")
            }
            result += string
        }
        return .string(result)
    }

    /// The text `$toUpper`, `$toLower` and `$strcasecmp` work on: strings, and numbers, dates and timestamps spelled out.
    private static func coerceToString(_ value: BSONValue, name: String) throws(ServerError) -> String {
        switch value {
        case .string(let string), .symbol(let string), .javascript(let string): return string
        case .null, .undefined: return ""
        case .int32(let int): return String(int)
        case .int64(let int): return String(int)
        case .double(let double): return doubleText(double)
        case .decimal128(let decimal): return decimal.description
        case .date(let date): return date.iso8601String ?? String(date.millisecondsSinceEpoch)
        case .timestamp(let timestamp): return "Timestamp(\(timestamp.seconds), \(timestamp.increment))"
        default: throw .location(16007, "can't convert from BSON type \(value.type.queryAlias) to String")
        }
    }

    /// A Double as MongoDB writes it in strings: whole numbers without a fraction, otherwise the shortest form.
    static func doubleText(_ double: Double) -> String {
        if double.isNaN { return "NaN" }
        if double.isInfinite { return double > 0 ? "Infinity" : "-Infinity" }
        if double == double.rounded(), double.magnitude < 1e15 { return String(Int64(double)) }
        return String(double)
    }

    private static func asciiUppercased(_ string: String) -> String {
        String(decoding: string.utf8.map { $0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "z") ? $0 - 32 : $0 }, as: UTF8.self)
    }

    private static func asciiLowercased(_ string: String) -> String {
        String(decoding: string.utf8.map { $0 >= UInt8(ascii: "A") && $0 <= UInt8(ascii: "Z") ? $0 + 32 : $0 }, as: UTF8.self)
    }

    private static func substring(_ name: String, _ values: [BSONValue?]) throws(ServerError) -> BSONValue? {
        let text = try coerceToString(values[0] ?? .null, name: name)
        guard let startNumber = values[1].flatMap(NumericValue.init), let lengthNumber = values[2].flatMap(NumericValue.init),
              let start = QueryMatcher.truncatedInteger(startNumber), let length = QueryMatcher.truncatedInteger(lengthNumber) else {
            throw .location(16034, "\(name): starting index must be a numeric type")
        }
        if name == "$substrCP" {
            guard start >= 0 else { throw .location(34455, "$substrCP: starting index must be non-negative (got: \(start))") }
            guard length >= 0 else { throw .location(34456, "$substrCP: length must be a nonnegative integer.") }
            let scalars = Array(text.unicodeScalars)
            let lower = min(Int(start), scalars.count)
            let upper = min(lower + Int(min(length, Int64(scalars.count))), scalars.count)
            var result = String.UnicodeScalarView()
            result.append(contentsOf: scalars[lower..<upper])
            return .string(String(result))
        }
        let bytes = Array(text.utf8)
        let lower = start < 0 ? bytes.count : min(Int(start), bytes.count)
        let upper = length < 0 ? bytes.count : min(lower + Int(min(length, Int64(bytes.count))), bytes.count)
        let isContinuation: (Int) -> Bool = { $0 < bytes.count && bytes[$0] & 0xC0 == 0x80 }
        if isContinuation(lower) { throw .location(28656, "\(name): Invalid range, starting index is a UTF-8 continuation byte.") }
        if isContinuation(upper) { throw .location(28657, "\(name): Invalid range, ending index is in the middle of a UTF-8 character.") }
        return .string(String(decoding: bytes[lower..<upper], as: UTF8.self))
    }

    private static func split(_ value: BSONValue?, _ separator: BSONValue?) throws(ServerError) -> BSONValue? {
        if isNullish(value) { return .null }
        guard case .string(let string)? = value else {
            throw .location(40085, "$split requires an expression that evaluates to a string as a first argument, found: \(ServerText.typeName(value))")
        }
        guard case .string(let delimiter)? = separator else {
            throw .location(40086, "$split requires an expression that evaluates to a string as a second argument, found: \(ServerText.typeName(separator))")
        }
        guard !delimiter.isEmpty else { throw .location(40087, "$split requires a non-empty separator") }
        return .array(string.components(separatedBy: delimiter).map(BSONValue.string))
    }

    private static func trim(_ name: String, _ value: BSONValue?, _ chars: BSONValue?) throws(ServerError) -> BSONValue? {
        if isNullish(value) { return .null }
        guard case .string(let string)? = value else {
            throw .location(50699, "\(name) requires its input to be a string, got \(ServerText.value(value ?? .null)) (of type \(ServerText.typeName(value))) instead.")
        }
        var trimmed: Set<Unicode.Scalar> = [" ", "\t", "\n", "\u{0B}", "\u{0C}", "\r", "\u{00A0}", "\u{2028}", "\u{2029}", "\u{0}"]
        if let chars, !isNullish(chars) {
            guard case .string(let characters) = chars else {
                throw .location(50700, "\(name) requires 'chars' to be a string, got \(ServerText.typeName(chars)) instead.")
            }
            trimmed = Set(characters.unicodeScalars)
        }
        var scalars = Array(string.unicodeScalars)
        if name != "$rtrim" { while let first = scalars.first, trimmed.contains(first) { scalars.removeFirst() } }
        if name != "$ltrim" { while let last = scalars.last, trimmed.contains(last) { scalars.removeLast() } }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return .string(String(view))
    }

    private static func regexMatch(_ input: BSONValue?, _ regex: BSONValue?, _ options: BSONValue?) throws(ServerError) -> BSONValue? {
        if isNullish(input) { return .bool(false) }
        guard case .string(let string)? = input else {
            throw .location(51104, "$regexMatch needs 'input' to be of type string")
        }
        var extra: String?
        if let options, !isNullish(options) {
            guard case .string(let text) = options else { throw .location(51106, "$regexMatch needs 'options' to be of type string") }
            extra = text
        }
        guard let regex, !isNullish(regex) else { return .bool(false) }
        return .bool(try CompiledRegex(pattern: regex, options: extra).matches(string))
    }

    private static func arrayElement(_ array: BSONValue?, _ index: BSONValue?) throws(ServerError) -> BSONValue? {
        if isNullish(array) || isNullish(index) { return .null }
        guard case .array(let elements)? = array else {
            throw .location(28689, "$arrayElemAt's first argument must be an array, but is \(ServerText.typeName(array))")
        }
        guard let indexNumber = index.flatMap(NumericValue.init), let position = QueryMatcher.truncatedInteger(indexNumber),
              Double(position) == indexNumber.doubleValue else {
            throw .location(28691, "$arrayElemAt's second argument must be a numeric value, but is \(ServerText.typeName(index))")
        }
        let resolved = position < 0 ? Int64(elements.count) + position : position
        guard resolved >= 0, resolved < Int64(elements.count) else { return nil }
        return elements[Int(resolved)]
    }

    private static func slice(_ values: [BSONValue?]) throws(ServerError) -> BSONValue? {
        if values.contains(where: isNullish) { return .null }
        guard case .array(let elements)? = values[0] else {
            throw .location(28724, "First argument to $slice must be an array, but is of type: \(ServerText.typeName(values[0]))")
        }
        let numbers = values.dropFirst().map { $0.flatMap(NumericValue.init).flatMap(QueryMatcher.truncatedInteger) }
        guard numbers.allSatisfy({ $0 != nil }) else {
            throw .location(28725, "Second argument to $slice must be a numeric value, but is of type: \(ServerText.typeName(values[1]))")
        }
        let count = Int64(elements.count)
        if numbers.count == 1, let n = numbers[0] {
            let range: Range<Int64> = n >= 0 ? 0..<min(n, count) : count - Int64(min(n.magnitude, UInt64(count)))..<count
            return .array(Array(elements[Int(range.lowerBound)..<Int(range.upperBound)]))
        }
        guard let position = numbers[0], let n = numbers[1] else { return .null }
        guard n > 0 else { throw .location(28729, "Third argument to $slice must be positive: \(n)") }
        let start = position >= 0 ? min(position, count) : count - Int64(min(position.magnitude, UInt64(count)))
        let end = n >= count - start ? count : start + n
        return .array(Array(elements[Int(start)..<Int(end)]))
    }

    private static func arrayToObject(_ value: BSONValue?) throws(ServerError) -> BSONValue? {
        if isNullish(value) { return .null }
        guard case .array(let entries)? = value else {
            throw .location(40386, "$arrayToObject requires an array input, found: \(ServerText.typeName(value))")
        }
        var document = BSONDocument()
        for entry in entries {
            switch entry {
            case .array(let pair) where pair.count == 2:
                guard case .string(let key) = pair[0] else { throw .location(40395, "$arrayToObject requires an array of key-value pairs, where the key must be of type string. Found key type: \(pair[0].type.queryAlias)") }
                document[key] = pair[1]
            case .document(let pair) where pair.count == 2:
                guard case .string(let key)? = pair["k"], let value = pair["v"] else {
                    throw .location(40393, "$arrayToObject requires an object with keys 'k' and 'v'.")
                }
                document[key] = value
            default:
                throw .location(40398, "Unrecognised input type format for $arrayToObject: \(entry.type.queryAlias)")
            }
        }
        return .document(document)
    }

    private static func accumulate(_ name: String, _ values: [BSONValue?]) -> BSONValue? {
        var inputs: [BSONValue] = values.compactMap { $0 }
        if values.count == 1, case .array(let elements)? = values[0] { inputs = elements }
        switch name {
        case "$sum", "$avg":
            var total = NumericTotal()
            for input in inputs { total.add(input) }
            return name == "$sum" ? total.total : total.average
        default:
            let candidates = inputs.filter { $0 != .null && $0 != .undefined }
            guard var best = candidates.first else { return .null }
            for candidate in candidates.dropFirst() {
                let order = BSONValue.compare(candidate, best)
                if name == "$min" ? order == .orderedAscending : order == .orderedDescending { best = candidate }
            }
            return best
        }
    }

    /// A parse error's message, after the stage it's in when there is one: "Invalid $project :: caused by :: …".
    private static func caused(_ stage: String, _ message: String) -> String {
        stage.isEmpty ? message : "Invalid \(stage) :: caused by :: \(message)"
    }

    // MARK: Conversions

    /// The `$toX` operator for a `$convert`'s `to`: a type's name or number.
    private static func conversion(_ target: BSONValue?) throws(ServerError) -> String {
        let names: [String: String] = [
            "double": "$toDouble", "string": "$toString", "objectId": "$toObjectId", "bool": "$toBool", "date": "$toDate",
            "int": "$toInt", "long": "$toLong", "decimal": "$toDecimal",
        ]
        let numbers: [Int: String] = [1: "$toDouble", 2: "$toString", 7: "$toObjectId", 8: "$toBool", 9: "$toDate", 16: "$toInt",
                                      18: "$toLong", 19: "$toDecimal"]
        switch target {
        case .string(let name)?:
            guard let operatorName = names[name] else {
                if BSONType.allCases.contains(where: { $0.queryAlias == name }) { throw .unsupported("$convert to \(name)") }
                throw .badValue("Unknown type name: \(name)")
            }
            return operatorName
        case let value? where value.isNumber:
            guard let code = value.exactInteger, let operatorName = numbers[code] else {
                throw .unsupported("$convert to type \(ServerText.value(value))")
            }
            return operatorName
        default:
            throw .failedToParse("$convert's 'to' argument must be a string or number, but is \(ServerText.typeName(target))")
        }
    }

    private static func convert(_ value: BSONValue?, name: String) throws(ServerError) -> BSONValue? {
        guard let value, value != .null, value != .undefined else { return .null }
        let target = String(name.dropFirst(3)).lowercased()
        func failure() -> ServerError {
            ServerError(code: 241, codeName: "ConversionFailure",
                        message: "Unsupported conversion from \(value.type.queryAlias) to \(target) in $convert with no onError value")
        }
        func parseFailure(_ text: String) -> ServerError {
            ServerError(code: 241, codeName: "ConversionFailure",
                        message: "Failed to parse number '\(text)' in $convert with no onError value: Did not consume whole string.")
        }
        switch name {
        case "$toString":
            switch value {
            case .string: return value
            case .objectId(let id): return .string(id.hex)
            case .bool(let bool): return .string(bool ? "true" : "false")
            case .binary(let binary) where binary.uuid != nil: return .string(binary.uuid!.uuidString.lowercased())
            case .int32, .int64, .double, .decimal128, .date, .symbol, .javascript, .timestamp:
                return .string(try coerceToString(value, name: name))
            default: throw failure()
            }
        case "$toBool":
            switch value {
            case .bool: return value
            case .int32, .int64, .double, .decimal128: return .bool(!BSONArithmetic.isZero(value))
            default: return .bool(true)
            }
        case "$toObjectId":
            switch value {
            case .objectId: return value
            case .string(let hex):
                guard let id = ObjectId(hex: hex) else {
                    throw ServerError(code: 241, codeName: "ConversionFailure", message: "Failed to parse objectId '\(hex)' in $convert with no onError value: Invalid string length for parsing to OID, expected 24 but found \(hex.utf8.count)")
                }
                return .objectId(id)
            default: throw failure()
            }
        case "$toDate":
            switch value {
            case .date: return value
            case .int64(let milliseconds): return .date(BSONDate(millisecondsSinceEpoch: milliseconds))
            case .double(let double): return .date(BSONDate(millisecondsSinceEpoch: Int64(double)))
            case .decimal128(let decimal): return .date(BSONDate(millisecondsSinceEpoch: Int64(Double(decimal.description) ?? 0)))
            case .objectId(let id): return .date(BSONDate(id.creationDate))
            case .timestamp(let timestamp): return .date(BSONDate(millisecondsSinceEpoch: Int64(timestamp.seconds) * 1000))
            case .string(let text):
                guard let date = BSONDate(iso8601: text) else {
                    throw ServerError(code: 241, codeName: "ConversionFailure", message: "Error parsing date string '\(text)'; 0: passing a time zone identifier as part of the string is not allowed")
                }
                return .date(date)
            default: throw failure()
            }
        default:
            break
        }
        // Numbers.
        var number: NumericValue
        var decimal: DecimalNumber?
        switch value {
        case .bool(let bool): number = .integer(bool ? 1 : 0)
        case .date(let date): number = .integer(date.millisecondsSinceEpoch)
        case .int32, .int64, .double:
            number = NumericValue(value) ?? .integer(0)
        case .decimal128(let value):
            number = NumericValue(.decimal128(value)) ?? .double(.nan)
            decimal = DecimalNumber(value)
        case .string(let text):
            if name == "$toDecimal" {
                guard let parsed = Decimal128(text) else { throw parseFailure(text) }
                return .decimal128(parsed)
            }
            if let integer = Int64(text) {
                number = .integer(integer)
            } else if name == "$toDouble", let double = Double(text) {
                number = .double(double)
            } else {
                throw parseFailure(text)
            }
        default:
            throw failure()
        }
        switch name {
        case "$toDouble":
            return .double(number.doubleValue)
        case "$toDecimal":
            if let decimal { return .decimal128(decimal.decimal128) }
            switch number {
            case .integer(let integer): return .decimal128(DecimalNumber(integer).decimal128)
            case .double(let double): return .decimal128(DecimalNumber(double).decimal128)
            }
        default:
            guard let integer = QueryMatcher.truncatedInteger(number) else {
                throw ServerError(code: 241, codeName: "ConversionFailure", message: "Conversion would overflow target type in $convert with no onError value: \(ServerText.value(value))")
            }
            if name == "$toInt" {
                guard let small = Int32(exactly: integer) else {
                    throw ServerError(code: 241, codeName: "ConversionFailure", message: "Conversion would overflow target type in $convert with no onError value: \(ServerText.value(value))")
                }
                return .int32(small)
            }
            return .int64(integer)
        }
    }

    // MARK: Dates

    private static func dateValue(_ value: BSONValue?, name: String) throws(ServerError) -> Int64 {
        switch value {
        case .date(let date)?: return date.millisecondsSinceEpoch
        case .timestamp(let timestamp)?: return Int64(timestamp.seconds) * 1000
        case .objectId(let id)?: return Int64(id.creationDate.timeIntervalSince1970) * 1000
        default: throw .location(16006, "can't convert from BSON type \(ServerText.typeName(value)) to Date")
        }
    }

    /// The time zone's offset from UTC, in minutes, at the given date.
    private static func offset(_ timezone: AggregationExpression?, at date: BSONValue?, _ scope: ExpressionScope) throws(ServerError) -> Int {
        guard let timezone, let zone = try timezone.evaluate(scope), !isNullish(zone) else { return 0 }
        guard case .string(let name) = zone else { throw .location(40517, "timezone must evaluate to a string, found \(zone.type.queryAlias)") }
        if ["UTC", "GMT", "Z", "Etc/UTC", "Etc/GMT"].contains(name) { return 0 }
        if let first = name.first, first == "+" || first == "-" {
            let digits = name.dropFirst().filter(\.isNumber)
            if [2, 4].contains(digits.count), let value = Int(digits) {
                let minutes = digits.count == 2 ? value * 60 : (value / 100) * 60 + value % 100
                return first == "-" ? -minutes : minutes
            }
        }
        guard let zone = TimeZone(identifier: name) else {
            throw .location(40485, "unrecognized time zone identifier: \"\(name)\"")
        }
        let milliseconds = (try? dateValue(date, name: "")) ?? 0
        return zone.secondsFromGMT(for: Date(timeIntervalSince1970: Double(milliseconds) / 1000)) / 60
    }
}

/// A date's calendar parts in a time zone, for the date operators and `$dateToString`.
struct DateParts {
    var year: Int64
    var month: Int64
    var day: Int64
    var hour: Int64
    var minute: Int64
    var second: Int64
    var millisecond: Int64
    /// 1 (Sunday) to 7 (Saturday).
    var dayOfWeek: Int64
    /// 1 to 366.
    var dayOfYear: Int64
    var offsetMinutes: Int

    init(_ milliseconds: Int64, offset: Int) throws(ServerError) {
        offsetMinutes = offset
        let local = milliseconds &+ Int64(offset) &* 60_000
        let dayLength: Int64 = 86_400_000
        var days = local / dayLength
        var remainder = local % dayLength
        if remainder < 0 {
            days -= 1
            remainder += dayLength
        }
        hour = remainder / 3_600_000
        minute = remainder / 60_000 % 60
        second = remainder / 1000 % 60
        millisecond = remainder % 1000
        dayOfWeek = ((days % 7) + 7 + 4) % 7 + 1
        // Howard Hinnant's civil_from_days.
        let shifted = days + 719_468
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36524 - dayOfEra / 146_096) / 365
        let dayOfShiftedYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let monthPrime = (5 * dayOfShiftedYear + 2) / 153
        day = dayOfShiftedYear - (153 * monthPrime + 2) / 5 + 1
        month = monthPrime < 10 ? monthPrime + 3 : monthPrime - 9
        year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let cumulative: [Int64] = [0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334]
        dayOfYear = cumulative[Int(month) - 1] + day + (leap && month > 2 ? 1 : 0)
    }

    func component(_ name: String) -> Int64 {
        switch name {
        case "$year": year
        case "$month": month
        case "$dayOfMonth": day
        case "$hour": hour
        case "$minute": minute
        case "$second": second
        case "$millisecond": millisecond
        case "$dayOfWeek": dayOfWeek
        default: dayOfYear
        }
    }

    private static let monthNames = ["January", "February", "March", "April", "May", "June", "July", "August", "September",
                                     "October", "November", "December"]

    func formatted(_ format: String) throws(ServerError) -> String {
        func pad(_ value: Int64, _ width: Int) -> String {
            let digits = String(value)
            return digits.count >= width ? digits : String(repeating: "0", count: width - digits.count) + digits
        }
        var result = ""
        var iterator = format.makeIterator()
        while let character = iterator.next() {
            guard character == "%" else {
                result.append(character)
                continue
            }
            guard let specifier = iterator.next() else {
                throw .location(18535, "Unmatched '%' at end of format string")
            }
            switch specifier {
            case "Y": result += pad(year, 4)
            case "m": result += pad(month, 2)
            case "d": result += pad(day, 2)
            case "H": result += pad(hour, 2)
            case "M": result += pad(minute, 2)
            case "S": result += pad(second, 2)
            case "L": result += pad(millisecond, 3)
            case "j": result += pad(dayOfYear, 3)
            case "w": result += String(dayOfWeek)
            case "u": result += String(dayOfWeek == 1 ? 7 : dayOfWeek - 1)
            case "b": result += String(Self.monthNames[Int(month) - 1].prefix(3))
            case "B": result += Self.monthNames[Int(month) - 1]
            case "z":
                let magnitude = abs(offsetMinutes)
                result += (offsetMinutes < 0 ? "-" : "+") + pad(Int64(magnitude / 60), 2) + pad(Int64(magnitude % 60), 2)
            case "Z": result += String(offsetMinutes)
            case "%": result += "%"
            default: throw .location(18536, "Invalid format character '%\(specifier)' in format string")
            }
        }
        return result
    }
}

extension Optional where Wrapped == BSONValue {
    /// Truthiness in aggregation expressions: false, 0, null, undefined and missing are false; anything else is true.
    var isTruthyExpressionValue: Bool {
        guard let value = self else { return false }
        switch value {
        case .bool(let bool): return bool
        case .null, .undefined: return false
        case .int32, .int64, .double, .decimal128: return !BSONArithmetic.isZero(value)
        default: return true
        }
    }
}
