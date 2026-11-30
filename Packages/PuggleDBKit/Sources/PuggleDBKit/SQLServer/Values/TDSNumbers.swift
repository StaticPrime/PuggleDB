import Foundation

/// SQL Server’s numbers: integers, `real` and `float` in their shortest exact text, `decimal` from its 128-bit
/// magnitude with every digit of its scale, `money` with four decimals, and `bit`; each read from its wire bytes and
/// written back from text. Nothing goes through a binary floating point value that wasn’t one to begin with.
enum TDSNumbers {
    // MARK: Integers

    /// `tinyint` (unsigned), `smallint`, `int` or `bigint`, by the byte count.
    static func integerText(_ bytes: UnsafeRawBufferPointer) throws -> String {
        switch bytes.count {
        case 1: return String(bytes[0])
        case 2: return String(Int16(bitPattern: UInt16(TDSBytes.unsigned(bytes, 0, 2))))
        case 4: return String(Int32(bitPattern: UInt32(TDSBytes.unsigned(bytes, 0, 4))))
        case 8: return String(Int64(bitPattern: TDSBytes.unsigned(bytes, 0, 8)))
        default: throw SQLServerValueError.length(bytes.count, of: "an integer", expected: "1, 2, 4 or 8")
        }
    }

    /// The ranges of the integer types, by byte count.
    static func integerRange(size: Int) -> (name: String, range: ClosedRange<Int64>) {
        switch size {
        case 1: ("tinyint", 0...255)
        case 2: ("smallint", Int64(Int16.min)...Int64(Int16.max))
        case 4: ("int", Int64(Int32.min)...Int64(Int32.max))
        default: ("bigint", Int64.min...Int64.max)
        }
    }

    /// A whole number’s text (spaces around and a sign allowed) as an integer, or a sentence about why it isn’t one of
    /// the type `size` bytes long.
    static func integer(_ text: String, size: Int) -> Result<Int64, SQLServerValueError> {
        let (name, range) = integerRange(size: size)
        guard let number = RelationalDecimalText(text, integerOnly: true), number.kind == .finite else {
            return .failure(SQLServerValueError("“\(text)” isn’t a whole number."))
        }
        guard let value = int64(number), range.contains(value) else {
            return .failure(SQLServerValueError("“\(text)” is out of range for \(name), which holds \(range.lowerBound) to \(range.upperBound)."))
        }
        return .success(value)
    }

    /// The integer bytes for `text`, little-endian, `size` bytes long.
    static func integerBytes(_ text: String, size: Int) throws -> [UInt8] {
        let value = try integer(text, size: size).get()
        return TDSBytes.littleEndian(UInt64(bitPattern: value), count: size)
    }

    /// An exact whole number as an `Int64`; nil when it has a fraction or doesn’t fit.
    static func int64(_ number: RelationalDecimalText) -> Int64? {
        guard number.kind == .finite else { return nil }
        if number.digits.isEmpty { return 0 }
        guard number.exponent >= number.digits.count, number.exponent <= 19 else { return nil }
        var magnitude: UInt64 = 0
        for position in 0..<number.exponent {
            let digit = position < number.digits.count ? UInt64(number.digits[position]) : 0
            let (product, overflow) = magnitude.multipliedReportingOverflow(by: 10)
            guard !overflow else { return nil }
            let (sum, carry) = product.addingReportingOverflow(digit)
            guard !carry else { return nil }
            magnitude = sum
        }
        if number.isNegative {
            guard magnitude <= UInt64(Int64.max) + 1 else { return nil }
            return magnitude == UInt64(Int64.max) + 1 ? Int64.min : -Int64(magnitude)
        }
        guard magnitude <= UInt64(Int64.max) else { return nil }
        return Int64(magnitude)
    }

    // MARK: bit

    /// `bit`: 1 or 0.
    static func bitText(_ bytes: UnsafeRawBufferPointer) throws -> String {
        guard bytes.count == 1 else { throw SQLServerValueError.length(bytes.count, of: "a bit", expected: "1") }
        return bytes[0] == 0 ? "0" : "1"
    }

    /// `bit` from text as SQL Server reads it: true or false in any case, or a whole number (anything but 0 is 1).
    static func bit(_ text: String) -> Result<UInt8, SQLServerValueError> {
        let word = text.trimmingCharacters(in: .whitespaces).lowercased()
        if word == "true" { return .success(1) }
        if word == "false" { return .success(0) }
        guard let number = RelationalDecimalText(word, integerOnly: true), number.kind == .finite else {
            return .failure(SQLServerValueError("“\(text)” isn’t a bit: write 1 or 0, or true or false."))
        }
        return .success(number.isZero ? 0 : 1)
    }

    // MARK: real and float

    /// `real` or `float`, by the byte count, in the shortest text that reads back as the same value.
    static func floatText(_ bytes: UnsafeRawBufferPointer) throws -> String {
        switch bytes.count {
        case 4: return shortest(Float(bitPattern: UInt32(TDSBytes.unsigned(bytes, 0, 4))))
        case 8: return shortest(Double(bitPattern: TDSBytes.unsigned(bytes, 0, 8)))
        default: throw SQLServerValueError.length(bytes.count, of: "a floating point number", expected: "4 or 8")
        }
    }

    /// The shortest text that reads back as `value`, as SQL Server’s tools write it: `1`, `0.1`, `1E+20`, `1E-07`.
    static func shortest(_ value: Double) -> String {
        tidy(value.description)
    }

    /// The shortest text that reads back as `value` as a `real`.
    static func shortest(_ value: Float) -> String {
        tidy(value.description)
    }

    /// `1.0` as `1`, `1e+20` as `1E+20`.
    private static func tidy(_ text: String) -> String {
        var text = text
        if text.hasSuffix(".0") { text.removeLast(2) }
        if let exponent = text.firstIndex(of: "e") { text.replaceSubrange(exponent...exponent, with: "E") }
        return text
    }

    /// A `float` (8 bytes) or `real` (4 bytes) from text, or a sentence about why it can’t be one.
    static func floatingPoint(_ text: String, size: Int) -> Result<Double, SQLServerValueError> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = size == 4 ? "real" : "float"
        guard !trimmed.isEmpty, !trimmed.contains(where: { $0 == "x" || $0 == "X" || $0 == "_" }), let value = Double(trimmed) else {
            return .failure(SQLServerValueError("“\(text)” isn’t a number."))
        }
        guard value.isFinite else {
            if value.isNaN || trimmed.lowercased().contains("inf") { return .failure(SQLServerValueError("SQL Server can’t store NaN or infinity in \(name).")) }
            return .failure(SQLServerValueError("“\(text)” is out of range for \(name)."))
        }
        if size == 4 {
            guard let single = Float(trimmed), single.isFinite else { return .failure(SQLServerValueError("“\(text)” is out of range for real.")) }
            return .success(Double(single))
        }
        return .success(value)
    }

    /// The bytes of `text` as a `real` or `float`, little-endian.
    static func floatBytes(_ text: String, size: Int) throws -> [UInt8] {
        let value = try floatingPoint(text, size: size).get()
        if size == 4 { return TDSBytes.littleEndian(UInt64(Float(value).bitPattern), count: 4) }
        return TDSBytes.littleEndian(value.bitPattern, count: 8)
    }

    // MARK: decimal and numeric

    /// The value bytes of a `decimal(precision, …)`: a sign byte and 4, 8, 12 or 16 bytes of magnitude.
    static func decimalLength(precision: Int) -> Int {
        precision <= 9 ? 5 : precision <= 19 ? 9 : precision <= 28 ? 13 : 17
    }

    /// `decimal` or `numeric`: a sign byte (1 for zero and up), then the magnitude × 10^scale, little-endian. Every digit
    /// of the scale shows, trailing zeros too (`1.50`).
    static func decimalText(_ bytes: UnsafeRawBufferPointer, scale: Int) throws -> String {
        guard [5, 9, 13, 17].contains(bytes.count) else { throw SQLServerValueError.length(bytes.count, of: "a decimal", expected: "5, 9, 13 or 17") }
        guard (0...38).contains(scale) else { throw SQLServerValueError("The server described a decimal with a scale of \(scale), past 38.") }
        let low = TDSBytes.unsigned(bytes, 1, Swift.min(8, bytes.count - 1))
        let high = bytes.count > 9 ? TDSBytes.unsigned(bytes, 9, bytes.count - 9) : 0
        let digits = decimalDigits(high: high, low: low)
        let isNegative = bytes[0] == 0 && (high != 0 || low != 0)
        return placingPoint(in: digits, scale: scale, isNegative: isNegative)
    }

    /// `digits` (an unsigned integer’s) with a decimal point `scale` digits from the right: `150` at scale 2 is `1.50`,
    /// `5` is `0.05`.
    static func placingPoint(in digits: String, scale: Int, isNegative: Bool) -> String {
        let sign = isNegative ? "-" : ""
        guard scale > 0 else { return sign + digits }
        let count = digits.utf8.count
        if count > scale {
            let point = digits.utf8.index(digits.utf8.startIndex, offsetBy: count - scale)
            return sign + String(digits[..<point]) + "." + String(digits[point...])
        }
        return sign + "0." + String(repeating: "0", count: scale - count) + digits
    }

    /// A 128-bit unsigned integer in decimal.
    static func decimalDigits(high: UInt64, low: UInt64) -> String {
        if high == 0 { return String(low) }
        let chunk: UInt64 = 10_000_000_000_000_000_000
        var (upper, lower) = (high, low)
        var chunks: [UInt64] = []
        while upper != 0 {
            let quotientHigh = upper / chunk
            let (quotientLow, remainder) = chunk.dividingFullWidth((high: upper % chunk, low: lower))
            chunks.append(remainder)
            (upper, lower) = (quotientHigh, quotientLow)
        }
        var text = String(lower)
        for part in chunks.reversed() {
            let digits = String(part)
            text += String(repeating: "0", count: 19 - digits.utf8.count) + digits
        }
        return text
    }

    /// A number’s text as a `decimal(precision, scale)`: rounded to the scale, half away from zero as SQL Server
    /// rounds, or a sentence about why it doesn’t fit.
    static func decimal(_ text: String, precision: Int, scale: Int, typeName: String) -> Result<RelationalDecimalText, SQLServerValueError> {
        guard let number = RelationalDecimalText(text), number.kind == .finite else {
            if let number = RelationalDecimalText(text), number.kind != .finite {
                return .failure(SQLServerValueError("SQL Server can’t store NaN or infinity in \(typeName)."))
            }
            return .failure(SQLServerValueError("“\(text)” isn’t a number."))
        }
        let rounded = number.rounded(toScale: scale)
        if !rounded.digits.isEmpty, rounded.exponent > precision - scale {
            let room = precision - scale
            if room <= 0 { return .failure(SQLServerValueError("“\(text)” is too big for \(typeName), which holds numbers under 1.")) }
            let digits = "\(room) digit\(room == 1 ? "" : "s")"
            return .failure(SQLServerValueError("“\(text)” is too big for \(typeName), which holds up to \(digits) before the decimal point."))
        }
        return .success(rounded)
    }

    /// The value bytes of `text` as a `decimal(precision, scale)`: a sign byte and the magnitude’s bytes.
    static func decimalBytes(_ text: String, precision: Int, scale: Int) throws -> [UInt8] {
        let number = try decimal(text, precision: precision, scale: scale, typeName: "decimal(\(precision),\(scale))").get()
        let (high, low) = unscaled(number, scale: scale)
        let length = decimalLength(precision: precision)
        let magnitude = TDSBytes.littleEndian(low, count: 8) + TDSBytes.littleEndian(high, count: 8)
        return [number.isNegative ? 0 : 1] + Array(magnitude.prefix(length - 1))
    }

    /// The number × 10^scale as a 128-bit integer (the number already rounded to the scale and fitting 38 digits).
    static func unscaled(_ number: RelationalDecimalText, scale: Int) -> (high: UInt64, low: UInt64) {
        guard !number.digits.isEmpty else { return (0, 0) }
        let count = number.exponent + scale
        var high: UInt64 = 0
        var low: UInt64 = 0
        for position in 0..<Swift.max(count, 0) {
            let digit = position < number.digits.count ? UInt64(number.digits[position]) : 0
            // (high, low) = (high, low) × 10 + digit
            let lowProduct = low.multipliedFullWidth(by: 10)
            let (newLow, carry) = lowProduct.low.addingReportingOverflow(digit)
            low = newLow
            high = high &* 10 &+ lowProduct.high &+ (carry ? 1 : 0)
        }
        return (high, low)
    }

    /// The most digits a number can have before the point to fit `decimal(precision, scale)`.
    static func decimalFits(_ number: RelationalDecimalText, precision: Int, scale: Int) -> Bool {
        let rounded = number.rounded(toScale: scale)
        return rounded.digits.isEmpty || rounded.exponent <= precision - scale
    }

    // MARK: money and smallmoney

    /// `smallmoney` (4 bytes) or `money` (8 bytes, its more significant half first), with four decimals.
    static func moneyText(_ bytes: UnsafeRawBufferPointer) throws -> String {
        let raw: Int64
        switch bytes.count {
        case 4: raw = Int64(Int32(bitPattern: UInt32(TDSBytes.unsigned(bytes, 0, 4))))
        case 8: raw = Int64(bitPattern: TDSBytes.unsigned(bytes, 0, 4) << 32 | TDSBytes.unsigned(bytes, 4, 4))
        default: throw SQLServerValueError.length(bytes.count, of: "an amount of money", expected: "4 or 8")
        }
        return moneyText(raw)
    }

    /// Ten-thousandths as an amount with four decimals: `-12.3400`.
    static func moneyText(_ raw: Int64) -> String {
        let magnitude = raw.magnitude
        let fraction = String(magnitude % 10_000)
        return (raw < 0 ? "-" : "") + String(magnitude / 10_000) + "." + String(repeating: "0", count: 4 - fraction.utf8.count) + fraction
    }

    /// An amount’s text as ten-thousandths: rounded to four decimals half away from zero, with a currency sign and
    /// thousands separators allowed as SQL Server allows them (`$1,234.56`), or a sentence about why it can’t be one.
    static func money(_ text: String, size: Int) -> Result<Int64, SQLServerValueError> {
        let name = size == 4 ? "smallmoney" : "money"
        var cleaned = text.trimmingCharacters(in: .whitespaces)
        var negative = false
        if cleaned.hasPrefix("-") {
            negative = true
            cleaned.removeFirst()
        } else if cleaned.hasPrefix("+") {
            cleaned.removeFirst()
        }
        if let first = cleaned.unicodeScalars.first, first.properties.generalCategory == .currencySymbol {
            cleaned.removeFirst()
        }
        cleaned = cleaned.replacingOccurrences(of: ",", with: "")
        guard let number = RelationalDecimalText((negative ? "-" : "") + cleaned), number.kind == .finite,
              !cleaned.hasPrefix("-"), !cleaned.hasPrefix("+") else {
            return .failure(SQLServerValueError("“\(text)” isn’t an amount of money."))
        }
        let rounded = number.rounded(toScale: 4)
        let range: ClosedRange<Int64> = size == 4 ? Int64(Int32.min)...Int64(Int32.max) : Int64.min...Int64.max
        let (high, low) = unscaled(rounded, scale: 4)
        let limit = rounded.isNegative ? UInt64(range.lowerBound.magnitude) : UInt64(range.upperBound)
        guard high == 0, low <= limit else {
            let bounds = size == 4 ? "-214,748.3648 to 214,748.3647" : "-922,337,203,685,477.5808 to 922,337,203,685,477.5807"
            return .failure(SQLServerValueError("“\(text)” is out of range for \(name), which holds \(bounds)."))
        }
        let value = rounded.isNegative ? (low == UInt64(Int64.max) + 1 ? Int64.min : -Int64(low)) : Int64(low)
        return .success(value)
    }

    /// The bytes of `text` as `smallmoney` (4) or `money` (8, its more significant half first).
    static func moneyBytes(_ text: String, size: Int) throws -> [UInt8] {
        let value = try money(text, size: size).get()
        if size == 4 { return TDSBytes.littleEndian(UInt64(UInt32(bitPattern: Int32(value))), count: 4) }
        let bits = UInt64(bitPattern: value)
        return TDSBytes.littleEndian(bits >> 32, count: 4) + TDSBytes.littleEndian(bits & 0xFFFF_FFFF, count: 4)
    }
}

// MARK: GUIDs

/// `uniqueidentifier`: 16 bytes whose first three groups are little-endian on the wire, shown in upper case.
enum TDSGUID {
    /// The hex digits, upper case.
    private static let hex = Array("0123456789ABCDEF".utf8)

    /// The wire bytes in the order the text shows them: the first group’s four bytes reversed, then the next two
    /// groups’ two bytes each reversed, then the last eight as they are.
    static let textOrder = [3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15]

    /// SQL Server’s order for sorting: bytes 10–15 first, then 8–9, 6–7, 4–5 and 0–3, in wire order.
    static let sortOrder = [10, 11, 12, 13, 14, 15, 8, 9, 6, 7, 4, 5, 0, 1, 2, 3]

    /// The GUID’s text from its 16 wire bytes.
    static func text(_ bytes: UnsafeRawBufferPointer) throws -> String {
        guard bytes.count == 16 else { throw SQLServerValueError.length(bytes.count, of: "a uniqueidentifier", expected: "16") }
        return TDSASCII.make(capacity: 36) { writer in
            for (position, index) in textOrder.enumerated() {
                if position == 4 || position == 6 || position == 8 || position == 10 { writer.byte(UInt8(ascii: "-")) }
                writer.byte(hex[Int(bytes[index] >> 4)])
                writer.byte(hex[Int(bytes[index] & 0x0F)])
            }
        }
    }

    /// The wire bytes for a GUID’s text: 8-4-4-4-12 hex digits, in braces or not, any case; nil for anything else.
    static func bytes(_ text: String) -> [UInt8]? {
        var characters = Array(text.trimmingCharacters(in: .whitespaces).utf8)[...]
        if characters.first == UInt8(ascii: "{") {
            guard characters.last == UInt8(ascii: "}") else { return nil }
            characters = characters.dropFirst().dropLast()
        }
        guard characters.count == 36 else { return nil }
        var ordered: [UInt8] = []
        var index = characters.startIndex
        for position in 0..<16 {
            if position == 4 || position == 6 || position == 8 || position == 10 {
                guard characters[index] == UInt8(ascii: "-") else { return nil }
                index += 1
            }
            guard let high = RelationalDecimalText.hexValue(characters[index]), let low = RelationalDecimalText.hexValue(characters[index + 1]) else {
                return nil
            }
            ordered.append(UInt8(high << 4 | low))
            index += 2
        }
        var wire = [UInt8](repeating: 0, count: 16)
        for (position, wireIndex) in textOrder.enumerated() { wire[wireIndex] = ordered[position] }
        return wire
    }
}

// MARK: Binary

/// Binary values as `0x` and upper-case hex digits.
enum TDSHex {
    /// The hex digits, upper case.
    private static let digits = Array("0123456789ABCDEF".utf8)

    /// `0x…` for the bytes, cut at `limit` bytes.
    static func text(_ bytes: UnsafeRawBufferPointer, limit: Int?) -> (text: String, isTruncated: Bool) {
        var count = bytes.count
        var isTruncated = false
        if let limit, count > limit {
            count = Swift.max(limit, 0)
            isTruncated = true
        }
        let text = String(unsafeUninitializedCapacity: 2 + count * 2) { buffer in
            buffer[0] = UInt8(ascii: "0")
            buffer[1] = UInt8(ascii: "x")
            for index in 0..<count {
                buffer[2 + index * 2] = digits[Int(bytes[index] >> 4)]
                buffer[3 + index * 2] = digits[Int(bytes[index] & 0x0F)]
            }
            return 2 + count * 2
        }
        return (text, isTruncated)
    }

    /// The bytes of `0x…` text (either case, an even number of digits; `0x` alone is empty); nil for other text.
    static func bytes(_ text: String) -> [UInt8]? {
        let characters = Array(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        guard characters.count >= 2, characters[0] == UInt8(ascii: "0"), characters[1] == UInt8(ascii: "x") || characters[1] == UInt8(ascii: "X"),
              characters.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(characters.count / 2 - 1)
        var index = 2
        while index < characters.count {
            guard let high = RelationalDecimalText.hexValue(characters[index]), let low = RelationalDecimalText.hexValue(characters[index + 1]) else {
                return nil
            }
            bytes.append(UInt8(high << 4 | low))
            index += 2
        }
        return bytes
    }
}
