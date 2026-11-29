import Foundation

/// How the sample server reads and writes numbers, the way Redis does: strict integers, doubles that refuse NaN and
/// overflow, `INCRBYFLOAT`'s long-double arithmetic, scores written in their shortest form, and JSON numbers.
enum RedisSampleNumbers {
    // MARK: Reading

    /// An integer as Redis reads one: an optional `-`, digits with no leading zero (except "0" itself), no spaces, no
    /// `+`, at most 20 characters, and within 64 bits. "-0" isn't one.
    static func integer(_ data: Data) -> Int64? {
        let count = data.count
        guard count > 0, count <= 20 else { return nil }
        return data.withUnsafeBytes { raw -> Int64? in
            let bytes = raw.bindMemory(to: UInt8.self)
            var index = 0
            var negative = false
            if bytes[0] == 0x2D {
                negative = true
                index = 1
                guard count > 1 else { return nil }
            }
            if count == 1, bytes[0] == 0x30 { return 0 }
            guard bytes[index] >= 0x31, bytes[index] <= 0x39 else { return nil }
            var magnitude: UInt64 = 0
            while index < count {
                let byte = bytes[index]
                guard byte >= 0x30, byte <= 0x39 else { return nil }
                let (multiplied, overflow1) = magnitude.multipliedReportingOverflow(by: 10)
                let (added, overflow2) = multiplied.addingReportingOverflow(UInt64(byte - 0x30))
                guard !overflow1, !overflow2 else { return nil }
                magnitude = added
                index += 1
            }
            if negative {
                guard magnitude <= UInt64(Int64.max) + 1 else { return nil }
                return magnitude == UInt64(Int64.max) + 1 ? Int64.min : -Int64(magnitude)
            }
            guard magnitude <= UInt64(Int64.max) else { return nil }
            return Int64(magnitude)
        }
    }

    /// An unsigned 64-bit integer (a SCAN cursor): digits only.
    static func unsigned(_ data: Data) -> UInt64? {
        guard !data.isEmpty, data.count <= 20, data.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        return UInt64(String(decoding: data, as: UTF8.self))
    }

    /// A double as Redis reads one (`strtod`): no surrounding spaces, nothing after the number, and no NaN; a number
    /// too large or too small to hold is refused rather than turned into infinity or zero. `inf`, `+inf`, `-inf` and
    /// `infinity` are accepted.
    static func double(_ data: Data) -> Double? {
        guard !data.isEmpty, data.count < 400 else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        guard let first = text.unicodeScalars.first, !CharacterSet.whitespacesAndNewlines.contains(first) else { return nil }
        let lowered = text.lowercased()
        let unsigned = lowered.hasPrefix("-") || lowered.hasPrefix("+") ? String(lowered.dropFirst()) : lowered
        if unsigned == "inf" || unsigned == "infinity" { return lowered.hasPrefix("-") ? -.infinity : .infinity }
        guard let value = Double(text), !value.isNaN else { return nil }
        if value.isInfinite { return nil }
        if value == 0, unsigned.contains(where: { $0 >= "1" && $0 <= "9" }), !unsigned.hasPrefix("0x") {
            // Underflowed to zero: strtod reports a range error, which Redis refuses. Only the mantissa's digits count.
            let mantissa = unsigned.split(separator: "e").first.map(String.init) ?? unsigned
            if mantissa.contains(where: { $0 >= "1" && $0 <= "9" }) { return nil }
        }
        return value
    }

    /// A long double as `INCRBYFLOAT` reads one (also refusing NaN; infinity is read and then refused as a result).
    static func longDouble(_ data: Data) -> RedisSampleLongDouble? {
        guard !data.isEmpty, data.count < 400 else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        guard let first = text.unicodeScalars.first, !CharacterSet.whitespacesAndNewlines.contains(first),
              let last = text.unicodeScalars.last, !CharacterSet.whitespacesAndNewlines.contains(last) else { return nil }
        let lowered = text.lowercased()
        let unsigned = lowered.hasPrefix("-") || lowered.hasPrefix("+") ? String(lowered.dropFirst()) : lowered
        if unsigned == "inf" || unsigned == "infinity" { return .infinite }
        guard let value = Double(text), !value.isNaN else { return nil }
        if value.isInfinite { return nil }
        if let decimal = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")), !unsigned.hasPrefix("0x"),
           abs(value) < 1e120, decimal.isFinite {
            return .decimal(decimal)
        }
        return .double(value)
    }

    // MARK: Writing

    /// An integer as text, as bytes.
    static func data(_ value: Int64) -> Data { Data(String(value).utf8) }

    /// The shortest decimal digits that read back as `value` (positive and finite), and where the decimal point goes:
    /// value = 0.d₁d₂…dₙ × 10^exponent.
    static func shortestDigits(_ value: Double) -> (digits: [UInt8], exponent: Int) {
        let text = "\(abs(value))"
        var mantissa = Substring(text)
        var shift = 0
        if let e = text.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            mantissa = text[..<e]
            shift = Int(text[text.index(after: e)...]) ?? 0
        }
        var digits: [UInt8] = []
        var pointPosition: Int?
        for character in mantissa {
            if character == "." {
                pointPosition = digits.count
            } else if let digit = character.asciiValue {
                digits.append(digit - 48)
            }
        }
        var exponent = (pointPosition ?? digits.count) + shift
        while digits.first == 0, digits.count > 1 {
            digits.removeFirst()
            exponent -= 1
        }
        while digits.last == 0, digits.count > 1 { digits.removeLast() }
        return (digits, exponent)
    }

    /// Digits (0–9 values) as text.
    private static func digitString(_ digits: ArraySlice<UInt8>) -> String {
        String(decoding: digits.map { $0 + 48 }, as: UTF8.self)
    }

    /// A double as Redis writes scores and other doubles: whole numbers up to 2⁶² as integers, otherwise the shortest
    /// digits, plain when they're near 1 and in exponent form ("1e+21", "1.5e-7") otherwise; `inf`, `-inf`, and 0 for
    /// either zero.
    static func text(_ value: Double) -> String {
        if value.isNaN { return "nan" }
        if value.isInfinite { return value < 0 ? "-inf" : "inf" }
        if value == 0 { return "0" }
        let limit = Double(Int64.max / 2)
        if value >= -limit, value <= limit, value.rounded(.towardZero) == value { return String(Int64(value)) }
        let negative = value < 0
        let (digits, exponent) = shortestDigits(value)
        let count = digits.count
        let k = exponent - count
        let magnitude = abs(k + count - 1)
        var result = negative ? "-" : ""
        if k >= 0, magnitude < count + 7 {
            result += digitString(digits[...]) + String(repeating: "0", count: k)
        } else if k < 0, k > -7 || magnitude < 4 {
            let offset = count + k
            if offset <= 0 {
                result += "0." + String(repeating: "0", count: -offset) + digitString(digits[...])
            } else {
                result += digitString(digits[..<offset]) + "." + digitString(digits[offset...])
            }
        } else {
            result += digitString(digits[..<1])
            if count > 1 { result += "." + digitString(digits[1...]) }
            let power = k + count - 1
            result += "e" + (power < 0 ? "-" : "+") + String(abs(power))
        }
        return result
    }

    /// A double as Redis writes it, as bytes.
    static func data(_ value: Double) -> Data { Data(text(value).utf8) }

    /// A JSON float as JSON documents write it: whole numbers up to 10¹⁶ with ".0", the shortest digits otherwise, and
    /// exponent form outside 10⁻⁵…10¹⁶ ("1e-7", "1e17", "1.8446744073709552e19").
    static func jsonText(_ value: Double) -> String {
        if value.isNaN || value.isInfinite { return "null" }
        if value == 0 { return value.sign == .minus ? "-0.0" : "0.0" }
        let (digits, exponent) = shortestDigits(value)
        let count = digits.count
        let k = exponent - count
        var result = value < 0 ? "-" : ""
        if k >= 0, exponent <= 16 {
            result += digitString(digits[...]) + String(repeating: "0", count: k) + ".0"
        } else if exponent > 0, exponent <= 16 {
            result += digitString(digits[..<exponent]) + "." + digitString(digits[exponent...])
        } else if exponent > -5, exponent <= 0 {
            result += "0." + String(repeating: "0", count: -exponent) + digitString(digits[...])
        } else {
            result += digitString(digits[..<1])
            if count > 1 { result += "." + digitString(digits[1...]) }
            result += "e" + String(exponent - 1)
        }
        return result
    }

    /// A byte count as INFO's `_human` fields write it: "932B", "1.69M", "7.65G".
    static func human(_ bytes: Int64) -> String {
        let value = Double(bytes)
        func format(_ number: Double, _ unit: String) -> String { String(format: "%.2f", number) + unit }
        switch value {
        case ..<1024: return "\(bytes)B"
        case ..<(1024 * 1024): return format(value / 1024, "K")
        case ..<(1024 * 1024 * 1024): return format(value / (1024 * 1024), "M")
        case ..<(1024 * 1024 * 1024 * 1024): return format(value / (1024 * 1024 * 1024), "G")
        default: return format(value / (1024 * 1024 * 1024 * 1024), "T")
        }
    }
}

/// A long double for `INCRBYFLOAT` and `HINCRBYFLOAT`: Redis does that arithmetic in long double precision, so
/// `0.1 + 0.2` gives "0.3". Decimal arithmetic gives the same answers for numbers people type; doubles cover the rest.
enum RedisSampleLongDouble {
    case decimal(Decimal)
    case double(Double)
    case infinite

    /// The sum, or nil when it isn't finite (Redis's "increment would produce NaN or Infinity").
    static func + (lhs: RedisSampleLongDouble, rhs: RedisSampleLongDouble) -> RedisSampleLongDouble? {
        switch (lhs, rhs) {
        case (.infinite, _), (_, .infinite): return nil
        case (.decimal(let a), .decimal(let b)):
            let sum = a + b
            return sum.isFinite ? .decimal(sum) : nil
        default:
            let sum = lhs.doubleValue + rhs.doubleValue
            return sum.isFinite ? .double(sum) : nil
        }
    }

    var doubleValue: Double {
        switch self {
        case .decimal(let value): NSDecimalNumber(decimal: value).doubleValue
        case .double(let value): value
        case .infinite: .infinity
        }
    }

    /// The value as Redis writes a long double for people: up to 17 decimals, without trailing zeros or exponent.
    var text: String {
        switch self {
        case .infinite: return "inf"
        case .double(let value):
            var text = String(format: "%.17f", value)
            if text.contains(".") {
                while text.hasSuffix("0") { text.removeLast() }
                if text.hasSuffix(".") { text.removeLast() }
            }
            return text == "-0" ? "0" : text
        case .decimal(var value):
            var rounded = Decimal()
            NSDecimalRound(&rounded, &value, 17, .plain)
            var text = NSDecimalNumber(decimal: rounded).description(withLocale: Locale(identifier: "en_US_POSIX"))
            if text.contains("e") || text.contains("E") { return RedisSampleLongDouble.double(doubleValue).text }
            if text.contains(".") {
                while text.hasSuffix("0") { text.removeLast() }
                if text.hasSuffix(".") { text.removeLast() }
            }
            return text == "-0" ? "0" : text
        }
    }
}
