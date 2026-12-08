import Foundation

/// A DynamoDB number (`N`): its exact decimal text, never a `Double`, so 38 significant digits survive every read,
/// edit and write. DynamoDB trims leading and trailing zeros when it stores a number, so `1.50` comes back as `1.5`:
/// two numbers are equal, hash alike and sort by their value, whatever their text.
///
/// The text is kept as it was given (`text`); `canonicalText` is the value written the way DynamoDB writes it back.
public struct DynamoDBNumber: Hashable, Sendable, Comparable, CustomStringConvertible {
    /// The most significant digits DynamoDB keeps.
    public static let maxSignificantDigits = 38
    /// The smallest power of ten a nonzero number may have (1E-130).
    public static let minExponent = -130
    /// The largest power of ten a number may reach (it must stay below 1E+126).
    public static let maxExponent = 126

    /// The text as given: "1.50", "-12", "6.02e23".
    public let text: String
    /// Whether the value is below zero.
    let isNegative: Bool
    /// The significant digits, without leading or trailing zeros; empty for zero.
    let digits: [UInt8]
    /// The value is 0.d₁d₂d₃… × 10^exponent; 0 for zero.
    let exponent: Int

    /// The number `text` writes: an optional "-", digits with an optional ".", and an optional exponent ("e5",
    /// "E-3", "e+7"); white space around it is left out. Nil for anything else ("+1", "NaN", "1,5", ""). Its range
    /// and digits aren't checked here: `problem` says when DynamoDB would refuse it.
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = Self.parse(Array(trimmed.utf8)) else { return nil }
        self.text = trimmed
        isNegative = parts.negative
        digits = parts.digits
        exponent = parts.exponent
    }

    /// A whole number.
    public init(_ value: Int) {
        // An Int always writes a number.
        self.init(String(value))!
    }

    /// The text as given.
    public var description: String { text }

    /// Whether the number is zero.
    public var isZero: Bool { digits.isEmpty }

    /// How many significant digits it has: 3 for "1.50" and for "0.00123".
    public var significantDigits: Int { digits.count }

    /// Why DynamoDB would refuse the number, in its words, or nil when it fits: more than 38 significant digits, or a
    /// magnitude outside 1E-130 to 9.9999999999999999999999999999999999999E+125.
    public var problem: String? {
        guard !isZero else { return nil }
        if digits.count > Self.maxSignificantDigits {
            return "Attempting to store more than 38 significant digits: \(text)"
        }
        // The value is between 10^(exponent-1) and 10^exponent.
        if exponent > Self.maxExponent {
            return "Number overflow. Attempting to store a number with magnitude larger than supported range: \(text)"
        }
        if exponent - 1 < Self.minExponent {
            return "Number underflow. Attempting to store a number with magnitude smaller than supported range: \(text)"
        }
        return nil
    }

    /// The value written as DynamoDB writes numbers back: no exponent, no leading or trailing zeros ("1.5", "-0.001",
    /// "120"), and "0" for zero. Very large and very small values are written out in full.
    public var canonicalText: String {
        guard !isZero else { return "0" }
        var result = isNegative ? "-" : ""
        let digitText = String(decoding: digits.map { $0 + UInt8(ascii: "0") }, as: UTF8.self)
        if exponent <= 0 {
            result += "0." + String(repeating: "0", count: -exponent) + digitText
        } else if exponent >= digits.count {
            result += digitText + String(repeating: "0", count: exponent - digits.count)
        } else {
            let split = digitText.index(digitText.startIndex, offsetBy: exponent)
            result += digitText[..<split] + "." + digitText[split...]
        }
        return result
    }

    /// The value as a `Decimal`, for arithmetic that may round (totals, charts); nil when it doesn't fit one. Never
    /// used for what's written back.
    public var decimalValue: Decimal? {
        Decimal(string: canonicalText, locale: Locale(identifier: "en_US_POSIX"))
    }

    /// The bytes it takes in an item's size: one per two significant digits on each side of the point, plus one, plus
    /// one more when it's negative.
    public var storedSize: Int {
        guard !isZero else { return 1 }
        // Digits before and after the point as `canonicalText` writes them.
        let integerDigits = max(0, exponent)
        let fractionDigits = max(0, digits.count - exponent)
        return 1 + (integerDigits + 1) / 2 + (fractionDigits + 1) / 2 + (isNegative ? 1 : 0)
    }

    public static func == (lhs: DynamoDBNumber, rhs: DynamoDBNumber) -> Bool {
        lhs.isNegative == rhs.isNegative && lhs.exponent == rhs.exponent && lhs.digits == rhs.digits
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(isNegative)
        hasher.combine(exponent)
        hasher.combine(digits)
    }

    public static func < (lhs: DynamoDBNumber, rhs: DynamoDBNumber) -> Bool {
        if lhs.isZero || rhs.isZero {
            if lhs.isZero && rhs.isZero { return false }
            return lhs.isZero ? !rhs.isNegative : lhs.isNegative
        }
        if lhs.isNegative != rhs.isNegative { return lhs.isNegative }
        let magnitudeLess: Bool
        if lhs.exponent != rhs.exponent {
            magnitudeLess = lhs.exponent < rhs.exponent
        } else if lhs.digits == rhs.digits {
            return false
        } else {
            magnitudeLess = lhs.digits.lexicographicallyPrecedes(rhs.digits)
        }
        return lhs.isNegative ? !magnitudeLess : magnitudeLess
    }

    /// The sign, significant digits and exponent of a number's text; nil when it isn't one.
    private static func parse(_ bytes: [UInt8]) -> (negative: Bool, digits: [UInt8], exponent: Int)? {
        var index = 0
        var negative = false
        if index < bytes.count, bytes[index] == UInt8(ascii: "-") {
            negative = true
            index += 1
        }
        var all: [UInt8] = []
        var pointPosition: Int?
        var sawDigit = false
        while index < bytes.count {
            let byte = bytes[index]
            if (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) {
                all.append(byte - UInt8(ascii: "0"))
                sawDigit = true
            } else if byte == UInt8(ascii: "."), pointPosition == nil {
                pointPosition = all.count
            } else {
                break
            }
            index += 1
        }
        guard sawDigit else { return nil }
        var exponentValue = 0
        if index < bytes.count, bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E") {
            index += 1
            var exponentNegative = false
            if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") {
                exponentNegative = bytes[index] == UInt8(ascii: "-")
                index += 1
            }
            var exponentDigits = 0
            while index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) {
                // A huge exponent is out of range whatever its exact value; cap it so it can't overflow.
                if exponentValue < 100_000 { exponentValue = exponentValue * 10 + Int(bytes[index] - UInt8(ascii: "0")) }
                exponentDigits += 1
                index += 1
            }
            guard exponentDigits > 0 else { return nil }
            if exponentNegative { exponentValue = -exponentValue }
        }
        guard index == bytes.count else { return nil }
        let integerCount = pointPosition ?? all.count
        guard let firstNonZero = all.firstIndex(where: { $0 != 0 }) else { return (false, [], 0) }
        let lastNonZero = all.lastIndex(where: { $0 != 0 }) ?? firstNonZero
        let significant = Array(all[firstNonZero...lastNonZero])
        return (negative, significant, integerCount - firstNonZero + exponentValue)
    }
}

extension DynamoDBNumber: Codable {
    /// Kept as its text, a JSON string, as DynamoDB sends it.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let number = DynamoDBNumber(text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "“\(text)” isn’t a number.")
        }
        self = number
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(text)
    }
}
