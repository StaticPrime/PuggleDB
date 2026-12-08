import Foundation

/// Which of a request's expressions something is about, by the parameter's name in DynamoDB's API.
public enum DynamoDBExpressionKind: String, Hashable, Sendable, CaseIterable {
    case keyCondition = "KeyConditionExpression"
    case filter = "FilterExpression"
    case condition = "ConditionExpression"
    case update = "UpdateExpression"
    case projection = "ProjectionExpression"

    /// Whether the expression is a condition (condition, filter or key condition).
    public var isCondition: Bool { self == .condition || self == .filter || self == .keyCondition }
}

/// Why DynamoDB would refuse an expression, found before the request is sent. The message is DynamoDB's own, word for
/// word where its wording is known, so it reads the same as when the service says it: "Invalid FilterExpression: The IN
/// operator is provided with too many operands; number of operands: 119".
public struct DynamoDBExpressionError: Error, Hashable, Sendable, LocalizedError, CustomStringConvertible {
    /// What went wrong, for code that reacts to it.
    public enum Code: String, Hashable, Sendable {
        /// The text doesn't follow the grammar.
        case syntax
        /// The expression is empty.
        case empty
        /// The expression is longer than 4 KB.
        case tooLong
        /// A bare name is one of DynamoDB's reserved words.
        case reservedWord
        /// A `#name` the expression uses isn't in ExpressionAttributeNames.
        case undefinedName
        /// A `:value` the expression uses isn't in ExpressionAttributeValues.
        case undefinedValue
        /// ExpressionAttributeNames has names no expression uses.
        case unusedNames
        /// ExpressionAttributeValues has values no expression uses.
        case unusedValues
        /// A placeholder key isn't `#` or `:` followed by letters, digits and underscores, or is longer than 255 bytes,
        /// or a request has placeholders and no expressions.
        case invalidPlaceholder
        /// More than 300 operators and functions.
        case tooManyOperators
        /// More than 100 operands in an IN list.
        case tooManyOperands
        /// A function DynamoDB doesn't have (function names are lower case).
        case unknownFunction
        /// A function where it can't be used: `size` on its own, `if_not_exists` in a condition, `begins_with` in an
        /// update.
        case misplacedFunction
        /// A function or operator with the wrong number of operands.
        case operandCount
        /// A function or operator given a path where it takes a value, or a value of a type it doesn't take.
        case operandType
        /// A function that needs a document path was given something else.
        case pathRequired
        /// Two paths in one update or projection overlap or conflict.
        case overlappingPaths
        /// An update expression has the same clause twice.
        case repeatedClause
        /// Parentheses directly around parentheses.
        case redundantParentheses
        /// Parentheses, NOT and functions nested more than 32 levels deep: PuggleDB's own limit, not DynamoDB's.
        case nestedTooDeeply
        /// A path with more than 32 dereferences, or a list index DynamoDB doesn't take.
        case invalidPath
        /// BETWEEN's lower bound is above its upper bound, or the two bounds' types differ.
        case betweenBounds
        /// A key condition that isn't `partition = value [AND sort-key condition]`, or doesn't fit the key schema.
        case keyCondition
        /// A Query's filter names a key attribute.
        case keyAttributeInFilter
        /// An update changes a key attribute.
        case keyAttributeInUpdate
    }

    /// What went wrong.
    public var code: Code
    /// The expression it's about; nil when it's about ExpressionAttributeNames or ExpressionAttributeValues.
    public var kind: DynamoDBExpressionKind?
    /// DynamoDB's message, without the "Invalid …Expression: " start that `description` adds.
    public var detail: String
    /// Where in the expression's text, in UTF-16 offsets (as text views count), when the text was parsed.
    public var range: Range<Int>?
    /// Whether the message starts "Invalid …Expression: ". DynamoDB leaves it off its messages about the placeholder
    /// maps and about key schemas ("Query condition missed key schema element: id").
    public var namesExpression: Bool

    public init(
        _ code: Code, kind: DynamoDBExpressionKind?, detail: String, range: Range<Int>? = nil,
        namesExpression: Bool? = nil
    ) {
        self.code = code
        self.kind = kind
        self.detail = detail
        self.range = range
        self.namesExpression = namesExpression ?? !Self.standsAlone.contains(code)
    }

    /// The message as DynamoDB words it: "Invalid UpdateExpression: Syntax error; token: \"<EOF>\", near: \"SET a\"".
    public var description: String {
        guard let kind, namesExpression else { return detail }
        return "Invalid \(kind.rawValue): \(detail)"
    }

    public var errorDescription: String? { description }

    /// Codes whose messages DynamoDB gives without naming the expression.
    private static let standsAlone: Set<Code> = [
        .unusedNames, .unusedValues, .invalidPlaceholder, .keyAttributeInFilter, .keyAttributeInUpdate,
    ]
}
