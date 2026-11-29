import Foundation

/// What an import found a column’s values to be: the narrowest type that holds every one of them exactly. A kind names
/// it in its own words (`RelationalTransferDialect.transferTypeName(for:)`).
enum RelationalImportGuess: Hashable, Sendable {
    /// true and false, in any case.
    case boolean
    /// Whole numbers that fit in 32 bits.
    case integer
    /// Whole numbers that fit in 64 bits.
    case bigInteger
    /// Exact decimals with `precision` digits, `scale` of them after the point (at most 38 digits).
    case decimal(precision: Int, scale: Int)
    /// Numbers written with an exponent, of at most 15 significant digits, so a double holds them exactly.
    case floatingPoint
    case date
    /// Dates with times and no zone, with up to `fractionDigits` digits of a second.
    case timestamp(fractionDigits: Int)
    /// Dates with times and a zone offset (or `Z`) on every value.
    case timestampWithTimeZone(fractionDigits: Int)
    case uuid
    /// JSON objects and arrays.
    case json
    /// Anything else, up to `length` UTF-16 code units.
    case text(length: Int)

    /// How its values behave.
    var category: RelationalValueCategory {
        switch self {
        case .boolean: .boolean
        case .integer, .bigInteger: .integer
        case .decimal: .decimal
        case .floatingPoint: .floatingPoint
        case .date: .date
        case .timestamp: .timestamp
        case .timestampWithTimeZone: .timestampWithTimeZone
        case .uuid: .uuid
        case .json: .json
        case .text: .text
        }
    }

    /// Standard SQL’s name for it, for a kind that names none of its own.
    var standardTypeName: String {
        switch self {
        case .boolean: "boolean"
        case .integer: "integer"
        case .bigInteger: "bigint"
        case .decimal(let precision, let scale): "decimal(\(precision),\(scale))"
        case .floatingPoint: "double precision"
        case .date: "date"
        case .timestamp: "timestamp"
        case .timestampWithTimeZone: "timestamp with time zone"
        case .uuid: "uuid"
        case .json: "json"
        case .text: "text"
        }
    }
}

/// Guesses a column’s type from its values, as they come: each candidate type stays while every value reads as it,
/// exactly. The first one left of integer, bigint, decimal, floating point, boolean, date, timestamp, timestamp with a
/// zone, UUID and JSON wins; otherwise text. Integers keep no leading zeros ("007" is a code, so it stays text), a
/// number longer than an exact decimal holds is text rather than rounded, and a JSON string is never a number, a
/// boolean or JSON.
struct RelationalTypeGuesser: Hashable, Sendable {
    /// Digits of a second a timestamp may have; more and it’s text.
    let maxFractionDigits: Int

    private var integer = true
    private var bigInteger = true
    private var decimal = true
    private var floatingPoint = true
    private var boolean = true
    private var date = true
    private var timestamp = true
    private var timestampWithTimeZone = true
    private var uuid = true
    private var json = true
    private var sawValue = false
    /// The most digits before the point, and after it, among the numbers.
    private var integerDigits = 0
    private var scale = 0
    /// The most digits of a second among the timestamps.
    private var fractionDigits = 0
    /// The longest value, in UTF-16 code units.
    private(set) var length = 0

    init(maxFractionDigits: Int) {
        self.maxFractionDigits = maxFractionDigits
    }

    /// What every value so far reads as.
    var guess: RelationalImportGuess {
        guard sawValue else { return .text(length: length) }
        if integer { return .integer }
        if bigInteger { return .bigInteger }
        if decimal, integerDigits + scale <= 38 { return .decimal(precision: max(integerDigits + scale, 1), scale: scale) }
        if floatingPoint { return .floatingPoint }
        if boolean { return .boolean }
        if date { return .date }
        if timestamp { return .timestamp(fractionDigits: fractionDigits) }
        if timestampWithTimeZone { return .timestampWithTimeZone(fractionDigits: fractionDigits) }
        if uuid { return .uuid }
        if json { return .json }
        return .text(length: length)
    }

    /// Adds a value read as text (a CSV cell).
    mutating func add(_ text: String) {
        sawValue = true
        length = max(length, text.utf16.count)
        if integer || bigInteger || decimal || floatingPoint { readNumber(text) }
        if boolean { boolean = ["true", "false"].contains(text.lowercased()) }
        if date || timestamp || timestampWithTimeZone { readDate(text) }
        if uuid { uuid = Self.isUUID(text) }
        if json {
            let first = text.first(where: { !$0.isWhitespace })
            json = (first == "{" || first == "[") && (try? RelationalJSONParser.parse(text)) != nil
        }
    }

    /// Adds a value of a JSON file, by what JSON says it is.
    mutating func add(json value: RelationalJSONValue) {
        switch value {
        case .null:
            return
        case .string(let text):
            add(text)
            // A string in quotes was meant as text: never a number, a boolean or JSON.
            (integer, bigInteger, decimal, floatingPoint, boolean, json) = (false, false, false, false, false, false)
        case .number(let text):
            add(text)
            (boolean, date, timestamp, timestampWithTimeZone, uuid, json) = (false, false, false, false, false, false)
        case .bool(let flag):
            add(flag ? "true" : "false")
        case .array, .object:
            add(value.columnText ?? "")
            json = true
            (integer, bigInteger, decimal, floatingPoint, boolean, date, timestamp, timestampWithTimeZone, uuid) =
                (false, false, false, false, false, false, false, false, false)
        }
    }

    // MARK: Numbers

    private mutating func readNumber(_ text: String) {
        guard let number = Self.number(text) else {
            (integer, bigInteger, decimal, floatingPoint) = (false, false, false, false)
            return
        }
        if number.isPlainInteger {
            if integer, Int32(text) == nil { integer = false }
            if bigInteger, Int64(text) == nil { bigInteger = false }
        } else {
            (integer, bigInteger) = (false, false)
        }
        if decimal {
            if number.hasExponent {
                decimal = false
            } else {
                integerDigits = max(integerDigits, number.integerDigits)
                scale = max(scale, number.fractionDigits)
            }
        }
        if floatingPoint, number.significantDigits > 15 || abs(number.exponent) > 300 { floatingPoint = false }
    }

    /// A number’s shape: `-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?`, not "-0". Nil for anything else, a leading zero
    /// ("007") included.
    private static func number(_ text: String) -> (isPlainInteger: Bool, hasExponent: Bool, integerDigits: Int, fractionDigits: Int,
                                                   significantDigits: Int, exponent: Int)? {
        var bytes = Array(text.utf8)[...]
        if bytes.first == UInt8(ascii: "-") { bytes = bytes.dropFirst() }
        let whole = bytes.prefix(while: isDigit)
        guard !whole.isEmpty, whole.first != UInt8(ascii: "0") || whole.count == 1, text != "-0" else { return nil }
        bytes = bytes.dropFirst(whole.count)
        var fraction: ArraySlice<UInt8> = []
        if bytes.first == UInt8(ascii: ".") {
            fraction = bytes.dropFirst().prefix(while: isDigit)
            guard !fraction.isEmpty else { return nil }
            bytes = bytes.dropFirst(1 + fraction.count)
        }
        var exponent = 0
        var hasExponent = false
        if bytes.first == UInt8(ascii: "e") || bytes.first == UInt8(ascii: "E") {
            hasExponent = true
            bytes = bytes.dropFirst()
            var sign = 1
            if bytes.first == UInt8(ascii: "+") || bytes.first == UInt8(ascii: "-") {
                if bytes.first == UInt8(ascii: "-") { sign = -1 }
                bytes = bytes.dropFirst()
            }
            let digits = bytes.prefix(while: isDigit)
            guard !digits.isEmpty else { return nil }
            exponent = sign * (Int(String(decoding: digits.prefix(6), as: UTF8.self)) ?? 0) * (digits.count > 6 ? 1000 : 1)
            bytes = bytes.dropFirst(digits.count)
        }
        guard bytes.isEmpty else { return nil }
        let integerDigits = whole == [UInt8(ascii: "0")] ? 0 : whole.count
        let allDigits = Array(whole) + Array(fraction)
        let significant = allDigits.drop(while: { $0 == UInt8(ascii: "0") }).count
        return (fraction.isEmpty && !hasExponent, hasExponent, integerDigits, fraction.count, max(significant, 1), exponent)
    }

    private static func isDigit(_ byte: UInt8) -> Bool { byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") }

    // MARK: Dates and times

    private mutating func readDate(_ text: String) {
        guard let found = Self.dateTime(text) else {
            (date, timestamp, timestampWithTimeZone) = (false, false, false)
            return
        }
        if found.hasTime { date = false }
        if found.fractionDigits > maxFractionDigits {
            (timestamp, timestampWithTimeZone) = (false, false)
        } else {
            fractionDigits = max(fractionDigits, found.fractionDigits)
        }
        if found.hasOffset {
            timestamp = false
        } else {
            timestampWithTimeZone = false
        }
    }

    /// A date (`2024-03-01`, a real day), then optionally a time after a space or `T` (`14:05`, with seconds and a
    /// fraction when given), then optionally `Z` or an offset (`+01`, `+01:00`, `-0530`).
    static func dateTime(_ text: String) -> (hasTime: Bool, fractionDigits: Int, hasOffset: Bool)? {
        let bytes = Array(text.utf8)
        guard bytes.count >= 10, bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-"),
              [0, 1, 2, 3, 5, 6, 8, 9].allSatisfy({ isDigit(bytes[$0]) }) else { return nil }
        func value(_ range: Range<Int>) -> Int { Int(String(decoding: bytes[range], as: UTF8.self)) ?? 0 }
        let (year, month, day) = (value(0..<4), value(5..<7), value(8..<10))
        guard year >= 1, (1...12).contains(month), day >= 1 else { return nil }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        guard day <= [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1] else { return nil }
        if bytes.count == 10 { return (false, 0, false) }
        var index = 10
        guard bytes[index] == UInt8(ascii: " ") || bytes[index] == UInt8(ascii: "T") else { return nil }
        index += 1
        func number(_ count: Int, max: Int) -> Bool {
            guard index + count <= bytes.count, bytes[index..<index + count].allSatisfy(isDigit),
                  let found = Int(String(decoding: bytes[index..<index + count], as: UTF8.self)), found <= max else { return false }
            index += count
            return true
        }
        guard number(2, max: 23), index < bytes.count, bytes[index] == UInt8(ascii: ":") else { return nil }
        index += 1
        guard number(2, max: 59) else { return nil }
        var fraction = 0
        if index < bytes.count, bytes[index] == UInt8(ascii: ":") {
            index += 1
            guard number(2, max: 59) else { return nil }
            if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
                index += 1
                fraction = bytes[index...].prefix(while: isDigit).count
                guard fraction > 0 else { return nil }
                index += fraction
            }
        }
        if index == bytes.count { return (true, fraction, false) }
        if bytes[index] == UInt8(ascii: "Z"), index + 1 == bytes.count { return (true, fraction, true) }
        guard bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") else { return nil }
        index += 1
        guard number(2, max: 14) else { return nil }
        if index == bytes.count { return (true, fraction, true) }
        if bytes[index] == UInt8(ascii: ":") { index += 1 }
        guard number(2, max: 59), index == bytes.count else { return nil }
        return (true, fraction, true)
    }

    private static func isUUID(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count == 36 else { return false }
        for (index, byte) in bytes.enumerated() {
            if [8, 13, 18, 23].contains(index) {
                guard byte == UInt8(ascii: "-") else { return false }
            } else if !(isDigit(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte | 0x20)) {
                return false
            }
        }
        return true
    }
}
