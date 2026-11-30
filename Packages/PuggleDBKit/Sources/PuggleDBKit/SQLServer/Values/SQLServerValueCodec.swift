import Foundation

/// Turns TDS values into canonical text and back: exact decimals and money, dates and times with all their fractional
/// digits, `datetimeoffset` with its offset, GUIDs in their usual order, binary as `0x…`, and text in its collation’s
/// code page.
///
/// Canonical text, by type:
/// - integers in decimal; `bit` as `1` or `0`; `real` and `float` in the shortest text that reads back as the same
///   value (`0.1`, `1E+20`);
/// - `decimal` with every digit of its scale (`1.50`, `0.05`); `money` with four decimals (`-12.3400`);
/// - `date` `2024-05-08`; `time(n)` `12:35:29.1234567` with n fractional digits; `datetime2(n)` the two with a space;
///   `datetime` `2024-05-08 12:35:29.997` and `smalldatetime` `2024-05-08 12:35:00`; `datetimeoffset(n)` in its
///   local time with its offset (`… +12:15`);
/// - `uniqueidentifier` in upper case; binary, `image`, rowversion and user CLR types as `0x` and upper-case hex;
/// - character types, `xml` and `json` as their text; `vector` as a JSON array (`[1,2.5]`);
/// - `geometry` and `geography` as WKT, led by `SRID=n;` when the SRID isn’t the type’s default; `hierarchyid` as its
///   path (`/1/3/`);
/// - `sql_variant` as its value’s text in its own type.
public enum SQLServerValueCodec {
    /// A value’s canonical text (nil for NULL), cut at `limit` characters for text or bytes for binary (nil for no
    /// limit), and whether it was cut (or arrived cut: `TDSValue.isTruncated`). Throws a sentence for bytes that aren’t
    /// a value of the type.
    ///
    /// `value.bytes` holds the value’s data alone: no length prefix, no PLP chunk headers, no text pointer; a
    /// `sql_variant`’s from its base type byte on. A CLR value or vector that arrived cut, or whose bytes don’t read,
    /// shows as hex.
    public static func text(of value: TDSValue, type: TDSTypeInfo, limit: Int?) throws -> (text: String?, isTruncated: Bool) {
        guard let data = value.bytes else { return (nil, false) }
        let cut = value.isTruncated
        let (text, isTruncated) = try data.withUnsafeBytes { bytes in
            try TDSValueDecoder.decode(bytes, type: type, limit: limit, cut: cut)
        }
        return (text, isTruncated || (cut && text != nil))
    }

    /// The bytes that send `text` as a value of `type`, for a parameter or a bulk load (nil for NULL). Throws a sentence
    /// for text that isn’t a value of the type ("“abc” isn’t a number.").
    ///
    /// The bytes are the whole TYPE_VARBYTE: the length (or PLP chunks, or the NULL marker) and the data, for the type
    /// `type.sendable(for: target)`, which is what the TYPE_INFO before them must declare.
    public static func encode(_ text: String?, as type: TDSTypeInfo, for target: TDSEncodingTarget = .parameter) throws -> Data {
        try TDSValueEncoder.encode(text, as: type, for: target)
    }

    /// The type to send a parameter’s text as, when only its category is known: `nvarchar(4000)` or `nvarchar(max)` for
    /// text by its length, `decimal(38, s)` for a decimal by its digits, `datetime2(7)` for a timestamp.
    public static func parameterType(for text: String?, category: RelationalValueCategory) -> TDSTypeInfo {
        switch category {
        case .boolean: return .bit
        case .integer:
            if let text, case .failure = TDSNumbers.integer(text, size: 8), RelationalDecimalText(text) != nil { return decimalType(for: text) }
            return .bigint
        case .decimal: return text.map(decimalType(for:)) ?? .decimal(38, 0)
        case .floatingPoint: return .float
        case .money: return .money
        case .uuid: return .uniqueidentifier
        case .date: return .date
        case .time: return .time(7)
        case .timestamp: return .datetime2(7)
        case .timestampWithTimeZone: return .datetimeOffset(7)
        case .binary:
            let count = text.flatMap { TDSHex.bytes($0)?.count } ?? 0
            return .varbinary(count <= 8_000 ? 8_000 : nil)
        default:
            return .nvarchar((text?.utf16.count ?? 0) <= 4_000 ? 4_000 : nil)
        }
    }

    /// `decimal(38, s)` with the scale the text is written with (`1.250` has 3), as far as 38 digits allow.
    private static func decimalType(for text: String) -> TDSTypeInfo {
        guard let number = RelationalDecimalText(text), number.kind == .finite else { return .decimal(38, 0) }
        var mantissa = Substring(text.trimmingCharacters(in: .whitespaces))
        var exponent = 0
        if let marker = mantissa.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            exponent = Int(mantissa[mantissa.index(after: marker)...]) ?? 0
            mantissa = mantissa[..<marker]
        }
        let written = mantissa.firstIndex(of: ".").map { mantissa.distance(from: $0, to: mantissa.endIndex) - 1 } ?? 0
        let room = Swift.max(38 - number.integerDigitCount, 0)
        return .decimal(38, Swift.min(Swift.max(written - exponent, 0), room))
    }

    /// The type to send a value as when its column’s type may be known: exactly that type when it is (from its
    /// `nativeID` or name), else by category.
    public static func parameterType(for text: String?, columnType: RelationalColumnType?) -> TDSTypeInfo {
        if let columnType, let info = TDSTypeInfo(columnType: columnType) { return info }
        return parameterType(for: text, category: columnType?.category ?? .text)
    }

    /// A shared column type for a T-SQL type name (`nvarchar(40)`, `decimal(10,2)`), as the catalog reads it; a name
    /// that isn’t one of SQL Server’s types (a user’s alias or CLR type) keeps its name, as `.other`.
    public static func columnType(forTypeName name: String, collation: SQLServerCollation? = nil) -> RelationalColumnType {
        TDSTypeInfo(sqlTypeName: name, collation: collation)?.columnType ?? RelationalColumnType(name: name, category: .other)
    }

    /// The SRID and the WKT of a `geometry` or `geography` value’s canonical text: `SRID=3857;POINT (1 2)` is
    /// (3857, `POINT (1 2)`), and text without the prefix has the type’s default (4326 or 0). For SQL that writes
    /// `geometry::STGeomFromText(@wkt, @srid)`.
    public static func spatialParts(of text: String, isGeography: Bool) -> (srid: Int, wkt: String) {
        TDSSpatial.parts(of: text, isGeography: isGeography)
    }

    /// The type a `sql_variant` value holds (`int`, `nvarchar(3)`, `decimal(5,2)`), from its base type byte; nil for
    /// NULL or bytes that don’t say.
    public static func variantType(of value: TDSValue) -> TDSTypeInfo? {
        guard let data = value.bytes, !data.isEmpty else { return nil }
        return data.withUnsafeBytes { TDSValueDecoder.variantParts($0)?.type }
    }
}

// MARK: Errors

/// Why a value couldn’t be read or written, as a sentence.
public struct SQLServerValueError: LocalizedError, Hashable, Sendable {
    /// The sentence, with advice where there is some.
    public var message: String

    /// An error that says `message`.
    public init(_ message: String) {
        self.message = message
    }

    /// The sentence, as errors show it.
    public var errorDescription: String? { message }

    /// The server sent the wrong number of bytes for a type.
    static func length(_ count: Int, of what: String, expected: String) -> SQLServerValueError {
        SQLServerValueError("The server sent \(count) byte\(count == 1 ? "" : "s") for \(what), which takes \(expected).")
    }
}

// MARK: Decoding

/// Wire bytes to canonical text, per type: the hot path every row’s every value takes.
enum TDSValueDecoder {
    /// A value’s canonical text from its bytes (nil for NULL), cut at `limit`, and whether it was cut; `cut` says the
    /// bytes themselves end early.
    static func decode(_ bytes: UnsafeRawBufferPointer, type: TDSTypeInfo, limit: Int?, cut: Bool) throws -> (String?, Bool) {
        switch type.type {
        case .int1, .int2, .int4, .int8, .intN: return (try TDSNumbers.integerText(bytes), false)
        case .bit, .bitN: return (try TDSNumbers.bitText(bytes), false)
        case .float4, .float8, .floatN: return (try TDSNumbers.floatText(bytes), false)
        case .money4, .money, .moneyN: return (try TDSNumbers.moneyText(bytes), false)
        case .datetime4: return (try TDSTemporal.smallDatetimeText(bytes), false)
        case .datetime: return (try TDSTemporal.datetimeText(bytes), false)
        case .datetimeN: return (try bytes.count == 4 ? TDSTemporal.smallDatetimeText(bytes) : TDSTemporal.datetimeText(bytes), false)
        case .decimal, .numeric, .decimalN, .numericN: return (try TDSNumbers.decimalText(bytes, scale: type.scale ?? 0), false)
        case .guid: return (try TDSGUID.text(bytes), false)
        case .dateN: return (try TDSTemporal.dateText(bytes), false)
        case .timeN: return (try TDSTemporal.timeText(bytes, scale: type.scale ?? 7), false)
        case .datetime2N: return (try TDSTemporal.dateTime2Text(bytes, scale: type.scale ?? 7), false)
        case .datetimeOffsetN: return (try TDSTemporal.dateTimeOffsetText(bytes, scale: type.scale ?? 7), false)
        case .bigChar, .bigVarChar, .char, .varChar, .text:
            return TDSCodePages.text(of: bytes, collation: type.collation, limit: limit, endsMidCharacter: cut)
        case .nChar, .nVarChar, .nText:
            return TDSText.utf16(bytes, limit: limit, endsMidCharacter: cut)
        case .xml:
            let start = bytes.count >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE ? 2 : 0
            return TDSText.utf16(UnsafeRawBufferPointer(rebasing: bytes[start...]), limit: limit, endsMidCharacter: cut)
        case .json:
            return TDSText.utf8(bytes, limit: limit, endsMidCharacter: cut)
        case .bigBinary, .bigVarBinary, .binary, .varBinary, .image:
            return TDSHex.text(bytes, limit: limit)
        case .vector:
            if cut { return TDSHex.text(bytes, limit: limit) }
            return cutting(try TDSVector.text(bytes), at: limit)
        case .udt:
            return udt(bytes, type: type, limit: limit, cut: cut)
        case .sqlVariant:
            if bytes.isEmpty { return (nil, false) }
            guard let (inner, valueStart) = variantParts(bytes) else {
                throw SQLServerValueError("The server sent a sql_variant whose type PuggleDB can’t read.")
            }
            return try decode(UnsafeRawBufferPointer(rebasing: bytes[valueStart...]), type: inner, limit: limit, cut: cut)
        case .null:
            return (nil, false)
        case .tvp:
            throw SQLServerValueError("The server sent a table-valued parameter, which only goes to the server.")
        }
    }

    /// `geometry` and `geography` as WKT, `hierarchyid` as its path, anything else (or a value that arrived cut, or
    /// doesn’t read) as hex.
    private static func udt(_ bytes: UnsafeRawBufferPointer, type: TDSTypeInfo, limit: Int?, cut: Bool) -> (String?, Bool) {
        guard !cut, let name = type.systemUDTName else { return TDSHex.text(bytes, limit: limit) }
        switch name {
        case "hierarchyid":
            guard let path = TDSHierarchyID.path(bytes) else { return TDSHex.text(bytes, limit: limit) }
            return cutting(path, at: limit)
        default:
            do {
                guard let wkt = try TDSSpatial.text(bytes, isGeography: name == "geography") else { return (nil, false) }
                return cutting(wkt, at: limit)
            } catch {
                return TDSHex.text(bytes, limit: limit)
            }
        }
    }

    /// Text cut at `limit` characters.
    static func cutting(_ text: String, at limit: Int?) -> (String?, Bool) {
        guard let limit, text.utf8.count > limit else { return (text, false) }
        let scalars = text.unicodeScalars
        guard let end = scalars.index(scalars.startIndex, offsetBy: Swift.max(limit, 0), limitedBy: scalars.endIndex), end < scalars.endIndex else {
            return (text, false)
        }
        return (String(scalars[..<end]), true)
    }

    /// A `sql_variant`’s inner type, from its base type byte and properties, and where its value starts.
    static func variantParts(_ bytes: UnsafeRawBufferPointer) -> (type: TDSTypeInfo, valueStart: Int)? {
        guard bytes.count >= 2, let base = TDSTypeID(rawValue: bytes[0]) else { return nil }
        let propertyCount = Int(bytes[1])
        let start = 2 + propertyCount
        guard start <= bytes.count else { return nil }
        var type = TDSTypeInfo(type: base, length: base.fixedLength)
        switch base {
        case .guid, .bit, .int1, .int2, .int4, .int8, .datetime, .datetime4, .float4, .float8, .money, .money4, .dateN:
            guard propertyCount == 0 else { return nil }
        case .timeN, .datetime2N, .datetimeOffsetN:
            guard propertyCount == 1 else { return nil }
            type.scale = Int(bytes[2])
        case .bigVarBinary, .bigBinary:
            guard propertyCount == 2 else { return nil }
            type.length = Int(TDSBytes.unsigned(bytes, 2, 2))
        case .numericN, .decimalN:
            guard propertyCount == 2 else { return nil }
            type.precision = Int(bytes[2])
            type.scale = Int(bytes[3])
            type.length = bytes.count - start
        case .bigVarChar, .bigChar, .nVarChar, .nChar:
            guard propertyCount == 7 else { return nil }
            type.collation = SQLServerCollation(bytes: UnsafeRawBufferPointer(rebasing: bytes[2..<7]))
            type.length = Int(TDSBytes.unsigned(bytes, 7, 2))
        default:
            return nil
        }
        return (type, start)
    }
}

// MARK: Encoding

/// Text to the wire bytes of a parameter or bulk load value, per type.
enum TDSValueEncoder {
    /// The TYPE_VARBYTE that sends `text` as `type.sendable(for: target)`.
    static func encode(_ text: String?, as type: TDSTypeInfo, for target: TDSEncodingTarget) throws -> Data {
        let wire = type.sendable(for: target)
        guard let text else { return Data(nullMarker(for: wire)) }
        let value = try valueBytes(text, wire: wire, original: type)
        return Data(framed(value, wire: wire))
    }

    /// Whether the type’s values travel in PLP chunks.
    static func isPLP(_ type: TDSTypeInfo) -> Bool {
        switch type.type {
        case .xml, .udt, .json: true
        case .bigVarChar, .bigVarBinary, .nVarChar: type.length == TDSTypeInfo.maxLength
        default: false
        }
    }

    /// The NULL marker for the type’s length class.
    static func nullMarker(for type: TDSTypeInfo) -> [UInt8] {
        if isPLP(type) { return [UInt8](repeating: 0xFF, count: 8) }
        switch type.type {
        case .bigChar, .bigVarChar, .nChar, .nVarChar, .bigBinary, .bigVarBinary, .vector: return [0xFF, 0xFF]
        case .text, .nText, .image: return [0xFF, 0xFF, 0xFF, 0xFF]
        case .sqlVariant: return [0, 0, 0, 0]
        default: return [0]
        }
    }

    /// The data with the length its type class takes: a byte, two bytes, four bytes, or PLP chunks.
    static func framed(_ value: [UInt8], wire: TDSTypeInfo) -> [UInt8] {
        if isPLP(wire) {
            var bytes = TDSBytes.littleEndian(UInt64(value.count), count: 8)
            if !value.isEmpty { bytes += TDSBytes.littleEndian(UInt64(value.count), count: 4) + value }
            return bytes + [0, 0, 0, 0]
        }
        switch wire.type {
        case .bigChar, .bigVarChar, .nChar, .nVarChar, .bigBinary, .bigVarBinary, .vector:
            return TDSBytes.littleEndian(UInt64(value.count), count: 2) + value
        case .text, .nText, .image, .sqlVariant:
            return TDSBytes.littleEndian(UInt64(value.count), count: 4) + value
        default:
            if wire.type.fixedLength != nil { return value }
            return [UInt8(value.count)] + value
        }
    }

    /// The data alone.
    static func valueBytes(_ text: String, wire: TDSTypeInfo, original: TDSTypeInfo) throws -> [UInt8] {
        switch wire.type {
        case .intN, .int1, .int2, .int4, .int8: return try TDSNumbers.integerBytes(text, size: wire.length ?? 4)
        case .bitN, .bit: return [try TDSNumbers.bit(text).get()]
        case .floatN, .float4, .float8: return try TDSNumbers.floatBytes(text, size: wire.length ?? 8)
        case .moneyN, .money, .money4: return try TDSNumbers.moneyBytes(text, size: wire.length ?? 8)
        case .datetimeN, .datetime, .datetime4:
            return try wire.length == 4 ? TDSTemporal.smallDatetimeBytes(text) : TDSTemporal.datetimeBytes(text)
        case .decimalN, .numericN, .decimal, .numeric:
            return try TDSNumbers.decimalBytes(text, precision: wire.precision ?? 38, scale: wire.scale ?? 0)
        case .guid:
            guard let bytes = TDSGUID.bytes(text) else {
                throw SQLServerValueError("“\(text)” isn’t a uniqueidentifier: write 32 hex digits as 8-4-4-4-12, like 6F9619FF-8B86-D011-B42D-00C04FC964FF.")
            }
            return bytes
        case .dateN: return try TDSTemporal.dateBytes(text)
        case .timeN: return try TDSTemporal.timeBytes(text, scale: wire.scale ?? 7)
        case .datetime2N: return try TDSTemporal.dateTime2Bytes(text, scale: wire.scale ?? 7)
        case .datetimeOffsetN: return try TDSTemporal.dateTimeOffsetBytes(text, scale: wire.scale ?? 7)
        case .bigChar, .bigVarChar, .char, .varChar, .text:
            let bytes = try TDSCodePages.bytes(of: text, collation: wire.collation)
            try check(bytes.count, fits: wire, unit: "byte")
            return bytes
        case .nChar, .nVarChar, .nText:
            let wireText = try nvarcharText(text, original: original)
            let bytes = TDSText.utf16Bytes(wireText)
            try check(bytes.count / 2, fits: wire, unit: "character")
            return bytes
        case .bigBinary, .bigVarBinary, .binary, .varBinary, .image:
            let bytes: [UInt8]
            if original.systemUDTName == "hierarchyid" {
                bytes = try TDSHierarchyID.bytes(text).get()
            } else {
                guard let hex = TDSHex.bytes(text) else {
                    throw SQLServerValueError("That isn’t binary in hex: write 0x and then two hex digits a byte, like 0x0A1B.")
                }
                bytes = hex
            }
            try check(bytes.count, fits: wire, unit: "byte")
            return bytes
        case .xml: return TDSText.utf16Bytes(text)
        case .json: return Array(text.utf8)
        case .vector: return try TDSVector.bytes(text, dimensions: TDSVector.dimensions(length: wire.length ?? 8, elementType: wire.scale ?? 0),
                                                 elementType: wire.scale ?? 0)
        case .udt:
            throw SQLServerValueError("PuggleDB sends \(original.sqlTypeName) values as text for the server to read; send this one as nvarchar.")
        case .sqlVariant, .null, .tvp:
            throw SQLServerValueError("PuggleDB can’t send a value as \(wire.sqlTypeName).")
        }
    }

    /// The text an nvarchar parameter carries: spatial WKT keeps its type’s default SRID only, since the server reads
    /// WKT with that SRID; a hierarchyid path is checked first.
    private static func nvarcharText(_ text: String, original: TDSTypeInfo) throws -> String {
        switch original.systemUDTName {
        case "geometry", "geography":
            let isGeography = original.systemUDTName == "geography"
            let (srid, wkt) = TDSSpatial.parts(of: text, isGeography: isGeography)
            guard srid == TDSSpatial.defaultSRID(isGeography: isGeography) else {
                let name = isGeography ? "geography" : "geometry"
                throw SQLServerValueError("SQL Server reads \(name) text with SRID \(TDSSpatial.defaultSRID(isGeography: isGeography)), so this value would lose SRID \(srid); write \(name)::STGeomFromText(N'…', \(srid)) in a query instead.")
            }
            return wkt
        case "hierarchyid":
            _ = try TDSHierarchyID.bytes(text).get()
            return text.trimmingCharacters(in: .whitespaces)
        default:
            if original.type == .xml { return utf16Declared(text) }
            if original.type == .vector {
                let dimensions = TDSVector.dimensions(length: original.length ?? 8, elementType: original.scale ?? 0)
                _ = try TDSVector.bytes(text, dimensions: original.length == nil ? nil : dimensions, elementType: original.scale ?? 0)
            }
            return text
        }
    }

    /// XML whose declaration names another encoding (`encoding="utf-8"`) declares UTF-16 instead, since that’s how
    /// the text travels; SQL Server refuses to read it otherwise (“unable to switch the encoding”).
    static func utf16Declared(_ text: String) -> String {
        let start = text.firstIndex { !$0.isWhitespace && $0 != "\u{FEFF}" } ?? text.startIndex
        guard text[start...].hasPrefix("<?xml"), let end = text.range(of: "?>", range: start..<text.endIndex),
              let name = text.range(of: "encoding", range: start..<end.lowerBound) else { return text }
        var index = name.upperBound
        while index < end.lowerBound, text[index] == " " || text[index] == "=" || text[index] == "\t" { index = text.index(after: index) }
        guard index < end.lowerBound, text[index] == "\"" || text[index] == "'" else { return text }
        let quote = text[index]
        let valueStart = text.index(after: index)
        guard let valueEnd = text[valueStart..<end.lowerBound].firstIndex(of: quote) else { return text }
        return String(text[..<valueStart]) + "UTF-16" + String(text[valueEnd...])
    }

    /// Throws when a value is longer than its type holds.
    private static func check(_ count: Int, fits type: TDSTypeInfo, unit: String) throws {
        guard type.length != TDSTypeInfo.maxLength, let length = type.length else { return }
        let capacity = type.type == .nChar || type.type == .nVarChar ? length / 2 : length
        guard count > capacity else { return }
        throw SQLServerValueError("That’s \(count) \(unit)\(count == 1 ? "" : "s"), but \(type.sqlTypeName) holds \(capacity).")
    }
}
