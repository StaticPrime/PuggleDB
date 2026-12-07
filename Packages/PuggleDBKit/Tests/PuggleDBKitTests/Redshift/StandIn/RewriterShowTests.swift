import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// Redshift's SHOW commands for objects and DESC DATASHARE through the stand-in's SQL rewriter: each reads the
/// stand-in's function for it, tagged SHOW (DESC for DESC), on the leader node; names fold as identifiers do and users'
/// names keep the case they're quoted in; another database's name sends a text of that one statement to that
/// database; what the stand-in can't play is refused in its words, and what isn't the command's syntax as a syntax
/// error.
@Suite("Redshift stand-in rewriter: SHOW and DESC")
struct RedshiftStandInRewriterShowTests {
    typealias Check = RedshiftStandInRewriterCheck

    /// Checks that `text` sends `SELECT * FROM pg_standin.<call>` on the session's own connection, tagged `tag`, with `rule`.
    static func expectCall(_ text: String, _ call: String, rule: String, tag: String = "SHOW", sourceLocation: SourceLocation = #_sourceLocation) {
        guard let forward = Check.forward(text, sourceLocation: sourceLocation) else { return }
        let statement = forward.statements.first
        #expect(forward.sql == "SELECT * FROM pg_standin.\(call)", "\(text)", sourceLocation: sourceLocation)
        #expect(forward.database == nil && forward.statements.count == 1, "\(text)", sourceLocation: sourceLocation)
        #expect(statement?.commandTag == tag && statement?.isLeaderNodeOnly == true && statement?.refusal == nil, "\(text)",
                sourceLocation: sourceLocation)
        #expect(statement?.rules.contains(rule) == true && statement?.rules.contains("command.leader-node") == true, "\(text)",
                sourceLocation: sourceLocation)
        #expect(statement?.queryType == "UTILITY" || tag == "DESC", "\(text)", sourceLocation: sourceLocation)
    }

    @Test("SHOW DATABASES, SCHEMAS, TABLES, FUNCTIONS, PROCEDURES, COLUMNS, CONSTRAINTS, PARAMETERS and DATASHARES read the stand-in's functions, LIKE's pattern and LIMIT's number as written")
    func listings() {
        let forms = [
            ("SHOW DATABASES", "show_databases(NULL, NULL)"),
            ("show databases like 'd%' limit 5", "show_databases($s$d%$s$, 5)"),
            ("SHOW SCHEMAS FROM DATABASE dev", "show_schemas($s$dev$s$, NULL, NULL)"),
            ("SHOW SCHEMAS FROM DATABASE \"DEV\" LIKE 'p%' LIMIT 0", "show_schemas($s$dev$s$, $s$p%$s$, 0)"),
            ("SHOW TABLES FROM SCHEMA dev.public", "show_tables($s$dev$s$, $s$public$s$, NULL, NULL)"),
            ("SHOW TABLES FROM SCHEMA Public LIKE 'it''s%' LIMIT 10000", "show_tables(NULL, $s$public$s$, $s$it's%$s$, 10000)"),
            ("SHOW FUNCTIONS FROM SCHEMA public", "show_functions(NULL, $s$public$s$, NULL, NULL)"),
            ("SHOW PROCEDURES FROM SCHEMA dev.public LIKE 'p%'", "show_procedures($s$dev$s$, $s$public$s$, $s$p%$s$, NULL)"),
            ("SHOW COLUMNS FROM TABLE dev.public.t LIKE 'a%' LIMIT 3", "show_columns($s$dev$s$, $s$public$s$, $s$t$s$, $s$a%$s$, 3)"),
            ("SHOW COLUMNS FROM TABLE public.\"T\"", "show_columns(NULL, $s$public$s$, $s$t$s$, NULL, NULL)"),
            ("SHOW CONSTRAINTS PRIMARY KEYS FROM TABLE dev.public.t", "show_primary_keys($s$dev$s$, $s$public$s$, $s$t$s$, NULL)"),
            ("SHOW CONSTRAINTS FOREIGN KEYS FROM TABLE public.t", "show_foreign_keys(NULL, $s$public$s$, $s$t$s$, false, NULL)"),
            ("SHOW CONSTRAINTS FOREIGN KEYS EXPORTED FROM TABLE public.t LIMIT 2", "show_foreign_keys(NULL, $s$public$s$, $s$t$s$, true, 2)"),
            ("SHOW PARAMETERS OF FUNCTION dev.public.f(integer, varchar(10)) LIKE 'a%'",
             "show_parameters($s$FUNCTION$s$, $s$dev$s$, $s$public$s$, $s$f$s$, $s$integer, varchar(10)$s$, $s$a%$s$, NULL)"),
            ("SHOW PARAMETERS OF PROCEDURE public.p()", "show_parameters($s$PROCEDURE$s$, NULL, $s$public$s$, $s$p$s$, $s$$s$, NULL, NULL)"),
            ("SHOW DATASHARES", "show_datashares(NULL, NULL)"),
            ("SHOW DATASHARES LIKE 'sales%'", "show_datashares($s$sales%$s$, NULL)"),
            // A LIMIT out of range goes as one just past it, which the function refuses in its words.
            ("SHOW DATABASES LIMIT -1", "show_databases(NULL, -1)"),
            ("SHOW DATABASES LIMIT -0", "show_databases(NULL, 0)"),
            ("SHOW DATABASES LIMIT 007", "show_databases(NULL, 7)"),
            ("SHOW DATABASES LIMIT 10001", "show_databases(NULL, 10001)"),
            ("SHOW DATABASES LIMIT 99999999999999999999999", "show_databases(NULL, 10001)"),
        ]
        for (text, call) in forms {
            Self.expectCall(text, call, rule: "show.listing")
        }
        let session = Check.session(caseSensitive: true)
        #expect(Check.sql("SHOW COLUMNS FROM TABLE public.\"T\"", session) == "SELECT * FROM pg_standin.show_columns(NULL, $s$public$s$, $s$T$s$, NULL, NULL)")
    }

    @Test("SHOW TABLE, VIEW, PROCEDURE and EXTERNAL TABLE read the statement that recreates the object")
    func definitions() {
        let forms = [
            ("SHOW TABLE public.t", "show_table(NULL, $s$public$s$, $s$t$s$)"),
            ("show table T", "show_table(NULL, NULL, $s$t$s$)"),
            ("SHOW VIEW public.v", "show_view(NULL, $s$public$s$, $s$v$s$)"),
            ("SHOW PROCEDURE p", "show_procedure(NULL, NULL, $s$p$s$, NULL)"),
            ("SHOW PROCEDURE public.p(integer, varchar)", "show_procedure(NULL, $s$public$s$, $s$p$s$, $s$integer, varchar$s$)"),
            ("SHOW EXTERNAL TABLE spectrum.sales", "show_external_table($s$spectrum$s$, $s$sales$s$, false)"),
            ("SHOW EXTERNAL TABLE spectrum.sales PARTITION", "show_external_table($s$spectrum$s$, $s$sales$s$, true)"),
        ]
        for (text, call) in forms {
            Self.expectCall(text, call, rule: "show.definition")
        }
    }

    @Test("SHOW GRANTS ON an object or FOR a principal, and SHOW COLUMN GRANTS, read the stand-in's functions; principals keep the case they're quoted in")
    func grants() {
        let forms = [
            ("SHOW GRANTS ON DATABASE dev", "show_grants_on_database($s$dev$s$, NULL, NULL, NULL)"),
            ("SHOW GRANTS ON SCHEMA public FOR ROLE \"Analyst\" LIMIT 5",
             "show_grants_on_object($s$SCHEMA$s$, NULL, $s$public$s$, NULL, NULL, $s$role$s$, $s$Analyst$s$, 5)"),
            ("SHOW GRANTS ON SCHEMA dev.public", "show_grants_on_object($s$SCHEMA$s$, $s$dev$s$, $s$public$s$, NULL, NULL, NULL, NULL, NULL)"),
            ("SHOW GRANTS ON TABLE dev.public.t FOR PUBLIC",
             "show_grants_on_object($s$TABLE$s$, $s$dev$s$, $s$public$s$, $s$t$s$, NULL, $s$public$s$, NULL, NULL)"),
            ("SHOW GRANTS ON TABLE demo_schema.t3 FOR ALICE",
             "show_grants_on_object($s$TABLE$s$, NULL, $s$demo_schema$s$, $s$t3$s$, NULL, $s$user$s$, $s$alice$s$, NULL)"),
            ("SHOW GRANTS on t4", "show_grants_on_object($s$TABLE$s$, NULL, NULL, $s$t4$s$, NULL, NULL, NULL, NULL)"),
            ("SHOW GRANTS ON FUNCTION public.f(a integer, varchar) FOR \"Bob\"",
             "show_grants_on_object($s$FUNCTION$s$, NULL, $s$public$s$, $s$f$s$, $s$a integer, varchar$s$, $s$user$s$, $s$Bob$s$, NULL)"),
            ("SHOW GRANTS FOR alice", "show_grants_for($s$user$s$, $s$alice$s$, NULL, NULL)"),
            ("SHOW GRANTS FOR ROLE analyst FROM DATABASE dev LIMIT 10", "show_grants_for($s$role$s$, $s$analyst$s$, $s$dev$s$, 10)"),
            ("SHOW COLUMN GRANTS ON TABLE public.t", "show_column_grants(NULL, $s$public$s$, $s$t$s$, NULL, NULL, NULL)"),
            ("SHOW COLUMN GRANTS ON TABLE dev.public.t FOR ROLE r LIMIT 1", "show_column_grants($s$dev$s$, $s$public$s$, $s$t$s$, $s$role$s$, $s$r$s$, 1)"),
        ]
        for (text, call) in forms {
            Self.expectCall(text, call, rule: "show.grants")
        }
    }

    @Test("DESC DATASHARE reads the share's objects, of this namespace or another, tagged DESC")
    func describe() throws {
        Self.expectCall("DESC DATASHARE salesshare", "desc_datashare($s$salesshare$s$, NULL, NULL)", rule: "show.listing", tag: "DESC")
        Self.expectCall("desc datashare SalesShare of ACCOUNT '123456789012' NAMESPACE '13b8833d-17c6-4f16-8fe4-1a018f5ed00d'",
                        "desc_datashare($s$salesshare$s$, $s$123456789012$s$, $s$13b8833d-17c6-4f16-8fe4-1a018f5ed00d$s$)", rule: "show.listing", tag: "DESC")
        Self.expectCall("DESC DATASHARE s OF NAMESPACE 'n'", "desc_datashare($s$s$s$, NULL, $s$n$s$)", rule: "show.listing", tag: "DESC")
    }

    @Test("A SHOW naming another database of the cluster, alone in its text, runs on a connection to that database; beside other statements, in a failed block or naming the server's own databases, it stays")
    func otherDatabase() throws {
        let schemas = try #require(Check.forward("SHOW SCHEMAS FROM DATABASE Sales"))
        #expect(schemas.database == "sales" && schemas.sql == "SELECT * FROM pg_standin.show_schemas($s$sales$s$, NULL, NULL)")
        #expect(schemas.statements.first?.rules.contains("show.other-database") == true)
        let others = [
            "SHOW TABLES FROM SCHEMA sales.public", "SHOW FUNCTIONS FROM SCHEMA sales.public", "SHOW PROCEDURES FROM SCHEMA sales.public",
            "SHOW COLUMNS FROM TABLE sales.public.t", "SHOW CONSTRAINTS PRIMARY KEYS FROM TABLE sales.public.t",
            "SHOW CONSTRAINTS FOREIGN KEYS FROM TABLE sales.public.t", "SHOW PARAMETERS OF FUNCTION sales.public.f(int)",
            "SHOW GRANTS ON DATABASE sales", "SHOW GRANTS ON SCHEMA sales.public", "SHOW GRANTS ON TABLE sales.public.t",
            "SHOW GRANTS ON FUNCTION sales.public.f(int)", "SHOW GRANTS FOR alice FROM DATABASE sales", "SHOW COLUMN GRANTS ON TABLE sales.public.t",
            "SHOW SCHEMAS FROM DATABASE sales;",
        ]
        for text in others {
            #expect(Check.forward(text)?.database == "sales", "\(text)")
        }
        #expect(Check.forward("SHOW SCHEMAS FROM DATABASE \"Sales\"", Check.session(caseSensitive: true))?.database == "Sales")
        let besides = try #require(Check.forward("SELECT 1; SHOW SCHEMAS FROM DATABASE sales"))
        #expect(besides.database == nil && besides.sql == "SELECT 1; SELECT * FROM pg_standin.show_schemas($s$sales$s$, NULL, NULL)")
        #expect(besides.statements.last?.rules.contains("show.other-database") == false)
        for text in ["SHOW SCHEMAS FROM DATABASE dev", "SHOW SCHEMAS FROM DATABASE postgres", "SHOW SCHEMAS FROM DATABASE template1"] {
            #expect(Check.forward(text)?.database == nil, "\(text)")
        }
        #expect(Check.forward("SHOW SCHEMAS FROM DATABASE sales", Check.session(status: "E"))?.database == nil)
        #expect(Check.forward("SHOW SCHEMAS FROM DATABASE sales", Check.session(status: "T"))?.database == "sales")
    }

    @Test("SHOW commands the stand-in can't play are refused in its words when they run")
    func gaps() throws {
        let gaps = [
            ("SHOW CATALOGS", "SHOW CATALOGS", 1), ("SHOW MODEL ALL", "SHOW MODEL", 1), ("SHOW RLS POLICIES", "SHOW RLS POLICIES", 1),
            ("show masking policies ON public.t", "SHOW MASKING POLICIES", 1), ("SHOW TEMPLATE t", "SHOW TEMPLATE", 1),
            ("SHOW TEMPLATES", "SHOW TEMPLATES", 1), ("SHOW USER LOCKOUT", "SHOW USER LOCKOUT", 1),
            ("SHOW DATABASES FROM DATA CATALOG", "SHOW DATABASES FROM DATA CATALOG", 1),
            ("SHOW DATABASES FROM CATALOG", "SHOW DATABASES FROM CATALOG", 1), ("SHOW GRANTS ON TEMPLATE t", "SHOW GRANTS ON TEMPLATE", 1),
            ("SHOW GRANTS ON FUNCTION public.f", "SHOW GRANTS ON FUNCTION without its argument types", 1),
            ("SHOW EXTERNAL TABLE ext_db.spectrum.sales", "SHOW EXTERNAL TABLE with a database's name", 21),
            ("DESC IDENTITY PROVIDER azure_idp", "DESC IDENTITY PROVIDER", 1),
        ]
        for (text, what, position) in gaps {
            let refusal = Check.refusal(text)
            #expect(refusal?.message == "The local Redshift stand-in doesn't support \(what)." && refusal?.code == "0A000", "\(text)")
            #expect(refusal?.isGap == true && refusal?.rule == "show.gap" && refusal?.position == position, "\(text)")
        }
        // SHOW of words that aren't a command for objects is a parameter's, which Redshift doesn't know.
        for text in ["SHOW POLICIES", "SHOW USER", "SHOW RLS"] {
            #expect(Check.refusal(text)?.rule == "setting.unknown", "\(text)")
        }
    }

    @Test("What isn't the command's syntax refuses the whole text as a syntax error; an E'…' string as everywhere")
    func syntax() throws {
        let errors = [
            ("SHOW TABLES FROM public", "public", 18), ("SHOW TABLES FROM SCHEMA a.b.c", ".", 28),
            ("SHOW TABLES FROM SCHEMA public LIKE \"t%\"", "\"t%\"", 37), ("SHOW TABLES FROM SCHEMA public LIMIT 1.5", "1.5", 38),
            ("SHOW TABLES FROM SCHEMA public LIMIT 5 LIKE 't%'", "LIKE", 40), ("SHOW COLUMNS FROM TABLE a.b.c.d", ".", 30),
            ("SHOW CONSTRAINTS UNIQUE KEYS FROM TABLE public.t", "UNIQUE", 18), ("SHOW PARAMETERS OF VIEW public.v(int)", "VIEW", 20),
            ("SHOW DATABASES FROM dev", "dev", 21), ("SHOW DATASHARES LIMIT 5", "LIMIT", 17), ("SHOW GRANTS FOR PUBLIC FROM dev", "dev", 29),
            ("DESC TABLE t", "TABLE", 6), ("DESC DATASHARE s OF ACCOUNT 1 NAMESPACE 'n'", "1", 29), ("SHOW TABLE public.t extra", "extra", 21),
        ]
        for (text, token, position) in errors {
            let refusal = Check.textRefusal(text)
            #expect(refusal?.message == "syntax error at or near \"\(token)\"" && refusal?.code == "42601", "\(text)")
            #expect(refusal?.rule == "command.syntax" && refusal?.position == position, "\(text)")
        }
        for text in ["SHOW SCHEMAS", "SHOW COLUMNS FROM TABLE t", "SHOW GRANTS ON TABLE t", "SHOW PARAMETERS OF FUNCTION public.f",
                     "SHOW PROCEDURE p(int", "DESC DATASHARE s OF ACCOUNT '1'", "SHOW TABLE", "SHOW GRANTS ON"] {
            let refusal = Check.textRefusal(text)
            #expect(refusal?.message == "syntax error at end of input" && refusal?.position == text.count + 1 && refusal?.rule == "command.syntax-end",
                    "\(text)")
        }
        let escape = try #require(Check.textRefusal("SHOW TABLES FROM SCHEMA public LIKE E't%'"))
        #expect(escape.message == "syntax error at or near \"'t%'\"" && escape.position == 38 && escape.rule == "syntax.escape-string")
    }
}
