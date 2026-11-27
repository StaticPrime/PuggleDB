extension BSONDocument {
    /// Canonical BSON bytes: arrays renumbered "0", "1", …, regex options sorted.
    ///
    /// - Parameter maxLevels: how deep the document may nest, counting itself as 1; deeper throws
    ///   `BSONEncodingError.nestedTooDeeply`. The default, `BSONNesting.maxCommandLevels` (103),
    ///   is for commands, which may hold a document three levels down; a document written on its
    ///   own (an export) passes `BSONNesting.maxLevels`.
    public func bsonBytes(maxLevels: Int = BSONNesting.maxCommandLevels) throws(BSONEncodingError) -> [UInt8] {
        var writer = BSONBytesWriter(maxLevels: maxLevels)
        try writer.writeDocument(self, level: 1)
        return writer.bytes
    }
}

/// Little-endian BSON writer. It recurses, but never past `maxLevels`: at 103 levels a debug build
/// needs well under a 512 KB worker thread's stack (it wrote 150 there, measured 2026-10-01).
struct BSONBytesWriter {
    private(set) var bytes: [UInt8] = []
    private let maxLevels: Int

    init(maxLevels: Int) {
        self.maxLevels = maxLevels
    }

    /// - Parameter level: the document's level, counting the outer document as 1.
    mutating func writeDocument(_ document: BSONDocument, level: Int) throws(BSONEncodingError) {
        try writeElements(document.elements.lazy.map { ($0.key, $0.value) }, level: level)
    }

    private mutating func writeElements(_ elements: some Sequence<(String, BSONValue)>, level: Int) throws(BSONEncodingError) {
        // MongoDB's limit, shared with the reader and the shell-syntax parser (BSONNesting).
        guard level <= maxLevels else { throw .nestedTooDeeply }
        let start = bytes.count
        appendInt32(0)
        for (key, value) in elements {
            bytes.append(value.type.rawValue)
            try appendCString(key) { .nullInFieldName(key) }
            try writeValue(value, level: level)
        }
        bytes.append(0)
        patchInt32(at: start, Int32(bytes.count - start))
    }

    /// - Parameter level: the level of the document or array holding `value`.
    private mutating func writeValue(_ value: BSONValue, level: Int) throws(BSONEncodingError) {
        switch value {
        case .double(let double): appendUInt64(double.bitPattern)
        case .string(let string), .javascript(let string), .symbol(let string): appendString(string)
        case .document(let document): try writeDocument(document, level: level + 1)
        case .array(let elements): try writeElements(elements.enumerated().lazy.map { (String($0.offset), $0.element) }, level: level + 1)
        case .binary(let binary):
            if binary.subtype == BSONBinary.oldBinarySubtype {
                appendInt32(Int32(binary.data.count + 4))
                bytes.append(binary.subtype)
                appendInt32(Int32(binary.data.count))
            } else {
                appendInt32(Int32(binary.data.count))
                bytes.append(binary.subtype)
            }
            bytes.append(contentsOf: binary.data)
        case .undefined, .null, .minKey, .maxKey: break
        case .objectId(let id): bytes.append(contentsOf: id.bytes)
        case .bool(let bool): bytes.append(bool ? 1 : 0)
        case .date(let date): appendUInt64(UInt64(bitPattern: date.millisecondsSinceEpoch))
        case .regex(let regex):
            let error = BSONEncodingError.nullInRegex(pattern: regex.pattern, options: regex.options)
            try appendCString(regex.pattern) { error }
            try appendCString(regex.options) { error }
        case .dbPointer(let namespace, let id):
            appendString(namespace)
            bytes.append(contentsOf: id.bytes)
        case .javascriptWithScope(let code, let scope):
            let start = bytes.count
            appendInt32(0)
            appendString(code)
            try writeDocument(scope, level: level + 1)
            patchInt32(at: start, Int32(bytes.count - start))
        case .int32(let int): appendInt32(int)
        case .timestamp(let timestamp): appendUInt64(timestamp.rawValue)
        case .int64(let int): appendUInt64(UInt64(bitPattern: int))
        case .decimal128(let decimal):
            appendUInt64(decimal.low)
            appendUInt64(decimal.high)
        }
    }

    private mutating func appendInt32(_ value: Int32) {
        let raw = UInt32(bitPattern: value)
        bytes.append(contentsOf: [UInt8(truncatingIfNeeded: raw), UInt8(truncatingIfNeeded: raw >> 8),
                                  UInt8(truncatingIfNeeded: raw >> 16), UInt8(truncatingIfNeeded: raw >> 24)])
    }

    private mutating func patchInt32(at offset: Int, _ value: Int32) {
        let raw = UInt32(bitPattern: value)
        for byte in 0..<4 { bytes[offset + byte] = UInt8(truncatingIfNeeded: raw >> (8 * byte)) }
    }

    private mutating func appendUInt64(_ value: UInt64) {
        for byte in 0..<8 { bytes.append(UInt8(truncatingIfNeeded: value >> (8 * byte))) }
    }

    private mutating func appendString(_ string: String) {
        appendInt32(Int32(string.utf8.count + 1))
        bytes.append(contentsOf: string.utf8)
        bytes.append(0)
    }

    private mutating func appendCString(
        _ string: String,
        error: () -> BSONEncodingError
    ) throws(BSONEncodingError) {
        guard !string.utf8.contains(0) else { throw error() }
        bytes.append(contentsOf: string.utf8)
        bytes.append(0)
    }
}
