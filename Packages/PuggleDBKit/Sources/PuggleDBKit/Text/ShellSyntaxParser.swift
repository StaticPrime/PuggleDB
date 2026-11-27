import Foundation

// swiftlint:disable file_length type_body_length

/// A recursive-descent parser for shell syntax and, in `.json` mode, strict Extended JSON.
///
/// Both modes interpret Extended JSON type wrappers (`{"$oid": …}`, `{"$numberLong": …}`, …) with
/// the strictness the BSON corpus demands; `.shell` adds single quotes, bare keys, trailing
/// commas, comments, regex literals and constructors (`ObjectId("…")`, `NumberLong(42)`, …).
/// Only `.json` reads Extended JSON v1's `{ $regex: "…", $options: "…" }` as a regex: shell
/// syntax and `.storedJSON` keep it the `$regex` query operator, as the shell does, because
/// `$elemMatch` accepts only that form. Typed shell syntax names each field once; Extended JSON
/// keeps a repeated name, which BSON allows.
struct ShellSyntaxParser {
    enum Mode {
        case shell
        /// Canonical, relaxed and legacy Extended JSON, as other tools write it.
        case json
        /// Extended JSON as `ExtendedJSON.canonicalString` writes it, such as a saved query:
        /// `.json` without Extended JSON v1's `$regex`/`$options` regex. That writer always writes
        /// a regex as `$regularExpression`, so the pair can only be the `$regex` query operator.
        case storedJSON
        /// Strict JSON without type-wrapper interpretation, for comparing Extended JSON structurally.
        case rawJSON
    }

    /// A parsed value plus whether it was written as an object literal, which some wrappers need
    /// to know: `{"$date": {"$numberLong": "1"}}` is valid, `{"$date": 1}` is not.
    private struct Parsed {
        var value: BSONValue
        var wasObject = false
        var start: Int
        var end: Int
        /// The documents and arrays down this value's deepest path, as BSON counts them
        /// (`BSONNesting`): a wrapper's `{ … }` or Timestamp's `{ t, i }` isn't one.
        var deepest: LevelChain?
    }

    /// A document or array and the deepest path of levels below it, outermost first. A class, so
    /// each level shares the path below it instead of copying it.
    private final class LevelChain {
        let start: Int
        /// What to say if this is the first level too deep.
        let message: String
        let next: LevelChain?
        /// Levels from this one down, itself included.
        let count: Int

        init(start: Int, message: String, next: LevelChain?) {
            self.start = start
            self.message = message
            self.next = next
            count = 1 + (next?.count ?? 0)
        }
    }

    /// Where a `{` or `[` is, and what a recursion-limit error says if it's the first too deep.
    private struct TextLevel {
        var start: Int
        var message: String
    }

    private struct Field {
        var key: String
        var parsed: Parsed
    }

    private let text: String
    private let bytes: [UInt8]
    private let mode: Mode
    private var index = 0
    /// `{` and `[` around the current position, wrappers' included.
    private var openLevels = 0
    /// The outermost `{` or `[` on the current path past `BSONNesting.maxLevels`, which a
    /// recursion-limit error points at, since that's where the text first went too deep.
    private var firstTooDeep: TextLevel?
    /// Every nested `{`, `[` and call, constructors included.
    private var nesting = 0
    /// Bounds the recursion, constructors and wrappers included: twice the BSON limit. Even
    /// 100 levels need the main actor's 8 MB stack in a debug build: a 512 KB worker thread
    /// overflows at about 80.
    private static let maxNesting = 2 * BSONNesting.maxLevels

    init(_ text: String, mode: Mode) {
        self.text = text
        self.bytes = Array(text.utf8)
        self.mode = mode
    }

    // MARK: Entry points

    mutating func parseTopLevelDocument() throws(ShellSyntaxError) -> BSONDocument {
        skipTrivia()
        guard peek == UInt8(ascii: "{") else {
            throw failure(index < bytes.count ? "expected a document that starts with {" : "expected a document, like { status: \"shipped\" }")
        }
        let start = index
        let parsed = try parseValue()
        try checkLevels(parsed)
        try expectEnd()
        guard case .document(let document) = parsed.value else {
            throw failure("expected a document, not a single \(Self.typeDescription(parsed.value)) value", at: start)
        }
        return document
    }

    mutating func parseTopLevelValue() throws(ShellSyntaxError) -> BSONValue {
        let parsed = try parseValue()
        try checkLevels(parsed)
        try expectEnd()
        return parsed.value
    }

    /// Refuses a value nesting more than `BSONNesting.maxLevels` levels, at the first one too deep.
    private func checkLevels(_ parsed: Parsed) throws(ShellSyntaxError) {
        var level = parsed.deepest
        for _ in 0..<BSONNesting.maxLevels { level = level?.next }
        if let level { throw failure(level.message, at: level.start) }
    }

    private mutating func expectEnd() throws(ShellSyntaxError) {
        skipTrivia()
        guard index == bytes.count else {
            throw failure("unexpected text after the end of the value")
        }
    }

    // MARK: Values

    private mutating func parseValue() throws(ShellSyntaxError) -> Parsed {
        skipTrivia()
        guard let byte = peek else { throw failure("the text ends before a value") }
        let start = index
        switch byte {
        case UInt8(ascii: "{"):
            return try parseObject()
        case UInt8(ascii: "["):
            return try parseArray()
        case UInt8(ascii: "\""):
            return Parsed(value: .string(try parseString()), start: start, end: index)
        case UInt8(ascii: "'") where mode == .shell:
            return Parsed(value: .string(try parseString()), start: start, end: index)
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"):
            return Parsed(value: try parseNumber(), start: start, end: index)
        case UInt8(ascii: "+") where mode == .shell, UInt8(ascii: ".") where mode == .shell:
            return Parsed(value: try parseNumber(), start: start, end: index)
        case UInt8(ascii: "/") where mode == .shell:
            return Parsed(value: .regex(try parseRegexLiteral()), start: start, end: index)
        default:
            if atIdentifierStart {
                return try parseWord()
            }
            throw failure("unexpected \(describe(at: index))")
        }
    }

    private mutating func parseObject() throws(ShellSyntaxError) -> Parsed {
        let start = index
        index += 1
        let (level, ownsFirstTooDeep) = enterLevel(at: start, message: "documents are nested too deeply")
        defer { leaveLevel(owningFirstTooDeep: ownsFirstTooDeep) }
        try checkNesting(at: start, message: level.message)

        var fields: [Field] = []
        // By UTF-8 bytes, as BSON compares names: "é" and "e\u{301}" are two fields.
        var names: Set<[UInt8]> = []
        skipTrivia()
        if consume("}") {
            return objectParsed(try objectValue(fields, at: start), level: level, fields: fields)
        }
        while true {
            skipTrivia()
            let keyStart = index
            let key = try parseKey()
            let keyEnd = index
            guard !key.utf8.contains(0) else { throw failure("field names can't contain a null character", at: keyStart) }
            skipTrivia()
            guard consume(":") else {
                if let name = unquotedWord(from: keyStart, wordEnd: keyEnd) {
                    throw failure("this field name needs quotes, like \(ShellSyntaxFormatter.quoted(name))", at: keyStart)
                }
                throw failure(peek == nil ? "the text ends after the field name \(key)" : "expected : after the field name \(key)")
            }
            // The server would AND a repeated name's conditions, where the shell keeps the last one,
            // so typed text says which it is instead of guessing.
            if mode == .shell, !names.insert(Array(key.utf8)).inserted {
                throw failure("\(ShellSyntaxFormatter.key(key)) appears twice", at: keyStart)
            }
            fields.append(Field(key: key, parsed: try parseValue()))
            skipTrivia()
            if consume(",") {
                skipTrivia()
                if mode == .shell, consume("}") { break }
                continue
            }
            if consume("}") { break }
            throw failure(peek == nil ? "missing a closing }" : "expected , or } after a value")
        }
        return objectParsed(try objectValue(fields, at: start), level: level, fields: fields)
    }

    private func objectParsed(_ value: BSONValue, level: TextLevel, fields: [Field]) -> Parsed {
        let deepest = Self.deepest(value, level: level, children: fields.map(\.parsed))
        return Parsed(value: value, wasObject: true, start: level.start, end: index, deepest: deepest)
    }

    private func objectValue(_ fields: [Field], at start: Int) throws(ShellSyntaxError) -> BSONValue {
        guard mode != .rawJSON else {
            return .document(BSONDocument(elements: fields.map { BSONElement(key: $0.key, value: $0.parsed.value) }))
        }
        return try interpret(fields, at: start)
    }

    private mutating func parseArray() throws(ShellSyntaxError) -> Parsed {
        let start = index
        index += 1
        let (level, ownsFirstTooDeep) = enterLevel(at: start, message: "arrays are nested too deeply")
        defer { leaveLevel(owningFirstTooDeep: ownsFirstTooDeep) }
        try checkNesting(at: start, message: level.message)

        var elements: [Parsed] = []
        skipTrivia()
        if consume("]") { return arrayParsed(elements, level: level) }
        while true {
            elements.append(try parseValue())
            skipTrivia()
            if consume(",") {
                skipTrivia()
                if mode == .shell, consume("]") { break }
                continue
            }
            if consume("]") { break }
            throw failure(peek == nil ? "missing a closing ]" : "expected , or ] after a value")
        }
        return arrayParsed(elements, level: level)
    }

    private func arrayParsed(_ elements: [Parsed], level: TextLevel) -> Parsed {
        let value = BSONValue.array(elements.map(\.value))
        return Parsed(value: value, start: level.start, end: index, deepest: Self.deepest(value, level: level, children: elements))
    }

    private mutating func parseKey() throws(ShellSyntaxError) -> String {
        guard let byte = peek else { throw failure("missing a closing }") }
        if byte == UInt8(ascii: "\"") { return try parseString() }
        if mode == .shell {
            if byte == UInt8(ascii: "'") { return try parseString() }
            if atIdentifierStart { return readIdentifier() }
            if Self.isDigit(byte) {
                let start = index
                while let next = peek, Self.isDigit(next) { index += 1 }
                return String(decoding: bytes[start..<index], as: UTF8.self)
            }
        }
        throw failure(mode != .shell ? "field names must be in double quotes" : "expected a field name")
    }

    // MARK: Strings

    private mutating func parseString() throws(ShellSyntaxError) -> String {
        let quote = bytes[index]
        let start = index
        index += 1
        var output: [UInt8] = []
        while true {
            guard index < bytes.count else { throw failure("this string is missing its closing quote", at: start) }
            let byte = bytes[index]
            if byte == quote {
                index += 1
                return String(decoding: output, as: UTF8.self)
            }
            if byte == UInt8(ascii: "\\") {
                try parseEscape(into: &output)
                continue
            }
            if byte < 0x20 {
                if byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") {
                    throw failure("a string can't continue onto the next line; write \\n instead", at: start)
                }
                throw failure("control characters in strings must be escaped, like \\t")
            }
            output.append(byte)
            index += 1
        }
    }

    private mutating func parseEscape(into output: inout [UInt8]) throws(ShellSyntaxError) {
        let escapeStart = index
        index += 1
        guard let byte = peek else { throw failure("this string ends in the middle of an escape", at: escapeStart) }
        index += 1
        func append(_ scalar: Unicode.Scalar) { output.append(contentsOf: String(scalar).utf8) }
        switch byte {
        case UInt8(ascii: "\""): append("\"")
        case UInt8(ascii: "\\"): append("\\")
        case UInt8(ascii: "/"): append("/")
        case UInt8(ascii: "b"): append("\u{08}")
        case UInt8(ascii: "f"): append("\u{0C}")
        case UInt8(ascii: "n"): append("\n")
        case UInt8(ascii: "r"): append("\r")
        case UInt8(ascii: "t"): append("\t")
        case UInt8(ascii: "u"):
            append(try parseUnicodeEscape(escapeStart: escapeStart))
        case UInt8(ascii: "'") where mode == .shell: append("'")
        case UInt8(ascii: "v") where mode == .shell: append("\u{0B}")
        case UInt8(ascii: "0") where mode == .shell && !(peek.map(Self.isDigit) ?? false): append("\u{0}")
        case UInt8(ascii: "x") where mode == .shell:
            guard let value = readHexDigits(2), let scalar = Unicode.Scalar(value) else {
                throw failure("\\x needs two hex digits, like \\x41", at: escapeStart)
            }
            append(scalar)
        case UInt8(ascii: "\n") where mode == .shell:
            break
        default:
            guard mode == .shell else { throw failure("unknown escape \\\(describeByte(byte))", at: escapeStart) }
            // JavaScript treats an unknown escape as the character itself. Back up so a
            // multi-byte UTF-8 character is copied whole.
            index -= 1
            let characterStart = index
            index += 1
            while let next = peek, next & 0xC0 == 0x80 { index += 1 }
            output.append(contentsOf: bytes[characterStart..<index])
        }
    }

    /// `\uXXXX` (with surrogate pairs) or, in shell syntax, `\u{X…}`.
    private mutating func parseUnicodeEscape(escapeStart: Int) throws(ShellSyntaxError) -> Unicode.Scalar {
        if mode == .shell, consume("{") {
            let start = index
            while let next = peek, Self.hexValue(next) != nil { index += 1 }
            guard index > start, index - start <= 6, consume("}"),
                  let value = UInt32(String(decoding: bytes[start..<index - 1], as: UTF8.self), radix: 16),
                  let scalar = Unicode.Scalar(value)
            else { throw failure("\\u{…} needs a valid code point, like \\u{1F600}", at: escapeStart) }
            return scalar
        }
        guard let first = readHexDigits(4) else { throw failure("\\u needs four hex digits, like \\u00e9", at: escapeStart) }
        if (0xD800...0xDBFF).contains(first) {
            guard consume("\\"), consume("u"), let second = readHexDigits(4), (0xDC00...0xDFFF).contains(second) else {
                throw failure("this \\u escape is half of a surrogate pair with no second half", at: escapeStart)
            }
            let combined = 0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)
            guard let scalar = Unicode.Scalar(combined) else { throw failure("invalid \\u escape", at: escapeStart) }
            return scalar
        }
        guard let scalar = Unicode.Scalar(first) else {
            throw failure("this \\u escape is half of a surrogate pair with no first half", at: escapeStart)
        }
        return scalar
    }

    private mutating func readHexDigits(_ count: Int) -> UInt32? {
        guard index + count <= bytes.count else { return nil }
        var value: UInt32 = 0
        for offset in 0..<count {
            guard let digit = Self.hexValue(bytes[index + offset]) else { return nil }
            value = value << 4 | UInt32(digit)
        }
        index += count
        return value
    }

    // MARK: Numbers

    private mutating func parseNumber() throws(ShellSyntaxError) -> BSONValue {
        let start = index
        if peek == UInt8(ascii: "-") || peek == UInt8(ascii: "+") { index += 1 }
        let isNegative = bytes[start] == UInt8(ascii: "-")
        if mode == .shell, atIdentifierStart {
            let word = readIdentifier()
            if word == "Infinity" { return .double(isNegative ? -.infinity : .infinity) }
            throw failure("expected a number after \(describeByte(bytes[start]))", at: start)
        }
        try scanIntegerPart(numberStart: start)
        let hasFraction = try scanFraction()
        let hasExponent = try scanExponent()
        let isInteger = !hasFraction && !hasExponent
        let lexeme = String(decoding: bytes[start..<index], as: UTF8.self)
        guard lexeme.contains(where: \.isNumber) else { throw failure("expected a number", at: start) }
        if isInteger {
            if let value = Int32(lexeme) { return .int32(value) }
            if let value = Int64(lexeme) { return .int64(value) }
            // Past Int64 the Extended JSON rules say Double, even though that loses precision.
        }
        guard let double = Double(lexeme) else { throw failure("\(lexeme) isn't a valid number", at: start) }
        return .double(double)
    }

    /// `0`, or digits without a leading zero; shell syntax may skip straight to `.5`.
    private mutating func scanIntegerPart(numberStart: Int) throws(ShellSyntaxError) {
        if consume("0") {
            if let next = peek, Self.isDigit(next) { throw failure("numbers can't start with 0, like 07", at: numberStart) }
        } else if let next = peek, Self.isDigit(next) {
            skipDigits()
        } else if !(mode == .shell && peek == UInt8(ascii: ".")) {
            throw failure("expected a digit", at: index)
        }
    }

    /// `.digits`; JSON requires at least one digit after the point.
    private mutating func scanFraction() throws(ShellSyntaxError) -> Bool {
        guard consume(".") else { return false }
        let fractionStart = index
        skipDigits()
        if index == fractionStart, mode != .shell { throw failure("expected a digit after the decimal point") }
        return true
    }

    /// `e`/`E`, an optional sign and at least one digit.
    private mutating func scanExponent() throws(ShellSyntaxError) -> Bool {
        guard consume("e") || consume("E") else { return false }
        if !consume("+") { _ = consume("-") }
        let exponentStart = index
        skipDigits()
        guard index > exponentStart else { throw failure("expected digits after the exponent e") }
        return true
    }

    private mutating func skipDigits() {
        while let digit = peek, Self.isDigit(digit) { index += 1 }
    }

    // MARK: Regex literals

    private mutating func parseRegexLiteral() throws(ShellSyntaxError) -> BSONRegex {
        let start = index
        index += 1
        let bodyStart = index
        var inClass = false
        while true {
            guard let byte = peek, byte != UInt8(ascii: "\n"), byte != UInt8(ascii: "\r") else {
                throw failure("this regex is missing its closing /", at: start)
            }
            if byte == UInt8(ascii: "\\") {
                index += 2
                continue
            }
            if byte == UInt8(ascii: "[") { inClass = true }
            if byte == UInt8(ascii: "]") { inClass = false }
            if byte == UInt8(ascii: "/"), !inClass { break }
            index += 1
        }
        guard index <= bytes.count else { throw failure("this regex is missing its closing /", at: start) }
        let pattern = String(decoding: bytes[bodyStart..<index], as: UTF8.self)
        index += 1
        let flagsStart = index
        let flags = readIdentifier()
        return try makeRegex(pattern: pattern, options: flags, at: flagsStart)
    }

    /// The flags MongoDB supports. Literals and `RegExp(…)` refuse others, which are usually typos
    /// (`/x/g`); `BSONRegExp(…)` takes any options BSON can store.
    static let regexFlags: Set<Character> = ["i", "l", "m", "s", "u", "x"]

    private func makeRegex(pattern: String, options: String, anyOptions: Bool = false, at offset: Int) throws(ShellSyntaxError) -> BSONRegex {
        guard !pattern.utf8.contains(0) else { throw failure("a regex pattern can't contain a null character", at: offset) }
        guard !options.utf8.contains(0) else { throw failure("regex options can't contain a null character", at: offset) }
        if mode == .shell, !anyOptions, let bad = options.first(where: { !Self.regexFlags.contains($0) }) {
            throw failure("MongoDB regexes don't support the \(bad) flag; use i, m, s, u, x or l", at: offset)
        }
        return BSONRegex(pattern: pattern, options: options)
    }

    // MARK: Words and constructors

    private mutating func parseWord() throws(ShellSyntaxError) -> Parsed {
        let start = index
        var name = readIdentifier()
        let literal: BSONValue? = switch name {
        case "true": .bool(true)
        case "false": .bool(false)
        case "null": .null
        default: nil
        }
        if let literal { return Parsed(value: literal, start: start, end: index) }
        guard mode == .shell else {
            throw failure("unexpected word \(name); Extended JSON only allows true, false and null here", at: start)
        }

        var usesNew = false
        if name == "new" {
            skipTrivia()
            guard atIdentifierStart else { throw failure("expected a type after new", at: start) }
            name = readIdentifier()
            usesNew = true
        }
        let afterName = index
        skipTrivia()
        guard consume("(") else {
            index = afterName
            let value: BSONValue? = switch name {
            case "undefined": .undefined
            case "NaN": .double(.nan)
            case "Infinity": .double(.infinity)
            case "MinKey": .minKey
            case "MaxKey": .maxKey
            default: nil
            }
            guard let value, !usesNew else {
                let word = usesNew ? name : unquotedWord(from: start, wordEnd: afterName) ?? name
                throw failure("string values need quotes, like \(ShellSyntaxFormatter.quoted(word))", at: start)
            }
            return Parsed(value: value, start: start, end: index)
        }
        // A call is one BSON value, not a level, but it still recurses: 10,000 nested
        // NumberLong( would otherwise overflow the stack.
        nesting += 1
        defer { nesting -= 1 }
        try checkNesting(at: start, message: "\(name)(…) is nested too deeply")
        let arguments = try parseArguments(for: name)
        let value = try construct(name, arguments: arguments, usesNew: usesNew, at: start)
        // DBRef(…) makes a document, so it's a level; Code(…)'s scope is one; others are none.
        let level = TextLevel(start: start, message: "documents are nested too deeply")
        return Parsed(value: value, start: start, end: index, deepest: Self.deepest(value, level: level, children: arguments))
    }

    private mutating func parseArguments(for name: String) throws(ShellSyntaxError) -> [Parsed] {
        var arguments: [Parsed] = []
        skipTrivia()
        if consume(")") { return arguments }
        while true {
            arguments.append(try parseValue())
            skipTrivia()
            if consume(",") {
                skipTrivia()
                if consume(")") { break }
                continue
            }
            if consume(")") { break }
            throw failure(peek == nil ? "\(name)( is missing its closing )" : "expected , or ) in \(name)(…)")
        }
        return arguments
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func construct(_ name: String, arguments: [Parsed], usesNew: Bool, at start: Int) throws(ShellSyntaxError) -> BSONValue {
        func fail(_ message: String) -> ShellSyntaxError { failure(message, at: start) }
        func string(_ position: Int) -> String? {
            guard position < arguments.count, case .string(let value) = arguments[position].value else { return nil }
            return value
        }
        func raw(_ position: Int) -> String {
            String(decoding: bytes[arguments[position].start..<arguments[position].end], as: UTF8.self)
        }

        switch name {
        case "ObjectId", "ObjectID":
            guard arguments.count == 1, let hex = string(0), let id = ObjectId(hex: hex) else {
                throw fail("ObjectId needs 24 hex digits, like ObjectId(\"66f1c0a2e4b0c9a1d2f3e4a5\")")
            }
            return .objectId(id)

        case "ISODate", "Date":
            if name == "Date", !usesNew { throw fail("use ISODate(\"…\") or new Date(…) for a date") }
            guard arguments.count == 1 else { throw fail("\(name) needs a date, like ISODate(\"2026-09-30T12:00:00Z\")") }
            if let text = string(0) {
                guard let date = BSONDate(iso8601: text) else {
                    throw fail("\(name) needs a date like \"2026-09-30T12:00:00Z\", not \"\(text)\"")
                }
                return .date(date)
            }
            if name == "Date", let milliseconds = Self.integer(arguments[0].value) {
                return .date(BSONDate(millisecondsSinceEpoch: milliseconds))
            }
            throw fail("\(name) needs a date, like ISODate(\"2026-09-30T12:00:00Z\")")

        case "NumberInt", "Int32":
            guard arguments.count == 1 else { throw fail("\(name) needs one whole number, like \(name)(42)") }
            let integer = string(0).flatMap { Int64($0) } ?? Self.integer(arguments[0].value)
            guard let integer, let value = Int32(exactly: integer) else {
                throw fail("\(name) needs a whole number between -2,147,483,648 and 2,147,483,647")
            }
            return .int32(value)

        case "NumberLong", "Long":
            guard arguments.count == 1 else { throw fail("\(name) needs one whole number, like \(name)(42)") }
            let integer = string(0).flatMap { Int64($0) } ?? Self.integer(arguments[0].value)
            guard let integer else { throw fail("\(name) needs a whole number that fits in 64 bits") }
            return .int64(integer)

        case "NumberDecimal", "Decimal128":
            guard arguments.count == 1 else { throw fail("\(name) needs one number, like \(name)(\"9.99\")") }
            let digits: String
            switch arguments[0].value {
            case .string(let text): digits = text
            case .int32, .int64, .double: digits = raw(0)
            default: throw fail("\(name) needs a number, like \(name)(\"9.99\")")
            }
            do {
                return .decimal128(try Decimal128(parsing: digits))
            } catch {
                throw fail(Self.decimalMessage(error, name: name, digits: digits))
            }

        case "Double":
            guard arguments.count == 1, let double = Self.double(arguments[0].value) else {
                throw fail("Double needs one number, like Double(42)")
            }
            return .double(double)

        case "Timestamp":
            if arguments.count == 2, let seconds = Self.uint32(arguments[0].value), let increment = Self.uint32(arguments[1].value) {
                return .timestamp(BSONTimestamp(seconds: seconds, increment: increment))
            }
            if arguments.count == 1, case .document(let document) = arguments[0].value, document.count == 2,
               let seconds = document["t"].flatMap(Self.uint32), let increment = document["i"].flatMap(Self.uint32) {
                return .timestamp(BSONTimestamp(seconds: seconds, increment: increment))
            }
            throw fail("Timestamp needs seconds and an increment, like Timestamp({ t: 1727712000, i: 1 })")

        case "BinData":
            guard arguments.count == 2, let subtype = Self.integer(arguments[0].value).flatMap(UInt8.init(exactly:)),
                  let base64 = string(1), let data = Self.base64Data(base64)
            else { throw fail("BinData needs a subtype and base64 text, like BinData(0, \"AQID\")") }
            return .binary(BSONBinary(subtype: subtype, data: data))

        case "HexData":
            guard arguments.count == 2, let subtype = Self.integer(arguments[0].value).flatMap(UInt8.init(exactly:)),
                  let hex = string(1), let bytes = HexCoding.decode(hex)
            else { throw fail("HexData needs a subtype and hex digits, like HexData(0, \"010203\")") }
            return .binary(BSONBinary(subtype: subtype, data: Data(bytes)))

        case "UUID":
            guard arguments.count == 1, let text = string(0), let uuid = Self.uuid(text, requireHyphens: false) else {
                throw fail("UUID needs 32 hex digits, like UUID(\"73ffd264-44b3-4c69-90e8-e7d1dfc035d4\")")
            }
            return .binary(BSONBinary(uuid: uuid))

        case "RegExp", "BSONRegExp":
            guard (1...2).contains(arguments.count), let pattern = string(0) else {
                throw fail("\(name) needs a pattern and optional flags, like \(name)(\"^ship\", \"i\")")
            }
            guard arguments.count == 1 || string(1) != nil else { throw fail("\(name) flags must be a string, like \"i\"") }
            return .regex(try makeRegex(pattern: pattern, options: string(1) ?? "", anyOptions: name == "BSONRegExp", at: start))

        case "Code":
            guard let code = string(0) else { throw fail("Code needs its source as a string, like Code(\"function () {}\")") }
            if arguments.count == 1 { return .javascript(code) }
            guard arguments.count == 2, case .document(let scope) = arguments[1].value else {
                throw fail("Code's second argument must be a scope document, like Code(\"…\", { x: 1 })")
            }
            return .javascriptWithScope(code: code, scope: scope)

        case "Symbol", "BSONSymbol":
            guard arguments.count == 1, let symbol = string(0) else { throw fail("\(name) needs a string, like \(name)(\"name\")") }
            return .symbol(symbol)

        case "DBPointer":
            guard arguments.count == 2, let namespace = string(0), case .objectId(let id) = arguments[1].value else {
                throw fail("DBPointer needs a namespace and an ObjectId, like DBPointer(\"db.coll\", ObjectId(\"…\"))")
            }
            return .dbPointer(namespace: namespace, id: id)

        case "DBRef":
            guard (2...3).contains(arguments.count), let collection = string(0) else {
                throw fail("DBRef needs a collection and an id, like DBRef(\"orders\", ObjectId(\"…\"))")
            }
            var reference: BSONDocument = ["$ref": .string(collection), "$id": arguments[1].value]
            if arguments.count == 3 {
                guard let database = string(2) else { throw fail("DBRef's database must be a string") }
                reference.append("$db", .string(database))
            }
            return .document(reference)

        case "MinKey", "MaxKey":
            guard arguments.isEmpty else { throw fail("\(name)() takes no arguments") }
            return name == "MinKey" ? .minKey : .maxKey

        default:
            throw fail("unknown function \(name)()")
        }
    }

    // MARK: Extended JSON type wrappers

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func interpret(_ fields: [Field], at start: Int) throws(ShellSyntaxError) -> BSONValue {
        let document = BSONDocument(elements: fields.map { BSONElement(key: $0.key, value: $0.parsed.value) })
        let keys = document.keys
        let keySet = Set(keys)
        func field(_ key: String) -> Parsed? { fields.first { $0.key == key }?.parsed }
        func fail(_ message: String) -> ShellSyntaxError { failure(message, at: start) }

        guard ExtendedJSONWrapper.hasWrapperKey(document) else {
            // Extended JSON v1's regex. Shell syntax and stored Extended JSON keep the pair as the
            // `$regex` query operator (see the type's comment), and so does any mode when `$regex`
            // isn't a string.
            if mode == .json, let regex = ExtendedJSONWrapper.legacyRegex(document) {
                return .regex(try makeRegex(pattern: regex.pattern, options: regex.options, at: start))
            }
            return .document(document)
        }
        guard keys.count == keySet.count else { throw fail("\(keys[0]) appears more than once") }

        switch keySet {
        case ["$oid"]:
            guard case .string(let hex)? = field("$oid")?.value, let id = ObjectId(hex: hex) else {
                throw fail("$oid needs 24 hex digits as a string")
            }
            return .objectId(id)

        case ["$symbol"]:
            guard case .string(let symbol)? = field("$symbol")?.value else { throw fail("$symbol needs a string") }
            return .symbol(symbol)

        case ["$numberInt"]:
            guard case .string(let text)? = field("$numberInt")?.value, Self.isIntegerText(text), let value = Int32(text) else {
                throw fail("$numberInt needs a 32-bit whole number as a string, like {\"$numberInt\": \"42\"}")
            }
            return .int32(value)

        case ["$numberLong"]:
            guard case .string(let text)? = field("$numberLong")?.value, Self.isIntegerText(text), let value = Int64(text) else {
                throw fail("$numberLong needs a 64-bit whole number as a string, like {\"$numberLong\": \"42\"}")
            }
            return .int64(value)

        case ["$numberDouble"]:
            guard case .string(let text)? = field("$numberDouble")?.value, let value = Self.doubleFromExtendedJSON(text) else {
                throw fail("$numberDouble needs a number as a string, like {\"$numberDouble\": \"1.5\"}")
            }
            return .double(value)

        case ["$numberDecimal"]:
            guard case .string(let text)? = field("$numberDecimal")?.value else { throw fail("$numberDecimal needs a string") }
            do {
                return .decimal128(try Decimal128(parsing: text))
            } catch {
                throw fail(Self.decimalMessage(error, name: "$numberDecimal", digits: text))
            }

        case ["$binary"]:
            guard case .document(let binary)? = field("$binary")?.value, binary.count == 2,
                  case .string(let base64)? = binary["base64"], case .string(let subtypeText)? = binary["subType"],
                  let subtype = Self.subtype(subtypeText), let data = Self.base64Data(base64, requirePadding: true)
            else { throw fail("$binary needs base64 and subType strings, like {\"$binary\": {\"base64\": \"AQ==\", \"subType\": \"00\"}}") }
            return .binary(BSONBinary(subtype: subtype, data: data))

        case ["$binary", "$type"]:
            guard case .string(let base64)? = field("$binary")?.value, case .string(let subtypeText)? = field("$type")?.value,
                  let subtype = Self.subtype(subtypeText), let data = Self.base64Data(base64, requirePadding: true)
            else { throw fail("$binary needs base64 and $type strings") }
            return .binary(BSONBinary(subtype: subtype, data: data))

        case ["$uuid"]:
            guard case .string(let text)? = field("$uuid")?.value, let uuid = Self.uuid(text, requireHyphens: true) else {
                throw fail("$uuid needs a hyphenated UUID string, like \"73ffd264-44b3-4c69-90e8-e7d1dfc035d4\"")
            }
            return .binary(BSONBinary(uuid: uuid))

        case ["$code"]:
            guard case .string(let code)? = field("$code")?.value else { throw fail("$code needs a string") }
            return .javascript(code)

        case ["$code", "$scope"]:
            guard case .string(let code)? = field("$code")?.value else { throw fail("$code needs a string") }
            guard let scope = field("$scope"), scope.wasObject, case .document(let document) = scope.value else {
                throw fail("$scope needs a document")
            }
            return .javascriptWithScope(code: code, scope: document)

        case ["$timestamp"]:
            guard case .document(let timestamp)? = field("$timestamp")?.value, timestamp.count == 2,
                  let seconds = timestamp["t"].flatMap(Self.uint32), let increment = timestamp["i"].flatMap(Self.uint32)
            else { throw fail("$timestamp needs whole numbers t and i, like {\"$timestamp\": {\"t\": 1, \"i\": 1}}") }
            return .timestamp(BSONTimestamp(seconds: seconds, increment: increment))

        case ["$regularExpression"]:
            guard case .document(let regex)? = field("$regularExpression")?.value, regex.count == 2,
                  case .string(let pattern)? = regex["pattern"], case .string(let options)? = regex["options"]
            else { throw fail("$regularExpression needs pattern and options strings") }
            return .regex(try makeRegex(pattern: pattern, options: options, at: start))

        case ["$dbPointer"]:
            guard case .document(let pointer)? = field("$dbPointer")?.value, pointer.count == 2,
                  case .string(let namespace)? = pointer["$ref"], case .objectId(let id)? = pointer["$id"]
            else { throw fail("$dbPointer needs $ref and $id, like {\"$dbPointer\": {\"$ref\": \"c\", \"$id\": {\"$oid\": \"…\"}}}") }
            return .dbPointer(namespace: namespace, id: id)

        case ["$date"]:
            guard let date = field("$date") else { throw fail("$date needs a value") }
            switch date.value {
            case .string(let text):
                guard let parsed = BSONDate(iso8601: text) else { throw fail("$date needs an ISO-8601 date, like \"2026-09-30T12:00:00Z\"") }
                return .date(parsed)
            case .int64(let milliseconds) where date.wasObject:
                return .date(BSONDate(millisecondsSinceEpoch: milliseconds))
            case .int32(let milliseconds) where date.wasObject:
                return .date(BSONDate(millisecondsSinceEpoch: Int64(milliseconds)))
            default:
                throw fail("$date needs an ISO-8601 string or {\"$numberLong\": \"…\"}")
            }

        case ["$minKey"], ["$maxKey"]:
            let key = keys[0]
            guard case .int32(1)? = field(key)?.value, field(key)?.wasObject == false else { throw fail("\(key) needs the value 1") }
            return key == "$minKey" ? .minKey : .maxKey

        case ["$undefined"]:
            guard case .bool(true)? = field("$undefined")?.value else { throw fail("$undefined needs the value true") }
            return .undefined

        default:
            let wrapper = keys.first(where: ExtendedJSONWrapper.keys.contains) ?? keys[0]
            throw fail("\(wrapper) can't share a document with other fields")
        }
    }

    // MARK: Value helpers

    private static func integer(_ value: BSONValue) -> Int64? {
        switch value {
        case .int32(let int): Int64(int)
        case .int64(let int): int
        case .double(let double): Int64(exactly: double)
        default: nil
        }
    }

    private static func double(_ value: BSONValue) -> Double? {
        switch value {
        case .int32(let int): Double(int)
        case .int64(let int): Double(exactly: int)
        case .double(let double): double
        default: nil
        }
    }

    private static func uint32(_ value: BSONValue) -> UInt32? {
        switch value {
        case .int32(let int): UInt32(exactly: int)
        case .int64(let int): UInt32(exactly: int)
        default: nil
        }
    }

    private static func isIntegerText(_ text: String) -> Bool {
        let digits = text.hasPrefix("-") ? text.dropFirst() : Substring(text)
        return !digits.isEmpty && digits.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// `Infinity`, `-Infinity`, `NaN`, or plain decimal/exponent digits (no hex floats, no spaces).
    private static func doubleFromExtendedJSON(_ text: String) -> Double? {
        switch text {
        case "Infinity": return .infinity
        case "-Infinity": return -.infinity
        case "NaN": return .nan
        default:
            guard !text.isEmpty, text.allSatisfy({ "0123456789+-.eE".contains($0) }) else { return nil }
            return Double(text)
        }
    }

    /// A one- or two-digit hex subtype, as Extended JSON writes it ("00", "80").
    private static func subtype(_ text: String) -> UInt8? {
        guard (1...2).contains(text.utf8.count) else { return nil }
        return UInt8(text, radix: 16)
    }

    private static func base64Data(_ text: String, requirePadding: Bool = false) -> Data? {
        if let data = Data(base64Encoded: text) { return data }
        guard !requirePadding else { return nil }
        let padded = text + String(repeating: "=", count: (4 - text.utf8.count % 4) % 4)
        return Data(base64Encoded: padded)
    }

    /// 32 hex digits; with `requireHyphens`, exactly in the 8-4-4-4-12 layout.
    private static func uuid(_ text: String, requireHyphens: Bool) -> UUID? {
        let hyphenOffsets: Set<Int> = [8, 13, 18, 23]
        if requireHyphens || text.contains("-") {
            guard text.utf8.count == 36 else { return nil }
            for (offset, byte) in text.utf8.enumerated() where hyphenOffsets.contains(offset) != (byte == UInt8(ascii: "-")) {
                return nil
            }
            return UUID(uuidString: text)
        }
        guard text.utf8.count == 32, let bytes = HexCoding.decode(text) else { return nil }
        return BSONBinary(subtype: BSONBinary.uuidSubtype, data: Data(bytes)).uuid
    }

    private static func decimalMessage(_ error: Decimal128.ParseError, name: String, digits: String) -> String {
        switch error {
        case .invalidSyntax: "\(name) needs a number, like \"9.99\", not \"\(digits)\""
        case .inexactRounding: "\(name) holds at most 34 significant digits"
        case .overflow: "\(name) is too large to store exactly"
        case .underflow: "\(name) is too small to store exactly"
        }
    }

    private static func typeDescription(_ value: BSONValue) -> String {
        switch value.type {
        case .objectId: "ObjectId"
        case .int32, .int64, .double, .decimal128: "number"
        case .date: "date"
        case .binary: "binary"
        case .regex: "regex"
        case .timestamp: "timestamp"
        default: "non-document"
        }
    }

    // MARK: Scanning

    private var peek: UInt8? { index < bytes.count ? bytes[index] : nil }

    private mutating func consume(_ character: Unicode.Scalar) -> Bool {
        guard peek == UInt8(ascii: character) else { return false }
        index += 1
        return true
    }

    /// A JavaScript identifier, letters from any script included (`prénom`, `名前`); empty when
    /// the text doesn't continue with one.
    private mutating func readIdentifier() -> String {
        let start = index
        while let next = unicodeScalar(at: index), Self.isIdentifierPart(next.scalar) { index += next.length }
        return String(decoding: bytes[start..<index], as: UTF8.self)
    }

    private var atIdentifierStart: Bool {
        unicodeScalar(at: index).map { Self.isIdentifierStart($0.scalar) } ?? false
    }

    /// The Unicode scalar starting at a UTF-8 offset, and its length in bytes. Nil at the end of
    /// the text and inside a character. The bytes came from a `String`, so they're valid UTF-8.
    private func unicodeScalar(at offset: Int) -> (scalar: Unicode.Scalar, length: Int)? {
        guard offset < bytes.count else { return nil }
        let lead = bytes[offset]
        let length: Int
        switch lead {
        case 0..<0x80: return (Unicode.Scalar(lead), 1)
        case 0xC0..<0xE0: length = 2
        case 0xE0..<0xF0: length = 3
        case 0xF0..<0xF8: length = 4
        default: return nil
        }
        guard offset + length <= bytes.count else { return nil }
        var value = UInt32(lead) & (0x7F >> length)
        for byte in bytes[(offset + 1)..<(offset + length)] {
            value = value << 6 | UInt32(byte & 0x3F)
        }
        return Unicode.Scalar(value).map { ($0, length) }
    }

    /// A bare field name or value that runs straight into a character no identifier can hold,
    /// such as the `.` in `customer.name` or the `-` in `in-progress`: the whole word as typed, so
    /// the error names it instead of `customer` or `in`. Nil when the word ends at whitespace,
    /// punctuation, a comment or the end of the text.
    private func unquotedWord(from wordStart: Int, wordEnd: Int) -> String? {
        guard mode == .shell, wordStart < wordEnd, bytes[wordStart] != UInt8(ascii: "\""), bytes[wordStart] != UInt8(ascii: "'")
        else { return nil }
        func endsWord(_ offset: Int) -> Bool {
            guard offset < bytes.count else { return true }
            let byte = bytes[offset]
            if byte == UInt8(ascii: "/"), offset + 1 < bytes.count, [UInt8(ascii: "/"), UInt8(ascii: "*")].contains(bytes[offset + 1]) {
                return true
            }
            return Self.wordEnders.contains(byte)
        }
        guard !endsWord(wordEnd) else { return nil }
        var end = wordEnd
        while !endsWord(end) { end += 1 }
        return String(decoding: bytes[wordStart..<end], as: UTF8.self)
    }

    /// Whitespace and the punctuation around a field name or value. `=` is here too: `{ a=1 }` is
    /// a mistyped `:`, not a name.
    private static let wordEnders: Set<UInt8> = Set(" \t\n\r\u{0B}\u{0C}:,{}[]()\"'=".utf8)

    // MARK: Nesting

    /// Counts a `{` or `[`; returns it, and whether it's the first on this path past the limit.
    private mutating func enterLevel(at start: Int, message: String) -> (TextLevel, ownsFirstTooDeep: Bool) {
        openLevels += 1
        nesting += 1
        let level = TextLevel(start: start, message: message)
        let owns = openLevels > BSONNesting.maxLevels && firstTooDeep == nil
        if owns { firstTooDeep = level }
        return (level, owns)
    }

    private mutating func leaveLevel(owningFirstTooDeep owns: Bool) {
        openLevels -= 1
        nesting -= 1
        if owns { firstTooDeep = nil }
    }

    /// Stops runaway recursion, pointing at the first level past the BSON limit if there is one.
    private func checkNesting(at start: Int, message: String) throws(ShellSyntaxError) {
        guard nesting <= Self.maxNesting else {
            throw failure(firstTooDeep?.message ?? message, at: firstTooDeep?.start ?? start)
        }
    }

    /// The levels down a value's deepest path, as BSON counts them: a document or array is a
    /// level above its deepest value. Any other value is one BSON value, whatever text it took (a
    /// wrapper's `{ … }`, Timestamp's `{ t, i }`), except a code-with-scope, whose scope is a level
    /// directly under the code's container, whether written `Code("…", { … })` or as an Extended
    /// JSON `{ "$code": …, "$scope": { … } }`.
    private static func deepest(_ value: BSONValue, level: TextLevel, children: [Parsed]) -> LevelChain? {
        // The first deepest child, so an error points at the earliest of equally deep paths.
        let below = children.reduce(nil as LevelChain?) { best, child in
            guard let candidate = child.deepest else { return best }
            if let best, best.count >= candidate.count { return best }
            return candidate
        }
        switch value {
        case .document, .array:
            return LevelChain(start: level.start, message: level.message, next: below)
        case .javascriptWithScope:
            return below
        default:
            return nil
        }
    }

    /// Whitespace, plus `//` and `/* */` comments in shell syntax.
    private mutating func skipTrivia() {
        while let byte = peek {
            switch byte {
            case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n"), UInt8(ascii: "\r"):
                index += 1
            case 0x0B where mode == .shell, 0x0C where mode == .shell:
                index += 1
            case UInt8(ascii: "/") where mode == .shell && index + 1 < bytes.count && bytes[index + 1] == UInt8(ascii: "/"):
                while let next = peek, next != UInt8(ascii: "\n") { index += 1 }
            case UInt8(ascii: "/") where mode == .shell && index + 1 < bytes.count && bytes[index + 1] == UInt8(ascii: "*"):
                index += 2
                while index < bytes.count, !(bytes[index] == UInt8(ascii: "*") && index + 1 < bytes.count && bytes[index + 1] == UInt8(ascii: "/")) {
                    index += 1
                }
                index = min(index + 2, bytes.count)
            default:
                return
            }
        }
    }

    private static func isDigit(_ byte: UInt8) -> Bool { byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") }

    /// JavaScript's IdentifierStart (ECMA-262): `$`, `_` or a scalar with Unicode's ID_Start.
    private static func isIdentifierStart(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII {
            return scalar == "$" || scalar == "_" || ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
        }
        return scalar.properties.isIDStart
    }

    /// JavaScript's IdentifierPart: `$`, ZWNJ, ZWJ or a scalar with ID_Continue (which takes in
    /// `_`, digits and combining marks).
    private static func isIdentifierPart(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII {
            return isIdentifierStart(scalar) || ("0"..."9").contains(scalar)
        }
        return scalar == "\u{200C}" || scalar == "\u{200D}" || scalar.properties.isIDContinue
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    // MARK: Errors

    private func describe(at offset: Int) -> String {
        guard offset < bytes.count else { return "end of text" }
        let characterIndex = characterIndex(forUTF8Offset: offset)
        return "\"\(text[characterIndex])\""
    }

    private func describeByte(_ byte: UInt8) -> String {
        byte < 0x80 ? String(UnicodeScalar(byte)) : "?"
    }

    private func failure(_ message: String, at offset: Int? = nil) -> ShellSyntaxError {
        let offset = min(offset ?? index, bytes.count)
        let position = characterIndex(forUTF8Offset: offset)
        // `\r\n` is one Character, so compare with `isNewline`, not "\n".
        let lineStart = text[..<position].lastIndex(where: \.isNewline).map { text.index(after: $0) } ?? text.startIndex
        let line = text[..<position].reduce(1) { $1.isNewline ? $0 + 1 : $0 }
        return ShellSyntaxError(
            message: message,
            line: line,
            column: text[lineStart..<position].count + 1,
            utf16Offset: text.utf16.distance(from: text.startIndex, to: position)
        )
    }

    /// The character boundary at or before a UTF-8 offset.
    private func characterIndex(forUTF8Offset offset: Int) -> String.Index {
        var position = text.utf8.index(text.utf8.startIndex, offsetBy: offset)
        while position > text.startIndex, position.samePosition(in: text.unicodeScalars) == nil {
            position = text.utf8.index(before: position)
        }
        // Errors at the end of the text (an unfinished filter) sit at `endIndex`, which
        // `rangeOfComposedCharacterSequence` rejects with an Objective-C exception.
        guard position < text.endIndex else { return text.endIndex }
        return text.rangeOfComposedCharacterSequence(at: position).lowerBound
    }
}

// swiftlint:enable file_length type_body_length
