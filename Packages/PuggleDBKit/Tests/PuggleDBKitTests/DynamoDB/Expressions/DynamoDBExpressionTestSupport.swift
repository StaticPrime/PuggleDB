import Foundation
@testable import PuggleDBKit

// Short ways to write values, paths and requests in the expression tests.

/// A string value.
func ddS(_ text: String) -> DynamoDBValue { .string(text) }

/// A number value from its text.
func ddN(_ text: String) -> DynamoDBValue {
    // Every number the tests write is a valid one.
    .number(DynamoDBNumber(text)!)
}

/// A path from `a.b[2].c` (names without dots or brackets of their own).
func ddPath(_ text: String) -> DynamoDBAttributePath {
    var elements: [DynamoDBAttributePath.Element] = []
    for part in text.split(separator: ".") {
        var rest = Substring(part)
        if let bracket = rest.firstIndex(of: "[") {
            elements.append(.name(String(rest[..<bracket])))
            rest = rest[bracket...]
            while let open = rest.firstIndex(of: "["), let close = rest.firstIndex(of: "]") {
                elements.append(.index(Int(rest[rest.index(after: open)..<close])!))
                rest = rest[rest.index(after: close)...]
            }
        } else {
            elements.append(.name(String(rest)))
        }
    }
    return DynamoDBAttributePath(elements: elements)!
}

/// The path `text` as an operand.
func ddAt(_ text: String) -> DynamoDBOperand { .path(ddPath(text)) }

/// A value as an operand.
func ddValue(_ value: DynamoDBValue) -> DynamoDBOperand { .value(value) }

/// The problem `parse` finds in a request's texts, or nil when it parses.
func ddParseError(_ texts: DynamoDBExpressionTexts, keys: DynamoDBExpressionKeys? = nil) -> DynamoDBExpressionError? {
    do {
        _ = try DynamoDBExpressions.parse(texts, keys: keys)
        return nil
    } catch {
        return error
    }
}

/// The problem in one expression of `kind`, with the values the tests use most (`:v`, `:w` numbers; `:s` a string).
func ddError(
    _ kind: DynamoDBExpressionKind, _ text: String, names: [String: String] = [:],
    values: [String: DynamoDBValue]? = nil, keys: DynamoDBExpressionKeys? = nil
) -> String? {
    var texts = DynamoDBExpressionTexts(names: names, values: values ?? [:])
    texts[kind] = text
    if values == nil {
        // Only the placeholders the text uses, so none is left unused.
        let defaults: [String: DynamoDBValue] = [":v": ddN("1"), ":w": ddN("2"), ":s": ddS("x")]
        texts.values = defaults.filter { text.contains($0.key) }
    }
    return ddParseError(texts, keys: keys)?.description
}

/// The tree of one condition of `kind`.
func ddCondition(
    _ text: String, kind: DynamoDBExpressionKind = .condition, names: [String: String] = [:],
    values: [String: DynamoDBValue] = [:]
) throws -> DynamoDBCondition? {
    // Only the values the text uses, so none is left unused.
    let used = values.filter { key, _ in text.range(of: key + "\\b", options: .regularExpression) != nil }
    var texts = DynamoDBExpressionTexts(names: names, values: used)
    texts[kind] = text
    let expressions = try DynamoDBExpressions.parse(texts)
    return kind == .filter ? expressions.filter : kind == .keyCondition ? expressions.keyCondition : expressions.condition
}
