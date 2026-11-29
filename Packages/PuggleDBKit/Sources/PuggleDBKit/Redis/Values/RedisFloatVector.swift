import Foundation

/// Vectors stored as raw floats, the way vector search stores embeddings: little-endian 32-bit or 64-bit floats, one
/// after another.
enum RedisFloatVector {
    /// The floats in the bytes, as a tree array of numbers. Throws when the length isn’t a whole number of floats.
    static func decode(_ bytes: [UInt8], width: Int) throws(RedisFormatProblem) -> RedisJSONNode {
        guard bytes.count % width == 0 else {
            throw RedisFormatProblem("its length, \(bytes.count) bytes, isn’t a multiple of \(width)")
        }
        var elements: [RedisJSONNode] = []
        elements.reserveCapacity(bytes.count / width)
        var index = 0
        while index < bytes.count {
            var bits: UInt64 = 0
            for offset in (0..<width).reversed() { bits = bits << 8 | UInt64(bytes[index + offset]) }
            elements.append(width == 4 ? .float(Float(bitPattern: UInt32(bits))) : .float(Double(bitPattern: bits)))
            index += width
        }
        return .array(elements)
    }
}
