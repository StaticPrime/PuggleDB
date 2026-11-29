import Foundation

// MARK: Parsing and layout

extension RedisJSONNode {
    /// Reads JSON text (RFC 8259) into a tree: numbers keep their exact text, objects their order and duplicate keys.
    /// Throws, with the line and column, when the text isn’t JSON or nests deeper than `maxDepth`.
    public static func parse(_ text: String) throws(RedisFormatError) -> RedisJSONNode {
        try parse(Array(text.utf8), format: .json, allowingNonFinite: false)
    }

    /// Reads JSON text into a tree, saying `format` in errors. `allowingNonFinite` also reads `NaN`, `Infinity` and
    /// `-Infinity` as numbers, the way the binary formats’ texts write the floats JSON can’t.
    static func parse(_ utf8: [UInt8], format: RedisValueFormat, allowingNonFinite: Bool) throws(RedisFormatError) -> RedisJSONNode {
        let scanner = RedisJSONNodeScanner(bytes: utf8, format: format, allowsNonFinite: allowingNonFinite)
        return scanner.tree(try scanner.tokens())
    }

    /// JSON text laid out again without changing a single token: strings keep their escapes as written, numbers their
    /// digits, objects their order and duplicate keys. An `indent` of 0 writes it compactly, with no spaces; otherwise a
    /// member or element goes on each line, indented by `indent` spaces a level. Throws when the text isn’t JSON.
    public static func layout(_ text: String, indent: Int) throws(RedisFormatError) -> String {
        let scanner = RedisJSONNodeScanner(bytes: Array(text.utf8), format: .json, allowsNonFinite: false)
        return scanner.layout(try scanner.tokens(), indent: indent)
    }
}

/// Reads JSON text token by token, checking the grammar as it goes, so the tokens can become a tree or be laid out
/// again exactly as written. Nothing here recurses, so no text can exhaust the stack.
struct RedisJSONNodeScanner {
    enum Kind: Equatable {
        case beginObject, endObject, beginArray, endArray, colon, comma
        /// An object member’s name.
        case key
        case string, number, literalTrue, literalFalse, literalNull
    }

    struct Token {
        var kind: Kind
        /// The token’s bytes in the text, quotes included for strings.
        var range: Range<Int>
    }

    let bytes: [UInt8]
    let format: RedisValueFormat
    let allowsNonFinite: Bool

    // MARK: Tokens

    /// What a container expects next.
    private enum Expect { case value, valueOrEnd, key, keyOrEnd, colon, commaOrEnd }

    /// The text’s tokens, or the first problem with it.
    func tokens() throws(RedisFormatError) -> [Token] {
        var tokens: [Token] = []
        tokens.reserveCapacity(bytes.count / 4)
        var containers: [Bool] = [] // true for an object
        var expect = Expect.value
        var isDone = false
        var index = 0

        func problem(_ reason: String, at offset: Int) -> RedisFormatError {
            RedisFormatError(format: format, reason: reason, position: RedisFormatError.Position(bytes, offset: offset))
        }

        func afterValue() {
            if containers.isEmpty {
                isDone = true
            } else {
                expect = .commaOrEnd
            }
        }

        while true {
            while index < bytes.count, Self.isSpace(bytes[index]) { index += 1 }
            guard index < bytes.count else { break }
            if isDone { throw problem("there’s more after the end of the value", at: index) }
            let byte = bytes[index]
            switch byte {
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                guard expect == .value || expect == .valueOrEnd else { throw misplaced(expect, at: index, problem) }
                guard containers.count < RedisJSONNode.maxDepth else {
                    throw problem("it nests deeper than \(RedisJSONNode.maxDepth) levels", at: index)
                }
                let isObject = byte == UInt8(ascii: "{")
                containers.append(isObject)
                tokens.append(Token(kind: isObject ? .beginObject : .beginArray, range: index..<(index + 1)))
                expect = isObject ? .keyOrEnd : .valueOrEnd
                index += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                let isObject = byte == UInt8(ascii: "}")
                guard let top = containers.last, top == isObject else {
                    throw problem(isObject ? "a } doesn’t belong here" : "a ] doesn’t belong here", at: index)
                }
                let fits = isObject ? expect == .keyOrEnd || expect == .commaOrEnd : expect == .valueOrEnd || expect == .commaOrEnd
                guard fits else { throw misplaced(expect, at: index, problem) }
                containers.removeLast()
                tokens.append(Token(kind: isObject ? .endObject : .endArray, range: index..<(index + 1)))
                index += 1
                afterValue()
            case UInt8(ascii: ":"):
                guard expect == .colon else { throw problem("a colon doesn’t belong here", at: index) }
                tokens.append(Token(kind: .colon, range: index..<(index + 1)))
                expect = .value
                index += 1
            case UInt8(ascii: ","):
                guard expect == .commaOrEnd, let top = containers.last else { throw problem("a comma doesn’t belong here", at: index) }
                tokens.append(Token(kind: .comma, range: index..<(index + 1)))
                expect = top ? .key : .value
                index += 1
            case UInt8(ascii: "\""):
                let isKey = expect == .key || expect == .keyOrEnd
                guard isKey || expect == .value || expect == .valueOrEnd else { throw misplaced(expect, at: index, problem) }
                let end = try scanString(from: index, problem)
                tokens.append(Token(kind: isKey ? .key : .string, range: index..<end))
                index = end
                if isKey {
                    expect = .colon
                } else {
                    afterValue()
                }
            default:
                guard expect == .value || expect == .valueOrEnd else { throw misplaced(expect, at: index, problem) }
                guard let (kind, end) = scanScalar(from: index) else {
                    throw problem("a value must be a string, number, object, array, true, false or null", at: index)
                }
                tokens.append(Token(kind: kind, range: index..<end))
                index = end
                afterValue()
            }
        }
        if !containers.isEmpty { throw problem("it ends before its brackets close", at: bytes.count) }
        if !isDone { throw problem("it’s empty", at: bytes.count) }
        return tokens
    }

    private func misplaced(_ expect: Expect, at index: Int, _ problem: (String, Int) -> RedisFormatError) -> RedisFormatError {
        switch expect {
        case .key, .keyOrEnd: problem("a property name must be a string in double quotes", index)
        case .colon: problem("a colon must follow a property name", index)
        case .commaOrEnd: problem("a comma or a closing bracket must come next", index)
        case .value, .valueOrEnd: problem("a value must come next", index)
        }
    }

    static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    /// The index after a string’s closing quote.
    private func scanString(from start: Int, _ problem: (String, Int) -> RedisFormatError) throws(RedisFormatError) -> Int {
        var index = start + 1
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") { return index + 1 }
            if byte < 0x20 { throw problem("a control character in a string must be escaped", index) }
            if byte == UInt8(ascii: "\\") {
                guard index + 1 < bytes.count else { break }
                switch bytes[index + 1] {
                case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"), UInt8(ascii: "b"), UInt8(ascii: "f"), UInt8(ascii: "n"),
                     UInt8(ascii: "r"), UInt8(ascii: "t"):
                    index += 2
                case UInt8(ascii: "u"):
                    guard index + 5 < bytes.count, (2...5).allSatisfy({ RedisTextEscaping.hexValue(bytes[index + $0]) != nil }) else {
                        throw problem("\\u must be followed by four hexadecimal digits", index)
                    }
                    index += 6
                default:
                    throw problem("a backslash in a string must start an escape JSON knows", index)
                }
                continue
            }
            index += 1
        }
        throw problem("a string isn’t closed", bytes.count)
    }

    /// A number or a word, and the index after it; nil when there’s neither.
    private func scanScalar(from start: Int) -> (Kind, Int)? {
        if let end = scanNumber(from: start) { return (.number, end) }
        let words: [(String, Kind)] = [("true", .literalTrue), ("false", .literalFalse), ("null", .literalNull)]
            + (allowsNonFinite ? [("NaN", .number), ("Infinity", .number), ("-Infinity", .number)] : [])
        for (word, kind) in words {
            let utf8 = Array(word.utf8)
            let end = start + utf8.count
            guard end <= bytes.count, bytes[start..<end].elementsEqual(utf8), endsToken(at: end) else { continue }
            return (kind, end)
        }
        return nil
    }

    /// The index after a number: -?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?
    private func scanNumber(from start: Int) -> Int? {
        var index = start
        func isDigit(_ i: Int) -> Bool { i < bytes.count && bytes[i] >= UInt8(ascii: "0") && bytes[i] <= UInt8(ascii: "9") }
        if index < bytes.count, bytes[index] == UInt8(ascii: "-") { index += 1 }
        guard isDigit(index) else { return nil }
        if bytes[index] == UInt8(ascii: "0") {
            index += 1
        } else {
            while isDigit(index) { index += 1 }
        }
        if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
            index += 1
            guard isDigit(index) else { return nil }
            while isDigit(index) { index += 1 }
        }
        if index < bytes.count, bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E") {
            index += 1
            if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") { index += 1 }
            guard isDigit(index) else { return nil }
            while isDigit(index) { index += 1 }
        }
        return endsToken(at: index) ? index : nil
    }

    /// Whether a number or word may end here: at the end, at a space, or at punctuation.
    private func endsToken(at index: Int) -> Bool {
        guard index < bytes.count else { return true }
        let byte = bytes[index]
        return Self.isSpace(byte) || byte == UInt8(ascii: ",") || byte == UInt8(ascii: ":") || byte == UInt8(ascii: "]")
            || byte == UInt8(ascii: "}")
    }

    // MARK: Trees

    /// A container being built.
    private struct Frame {
        var isObject: Bool
        var members: [RedisJSONNode.Member] = []
        var elements: [RedisJSONNode] = []
        var key = ""
    }

    /// The tree checked tokens describe.
    func tree(_ tokens: [Token]) -> RedisJSONNode {
        var stack: [Frame] = []
        var result = RedisJSONNode.null
        func add(_ node: RedisJSONNode) {
            guard !stack.isEmpty else {
                result = node
                return
            }
            if stack[stack.count - 1].isObject {
                stack[stack.count - 1].members.append(RedisJSONNode.Member(stack[stack.count - 1].key, node))
            } else {
                stack[stack.count - 1].elements.append(node)
            }
        }
        for token in tokens {
            switch token.kind {
            case .beginObject: stack.append(Frame(isObject: true))
            case .beginArray: stack.append(Frame(isObject: false))
            case .endObject, .endArray:
                let frame = stack.removeLast()
                add(frame.isObject ? .object(frame.members) : .array(frame.elements))
            case .colon, .comma: break
            case .key: stack[stack.count - 1].key = string(in: token.range)
            case .string: add(.string(string(in: token.range)))
            case .number: add(.number(String(decoding: bytes[token.range], as: UTF8.self)))
            case .literalTrue: add(.bool(true))
            case .literalFalse: add(.bool(false))
            case .literalNull: add(.null)
            }
        }
        return result
    }

    /// A string token’s text with its escapes read; an escaped surrogate that isn’t part of a pair reads as U+FFFD.
    func string(in range: Range<Int>) -> String {
        let inner = (range.lowerBound + 1)..<(range.upperBound - 1)
        guard bytes[inner].contains(UInt8(ascii: "\\")) else { return String(decoding: bytes[inner], as: UTF8.self) }
        var result: [UInt8] = []
        result.reserveCapacity(inner.count)
        var index = inner.lowerBound
        func hex4(_ at: Int) -> UInt32 {
            (0..<4).reduce(UInt32(0)) { $0 << 4 | UInt32(RedisTextEscaping.hexValue(bytes[at + $1]) ?? 0) }
        }
        func append(_ scalar: Unicode.Scalar) {
            result.append(contentsOf: Array(String(Character(scalar)).utf8))
        }
        while index < inner.upperBound {
            let byte = bytes[index]
            guard byte == UInt8(ascii: "\\") else {
                result.append(byte)
                index += 1
                continue
            }
            let escape = bytes[index + 1]
            index += 2
            switch escape {
            case UInt8(ascii: "b"): result.append(0x08)
            case UInt8(ascii: "f"): result.append(0x0C)
            case UInt8(ascii: "n"): result.append(0x0A)
            case UInt8(ascii: "r"): result.append(0x0D)
            case UInt8(ascii: "t"): result.append(0x09)
            case UInt8(ascii: "u"):
                let unit = hex4(index)
                index += 4
                if (0xD800...0xDBFF).contains(unit), index + 5 < inner.upperBound, bytes[index] == UInt8(ascii: "\\"),
                   bytes[index + 1] == UInt8(ascii: "u"), case let low = hex4(index + 2), (0xDC00...0xDFFF).contains(low) {
                    index += 6
                    append(Unicode.Scalar(0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00)) ?? "\u{FFFD}")
                } else {
                    append(Unicode.Scalar(unit) ?? "\u{FFFD}")
                }
            default: result.append(escape)
            }
        }
        return String(decoding: result, as: UTF8.self)
    }

    // MARK: Layout

    /// The tokens written out again with new spacing and nothing else changed.
    func layout(_ tokens: [Token], indent: Int) -> String {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count + bytes.count / 2)
        var level = 0
        func newline() {
            guard indent > 0 else { return }
            output.append(0x0A)
            output.append(contentsOf: repeatElement(0x20, count: indent * level))
        }
        for (position, token) in tokens.enumerated() {
            switch token.kind {
            case .beginObject, .beginArray:
                output.append(token.kind == .beginObject ? UInt8(ascii: "{") : UInt8(ascii: "["))
                let next = position + 1 < tokens.count ? tokens[position + 1].kind : nil
                if next == .endObject || next == .endArray { continue }
                level += 1
                newline()
            case .endObject, .endArray:
                let previous = position > 0 ? tokens[position - 1].kind : nil
                if previous != .beginObject, previous != .beginArray {
                    level -= 1
                    newline()
                }
                output.append(token.kind == .endObject ? UInt8(ascii: "}") : UInt8(ascii: "]"))
            case .colon:
                output.append(UInt8(ascii: ":"))
                if indent > 0 { output.append(0x20) }
            case .comma:
                output.append(UInt8(ascii: ","))
                newline()
            default:
                output.append(contentsOf: bytes[token.range])
            }
        }
        return String(decoding: output, as: UTF8.self)
    }
}
