import Foundation

/// PartiQL's literals for DynamoDB values, read and written: strings in `'…'` (`''` for a quote), numbers as their exact
/// text, `TRUE` and `FALSE`, `NULL`, lists `[…]`, maps `{'name': value, …}` and sets `<<'a', 'b'>>` or `<<1, 2>>`.
/// Binary values have no literal: they go as `?` parameters.
/// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ql-reference.data-types.html)
public enum DynamoDBPartiQLLiteral {
    /// The value as a PartiQL literal; nil when it holds binary data anywhere, which PartiQL can only take as a
    /// parameter.
    public static func text(_ value: DynamoDBValue) -> String? {
        switch value {
        case .string(let text): return string(text)
        case .number(let number): return number.text
        case .bool(let flag): return flag ? "TRUE" : "FALSE"
        case .null: return "NULL"
        case .binary, .binarySet: return nil
        case .stringSet(let texts): return "<<" + texts.map(string).joined(separator: ", ") + ">>"
        case .numberSet(let numbers): return "<<" + numbers.map(\.text).joined(separator: ", ") + ">>"
        case .list(let values):
            var parts: [String] = []
            for value in values {
                guard let part = text(value) else { return nil }
                parts.append(part)
            }
            return "[" + parts.joined(separator: ", ") + "]"
        case .map(let item):
            return text(item)
        }
    }

    /// An item as a PartiQL map literal, `{'id': 'p1', 'age': 3}`; nil when it holds binary data.
    public static func text(_ item: DynamoDBItem) -> String? {
        var parts: [String] = []
        for attribute in item.attributes {
            guard let value = text(attribute.value) else { return nil }
            parts.append(string(attribute.name) + ": " + value)
        }
        return "{" + parts.joined(separator: ", ") + "}"
    }

    /// A string literal: `'it''s'`.
    public static func string(_ text: String) -> String {
        "'" + ScalarText.doubling("'", in: text) + "'"
    }

    /// A name as PartiQL quotes it: `"Order Lines"`, its `"` doubled. Tables, indexes and attributes are always written
    /// this way, which keeps their case and lets a name be a keyword.
    public static func name(_ text: String) -> String {
        "\"" + ScalarText.doubling("\"", in: text) + "\""
    }

    /// The value one literal stands for (a `-` before a number included). Throws `DynamoDBValueError` saying what's
    /// wrong for text that isn't exactly one literal, or that holds a `?` parameter.
    public static func value(from text: String) throws(DynamoDBValueError) -> DynamoDBValue {
        let source = DynamoDBPartiQLSource(text)
        var reader = DynamoDBPartiQLReader(source: source, tokens: source.code)
        guard !reader.isAtEnd else { throw DynamoDBValueError("There’s no value: write one, such as 'text', 42 or TRUE.") }
        let operand = reader.operand()
        guard reader.isAtEnd else {
            throw DynamoDBValueError("“\(source.text(of: reader.tokens[reader.position]))” follows the value: write one value only.")
        }
        guard case .value(let value) = operand else {
            throw DynamoDBValueError("“\(text.trimmingCharacters(in: .whitespacesAndNewlines))” isn’t a value PartiQL can write: "
                + "write text in single quotes, a number, TRUE, FALSE, NULL, a list, a map or a set.")
        }
        return value
    }
}

/// What a `?` parameter's value is, as it's typed in the Parameters sheet: a PartiQL literal (`'text'`, `42`, `TRUE`,
/// `NULL`, `[1, 2]`, `{'a': 1}`, `<<'x'>>`), a value in DynamoDB JSON (`{"B": "AQID"}`, the only way to give binary
/// data), or else the text as it was typed, as a string.
public enum DynamoDBPartiQLParameterValue {
    /// The value for what was typed; nil (the sheet's NULL) is NULL.
    public static func value(from typed: String?) -> DynamoDBValue {
        guard let typed else { return .null }
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("{\""), let value = try? DynamoDBJSON.value(from: text) { return value }
        if !text.isEmpty, let value = try? DynamoDBPartiQLLiteral.value(from: text) { return value }
        return .string(typed)
    }

    /// What the Parameters sheet says about the values it takes.
    public static let note = "Each value is written as in PartiQL: 'text' in single quotes, a number, TRUE, FALSE, NULL, a list [ ], a map { } or a "
        + "set << >>. Binary data goes in DynamoDB JSON, such as {\"B\": \"AQID\"}. Anything else is sent as text."
}
