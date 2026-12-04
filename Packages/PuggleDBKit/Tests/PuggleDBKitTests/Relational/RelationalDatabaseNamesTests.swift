import Foundation
import Testing
@testable import PuggleDBKit

/// Whether two database names are one database, as each kind of server compares them: for the transfer sheets’ lists,
/// which keep a database chosen elsewhere unless the server takes it for one listed.
@Suite("Database names by kind", .timeLimit(.minutes(1)))
struct RelationalDatabaseNamesTests {
    private static let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
    /// “shop” and “SHOP” in full-width letters.
    private static let fullWidth = "\u{FF53}\u{FF48}\u{FF4F}\u{FF50}", fullWidthCapitals = "\u{FF33}\u{FF28}\u{FF2F}\u{FF30}"
    /// “test” in hiragana, katakana and half-width katakana; “data” in katakana and in half-width katakana, which
    /// writes its voiced sound mark after the letter, as a character of its own.
    private static let hiragana = "\u{3066}\u{3059}\u{3068}", katakana = "\u{30C6}\u{30B9}\u{30C8}", halfWidth = "\u{FF83}\u{FF7D}\u{FF84}"
    private static let voiced = "\u{30C7}\u{30FC}\u{30BF}", halfWidthVoiced = "\u{FF83}\u{FF9E}\u{FF70}\u{FF80}"
    /// Accent-insensitive collations of the language families, whose languages make accented letters of their own, and
    /// of families not known here, one only looking like Latin1_General: each compares accents as written.
    private static let ownAccentedLetters = [
        "Finnish_Swedish_CI_AI", "Finnish_Swedish_100_CI_AI", "Danish_Norwegian_CI_AI", "Icelandic_CI_AI", "Modern_Spanish_CI_AI", "Traditional_Spanish_CI_AI",
        "Turkish_CI_AI", "Czech_CI_AI", "Slovak_CI_AI", "Polish_CI_AI", "Hungarian_CI_AI", "Estonian_CI_AI", "Latvian_CI_AI", "Lithuanian_CI_AI",
        "Croatian_CI_AI", "Romanian_CI_AI", "Slovenian_CI_AI", "German_PhoneBook_CI_AI", "Frisian_100_CI_AI", "Latin1_Generalized_CI_AI",
    ]
    /// For a case-insensitive collation whose language writes one letter with two: a name with such a pair in small
    /// letters, the name with the pair in titlecase, in capitals and in another casing, and the name in another case
    /// outside the pair.
    private static let letterPairNames: [(collation: String, name: String, titlecase: String, capitals: String, otherCasing: String,
                                          otherCaseElsewhere: String)] = [
        ("Czech_CI_AS", "pocha", "poCha", "poCHa", "pocHa", "POchA"), ("Czech_100_CI_AI", "pocha", "poCha", "poCHa", "pocHa", "Pocha"),
        ("SQL_Czech_CP1250_CI_AS", "pocha", "poCha", "poCHa", "pocHa", "pochA"), ("Slovak_100_CI_AS", "chata", "Chata", "CHata", "cHata", "chATA"),
        ("Croatian_CI_AS", "ljubav", "Ljubav", "LJubav", "lJubav", "ljUBAV"), ("Serbian_Latin_100_CI_AS", "konj", "koNj", "koNJ", "konJ", "KOnj"),
        ("Bosnian_Latin_100_CI_AS", "d\u{17E}ep", "D\u{17E}ep", "D\u{17D}ep", "d\u{17D}ep", "d\u{17E}EP"),
        ("Serbian_Cyrillic_100_CI_AS", "d\u{17E}ep", "D\u{17E}ep", "D\u{17D}ep", "d\u{17D}ep", "d\u{17E}eP"),
        ("Danish_Norwegian_CI_AS", "aalborg", "Aalborg", "AAlborg", "aAlborg", "aaLBORG"),
        ("Danish_Greenlandic_100_CI_AS", "maaned", "mAaned", "mAAned", "maAned", "MaaNED"),
        ("SQL_Danish_Pref_CP1_CI_AS", "aarhus", "Aarhus", "AArhus", "aArhus", "aaRHUS"),
        ("Hungarian_CI_AS", "csapat", "Csapat", "CSapat", "cSapat", "csAPAT"), ("Hungarian_100_CI_AS", "dzsungel", "Dzsungel", "DZSungel", "dZsungel", "dzsUNGEL"),
        ("SQL_Hungarian_CP1250_CI_AS", "gyula", "Gyula", "GYula", "gYula", "gyULA"), ("Traditional_Spanish_CI_AS", "calle", "caLle", "caLLe", "calLe", "CAlle"),
        ("Traditional_Spanish_100_CI_AS", "chorizo", "Chorizo", "CHorizo", "cHorizo", "chORIZO"),
        ("Vietnamese_CI_AS", "nguyen", "Nguyen", "NGuyen", "nGuyen", "ngUYEN"), ("Welsh_100_CI_AS", "llan", "Llan", "LLan", "lLan", "llAN"),
        ("Albanian_100_CI_AS", "shqip", "Shqip", "SHqip", "sHqip", "shQIP"),
        ("Maltese_100_CI_AS", "g\u{127}ajn", "G\u{127}ajn", "G\u{126}ajn", "g\u{126}ajn", "g\u{127}AJN"),
        ("Upper_Sorbian_100_CI_AS", "d\u{17A}o", "D\u{17A}o", "D\u{179}o", "d\u{179}o", "d\u{17A}O"),
        ("Breton_100_CI_AS", "c'hoari", "C'hoari", "C'Hoari", "c'Hoari", "c'hOARI"), ("Corsican_100_CI_AS", "chjesa", "Chjesa", "CHJesa", "cHjesa", "chjESA"),
        ("Mapudungan_100_CI_AS", "trawa", "Trawa", "TRawa", "tRawa", "trAWA"), ("Maori_100_CI_AS", "whare", "Whare", "WHare", "wHare", "whARE"),
        ("Uighur_100_CI_AS", "shinjang", "Shinjang", "SHinjang", "sHinjang", "shINJANG"),
        ("Yakut_100_CI_AS", "\u{434}\u{44C}\u{438}\u{44D}", "\u{414}\u{44C}\u{438}\u{44D}", "\u{414}\u{42C}\u{438}\u{44D}", "\u{434}\u{42C}\u{438}\u{44D}",
         "\u{434}\u{44C}\u{418}\u{42D}"),
    ]

    private func sqlServerDialect(_ collation: String) -> SQLServerDialect { SQLServerDialect(server: SQLServerServerInfo(collation: collation)) }

    private func same(_ one: String, _ other: String, _ kind: DatabaseKind, _ dialect: (any RelationalDialect)?) -> Bool {
        RelationalDatabaseNames.areSame(one, other, kind: kind, dialect: dialect)
    }

    private func mySQL(_ lowerCaseTableNames: Int) -> MySQLDialect {
        MySQLDialect(server: MySQLServerInfo(versionString: "8.4.7", lowerCaseTableNames: lowerCaseTableNames))
    }

    @Test("PostgreSQL, and MySQL whose lower_case_table_names is 0 (or not known yet), tell apart names in another case or with an accent written another way; MySQL with 1 or 2 takes capitals and small letters alike, and still tells the accents apart: catches a database chosen as Shop left out of a list holding shop on a server where they’re two")
    func postgreSQLAndMySQL() {
        let exact: [(DatabaseKind, (any RelationalDialect)?)] = [(.postgreSQL, nil), (.mySQL, mySQL(0)), (.auroraMySQL, mySQL(0)), (.mySQL, nil),
                                                                (.mySQL, MySQLDialect(server: nil))]
        for (kind, dialect) in exact {
            #expect(!same("Shop", "shop", kind, dialect) && !same(Self.composed, Self.decomposed, kind, dialect) && same("shop", "shop", kind, dialect),
                    "\(kind)")
        }
        for setting in [1, 2] {
            #expect(same("Shop", "shop", .mySQL, mySQL(setting)) && same("Shop", "SHOP", .auroraMySQL, mySQL(setting)), "\(setting)")
            #expect(!same(Self.composed, Self.decomposed, .mySQL, mySQL(setting)) && !same("shop", "shop2", .mySQL, mySQL(setting)), "\(setting)")
        }
    }

    @Test("SQL Server takes capitals and small letters alike unless its collation tells them apart (CS, BIN, BIN2): catches a case-sensitive server’s two databases taken for one")
    func sqlServer() {
        for (kind, collation) in [(DatabaseKind.sqlServer, "SQL_Latin1_General_CP1_CI_AS"), (.azureSQL, "Latin1_General_100_CI_AS_SC_UTF8"), (.sqlServer, "")] {
            #expect(same("Shop", "shop", kind, sqlServerDialect(collation)) && !same("shop", "shop2", kind, sqlServerDialect(collation)), "\(collation)")
        }
        #expect(same("Shop", "SHOP", .sqlServer, nil))
        for collation in ["Latin1_General_CS_AS", "SQL_Latin1_General_CP1_CS_AS", "Latin1_General_BIN2", "Latin1_General_100_BIN", "Czech_CS_AS_KS_WS"] {
            #expect(!same("Shop", "shop", .sqlServer, sqlServerDialect(collation)) && same("shop", "shop", .sqlServer, sqlServerDialect(collation)), "\(collation)")
        }
    }

    @Test("SQL Server’s Latin1_General collations and its own SQL_Latin1_General ones, the usual rule while the server isn’t known among them and case-sensitive ones too, take the two ways of writing an accent as one name, still telling capitals apart where they do; binary collations tell the accents apart: catches a database chosen with its accent written the other way taken for another on a case-sensitive server")
    func sqlServerAccents() {
        let capital = "Caf\u{E9}"
        for collation in ["Latin1_General_CS_AS", "SQL_Latin1_General_CP1_CS_AS", "Latin1_General_100_CS_AS_SC_UTF8"] {
            let dialect = sqlServerDialect(collation)
            #expect(same(Self.composed, Self.decomposed, .sqlServer, dialect) && same(Self.decomposed, Self.composed, .azureSQL, dialect)
                    && !same(capital, Self.decomposed, .sqlServer, dialect), "\(collation)")
        }
        for collation in ["SQL_Latin1_General_CP1_CI_AS", "Latin1_General_100_CI_AS_SC_UTF8", ""] {
            let dialect = sqlServerDialect(collation)
            #expect(same(Self.composed, Self.decomposed, .sqlServer, dialect) && same(capital, Self.decomposed, .azureSQL, dialect), "\(collation)")
        }
        for collation in ["Latin1_General_BIN2", "Latin1_General_100_BIN", "Latin1_General_100_BIN2_UTF8"] {
            let dialect = sqlServerDialect(collation)
            #expect(!same(Self.composed, Self.decomposed, .sqlServer, dialect) && same(Self.decomposed, Self.decomposed, .azureSQL, dialect), "\(collation)")
        }
        // The other kinds keep their own rules whatever dialect comes along.
        #expect(!same(Self.composed, Self.decomposed, .postgreSQL, sqlServerDialect("Latin1_General_CS_AS")) && !same(Self.composed, Self.decomposed, .mySQL, mySQL(1)))
    }

    @Test("Every other SQL Server collation family, a language’s own, SQL Server’s own for a language, or one not known here, tells apart a letter written whole with its accent and the letter followed by the accent, as an accented letter may be a letter of its own there, still taking capitals alike where it does: catches Malmö written whole and Malmö written with its diaeresis apart taken for one on a Swedish server that may hold both")
    func sqlServerAccentWritingsInOtherFamilies() {
        let whole = "Malm\u{F6}", apart = "Malmo\u{308}"
        let families = ["Finnish_Swedish_CS_AS", "Finnish_Swedish_100_CI_AS", "Czech_CS_AS_KS_WS", "Modern_Spanish_CI_AS", "SQL_Scandinavian_CP850_CS_AS",
                        "Japanese_CI_AS", "Latin1_Generalized_CS_AS"]
        for collation in families + Self.ownAccentedLetters {
            let dialect = sqlServerDialect(collation)
            #expect(!same(whole, apart, .sqlServer, dialect) && !same(Self.composed, Self.decomposed, .azureSQL, dialect)
                    && same(whole, whole, .sqlServer, dialect) && same(apart, apart, .sqlServer, dialect), "\(collation)")
        }
        for collation in ["Finnish_Swedish_100_CI_AS", "Modern_Spanish_CI_AS"] + Self.ownAccentedLetters {
            let dialect = sqlServerDialect(collation)
            #expect(same("MALM\u{D6}", whole, .sqlServer, dialect) && same("MALMo\u{308}", apart, .sqlServer, dialect), "\(collation)")
        }
    }

    @Test("An accent-insensitive Latin1_General collation (AI), its SQL_Latin1_General ones too, takes accented and plain letters alike, still telling capitals apart where it does; accent-sensitive ones (AS) and binary ones tell them apart: catches a database chosen as cafe not found as café on a server that takes them for one")
    func sqlServerAccentInsensitive() {
        for collation in ["Latin1_General_CI_AI", "SQL_Latin1_General_CP1_CI_AI", "Latin1_General_100_CI_AI_SC_UTF8"] {
            let dialect = sqlServerDialect(collation)
            #expect(same("cafe", Self.composed, .sqlServer, dialect) && same("CAFE", Self.decomposed, .azureSQL, dialect)
                    && same("resume", "r\u{E9}sum\u{E9}", .sqlServer, dialect) && !same("cafe", "cafes", .sqlServer, dialect), "\(collation)")
        }
        let caseSensitive = sqlServerDialect("Latin1_General_CS_AI")
        #expect(same("cafe", Self.composed, .sqlServer, caseSensitive) && !same("Cafe", Self.composed, .sqlServer, caseSensitive))
        for collation in ["SQL_Latin1_General_CP1_CI_AS", "Latin1_General_CS_AS", "Japanese_CI_AS_KS_WS", "", "Latin1_General_BIN2", "SQL_Latin1_General_CP850_BIN"] {
            let dialect = sqlServerDialect(collation)
            #expect(!same("cafe", Self.composed, .sqlServer, dialect) && !same("cafe", Self.decomposed, .azureSQL, dialect), "\(collation)")
        }
    }

    @Test("Under AI only Latin1_General’s family takes accented and plain letters alike: Finnish_Swedish_CI_AI keeps Malmo and Malmö apart, as every other language family and a family not known here do, while Latin1_General_CI_AI takes them, and cafe and café, for one: catches a Swedish server’s two databases Malmo and Malmö taken for one, sending statements to the wrong one")
    func sqlServerAccentInsensitiveOnlyInLatin1General() {
        for collation in Self.ownAccentedLetters {
            let dialect = sqlServerDialect(collation)
            #expect(!same("Malmo", "Malm\u{F6}", .sqlServer, dialect) && !same("Malmo", "Malmo\u{308}", .azureSQL, dialect) && !same("cafe", Self.composed, .sqlServer, dialect)
                    && !same("Espana", "Espa\u{F1}a", .sqlServer, dialect) && same("MALM\u{D6}", "malm\u{F6}", .sqlServer, dialect), "\(collation)")
        }
        for collation in ["Latin1_General_CI_AI", "Latin1_General_100_CI_AI", "SQL_Latin1_General_CP1_CI_AI", "SQL_Latin1_General_CP850_CI_AI"] {
            let dialect = sqlServerDialect(collation)
            #expect(same("Malmo", "Malm\u{F6}", .sqlServer, dialect) && same("Malmo", "Malmo\u{308}", .azureSQL, dialect) && same("cafe", Self.composed, .sqlServer, dialect)
                    && same("Espana", "Espa\u{F1}a", .sqlServer, dialect), "\(collation)")
        }
    }

    @Test("Latin1_General’s AI folds accents only on the letters of Latin-1 and Latin Extended-A, and drops a combining accent only after a Latin letter: a later letter an older collation may not hold (S with a comma below) and a Cyrillic letter with its breve stay as written: catches a letter an older collation ignores, or Cyrillic й, taken for its plain letter")
    func sqlServerAccentsOnlyOnKnownLatinLetters() {
        for collation in ["Latin1_General_CI_AI", "SQL_Latin1_General_CP1_CI_AI"] {
            let dialect = sqlServerDialect(collation)
            #expect(!same("\u{218}", "S", .sqlServer, dialect) && !same("\u{218}", "S\u{326}", .sqlServer, dialect) && same("S\u{326}", "s", .sqlServer, dialect),
                    "\(collation)")
            #expect(!same("\u{439}", "\u{438}", .sqlServer, dialect) && !same("\u{438}\u{306}", "\u{438}", .sqlServer, dialect)
                    && !same("\u{439}", "\u{438}\u{306}", .sqlServer, dialect), "\(collation)")
        }
    }

    @Test("A case-insensitive SQL Server collation takes capitals and small letters alike in the Latin, Greek, Cyrillic and Armenian letters of Unicode 1.1, and keeps apart the folds a collation may not make: the Kelvin sign and k, the long s and s, the capital sharp s and ß, ß and ss, and Georgian’s later capitals and their small letters: catches a broader case folding taking for one two names an older collation tells apart")
    func sqlServerCapitals() {
        let greek = ("\u{391}\u{398}\u{397}\u{39D}\u{391}", "\u{3B1}\u{3B8}\u{3B7}\u{3BD}\u{3B1}")
        let cyrillic = ("\u{41C}\u{41E}\u{421}\u{41A}\u{412}\u{410}", "\u{43C}\u{43E}\u{441}\u{43A}\u{432}\u{430}")
        let armenian = ("\u{535}\u{550}\u{535}\u{54E}\u{531}\u{546}", "\u{565}\u{580}\u{565}\u{57E}\u{561}\u{576}")
        for collation in ["SQL_Latin1_General_CP1_CI_AS", "Latin1_General_100_CI_AI", "Finnish_Swedish_CI_AS", "Cyrillic_General_CI_AS", "Greek_CI_AS", ""] {
            let dialect = sqlServerDialect(collation)
            #expect(same(greek.0, greek.1, .sqlServer, dialect) && same(cyrillic.0, cyrillic.1, .sqlServer, dialect) && same(armenian.0, armenian.1, .sqlServer, dialect)
                    && same("\u{C6}\u{D8}\u{C5}", "\u{E6}\u{F8}\u{E5}", .sqlServer, dialect), "\(collation)")
            #expect(!same("\u{212A}", "k", .sqlServer, dialect) && !same("\u{17F}", "s", .sqlServer, dialect) && !same("\u{1E9E}", "\u{DF}", .sqlServer, dialect)
                    && !same("stra\u{DF}e", "strasse", .sqlServer, dialect) && !same("\u{1C90}", "\u{10D0}", .sqlServer, dialect), "\(collation)")
        }
        #expect(!same(greek.0, greek.1, .sqlServer, sqlServerDialect("Greek_CS_AS")) && !same(cyrillic.0, cyrillic.1, .sqlServer, sqlServerDialect("Latin1_General_CS_AS")))
    }

    @Test("A linguistic SQL Server collation ignores spaces at the end of a name, as the server pads the shorter name with spaces before comparing, and the ideographic space too where widths are alike; not spaces at the start, other spaces, or a space an accent is written on; a binary collation still tells them apart, as no documentation confirms it ignores them: catches a database named shop not found as “shop ”, which the server takes for it")
    func sqlServerTrailingSpaces() {
        for collation in ["SQL_Latin1_General_CP1_CI_AS", "Latin1_General_CS_AS", "Latin1_General_100_CI_AI_SC_UTF8", "Finnish_Swedish_CS_AS", "Japanese_CI_AS_KS_WS",
                          "Frisian_100_CI_AI", ""] {
            let dialect = sqlServerDialect(collation)
            #expect(same("shop", "shop ", .sqlServer, dialect) && same("shop   ", "shop", .azureSQL, dialect) && same("shop ", "shop  ", .sqlServer, dialect)
                    && same(Self.composed + " ", Self.composed, .sqlServer, dialect), "\(collation)")
            #expect(!same("shop", " shop", .sqlServer, dialect) && !same("shop", "shop\u{A0}", .sqlServer, dialect) && !same("shop", "shop\t", .sqlServer, dialect)
                    && !same("shop", "shop \u{301}", .sqlServer, dialect) && !same("shop", "sh op", .sqlServer, dialect), "\(collation)")
        }
        for collation in ["SQL_Latin1_General_CP1_CI_AS", "Japanese_CI_AS"] {
            let dialect = sqlServerDialect(collation)
            #expect(same("shop", "shop\u{3000}", .sqlServer, dialect) && same("shop", "shop \u{3000} ", .sqlServer, dialect), "\(collation)")
        }
        let widthSensitive = sqlServerDialect("Japanese_CI_AS_WS")
        #expect(!same("shop", "shop\u{3000}", .sqlServer, widthSensitive) && same("shop", "shop ", .sqlServer, widthSensitive))
        for collation in ["Latin1_General_BIN2", "Latin1_General_100_BIN", "SQL_Latin1_General_CP850_BIN"] {
            let dialect = sqlServerDialect(collation)
            #expect(!same("shop", "shop ", .sqlServer, dialect) && same("shop ", "shop ", .azureSQL, dialect), "\(collation)")
        }
    }

    @Test("A SQL Server collation without WS, the usual SQL_Latin1_General_CP1_CI_AS among them, takes full-width ASCII, the ideographic space and half-width katakana for their usual forms, still telling capitals apart where it does, and leaves as written the voiced sound mark half-width katakana writes after its letter, and the other forms; one with WS and binary ones tell them apart: catches a name typed in full-width letters not found on a server that takes it for the database, or a form a collation may not fold taken for one")
    func sqlServerWidths() {
        for collation in ["SQL_Latin1_General_CP1_CI_AS", "Latin1_General_100_CI_AS_SC_UTF8", "Japanese_CI_AS", "Japanese_CI_AS_KS", ""] {
            let dialect = sqlServerDialect(collation)
            #expect(same(Self.fullWidth, "shop", .sqlServer, dialect) && same(Self.fullWidthCapitals, "shop", .azureSQL, dialect)
                    && same(Self.halfWidth, Self.katakana, .sqlServer, dialect) && same("pug\u{3000}shop", "pug shop", .sqlServer, dialect)
                    && !same(Self.fullWidth, "shop2", .sqlServer, dialect), "\(collation)")
            #expect(!same(Self.halfWidthVoiced, Self.voiced, .sqlServer, dialect) && !same("\u{FFE5}", "\u{A5}", .sqlServer, dialect), "\(collation)")
        }
        for collation in ["Latin1_General_CS_AS", "SQL_Latin1_General_CP1_CS_AS"] {
            let dialect = sqlServerDialect(collation)
            #expect(same(Self.fullWidth, "shop", .sqlServer, dialect) && !same(Self.fullWidthCapitals, "shop", .sqlServer, dialect)
                    && same(Self.fullWidthCapitals, "SHOP", .sqlServer, dialect), "\(collation)")
        }
        for collation in ["Japanese_CI_AS_WS", "Japanese_CI_AS_KS_WS", "Latin1_General_CI_AS_KS_WS", "Latin1_General_BIN2", "Japanese_BIN"] {
            let dialect = sqlServerDialect(collation)
            #expect(!same(Self.fullWidth, "shop", .sqlServer, dialect) && !same(Self.halfWidth, Self.katakana, .azureSQL, dialect)
                    && !same(Self.halfWidthVoiced, Self.voiced, .sqlServer, dialect) && !same("pug\u{3000}shop", "pug shop", .sqlServer, dialect), "\(collation)")
        }
    }

    @Test("A SQL Server collation without KS, the usual SQL_Latin1_General_CP1_CI_AS among them, takes the hiragana of the basic syllabary and katakana alike, telling widths apart only with WS, and leaves as written the later hiragana and the iteration marks; one with KS and binary ones tell them apart: catches a name typed in hiragana not found on a server that takes it for the database written in katakana")
    func sqlServerKana() {
        for collation in ["Japanese_CI_AS", "SQL_Latin1_General_CP1_CI_AS", "Japanese_XJIS_140_CS_AS", ""] {
            let dialect = sqlServerDialect(collation)
            #expect(same(Self.hiragana, Self.katakana, .sqlServer, dialect) && same(Self.katakana, Self.hiragana, .azureSQL, dialect)
                    && same(Self.hiragana, Self.halfWidth, .sqlServer, dialect), "\(collation)")
            #expect(!same("\u{3094}", "\u{30F4}", .sqlServer, dialect) && !same("\u{309D}", "\u{30FD}", .sqlServer, dialect), "\(collation)")
        }
        let widthSensitive = sqlServerDialect("Japanese_CI_AS_WS")
        #expect(same(Self.hiragana, Self.katakana, .sqlServer, widthSensitive) && !same(Self.hiragana, Self.halfWidth, .sqlServer, widthSensitive))
        for collation in ["Japanese_CI_AS_KS", "Japanese_CS_AS_KS_WS", "Japanese_Bushu_Kakusu_140_CI_AS_KS", "Japanese_BIN2"] {
            let dialect = sqlServerDialect(collation)
            #expect(!same(Self.hiragana, Self.katakana, .sqlServer, dialect) && !same(Self.hiragana, Self.halfWidth, .azureSQL, dialect), "\(collation)")
        }
        #expect(same(Self.katakana, Self.halfWidth, .sqlServer, sqlServerDialect("Japanese_CI_AS_KS")))
    }

    @Test("A Turkish or Azeri collation, a case-insensitive one too, SQL_Latin1_General_CP1254 among them, keeps “I”, “i”, “ı” and “İ” apart, as the sorting weight tables give those languages two sorts, one pairing “I” with “i”, the other with “ı”, and with them “Ĳ” and “ĳ”, and “Ｉ” and “I”, still taking other capitals and small letters alike; Latin1_General’s family takes IT and it for one: catches a Turkish server’s two databases IT and it taken for one")
    func sqlServerTurkishI() {
        let dotless = "\u{131}t", dotted = "\u{130}T"
        for collation in ["Turkish_CI_AS", "Turkish_100_CI_AI", "Azeri_Latin_100_CI_AS", "Azeri_Cyrillic_100_CI_AS_KS_WS", "SQL_Latin1_General_CP1254_CI_AS"] {
            let dialect = sqlServerDialect(collation)
            #expect(!same("IT", "it", .sqlServer, dialect) && !same("IT", dotless, .sqlServer, dialect) && !same(dotted, "it", .azureSQL, dialect)
                    && !same(dotted, dotless, .sqlServer, dialect) && !same(dotless, "it", .sqlServer, dialect) && !same("IT", dotted, .sqlServer, dialect), "\(collation)")
            #expect(!same("\u{132}", "\u{133}", .sqlServer, dialect) && !same("\u{FF29}T", "IT", .sqlServer, dialect) && !same("\u{FF29}T", "it", .sqlServer, dialect),
                    "\(collation)")
            #expect(same("IT", "It", .sqlServer, dialect) && same("SHOP", "shop", .azureSQL, dialect) && same(dotted, "\u{130}t", .sqlServer, dialect)
                    && same("\u{131}T", dotless, .sqlServer, dialect), "\(collation)")
        }
        let caseSensitive = sqlServerDialect("Turkish_CS_AS")
        #expect(!same("\u{FF29}T", "IT", .sqlServer, caseSensitive) && same("IT", "IT", .sqlServer, caseSensitive))
        for collation in ["Latin1_General_CI_AS", "SQL_Latin1_General_CP1253_CI_AS", ""] {
            let dialect = sqlServerDialect(collation)
            #expect(same("IT", "it", .sqlServer, dialect) && same("\u{132}", "\u{133}", .sqlServer, dialect), "\(collation)")
        }
    }

    @Test("SQL Server’s own collations compare names by the sort of their locale, which their name doesn’t always say: SQL_Latin1_General_CP1254’s is Turkish’s, SQL_Scandinavian’s and the Swedish ones’ Finnish_Swedish’s, SQL_Danish_Pref’s Danish_Norwegian’s, and SQL_1xCompat’s, SQL_AltDiction’s, SQL_MixDiction’s and three EBCDIC ones’ Latin1_General’s: catches a server on SQL_Latin1_General_CP1254 whose two databases IT and it are taken for one")
    func sqlServerOwnCollationSorts() {
        // Turkish’s sort: its “I” and “Ĳ” kept as written, and an accent as it’s written, but other capitals alike.
        for collation in ["SQL_Latin1_General_CP1254_CI_AS", "SQL_Latin1_General_CP1254_CS_AS"] {
            let dialect = sqlServerDialect(collation)
            #expect(!same("IT", "it", .sqlServer, dialect) && !same("\u{132}", "\u{133}", .sqlServer, dialect)
                    && !same(Self.composed, Self.decomposed, .azureSQL, dialect), "\(collation)")
        }
        #expect(same("SHOP", "shop", .sqlServer, sqlServerDialect("SQL_Latin1_General_CP1254_CI_AS")))
        // Finnish_Swedish’s sort reads “aa” as two letters, Danish_Norwegian’s as one.
        for collation in ["SQL_Scandinavian_CP850_CI_AS", "SQL_Scandinavian_Pref_CP850_CI_AS", "SQL_SwedishStd_Pref_CP1_CI_AS",
                          "SQL_SwedishPhone_Pref_CP1_CI_AS"] {
            #expect(same("aArhus", "aarhus", .sqlServer, sqlServerDialect(collation)) && same("AArhus", "aArhus", .sqlServer, sqlServerDialect(collation)),
                    "\(collation)")
        }
        #expect(!same("aArhus", "aarhus", .sqlServer, sqlServerDialect("SQL_Danish_Pref_CP1_CI_AS")))
        // Latin1_General’s sort: an accent written whole or after its letter is one, so is full-width ASCII and ASCII,
        // and under AI a plain letter and an accented one.
        for collation in ["SQL_1xCompat_CP850_CI_AS", "SQL_AltDiction_CP850_CI_AS", "SQL_AltDiction_Pref_CP850_CI_AS", "SQL_AltDiction2_CP1253_CS_AS",
                          "SQL_MixDiction_CP1253_CS_AS", "SQL_EBCDIC037_CP1_CS_AS", "SQL_EBCDIC280_CP1_CS_AS", "SQL_EBCDIC285_CP1_CS_AS"] {
            let dialect = sqlServerDialect(collation)
            #expect(same(Self.composed, Self.decomposed, .sqlServer, dialect) && same(Self.fullWidth, "shop", .azureSQL, dialect), "\(collation)")
        }
        #expect(same("cafe", Self.composed, .sqlServer, sqlServerDialect("SQL_AltDiction_CP850_CI_AI")))
        // The other EBCDIC ones take German_PhoneBook’s, Danish_Norwegian’s, Finnish_Swedish’s, Modern_Spanish’s and
        // French’s sorts, which compare an accent as it’s written here.
        for collation in ["SQL_EBCDIC273_CP1_CS_AS", "SQL_EBCDIC1141_CP1_CS_AS", "SQL_EBCDIC277_CP1_CS_AS", "SQL_EBCDIC277_2_CP1_CS_AS",
                          "SQL_EBCDIC278_CP1_CS_AS", "SQL_EBCDIC284_CP1_CS_AS", "SQL_EBCDIC297_CP1_CS_AS"] {
            #expect(!same(Self.composed, Self.decomposed, .sqlServer, sqlServerDialect(collation)), "\(collation)")
        }
    }

    @Test("A case-insensitive SQL Server collation whose language writes one letter with two (Czech’s “ch”, Croatian’s “lj”, Danish’s “aa”, Hungarian’s “cs” and “dzs”, Traditional Spanish’s “ll”, and the others the sorting weight tables list) takes such a pair written in small letters, titlecase or capitals for the one letter, as the tables list it in those three cases, and keeps apart a pair written another way, which the server reads as two letters, with pairs that overlap read together, names that differ in case elsewhere taken alike, and Hungarian’s doubled pairs and Albanian’s “Ça” and “xh” kept as written in any casing; families without such pairs take them alike: catches pocHa and pocha taken for one on a Czech server that holds both, or POCHA no longer found as pocha")
    func sqlServerLetterPairs() {
        for (collation, name, titlecase, capitals, otherCasing, otherCaseElsewhere) in Self.letterPairNames {
            let dialect = sqlServerDialect(collation)
            #expect(same(name, titlecase, .sqlServer, dialect) && same(name, capitals, .azureSQL, dialect) && same(titlecase, capitals, .sqlServer, dialect)
                    && same(name, otherCaseElsewhere, .sqlServer, dialect), "\(collation) \(name)")
            #expect(!same(name, otherCasing, .sqlServer, dialect) && !same(capitals, otherCasing, .azureSQL, dialect)
                    && same(otherCasing, otherCasing, .sqlServer, dialect), "\(collation) \(otherCasing)")
        }
        // Hungarian’s “dzs” in a casing not listed, though the “dz” in it is (“DZs”, “dzS”), which the server reads as
        // “dz” and “s”.
        let hungarian = sqlServerDialect("Hungarian_100_CI_AS")
        #expect(!same("DZsungel", "dzsungel", .sqlServer, hungarian) && !same("dzSungel", "dzsungel", .sqlServer, hungarian))
        // Hungarian’s doubled pairs, “ǳ” doubled too, and “d” before “ǳ”; Albanian’s “Ç” followed by “a” and its “xh”.
        let doubled = sqlServerDialect("SQL_Hungarian_CP1250_CI_AS"), albanian = sqlServerDialect("Albanian_100_CI_AS")
        #expect(!same("loCcsan", "loccsan", .sqlServer, doubled) && !same("LOCCSAN", "loccsan", .sqlServer, doubled)
                && same("LOccsAN", "loccsan", .sqlServer, doubled))
        #expect(!same("\u{1F1}\u{1F1}S", "\u{1F1}\u{1F2}s", .sqlServer, hungarian) && !same("D\u{1F3}", "d\u{1F3}", .sqlServer, hungarian))
        #expect(!same("\u{C7}aj", "\u{E7}aj", .sqlServer, albanian) && !same("\u{C7}Aj", "\u{C7}aj", .sqlServer, albanian)
                && !same("C\u{327}aj", "c\u{327}aj", .sqlServer, albanian) && same("\u{E7}aJ", "\u{E7}aj", .sqlServer, albanian))
        #expect(!same("Xhaxhi", "xhaxhi", .sqlServer, albanian) && !same("XHaxhi", "Xhaxhi", .sqlServer, albanian)
                && same("xhaxhI", "xhaxhi", .sqlServer, albanian))
        for collation in ["Latin1_General_CI_AS", "SQL_Latin1_General_CP1_CI_AS", "Modern_Spanish_CI_AS", "Polish_CI_AS", "Hungarian_Technical_CI_AS",
                          "Norwegian_100_CI_AS", "Bosnian_Cyrillic_100_CI_AS"] {
            let dialect = sqlServerDialect(collation)
            #expect(same("pocHa", "pocha", .sqlServer, dialect) && same("aAlborg", "aalborg", .sqlServer, dialect) && same("cSapat", "csapat", .sqlServer, dialect)
                    && same("calLe", "calle", .sqlServer, dialect) && same("lJubav", "ljubav", .sqlServer, dialect), "\(collation)")
        }
        // Unicode’s letters written as one character for two, Hungarian’s “dzs” written with one, and Croatian’s “dž”
        // with its caron written apart.
        let croatian = sqlServerDialect("Croatian_100_CI_AS")
        #expect(!same("\u{1C4}ep", "\u{1C6}ep", .sqlServer, sqlServerDialect("Croatian_CI_AS")) && !same("\u{1C5}ep", "\u{1C6}ep", .sqlServer, croatian)
                && same("\u{1C4}ep", "\u{1C6}ep", .sqlServer, sqlServerDialect("Latin1_General_CI_AS")))
        #expect(!same("\u{1F3}S", "\u{1F3}s", .sqlServer, hungarian) && !same("\u{1F1}s", "\u{1F3}s", .sqlServer, hungarian)
                && same("\u{1F2}sap", "\u{1F3}sap", .sqlServer, hungarian) && same("\u{1F1}Sap", "\u{1F3}sap", .sqlServer, hungarian)
                && same("\u{1F3}sAP", "\u{1F3}sap", .sqlServer, hungarian))
        #expect(!same("dZ\u{30C}ep", "DZ\u{30C}ep", .sqlServer, croatian) && same("Dz\u{30C}ep", "dz\u{30C}ep", .sqlServer, croatian)
                && same("DZ\u{30C}ep", "dz\u{30C}ep", .sqlServer, croatian) && same("dz\u{30C}EP", "dz\u{30C}ep", .sqlServer, croatian))
        // A pair in full-width letters, or with one of them full-width under CS, is two letters to the server; under CS
        // a pair keeps its case in every casing.
        let czechCaseSensitive = sqlServerDialect("Czech_CS_AS")
        #expect(!same("po\u{FF43}\u{FF48}a", "pocha", .sqlServer, sqlServerDialect("Czech_CI_AS"))
                && !same("po\u{FF43}ha", "pocha", .sqlServer, czechCaseSensitive))
        #expect(!same("poCHa", "pocha", .sqlServer, czechCaseSensitive) && !same("poCha", "pocha", .azureSQL, czechCaseSensitive)
                && same("poCHa", "poCHa", .sqlServer, czechCaseSensitive)
                && !same("\u{1F2}sap", "\u{1F3}sap", .sqlServer, sqlServerDialect("Hungarian_100_CS_AS")))
    }

    @Test("A case-insensitive SQL Server collation keeps apart the capitals a sorting weight table weighs apart from their small letter: in every family Ɔ, Ɖ, Ƒ, Ʀ, Ʃ, Ѣ, Ҷ and Ῠ, in Kazakh’s Е, Ё, Ҽ and Ҿ, and in Ukrainian’s Ь, while Cyrillic_General takes those Cyrillic capitals and their small letters alike: catches a version 80 server’s two databases Ѣ and ѣ taken for one")
    func sqlServerCapitalsWeighedApart() {
        let capitals = [("\u{186}", "\u{254}"), ("\u{189}", "\u{256}"), ("\u{191}", "\u{192}"), ("\u{1A6}", "\u{280}"), ("\u{1A9}", "\u{283}"), ("\u{462}", "\u{463}"),
                        ("\u{4B6}", "\u{4B7}"), ("\u{1FE8}", "\u{1FE0}")]
        for collation in ["SQL_Latin1_General_CP1_CI_AS", "Latin1_General_100_CI_AI", "Cyrillic_General_CI_AS", "Greek_100_CI_AS", "Czech_CI_AS", ""] {
            let dialect = sqlServerDialect(collation)
            for (capital, small) in capitals {
                #expect(!same(capital, small, .sqlServer, dialect) && same(capital, capital, .sqlServer, dialect), "\(collation) \(capital)")
            }
        }
        for collation in ["Kazakh_90_CI_AS", "Kazakh_100_CI_AI"] {
            let dialect = sqlServerDialect(collation)
            #expect(!same("\u{415}", "\u{435}", .sqlServer, dialect) && !same("\u{401}", "\u{451}", .sqlServer, dialect) && !same("\u{4BC}", "\u{4BD}", .sqlServer, dialect)
                    && !same("\u{4BE}", "\u{4BF}", .sqlServer, dialect) && same("\u{41A}\u{410}\u{417}", "\u{43A}\u{430}\u{437}", .sqlServer, dialect), "\(collation)")
        }
        for collation in ["Ukrainian_CI_AS", "Ukrainian_100_CI_AS", "SQL_Ukrainian_Cp1251_CI_AS"] {
            let dialect = sqlServerDialect(collation)
            #expect(!same("\u{42C}", "\u{44C}", .sqlServer, dialect) && same("\u{41A}\u{418}\u{407}\u{412}", "\u{43A}\u{438}\u{457}\u{432}", .sqlServer, dialect),
                    "\(collation)")
        }
        for collation in ["Cyrillic_General_CI_AS", "Cyrillic_General_100_CI_AS"] {
            let dialect = sqlServerDialect(collation)
            #expect(same("\u{42C}", "\u{44C}", .sqlServer, dialect) && same("\u{415}", "\u{435}", .sqlServer, dialect) && same("\u{401}", "\u{451}", .sqlServer, dialect),
                    "\(collation)")
        }
    }

    @Test("Full-width ASCII is taken for its usual form only in Latin1_General’s family and the East Asian ones (Japanese, Chinese, Korean), as other families weigh some ASCII letters anew but not their full-width forms (Swedish’s w as v), and the full-width backslash nowhere, as Japanese and Korean weigh it apart; the ideographic space and half-width katakana still are everywhere: catches a Swedish server’s two databases, web in full-width letters and web, taken for one")
    func sqlServerFullWidthOnlyWhereSure() {
        for collation in ["Finnish_Swedish_CI_AS", "Finnish_Swedish_100_CI_AS", "Cyrillic_General_CI_AS", "Turkish_CI_AS", "Czech_CI_AS", "Latin1_Generalized_CI_AS"] {
            let dialect = sqlServerDialect(collation)
            #expect(!same(Self.fullWidth, "shop", .sqlServer, dialect) && !same("\u{FF57}eb", "web", .azureSQL, dialect)
                    && same(Self.fullWidthCapitals, Self.fullWidth, .sqlServer, dialect) && same(Self.halfWidth, Self.katakana, .sqlServer, dialect)
                    && same("pug\u{3000}shop", "pug shop", .sqlServer, dialect), "\(collation)")
        }
        for collation in ["Chinese_PRC_CI_AS", "Korean_Wansung_CI_AS", "Japanese_XJIS_140_CI_AS", "Latin1_General_CI_AS"] {
            let dialect = sqlServerDialect(collation)
            #expect(same(Self.fullWidth, "shop", .sqlServer, dialect) && same("\u{FF57}eb", "web", .sqlServer, dialect), "\(collation)")
        }
        for collation in ["Japanese_CI_AS", "Korean_100_CI_AS", "Latin1_General_CI_AS", ""] {
            let dialect = sqlServerDialect(collation)
            #expect(!same("\u{FF3C}", "\\", .sqlServer, dialect) && same("\u{FF3C}", "\u{FF3C}", .sqlServer, dialect), "\(collation)")
        }
    }

    @Test("Outside Latin1_General’s family a letter with an accent written after it keeps its case, as some families read the two as one letter in one case only (Czech’s I with a dot above, Latvian’s i with a macron); Latin1_General’s family still takes them alike: catches a Czech server’s two databases, I and i each with a dot above written apart, taken for one")
    func sqlServerLetterBeforeMarkKeepsCase() {
        for collation in ["Czech_100_CI_AS", "Latvian_100_CI_AS", "Vietnamese_100_CI_AS", "Finnish_Swedish_100_CI_AS", "Greek_CI_AS"] {
            let dialect = sqlServerDialect(collation)
            #expect(!same("I\u{307}", "i\u{307}", .sqlServer, dialect) && !same("A\u{303}", "a\u{303}", .azureSQL, dialect)
                    && !same("MALMO\u{308}", "Malmo\u{308}", .sqlServer, dialect) && same("I\u{307}", "I\u{307}", .sqlServer, dialect), "\(collation)")
        }
        for collation in ["Latin1_General_CI_AS", "SQL_Latin1_General_CP1_CI_AS", ""] {
            let dialect = sqlServerDialect(collation)
            #expect(same("I\u{307}", "i\u{307}", .sqlServer, dialect) && same("A\u{303}", "a\u{303}", .sqlServer, dialect)
                    && same("MALMO\u{308}", "malmo\u{308}", .sqlServer, dialect), "\(collation)")
        }
    }

    @Test("PostgreSQL and MySQL keep telling apart accented and plain letters, full- and half-width forms, and hiragana and katakana, whatever lower_case_table_names is, and PostgreSQL names with spaces at the end: catches SQL Server’s rule applied to another kind’s names")
    func otherKindsKeepWidthsKanaAndAccents() {
        let kinds: [(DatabaseKind, (any RelationalDialect)?)] = [(.postgreSQL, nil), (.postgreSQL, sqlServerDialect("SQL_Latin1_General_CP1_CI_AI")), (.mySQL, mySQL(0)),
                                                                (.mySQL, mySQL(1)), (.auroraMySQL, mySQL(2))]
        for (kind, dialect) in kinds {
            #expect(!same("cafe", Self.composed, kind, dialect) && !same(Self.fullWidth, "shop", kind, dialect) && !same(Self.hiragana, Self.katakana, kind, dialect)
                    && !same(Self.halfWidth, Self.katakana, kind, dialect), "\(kind)")
        }
        #expect(!same("shop", "shop ", .postgreSQL, nil) && !same("shop", "shop ", .postgreSQL, sqlServerDialect("SQL_Latin1_General_CP1_CI_AS")))
    }
}
