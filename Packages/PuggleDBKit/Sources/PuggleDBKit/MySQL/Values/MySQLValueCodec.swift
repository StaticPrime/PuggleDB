import Foundation

/// Turns MySQL’s values into canonical text and back, losing nothing: exact DECIMALs, BIGINT UNSIGNED, dates and times
/// with all their fractional digits, BIT as its bits, YEAR, JSON as its text, binary as `0x…`, spatial values as WKT,
/// and text in its column’s character set.
///
/// Canonical text, by type (both protocols give the same text, but see FLOAT):
/// - integers in decimal (`-128`, `18446744073709551615`), with a ZEROFILL column’s leading zeros (`00042`); YEAR as
///   four digits (`2024`, `0000`);
/// - DECIMAL with every digit of its scale (`1.50`, `0.05`, `-12345678.90`);
/// - DOUBLE as MySQL writes it, in the shortest text that reads back as the same value: fixed notation from 10⁻¹⁵ up
///   to 10¹⁵ (`0.1`, `0.30000000000000004`, `100000000000000`, `0.000000000000001`), and `1e15`, `1e-16`,
///   `1.2345678901234568e17` beyond; negative zero is `-0`. FLOAT(M,D) and DOUBLE(M,D) show D decimals.
/// - FLOAT the same way, in the shortest text MySQL itself reads back as the same FLOAT. Binary-protocol rows carry every
///   digit (`1234567`, `3.1415927`); the server writes FLOAT with six significant digits in text-protocol rows (`1234570`
///   for 1234567, `3.14159`), so those rows carry that, and PuggleDB reads rows people see or export through the binary
///   protocol when they hold FLOATs (`RelationalExecuteOptions.exactNumbers`).
/// - BIT(n) as n binary digits (`00000101`);
/// - DATE `2024-05-08`; DATETIME(p) and TIMESTAMP(p) `2024-05-08 12:35:29.123` with p fractional digits; TIME(p)
///   with hours past 24 and a sign (`-838:59:59`, `100:00:00`, `-00:00:00.50`); zero dates as MySQL writes them
///   (`0000-00-00`, `0000-00-00 00:00:00`, `2024-00-00`);
/// - CHAR, VARCHAR, the TEXT types, ENUM and SET as their text, read in the column’s character set (CHAR without the
///   trailing spaces the server strips); BINARY, VARBINARY and the BLOB types as `0x` and upper-case hex;
/// - JSON as the server writes it (`{"a": 1, "b": [1, 2]}`);
/// - spatial values as WKT the way `ST_AsText` writes it, in the SRID’s axis order, led by `SRID=n;` when the SRID
///   isn’t 0 (`POINT(1 2)`, `SRID=4326;POINT(10 20)`), as the systems of the server the value comes from or goes to
///   define the SRID (`MySQLServerInfo.spatialSystems`); bytes that aren’t a spatial value as hex;
/// - VECTOR (MySQL 9) as a JSON array (`[1,2.5]`).
public enum MySQLValueCodec {
    /// A text-protocol value’s canonical text (nil for NULL): `bytes` is the value as a row carries it, without its
    /// length prefix. Cut at `limit` characters for text or bytes for binary (nil for no limit), and whether it was
    /// cut. A spatial value is read in the axis order of its server’s `spatialSystems`. Throws a sentence for bytes that
    /// aren’t a value of the column’s type.
    public static func text(fromTextProtocol bytes: Data?, column: MySQLColumnDefinition, limit: Int?,
                            spatialSystems: MySQLSpatialSystems) throws -> (text: String?, isTruncated: Bool) {
        guard let bytes else { return (nil, false) }
        let (text, isTruncated) = try bytes.withUnsafeBytes {
            try MySQLValueDecoder.textProtocol($0, column: column, limit: limit, spatialSystems: spatialSystems)
        }
        return (text, isTruncated)
    }

    /// A binary-protocol value’s canonical text (nil for NULL): `bytes` is the value as `column.type.binaryLayout`
    /// lays it out, without its length byte or length prefix (the 1, 2, 4 or 8 bytes of a number; the 0, 4, 7 or 11
    /// bytes after a date’s length byte; a string’s bytes). Cut at `limit`, and a spatial value read, like
    /// `text(fromTextProtocol:column:limit:spatialSystems:)`.
    public static func text(fromBinaryProtocol bytes: Data?, column: MySQLColumnDefinition, limit: Int?,
                            spatialSystems: MySQLSpatialSystems) throws -> (text: String?, isTruncated: Bool) {
        guard let bytes else { return (nil, false) }
        let (text, isTruncated) = try bytes.withUnsafeBytes {
            try MySQLValueDecoder.binaryProtocol($0, column: column, limit: limit, spatialSystems: spatialSystems)
        }
        return (text, isTruncated)
    }

    /// How a parameter’s text is sent with a prepared statement (COM_STMT_EXECUTE): its type, whether it’s unsigned,
    /// and its bytes as the statement sends them, with the length prefix its layout needs (nil for NULL, which the
    /// statement’s null bitmap carries). Without a type, the text is sent as a string and the server converts it. Throws
    /// a sentence for text that isn’t a value of the type ("“abc” isn’t a number.").
    ///
    /// By the type: integers and YEAR as BIGINT (unsigned past 9223372036854775807), DECIMAL as its digits written
    /// out, FLOAT and DOUBLE as a DOUBLE, BIT as its value in an unsigned BIGINT, dates and times as binary DATE,
    /// DATETIME and TIME (as strings when they carry an offset or more than six fractional digits, for the server to
    /// read), binary data from `0x…` as a BLOB, spatial values in MySQL’s internal format as a BLOB (read in the axis order
    /// of the `spatialSystems` of the server they go to), vectors as a BLOB
    /// of floats, and everything else (text, ENUM, SET, JSON) as a UTF-8 string. Whether the value fits its column
    /// (its range, length or labels) is `MySQLValueSemantics.problem`’s to say; this only refuses text that can’t be
    /// sent as the type at all.
    public static func encodeParameter(_ text: String?, type: RelationalColumnType?,
                                       spatialSystems: MySQLSpatialSystems) throws -> (type: MySQLFieldType, isUnsigned: Bool, data: Data?) {
        try MySQLValueEncoder.encode(text, type: type, spatialSystems: spatialSystems)
    }

    /// A result column’s type for the shared layer: its name as MySQL writes it ("int unsigned", "varchar(40)",
    /// "decimal(10,2)", "datetime(6)"), its category, and its wire type, flags and collation in `nativeID`.
    ///
    /// The server’s description doesn’t carry an ENUM’s or SET’s labels (they’re "enum" and "set") or a spatial
    /// column’s own type (every one is "geometry"); the catalog’s type names do (`columnType(forTypeName:collation:)`).
    public static func columnType(for column: MySQLColumnDefinition) -> RelationalColumnType {
        MySQLTypeInfo(column: column).columnType
    }

    /// A shared column type for a MySQL type name as the catalog reads it (`COLUMNS.COLUMN_TYPE`: "int unsigned",
    /// "varchar(255)", "enum('a','b')", "decimal(10,2) unsigned", "datetime(6)", "point") in the column’s collation
    /// (`COLUMNS.COLLATION_NAME`), with the same name, category and kind of `nativeID` as a result column of that type.
    /// MySQL’s other words for its types read too ("integer", "numeric(10,2)", "boolean", "double precision",
    /// "national varchar(10)"), written as MySQL writes them. A name that isn’t a MySQL type keeps its name, as
    /// `.other`.
    public static func columnType(forTypeName name: String, collation: String? = nil) -> RelationalColumnType {
        MySQLTypeInfo(typeName: name, collation: collation)?.columnType
            ?? RelationalColumnType(name: name.trimmingCharacters(in: .whitespacesAndNewlines), category: .other)
    }

    /// The SRID and the WKT of a spatial value’s canonical text: `SRID=4326;POINT(10 20)` is (4326, `POINT(10 20)`),
    /// and text without the prefix has SRID 0. The WKT is in the SRID’s axis order, as `ST_GeomFromText(wkt, srid)`
    /// reads it.
    public static func spatialParts(of text: String) -> (srid: UInt32, wkt: String) {
        MySQLSpatial.parts(of: text)
    }

    /// The bytes a spatial value’s canonical text stands for, as a column stores them (the SRID, then WKB with
    /// coordinates in MySQL’s storage order), for writing `0x…` literals that restore exactly, the text read in the axis
    /// order of the `spatialSystems` of the server it goes to. Throws a sentence for text that isn’t WKT MySQL reads.
    public static func spatialBytes(of text: String, spatialSystems: MySQLSpatialSystems) throws -> Data {
        Data(try MySQLSpatial.bytes(of: text, systems: spatialSystems))
    }
}

// MARK: Errors

/// Why a MySQL value couldn’t be read or written, as a sentence.
public struct MySQLValueError: LocalizedError, Hashable, Sendable {
    /// The sentence, with advice where there is some.
    public var message: String

    /// An error that says `message`.
    public init(_ message: String) {
        self.message = message
    }

    /// The sentence, as errors show it.
    public var errorDescription: String? { message }

    /// The server sent the wrong number of bytes for a type.
    static func length(_ count: Int, of what: String, expected: String) -> MySQLValueError {
        MySQLValueError("The server sent \(count) byte\(count == 1 ? "" : "s") for \(what), which takes \(expected).")
    }
}

// MARK: Decoding

/// Row bytes to canonical text, per type: the hot path every row’s every value takes. The client calls it with the
/// bytes it already holds, so nothing is copied into `Data`; `MySQLValueCodec`’s public functions wrap it.
enum MySQLValueDecoder {
    /// A text-protocol value’s canonical text, cut at `limit`, and whether it was cut; a spatial value in the axis order of
    /// its server’s `spatialSystems`.
    static func textProtocol(_ bytes: UnsafeRawBufferPointer, column: MySQLColumnDefinition, limit: Int?,
                             spatialSystems: MySQLSpatialSystems) throws -> (String?, Bool) {
        switch column.type {
        case .tiny, .short, .long, .int24, .longLong, .year, .decimal, .newDecimal, .float, .double, .date, .newDate, .time, .time2, .dateTime,
             .dateTime2, .timestamp, .timestamp2:
            guard MySQLText.isASCII(bytes) else {
                throw MySQLValueError("The server sent a \(MySQLTypeInfo(column: column).name) value that isn’t written in digits.")
            }
            return (String(decoding: bytes, as: UTF8.self), false)
        case .bit:
            return (MySQLBits.text(bytes, width: Int(column.columnLength)), false)
        case .json:
            return MySQLText.decode(bytes, encoding: .utf8, limit: limit)
        case .geometry:
            return MySQLSpatial.text(bytes, limit: limit, systems: spatialSystems)
        case .vector:
            return MySQLVector.text(bytes, limit: limit)
        default:
            let hasLabels = column.flags.contains(.enumeration) || column.flags.contains(.set) || column.type == .enumeration || column.type == .set
            // MariaDB’s vectors come as bytes its extended metadata names.
            if column.mariaDBTypeName?.lowercased() == "vector" { return MySQLVector.text(bytes, limit: limit) }
            if column.characterSetID == MySQLCharacterSet.binaryID, !hasLabels { return MySQLHex.text(bytes, limit: limit) }
            return MySQLText.decode(bytes, collationID: column.characterSetID, limit: limit)
        }
    }

    /// A binary-protocol value’s canonical text, cut at `limit`, and whether it was cut; a spatial value in the axis order
    /// of its server’s `spatialSystems`.
    static func binaryProtocol(_ bytes: UnsafeRawBufferPointer, column: MySQLColumnDefinition, limit: Int?,
                               spatialSystems: MySQLSpatialSystems) throws -> (String?, Bool) {
        switch column.type {
        case .tiny, .short, .long, .int24, .longLong, .year:
            return (try MySQLNumberText.integer(bytes, column: column), false)
        case .float:
            guard bytes.count == 4 else { throw MySQLValueError.length(bytes.count, of: "a float", expected: "4") }
            let value = Float(bitPattern: UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24)
            let text = column.decimals < 31 ? MySQLNumberText.fixed(Double(value), decimals: Int(column.decimals)) : MySQLNumberText.floatText(value)
            return (MySQLNumberText.zeroFilled(text, column: column), false)
        case .double:
            guard bytes.count == 8 else { throw MySQLValueError.length(bytes.count, of: "a double", expected: "8") }
            var raw: UInt64 = 0
            for index in 0..<8 { raw |= UInt64(bytes[index]) << (8 * UInt64(index)) }
            let value = Double(bitPattern: raw)
            let text = column.decimals < 31 ? MySQLNumberText.fixed(value, decimals: Int(column.decimals)) : MySQLNumberText.text(value)
            return (MySQLNumberText.zeroFilled(text, column: column), false)
        case .date, .newDate:
            return (try MySQLTemporalText.date(bytes), false)
        case .dateTime, .dateTime2, .timestamp, .timestamp2:
            return (try MySQLTemporalText.dateTime(bytes, decimals: column.decimals), false)
        case .time, .time2:
            return (try MySQLTemporalText.time(bytes, decimals: column.decimals), false)
        case .null:
            return (nil, false)
        default:
            return try textProtocol(bytes, column: column, limit: limit, spatialSystems: spatialSystems)
        }
    }
}

// MARK: Encoding

/// Parameter text to COM_STMT_EXECUTE’s types and bytes.
enum MySQLValueEncoder {
    /// A parameter’s type, signedness and bytes (with their length prefix); nil bytes for NULL. A spatial value is read in
    /// the axis order of the `spatialSystems` of the server it goes to.
    static func encode(_ text: String?, type: RelationalColumnType?,
                       spatialSystems: MySQLSpatialSystems) throws -> (type: MySQLFieldType, isUnsigned: Bool, data: Data?) {
        guard let text else { return (.null, false, nil) }
        guard let type else { return string(text) }
        let info = MySQLTypeInfo(columnType: type)
        switch info.kind {
        case .tinyint, .smallint, .mediumint, .int, .bigint, .year:
            return try integer(text, isMariaDB: spatialSystems.isMariaDB)
        case .boolean:
            guard let value = boolean(text) else { throw MySQLValueError("“\(text)” isn’t true or false: write true or false, or 1 or 0.") }
            return (.tiny, false, Data([value ? 1 : 0]))
        case .decimal:
            return try decimal(text, isMariaDB: spatialSystems.isMariaDB)
        case .float, .double:
            guard let value = MySQLNumberText.double(text) else { throw notANumber(text, isMariaDB: spatialSystems.isMariaDB) }
            guard value.isFinite else { throw MySQLValueError("“\(text)” is out of range for a DOUBLE.") }
            return (.double, false, Data(littleEndian(value.bitPattern)))
        case .bit:
            guard let (value, _) = MySQLBits.value(text) else { throw MySQLValueError("“\(text)” isn’t a bit value: write binary digits, like 0101.") }
            return (.longLong, true, Data(littleEndian(value)))
        case .date:
            guard let parts = MySQLTemporalText.dateTime(text) else { throw MySQLValueError("“\(text)” isn’t a date: write it as YYYY-MM-DD, like 2024-05-08.") }
            guard let clock = parts.clock else { return (.date, false, Data(MySQLTemporalText.dateBytes(parts.date))) }
            if parts.offset != nil || clock.fractionDigits > 6 { return string(text.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return (.dateTime, false, Data(MySQLTemporalText.dateTimeBytes(parts)))
        case .datetime, .timestamp:
            guard let parts = MySQLTemporalText.dateTime(text) else {
                throw MySQLValueError("“\(text)” isn’t a date and time: write it as YYYY-MM-DD hh:mm:ss, like 2024-05-08 12:35:29.")
            }
            if parts.offset != nil || (parts.clock?.fractionDigits ?? 0) > 6 { return string(text.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return (.dateTime, false, Data(MySQLTemporalText.dateTimeBytes(parts)))
        case .time:
            guard let clock = MySQLTemporalText.clock(text, allowsPastDay: true) else {
                throw MySQLValueError("“\(text)” isn’t a time: write it as hh:mm:ss, like 12:35:29 or -838:59:59.")
            }
            if clock.fractionDigits > 6 { return string(text.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return (.time, false, Data(MySQLTemporalText.timeBytes(clock)))
        case .binary, .varbinary, .tinyblob, .blob, .mediumblob, .longblob:
            guard let bytes = MySQLHex.bytes(text) else {
                throw MySQLValueError("That isn’t binary in hex: write 0x and then two hex digits a byte, like 0x0A1B.")
            }
            return (.blob, false, lengthEncoded(bytes))
        case .spatial:
            return (.blob, false, lengthEncoded(try MySQLSpatial.bytes(of: text, systems: spatialSystems)))
        case .vector:
            // MariaDB’s results give a vector as its bytes (`0x…`), which go back as they are.
            if spatialSystems.isMariaDB, let bytes = MySQLHex.bytes(text) { return (.blob, false, lengthEncoded(bytes)) }
            return (.blob, false, lengthEncoded(try MySQLVector.bytes(of: text)))
        case .char, .varchar, .tinytext, .text, .mediumtext, .longtext, .enumeration, .set, .json, .null, .unknown:
            return string(text)
        }
    }

    /// Text sent as a string, in UTF-8 (the connection’s character set).
    static func string(_ text: String) -> (type: MySQLFieldType, isUnsigned: Bool, data: Data?) {
        (.varString, false, lengthEncoded(Array(text.utf8)))
    }

    /// A whole number as a BIGINT, unsigned past 9223372036854775807; `isMariaDB` names MariaDB in the sentence.
    private static func integer(_ text: String, isMariaDB: Bool = false) throws -> (type: MySQLFieldType, isUnsigned: Bool, data: Data?) {
        guard let (isNegative, size) = MySQLNumberText.wholeNumber(text) else { throw MySQLValueError("“\(text)” isn’t a whole number.") }
        let outOfRange = MySQLValueError("“\(text)” is out of range: \(mySQLOrMariaDB(isMariaDB: isMariaDB))’s whole numbers go from -9223372036854775808 to 18446744073709551615.")
        guard let magnitude = size else { throw outOfRange }
        if isNegative, magnitude != 0 {
            guard magnitude <= Int64.min.magnitude else { throw outOfRange }
            let value = magnitude == Int64.min.magnitude ? Int64.min : -Int64(magnitude)
            return (.longLong, false, Data(littleEndian(UInt64(bitPattern: value))))
        }
        return (.longLong, magnitude > UInt64(Int64.max), Data(littleEndian(magnitude)))
    }

    /// A decimal number as DECIMAL’s text: as written, or written out in full when it has an exponent.
    private static func decimal(_ text: String, isMariaDB: Bool = false) throws -> (type: MySQLFieldType, isUnsigned: Bool, data: Data?) {
        let name = mySQLOrMariaDB(isMariaDB: isMariaDB)
        guard let number = RelationalDecimalText(text) else { throw notANumber(text, isMariaDB: isMariaDB) }
        guard number.kind == .finite else { throw MySQLValueError("\(name)’s DECIMAL can’t hold NaN or infinity.") }
        guard number.integerDigitCount <= 65 else { throw MySQLValueError("“\(text)” is out of range: \(name)’s DECIMAL holds at most 65 digits.") }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let written = !trimmed.contains(where: { $0 == "e" || $0 == "E" }) ? trimmed : number.exponent < -100 ? "0" : MySQLNumberText.plain(number)
        return (.newDecimal, false, lengthEncoded(Array(written.utf8)))
    }

    /// The sentence for text that isn’t a number; `isMariaDB` names MariaDB in it.
    static func notANumber(_ text: String, isMariaDB: Bool = false) -> MySQLValueError {
        let word = text.trimmingCharacters(in: .whitespaces).lowercased()
        if ["nan", "inf", "infinity", "-inf", "-infinity", "+inf", "+infinity"].contains(word) {
            return MySQLValueError("\(mySQLOrMariaDB(isMariaDB: isMariaDB)) can’t store NaN or infinity.")
        }
        return MySQLValueError("“\(text)” isn’t a number.")
    }

    /// true or false, written as `true`/`false`, `t`/`f`, `yes`/`no`, `on`/`off` or `1`/`0` in any case; nil for other
    /// text.
    static func boolean(_ text: String) -> Bool? {
        switch text.trimmingCharacters(in: .whitespaces).lowercased() {
        case "true", "t", "yes", "y", "on", "1": true
        case "false", "f", "no", "n", "off", "0": false
        default: nil
        }
    }

    /// A value’s 8 bytes, little-endian.
    static func littleEndian(_ value: UInt64) -> [UInt8] {
        (0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) }
    }

    /// Bytes after their length-encoded length.
    static func lengthEncoded(_ bytes: [UInt8]) -> Data {
        let count = UInt64(bytes.count)
        var data = Data(capacity: bytes.count + 9)
        switch count {
        case ..<251:
            data.append(UInt8(count))
        case ..<0x1_0000:
            data.append(0xFC)
            data.append(contentsOf: (0..<2).map { UInt8(truncatingIfNeeded: count >> (8 * UInt64($0))) })
        case ..<0x100_0000:
            data.append(0xFD)
            data.append(contentsOf: (0..<3).map { UInt8(truncatingIfNeeded: count >> (8 * UInt64($0))) })
        default:
            data.append(0xFE)
            data.append(contentsOf: littleEndian(count))
        }
        data.append(contentsOf: bytes)
        return data
    }
}
