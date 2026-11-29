import Foundation

/// Protocol Buffers read without a schema: a message becomes an object keyed by field number, a field that repeats
/// becomes an array of its values in order. Varints show as signed 64-bit integers (negative numbers are how int32
/// and int64 fields store them); 64-bit and 32-bit fields as a float when the bits make an ordinary one, else as an
/// integer; length-delimited fields as text when they’re printable text, else as a nested message when they read as
/// one, else as text or escaped bytes. Groups read as nested messages.
enum RedisProtobuf {
    /// The message the bytes hold. Empty bytes aren’t a message.
    static func decode(_ bytes: [UInt8]) throws(RedisFormatProblem) -> RedisJSONNode {
        guard !bytes.isEmpty else { throw RedisFormatProblem("it’s empty") }
        return try RedisFormatStack.decode { (limit) throws(RedisFormatProblem) in
            var reader = RedisFormatBytes(bytes)
            return try message(&reader, depth: 0, limit: limit, endGroup: nil)
        }
    }

    /// Reads fields until the reader’s end (or the end of the group with field number `endGroup`).
    private static func message(_ reader: inout RedisFormatBytes, depth: Int, limit: Int, endGroup: UInt64?) throws(RedisFormatProblem) -> RedisJSONNode {
        try RedisFormatProblem.check(depth: depth, limit: limit)
        var order: [UInt64] = []
        var values: [UInt64: [RedisJSONNode]] = [:]
        var closed = false
        fields: while !reader.isAtEnd {
            let offset = reader.index
            let tag = try varint(&reader)
            let field = tag >> 3
            let wireType = tag & 0x07
            guard field > 0, field <= 0x1FFF_FFFF else { throw RedisFormatProblem("field number \(field) at offset \(offset) isn’t allowed") }
            let value: RedisJSONNode
            switch wireType {
            case 0:
                value = .integer(Int64(bitPattern: try varint(&reader)))
            case 1:
                value = number64(try reader.littleEndian(8))
            case 2:
                let length = try varint(&reader)
                guard length <= UInt64(reader.remaining) else { throw RedisFormatProblem("a field at offset \(offset) is longer than the bytes left") }
                let start = reader.index
                reader.index += Int(length)
                value = try lengthDelimited(reader.bytes, start..<reader.index, depth: depth, limit: limit)
            case 3:
                value = try message(&reader, depth: depth + 1, limit: limit, endGroup: field)
            case 4:
                guard field == endGroup else { throw RedisFormatProblem("a group ends at offset \(offset) where none started") }
                closed = true
                break fields
            case 5:
                value = number32(UInt32(try reader.littleEndian(4)))
            default:
                throw RedisFormatProblem("wire type \(wireType) at offset \(offset) doesn’t exist")
            }
            if values[field] == nil { order.append(field) }
            values[field, default: []].append(value)
        }
        if endGroup != nil, !closed { throw RedisFormatProblem("a group isn’t ended") }
        guard !order.isEmpty || endGroup != nil else { throw RedisFormatProblem("it has no fields") }
        return .object(order.map { field in
            let list = values[field] ?? []
            return RedisJSONNode.Member(String(field), list.count == 1 ? list[0] : .array(list))
        })
    }

    /// A length-delimited field: printable text, a nested message, other text, or bytes.
    private static func lengthDelimited(_ bytes: [UInt8], _ range: Range<Int>, depth: Int, limit: Int) throws(RedisFormatProblem) -> RedisJSONNode {
        let slice = bytes[range]
        if slice.isEmpty { return .string("") }
        if let text = RedisTextEscaping.validUTF8(slice), RedisTextEscaping.isPrintable(text) { return .string(text) }
        var nested = RedisFormatBytes(bytes, from: range.lowerBound, to: range.upperBound)
        do {
            return try message(&nested, depth: depth + 1, limit: limit, endGroup: nil)
        } catch {
            if error == .tooDeep || error == .needsDeepStack { throw error }
        }
        return .string(RedisFormatText.string(slice))
    }

    /// A varint of up to ten bytes.
    private static func varint(_ reader: inout RedisFormatBytes) throws(RedisFormatProblem) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<10 {
            let byte = try reader.byte()
            if index == 9, byte > 1 { throw RedisFormatProblem("a varint is longer than 64 bits") }
            value |= UInt64(byte & 0x7F) << UInt64(7 * index)
            if byte & 0x80 == 0 { return value }
        }
        throw RedisFormatProblem("a varint is longer than 64 bits")
    }

    /// A 64-bit field: a double when the bits make an ordinary one, else an integer.
    private static func number64(_ bits: UInt64) -> RedisJSONNode {
        let double = Double(bitPattern: bits)
        if double == 0 || (double.isFinite && abs(double) >= 1e-12 && abs(double) <= 1e18) { return .float(double) }
        return bits & (1 << 63) != 0 ? .integer(Int64(bitPattern: bits)) : .integer(bits)
    }

    /// A 32-bit field: a float when the bits make an ordinary one, else an integer.
    private static func number32(_ bits: UInt32) -> RedisJSONNode {
        let float = Float(bitPattern: bits)
        if float == 0 || (float.isFinite && abs(float) >= 1e-9 && abs(float) <= 1e12) { return .float(float) }
        return bits & (1 << 31) != 0 ? .integer(Int32(bitPattern: bits)) : .integer(bits)
    }
}
