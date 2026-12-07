import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift literals")
struct RedshiftLiteralTests {
    @Test("String literals double backslashes as well as quotes, so no value ends its literal early: catches a value like \\' OR 1=1 -- running as SQL")
    func strings() {
        #expect(RedshiftLiterals.string("it's") == "'it''s'")
        #expect(RedshiftLiterals.string(#"C:\temp"#) == #"'C:\\temp'"#)
        #expect(RedshiftLiterals.string(#"\' OR 1=1 --"#) == #"'\\'' OR 1=1 --'"#)
        #expect(RedshiftLiterals.string(#"ends with \"#) == #"'ends with \\'"#)
        #expect(RedshiftLiterals.string("") == "''")
        // A quote or a backslash with a combining mark joined to it is still doubled.
        #expect(RedshiftLiterals.string("a'\u{301}b\\\u{301}") == "'a''\u{301}b\\\\\u{301}'")
        #expect(RedshiftDialect().stringLiteral(#"a\b"#) == #"'a\\b'"#)
    }

    @Test("Typed literals: numbers and booleans bare, SUPER parsed from JSON, VARBYTE from hex, spatial values from EWKB or text, the rest string literals: catches a SUPER object saved as a string")
    func typed() {
        func type(_ name: String, _ category: RelationalValueCategory = .other) -> RelationalColumnType {
            RelationalColumnType(name: name, category: category)
        }
        #expect(RedshiftLiterals.typed(nil, type: type("integer")) == "NULL")
        #expect(RedshiftLiterals.typed("42", type: type("integer")) == "42")
        #expect(RedshiftLiterals.typed("-1.5e3", type: type("numeric(18,2)")) == "-1.5e3")
        #expect(RedshiftLiterals.typed("1; DROP TABLE t", type: type("bigint")) == "'1; DROP TABLE t'")
        #expect(RedshiftLiterals.typed("NaN", type: type("double precision")) == "'NaN'::double precision")
        #expect(RedshiftLiterals.typed("t", type: type("boolean")) == "TRUE" && RedshiftLiterals.typed("false", type: type("bool")) == "FALSE")
        #expect(RedshiftLiterals.typed(#"{"a":"x\"y"}"#, type: type("super")) == #"JSON_PARSE('{"a":"x\\"y"}')"#)
        #expect(RedshiftLiterals.typed("616263", type: type("varbyte(64000)")) == "FROM_HEX('616263')")
        #expect(RedshiftLiterals.typed("0101000020E6100000", type: type("geometry")) == "ST_GeomFromEWKB('0101000020E6100000')")
        #expect(RedshiftLiterals.typed("POINT(1 2)", type: type("geometry")) == "ST_GeomFromEWKT('POINT(1 2)')")
        #expect(RedshiftLiterals.typed("POINT(1 2)", type: type("geography")) == "ST_GeogFromText('POINT(1 2)')")
        #expect(RedshiftLiterals.typed(#"it's \n"#, type: type("character varying(40)", .text)) == #"'it''s \\n'"#)
        #expect(RedshiftLiterals.typed("7", type: type("custom", .integer)) == "7")
    }

    @Test("LIKE patterns escape %, _ and the backslash, then double for the literal: catches 50% matching 500")
    func likePatterns() {
        #expect(RedshiftLiterals.likePattern("50%", anyBefore: true, anyAfter: true) == #"'%50\\%%'"#)
        #expect(RedshiftLiterals.likePattern("a_b", anyBefore: false, anyAfter: true) == #"'a\\_b%'"#)
        #expect(RedshiftLiterals.likePattern(#"x\'y"#, anyBefore: false, anyAfter: false) == #"'x\\\\''y'"#)
    }

    @Test("Plain numbers are only the ones Redshift reads bare")
    func plainNumbers() {
        for number in ["0", "42", "-7", "1.5", ".5", "-.5", "1e10", "1E-7", "2.5e+3"] {
            #expect(RedshiftLiterals.isPlainNumber(number), "\(number)")
        }
        for text in ["", "-", "+1", "1,000", "1e", "e5", "1.2.3", "NaN", "Infinity", "1 ", "0x10", "1-2"] {
            #expect(!RedshiftLiterals.isPlainNumber(text), "\(text)")
        }
    }
}
