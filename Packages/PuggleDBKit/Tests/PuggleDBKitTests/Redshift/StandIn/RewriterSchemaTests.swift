import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// CREATE SCHEMA and ALTER SCHEMA with QUOTA through the stand-in's SQL rewriter: the schema made without its QUOTA,
/// then the quota set in megabytes through the stand-in's function, the client hearing the statement's own tag.
@Suite("Redshift stand-in rewriter: schema quotas")
struct RedshiftStandInRewriterSchemaTests {
    typealias Check = RedshiftStandInRewriterCheck

    /// The block that makes a schema with `create`, then sets its quota with `arguments`.
    static func created(_ create: String, _ arguments: String) -> String {
        "DO $d$BEGIN EXECUTE $s$\(create)$s$; PERFORM pg_standin.set_schema_quota(\(arguments)); END$d$"
    }

    @Test("CREATE SCHEMA … QUOTA makes the schema without its QUOTA, then sets the quota in megabytes (MB, GB by default, TB); IF NOT EXISTS sets it only on a schema it made; UNLIMITED sets none")
    func createSchema() {
        let forms = [
            ("CREATE SCHEMA us_sales AUTHORIZATION dwuser QUOTA 50 GB", Self.created("CREATE SCHEMA us_sales AUTHORIZATION dwuser", "$s$us_sales$s$, 51200")),
            ("CREATE SCHEMA IF NOT EXISTS \"S\" QUOTA 10", Self.created("CREATE SCHEMA IF NOT EXISTS \"s\"", "$s$s$s$, 10240, true")),
            ("create schema s quota 5 mb", Self.created("create schema s", "$s$s$s$, 5")),
            ("CREATE SCHEMA s QUOTA 2 TB", Self.created("CREATE SCHEMA s", "$s$s$s$, 2097152")),
            ("CREATE SCHEMA AUTHORIZATION \"Bob\" QUOTA 1 gb CREATE TABLE t (a int)",
             Self.created("CREATE SCHEMA AUTHORIZATION \"Bob\" CREATE TABLE t (a int)", "$s$Bob$s$, 1024")),
            ("CREATE SCHEMA s QUOTA UNLIMITED", "CREATE SCHEMA s"),
            ("CREATE SCHEMA s AUTHORIZATION \"Bob\"", "CREATE SCHEMA s AUTHORIZATION \"Bob\""),
        ]
        for (text, sql) in forms {
            #expect(Check.sql(text) == sql, "\(text)")
        }
        let statement = Check.statements("CREATE SCHEMA s QUOTA 1").first
        #expect(statement?.commandTag == "CREATE SCHEMA" && statement?.rules.contains("schema.quota") == true && statement?.queryType == "DDL")
        #expect(statement?.dropsErrorContext == true)
    }

    @Test("ALTER SCHEMA … QUOTA sets the quota in megabytes, UNLIMITED as none, tagged ALTER SCHEMA; its other forms go as written")
    func alterSchema() {
        #expect(Check.sql("ALTER SCHEMA s QUOTA 300 GB") == "DO $d$BEGIN PERFORM pg_standin.set_schema_quota($s$s$s$, 307200); END$d$")
        #expect(Check.sql("ALTER SCHEMA \"S\" QUOTA UNLIMITED") == "DO $d$BEGIN PERFORM pg_standin.set_schema_quota($s$s$s$, NULL); END$d$")
        #expect(Check.sql("ALTER SCHEMA s QUOTA 99999999999999999999 TB") == "DO $d$BEGIN PERFORM pg_standin.set_schema_quota($s$s$s$, 9223372036854775807); END$d$")
        let statement = Check.statements("ALTER SCHEMA s QUOTA 1").first
        #expect(statement?.commandTag == "ALTER SCHEMA" && statement?.rules == ["schema.quota"])
        #expect(Check.sql("ALTER SCHEMA s RENAME TO u") == "ALTER SCHEMA s RENAME TO u")
        #expect(Check.sql("ALTER SCHEMA s OWNER TO \"Bob\"") == "ALTER SCHEMA s OWNER TO \"Bob\"")
    }

    @Test("A QUOTA that isn't a number of MB, GB or TB, or UNLIMITED, is a syntax error before anything in the text runs")
    func syntax() {
        let errors = [
            ("ALTER SCHEMA s QUOTA ‸lots", "lots"), ("ALTER SCHEMA s QUOTA 5 GB ‸extra", "extra"), ("CREATE SCHEMA s QUOTA ‸-1", "-"),
            ("CREATE SCHEMA s QUOTA ‸1.5 GB", "1.5"), ("ALTER SCHEMA s QUOTA 5 ‸PB", "PB"),
        ]
        for (marked, token) in errors {
            let text = marked.replacingOccurrences(of: "‸", with: "")
            let refusal = Check.textRefusal(text)
            #expect(refusal?.message == "syntax error at or near \"\(token)\"" && refusal?.position == Check.position(of: "‸", in: marked), "\(text)")
        }
        #expect(Check.textRefusal("ALTER SCHEMA s QUOTA")?.message == "syntax error at end of input")
    }
}
