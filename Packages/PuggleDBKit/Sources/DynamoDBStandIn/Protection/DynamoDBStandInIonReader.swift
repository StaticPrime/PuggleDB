import Foundation

/// Reads Amazon Ion text as an import reads it: a stream of top-level values, each item a struct (`{Item:{…}}` as an
/// export writes it, or the item's struct itself), mapped to DynamoDB attribute values as the export output page maps
/// them the other way: strings to S, decimals, integers and floats to N, blobs and clobs to B, booleans to BOOL, null to
/// NULL, lists to L, structs to M, and lists annotated `$dynamodb_SS`, `$dynamodb_NS` or `$dynamodb_BS` to sets.
///
/// It reads the text form only: version markers, comments, quoted and long strings, quoted symbols, annotations,
/// s-expressions (skipped as values it can't map) and timestamps (taken as strings).
package struct DynamoDBStandInIonReader {
    /// What's wrong with the text, and where.
    package struct Problem: Error, Sendable, Equatable {
        package var message: String
        package var offset: Int
    }

    /// One Ion value, before it's mapped to an attribute value.
    package indirect enum Value: Sendable, Equatable {
        case null
        case bool(Bool)
        /// A decimal, integer or float, as DynamoDB writes a number.
        case number(String)
        case string(String)
        case symbol(String)
        case blob(String)
        case list([Value], annotations: [String])
        case structure([(String, Value)])
        case unsupported(String)

        package static func == (lhs: Value, rhs: Value) -> Bool {
            switch (lhs, rhs) {
            case (.null, .null): true
            case let (.bool(a), .bool(b)): a == b
            case let (.number(a), .number(b)), let (.string(a), .string(b)), let (.symbol(a), .symbol(b)), let (.blob(a), .blob(b)),
                 let (.unsupported(a), .unsupported(b)): a == b
            case let (.list(a, x), .list(b, y)): a == b && x == y
            case let (.structure(a), .structure(b)): a.count == b.count && zip(a, b).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
            default: false
            }
        }
    }

    private let bytes: [UInt8]
    private var index = 0

    package init(_ text: String) {
        bytes = Array(text.utf8)
    }

    /// Every top-level value, version markers left out.
    package mutating func values() throws(Problem) -> [Value] {
        var values: [Value] = []
        while true {
            skipSpace()
            guard index < bytes.count else { return values }
            let value = try value()
            if case .symbol(let name) = value, name.hasPrefix("$ion_") { continue }
            values.append(value)
        }
    }

    // MARK: Mapping

    /// A top-level value as an item: `{Item:{…}}`'s item, or the struct itself; nil for anything that isn't a struct.
    package static func item(_ value: Value) throws(Problem) -> DynamoDBStandInJSON? {
        guard case .structure(let members) = value else { return nil }
        if members.count == 1, members[0].0 == "Item", case .structure = members[0].1 { return try attribute(members[0].1)["M"] }
        return try attribute(value)["M"]
    }

    /// One Ion value as a DynamoDB attribute value.
    package static func attribute(_ value: Value) throws(Problem) -> DynamoDBStandInJSON {
        switch value {
        case .null: return ["NULL": true]
        case .bool(let flag): return ["BOOL": .bool(flag)]
        case .number(let text): return ["N": .string(text)]
        case .string(let text), .symbol(let text): return ["S": .string(text)]
        case .blob(let base64): return ["B": .string(base64)]
        case .list(let elements, let annotations):
            switch annotations.last {
            case "$dynamodb_SS"?:
                return ["SS": .array(try elements.map { element throws(Problem) in try scalar(element, as: "S") })]
            case "$dynamodb_NS"?:
                return ["NS": .array(try elements.map { element throws(Problem) in try scalar(element, as: "N") })]
            case "$dynamodb_BS"?:
                return ["BS": .array(try elements.map { element throws(Problem) in try scalar(element, as: "B") })]
            default:
                return ["L": .array(try elements.map { element throws(Problem) in try attribute(element) })]
            }
        case .structure(let members):
            var map: [String: DynamoDBStandInJSON] = [:]
            for (name, member) in members {
                map[name] = try attribute(member)
            }
            return ["M": .object(map)]
        case .unsupported(let what):
            throw Problem(message: "Ion \(what) values have no DynamoDB type", offset: 0)
        }
    }

    /// A set's element as its type's text.
    static func scalar(_ value: Value, as type: String) throws(Problem) -> DynamoDBStandInJSON {
        switch (type, value) {
        case ("S", .string(let text)), ("S", .symbol(let text)), ("N", .number(let text)), ("B", .blob(let text)): return .string(text)
        default: throw Problem(message: "A $dynamodb_\(type)S set holds a value of another type", offset: 0)
        }
    }

    // MARK: Reading

    private mutating func value() throws(Problem) -> Value {
        var annotations: [String] = []
        while true {
            skipSpace()
            let start = index
            guard index < bytes.count else { throw problem("The text ends where a value should be") }
            if let symbol = try annotationSymbol() {
                annotations.append(symbol)
                continue
            }
            index = start
            break
        }
        let value = try bareValue()
        if !annotations.isEmpty, case .list(let elements, _) = value { return .list(elements, annotations: annotations) }
        return value
    }

    /// A symbol followed by `::`, when one is next; nil (leaving the position where it was) otherwise.
    private mutating func annotationSymbol() throws(Problem) -> String? {
        let start = index
        let symbol: String
        if bytes[index] == UInt8(ascii: "'"), !(peek(1) == UInt8(ascii: "'") && peek(2) == UInt8(ascii: "'")) {
            symbol = try quoted(UInt8(ascii: "'"))
        } else if isIdentifierStart(bytes[index]) {
            symbol = identifier()
        } else {
            return nil
        }
        skipSpace()
        if peek(0) == UInt8(ascii: ":"), peek(1) == UInt8(ascii: ":") {
            index += 2
            return symbol
        }
        index = start
        return nil
    }

    private mutating func bareValue() throws(Problem) -> Value {
        let byte = bytes[index]
        switch byte {
        case UInt8(ascii: "{"):
            if peek(1) == UInt8(ascii: "{") { return try lob() }
            return try structure()
        case UInt8(ascii: "["):
            index += 1
            return .list(try sequence(until: UInt8(ascii: "]")), annotations: [])
        case UInt8(ascii: "("):
            index += 1
            _ = try sequence(until: UInt8(ascii: ")"), separator: nil)
            return .unsupported("s-expression")
        case UInt8(ascii: "\""):
            return .string(try quoted(UInt8(ascii: "\"")))
        case UInt8(ascii: "'"):
            if peek(1) == UInt8(ascii: "'"), peek(2) == UInt8(ascii: "'") { return .string(try longStrings()) }
            return .symbol(try quoted(UInt8(ascii: "'")))
        case UInt8(ascii: "-"), UInt8(ascii: "+"), UInt8(ascii: "0")...UInt8(ascii: "9"):
            return try number()
        default:
            guard isIdentifierStart(byte) else { throw problem("Unexpected character") }
            let word = identifier()
            switch word {
            case "true": return .bool(true)
            case "false": return .bool(false)
            case "null":
                if peek(0) == UInt8(ascii: ".") {
                    index += 1
                    _ = identifier()
                }
                return .null
            case "nan": return .unsupported("nan")
            default: return .symbol(word)
            }
        }
    }

    private mutating func structure() throws(Problem) -> Value {
        index += 1
        var members: [(String, Value)] = []
        while true {
            skipSpace()
            guard index < bytes.count else { throw problem("A struct isn't closed") }
            if bytes[index] == UInt8(ascii: "}") {
                index += 1
                return .structure(members)
            }
            let name: String
            switch bytes[index] {
            case UInt8(ascii: "\""): name = try quoted(UInt8(ascii: "\""))
            case UInt8(ascii: "'"):
                if peek(1) == UInt8(ascii: "'"), peek(2) == UInt8(ascii: "'") {
                    name = try longStrings()
                } else {
                    name = try quoted(UInt8(ascii: "'"))
                }
            case let byte where isIdentifierStart(byte): name = identifier()
            default: throw problem("A struct's field name is missing")
            }
            skipSpace()
            guard peek(0) == UInt8(ascii: ":") else { throw problem("A struct's field name isn't followed by ':'") }
            index += 1
            members.append((name, try value()))
            skipSpace()
            if peek(0) == UInt8(ascii: ",") { index += 1 }
        }
    }

    private mutating func sequence(until end: UInt8, separator: UInt8? = UInt8(ascii: ",")) throws(Problem) -> [Value] {
        var values: [Value] = []
        while true {
            skipSpace()
            guard index < bytes.count else { throw problem("A list isn't closed") }
            if bytes[index] == end {
                index += 1
                return values
            }
            if separator == nil, !"{[(\"'".utf8.contains(bytes[index]), !isIdentifierStart(bytes[index]), !isNumberStart(bytes[index]) {
                index += 1
                continue
            }
            values.append(try value())
            skipSpace()
            if let separator, peek(0) == separator { index += 1 }
        }
    }

    /// `{{base64}}` as a blob, or `{{"text"}}` as a clob's bytes in base64.
    private mutating func lob() throws(Problem) -> Value {
        index += 2
        skipSpace()
        if peek(0) == UInt8(ascii: "\"") || peek(0) == UInt8(ascii: "'") {
            let text: String
            if peek(0) == UInt8(ascii: "\"") {
                text = try quoted(UInt8(ascii: "\""))
            } else {
                text = try longStrings()
            }
            try closeLob()
            return .blob(Data(text.utf8).base64EncodedString())
        }
        var base64 = ""
        while index < bytes.count, bytes[index] != UInt8(ascii: "}") {
            if !isSpace(bytes[index]) { base64.unicodeScalars.append(Unicode.Scalar(bytes[index])) }
            index += 1
        }
        try closeLob()
        guard Data(base64Encoded: base64) != nil else { throw problem("A blob isn't base64") }
        return .blob(base64)
    }

    private mutating func closeLob() throws(Problem) {
        skipSpace()
        guard peek(0) == UInt8(ascii: "}"), peek(1) == UInt8(ascii: "}") else { throw problem("A blob isn't closed with }}") }
        index += 2
    }

    /// A number: a decimal (`1960.`, `6d2`) or integer as DynamoDB's text, a float as written, and a timestamp as a
    /// string.
    private mutating func number() throws(Problem) -> Value {
        let start = index
        while index < bytes.count, !isSpace(bytes[index]), !",]})".utf8.contains(bytes[index]) {
            if bytes[index] == UInt8(ascii: "/"), peek(1) == UInt8(ascii: "/") || peek(1) == UInt8(ascii: "*") { break }
            index += 1
        }
        let text = String(decoding: bytes[start..<index], as: UTF8.self).replacingOccurrences(of: "_", with: "")
        if text.contains("T") || text.dropFirst().contains("-") && !text.lowercased().contains("e") && !text.lowercased().contains("d") {
            return .string(text)
        }
        if text.lowercased().hasPrefix("0x") || text.lowercased().hasPrefix("-0x") || text.lowercased().hasPrefix("0b") || text.lowercased().hasPrefix("-0b") {
            return .unsupported("hexadecimal or binary integer")
        }
        if text == "+inf" || text == "-inf" { return .unsupported("infinity") }
        var number = text.replacingOccurrences(of: "d", with: "E").replacingOccurrences(of: "D", with: "E")
        if number.hasSuffix(".") { number.removeLast() }
        if let dot = number.firstIndex(of: "."), number[number.index(after: dot)...].first == "E" { number.remove(at: dot) }
        guard Double(number) != nil else { throw problem("A number isn't one") }
        return .number(number)
    }

    /// A quoted string or symbol (`"…"`, `'…'`, or with `long`, `'''…'''`), its escapes read.
    private mutating func quoted(_ quote: UInt8, long: Bool = false) throws(Problem) -> String {
        let width = long ? 3 : 1
        index += width
        var scalars = String.UnicodeScalarView()
        var pending: [UInt8] = []
        func flush() {
            scalars.append(contentsOf: String(decoding: pending, as: UTF8.self).unicodeScalars)
            pending = []
        }
        while index < bytes.count {
            let byte = bytes[index]
            if byte == quote, !long || (peek(1) == quote && peek(2) == quote) {
                index += width
                flush()
                return String(scalars)
            }
            if byte == UInt8(ascii: "\\") {
                flush()
                index += 1
                guard index < bytes.count else { break }
                let escape = bytes[index]
                index += 1
                switch escape {
                case UInt8(ascii: "n"): scalars.append("\n")
                case UInt8(ascii: "t"): scalars.append("\t")
                case UInt8(ascii: "r"): scalars.append("\r")
                case UInt8(ascii: "0"): scalars.append("\u{0}")
                case UInt8(ascii: "a"): scalars.append("\u{7}")
                case UInt8(ascii: "b"): scalars.append("\u{8}")
                case UInt8(ascii: "f"): scalars.append("\u{C}")
                case UInt8(ascii: "v"): scalars.append("\u{B}")
                case UInt8(ascii: "x"): scalars.append(try hex(2))
                case UInt8(ascii: "u"): scalars.append(try hex(4))
                case UInt8(ascii: "U"): scalars.append(try hex(8))
                case UInt8(ascii: "\n"): break
                default: scalars.append(Unicode.Scalar(escape))
                }
                continue
            }
            pending.append(byte)
            index += 1
        }
        throw problem("A string isn't closed")
    }

    /// One or more `'''…'''` strings, joined.
    private mutating func longStrings() throws(Problem) -> String {
        var text = ""
        while peek(0) == UInt8(ascii: "'"), peek(1) == UInt8(ascii: "'"), peek(2) == UInt8(ascii: "'") {
            text += try quoted(UInt8(ascii: "'"), long: true)
            skipSpace()
        }
        return text
    }

    private mutating func hex(_ count: Int) throws(Problem) -> Unicode.Scalar {
        guard index + count <= bytes.count, let value = UInt32(String(decoding: bytes[index..<index + count], as: UTF8.self), radix: 16),
              let scalar = Unicode.Scalar(value) else { throw problem("An escape isn't hexadecimal") }
        index += count
        return scalar
    }

    private mutating func identifier() -> String {
        let start = index
        while index < bytes.count, isIdentifierStart(bytes[index]) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) {
            index += 1
        }
        return String(decoding: bytes[start..<index], as: UTF8.self)
    }

    private mutating func skipSpace() {
        while index < bytes.count {
            if isSpace(bytes[index]) {
                index += 1
            } else if bytes[index] == UInt8(ascii: "/"), peek(1) == UInt8(ascii: "/") {
                while index < bytes.count, bytes[index] != UInt8(ascii: "\n") { index += 1 }
            } else if bytes[index] == UInt8(ascii: "/"), peek(1) == UInt8(ascii: "*") {
                index += 2
                while index < bytes.count, !(bytes[index] == UInt8(ascii: "*") && peek(1) == UInt8(ascii: "/")) { index += 1 }
                index = min(bytes.count, index + 2)
            } else {
                return
            }
        }
    }

    private func peek(_ offset: Int) -> UInt8? {
        index + offset < bytes.count ? bytes[index + offset] : nil
    }

    private func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0B || byte == 0x0C
    }

    private func isIdentifierStart(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "$")
    }

    private func isNumberStart(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "+")
    }

    private func problem(_ message: String) -> Problem {
        Problem(message: message, offset: index)
    }
}
