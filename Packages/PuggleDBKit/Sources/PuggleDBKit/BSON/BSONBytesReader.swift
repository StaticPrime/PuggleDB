import Foundation

extension BSONDocument {
    /// Reads one BSON document, validating it as the BSON corpus's decode-error cases require.
    ///
    /// The reader is iterative, so no depth it accepts depends on the thread's stack size.
    ///
    /// - Parameter maxLevels: how deep the bytes may nest, counting the outer document as 1.
    ///   The default, `BSONNesting.maxReplyLevels` (103), is for server replies: a cursor reply
    ///   holds its documents three levels down, so documents nesting MongoDB's 100 levels still
    ///   read. A document read on its own (an import) passes `BSONNesting.maxLevels`.
    public init(bsonBytes: some Collection<UInt8>, maxLevels: Int = BSONNesting.maxReplyLevels) throws(BSONDecodingError) {
        var reader = BSONBytesReader(bytes: Array(bsonBytes), maxLevels: maxLevels)
        let document = try reader.readDocument()
        guard reader.isAtEnd else { throw BSONDecodingError("extra bytes after the document", offset: reader.offset) }
        self = document
    }

    /// Reads a document whose strings or field names may not be valid UTF-8 (old data written by
    /// lax drivers), for display only: each bad sequence becomes U+FFFD (�), and `replacedPaths`
    /// lists the key path of every string or name that changed, so the document can be marked and
    /// never written back. Everything else is validated as strictly as ever.
    ///
    /// - Parameter maxLevels: as in `init(bsonBytes:maxLevels:)`: by default
    ///   `BSONNesting.maxReplyLevels` (103), for server replies; `BSONNesting.maxLevels` for a
    ///   document read on its own.
    public static func readingInvalidUTF8(
        bsonBytes: some Collection<UInt8>,
        maxLevels: Int = BSONNesting.maxReplyLevels
    ) throws(BSONDecodingError) -> (document: BSONDocument, replacedPaths: [[String]]) {
        var reader = BSONBytesReader(bytes: Array(bsonBytes), maxLevels: maxLevels, replacingInvalidUTF8: true)
        let document = try reader.readDocument()
        guard reader.isAtEnd else { throw BSONDecodingError("extra bytes after the document", offset: reader.offset) }
        return (document, reader.replacedPaths)
    }
}

/// Little-endian BSON reader. Every read is bounded by the enclosing document's declared end,
/// not just the buffer, so a lying length can't make it read a sibling's bytes.
///
/// Iterative: the documents and arrays being read are an explicit stack, not recursion, so the
/// depth it reads never depends on the thread's stack. A debug build's recursive reader
/// overflowed a 512 KB worker thread at about 80 levels.
struct BSONBytesReader {
    private let bytes: [UInt8]
    private var index = 0
    private let maxLevels: Int
    /// Lenient mode (display only): invalid UTF-8 becomes U+FFFD instead of an error.
    private let replacesInvalidUTF8: Bool
    /// Display mode: a value that would open past `maxLevels` becomes an empty document
    /// instead of an error. Its bytes are still read and checked, but nothing in them is kept.
    private let truncatesPastMaxLevels: Bool
    /// The key path being read; kept only where replacements or truncations need it.
    private var path: [String] = []
    /// Key paths of the strings and field names that lenient mode changed.
    private(set) var replacedPaths: [[String]] = []
    /// Key paths of the values display mode replaced with an empty document.
    private(set) var truncatedPaths: [[String]] = []
    /// Truncated levels open around the current position: text read inside them isn't shown, so
    /// a replacement there isn't reported.
    private var truncatedOpen = 0

    init(bytes: [UInt8], maxLevels: Int, replacingInvalidUTF8: Bool = false, truncatingPastMaxLevels: Bool = false) {
        self.bytes = bytes
        self.maxLevels = maxLevels
        self.replacesInvalidUTF8 = replacingInvalidUTF8
        self.truncatesPastMaxLevels = truncatingPastMaxLevels
    }

    private var tracksPath: Bool { replacesInvalidUTF8 || truncatesPastMaxLevels }

    var isAtEnd: Bool { index == bytes.count }
    var offset: Int { index }

    /// What an `Open` level is.
    private enum OpenKind {
        case document
        case array
        /// The scope of a code-with-scope that starts at `start` and ends at `end`.
        case scope(code: String, start: Int, end: Int)
    }

    /// A document, array or code-with-scope's scope being read.
    private struct Open {
        var kind: OpenKind
        /// The field it fills in its parent; nil for the outer document.
        var key: String?
        /// Its declared end.
        var end: Int
        /// Past `maxLevels` in display mode: read and checked, but its contents aren't kept.
        var isTruncated = false
        var elements: [(String, BSONValue)] = []
    }

    /// Reads the outer document, which runs to the end of the bytes.
    mutating func readDocument() throws(BSONDecodingError) -> BSONDocument {
        var stack: [Open] = []
        try open(.document, key: nil, level: 1, limit: bytes.count, on: &stack)
        // Only the innermost open level's end is read here: holding a copy of it while appending
        // to its elements would copy them on every append.
        while let end = stack.last?.end {
            guard index < end else { throw failure("document is missing its terminating null byte") }
            let typeByte = bytes[index]
            index += 1
            guard typeByte == 0 else {
                try readElement(typeByte, end: end, on: &stack)
                continue
            }
            guard index == end else { throw failure("document ends before its declared length") }
            let finished = stack.removeLast()
            guard finished.key != nil else {
                // Only the outer document has no key, and it's always a document.
                return BSONDocument(elements: finished.elements.map { BSONElement(key: $0.0, value: $0.1) })
            }
            try finish(finished, on: &stack)
        }
        // The loop returns when the outer document closes, or throws.
        throw failure("document is missing its terminating null byte")
    }

    /// Reads one element of the innermost open level, whose type byte was just read: a value
    /// that holds no document is added at once; a document, array or scope is opened.
    private mutating func readElement(_ typeByte: UInt8, end: Int, on stack: inout [Open]) throws(BSONDecodingError) {
        let key = try readCString(limit: end)
        guard let type = BSONType(rawValue: typeByte) else {
            throw failure("unknown element type 0x\(String(typeByte, radix: 16)) for field \(key)", at: index - key.utf8.count - 2)
        }
        if tracksPath { path.append(key) }
        let level = stack.count + 1
        switch type {
        case .document:
            try open(.document, key: key, level: level, limit: end, on: &stack)
        case .array:
            try open(.array, key: key, level: level, limit: end, on: &stack)
        case .javascriptWithScope:
            let start = index
            let total = Int(try readInt32(limit: end))
            guard total >= 14, start + total <= end else { throw failure("code with scope length \(total) doesn't fit", at: start) }
            let scopeEnd = start + total
            // A scope past the limit takes its code with it: text there isn't shown either.
            let scopeIsTruncated = truncatesPastMaxLevels && level > maxLevels
            if scopeIsTruncated { truncatedOpen += 1 }
            let code = try readString(limit: scopeEnd)
            if scopeIsTruncated { truncatedOpen -= 1 }
            try open(.scope(code: code, start: start, end: scopeEnd), key: key, level: level, limit: scopeEnd, on: &stack)
        default:
            let value = try readScalar(type, limit: end)
            if !stack[stack.count - 1].isTruncated {
                stack[stack.count - 1].elements.append((key, value))
            }
            if tracksPath { path.removeLast() }
        }
    }

    /// Adds a finished document, array or scope to its parent: as itself, as an empty document
    /// where it's the outermost value past the limit (display mode), or not at all inside one.
    private mutating func finish(_ finished: Open, on stack: inout [Open]) throws(BSONDecodingError) {
        let value = try close(finished)
        if finished.isTruncated { truncatedOpen -= 1 }
        if let key = finished.key, !stack[stack.count - 1].isTruncated {
            if finished.isTruncated {
                stack[stack.count - 1].elements.append((key, .document([:])))
                truncatedPaths.append(path)
            } else {
                stack[stack.count - 1].elements.append((key, value))
            }
        }
        if tracksPath { path.removeLast() }
    }

    /// Starts a document, array or scope at `level`, counting the outer document as 1.
    private mutating func open(_ kind: OpenKind, key: String?, level: Int, limit: Int, on stack: inout [Open]) throws(BSONDecodingError) {
        // MongoDB's limit, which the shell-syntax parser shares, so a document shown can be typed
        // back; the message counts the levels as the person sees them. Display mode reads on,
        // keeping nothing (never the outer document, which has no place to show a placeholder).
        let isPastLimit = level > maxLevels
        guard !isPastLimit || (truncatesPastMaxLevels && key != nil) else {
            throw failure("documents are nested more than \(BSONNesting.maxLevels) levels deep")
        }
        let start = index
        let length = Int(try readInt32(limit: limit))
        guard length >= 5, start + length <= limit else { throw failure("document length \(length) doesn't fit", at: start) }
        stack.append(Open(kind: kind, key: key, end: start + length, isTruncated: isPastLimit))
        if isPastLimit { truncatedOpen += 1 }
    }

    /// The value a finished document, array or scope stands for in its parent.
    private func close(_ finished: Open) throws(BSONDecodingError) -> BSONValue {
        switch finished.kind {
        case .document:
            return .document(BSONDocument(elements: finished.elements.map { BSONElement(key: $0.0, value: $0.1) }))
        case .array:
            return .array(finished.elements.map(\.1))
        case .scope(let code, let start, let end):
            guard index == end else { throw failure("code with scope length doesn't match its contents", at: start) }
            return .javascriptWithScope(code: code, scope: BSONDocument(elements: finished.elements.map { BSONElement(key: $0.0, value: $0.1) }))
        }
    }

    /// A value that holds no document: every type but document, array and code-with-scope.
    private mutating func readScalar(_ type: BSONType, limit: Int) throws(BSONDecodingError) -> BSONValue {
        switch type {
        case .double:
            return .double(Double(bitPattern: try readUInt64(limit: limit)))
        case .string:
            return .string(try readString(limit: limit))
        case .document, .array, .javascriptWithScope:
            // Unreachable: `readDocument()` opens these itself. A throw, not a trap, all the same.
            throw failure("a nested value was read as a single value")
        case .binary:
            let lengthOffset = index
            let length = Int(try readInt32(limit: limit))
            guard length >= 0 else { throw failure("binary length is negative", at: lengthOffset) }
            let subtype = try readByte(limit: limit)
            var data = try readBytes(length, limit: limit)
            if subtype == BSONBinary.oldBinarySubtype {
                // The deprecated subtype repeats the length inside the data.
                guard data.count >= 4 else { throw failure("binary subtype 2 is missing its inner length", at: lengthOffset) }
                let inner = Int(Int32(bitPattern: UInt32(data[0]) | UInt32(data[1]) << 8 | UInt32(data[2]) << 16 | UInt32(data[3]) << 24))
                guard inner == data.count - 4 else { throw failure("binary subtype 2 inner length doesn't match", at: lengthOffset) }
                data.removeFirst(4)
            }
            return .binary(BSONBinary(subtype: subtype, data: Data(data)))
        case .undefined:
            return .undefined
        case .objectId:
            let raw = try readBytes(12, limit: limit)
            guard let id = ObjectId(bytes: raw) else { throw failure("ObjectId needs 12 bytes") }
            return .objectId(id)
        case .bool:
            let byte = try readByte(limit: limit)
            guard byte <= 1 else { throw failure("boolean byte must be 0 or 1, not \(byte)", at: index - 1) }
            return .bool(byte == 1)
        case .date:
            return .date(BSONDate(millisecondsSinceEpoch: Int64(bitPattern: try readUInt64(limit: limit))))
        case .null:
            return .null
        case .regex:
            let pattern = try readCString(limit: limit)
            let options = try readCString(limit: limit)
            return .regex(BSONRegex(pattern: pattern, options: options))
        case .dbPointer:
            let namespace = try readString(limit: limit)
            let raw = try readBytes(12, limit: limit)
            guard let id = ObjectId(bytes: raw) else { throw failure("DBPointer ObjectId needs 12 bytes") }
            return .dbPointer(namespace: namespace, id: id)
        case .javascript:
            return .javascript(try readString(limit: limit))
        case .symbol:
            return .symbol(try readString(limit: limit))
        case .int32:
            return .int32(try readInt32(limit: limit))
        case .timestamp:
            return .timestamp(BSONTimestamp(rawValue: try readUInt64(limit: limit)))
        case .int64:
            return .int64(Int64(bitPattern: try readUInt64(limit: limit)))
        case .decimal128:
            let low = try readUInt64(limit: limit)
            let high = try readUInt64(limit: limit)
            return .decimal128(Decimal128(high: high, low: low))
        case .minKey:
            return .minKey
        case .maxKey:
            return .maxKey
        }
    }

    // MARK: Primitives

    private mutating func readByte(limit: Int) throws(BSONDecodingError) -> UInt8 {
        guard index < limit else { throw failure("value runs past the end of the document") }
        defer { index += 1 }
        return bytes[index]
    }

    private mutating func readBytes(_ count: Int, limit: Int) throws(BSONDecodingError) -> [UInt8] {
        guard count >= 0, index + count <= limit else { throw failure("value runs past the end of the document") }
        defer { index += count }
        return Array(bytes[index..<index + count])
    }

    private mutating func readInt32(limit: Int) throws(BSONDecodingError) -> Int32 {
        let raw = try readBytes(4, limit: limit)
        return Int32(bitPattern: UInt32(raw[0]) | UInt32(raw[1]) << 8 | UInt32(raw[2]) << 16 | UInt32(raw[3]) << 24)
    }

    private mutating func readUInt64(limit: Int) throws(BSONDecodingError) -> UInt64 {
        let raw = try readBytes(8, limit: limit)
        return raw.enumerated().reduce(0) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
    }

    /// A length-prefixed, null-terminated UTF-8 string.
    private mutating func readString(limit: Int) throws(BSONDecodingError) -> String {
        let start = index
        let length = Int(try readInt32(limit: limit))
        guard length >= 1, index + length <= limit else { throw failure("string length \(length) doesn't fit", at: start) }
        let raw = bytes[index..<index + length - 1]
        guard bytes[index + length - 1] == 0 else { throw failure("string is missing its null terminator", at: start) }
        let string = try text(raw, at: start, what: "string")
        index += length
        return string
    }

    /// A null-terminated UTF-8 string (field names, regex parts).
    private mutating func readCString(limit: Int) throws(BSONDecodingError) -> String {
        let start = index
        guard let terminator = bytes[index..<limit].firstIndex(of: 0) else {
            throw failure("field name or regex is missing its null terminator", at: start)
        }
        let string = try text(bytes[index..<terminator], at: start, what: "field name or regex")
        index = terminator + 1
        return string
    }

    /// Validated UTF-8, or in lenient mode the text with U+FFFD for each bad sequence. The
    /// replacement is recorded at the current path: a string value's own field, the document that
    /// holds a bad field name, or a regex's field.
    private mutating func text(_ raw: ArraySlice<UInt8>, at start: Int, what: String) throws(BSONDecodingError) -> String {
        // Decoding repairs every invalid sequence with U+FFFD, so the text is valid exactly when it
        // encodes back to the same bytes.
        let decoded = String(decoding: raw, as: UTF8.self)
        if decoded.utf8.elementsEqual(raw) { return decoded }
        guard replacesInvalidUTF8 else {
            throw BSONDecodingError("\(what) isn't valid UTF-8", offset: start, isInvalidUTF8: true)
        }
        if truncatedOpen == 0 { replacedPaths.append(path) }
        return decoded
    }

    private func failure(_ reason: String, at offset: Int? = nil) -> BSONDecodingError {
        BSONDecodingError(reason, offset: offset ?? index)
    }
}
