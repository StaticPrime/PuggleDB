import Foundation

/// Reads the text forms of arrays (`{1,2,NULL}`, `{"a b",c}`, `[0:1]={x,y}`) and ranges (`[1,5)`, `empty`), as the
/// server writes them and as it reads them back (spaces around elements, backslash escapes), and writes their elements.
enum PGArrayText {
    private static let openBrace = UInt8(ascii: "{")
    private static let closeBrace = UInt8(ascii: "}")
    private static let quote = UInt8(ascii: "\"")
    private static let backslash = UInt8(ascii: "\\")

    /// An element in double quotes, its quotes and backslashes escaped, whatever mark joins them: `"say \"hi\""`.
    static func quoted(_ element: String) -> String {
        "\"" + ScalarText.rewriting(element) { $0 == "\"" || $0 == "\\" ? "\\" + String($0) : nil } + "\""
    }

    /// The top-level elements of an array's text, nil for NULL elements; a nested array is one element, as its text.
    /// Nil when the text isn't an array.
    static func elements(_ text: String, delimiter: Character = ",") -> [String?]? {
        guard let delimiterByte = delimiter.asciiValue else { return nil }
        let bytes = Array(text.utf8)
        var index = skipSpaces(bytes, 0)
        // Bounds other than 1 come first: "[0:2]={…}" or "[1:2][1:3]={{…}}".
        if index < bytes.count, bytes[index] == UInt8(ascii: "[") {
            guard let equals = bytes[index...].firstIndex(of: UInt8(ascii: "=")) else { return nil }
            index = skipSpaces(bytes, equals + 1)
        }
        guard index < bytes.count, bytes[index] == openBrace else { return nil }
        index = skipSpaces(bytes, index + 1)
        var elements: [String?] = []
        if index < bytes.count, bytes[index] == closeBrace {
            return skipSpaces(bytes, index + 1) == bytes.count ? [] : nil
        }
        while true {
            index = skipSpaces(bytes, index)
            guard index < bytes.count else { return nil }
            switch bytes[index] {
            case openBrace:
                guard let end = endOfNestedArray(bytes, from: index) else { return nil }
                elements.append(String(decoding: bytes[index...end], as: UTF8.self))
                index = end + 1
            case quote:
                guard let (value, end) = quotedElement(bytes, from: index) else { return nil }
                elements.append(value)
                index = end
            default:
                guard let (value, end) = unquotedElement(bytes, from: index, delimiter: delimiterByte) else { return nil }
                elements.append(value)
                index = end
            }
            index = skipSpaces(bytes, index)
            guard index < bytes.count else { return nil }
            if bytes[index] == delimiterByte {
                index += 1
            } else if bytes[index] == closeBrace {
                return skipSpaces(bytes, index + 1) == bytes.count ? elements : nil
            } else {
                return nil
            }
        }
    }

    private static func skipSpaces(_ bytes: [UInt8], _ start: Int) -> Int {
        var index = start
        while index < bytes.count, PGDecimalText.isSpace(bytes[index]) { index += 1 }
        return index
    }

    /// The index of the brace that closes the array opening at `start`, past quoted text and escapes.
    private static func endOfNestedArray(_ bytes: [UInt8], from start: Int) -> Int? {
        var depth = 0
        var inQuotes = false
        var index = start
        while index < bytes.count {
            let byte = bytes[index]
            if byte == backslash {
                index += 2
                continue
            }
            if byte == quote {
                inQuotes.toggle()
            } else if !inQuotes {
                if byte == openBrace { depth += 1 }
                if byte == closeBrace {
                    depth -= 1
                    if depth == 0 { return index }
                }
            }
            index += 1
        }
        return nil
    }

    /// A double-quoted element with its backslash escapes undone, and the index after its closing quote.
    private static func quotedElement(_ bytes: [UInt8], from start: Int) -> (String, Int)? {
        var value: [UInt8] = []
        var index = start + 1
        while index < bytes.count {
            let byte = bytes[index]
            if byte == backslash {
                guard index + 1 < bytes.count else { return nil }
                value.append(bytes[index + 1])
                index += 2
                continue
            }
            if byte == quote { return (String(decoding: value, as: UTF8.self), index + 1) }
            value.append(byte)
            index += 1
        }
        return nil
    }

    /// An unquoted element up to the delimiter or the closing brace, its surrounding spaces dropped and escapes
    /// undone; nil (the element) for an unescaped NULL. Nil (the result) for an empty element or a stray quote or
    /// brace.
    private static func unquotedElement(_ bytes: [UInt8], from start: Int, delimiter: UInt8) -> (String?, Int)? {
        var value: [UInt8] = []
        var escaped = false
        // How long the value is up to its last character that isn't an unescaped space.
        var meaningfulLength = 0
        var index = start
        while index < bytes.count {
            let byte = bytes[index]
            if byte == delimiter || byte == closeBrace { break }
            if byte == quote || byte == openBrace { return nil }
            if byte == backslash {
                guard index + 1 < bytes.count else { return nil }
                value.append(bytes[index + 1])
                meaningfulLength = value.count
                escaped = true
                index += 2
                continue
            }
            value.append(byte)
            if !PGDecimalText.isSpace(byte) { meaningfulLength = value.count }
            index += 1
        }
        value.removeLast(value.count - meaningfulLength)
        guard !value.isEmpty else { return nil }
        let text = String(decoding: value, as: UTF8.self)
        if !escaped, text.uppercased() == "NULL" { return (nil, index) }
        return (text, index)
    }

    // MARK: Ranges

    /// A range's text: "empty", or its bounds (nil for an unbounded side) and whether each is inclusive.
    struct Range {
        var isEmpty: Bool
        var lower: String?
        var upper: String?
        var lowerInclusive: Bool
        var upperInclusive: Bool
    }

    /// Reads "[1,5)", "(,\"2026-01-01 00:00:00+00\"]" or "empty".
    static func range(_ text: String) -> Range? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.lowercased() == "empty" { return Range(isEmpty: true, lower: nil, upper: nil, lowerInclusive: false, upperInclusive: false) }
        let bytes = Array(trimmed.utf8)
        guard let first = bytes.first, let last = bytes.last, bytes.count >= 3,
              first == UInt8(ascii: "[") || first == UInt8(ascii: "("),
              last == UInt8(ascii: "]") || last == UInt8(ascii: ")") else { return nil }
        guard let (lower, afterLower) = rangeBound(bytes, from: 1, end: bytes.count - 1),
              afterLower < bytes.count - 1, bytes[afterLower] == UInt8(ascii: ","),
              let (upper, afterUpper) = rangeBound(bytes, from: afterLower + 1, end: bytes.count - 1),
              afterUpper == bytes.count - 1 else { return nil }
        return Range(isEmpty: false, lower: lower, upper: upper, lowerInclusive: first == UInt8(ascii: "["),
                     upperInclusive: last == UInt8(ascii: "]"))
    }

    /// One bound: quoted (escapes undone), plain, or nothing (unbounded).
    private static func rangeBound(_ bytes: [UInt8], from start: Int, end: Int) -> (String?, Int)? {
        var index = start
        guard index < end else { return (nil, index) }
        if bytes[index] == UInt8(ascii: ",") { return (nil, index) }
        var value: [UInt8] = []
        var inQuotes = false
        while index < end {
            let byte = bytes[index]
            if byte == backslash {
                guard index + 1 < end else { return nil }
                value.append(bytes[index + 1])
                index += 2
                continue
            }
            if byte == quote {
                // "" inside quotes is a quote.
                if inQuotes, index + 1 < end, bytes[index + 1] == quote {
                    value.append(quote)
                    index += 2
                    continue
                }
                inQuotes.toggle()
                index += 1
                continue
            }
            if !inQuotes, byte == UInt8(ascii: ",") { break }
            value.append(byte)
            index += 1
        }
        return inQuotes ? nil : (String(decoding: value, as: UTF8.self), index)
    }

    /// A multirange's ranges: "{[1,3),[5,7)}", "{}".
    static func multirange(_ text: String) -> [Range]? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}") else { return nil }
        let body = trimmed.dropFirst().dropLast()
        var ranges: [Range] = []
        var current = ""
        var inQuotes = false
        var escaped = false
        for character in body {
            if escaped {
                escaped = false
                current.append(character)
                continue
            }
            if character == "\\" { escaped = true }
            if character == "\"" { inQuotes.toggle() }
            if !inQuotes, character == ",", current.last == ")" || current.last == "]" {
                guard let range = range(current) else { return nil }
                ranges.append(range)
                current = ""
                continue
            }
            current.append(character)
        }
        let rest = current.trimmingCharacters(in: .whitespaces)
        if !rest.isEmpty {
            guard let range = range(rest) else { return nil }
            ranges.append(range)
        }
        return ranges
    }
}
