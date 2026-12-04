import Foundation

/// How a SQL Server collation compares database names, read from its name.
///
/// It never takes two names the server keeps apart for one. A false match sends statements, restores and pooled
/// connections to the wrong database, through `TDSSession`’s pools, restore, the explorer and the pickers, while a name
/// the server would take for one going unfound, typed another way, is the safe failure. So it folds only what the
/// collation surely folds, and where that isn’t sure, it keeps the names apart.
///
/// A binary collation (`_BIN`, `_BIN2`) compares names scalar by scalar, spaces at the end too: no documentation
/// confirms it ignores them. The others, linguistic, ignore spaces at the end, as SQL Server pads the shorter of two
/// names with spaces before comparing them; they take full- and half-width forms alike unless `_WS`, hiragana and
/// katakana alike unless `_KS`, and capitals and small letters alike unless `_CS`. Accents fold only in
/// Latin1_General’s family (`Latin1_General…`, and SQL Server’s own collations whose sort is Latin1_General’s), where
/// no accented letter is a letter of its own: there a letter written whole with its accent and the letter followed by
/// the accent are one, and under `_AI` the plain letter too. Every other family compares accents as they’re written,
/// even under `_AI`: Swedish’s “ö”, Spanish’s “ñ” and Czech’s “č” are letters of their own, and a family not known here
/// may have such letters too. SQL Server’s own collations (`SQL_…`) compare names, which are Unicode text, by the sort
/// of their locale, which their name doesn’t always say: `SQL_Latin1_General_CP1254…` compares them by Turkish’s sort
/// (`sqlCollationSorts`).
///
/// Each fold takes only characters every collation version holds, as an older collation ignores a character its table
/// doesn’t: capitals in the Latin, Greek, Cyrillic and Armenian letters of Unicode 1.1; accents on the letters of
/// Latin-1 and Latin Extended-A; widths in full-width ASCII, the ideographic space and half-width katakana, not the
/// voiced sound marks half-width katakana writes after its letter; and kana in the hiragana of the basic syllabary.
///
/// And each leaves alone what a family’s sort weighs apart, as shown by the sorting weight tables published for the
/// Windows sorts the collations take: “Windows NT 4.0 through Windows Server 2003” for versions 80 and 90, and “Windows
/// Server 2008” for version 100. Where a language writes one letter with two (Czech’s “ch”), the tables list the pair
/// in small letters, titlecase and capitals, the one letter in its three cases, and read it written another way (“cH”)
/// as two letters, so such a pair is taken for its small letters only in those casings, and kept as written in any
/// other (`letterPairs`, `letterPairsAsWritten`). Turkish’s and Azeri’s “I”, which the tables pair with “i” in one sort
/// and with “ı” in another, stays apart from “i”, “ı” and “İ” alike, as do the few capitals some sort weighs apart from
/// their small letter (`capitalsWeighedApart`, `lettersWeighedApart`). Full-width ASCII folds only in Latin1_General’s
/// family and the East Asian ones (Japanese, Chinese, Korean), as other families weigh some ASCII letters anew but not
/// their full-width forms (Swedish’s “w” as “v”), and never the full-width backslash, which Japanese and Korean weigh
/// apart from the backslash. And outside Latin1_General’s family a letter with a mark written after it keeps its case,
/// as some sorts read the two as one letter in one case only.
struct SQLServerNameComparison: Hashable, Sendable {
    /// The collation compared by while the server isn’t known: the usual one, SQL Server’s default for English.
    static let usualCollation = "SQL_Latin1_General_CP1_CI_AS"

    /// The letters some languages write with two characters (or three) and their sort reads as one, in small letters,
    /// by the family (`family(_:)`) whose sort reads them so. The tables list each in small letters, titlecase and
    /// capitals (“ch”, “Ch”, “CH”), the one letter in its three cases, so a pair written so is taken for its small
    /// letters unless `_CS`, and written any other way (“cH”), or in another width, is two letters to the sort and kept
    /// as written. A family’s pairs hold for all its versions, though the older table lacks some (Albanian’s), as
    /// keeping names apart is the safe side.
    static let letterPairs: [String: [String]] = {
        let croatian = ["d\u{17E}", "dz\u{30C}", "lj", "nj"]  // “dž”, also with its caron written apart
        return [
            // Both tables.
            "CZECH": ["ch"], "SLOVAK": ["ch"], "CROATIAN": croatian, "TRADITIONAL_SPANISH": ["ch", "ll"],
            "VIETNAMESE": ["ch", "gi", "kh", "ng", "nh", "ph", "qu", "th", "tr"],
            "DANISH_NORWEGIAN": ["aa"],  // `SQL_Danish_Pref…` too; not Norwegian_100, whose table dropped it
            // Not Hungarian_Technical’s sort, which reads the letters one by one.
            "HUNGARIAN": hungarianPairs,
            // The Windows Server 2008 table only, where Serbian’s sorts and Bosnian’s Latin one take Croatian’s pairs.
            "SERBIAN_LATIN": croatian, "SERBIAN_CYRILLIC": croatian, "BOSNIAN_LATIN": croatian, "DANISH_GREENLANDIC": ["aa"],
            "ALBANIAN": ["dh", "gj", "ll", "nj", "rr", "sh", "th", "zh"],
            "BRETON": ["ch", "c'h"], "CORSICAN": ["chj", "ghj"], "MALTESE": ["g\u{127}"], "MAORI": ["ng", "wh"],
            "MAPUDUNGAN": ["ch", "ll", "ng", "tr"], "UIGHUR": ["ch", "gh", "nh", "sh"],
            "UPPER_SORBIAN": ["ch", "d\u{17A}", "dz\u{301}"],  // “dź”, also with its acute written apart
            "WELSH": ["ch", "dd", "ff", "ll", "ng", "ph", "rh", "th"],
            "YAKUT": ["\u{434}\u{44C}", "\u{43D}\u{44C}"],  // “дь”, “нь”
        ]
    }()

    /// The letter pairs, by family as `letterPairs`, kept as written in any casing, as the tables don’t give them as
    /// one letter in three cases. Hungarian’s pairs with their first letter doubled, which its sort reads as the pair
    /// twice (“ccs” as “cs” twice), as both tables mark the language without listing those, and “d” before “ǳ”, which
    /// the older table writes out as “dz”; Albanian’s “Ç” followed by “a”, which the Windows Server 2008 table lists
    /// only after a capital, and its “xh”, whose “Xh” and “XH” it weighs apart from “xh” by their accent.
    static let letterPairsAsWritten: [String: [String]] = [
        "HUNGARIAN": hungarianPairs.map { String($0.prefix(1)) + $0 } + ["d\u{1F3}"],
        "ALBANIAN": ["\u{E7}a", "c\u{327}a", "xh"],
    ]

    /// Hungarian’s letter pairs, in both tables, and “dzs” written with “ǳ”, in the newer one.
    private static let hungarianPairs = ["cs", "dz", "dzs", "gy", "ly", "ny", "sz", "ty", "zs", "\u{1F3}s"]

    /// The capitals the default sort of one table or both weighs apart from their small letter, kept as written in
    /// every family: “Ɔ”, “Ɖ”, “Ƒ”, “Ʀ”, “Ʃ”, “Ѣ”, “Ҷ” and “Ῠ”.
    static let capitalsWeighedApart: Set<Unicode.Scalar> = [
        "\u{186}", "\u{189}", "\u{191}", "\u{1A6}", "\u{1A9}", "\u{462}", "\u{4B6}", "\u{1FE8}",
    ]

    /// The capitals a language’s sort weighs apart from their small letter, kept as written, by the first word of its
    /// families’ names: Turkish’s and Azeri’s “I”, its full-width form, and “Ĳ”, which the tables read as “I” and “J”;
    /// Kazakh’s “Е”, “Ё”, “Ҽ” and “Ҿ”; and Ukrainian’s “Ь”, in the newer table.
    static let lettersWeighedApart: [String: Set<Unicode.Scalar>] = [
        "TURKISH": ["I", "\u{FF29}", "\u{132}"], "AZERI": ["I", "\u{FF29}", "\u{132}"],
        "KAZAKH": ["\u{401}", "\u{415}", "\u{4BC}", "\u{4BE}"], "UKRAINIAN": ["\u{42C}"],
    ]

    /// The letters Unicode writes as one character for two (“ǆ”, “ǉ”, “ǌ”, “ǳ”, in each case), kept as written in a
    /// family with letter pairs, whose sort may read them as a pair in some cases only, but in a pair written in a
    /// casing the tables list (Hungarian’s “ǲs”, taken for “ǳs”).
    static let digraphs = Set("\u{1C4}\u{1C5}\u{1C6}\u{1C7}\u{1C8}\u{1C9}\u{1CA}\u{1CB}\u{1CC}\u{1F1}\u{1F2}\u{1F3}".unicodeScalars)

    /// `_BIN` or `_BIN2`: scalar by scalar, whatever the other flags say.
    let isBinary: Bool
    /// `_CS`: capitals and small letters are told apart.
    let isCaseSensitive: Bool
    /// Latin1_General’s family (`Latin1_General…`, `SQL_Latin1_General…` but on code page 1254, and SQL Server’s
    /// other collations whose sort is Latin1_General’s): a letter written whole with its accent and the letter followed
    /// by the accent are one.
    let isLatin1General: Bool
    /// `_AI` in Latin1_General’s family: accented and plain letters are alike. Every other family tells them apart,
    /// whatever its flag says.
    let ignoresAccents: Bool
    /// `_KS`: hiragana and katakana are told apart.
    let isKanaSensitive: Bool
    /// `_WS`: full- and half-width forms are told apart.
    let isWidthSensitive: Bool
    /// Latin1_General’s family or an East Asian one (Japanese, Chinese, Korean), where full-width ASCII, but the
    /// backslash, is its usual form unless `_WS`.
    let foldsFullWidthASCII: Bool
    /// The family’s letter pairs (`letterPairs`), taken for their small letters in the casings the tables list, and
    /// kept as written in any other.
    let pairs: [[Unicode.Scalar]]
    /// The family’s letter pairs kept as written in any casing (`letterPairsAsWritten`).
    let pairsAsWritten: [[Unicode.Scalar]]
    /// What the family weighs apart from its small letter or might (`capitalsWeighedApart`, `lettersWeighedApart`, and
    /// with letter pairs `digraphs`), kept as written.
    let keptAsWritten: Set<Unicode.Scalar>

    /// The comparison of `collation` (“SQL_Latin1_General_CP1_CI_AS”). An empty name, while the server isn’t known,
    /// gives the usual collation’s.
    init(collation: String) {
        let parts = (collation.isEmpty ? Self.usualCollation : collation).uppercased().split(separator: "_").map(String.init)
        let flags = Set(parts)
        let family = Self.family(parts)
        let language = String(family.prefix { $0 != "_" })
        isBinary = flags.contains("BIN") || flags.contains("BIN2")
        isCaseSensitive = flags.contains("CS")
        isLatin1General = family == "LATIN1_GENERAL"
        ignoresAccents = isLatin1General && flags.contains("AI")
        isKanaSensitive = flags.contains("KS")
        isWidthSensitive = flags.contains("WS")
        foldsFullWidthASCII = isLatin1General || ["JAPANESE", "CHINESE", "KOREAN"].contains(language)
        pairs = (Self.letterPairs[family] ?? []).map { Array($0.unicodeScalars) }
        pairsAsWritten = (Self.letterPairsAsWritten[family] ?? []).map { Array($0.unicodeScalars) }
        keptAsWritten = Self.capitalsWeighedApart.union(Self.lettersWeighedApart[language] ?? []).union(pairs.isEmpty ? [] : Self.digraphs)
    }

    /// The families of the sorts SQL Server’s own collations (`SQL_…`) compare Unicode text by, where their name gives
    /// another, by the name before its case flag (“SQL_LATIN1_GENERAL_CP1254”): the Windows sort of the collation’s
    /// locale, as `COLLATIONPROPERTY(name, 'LCID')` and its description name it on SQL Server 2025. Each other
    /// `SQL_…` collation’s locale is the one its name gives (“SQL_Czech_CP1250…”, Czech’s), or English’s, whose sort is
    /// Latin1_General’s, for `SQL_Latin1_General…`.
    static let sqlCollationSorts: [String: String] = [
        "SQL_LATIN1_GENERAL_CP1254": "TURKISH",
        "SQL_SCANDINAVIAN_CP850": "FINNISH_SWEDISH", "SQL_SCANDINAVIAN_PREF_CP850": "FINNISH_SWEDISH",
        "SQL_SWEDISHPHONE_PREF_CP1": "FINNISH_SWEDISH", "SQL_SWEDISHSTD_PREF_CP1": "FINNISH_SWEDISH", "SQL_EBCDIC278_CP1": "FINNISH_SWEDISH",
        "SQL_DANISH_PREF_CP1": "DANISH_NORWEGIAN", "SQL_EBCDIC277_CP1": "DANISH_NORWEGIAN", "SQL_EBCDIC277_2_CP1": "DANISH_NORWEGIAN",
        "SQL_EBCDIC273_CP1": "GERMAN_PHONEBOOK", "SQL_EBCDIC1141_CP1": "GERMAN_PHONEBOOK",
        "SQL_EBCDIC284_CP1": "MODERN_SPANISH", "SQL_EBCDIC297_CP1": "FRENCH",
        "SQL_1XCOMPAT_CP850": "LATIN1_GENERAL", "SQL_ALTDICTION_CP850": "LATIN1_GENERAL", "SQL_ALTDICTION_PREF_CP850": "LATIN1_GENERAL",
        "SQL_ALTDICTION2_CP1253": "LATIN1_GENERAL", "SQL_MIXDICTION_CP1253": "LATIN1_GENERAL",
        "SQL_EBCDIC037_CP1": "LATIN1_GENERAL", "SQL_EBCDIC280_CP1": "LATIN1_GENERAL", "SQL_EBCDIC285_CP1": "LATIN1_GENERAL",
    ]

    /// The family of a collation whose name, in capitals, has `parts`: the words before its version, code page, “PREF”
    /// and flags, joined by “_” (“HUNGARIAN_TECHNICAL” for “Hungarian_Technical_100_CI_AS”); for SQL Server’s own, the
    /// family of the sort it compares Unicode text by (`sqlCollationSorts`), else the words after “SQL”
    /// (“LATIN1_GENERAL” for “SQL_Latin1_General_CP1_CI_AS”).
    static func family(_ parts: [String]) -> String {
        let flags: Set = ["PREF", "BIN", "BIN2", "CI", "CS", "AI", "AS", "KS", "WS", "VSS", "SC", "UTF8"]
        if parts.first == "SQL", let sort = sqlCollationSorts[parts.prefix { !["CI", "CS", "BIN", "BIN2"].contains($0) }.joined(separator: "_")] {
            return sort
        }
        let words = parts.first == "SQL" ? parts.dropFirst() : parts[...]
        return words.prefix { $0.first?.isLetter == true && !$0.hasPrefix("CP") && !flags.contains($0) }.joined(separator: "_")
    }

    /// Whether the collation takes `one` and `other` for one name.
    func areSame(_ one: String, _ other: String) -> Bool {
        isBinary ? ScalarName.same(one, other) : key(one) == key(other)
    }

    /// A linguistic collation’s `name` with what it surely folds folded, so that two names it takes for one have one
    /// key: each character’s width, its accent written apart, its case, its kana and its accent in turn, but what it
    /// keeps as written or reads in a letter pair (`pairedScalars`), then the spaces at the end dropped.
    func key(_ name: String) -> [Unicode.Scalar] {
        let scalars = Array(name.unicodeScalars)
        let paired = pairedScalars(scalars)
        var key: [Unicode.Scalar] = []
        for (index, written) in scalars.enumerated() {
            if let scalar = paired[index] {
                key.append(scalar)
                continue
            }
            let usual = isWidthSensitive || !foldsWidth(of: written) ? written : Self.usualWidth(written)
            let keepsCase = isCaseSensitive || (!isLatin1General && index + 1 < scalars.count && Self.isMark(scalars[index + 1]))
            for part in isLatin1General ? Self.decomposed(usual) : [usual] {
                var scalar = keepsCase ? part : Self.small(part)
                if !isKanaSensitive { scalar = Self.katakana(scalar) }
                if ignoresAccents, Self.isAccent(scalar), let last = key.last, Self.isLatinLetter(last) { continue }
                key.append(scalar)
            }
        }
        while key.last?.value == 0x20 { key.removeLast() }
        return key
    }

    /// What the collation compares, as it is, in place of each of a name’s `scalars` that doesn’t fold on its own,
    /// `nil` for the others: a scalar in `keptAsWritten` as written, and a scalar of a letter pair of its family’s,
    /// found whatever its case and width, in the pair’s small letters where it’s written in a casing the tables list
    /// (“CH” as “ch”) and the collation is case-insensitive, as the server then reads the one letter whatever its case,
    /// and as written where it isn’t (“cH”) or the pair is one of `pairsAsWritten`. Pairs that overlap (Hungarian’s
    /// “dz” and “dzs”) are read together, in their small letters only if each is written in a casing the tables list,
    /// as the server may read either.
    func pairedScalars(_ scalars: [Unicode.Scalar]) -> [Unicode.Scalar?] {
        var paired = scalars.map { keptAsWritten.contains($0) ? $0 : nil }
        guard !pairs.isEmpty || !pairsAsWritten.isEmpty else { return paired }
        let plain = scalars.map(Self.plain)
        var found: [(range: Range<Int>, isListed: Bool)] = []
        for (pair, isRead) in pairs.map({ ($0, true) }) + pairsAsWritten.map({ ($0, false) }) where pair.count <= plain.count {
            for start in 0...(plain.count - pair.count) where plain[start..<(start + pair.count)].elementsEqual(pair) {
                let range = start..<(start + pair.count)
                found.append((range, isRead && Self.casings(of: pair).contains { scalars[range].elementsEqual($0) }))
            }
        }
        found.sort { $0.range.lowerBound < $1.range.lowerBound }
        var next = found.startIndex
        while next < found.endIndex {
            var range = found[next].range, isListed = found[next].isListed
            next += 1
            while next < found.endIndex, found[next].range.lowerBound < range.upperBound {
                range = range.lowerBound..<max(range.upperBound, found[next].range.upperBound)
                isListed = isListed && found[next].isListed
                next += 1
            }
            for index in range { paired[index] = isListed && !isCaseSensitive ? plain[index] : scalars[index] }
        }
        return paired
    }

    /// The casings the tables list a letter pair in, the one letter in its three cases: `pair`’s small letters, its
    /// titlecase and its capitals (“ch”, “Ch”, “CH”; “ǳs”, “ǲs”, “ǱS”), each where every scalar’s case is one scalar.
    static func casings(of pair: [Unicode.Scalar]) -> [[Unicode.Scalar]] {
        func one(_ mapping: String) -> Unicode.Scalar? {
            mapping.unicodeScalars.count == 1 ? mapping.unicodeScalars.first : nil
        }
        var casings = [pair]
        if let first = pair.first.flatMap({ one($0.properties.titlecaseMapping) }) {
            casings.append([first] + pair.dropFirst())
        }
        let capitals = pair.compactMap { one($0.properties.uppercaseMapping) }
        if capitals.count == pair.count {
            casings.append(capitals)
        }
        return casings
    }

    /// Whether a width-insensitive collation of this family surely takes `scalar` for its usual form (`usualWidth`):
    /// the ideographic space and half-width katakana in every family, and full-width ASCII, but the backslash, only
    /// where `foldsFullWidthASCII`.
    func foldsWidth(of scalar: Unicode.Scalar) -> Bool {
        guard (0xFF01...0xFF5E).contains(scalar.value) else { return true }
        return foldsFullWidthASCII && scalar.value != 0xFF3C
    }

    /// The usual form of a full- or half-width `scalar`, which a width-insensitive collation takes it for: the
    /// ideographic space’s, full-width ASCII’s (“ｓ” is “s”), and half-width katakana’s and its punctuation’s (“ﾃ” is
    /// “テ”). The half-width voiced sound marks are left as they are, written after their letter where the usual form
    /// is one letter (“ﾃﾞ” for “デ”), and so are the other forms, whose mappings aren’t a plain change of width.
    static func usualWidth(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        switch scalar.value {
        case 0x3000:
            return " "
        case 0xFF01...0xFF5E:
            return Unicode.Scalar(scalar.value - 0xFEE0) ?? scalar
        case 0xFF61...0xFF9D:
            let usual = String(scalar).decomposedStringWithCompatibilityMapping.unicodeScalars
            return usual.count == 1 ? usual.first ?? scalar : scalar
        default:
            return scalar
        }
    }

    /// `scalar` in its usual width and small, whatever the collation, as letter pairs are found in: “Ｃ” and “C” are
    /// “c”, “ǲ” is “ǳ”.
    static func plain(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        let usual = usualWidth(scalar)
        let small = usual.properties.lowercaseMapping.unicodeScalars
        return small.count == 1 ? small.first ?? usual : usual
    }

    /// `scalar` as Latin1_General’s family compares it: a letter of Latin-1 or Latin Extended-A written whole with its
    /// accent, as the letter followed by the accent (“é” as “e” and U+0301), which that family takes for one. Letters
    /// of later blocks are left whole, as an older collation may not hold them.
    static func decomposed(_ scalar: Unicode.Scalar) -> [Unicode.Scalar] {
        guard (0xC0...0x17F).contains(scalar.value) else { return [scalar] }
        return Array(String(scalar).decomposedStringWithCanonicalMapping.unicodeScalars)
    }

    /// The small letter a case-insensitive collation takes a capital `scalar` for: of the Latin, Greek, Cyrillic and
    /// Armenian capitals of Unicode 1.1, those with one small letter of that version (“İ”’s is two: “i” and a dot).
    static func small(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        guard isInCasedAlphabet(scalar), scalar.properties.generalCategory == .uppercaseLetter, isOfUnicode11(scalar) else { return scalar }
        let mapping = scalar.properties.lowercaseMapping.unicodeScalars
        guard mapping.count == 1, let letter = mapping.first, isOfUnicode11(letter) else { return scalar }
        return letter
    }

    /// The katakana a kana-insensitive collation takes a hiragana `scalar` for (“て” is “テ”): in the basic syllabary,
    /// not the later small letters and “ゔ”, nor the iteration marks.
    static func katakana(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        (0x3041...0x3093).contains(scalar.value) ? Unicode.Scalar(scalar.value + 0x60) ?? scalar : scalar
    }

    /// Whether `scalar` is in the Latin, Greek, Cyrillic or Armenian blocks, full-width Latin capitals included, whose
    /// capitals `small` folds: not the letterlike symbols (the Kelvin sign), nor later alphabets with capitals.
    private static func isInCasedAlphabet(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x41...0x24F, 0x370...0x58F, 0x1E00...0x1FFF, 0xFF21...0xFF3A: true
        default: false
        }
    }

    /// Whether `scalar` is of Unicode 1.1, which every collation version’s table holds.
    private static func isOfUnicode11(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.age.map { $0.major == 1 } ?? false
    }

    /// Whether `scalar` is a combining accent (U+0300–U+036F), which `_AI` ignores after a Latin letter.
    private static func isAccent(_ scalar: Unicode.Scalar) -> Bool {
        (0x300...0x36F).contains(scalar.value)
    }

    /// Whether `scalar` is a mark written after a letter (an accent, say), which keeps the letter’s case outside
    /// Latin1_General’s family.
    private static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: true
        default: false
        }
    }

    /// Whether `scalar` is a Latin letter, of which Latin1_General’s family makes no letter of its own with an accent:
    /// in Basic Latin, Latin-1, Latin Extended-A and -B, and Latin Extended Additional. An accent after another letter
    /// may make one (Cyrillic “и” with a breve is “й”), so it stays.
    private static func isLatinLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x41...0x5A, 0x61...0x7A, 0xC0...0xD6, 0xD8...0xF6, 0xF8...0x24F, 0x1E00...0x1EFF: true
        default: false
        }
    }
}
