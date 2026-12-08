import Foundation

/// Expressions written for people to read and still send: every name and value is aliased, as
/// `DynamoDBExpressionWriter` aliases them, but each placeholder is named after its attribute (`#customerId = :customerId
/// AND #orderDate BETWEEN :orderDate AND :orderDate_2`) instead of numbered. The table tab writes the builder's request
/// this way, so its text fields read like a request written by hand.
///
/// `display(_:)` goes one step further for showing only: real names and values inline (`status = "SHIPPED"`).
public enum DynamoDBReadableExpressions {
    /// The longest a placeholder's name part gets before it's cut.
    static let maximumNameLength = 48

    /// The expressions as text with readable placeholders, and the maps they share.
    public static func texts(_ expressions: DynamoDBExpressions) -> DynamoDBExpressionTexts {
        let written = expressions.written()
        var renamed: [String: String] = [:]
        var usedNames: Set<String> = []
        var usedValues: Set<String> = []
        for kind in DynamoDBExpressionKind.allCases {
            guard let text = written[kind] else { continue }
            var lastName: String?
            for token in placeholders(in: text) {
                if token.hasPrefix("#") {
                    guard let name = written.names[token] else { continue }
                    if renamed[token] == nil {
                        renamed[token] = unique("#" + sanitized(name, fallback: "name"), in: &usedNames)
                    }
                    lastName = name
                } else if renamed[token] == nil, written.values[token] != nil {
                    renamed[token] = unique(":" + sanitized(lastName ?? "value", fallback: "value"), in: &usedValues)
                }
            }
        }
        var texts = DynamoDBExpressionTexts()
        for kind in DynamoDBExpressionKind.allCases {
            texts[kind] = written[kind].map { replacing(in: $0, renamed) }
        }
        for (placeholder, name) in written.names { texts.names[renamed[placeholder] ?? placeholder] = name }
        for (placeholder, value) in written.values { texts.values[renamed[placeholder] ?? placeholder] = value }
        return texts
    }

    /// One condition for showing: names as they are (in double quotes when they hold a dot, a bracket or a quote) and
    /// values as literals (`"SHIPPED"`, `42`, `<<"a", "b">>`). Not for sending.
    public static func display(_ condition: DynamoDBCondition) -> String {
        var writer = DynamoDBExpressionWriter()
        let text = writer.write(condition)
        return inline(text, names: writer.names, values: writer.values)
    }

    /// An update expression for showing, names and values inline.
    public static func display(_ update: DynamoDBUpdate) -> String {
        var writer = DynamoDBExpressionWriter()
        let text = writer.write(update)
        return inline(text, names: writer.names, values: writer.values)
    }

    /// A projection for showing: its paths, separated by commas.
    public static func display(_ projection: DynamoDBProjectionPaths) -> String {
        projection.paths.map(DynamoDBPathText.text).joined(separator: ", ")
    }

    /// Text with its placeholders replaced by the names and values they stand for. Placeholders the maps don't have
    /// stay as they are.
    public static func inline(_ text: String, names: [String: String], values: [String: DynamoDBValue]) -> String {
        var replacements: [String: String] = [:]
        for (placeholder, name) in names { replacements[placeholder] = DynamoDBPathText.quotedIfNeeded(name) }
        for (placeholder, value) in values { replacements[placeholder] = DynamoDBValueText.literal(value, limit: 80) }
        return replacing(in: text, replacements)
    }

    // MARK: Placeholders

    /// The `#name` and `:value` placeholders in an expression's text, in order, repeats included.
    public static func placeholders(in text: String) -> [String] {
        tokens(in: text).map { String(text[$0]) }
    }

    /// The ranges of the placeholders in `text`: `#` or `:` followed by letters, digits and underscores.
    static func tokens(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            guard character == "#" || character == ":" else {
                index = text.index(after: index)
                continue
            }
            var end = text.index(after: index)
            while end < text.endIndex, isWordCharacter(text[end]) { end = text.index(after: end) }
            if text.index(after: index) < end { ranges.append(index..<end) }
            index = end
        }
        return ranges
    }

    /// The text with each placeholder that `replacements` has replaced.
    static func replacing(in text: String, _ replacements: [String: String]) -> String {
        var result = ""
        var last = text.startIndex
        for range in tokens(in: text) {
            guard let replacement = replacements[String(text[range])] else { continue }
            result += text[last..<range.lowerBound]
            result += replacement
            last = range.upperBound
        }
        result += text[last...]
        return result
    }

    /// The text renamed: each placeholder in `renames` changed to its new name.
    public static func renaming(_ text: String, _ renames: [String: String]) -> String {
        replacing(in: text, renames)
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "_")
    }

    /// A placeholder's name part from an attribute name: its ASCII letters, digits and underscores, others as
    /// underscores, cut to a readable length.
    static func sanitized(_ name: String, fallback: String) -> String {
        var result = ""
        for character in name {
            if isWordCharacter(character) {
                result.append(character)
            } else if result.last != "_" {
                result.append("_")
            }
        }
        while result.hasSuffix("_"), result.count > 1 { result.removeLast() }
        while result.hasPrefix("_"), result.count > 1 { result.removeFirst() }
        if result.isEmpty || result == "_" { result = fallback }
        return String(result.prefix(maximumNameLength))
    }

    /// `base`, or `base_2`, `base_3`, … when it's taken.
    private static func unique(_ base: String, in used: inout Set<String>) -> String {
        var candidate = base
        var counter = 2
        while used.contains(candidate) {
            candidate = base + "_\(counter)"
            counter += 1
        }
        used.insert(candidate)
        return candidate
    }

    // MARK: Values text

    /// The placeholders' values as DynamoDB JSON text, in the order the expressions first use them:
    /// `{":customerId": {"S": "C-1"}}`. Empty when there are none.
    public static func valuesText(_ texts: DynamoDBExpressionTexts, pretty: Bool = false) -> String {
        guard !texts.values.isEmpty else { return "" }
        var order: [String] = []
        var seen: Set<String> = []
        for kind in DynamoDBExpressionKind.allCases {
            for token in placeholders(in: texts[kind] ?? "") where token.hasPrefix(":") && !seen.contains(token) {
                seen.insert(token)
                order.append(token)
            }
        }
        for key in texts.values.keys.sorted() where !seen.contains(key) { order.append(key) }
        let item = DynamoDBItem(order.compactMap { key in texts.values[key].map { DynamoDBAttribute(name: key, value: $0) } })
        return DynamoDBJSON.text(item, pretty: pretty)
    }
}
