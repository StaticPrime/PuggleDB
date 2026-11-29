import Foundation

/// JSON text as a column holds it (PostgreSQL's `json` and `jsonb`, SQL Server's `json` and JSON in text), read token
/// by token so nothing changes on the way: numbers keep every digit, keys keep their order and duplicates. Checks it
/// the way PostgreSQL's parser does, and lays it out.
enum RelationalJSONText {
    enum Token: Equatable {
        case beginObject, endObject, beginArray, endArray, colon, comma
        /// A string, number, true, false or null, as its exact text.
        case scalar(Swift.Range<Int>)
    }

    /// Why text isn't JSON, and where (a 1-based character position).
    struct Problem: Error, Equatable {
        var reason: String
        var position: Int
    }

    /// The tokens of a JSON text, or why it isn't one. `forJSONB` also refuses what only `jsonb` refuses: `\u0000`
    /// and escapes of unpaired surrogates.
    static func tokens(_ bytes: [UInt8], forJSONB: Bool = false) -> Result<[Token], Problem> {
        var tokens: [Token] = []
        // What each open container expects next.
        enum Expect { case value, valueOrEnd, key, keyOrEnd, colon, commaOrEnd }
        var stack: [(isObject: Bool, expect: Expect)] = []
        var topLevelDone = false
        var index = 0

        func problem(_ reason: String, at byteIndex: Int) -> Result<[Token], Problem> {
            let position = String(decoding: bytes[..<min(byteIndex, bytes.count)], as: UTF8.self).count + 1
            return .failure(Problem(reason: reason, position: position))
        }

        while true {
            while index < bytes.count, isJSONSpace(bytes[index]) { index += 1 }
            guard index < bytes.count else { break }
            let byte = bytes[index]
            let expect = stack.last?.expect
            if topLevelDone { return problem("there’s more after the end of the value", at: index) }

            switch byte {
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                let isObject = byte == UInt8(ascii: "}")
                guard let top = stack.last, top.isObject == isObject,
                      top.expect == .commaOrEnd || top.expect == .valueOrEnd || top.expect == .keyOrEnd else {
                    return problem(isObject ? "a } doesn’t belong here" : "a ] doesn’t belong here", at: index)
                }
                stack.removeLast()
                tokens.append(isObject ? .endObject : .endArray)
                index += 1
                if stack.isEmpty {
                    topLevelDone = true
                } else {
                    stack[stack.count - 1].expect = .commaOrEnd
                }
            case UInt8(ascii: ","):
                guard let top = stack.last, top.expect == .commaOrEnd else { return problem("a comma doesn’t belong here", at: index) }
                stack[stack.count - 1].expect = top.isObject ? .key : .value
                tokens.append(.comma)
                index += 1
            case UInt8(ascii: ":"):
                guard expect == .colon else { return problem("a colon doesn’t belong here", at: index) }
                stack[stack.count - 1].expect = .value
                tokens.append(.colon)
                index += 1
            default:
                let isKey = expect == .key || expect == .keyOrEnd
                guard expect == nil || expect == .value || expect == .valueOrEnd || isKey else {
                    let reason = expect == .colon ? "a colon must follow a property name" : "a comma or a closing bracket must come next"
                    return problem(reason, at: index)
                }
                if byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[") {
                    guard !isKey else { return problem("a property name must be a string in double quotes", at: index) }
                    stack.append((byte == UInt8(ascii: "{"), byte == UInt8(ascii: "{") ? .keyOrEnd : .valueOrEnd))
                    tokens.append(byte == UInt8(ascii: "{") ? .beginObject : .beginArray)
                    index += 1
                    continue
                }
                let start = index
                if byte == UInt8(ascii: "\"") {
                    switch scanString(bytes, from: index, forJSONB: forJSONB) {
                    case .success(let end): index = end
                    case .failure(let failure): return problem(failure.reason, at: failure.position)
                    }
                } else {
                    guard !isKey else { return problem("a property name must be a string in double quotes", at: index) }
                    if let end = scanNumber(bytes, from: index) ?? scanWord(bytes, from: index) {
                        index = end
                    } else {
                        return problem("a value must be a string, number, object, array, true, false or null", at: index)
                    }
                }
                tokens.append(.scalar(start..<index))
                if isKey {
                    stack[stack.count - 1].expect = .colon
                } else if stack.isEmpty {
                    topLevelDone = true
                } else {
                    stack[stack.count - 1].expect = .commaOrEnd
                }
            }
        }
        if !stack.isEmpty { return problem("it ends before its brackets close", at: bytes.count) }
        if !topLevelDone { return problem("it’s empty", at: bytes.count) }
        return .success(tokens)
    }

    /// The JSON whitespace: space, tab, line feed and carriage return (and nothing else).
    static func isJSONSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private static let unpairedHigh = "a \\u escape of a high surrogate must be followed by a low one"
    private static let unpairedLow = "a \\u escape of a low surrogate must follow a high one"

    /// The index after a string's closing quote.
    private static func scanString(_ bytes: [UInt8], from start: Int, forJSONB: Bool) -> Result<Int, Problem> {
        var index = start + 1
        var pendingHighSurrogate = false
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") {
                if pendingHighSurrogate, forJSONB { return .failure(Problem(reason: unpairedHigh, position: index)) }
                return .success(index + 1)
            }
            if byte < 0x20 { return .failure(Problem(reason: "a control character in a string must be escaped", position: index)) }
            if byte == UInt8(ascii: "\\") {
                guard index + 1 < bytes.count else { break }
                let escape = bytes[index + 1]
                switch escape {
                case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"), UInt8(ascii: "b"), UInt8(ascii: "f"), UInt8(ascii: "n"),
                     UInt8(ascii: "r"), UInt8(ascii: "t"):
                    if pendingHighSurrogate, forJSONB { return .failure(Problem(reason: unpairedHigh, position: index)) }
                    pendingHighSurrogate = false
                    index += 2
                case UInt8(ascii: "u"):
                    guard index + 5 < bytes.count, let code = hexCode(bytes[(index + 2)..<(index + 6)]) else {
                        return .failure(Problem(reason: "\\u must be followed by four hexadecimal digits", position: index))
                    }
                    if forJSONB {
                        if code == 0 { return .failure(Problem(reason: "jsonb can’t hold \\u0000", position: index)) }
                        let isHigh = (0xD800...0xDBFF).contains(code)
                        let isLow = (0xDC00...0xDFFF).contains(code)
                        if isLow, !pendingHighSurrogate { return .failure(Problem(reason: unpairedLow, position: index)) }
                        if !isLow, pendingHighSurrogate { return .failure(Problem(reason: unpairedHigh, position: index)) }
                        pendingHighSurrogate = isHigh
                    }
                    index += 6
                default:
                    return .failure(Problem(reason: "\\\(Character(Unicode.Scalar(escape))) isn’t an escape JSON knows", position: index))
                }
                continue
            }
            if pendingHighSurrogate, forJSONB { return .failure(Problem(reason: unpairedHigh, position: index)) }
            index += 1
        }
        return .failure(Problem(reason: "a string isn’t closed", position: bytes.count))
    }

    private static func hexCode(_ bytes: ArraySlice<UInt8>) -> Int? {
        var code = 0
        for byte in bytes {
            guard let value = RelationalDecimalText.hexValue(byte) else { return nil }
            code = code * 16 + value
        }
        return code
    }

    /// The index after a number: -?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?
    private static func scanNumber(_ bytes: [UInt8], from start: Int) -> Int? {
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
        // A number runs into the next token only through punctuation or space.
        if index < bytes.count, !isJSONSpace(bytes[index]), !",:]}".utf8.contains(bytes[index]) { return nil }
        return index
    }

    /// The index after true, false or null.
    private static func scanWord(_ bytes: [UInt8], from start: Int) -> Int? {
        for word in ["true", "false", "null"] {
            let utf8 = Array(word.utf8)
            if bytes.count - start >= utf8.count, Array(bytes[start..<(start + utf8.count)]) == utf8 {
                let end = start + utf8.count
                if end < bytes.count, !isJSONSpace(bytes[end]), !",:]}".utf8.contains(bytes[end]) { return nil }
                return end
            }
        }
        return nil
    }

    // MARK: Layout

    /// The JSON on one line: spaces that hold a line break go (next to brackets, colons and commas) or become one
    /// space; everything else stays as it was written.
    static func oneLine(_ text: String) -> String {
        guard text.contains(where: \.isNewline) else { return text }
        let bytes = Array(text.utf8)
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        var inString = false
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if inString {
                result.append(byte)
                if byte == UInt8(ascii: "\\"), index + 1 < bytes.count {
                    result.append(bytes[index + 1])
                    index += 2
                    continue
                }
                if byte == UInt8(ascii: "\"") { inString = false }
                index += 1
                continue
            }
            if isJSONSpace(byte) {
                var end = index
                var breaksLine = false
                while end < bytes.count, isJSONSpace(bytes[end]) {
                    if bytes[end] == 0x0A || bytes[end] == 0x0D { breaksLine = true }
                    end += 1
                }
                if breaksLine {
                    let previous = result.last
                    let next = end < bytes.count ? bytes[end] : nil
                    let hugsPrevious = previous == nil || previous == UInt8(ascii: "{") || previous == UInt8(ascii: "[")
                    let hugsNext = next == nil || next == UInt8(ascii: "}") || next == UInt8(ascii: "]") || next == UInt8(ascii: ",")
                        || next == UInt8(ascii: ":")
                    if !hugsPrevious, !hugsNext { result.append(0x20) }
                } else {
                    result.append(contentsOf: bytes[index..<end])
                }
                index = end
                continue
            }
            if byte == UInt8(ascii: "\"") { inString = true }
            result.append(byte)
            index += 1
        }
        return String(decoding: result, as: UTF8.self)
    }

    /// The JSON laid out for reading: a member or element a line, indented two spaces, `"key": value`, and empty
    /// objects and arrays as `{}` and `[]`. Text that isn't JSON comes back as it was.
    static func pretty(_ text: String) -> String {
        let bytes = Array(text.utf8)
        guard case .success(let tokens) = tokens(bytes) else { return text }
        var output = ""
        var depth = 0
        func newline() {
            output += "\n" + String(repeating: "  ", count: depth)
        }
        for (position, token) in tokens.enumerated() {
            let next = position + 1 < tokens.count ? tokens[position + 1] : nil
            switch token {
            case .beginObject, .beginArray:
                output += token == .beginObject ? "{" : "["
                if next == .endObject || next == .endArray { continue }
                depth += 1
                newline()
            case .endObject, .endArray:
                let previous = position > 0 ? tokens[position - 1] : nil
                if previous != .beginObject, previous != .beginArray {
                    depth -= 1
                    newline()
                }
                output += token == .endObject ? "}" : "]"
            case .colon:
                output += ": "
            case .comma:
                output += ","
                newline()
            case .scalar(let range):
                output += String(decoding: bytes[range], as: UTF8.self)
            }
        }
        return output
    }
}
