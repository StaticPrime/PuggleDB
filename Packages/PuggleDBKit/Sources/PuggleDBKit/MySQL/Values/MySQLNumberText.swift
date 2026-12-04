import Foundation

/// MySQL’s numbers as text: integers from binary rows (ZEROFILL’s leading zeros kept), FLOAT and DOUBLE written the way
/// MySQL writes them, and numbers read from text for parameters and checks. Nothing exact goes through a binary
/// floating point value.
enum MySQLNumberText {
    // MARK: Integers

    /// A binary-protocol integer (1, 2, 4 or 8 bytes, little-endian, by the column’s type) as text: unsigned when the
    /// column says so, and zero-filled to the column’s width when it’s ZEROFILL.
    static func integer(_ bytes: UnsafeRawBufferPointer, column: MySQLColumnDefinition) throws -> String {
        let size: Int
        switch column.type {
        case .tiny: size = 1
        case .short, .year: size = 2
        case .long, .int24: size = 4
        default: size = 8
        }
        guard bytes.count == size else {
            throw MySQLValueError.length(bytes.count, of: MySQLTypeInfo(column: column).name, expected: "\(size)")
        }
        var raw: UInt64 = 0
        for index in 0..<size { raw |= UInt64(bytes[index]) << (8 * UInt64(index)) }
        let text: String
        if column.isUnsigned || column.type == .year {
            text = String(raw)
        } else {
            let shift = UInt64(64 - size * 8)
            text = String(Int64(bitPattern: raw << shift) >> Int64(shift))
        }
        return zeroFilled(text, column: column)
    }

    /// An integer’s text with the leading zeros a ZEROFILL column shows, to its width: at most 255, MySQL’s widest, however
    /// wide the server says the column is.
    static func zeroFilled(_ text: String, column: MySQLColumnDefinition) -> String {
        let width = Swift.min(Int(column.columnLength), 255)
        guard column.flags.contains(.zerofill), text.utf8.count < width else { return text }
        return String(repeating: "0", count: width - text.utf8.count) + text
    }

    /// A whole number’s sign and size, read as MySQL reads an integer (spaces around and a sign allowed); nil for text
    /// that isn’t a whole number. The size is nil when it’s past 18446744073709551615.
    static func wholeNumber(_ text: String) -> (isNegative: Bool, magnitude: UInt64?)? {
        guard let number = RelationalDecimalText(text, integerOnly: true), number.kind == .finite else { return nil }
        if number.digits.isEmpty { return (false, 0) }
        guard number.exponent <= 20 else { return (number.isNegative, nil) }
        var magnitude: UInt64 = 0
        for position in 0..<number.exponent {
            let digit = position < number.digits.count ? UInt64(number.digits[position]) : 0
            let (product, overflow) = magnitude.multipliedReportingOverflow(by: 10)
            let (sum, carry) = product.addingReportingOverflow(digit)
            if overflow || carry { return (number.isNegative, nil) }
            magnitude = sum
        }
        return (number.isNegative, magnitude)
    }

    /// The range of an integer type, as its least value and its greatest.
    static func range(of kind: MySQLTypeInfo.Kind, isUnsigned: Bool) -> (lower: Int64, upper: UInt64) {
        switch (kind, isUnsigned) {
        case (.tinyint, false): (-128, 127)
        case (.tinyint, true): (0, 255)
        case (.smallint, false): (-32_768, 32_767)
        case (.smallint, true): (0, 65_535)
        case (.mediumint, false): (-8_388_608, 8_388_607)
        case (.mediumint, true): (0, 16_777_215)
        case (.int, false): (-2_147_483_648, 2_147_483_647)
        case (.int, true): (0, 4_294_967_295)
        case (_, true): (0, UInt64.max)
        default: (Int64.min, UInt64(Int64.max))
        }
    }

    /// Whether a whole number is in a range.
    static func contains(_ range: (lower: Int64, upper: UInt64), isNegative: Bool, magnitude: UInt64) -> Bool {
        if isNegative && magnitude != 0 {
            return range.lower < 0 && magnitude <= range.lower.magnitude
        }
        return magnitude <= range.upper
    }

    // MARK: FLOAT and DOUBLE

    /// A DOUBLE as MySQL writes it: the shortest digits that read back as the same value, in fixed notation unless the
    /// number is under 10⁻¹⁵ or a whole number past 10¹⁵ (`0.1`, `100000000000000`, `1e15`, `1234567890123456.8`,
    /// `0.000000000000001`, `1e-16`), negative zero as `-0`.
    static func text(_ value: Double) -> String {
        if value == 0 { return value.sign == .minus ? "-0" : "0" }
        guard value.isFinite else { return value.isNaN ? "NaN" : value < 0 ? "-inf" : "inf" }
        return laidOut(value.description)
    }

    /// A FLOAT as MySQL writes a DOUBLE, from the shortest digits that read back as the same FLOAT.
    static func text(_ value: Float) -> String {
        if value == 0 { return value.sign == .minus ? "-0" : "0" }
        guard value.isFinite else { return value.isNaN ? "NaN" : value < 0 ? "-inf" : "inf" }
        return laidOut(value.description)
    }

    /// A FLOAT column’s value: the shortest digits MySQL reads back as the same FLOAT. MySQL reads a number’s text as a
    /// DOUBLE and rounds that to a FLOAT, refusing one past FLOAT’s range, so they’re `text`’s digits but for two FLOATs of
    /// them all (and their negatives): it would read 7.038531e-26 as the FLOAT next to it, and refuses 3.4028235e38, the
    /// largest.
    static func floatText(_ value: Float) -> String {
        let digits: String
        switch value.magnitude.bitPattern {
        case 0x15AE_43FD: digits = "7.0385307e-26"
        case 0x7F7F_FFFF: digits = "3.4028234e38"
        default: return text(value)
        }
        return value < 0 ? "-" + digits : digits
    }

    /// The FLOAT MySQL makes of a number’s text: read as a DOUBLE, then rounded. Nil for text that isn’t a number, and for
    /// one past FLOAT’s range, which MySQL refuses.
    static func float(_ text: String) -> Float? {
        guard let value = double(text), value.magnitude <= Double(Float.greatestFiniteMagnitude) else { return nil }
        return Float(value)
    }

    /// The FLOAT a number’s text is, in SQL. MySQL compares the DOUBLE each side is, and a FLOAT is rarely the DOUBLE its
    /// digits are (a FLOAT showing 1.1 is 1.100000023841858), so a number FLOAT doesn’t hold exactly is made one:
    /// `CAST(1.1 AS FLOAT)` (`castsToFloat`, MySQL 8.0.17 and later), or the DOUBLE that FLOAT is, before that. A number
    /// FLOAT holds (`2.5`, `1234567`) and text that isn’t a FLOAT stay as they are.
    static func floatLiteral(_ text: String, castsToFloat: Bool = true) -> String {
        guard let value = float(text), Double(value) != double(text) else { return text }
        return castsToFloat ? "CAST(" + text + " AS FLOAT)" : Self.text(Double(value))
    }

    /// A number as a condition compares a FLOAT column with it: the FLOAT that shows it (`floatLiteral`), so a value as
    /// PuggleDB shows it finds its rows, or the number itself when no FLOAT shows it (`16777217`, or one past FLOAT’s
    /// range).
    static func floatOperand(_ text: String, castsToFloat: Bool = true) -> String {
        guard let value = float(text), double(floatText(value)) == double(text) else { return text }
        return floatLiteral(text, castsToFloat: castsToFloat)
    }

    /// A number with a fixed count of decimals, rounded from its exact binary value, as FLOAT(M,D) and DOUBLE(M,D)
    /// columns show it.
    static func fixed(_ value: Double, decimals: Int) -> String {
        guard value.isFinite else { return text(value) }
        return String(format: "%.\(Swift.max(Swift.min(decimals, 30), 0))f", value)
    }

    /// Swift’s shortest digits (`1.2345678901234568e+17`, `100.0`, `5e-324`) laid out the way MySQL lays out a DOUBLE.
    static func laidOut(_ description: String) -> String {
        var bytes = Array(description.utf8)[...]
        let isNegative = bytes.first == UInt8(ascii: "-")
        if isNegative { bytes = bytes.dropFirst() }
        var exponent = 0
        var mantissa = bytes
        if let marker = bytes.firstIndex(where: { $0 == UInt8(ascii: "e") || $0 == UInt8(ascii: "E") }) {
            mantissa = bytes[..<marker]
            exponent = Int(String(decoding: bytes[(marker + 1)...], as: UTF8.self)) ?? 0
        }
        var digits: [UInt8] = []
        var point: Int?
        for byte in mantissa {
            if byte == UInt8(ascii: ".") { point = digits.count } else { digits.append(byte) }
        }
        var position = (point ?? digits.count) + exponent
        while digits.count > 1, digits.first == UInt8(ascii: "0") {
            digits.removeFirst()
            position -= 1
        }
        while digits.count > 1, digits.last == UInt8(ascii: "0") { digits.removeLast() }
        return laidOut(digits: digits, position: position, isNegative: isNegative)
    }

    /// Significant digits (ASCII, no leading or trailing zeros) worth 0.d₁d₂… × 10^position, laid out the way MySQL’s
    /// own conversion does when the field is wide enough: fixed notation for positions from -14 to 15 and for numbers
    /// with a fraction, otherwise `d.ddde±n` with no plus sign and no leading zeros in the exponent.
    static func laidOut(digits: [UInt8], position: Int, isNegative: Bool) -> String {
        var output: [UInt8] = isNegative ? [UInt8(ascii: "-")] : []
        let count = digits.count
        let zero = UInt8(ascii: "0")
        if position >= -14 && (position <= 15 || count > position) {
            if position <= 0 {
                output += [zero, UInt8(ascii: ".")] + Array(repeating: zero, count: -position) + digits
            } else if position < count {
                output += digits[..<position] + [UInt8(ascii: ".")] + digits[position...]
            } else {
                output += digits + Array(repeating: zero, count: position - count)
            }
        } else {
            output.append(digits[0])
            if count > 1 { output += [UInt8(ascii: ".")] + digits[1...] }
            output.append(UInt8(ascii: "e"))
            output += Array(String(position - 1).utf8)
        }
        return String(decoding: output, as: UTF8.self)
    }

    /// A floating point number read from text (spaces around allowed); nil for text that isn’t a decimal number, and
    /// for NaN, infinity and hex.
    static func double(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.allSatisfy({ ($0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9")) || $0 == UInt8(ascii: ".")
                || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "+") || $0 == UInt8(ascii: "e") || $0 == UInt8(ascii: "E") }),
              let value = Double(trimmed) else { return nil }
        return value
    }

    // MARK: DECIMAL

    /// A decimal number written out in full, without an exponent (`1.5e3` is `1500`, `-.05` is `-0.05`).
    static func plain(_ number: RelationalDecimalText) -> String {
        guard !number.digits.isEmpty else { return "0" }
        let zero = UInt8(ascii: "0")
        let digits = number.digits.map { $0 + zero }
        var output: [UInt8] = number.isNegative ? [UInt8(ascii: "-")] : []
        let position = number.exponent
        if position <= 0 {
            output += [zero, UInt8(ascii: ".")] + Array(repeating: zero, count: -position) + digits
        } else if position >= digits.count {
            output += digits + Array(repeating: zero, count: position - digits.count)
        } else {
            output += digits[..<position] + [UInt8(ascii: ".")] + digits[position...]
        }
        return String(decoding: output, as: UTF8.self)
    }

    /// The largest value of `decimal(precision, scale)`: "999.99" for (5,2).
    static func largestDecimal(precision: Int, scale: Int) -> String {
        let whole = String(repeating: "9", count: Swift.max(precision - scale, 0))
        let fraction = String(repeating: "9", count: Swift.max(scale, 0))
        return (whole.isEmpty ? "0" : whole) + (fraction.isEmpty ? "" : "." + fraction)
    }
}

// MARK: Bits

/// BIT(n) values: binary digits, n wide.
enum MySQLBits {
    /// A BIT value’s bytes (most significant first) as `width` binary digits, at most 64 (BIT’s widest, however wide the
    /// server says the column is); more when bits are set past the width.
    static func text(_ bytes: UnsafeRawBufferPointer, width: Int) -> String {
        var digits: [UInt8] = []
        digits.reserveCapacity(bytes.count * 8)
        for byte in bytes {
            for shift in stride(from: 7, through: 0, by: -1) { digits.append(byte >> UInt8(shift) & 1 == 1 ? UInt8(ascii: "1") : UInt8(ascii: "0")) }
        }
        let wanted = Swift.min(Swift.max(width, 1), 64)
        if digits.count > wanted {
            let extra = digits.count - wanted
            let firstOne = digits.firstIndex(of: UInt8(ascii: "1")) ?? digits.count
            digits.removeFirst(Swift.min(extra, firstOne))
        } else if digits.count < wanted {
            digits.insert(contentsOf: Array(repeating: UInt8(ascii: "0"), count: wanted - digits.count), at: 0)
        }
        return String(decoding: digits, as: UTF8.self)
    }

    /// The value of binary digits (spaces around allowed, and MySQL’s `b'…'` form), and how many bits it needs; nil
    /// for text that isn’t binary digits or needs more than 64 bits.
    static func value(_ text: String) -> (value: UInt64, bits: Int)? {
        var body = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if (body.hasPrefix("b'") || body.hasPrefix("B'")), body.hasSuffix("'"), body.count >= 3 { body = body.dropFirst(2).dropLast() }
        guard !body.isEmpty, body.allSatisfy({ $0 == "0" || $0 == "1" }) else { return nil }
        let significant = body.drop { $0 == "0" }
        guard significant.count <= 64 else { return nil }
        var value: UInt64 = 0
        for digit in significant { value = value << 1 | (digit == "1" ? 1 : 0) }
        return (value, significant.count)
    }
}
