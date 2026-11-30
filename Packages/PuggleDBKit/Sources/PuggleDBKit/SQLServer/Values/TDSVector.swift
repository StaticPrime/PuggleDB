import Foundation

/// `vector(n)` and `vector(n, float16)` values (SQL Server 2025 and Azure SQL Database): an 8-byte header (layout
/// 0xA9, version 1, the dimension count, the element type), then the elements little-endian. As text they’re a JSON
/// array of numbers, each in the shortest form that reads back as the same element: `[1,2.5,-0.125]`.
enum TDSVector {
    /// The header’s first byte, the only layout there is.
    static let layout: UInt8 = 0xA9

    /// The bytes an element takes: 4 for float32 (element type 0), 2 for float16 (1).
    static func elementSize(_ elementType: Int) -> Int { elementType == 1 ? 2 : 4 }

    /// The dimension count a `vector`’s type info implies: its byte length less the header, over the element size.
    static func dimensions(length: Int, elementType: Int) -> Int {
        Swift.max(length - 8, 0) / elementSize(elementType)
    }

    /// A vector’s JSON array.
    static func text(_ bytes: UnsafeRawBufferPointer) throws -> String {
        guard bytes.count >= 8, bytes[0] == layout else { throw SQLServerValueError("The server sent a vector in a layout PuggleDB doesn’t know.") }
        let count = Int(TDSBytes.unsigned(bytes, 2, 2))
        let elementType = Int(bytes[4])
        guard elementType == 0 || elementType == 1 else {
            throw SQLServerValueError("The server sent a vector of an element type PuggleDB doesn’t know (\(elementType)).")
        }
        let size = elementSize(elementType)
        guard bytes.count == 8 + count * size else { throw SQLServerValueError.length(bytes.count, of: "a vector of \(count)", expected: "\(8 + count * size)") }
        var text = "["
        text.reserveCapacity(count * 10 + 2)
        for index in 0..<count {
            if index > 0 { text += "," }
            let offset = 8 + index * size
            if elementType == 0 {
                text += TDSNumbers.shortest(Float(bitPattern: UInt32(TDSBytes.unsigned(bytes, offset, 4))))
            } else {
                text += shortestHalf(UInt16(TDSBytes.unsigned(bytes, offset, 2)))
            }
        }
        return text + "]"
    }

    /// A vector’s bytes from its JSON array, which must have `dimensions` numbers when that’s known.
    static func bytes(_ text: String, dimensions: Int?, elementType: Int) throws -> [UInt8] {
        let values = try numbers(text).get()
        if let dimensions, dimensions > 0, values.count != dimensions {
            throw SQLServerValueError("That vector has \(values.count) number\(values.count == 1 ? "" : "s"), but the column holds \(dimensions).")
        }
        var bytes: [UInt8] = [layout, 0x01] + TDSBytes.littleEndian(UInt64(values.count), count: 2) + [UInt8(elementType), 0, 0, 0]
        for value in values {
            if elementType == 1 {
                guard let half = half(from: Float(value)) else {
                    throw SQLServerValueError("\(TDSNumbers.shortest(value)) is out of range for a float16 vector, which holds up to 65504.")
                }
                bytes += TDSBytes.littleEndian(UInt64(half), count: 2)
            } else {
                let single = Float(value)
                guard single.isFinite else { throw SQLServerValueError("\(TDSNumbers.shortest(value)) is out of range for a float32 vector.") }
                bytes += TDSBytes.littleEndian(UInt64(single.bitPattern), count: 4)
            }
        }
        return bytes
    }

    /// The numbers of a JSON array of numbers (`[1, 2.5, -3e2]`), or a sentence about why the text isn’t one.
    static func numbers(_ text: String) -> Result<[Double], SQLServerValueError> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let problem = SQLServerValueError("That isn’t a vector: write it as a JSON array of numbers, like [0.1, 2, -3.5].")
        guard trimmed.hasPrefix("["), trimmed.hasSuffix("]") else { return .failure(problem) }
        let inside = trimmed.dropFirst().dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inside.isEmpty else { return .failure(SQLServerValueError("A vector needs at least one number.")) }
        var values: [Double] = []
        for item in inside.split(separator: ",", omittingEmptySubsequences: false) {
            let number = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isJSONNumber(number), let value = Double(number), value.isFinite else {
                return .failure(SQLServerValueError("That isn’t a vector: “\(number)” isn’t a number."))
            }
            values.append(value)
        }
        return .success(values)
    }

    /// Whether `text` is a JSON number: `-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?`.
    private static func isJSONNumber(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        var index = 0
        func digits() -> Int {
            let start = index
            while index < bytes.count, bytes[index] >= UInt8(ascii: "0"), bytes[index] <= UInt8(ascii: "9") { index += 1 }
            return index - start
        }
        if index < bytes.count, bytes[index] == UInt8(ascii: "-") { index += 1 }
        let start = index
        guard digits() > 0, !(bytes[start] == UInt8(ascii: "0") && index - start > 1) else { return false }
        if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
            index += 1
            guard digits() > 0 else { return false }
        }
        if index < bytes.count, bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E") {
            index += 1
            if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") { index += 1 }
            guard digits() > 0 else { return false }
        }
        return index == bytes.count
    }

    // MARK: Half precision

    /// A float16’s value.
    static func float(fromHalf bits: UInt16) -> Float {
        let sign: UInt32 = UInt32(bits >> 15) << 31
        let exponent = Int(bits >> 10 & 0x1F)
        let mantissa = UInt32(bits & 0x3FF)
        switch exponent {
        case 0:
            // Zero, or a subnormal number of 2⁻²⁴ units.
            let value = Float(mantissa) * Float(bitPattern: 0x3380_0000)
            return sign == 0 ? value : -value
        case 31:
            return Float(bitPattern: sign | 0x7F80_0000 | mantissa << 13)
        default:
            return Float(bitPattern: sign | UInt32(exponent - 15 + 127) << 23 | mantissa << 13)
        }
    }

    /// The float16 nearest `value` (ties to even); nil when it’s past float16’s range or isn’t a number.
    static func half(from value: Float) -> UInt16? {
        guard value.isFinite else { return nil }
        let bits = value.bitPattern
        let sign = UInt16(bits >> 16 & 0x8000)
        let exponent = Int(bits >> 23 & 0xFF) - 127
        let mantissa = bits & 0x7F_FFFF
        if exponent >= -14 {
            var halfExponent = exponent + 15
            var halfMantissa = mantissa >> 13
            let rest = mantissa & 0x1FFF
            if rest > 0x1000 || (rest == 0x1000 && halfMantissa & 1 == 1) { halfMantissa += 1 }
            if halfMantissa == 0x400 {
                halfMantissa = 0
                halfExponent += 1
            }
            guard halfExponent < 31 else { return nil }
            return sign | UInt16(halfExponent) << 10 | UInt16(halfMantissa)
        }
        // Subnormal: the value in 2⁻²⁴ units, rounded to even.
        let full = mantissa | 0x80_0000
        let shift = -(exponent + 1)
        guard shift <= 24 else { return sign }
        var count = full >> UInt32(shift)
        let rest = full & ((1 << UInt32(shift)) - 1)
        let halfway: UInt32 = 1 << UInt32(shift - 1)
        if rest > halfway || (rest == halfway && count & 1 == 1) { count += 1 }
        return sign | UInt16(count)
    }

    /// A float16 in the fewest significant digits that read back as the same float16; a whole number exactly (65504,
    /// not 65500).
    static func shortestHalf(_ bits: UInt16) -> String {
        let value = Double(float(fromHalf: bits))
        guard value.isFinite, value != 0 else { return value == 0 ? (bits & 0x8000 != 0 ? "-0" : "0") : TDSNumbers.shortest(value) }
        if value == value.rounded() { return String(Int(value)) }
        let magnitude = Int((abs(value)).log10Floor)
        for digits in 1...5 {
            let scale = pow(10.0, Double(digits - 1 - magnitude))
            let rounded = (value * scale).rounded() / scale
            if half(from: Float(rounded)) == bits { return TDSNumbers.shortest(rounded) }
        }
        return TDSNumbers.shortest(value)
    }
}

extension Double {
    /// ⌊log₁₀ x⌋ for a positive finite number.
    fileprivate var log10Floor: Double { Foundation.floor(Foundation.log10(self)) }
}
