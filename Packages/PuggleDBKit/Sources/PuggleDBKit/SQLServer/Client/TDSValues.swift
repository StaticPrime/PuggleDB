import Foundation

/// Where the client turns TDS values into canonical text and back, names result columns' types and finds collations'
/// code pages. The values layer (`SQLServerValueCodec`, `SQLServerCollation.codePage`) does this for PuggleDB; until
/// it’s part of the build, `TDSInterimCodec` stands in, and each function here is the one line that picks.
enum TDSValues {
    /// A value’s canonical text (nil for NULL), cut at `limit` characters for text or bytes for binary.
    static func text(of value: TDSValue, type: TDSTypeInfo, limit: Int?) throws -> (text: String?, isTruncated: Bool) {
        try TDSInterimCodec.text(of: value, type: type, limit: limit)
    }

    /// The bare bytes that send `text` as a value of `type` (without the length the wire puts before them).
    static func encode(_ text: String, as type: TDSTypeInfo) throws -> [UInt8] {
        try TDSInterimCodec.encode(text, as: type)
    }

    /// The type to send a value as when only its category is known.
    static func parameterType(for text: String?, category: RelationalValueCategory) -> TDSTypeInfo {
        TDSInterimCodec.parameterType(for: text, category: category)
    }

    /// A result column’s type for the shared layer: its T-SQL name, its category, and the TDS type as `nativeID`.
    static func columnType(for column: TDSColumn) -> RelationalColumnType {
        TDSInterimCodec.columnType(for: column.type)
    }
}

/// A value that isn’t one of its type, in a sentence ("“abc” isn’t a number.").
struct TDSValueError: LocalizedError, Hashable, Sendable {
    var message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

/// A small codec for the client’s own needs while the values layer isn’t built: every type to text and back, in
/// canonical text (exact decimals and money, ISO dates and times with the type’s fractional digits, uppercase GUIDs,
/// binary as `0x…`), with code pages by collation.
enum TDSInterimCodec {
    // MARK: Text

    static func text(of value: TDSValue, type: TDSTypeInfo, limit: Int?) throws -> (text: String?, isTruncated: Bool) {
        guard let data = value.bytes else { return (nil, false) }
        let bytes = [UInt8](data)
        if isBinary(type) {
            let shown = limit.map { min($0, bytes.count) } ?? bytes.count
            return ("0x" + hex(bytes.prefix(shown)), value.isTruncated || shown < bytes.count)
        }
        let text = try decode(bytes, type: type)
        guard let text else { return (nil, false) }
        if let limit, text.count > limit {
            return (String(text.prefix(limit)), true)
        }
        return (text, value.isTruncated)
    }

    private static func isBinary(_ type: TDSTypeInfo) -> Bool {
        switch type.type {
        case .bigBinary, .bigVarBinary, .binary, .varBinary, .image, .udt, .tvp: true
        default: false
        }
    }

    private static func decode(_ bytes: [UInt8], type: TDSTypeInfo) throws -> String? {
        switch type.type {
        case .null: return nil
        case .int1: return String(try byte(bytes))
        case .int2, .int4, .int8, .intN:
            switch bytes.count {
            case 1: return String(bytes[0])
            case 2: return String(Int16(bitPattern: UInt16(truncatingIfNeeded: little(bytes))))
            case 4: return String(Int32(bitPattern: UInt32(truncatingIfNeeded: little(bytes))))
            case 8: return String(Int64(bitPattern: little(bytes)))
            default: throw TDSValueError("An integer came as \(bytes.count) bytes.")
            }
        case .bit, .bitN: return try byte(bytes) == 0 ? "0" : "1"
        case .float4, .float8, .floatN:
            switch bytes.count {
            case 4: return floatText(Double(Float(bitPattern: UInt32(truncatingIfNeeded: little(bytes)))), digits: 7)
            case 8: return floatText(Double(bitPattern: little(bytes)), digits: 17)
            default: throw TDSValueError("A float came as \(bytes.count) bytes.")
            }
        case .money4, .money, .moneyN:
            let raw: Int64
            switch bytes.count {
            case 4: raw = Int64(Int32(bitPattern: UInt32(truncatingIfNeeded: little(bytes))))
            case 8:
                let high = Int64(Int32(bitPattern: UInt32(truncatingIfNeeded: little(Array(bytes[0..<4])))))
                raw = high << 32 | Int64(UInt32(truncatingIfNeeded: little(Array(bytes[4..<8]))))
            default: throw TDSValueError("Money came as \(bytes.count) bytes.")
            }
            return scaled(magnitude: raw.magnitude.description, negative: raw < 0, scale: 4)
        case .decimalN, .numericN, .decimal, .numeric:
            guard let sign = bytes.first else { throw TDSValueError("A decimal came empty.") }
            return scaled(magnitude: decimalDigits(Array(bytes.dropFirst())), negative: sign == 0, scale: type.scale ?? 0)
        case .datetime4, .datetime, .datetimeN:
            if bytes.count == 4 {
                let days = Int(bytes[0]) | Int(bytes[1]) << 8
                let minutes = Int(bytes[2]) | Int(bytes[3]) << 8
                return dateText(daysSince1970: days - 25_567) + String(format: " %02d:%02d:00", minutes / 60, minutes % 60)
            }
            guard bytes.count == 8 else { throw TDSValueError("A datetime came as \(bytes.count) bytes.") }
            let days = Int(Int32(bitPattern: UInt32(truncatingIfNeeded: little(Array(bytes[0..<4])))))
            let ticks = Int(UInt32(truncatingIfNeeded: little(Array(bytes[4..<8]))))
            let seconds = ticks / 300
            let milliseconds = (ticks % 300 * 10 + 1) / 3
            return dateText(daysSince1970: days - 25_567)
                + String(format: " %02d:%02d:%02d.%03d", seconds / 3_600, seconds / 60 % 60, seconds % 60, milliseconds)
        case .dateN:
            guard bytes.count == 3 else { throw TDSValueError("A date came as \(bytes.count) bytes.") }
            return dateText(daysSince1970: Int(little(bytes)) - 719_162)
        case .timeN:
            return timeText(little(bytes), scale: type.scale ?? 7)
        case .datetime2N:
            let scale = type.scale ?? 7
            let timeLength = TDSTypeNames.timeLength(scale: scale)
            guard bytes.count == timeLength + 3 else { throw TDSValueError("A datetime2 came as \(bytes.count) bytes.") }
            let time = little(Array(bytes[0..<timeLength]))
            let days = Int(little(Array(bytes[timeLength..<timeLength + 3])))
            return dateText(daysSince1970: days - 719_162) + " " + timeText(time, scale: scale)
        case .datetimeOffsetN:
            let scale = type.scale ?? 7
            let timeLength = TDSTypeNames.timeLength(scale: scale)
            guard bytes.count == timeLength + 5 else { throw TDSValueError("A datetimeoffset came as \(bytes.count) bytes.") }
            let unitsPerSecond = power10(scale)
            var units = Int64(little(Array(bytes[0..<timeLength])))
            var days = Int(little(Array(bytes[timeLength..<timeLength + 3])))
            let offset = Int(Int16(bitPattern: UInt16(truncatingIfNeeded: little(Array(bytes[timeLength + 3..<timeLength + 5])))))
            units += Int64(offset) * 60 * unitsPerSecond
            let unitsPerDay = 86_400 * unitsPerSecond
            if units < 0 {
                units += unitsPerDay
                days -= 1
            } else if units >= unitsPerDay {
                units -= unitsPerDay
                days += 1
            }
            let sign = offset < 0 ? "-" : "+"
            return dateText(daysSince1970: days - 719_162) + " " + timeText(UInt64(units), scale: scale)
                + String(format: " %@%02d:%02d", sign, abs(offset) / 60, abs(offset) % 60)
        case .guid:
            guard bytes.count == 16 else { throw TDSValueError("A uniqueidentifier came as \(bytes.count) bytes.") }
            let order = [3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15]
            let digits = hex(order.map { bytes[$0] })
            let parts = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { range -> String in
                let start = digits.index(digits.startIndex, offsetBy: range.lowerBound)
                return String(digits[start..<digits.index(start, offsetBy: range.count)])
            }
            return parts.joined(separator: "-")
        case .bigChar, .bigVarChar, .char, .varChar, .text:
            return decodeCodePage(bytes, collation: type.collation)
        case .nChar, .nVarChar, .nText, .xml:
            return TDSText.utf16(bytes)
        case .json:
            return String(decoding: bytes, as: UTF8.self)
        case .vector:
            return try vectorText(bytes)
        case .sqlVariant:
            return try variantText(bytes)
        case .bigBinary, .bigVarBinary, .binary, .varBinary, .image, .udt, .tvp:
            return "0x" + hex(bytes)
        }
    }

    private static func byte(_ bytes: [UInt8]) throws -> UInt8 {
        guard let first = bytes.first else { throw TDSValueError("A one-byte value came empty.") }
        return first
    }

    private static func little(_ bytes: [UInt8]) -> UInt64 {
        var value: UInt64 = 0
        for (index, byte) in bytes.prefix(8).enumerated() { value |= UInt64(byte) << UInt64(index * 8) }
        return value
    }

    static func hex(_ bytes: some Sequence<UInt8>) -> String {
        let digits = Array("0123456789ABCDEF".utf8)
        var text: [UInt8] = []
        for byte in bytes {
            text.append(digits[Int(byte >> 4)])
            text.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: text, as: UTF8.self)
    }

    private static func floatText(_ value: Double, digits: Int) -> String {
        if value.isNaN || value.isInfinite { return value.description }
        if digits == 7 { return Float(value).description }
        return value.description
    }

    private static func power10(_ exponent: Int) -> Int64 {
        var value: Int64 = 1
        for _ in 0..<max(exponent, 0) { value *= 10 }
        return value
    }

    /// A magnitude’s digits with the point `scale` digits from the right.
    private static func scaled(magnitude digits: String, negative: Bool, scale: Int) -> String {
        var digits = digits
        if digits.count <= scale { digits = String(repeating: "0", count: scale - digits.count + 1) + digits }
        let point = digits.index(digits.endIndex, offsetBy: -scale)
        let whole = digits[..<point]
        let fraction = digits[point...]
        let isZero = digits.allSatisfy { $0 == "0" }
        return (negative && !isZero ? "-" : "") + whole + (scale > 0 ? "." + fraction : "")
    }

    /// The decimal digits of a little-endian unsigned magnitude of any length.
    private static func decimalDigits(_ bytes: [UInt8]) -> String {
        var limbs: [UInt32] = stride(from: 0, to: bytes.count, by: 4).map { offset in
            var limb: UInt32 = 0
            for index in 0..<4 where offset + index < bytes.count { limb |= UInt32(bytes[offset + index]) << UInt32(index * 8) }
            return limb
        }
        var chunks: [UInt32] = []
        while limbs.contains(where: { $0 != 0 }) {
            var remainder: UInt64 = 0
            for index in stride(from: limbs.count - 1, through: 0, by: -1) {
                let current = remainder << 32 | UInt64(limbs[index])
                limbs[index] = UInt32(current / 1_000_000_000)
                remainder = current % 1_000_000_000
            }
            chunks.append(UInt32(remainder))
        }
        guard let last = chunks.last else { return "0" }
        return String(last) + chunks.dropLast().reversed().map { String(format: "%09u", $0) }.joined()
    }

    // MARK: Dates

    /// Year, month and day for days since 1970-01-01, proleptic Gregorian.
    static func civil(daysSince1970 days: Int) -> (year: Int, month: Int, day: Int) {
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let shifted = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * shifted + 2) / 5 + 1
        let month = shifted < 10 ? shifted + 3 : shifted - 9
        return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, day)
    }

    /// Days since 1970-01-01 for a proleptic Gregorian date.
    static func days(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    private static func dateText(daysSince1970 days: Int) -> String {
        let date = civil(daysSince1970: days)
        return String(format: "%04d-%02d-%02d", date.year, date.month, date.day)
    }

    private static func timeText(_ units: UInt64, scale: Int) -> String {
        let perSecond = UInt64(power10(scale))
        let seconds = units / perSecond
        var text = String(format: "%02d:%02d:%02d", Int(seconds / 3_600), Int(seconds / 60 % 60), Int(seconds % 60))
        if scale > 0 {
            let fraction = String(units % perSecond)
            text += "." + String(repeating: "0", count: scale - fraction.count) + fraction
        }
        return text
    }

    // MARK: Other types

    private static func vectorText(_ bytes: [UInt8]) throws -> String {
        guard bytes.count >= 8, bytes[0] == 0xA9 else { throw TDSValueError("A vector came in a layout PuggleDB doesn’t know.") }
        let count = Int(bytes[2]) | Int(bytes[3]) << 8
        let isHalf = bytes[4] == 0x01
        let size = isHalf ? 2 : 4
        guard bytes.count >= 8 + count * size else { throw TDSValueError("A vector came cut short.") }
        var values: [String] = []
        for index in 0..<count {
            let offset = 8 + index * size
            if isHalf {
                values.append(float(halfBits: UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8).description)
            } else {
                values.append(Float(bitPattern: UInt32(truncatingIfNeeded: little(Array(bytes[offset..<offset + 4])))).description)
            }
        }
        return "[" + values.joined(separator: ",") + "]"
    }

    private static func variantText(_ bytes: [UInt8]) throws -> String? {
        guard bytes.count >= 2, let base = TDSTypeID(rawValue: bytes[0]) else { throw TDSValueError("A sql_variant came without its type.") }
        let properties = Int(bytes[1])
        guard bytes.count >= 2 + properties else { throw TDSValueError("A sql_variant came cut short.") }
        let props = Array(bytes[2..<2 + properties])
        let value = Array(bytes[(2 + properties)...])
        var type = TDSTypeInfo(type: base, length: value.count)
        switch base {
        case .timeN, .datetime2N, .datetimeOffsetN: type.scale = props.first.map(Int.init)
        case .decimalN, .numericN:
            type.precision = props.first.map(Int.init)
            type.scale = props.count > 1 ? Int(props[1]) : 0
        case .bigVarChar, .bigChar, .nVarChar, .nChar:
            type.collation = props.count >= 5 ? SQLServerCollation(bytes: props[0..<5]) : nil
        default: break
        }
        if isBinary(type) { return "0x" + hex(value) }
        return try decode(value, type: type)
    }

    // MARK: Code pages

    /// The Windows code page a collation’s `varchar` values use: UTF-8 for `_UTF8` collations, by sort ID for SQL
    /// collations, by locale for Windows collations.
    static func codePage(of collation: SQLServerCollation?) -> Int {
        guard let collation, !collation.isRaw else { return 1_252 }
        if collation.isUTF8 { return 65_001 }
        if collation.sortID != 0 {
            switch collation.sortID {
            case 30...35: return 437
            case 40...45, 49, 55...61: return 850
            case 80...98: return 1_250
            case 104...108: return 1_251
            case 112...114, 120...122, 124: return 1_253
            case 128...130: return 1_254
            case 136...138: return 1_255
            case 144...146: return 1_256
            case 152...160: return 1_257
            case 192, 193, 200: return 932
            case 194, 195, 201: return 949
            case 196, 197, 202: return 950
            case 198, 199, 203: return 936
            case 204...206: return 874
            default: return 1_252
            }
        }
        switch collation.lcid & 0xFFFF {
        case 0x041E: return 874
        case 0x0411: return 932
        case 0x0804, 0x1004: return 936
        case 0x0412: return 949
        case 0x0404, 0x0C04, 0x1404: return 950
        case 0x0405, 0x040E, 0x0415, 0x0418, 0x041A, 0x041B, 0x041C, 0x0424, 0x0442, 0x081A, 0x101A, 0x141A, 0x181A: return 1_250
        case 0x0402, 0x0419, 0x0422, 0x0423, 0x0428, 0x042F, 0x043F, 0x0440, 0x0444, 0x0450, 0x046D, 0x0485, 0x082C, 0x0843, 0x0850, 0x0C1A,
             0x1C1A, 0x201A: return 1_251
        case 0x0408: return 1_253
        case 0x041F, 0x042C, 0x0443: return 1_254
        case 0x040D: return 1_255
        case 0x0401, 0x0420, 0x0429, 0x0480, 0x048C, 0x0801, 0x0C01, 0x1001, 0x1401, 0x1801, 0x1C01, 0x2001, 0x2401, 0x2801, 0x2C01, 0x3001,
             0x3401, 0x3801, 0x3C01, 0x4001: return 1_256
        case 0x0425, 0x0426, 0x0427, 0x0827: return 1_257
        case 0x042A: return 1_258
        default: return 1_252
        }
    }

    private static func encoding(forCodePage codePage: Int) -> String.Encoding? {
        if codePage == 65_001 { return .utf8 }
        if codePage == 1_252 { return .windowsCP1252 }
        let cf = CFStringConvertWindowsCodepageToEncoding(UInt32(codePage))
        guard cf != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }

    private static func decodeCodePage(_ bytes: [UInt8], collation: SQLServerCollation?) -> String {
        let codePage = codePage(of: collation)
        if codePage == 65_001 { return String(decoding: bytes, as: UTF8.self) }
        if bytes.allSatisfy({ $0 < 0x80 }) { return String(decoding: bytes, as: UTF8.self) }
        if let encoding = encoding(forCodePage: codePage), let text = String(data: Data(bytes), encoding: encoding) { return text }
        // A byte the code page doesn’t define: each byte alone, with U+FFFD for the ones that don’t decode.
        guard let encoding = encoding(forCodePage: codePage) else { return String(decoding: bytes, as: UTF8.self) }
        return bytes.map { byte in String(data: Data([byte]), encoding: encoding) ?? "\u{FFFD}" }.joined()
    }

    // MARK: Encoding

    static func encode(_ text: String, as type: TDSTypeInfo) throws -> [UInt8] {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        switch type.type {
        case .null: return []
        case .int1, .int2, .int4, .int8, .intN:
            let size = type.type.fixedLength ?? type.length ?? 8
            guard let value = Int64(trimmed) else { throw TDSValueError("“\(text)” isn’t a whole number.") }
            let range: ClosedRange<Int64> = switch size {
            case 1: 0...255
            case 2: Int64(Int16.min)...Int64(Int16.max)
            case 4: Int64(Int32.min)...Int64(Int32.max)
            default: Int64.min...Int64.max
            }
            guard range.contains(value) else { throw TDSValueError("\(value) doesn’t fit in a \(TDSTypeNames.declaration(for: type)).") }
            return (0..<size).map { UInt8(truncatingIfNeeded: UInt64(bitPattern: value) >> UInt64($0 * 8)) }
        case .bit, .bitN:
            switch trimmed.lowercased() {
            case "1", "true", "yes", "t", "y": return [1]
            case "0", "false", "no", "f", "n": return [0]
            default: throw TDSValueError("“\(text)” isn’t 1 or 0.")
            }
        case .float4, .float8, .floatN:
            guard let value = Double(trimmed), value.isFinite else { throw TDSValueError("“\(text)” isn’t a number.") }
            if (type.type.fixedLength ?? type.length) == 4 {
                let bits = Float(value).bitPattern
                return (0..<4).map { UInt8(truncatingIfNeeded: bits >> UInt32($0 * 8)) }
            }
            return (0..<8).map { UInt8(truncatingIfNeeded: value.bitPattern >> UInt64($0 * 8)) }
        case .money4, .money, .moneyN:
            let (negative, digits) = try scaledDigits(trimmed, scale: 4, original: text)
            guard let magnitude = Int64(digits) else { throw TDSValueError("\(text) is too large for money.") }
            let raw = negative ? -magnitude : magnitude
            if (type.type.fixedLength ?? type.length) == 4 {
                guard let small = Int32(exactly: raw) else { throw TDSValueError("\(text) is too large for smallmoney.") }
                return (0..<4).map { UInt8(truncatingIfNeeded: UInt32(bitPattern: small) >> UInt32($0 * 8)) }
            }
            let bits = UInt64(bitPattern: raw)
            let high = UInt32(truncatingIfNeeded: bits >> 32), low = UInt32(truncatingIfNeeded: bits)
            return (0..<4).map { UInt8(truncatingIfNeeded: high >> UInt32($0 * 8)) } + (0..<4).map { UInt8(truncatingIfNeeded: low >> UInt32($0 * 8)) }
        case .decimalN, .numericN, .decimal, .numeric:
            let precision = type.precision ?? 38
            let scale = type.scale ?? 0
            let (negative, digits) = try scaledDigits(trimmed, scale: scale, original: text)
            let significant = digits.drop { $0 == "0" }
            guard significant.count <= precision else {
                throw TDSValueError("\(text) has more digits than \(TDSTypeNames.declaration(for: type)) holds.")
            }
            let length = TDSTypeNames.decimalLength(precision: precision)
            return [negative && !significant.isEmpty ? 0 : 1] + magnitudeBytes(String(significant), count: length - 1)
        case .datetime4, .datetime, .datetimeN:
            let parsed = try parseDateTime(trimmed, original: text, allowsOffset: false)
            let days = parsed.days + 25_567
            if (type.type.fixedLength ?? type.length) == 4 {
                var minutes = Int((parsed.nanoseconds + 29_999_000_000) / 60_000_000_000)
                var day = days
                if minutes >= 1_440 {
                    minutes -= 1_440
                    day += 1
                }
                guard (0...65_535).contains(day) else { throw TDSValueError("\(text) is outside smalldatetime’s range (1900-01-01 to 2079-06-06).") }
                return [UInt8(day & 0xFF), UInt8(day >> 8), UInt8(minutes & 0xFF), UInt8(minutes >> 8)]
            }
            var ticks = Int((parsed.nanoseconds * 3 + 5_000_000) / 10_000_000)
            var day = days
            if ticks >= 25_920_000 {
                ticks -= 25_920_000
                day += 1
            }
            guard day >= -53_690, day <= 2_958_463 else { throw TDSValueError("\(text) is outside datetime’s range (1753-01-01 to 9999-12-31).") }
            let dayBits = UInt32(bitPattern: Int32(day))
            return (0..<4).map { UInt8(truncatingIfNeeded: dayBits >> UInt32($0 * 8)) } + (0..<4).map { UInt8(truncatingIfNeeded: UInt32(ticks) >> UInt32($0 * 8)) }
        case .dateN:
            let parsed = try parseDateTime(trimmed, original: text, allowsOffset: false)
            return dayBytes(parsed.days)
        case .timeN:
            let parsed = try parseTime(trimmed, original: text)
            return timeBytes(parsed, scale: type.scale ?? 7).bytes
        case .datetime2N:
            let parsed = try parseDateTime(trimmed, original: text, allowsOffset: false)
            let (time, carry) = timeBytes(parsed.nanoseconds, scale: type.scale ?? 7)
            return time + dayBytes(parsed.days + carry)
        case .datetimeOffsetN:
            let parsed = try parseDateTime(trimmed, original: text, allowsOffset: true)
            var nanoseconds = parsed.nanoseconds - Int64(parsed.offsetMinutes) * 60_000_000_000
            var days = parsed.days
            let perDay: Int64 = 86_400_000_000_000
            if nanoseconds < 0 {
                nanoseconds += perDay
                days -= 1
            } else if nanoseconds >= perDay {
                nanoseconds -= perDay
                days += 1
            }
            let (time, carry) = timeBytes(nanoseconds, scale: type.scale ?? 7)
            let offset = UInt16(bitPattern: Int16(parsed.offsetMinutes))
            return time + dayBytes(days + carry) + [UInt8(offset & 0xFF), UInt8(offset >> 8)]
        case .guid:
            let digits = trimmed.filter { $0.isHexDigit }
            guard digits.count == 32, let bytes = hexBytes(String(digits)) else { throw TDSValueError("“\(text)” isn’t a uniqueidentifier.") }
            return [3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15].map { bytes[$0] }
        case .bigChar, .bigVarChar, .char, .varChar, .text:
            let codePage = codePage(of: type.collation)
            guard let encoding = encoding(forCodePage: codePage), let data = text.data(using: encoding, allowLossyConversion: false) else {
                throw TDSValueError("“\(text.prefix(40))” has characters the column’s code page (\(codePage)) can’t hold.")
            }
            return [UInt8](data)
        case .nChar, .nVarChar, .nText, .xml:
            return TDSText.utf16Bytes(text)
        case .json:
            return Array(text.utf8)
        case .bigBinary, .bigVarBinary, .binary, .varBinary, .image, .udt:
            var digits = trimmed
            if digits.hasPrefix("0x") || digits.hasPrefix("0X") { digits.removeFirst(2) }
            guard digits.count % 2 == 0, let bytes = hexBytes(digits) else { throw TDSValueError("“\(text.prefix(40))” isn’t binary written as 0x… hex.") }
            return bytes
        case .vector:
            guard let numbers = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [NSNumber] else {
                throw TDSValueError("“\(text.prefix(40))” isn’t a vector written as a JSON array of numbers.")
            }
            let isHalf = type.scale == 1
            var bytes: [UInt8] = [0xA9, 0x01, UInt8(numbers.count & 0xFF), UInt8(numbers.count >> 8), isHalf ? 1 : 0, 0, 0, 0]
            for number in numbers {
                if isHalf {
                    let bits = halfBits(Float(truncating: number))
                    bytes += [UInt8(bits & 0xFF), UInt8(bits >> 8)]
                } else {
                    let bits = Float(truncating: number).bitPattern
                    bytes += (0..<4).map { UInt8(truncatingIfNeeded: bits >> UInt32($0 * 8)) }
                }
            }
            return bytes
        case .sqlVariant, .tvp:
            throw TDSValueError("PuggleDB sends values as their own types, not as \(TDSTypeNames.declaration(for: type)).")
        }
    }

    private static func hexBytes(_ digits: String) -> [UInt8]? {
        let characters = Array(digits.utf8)
        guard characters.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(characters.count / 2)
        for index in stride(from: 0, to: characters.count, by: 2) {
            guard let high = hexValue(characters[index]), let low = hexValue(characters[index + 1]) else { return nil }
            bytes.append(high << 4 | low)
        }
        return bytes
    }

    private static func hexValue(_ character: UInt8) -> UInt8? {
        switch character {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): character - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): character - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): character - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    /// A decimal’s digits multiplied by 10^scale (rounded half away from zero), and its sign.
    private static func scaledDigits(_ text: String, scale: Int, original: String) throws -> (negative: Bool, digits: String) {
        var body = Substring(text)
        var negative = false
        if body.first == "-" || body.first == "+" {
            negative = body.first == "-"
            body = body.dropFirst()
        }
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), parts.allSatisfy({ $0.allSatisfy(\.isASCIIDigit) }), parts.contains(where: { !$0.isEmpty }) else {
            throw TDSValueError("“\(original)” isn’t a number.")
        }
        let whole = String(parts[0])
        var fraction = parts.count > 1 ? String(parts[1]) : ""
        var roundUp = false
        if fraction.count > scale {
            let dropped = fraction[fraction.index(fraction.startIndex, offsetBy: scale)...]
            roundUp = (dropped.first ?? "0") >= "5"
            fraction = String(fraction.prefix(scale))
        } else {
            fraction += String(repeating: "0", count: scale - fraction.count)
        }
        var digits = Array((whole.isEmpty ? "0" : whole) + fraction)
        if roundUp {
            var index = digits.count - 1
            while index >= 0 {
                if digits[index] == "9" {
                    digits[index] = "0"
                    index -= 1
                } else {
                    digits[index] = Character(String((digits[index].wholeNumberValue ?? 0) + 1))
                    break
                }
            }
            if index < 0 { digits.insert("1", at: 0) }
        }
        let text = String(digits.drop { $0 == "0" })
        return (negative, text.isEmpty ? "0" : text)
    }

    /// A decimal digit string as a little-endian magnitude of `count` bytes.
    private static func magnitudeBytes(_ digits: String, count: Int) -> [UInt8] {
        var limbs = [UInt32](repeating: 0, count: (count + 3) / 4)
        for digit in digits.utf8 {
            var carry = UInt64(digit - UInt8(ascii: "0"))
            for index in limbs.indices {
                let product = UInt64(limbs[index]) * 10 + carry
                limbs[index] = UInt32(truncatingIfNeeded: product)
                carry = product >> 32
            }
        }
        var bytes: [UInt8] = []
        for limb in limbs { bytes += (0..<4).map { UInt8(truncatingIfNeeded: limb >> UInt32($0 * 8)) } }
        return Array(bytes.prefix(count))
    }

    private struct ParsedDateTime {
        /// Days since 1970-01-01.
        var days: Int
        var nanoseconds: Int64
        var offsetMinutes: Int
    }

    private static func parseDateTime(_ text: String, original: String, allowsOffset: Bool) throws -> ParsedDateTime {
        let failure = TDSValueError("“\(original)” isn’t a date and time PuggleDB reads (write it as 2024-05-08 12:35:29).")
        var rest = Substring(text)
        var offsetMinutes = 0
        if allowsOffset {
            if rest.hasSuffix("Z") {
                rest = rest.dropLast()
            } else if let sign = rest.lastIndex(where: { $0 == "+" || $0 == "-" }), rest.distance(from: rest.startIndex, to: sign) > 10 {
                let offset = rest[rest.index(after: sign)...].trimmingCharacters(in: .whitespaces)
                let pieces = offset.split(separator: ":")
                guard pieces.count == 2, let hours = Int(pieces[0]), let minutes = Int(pieces[1]), hours <= 14, minutes < 60 else { throw failure }
                offsetMinutes = (hours * 60 + minutes) * (rest[sign] == "-" ? -1 : 1)
                rest = rest[..<sign]
            }
        }
        rest = Substring(rest.trimmingCharacters(in: .whitespaces))
        let datePart = rest.prefix(10)
        let pieces = datePart.split(separator: "-")
        guard pieces.count == 3, let year = Int(pieces[0]), let month = Int(pieces[1]), let day = Int(pieces[2]), (1...9_999).contains(year),
              (1...12).contains(month), (1...31).contains(day) else { throw failure }
        var nanoseconds: Int64 = 0
        let timePart = rest.dropFirst(10)
        if !timePart.isEmpty {
            guard timePart.first == " " || timePart.first == "T" else { throw failure }
            nanoseconds = try parseTime(String(timePart.dropFirst()), original: original)
        }
        return ParsedDateTime(days: days(year: year, month: month, day: day), nanoseconds: nanoseconds, offsetMinutes: offsetMinutes)
    }

    /// Nanoseconds since midnight for "HH:MM[:SS[.fffffff]]".
    private static func parseTime(_ text: String, original: String) throws -> Int64 {
        let failure = TDSValueError("“\(original)” isn’t a time PuggleDB reads (write it as 12:35:29.1234567).")
        let pieces = text.trimmingCharacters(in: .whitespaces).split(separator: ":")
        guard (2...3).contains(pieces.count), let hours = Int(pieces[0]), let minutes = Int(pieces[1]), hours < 24, minutes < 60 else { throw failure }
        var seconds = 0
        var fraction: Int64 = 0
        if pieces.count == 3 {
            let secondParts = pieces[2].split(separator: ".", omittingEmptySubsequences: false)
            guard let whole = Int(secondParts[0]), whole < 60 else { throw failure }
            seconds = whole
            if secondParts.count > 1 {
                let digits = String(secondParts[1].prefix(9))
                guard !digits.isEmpty, digits.allSatisfy(\.isASCIIDigit), let value = Int64(digits) else { throw failure }
                fraction = value * power10(9 - digits.count)
            }
        }
        return Int64(hours * 3_600 + minutes * 60 + seconds) * 1_000_000_000 + fraction
    }

    private static func dayBytes(_ daysSince1970: Int) -> [UInt8] {
        let days = daysSince1970 + 719_162
        return [UInt8(days & 0xFF), UInt8(days >> 8 & 0xFF), UInt8(days >> 16 & 0xFF)]
    }

    /// A time of day in units of 10^-scale seconds (rounded), as many bytes as the scale takes; `carry` is 1 when it
    /// rounded up to midnight.
    private static func timeBytes(_ nanoseconds: Int64, scale: Int) -> (bytes: [UInt8], carry: Int) {
        let unit = power10(9 - scale)
        var units = (nanoseconds + unit / 2) / unit
        var carry = 0
        if units >= 86_400 * power10(scale) {
            units -= 86_400 * power10(scale)
            carry = 1
        }
        let length = TDSTypeNames.timeLength(scale: scale)
        return ((0..<length).map { UInt8(truncatingIfNeeded: UInt64(units) >> UInt64($0 * 8)) }, carry)
    }

    // MARK: Types

    static func parameterType(for text: String?, category: RelationalValueCategory) -> TDSTypeInfo {
        let collation = SQLServerCollation(lcid: 0x0409, flags: 0x0D, version: 0, sortID: 52)
        func nvarchar() -> TDSTypeInfo {
            (text?.utf16.count ?? 0) > 4_000 ? TDSTypeInfo(type: .nVarChar, length: TDSTypeInfo.maxLength, collation: collation, isPLP: true)
                : TDSTypeInfo(type: .nVarChar, length: 8_000, collation: collation)
        }
        switch category {
        case .boolean: return TDSTypeInfo(type: .bitN, length: 1)
        case .integer: return TDSTypeInfo(type: .intN, length: 8)
        case .decimal:
            let scale = min(text.flatMap { $0.split(separator: ".").dropFirst().first?.count } ?? 0, 38)
            return TDSTypeInfo(type: .decimalN, length: 17, precision: 38, scale: scale)
        case .floatingPoint: return TDSTypeInfo(type: .floatN, length: 8)
        case .money: return TDSTypeInfo(type: .moneyN, length: 8)
        case .binary:
            let count = max(((text?.count ?? 2) - 2) / 2, 0)
            return count > 8_000 ? TDSTypeInfo(type: .bigVarBinary, length: TDSTypeInfo.maxLength, isPLP: true)
                : TDSTypeInfo(type: .bigVarBinary, length: 8_000)
        case .uuid: return TDSTypeInfo(type: .guid, length: 16)
        case .date: return TDSTypeInfo(type: .dateN, length: 3)
        case .time: return TDSTypeInfo(type: .timeN, scale: 7)
        case .timestamp: return TDSTypeInfo(type: .datetime2N, scale: 7)
        case .timestampWithTimeZone: return TDSTypeInfo(type: .datetimeOffsetN, scale: 7)
        case .xml: return TDSTypeInfo(type: .xml, isPLP: true)
        case .json, .text, .interval, .network, .bitString, .geometric, .spatial, .textSearch, .range, .array, .enumeration, .composite,
             .hierarchy, .vector, .other:
            return nvarchar()
        }
    }

    static func columnType(for type: TDSTypeInfo) -> RelationalColumnType {
        let name = type.isRowVersion ? "timestamp" : TDSTypeNames.declaration(for: type)
        let category: RelationalValueCategory = switch type.type {
        case .int1, .int2, .int4, .int8, .intN: .integer
        case .bit, .bitN: .boolean
        case .float4, .float8, .floatN: .floatingPoint
        case .money4, .money, .moneyN: .money
        case .decimalN, .numericN, .decimal, .numeric: .decimal
        case .bigChar, .bigVarChar, .char, .varChar, .nChar, .nVarChar, .text, .nText: .text
        case .bigBinary, .bigVarBinary, .binary, .varBinary, .image: .binary
        case .xml: .xml
        case .json: .json
        case .guid: .uuid
        case .dateN: .date
        case .timeN: .time
        case .datetime4, .datetime, .datetimeN, .datetime2N: .timestamp
        case .datetimeOffsetN: .timestampWithTimeZone
        case .vector: .vector
        case .udt:
            switch type.udt?.typeName.lowercased() {
            case "geography", "geometry": .spatial
            case "hierarchyid": .hierarchy
            default: .other
            }
        case .sqlVariant, .null, .tvp: .other
        }
        return RelationalColumnType(name: name, category: category, nativeID: type.nativeID)
    }
}

extension TDSInterimCodec {
    /// A half-precision float’s value, from its 16 bits (Swift’s `Float16` isn’t on every Mac).
    static func float(halfBits bits: UInt16) -> Float {
        let sign: UInt32 = UInt32(bits >> 15) << 31
        let exponent = Int(bits >> 10 & 0x1F)
        let mantissa = UInt32(bits & 0x3FF)
        if exponent == 0 {
            let value = Float(mantissa) / 1_024 * Float(pow(2.0, -14.0))
            return sign != 0 ? -value : value
        }
        if exponent == 31 { return Float(bitPattern: sign | 0x7F80_0000 | mantissa << 13) }
        return Float(bitPattern: sign | UInt32(exponent - 15 + 127) << 23 | mantissa << 13)
    }

    /// The nearest half-precision float’s 16 bits (rounding toward zero).
    static func halfBits(_ value: Float) -> UInt16 {
        let bits = value.bitPattern
        let sign = UInt16(bits >> 16 & 0x8000)
        let exponent = Int(bits >> 23 & 0xFF) - 127 + 15
        let mantissa = bits & 0x7F_FFFF
        if exponent <= 0 { return sign }
        if exponent >= 31 { return sign | 0x7C00 }
        return sign | UInt16(exponent) << 10 | UInt16(mantissa >> 13)
    }
}
