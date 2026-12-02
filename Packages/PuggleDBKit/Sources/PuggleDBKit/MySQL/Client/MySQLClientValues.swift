import Foundation

/// How the client turns row values into canonical text and parameters into bytes: the one place it does, so the rows
/// and parameters of every run go through the same code.
///
/// It writes values the way MySQL’s text protocol does (exact decimals, dates and times with the column’s fractional
/// digits), text in UTF-8 (the connection’s character set is utf8mb4), binary as `0x…`, JSON as its text and BIT as its
/// bits; binary rows are read into the same text. Parameters go as strings the server converts, binary ones (`0x…`)
/// as bytes.
enum MySQLClientValues {
    // MARK: Rows

    /// A text-protocol value’s canonical text, cut at `limit` characters (text) or bytes (binary).
    static func text(fromTextProtocol bytes: [UInt8]?, column: MySQLColumnDefinition, limit: Int?) -> (text: String?, isTruncated: Bool) {
        guard let bytes else { return (nil, false) }
        switch kind(of: column) {
        case .bytes:
            return hex(bytes, limit: limit)
        case .bits:
            return (bits(bytes, width: Int(column.columnLength)), false)
        case .text:
            return cut(String(decoding: bytes, as: UTF8.self), limit: limit)
        case .number, .temporal:
            // Short by nature, and useless cut.
            return (String(decoding: bytes, as: UTF8.self), false)
        }
    }

    /// A binary-protocol value’s canonical text: `bytes` as `column.type.binaryLayout` lays it out, without its length.
    static func text(fromBinaryProtocol bytes: [UInt8]?, column: MySQLColumnDefinition, limit: Int?) throws -> (text: String?, isTruncated: Bool) {
        guard let bytes else { return (nil, false) }
        let unsigned = column.isUnsigned
        func integer(_ count: Int) throws -> String {
            guard bytes.count == count else { throw MySQLProtocolError("a \(count)-byte number is \(bytes.count) bytes long") }
            var value: UInt64 = 0
            for (index, byte) in bytes.enumerated() { value |= UInt64(byte) << (8 * UInt64(index)) }
            if unsigned || column.type == .year { return String(value) }
            let shift = UInt64(64 - 8 * count)
            return String(Int64(bitPattern: value << shift) >> Int64(shift))
        }
        switch column.type {
        case .tiny: return (try integer(1), false)
        case .short, .year: return (try integer(2), false)
        case .long, .int24: return (try integer(4), false)
        case .longLong: return (try integer(8), false)
        case .float:
            guard bytes.count == 4 else { throw MySQLProtocolError("a FLOAT is \(bytes.count) bytes long") }
            let bits = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
            let value = Float(bitPattern: bits)
            if value.isFinite, value == value.rounded(), abs(value) < 1e7 { return (String(Int64(value)), false) }
            return (floatText(Double(value), shortest: value.description), false)
        case .double:
            guard bytes.count == 8 else { throw MySQLProtocolError("a DOUBLE is \(bytes.count) bytes long") }
            var bits: UInt64 = 0
            for (index, byte) in bytes.enumerated() { bits |= UInt64(byte) << (8 * UInt64(index)) }
            return (floatText(Double(bitPattern: bits)), false)
        case .date, .newDate:
            return (try dateText(bytes), false)
        case .dateTime, .timestamp, .dateTime2, .timestamp2:
            return (try dateTimeText(bytes, decimals: column.decimals), false)
        case .time, .time2:
            return (try timeText(bytes, decimals: column.decimals), false)
        default:
            return text(fromTextProtocol: bytes, column: column, limit: limit)
        }
    }

    private enum Kind {
        case text, bytes, bits, number, temporal
    }

    /// How a column’s values read: string types in the binary character set are bytes (JSON is text whatever its
    /// character set says), BIT is bits, and numbers and dates are text.
    private static func kind(of column: MySQLColumnDefinition) -> Kind {
        switch column.type {
        case .bit: return .bits
        case .json: return .text
        case .geometry, .vector: return .bytes
        case .varchar, .varString, .string, .tinyBlob, .mediumBlob, .longBlob, .blob, .enumeration, .set:
            return column.isBinary ? .bytes : .text
        case .decimal, .newDecimal, .tiny, .short, .long, .float, .double, .longLong, .int24, .year, .null, .bool:
            return .number
        case .date, .newDate, .time, .time2, .dateTime, .dateTime2, .timestamp, .timestamp2:
            return .temporal
        case .typedArray, .invalid:
            return .bytes
        }
    }

    private static func cut(_ text: String, limit: Int?) -> (text: String?, isTruncated: Bool) {
        guard let limit, text.count > limit else { return (text, false) }
        return (String(text.prefix(max(limit, 0))), true)
    }

    private static func hex(_ bytes: [UInt8], limit: Int?) -> (text: String?, isTruncated: Bool) {
        guard let limit, bytes.count > limit else { return (MySQLWireText.hex(bytes), false) }
        return (MySQLWireText.hex(bytes.prefix(max(limit, 0))), true)
    }

    /// BIT’s value as its bits, as many as the column has: b'101' reads "101".
    private static func bits(_ bytes: [UInt8], width: Int) -> String {
        var text = ""
        for byte in bytes {
            let bits = String(byte, radix: 2)
            text += String(repeating: "0", count: 8 - bits.count) + bits
        }
        let keep = width > 0 ? min(width, text.count) : text.count
        return String(text.suffix(keep))
    }

    /// The shortest text that reads back as the same number, as MySQL writes it (1e20, not 1e+20). `shortest` is the
    /// text to start from when it isn’t the double’s own (a FLOAT’s shortest text is shorter).
    private static func floatText(_ value: Double, shortest: String? = nil) -> String {
        if value.isNaN { return "NaN" }
        if value.isInfinite { return value < 0 ? "-inf" : "inf" }
        if shortest == nil, value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
        return (shortest ?? value.description).replacingOccurrences(of: "e+", with: "e")
    }

    private static func pad(_ value: Int, _ width: Int) -> String {
        let text = String(value)
        return text.count >= width ? text : String(repeating: "0", count: width - text.count) + text
    }

    private static func dateText(_ bytes: [UInt8]) throws -> String {
        guard bytes.count >= 4 else {
            guard bytes.isEmpty else { throw MySQLProtocolError("a DATE is \(bytes.count) bytes long") }
            return "0000-00-00"
        }
        let year = Int(bytes[0]) | Int(bytes[1]) << 8
        return pad(year, 4) + "-" + pad(Int(bytes[2]), 2) + "-" + pad(Int(bytes[3]), 2)
    }

    private static func fraction(_ microseconds: Int, decimals: UInt8) -> String {
        let digits = decimals > 0 && decimals <= 6 ? Int(decimals) : (microseconds == 0 ? 0 : 6)
        guard digits > 0 else { return "" }
        return "." + String(pad(microseconds, 6).prefix(digits))
    }

    private static func dateTimeText(_ bytes: [UInt8], decimals: UInt8) throws -> String {
        guard [0, 4, 7, 11].contains(bytes.count) else { throw MySQLProtocolError("a DATETIME is \(bytes.count) bytes long") }
        let date = try dateText(Array(bytes.prefix(4)))
        var hour = 0, minute = 0, second = 0, micro = 0
        if bytes.count >= 7 {
            hour = Int(bytes[4])
            minute = Int(bytes[5])
            second = Int(bytes[6])
        }
        if bytes.count == 11 {
            micro = Int(bytes[7]) | Int(bytes[8]) << 8 | Int(bytes[9]) << 16 | Int(bytes[10]) << 24
        }
        return date + " " + pad(hour, 2) + ":" + pad(minute, 2) + ":" + pad(second, 2) + fraction(micro, decimals: decimals)
    }

    private static func timeText(_ bytes: [UInt8], decimals: UInt8) throws -> String {
        guard [0, 8, 12].contains(bytes.count) else { throw MySQLProtocolError("a TIME is \(bytes.count) bytes long") }
        guard !bytes.isEmpty else { return "00:00:00" + fraction(0, decimals: decimals) }
        let negative = bytes[0] == 1
        let days = Int(bytes[1]) | Int(bytes[2]) << 8 | Int(bytes[3]) << 16 | Int(bytes[4]) << 24
        let hours = days * 24 + Int(bytes[5])
        var micro = 0
        if bytes.count == 12 {
            micro = Int(bytes[8]) | Int(bytes[9]) << 8 | Int(bytes[10]) << 16 | Int(bytes[11]) << 24
        }
        return (negative ? "-" : "") + pad(hours, 2) + ":" + pad(Int(bytes[6]), 2) + ":" + pad(Int(bytes[7]), 2) + fraction(micro, decimals: decimals)
    }

    // MARK: Columns

    /// A result column’s type for the shared layer: its name as MySQL writes it, its category, and its wire type,
    /// flags and collation in `nativeID` ("253:4097:255").
    static func columnType(for column: MySQLColumnDefinition) -> RelationalColumnType {
        let unsigned = column.isUnsigned ? " unsigned" : ""
        let binary = column.isBinary
        let name: String
        let category: RelationalValueCategory
        switch column.type {
        case .tiny: (name, category) = ("tinyint" + unsigned, .integer)
        case .short: (name, category) = ("smallint" + unsigned, .integer)
        case .int24: (name, category) = ("mediumint" + unsigned, .integer)
        case .long: (name, category) = ("int" + unsigned, .integer)
        case .longLong: (name, category) = ("bigint" + unsigned, .integer)
        case .year: (name, category) = ("year", .integer)
        case .float: (name, category) = ("float" + unsigned, .floatingPoint)
        case .double: (name, category) = ("double" + unsigned, .floatingPoint)
        case .decimal, .newDecimal:
            let scale = Int(column.decimals)
            let precision = max(Int(column.columnLength) - (scale > 0 ? 1 : 0) - (column.isUnsigned ? 0 : 1), 1)
            (name, category) = ("decimal(\(precision),\(scale))" + unsigned, .decimal)
        case .date, .newDate: (name, category) = ("date", .date)
        case .time, .time2: (name, category) = (column.decimals > 0 && column.decimals <= 6 ? "time(\(column.decimals))" : "time", .time)
        case .dateTime, .dateTime2:
            (name, category) = (column.decimals > 0 && column.decimals <= 6 ? "datetime(\(column.decimals))" : "datetime", .timestamp)
        case .timestamp, .timestamp2:
            (name, category) = (column.decimals > 0 && column.decimals <= 6 ? "timestamp(\(column.decimals))" : "timestamp", .timestamp)
        case .bit: (name, category) = ("bit(\(max(column.columnLength, 1)))", .bitString)
        case .json: (name, category) = ("json", .json)
        case .geometry: (name, category) = ("geometry", .spatial)
        case .vector: (name, category) = ("vector", .vector)
        case .varchar, .varString:
            if column.flags.contains(.enumeration) {
                (name, category) = ("enum", .enumeration)
            } else if column.flags.contains(.set) {
                (name, category) = ("set", .other)
            } else {
                (name, category) = (binary ? "varbinary" : "varchar", binary ? .binary : .text)
            }
        case .string, .enumeration, .set:
            if column.flags.contains(.enumeration) || column.type == .enumeration {
                (name, category) = ("enum", .enumeration)
            } else if column.flags.contains(.set) || column.type == .set {
                (name, category) = ("set", .other)
            } else {
                (name, category) = (binary ? "binary" : "char", binary ? .binary : .text)
            }
        case .tinyBlob: (name, category) = (binary ? "tinyblob" : "tinytext", binary ? .binary : .text)
        case .mediumBlob: (name, category) = (binary ? "mediumblob" : "mediumtext", binary ? .binary : .text)
        case .longBlob: (name, category) = (binary ? "longblob" : "longtext", binary ? .binary : .text)
        case .blob: (name, category) = (binary ? blobName(column.columnLength, prefix: "blob") : blobName(column.columnLength, prefix: "text"), binary ? .binary : .text)
        case .null: (name, category) = ("null", .other)
        case .bool: (name, category) = ("boolean", .boolean)
        case .typedArray, .invalid: (name, category) = ("unknown", .other)
        }
        return RelationalColumnType(name: name, category: category, nativeID: "\(column.type.rawValue):\(column.flags.rawValue):\(column.characterSetID)")
    }

    /// The BLOB or TEXT type a server reports as one type with its length: up to 255 bytes is TINY, 65,535 plain,
    /// 16 MB MEDIUM, more LONG.
    private static func blobName(_ length: UInt32, prefix: String) -> String {
        switch length {
        case 0...255: "tiny" + prefix
        case 256...65_535: prefix
        case 65_536...16_777_215: "medium" + prefix
        default: "long" + prefix
        }
    }

    // MARK: Parameters

    /// A parameter as COM_STMT_EXECUTE sends it: its type, whether it’s unsigned, and its bytes with their length
    /// (nil for NULL). Binary values written `0x…` go as bytes; everything else goes as a string the server converts.
    static func parameter(_ text: String?, type: RelationalColumnType?) throws -> (type: MySQLFieldType, isUnsigned: Bool, data: [UInt8]?) {
        guard let text else { return (.null, false, nil) }
        var writer = MySQLWriter(capacity: text.utf8.count + 9)
        if type?.category == .binary, let bytes = hexBytes(text) {
            writer.writeLengthEncodedBytes(bytes)
            return (.blob, false, writer.bytes)
        }
        writer.writeLengthEncodedString(text)
        return (.varString, false, writer.bytes)
    }

    /// The bytes `0x…` text holds; nil for text that isn’t hex.
    static func hexBytes(_ text: String) -> [UInt8]? {
        var digits = Substring(text)
        if digits.hasPrefix("0x") || digits.hasPrefix("0X") { digits = digits.dropFirst(2) } else { return nil }
        guard digits.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(digits.count / 2)
        var index = digits.startIndex
        while index < digits.endIndex {
            let next = digits.index(index, offsetBy: 2)
            guard let byte = UInt8(digits[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }
}
