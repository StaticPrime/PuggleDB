import Foundation

/// An Arrow type, as far as PuggleDB reads Snowflake's results.
enum SnowflakeArrowType: Hashable {
    case null
    case boolean
    case integer(bits: Int, signed: Bool)
    case floatingPoint(bits: Int)
    case decimal(scale: Int, bits: Int)
    /// UTF-8 text with 32- or 64-bit offsets.
    case utf8(offsetBits: Int)
    case binary(offsetBits: Int)
    case fixedSizeBinary(width: Int)
    /// Days as 32 bits, or milliseconds as 64.
    case date(milliseconds: Bool)
    /// A time of day in units of 10⁻ᵈⁱᵍⁱᵗˢ seconds.
    case time(digits: Int, bits: Int)
    case timestamp(digits: Int)
    case list(offsetBits: Int)
    case fixedSizeList(size: Int)
    case structure
    case map
    /// A type PuggleDB doesn't read, by its name in Arrow's specification.
    case unsupported(String)

    /// The bytes one value takes in a fixed-width type's values buffer.
    var width: Int? {
        switch self {
        case .integer(let bits, _), .floatingPoint(let bits), .decimal(_, let bits), .time(_, let bits): bits / 8
        case .date(let milliseconds): milliseconds ? 8 : 4
        case .timestamp: 8
        case .fixedSizeBinary(let width): width
        default: nil
        }
    }
}

/// A column, or a part of one, as a stream's schema describes it.
struct SnowflakeArrowField {
    var name: String
    var type: SnowflakeArrowType
    /// Snowflake's description of the column: `logicalType`, `scale`, `precision`, `charLength`, `byteLength`…
    var metadata: [String: String]
    var children: [SnowflakeArrowField]
    var isDictionaryEncoded: Bool

    /// Snowflake's type, in upper case ("FIXED", "TIMESTAMP_TZ"), when the metadata gives it.
    var logicalType: String? { metadata["logicalType"]?.uppercased() }

    /// A number in the metadata ("scale", "precision"…).
    func number(_ key: String) -> Int? {
        metadata[key].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// The child with a name, else the one at a position.
    func child(named name: String, else index: Int) -> Int? {
        if let found = children.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return found }
        return index < children.count ? index : nil
    }

    // MARK: Reading the schema

    /// The deepest nesting and the most fields and metadata entries a schema may have.
    static let maxDepth = 32
    static let maxParts = 100_000

    /// What a schema may still take to read: FlatBuffers may point many fields at one table or string, so a hostile schema
    /// could otherwise describe far more than its bytes hold.
    private struct Budget {
        var parts = SnowflakeArrowField.maxParts
        /// Strings' bytes: no more than the description's own (each string has bytes of its own when nothing is shared).
        var textBytes: Int

        mutating func spend(_ count: Int) throws {
            parts -= count
            guard parts >= 0 else { throw SnowflakeArrowError("its Arrow description is too large") }
        }

        mutating func text(_ table: SnowflakeArrowTable, _ slot: Int) throws -> String? {
            guard let range = try table.stringBytes(slot) else { return nil }
            textBytes -= range.count
            guard textBytes >= 0 else { throw SnowflakeArrowError("its Arrow description is too large") }
            return table.bytes.text(range)
        }
    }

    /// The columns a Schema message describes.
    static func columns(of schema: SnowflakeArrowTable) throws -> [SnowflakeArrowField] {
        // Endianness: 0 is little-endian, which is how Snowflake (and every machine PuggleDB runs on) writes.
        guard try schema.scalar(0, default: Int16(0)) == 0 else { throw SnowflakeArrowError("its Arrow data is big-endian") }
        var budget = Budget(textBytes: schema.bytes.count)
        var columns: [SnowflakeArrowField] = []
        for table in try schema.tables(1, limit: budget.parts) {
            columns.append(try field(table, depth: 0, budget: &budget))
        }
        return columns
    }

    private static func field(_ table: SnowflakeArrowTable, depth: Int, budget: inout Budget) throws -> SnowflakeArrowField {
        try budget.spend(1)
        guard depth < maxDepth else { throw SnowflakeArrowError("its Arrow columns nest too deeply") }
        let type = try self.type(id: try table.scalar(2, default: UInt8(0)), table: try table.table(3))
        var children: [SnowflakeArrowField] = []
        for child in try table.tables(5, limit: budget.parts) {
            children.append(try field(child, depth: depth + 1, budget: &budget))
        }
        var metadata: [String: String] = [:]
        let pairs = try table.tables(6, limit: budget.parts)
        try budget.spend(pairs.count)
        for pair in pairs {
            if let key = try budget.text(pair, 0) { metadata[key] = try budget.text(pair, 1) ?? "" }
        }
        return SnowflakeArrowField(name: try budget.text(table, 0) ?? "", type: type, metadata: metadata, children: children,
                                   isDictionaryEncoded: table.has(4))
    }

    /// The type a Field's `type` union holds.
    private static func type(id: UInt8, table: SnowflakeArrowTable?) throws -> SnowflakeArrowType {
        func int(_ slot: Int, _ value: Int32) throws -> Int { Int(try table?.scalar(slot, default: value) ?? value) }
        func short(_ slot: Int, _ value: Int16) throws -> Int { Int(try table?.scalar(slot, default: value) ?? value) }
        /// Digits of a second for Arrow's time units: seconds, milliseconds, microseconds, nanoseconds.
        func digits(_ unit: Int) throws -> Int {
            guard (0...3).contains(unit) else { throw SnowflakeArrowError("it uses a time unit Arrow doesn’t have") }
            return unit * 3
        }
        switch id {
        case 1: return .null
        case 2:
            let bits = try int(0, 0)
            guard [8, 16, 32, 64].contains(bits) else { return .unsupported("\(bits)-bit Int") }
            return .integer(bits: bits, signed: try table?.bool(1, default: false) ?? false)
        case 3:
            switch try short(0, 0) {
            case 1: return .floatingPoint(bits: 32)
            case 2: return .floatingPoint(bits: 64)
            default: return .unsupported("half-precision FloatingPoint")
            }
        case 4: return .binary(offsetBits: 32)
        case 5: return .utf8(offsetBits: 32)
        case 6: return .boolean
        case 7:
            let bits = try int(2, 128)
            guard [32, 64, 128].contains(bits) else { return .unsupported("\(bits)-bit Decimal") }
            return .decimal(scale: try int(1, 0), bits: bits)
        case 8:
            switch try short(0, 1) {
            case 0: return .date(milliseconds: false)
            case 1: return .date(milliseconds: true)
            default: throw SnowflakeArrowError("it uses a date unit Arrow doesn’t have")
            }
        case 9:
            let bits = try int(1, 32)
            guard bits == 32 || bits == 64 else { return .unsupported("\(bits)-bit Time") }
            return .time(digits: try digits(try short(0, 1)), bits: bits)
        case 10: return .timestamp(digits: try digits(try short(0, 0)))
        case 12: return .list(offsetBits: 32)
        case 13: return .structure
        case 15:
            let width = try int(0, 0)
            guard width >= 0 else { throw SnowflakeArrowError("it has a fixed-size binary column of negative size") }
            return .fixedSizeBinary(width: width)
        case 16:
            let size = try int(0, 0)
            guard size >= 0 else { throw SnowflakeArrowError("it has a fixed-size list column of negative size") }
            return .fixedSizeList(size: size)
        case 17: return .map
        case 19: return .binary(offsetBits: 64)
        case 20: return .utf8(offsetBits: 64)
        case 21: return .list(offsetBits: 64)
        default:
            let names: [UInt8: String] = [11: "Interval", 14: "Union", 18: "Duration", 22: "RunEndEncoded", 23: "BinaryView",
                                          24: "Utf8View", 25: "ListView", 26: "LargeListView"]
            return .unsupported(names[id] ?? "type \(id)")
        }
    }
}
