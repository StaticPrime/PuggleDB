import Foundation

/// Decimal128 arithmetic for the sample server's `$inc`, `$sum`, `$add` and friends, done exactly the way MongoDB does
/// it: 34 significant digits, rounding half to even, and IEEE 754-2008's preferred exponents, so `1.50 + 2.50` is
/// `4.00` and `7 / 2` is `3.5`. Doubles mixed in are first rounded to 15 significant digits, as MongoDB converts them.
struct DecimalNumber: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case finite
        case infinity
        case nan
    }

    var kind: Kind
    var isNegative: Bool
    /// The coefficient's decimal digits (0–9), most significant first, without leading zeros; empty for zero.
    var digits: [UInt8]
    var exponent: Int

    static let precision = 34

    init(kind: Kind = .finite, isNegative: Bool = false, digits: [UInt8] = [], exponent: Int = 0) {
        self.kind = kind
        self.isNegative = isNegative
        self.digits = Self.stripLeadingZeros(digits)
        self.exponent = exponent
    }

    static let nan = DecimalNumber(kind: .nan)

    var isZero: Bool { kind == .finite && digits.isEmpty }

    // MARK: Conversions

    init(_ decimal: Decimal128) {
        self = Self.parse(decimal.description) ?? .nan
    }

    init(_ integer: Int64) {
        self.init(isNegative: integer < 0, digits: Array(String(integer.magnitude).utf8).map { $0 - UInt8(ascii: "0") }, exponent: 0)
    }

    /// Rounded to 15 significant digits, as MongoDB converts a Double for decimal arithmetic.
    init(_ double: Double) {
        if double.isNaN {
            self = .nan
        } else if double.isInfinite {
            self.init(kind: .infinity, isNegative: double < 0)
        } else if double == 0 {
            self.init(isNegative: double.sign == .minus, digits: [], exponent: 0)
        } else {
            self = Self.parse(String(format: "%.14e", double)) ?? .nan
        }
    }

    /// The Double's exact binary value, rounded to 34 significant digits and without trailing zeros after the
    /// point (2.5 is 2.5, 0.1 is 0.1000000000000000055511151231257827), as `$sum` and `$avg` convert their Double total.
    init(exactly double: Double) {
        guard double.isFinite else {
            self.init(double)
            return
        }
        guard double != 0 else {
            self.init(isNegative: double.sign == .minus, digits: [], exponent: 0)
            return
        }
        let significand = double.significandBitPattern | (double.isNormal ? 1 << 52 : 0)
        let binaryExponent = (double.isNormal ? Int(double.exponentBitPattern) : 1) - 1075
        var digits = Array(String(significand).utf8).map { $0 - UInt8(ascii: "0") }
        var exponent = 0
        if binaryExponent >= 0 {
            for _ in 0..<binaryExponent { digits = Self.multiplyMagnitudes(digits, [2]) }
        } else {
            // m / 2^k = m × 5^k / 10^k.
            for _ in 0..<(-binaryExponent) { digits = Self.multiplyMagnitudes(digits, [5]) }
            exponent = binaryExponent
        }
        var value = DecimalNumber(isNegative: double < 0, digits: digits, exponent: exponent)
        value.round(sticky: false)
        while value.exponent < 0, value.digits.count > 1, value.digits.last == 0 {
            value.digits.removeLast()
            value.exponent += 1
        }
        self = value
    }

    enum RoundingMode {
        case halfEven, towardZero, down, up
    }

    /// Rounded to `places` decimal places (negative: to tens, hundreds, …), as `$round`, `$trunc`, `$floor` and
    /// `$ceil` round Decimal128 values. A value with no more places than that is returned as it is.
    func rounded(toPlaces places: Int, mode: RoundingMode) -> DecimalNumber {
        guard kind == .finite, exponent < -places else { return self }
        let dropped = -places - exponent
        var kept = digits.count > dropped ? Array(digits[0..<(digits.count - dropped)]) : []
        let removed = digits.count > dropped ? Array(digits[(digits.count - dropped)...]) : Array(repeating: 0, count: dropped - digits.count) + digits
        let first = removed.first ?? 0
        let rest = removed.dropFirst().contains { $0 != 0 }
        let inexact = first != 0 || rest
        let roundsAway: Bool
        switch mode {
        case .halfEven: roundsAway = first > 5 || (first == 5 && (rest || (kept.last ?? 0) % 2 == 1))
        case .towardZero: roundsAway = false
        case .down: roundsAway = isNegative && inexact
        case .up: roundsAway = !isNegative && inexact
        }
        if roundsAway { kept = Self.addMagnitudes(kept, [1]) }
        return DecimalNumber(isNegative: isNegative, digits: kept, exponent: -places)
    }

    /// Any BSON number, or nil for other values.
    init?(_ value: BSONValue) {
        switch value {
        case .int32(let int): self.init(Int64(int))
        case .int64(let int): self.init(int)
        case .double(let double): self.init(double)
        case .decimal128(let decimal): self.init(decimal)
        default: return nil
        }
    }

    var decimal128: Decimal128 {
        switch kind {
        case .nan: return .nan
        case .infinity: return isNegative ? .negativeInfinity : .infinity
        case .finite:
            let coefficient = digits.isEmpty ? "0" : String(decoding: digits.map { $0 + UInt8(ascii: "0") }, as: UTF8.self)
            let text = (isNegative ? "-" : "") + coefficient + "E" + String(exponent)
            do {
                return try Decimal128(parsing: text)
            } catch .overflow {
                return isNegative ? .negativeInfinity : .infinity
            } catch {
                // Underflow: too small to keep any digit.
                return Decimal128(isNegative ? "-0E-6176" : "0E-6176") ?? .nan
            }
        }
    }

    var doubleValue: Double {
        switch kind {
        case .nan: return .nan
        case .infinity: return isNegative ? -.infinity : .infinity
        case .finite: return Double(decimal128.description) ?? .nan
        }
    }

    /// Reads "-1.25E+3", "0.001", "NaN", "Infinity" and "%e"-formatted text.
    private static func parse(_ text: String) -> DecimalNumber? {
        var rest = Substring(text)
        var negative = false
        if rest.first == "-" || rest.first == "+" {
            negative = rest.first == "-"
            rest = rest.dropFirst()
        }
        switch rest.lowercased() {
        case "nan": return .nan
        case "inf", "infinity": return DecimalNumber(kind: .infinity, isNegative: negative)
        default: break
        }
        var mantissa = rest
        var exponent = 0
        if let marker = rest.firstIndex(where: { $0 == "E" || $0 == "e" }) {
            mantissa = rest[..<marker]
            guard let parsed = Int(rest[rest.index(after: marker)...]) else { return nil }
            exponent = parsed
        }
        var digits: [UInt8] = []
        var fractionDigits = 0
        var sawPoint = false
        for byte in mantissa.utf8 {
            if byte == UInt8(ascii: ".") {
                guard !sawPoint else { return nil }
                sawPoint = true
            } else if byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") {
                digits.append(byte - UInt8(ascii: "0"))
                if sawPoint { fractionDigits += 1 }
            } else {
                return nil
            }
        }
        guard !digits.isEmpty else { return nil }
        return DecimalNumber(isNegative: negative, digits: digits, exponent: exponent - fractionDigits)
    }

    // MARK: Arithmetic

    static func + (lhs: DecimalNumber, rhs: DecimalNumber) -> DecimalNumber {
        if lhs.kind == .nan || rhs.kind == .nan { return .nan }
        if lhs.kind == .infinity || rhs.kind == .infinity {
            if lhs.kind == .infinity, rhs.kind == .infinity, lhs.isNegative != rhs.isNegative { return .nan }
            return lhs.kind == .infinity ? lhs : rhs
        }
        let exponent = min(lhs.exponent, rhs.exponent)
        // An operand far smaller than the other's last kept digit can't change the rounded sum.
        let leftTop = lhs.exponent + lhs.digits.count
        let rightTop = rhs.exponent + rhs.digits.count
        if !lhs.isZero, !rhs.isZero {
            if leftTop - rightTop > precision + 3 { return lhs.rounded() }
            if rightTop - leftTop > precision + 3 { return rhs.rounded() }
        } else if lhs.isZero, abs(lhs.exponent - rhs.exponent) > precision + 3 {
            return rhs
        } else if rhs.isZero, abs(lhs.exponent - rhs.exponent) > precision + 3 {
            return lhs
        }
        let left = lhs.digits + Array(repeating: 0, count: lhs.digits.isEmpty ? 0 : lhs.exponent - exponent)
        let right = rhs.digits + Array(repeating: 0, count: rhs.digits.isEmpty ? 0 : rhs.exponent - exponent)
        var result: DecimalNumber
        if lhs.isNegative == rhs.isNegative {
            result = DecimalNumber(isNegative: lhs.isNegative, digits: addMagnitudes(left, right), exponent: exponent)
        } else {
            switch compareMagnitudes(left, right) {
            case 0: result = DecimalNumber(isNegative: false, digits: [], exponent: exponent)
            case 1: result = DecimalNumber(isNegative: lhs.isNegative, digits: subtractMagnitudes(left, right), exponent: exponent)
            default: result = DecimalNumber(isNegative: rhs.isNegative, digits: subtractMagnitudes(right, left), exponent: exponent)
            }
        }
        if result.isZero { result.isNegative = lhs.isNegative && rhs.isNegative }
        return result.rounded()
    }

    static prefix func - (value: DecimalNumber) -> DecimalNumber {
        var negated = value
        if negated.kind != .nan { negated.isNegative.toggle() }
        return negated
    }

    static func - (lhs: DecimalNumber, rhs: DecimalNumber) -> DecimalNumber {
        lhs + (-rhs)
    }

    static func * (lhs: DecimalNumber, rhs: DecimalNumber) -> DecimalNumber {
        if lhs.kind == .nan || rhs.kind == .nan { return .nan }
        let negative = lhs.isNegative != rhs.isNegative
        if lhs.kind == .infinity || rhs.kind == .infinity {
            if lhs.isZero || rhs.isZero { return .nan }
            return DecimalNumber(kind: .infinity, isNegative: negative)
        }
        return DecimalNumber(isNegative: negative, digits: multiplyMagnitudes(lhs.digits, rhs.digits),
                             exponent: lhs.exponent + rhs.exponent).rounded()
    }

    /// The quotient, or nil when dividing by zero.
    func divided(by divisor: DecimalNumber) -> DecimalNumber? {
        if kind == .nan || divisor.kind == .nan { return .nan }
        let negative = isNegative != divisor.isNegative
        if kind == .infinity {
            return divisor.kind == .infinity ? .nan : DecimalNumber(kind: .infinity, isNegative: negative)
        }
        if divisor.kind == .infinity { return DecimalNumber(isNegative: negative, digits: [], exponent: 0) }
        if divisor.isZero { return nil }
        let idealExponent = exponent - divisor.exponent
        if isZero { return DecimalNumber(isNegative: negative, digits: [], exponent: idealExponent) }
        // Enough digits for 34 significant ones plus a rounding digit.
        let shift = max(0, Self.precision + 1 + divisor.digits.count - digits.count)
        let (quotient, remainder) = Self.divideMagnitudes(digits + Array(repeating: 0, count: shift), divisor.digits)
        var result = DecimalNumber(isNegative: negative, digits: quotient, exponent: idealExponent - shift)
        let inexact = result.round(sticky: !remainder.isEmpty)
        if !inexact {
            // An exact quotient takes the ideal exponent, or as close to it as its digits allow.
            while result.exponent < idealExponent, let last = result.digits.last, last == 0 {
                result.digits.removeLast()
                result.exponent += 1
            }
        }
        return result
    }

    // MARK: Rounding

    func rounded() -> DecimalNumber {
        var copy = self
        copy.round(sticky: false)
        return copy
    }

    /// Rounds to 34 significant digits, half to even. `sticky` says digits beyond these ones were dropped already and
    /// weren't all zero. Returns whether the result is inexact.
    @discardableResult
    mutating func round(sticky: Bool) -> Bool {
        guard digits.count > Self.precision else { return sticky }
        let dropped = digits.count - Self.precision
        let first = digits[Self.precision]
        let restNonZero = sticky || digits[(Self.precision + 1)...].contains { $0 != 0 }
        var kept = Array(digits[0..<Self.precision])
        let roundUp = first > 5 || (first == 5 && (restNonZero || kept[kept.count - 1] % 2 == 1))
        exponent += dropped
        if roundUp {
            var index = kept.count - 1
            while index >= 0 {
                if kept[index] == 9 {
                    kept[index] = 0
                    index -= 1
                } else {
                    kept[index] += 1
                    break
                }
            }
            if index < 0 {
                // 999…9 rounded up to 1000…0: one digit too many, and the dropped one is a zero.
                kept = [1] + Array(repeating: 0, count: Self.precision - 1)
                exponent += 1
            }
        }
        digits = Self.stripLeadingZeros(kept)
        return first != 0 || restNonZero
    }

    // MARK: Digit arithmetic

    static func stripLeadingZeros(_ digits: [UInt8]) -> [UInt8] {
        guard let first = digits.firstIndex(where: { $0 != 0 }) else { return [] }
        return first == 0 ? digits : Array(digits[first...])
    }

    /// -1, 0 or 1. Both without leading zeros.
    private static func compareMagnitudes(_ lhs: [UInt8], _ rhs: [UInt8]) -> Int {
        if lhs.count != rhs.count { return lhs.count < rhs.count ? -1 : 1 }
        for (left, right) in zip(lhs, rhs) where left != right { return left < right ? -1 : 1 }
        return 0
    }

    static func addMagnitudes(_ lhs: [UInt8], _ rhs: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(max(lhs.count, rhs.count) + 1)
        var left = lhs.count - 1
        var right = rhs.count - 1
        var carry: UInt8 = 0
        while left >= 0 || right >= 0 || carry > 0 {
            let sum = (left >= 0 ? lhs[left] : 0) + (right >= 0 ? rhs[right] : 0) + carry
            result.append(sum % 10)
            carry = sum / 10
            left -= 1
            right -= 1
        }
        return stripLeadingZeros(result.reversed())
    }

    /// `lhs - rhs`, where `lhs >= rhs`.
    private static func subtractMagnitudes(_ lhs: [UInt8], _ rhs: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(lhs.count)
        var left = lhs.count - 1
        var right = rhs.count - 1
        var borrow: Int = 0
        while left >= 0 {
            var difference = Int(lhs[left]) - borrow - (right >= 0 ? Int(rhs[right]) : 0)
            borrow = difference < 0 ? 1 : 0
            if difference < 0 { difference += 10 }
            result.append(UInt8(difference))
            left -= 1
            right -= 1
        }
        return stripLeadingZeros(result.reversed())
    }

    static func multiplyMagnitudes(_ lhs: [UInt8], _ rhs: [UInt8]) -> [UInt8] {
        guard !lhs.isEmpty, !rhs.isEmpty else { return [] }
        var product = [Int](repeating: 0, count: lhs.count + rhs.count)
        for (i, left) in lhs.reversed().enumerated() {
            for (j, right) in rhs.reversed().enumerated() {
                product[i + j] += Int(left) * Int(right)
            }
        }
        var carry = 0
        for index in product.indices {
            let total = product[index] + carry
            product[index] = total % 10
            carry = total / 10
        }
        return stripLeadingZeros(product.reversed().map { UInt8($0) })
    }

    /// Long division: the quotient and remainder, both without leading zeros.
    private static func divideMagnitudes(_ dividend: [UInt8], _ divisor: [UInt8]) -> (quotient: [UInt8], remainder: [UInt8]) {
        var quotient: [UInt8] = []
        quotient.reserveCapacity(dividend.count)
        var remainder: [UInt8] = []
        for digit in dividend {
            remainder = stripLeadingZeros(remainder + [digit])
            var count: UInt8 = 0
            while compareMagnitudes(remainder, divisor) >= 0 {
                remainder = subtractMagnitudes(remainder, divisor)
                count += 1
            }
            quotient.append(count)
        }
        return (stripLeadingZeros(quotient), remainder)
    }
}
