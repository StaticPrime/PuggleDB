import Foundation
import Testing
@testable import PuggleDBKit

/// Collations, their code pages, and varchar text in each: the server’s own facts (every collation SQL Server 2022 has,
/// and its conversions of sample text) as test vectors, the bytes a code page leaves out, and UTF-8 collations.
@Suite("SQL Server collations and code pages", .timeLimit(.minutes(1)))
struct SQLServerCodePageTests {
    private typealias V = SQLServerValueVectors

    /// One collation for every locale, sort ID and UTF-8 flag SQL Server 2022 has (its TDS bytes), with the code page
    /// `COLLATIONPROPERTY(name, 'CodePage')` reports: 0 for a collation only nvarchar can use.
    static let collations: [(String, Int)] = [
        ("1C04002100", 1250), ("1C04B02400", 65001), ("0104002100", 1256), ("0104B02400", 65001), ("4D04002100", 0), ("4D04B02400", 65001),
        ("2C08002100", 1251), ("2C08B02400", 65001), ("2C04002100", 1254), ("2C04B02400", 65001), ("6D04002100", 1251), ("6D04B02400", 65001),
        ("4504002100", 0), ("4504B02400", 65001), ("1A20002100", 1251), ("1A20B02400", 65001), ("1A14002100", 1250), ("1A14B02400", 65001),
        ("7E04002100", 1252), ("7E04B02400", 65001), ("040C001100", 950), ("040CB01400", 65001), ("0408001100", 936), ("0408B01400", 65001),
        ("0404031100", 950), ("0404B31400", 65001), ("0414002100", 950), ("0414B02400", 65001), ("8304002100", 1252), ("8304B02400", 65001),
        ("1A04002100", 1250), ("1A04B02400", 65001), ("1904002100", 1251), ("1904B02400", 65001), ("0504002100", 1250), ("0504B02400", 65001),
        ("0604002100", 1252), ("0604B02400", 65001), ("8C04002100", 1256), ("8C04B02400", 65001), ("6504002100", 0), ("6504B02400", 65001),
        ("2504002100", 1257), ("2504B02400", 65001), ("0B04002100", 1252), ("0B04B02400", 65001), ("0C04002100", 1252), ("0C04B02400", 65001),
        ("6204002100", 1252), ("6204B02400", 65001), ("3704012100", 1252), ("3704B12400", 65001), ("0704012100", 1252), ("0704B12400", 65001),
        ("0804002100", 1253), ("0804B02400", 65001), ("0D04002100", 1255), ("0D04B02400", 65001), ("0E04002100", 1250), ("0E04B02400", 65001),
        ("0F04002100", 1252), ("0F04B02400", 65001), ("3904002100", 0), ("3904B02400", 65001), ("1104001100", 932), ("1104B01400", 65001),
        ("3F04002100", 1251), ("3F04B02400", 65001), ("5304002100", 0), ("5304B02400", 65001), ("1204002100", 949), ("1204B02400", 65001),
        ("5404002100", 0), ("5404B02400", 65001), ("0904002100", 1252), ("0904002600", 65001), ("2604002100", 1257), ("2604B02400", 65001),
        ("2704002100", 1257), ("2704B02400", 65001), ("2F04002100", 1251), ("2F04B02400", 65001), ("3A04002100", 0), ("3A04B02400", 65001),
        ("8104002100", 0), ("8104B02400", 65001), ("7A04002100", 1252), ("7A04B02400", 65001), ("0A0C002100", 1252), ("0A0CB02400", 65001),
        ("7C04002100", 1252), ("7C04B02400", 65001), ("6104002100", 0), ("6104B02400", 65001), ("1404002100", 1252), ("1404B02400", 65001),
        ("6304002100", 0), ("6304B02400", 65001), ("2904002100", 1256), ("2904B02400", 65001), ("1504002100", 1250), ("1504B02400", 65001),
        ("1804002100", 1250), ("1804B02400", 65001), ("1704002100", 1252), ("1704B02400", 65001), ("0904D00031", 850), ("0904C0007A", 1253),
        ("0904F00039", 850), ("0904D0003D", 850), ("0904C00037", 850), ("0904D00038", 850), ("1A04D0005C", 1250), ("1A04C0005B", 1250),
        ("0504D00054", 1250), ("0504C00053", 1250), ("0604D000B7", 1252), ("0904C000D2", 1252), ("0704C100D3", 1252), ("0604C000D4", 1252),
        ("0B04C000D5", 1252), ("0904C000D6", 1252), ("0A0CC000D7", 1252), ("0904C000D8", 1252), ("0C04C000D9", 1252), ("2504D0009C", 1257),
        ("2504C0009B", 1257), ("0E04D00056", 1250), ("0E04C00055", 1250), ("0F04D000BA", 1252), ("0904D00052", 1250), ("0904C00051", 1250),
        ("0904D0006A", 1251), ("0904C00069", 1251), ("0904F0007C", 1253), ("0904D00072", 1253), ("0904C00071", 1253), ("1F04D00082", 1254),
        ("1F04C00081", 1254), ("0904D0008A", 1255), ("0904C00089", 1255), ("0904D00092", 1256), ("0904C00091", 1256), ("0904D0009A", 1257),
        ("0904C00099", 1257), ("0904F00036", 1252), ("0904D00034", 1252), ("0904C00033", 1252), ("090400011E", 437), ("0904F00022", 437),
        ("0904D00020", 437), ("0904C0001F", 437), ("0904000128", 850), ("0904F0002C", 850), ("0904D0002A", 850), ("0904C00029", 850),
        ("0904D00035", 1252), ("0904D00021", 437), ("0904D0002B", 850), ("2604D0009E", 1257), ("2604C0009D", 1257), ("2704D000A0", 1257),
        ("2704C0009F", 1257), ("0904C00078", 1253), ("1504D00058", 1250), ("1504C00057", 1250), ("1804D0005A", 1250), ("1804C00059", 1250),
        ("0B04D0003C", 850), ("0B04C0003B", 850), ("0B04D0003A", 850), ("1B04D0005E", 1250), ("1B04C0005D", 1250), ("2404D00060", 1250),
        ("2404C0005F", 1250), ("0B04D000B8", 1252), ("0B04D000B9", 1252), ("2204D0006C", 1251), ("2204C0006B", 1251), ("3B04002100", 1252),
        ("3B04B02400", 65001), ("3B08002100", 1252), ("3B08B02400", 65001), ("1A0C002100", 1251), ("1A0CB02400", 65001), ("1A08002100", 1250),
        ("1A08B02400", 65001), ("1B04002100", 1250), ("1B04B02400", 65001), ("2404002100", 1250), ("2404B02400", 65001), ("5A04002100", 0),
        ("5A04B02400", 65001), ("5F08002100", 1252), ("5F08B02400", 65001), ("4404002100", 1251), ("4404B02400", 65001), ("1E04002100", 874),
        ("1E04B02400", 65001), ("5104002100", 0), ("5104B02400", 65001), ("0A04002100", 1252), ("0A04B02400", 65001), ("1F04002100", 1254),
        ("1F04B02400", 65001), ("4204002100", 1250), ("4204B02400", 65001), ("8004002100", 1256), ("8004B02400", 65001), ("2204002100", 1251),
        ("2204B02400", 65001), ("2E04002100", 1252), ("2E04B02400", 65001), ("2004002100", 1256), ("2004B02400", 65001), ("4304002100", 1254),
        ("4304B02400", 65001), ("2A04002100", 1258), ("2A04B02400", 65001), ("5204002100", 1252), ("5204B02400", 65001), ("8504002100", 1251),
        ("8504B02400", 65001),
    ]

    @Test("Every collation SQL Server 2022 has gets the code page the server reports, by sort ID, locale and UTF-8 flag: catches Chinese (Taiwan) read as GBK")
    func serverCollations() {
        for (hex, codePage) in Self.collations {
            #expect(V.collation(hex).codePage == codePage, "\(hex)")
        }
        #expect(Self.collations.count == 223)
    }

    @Test("The raw collation and an unknown sort ID have no code page: catches a zero collation read as Latin")
    func unknownCollations() {
        #expect(SQLServerCollation(bytes: [0, 0, 0, 0, 0])?.codePage == nil)
        #expect(SQLServerCollation(lcid: 0x0409, flags: 0, version: 0, sortID: 250).codePage == nil)
        #expect(SQLServerCollation(lcid: 0x7777, flags: 0, version: 0, sortID: 0).codePage == 1252)
        #expect(SQLServerCollation(lcid: 0x10407, flags: 0, version: 0, sortID: 0).codePage == 1252)
    }

    /// Text SQL Server itself converted to each code page (`CAST(N'…' COLLATE … AS varchar)`), and the collation’s bytes.
    static let samples: [(String, String, String)] = [
        ("1104D00000", "日本語ｶﾀｶﾅ①", "93FA967B8CEAB6C0B6C58740"),
        ("0408D00000", "中文简体", "D6D0CEC4BCF2CCE5"),
        ("1204D00000", "한국어똠", "C7D1B1B9BEEE8C63"),
        ("0404D00000", "中文繁體", "A4A4A4E5C163C5E9"),
        ("1E04D00000", "ภาษาไทย", "C0D2C9D2E4B7C2"),
        ("0504D00000", "Příliš žluťoučký", "50F8ED6C699A209E6C759D6F75E86BFD"),
        ("1904D00000", "Русский", "D0F3F1F1EAE8E9"),
        ("0804D00000", "Ελληνικά", "C5EBEBE7EDE9EADC"),
        ("1F04D00000", "Türkçe ığş", "54FC726BE76520FDF0FE"),
        ("0D04D00000", "עברית", "F2E1F8E9FA"),
        ("0104D00000", "العربية", "C7E1DAD1C8EDC9"),
        ("2704D00000", "Lietuvių ąčęėįšųūž", "4C696574757669F820E0E8E6EBE1F0F8FBFE"),
        ("0904D00000", "Crème brûlée €", "4372E86D65206272FB6CE9652080"),
        ("0904D00020", "Ç├─┼é", "80C3C4C582"),
        ("0904D0002A", "Çüé©®", "808182B8A9"),
        ("0904D02400", "Ünïcödé 日本", "C39C6EC3AF63C3B664C3A920E697A5E69CAC"),
    ]

    @Test("Text in every code page SQL Server uses reads and writes as the server converts it, double-byte pages included: catches Shift-JIS decoded as cp1252")
    func serverSamples() throws {
        for (collation, text, hex) in Self.samples {
            let type = TDSTypeInfo.varchar(40, collation: V.collation(collation))
            #expect(try V.text(hex, type) == text, "\(text)")
            #expect(try V.wire(text, type) == String(format: "%02X00", hex.count / 2) + hex, "\(text)")
        }
    }

    @Test("Bytes and pairs SQL Server maps its own way read as the server reads them, not as the system’s converters do: catches cp1256’s Urdu letters shown as control characters",
          arguments: [("0904D00000", "81", "\u{81}"), ("0104D00000", "8A", "\u{0679}"), ("0104D00000", "FF", "\u{06D2}"), ("0D04D00000", "CA", "\u{05BA}"),
                      ("1E04D00000", "DB", "\u{F8C1}"), ("0804D00000", "AA", "\u{F8F9}"), ("1104D00000", "A0", "\u{F8F0}"), ("1104D00000", "80", "\u{80}"),
                      ("0408D00000", "80", "€"), ("0408D00000", "A2E3", "\u{E76C}"), ("0408D00000", "AAA1", "\u{E000}"), ("1204D00000", "A2E6", "€"),
                      ("1204D00000", "FEA1", "\u{E05E}"), ("0404D00000", "8140", "\u{EEB8}"), ("0404D00000", "F9F9", "\u{2550}"), ("0404D00000", "A1F3", "\u{2299}"),
                      ("1104D00000", "8740", "①"), ("1104D00000", "8540", "\u{FFFD}"), ("1104D00000", "815F", "＼"), ("1104D00000", "8160", "～"),
                      ("1104D00000", "F040", "\u{E000}"), ("2A04D00000", "D2", "\u{0309}")])
    func serverMappings(_ collation: String, _ hex: String, _ expected: String) throws {
        #expect(try V.text(hex, .varchar(10, collation: V.collation(collation))) == expected)
    }

    @Test("A character several cp932 pairs read as writes as the pair SQL Server writes: catches ① written in a row SQL Server doesn’t read",
          arguments: [("①", "8740"), ("ⅰ", "FA40"), ("≒", "81E0"), ("∵", "81E6"), ("￢", "81CA")])
    func cp932Preferences(_ text: String, _ hex: String) throws {
        #expect(try V.wire(text, .varchar(10, collation: V.collation("1104D00000"))) == "0200" + hex)
    }

    @Test("Bytes a code page doesn’t define read as U+FFFD, a lead byte without its trail on its own, and nothing is lost after them: catches a whole value lost to one bad byte")
    func badBytes() throws {
        let japanese = TDSTypeInfo.varchar(10, collation: V.collation("1104D00000"))
        #expect(try V.text("8120", japanese) == "\u{FFFD} ")
        #expect(try V.text("41812042", japanese) == "A\u{FFFD} B")
        #expect(try V.text("8540", japanese) == "\u{FFFD}")
        #expect(try V.text("4181", japanese) == "A\u{FFFD}")
        let chinese = TDSTypeInfo.varchar(10, collation: V.collation("0408D00000"))
        #expect(try V.text("81304142", chinese) == "\u{FFFD}0AB")
        let utf8 = TDSTypeInfo.varchar(10, collation: V.collation("0904D02400"))
        #expect(try V.text("41FF42C3", utf8) == "A\u{FFFD}B\u{FFFD}")
        // Every byte, and every byte after every lead byte, reads without failing.
        for collation in ["1104D00000", "0408D00000", "1204D00000", "0404D00000", "1E04D00000", "0D04D00000", "0904D00034", "0904D00020"] {
            let type = TDSTypeInfo.varchar(nil, collation: V.collation(collation))
            for first in 0x80...0xFF {
                let pairs = (0...0xFF).flatMap { [UInt8(first), UInt8($0)] }
                let text = try SQLServerValueCodec.text(of: TDSValue(bytes: Data(pairs)), type: type, limit: nil).text
                #expect(text?.isEmpty == false)
            }
        }
    }

    @Test("Text a column’s code page can’t hold is refused with the character named, and Vietnamese is written decomposed: catches € and 日 written as ?")
    func unencodable() throws {
        let cyrillic = TDSTypeInfo.varchar(10, collation: V.collation("1904D00000"))
        #expect(try V.wire("€", cyrillic) == "010088")
        do {
            _ = try V.wire("€日", cyrillic)
            Issue.record("日 was written in code page 1251.")
        } catch {
            #expect(error.localizedDescription == "“日” can’t be written in code page 1251, the column’s collation; use nvarchar, or a collation that has it.")
        }
        let vietnamese = TDSTypeInfo.varchar(40, collation: V.collation("2A04D00000"))
        let written = try SQLServerValueCodec.encode("Tiếng Việt", as: vietnamese)
        let back = try SQLServerValueCodec.text(of: TDSValue(bytes: Data(V.data(of: written, as: vietnamese) ?? [])), type: vietnamese, limit: nil).text
        #expect(back?.precomposedStringWithCanonicalMapping == "Tiếng Việt")
        #expect(try V.wire("e\u{301}", .varchar(10, collation: V.collation("0904D00000"))) == "0100E9")
    }

    @Test("A varchar without a usable collation reads as UTF-8 when it is, else as cp1252, and one only nvarchar can use does the same: catches UTF-8 JSON read as Latin")
    func fallbacks() throws {
        #expect(try V.text("C3A9", .varchar(10)) == "é")
        #expect(try V.text("E9", .varchar(10)) == "é")
        #expect(try V.text("C3A9", .varchar(10, collation: V.collation("3904D00000"))) == "é")
        #expect(V.collation("3904D00000").codePage == 0)
        #expect(try V.wire("é", .varchar(10)) == "0100E9")
    }

    @Test("Text in a UTF-8 collation reads and writes as UTF-8, its length in bytes: catches varchar(5) taking five characters of Japanese")
    func utf8Collations() throws {
        let type = TDSTypeInfo.varchar(5, collation: V.collation("0904D02400"))
        #expect(try V.text("E697A5", type) == "日")
        #expect(try V.wire("日", type) == "0300E697A5")
        #expect(throws: SQLServerValueError.self) { try V.wire("日本", type) }
        #expect(V.collation("1104D43400").codePage == 65001 && V.collation("1104D43400").isUTF8)
    }
}
