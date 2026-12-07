import Foundation

/// Why an Arrow result couldn't be read: words that finish "The result Snowflake sent couldn’t be read: …".
struct SnowflakeArrowError: Error, Hashable {
    var reason: String

    init(_ reason: String) {
        self.reason = reason
    }

    static let cutShort = SnowflakeArrowError("its Arrow data ends too soon")
    static let badDescription = SnowflakeArrowError("its Arrow description points outside itself")
}

/// Bytes read little-endian (as Arrow writes them), every offset checked first, so a broken or hostile reply is an
/// error and never a read outside the bytes.
struct SnowflakeArrowBytes {
    let raw: UnsafeRawBufferPointer

    var count: Int { raw.count }

    func load<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) throws -> T {
        guard offset >= 0, offset <= raw.count - MemoryLayout<T>.size else { throw SnowflakeArrowError.cutShort }
        return T(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: T.self))
    }

    /// A load at an offset the caller has already checked against the bytes.
    @inline(__always)
    func unchecked<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        T(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: T.self))
    }

    @inline(__always)
    func byte(at offset: Int) -> UInt8 {
        raw[offset]
    }

    /// The bytes in a range checked against them, as UTF-8 text (malformed sequences become U+FFFD).
    func text(_ range: Range<Int>) -> String {
        guard !range.isEmpty, let base = raw.baseAddress else { return "" }
        let start = base.assumingMemoryBound(to: UInt8.self) + range.lowerBound
        return String(decoding: UnsafeBufferPointer(start: start, count: range.count), as: UTF8.self)
    }

    /// A part of the bytes, with offsets counted from its start.
    func part(_ range: Range<Int>) -> SnowflakeArrowBytes {
        SnowflakeArrowBytes(raw: UnsafeRawBufferPointer(rebasing: raw[range]))
    }

    /// Whether `length` bytes from `offset` lie inside the bytes.
    func contains(_ offset: Int, length: Int) -> Bool {
        offset >= 0 && length >= 0 && offset <= raw.count && length <= raw.count - offset
    }
}

/// A FlatBuffers table. Arrow's IPC metadata (messages, schemas, fields, record batches) is written as FlatBuffers: a
/// table starts with the distance back to its vtable, which lists where each field lies (0 when it's left out and
/// its default applies); tables, strings and vectors are reached by unsigned offsets that point forward.
struct SnowflakeArrowTable {
    let bytes: SnowflakeArrowBytes
    let position: Int
    private let vtable: Int
    private let vtableSize: Int

    /// The buffer's root table.
    init(root bytes: SnowflakeArrowBytes) throws {
        try self.init(bytes, at: Int(try bytes.load(UInt32.self, at: 0)))
    }

    init(_ bytes: SnowflakeArrowBytes, at position: Int) throws {
        let distance = Int(try bytes.load(Int32.self, at: position))
        let vtable = position - distance
        let size = Int(try bytes.load(UInt16.self, at: vtable))
        guard size >= 4, size.isMultiple(of: 2), bytes.contains(vtable, length: size) else { throw SnowflakeArrowError.badDescription }
        self.bytes = bytes
        self.position = position
        self.vtable = vtable
        vtableSize = size
    }

    /// Where field `slot` lies, nil when the table leaves it out.
    private func field(_ slot: Int) -> Int? {
        let entry = 4 + slot * 2
        guard entry + 2 <= vtableSize else { return nil }
        let offset = Int(bytes.unchecked(UInt16.self, at: vtable + entry))
        return offset == 0 ? nil : position + offset
    }

    func scalar<T: FixedWidthInteger>(_ slot: Int, default value: T) throws -> T {
        guard let at = field(slot) else { return value }
        return try bytes.load(T.self, at: at)
    }

    func bool(_ slot: Int, default value: Bool) throws -> Bool {
        try scalar(slot, default: UInt8(value ? 1 : 0)) != 0
    }

    /// Whether the table has field `slot`.
    func has(_ slot: Int) -> Bool {
        field(slot) != nil
    }

    /// Where an offset field points: a table, string or vector after it.
    private func target(_ slot: Int) throws -> Int? {
        guard let at = field(slot) else { return nil }
        return at + Int(try bytes.load(UInt32.self, at: at))
    }

    func table(_ slot: Int) throws -> SnowflakeArrowTable? {
        guard let at = try target(slot) else { return nil }
        return try SnowflakeArrowTable(bytes, at: at)
    }

    func string(_ slot: Int) throws -> String? {
        try stringBytes(slot).map { bytes.text($0) }
    }

    /// Where a string field's bytes lie.
    func stringBytes(_ slot: Int) throws -> Range<Int>? {
        guard let at = try target(slot) else { return nil }
        let length = Int(try bytes.load(UInt32.self, at: at))
        guard bytes.contains(at + 4, length: length) else { throw SnowflakeArrowError.badDescription }
        return at + 4 ..< at + 4 + length
    }

    /// A vector's first element and its count, the elements (`elementSize` bytes each) checked to lie inside the bytes.
    func vector(_ slot: Int, elementSize: Int) throws -> (start: Int, count: Int)? {
        guard let at = try target(slot) else { return nil }
        let count = Int(try bytes.load(UInt32.self, at: at))
        guard count <= (bytes.count - at - 4) / elementSize else { throw SnowflakeArrowError.badDescription }
        return (at + 4, count)
    }

    /// A vector of tables, at most `limit` of them.
    func tables(_ slot: Int, limit: Int) throws -> [SnowflakeArrowTable] {
        guard let (start, count) = try vector(slot, elementSize: 4) else { return [] }
        guard count <= limit else { throw SnowflakeArrowError("its Arrow description is too large") }
        var tables: [SnowflakeArrowTable] = []
        tables.reserveCapacity(count)
        for index in 0..<count {
            let at = start + index * 4
            tables.append(try SnowflakeArrowTable(bytes, at: at + Int(bytes.unchecked(UInt32.self, at: at))))
        }
        return tables
    }
}
