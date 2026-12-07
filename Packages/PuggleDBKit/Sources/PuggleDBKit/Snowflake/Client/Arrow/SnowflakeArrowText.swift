import Foundation

/// A 128-bit two's-complement integer as Arrow stores a decimal: its sign and magnitude.
struct SnowflakeArrowInteger: Hashable {
    var negative: Bool
    var high: UInt64
    var low: UInt64

    init(negative: Bool = false, high: UInt64 = 0, low: UInt64) {
        self.negative = negative
        self.high = high
        self.low = low
    }

    init(_ value: Int64) {
        self.init(negative: value < 0, low: value.magnitude)
    }

    /// From two's complement: the low and high 64 bits.
    init(twosComplementLow low: UInt64, high: UInt64) {
        if high >> 63 == 0 {
            self.init(high: high, low: low)
        } else {
            // Negate: invert and add one.
            let (sum, carry) = (~low).addingReportingOverflow(1)
            self.init(negative: true, high: ~high &+ (carry ? 1 : 0), low: sum)
        }
    }

    var isZero: Bool { high == 0 && low == 0 }
}

/// One value's text, built in a buffer kept from value to value, so most values cost nothing but their own string (and
/// strings of up to 15 bytes are kept inline, without an allocation of their own).
///
/// Every format here matches `SnowflakeWireValues`' for the same value (see its canonical text).
struct SnowflakeArrowText {
    private(set) var bytes: [UInt8] = []
    private var digitScratch: [UInt8] = []

    /// A buffer with room for `capacity` bytes before it grows (none until it's first written to, by default).
    init(capacity: Int = 0) {
        guard capacity > 0 else { return }
        bytes.reserveCapacity(capacity)
        digitScratch.reserveCapacity(48)
    }

    mutating func reset() {
        bytes.removeAll(keepingCapacity: true)
    }

    func string() -> String {
        String(decoding: bytes, as: UTF8.self)
    }

    @inline(__always)
    mutating func append(_ byte: UInt8) {
        bytes.append(byte)
    }

    mutating func append(_ text: StaticString) {
        text.withUTF8Buffer { bytes.append(contentsOf: $0) }
    }

    // MARK: Numbers

    /// A number's decimal digits.
    mutating func digits(_ value: UInt64) {
        Self.append(value, width: 0, to: &bytes)
    }

    /// A number's digits, zero-padded to at least `width`.
    mutating func digits(_ value: UInt64, width: Int) {
        Self.append(value, width: width, to: &bytes)
    }

    private static func append(_ value: UInt64, width: Int, to output: inout [UInt8]) {
        if value < 10, width <= 1 {
            output.append(48 + UInt8(value))
            return
        }
        var count = 1
        var rest = value / 10
        while rest > 0 {
            count += 1
            rest /= 10
        }
        let total = max(count, width)
        output.append(contentsOf: repeatElement(UInt8(48), count: total))
        var index = output.count - 1
        rest = value
        while rest > 0 {
            output[index] = 48 + UInt8(rest % 10)
            rest /= 10
            index -= 1
        }
    }

    /// A 128-bit magnitude's decimal digits.
    private static func append(high: UInt64, low: UInt64, to output: inout [UInt8]) {
        guard high > 0 else {
            append(low, width: 0, to: &output)
            return
        }
        // 2¹²⁸ is under 10³⁹: at most three groups of 19 digits.
        let base: UInt64 = 10_000_000_000_000_000_000
        func divide(_ high: UInt64, _ low: UInt64) -> (high: UInt64, low: UInt64, remainder: UInt64) {
            let (quotientHigh, remainderHigh) = high.quotientAndRemainder(dividingBy: base)
            let (quotientLow, remainder) = base.dividingFullWidth((high: remainderHigh, low: low))
            return (quotientHigh, quotientLow, remainder)
        }
        let first = divide(high, low)
        let second = divide(first.high, first.low)
        if second.low > 0 {
            append(second.low, width: 0, to: &output)
            append(second.remainder, width: 19, to: &output)
        } else {
            append(second.remainder, width: 0, to: &output)
        }
        append(first.remainder, width: 19, to: &output)
    }

    /// An exact decimal with exactly `scale` fraction digits: "12.30", "-0.05", "0.00".
    mutating func decimal(_ value: SnowflakeArrowInteger, scale: Int) {
        if value.high == 0, scale == 0 {
            if value.negative, value.low != 0 { bytes.append(UInt8(ascii: "-")) }
            digits(value.low)
            return
        }
        digitScratch.removeAll(keepingCapacity: true)
        Self.append(high: value.high, low: value.low, to: &digitScratch)
        if value.negative, !value.isZero { bytes.append(UInt8(ascii: "-")) }
        let count = digitScratch.count
        if scale <= 0 {
            bytes.append(contentsOf: digitScratch)
        } else if count > scale {
            bytes.append(contentsOf: digitScratch[..<(count - scale)])
            bytes.append(UInt8(ascii: "."))
            bytes.append(contentsOf: digitScratch[(count - scale)...])
        } else {
            bytes.append(UInt8(ascii: "0"))
            bytes.append(UInt8(ascii: "."))
            for _ in 0..<(scale - count) { bytes.append(48) }
            bytes.append(contentsOf: digitScratch)
        }
    }

    /// A DECFLOAT (`significand` × 10^`exponent`) as Snowflake writes it in JSON results: "0"; plain when its digits
    /// without a sign take at most 38 characters ("123.456", "100", "0.000000123"); else one digit before the point,
    /// a lower-case "e" and the exponent without "+" ("1.2e200", "-9.87654321e-250").
    mutating func decfloat(_ significand: SnowflakeArrowInteger, exponent: Int) {
        guard !significand.isZero else {
            bytes.append(UInt8(ascii: "0"))
            return
        }
        digitScratch.removeAll(keepingCapacity: true)
        Self.append(high: significand.high, low: significand.low, to: &digitScratch)
        var exponent = exponent
        while digitScratch.count > 1, digitScratch.last == UInt8(ascii: "0") {
            digitScratch.removeLast()
            exponent += 1
        }
        if significand.negative { bytes.append(UInt8(ascii: "-")) }
        let precision = digitScratch.count
        let scale = -exponent
        let plainLength = scale <= 0 ? precision - scale : precision > scale ? precision + 1 : scale + 2
        if plainLength <= 38 {
            if scale <= 0 {
                bytes.append(contentsOf: digitScratch)
                for _ in 0..<(-scale) { bytes.append(48) }
            } else if precision > scale {
                bytes.append(contentsOf: digitScratch[..<(precision - scale)])
                bytes.append(UInt8(ascii: "."))
                bytes.append(contentsOf: digitScratch[(precision - scale)...])
            } else {
                bytes.append(UInt8(ascii: "0"))
                bytes.append(UInt8(ascii: "."))
                for _ in 0..<(scale - precision) { bytes.append(48) }
                bytes.append(contentsOf: digitScratch)
            }
            return
        }
        bytes.append(digitScratch[0])
        if precision > 1 {
            bytes.append(UInt8(ascii: "."))
            bytes.append(contentsOf: digitScratch[1...])
        }
        bytes.append(UInt8(ascii: "e"))
        let power = precision - 1 - scale
        if power < 0 { bytes.append(UInt8(ascii: "-")) }
        digits(UInt64(power.magnitude))
    }

    /// A 32-bit float as C's "%f" writes it, exactly (six fraction digits, ties to even): how Snowflake writes a
    /// VECTOR(FLOAT, n)'s elements in JSON results ("[-1.200000,5.100000]").
    mutating func fixedSix(_ value: Float) {
        if value.isNaN {
            append(value.sign == .minus ? "-nan" : "nan")
            return
        }
        if value.sign == .minus { bytes.append(UInt8(ascii: "-")) }
        if value.isInfinite {
            append("inf")
            return
        }
        // value = significand × 2^exponent, exactly.
        let significand: UInt64
        let exponent: Int
        if value.exponentBitPattern == 0 {
            significand = UInt64(value.significandBitPattern)
            exponent = -149
        } else {
            significand = UInt64(value.significandBitPattern) | (1 << 23)
            exponent = Int(value.exponentBitPattern) - 150
        }
        if exponent >= 0 {
            // A whole number of up to 128 bits.
            let high = exponent >= 64 ? significand << (exponent - 64) : exponent == 0 ? 0 : significand >> (64 - exponent)
            let low = exponent >= 64 ? 0 : significand << exponent
            Self.append(high: high, low: low, to: &bytes)
            append(".000000")
            return
        }
        // Millionths: significand × 10⁶ / 2^shift, rounded half to even.
        let shift = -exponent
        let scaled = significand * 1_000_000
        var millionths: UInt64
        if shift >= 64 {
            millionths = 0
        } else {
            millionths = scaled >> UInt64(shift)
            let remainder = scaled - (millionths << UInt64(shift))
            let half: UInt64 = 1 << UInt64(shift - 1)
            if remainder > half || (remainder == half && millionths & 1 == 1) { millionths += 1 }
        }
        digits(millionths / 1_000_000)
        bytes.append(UInt8(ascii: "."))
        digits(millionths % 1_000_000, width: 6)
    }

    // MARK: Dates and times

    /// "2024-01-02" for days since 1970-01-01.
    mutating func date(days: Int64) {
        let (year, month, day) = SnowflakeWireValues.civil(fromDays: days)
        if year < 0 { bytes.append(UInt8(ascii: "-")) }
        digits(year.magnitude, width: 4)
        bytes.append(UInt8(ascii: "-"))
        twoDigits(month)
        bytes.append(UInt8(ascii: "-"))
        twoDigits(day)
    }

    /// "10:11:12.5" for a second of the day (taken modulo a day) and nanoseconds.
    mutating func time(seconds: Int64, nanos: Int) {
        let second = Int(((seconds % 86_400) + 86_400) % 86_400)
        twoDigits(second / 3600)
        bytes.append(UInt8(ascii: ":"))
        twoDigits(second / 60 % 60)
        bytes.append(UInt8(ascii: ":"))
        twoDigits(second % 60)
        fraction(nanos)
    }

    /// "2024-01-02 10:11:12.5" for wall-clock seconds since the epoch and nanoseconds.
    mutating func timestamp(seconds: Int64, nanos: Int) {
        let (days, second) = Self.floorDivision(seconds, 86_400)
        date(days: days)
        bytes.append(UInt8(ascii: " "))
        time(seconds: second, nanos: nanos)
    }

    /// " +05:30", " -08:00": a space, then the offset.
    mutating func offset(minutes: Int) {
        bytes.append(UInt8(ascii: " "))
        bytes.append(UInt8(ascii: minutes < 0 ? "-" : "+"))
        twoDigits(Int(minutes.magnitude / 60))
        bytes.append(UInt8(ascii: ":"))
        twoDigits(Int(minutes.magnitude % 60))
    }

    /// ".5" for 500,000,000 nanoseconds; nothing for none.
    mutating func fraction(_ nanos: Int) {
        guard nanos > 0 else { return }
        var value = nanos
        var width = 9
        while value % 10 == 0 {
            value /= 10
            width -= 1
        }
        bytes.append(UInt8(ascii: "."))
        digits(UInt64(value), width: width)
    }

    /// Two digits, or more for a value past 99.
    mutating func twoDigits(_ value: Int) {
        if value >= 0, value < 100 {
            bytes.append(48 + UInt8(value / 10))
            bytes.append(48 + UInt8(value % 10))
        } else {
            if value < 0 { bytes.append(UInt8(ascii: "-")) }
            digits(UInt64(value.magnitude), width: 2)
        }
    }

    /// The quotient rounded down and the remainder that's never negative.
    static func floorDivision(_ value: Int64, _ divisor: Int64) -> (quotient: Int64, remainder: Int64) {
        let (quotient, remainder) = value.quotientAndRemainder(dividingBy: divisor)
        return remainder < 0 ? (quotient - 1, remainder + divisor) : (quotient, remainder)
    }

    // MARK: Text

    /// Upper-case hex for bytes in the stream.
    static func hex(_ range: Range<Int>, in source: SnowflakeArrowBytes) -> String {
        guard !range.isEmpty else { return "" }
        let digits: StaticString = "0123456789ABCDEF"
        return String(unsafeUninitializedCapacity: range.count * 2) { buffer in
            digits.withUTF8Buffer { digits in
                var at = 0
                for index in range {
                    let byte = source.byte(at: index)
                    buffer[at] = digits[Int(byte >> 4)]
                    buffer[at + 1] = digits[Int(byte & 0x0F)]
                    at += 2
                }
            }
            return range.count * 2
        }
    }

    /// Text as a JSON string, quoted and escaped.
    mutating func jsonString(_ text: String) {
        bytes.append(UInt8(ascii: "\""))
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "\""): append("\\\"")
            case UInt8(ascii: "\\"): append("\\\\")
            case 0x0A: append("\\n")
            case 0x0D: append("\\r")
            case 0x09: append("\\t")
            case 0x08: append("\\b")
            case 0x0C: append("\\f")
            case 0..<0x20:
                append("\\u00")
                let digits: StaticString = "0123456789abcdef"
                digits.withUTF8Buffer { digits in
                    bytes.append(digits[Int(byte >> 4)])
                    bytes.append(digits[Int(byte & 0x0F)])
                }
            default: bytes.append(byte)
            }
        }
        bytes.append(UInt8(ascii: "\""))
    }

    mutating func append(_ text: String) {
        bytes.append(contentsOf: text.utf8)
    }
}
