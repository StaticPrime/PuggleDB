import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// CREATE TABLE and CREATE TABLE AS through the stand-in's SQL rewriter: Redshift's types sent as the backend's,
/// IDENTITY and COLLATE as the backend writes them, the table attributes and the columns' ENCODE, DISTKEY and SORTKEY
/// moved to the layout set just before the statement, what the pages rule out refused when the statement runs, and what
/// isn't the grammar a syntax error before anything in the text runs.
@Suite("Redshift stand-in rewriter: CREATE TABLE and CREATE TABLE AS")
struct RedshiftStandInRewriterTableTests {
    typealias Check = RedshiftStandInRewriterCheck

    /// The statement that sets `json` as the layout, with LIKE's parent looked up when `like` names one.
    static func layout(_ json: String, like: String? = nil) -> String {
        guard let like else { return "SELECT pg_catalog.set_config($s$pg_standin.pending_layout$s$, $s$\(json)$s$, true)" }
        return "SELECT pg_catalog.set_config($s$pg_standin.pending_layout$s$, ($s$\(json)$s$::jsonb || pg_catalog.jsonb_build_object($s$like$s$, "
            + "pg_catalog.to_regclass($s$\(like)$s$)::oid::bigint))::text, true)"
    }

    /// Checks that `text` is refused when it runs by `rule`, with `code` and `message`.
    static func expectRefusal(_ text: String, rule: String, code: String, _ message: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let refusal = Check.refusal(text, sourceLocation: sourceLocation)
        #expect(refusal?.rule == rule && refusal?.code == code, "\(text): \(String(describing: refusal))", sourceLocation: sourceLocation)
        #expect(refusal?.message == message, "\(text)", sourceLocation: sourceLocation)
    }

    /// Checks that `text` is refused in the stand-in's sentence for `what`.
    static func expectGap(_ text: String, _ what: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let refusal = Check.refusal(text, sourceLocation: sourceLocation)
        #expect(refusal?.rule == "table.gap" && refusal?.isGap == true && refusal?.code == "0A000", "\(text)", sourceLocation: sourceLocation)
        #expect(refusal?.message == "The local Redshift stand-in doesn't support \(what).", "\(text)", sourceLocation: sourceLocation)
    }

    /// Checks that `marked` without its ‸ is a syntax error at or near `token`, at the ‸.
    static func expectSyntax(_ marked: String, _ token: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let text = marked.replacingOccurrences(of: "‸", with: "")
        let refusal = Check.textRefusal(text, sourceLocation: sourceLocation)
        #expect(refusal?.code == "42601" && refusal?.rule == "command.syntax", "\(text)", sourceLocation: sourceLocation)
        #expect(refusal?.message == "syntax error at or near \"\(token)\"", "\(text): \(refusal?.message ?? "")", sourceLocation: sourceLocation)
        #expect(refusal?.position == Check.position(of: "‸", in: marked), "\(text)", sourceLocation: sourceLocation)
    }

    @Test("Redshift's types go as the backend's: missing lengths and precisions as Redshift's defaults, TEXT and NVARCHAR as VARCHAR, BPCHAR as CHAR(256), MAX as the most there is, and VARBYTE's names as the stand-in's VARBYTE; the others as written")
    func types() {
        let text = "CREATE TABLE t (a varchar, b char, c decimal, d text, e bpchar, f varchar(max), g char(MAX), h nvarchar(10), i varbyte, "
            + "j varbinary(10), k binary varying(5), l numeric(10), m character varying, n nchar varying(3), o nvarchar, p varchar(MAX))"
        #expect(Check.sql(text) == "CREATE TABLE t (a varchar(256), b char, c numeric(18,0), d varchar(256), e char(256), f varchar(65535), "
            + "g char(4096), h varchar(10), i varbyte(64000), j varbyte(10), k varbyte(5), l numeric(10), m varchar(256), n varchar(3), "
            + "o varchar(256), p varchar(65535))")
        #expect(Check.statements(text).first?.rules == ["table.create", "table.types"])
        let asWritten = "CREATE TABLE t (a int2, b int, c bigint, d real, e float, f double precision, g bool, h date, i time, j timetz, "
            + "k timestamp with time zone, l interval year to month, m interval day to second(3), n super, o geometry, p hllsketch, "
            + "q varchar(65535), r decimal(38,37), s char(4096), u float4, v float8, w timestamp without time zone, x geography, y integer, "
            + "z time with time zone, aa interval minute, ab interval hour to second, ac nchar(3), ad character(5), ae character varying(7), "
            + "af boolean, ag smallint, ah int4, ai int8, aj timestamptz, ak timestamp, al numeric(5, 2), am float(10), an \"CustomType\")"
        #expect(Check.sql(asWritten) == asWritten.replacingOccurrences(of: "\"CustomType\"", with: "\"customtype\""))
        #expect(Check.statements(asWritten).first?.rules.contains("table.types") == false)
        // A quoted name keeps its case while enable_case_sensitive_identifier is on.
        #expect(Check.sql("CREATE TABLE t (a \"CustomType\")", Check.session(caseSensitive: true)) == "CREATE TABLE t (a \"CustomType\")")
    }

    @Test("A length or precision past Redshift's limits is refused when the statement runs, in PostgreSQL 8.0's words")
    func limits() {
        let limits = [
            ("CREATE TABLE t (a varchar(65536))", "Column length exceeds maximum allowed (maximum column length is 65535)"),
            ("CREATE TABLE t (a nvarchar(70000))", "Column length exceeds maximum allowed (maximum column length is 65535)"),
            ("CREATE TABLE t (a character varying(0))", "length for type varchar must be at least 1"),
            ("CREATE TABLE t (a char(4097))", "Column length exceeds maximum allowed (maximum column length is 4096)"),
            ("CREATE TABLE t (a nchar(0))", "length for type bpchar must be at least 1"),
            ("CREATE TABLE t (a varbyte(16777217))", "Column length exceeds maximum allowed (maximum column length is 16777216)"),
            ("CREATE TABLE t (a varbinary(0))", "length for type varbyte must be at least 1"),
            ("CREATE TABLE t (a decimal(39))", "NUMERIC precision 39 must be between 1 and 38"),
            ("CREATE TABLE t (a numeric(0, 0))", "NUMERIC precision 0 must be between 1 and 38"),
            ("CREATE TABLE t (a numeric(10, 11))", "NUMERIC scale 11 must be between 0 and precision 10"),
            ("CREATE TABLE t (a numeric(38, 38))", "NUMERIC scale 38 must be between 0 and 37"),
            ("CREATE TABLE t (a varchar(99999999999999999999999))", "Column length exceeds maximum allowed (maximum column length is 65535)"),
        ]
        for (text, message) in limits {
            Self.expectRefusal(text, rule: "table.type-limit", code: "22023", message)
        }
    }

    @Test("A column of a PostgreSQL type Redshift doesn't have is refused when the statement runs, naming the table and column")
    func unsupportedTypes() {
        let unsupported = [
            ("CREATE TABLE t (a serial)", "t.a", "serial"),
            ("CREATE TABLE t (b int, a json NOT NULL)", "t.a", "json"),
            ("CREATE TABLE s.t (a integer[])", "t.a", "integer[]"),
            ("CREATE TABLE t (a int ARRAY)", "t.a", "integer[]"),
            ("CREATE TABLE t (a varchar(10)[3])", "t.a", "character varying[]"),
            ("CREATE TABLE t (\"A\" \"char\")", "t.a", "\"char\""),
            ("CREATE TABLE t (a interval)", "t.a", "interval"),
            ("CREATE TABLE t (a interval(3))", "t.a", "interval"),
            ("CREATE TABLE t (a bit varying(3))", "t.a", "bit varying"),
            ("CREATE TABLE t (a bit)", "t.a", "bit"),
            ("CREATE TABLE t (a uuid)", "t.a", "uuid"),
            ("CREATE TABLE #t (a money)", "t.a", "money"),
            ("CREATE TABLE t (a bytea, b jsonb)", "t.a", "bytea"),
            ("CREATE TABLE t (a int4range)", "t.a", "int4range"),
            ("CREATE TABLE t (a regclass)", "t.a", "regclass"),
            ("CREATE TABLE t (a tsvector)", "t.a", "tsvector"),
            ("CREATE TABLE t (a inet)", "t.a", "inet"),
            ("CREATE TABLE t (a point)", "t.a", "point"),
            ("CREATE TABLE t (a name)", "t.a", "name"),
            ("CREATE TABLE t (a xml)", "t.a", "xml"),
        ]
        for (text, column, type) in unsupported {
            Self.expectRefusal(text, rule: "table.unsupported-type", code: "0A000", "Column \"\(column)\" has unsupported type \"\(type)\".")
        }
    }

    @Test("What the stand-in can't play, or what the pages don't say Redshift takes, is refused in the stand-in's own words")
    func gaps() {
        Self.expectGap("CREATE TABLE t (a varbyte(10485761))", "VARBYTE longer than 10,485,760 bytes")
        Self.expectGap("CREATE TABLE t (a timestamp(3))", "a precision on TIME or TIMESTAMP types")
        Self.expectGap("CREATE TABLE t (a time(0) with time zone)", "a precision on TIME or TIMESTAMP types")
        Self.expectGap("CREATE TABLE t (a super COLLATE CI)", "COLLATE CASE_INSENSITIVE on a SUPER column")
        Self.expectGap("CREATE TABLE t (LIKE a, LIKE b)", "more than one LIKE in a CREATE TABLE")
        let long = String(repeating: "n", count: 64)
        Self.expectGap("CREATE TABLE t (\(long) int)", "names longer than 63 bytes")
        Self.expectGap("CREATE TABLE \(long) (a int)", "names longer than 63 bytes")
        Self.expectGap("CREATE TABLE #\(long) (a int)", "names longer than 63 bytes")
        Self.expectGap("CREATE TABLE t (\(long)) AS SELECT 1", "names longer than 63 bytes")
        Self.expectGap("CREATE TABLE \"\(String(repeating: "é", count: 32))\" (a int)", "names longer than 63 bytes")
        #expect(Check.forward("CREATE TABLE \(String(repeating: "n", count: 63)) (\(String(repeating: "c", count: 63)) int)")?.statements.first?.refusal == nil)
    }

    @Test("IDENTITY(seed, step) is an identity column the backend always generates, and GENERATED BY DEFAULT AS IDENTITY(seed, step) one it generates by default, over the whole range of INT or BIGINT; any other type is refused")
    func identity() {
        let text = "CREATE TABLE t (id int IDENTITY(1, 1), b bigint GENERATED BY DEFAULT AS IDENTITY(0, -1) NOT NULL, c int4 identity(-5,+2))"
        #expect(Check.sql(text) == "CREATE TABLE t (id int GENERATED ALWAYS AS IDENTITY (START WITH 1 INCREMENT BY 1 MINVALUE -2147483648 MAXVALUE 2147483647), "
            + "b bigint GENERATED BY DEFAULT AS IDENTITY (START WITH 0 INCREMENT BY -1 MINVALUE -9223372036854775808 MAXVALUE 9223372036854775807) NOT NULL, "
            + "c int4 GENERATED ALWAYS AS IDENTITY (START WITH -5 INCREMENT BY 2 MINVALUE -2147483648 MAXVALUE 2147483647))")
        #expect(Check.statements(text).first?.rules == ["table.create", "table.identity"])
        for text in ["CREATE TABLE t (a smallint IDENTITY(1, 1))", "CREATE TABLE t (a varchar(5) GENERATED BY DEFAULT AS IDENTITY(1, 1))",
                     "CREATE TABLE t (a decimal(10) IDENTITY(1, 1))"] {
            Self.expectRefusal(text, rule: "table.definition", code: "42P16", "the data type for an IDENTITY column must be either INT or BIGINT")
        }
    }

    @Test("COLLATE CASE_INSENSITIVE is the stand-in's case-insensitive collation and CASE_SENSITIVE, the default, is left out; on SUPER, CASE_SENSITIVE is left out too; COLLATE on any other type is refused")
    func collate() {
        let text = "CREATE TABLE t (a varchar(10) COLLATE CASE_INSENSITIVE, b char(2) collate ci NOT NULL, c varchar COLLATE CS, "
            + "d super COLLATE case_sensitive, e character varying(256) COLLATE CASE_SENSITIVE)"
        #expect(Check.sql(text) == "CREATE TABLE t (a varchar(10) COLLATE pg_catalog.case_insensitive, b char(2) COLLATE pg_catalog.case_insensitive NOT NULL, "
            + "c varchar(256), d super, e character varying(256))")
        #expect(Check.statements(text).first?.rules == ["table.create", "table.types", "table.collate"])
        Self.expectRefusal("CREATE TABLE t (a int COLLATE CI)", rule: "table.definition", code: "42P16", "COLLATE is supported only on string-based data types")
        Self.expectRefusal("CREATE TABLE t (a date COLLATE CS)", rule: "table.definition", code: "42P16", "COLLATE is supported only on string-based data types")
    }

    @Test("BACKUP, DISTSTYLE, DISTKEY, SORTKEY and ENCODE AUTO, and a column's ENCODE, DISTKEY and SORTKEY, leave the statement for the layout set just before it, the table named as stored")
    func layout() throws {
        let text = "CREATE TABLE s.t (a int ENCODE az64 DISTKEY, b varchar(10) ENCODE ZSTD SORTKEY NOT NULL) BACKUP NO DISTSTYLE KEY"
        let forward = try #require(Check.forward(text))
        #expect(forward.sql == Self.layout(#"{"backup":false,"distkey":"a","diststyle":"KEY","encodings":{"a":"az64","b":"zstd"},"schema":"s","sortkey":["b"],"table":"t"}"#)
            + "; CREATE TABLE s.t (a int, b varchar(10) NOT NULL)")
        #expect(forward.statements.count == 2 && forward.statements[0].isHidden && forward.statements[0].dropsErrorContext)
        #expect(forward.statements[0].queryType == "UTILITY" && forward.statements[0].isLeaderNodeOnly)
        #expect(forward.statements[1].rules == ["table.create", "table.layout"] && forward.statements[1].queryType == "DDL")
        #expect(forward.statements[1].commandTag == nil && forward.statements[1].refusal == nil)

        let forms = [
            ("CREATE TABLE t (a int, b date) DISTSTYLE ALL COMPOUND SORTKEY(b, a) ENCODE AUTO",
             #"{"diststyle":"ALL","encode_auto":true,"sortkey":["b","a"],"sortkey_style":"COMPOUND","table":"t"}"#, "CREATE TABLE t (a int, b date)"),
            ("CREATE TEMP TABLE t (a int) DISTKEY(a) INTERLEAVED SORTKEY(a)",
             #"{"distkey":"a","schema":"pg_temp","sortkey":["a"],"sortkey_style":"INTERLEAVED","table":"t"}"#, "CREATE TEMP TABLE t (a int)"),
            ("CREATE LOCAL TEMPORARY TABLE IF NOT EXISTS t (a int) SORTKEY AUTO",
             #"{"schema":"pg_temp","sortkey_style":"AUTO","table":"t"}"#, "CREATE LOCAL TEMPORARY TABLE IF NOT EXISTS t (a int)"),
            ("CREATE TABLE #t (a int ENCODE raw)", #"{"encodings":{"a":"raw"},"schema":"pg_temp","table":"t"}"#, "CREATE TABLE pg_temp.t (a int)"),
            ("CREATE TABLE dev.public.\"T\" (a int) BACKUP YES", #"{"backup":true,"schema":"public","table":"t"}"#,
             "CREATE TABLE dev.public.\"t\" (a int)"),
            ("CREATE TABLE t (a int DEFAULT 1 ENCODE delta /* kept */ NOT NULL, b timestamp DEFAULT SYSDATE ENCODE az64)",
             #"{"encodings":{"a":"delta","b":"az64"},"table":"t"}"#,
             "CREATE TABLE t (a int DEFAULT 1 /* kept */ NOT NULL, b timestamp DEFAULT pg_catalog.\"timestamp\"(pg_catalog.sysdate()))"),
            ("create table t (a int sortkey distkey)", #"{"distkey":"a","sortkey":["a"],"table":"t"}"#, "create table t (a int)"),
        ]
        for (text, json, sql) in forms {
            #expect(Check.sql(text) == Self.layout(json) + "; " + sql, "\(text)")
        }
        let caseSensitive = Check.session(caseSensitive: true)
        #expect(Check.sql("CREATE TABLE \"T\" (\"A\" int DISTKEY)", caseSensitive) == Self.layout(#"{"distkey":"A","table":"T"}"#)
            + "; CREATE TABLE \"T\" (\"A\" int)")

        // Nothing for the layout: no statement before.
        let plain = "CREATE TABLE t (a int NOT NULL PRIMARY KEY, b varchar(5) UNIQUE, c int DEFAULT 0, CONSTRAINT k UNIQUE (b, c), PRIMARY KEY (a))"
        #expect(Check.sql(plain) == plain && Check.forward(plain)?.statements.count == 1)
    }

    @Test("The layout is set in the statement's own transaction: inside a block, after a TRUNCATE's commit, and before each Bind of the extended protocol; in a failed block the statement's own error is the one the client hears")
    func layoutPlace() throws {
        let text = "CREATE TABLE t (a int) DISTSTYLE EVEN"
        let layout = Self.layout(#"{"diststyle":"EVEN","table":"t"}"#)
        #expect(Check.sql(text, Check.session(status: "T")) == layout + "; CREATE TABLE t (a int)")
        let failed = try #require(Check.forward(text, Check.session(status: "E")))
        #expect(failed.sql == "CREATE TABLE t (a int)" && failed.statements.count == 1)
        let extended = try #require(Check.forward(text, Check.session(isExtendedQuery: true)))
        #expect(extended.sql == "CREATE TABLE t (a int)" && extended.statements.map(\.isHidden) == [true, false] && extended.statements[0].sql == layout)
        #expect(Check.sql("TRUNCATE s; " + text) == "DO $d$BEGIN PERFORM pg_standin.truncate($s$\"s\"$s$); END$d$; COMMIT; " + layout + "; CREATE TABLE t (a int)")
    }

    @Test("LIKE's parent is looked up just before the statement for the table to take its layout; a LIKE table can't set its own distribution, sort key or BACKUP")
    func like() {
        #expect(Check.sql("CREATE TABLE #t (LIKE public.p INCLUDING DEFAULTS)")
            == Self.layout(#"{"schema":"pg_temp","table":"t"}"#, like: "\"public\".\"p\"") + "; CREATE TABLE pg_temp.t (LIKE public.p INCLUDING DEFAULTS)")
        #expect(Check.sql("CREATE TABLE t (LIKE #p, b int ENCODE zstd) ENCODE AUTO")
            == Self.layout(#"{"encode_auto":true,"encodings":{"b":"zstd"},"table":"t"}"#, like: "pg_temp.\"p\"") + "; CREATE TABLE t (LIKE pg_temp.p, b int)")
        #expect(Check.sql("CREATE TABLE t (LIKE dev.\"S\".\"P\" EXCLUDING DEFAULTS)")
            == Self.layout(#"{"table":"t"}"#, like: "\"s\".\"p\"") + "; CREATE TABLE t (LIKE dev.\"s\".\"p\" EXCLUDING DEFAULTS)")
        let reason = "a table made with LIKE takes its distribution style, sort key and BACKUP from its parent and can't set them"
        for text in ["CREATE TABLE t (LIKE p) DISTSTYLE EVEN", "CREATE TABLE t (LIKE p) BACKUP NO", "CREATE TABLE t (LIKE p, b int DISTKEY)",
                     "CREATE TABLE t (LIKE p) SORTKEY(x)", "CREATE TABLE t (LIKE p, b int SORTKEY)", "CREATE TABLE t (LIKE p) SORTKEY AUTO"] {
            Self.expectRefusal(text, rule: "table.definition", code: "42P16", reason)
        }
    }

    @Test("A table the pages rule out is refused when the statement runs: distribution and sort keys, key columns' types, an attribute given twice, and a temporary table with a schema")
    func definitions() {
        let definitions = [
            ("CREATE TABLE t (a int DISTKEY, b int DISTKEY)", "only one column in a table can be the distribution key"),
            ("CREATE TABLE t (a int DISTKEY, b int) DISTKEY(b)", "only one column in a table can be the distribution key"),
            ("CREATE TABLE t (a int DISTKEY) DISTSTYLE EVEN", "DISTSTYLE must be KEY when the table has a DISTKEY"),
            ("CREATE TABLE t (a int) DISTSTYLE AUTO DISTKEY(a)", "DISTSTYLE must be KEY when the table has a DISTKEY"),
            ("CREATE TABLE t (a int) DISTSTYLE KEY", "DISTSTYLE KEY needs a DISTKEY column"),
            ("CREATE TABLE t (a int SORTKEY, b int SORTKEY)", "SORTKEY set on a column can name only that one column"),
            ("CREATE TABLE t (a int SORTKEY, b int) SORTKEY(b)", "a table's SORTKEY can't be set both on a column and for the table"),
            ("CREATE TABLE t (a int SORTKEY) SORTKEY AUTO", "a table's SORTKEY can't be set both on a column and for the table"),
            ("CREATE TABLE t (a int) INTERLEAVED SORTKEY(" + (1...9).map { "c\($0)" }.joined(separator: ", ") + ")",
             "an interleaved sort key can have at most 8 columns"),
            ("CREATE TABLE t (a int) SORTKEY(" + (1...401).map { "c\($0)" }.joined(separator: ", ") + ")", "a compound sort key can have at most 400 columns"),
            ("CREATE TABLE t (a int, b int) SORTKEY(a, b, \"A\")", "column \"a\" appears more than once in the sort key"),
            ("CREATE TABLE t (a super DISTKEY)", "column \"a\" of type super can't be a distribution key"),
            ("CREATE TABLE t (a int, b varbyte) SORTKEY(a, b)", "column \"b\" of type varbyte can't be a sort key"),
            ("CREATE TABLE t (a geometry SORTKEY)", "column \"a\" of type geometry can't be a sort key"),
            ("CREATE TABLE t (a interval day to second, b int) DISTKEY(a)", "column \"a\" of type interval can't be a distribution key"),
            ("CREATE TEMP TABLE public.t (a int)", "temporary tables may not specify a schema name"),
            ("CREATE TABLE public.#t (a int)", "temporary tables may not specify a schema name"),
            ("CREATE TEMP TABLE public.t AS SELECT 1", "temporary tables may not specify a schema name"),
            ("CREATE TABLE t (a int ENCODE zstd ENCODE raw)", "ENCODE is given more than once for column \"a\""),
            ("CREATE TABLE t (a int IDENTITY(1, 1) GENERATED BY DEFAULT AS IDENTITY(1, 1))", "IDENTITY is given more than once for column \"a\""),
            ("CREATE TABLE t (a varchar COLLATE CI COLLATE CS)", "COLLATE is given more than once for column \"a\""),
            ("CREATE TABLE t DISTSTYLE KEY AS SELECT 1 AS a", "DISTSTYLE KEY needs a DISTKEY column"),
            ("CREATE TABLE t (x) SORTKEY(x, x) AS SELECT 1", "column \"x\" appears more than once in the sort key"),
            ("CREATE TABLE t SORTKEY(1, 1) AS SELECT 1", "column 1 appears more than once in the sort key"),
        ]
        for (text, reason) in definitions {
            Self.expectRefusal(text, rule: "table.definition", code: "42P16", reason)
        }
        Self.expectRefusal("CREATE TABLE t (a int) DISTKEY(b)", rule: "table.key-column", code: "42703", "column \"b\" does not exist")
        Self.expectRefusal("CREATE TABLE t (a int) SORTKEY(a, \"B\")", rule: "table.key-column", code: "42703", "column \"b\" does not exist")
        // CREATE TABLE AS's keys name the query's columns, which the stand-in's DDL trigger checks.
        #expect(Check.forward("CREATE TABLE t DISTKEY(nosuch) SORTKEY(2) AS SELECT 1")?.statements.last?.refusal == nil)
    }

    @Test("A column's ENCODE must be one of Redshift's encodings, of those its type takes")
    func encodings() {
        let refused = [
            ("CREATE TABLE t (a int ENCODE foo)", "invalid encoding type \"foo\""),
            ("CREATE TABLE t (a int ENCODE auto)", "invalid encoding type \"auto\""),
            ("CREATE TABLE t (a boolean ENCODE az64)", "invalid encoding type \"az64\" for column \"a\" of type boolean"),
            ("CREATE TABLE t (a varchar(5) ENCODE delta)", "invalid encoding type \"delta\" for column \"a\" of type character varying"),
            ("CREATE TABLE t (a smallint ENCODE mostly16)", "invalid encoding type \"mostly16\" for column \"a\" of type smallint"),
            ("CREATE TABLE t (a char(3) ENCODE text255)", "invalid encoding type \"text255\" for column \"a\" of type character"),
            ("CREATE TABLE t (a real ENCODE lzo)", "invalid encoding type \"lzo\" for column \"a\" of type real"),
            ("CREATE TABLE t (a super ENCODE bytedict)", "invalid encoding type \"bytedict\" for column \"a\" of type super"),
            ("CREATE TABLE t (a timestamptz ENCODE delta32k)", "invalid encoding type \"delta32k\" for column \"a\" of type timestamp with time zone"),
        ]
        for (text, reason) in refused {
            Self.expectRefusal(text, rule: "table.encoding", code: "22023", reason)
        }
        let taken = "CREATE TABLE t (a int ENCODE mostly8, b bigint ENCODE mostly32, c varchar ENCODE text255, d super ENCODE zstd, e varbyte ENCODE lzo, "
            + "f time ENCODE az64, g geometry ENCODE raw, h boolean ENCODE runlength, i timestamptz encode BYTEDICT, j decimal(5,1) ENCODE delta32k, "
            + "k date ENCODE DELTA, l double precision ENCODE zstd, m char(1) ENCODE runlength, n varchar(9) ENCODE text32k, o hllsketch ENCODE RAW)"
        #expect(Check.forward(taken)?.statements.last?.refusal == nil)
    }

    @Test("CREATE TABLE AS keeps its column names and query; its attributes, keys numbered or named, go to the layout")
    func createTableAs() {
        #expect(Check.sql("CREATE TABLE t (x, y) BACKUP NO DISTKEY(1) INTERLEAVED SORTKEY(1, y) AS SELECT 1, 2")
            == Self.layout(#"{"backup":false,"distkey":1,"sortkey":[1,"y"],"sortkey_style":"INTERLEAVED","table":"t"}"#)
            + "; CREATE TABLE t (x, y) AS SELECT 1, 2")
        #expect(Check.sql("CREATE TEMP TABLE t DISTSTYLE EVEN AS SELECT * FROM s")
            == Self.layout(#"{"diststyle":"EVEN","schema":"pg_temp","table":"t"}"#) + "; CREATE TEMP TABLE t AS SELECT * FROM s")
        #expect(Check.sql("create table s.t diststyle key distkey(a) compound sortkey(a) as (select 1 as a)")
            == Self.layout(#"{"distkey":"a","diststyle":"KEY","schema":"s","sortkey":["a"],"sortkey_style":"COMPOUND","table":"t"}"#)
            + "; create table s.t as (select 1 as a)")
        #expect(Check.sql("CREATE TABLE #t AS SELECT GETDATE()") == "CREATE TABLE pg_temp.t AS SELECT pg_catalog.\"timestamp\"(pg_catalog.getdate())")
        let statement = Check.statements("CREATE TABLE t SORTKEY(1) AS SELECT 1").first
        #expect(statement?.queryType == "CTAS" && statement?.rules == ["table.create", "table.layout"])
    }

    @Test("What isn't CREATE TABLE's or CREATE TABLE AS's grammar is a syntax error before anything in the text runs")
    func syntax() {
        let errors = [
            ("CREATE TABLE t (a int ‸CHECK (a > 0))", "CHECK"),
            ("CREATE TABLE t (a int, ‸CHECK (a > 0))", "CHECK"),
            ("CREATE TABLE t (a int, CONSTRAINT c ‸CHECK (a > 0))", "CHECK"),
            ("CREATE TABLE t (a int, ‸EXCLUDE USING gist (a WITH =))", "EXCLUDE"),
            ("CREATE TABLE t (a int) ‸INHERITS (p)", "INHERITS"),
            ("CREATE TEMP TABLE t (a int) ‸ON COMMIT DROP", "ON"),
            ("CREATE TABLE t (a int) ‸WITH (fillfactor = 70)", "WITH"),
            ("CREATE TABLE t (a int) SORTKEY(a) ‸DISTKEY(a)", "DISTKEY"),
            ("CREATE TABLE t (a int) DISTKEY(a) ‸DISTSTYLE KEY", "DISTSTYLE"),
            ("CREATE TABLE t (a int) ENCODE AUTO ‸BACKUP NO", "BACKUP"),
            ("CREATE TABLE t (a int) BACKUP ‸MAYBE", "MAYBE"),
            ("CREATE TABLE t (a int) DISTSTYLE ‸RANDOM", "RANDOM"),
            ("CREATE TABLE t (a int) DISTKEY(a‸, b)", ","),
            ("CREATE TABLE t (a int) COMPOUND SORTKEY ‸AUTO", "AUTO"),
            ("CREATE TABLE t (a int) SORTKEY(‸)", ")"),
            ("CREATE TABLE t (a int) SORTKEY(‸1)", "1"),
            ("CREATE TABLE t (a int) ENCODE ‸ZSTD", "ZSTD"),
            ("CREATE LOCAL ‸TABLE t (a int)", "TABLE"),
            ("CREATE TABLE t (a int‸(5))", "("),
            ("CREATE TABLE t (a boolean‸(1))", "("),
            ("CREATE TABLE t (a double precision‸(10))", "("),
            ("CREATE TABLE t (a text‸(10))", "("),
            ("CREATE TABLE t (a super‸(10))", "("),
            ("CREATE TABLE t (a varchar(1‸, 2))", ","),
            ("CREATE TABLE t (a numeric(1, 2‸, 3))", ","),
            ("CREATE TABLE t (a numeric(‸max))", "max"),
            ("CREATE TABLE t (a varchar(‸-1))", "-"),
            ("CREATE TABLE t (a varchar(‸1.5))", "1.5"),
            ("CREATE TABLE t (a int IDENTITY‸)", ")"),
            ("CREATE TABLE t (a int GENERATED ‸ALWAYS AS IDENTITY)", "ALWAYS"),
            ("CREATE TABLE t (a int GENERATED BY DEFAULT AS IDENTITY‸)", ")"),
            ("CREATE TABLE t (a int IDENTITY(1‸))", ")"),
            ("CREATE TABLE t (a int IDENTITY(1, 1‸, 1))", ","),
            ("CREATE TABLE t (a int IDENTITY(‸1.5, 1))", "1.5"),
            ("CREATE TABLE t (a int COLLATE ‸\"C\")", "\"C\""),
            ("CREATE TABLE t (a int REFERENCES p (k) ‸ON DELETE CASCADE)", "ON"),
            ("CREATE TABLE t (a int, FOREIGN KEY (a) REFERENCES p ‸MATCH FULL)", "MATCH"),
            ("CREATE TABLE t (a int, PRIMARY KEY (a) ‸DEFERRABLE)", "DEFERRABLE"),
            ("CREATE TABLE t (a int NOT ‸DEFERRABLE)", "DEFERRABLE"),
            ("CREATE TABLE t (a int, UNIQUE (a) ‸INCLUDE (b))", "INCLUDE"),
            ("CREATE TABLE t (a int, UNIQUE ‸NULLS NOT DISTINCT (a))", "NULLS"),
            ("CREATE TABLE t (a int, CONSTRAINT k‸)", ")"),
            ("CREATE TABLE t (‸)", ")"),
            ("CREATE TABLE t (a int,‸)", ")"),
            ("CREATE TABLE t (a int,‸, b int)", ","),
            ("CREATE TABLE t (LIKE p INCLUDING ‸ALL)", "ALL"),
            ("CREATE TABLE t (a interval month ‸to day)", "to"),
            ("CREATE TABLE t (a interval day to ‸year)", "year"),
            ("CREATE TABLE t (a interval year‸(2))", "("),
            ("CREATE TABLE t (a time with ‸zone)", "zone"),
            ("CREATE TABLE IF ‸EXISTS t (a int)", "EXISTS"),
            ("CREATE TABLE a.b.c‸.d (x int)", "."),
            ("CREATE TABLE t (a int DEFAULT‸)", ")"),
            ("CREATE TABLE t (a int ENCODE‸)", ")"),
            ("CREATE TABLE t (a varchar ‸CHARACTER SET utf8)", "CHARACTER"),
            ("CREATE TABLE t (a varchar(5) ‸varying)", "varying"),
            ("CREATE TABLE IF ‸NOT EXISTS t AS SELECT 1", "NOT"),
            ("CREATE TABLE t AS SELECT 1 ‸WITH NO DATA", "WITH"),
            ("CREATE TABLE t AS SELECT 1 ‸WITH DATA", "WITH"),
            ("CREATE TABLE t SORTKEY ‸AUTO AS SELECT 1", "AUTO"),
            ("CREATE TABLE t ‸ENCODE AUTO AS SELECT 1", "ENCODE"),
            ("CREATE TABLE t (a ‸int) AS SELECT 1", "int"),
            ("CREATE TABLE t (a, ‸) AS SELECT 1", ")"),
            ("CREATE TABLE t DISTKEY(‸1.5) AS SELECT 1", "1.5"),
            ("CREATE TABLE t DISTKEY(a) ‸DISTSTYLE KEY AS SELECT 1 AS a", "DISTSTYLE"),
        ]
        for (marked, token) in errors {
            Self.expectSyntax(marked, token)
        }
        for text in ["CREATE TABLE t", "CREATE TABLE t (a int", "CREATE TABLE t (a varchar(10", "CREATE TABLE t (a int) SORTKEY(a"] {
            let refusal = Check.textRefusal(text)
            #expect(refusal?.code == "42601" && refusal?.message == "syntax error at end of input" && refusal?.rule == "command.syntax-end", "\(text)")
        }
        // The whole text is refused: the statement before doesn't run either.
        #expect(Check.textRefusal("INSERT INTO s VALUES (1); CREATE TABLE t (a int CHECK (a > 0))")?.message == "syntax error at or near \"CHECK\"")
    }

    @Test("A CREATE TABLE that makes a foreign key runs inside a DO block that enforces the referenced tables' keys while it runs, the client hearing CREATE TABLE; its layout is set before it as ever")
    func foreignKeys() throws {
        let text = "CREATE TABLE t (a int REFERENCES p (k), b int, c varchar ENCODE zstd, FOREIGN KEY (b) REFERENCES s.\"Q\", "
            + "CONSTRAINT f FOREIGN KEY (a) REFERENCES p)"
        let forward = try #require(Check.forward(text))
        let list = "ARRAY[$s$\"s\".\"q\"$s$, $s$\"p\"$s$]::text[]"
        let block = "DO $d$BEGIN PERFORM pg_standin.reference_keys(\(list), true); EXECUTE $s$CREATE TABLE t (a int REFERENCES p (k), b int, c varchar(256), "
            + "FOREIGN KEY (b) REFERENCES s.\"q\", CONSTRAINT f FOREIGN KEY (a) REFERENCES p)$s$; PERFORM pg_standin.reference_keys(\(list), false); END$d$"
        #expect(forward.sql == Self.layout(#"{"encodings":{"c":"zstd"},"table":"t"}"#) + "; " + block)
        #expect(forward.statements.count == 2 && forward.statements[1].commandTag == "CREATE TABLE" && forward.statements[1].dropsErrorContext)
        #expect(forward.statements[1].rules == ["syntax.quoted-names", "table.create", "table.types", "table.layout", "table.foreign-key"])
        // The statement's own dollar quotes are kept apart from the block's.
        #expect(Check.sql("CREATE TABLE t (a varchar(5) DEFAULT $s$x$s$ REFERENCES #p)")
            == "DO $d$BEGIN PERFORM pg_standin.reference_keys(ARRAY[$s$pg_temp.\"p\"$s$]::text[], true); "
            + "EXECUTE $s1$CREATE TABLE t (a varchar(5) DEFAULT $s$x$s$ REFERENCES pg_temp.p)$s1$; "
            + "PERFORM pg_standin.reference_keys(ARRAY[$s$pg_temp.\"p\"$s$]::text[], false); END$d$")
        // Keys alone need no block.
        #expect(Check.sql("CREATE TABLE t (a int PRIMARY KEY, b int UNIQUE)") == "CREATE TABLE t (a int PRIMARY KEY, b int UNIQUE)")
    }

    @Test("The helpers ALTER TABLE's planning uses: ADD PRIMARY KEY or UNIQUE through pg_standin.add_key, tagged ALTER TABLE, and a foreign key's statement inside the block that enforces the referenced keys")
    func alterHelpers() throws {
        let text = "ALTER TABLE s.\"T\" ADD CONSTRAINT \"K\" PRIMARY KEY (a, \"B\")"
        let tokens = RedshiftStandInTokens(text)
        let statement = try #require(tokens.statementRanges().compactMap { RedshiftStandInStatementTokens(tokens, range: $0) }.first)
        let context = RedshiftStandInRewriteContext(session: Check.session(), statementCount: 1)
        var planner = RedshiftStandInStatementPlanner(statement: statement, context: context)
        let constraint = try planner.tableConstraint(6..<statement.count)
        #expect(constraint.name == "k" && constraint.kind == "PRIMARY KEY" && constraint.columns == ["a", "b"] && constraint.referencedTable == nil)
        let table = try #require(statement.qualifiedName(at: 2))
        planner.planAddKey(constraint, table: table)
        guard case .replace(let sql) = planner.plan.action else {
            Issue.record("\(planner.plan.action)")
            return
        }
        #expect(sql == "DO $d$BEGIN PERFORM pg_standin.add_key($s$\"s\".\"t\"$s$, $s$k$s$, $s$PRIMARY KEY$s$, ARRAY[$s$a$s$, $s$b$s$]::text[]); END$d$")
        #expect(planner.plan.commandTag == "ALTER TABLE" && planner.plan.rules.contains("table.add-key"))

        let unnamed = try planner.tableConstraint(6..<statement.count)
        #expect(unnamed.kind == "PRIMARY KEY")
        let foreignText = "ALTER TABLE t ADD FOREIGN KEY (a) REFERENCES dev.s.p (k)"
        let foreignTokens = RedshiftStandInTokens(foreignText)
        let foreign = try #require(foreignTokens.statementRanges().compactMap { RedshiftStandInStatementTokens(foreignTokens, range: $0) }.first)
        var foreignPlanner = RedshiftStandInStatementPlanner(statement: foreign, context: context)
        let key = try foreignPlanner.tableConstraint(4..<foreign.count)
        #expect(key.kind == "FOREIGN KEY" && key.columns == ["a"] && key.referencedColumns == ["k"])
        let end = foreign.byteRange.upperBound
        foreignPlanner.plan.edits = [RedshiftStandInEdit(end..<end, " NOT VALID")]
        foreignPlanner.planForeignKeys(referencing: [try #require(key.referencedTable)], commandTag: "ALTER TABLE")
        guard case .replace(let wrapped) = foreignPlanner.plan.action else {
            Issue.record("\(foreignPlanner.plan.action)")
            return
        }
        #expect(wrapped == "DO $d$BEGIN PERFORM pg_standin.reference_keys(ARRAY[$s$\"s\".\"p\"$s$]::text[], true); "
            + "EXECUTE $s$ALTER TABLE t ADD FOREIGN KEY (a) REFERENCES dev.s.p (k) NOT VALID$s$; "
            + "PERFORM pg_standin.reference_keys(ARRAY[$s$\"s\".\"p\"$s$]::text[], false); END$d$")
        #expect(foreignPlanner.plan.commandTag == "ALTER TABLE" && foreignPlanner.plan.rules.contains("table.foreign-key"))
    }

    @Test("DDL that names another database's object is refused when it runs, in PostgreSQL 8.0's words, ALTER TABLE's key helpers too; the session's own database's name is taken; a schema's name is one name")
    func otherDatabases() throws {
        let refused = [
            ("CREATE TABLE other.s.t (a int)", "other.s.t"),
            ("CREATE TABLE t (LIKE other.s.p)", "other.s.p"),
            ("CREATE TABLE t (a int REFERENCES other.s.p (k))", "other.s.p"),
            ("CREATE TABLE t (a int, FOREIGN KEY (a) REFERENCES \"Other\".s.p)", "other.s.p"),
            ("CREATE TABLE other.s.t AS SELECT 1", "other.s.t"),
            ("TRUNCATE other.public.t", "other.public.t"),
            ("CREATE VIEW other.s.v AS SELECT 1", "other.s.v"),
            ("CREATE OR REPLACE VIEW other.s.v AS SELECT 1", "other.s.v"),
            ("CREATE VIEW other.s.v AS SELECT a FROM s.t WITH NO SCHEMA BINDING", "other.s.v"),
        ]
        for (text, name) in refused {
            Self.expectRefusal(text, rule: "table.other-database", code: "0A000", "cross-database references are not implemented: \"\(name)\"")
        }
        #expect(Check.forward("CREATE TABLE dev.s.t (a int)")?.statements.last?.refusal == nil)
        #expect(Check.forward("TRUNCATE dev.public.t")?.statements.last?.refusal == nil)

        let context = RedshiftStandInRewriteContext(session: Check.session(), statementCount: 1)
        for (text, constraintStart, tableAt) in [("ALTER TABLE other.s.t ADD PRIMARY KEY (a)", 8, 2), ("ALTER TABLE t ADD FOREIGN KEY (a) REFERENCES other.s.p", 4, 2)] {
            let tokens = RedshiftStandInTokens(text)
            let statement = try #require(tokens.statementRanges().compactMap { RedshiftStandInStatementTokens(tokens, range: $0) }.first)
            var planner = RedshiftStandInStatementPlanner(statement: statement, context: context)
            let constraint = try planner.tableConstraint(constraintStart..<statement.count)
            if let referenced = constraint.referencedTable {
                planner.planForeignKeys(referencing: [referenced], commandTag: "ALTER TABLE")
            } else {
                planner.planAddKey(constraint, table: try #require(statement.qualifiedName(at: tableAt)))
            }
            guard case .refuse(let refusal) = planner.plan.action else {
                Issue.record("\(text): \(planner.plan.action)")
                continue
            }
            #expect(refusal.rule == "table.other-database" && refusal.code == "0A000", "\(text)")
            #expect(refusal.message.hasPrefix("cross-database references are not implemented: \"other.s."), "\(text)")
        }

        for (marked, token) in [("CREATE SCHEMA other‸.s", "."), ("CREATE SCHEMA IF NOT EXISTS other‸.s QUOTA 1", "."), ("ALTER SCHEMA other‸.s QUOTA 5 GB", "."),
                                ("CREATE SCHEMA AUTHORIZATION other‸.u", ".")] {
            Self.expectSyntax(marked, token)
        }
    }

    @Test("Statements Redshift won't run in a transaction block name ALTER TABLE's and DROP TABLE's pages, which say so for external tables and ALTER COLUMN TYPE")
    func runAloneSources() {
        #expect(RedshiftStandInRules.runAlone.sources.contains("dg/r_ALTER_TABLE.html"))
        #expect(RedshiftStandInRules.runAlone.sources.contains("dg/r_DROP_TABLE.html"))
    }
}
