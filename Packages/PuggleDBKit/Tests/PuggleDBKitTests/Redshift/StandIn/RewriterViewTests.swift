import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// Late-binding views through the stand-in's SQL rewriter: CREATE [OR REPLACE] VIEW … WITH NO SCHEMA BINDING made
/// without the clause and marked late-binding in one DO block, its schemas checked first and objects that don't exist
/// yet refused in the stand-in's words; names Redshift wants qualified and recursive queries refused; a standard CREATE
/// OR REPLACE VIEW unmarking the view; and the clause on a materialized view a syntax error.
@Suite("Redshift stand-in rewriter: late-binding views")
struct RedshiftStandInRewriterViewTests {
    typealias Check = RedshiftStandInRewriterCheck

    /// The DO block that makes a late-binding view with `create`, checking `schemas` first and marking `view`.
    static func lateBinding(_ create: String, view: String, schemas: [String]) -> String {
        let checks = schemas.map { schema in
            "IF pg_catalog.to_regnamespace($s$\"\(schema)\"$s$) IS NULL THEN RAISE EXCEPTION USING ERRCODE = '3F000', "
                + "MESSAGE = $s$schema \"\(schema)\" does not exist$s$; END IF; "
        }.joined()
        return "DO $d$BEGIN \(checks)EXECUTE $s$\(create)$s$; PERFORM pg_standin.set_view_attributes($s$\(view)$s$::pg_catalog.regclass, "
            + "$s${\"late_binding\":true}$s$); EXCEPTION WHEN undefined_table OR undefined_column OR undefined_function THEN RAISE EXCEPTION "
            + "USING ERRCODE = '0A000', MESSAGE = $s$The local Redshift stand-in doesn't support a late-binding view that reads objects that don't exist yet.$s$; END$d$"
    }

    @Test("CREATE [OR REPLACE] VIEW … WITH NO SCHEMA BINDING makes the view without the clause and marks it late-binding, its schemas checked first, tagged CREATE VIEW")
    func lateBindingViews() throws {
        let text = "CREATE VIEW s.sales_lbv AS SELECT id FROM s.sales WITH NO SCHEMA BINDING"
        let forward = try #require(Check.forward(text))
        #expect(forward.sql == Self.lateBinding("CREATE VIEW s.sales_lbv AS SELECT id FROM s.sales", view: "\"s\".\"sales_lbv\"", schemas: ["s"]))
        #expect(forward.statements.count == 1 && forward.statements[0].commandTag == "CREATE VIEW" && forward.statements[0].dropsErrorContext)
        #expect(forward.statements[0].rules == ["view.late-binding"] && forward.statements[0].queryType == "DDL")

        let forms = [
            ("create or replace view \"S\".V (a, b) as select x, y from s.t join \"U\".w on true union all select 1, 2 from s.t with no schema binding",
             Self.lateBinding("create or replace view \"s\".V (a, b) as select x, y from s.t join \"u\".w on true union all select 1, 2 from s.t",
                              view: "\"s\".\"v\"", schemas: ["s", "u"])),
            ("CREATE VIEW #v AS WITH c AS (SELECT a FROM dev.s.t) SELECT a, GETDATE() FROM c WITH NO SCHEMA BINDING",
             Self.lateBinding("CREATE VIEW pg_temp.v AS WITH c AS (SELECT a FROM dev.s.t) SELECT a, pg_catalog.\"timestamp\"(pg_catalog.getdate()) FROM c",
                              view: "pg_temp.\"v\"", schemas: ["s"])),
            ("CREATE VIEW s.v AS SELECT 1 AS a WITH NO SCHEMA BINDING", Self.lateBinding("CREATE VIEW s.v AS SELECT 1 AS a", view: "\"s\".\"v\"", schemas: [])),
        ]
        for (text, sql) in forms {
            #expect(Check.sql(text) == sql, "\(text)")
        }
        // A plain CREATE VIEW goes as written.
        #expect(Check.sql("CREATE VIEW s.v AS SELECT id FROM s.sales") == "CREATE VIEW s.v AS SELECT id FROM s.sales")
    }

    @Test("A late-binding view's tables and views need their schema, in Redshift's reported words, and its query can't be recursive")
    func lateBindingRefusals() {
        for text in ["CREATE VIEW myevent AS SELECT eventname FROM event WITH NO SCHEMA BINDING",
                     "CREATE VIEW s.v AS SELECT a FROM s.t JOIN u ON true WITH NO SCHEMA BINDING",
                     "CREATE VIEW s.v AS SELECT a FROM s.t WHERE a IN (SELECT b FROM u) WITH NO SCHEMA BINDING"] {
            let refusal = Check.refusal(text)
            #expect(refusal?.code == "XX000" && refusal?.message == "All the relation names inside should be qualified", "\(text)")
            #expect(refusal?.rule == "view.late-binding-qualified", "\(text)")
        }
        let recursive = Check.refusal("CREATE VIEW s.v AS WITH RECURSIVE r (n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM r WHERE n < 3) SELECT n FROM r WITH NO SCHEMA BINDING")
        #expect(recursive?.code == "0A000" && recursive?.message == "recursive common table expressions aren't supported in a late-binding view")
        #expect(recursive?.rule == "view.late-binding-recursive")
    }

    @Test("A standard CREATE OR REPLACE VIEW goes as written after a statement that unmarks a late-binding view of that name; a failed block gets the statement alone")
    func replacedViews() throws {
        let forward = try #require(Check.forward("CREATE OR REPLACE VIEW s.\"V\" AS SELECT 1 AS a"))
        #expect(forward.sql == "SELECT pg_standin.set_view_attributes(a.reloid::pg_catalog.regclass, $s${\"late_binding\":false}$s$) "
            + "FROM pg_standin.view_attributes a WHERE a.reloid = pg_catalog.to_regclass($s$\"s\".\"v\"$s$) AND a.late_binding; "
            + "CREATE OR REPLACE VIEW s.\"v\" AS SELECT 1 AS a")
        #expect(forward.statements.map(\.isHidden) == [true, false] && forward.statements[1].commandTag == nil)
        #expect(forward.statements[1].rules == ["syntax.quoted-names", "view.late-binding"])
        #expect(Check.sql("CREATE OR REPLACE VIEW s.v AS SELECT 1 AS a", Check.session(status: "E")) == "CREATE OR REPLACE VIEW s.v AS SELECT 1 AS a")
    }

    @Test("WITH NO SCHEMA BINDING on a materialized view, or with no query before it, is a syntax error before anything in the text runs")
    func syntax() {
        let errors = [
            ("CREATE MATERIALIZED VIEW s.mv AS SELECT 1 AS a ‸WITH NO SCHEMA BINDING", "WITH"),
            ("CREATE VIEW s.v ‸WITH NO SCHEMA BINDING", "WITH"),
            ("CREATE VIEW s.v AS ‸WITH NO SCHEMA BINDING", "WITH"),
            ("CREATE VIEW s.v (a ‸WITH NO SCHEMA BINDING", "("),
        ]
        for (marked, token) in errors {
            let text = marked.replacingOccurrences(of: "‸", with: "")
            let refusal = Check.textRefusal(text)
            #expect(refusal?.message == "syntax error at or near \"\(token)\"" && refusal?.code == "42601", "\(text): \(refusal?.message ?? "")")
            if token != "(" { #expect(refusal?.position == Check.position(of: "‸", in: marked), "\(text)") }
        }
        // Without the clause a materialized view goes as before.
        #expect(Check.sql("CREATE MATERIALIZED VIEW s.mv AS SELECT 1 AS a") == "CREATE MATERIALIZED VIEW s.mv AS SELECT 1 AS a")
    }
}
