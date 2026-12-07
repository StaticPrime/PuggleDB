import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// ALTER TABLE through the stand-in's SQL rewriter: RENAME, OWNER TO, DROP CONSTRAINT and ADD table_constraint as
/// written, RENAME TO a # name, ADD COLUMN as CREATE TABLE writes a column, ALTER COLUMN TYPE behind its checks, DROP
/// COLUMN behind Redshift's checks, the layout forms and ALTER COLUMN ENCODE through pg_standin.set_table_layout, one
/// action a statement but the page's combinations, and PostgreSQL's other forms as syntax errors. APPEND, the external
/// tables' clauses, ROW LEVEL SECURITY and MASKING are other areas'.
@Suite("Redshift stand-in rewriter: ALTER TABLE")
struct RedshiftStandInRewriterAlterTableTests {
    typealias Check = RedshiftStandInRewriterCheck
    typealias Rules = RedshiftStandInRules

    /// Whether the ALTER TABLE area plans the text's one statement, whatever the other areas' hooks do with it.
    static func plans(_ text: String, _ session: RedshiftStandInSQLSession = Check.session()) -> Bool {
        let tokens = RedshiftStandInTokens(text)
        guard let range = tokens.statementRanges().first, let statement = RedshiftStandInStatementTokens(tokens, range: range) else { return false }
        var context = RedshiftStandInRewriteContext(session: session, statementCount: 1)
        var planner = RedshiftStandInStatementPlanner(statement: statement, context: context)
        return planner.planAlterTable(context: &context)
    }

    /// The backend SQL pg_standin.set_table_layout gets for an ALTER of `table`'s layout to `layout` (JSON).
    static func layoutSQL(_ table: String, _ layout: String) -> String {
        "SELECT 'ALTER TABLE'::text FROM pg_standin.set_table_layout($s$\(table)$s$::pg_catalog.regclass, $s$\(layout)$s$, true)"
    }

    /// The hidden statement that sets the layout (JSON) for the statement after it.
    static func pendingLayoutSQL(_ layout: String) -> String {
        "SELECT pg_catalog.set_config($s$pg_standin.pending_layout$s$, $s$\(layout)$s$, true)"
    }

    /// The DO block ALTER COLUMN … TYPE of `table`'s `column` (as the regclass and the stored names) to `type` (varchar or
    /// varbyte) of `length` becomes, ending in `statement` as the backend runs it.
    static func resizeSQL(_ relation: String, _ table: String, _ column: String, type: String = "varchar", length: Int, statement: String) -> String {
        let names = "$s$\(column)$s$, $s$\(table)$s$"
        let body = "DECLARE standin_type pg_catalog.oid; standin_modifier integer; BEGIN"
            + " PERFORM pg_standin.check_varchar_resize($s$\(relation)$s$::pg_catalog.regclass, $s$\(column)$s$);"
            + " SELECT a.atttypid, a.atttypmod INTO standin_type, standin_modifier FROM pg_catalog.pg_attribute a"
            + " WHERE a.attrelid = $s$\(relation)$s$::pg_catalog.regclass AND a.attname = $s$\(column)$s$ AND a.attnum > 0 AND NOT a.attisdropped;"
            + " IF standin_type <> 'pg_catalog.\(type)'::pg_catalog.regtype THEN RAISE EXCEPTION USING ERRCODE = '0A000', MESSAGE = pg_catalog.format("
            + "$s$cannot alter column \"%1$s\" of relation \"%2$s\"$s$, \(names)); END IF;"
            + " IF standin_modifier = \(length + 4) THEN RAISE EXCEPTION USING ERRCODE = '0A000', MESSAGE = pg_catalog.format("
            + "$s$cannot alter column \"%1$s\" of relation \"%2$s\", target column size should be different$s$, \(names)); END IF; \(statement); END"
        return "DO " + RedshiftStandInSQLText.dollarQuoted(body)
    }

    // MARK: As written

    @Test("RENAME TO, RENAME COLUMN, OWNER TO and DROP CONSTRAINT go as written, names rewritten as everywhere, with the backend's tag; a view takes RENAME TO and OWNER TO")
    func asWritten() throws {
        for (text, sql) in [
            ("alter table users rename to users_bkup", "alter table users rename to users_bkup"),
            ("alter table venue rename column venueseats to venuesize", "alter table venue rename column venueseats to venuesize"),
            ("alter table venue owner to dwuser", "alter table venue owner to dwuser"),
            ("alter table vdate owner to vuser", "alter table vdate owner to vuser"),
            ("alter table category drop constraint category_pkey", "alter table category drop constraint category_pkey"),
            ("ALTER TABLE category DROP CONSTRAINT category_pkey CASCADE", "ALTER TABLE category DROP CONSTRAINT category_pkey CASCADE"),
            ("ALTER TABLE category DROP CONSTRAINT category_pkey RESTRICT", "ALTER TABLE category DROP CONSTRAINT category_pkey RESTRICT"),
            ("ALTER TABLE \"Sales\".\"Event\" RENAME TO \"Events\"", "ALTER TABLE \"sales\".\"event\" RENAME TO \"events\""),
            ("ALTER TABLE \"T\" RENAME COLUMN \"A\" TO \"B\"", "ALTER TABLE \"t\" RENAME COLUMN \"a\" TO \"b\""),
            ("ALTER TABLE \"T\" OWNER TO \"Bob\"", "ALTER TABLE \"t\" OWNER TO \"Bob\""),
            ("ALTER TABLE #stage RENAME COLUMN a TO b", "ALTER TABLE pg_temp.stage RENAME COLUMN a TO b"),
            ("ALTER TABLE #stage RENAME TO stage_old", "ALTER TABLE pg_temp.stage RENAME TO stage_old"),
            ("ALTER TABLE dev.public.t RENAME TO u", "ALTER TABLE dev.public.t RENAME TO u"),
        ] {
            let statement = try #require(Check.statements(text).first, "\(text)")
            #expect(statement.sql == sql && statement.commandTag == nil && !statement.commandTagFromResult, "\(text): \(statement.sql)")
            #expect(statement.rules.first == "table.alter" && statement.queryType == "DDL" && !statement.isLeaderNodeOnly && statement.logText == text,
                    "\(text): \(statement.rules)")
            #expect(Self.plans(text), "\(text)")
        }
        #expect(Check.statements("ALTER TABLE \"T\" RENAME COLUMN \"A\" TO b").first?.rules == ["table.alter", "syntax.quoted-names"])
        #expect(Check.statements("ALTER TABLE #stage RENAME TO s").first?.rules == ["table.alter", "syntax.temp-names"])
        let session = Check.session(caseSensitive: true)
        #expect(Check.sql("ALTER TABLE \"T\" RENAME COLUMN \"A\" TO \"B\"", session) == "ALTER TABLE \"T\" RENAME COLUMN \"A\" TO \"B\"")
        // In a transaction block, a text of several statements and the extended protocol alike.
        #expect(Check.statements("ALTER TABLE t RENAME TO u", Check.session(status: "T")).first?.sql == "ALTER TABLE t RENAME TO u")
        #expect(Check.statements("BEGIN; ALTER TABLE t RENAME TO u; COMMIT").map(\.sql) == ["BEGIN", "ALTER TABLE t RENAME TO u", "COMMIT"])
        #expect(Check.sql("ALTER TABLE t RENAME TO u", Check.session(isExtendedQuery: true)) == "ALTER TABLE t RENAME TO u")
    }

    // MARK: RENAME TO a # name

    @Test("RENAME TO a # name: a table named with # keeps the name without it; any other table is checked to be temporary first, in a DO block tagged ALTER TABLE")
    func renameToTemporary() throws {
        let temporary = try #require(Check.statements("ALTER TABLE #stage RENAME TO #stage_old").first)
        #expect(temporary.sql == "ALTER TABLE pg_temp.stage RENAME TO \"stage_old\"" && temporary.commandTag == nil)
        #expect(temporary.rules == ["table.alter", "table.alter-temp-name", "syntax.temp-names"])

        let other = try #require(Check.statements("ALTER TABLE \"Stage\" RENAME TO #Stage_Old").first)
        #expect(other.sql == #"DO $s1$BEGIN IF (SELECT c.relpersistence FROM pg_catalog.pg_class c WHERE c.oid = $s$"stage"$s$::pg_catalog.regclass) <> 't' THEN RAISE EXCEPTION USING ERRCODE = '0A000', MESSAGE = $s$a permanent table can't be renamed to a name that begins with '#'$s$; END IF; ALTER TABLE "stage" RENAME TO "stage_old"; END$s1$"#)
        #expect(other.commandTag == "ALTER TABLE" && other.rules == ["table.alter", "table.alter-temp-name", "syntax.quoted-names"])
        #expect(other.dropsErrorContext && other.queryType == "DDL" && other.logText == "ALTER TABLE \"Stage\" RENAME TO #Stage_Old")
        #expect(Rules.alterTableTempName.code == "0A000" && !Rules.alterTableTempName.isDocumentedText)
    }

    // MARK: DROP COLUMN

    @Test("DROP COLUMN refuses the table's last column, its distribution key and its sort key's columns, and without CASCADE a column in one of its keys, in a DO block that then drops the column as written, tagged ALTER TABLE")
    func dropColumn() throws {
        let restrict = try #require(Check.statements("alter table users drop column feedback_score").first)
        #expect(restrict.sql == #"DO $s2$DECLARE standin_relation pg_catalog.regclass := $s$users$s$::pg_catalog.regclass; standin_table text; standin_column smallint; standin_layout pg_standin.table_attributes; standin_constraint text; BEGIN SELECT a.attnum, c.relname INTO standin_column, standin_table FROM pg_catalog.pg_attribute a JOIN pg_catalog.pg_class c ON c.oid = a.attrelid WHERE a.attrelid = standin_relation AND c.relkind IN ('r', 'p') AND a.attname = $s$feedback_score$s$ AND a.attnum > 0 AND NOT a.attisdropped; IF FOUND THEN IF NOT EXISTS (SELECT FROM pg_catalog.pg_attribute a WHERE a.attrelid = standin_relation AND a.attnum > 0 AND NOT a.attisdropped AND a.attnum <> standin_column) THEN RAISE EXCEPTION USING ERRCODE = '0A000', MESSAGE = pg_catalog.format($s$cannot drop the last column of table "%1$s"$s$, standin_table); END IF; standin_layout := pg_standin.attributes_of(standin_relation); IF standin_layout.diststyle = 'KEY' AND standin_layout.distkey = standin_column THEN RAISE EXCEPTION USING ERRCODE = '0A000', MESSAGE = pg_catalog.format($s$cannot drop %1$s column "%2$s"$s$, 'distkey', $s$feedback_score$s$); END IF; IF standin_layout.sortkey_style IN ('COMPOUND', 'INTERLEAVED') AND standin_column = ANY (standin_layout.sortkey) THEN RAISE EXCEPTION USING ERRCODE = '0A000', MESSAGE = pg_catalog.format($s$cannot drop %1$s column "%2$s"$s$, 'sortkey', $s$feedback_score$s$); END IF; SELECT k.conname INTO standin_constraint FROM pg_catalog.pg_constraint k WHERE k.conrelid = standin_relation AND k.contype IN ('p', 'u', 'f') AND standin_column = ANY (k.conkey) ORDER BY k.conname LIMIT 1; IF FOUND THEN RAISE EXCEPTION USING ERRCODE = '2BP01', MESSAGE = pg_catalog.format($s$cannot drop column %1$s of table %2$s because other objects depend on it$s$, $s$feedback_score$s$, standin_table), DETAIL = pg_catalog.format($s1$constraint %1$s on table %2$s depends on column %3$s of table %2$s$s1$, standin_constraint, standin_table, $s$feedback_score$s$), HINT = $s$Use DROP ... CASCADE to drop the dependent objects too.$s$; END IF; END IF; alter table users drop column feedback_score; END$s2$"#)
        #expect(restrict.commandTag == "ALTER TABLE" && !restrict.commandTagFromResult && restrict.dropsErrorContext && restrict.queryType == "DDL")
        #expect(restrict.rules == ["table.alter", "table.alter-last-column", "table.alter-drop-key", "table.alter-drop-dependency"])
        #expect(restrict.logText == "alter table users drop column feedback_score")

        // CASCADE drops the keys and views that use the column: only the last column and the layout's keys are checked.
        let cascade = try #require(Check.statements("alter table users drop column feedback_score cascade").first)
        #expect(!cascade.sql.contains("pg_constraint") && cascade.sql.hasPrefix("DO $s1$DECLARE "))
        #expect(cascade.sql.hasSuffix(" END IF; alter table users drop column feedback_score cascade; END$s1$"))
        #expect(cascade.rules == ["table.alter", "table.alter-last-column", "table.alter-drop-key"])
        #expect(cascade.sql.contains("cannot drop the last column") && cascade.sql.contains("'sortkey'") && cascade.sql.contains("'distkey'"))

        // COLUMN may go; RESTRICT is the default; names fold and # names are temporary tables.
        let bare = try #require(Check.statements("ALTER TABLE #Stage DROP \"Note\" RESTRICT").first)
        #expect(bare.sql.hasPrefix("DO $s2$DECLARE standin_relation pg_catalog.regclass := $s$pg_temp.stage$s$::pg_catalog.regclass;"))
        #expect(bare.sql.contains("a.attname = $s$note$s$") && bare.sql.hasSuffix("END IF; ALTER TABLE pg_temp.stage DROP \"note\" RESTRICT; END$s2$"))
        #expect(bare.rules == ["table.alter", "table.alter-last-column", "table.alter-drop-key", "table.alter-drop-dependency", "syntax.temp-names",
                               "syntax.quoted-names"])
        let sensitive = try #require(Check.statements("ALTER TABLE \"T\" DROP COLUMN \"Note\"", Check.session(caseSensitive: true)).first)
        #expect(sensitive.sql.contains("$s$\"T\"$s$::pg_catalog.regclass") && sensitive.sql.contains("a.attname = $s$Note$s$"))
        #expect(sensitive.sql.hasSuffix("ALTER TABLE \"T\" DROP COLUMN \"Note\"; END$s2$"))
        // The same in a block and in a text of several statements.
        let inBlock = Check.statements("BEGIN; ALTER TABLE users DROP COLUMN feedback_score; COMMIT")
        #expect(inBlock[1].sql == restrict.sql.replacingOccurrences(of: "alter table users drop column", with: "ALTER TABLE users DROP COLUMN"))
    }

    // MARK: Layout

    @Test("ALTER DISTKEY, DISTSTYLE, SORTKEY and ENCODE AUTO, and the page's combinations, call pg_standin.set_table_layout, whose result is the tag", arguments: [
        ("alter table inventory alter diststyle key distkey inv_warehouse_sk", "inventory", #"{"distkey":"inv_warehouse_sk","diststyle":"KEY"}"#),
        ("alter table inventory alter distkey inv_item_sk", "inventory", #"{"distkey":"inv_item_sk"}"#),
        ("alter table inventory alter diststyle all", "inventory", #"{"diststyle":"ALL"}"#),
        ("ALTER TABLE t ALTER DISTSTYLE EVEN", "t", #"{"diststyle":"EVEN"}"#),
        ("ALTER TABLE t ALTER DISTSTYLE AUTO", "t", #"{"diststyle":"AUTO"}"#),
        ("alter table t1 alter sortkey(c0, c1)", "t1", #"{"sortkey":["c0","c1"],"sortkey_style":"COMPOUND"}"#),
        ("ALTER TABLE t1 ALTER COMPOUND SORTKEY (\"C0\")", "t1", #"{"sortkey":["c0"],"sortkey_style":"COMPOUND"}"#),
        ("alter table t1 alter sortkey none", "t1", #"{"sortkey_style":"NONE"}"#),
        ("ALTER TABLE t1 ALTER SORTKEY AUTO", "t1", #"{"sortkey_style":"AUTO"}"#),
        ("alter table t1 alter encode auto", "t1", #"{"encode_auto":true}"#),
        ("ALTER TABLE tablename ALTER SORTKEY (a, b), ALTER DISTKEY c", "tablename", #"{"distkey":"c","sortkey":["a","b"],"sortkey_style":"COMPOUND"}"#),
        ("ALTER TABLE tablename ALTER DISTKEY c, ALTER SORTKEY (a, b)", "tablename", #"{"distkey":"c","sortkey":["a","b"],"sortkey_style":"COMPOUND"}"#),
        ("ALTER TABLE tablename ALTER SORTKEY (a), ALTER DISTSTYLE ALL", "tablename", #"{"diststyle":"ALL","sortkey":["a"],"sortkey_style":"COMPOUND"}"#),
        ("ALTER TABLE tablename ALTER DISTSTYLE ALL, ALTER COMPOUND SORTKEY (a)", "tablename",
         #"{"diststyle":"ALL","sortkey":["a"],"sortkey_style":"COMPOUND"}"#),
        ("ALTER TABLE \"Sales\".\"T\" ALTER DISTKEY \"Id\"", "\"sales\".\"t\"", #"{"distkey":"id"}"#),
        ("ALTER TABLE #stage ALTER DISTKEY a", "pg_temp.stage", #"{"distkey":"a"}"#),
    ])
    func layout(text: String, table: String, layout: String) throws {
        let statement = try #require(Check.statements(text).first)
        #expect(statement.sql == Self.layoutSQL(table, layout), "\(statement.sql)")
        #expect(statement.commandTagFromResult && statement.commandTag == nil && statement.refusal == nil && !statement.isLeaderNodeOnly)
        #expect(statement.rules.first == "table.alter-layout" && statement.queryType == "DDL" && statement.dropsErrorContext && statement.logText == text)
    }

    @Test("A layout form keeps quoted names' case while enable_case_sensitive_identifier is on, and is the same in a block, a text of several statements and the extended protocol")
    func layoutSessions() throws {
        #expect(Check.sql("ALTER TABLE \"T\" ALTER SORTKEY (\"A\", b)", Check.session(caseSensitive: true))
            == Self.layoutSQL("\"T\"", #"{"sortkey":["A","b"],"sortkey_style":"COMPOUND"}"#))
        #expect(Check.statements("ALTER TABLE \"T\" ALTER DISTKEY \"A\"").first?.rules == ["table.alter-layout", "syntax.quoted-names"])
        #expect(Check.statements("ALTER TABLE #t ALTER DISTKEY a").first?.rules == ["table.alter-layout", "syntax.temp-names"])
        let sql = Self.layoutSQL("t", #"{"distkey":"a"}"#)
        #expect(Check.statements("ALTER TABLE t ALTER DISTKEY a", Check.session(status: "T")).first?.sql == sql)
        let several = Check.statements("BEGIN; ALTER TABLE t ALTER DISTKEY a; COMMIT")
        #expect(several.map(\.sql) == ["BEGIN", sql, "COMMIT"] && several.map(\.commandTagFromResult) == [false, true, false])
        #expect(Check.sql("ALTER TABLE t ALTER DISTKEY a", Check.session(isExtendedQuery: true)) == sql)
        // A name holding the quote's tag gets another.
        #expect(Check.sql("ALTER TABLE \"a$s$b\" ALTER ENCODE AUTO", Check.session(caseSensitive: true))
            == "SELECT 'ALTER TABLE'::text FROM pg_standin.set_table_layout($s1$\"a$s$b\"$s1$::pg_catalog.regclass, $s${\"encode_auto\":true}$s$, true)")
    }

    // MARK: Syntax

    @Test("What isn't the page's syntax refuses the whole text: PostgreSQL's other forms, a second action but the page's combinations, and what's missing or left over", arguments: [
        ("ALTER TABLE", nil), ("ALTER TABLE t", nil), ("ALTER TABLE ONLY t RENAME TO u", "ONLY"), ("ALTER TABLE IF EXISTS t RENAME TO u", "EXISTS"),
        ("ALTER TABLE t * RENAME TO u", "*"), ("ALTER TABLE t FOO", "FOO"), ("ALTER TABLE t RENAME TO u v", "v"), ("ALTER TABLE t RENAME TO s.u", "."),
        ("ALTER TABLE t RENAME TO", nil), ("ALTER TABLE t RENAME old TO new", "old"), ("ALTER TABLE t RENAME CONSTRAINT k TO j", "CONSTRAINT"),
        ("ALTER TABLE t RENAME COLUMN old new", "new"), ("ALTER TABLE t RENAME COLUMN old TO", nil), ("ALTER TABLE t OWNER bob", "bob"),
        ("ALTER TABLE t OWNER TO CURRENT_USER", "CURRENT_USER"), ("ALTER TABLE t OWNER TO session_user", "session_user"),
        ("ALTER TABLE t DROP CONSTRAINT IF EXISTS k", "EXISTS"), ("ALTER TABLE t DROP COLUMN IF EXISTS c", "EXISTS"), ("ALTER TABLE t DROP", nil),
        ("ALTER TABLE t DROP COLUMN", nil), ("ALTER TABLE t DROP COLUMN c CASCADE RESTRICT", "RESTRICT"), ("ALTER TABLE t SET SCHEMA s", "SCHEMA"),
        ("ALTER TABLE t SET WITHOUT CLUSTER", "WITHOUT"), ("ALTER TABLE t SET", nil), ("ALTER TABLE t ALTER COLUMN c SET NOT NULL", "SET"),
        ("ALTER TABLE t ALTER c DROP DEFAULT", "DROP"), ("ALTER TABLE t ALTER COLUMN c SET DATA TYPE varchar(10)", "SET"), ("ALTER TABLE t ALTER COLUMN", nil),
        ("ALTER TABLE t ALTER COLUMN c", nil), ("ALTER TABLE t ENABLE ROW LEVEL SECURITY", "ENABLE"), ("ALTER TABLE t INHERIT p", "INHERIT"),
        ("ALTER TABLE t ATTACH PARTITION p DEFAULT", "ATTACH"), ("ALTER TABLE t VALIDATE CONSTRAINT k", "VALIDATE"), ("ALTER TABLE t CLUSTER ON i", "CLUSTER"),
        ("ALTER TABLE t ALTER CONSTRAINT k DEFERRABLE", "CONSTRAINT"), ("ALTER TABLE t ROW FOO", "ROW"),
        ("ALTER TABLE t ALTER INTERLEAVED SORTKEY (a)", "INTERLEAVED"),
        ("ALTER TABLE t ALTER COMPOUND SORTKEY AUTO", "AUTO"), ("ALTER TABLE t ALTER COMPOUND (a)", "("), ("ALTER TABLE t ALTER SORTKEY ()", ")"),
        ("ALTER TABLE t ALTER SORTKEY (a, )", ")"), ("ALTER TABLE t ALTER SORTKEY (a", nil), ("ALTER TABLE t ALTER SORTKEY a", "a"),
        ("ALTER TABLE t ALTER SORTKEY (a) b", "b"), ("ALTER TABLE t ALTER DISTSTYLE KEY", nil), ("ALTER TABLE t ALTER DISTSTYLE KEY dist", "dist"),
        ("ALTER TABLE t ALTER DISTSTYLE RANDOM", "RANDOM"), ("ALTER TABLE t ALTER DISTKEY", nil), ("ALTER TABLE t ALTER DISTKEY (a)", "("),
        ("ALTER TABLE t ALTER DISTKEY a b", "b"), ("ALTER TABLE t ALTER ENCODE ZSTD", "ZSTD"), ("ALTER TABLE t ALTER ENCODE", nil),
        // A second action: only after a sort key, a distribution key or DISTSTYLE ALL, and only their partner.
        ("ALTER TABLE t RENAME TO u, OWNER TO bob", ","), ("ALTER TABLE t DROP COLUMN c, DROP COLUMN d", ","),
        ("ALTER TABLE t ALTER DISTSTYLE EVEN, ALTER SORTKEY (a)", ","), ("ALTER TABLE t ALTER SORTKEY AUTO, ALTER DISTKEY a", ","),
        ("ALTER TABLE t ALTER DISTSTYLE KEY DISTKEY a, ALTER SORTKEY (b)", ","), ("ALTER TABLE t ALTER ENCODE AUTO, ALTER SORTKEY (b)", ","),
        ("ALTER TABLE t ALTER SORTKEY (a), RENAME TO u", "RENAME"), ("ALTER TABLE t ALTER SORTKEY (a), ALTER DISTSTYLE EVEN", "EVEN"),
        ("ALTER TABLE t ALTER SORTKEY (a), alter sortkey (b)", "sortkey"), ("ALTER TABLE t ALTER DISTKEY a, ALTER DISTSTYLE ALL", "DISTSTYLE"),
        ("ALTER TABLE t ALTER DISTKEY a, ALTER SORTKEY AUTO", "AUTO"), ("ALTER TABLE t ALTER DISTSTYLE ALL, ALTER DISTKEY a", "DISTKEY"),
        ("ALTER TABLE t ALTER SORTKEY (a), ALTER DISTKEY", nil), ("ALTER TABLE t ALTER SORTKEY (a),", nil),
        ("ALTER TABLE t ALTER SORTKEY (a), ALTER DISTKEY b; ALTER TABLE t ALTER DISTKEY b, ALTER SORTKEY (a), ALTER DISTSTYLE ALL", ", ALTER DISTSTYLE"),
    ] as [(String, String?)])
    func syntax(text: String, token: String?) throws {
        let refusal = try #require(Check.textRefusal(text))
        #expect(refusal.code == "42601", "\(text)")
        if let token {
            let shown = token.hasPrefix(", ") ? "," : token
            #expect(refusal.message == "syntax error at or near \"\(shown)\"" && refusal.rule == "command.syntax", "\(text): \(refusal.message)")
            #expect(refusal.position == Check.position(of: token, in: text), "\(text): \(refusal.position ?? 0)")
        } else {
            #expect(refusal.message == "syntax error at end of input" && refusal.rule == "command.syntax-end" && refusal.position == text.count + 1,
                    "\(text): \(refusal.message)")
        }
        #expect(Self.plans(text.components(separatedBy: "; ").last ?? text), "\(text)")
    }

    // MARK: Other areas

    @Test("APPEND, the external tables' clauses, ROW LEVEL SECURITY and MASKING are other areas'; other statements aren't ALTER TABLE")
    func otherAreas() throws {
        for text in [
            "ALTER TABLE t APPEND FROM u", "alter table sales append from sales_listing ignoreextra",
            "ALTER TABLE spectrum.sales SET LOCATION 's3://bucket/sales/'", "ALTER TABLE spectrum.sales SET FILE FORMAT PARQUET",
            "ALTER TABLE spectrum.sales SET TABLE PROPERTIES ('numRows'='170000')",
            "ALTER TABLE spectrum.sales PARTITION (saledate='2008-01-01') SET LOCATION 's3://bucket/sales/2008-01/'",
            "ALTER TABLE spectrum.sales ADD PARTITION (saledate='2008-01-01') LOCATION 's3://bucket/sales/2008-01/'",
            "ALTER TABLE spectrum.sales ADD IF NOT EXISTS PARTITION (saledate='2008-01-01') LOCATION 's3://bucket/sales/2008-01/'",
            "ALTER TABLE spectrum.sales DROP PARTITION (saledate='2008-01-01')",
            "ALTER TABLE tickit_category_redshift ROW LEVEL SECURITY ON CONJUNCTION TYPE OR", "ALTER TABLE t ROW LEVEL SECURITY FOR DATASHARES OFF",
            "ALTER TABLE t MASKING ON FOR DATASHARES",
            "ALTER USER bob RENAME TO robert", "ALTER SCHEMA s RENAME TO r", "ALTER MATERIALIZED VIEW mv ALTER DISTKEY a", "SELECT 1",
        ] {
            #expect(!Self.plans(text), "\(text)")
        }
        for text in [
            "alter table users add column feedback_score int default NULL", "ALTER TABLE t ADD c int", "ALTER TABLE t ADD PRIMARY KEY (a)",
            "ALTER TABLE t ADD CONSTRAINT k UNIQUE (a)", "alter table event alter column eventname type varchar(300)", "ALTER TABLE t ALTER c ENCODE zstd",
            "alter table t1 alter column c0 encode az64, alter column c1 encode az64",
        ] {
            #expect(Self.plans(text), "\(text)")
        }
        // APPEND is still run alone, or refused in the stand-in's words.
        #expect(Check.refusal("ALTER TABLE t APPEND FROM u")?.rule == "command.gap")
        #expect(Check.refusal("ALTER TABLE t APPEND FROM u", Check.session(status: "T"))?.message == "ALTER TABLE APPEND cannot run inside a transaction block")
    }

    // MARK: The texts

    @Test("The rules are in the table, each with its AWS pages, and their texts are the ones the DO blocks raise")
    func texts() throws {
        for rule in Rules.alterTableRules {
            #expect(Rules.byID[rule.id] == rule && Rules.table.contains(rule) && !rule.sources.isEmpty && !rule.isDocumentedText, "\(rule.id)")
            #expect(rule.id.hasPrefix("table.alter") || rule.id.hasPrefix("table.add-column"), "\(rule.id)")
            #expect(rule.sources.allSatisfy { $0.hasPrefix("dg/") }, "\(rule.id)")
        }
        #expect(Rules.alterTableDropKey.message(["key": "sortkey", "column": "c0"]) == "cannot drop sortkey column \"c0\"")
        #expect(Rules.alterTableLastColumn.message(["table": "t"]) == "cannot drop the last column of table \"t\"")
        #expect(Rules.alterTableDropDependency.message(["column": "a", "table": "t"]) == "cannot drop column a of table t because other objects depend on it")
        #expect([Rules.alterTableDropKey, Rules.alterTableLastColumn, Rules.alterTableTempName].allSatisfy { $0.code == "0A000" })
        #expect(Rules.alterTableDropDependency.code == "2BP01" && Rules.alterTable.code == nil && Rules.alterTableLayout.code == nil)

        // The words pg_standin.set_table_layout and check_varchar_resize raise are the rules'.
        let sql = RedshiftStandInSetupSQL.procedures.sql
        func raised(_ rule: RedshiftStandInRule, _ values: [String: String]) -> Bool {
            sql.contains("'" + rule.message(values).replacingOccurrences(of: "'", with: "''") + "'")
        }
        #expect(raised(Rules.alterTableLayoutInterleaved, ["clause": "ALTER DISTSTYLE %s"]))
        #expect(raised(Rules.alterTableLayoutInterleaved, ["clause": "ALTER DISTKEY"]))
        #expect(raised(Rules.alterTableLayoutInterleaved, ["clause": "ALTER COLUMN ENCODE"]))
        #expect(raised(Rules.alterTableLayoutTemporary, ["clause": "ALTER DISTSTYLE %s"]))
        #expect(raised(Rules.alterTableLayoutTemporary, ["clause": "ALTER SORTKEY"]))
        #expect(raised(Rules.alterTableEncodeSame, ["column": "%s", "encoding": "%s"]))
        #expect(raised(Rules.alterColumnType, ["column": "%s", "table": "%s"]) && raised(Rules.alterColumnTypeEncoded, ["column": "%s", "encoding": "%s"]))
        #expect(raised(Rules.alterColumnTypeDefault, ["column": "%s"]) && raised(Rules.alterColumnTypeKey, ["column": "%s"]))
        for rule in [Rules.alterTableLayoutInterleaved, Rules.alterTableLayoutTemporary, Rules.alterColumnType, Rules.alterColumnTypeEncoded,
                     Rules.alterColumnTypeDefault, Rules.alterColumnTypeKey, Rules.alterColumnTypeUsing, Rules.alterColumnTypeSize, Rules.addColumn] {
            #expect(rule.code == "0A000", "\(rule.id)")
        }
        #expect(Rules.alterTableEncodeSame.code == "22023" && Rules.alterTableEncodeTwice.code == "42701")
        #expect(Rules.alterColumnTypeUsing.message() == "ALTER TABLE ALTER COLUMN does not support USING expression")
        #expect(Rules.addColumn.message(["what": "columns with type IDENTITY"]) == "ALTER TABLE ADD COLUMN does not support columns with type IDENTITY")
    }

    // MARK: ADD

    @Test("ADD table_constraint adds an informational key, a PRIMARY KEY or UNIQUE through pg_standin.add_key and a FOREIGN KEY NOT VALID while the keys it references are enforced, in CREATE TABLE's grammar for one: CHECK, EXCLUDE and PostgreSQL's options are syntax errors")
    func addConstraint() throws {
        for (text, sql, rules) in [
            ("ALTER TABLE t ADD PRIMARY KEY (a)", "DO $d$BEGIN PERFORM pg_standin.add_key($s$\"t\"$s$, NULL, $s$PRIMARY KEY$s$, ARRAY[$s$a$s$]::text[]); END$d$",
             ["table.alter", "table.add-key"]),
            ("alter table s.t add constraint t_code unique (code, \"Region\")",
             "DO $d$BEGIN PERFORM pg_standin.add_key($s$\"s\".\"t\"$s$, $s$t_code$s$, $s$UNIQUE$s$, ARRAY[$s$code$s$, $s$region$s$]::text[]); END$d$",
             ["table.alter", "table.add-key"]),
            ("ALTER TABLE orders ADD FOREIGN KEY (customer_id) REFERENCES public.customers (id)",
             "DO $d$BEGIN PERFORM pg_standin.reference_keys(ARRAY[$s$\"public\".\"customers\"$s$]::text[], true); "
                + "EXECUTE $s$ALTER TABLE orders ADD FOREIGN KEY (customer_id) REFERENCES public.customers (id) NOT VALID$s$; "
                + "PERFORM pg_standin.reference_keys(ARRAY[$s$\"public\".\"customers\"$s$]::text[], false); END$d$",
             ["table.alter", "table.foreign-key"]),
            ("ALTER TABLE \"Orders\" ADD CONSTRAINT k FOREIGN KEY (c) REFERENCES \"Customers\"",
             "DO $d$BEGIN PERFORM pg_standin.reference_keys(ARRAY[$s$\"customers\"$s$]::text[], true); "
                + "EXECUTE $s$ALTER TABLE \"orders\" ADD CONSTRAINT k FOREIGN KEY (c) REFERENCES \"customers\" NOT VALID$s$; "
                + "PERFORM pg_standin.reference_keys(ARRAY[$s$\"customers\"$s$]::text[], false); END$d$",
             ["table.alter", "syntax.quoted-names", "table.foreign-key"]),
        ] {
            let statement = try #require(Check.statements(text).first, "\(text)")
            #expect(statement.sql == sql && statement.commandTag == "ALTER TABLE" && statement.queryType == "DDL", "\(text): \(statement.sql)")
            #expect(statement.rules == rules && statement.dropsErrorContext, "\(text): \(statement.rules)")
        }
        for (text, token) in [
            ("ALTER TABLE t ADD CHECK (a > 0)", "CHECK"), ("ALTER TABLE t ADD CONSTRAINT k CHECK (a > 0)", "CHECK"),
            ("ALTER TABLE t ADD EXCLUDE (a WITH =)", "EXCLUDE"),
            ("ALTER TABLE t ADD PRIMARY KEY (a) DEFERRABLE", "DEFERRABLE"), ("ALTER TABLE t ADD UNIQUE (a) USING INDEX TABLESPACE x", "USING"),
            ("ALTER TABLE t ADD FOREIGN KEY (a) REFERENCES u (b) ON DELETE CASCADE", "ON"), ("ALTER TABLE t ADD FOREIGN KEY (a) REFERENCES u NOT VALID", "NOT"),
            ("ALTER TABLE t ADD UNIQUE NULLS NOT DISTINCT (a)", "NULLS"), ("ALTER TABLE t ADD PRIMARY KEY (a), ADD UNIQUE (b)", ","),
            ("ALTER TABLE t ADD CONSTRAINT k", nil), ("ALTER TABLE t ADD PRIMARY KEY ()", ")"),
        ] as [(String, String?)] {
            let refusal = try #require(Check.textRefusal(text), "\(text)")
            if let token {
                #expect(refusal.message == "syntax error at or near \"\(token)\"", "\(text): \(refusal.message)")
                #expect(refusal.position == Check.position(of: token, in: text), "\(text)")
            } else {
                #expect(refusal.message == "syntax error at end of input", "\(text): \(refusal.message)")
            }
        }
    }

    @Test("ADD COLUMN adds one column as CREATE TABLE writes it: Redshift's types for the backend, COLLATE, and its ENCODE set just before for the DDL trigger")
    func addColumn() throws {
        let plain = try #require(Check.statements("alter table users add column feedback_score int default NULL").first)
        #expect(plain.sql == "alter table users add column feedback_score int default NULL" && plain.rules == ["table.add-column"] && plain.queryType == "DDL")
        for (text, sql, rules) in [
            ("ALTER TABLE t ADD c varchar(max) NOT NULL DEFAULT ''", "ALTER TABLE t ADD c varchar(65535) NOT NULL DEFAULT ''",
             ["table.add-column", "table.types"]),
            ("ALTER TABLE t ADD COLUMN c text", "ALTER TABLE t ADD COLUMN c varchar(256)", ["table.add-column", "table.types"]),
            ("ALTER TABLE t ADD COLUMN c varchar(10) COLLATE CI", "ALTER TABLE t ADD COLUMN c varchar(10) COLLATE pg_catalog.case_insensitive",
             ["table.add-column", "table.collate"]),
            ("ALTER TABLE t ADD COLUMN c varchar(10) NULL COLLATE CASE_SENSITIVE", "ALTER TABLE t ADD COLUMN c varchar(10) NULL",
             ["table.add-column", "table.collate"]),
            ("ALTER TABLE \"T\" ADD COLUMN \"C\" timestamp DEFAULT SYSDATE",
             "ALTER TABLE \"t\" ADD COLUMN \"c\" timestamp DEFAULT pg_catalog.\"timestamp\"(pg_catalog.sysdate())",
             ["table.add-column", "syntax.quoted-names", "function.sysdate"]),
        ] {
            let statement = try #require(Check.statements(text).first, "\(text)")
            #expect(statement.sql == sql && statement.rules == rules, "\(text): \(statement.sql) \(statement.rules)")
        }

        // ENCODE leaves the statement for the layout set just before it.
        let encoded = try #require(Check.forward("ALTER TABLE s.t ADD COLUMN c int ENCODE ZSTD NOT NULL DEFAULT 0"))
        #expect(encoded.statements.map(\.isHidden) == [true, false])
        #expect(encoded.statements[0].sql == Self.pendingLayoutSQL(#"{"add_column":"c","encoding":"zstd","schema":"s","table":"t"}"#))
        #expect(encoded.statements[1].sql == "ALTER TABLE s.t ADD COLUMN c int NOT NULL DEFAULT 0")
        #expect(encoded.statements[1].rules == ["table.add-column", "table.layout"])
        #expect(encoded.sql == encoded.statements[0].sql + "; " + encoded.statements[1].sql)
        let temporary = try #require(Check.forward("ALTER TABLE #t ADD c int ENCODE raw"))
        #expect(temporary.statements[0].sql == Self.pendingLayoutSQL(#"{"add_column":"c","encoding":"raw","schema":"pg_temp","table":"t"}"#))
        #expect(temporary.statements[1].sql == "ALTER TABLE pg_temp.t ADD c int")
        // Through the extended protocol the front runs the hidden statement itself; in a failed block the layout isn't set.
        let extended = try #require(Check.forward("ALTER TABLE t ADD c int ENCODE zstd", Check.session(isExtendedQuery: true)))
        #expect(extended.sql == "ALTER TABLE t ADD c int" && extended.statements.map(\.isHidden) == [true, false])
        #expect(Check.forward("ALTER TABLE t ADD c int ENCODE zstd", Check.session(status: "E"))?.statements.map(\.isHidden) == [false])
    }

    @Test("ADD COLUMN refuses what the page rules out for a new column when the statement runs; a type, length or encoding the column can't have, and a name the backend would cut short, are refused as CREATE TABLE refuses them", arguments: [
        ("ALTER TABLE t ADD COLUMN id int IDENTITY(1, 1)", "ALTER TABLE ADD COLUMN does not support columns with type IDENTITY", "table.add-column"),
        ("ALTER TABLE t ADD id bigint GENERATED BY DEFAULT AS IDENTITY(0, 1) NOT NULL", "ALTER TABLE ADD COLUMN does not support columns with type IDENTITY",
         "table.add-column"),
        ("ALTER TABLE t ADD c int DISTKEY", "ALTER TABLE ADD COLUMN does not support DISTKEY", "table.add-column"),
        ("ALTER TABLE t ADD c int SORTKEY", "ALTER TABLE ADD COLUMN does not support SORTKEY", "table.add-column"),
        ("ALTER TABLE t ADD c int UNIQUE", "ALTER TABLE ADD COLUMN does not support UNIQUE", "table.add-column"),
        ("ALTER TABLE t ADD c int NOT NULL PRIMARY KEY", "ALTER TABLE ADD COLUMN does not support PRIMARY KEY", "table.add-column"),
        ("ALTER TABLE t ADD c int REFERENCES u (id)", "ALTER TABLE ADD COLUMN does not support REFERENCES", "table.add-column"),
        ("ALTER TABLE t ADD c int SORTKEY UNIQUE DISTKEY", "ALTER TABLE ADD COLUMN does not support SORTKEY", "table.add-column"),
        ("ALTER TABLE t ADD c money", "Column \"t.c\" has unsupported type \"money\".", "table.unsupported-type"),
        ("ALTER TABLE t ADD c varchar(70000)", "Column length exceeds maximum allowed (maximum column length is 65535)", "table.type-limit"),
        ("ALTER TABLE t ADD c int ENCODE text255", "invalid encoding type \"text255\" for column \"c\" of type integer", "table.encoding"),
        ("ALTER TABLE t ADD c int COLLATE CI", "COLLATE is supported only on string-based data types", "table.definition"),
        ("ALTER TABLE t ADD \(String(repeating: "c", count: 64)) int", "The local Redshift stand-in doesn't support names longer than 63 bytes.", "table.gap"),
    ])
    func addColumnRefusals(text: String, message: String, rule: String) throws {
        let refusal = try #require(Check.refusal(text))
        #expect(refusal.message == message && refusal.rule == rule, "\(refusal.message) \(refusal.rule)")
    }

    // MARK: ALTER COLUMN … TYPE

    @Test("ALTER COLUMN … TYPE runs as the backend's, Redshift's types for the backend, in a DO block tagged ALTER TABLE that first checks the column, that it's of the target's type and that its size changes")
    func alterColumnType() throws {
        let page = try #require(Check.statements("alter table event alter column eventname type varchar(300)").first)
        #expect(page.sql == Self.resizeSQL("event", "event", "eventname", length: 300, statement: "alter table event alter column eventname type varchar(300)"))
        #expect(page.commandTag == "ALTER TABLE" && page.rules == ["table.alter-column-type", "table.alter-column-type-size"] && page.queryType == "DDL")
        #expect(page.dropsErrorContext && page.logText == "alter table event alter column eventname type varchar(300)")
        for (text, relation, table, column, sql, length) in [
            ("ALTER TABLE t ALTER COLUMN c TYPE varchar(max)", "t", "t", "c", "ALTER TABLE t ALTER COLUMN c TYPE varchar(65535)", 65535),
            ("ALTER TABLE t ALTER c TYPE VARCHAR", "t", "t", "c", "ALTER TABLE t ALTER c TYPE varchar(256)", 256),
            ("ALTER TABLE s.\"T\" ALTER COLUMN \"C\" TYPE nvarchar(20)", "s.\"t\"", "t", "c", "ALTER TABLE s.\"t\" ALTER COLUMN \"c\" TYPE varchar(20)", 20),
            ("ALTER TABLE #t ALTER COLUMN c TYPE character varying(5)", "pg_temp.t", "t", "c",
             "ALTER TABLE pg_temp.t ALTER COLUMN c TYPE character varying(5)", 5),
        ] as [(String, String, String, String, String, Int)] {
            let statements = Check.statements(text)
            #expect(statements.map(\.sql) == [Self.resizeSQL(relation, table, column, length: length, statement: sql)], "\(text): \(statements.map(\.sql))")
        }
        let varbyte = try #require(Check.statements("alter table event alter column eventname type varbyte(300)").first)
        #expect(varbyte.sql == Self.resizeSQL("event", "event", "eventname", type: "varbyte", length: 300,
                                              statement: "alter table event alter column eventname type varbyte(300)"))
        let extended = try #require(Check.forward("ALTER TABLE t ALTER COLUMN c TYPE varchar(10)", Check.session(isExtendedQuery: true)))
        #expect(extended.sql == Self.resizeSQL("t", "t", "c", length: 10, statement: "ALTER TABLE t ALTER COLUMN c TYPE varchar(10)"))
        #expect(extended.statements.map(\.isHidden) == [false])
    }

    @Test("ALTER COLUMN … TYPE is refused inside a transaction block or a text of several statements, with USING, for a type that isn't VARCHAR or VARBYTE, and for a length past the limits")
    func alterColumnTypeRefusals() throws {
        for session in [Check.session(status: "T"), Check.session(status: "E")] {
            let block = try #require(Check.refusal("ALTER TABLE t ALTER COLUMN c TYPE varchar(10)", session))
            #expect(block.code == "25001" && block.message == "ALTER TABLE ALTER COLUMN cannot run inside a transaction block" && block.position == 1)
            #expect(block.rule == "transaction.run-alone")
        }
        let several = try #require(Check.forward("SELECT 1; ALTER TABLE t ALTER COLUMN c TYPE varchar(10)"))
        #expect(several.statements.count == 2 && several.statements[1].refusal?.code == "25001")
        for (text, message, rule) in [
            ("ALTER TABLE t ALTER COLUMN url TYPE VARCHAR(max) USING (url::VARCHAR(max))", "ALTER TABLE ALTER COLUMN does not support USING expression",
             "table.alter-column-type-using"),
            ("ALTER TABLE public.altertabletest ALTER COLUMN userage TYPE BIGINT", "cannot alter column \"userage\" of relation \"altertabletest\"",
             "table.alter-column-type"),
            ("ALTER TABLE \"S\".\"T\" ALTER COLUMN \"P\" TYPE CHAR(4)", "cannot alter column \"p\" of relation \"t\"", "table.alter-column-type"),
            ("ALTER TABLE t ALTER COLUMN c TYPE varchar(70000)", "Column length exceeds maximum allowed (maximum column length is 65535)", "table.type-limit"),
            ("ALTER TABLE t ALTER COLUMN c TYPE varchar(0)", "length for type varchar must be at least 1", "table.type-limit"),
        ] {
            let refusal = try #require(Check.refusal(text), "\(text)")
            #expect(refusal.message == message && refusal.rule == rule, "\(text): \(refusal.message)")
        }
        for (text, token) in [
            ("ALTER TABLE t ALTER COLUMN c TYPE", nil), ("ALTER TABLE t ALTER COLUMN c TYPE varchar(10) USING", nil),
            ("ALTER TABLE t ALTER COLUMN c TYPE varchar(10) COLLATE \"C\"", "COLLATE"),
            ("ALTER TABLE t ALTER COLUMN c TYPE varchar(10), ALTER COLUMN d TYPE int", ","),
            ("ALTER TABLE t ALTER COLUMN c TYPE varchar(ten)", "ten"),
        ] as [(String, String?)] {
            let refusal = try #require(Check.textRefusal(text), "\(text)")
            #expect(refusal.message == (token.map { "syntax error at or near \"\($0)\"" } ?? "syntax error at end of input"), "\(text): \(refusal.message)")
        }
    }

    // MARK: ALTER COLUMN … ENCODE

    @Test("ALTER COLUMN … ENCODE, one or several, goes to pg_standin.set_table_layout; a column named twice and an encoding Redshift doesn't have are refused when the statement runs")
    func alterColumnEncode() throws {
        for (text, table, layout) in [
            ("alter table t1 alter column c0 encode az64", "t1", #"{"encodings":{"c0":"az64"}}"#),
            ("alter table t2 alter column c0 encode lzo;;", "t2", #"{"encodings":{"c0":"lzo"}}"#),
            ("ALTER TABLE t1 ALTER COLUMN c0 ENCODE AZ64, ALTER c1 ENCODE zstd, ALTER COLUMN \"C2\" ENCODE raw", "t1",
             #"{"encodings":{"c0":"az64","c1":"zstd","c2":"raw"}}"#),
        ] {
            let statement = try #require(Check.statements(text).first, "\(text)")
            #expect(statement.sql == Self.layoutSQL(table, layout) && statement.commandTagFromResult && statement.rules.first == "table.alter-layout",
                    "\(text): \(statement.sql)")
        }
        let twice = try #require(Check.refusal("ALTER TABLE t ALTER COLUMN a ENCODE zstd, ALTER COLUMN \"A\" ENCODE lzo"))
        #expect(twice.code == "42701" && twice.message == "column \"a\" specified more than once" && twice.rule == "table.alter-encode-twice")
        let unknown = try #require(Check.refusal("ALTER TABLE t ALTER COLUMN a ENCODE lzop"))
        #expect(unknown.code == "22023" && unknown.message == "invalid encoding type \"lzop\"" && unknown.rule == "table.encoding")
        for (text, token) in [
            ("ALTER TABLE t ALTER COLUMN a ENCODE", nil), ("ALTER TABLE t ALTER COLUMN a ENCODE zstd lzo", "lzo"),
            ("ALTER TABLE t ALTER COLUMN a ENCODE zstd, ALTER DISTKEY b", "DISTKEY"),
            ("ALTER TABLE t ALTER COLUMN a ENCODE zstd, ALTER COLUMN b TYPE varchar(5)", "TYPE"),
            ("ALTER TABLE t ALTER COLUMN a ENCODE zstd, RENAME TO u", "RENAME"), ("ALTER TABLE t ALTER DISTKEY b, ALTER COLUMN a ENCODE zstd", "COLUMN"),
        ] as [(String, String?)] {
            let refusal = try #require(Check.textRefusal(text), "\(text)")
            #expect(refusal.message == (token.map { "syntax error at or near \"\($0)\"" } ?? "syntax error at end of input"), "\(text): \(refusal.message)")
        }
    }
}
