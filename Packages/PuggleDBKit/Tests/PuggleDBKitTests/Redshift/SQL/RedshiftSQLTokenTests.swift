import Foundation
import Testing
@testable import PuggleDBKit

/// How Redshift's SQL is read into tokens: strings where a backslash escapes, dollar-quoted bodies, comments that nest,
/// parameters, operators, and the literals PuggleDB writes read back whole.
@Suite("Redshift SQL tokens")
struct RedshiftSQLTokenTests {
    /// Each token as `kind text`.
    private func lex(_ text: String, reading: RedshiftSQLSource.Reading = .redshift) -> [String] {
        let source = RedshiftSQLSource(text, reading: reading)
        return source.tokens.map { "\($0.kind) \(source.text(of: $0))\($0.isUnterminated ? " …" : "")" }
    }

    private static let plainBackslashes = RedshiftSQLSource.Reading(backslashEscapes: false, nestedComments: true)
    private static let flatComments = RedshiftSQLSource.Reading(backslashEscapes: true, nestedComments: false)
    private static let readings: [RedshiftSQLSource.Reading] = [
        .redshift, plainBackslashes, flatComments, RedshiftSQLSource.Reading(backslashEscapes: false, nestedComments: false),
    ]

    @Test("Strings: a backslash escapes the character after it and '' is a quote: catches 'it\\'s' read as two strings, and 'C:\\' read as closed")
    func strings() {
        #expect(lex(#"SELECT 'it\'s', 'a''b', 'C:\\'"#) == [
            "word SELECT", #"string 'it\'s'"#, "punctuation ,", "string 'a''b'", "punctuation ,", #"string 'C:\\'"#,
        ])
        #expect(lex(#"SELECT 'C:\'"#) == ["word SELECT", #"string 'C:\' …"#])
        #expect(lex(#"'a\'s' OR x = 'c'"#) == [#"string 'a\'s'"#, "word OR", "word x", "operator =", "string 'c'"])
        // With backslashes as plain text (a reading the read-only check also uses), the same text splits elsewhere.
        #expect(lex(#"'a\'s' OR x = 'c'"#, reading: Self.plainBackslashes) == [#"string 'a\'"#, "word s", "string ' OR x = '", "word c", "string ' …"])
        // There, a B just after a string's end begins a bit string.
        #expect(lex(#"'a\'b' OR x = 'c'"#, reading: Self.plainBackslashes) == [#"string 'a\'"#, "string b' OR x = '", "word c", "string ' …"])
        // E'…', N'…', B'…' and X'…', in either case; E'…' always escapes.
        #expect(lex(#"E'\'' e'x' N'y' n'z' B'101' X'1F' b'0' x'f'"#).allSatisfy { $0.hasPrefix("string ") && !$0.hasSuffix("…") })
        #expect(lex(#"E'a\'b'"#, reading: Self.plainBackslashes) == [#"string E'a\'b'"#])
        // A word just before a quote isn't a prefix.
        #expect(lex("date'2024-01-01'") == ["word date", "string '2024-01-01'"])
    }

    @Test("A string's value: escapes read, doubled quotes undoubled, dollar-quoted bodies as written")
    func stringValues() {
        func value(_ text: String, reading: RedshiftSQLSource.Reading = .redshift) -> String? {
            let source = RedshiftSQLSource(text, reading: reading)
            return source.tokens.first.flatMap(source.stringValue)
        }
        #expect(value(#"'it\'s'"#) == "it's")
        #expect(value("'it''s'") == "it's")
        #expect(value(#"'a\tb\nc\\d\qe'"#) == "a\tb\nc\\dqe")
        #expect(value(#"'\101\60'"#) == "A0")
        #expect(value(#"'a\\b'"#, reading: Self.plainBackslashes) == #"a\\b"#)
        #expect(value(#"E'\x'"#, reading: Self.plainBackslashes) == "x")
        #expect(value(#"$$a'b\c;$$"#) == #"a'b\c;"#)
        #expect(value("$fn$ x $$ y $fn$") == " x $$ y ")
        #expect(value("N'Zoë'") == "Zoë")
    }

    @Test("Dollar-quoted bodies run to the same tag, case and all, and hold anything: catches a body's semicolon or quote ending it")
    func dollarQuotes() {
        #expect(lex("$$a; 'b$$ x") == ["string $$a; 'b$$", "word x"])
        #expect(lex("$body$ $$ ; $Body$ $body$;") == ["string $body$ $$ ; $Body$ $body$", "punctuation ;"])
        #expect(lex("$$ never closed;") == ["string $$ never closed; …"])
        #expect(lex("$1 + $12") == ["parameter $1", "operator +", "parameter $12"])
        // A `$` inside a name is part of it, so it opens nothing.
        #expect(lex("a$b$ x") == ["word a$b$", "word x"])
        #expect(lex("$a") == ["operator $", "word a"])
    }

    @Test("Comments: -- to the line's end, /* */ nested; a comment cuts an operator: catches /* /* */ */ read as closed early")
    func comments() {
        #expect(lex("/* a /* b */ c */ SELECT") == ["comment /* a /* b */ c */", "word SELECT"])
        #expect(lex("/* a /* b */ c */ SELECT", reading: Self.flatComments) == ["comment /* a /* b */", "word c", "operator */", "word SELECT"])
        #expect(lex("SELECT 1--x\n2") == ["word SELECT", "number 1", "comment --x", "number 2"])
        #expect(lex("a+/*c*/b") == ["word a", "operator +", "comment /*c*/", "word b"])
        #expect(lex("a--b") == ["word a", "comment --b"])
        #expect(lex("/* open") == ["comment /* open …"])
    }

    @Test("Names, numbers, parameters, casts and operators")
    func otherTokens() {
        #expect(lex("SELECT \"a\"\"b\", #temp_orders, t.\"Mixed Case\" FROM x") == [
            "word SELECT", "quoted \"a\"\"b\"", "punctuation ,", "word #temp_orders", "punctuation ,", "word t", "punctuation .",
            "quoted \"Mixed Case\"", "word FROM", "word x",
        ])
        #expect(lex("1.5e3 .5 1e-3 t.1") == ["number 1.5e3", "number .5", "number 1e-3", "word t", "punctuation .", "number 1"])
        #expect(lex("x::int = :id AND :Other") == [
            "word x", "operator ::", "word int", "operator =", "parameter :id", "word AND", "parameter :Other",
        ])
        #expect(lex("a=-1 AND b<>2 AND c!=3 AND d @- e") == [
            "word a", "operator =", "operator -", "number 1", "word AND", "word b", "operator <>", "number 2", "word AND", "word c",
            "operator !=", "number 3", "word AND", "word d", "operator @-", "word e",
        ])
        #expect(lex("\"open") == ["quoted \"open …"])
        #expect(lex("a[0].b") == ["word a", "punctuation [", "number 0", "punctuation ]", "punctuation .", "word b"])
    }

    @Test("Names resolve as Redshift resolves them: folded to lower case, quoted ones too unless the session keeps their case")
    func names() {
        let source = RedshiftSQLSource("Orders \"Orders\" \"a\"\"b\" #Temp")
        #expect(source.tokens.map { source.name($0) } == ["orders", "orders", "a\"b", "#temp"])
        #expect(source.tokens.map { source.name($0, caseSensitive: true) } == ["orders", "Orders", "a\"b", "#temp"])
        #expect(RedshiftSQLNames.resolved("\"Sales\"") == "sales" && RedshiftSQLNames.resolved("\"Sales\"", caseSensitive: true) == "Sales")
        #expect(RedshiftSQLNames.resolved("Sales") == "sales" && RedshiftSQLNames.resolved("Sales", caseSensitive: true) == "sales")
        // Only ASCII letters fold.
        #expect(RedshiftSQLNames.folded("ÉTÉ Ab") == "ÉtÉ ab")
    }

    // MARK: Literals read back

    /// Values that have ended literals early in one reading or another.
    private static let handwritten: [String] = [
        "", "it's", "''", #"\"#, #"\\"#, #"\'"#, #"\\'"#, #"\' OR 1=1 --"#, #"ends with \"#, #"C:\temp\"#, "'; DELETE FROM t; --",
        #"\'; DELETE FROM t; --"#, "$$; DELETE FROM t; $$", "*/ DELETE FROM t /*", "/* DELETE FROM t", "-- DELETE FROM t",
        "line\nbreak\r\n", #"\047"#, #"\x27"#, "a'\u{301}b\\\u{301}", "'\u{301}", "\\\u{301}'", "🐶'\\🐶", "\"quoted\"", "E'x'", "\t\u{B}\u{C}",
        "%_\\%", String(repeating: "\\", count: 7) + "'",
    ]

    /// Values made of the pieces that matter to a string's end, in a repeatable order.
    private static func generatedValues(count: Int) -> [String] {
        let pieces = ["'", "\\", "\"", "$", "$$", "-", "--", "/*", "*/", ";", "\n", "\r", "a", "Z", "é", "e\u{301}", "\u{301}", "🐶", "E", " ",
                      "''", "\\'", "%", "_", ":x", "$1"]
        var generator = RedshiftSQLTestGenerator(seed: 0x5EED_CAFE)
        return (0..<count).map { _ in
            let length = Int.random(in: 0...12, using: &generator)
            return (0..<length).map { _ in pieces.randomElement(using: &generator)! }.joined()
        }
    }

    /// The value with each backslash doubled, as a reading that takes backslashes as plain text reads the literal.
    private static func backslashesDoubled(_ value: String) -> String {
        String(String.UnicodeScalarView(value.unicodeScalars.flatMap { $0 == "\\" ? [$0, $0] : [$0] }))
    }

    @Test("Every string literal reads back as one closed string with its value, whichever way backslashes and comments are read: catches a value that ends its literal early and runs the rest as SQL")
    func literalsReadBack() {
        let dialect = RedshiftDialect()
        for value in Self.handwritten + Self.generatedValues(count: 3000) {
            let literal = RedshiftLiterals.string(value)
            #expect(dialect.stringLiteral(value) == literal)
            for reading in Self.readings {
                let source = RedshiftSQLSource(literal, reading: reading)
                #expect(source.tokens.count == 1 && source.tokens[0].kind == .string && !source.tokens[0].isUnterminated
                        && source.tokens[0].range == NSRange(location: 0, length: literal.utf16.count), "\(literal) in \(reading)")
                let expected = reading.backslashEscapes ? value : Self.backslashesDoubled(value)
                #expect(source.tokens.first.flatMap(source.stringValue) == expected, "\(literal) in \(reading)")
            }
            // In a statement, it ends where it should: what follows it is the statement's, not the string's.
            let sql = "SELECT " + literal + " AS v; SELECT 2"
            #expect(dialect.statements(in: sql).map(\.text) == ["SELECT " + literal + " AS v", "SELECT 2"], "\(literal)")
            #expect(dialect.readOnlyRefusal(sql) == nil, "\(literal)")
            #expect(dialect.readOnlyRefusal("SELECT " + literal + "; DELETE FROM t") == "This connection is read-only, so it can’t run DELETE.")
        }
    }

    @Test("Typed literals and LIKE patterns read back whole too: catches a SUPER or LIKE value ending its literal early")
    func typedLiteralsReadBack() {
        let dialect = RedshiftDialect()
        for value in Self.handwritten + Self.generatedValues(count: 500) {
            for typeName in ["character varying(256)", "super", "varbyte", "geometry", "hllsketch", "integer", "boolean", "double precision"] {
                let literal = dialect.typedLiteral(value, type: RelationalColumnType(name: typeName, category: .other))
                for reading in Self.readings {
                    let source = RedshiftSQLSource(literal, reading: reading)
                    let strings = source.tokens.filter { $0.kind == .string }
                    #expect(strings.count <= 1 && !source.tokens.contains(where: \.isUnterminated) && !source.tokens.contains { $0.kind == .comment },
                            "\(literal) in \(reading)")
                    #expect(!source.tokens.contains { source.isMark($0, ";") }, "\(literal) in \(reading)")
                    if reading == .redshift, let string = strings.first {
                        #expect(source.stringValue(string) == value, "\(literal)")
                    }
                }
            }
            let pattern = RedshiftLiterals.likePattern(value, anyBefore: true, anyAfter: true)
            for reading in Self.readings {
                let source = RedshiftSQLSource(pattern, reading: reading)
                #expect(source.tokens.count == 1 && source.tokens[0].kind == .string && !source.tokens[0].isUnterminated, "\(pattern) in \(reading)")
            }
        }
    }
}

/// SplitMix64: the same values on every run, so a failing value can be found again.
private struct RedshiftSQLTestGenerator: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
