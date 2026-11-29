import Foundation

// MARK: Vector bytes

/// Turns numbers into the bytes a vector field stores (little-endian, in the field’s number type) and back.
public enum RedisQueryBuilderVectorEncoding {
    /// The numbers as a blob of `type`. Integers are rounded and clamped to their range; 16-bit floats are rounded to
    /// the nearest value they can hold.
    public static func encode(_ numbers: [Double], as type: RedisIndexVectorType) -> Data {
        var data = Data(capacity: numbers.count * type.byteCount)
        for number in numbers {
            switch type {
            case .float32:
                append(Float(number).bitPattern, to: &data)
            case .float64:
                append(number.bitPattern, to: &data)
            case .float16:
                append(halfBits(Float(number)), to: &data)
            case .bfloat16:
                append(bfloatBits(Float(number)), to: &data)
            case .int8:
                data.append(UInt8(bitPattern: Int8(max(-128, min(127, number.rounded())))))
            case .uint8:
                data.append(UInt8(max(0, min(255, number.rounded()))))
            }
        }
        return data
    }

    /// The numbers in a blob of `type`, each as the shortest decimal that encodes back to the same bytes (so a FLOAT32
    /// 0.1 reads as 0.1, not 0.10000000149011612); nil when its length isn’t a whole number of elements.
    public static func decode(_ blob: Data, as type: RedisIndexVectorType) -> [Double]? {
        guard !blob.isEmpty, blob.count.isMultiple(of: type.byteCount) else { return nil }
        let bytes = [UInt8](blob)
        var numbers: [Double] = []
        numbers.reserveCapacity(bytes.count / type.byteCount)
        var index = 0
        while index < bytes.count {
            func integer(_ count: Int) -> UInt64 {
                (0..<count).reduce(UInt64(0)) { $0 | UInt64(bytes[index + $1]) << (8 * UInt64($1)) }
            }
            switch type {
            case .float32:
                let value = Float(bitPattern: UInt32(integer(4)))
                numbers.append(value.isFinite ? Double(value.description) ?? Double(value) : Double(value))
            case .float64:
                numbers.append(Double(bitPattern: integer(8)))
            case .float16, .bfloat16:
                let element = Data(bytes[index..<(index + 2)])
                let value = type == .float16 ? Double(floatFromHalf(UInt16(integer(2)))) : Double(Float(bitPattern: UInt32(integer(2)) << 16))
                numbers.append(shortest(value, encodingTo: element, as: type))
            case .int8:
                numbers.append(Double(Int8(bitPattern: bytes[index])))
            case .uint8:
                numbers.append(Double(bytes[index]))
            }
            index += type.byteCount
        }
        return numbers
    }

    /// The shortest decimal near `value` that encodes to `element` in `type`.
    private static func shortest(_ value: Double, encodingTo element: Data, as type: RedisIndexVectorType) -> Double {
        guard value.isFinite else { return value }
        for digits in 1...9 {
            if let candidate = Double(String(format: "%.\(digits)g", value)), encode([candidate], as: type) == element { return candidate }
        }
        return value
    }

    /// The numbers in pasted text: separated by commas, spaces, semicolons or new lines, perhaps in brackets
    /// (`[0.1, 0.2, 0.3]`, `0.1 0.2 0.3`); nil when anything else is there or there are none.
    public static func numbers(in text: String) -> [Double]? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]") { trimmed = String(trimmed.dropFirst().dropLast()) }
        let parts = trimmed.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isWhitespace }).map(String.init)
        guard !parts.isEmpty else { return nil }
        var numbers: [Double] = []
        for part in parts {
            guard let number = Double(part), number.isFinite else { return nil }
            numbers.append(number)
        }
        return numbers
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    /// IEEE 754 half precision bits for a float, rounded to nearest even.
    static func halfBits(_ value: Float) -> UInt16 {
        let bits = value.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        let exponent = Int((bits >> 23) & 0xFF)
        var mantissa = bits & 0x7F_FFFF
        if exponent == 0xFF { return sign | 0x7C00 | (mantissa != 0 ? 0x200 : 0) }
        let halfExponent = exponent - 127 + 15
        if halfExponent >= 0x1F { return sign | 0x7C00 }
        if halfExponent <= 0 {
            guard halfExponent >= -10 else { return sign }
            mantissa |= 0x80_0000
            let shift = UInt32(14 - halfExponent)
            var half = mantissa >> shift
            let remainder = mantissa & ((1 << shift) - 1)
            let halfway = UInt32(1) << (shift - 1)
            if remainder > halfway || (remainder == halfway && half & 1 == 1) { half += 1 }
            return sign | UInt16(half)
        }
        var half = UInt32(halfExponent) << 10 | mantissa >> 13
        let remainder = mantissa & 0x1FFF
        if remainder > 0x1000 || (remainder == 0x1000 && half & 1 == 1) { half += 1 }
        return sign | UInt16(truncatingIfNeeded: half)
    }

    /// The float a half precision value holds.
    static func floatFromHalf(_ half: UInt16) -> Float {
        let sign = UInt32(half & 0x8000) << 16
        let exponent = Int((half >> 10) & 0x1F)
        let mantissa = UInt32(half & 0x3FF)
        if exponent == 0 {
            if mantissa == 0 { return Float(bitPattern: sign) }
            let value = Float(mantissa) / 1024 * pow(2, -14)
            return sign == 0 ? value : -value
        }
        if exponent == 0x1F { return Float(bitPattern: sign | 0x7F80_0000 | mantissa << 13) }
        return Float(bitPattern: sign | UInt32(exponent - 15 + 127) << 23 | mantissa << 13)
    }

    /// The top 16 bits of a float, rounded to nearest even.
    static func bfloatBits(_ value: Float) -> UInt16 {
        let bits = value.bitPattern
        if value.isNaN { return UInt16(bits >> 16) | 0x40 }
        let rounding = UInt32(0x7FFF) + ((bits >> 16) & 1)
        return UInt16((bits &+ rounding) >> 16)
    }
}

// MARK: Vectors from documents

extension RedisQueryBuilder {
    /// A vector taken from another document’s vector field, for a vector search: `HGET key field` for a hash (the
    /// blob as stored), or `JSON.GET key path` for a JSON document (its numbers, encoded in the field’s type). Keys
    /// are read in database 0, where search indexes live.
    public static func vector(fromKey key: RedisKey, field: String, keyType: RedisIndexKeyType, dataType: RedisIndexVectorType, dimensions: Int?,
                              session: any RedisSession) async throws -> RedisQueryBuilderVector {
        let bytes: Data
        switch keyType {
        case .hash:
            let reply = try await session.send(RedisCommand("HGET", RedisArgument(key.bytes), RedisArgument(field)), database: RedisIndexes.database)
            guard let data = reply.data else {
                throw RedisSearchError(RedisError(message: "ERR \(key.text) has no field \(field)."))
            }
            bytes = data
        case .json:
            let path = field.hasPrefix("$") ? field : "$." + field
            let reply = try await session.send(RedisCommand("JSON.GET", RedisArgument(key.bytes), RedisArgument(path)), database: RedisIndexes.database)
            guard let text = reply.string, let numbers = jsonNumbers(text) else {
                throw RedisSearchError(RedisError(message: "ERR \(key.text) has no list of numbers at \(path)."))
            }
            bytes = RedisQueryBuilderVectorEncoding.encode(numbers, as: dataType)
        }
        return RedisQueryBuilderVector(source: .key(RedisQueryBuilderVectorKey(key: key.bytes, field: field, bytes: bytes)), dataType: dataType,
                                       dimensions: dimensions)
    }

    /// The numbers in `JSON.GET`’s reply: `[[0.1, 0.2]]` for a JSONPath, `[0.1, 0.2]` for a legacy path.
    static func jsonNumbers(_ text: String) -> [Double]? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]) else { return nil }
        var value: Any = object
        if let outer = value as? [Any], outer.count == 1, outer.first is [Any] { value = outer[0] }
        guard let list = value as? [Any], !list.isEmpty else { return nil }
        var numbers: [Double] = []
        for element in list {
            guard let number = element as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            numbers.append(number.doubleValue)
        }
        return numbers
    }
}
