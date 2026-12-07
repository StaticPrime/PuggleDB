import Foundation
@testable import PuggleDBKit

/// A FlatBuffers value for `SnowflakeArrowFlatWriter`: scalars, tables (fields by slot, nil when left out), strings,
/// vectors of tables and vectors of inline structs.
indirect enum SnowflakeArrowFlat {
    case int8(Int8)
    case uint8(UInt8)
    case int16(Int16)
    case int32(Int32)
    case int64(Int64)
    case bool(Bool)
    case table([SnowflakeArrowFlat?])
    case string(String)
    case tables([[SnowflakeArrowFlat?]])
    /// Inline structs' bytes, and how many there are.
    case structs([UInt8], count: Int)
}

/// Writes FlatBuffers front to back: each table's vtable, then the table, then what its fields point to, so every
/// offset points forward as FlatBuffers requires.
struct SnowflakeArrowFlatWriter {
    private(set) var bytes: [UInt8] = []

    static func buffer(root: [SnowflakeArrowFlat?]) -> [UInt8] {
        var writer = SnowflakeArrowFlatWriter()
        writer.put(UInt32(0))
        let table = writer.table(root)
        writer.patch(0, UInt32(table))
        return writer.bytes
    }

    private mutating func put<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
    }

    private mutating func patch(_ at: Int, _ value: UInt32) {
        withUnsafeBytes(of: value.littleEndian) { raw in
            for index in 0..<4 { bytes[at + index] = raw[index] }
        }
    }

    private mutating func align(_ alignment: Int, after extra: Int = 0) {
        while (bytes.count + extra) % alignment != 0 { bytes.append(0) }
    }

    private static func inlineSize(_ value: SnowflakeArrowFlat) -> Int {
        switch value {
        case .int8, .uint8, .bool: 1
        case .int16: 2
        case .int32: 4
        case .int64: 8
        default: 4
        }
    }

    private mutating func table(_ fields: [SnowflakeArrowFlat?]) -> Int {
        var layout: [(slot: Int, offset: Int)] = []
        var cursor = 4
        for (slot, field) in fields.enumerated() {
            guard let field else { continue }
            let size = Self.inlineSize(field)
            cursor = (cursor + size - 1) / size * size
            layout.append((slot, cursor))
            cursor += size
        }
        align(2)
        let vtable = bytes.count
        put(UInt16(4 + 2 * fields.count))
        put(UInt16(cursor))
        var offsets = [UInt16](repeating: 0, count: fields.count)
        for entry in layout { offsets[entry.slot] = UInt16(entry.offset) }
        offsets.forEach { put($0) }
        align(8)
        let table = bytes.count
        put(Int32(table - vtable))
        var pending: [(at: Int, value: SnowflakeArrowFlat)] = []
        for entry in layout {
            while bytes.count < table + entry.offset { bytes.append(0) }
            switch fields[entry.slot]! {
            case .int8(let value): put(value)
            case .uint8(let value): put(value)
            case .bool(let value): put(UInt8(value ? 1 : 0))
            case .int16(let value): put(value)
            case .int32(let value): put(value)
            case .int64(let value): put(value)
            case let value:
                pending.append((bytes.count, value))
                put(UInt32(0))
            }
        }
        while bytes.count < table + cursor { bytes.append(0) }
        for (at, value) in pending {
            let target = object(value)
            patch(at, UInt32(target - at))
        }
        return table
    }

    private mutating func object(_ value: SnowflakeArrowFlat) -> Int {
        switch value {
        case .table(let fields):
            return table(fields)
        case .string(let text):
            align(4)
            let at = bytes.count
            put(UInt32(text.utf8.count))
            bytes.append(contentsOf: text.utf8)
            bytes.append(0)
            return at
        case .tables(let tables):
            align(4)
            let at = bytes.count
            put(UInt32(tables.count))
            for _ in tables { put(UInt32(0)) }
            for (index, fields) in tables.enumerated() {
                let slot = at + 4 + index * 4
                let target = table(fields)
                patch(slot, UInt32(target - slot))
            }
            return at
        case .structs(let raw, let count):
            align(8, after: 4)
            let at = bytes.count
            put(UInt32(count))
            bytes.append(contentsOf: raw)
            return at
        default:
            fatalError("not an object")
        }
    }
}

/// An Arrow type for test streams.
enum SnowflakeArrowTestType {
    case null
    case boolean
    case integer(bits: Int, signed: Bool)
    case floatingPoint(bits: Int)
    case decimal(precision: Int, scale: Int)
    case utf8
    case largeUtf8
    case binary
    case fixedSizeBinary(Int)
    case date(milliseconds: Bool)
    /// unit: 0 seconds … 3 nanoseconds.
    case time(unit: Int, bits: Int)
    case timestamp(unit: Int)
    case list
    case fixedSizeList(Int)
    case structure
    case map
    case union
    case halfFloat

    var flatBuffer: (id: UInt8, fields: [SnowflakeArrowFlat?]) {
        switch self {
        case .null: (1, [])
        case .integer(let bits, let signed): (2, [.int32(Int32(bits)), .bool(signed)])
        case .floatingPoint(let bits): (3, [.int16(bits == 32 ? 1 : 2)])
        case .halfFloat: (3, [.int16(0)])
        case .binary: (4, [])
        case .utf8: (5, [])
        case .boolean: (6, [])
        case .decimal(let precision, let scale): (7, [.int32(Int32(precision)), .int32(Int32(scale)), .int32(128)])
        case .date(let milliseconds): (8, [.int16(milliseconds ? 1 : 0)])
        case .time(let unit, let bits): (9, [.int16(Int16(unit)), .int32(Int32(bits))])
        case .timestamp(let unit): (10, [.int16(Int16(unit))])
        case .list: (12, [])
        case .structure: (13, [])
        case .union: (14, [.int16(0)])
        case .fixedSizeBinary(let width): (15, [.int32(Int32(width))])
        case .fixedSizeList(let size): (16, [.int32(Int32(size))])
        case .map: (17, [.bool(false)])
        case .largeUtf8: (20, [])
        }
    }
}

/// A column (or a column's part) with its values laid out as Arrow buffers.
struct SnowflakeArrowTestColumn {
    var name: String
    var type: SnowflakeArrowTestType
    var metadata: [(String, String)] = []
    var length: Int
    var nullCount: Int
    /// The buffers in Arrow's order for the type (validity first, except for nulls).
    var buffers: [[UInt8]]
    var children: [SnowflakeArrowTestColumn] = []
    /// Whether the schema says the column is dictionary-encoded (PuggleDB refuses those).
    var isDictionaryEncoded = false

    /// Snowflake's metadata for a column: `logicalType` and the numbers given.
    static func snowflake(_ type: String, scale: Int? = nil, precision: Int? = nil, byteLength: Int? = nil) -> [(String, String)] {
        var metadata = [("logicalType", type)]
        if let scale { metadata.append(("scale", String(scale))) }
        if let precision { metadata.append(("precision", String(precision))) }
        if let byteLength { metadata.append(("byteLength", String(byteLength))) }
        metadata.append(("charLength", "0"))
        return metadata
    }

    static func bitmap(_ bits: [Bool]) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: (bits.count + 7) / 8)
        for (index, bit) in bits.enumerated() where bit { bytes[index / 8] |= 1 << UInt8(index % 8) }
        return bytes
    }

    static func little<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }

    static func integers<T: FixedWidthInteger>(_ name: String, _ values: [T?], metadata: [(String, String)] = []) -> SnowflakeArrowTestColumn {
        SnowflakeArrowTestColumn(name: name, type: .integer(bits: T.bitWidth, signed: T.isSigned), metadata: metadata, length: values.count,
                                 nullCount: values.filter { $0 == nil }.count,
                                 buffers: [bitmap(values.map { $0 != nil }), values.flatMap { little($0 ?? 0) }])
    }

    static func doubles(_ name: String, _ values: [Double?], metadata: [(String, String)] = []) -> SnowflakeArrowTestColumn {
        SnowflakeArrowTestColumn(name: name, type: .floatingPoint(bits: 64), metadata: metadata, length: values.count,
                                 nullCount: values.filter { $0 == nil }.count,
                                 buffers: [bitmap(values.map { $0 != nil }), values.flatMap { little(($0 ?? 0).bitPattern) }])
    }

    static func floats(_ name: String, _ values: [Float?], metadata: [(String, String)] = []) -> SnowflakeArrowTestColumn {
        SnowflakeArrowTestColumn(name: name, type: .floatingPoint(bits: 32), metadata: metadata, length: values.count,
                                 nullCount: values.filter { $0 == nil }.count,
                                 buffers: [bitmap(values.map { $0 != nil }), values.flatMap { little(($0 ?? 0).bitPattern) }])
    }

    static func booleans(_ name: String, _ values: [Bool?], metadata: [(String, String)] = []) -> SnowflakeArrowTestColumn {
        SnowflakeArrowTestColumn(name: name, type: .boolean, metadata: metadata, length: values.count, nullCount: values.filter { $0 == nil }.count,
                                 buffers: [bitmap(values.map { $0 != nil }), bitmap(values.map { $0 ?? false })])
    }

    /// Text or binary values with 32-bit offsets (64-bit for `largeUtf8`).
    static func variable(_ name: String, _ values: [[UInt8]?], type: SnowflakeArrowTestType = .utf8, metadata: [(String, String)] = []) -> SnowflakeArrowTestColumn {
        var offsets: [UInt8] = []
        var data: [UInt8] = []
        var large = false
        if case .largeUtf8 = type { large = true }
        func offset(_ value: Int) { offsets += large ? little(Int64(value)) : little(Int32(value)) }
        offset(0)
        for value in values {
            data += value ?? []
            offset(data.count)
        }
        return SnowflakeArrowTestColumn(name: name, type: type, metadata: metadata, length: values.count, nullCount: values.filter { $0 == nil }.count,
                                        buffers: [bitmap(values.map { $0 != nil }), offsets, data])
    }

    static func texts(_ name: String, _ values: [String?], metadata: [(String, String)] = []) -> SnowflakeArrowTestColumn {
        variable(name, values.map { $0.map { Array($0.utf8) } }, metadata: metadata)
    }

    /// 128-bit decimals from their unscaled digits ("-12345").
    static func decimals(_ name: String, _ values: [String?], precision: Int, scale: Int, metadata: [(String, String)] = []) -> SnowflakeArrowTestColumn {
        SnowflakeArrowTestColumn(name: name, type: .decimal(precision: precision, scale: scale), metadata: metadata, length: values.count,
                                 nullCount: values.filter { $0 == nil }.count,
                                 buffers: [bitmap(values.map { $0 != nil }), values.flatMap { twosComplement($0 ?? "0") }])
    }

    /// Decimal digits as 16 bytes of little-endian two's complement.
    static func twosComplement(_ digits: String) -> [UInt8] {
        let negative = digits.hasPrefix("-")
        var high: UInt64 = 0
        var low: UInt64 = 0
        for character in digits.drop(while: { $0 == "-" }) {
            let digit = UInt64(character.wholeNumberValue!)
            let lowProduct = low.multipliedFullWidth(by: 10)
            high = high &* 10 &+ lowProduct.high
            let (sum, carry) = lowProduct.low.addingReportingOverflow(digit)
            low = sum
            high &+= carry ? 1 : 0
        }
        if negative {
            low = ~low
            high = ~high
            let (sum, carry) = low.addingReportingOverflow(1)
            low = sum
            high &+= carry ? 1 : 0
        }
        return little(low) + little(high)
    }

    static func dates(_ name: String, _ days: [Int32?], metadata: [(String, String)] = []) -> SnowflakeArrowTestColumn {
        var column = integers(name, days, metadata: metadata)
        column.type = .date(milliseconds: false)
        return column
    }

    static func structure(_ name: String, _ children: [SnowflakeArrowTestColumn], valid: [Bool], metadata: [(String, String)] = []) -> SnowflakeArrowTestColumn {
        SnowflakeArrowTestColumn(name: name, type: .structure, metadata: metadata, length: valid.count, nullCount: valid.filter { !$0 }.count,
                                 buffers: [bitmap(valid)], children: children)
    }

    static func fixedSizeList(_ name: String, _ child: SnowflakeArrowTestColumn, size: Int, valid: [Bool], metadata: [(String, String)] = []) -> SnowflakeArrowTestColumn {
        SnowflakeArrowTestColumn(name: name, type: .fixedSizeList(size), metadata: metadata, length: valid.count, nullCount: valid.filter { !$0 }.count,
                                 buffers: [bitmap(valid)], children: [child])
    }

    static func list(_ name: String, _ child: SnowflakeArrowTestColumn, offsets: [Int32], valid: [Bool], type: SnowflakeArrowTestType = .list,
                     metadata: [(String, String)] = []) -> SnowflakeArrowTestColumn {
        SnowflakeArrowTestColumn(name: name, type: type, metadata: metadata, length: valid.count, nullCount: valid.filter { !$0 }.count,
                                 buffers: [bitmap(valid), offsets.flatMap { little($0) }], children: [child])
    }

    // MARK: Writing

    var field: [SnowflakeArrowFlat?] {
        let (id, typeFields) = type.flatBuffer
        return [.string(name), .bool(true), .uint8(id), .table(typeFields), isDictionaryEncoded ? .table([.int64(0)]) : nil,
                .tables(children.map(\.field)), .tables(metadata.map { [.string($0.0), .string($0.1)] })]
    }

    /// Field nodes and buffers in Arrow's order: this column's, then its children's.
    func flatten(nodes: inout [(Int, Int)], buffers: inout [[UInt8]]) {
        nodes.append((length, nullCount))
        buffers += self.buffers
        for child in children { child.flatten(nodes: &nodes, buffers: &buffers) }
    }
}

/// Writes Arrow IPC streams: a Schema message, then a RecordBatch message per batch, then the end-of-stream marker.
enum SnowflakeArrowTestStream {
    /// The messages' framing: with the continuation marker (Arrow 0.15 on) or without (before).
    static func stream(_ batches: [[SnowflakeArrowTestColumn]], schema: [SnowflakeArrowTestColumn]? = nil, legacy: Bool = false,
                       version: Int16 = 4, endMarker: Bool = true, compressed: Bool = false, bigEndian: Bool = false) -> Data {
        let columns = schema ?? batches.first ?? []
        var output = Data()
        func message(_ header: UInt8, _ table: [SnowflakeArrowFlat?], body: [UInt8]) {
            var metadata = SnowflakeArrowFlatWriter.buffer(root: [.int16(version), .uint8(header), .table(table), .int64(Int64(body.count))])
            while metadata.count % 8 != 0 { metadata.append(0) }
            if !legacy { output.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF]) }
            withUnsafeBytes(of: Int32(metadata.count).littleEndian) { output.append(contentsOf: $0) }
            output.append(contentsOf: metadata)
            output.append(contentsOf: body)
        }
        message(1, [.int16(bigEndian ? 1 : 0), .tables(columns.map(\.field))], body: [])
        for batch in batches {
            var nodes: [(Int, Int)] = []
            var buffers: [[UInt8]] = []
            for column in batch { column.flatten(nodes: &nodes, buffers: &buffers) }
            var body: [UInt8] = []
            var bufferStructs: [UInt8] = []
            for buffer in buffers {
                bufferStructs += SnowflakeArrowTestColumn.little(Int64(body.count)) + SnowflakeArrowTestColumn.little(Int64(buffer.count))
                body += buffer
                while body.count % 8 != 0 { body.append(0) }
            }
            let nodeStructs = nodes.flatMap { SnowflakeArrowTestColumn.little(Int64($0.0)) + SnowflakeArrowTestColumn.little(Int64($0.1)) }
            var table: [SnowflakeArrowFlat?] = [.int64(Int64(batch.first?.length ?? 0)), .structs(nodeStructs, count: nodes.count),
                                                 .structs(bufferStructs, count: buffers.count)]
            if compressed { table.append(.table([.int8(1), .int8(0)])) }
            message(3, table, body: body)
        }
        if endMarker { output.append(contentsOf: legacy ? [0, 0, 0, 0] : [0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0]) }
        return output
    }
}
