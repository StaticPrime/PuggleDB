import Foundation

/// A number held exactly as decimal digits, read and written the way PostgreSQL does (which also covers SQL Server's
/// `decimal`, `money` and integers): `numeric` of any precision, integers of any size, `NaN` and the infinities. Never
/// goes through a binary floating point value.
struct RelationalDecimalText: Comparable {
    enum Kind: Int, Comparable {
        case negativeInfinity, finite, positiveInfinity, notANumber

        static func < (lhs: Kind, rhs: Kind) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    var kind: Kind
    var isNegative: Bool
    /// The significant digits, without leading or trailing zeros; empty for zero.
    var digits: [UInt8]
    /// The value is 0.d₁d₂… × 10^exponent.
    var exponent: Int

    var isZero: Bool { kind == .finite && digits.isEmpty }

    init(kind: Kind, isNegative: Bool = false, digits: [UInt8] = [], exponent: Int = 0) {
        self.kind = kind
        self.isNegative = kind == .finite && !digits.isEmpty && isNegative
        self.digits = digits
        self.exponent = digits.isEmpty ? 0 : exponent
    }

    /// Reads a number as the server writes it or accepts it: leading and trailing spaces, a sign, digits with a
    /// decimal point and an exponent, `NaN`, `Infinity` and `inf` in any case. `integerOnly` refuses a decimal point
    /// and an exponent; `nonDecimal` also reads `0x`, `0o` and `0b` integers, and `underscores` reads `1_000` (both
    /// PostgreSQL 16 and later).
    init?(_ text: some StringProtocol, integerOnly: Bool = false, nonDecimal: Bool = false, underscores: Bool = false) {
        var bytes = Array(text.utf8)[...]
        while let first = bytes.first, RelationalDecimalText.isSpace(first) { bytes.removeFirst() }
        while let last = bytes.last, RelationalDecimalText.isSpace(last) { bytes.removeLast() }
        guard !bytes.isEmpty else { return nil }

        var negative = false
        var body = bytes
        if body.first == UInt8(ascii: "-") || body.first == UInt8(ascii: "+") {
            negative = body.first == UInt8(ascii: "-")
            body = body.dropFirst()
        }
        let word = String(decoding: body, as: UTF8.self).lowercased()
        if !integerOnly, word == "infinity" || word == "inf" {
            self.init(kind: negative ? .negativeInfinity : .positiveInfinity)
            return
        }
        if !integerOnly, word == "nan", bytes.count == body.count {
            self.init(kind: .notANumber)
            return
        }
        if nonDecimal, body.count > 2, body.first == UInt8(ascii: "0"), let radix = RelationalDecimalText.radix(body[body.startIndex + 1]) {
            guard let digits = RelationalDecimalText.nonDecimalDigits(body.dropFirst(2), radix: radix, underscores: underscores) else { return nil }
            self.init(kind: .finite, isNegative: negative, integerDigits: digits, fractionDigits: [], exponent: 0)
            return
        }

        var integerDigits: [UInt8] = []
        var fractionDigits: [UInt8] = []
        var index = body.startIndex
        guard let afterInteger = RelationalDecimalText.readDigits(body, from: index, into: &integerDigits, underscores: underscores) else { return nil }
        index = afterInteger
        if index < body.endIndex, body[index] == UInt8(ascii: ".") {
            guard !integerOnly else { return nil }
            index += 1
            guard let afterFraction = RelationalDecimalText.readDigits(body, from: index, into: &fractionDigits, underscores: underscores) else { return nil }
            index = afterFraction
        }
        guard !integerDigits.isEmpty || !fractionDigits.isEmpty else { return nil }
        var exponent = 0
        if index < body.endIndex, body[index] == UInt8(ascii: "e") || body[index] == UInt8(ascii: "E") {
            guard !integerOnly else { return nil }
            index += 1
            var exponentNegative = false
            if index < body.endIndex, body[index] == UInt8(ascii: "-") || body[index] == UInt8(ascii: "+") {
                exponentNegative = body[index] == UInt8(ascii: "-")
                index += 1
            }
            var exponentDigits: [UInt8] = []
            guard let afterExponent = RelationalDecimalText.readDigits(body, from: index, into: &exponentDigits, underscores: underscores),
                  !exponentDigits.isEmpty, exponentDigits.count < 10 else { return nil }
            index = afterExponent
            exponent = exponentDigits.reduce(0) { $0 * 10 + Int($1) } * (exponentNegative ? -1 : 1)
        }
        guard index == body.endIndex else { return nil }
        self.init(kind: .finite, isNegative: negative, integerDigits: integerDigits, fractionDigits: fractionDigits, exponent: exponent)
    }

    private init(kind: Kind, isNegative: Bool, integerDigits: [UInt8], fractionDigits: [UInt8], exponent: Int) {
        var all = integerDigits + fractionDigits
        var pointPosition = integerDigits.count + exponent
        let leadingZeros = all.prefix { $0 == 0 }.count
        all.removeFirst(leadingZeros)
        pointPosition -= leadingZeros
        while all.last == 0 { all.removeLast() }
        self.init(kind: kind, isNegative: isNegative, digits: all, exponent: pointPosition)
    }

    /// Digits, with single underscores between them when `underscores`; nil for an underscore elsewhere.
    private static func readDigits(_ bytes: ArraySlice<UInt8>, from start: Int, into digits: inout [UInt8], underscores: Bool) -> Int? {
        var index = start
        while index < bytes.endIndex {
            let byte = bytes[index]
            if byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") {
                digits.append(byte - UInt8(ascii: "0"))
            } else if byte == UInt8(ascii: "_"), underscores, index > start, index + 1 < bytes.endIndex,
                      bytes[index + 1] >= UInt8(ascii: "0"), bytes[index + 1] <= UInt8(ascii: "9"),
                      bytes[index - 1] >= UInt8(ascii: "0"), bytes[index - 1] <= UInt8(ascii: "9") {
                // An underscore between two digits.
            } else {
                break
            }
            index += 1
        }
        return index
    }

    private static func radix(_ byte: UInt8) -> Int? {
        switch byte {
        case UInt8(ascii: "x"), UInt8(ascii: "X"): 16
        case UInt8(ascii: "o"), UInt8(ascii: "O"): 8
        case UInt8(ascii: "b"), UInt8(ascii: "B"): 2
        default: nil
        }
    }

    /// The decimal digits of a `0x`/`0o`/`0b` integer's digits (an underscore may follow the prefix, or sit between
    /// two digits).
    private static func nonDecimalDigits(_ bytes: ArraySlice<UInt8>, radix: Int, underscores: Bool) -> [UInt8]? {
        var decimal: [UInt8] = [0]
        var previousWasDigit = true
        var sawDigit = false
        for byte in bytes {
            if byte == UInt8(ascii: "_") {
                guard underscores, previousWasDigit else { return nil }
                previousWasDigit = false
                continue
            }
            guard let value = hexValue(byte), value < radix else { return nil }
            previousWasDigit = true
            sawDigit = true
            // decimal = decimal × radix + value, in base 10.
            var carry = value
            for position in decimal.indices.reversed() {
                let product = Int(decimal[position]) * radix + carry
                decimal[position] = UInt8(product % 10)
                carry = product / 10
            }
            while carry > 0 {
                decimal.insert(UInt8(carry % 10), at: 0)
                carry /= 10
            }
        }
        return sawDigit && previousWasDigit ? decimal : nil
    }

    static func hexValue(_ byte: UInt8) -> Int? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): Int(byte - UInt8(ascii: "0"))
        case UInt8(ascii: "a")...UInt8(ascii: "f"): Int(byte - UInt8(ascii: "a")) + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): Int(byte - UInt8(ascii: "A")) + 10
        default: nil
        }
    }

    /// The whitespace PostgreSQL's input functions skip around a value.
    static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }

    // MARK: Order

    static func < (lhs: RelationalDecimalText, rhs: RelationalDecimalText) -> Bool {
        compare(lhs, rhs) == .orderedAscending
    }

    static func == (lhs: RelationalDecimalText, rhs: RelationalDecimalText) -> Bool {
        compare(lhs, rhs) == .orderedSame
    }

    /// The server's order: minus infinity, the finite numbers, infinity, then NaN (which equals itself).
    static func compare(_ lhs: RelationalDecimalText, _ rhs: RelationalDecimalText) -> ComparisonResult {
        if lhs.kind != rhs.kind { return lhs.kind < rhs.kind ? .orderedAscending : .orderedDescending }
        guard lhs.kind == .finite else { return .orderedSame }
        let lhsSign = lhs.digits.isEmpty ? 0 : (lhs.isNegative ? -1 : 1)
        let rhsSign = rhs.digits.isEmpty ? 0 : (rhs.isNegative ? -1 : 1)
        if lhsSign != rhsSign { return lhsSign < rhsSign ? .orderedAscending : .orderedDescending }
        if lhsSign == 0 { return .orderedSame }
        let magnitude = compareMagnitude(lhs, rhs)
        return lhsSign > 0 ? magnitude : magnitude.reversed
    }

    private static func compareMagnitude(_ lhs: RelationalDecimalText, _ rhs: RelationalDecimalText) -> ComparisonResult {
        if lhs.exponent != rhs.exponent { return lhs.exponent < rhs.exponent ? .orderedAscending : .orderedDescending }
        for (left, right) in zip(lhs.digits, rhs.digits) where left != right {
            return left < right ? .orderedAscending : .orderedDescending
        }
        if lhs.digits.count == rhs.digits.count { return .orderedSame }
        return lhs.digits.count < rhs.digits.count ? .orderedAscending : .orderedDescending
    }

    // MARK: Precision

    /// The number rounded to `scale` digits after the decimal point (half away from zero, as `numeric` rounds).
    func rounded(toScale scale: Int) -> RelationalDecimalText {
        guard kind == .finite, !digits.isEmpty else { return self }
        let kept = exponent + scale
        if kept >= digits.count { return self }
        if kept < 0 { return RelationalDecimalText(kind: .finite) }
        var result = Array(digits.prefix(kept))
        var newExponent = exponent
        if digits[kept] >= 5 {
            var position = result.count - 1
            while position >= 0 {
                if result[position] == 9 {
                    result[position] = 0
                    position -= 1
                } else {
                    result[position] += 1
                    break
                }
            }
            if position < 0 {
                result.insert(1, at: 0)
                newExponent += 1
            }
        }
        while result.last == 0 { result.removeLast() }
        return RelationalDecimalText(kind: .finite, isNegative: isNegative, digits: result, exponent: newExponent)
    }

    /// Whether the number fits `numeric(precision, scale)`: rounded to the scale, under 10^(precision − scale).
    func fits(precision: Int, scale: Int) -> Bool {
        guard kind == .finite else { return kind == .notANumber }
        let value = rounded(toScale: scale)
        return value.digits.isEmpty || value.exponent <= precision - scale
    }

    /// The number of digits before the decimal point (0 for a number under 1).
    var integerDigitCount: Int { digits.isEmpty ? 0 : max(exponent, 0) }
}

extension ComparisonResult {
    var reversed: ComparisonResult {
        switch self {
        case .orderedAscending: .orderedDescending
        case .orderedDescending: .orderedAscending
        case .orderedSame: .orderedSame
        }
    }
}
