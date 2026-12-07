import Foundation

/// One column's (or a column part's) values in a record batch: where its buffers lie in the stream's bytes, each
/// checked against the column's length when the batch was read, so reading a value needs no further checks except a
/// variable-width value's offsets, which are checked as they're read.
struct SnowflakeArrowArray {
    let field: SnowflakeArrowField
    let length: Int
    /// The validity bitmap's first byte, nil when no value is null.
    let validity: Int?
    /// Fixed-width values, or variable-width offsets; empty for structs and nulls.
    let values: Range<Int>
    /// Variable-width bytes.
    let data: Range<Int>
    let children: [SnowflakeArrowArray]
    /// 8 for 64-bit offsets, else 4.
    private let offsetWidth: Int
    /// The bytes of one fixed-width value (0 for other types), and whether its integers are signed.
    let valueWidth: Int
    let isSigned: Bool
    let isDecimal: Bool

    init(field: SnowflakeArrowField, length: Int, validity: Int?, values: Range<Int>, data: Range<Int>, children: [SnowflakeArrowArray]) {
        self.field = field
        self.length = length
        self.validity = validity
        self.values = values
        self.data = data
        self.children = children
        switch field.type {
        case .utf8(let bits), .binary(let bits), .list(let bits): offsetWidth = bits / 8
        default: offsetWidth = 4
        }
        valueWidth = field.type.width ?? 0
        if case .integer(_, let signed) = field.type { isSigned = signed } else { isSigned = true }
        if case .decimal = field.type { isDecimal = true } else { isDecimal = false }
    }

    /// A fixed-width integer value (an integer, date, time, timestamp or narrow decimal) as 64 bits.
    @inline(__always)
    func integer(_ row: Int, in bytes: SnowflakeArrowBytes) -> Int64 {
        let at = values.lowerBound + row * valueWidth
        switch valueWidth {
        case 8: return bytes.unchecked(Int64.self, at: at)
        case 4: return isSigned ? Int64(bytes.unchecked(Int32.self, at: at)) : Int64(bytes.unchecked(UInt32.self, at: at))
        case 2: return isSigned ? Int64(bytes.unchecked(Int16.self, at: at)) : Int64(bytes.unchecked(UInt16.self, at: at))
        case 1: return isSigned ? Int64(bytes.unchecked(Int8.self, at: at)) : Int64(bytes.unchecked(UInt8.self, at: at))
        default: return 0
        }
    }

    /// An integer or decimal value, up to 128 bits.
    func wide(_ row: Int, in bytes: SnowflakeArrowBytes) -> SnowflakeArrowInteger {
        if valueWidth == 16 {
            let at = values.lowerBound + row * 16
            return SnowflakeArrowInteger(twosComplementLow: bytes.unchecked(UInt64.self, at: at), high: bytes.unchecked(UInt64.self, at: at + 8))
        }
        if valueWidth == 8, !isSigned {
            return SnowflakeArrowInteger(low: bytes.unchecked(UInt64.self, at: values.lowerBound + row * 8))
        }
        return SnowflakeArrowInteger(integer(row, in: bytes))
    }

    @inline(__always)
    func bit(_ row: Int, in bytes: SnowflakeArrowBytes) -> Bool {
        bytes.byte(at: values.lowerBound + row >> 3) & (1 << UInt8(row & 7)) != 0
    }

    @inline(__always)
    func isNull(_ row: Int, in bytes: SnowflakeArrowBytes) -> Bool {
        guard let validity else { return false }
        return bytes.byte(at: validity + row >> 3) & (1 << UInt8(row & 7)) == 0
    }

    /// A variable-width value's offsets, checked to lie within `limit`: in `data` for text and binary, in the child for
    /// lists and maps.
    func span(_ row: Int, in bytes: SnowflakeArrowBytes, limit: Int) throws -> Range<Int> {
        let start: Int
        let end: Int
        if offsetWidth == 8 {
            start = Int(bytes.unchecked(Int64.self, at: values.lowerBound + row * 8))
            end = Int(bytes.unchecked(Int64.self, at: values.lowerBound + row * 8 + 8))
        } else {
            start = Int(bytes.unchecked(Int32.self, at: values.lowerBound + row * 4))
            end = Int(bytes.unchecked(Int32.self, at: values.lowerBound + row * 4 + 4))
        }
        guard start >= 0, start <= end, end <= limit else {
            throw SnowflakeArrowError("a value in column \(field.name) lies outside its data")
        }
        return start..<end
    }

    /// A text or binary value's bytes in the stream.
    func valueBytes(_ row: Int, in bytes: SnowflakeArrowBytes) throws -> Range<Int> {
        let range = try span(row, in: bytes, limit: data.count)
        return data.lowerBound + range.lowerBound ..< data.lowerBound + range.upperBound
    }
}

/// An Arrow IPC stream (Arrow's columnar format, version 4 or 5): messages, each a 0xFFFFFFFF continuation marker
/// (missing before Arrow 0.15), the FlatBuffers metadata's length and the metadata, then the message's body. The
/// first message is the Schema, record batches follow, and a zero length (or the bytes' end) ends the stream.
struct SnowflakeArrowStream {
    /// The most rows one record batch may have.
    static let maxBatchRows = 1 << 24

    let bytes: SnowflakeArrowBytes
    private var position = 0
    private(set) var columns: [SnowflakeArrowField]?

    init(bytes: SnowflakeArrowBytes) {
        self.bytes = bytes
    }

    /// The next record batch's rows and columns, nil at the stream's end.
    mutating func nextBatch() throws -> (rows: Int, columns: [SnowflakeArrowArray])? {
        while let (message, body) = try nextMessage() {
            switch try message.scalar(1, default: UInt8(0)) {
            case 1:
                guard columns == nil else { throw SnowflakeArrowError("its Arrow data has a second schema") }
                guard let schema = try message.table(2) else { throw SnowflakeArrowError("its Arrow schema is missing") }
                columns = try SnowflakeArrowField.columns(of: schema)
            case 3:
                guard let columns else { throw SnowflakeArrowError("its Arrow rows come before their schema") }
                guard let batch = try message.table(2) else { throw SnowflakeArrowError("its Arrow rows are missing") }
                return try read(batch, body: body, columns: columns)
            case 2:
                throw SnowflakeArrowError("it uses dictionary-encoded columns, which PuggleDB doesn’t read")
            default:
                throw SnowflakeArrowError("it has an Arrow message PuggleDB doesn’t read")
            }
        }
        return nil
    }

    /// The next message's metadata and body, nil at the stream's end.
    private mutating func nextMessage() throws -> (SnowflakeArrowTable, Range<Int>)? {
        guard position < bytes.count else { return nil }
        var length = Int(try bytes.load(Int32.self, at: position))
        position += 4
        if length == -1 {
            length = Int(try bytes.load(Int32.self, at: position))
            position += 4
        }
        if length == 0 { return nil }
        guard length > 0, bytes.contains(position, length: length) else { throw SnowflakeArrowError.cutShort }
        let message = try SnowflakeArrowTable(root: bytes.part(position ..< position + length))
        position += length
        // Metadata versions: 3 is V4 (Arrow 0.8 to 0.17), 4 is V5 (Arrow 1.0 on); both lay out what PuggleDB reads alike.
        let version = try message.scalar(0, default: Int16(0))
        guard version == 3 || version == 4 else { throw SnowflakeArrowError("it uses Arrow format version \(Int(version) + 1)") }
        let bodyLength = try message.scalar(3, default: Int64(0))
        guard bodyLength >= 0, bodyLength <= Int64(bytes.count - position) else { throw SnowflakeArrowError.cutShort }
        let body = position ..< position + Int(bodyLength)
        position = body.upperBound
        return (message, body)
    }

    // MARK: Record batches

    private func read(_ batch: SnowflakeArrowTable, body: Range<Int>, columns: [SnowflakeArrowField]) throws -> (rows: Int, columns: [SnowflakeArrowArray]) {
        if let compression = try batch.table(3) {
            let codec = try compression.scalar(0, default: Int8(0)) == 1 ? "ZSTD" : "LZ4"
            throw SnowflakeArrowError("its Arrow data is compressed with \(codec), which PuggleDB doesn’t read")
        }
        let rows = try batch.scalar(0, default: Int64(0))
        guard rows >= 0, rows <= Int64(Self.maxBatchRows) else { throw SnowflakeArrowError("it has a record batch of \(rows) rows") }
        // Every column Snowflake writes takes at least a bit a row (validity, booleans, offsets or values), so a batch
        // claiming more rows than its body has bits is broken, and would otherwise make rows out of nothing.
        guard rows <= Int64(body.count) * 8 + 64 else {
            throw SnowflakeArrowError("it has a record batch of \(rows) rows in \(body.count) bytes")
        }
        // FieldNode {length, null_count} and Buffer {offset, length} are 16-byte structs.
        let nodes = try batch.vector(1, elementSize: 16) ?? (0, 0)
        let buffers = try batch.vector(2, elementSize: 16) ?? (0, 0)
        var parts = Parts(bytes: bytes, metadata: batch.bytes, body: body, nodes: nodes, buffers: buffers)
        var arrays: [SnowflakeArrowArray] = []
        arrays.reserveCapacity(columns.count)
        for column in columns {
            let array = try parts.array(column)
            guard array.length == Int(rows) else { throw SnowflakeArrowError("column \(column.name) has \(array.length) values in a batch of \(rows) rows") }
            arrays.append(array)
        }
        return (Int(rows), arrays)
    }

    /// A record batch's field nodes and buffers, taken in order: each field's node, its buffers, then its children's.
    private struct Parts {
        let bytes: SnowflakeArrowBytes
        let metadata: SnowflakeArrowBytes
        let body: Range<Int>
        let nodes: (start: Int, count: Int)
        let buffers: (start: Int, count: Int)
        var nodeIndex = 0
        var bufferIndex = 0

        init(bytes: SnowflakeArrowBytes, metadata: SnowflakeArrowBytes, body: Range<Int>, nodes: (start: Int, count: Int), buffers: (start: Int, count: Int)) {
            self.bytes = bytes
            self.metadata = metadata
            self.body = body
            self.nodes = nodes
            self.buffers = buffers
        }

        mutating func node() throws -> (length: Int, nullCount: Int) {
            guard nodeIndex < nodes.count else { throw SnowflakeArrowError("its Arrow rows have fewer parts than their columns") }
            let at = nodes.start + nodeIndex * 16
            nodeIndex += 1
            let length = metadata.unchecked(Int64.self, at: at)
            let nullCount = metadata.unchecked(Int64.self, at: at + 8)
            guard length >= 0, length <= Int64(SnowflakeArrowStream.maxBatchRows), nullCount >= 0, nullCount <= length else {
                throw SnowflakeArrowError("its Arrow rows have a part of \(length) values")
            }
            return (Int(length), Int(nullCount))
        }

        /// The next buffer's bytes in the stream, checked to lie inside the message's body.
        mutating func buffer() throws -> Range<Int> {
            guard bufferIndex < buffers.count else { throw SnowflakeArrowError("its Arrow rows have fewer buffers than their columns") }
            let at = buffers.start + bufferIndex * 16
            bufferIndex += 1
            let offset = metadata.unchecked(Int64.self, at: at)
            let length = metadata.unchecked(Int64.self, at: at + 8)
            let size = Int64(body.count)
            guard offset >= 0, length >= 0, offset <= size, length <= size - offset else { throw SnowflakeArrowError.cutShort }
            return body.lowerBound + Int(offset) ..< body.lowerBound + Int(offset) + Int(length)
        }

        mutating func bitmap(length: Int, nullCount: Int) throws -> Int? {
            let buffer = try buffer()
            guard nullCount > 0 else { return nil }
            guard buffer.count >= (length + 7) / 8 else { throw SnowflakeArrowError.cutShort }
            return buffer.lowerBound
        }

        mutating func array(_ field: SnowflakeArrowField) throws -> SnowflakeArrowArray {
            guard !field.isDictionaryEncoded else { throw SnowflakeArrowError("it uses dictionary-encoded columns, which PuggleDB doesn’t read") }
            let (length, nullCount) = try node()
            let none = body.lowerBound ..< body.lowerBound
            func make(_ validity: Int?, values: Range<Int> = none, data: Range<Int> = none, children: [SnowflakeArrowArray] = []) -> SnowflakeArrowArray {
                SnowflakeArrowArray(field: field, length: length, validity: validity, values: values, data: data, children: children)
            }
            switch field.type {
            case .null:
                // Arrow's null type has no buffers: every value is null.
                return make(nil)
            case .boolean:
                let validity = try bitmap(length: length, nullCount: nullCount)
                let values = try buffer()
                guard values.count >= (length + 7) / 8 else { throw SnowflakeArrowError.cutShort }
                return make(validity, values: values)
            case .integer, .floatingPoint, .decimal, .date, .time, .timestamp, .fixedSizeBinary:
                let validity = try bitmap(length: length, nullCount: nullCount)
                let values = try buffer()
                let width = field.type.width ?? 0
                guard width == 0 || length <= values.count / width else { throw SnowflakeArrowError.cutShort }
                return make(validity, values: values)
            case .utf8(let bits), .binary(let bits):
                let validity = try bitmap(length: length, nullCount: nullCount)
                let offsets = try offsetBuffer(length: length, width: bits / 8)
                return make(validity, values: offsets, data: try buffer())
            case .list(let bits):
                return try list(field, length: length, nullCount: nullCount, width: bits / 8)
            case .map:
                return try list(field, length: length, nullCount: nullCount, width: 4)
            case .fixedSizeList(let size):
                let validity = try bitmap(length: length, nullCount: nullCount)
                guard field.children.count == 1 else { throw SnowflakeArrowError("its list column \(field.name) doesn’t have one child") }
                let child = try array(field.children[0])
                let (needed, overflow) = length.multipliedReportingOverflow(by: size)
                guard !overflow, child.length >= needed else { throw SnowflakeArrowError.cutShort }
                return make(validity, children: [child])
            case .structure:
                let validity = try bitmap(length: length, nullCount: nullCount)
                var children: [SnowflakeArrowArray] = []
                for childField in field.children {
                    let child = try array(childField)
                    guard child.length >= length else { throw SnowflakeArrowError.cutShort }
                    children.append(child)
                }
                return make(validity, children: children)
            case .unsupported(let name):
                throw SnowflakeArrowError("column \(field.name) is in Arrow’s \(name) type, which PuggleDB doesn’t read")
            }
        }

        /// A list or map: validity, offsets into its one child, the child.
        private mutating func list(_ field: SnowflakeArrowField, length: Int, nullCount: Int, width: Int) throws -> SnowflakeArrowArray {
            let validity = try bitmap(length: length, nullCount: nullCount)
            let offsets = try offsetBuffer(length: length, width: width)
            guard field.children.count == 1 else { throw SnowflakeArrowError("its list column \(field.name) doesn’t have one child") }
            let child = try array(field.children[0])
            let none = body.lowerBound ..< body.lowerBound
            return SnowflakeArrowArray(field: field, length: length, validity: validity, values: offsets, data: none, children: [child])
        }

        /// An offsets buffer: one more offset than values (none at all for no values).
        private mutating func offsetBuffer(length: Int, width: Int) throws -> Range<Int> {
            let offsets = try buffer()
            guard length == 0 || offsets.count / width > length else { throw SnowflakeArrowError.cutShort }
            return offsets
        }
    }
}
