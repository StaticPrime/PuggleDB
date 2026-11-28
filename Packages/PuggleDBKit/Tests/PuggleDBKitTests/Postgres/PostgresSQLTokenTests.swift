import Foundation
import Testing
@testable import PuggleDBKit

/// The tokens the PostgreSQL editor colors statements by.
@Suite("PostgreSQL tokens")
struct PostgresSQLTokenTests {
    /// Each token's kind and text.
    private static func tokens(_ text: String) -> [(PostgresSQL.TokenKind, String)] {
        let units = Array(text.utf16)
        return PostgresSQL.tokens(in: text).map { token in
            (token.kind, String(decoding: units[token.range.location..<NSMaxRange(token.range)], as: UTF16.self))
        }
    }

    private static func kinds(_ text: String) -> [PostgresSQL.TokenKind] { tokens(text).map(\.0) }
    private static func texts(_ text: String) -> [String] { tokens(text).map(\.1) }

    /// The kind of the first token written exactly `word`.
    private static func kind(of word: String, in text: String) -> PostgresSQL.TokenKind? {
        tokens(text).first { $0.1 == word }?.0
    }

    @Test("A statement reads as keywords, identifiers, functions, operators, numbers, strings and punctuation")
    func statement() {
        let tokens = Self.tokens("SELECT name, count(*) FROM orders WHERE total >= 10.5 AND status <> 'cancelled';")
        #expect(tokens.map(\.1) == ["SELECT", "name", ",", "count", "(", "*", ")", "FROM", "orders", "WHERE", "total", ">=", "10.5", "AND",
                                    "status", "<>", "'cancelled'", ";"])
        #expect(tokens.map(\.0) == [.keyword, .identifier, .punctuation, .function, .punctuation, .operator, .punctuation, .keyword,
                                    .identifier, .keyword, .identifier, .operator, .number, .keyword, .identifier, .operator, .string,
                                    .punctuation])
    }

    @Test("Every kind of string is one token: E'…' with backslash escapes, U&'…', B'…', X'…', N'…' and dollar quotes with tags")
    func strings() {
        #expect(Self.texts(#"SELECT 'it''s', E'a\'b', U&'d\0061t', B'1010', X'1F', N'nat'"#)
                    == ["SELECT", "'it''s'", ",", #"E'a\'b'"#, ",", #"U&'d\0061t'"#, ",", "B'1010'", ",", "X'1F'", ",", "N'nat'"])
        #expect(Self.kinds(#"SELECT e'\\', 'x'"#) == [.keyword, .string, .punctuation, .string])
        // In a standard string a backslash is just a character, so the quote after it ends the string.
        #expect(Self.texts(#"SELECT 'a\', 'b'"#) == ["SELECT", #"'a\'"#, ",", "'b'"])
        let dollar = "CREATE FUNCTION f() RETURNS int AS $body$ SELECT 'x'; $$ inner $$ $body$ LANGUAGE sql"
        #expect(Self.tokens(dollar).contains { $0 == (.string, "$body$ SELECT 'x'; $$ inner $$ $body$") })
        #expect(Self.texts("SELECT $$a$$, $x$b$x$") == ["SELECT", "$$a$$", ",", "$x$b$x$"])
        // A word ending in E before a quote is a name, then a string; a type's name before one types it.
        #expect(Self.kinds("SELECT code'x'") == [.keyword, .identifier, .string])
        #expect(Self.kinds("SELECT name'x'") == [.keyword, .type, .string])
    }

    @Test("Unfinished strings, quoted names, dollar quotes and comments run to the end of the text")
    func unfinished() {
        #expect(Self.texts("WHERE a = 'never closed FROM t") == ["WHERE", "a", "=", "'never closed FROM t"])
        #expect(Self.texts(#"SELECT "never"#) == ["SELECT", #""never"#])
        #expect(Self.texts("SELECT $q$ body") == ["SELECT", "$q$ body"])
        #expect(Self.tokens("SELECT /* a /* nested */ still").map(\.0) == [.keyword, .comment])
    }

    @Test("Comments: -- to the end of the line, and /* */ that nest")
    func comments() {
        #expect(Self.texts("SELECT a -- the rest ; of the line\nFROM t") == ["SELECT", "a", "-- the rest ; of the line", "FROM", "t"])
        #expect(Self.texts("SELECT /* outer /* inner */ still outer */ a") == ["SELECT", "/* outer /* inner */ still outer */", "a"])
        #expect(Self.kinds("SELECT 1 /* x */ + 2") == [.keyword, .number, .comment, .operator, .number])
    }

    @Test("Numbers: decimals, exponents, a leading point, and PostgreSQL 16's 0x, 0o, 0b and underscores")
    func numbers() {
        #expect(Self.texts("SELECT 42, 3.5, 4., .001, 5e2, 1.925e-3, 1e10, 0x1F, 0o17, 0b101, 1_000_000, 0x_FF") ==
                    ["SELECT", "42", ",", "3.5", ",", "4.", ",", ".001", ",", "5e2", ",", "1.925e-3", ",", "1e10", ",", "0x1F", ",", "0o17", ",",
                     "0b101", ",", "1_000_000", ",", "0x_FF"])
        #expect(Self.tokens("SELECT 3.5, 0x1F").filter { $0.0 == .number }.count == 2)
        // 1..10 is a range in PL/pgSQL: a number, then `..`.
        #expect(Self.texts("FOR i IN 1..10") == ["FOR", "i", "IN", "1", "..", "10"])
        #expect(Self.texts("SELECT 1e") == ["SELECT", "1", "e"])
    }

    @Test("Parameters: $1, :name, :'name' and :\"name\", but not :: casts or a slice's bound")
    func parameters() {
        let tokens = Self.tokens(#"SELECT $1, :name, :'text', :"col", x::int, a[1:n] FROM t"#)
        #expect(tokens.filter { $0.0 == .parameter }.map(\.1) == ["$1", ":name", ":'text'", #":"col""#])
        #expect(Self.texts("x::int") == ["x", "::", "int"])
        #expect(Self.texts("a[lo:hi]") == ["a", "[", "lo", ":", "hi", "]"])
        #expect(Self.kinds("f(a := 1)") == [.identifier, .punctuation, .identifier, .operator, .number, .punctuation])
    }

    @Test("Operators are runs of operator characters: JSON, arrays, regular expressions, ranges and concatenation")
    func operators() {
        let text = "a::int -> 'k' ->> 'v' #> '{a}' #>> '{b}' @> b <@ c ? 'k' ?| d ?& e || f ~~ g !~ h && i !~* j ~* k <> l != m >= n"
        let operators = Self.tokens(text).filter { $0.0 == .operator }.map(\.1)
        #expect(operators == ["::", "->", "->>", "#>", "#>>", "@>", "<@", "?", "?|", "?&", "||", "~~", "!~", "&&", "!~*", "~*", "<>", "!=", ">="])
    }

    @Test("A trailing + or - leaves an operator unless it holds a character SQL's own operators don't: catches x=-1 read as one operator")
    func operatorEnds() {
        #expect(Self.texts("x=-1") == ["x", "=", "-", "1"])
        #expect(Self.texts("x<>-1") == ["x", "<>", "-", "1"])
        #expect(Self.texts("a @- b") == ["a", "@-", "b"])
        #expect(Self.texts("a*-b") == ["a", "*", "-", "b"])
        // An operator stops where a comment starts.
        #expect(Self.texts("a +-- note\n1") == ["a", "+", "-- note", "1"])
        #expect(Self.texts("a */* c */ b") == ["a", "*", "/* c */", "b"])
    }

    @Test("Keywords read in any case; a known function's name is a function only before its parenthesis")
    func wordKinds() {
        #expect(Self.kinds("select Distinct lower(name), lower FROM t") == [.keyword, .keyword, .function, .punctuation, .identifier,
                                                                           .punctuation, .punctuation, .identifier, .keyword, .identifier])
        #expect(Self.kind(of: "my_function", in: "SELECT my_function(1)") == .identifier)
        #expect(Self.kind(of: "now", in: "SELECT pg_catalog.now()") == .function)
        #expect(Self.kind(of: "COALESCE", in: "SELECT COALESCE(a, 0)") == .function)
        #expect(Self.kind(of: "EXISTS", in: "WHERE EXISTS (SELECT 1)") == .keyword)
        #expect(Self.kind(of: "IN", in: "WHERE a IN (1, 2)") == .keyword)
        #expect(Self.kind(of: "CURRENT_DATE", in: "SELECT CURRENT_DATE") == .keyword)
    }

    @Test("An unreserved keyword used as a name is an identifier: catches name, type and data colored as keywords in a SELECT")
    func unreservedKeywordsAsNames() {
        let text = "SELECT name, type, value::int FROM data WHERE key = 1 ORDER BY version DESC"
        for name in ["name", "type", "value", "data", "key", "version"] {
            #expect(Self.kind(of: name, in: text) == .identifier, "\(name)")
        }
        #expect(Self.kind(of: "name", in: "INSERT INTO t (name, comment) VALUES (1, 2)") == .identifier)
        #expect(Self.kind(of: "comment", in: "INSERT INTO t (name, comment) VALUES (1, 2)") == .identifier)
        #expect(Self.kind(of: "name", in: "UPDATE t SET name = 'x' WHERE id = 1") == .identifier)
        // Where they're keywords, they stay keywords.
        #expect(Self.kind(of: "IF", in: "CREATE TABLE IF NOT EXISTS t (id int)") == .keyword)
        #expect(Self.kind(of: "RANGE", in: "CREATE TABLE t (d date) PARTITION BY RANGE (d)") == .keyword)
        #expect(Self.kind(of: "PARTITION", in: "SELECT rank() OVER (PARTITION BY a ORDER BY b)") == .keyword)
        #expect(Self.kind(of: "CURRENT", in: "ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW") == .keyword)
        #expect(Self.kind(of: "CONFLICT", in: "INSERT INTO t VALUES (1) ON CONFLICT (id) DO UPDATE SET a = 1") == .keyword)
        #expect(Self.kind(of: "SET", in: "INSERT INTO t VALUES (1) ON CONFLICT (id) DO UPDATE SET a = 1") == .keyword)
        #expect(Self.kind(of: "DELETE", in: "REFERENCES c (id) ON DELETE SET NULL") == .keyword)
        #expect(Self.kind(of: "IDENTITY", in: "CREATE TABLE t (id int GENERATED ALWAYS AS IDENTITY)") == .keyword)
        #expect(Self.kind(of: "YEAR", in: "SELECT EXTRACT(YEAR FROM d)") == .keyword)
        #expect(Self.kind(of: "STDIN", in: "COPY t FROM STDIN WITH (FORMAT csv)") == .keyword)
        #expect(Self.kind(of: "BEGIN", in: "BEGIN") == .keyword)
        #expect(Self.kind(of: "TEMP", in: "SELECT * INTO TEMP copied FROM t") == .keyword)
    }

    @Test("Types after ::, in CAST, before a string they type, and in column and argument definitions")
    func types() {
        let cast = Self.tokens("SELECT x::double precision, y::timestamp(3) with time zone, z::public.mood, w::int[]")
        #expect(cast.filter { $0.0 == .type }.map(\.1) == ["double", "precision", "timestamp", "with", "time", "zone", "mood", "int"])
        #expect(Self.kind(of: "public", in: "SELECT z::public.mood") == .identifier)
        #expect(Self.tokens("SELECT CAST(a AS character varying(20)), CAST(b AS numeric)").filter { $0.0 == .type }.map(\.1)
                    == ["character", "varying", "numeric"])
        #expect(Self.tokens("SELECT DATE '2024-03-01', INTERVAL '7 days', name").filter { $0.0 == .type }.map(\.1) == ["DATE", "INTERVAL"])
        let table = Self.tokens("CREATE TABLE t (date date NOT NULL, \"Total\" numeric(10, 2), status mood, tags text[], CONSTRAINT p PRIMARY KEY (date))")
        #expect(table.filter { $0.0 == .type }.map(\.1) == ["date", "numeric", "mood", "text"])
        #expect(table.first { $0.1 == "date" }?.0 == .identifier)
        #expect(table.first { $0.1 == "CONSTRAINT" }?.0 == .keyword)
        let function = Self.tokens("CREATE OR REPLACE FUNCTION f(a integer, OUT b text, double precision) RETURNS SETOF orders AS $$ $$ LANGUAGE sql")
        #expect(function.filter { $0.0 == .type }.map(\.1) == ["integer", "text", "double", "precision", "orders"])
        #expect(Self.tokens("ALTER TABLE t ADD COLUMN note text, ALTER COLUMN n TYPE bigint").filter { $0.0 == .type }.map(\.1) == ["text", "bigint"])
        #expect(Self.tokens("CREATE DOMAIN positive AS integer CHECK (VALUE > 0)").filter { $0.0 == .type }.map(\.1) == ["integer"])
        #expect(Self.tokens("PREPARE q (int, text) AS SELECT $1, $2").filter { $0.0 == .type }.map(\.1) == ["int", "text"])
    }

    @Test("Ranges are UTF-16, so an emoji counts as two, and names may hold any letter")
    func utf16() {
        let text = "SELECT '😀', prénom FROM t"
        let tokens = PostgresSQL.tokens(in: text)
        #expect(tokens.map(\.range) == [NSRange(location: 0, length: 6), NSRange(location: 7, length: 4), NSRange(location: 11, length: 1),
                                        NSRange(location: 13, length: 6), NSRange(location: 20, length: 4), NSRange(location: 25, length: 1)])
        #expect(tokens[3].kind == .identifier)
    }

    @Test("Any text gets tokens: odd characters are punctuation, and nothing is lost between tokens but whitespace")
    func anyText() {
        let text = "\\d+ { } $ ` ? # @ 😀 'x' \"y\" $$z"
        let tokens = PostgresSQL.tokens(in: text)
        var covered = 0
        for token in tokens {
            let gap = (text as NSString).substring(with: NSRange(location: covered, length: token.range.location - covered))
            #expect(gap.allSatisfy { $0.isWhitespace })
            covered = NSMaxRange(token.range)
        }
        #expect(covered == (text as NSString).length)
        #expect(PostgresSQL.tokens(in: "").isEmpty)
    }

    @Test("COPY … FROM STDIN's data lines are one string, through the \\. line")
    func copyData() {
        let script = "COPY t (a, b) FROM STDIN;\n1\tSELECT\n2\t'x\n\\.\nSELECT 1;"
        let tokens = Self.tokens(script)
        #expect(tokens.map(\.1) == ["COPY", "t", "(", "a", ",", "b", ")", "FROM", "STDIN", ";", "1\tSELECT\n2\t'x\n\\.", "SELECT", "1", ";"])
        #expect(tokens[10].0 == .string)
    }
}
