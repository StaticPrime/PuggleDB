import CoreFoundation
import Foundation

// MARK: Collations to code pages

/// Which Windows code page a collation’s `varchar` values use, by SQL Server’s own tables: a `…_UTF8` collation is
/// UTF-8 (65001), a SQL collation (`SQL_…`) goes by its sort ID, and a Windows collation by its locale ID.
enum TDSCodePages {
    /// UTF-8, for `…_UTF8` collations.
    static let utf8 = 65001

    /// The collation’s code page; 0 for a collation that only `nchar` and `nvarchar` can use (Hindi, Bengali…), as
    /// SQL Server reports it; nil for the raw collation, an unknown sort ID or no locale.
    static func codePage(of collation: SQLServerCollation) -> Int? {
        if collation.isUTF8 { return utf8 }
        if collation.sortID != 0 { return codePage(sortID: collation.sortID) }
        let language = UInt16(collation.lcid & 0xFFFF)
        guard language != 0 else { return nil }
        return localeCodePages[language] ?? 1252
    }

    /// A SQL collation’s code page by its sort ID (52 is `SQL_Latin1_General_CP1_CI_AS`, 1252); nil for an ID SQL
    /// Server doesn’t use.
    static func codePage(sortID: UInt8) -> Int? {
        switch sortID {
        case 30...35: 437
        case 40...45, 49, 55...61: 850
        case 50...54, 71...75, 183...186, 210...217: 1252
        case 80...98: 1250
        case 104...108: 1251
        case 112...114, 120...122, 124: 1253
        case 128...130: 1254
        case 136...138: 1255
        case 144...146: 1256
        case 152...160: 1257
        case 192, 193, 200: 932
        case 194, 195, 201: 949
        case 196, 197, 202: 950
        case 198, 199, 203: 936
        case 204...206: 874
        default: nil
        }
    }

    /// The Windows locales (the low 16 bits of an LCID) whose code page isn’t 1252, Western European, which every other
    /// locale SQL Server knows uses. Chinese, Serbian, Azeri, Uzbek and Bosnian differ within one language, so the whole
    /// 16 bits count.
    static let localeCodePages: [UInt16: Int] = {
        let groups: [(Int, [UInt16])] = [
            (874, [0x041E]),
            (932, [0x0411]),
            (936, [0x0804, 0x1004]),
            (949, [0x0412]),
            (950, [0x0404, 0x0C04, 0x1404]),
            (1250, [0x0405, 0x040E, 0x0415, 0x0418, 0x041A, 0x041B, 0x041C, 0x0424, 0x0442, 0x081A, 0x101A, 0x141A, 0x181A]),
            (1251, [0x0402, 0x0419, 0x0422, 0x0423, 0x0428, 0x042F, 0x043F, 0x0440, 0x0444, 0x0450, 0x046D, 0x0485, 0x082C, 0x0843, 0x0850, 0x0C1A,
                    0x1C1A, 0x201A]),
            (1253, [0x0408]),
            (1254, [0x041F, 0x042C, 0x0443]),
            (1255, [0x040D]),
            (1256, [0x0401, 0x0420, 0x0429, 0x0480, 0x048C, 0x0801, 0x0C01, 0x1001, 0x1401, 0x1801, 0x1C01, 0x2001, 0x2401, 0x2801, 0x2C01, 0x3001,
                    0x3401, 0x3801, 0x3C01, 0x4001]),
            (1257, [0x0425, 0x0426, 0x0427, 0x0827]),
            (1258, [0x042A]),
            // Locales with no code page of their own: only nchar and nvarchar can use their collations.
            (0, [0x0439, 0x043A, 0x0445, 0x0446, 0x0447, 0x0448, 0x0449, 0x044A, 0x044B, 0x044C, 0x044D, 0x044E, 0x044F, 0x0451, 0x0453, 0x0454,
                 0x0457, 0x045A, 0x045B, 0x0461, 0x0463, 0x0465, 0x0481, 0x0845]),
        ]
        var table: [UInt16: Int] = [:]
        for (codePage, locales) in groups {
            for locale in locales { table[locale] = codePage }
        }
        return table
    }()

    /// The decoder and encoder for a code page `varchar` values can use; nil for one SQL Server doesn’t use.
    static func page(_ number: Int) -> TDSCodePage? {
        switch number {
        case 437: cp437
        case 850: cp850
        case 874: cp874
        case 932: cp932
        case 936: cp936
        case 949: cp949
        case 950: cp950
        case 1250: cp1250
        case 1251: cp1251
        case 1252: cp1252
        case 1253: cp1253
        case 1254: cp1254
        case 1255: cp1255
        case 1256: cp1256
        case 1257: cp1257
        case 1258: cp1258
        default: nil
        }
    }

    // Each page’s tables are built the first time it’s used.
    private static let cp437 = TDSCodePage(number: 437)
    private static let cp850 = TDSCodePage(number: 850)
    private static let cp874 = TDSCodePage(number: 874)
    private static let cp932 = TDSCodePage(number: 932)
    private static let cp936 = TDSCodePage(number: 936)
    private static let cp949 = TDSCodePage(number: 949)
    private static let cp950 = TDSCodePage(number: 950)
    private static let cp1250 = TDSCodePage(number: 1250)
    private static let cp1251 = TDSCodePage(number: 1251)
    private static let cp1252 = TDSCodePage(number: 1252)
    private static let cp1253 = TDSCodePage(number: 1253)
    private static let cp1254 = TDSCodePage(number: 1254)
    private static let cp1255 = TDSCodePage(number: 1255)
    private static let cp1256 = TDSCodePage(number: 1256)
    private static let cp1257 = TDSCodePage(number: 1257)
    private static let cp1258 = TDSCodePage(number: 1258)

    // MARK: Text in a collation

    /// `varchar` bytes as text in the collation’s code page, cut at `limit` characters. Bytes the code page doesn’t
    /// define read as U+FFFD (the C1 bytes 0x80–0x9F a single-byte page leaves out read as U+0080–U+009F, as SQL
    /// Server reads them), and a character cut in two at the end of a value that was cut short is left out. The raw
    /// collation, and one only `nvarchar` can use, read as UTF-8 when the bytes are UTF-8, else as code page 1252.
    static func text(of bytes: UnsafeRawBufferPointer, collation: SQLServerCollation?, limit: Int?, endsMidCharacter: Bool) -> (text: String, isTruncated: Bool) {
        let number = collation.flatMap { codePage(of: $0) }
        if number == utf8 { return TDSText.utf8(bytes, limit: limit, endsMidCharacter: endsMidCharacter) }
        if TDSText.isASCII(bytes) { return TDSText.ascii(bytes, limit: limit) }
        if let number, let page = page(number) { return page.decode(bytes, limit: limit, endsMidCharacter: endsMidCharacter) }
        if TDSText.isValidUTF8(bytes) { return TDSText.utf8(bytes, limit: limit, endsMidCharacter: endsMidCharacter) }
        return cp1252.decode(bytes, limit: limit, endsMidCharacter: endsMidCharacter)
    }

    /// Text as `varchar` bytes in the collation’s code page (UTF-8 for a `…_UTF8` collation; 1252 without a collation).
    /// A character the page lacks is written decomposed when its parts are there (Vietnamese in 1258); otherwise it
    /// throws a sentence naming the character.
    static func bytes(of text: String, collation: SQLServerCollation?) throws -> [UInt8] {
        let number = collation.flatMap { codePage(of: $0) } ?? 1252
        if number == utf8 || text.utf8.allSatisfy({ $0 < 0x80 }) { return Array(text.utf8) }
        guard let page = page(number) else {
            throw SQLServerValueError("This collation has no code page for varchar text, so PuggleDB can’t write it; use nvarchar instead.")
        }
        return try page.encode(text)
    }
}

// MARK: A code page

/// One Windows code page’s tables, made from the system’s converters the first time the page is used: each byte’s
/// character, and for the double-byte pages (932, 936, 949, 950) each lead and trail byte pair’s. Decoding never fails,
/// and encoding refuses a character the page lacks rather than writing “?”.
final class TDSCodePage: Sendable {
    let number: Int
    /// Each byte’s character; for a double-byte page’s lead bytes, 0.
    private let singles: [UInt16]
    /// The bytes that start a two-byte character; empty for a single-byte page.
    private let leads: [Bool]
    /// The bytes that may follow a lead byte.
    private let trails: [Bool]
    /// Each pair’s character at `(lead − 0x80) × 256 + trail`; 0 when the pair isn’t defined, 0xFFFF when `extras` has it.
    private let pairs: [UInt16]
    /// Pairs whose character takes more than one UTF-16 unit.
    private let extras: [UInt16: String]
    /// The bytes for each character the page has (one byte below 0x100, else lead × 256 + trail).
    private let encodings: [UInt32: UInt16]

    /// The undefined-byte marker.
    private static let replacement: UInt16 = 0xFFFD

    /// The page’s tables, built from the system’s converters and SQL Server’s own mappings.
    init(number: Int) {
        self.number = number
        let encoding = CFStringConvertWindowsCodepageToEncoding(UInt32(number))
        let doubleByte = [932, 936, 949, 950].contains(number)

        var leads = [Bool](repeating: false, count: 256)
        var trails = [Bool](repeating: false, count: 256)
        if doubleByte {
            for byte in 0x81...0xFE where number != 932 || byte <= 0x9F || (0xE0...0xFC).contains(byte) { leads[byte] = true }
            let trailRanges: [ClosedRange<Int>] = switch number {
            case 932: [0x40...0x7E, 0x80...0xFC]
            case 936: [0x40...0x7E, 0x80...0xFE]
            case 949: [0x41...0x5A, 0x61...0x7A, 0x81...0xFE]
            default: [0x40...0x7E, 0xA1...0xFE]
            }
            for range in trailRanges { for byte in range { trails[byte] = true } }
        }

        var singles = [UInt16](repeating: Self.replacement, count: 256)
        var encodings: [UInt32: UInt16] = [:]
        for byte in 0..<256 {
            if byte < 0x80 {
                singles[byte] = UInt16(byte)
                continue
            }
            if leads[byte] {
                singles[byte] = 0
                continue
            }
            if let unit = Self.singleByteOverrides[number]?[UInt8(byte)] {
                singles[byte] = unit
            } else if let units = Self.decode([UInt8(byte)], encoding: encoding), units.count == 1, units[0] != Self.replacement {
                singles[byte] = units[0]
            } else if !doubleByte, byte <= 0x9F {
                // The C1 bytes a page leaves out read as the C1 controls, as SQL Server reads cp1252’s.
                singles[byte] = UInt16(byte)
            }
        }
        for byte in (0x80..<256).reversed() where singles[byte] != 0 && singles[byte] != Self.replacement {
            encodings[UInt32(singles[byte])] = UInt16(byte)
        }

        var pairs: [UInt16] = []
        var extras: [UInt16: String] = [:]
        if doubleByte {
            pairs = [UInt16](repeating: 0, count: 128 * 256)
            for lead in 0x81...0xFE where leads[lead] {
                for trail in 0x40...0xFE where trails[trail] {
                    guard let decoded = Self.decode([UInt8(lead), UInt8(trail)], encoding: encoding), !decoded.isEmpty,
                          !decoded.contains(Self.replacement) else { continue }
                    let index = (lead - 0x80) * 256 + trail
                    // The system adds private-use hints (U+F860–U+F87F) to a few characters; SQL Server doesn’t.
                    let units = decoded.count > 1 ? decoded.filter { !(0xF860...0xF87F).contains($0) } : decoded
                    if units.count == 1, units[0] != 0xFFFF {
                        pairs[index] = units[0]
                    } else {
                        pairs[index] = 0xFFFF
                        extras[UInt16(lead << 8 | trail)] = String(decoding: units, as: UTF16.self)
                    }
                }
            }
            for (lead, first, last, start) in Self.pairOverrides[number] ?? [] {
                var unit = start
                for trail in first...last where trails[trail] {
                    let index = (lead - 0x80) * 256 + trail
                    pairs[index] = unit
                    extras[UInt16(lead << 8 | trail)] = nil
                    if start != 0 { unit += 1 }
                }
            }
            // The first pair for a character wins, but SQL Server never writes cp932’s NEC-selected IBM rows (0xED, 0xEE)
            // when the character is elsewhere too, so those rows go first and are overwritten.
            let avoided: Set<Int> = number == 932 ? [0xED, 0xEE] : []
            for preferred in [false, true] {
                for lead in (0x81...0xFE).reversed() where leads[lead] && avoided.contains(lead) != preferred {
                    for trail in (0x40...0xFE).reversed() where trails[trail] {
                        let unit = pairs[(lead - 0x80) * 256 + trail]
                        if unit != 0, unit != 0xFFFF { encodings[UInt32(unit)] = UInt16(lead << 8 | trail) }
                    }
                }
            }
        }
        self.singles = singles
        self.leads = doubleByte ? leads : []
        self.trails = trails
        self.pairs = pairs
        self.extras = extras
        self.encodings = encodings
    }

    /// Single bytes SQL Server reads differently from the system’s converters (its tables are Windows’ own, with a
    /// private-use character for each byte a page leaves out), read from SQL Server 2022 byte by byte.
    private static let singleByteOverrides: [Int: [UInt8: UInt16]] = [
        874: [0xDB: 0xF8C1, 0xDC: 0xF8C2, 0xDD: 0xF8C3, 0xDE: 0xF8C4, 0xFC: 0xF8C5, 0xFD: 0xF8C6, 0xFE: 0xF8C7, 0xFF: 0xF8C8],
        932: [0x80: 0x0080, 0xA0: 0xF8F0, 0xFD: 0xF8F1, 0xFE: 0xF8F2, 0xFF: 0xF8F3],
        936: [0x80: 0x20AC, 0xFF: 0xF8F5],
        949: [0x80: 0x0080, 0xFF: 0xF8F7],
        950: [0x80: 0x0080, 0xFF: 0xF8F8],
        1253: [0xAA: 0xF8F9, 0xD2: 0xF8FA, 0xFF: 0xF8FB],
        1255: [0xCA: 0x05BA, 0xD9: 0xF88D, 0xDA: 0xF88E, 0xDB: 0xF88F, 0xDC: 0xF890, 0xDD: 0xF891, 0xDE: 0xF892, 0xDF: 0xF893, 0xFB: 0xF894,
               0xFC: 0xF895, 0xFF: 0xF896],
        1256: [0x8A: 0x0679, 0x8F: 0x0688, 0x98: 0x06A9, 0x9A: 0x0691, 0x9F: 0x06BA, 0xAA: 0x06BE, 0xC0: 0x06C1, 0xFF: 0x06D2],
        1257: [0xA1: 0xF8FC, 0xA5: 0xF8FD],
    ]

    /// Runs of two-byte characters SQL Server reads differently from the system’s converters, read from SQL Server 2022
    /// pair by pair: (lead byte, first trail, last trail, first character), the characters counting up over the page’s
    /// trail bytes from the first; a first character of 0 means the pairs aren’t defined. They’re the user-defined
    /// areas, which Windows maps to private-use characters, a few characters Windows maps its own way, and cp932 rows
    /// only the system’s converter fills.
    private static let pairOverrides: [Int: [(Int, Int, Int, UInt16)]] = [
        932: [(0x85, 0x40, 0x53, 0), (0x85, 0x5E, 0x71, 0), (0x85, 0x7C, 0x85, 0), (0x85, 0x92, 0x9A, 0), (0x85, 0x9F, 0xAA, 0), (0x85, 0xB3, 0xBE, 0),
              (0x85, 0xDB, 0xF4, 0), (0x86, 0x40, 0x44, 0), (0x86, 0x46, 0x4A, 0), (0x86, 0x4C, 0x5C, 0), (0x86, 0x9B, 0x9D, 0), (0x86, 0x9F, 0xA6, 0),
              (0x86, 0xB3, 0xB5, 0), (0x86, 0xC7, 0xCD, 0), (0x86, 0xCF, 0xD2, 0), (0x87, 0x9E, 0xB5, 0), (0x87, 0xBD, 0xC1, 0), (0x87, 0xE5, 0xE8, 0),
              (0x87, 0xFA, 0xFA, 0), (0x88, 0x40, 0x42, 0), (0x88, 0x54, 0x55, 0), (0x88, 0x68, 0x68, 0), (0x88, 0x6A, 0x6D, 0), (0xEB, 0x51, 0x51, 0),
              (0xEB, 0x5C, 0x5C, 0), (0xEB, 0x64, 0x64, 0), (0xEB, 0x69, 0x6C, 0), (0xEB, 0x6F, 0x7A, 0)],
        936: [(0xA1, 0x40, 0xA0, 0xE4C6), (0xA2, 0x40, 0xA0, 0xE526), (0xA2, 0xE3, 0xE3, 0xE76C), (0xA3, 0x40, 0x9F, 0xE586), (0xA4, 0x40, 0xA0, 0xE5E6),
              (0xA5, 0x40, 0xA0, 0xE646), (0xA6, 0x40, 0xA0, 0xE6A6), (0xA7, 0x40, 0xA0, 0xE706), (0xA8, 0xBC, 0xBC, 0xE7C7), (0xA8, 0xBF, 0xBF, 0xE7C8),
              (0xAA, 0xA1, 0xFE, 0xE000), (0xAB, 0xA1, 0xFE, 0xE05E), (0xAC, 0xA1, 0xFE, 0xE0BC), (0xAD, 0xA1, 0xFE, 0xE11A), (0xAE, 0xA1, 0xFE, 0xE178),
              (0xAF, 0xA1, 0xFE, 0xE1D6), (0xF8, 0xA1, 0xFE, 0xE234), (0xF9, 0xA1, 0xFE, 0xE292), (0xFA, 0xA1, 0xFE, 0xE2F0), (0xFB, 0xA1, 0xFE, 0xE34E),
              (0xFC, 0xA1, 0xFE, 0xE3AC), (0xFD, 0xA1, 0xFE, 0xE40A), (0xFE, 0x50, 0xA0, 0xE815), (0xFE, 0xA1, 0xFE, 0xE468)],
        949: [(0xA2, 0xE6, 0xE6, 0x20AC), (0xA2, 0xE7, 0xE7, 0x00AE), (0xFE, 0xA1, 0xFE, 0xE05E)],
        950: [(0x81, 0x40, 0xFE, 0xEEB8), (0x82, 0x40, 0xFE, 0xEF55), (0x83, 0x40, 0xFE, 0xEFF2), (0x84, 0x40, 0xFE, 0xF08F), (0x85, 0x40, 0xFE, 0xF12C),
              (0x86, 0x40, 0xFE, 0xF1C9), (0x87, 0x40, 0xFE, 0xF266), (0x88, 0x40, 0xFE, 0xF303), (0x89, 0x40, 0xFE, 0xF3A0), (0x8A, 0x40, 0xFE, 0xF43D),
              (0x8B, 0x40, 0xFE, 0xF4DA), (0x8C, 0x40, 0xFE, 0xF577), (0x8D, 0x40, 0xFE, 0xF614), (0x8E, 0x40, 0xFE, 0xE311), (0x8F, 0x40, 0xFE, 0xE3AE),
              (0x90, 0x40, 0xFE, 0xE44B), (0x91, 0x40, 0xFE, 0xE4E8), (0x92, 0x40, 0xFE, 0xE585), (0x93, 0x40, 0xFE, 0xE622), (0x94, 0x40, 0xFE, 0xE6BF),
              (0x95, 0x40, 0xFE, 0xE75C), (0x96, 0x40, 0xFE, 0xE7F9), (0x97, 0x40, 0xFE, 0xE896), (0x98, 0x40, 0xFE, 0xE933), (0x99, 0x40, 0xFE, 0xE9D0),
              (0x9A, 0x40, 0xFE, 0xEA6D), (0x9B, 0x40, 0xFE, 0xEB0A), (0x9C, 0x40, 0xFE, 0xEBA7), (0x9D, 0x40, 0xFE, 0xEC44), (0x9E, 0x40, 0xFE, 0xECE1),
              (0x9F, 0x40, 0xFE, 0xED7E), (0xA0, 0x40, 0xFE, 0xEE1B), (0xA1, 0xF3, 0xF3, 0x2299), (0xA2, 0xCC, 0xCC, 0x5341), (0xA2, 0xCE, 0xCE, 0x5345),
              (0xA3, 0xE1, 0xE1, 0x20AC), (0xC6, 0xA1, 0xFE, 0xF6B1), (0xC7, 0x40, 0xFE, 0xF70F), (0xC8, 0x40, 0xFE, 0xF7AC), (0xF9, 0xE9, 0xE9, 0x255E),
              (0xF9, 0xEA, 0xEA, 0x256A), (0xF9, 0xEB, 0xEB, 0x2561), (0xF9, 0xF9, 0xF9, 0x2550), (0xF9, 0xFA, 0xFB, 0x256D), (0xF9, 0xFC, 0xFC, 0x2570),
              (0xF9, 0xFD, 0xFD, 0x256F), (0xFA, 0x40, 0xFE, 0xE000), (0xFB, 0x40, 0xFE, 0xE09D), (0xFC, 0x40, 0xFE, 0xE13A), (0xFD, 0x40, 0xFE, 0xE1D7),
              (0xFE, 0x40, 0xFE, 0xE274)],
    ]

    /// The UTF-16 units the system’s converter makes of `bytes`, or nil when it refuses them.
    private static func decode(_ bytes: [UInt8], encoding: CFStringEncoding) -> [UInt16]? {
        bytes.withUnsafeBufferPointer { buffer -> [UInt16]? in
            guard let string = CFStringCreateWithBytes(kCFAllocatorDefault, buffer.baseAddress, buffer.count, encoding, false) else { return nil }
            return Array((string as String).utf16)
        }
    }

    // MARK: Decoding

    /// The text of `bytes`, cut at `limit` characters.
    func decode(_ bytes: UnsafeRawBufferPointer, limit: Int?, endsMidCharacter: Bool) -> (text: String, isTruncated: Bool) {
        var output: [UInt8] = []
        output.reserveCapacity(Swift.min(bytes.count, limit ?? .max) * 3)
        var characters = 0
        var index = 0
        let count = bytes.count
        let isDoubleByte = !leads.isEmpty
        while index < count {
            if let limit, characters >= limit { return (String(decoding: output, as: UTF8.self), true) }
            let byte = bytes[index]
            characters += 1
            if byte < 0x80 {
                output.append(byte)
                index += 1
            } else if isDoubleByte, leads[Int(byte)] {
                guard index + 1 < count else {
                    // A lead byte at the very end: half a character, left out when the value was cut there.
                    if !endsMidCharacter { TDSText.appendUTF8(Self.replacement, to: &output) }
                    break
                }
                let trail = bytes[index + 1]
                if trails[Int(trail)] {
                    let unit = pairs[(Int(byte) - 0x80) * 256 + Int(trail)]
                    if unit == 0xFFFF, let extra = extras[UInt16(byte) << 8 | UInt16(trail)] {
                        output.append(contentsOf: extra.utf8)
                    } else {
                        TDSText.appendUTF8(unit == 0 ? Self.replacement : unit, to: &output)
                    }
                    index += 2
                } else {
                    // Not a trail byte: the lead stands alone, and the next byte starts afresh.
                    TDSText.appendUTF8(Self.replacement, to: &output)
                    index += 1
                }
            } else {
                TDSText.appendUTF8(singles[Int(byte)], to: &output)
                index += 1
            }
        }
        return (String(decoding: output, as: UTF8.self), false)
    }

    // MARK: Encoding

    /// The page’s bytes for `text`. A character the page lacks is written composed or decomposed, as far as the page has
    /// the parts (Vietnamese `ế` in 1258 is `ê` and a combining acute); otherwise this throws a sentence naming it.
    func encode(_ text: String) throws -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(text.utf8.count)
        for character in text {
            var bytes: [UInt8] = []
            if append(character.unicodeScalars, to: &bytes) || append(String(character).precomposedStringWithCanonicalMapping.unicodeScalars, to: &bytes)
                || append(composedAsFarAsThePageGoes(character), to: &bytes) {
                output += bytes
            } else {
                throw SQLServerValueError("“\(character)” can’t be written in code page \(number), the column’s collation; use nvarchar, or a collation that has it.")
            }
        }
        return output
    }

    /// A character decomposed, then its marks composed back into its base letter while the page has the result: the
    /// base the page holds and the marks it holds as combining characters.
    private func composedAsFarAsThePageGoes(_ character: Character) -> [Unicode.Scalar] {
        let scalars = Array(String(character).decomposedStringWithCanonicalMapping.unicodeScalars)
        guard var base = scalars.first else { return [] }
        var marks = Array(scalars.dropFirst())
        var composedOne = true
        while composedOne {
            composedOne = false
            for (index, mark) in marks.enumerated() {
                var pair = String.UnicodeScalarView()
                pair.append(base)
                pair.append(mark)
                let composed = String(pair).precomposedStringWithCanonicalMapping.unicodeScalars
                if composed.count == 1, let scalar = composed.first, encodings[scalar.value] != nil {
                    base = scalar
                    marks.remove(at: index)
                    composedOne = true
                    break
                }
            }
        }
        return [base] + marks
    }

    /// Appends the bytes for `scalars`, or returns false when one of them isn’t in the page.
    private func append(_ scalars: some Sequence<Unicode.Scalar>, to bytes: inout [UInt8]) -> Bool {
        var written: [UInt8] = []
        for scalar in scalars {
            if scalar.value < 0x80 {
                written.append(UInt8(scalar.value))
            } else if let code = encodings[scalar.value] {
                if code > 0xFF { written.append(UInt8(code >> 8)) }
                written.append(UInt8(code & 0xFF))
            } else {
                return false
            }
        }
        bytes += written
        return true
    }
}

// MARK: Text helpers

/// Fast paths for text the decoders share.
enum TDSText {
    /// Whether every byte is ASCII, checked eight bytes at a time.
    static func isASCII(_ bytes: UnsafeRawBufferPointer) -> Bool {
        let count = bytes.count
        var index = 0
        while index + 8 <= count {
            if bytes.loadUnaligned(fromByteOffset: index, as: UInt64.self) & 0x8080_8080_8080_8080 != 0 { return false }
            index += 8
        }
        while index < count {
            if bytes[index] >= 0x80 { return false }
            index += 1
        }
        return true
    }

    /// Whether `bytes` are valid UTF-8.
    static func isValidUTF8(_ bytes: UnsafeRawBufferPointer) -> Bool {
        var iterator = bytes.makeIterator()
        var decoder = UTF8()
        while true {
            switch decoder.decode(&iterator) {
            case .scalarValue: continue
            case .emptyInput: return true
            case .error: return false
            }
        }
    }

    /// ASCII bytes as text, cut at `limit` characters.
    static func ascii(_ bytes: UnsafeRawBufferPointer, limit: Int?) -> (text: String, isTruncated: Bool) {
        if let limit, bytes.count > limit {
            return (String(decoding: UnsafeRawBufferPointer(rebasing: bytes[..<Swift.max(limit, 0)]), as: UTF8.self), true)
        }
        return (String(decoding: bytes, as: UTF8.self), false)
    }

    /// UTF-8 bytes as text, invalid sequences read as U+FFFD, cut at `limit` characters. A sequence cut in two at the
    /// end of a value that was cut short is left out.
    static func utf8(_ bytes: UnsafeRawBufferPointer, limit: Int?, endsMidCharacter: Bool) -> (text: String, isTruncated: Bool) {
        var end = bytes.count
        if endsMidCharacter { end = completeUTF8End(bytes) }
        let whole = UnsafeRawBufferPointer(rebasing: bytes[..<end])
        if let limit, whole.count > limit {
            let text = String(decoding: whole, as: UTF8.self)
            let scalars = text.unicodeScalars
            if let cut = scalars.index(scalars.startIndex, offsetBy: Swift.max(limit, 0), limitedBy: scalars.endIndex), cut < scalars.endIndex {
                return (String(scalars[..<cut]), true)
            }
            return (text, false)
        }
        return (String(decoding: whole, as: UTF8.self), false)
    }

    /// The end of the last whole UTF-8 sequence: a lead byte near the end whose sequence runs past it is left out.
    static func completeUTF8End(_ bytes: UnsafeRawBufferPointer) -> Int {
        let count = bytes.count
        var start = count
        // Back up over continuation bytes (at most three) to the sequence's lead byte.
        while start > 0, count - start < 4, bytes[start - 1] & 0xC0 == 0x80 { start -= 1 }
        guard start > 0 else { return count }
        let lead = bytes[start - 1]
        let needed = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : lead >= 0xC0 ? 2 : 1
        return count - (start - 1) < needed ? start - 1 : count
    }

    /// UTF-16LE bytes as text, unpaired surrogates read as U+FFFD, cut at `limit` characters (a surrogate pair is one).
    /// An odd last byte, or a high surrogate at the end of a value that was cut short, is left out.
    static func utf16(_ bytes: UnsafeRawBufferPointer, limit: Int?, endsMidCharacter: Bool) -> (text: String, isTruncated: Bool) {
        var unitCount = bytes.count / 2
        if endsMidCharacter, unitCount > 0, (0xD800...0xDBFF).contains(unit(bytes, unitCount - 1)) { unitCount -= 1 }
        var isTruncated = false
        if let limit, unitCount > limit {
            // Count characters up to the limit; a pair takes two units.
            var units = 0
            var characters = 0
            while units < unitCount, characters < limit {
                let value = unit(bytes, units)
                units += (0xD800...0xDBFF).contains(value) && units + 1 < unitCount && (0xDC00...0xDFFF).contains(unit(bytes, units + 1)) ? 2 : 1
                characters += 1
            }
            if units < unitCount {
                unitCount = units
                isTruncated = true
            }
        }
        if unitCount == 0 { return ("", isTruncated) }
        if isASCIIUTF16(bytes, units: unitCount) {
            let text = String(unsafeUninitializedCapacity: unitCount) { buffer in
                for index in 0..<unitCount { buffer[index] = bytes[index * 2] }
                return unitCount
            }
            return (text, isTruncated)
        }
        if let base = bytes.baseAddress, Int(bitPattern: base) & 1 == 0 {
            let text = base.withMemoryRebound(to: UInt16.self, capacity: unitCount) {
                String(decoding: UnsafeBufferPointer(start: $0, count: unitCount), as: UTF16.self)
            }
            return (text, isTruncated)
        }
        let units = (0..<unitCount).map { unit(bytes, $0) }
        return (String(decoding: units, as: UTF16.self), isTruncated)
    }

    /// Whether the first `units` UTF-16LE units are all ASCII.
    private static func isASCIIUTF16(_ bytes: UnsafeRawBufferPointer, units: Int) -> Bool {
        var index = 0
        let byteCount = units * 2
        while index + 8 <= byteCount {
            if bytes.loadUnaligned(fromByteOffset: index, as: UInt64.self) & 0xFF80_FF80_FF80_FF80 != 0 { return false }
            index += 8
        }
        while index < byteCount {
            if bytes[index] >= 0x80 || bytes[index + 1] != 0 { return false }
            index += 2
        }
        return true
    }

    /// The `index`th UTF-16LE unit.
    static func unit(_ bytes: UnsafeRawBufferPointer, _ index: Int) -> UInt16 {
        UInt16(bytes[index * 2]) | UInt16(bytes[index * 2 + 1]) << 8
    }

    /// Appends a BMP character’s UTF-8 bytes.
    static func appendUTF8(_ unit: UInt16, to output: inout [UInt8]) {
        switch unit {
        case 0..<0x80:
            output.append(UInt8(unit))
        case 0x80..<0x800:
            output.append(UInt8(0xC0 | unit >> 6))
            output.append(UInt8(0x80 | unit & 0x3F))
        default:
            output.append(UInt8(0xE0 | unit >> 12))
            output.append(UInt8(0x80 | (unit >> 6) & 0x3F))
            output.append(UInt8(0x80 | unit & 0x3F))
        }
    }

    /// Text as UTF-16LE bytes.
    static func utf16Bytes(_ text: String) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf16.count * 2)
        for unit in text.utf16 {
            bytes.append(UInt8(unit & 0xFF))
            bytes.append(UInt8(unit >> 8))
        }
        return bytes
    }
}
