import Foundation

// MARK: Lookup

extension MySQLCharacterSet {
    /// The character set and collation for a collation ID, from MySQL 8.0’s and 8.4’s own collation list; nil for an ID
    /// neither has.
    public static func with(id: UInt16) -> MySQLCharacterSet? {
        MySQLCollations.shared.byID[id]
    }

    /// The character set and collation for a collation’s name, in any case ("utf8mb4_0900_ai_ci"; the old `utf8_` names
    /// read as `utf8mb3_`); nil for a name MySQL 8.0 and 8.4 don’t have.
    public static func with(collation name: String) -> MySQLCharacterSet? {
        let key = MySQLCollations.normalized(name)
        return MySQLCollations.shared.byName[key]
    }

    /// A character set’s default collation, by the character set’s name in any case ("utf8mb4" gives
    /// `utf8mb4_0900_ai_ci`; "utf8" reads as utf8mb3); nil for a name MySQL 8.0 and 8.4 don’t have.
    public static func defaultCollation(of characterSet: String) -> MySQLCharacterSet? {
        var key = characterSet.trimmingCharacters(in: .whitespaces).lowercased()
        if key == "utf8" { key = "utf8mb3" }
        return MySQLCollations.shared.defaults[key]
    }

    /// Whether comparisons ignore trailing spaces (PAD SPACE), as most collations do; the `_0900_` collations and
    /// `binary` compare every character (NO PAD).
    public var padsWithSpaces: Bool {
        if let known = MySQLCollations.shared.padsWithSpaces[id] { return known }
        return !(isBinary || collation.contains("_0900_"))
    }

    /// Whether text in this collation compares by character code rather than by letter: `binary` and the `_bin`
    /// collations.
    public var comparesByCode: Bool {
        isBinary || collation.hasSuffix("_bin")
    }

    /// How text in this character set turns into characters.
    var textEncoding: MySQLTextEncoding {
        MySQLTextEncoding(characterSet: name)
    }
}

// MARK: The collation list

/// MySQL’s collations, from the list MySQL 8.0.46 and 8.4.13 give in `information_schema.COLLATIONS` (the two are the
/// same): each collation’s ID and name, `*` after a character set’s default and `!` after a NO PAD collation. A
/// collation’s character set is the start of its name, up to the first underscore.
enum MySQLCollations {
    /// The table, read once.
    static let shared = Table()

    /// The longest character in bytes, per character set.
    static let maxBytes: [String: Int] = [
        "big5": 2, "cp932": 2, "eucjpms": 3, "euckr": 2, "gb18030": 4, "gb2312": 2, "gbk": 2, "sjis": 2, "ucs2": 2, "ujis": 3, "utf16": 4,
        "utf16le": 4, "utf32": 4, "utf8mb3": 3, "utf8mb4": 4,
    ]

    /// The collations, read from `list`.
    struct Table: Sendable {
        /// The collations by ID.
        var byID: [UInt16: MySQLCharacterSet] = [:]
        /// The collations by name, in lower case.
        var byName: [String: MySQLCharacterSet] = [:]
        /// Each character set’s default collation, by the character set’s name.
        var defaults: [String: MySQLCharacterSet] = [:]
        /// Whether each collation, by ID, ignores trailing spaces (PAD SPACE).
        var padsWithSpaces: [UInt16: Bool] = [:]
        /// Each ID’s text encoding, for the hot path (IDs up to 1023).
        var encodings: [MySQLTextEncoding?] = Array(repeating: nil, count: 1024)

        /// The table, read from `list`.
        init() {
            let tokens = MySQLCollations.list.split(whereSeparator: { $0 == " " || $0 == "\n" })
            var index = 0
            while index + 1 < tokens.count {
                defer { index += 2 }
                guard let id = UInt16(tokens[index]) else { continue }
                var name = Substring(tokens[index + 1])
                var isDefault = false
                var padsWithSpaces = true
                while let last = name.last, last == "*" || last == "!" {
                    if last == "*" { isDefault = true } else { padsWithSpaces = false }
                    name = name.dropLast()
                }
                let characterSet = String(name.prefix { $0 != "_" })
                let entry = MySQLCharacterSet(id: id, collation: String(name), name: characterSet,
                                              maxBytesPerCharacter: MySQLCollations.maxBytes[characterSet] ?? 1, isDefault: isDefault)
                byID[id] = entry
                byName[entry.collation] = entry
                if isDefault { defaults[characterSet] = entry }
                self.padsWithSpaces[id] = padsWithSpaces
                if Int(id) < encodings.count { encodings[Int(id)] = MySQLTextEncoding(characterSet: characterSet) }
            }
        }
    }

    /// A collation’s name as the table keys it: lower case, `utf8_` as `utf8mb3_`.
    static func normalized(_ name: String) -> String {
        let key = name.trimmingCharacters(in: .whitespaces).lowercased()
        return key.hasPrefix("utf8_") ? "utf8mb3_" + key.dropFirst(5) : key
    }

    /// The text encoding for a collation ID: UTF-8 for an ID PuggleDB doesn’t know, which is what connections ask for.
    static func encoding(for id: UInt16) -> MySQLTextEncoding {
        Int(id) < shared.encodings.count ? shared.encodings[Int(id)] ?? .utf8 : .utf8
    }

    /// The collations: each one’s ID, then its name with `*` and `!` as above.
    static let list = """
        1 big5_chinese_ci* 2 latin2_czech_cs 3 dec8_swedish_ci* 4 cp850_general_ci* 5 latin1_german1_ci 6 hp8_english_ci*
        7 koi8r_general_ci* 8 latin1_swedish_ci* 9 latin2_general_ci* 10 swe7_swedish_ci* 11 ascii_general_ci* 12 ujis_japanese_ci*
        13 sjis_japanese_ci* 14 cp1251_bulgarian_ci 15 latin1_danish_ci 16 hebrew_general_ci* 18 tis620_thai_ci* 19 euckr_korean_ci*
        20 latin7_estonian_cs 21 latin2_hungarian_ci 22 koi8u_general_ci* 23 cp1251_ukrainian_ci 24 gb2312_chinese_ci* 25 greek_general_ci*
        26 cp1250_general_ci* 27 latin2_croatian_ci 28 gbk_chinese_ci* 29 cp1257_lithuanian_ci 30 latin5_turkish_ci* 31 latin1_german2_ci
        32 armscii8_general_ci* 33 utf8mb3_general_ci* 34 cp1250_czech_cs 35 ucs2_general_ci* 36 cp866_general_ci* 37 keybcs2_general_ci*
        38 macce_general_ci* 39 macroman_general_ci* 40 cp852_general_ci* 41 latin7_general_ci* 42 latin7_general_cs 43 macce_bin
        44 cp1250_croatian_ci 45 utf8mb4_general_ci 46 utf8mb4_bin 47 latin1_bin 48 latin1_general_ci 49 latin1_general_cs 50 cp1251_bin
        51 cp1251_general_ci* 52 cp1251_general_cs 53 macroman_bin 54 utf16_general_ci* 55 utf16_bin 56 utf16le_general_ci*
        57 cp1256_general_ci* 58 cp1257_bin 59 cp1257_general_ci* 60 utf32_general_ci* 61 utf32_bin 62 utf16le_bin 63 binary*!
        64 armscii8_bin 65 ascii_bin 66 cp1250_bin 67 cp1256_bin 68 cp866_bin 69 dec8_bin 70 greek_bin 71 hebrew_bin 72 hp8_bin
        73 keybcs2_bin 74 koi8r_bin 75 koi8u_bin 76 utf8mb3_tolower_ci 77 latin2_bin 78 latin5_bin 79 latin7_bin 80 cp850_bin 81 cp852_bin
        82 swe7_bin 83 utf8mb3_bin 84 big5_bin 85 euckr_bin 86 gb2312_bin 87 gbk_bin 88 sjis_bin 89 tis620_bin 90 ucs2_bin 91 ujis_bin
        92 geostd8_general_ci* 93 geostd8_bin 94 latin1_spanish_ci 95 cp932_japanese_ci* 96 cp932_bin 97 eucjpms_japanese_ci* 98 eucjpms_bin
        99 cp1250_polish_ci 101 utf16_unicode_ci 102 utf16_icelandic_ci 103 utf16_latvian_ci 104 utf16_romanian_ci 105 utf16_slovenian_ci
        106 utf16_polish_ci 107 utf16_estonian_ci 108 utf16_spanish_ci 109 utf16_swedish_ci 110 utf16_turkish_ci 111 utf16_czech_ci
        112 utf16_danish_ci 113 utf16_lithuanian_ci 114 utf16_slovak_ci 115 utf16_spanish2_ci 116 utf16_roman_ci 117 utf16_persian_ci
        118 utf16_esperanto_ci 119 utf16_hungarian_ci 120 utf16_sinhala_ci 121 utf16_german2_ci 122 utf16_croatian_ci
        123 utf16_unicode_520_ci 124 utf16_vietnamese_ci 128 ucs2_unicode_ci 129 ucs2_icelandic_ci 130 ucs2_latvian_ci 131 ucs2_romanian_ci
        132 ucs2_slovenian_ci 133 ucs2_polish_ci 134 ucs2_estonian_ci 135 ucs2_spanish_ci 136 ucs2_swedish_ci 137 ucs2_turkish_ci
        138 ucs2_czech_ci 139 ucs2_danish_ci 140 ucs2_lithuanian_ci 141 ucs2_slovak_ci 142 ucs2_spanish2_ci 143 ucs2_roman_ci
        144 ucs2_persian_ci 145 ucs2_esperanto_ci 146 ucs2_hungarian_ci 147 ucs2_sinhala_ci 148 ucs2_german2_ci 149 ucs2_croatian_ci
        150 ucs2_unicode_520_ci 151 ucs2_vietnamese_ci 159 ucs2_general_mysql500_ci 160 utf32_unicode_ci 161 utf32_icelandic_ci
        162 utf32_latvian_ci 163 utf32_romanian_ci 164 utf32_slovenian_ci 165 utf32_polish_ci 166 utf32_estonian_ci 167 utf32_spanish_ci
        168 utf32_swedish_ci 169 utf32_turkish_ci 170 utf32_czech_ci 171 utf32_danish_ci 172 utf32_lithuanian_ci 173 utf32_slovak_ci
        174 utf32_spanish2_ci 175 utf32_roman_ci 176 utf32_persian_ci 177 utf32_esperanto_ci 178 utf32_hungarian_ci 179 utf32_sinhala_ci
        180 utf32_german2_ci 181 utf32_croatian_ci 182 utf32_unicode_520_ci 183 utf32_vietnamese_ci 192 utf8mb3_unicode_ci
        193 utf8mb3_icelandic_ci 194 utf8mb3_latvian_ci 195 utf8mb3_romanian_ci 196 utf8mb3_slovenian_ci 197 utf8mb3_polish_ci
        198 utf8mb3_estonian_ci 199 utf8mb3_spanish_ci 200 utf8mb3_swedish_ci 201 utf8mb3_turkish_ci 202 utf8mb3_czech_ci
        203 utf8mb3_danish_ci 204 utf8mb3_lithuanian_ci 205 utf8mb3_slovak_ci 206 utf8mb3_spanish2_ci 207 utf8mb3_roman_ci
        208 utf8mb3_persian_ci 209 utf8mb3_esperanto_ci 210 utf8mb3_hungarian_ci 211 utf8mb3_sinhala_ci 212 utf8mb3_german2_ci
        213 utf8mb3_croatian_ci 214 utf8mb3_unicode_520_ci 215 utf8mb3_vietnamese_ci 223 utf8mb3_general_mysql500_ci 224 utf8mb4_unicode_ci
        225 utf8mb4_icelandic_ci 226 utf8mb4_latvian_ci 227 utf8mb4_romanian_ci 228 utf8mb4_slovenian_ci 229 utf8mb4_polish_ci
        230 utf8mb4_estonian_ci 231 utf8mb4_spanish_ci 232 utf8mb4_swedish_ci 233 utf8mb4_turkish_ci 234 utf8mb4_czech_ci
        235 utf8mb4_danish_ci 236 utf8mb4_lithuanian_ci 237 utf8mb4_slovak_ci 238 utf8mb4_spanish2_ci 239 utf8mb4_roman_ci
        240 utf8mb4_persian_ci 241 utf8mb4_esperanto_ci 242 utf8mb4_hungarian_ci 243 utf8mb4_sinhala_ci 244 utf8mb4_german2_ci
        245 utf8mb4_croatian_ci 246 utf8mb4_unicode_520_ci 247 utf8mb4_vietnamese_ci 248 gb18030_chinese_ci* 249 gb18030_bin
        250 gb18030_unicode_520_ci 255 utf8mb4_0900_ai_ci*! 256 utf8mb4_de_pb_0900_ai_ci! 257 utf8mb4_is_0900_ai_ci!
        258 utf8mb4_lv_0900_ai_ci! 259 utf8mb4_ro_0900_ai_ci! 260 utf8mb4_sl_0900_ai_ci! 261 utf8mb4_pl_0900_ai_ci!
        262 utf8mb4_et_0900_ai_ci! 263 utf8mb4_es_0900_ai_ci! 264 utf8mb4_sv_0900_ai_ci! 265 utf8mb4_tr_0900_ai_ci!
        266 utf8mb4_cs_0900_ai_ci! 267 utf8mb4_da_0900_ai_ci! 268 utf8mb4_lt_0900_ai_ci! 269 utf8mb4_sk_0900_ai_ci!
        270 utf8mb4_es_trad_0900_ai_ci! 271 utf8mb4_la_0900_ai_ci! 273 utf8mb4_eo_0900_ai_ci! 274 utf8mb4_hu_0900_ai_ci!
        275 utf8mb4_hr_0900_ai_ci! 277 utf8mb4_vi_0900_ai_ci! 278 utf8mb4_0900_as_cs! 279 utf8mb4_de_pb_0900_as_cs!
        280 utf8mb4_is_0900_as_cs! 281 utf8mb4_lv_0900_as_cs! 282 utf8mb4_ro_0900_as_cs! 283 utf8mb4_sl_0900_as_cs!
        284 utf8mb4_pl_0900_as_cs! 285 utf8mb4_et_0900_as_cs! 286 utf8mb4_es_0900_as_cs! 287 utf8mb4_sv_0900_as_cs!
        288 utf8mb4_tr_0900_as_cs! 289 utf8mb4_cs_0900_as_cs! 290 utf8mb4_da_0900_as_cs! 291 utf8mb4_lt_0900_as_cs!
        292 utf8mb4_sk_0900_as_cs! 293 utf8mb4_es_trad_0900_as_cs! 294 utf8mb4_la_0900_as_cs! 296 utf8mb4_eo_0900_as_cs!
        297 utf8mb4_hu_0900_as_cs! 298 utf8mb4_hr_0900_as_cs! 300 utf8mb4_vi_0900_as_cs! 303 utf8mb4_ja_0900_as_cs!
        304 utf8mb4_ja_0900_as_cs_ks! 305 utf8mb4_0900_as_ci! 306 utf8mb4_ru_0900_ai_ci! 307 utf8mb4_ru_0900_as_cs!
        308 utf8mb4_zh_0900_as_cs! 309 utf8mb4_0900_bin! 310 utf8mb4_nb_0900_ai_ci! 311 utf8mb4_nb_0900_as_cs! 312 utf8mb4_nn_0900_ai_ci!
        313 utf8mb4_nn_0900_as_cs! 314 utf8mb4_sr_latn_0900_ai_ci! 315 utf8mb4_sr_latn_0900_as_cs! 316 utf8mb4_bs_0900_ai_ci!
        317 utf8mb4_bs_0900_as_cs! 318 utf8mb4_bg_0900_ai_ci! 319 utf8mb4_bg_0900_as_cs! 320 utf8mb4_gl_0900_ai_ci!
        321 utf8mb4_gl_0900_as_cs! 322 utf8mb4_mn_cyrl_0900_ai_ci! 323 utf8mb4_mn_cyrl_0900_as_cs!
        """
}

// MARK: Encodings

/// How text in a character set turns into characters and back.
enum MySQLTextEncoding: Hashable, Sendable {
    /// utf8mb4 and utf8mb3.
    case utf8
    /// MySQL’s latin1: code page 1252 (cp1252), with its five unassigned bytes kept as the C1 controls of the same number.
    case latin1
    /// ASCII; other bytes read as U+FFFD.
    case ascii
    /// utf16 and ucs2.
    case utf16BigEndian
    /// utf16le.
    case utf16LittleEndian
    /// utf32.
    case utf32BigEndian
    /// Bytes, not characters.
    case binary
    /// A character set the system has an encoding for.
    case foundation(UInt)
    /// A single-byte character set the system has no encoding for (dec8, hp8, swe7, armscii8, keybcs2, geostd8): each
    /// byte reads as the character with its number, so the text keeps every byte.
    case bytewise

    /// The encoding for a character set’s name.
    init(characterSet name: String) {
        switch name {
        case "utf8mb4", "utf8mb3", "utf8": self = .utf8
        case "latin1": self = .latin1
        case "ascii": self = .ascii
        case "utf16", "ucs2": self = .utf16BigEndian
        case "utf16le": self = .utf16LittleEndian
        case "utf32": self = .utf32BigEndian
        case "binary": self = .binary
        case "macroman":
            self = .foundation(CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringBuiltInEncodings.macRoman.rawValue)))
        default:
            if let encoding = MySQLTextEncoding.foundationEncodings[name] {
                self = .foundation(CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(encoding.rawValue)))
            } else {
                self = .bytewise
            }
        }
    }

    /// The system’s encodings for MySQL’s other character sets.
    private static let foundationEncodings: [String: CFStringEncodings] = [
        "big5": .big5, "cp850": .dosLatin1, "koi8r": .KOI8_R, "latin2": .isoLatin2, "ujis": .EUC_JP, "sjis": .shiftJIS,
        "hebrew": .isoLatinHebrew, "tis620": .isoLatinThai, "euckr": .EUC_KR, "koi8u": .KOI8_U, "gb2312": .EUC_CN,
        "greek": .isoLatinGreek, "cp1250": .windowsLatin2, "gbk": .GBK_95, "latin5": .isoLatin5, "cp866": .dosRussian,
        "macce": .macCentralEurRoman, "cp852": .dosLatin2, "latin7": .isoLatin7,
        "cp1251": .windowsCyrillic, "cp1256": .windowsArabic, "cp1257": .windowsBalticRim, "cp932": .dosJapanese,
        "eucjpms": .EUC_JP, "gb18030": .GB_18030_2000,
    ]
}
