import Foundation

/// Text every language's writer shares: number and date parts, binary data, which characters a
/// string literal escapes, and the comments that say what a driver can't send exactly.
enum QueryCodeText {
    // MARK: Numbers

    /// A finite double's shortest digits that read back as the same double, as float literals in
    /// most languages write them: `0.1`, `5.0`, `1e16`, `2.5e-5`, `-0.0`. It's Swift's own text
    /// with the exponent tidied (`1e+16` → `1e16`, `1e-07` → `1e-7`). Every such literal is a
    /// floating-point literal, never an integer one: it has a point or an exponent.
    static func doubleLiteral(_ value: Double) -> String {
        let text = value.description
        guard let exponentIndex = text.firstIndex(of: "e") else { return text }
        let mantissa = text[..<exponentIndex]
        var exponent = text[text.index(after: exponentIndex)...]
        var sign = ""
        if exponent.first == "-" {
            sign = "-"
            exponent = exponent.dropFirst()
        } else if exponent.first == "+" {
            exponent = exponent.dropFirst()
        }
        let digits = exponent.drop { $0 == "0" }
        return mantissa + "e" + sign + (digits.isEmpty ? "0" : digits)
    }

    /// A whole-number double's digits without a fraction, for languages that wrap it in a typed
    /// form: `5`, `1e16`, `-0`.
    static func wholeNumberText(_ value: Double) -> String {
        let literal = doubleLiteral(value)
        return literal.hasSuffix(".0") ? String(literal.dropLast(2)) : literal
    }

    /// Whether a finite double has no fraction, so a bare literal of it would read as an integer
    /// in languages whose numbers don't keep the difference.
    static func isWholeNumber(_ value: Double) -> Bool {
        value.isFinite && value == value.rounded(.towardZero)
    }

    // MARK: Dates

    /// A date's calendar parts in UTC, for languages that build a date from them. Nil outside
    /// years 0000–9999, which ISO-8601 dates can't write.
    struct DateParts: Equatable {
        var year: Int
        var month: Int
        var day: Int
        var hour: Int
        var minute: Int
        var second: Int
        var millisecond: Int
    }

    static func dateParts(_ date: BSONDate) -> DateParts? {
        // `YYYY-MM-DDTHH:MM:SS.mmmZ`, always this shape.
        guard let iso = date.iso8601String else { return nil }
        let digits = Array(iso.utf8)
        func number(_ range: Range<Int>) -> Int {
            digits[range].reduce(0) { $0 * 10 + Int($1 - UInt8(ascii: "0")) }
        }
        return DateParts(
            year: number(0..<4), month: number(5..<7), day: number(8..<10),
            hour: number(11..<13), minute: number(14..<16), second: number(17..<19), millisecond: number(20..<23)
        )
    }

    // MARK: Binary data

    static func base64(_ binary: BSONBinary) -> String {
        binary.data.base64EncodedString()
    }

    /// 32 lowercase hex digits, without hyphens.
    static func hex(_ data: Data) -> String {
        HexCoding.encode(data)
    }

    /// The UUID's text, lowercase with hyphens, when the binary is a standard (subtype 4) UUID.
    static func uuidText(_ binary: BSONBinary) -> String? {
        binary.uuid?.uuidString.lowercased()
    }

    // MARK: Strings

    /// Characters a string literal escapes even where the language allows them as they are:
    /// control characters, line and paragraph separators, and invisible formatting such as the
    /// byte order mark and bidirectional controls, which would hide what the code really says.
    /// Letters, emoji (with their joiners) and other visible text stay as they are.
    static func needsEscape(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00...0x1F, 0x7F...0x9F: true
        case 0x00AD, 0x061C, 0x180E, 0x200B, 0x200E, 0x200F, 0x2028, 0x2029: true
        case 0x202A...0x202E, 0x2060...0x2064, 0x2066...0x2069, 0xFEFF, 0xFFF9...0xFFFB: true
        default: false
        }
    }

    /// `\u` and four hex digits for each UTF-16 unit of `scalar`, as JavaScript, Java and C# write
    /// a character in a string: ` `, or a surrogate pair past the Basic Multilingual Plane.
    static func utf16Escape(_ scalar: Unicode.Scalar, uppercase: Bool = false) -> String {
        String(scalar).utf16.map { "\\u" + hexDigits(Int($0), width: 4, uppercase: uppercase) }.joined()
    }

    /// A non-negative `value` in hex, zero-padded to `width` digits.
    static func hexDigits(_ value: some BinaryInteger, width: Int, uppercase: Bool = false) -> String {
        let digits = String(value, radix: 16, uppercase: uppercase)
        return String(repeating: "0", count: max(width - digits.count, 0)) + digits
    }

    // MARK: Documents

    /// Whether a document names a field twice (BSON allows it, maps and dictionaries don't).
    static func hasRepeatedNames(_ document: BSONDocument) -> Bool {
        var names: Set<[UInt8]> = []
        return document.contains { !names.insert(Array($0.key.utf8)).inserted }
    }
}

/// Sentences, each said once, about values a driver can't send exactly, for a comment above the
/// query: what the value is, and what the code writes instead.
struct QueryCodeNotes {
    private(set) var sentences: [String] = []

    mutating func add(_ sentence: String) {
        if !sentences.contains(sentence) { sentences.append(sentence) }
    }

    /// The sentences as comment text, each wrapped to `width` columns.
    func commentLines(width: Int = 76) -> [String] {
        sentences.flatMap { Self.wrap($0, width: width) }
    }

    private static func wrap(_ sentence: String, width: Int) -> [String] {
        var lines: [String] = []
        var line = ""
        for word in sentence.split(separator: " ") {
            if !line.isEmpty, line.count + 1 + word.count > width {
                lines.append(line)
                line = ""
            }
            line += (line.isEmpty ? "" : " ") + word
        }
        if !line.isEmpty { lines.append(line) }
        return lines
    }
}

/// A collation document's fields as the typed options the Java and Go drivers build a collation
/// from, plus anything they can't hold.
struct CollationOptions {
    var locale: String?
    var caseLevel: Bool?
    var caseFirst: String?
    var strength: Int?
    var numericOrdering: Bool?
    var alternate: String?
    var maxVariable: String?
    var normalization: Bool?
    var backwards: Bool?
    /// Field names that aren't collation options, or whose values have the wrong type.
    var unsupported: [String] = []

    init(_ document: BSONDocument) {
        for element in document {
            switch (element.key, element.value) {
            case ("locale", .string(let value)): locale = value
            case ("caseLevel", .bool(let value)): caseLevel = value
            case ("caseFirst", .string(let value)): caseFirst = value
            case ("strength", let value) where value.exactInteger != nil: strength = value.exactInteger
            case ("numericOrdering", .bool(let value)): numericOrdering = value
            case ("alternate", .string(let value)): alternate = value
            case ("maxVariable", .string(let value)): maxVariable = value
            case ("normalization", .bool(let value)): normalization = value
            case ("backwards", .bool(let value)): backwards = value
            default: unsupported.append(element.key)
            }
        }
    }

    /// The note for fields left out, if any. The names are quoted with escapes, so one holding a
    /// line break can't end the comment early.
    func note(driver: String) -> String? {
        guard !unsupported.isEmpty else { return nil }
        let names = unsupported.map(JavaScriptQueryCode.string).joined(separator: ", ")
        return "\(driver) builds a collation from its known options, so the collation's \(names) "
            + (unsupported.count == 1 ? "field is" : "fields are") + " left out."
    }
}
