import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// SET, RESET and SHOW of Redshift's configuration parameters through the stand-in's SQL rewriter: the ones PostgreSQL
/// has go as written, the others are kept as pg_standin.<name>, values are checked as Redshift checks them, and the
/// front hears about the two it keeps for the session.
@Suite("Redshift stand-in rewriter: settings")
struct RedshiftStandInRewriterSettingTests {
    typealias Check = RedshiftStandInRewriterCheck

    @Test("SET of a parameter PostgreSQL doesn't have keeps it as pg_standin.<name>, booleans as on or off, a word in lower case and a quoted name as written; the front hears of query_group and enable_case_sensitive_identifier")
    func set() throws {
        let group = try #require(Check.statements("SET query_group TO 'Reports'").first)
        #expect(group.sql == "SET pg_standin.query_group = $s$Reports$s$" && group.effects == [.setting(name: "query_group", value: "Reports")])
        #expect(group.rules.contains("setting.set") && group.rules.contains("setting.query-group") && group.isLeaderNodeOnly && group.queryType == "UTILITY")
        #expect(group.commandTag == nil)
        #expect(Check.statements("set query_group = Reports").first?.sql == "SET pg_standin.query_group = $s$reports$s$")
        #expect(Check.statements("SET query_group TO \"Reports\"").first?.sql == "SET pg_standin.query_group = $s$Reports$s$")
        #expect(Check.statements("SET SESSION query_group TO 'a'").first?.sql == "SET pg_standin.query_group = $s$a$s$")

        let sensitive = try #require(Check.statements("SET enable_case_sensitive_identifier TO true").first)
        #expect(sensitive.sql == "SET pg_standin.enable_case_sensitive_identifier = $s$on$s$")
        #expect(sensitive.effects == [.setting(name: "enable_case_sensitive_identifier", value: "on")])
        #expect(Check.statements("SET enable_result_cache_for_session TO 0").first?.sql == "SET pg_standin.enable_result_cache_for_session = $s$off$s$")
        #expect(Check.statements("SET enable_result_cache_for_session TO 0").first?.effects == [])
        #expect(Check.statements("SET analyze_threshold_percent TO 0.5").first?.sql == "SET pg_standin.analyze_threshold_percent = $s$0.5$s$")
        #expect(Check.statements("SET LOCAL wlm_query_slot_count TO 3").first?.sql == "SET LOCAL pg_standin.wlm_query_slot_count = $s$3$s$")
        #expect(Check.statements("SET spectrum_query_maxerror TO -1").first?.sql == "SET pg_standin.spectrum_query_maxerror = $s$-1$s$")

        let reset = try #require(Check.statements("SET query_group TO DEFAULT").first)
        #expect(reset.sql == "RESET pg_standin.query_group" && reset.commandTag == "SET" && reset.effects == [.setting(name: "query_group", value: nil)])
    }

    @Test("Quoted names keep their case after SET enable_case_sensitive_identifier TO on, in the same text and in the session's later texts, and fold again after it's off")
    func caseSensitiveNames() throws {
        #expect(Check.sql("SELECT \"Mixed\" FROM \"Public\".\"T\"") == "SELECT \"mixed\" FROM \"public\".\"t\"")
        #expect(Check.statements("SELECT \"Mixed\" FROM t").first?.rules.contains("syntax.quoted-names") == true)
        #expect(Check.sql("SET enable_case_sensitive_identifier TO on; SELECT \"Mixed\" FROM \"T\"")
            == "SET pg_standin.enable_case_sensitive_identifier = $s$on$s$; SELECT \"Mixed\" FROM \"T\"")
        #expect(Check.sql("SELECT \"Mixed\" FROM \"T\"", Check.session(caseSensitive: true)) == "SELECT \"Mixed\" FROM \"T\"")
        #expect(Check.sql("SET enable_case_sensitive_identifier TO off; SELECT \"Mixed\" FROM t", Check.session(caseSensitive: true))
            == "SET pg_standin.enable_case_sensitive_identifier = $s$off$s$; SELECT \"mixed\" FROM t")
        // Users' and groups' names, and an owner's, keep the case they're quoted in.
        var admin = Check.session()
        admin.isSuperuser = true
        #expect(Check.sql("CREATE USER \"Bob\" PASSWORD DISABLE", admin)?.contains("CREATE ROLE \"Bob\" LOGIN NOSUPERUSER;") == true)
        #expect(Check.sql("ALTER TABLE \"T\" OWNER TO \"Bob\"") == "ALTER TABLE \"t\" OWNER TO \"Bob\"")
        #expect(Check.sql("CREATE SCHEMA s AUTHORIZATION \"Bob\"") == "CREATE SCHEMA s AUTHORIZATION \"Bob\"")
    }

    @Test("SET of PostgreSQL's own parameters, SEED and context variables goes as written")
    func asWritten() {
        for (text, rule) in [
            ("SET datestyle TO 'ISO, MDY'", "setting.native"), ("SET TIME ZONE 'UTC'", "setting.native"), ("SET search_path TO '$user', public", "setting.native"),
            ("SET statement_timeout = 1000", "setting.native"), ("SET extra_float_digits TO 2", "setting.native"), ("SET seed TO 0.5", "setting.seed"),
            ("SET app_context.user_id = '7'", "setting.context-variable"), ("RESET timezone", "setting.native"), ("RESET TIME ZONE", "setting.native"),
        ] {
            let statement = Check.statements(text).first
            #expect(statement?.sql == text && statement?.rules.contains(rule) == true && statement?.effects == [], "\(text)")
        }
    }

    @Test("SET refuses what Redshift refuses: names it doesn't have, values a parameter doesn't take or outside its range, a list where one value goes; LOCAL for the settings the front keeps and pg_standin's names in the stand-in's words; and syntax errors")
    func refused() throws {
        let unknown = try #require(Check.refusal("SET foo TO 1"))
        #expect(unknown.code == "42704" && unknown.message == "unrecognized configuration parameter \"foo\"" && unknown.position == 5)
        let refusals = [
            ("SET enable_result_cache_for_session TO maybe", "22023", "parameter \"enable_result_cache_for_session\" requires a Boolean value", "maybe"),
            ("SET wlm_query_slot_count TO 51", "22023", "51 is outside the valid range for parameter \"wlm_query_slot_count\" (1 .. 50)", "51"),
            ("SET wlm_query_slot_count TO 2.5", "22023", "parameter \"wlm_query_slot_count\" requires an integer value", "2.5"),
            ("SET analyze_threshold_percent TO 101", "22023", "101 is outside the valid range for parameter \"analyze_threshold_percent\" (0 .. 100)", "101"),
            ("SET analyze_threshold_percent TO 'lots'", "22023", "parameter \"analyze_threshold_percent\" requires a numeric value", "'lots'"),
            ("SET max_concurrency_scaling_clusters TO -1", "22023", "-1 is outside the valid range for parameter \"max_concurrency_scaling_clusters\" (0 .. 10)", "-1"),
            ("SET query_group TO 'a', 'b'", "22023", "SET query_group takes only one argument", "'a'"),
            ("SHOW nope", "42704", "unrecognized configuration parameter \"nope\"", "nope"),
            ("RESET nope", "42704", "unrecognized configuration parameter \"nope\"", "nope"),
        ]
        for (text, code, message, at) in refusals {
            let refusal = Check.refusal(text)
            #expect(refusal?.code == code && refusal?.message == message && refusal?.position == Check.position(of: at, in: text), "\(text)")
        }
        let local = try #require(Check.refusal("SET LOCAL query_group TO 'x'"))
        #expect(local.message == "The local Redshift stand-in doesn't support SET LOCAL query_group." && local.isGap && local.rule == "setting.local-gap")
        #expect(Check.refusal("SET LOCAL enable_case_sensitive_identifier TO on")?.rule == "setting.local-gap")
        for text in ["SET pg_standin.namespace TO 'x'", "RESET pg_standin.namespace", "SHOW pg_standin.namespace"] {
            #expect(Check.refusal(text)?.message == "The local Redshift stand-in doesn't support settings named pg_standin.*.", "\(text)")
        }
        #expect(Check.textRefusal("SET query_group")?.message == "syntax error at end of input")
        #expect(Check.textRefusal("SET query_group 'x'")?.message == "syntax error at or near \"'x'\"")
        #expect(Check.textRefusal("SHOW query_group extra")?.message == "syntax error at or near \"extra\"")
    }

    @Test("RESET keeps PostgreSQL's own parameters as written and resets the others; RESET ALL resets every parameter, tagged RESET, and the front's two")
    func reset() throws {
        let group = try #require(Check.statements("RESET query_group").first)
        #expect(group.sql == "RESET pg_standin.query_group" && group.effects == [.setting(name: "query_group", value: nil)] && group.isLeaderNodeOnly)
        let all = try #require(Check.statements("RESET ALL").first)
        #expect(all.sql.hasPrefix("DO $reset$BEGIN RESET pg_standin.analyze_threshold_percent; RESET pg_standin.cast_super_null_on_error; RESET datestyle;"))
        #expect(all.sql.hasSuffix("RESET pg_standin.wlm_query_slot_count; END$reset$"))
        #expect(all.sql.components(separatedBy: "RESET ").count - 1 == RedshiftStandInRules.parameters.count)
        #expect(all.commandTag == "RESET")
        #expect(all.effects == [.setting(name: "enable_case_sensitive_identifier", value: nil), .setting(name: "query_group", value: nil)])
        #expect(Check.sql("RESET ALL; SELECT \"Mixed\"", Check.session(caseSensitive: true))?.hasSuffix("; SELECT \"mixed\"") == true)
    }

    @Test("SHOW of a parameter reads it as Redshift shows it, in a column named after it; SHOW ALL lists them; both are tagged SHOW; Redshift's SHOW commands for objects read their own functions")
    func show() throws {
        let group = try #require(Check.statements("SHOW query_group").first)
        #expect(group.sql == "SELECT pg_standin.show_setting($s$query_group$s$) AS \"query_group\"" && group.commandTag == "SHOW" && group.isLeaderNodeOnly)
        #expect(group.rules.contains("setting.show"))
        #expect(Check.statements("show TIME ZONE").first?.sql == "SELECT pg_standin.show_setting($s$timezone$s$) AS \"timezone\"")
        #expect(Check.statements("SHOW \"DateStyle\"").first?.sql == "SELECT pg_standin.show_setting($s$datestyle$s$) AS \"datestyle\"")
        let all = try #require(Check.statements("SHOW ALL").first)
        #expect(all.sql == "SELECT * FROM pg_standin.show_all()" && all.commandTag == "SHOW")
        let tables = try #require(Check.statements("SHOW TABLES FROM SCHEMA dev.public").first)
        #expect(tables.sql == "SELECT * FROM pg_standin.show_tables($s$dev$s$, $s$public$s$, NULL, NULL)" && tables.commandTag == "SHOW")
        #expect(tables.rules.contains("show.listing") && !tables.rules.contains("setting.show"))
    }
}
