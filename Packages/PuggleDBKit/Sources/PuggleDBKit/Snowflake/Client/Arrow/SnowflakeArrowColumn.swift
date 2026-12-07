import Foundation

/// How one column of a record batch reads as canonical text (see `SnowflakeWireValues`), chosen from Snowflake's
/// `logicalType` (else the rowtype's type) and the column's Arrow type. The Arrow type can change from chunk to chunk:
/// a NUMBER column is as narrow as each chunk's values allow (8 to 64 bits, else a 128-bit decimal), and a timestamp is
/// one 64-bit count of 10⁻ˢᶜᵃˡᵉ seconds when that's enough, else seconds and nanoseconds apart.
struct SnowflakeArrowColumn {
    enum Zone {
        /// TIMESTAMP_NTZ: no offset.
        case none
        /// TIMESTAMP_LTZ: the session's time zone, and its offset.
        case session
        /// A TIMESTAMP_TZ that came without its offset: UTC's.
        case utc
    }

    enum Kind {
        case null
        case text
        case hex
        case boolean
        case real
        /// An integer or decimal with `scale` fraction digits.
        case fixed(scale: Int)
        case date
        /// A count of 10⁻ˢᶜᵃˡᵉ seconds since midnight.
        case time(scale: Int)
        /// A count of 10⁻ˢᶜᵃˡᵉ seconds since the epoch.
        case timestamp(scale: Int, zone: Zone)
        /// A struct of seconds since the epoch and nanoseconds (children by index).
        case timestampParts(zone: Zone, epoch: Int, fraction: Int)
        /// TIMESTAMP_TZ as a struct of a count of 10⁻ˢᶜᵃˡᵉ seconds and the offset in minutes plus 1440.
        case zoned(scale: Int, epoch: Int, zone: Int)
        /// TIMESTAMP_TZ as a struct of seconds, nanoseconds and the offset in minutes plus 1440.
        case zonedParts(epoch: Int, fraction: Int, zone: Int)
        /// DECFLOAT as a struct of a 16-bit exponent and a big-endian two's-complement significand.
        case decfloat(exponent: Int, significand: Int)
        /// VECTOR as a fixed-size list of integers or floats.
        case vector
        /// A structured OBJECT, ARRAY or MAP in Arrow's own struct, list and map, written as JSON text.
        case json
    }

    let array: SnowflakeArrowArray
    let kind: Kind
    /// Whether the value is a string inside JSON text (a structured type's field or element).
    let isQuotedInJSON: Bool
    /// Readers for a structured value's parts: a struct's fields, a list's element, a map's key and value.
    private let parts: [SnowflakeArrowColumn]

    /// Powers of ten up to 10¹⁸.
    private static let powers: [Int64] = (0...18).map { power in (0..<power).reduce(Int64(1)) { value, _ in value * 10 } }

    init(_ array: SnowflakeArrowArray, rowType: SnowflakeRowType? = nil) throws {
        self.array = array
        let field = array.field
        let logical = field.logicalType ?? rowType?.type.uppercased() ?? ""
        let kind = try Self.kind(field, logical: logical, rowType: rowType)
        self.kind = kind
        switch kind {
        case .text:
            isQuotedInJSON = !["VARIANT", "OBJECT", "ARRAY", "MAP", "VECTOR", "GEOGRAPHY", "GEOMETRY"].contains(logical)
        case .hex, .date, .time, .timestamp, .timestampParts, .zoned, .zonedParts:
            isQuotedInJSON = true
        default:
            isQuotedInJSON = false
        }
        switch (kind, field.type) {
        case (.json, .map):
            // A map's child is a struct of entries: its key and its value.
            guard let entries = array.children.first, entries.children.count == 2 else {
                throw SnowflakeArrowError("its map column \(field.name) doesn’t have keys and values")
            }
            parts = [try SnowflakeArrowColumn(entries.children[0]), try SnowflakeArrowColumn(entries.children[1])]
        case (.json, _), (.vector, _):
            parts = try array.children.map { try SnowflakeArrowColumn($0) }
        default:
            parts = []
        }
    }

    private static func kind(_ field: SnowflakeArrowField, logical: String, rowType: SnowflakeRowType?) throws -> Kind {
        func scale(_ fallback: Int, upTo limit: Int) throws -> Int {
            let scale = field.number("scale") ?? rowType?.scale ?? fallback
            guard (0...limit).contains(scale) else { throw SnowflakeArrowError("column \(field.name) has a scale of \(scale)") }
            return scale
        }
        func integerChild(_ name: String, else index: Int) throws -> Int {
            guard let found = field.child(named: name, else: index), case .integer = field.children[found].type else {
                throw SnowflakeArrowError("its \(logical) column \(field.name) doesn’t have the parts Snowflake writes")
            }
            return found
        }
        switch logical {
        case "FIXED", "NUMBER", "DECIMAL", "INTEGER":
            switch field.type {
            case .integer: return .fixed(scale: try scale(0, upTo: 38))
            case .decimal(let own, _):
                let scale = field.number("scale") ?? own
                guard (0...38).contains(scale) else { throw SnowflakeArrowError("column \(field.name) has a scale of \(scale)") }
                return .fixed(scale: scale)
            default: break
            }
        case "INTERVAL_YEAR_MONTH", "INTERVAL_DAY_TIME":
            // Months, or nanoseconds, as JSON results give them.
            switch field.type {
            case .integer, .decimal: return .fixed(scale: 0)
            default: break
            }
        case "DATE":
            switch field.type {
            case .date, .integer: return .date
            default: break
            }
        case "TIME":
            switch field.type {
            case .integer: return .time(scale: try scale(9, upTo: 9))
            case .time(let digits, _): return .time(scale: digits)
            default: break
            }
        case "TIMESTAMP_NTZ", "TIMESTAMP_LTZ", "TIMESTAMP":
            let zone: Zone = logical == "TIMESTAMP_LTZ" ? .session : .none
            switch field.type {
            case .integer: return .timestamp(scale: try scale(9, upTo: 9), zone: zone)
            case .timestamp(let digits): return .timestamp(scale: digits, zone: zone)
            case .structure:
                return .timestampParts(zone: zone, epoch: try integerChild("epoch", else: 0), fraction: try integerChild("fraction", else: 1))
            default: break
            }
        case "TIMESTAMP_TZ":
            switch field.type {
            case .structure where field.children.count >= 3:
                return .zonedParts(epoch: try integerChild("epoch", else: 0), fraction: try integerChild("fraction", else: 1),
                                   zone: try integerChild("timezone", else: 2))
            case .structure:
                return .zoned(scale: try scale(9, upTo: 9), epoch: try integerChild("epoch", else: 0), zone: try integerChild("timezone", else: 1))
            case .integer: return .timestamp(scale: try scale(9, upTo: 9), zone: .utc)
            case .timestamp(let digits): return .timestamp(scale: digits, zone: .utc)
            default: break
            }
        case "DECFLOAT":
            if case .structure = field.type {
                let exponent = try integerChild("exponent", else: 0)
                guard let significand = field.child(named: "significand", else: 1), case .binary = field.children[significand].type else {
                    throw SnowflakeArrowError("its DECFLOAT column \(field.name) doesn’t have the parts Snowflake writes")
                }
                return .decfloat(exponent: exponent, significand: significand)
            }
        default:
            break
        }
        // Otherwise the Arrow type says how to read it.
        switch field.type {
        case .null: return .null
        case .boolean: return .boolean
        case .integer: return .fixed(scale: 0)
        case .decimal(let scale, _):
            guard (0...38).contains(scale) else { throw SnowflakeArrowError("column \(field.name) has a scale of \(scale)") }
            return .fixed(scale: scale)
        case .floatingPoint: return .real
        case .utf8: return .text
        case .binary, .fixedSizeBinary: return .hex
        case .date: return .date
        case .time(let digits, _): return .time(scale: digits)
        case .timestamp(let digits): return .timestamp(scale: digits, zone: .none)
        case .fixedSizeList: return .vector
        case .list, .structure, .map: return .json
        case .unsupported(let name): throw SnowflakeArrowError("column \(field.name) is in Arrow’s \(name) type, which PuggleDB doesn’t read")
        }
    }

    // MARK: Values

    /// A value as canonical text, nil for null. `text` is a buffer kept from value to value.
    func value(_ row: Int, in bytes: SnowflakeArrowBytes, text: inout SnowflakeArrowText, timeZone: TimeZone) throws -> String? {
        if array.isNull(row, in: bytes) { return nil }
        switch kind {
        case .null:
            return nil
        case .text:
            return bytes.text(try array.valueBytes(row, in: bytes))
        case .hex:
            if case .fixedSizeBinary(let width) = array.field.type {
                return SnowflakeArrowText.hex(array.values.lowerBound + row * width ..< array.values.lowerBound + (row + 1) * width, in: bytes)
            }
            return SnowflakeArrowText.hex(try array.valueBytes(row, in: bytes), in: bytes)
        case .boolean:
            return array.bit(row, in: bytes) ? "true" : "false"
        case .real:
            if array.valueWidth == 4 {
                return SnowflakeWireValues.double(Double(Float(bitPattern: bytes.unchecked(UInt32.self, at: array.values.lowerBound + row * 4))))
            }
            return SnowflakeWireValues.double(Double(bitPattern: bytes.unchecked(UInt64.self, at: array.values.lowerBound + row * 8)))
        case .fixed(let scale):
            text.reset()
            text.decimal(array.wide(row, in: bytes), scale: scale)
            return text.string()
        case .date:
            var days = array.integer(row, in: bytes)
            if case .date(milliseconds: true) = array.field.type { days = SnowflakeArrowText.floorDivision(days, 86_400_000).quotient }
            guard days.magnitude < 1 << 40 else { throw Self.outOfRange }
            text.reset()
            text.date(days: days)
            return text.string()
        case .time(let scale):
            let (seconds, units) = SnowflakeArrowText.floorDivision(array.integer(row, in: bytes), Self.powers[scale])
            text.reset()
            text.time(seconds: seconds, nanos: Int(units * Self.powers[9 - scale]))
            return text.string()
        case .timestamp(let scale, let zone):
            let (seconds, units) = SnowflakeArrowText.floorDivision(array.integer(row, in: bytes), Self.powers[scale])
            return try timestamp(seconds: seconds, nanos: units * Self.powers[9 - scale], zone: zone, text: &text, timeZone: timeZone)
        case .timestampParts(let zone, let epoch, let fraction):
            guard let (seconds, nanos) = try parts(row, epoch: epoch, fraction: fraction, in: bytes) else { return nil }
            return try timestamp(seconds: seconds, nanos: nanos, zone: zone, text: &text, timeZone: timeZone)
        case .zoned(let scale, let epoch, let zone):
            let epochs = array.children[epoch]
            let zones = array.children[zone]
            if epochs.isNull(row, in: bytes) || zones.isNull(row, in: bytes) { return nil }
            let (seconds, units) = SnowflakeArrowText.floorDivision(epochs.integer(row, in: bytes), Self.powers[scale])
            return try zoned(seconds: seconds, nanos: units * Self.powers[9 - scale], zone: zones.integer(row, in: bytes), text: &text)
        case .zonedParts(let epoch, let fraction, let zone):
            let zones = array.children[zone]
            guard !zones.isNull(row, in: bytes), let (seconds, nanos) = try parts(row, epoch: epoch, fraction: fraction, in: bytes) else { return nil }
            return try zoned(seconds: seconds, nanos: nanos, zone: zones.integer(row, in: bytes), text: &text)
        case .decfloat(let exponent, let significand):
            let exponents = array.children[exponent]
            let significands = array.children[significand]
            if exponents.isNull(row, in: bytes) || significands.isNull(row, in: bytes) { return nil }
            // Snowflake's exponents are 16 bits; one past ±2³² is broken, and checked first keeps the sums in range.
            let power = exponents.integer(row, in: bytes)
            guard power.magnitude < 1 << 32 else { throw SnowflakeArrowError("a DECFLOAT in it is out of range") }
            text.reset()
            text.decfloat(try Self.significand(try significands.valueBytes(row, in: bytes), in: bytes), exponent: Int(power))
            return text.string()
        case .vector, .json:
            text.reset()
            var inner = SnowflakeArrowText()
            try json(row, indent: 0, in: bytes, text: &text, inner: &inner, timeZone: timeZone)
            return text.string()
        }
    }

    /// Seconds and nanoseconds from a struct's parts, the nanoseconds brought into 0..<10⁹; nil when a part is null.
    private func parts(_ row: Int, epoch: Int, fraction: Int, in bytes: SnowflakeArrowBytes) throws -> (Int64, Int64)? {
        let epochs = array.children[epoch]
        let fractions = array.children[fraction]
        if epochs.isNull(row, in: bytes) || fractions.isNull(row, in: bytes) { return nil }
        let (carry, nanos) = SnowflakeArrowText.floorDivision(fractions.integer(row, in: bytes), 1_000_000_000)
        let (seconds, overflow) = epochs.integer(row, in: bytes).addingReportingOverflow(carry)
        guard !overflow else { throw Self.outOfRange }
        return (seconds, nanos)
    }

    private static let outOfRange = SnowflakeArrowError("a date or time in it is out of range")

    private func timestamp(seconds: Int64, nanos: Int64, zone: Zone, text: inout SnowflakeArrowText, timeZone: TimeZone) throws -> String {
        text.reset()
        switch zone {
        case .none:
            text.timestamp(seconds: seconds, nanos: Int(nanos))
        case .utc:
            text.timestamp(seconds: seconds, nanos: Int(nanos))
            text.offset(minutes: 0)
        case .session:
            let offset = timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: TimeInterval(seconds)))
            let (wall, overflow) = seconds.addingReportingOverflow(Int64(offset))
            guard !overflow else { throw Self.outOfRange }
            text.timestamp(seconds: wall, nanos: Int(nanos))
            text.offset(minutes: offset / 60)
        }
        return text.string()
    }

    /// TIMESTAMP_TZ: UTC seconds shown in their own offset, which Snowflake sends as minutes plus 1440.
    private func zoned(seconds: Int64, nanos: Int64, zone: Int64, text: inout SnowflakeArrowText) throws -> String {
        // Snowflake's offsets lie within a day either way; a wider one is broken, and checked first keeps the sums in range.
        guard zone.magnitude < 1 << 32 else { throw Self.outOfRange }
        let minutes = zone - 1440
        let (wall, overflow) = seconds.addingReportingOverflow(minutes * 60)
        guard !overflow else { throw Self.outOfRange }
        text.reset()
        text.timestamp(seconds: wall, nanos: Int(nanos))
        text.offset(minutes: Int(minutes))
        return text.string()
    }

    /// A DECFLOAT's significand: big-endian two's complement of at most 16 bytes.
    private static func significand(_ range: Range<Int>, in bytes: SnowflakeArrowBytes) throws -> SnowflakeArrowInteger {
        guard range.count <= 16 else { throw SnowflakeArrowError("a DECFLOAT in it has more digits than Snowflake writes") }
        guard !range.isEmpty else { return SnowflakeArrowInteger(low: 0) }
        // Sign-extend to 128 bits, then read the two halves.
        let fill: UInt8 = bytes.byte(at: range.lowerBound) & 0x80 == 0 ? 0 : 0xFF
        var high: UInt64 = 0
        var low: UInt64 = 0
        for position in 0..<16 {
            let index = range.upperBound - 16 + position
            let byte = index >= range.lowerBound ? bytes.byte(at: index) : fill
            if position < 8 { high = high << 8 | UInt64(byte) } else { low = low << 8 | UInt64(byte) }
        }
        return SnowflakeArrowInteger(twosComplementLow: low, high: high)
    }

    // MARK: Structured values

    /// A value written into JSON text: a structured type's fields and elements, or a vector's. Snowflake indents JSON by
    /// two spaces (its JSON_INDENT default) and writes a VECTOR(FLOAT)'s elements as C's "%f" does.
    private func json(_ row: Int, indent: Int, in bytes: SnowflakeArrowBytes, text: inout SnowflakeArrowText, inner: inout SnowflakeArrowText,
                      timeZone: TimeZone) throws {
        if array.isNull(row, in: bytes) {
            text.append("null")
            return
        }
        func spaces(_ count: Int) {
            for _ in 0..<count { text.append(UInt8(ascii: " ")) }
        }
        switch (kind, array.field.type) {
        case (.vector, .fixedSizeList(let size)):
            guard let element = parts.first else { return }
            text.append(UInt8(ascii: "["))
            for index in row * size ..< (row + 1) * size {
                if index > row * size { text.append(UInt8(ascii: ",")) }
                if element.array.isNull(index, in: bytes) {
                    text.append("null")
                } else if case .integer = element.array.field.type {
                    let value = element.array.integer(index, in: bytes)
                    if value < 0 { text.append(UInt8(ascii: "-")) }
                    text.digits(value.magnitude)
                } else if case .floatingPoint(let bits) = element.array.field.type {
                    let at = element.array.values.lowerBound + index * (bits / 8)
                    if bits == 32 {
                        text.fixedSix(Float(bitPattern: bytes.unchecked(UInt32.self, at: at)))
                    } else {
                        text.append(String(format: "%f", Double(bitPattern: bytes.unchecked(UInt64.self, at: at))))
                    }
                } else if let value = try element.value(index, in: bytes, text: &inner, timeZone: timeZone) {
                    text.append(value)
                } else {
                    text.append("null")
                }
            }
            text.append(UInt8(ascii: "]"))
        case (.json, .structure):
            guard !parts.isEmpty else {
                text.append("{}")
                return
            }
            text.append("{\n")
            for (index, part) in parts.enumerated() {
                spaces(indent + 2)
                text.jsonString(part.array.field.name)
                text.append(": ")
                try part.json(row, indent: indent + 2, in: bytes, text: &text, inner: &inner, timeZone: timeZone)
                text.append(index + 1 < parts.count ? ",\n" : "\n")
            }
            spaces(indent)
            text.append(UInt8(ascii: "}"))
        case (.json, .list):
            guard let element = parts.first else { return }
            let span = try array.span(row, in: bytes, limit: element.array.length)
            guard !span.isEmpty else {
                text.append("[]")
                return
            }
            text.append("[\n")
            for index in span {
                spaces(indent + 2)
                try element.json(index, indent: indent + 2, in: bytes, text: &text, inner: &inner, timeZone: timeZone)
                text.append(index + 1 < span.upperBound ? ",\n" : "\n")
            }
            spaces(indent)
            text.append(UInt8(ascii: "]"))
        case (.json, .map):
            let entries = array.children[0]
            let span = try array.span(row, in: bytes, limit: entries.length)
            guard !span.isEmpty else {
                text.append("{}")
                return
            }
            text.append("{\n")
            for index in span {
                spaces(indent + 2)
                text.jsonString(try parts[0].value(index, in: bytes, text: &inner, timeZone: timeZone) ?? "")
                text.append(": ")
                try parts[1].json(index, indent: indent + 2, in: bytes, text: &text, inner: &inner, timeZone: timeZone)
                text.append(index + 1 < span.upperBound ? ",\n" : "\n")
            }
            spaces(indent)
            text.append(UInt8(ascii: "}"))
        default:
            guard let value = try value(row, in: bytes, text: &inner, timeZone: timeZone) else {
                text.append("null")
                return
            }
            if isQuotedInJSON { text.jsonString(value) } else { text.append(value) }
        }
    }
}
