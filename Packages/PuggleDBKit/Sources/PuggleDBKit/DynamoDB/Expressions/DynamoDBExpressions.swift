import Foundation

/// A request's expressions as text, the way the request carries them: each expression's string, and the
/// ExpressionAttributeNames and ExpressionAttributeValues they share. Empty maps mean the request leaves them out
/// (DynamoDB refuses an empty map).
public struct DynamoDBExpressionTexts: Hashable, Sendable {
    public var keyCondition: String?
    public var filter: String?
    public var condition: String?
    public var update: String?
    public var projection: String?
    /// ExpressionAttributeNames: `#placeholder` → attribute name.
    public var names: [String: String]
    /// ExpressionAttributeValues: `:placeholder` → value.
    public var values: [String: DynamoDBValue]

    public init(
        keyCondition: String? = nil, filter: String? = nil, condition: String? = nil, update: String? = nil,
        projection: String? = nil, names: [String: String] = [:], values: [String: DynamoDBValue] = [:]
    ) {
        self.keyCondition = keyCondition
        self.filter = filter
        self.condition = condition
        self.update = update
        self.projection = projection
        self.names = names
        self.values = values
    }

    /// The texts with a request's placeholder maps.
    public init(
        keyCondition: String? = nil, filter: String? = nil, condition: String? = nil, update: String? = nil,
        projection: String? = nil, attributes: DynamoDBExpressionAttributes
    ) {
        self.init(
            keyCondition: keyCondition, filter: filter, condition: condition, update: update, projection: projection,
            names: attributes.names, values: attributes.values
        )
    }

    /// The placeholder maps, as a request carries them.
    public var attributes: DynamoDBExpressionAttributes {
        DynamoDBExpressionAttributes(names: names, values: values)
    }

    /// The text of the expression of `kind`.
    public subscript(kind: DynamoDBExpressionKind) -> String? {
        get {
            switch kind {
            case .keyCondition: keyCondition
            case .filter: filter
            case .condition: condition
            case .update: update
            case .projection: projection
            }
        }
        set {
            switch kind {
            case .keyCondition: keyCondition = newValue
            case .filter: filter = newValue
            case .condition: condition = newValue
            case .update: update = newValue
            case .projection: projection = newValue
            }
        }
    }
}

/// A request's expressions as trees: what a Query, Scan, GetItem, PutItem, UpdateItem or DeleteItem (or a transaction's
/// item, or a BatchGetItem's table) sends, before it's written.
///
/// - `parse(_:keys:)` reads text with its placeholder maps, refusing what DynamoDB would refuse, in its words.
/// - `validate(keys:)` checks trees built some other way (the builder's) the same way.
/// - `written()` writes the trees back as text with every name and value aliased (`#n0`, `:v0`), ready to send.
public struct DynamoDBExpressions: Hashable, Sendable {
    public var keyCondition: DynamoDBCondition?
    public var filter: DynamoDBCondition?
    public var condition: DynamoDBCondition?
    public var update: DynamoDBUpdate?
    public var projection: DynamoDBProjectionPaths?

    /// DynamoDB's limit on one expression's text: 4 KB.
    public static let maximumExpressionBytes = 4096
    /// DynamoDB's limit on a placeholder's length, `#` or `:` included: 255 bytes.
    public static let maximumPlaceholderBytes = 255

    public init(
        keyCondition: DynamoDBCondition? = nil, filter: DynamoDBCondition? = nil, condition: DynamoDBCondition? = nil,
        update: DynamoDBUpdate? = nil, projection: DynamoDBProjectionPaths? = nil
    ) {
        self.keyCondition = keyCondition
        self.filter = filter
        self.condition = condition
        self.update = update
        self.projection = projection
    }

    /// Whether the request has no expressions.
    public var isEmpty: Bool {
        keyCondition == nil && filter == nil && condition == nil && update == nil && projection == nil
    }

    // MARK: Reading text

    /// The trees of a request's expression texts, checked as DynamoDB checks them: the placeholder keys' form and
    /// length, each expression's size (4 KB) and grammar, its placeholders all defined, its limits and operand types;
    /// then every placeholder in the maps used by some expression; then, with `keys`, the key condition, a Query's
    /// filter and an update against the key schema. The first problem found is thrown, in DynamoDB's words, with where
    /// it is in the text when it's about the text.
    public static func parse(
        _ texts: DynamoDBExpressionTexts, keys: DynamoDBExpressionKeys? = nil
    ) throws(DynamoDBExpressionError) -> DynamoDBExpressions {
        try checkPlaceholderKeys(texts)
        var expressions = DynamoDBExpressions()
        var usedNames: Set<String> = []
        var usedValues: Set<String> = []
        for kind in DynamoDBExpressionKind.allCases {
            guard let text = texts[kind] else { continue }
            try checkSize(text, kind: kind)
            var parser = DynamoDBExpressionParser(kind: kind, text: text, names: texts.names, values: texts.values)
            switch kind {
            case .keyCondition: expressions.keyCondition = try parser.parseCondition()
            case .filter: expressions.filter = try parser.parseCondition()
            case .condition: expressions.condition = try parser.parseCondition()
            case .update: expressions.update = try parser.parseUpdate()
            case .projection: expressions.projection = try parser.parseProjection()
            }
            usedNames.formUnion(parser.usedNames)
            usedValues.formUnion(parser.usedValues)
            try expressions.validateTree(of: kind)
        }
        let unusedNames = Set(texts.names.keys).subtracting(usedNames)
        if !unusedNames.isEmpty {
            throw DynamoDBExpressionError(
                .unusedNames, kind: nil,
                detail: "Value provided in ExpressionAttributeNames unused in expressions: keys: {"
                    + unusedNames.sorted().joined(separator: ", ") + "}"
            )
        }
        let unusedValues = Set(texts.values.keys).subtracting(usedValues)
        if !unusedValues.isEmpty {
            throw DynamoDBExpressionError(
                .unusedValues, kind: nil,
                detail: "Value provided in ExpressionAttributeValues unused in expressions: keys: {"
                    + unusedValues.sorted().joined(separator: ", ") + "}"
            )
        }
        if let keys { try expressions.validateKeys(keys) }
        return expressions
    }

    // MARK: Checking trees

    /// Checks the trees as `parse` checks text: each expression's limits and operand types, the written text's size,
    /// and, with `keys`, the key rules.
    public func validate(keys: DynamoDBExpressionKeys? = nil) throws(DynamoDBExpressionError) {
        for kind in DynamoDBExpressionKind.allCases { try validateTree(of: kind) }
        let texts = written()
        for kind in DynamoDBExpressionKind.allCases {
            if let text = texts[kind] { try Self.checkSize(text, kind: kind) }
        }
        if let keys { try validateKeys(keys) }
    }

    /// Checks one expression's tree.
    private func validateTree(of kind: DynamoDBExpressionKind) throws(DynamoDBExpressionError) {
        var validator = DynamoDBExpressionValidator(kind: kind)
        switch kind {
        case .keyCondition:
            guard let keyCondition else { return }
            try validator.check(keyCondition)
            _ = try DynamoDBExpressionKeys.checkShape(keyCondition: keyCondition)
        case .filter:
            if let filter { try validator.check(filter) }
        case .condition:
            if let condition { try validator.check(condition) }
        case .update:
            if let update { try validator.check(update) }
        case .projection:
            if let projection { try validator.check(projection) }
        }
    }

    /// The key rules: the key condition fits the keys, a Query's filter (a filter beside a key condition) names no key
    /// attribute, and an update changes none.
    private func validateKeys(_ keys: DynamoDBExpressionKeys) throws(DynamoDBExpressionError) {
        if let keyCondition {
            try keys.check(keyCondition: keyCondition)
            if let filter { try keys.check(filter: filter) }
        }
        if let update { try keys.check(update: update) }
    }

    // MARK: Writing

    /// The expressions as text, every name and value aliased, with the maps they share. A name or a value used in two
    /// expressions has one placeholder.
    public func written() -> DynamoDBExpressionTexts {
        var writer = DynamoDBExpressionWriter()
        var texts = DynamoDBExpressionTexts()
        texts.keyCondition = keyCondition.map { writer.write($0) }
        texts.filter = filter.map { writer.write($0) }
        texts.condition = condition.map { writer.write($0) }
        texts.update = update.map { writer.write($0) }
        texts.projection = projection.map { writer.write($0) }
        texts.names = writer.names
        texts.values = writer.values
        return texts
    }

    // MARK: Text checks

    private static func checkSize(_ text: String, kind: DynamoDBExpressionKind) throws(DynamoDBExpressionError) {
        let size = text.utf8.count
        guard size > maximumExpressionBytes else { return }
        throw DynamoDBExpressionError(
            .tooLong, kind: kind,
            detail: "Expression size has exceeded the maximum allowed size; expression size: \(size)"
        )
    }

    /// Every key in the maps is `#` or `:` followed by letters, digits and underscores, at most 255 bytes long.
    private static func checkPlaceholderKeys(_ texts: DynamoDBExpressionTexts) throws(DynamoDBExpressionError) {
        let maps: [(name: String, keys: [String], prefix: Unicode.Scalar)] = [
            ("ExpressionAttributeNames", texts.names.keys.sorted(), "#"),
            ("ExpressionAttributeValues", texts.values.keys.sorted(), ":"),
        ]
        let hasExpressions = DynamoDBExpressionKind.allCases.contains { texts[$0] != nil }
        for map in maps {
            if !map.keys.isEmpty, !hasExpressions {
                throw DynamoDBExpressionError(
                    .invalidPlaceholder, kind: nil, detail: "\(map.name) can only be specified when using expressions"
                )
            }
            for key in map.keys {
                guard DynamoDBExpressionLexer.isPlaceholder(key, prefix: map.prefix) else {
                    throw DynamoDBExpressionError(
                        .invalidPlaceholder, kind: nil,
                        detail: "\(map.name) contains invalid key: Syntax error; key: \"\(key)\""
                    )
                }
                if key.utf8.count > maximumPlaceholderBytes {
                    throw DynamoDBExpressionError(
                        .invalidPlaceholder, kind: nil,
                        detail: "\(map.name) contains invalid key: The key is longer than "
                            + "\(maximumPlaceholderBytes) bytes; key: \"\(key)\""
                    )
                }
            }
        }
    }
}
