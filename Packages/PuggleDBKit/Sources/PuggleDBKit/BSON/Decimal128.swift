/// An IEEE 754-2008 decimal128 value with a binary-integer (BID) coefficient, exactly as BSON
/// stores it. It's a value object: no arithmetic, and no conversion to `Double`, which would
/// lose the digits people chose Decimal128 for. `2.00` and `2.0` stay distinct.
///
/// String conversion follows the BSON Decimal128 spec (`source/bson-decimal128`), which adopts
/// the General Decimal Arithmetic to-/from-scientific-string rules. Parsing rejects inexact
/// rounding, overflow and underflow instead of changing the value.
public struct Decimal128: Sendable, Hashable, CustomStringConvertible {
    /// Sign, combination field and the top 49 coefficient bits.
    public let high: UInt64
    /// The low 64 coefficient bits.
    public let low: UInt64

    public init(high: UInt64, low: UInt64) {
        self.high = high
        self.low = low
    }

    private static let exponentBias = 6176
    private static let minExponent = -6176
    private static let maxExponent = 6111
    private static let maxDigits = 34
    /// 10^34 − 1, the largest coefficient 34 digits hold.
    private static let maxCoefficient = Coefficient(high: 0x1_ED09_BEAD_87C0, low: 0x378D_8E63_FFFF_FFFF)
    private static let signBit: UInt64 = 1 << 63

    public static let nan = Decimal128(high: 0x7C00_0000_0000_0000, low: 0)
    public static let infinity = Decimal128(high: 0x7800_0000_0000_0000, low: 0)
    public static let negativeInfinity = Decimal128(high: 0xF800_0000_0000_0000, low: 0)

    // MARK: To string

    public var description: String {
        let sign = high & Self.signBit != 0 ? "-" : ""
        let combination = (high >> 58) & 0x1F
        let biasedExponent: Int
        var coefficient: Coefficient
        if combination >> 3 == 0b11 {
            if combination == 0b11110 { return sign + "Infinity" }
            if combination == 0b11111 { return "NaN" }
            // The "large coefficient" form implies a coefficient ≥ 2^113, above the 34-digit
            // maximum, so IEEE 754-2008 treats it as zero.
            biasedExponent = Int((high >> 47) & 0x3FFF)
            coefficient = .zero
        } else {
            biasedExponent = Int((high >> 49) & 0x3FFF)
            coefficient = Coefficient(high: high & 0x1_FFFF_FFFF_FFFF, low: low)
            if coefficient > Self.maxCoefficient { coefficient = .zero }
        }
        let exponent = biasedExponent - Self.exponentBias
        let digits = coefficient.decimalString
        let adjustedExponent = exponent + digits.count - 1

        if exponent > 0 || adjustedExponent < -6 {
            var result = sign + digits.prefix(1)
            if digits.count > 1 { result += "." + digits.dropFirst() }
            return result + "E" + (adjustedExponent < 0 ? "-" : "+") + String(adjustedExponent.magnitude)
        }
        if exponent == 0 { return sign + digits }
        let fractionDigits = -exponent
        if digits.count > fractionDigits {
            return sign + digits.dropLast(fractionDigits) + "." + digits.suffix(fractionDigits)
        }
        return sign + "0." + String(repeating: "0", count: fractionDigits - digits.count) + digits
    }

    // MARK: From string

    public enum ParseError: Error, Sendable, Equatable {
        /// Not a numeric string at all.
        case invalidSyntax
        /// More than 34 significant digits that aren't trailing zeros.
        case inexactRounding
        /// The exponent is too large to store, even after padding the coefficient.
        case overflow
        /// The exponent is too small to store without dropping non-zero digits.
        case underflow
    }

    public init?(_ text: some StringProtocol) {
        guard let value = try? Decimal128(parsing: text) else { return nil }
        self = value
    }

    public init(parsing text: some StringProtocol) throws(ParseError) {
        let numeral = try DecimalNumeral(scanning: Array(text.utf8))
        let signBits = numeral.isNegative ? Self.signBit : 0
        switch numeral.kind {
        case .infinity:
            self.init(high: Self.infinity.high | signBits, low: 0)
        case .nan:
            self = .nan
        case .finite(let digits, let exponent):
            try self.init(digits: digits, exponent: exponent, signBits: signBits)
        }
    }

    /// Fits significant digits and an exponent into the format, clamping or dropping trailing
    /// zeros only where that keeps the value exact.
    private init(digits significantDigits: [UInt8], exponent parsedExponent: Int, signBits: UInt64) throws(ParseError) {
        var digits = significantDigits
        var exponent = parsedExponent
        if digits.isEmpty {
            // Zero: clamping the exponent never changes its value, so it's always allowed.
            let clamped = min(max(exponent, Self.minExponent), Self.maxExponent)
            self.init(coefficient: .zero, exponent: clamped, signBits: signBits)
            return
        }

        // Too many digits: only dropping trailing zeros is exact.
        while digits.count > Self.maxDigits {
            guard digits.last == UInt8(ascii: "0") else { throw .inexactRounding }
            digits.removeLast()
            exponent += 1
        }
        // Exponent too large: pad the coefficient with zeros while there's room.
        while exponent > Self.maxExponent {
            guard digits.count < Self.maxDigits else { throw .overflow }
            digits.append(UInt8(ascii: "0"))
            exponent -= 1
        }
        // Exponent too small: drop trailing zeros while that stays exact.
        while exponent < Self.minExponent {
            guard digits.count > 1, digits.last == UInt8(ascii: "0") else { throw .underflow }
            digits.removeLast()
            exponent += 1
        }

        var coefficient = Coefficient.zero
        for digit in digits { coefficient = coefficient.timesTen(plus: UInt64(digit - UInt8(ascii: "0"))) }
        self.init(coefficient: coefficient, exponent: exponent, signBits: signBits)
    }

    /// Normal (small-coefficient) BID form. The coefficient is at most 34 digits, well under 2^113.
    private init(coefficient: Coefficient, exponent: Int, signBits: UInt64) {
        let biasedExponent = UInt64(exponent + Self.exponentBias)
        high = signBits | biasedExponent << 49 | coefficient.high
        low = coefficient.low
    }

    /// A coefficient: an unsigned 128-bit integer with just the arithmetic the conversions need
    /// (macOS 14 has no `UInt128`).
    private struct Coefficient: Comparable {
        var high: UInt64
        var low: UInt64

        static let zero = Coefficient(high: 0, low: 0)

        static func < (lhs: Coefficient, rhs: Coefficient) -> Bool { (lhs.high, lhs.low) < (rhs.high, rhs.low) }

        /// `self × 10 + digit`. Coefficients never come near 2^128, so it can't overflow.
        func timesTen(plus digit: UInt64) -> Coefficient {
            let product = low.multipliedFullWidth(by: 10)
            let (sum, carry) = product.low.addingReportingOverflow(digit)
            return Coefficient(high: high &* 10 &+ product.high &+ (carry ? 1 : 0), low: sum)
        }

        /// The quotient and remainder of `self ÷ 10`.
        func dividedByTen() -> (quotient: Coefficient, remainder: UInt64) {
            let (highQuotient, highRemainder) = high.quotientAndRemainder(dividingBy: 10)
            let (lowQuotient, remainder) = UInt64(10).dividingFullWidth((high: highRemainder, low: low))
            return (Coefficient(high: highQuotient, low: lowQuotient), remainder)
        }

        /// The decimal digits, without leading zeros ("0" for zero).
        var decimalString: String {
            if high == 0 { return String(low) }
            var digits: [UInt8] = []
            var value = self
            while value != .zero {
                let (quotient, remainder) = value.dividedByTen()
                digits.append(UInt8(ascii: "0") + UInt8(remainder))
                value = quotient
            }
            return String(decoding: digits.reversed(), as: UTF8.self)
        }
    }
}

/// A numeric string split into its parts, per the Decimal128 spec's grammar: an optional sign,
/// then `Inf`/`Infinity`/`NaN` (any case) or digits with at most one point and an optional
/// `e`/`E` exponent. No whitespace.
private struct DecimalNumeral {
    enum Kind {
        case infinity
        case nan
        /// Significant digits (leading zeros dropped) and the exponent of the last digit.
        case finite(digits: [UInt8], exponent: Int)
    }

    var isNegative = false
    var kind: Kind

    private static let zero = UInt8(ascii: "0")

    init(scanning bytes: [UInt8]) throws(Decimal128.ParseError) {
        var index = 0
        if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") {
            isNegative = bytes[index] == UInt8(ascii: "-")
            index += 1
        }
        let rest = String(decoding: bytes[index...], as: UTF8.self).lowercased()
        switch rest {
        case "inf", "infinity":
            kind = .infinity
        case "nan":
            kind = .nan
        default:
            let (digits, fractionDigitCount) = try Self.scanDecimalPart(bytes, from: &index)
            let exponent = try Self.scanExponent(bytes, from: &index)
            guard index == bytes.count else { throw .invalidSyntax }
            kind = .finite(digits: digits, exponent: exponent - fractionDigitCount)
        }
    }

    /// Digits with at most one point; at least one digit. Leading zeros aren't significant.
    private static func scanDecimalPart(_ bytes: [UInt8], from index: inout Int) throws(Decimal128.ParseError) -> ([UInt8], Int) {
        var digits: [UInt8] = []
        var sawPoint = false
        var sawDigit = false
        var fractionDigitCount = 0
        while index < bytes.count {
            let byte = bytes[index]
            if isDigit(byte) {
                sawDigit = true
                if sawPoint { fractionDigitCount += 1 }
                if !(digits.isEmpty && byte == zero) { digits.append(byte) }
            } else if byte == UInt8(ascii: "."), !sawPoint {
                sawPoint = true
            } else {
                break
            }
            index += 1
        }
        guard sawDigit else { throw .invalidSyntax }
        return (digits, fractionDigitCount)
    }

    /// An optional `e`/`E`, sign and digits; zero when absent.
    private static func scanExponent(_ bytes: [UInt8], from index: inout Int) throws(Decimal128.ParseError) -> Int {
        guard index < bytes.count, bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E") else { return 0 }
        index += 1
        var isNegative = false
        if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") {
            isNegative = bytes[index] == UInt8(ascii: "-")
            index += 1
        }
        let start = index
        var magnitude = 0
        while index < bytes.count, isDigit(bytes[index]) {
            // Cap the magnitude: anything this large overflows or underflows regardless.
            magnitude = min(magnitude * 10 + Int(bytes[index] - zero), 100_000_000)
            index += 1
        }
        guard index > start else { throw .invalidSyntax }
        return isNegative ? -magnitude : magnitude
    }

    private static func isDigit(_ byte: UInt8) -> Bool { byte >= zero && byte <= UInt8(ascii: "9") }
}
