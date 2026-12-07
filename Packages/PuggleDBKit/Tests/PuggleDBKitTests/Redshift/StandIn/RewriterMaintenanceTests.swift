import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The stand-in's SQL rewriter on Redshift's maintenance statements: VACUUM's kinds and options, ANALYZE's forms and
/// ANALYZE COMPRESSION, as the backend SQL each becomes, and the refusals Redshift's pages call for.
@Suite("Redshift stand-in rewriter: maintenance")
struct RedshiftStandInRewriterMaintenanceTests {
    typealias Check = RedshiftStandInRewriterCheck

    // MARK: VACUUM

    @Test("VACUUM FULL, DELETE ONLY and REINDEX run as PostgreSQL's VACUUM (INDEX_CLEANUP ON) of the same table; SORT ONLY and a threshold of 0 only look the table up; each is tagged VACUUM and typed UTILITY")
    func vacuum() throws {
        let vacuumed = [
            ("VACUUM", "VACUUM (INDEX_CLEANUP ON)"), ("VACUUM FULL t", "VACUUM (INDEX_CLEANUP ON) t"), ("VACUUM DELETE ONLY", "VACUUM (INDEX_CLEANUP ON)"),
            ("VACUUM DELETE ONLY \"T\" BOOST", "VACUUM (INDEX_CLEANUP ON) \"t\""), ("VACUUM REINDEX t", "VACUUM (INDEX_CLEANUP ON) t"),
            ("VACUUM REINDEX t FORCE", "VACUUM (INDEX_CLEANUP ON) t"), ("VACUUM t TO 100 PERCENT BOOST FORCE", "VACUUM (INDEX_CLEANUP ON) t"),
            ("vacuum delete only public.t to 75 percent", "VACUUM (INDEX_CLEANUP ON) public.t"), ("VACUUM #t", "VACUUM (INDEX_CLEANUP ON) pg_temp.t"),
        ]
        for (text, sql) in vacuumed {
            let statement = try #require(Check.statements(text).first)
            #expect(statement.sql == sql, "\(text)")
            #expect(statement.commandTag == "VACUUM" && statement.queryType == "UTILITY" && statement.rules.contains("command.vacuum"), "\(text)")
            #expect(!statement.rules.contains("command.vacuum-skip") && !statement.commandTagFromResult, "\(text)")
        }
        // Nothing to sort (the stand-in keeps every table sorted) or, at 0 percent, to reclaim: the table is only looked
        // up, in dollar quotes the DO block's don't clash with.
        let skipped = [
            ("VACUUM SORT ONLY", "DO $m$BEGIN NULL; END$m$"),
            ("vacuum sort only public.t to 75 percent", "DO $m$BEGIN PERFORM $s$public.t$s$::regclass; END$m$"),
            ("VACUUM SORT ONLY #t BOOST", "DO $m$BEGIN PERFORM $s$pg_temp.t$s$::regclass; END$m$"),
            ("VACUUM t TO 0 PERCENT", "DO $m$BEGIN PERFORM $s$t$s$::regclass; END$m$"),
            ("VACUUM DELETE ONLY t TO 0 PERCENT FORCE", "DO $m$BEGIN PERFORM $s$t$s$::regclass; END$m$"),
            ("VACUUM SORT ONLY \"A$m$B\"", "DO $m1$BEGIN PERFORM $s$\"a$m$b\"$s$::regclass; END$m1$"),
        ]
        for (text, sql) in skipped {
            let statement = try #require(Check.statements(text).first)
            #expect(statement.sql == sql, "\(text)")
            #expect(statement.commandTag == "VACUUM" && statement.queryType == "UTILITY", "\(text)")
            #expect(statement.rules.contains("command.vacuum") && statement.rules.contains("command.vacuum-skip"), "\(text)")
        }
        let caseSensitive = try #require(Check.statements("VACUUM SORT ONLY \"Mixed\"", Check.session(caseSensitive: true)).first)
        #expect(caseSensitive.sql == "DO $m$BEGIN PERFORM $s$\"Mixed\"$s$::regclass; END$m$")
        // Inside a block, or after another statement, every form is refused before it runs.
        for text in ["VACUUM", "VACUUM SORT ONLY t", "VACUUM t TO 0 PERCENT", "VACUUM RECLUSTER t"] {
            let refusal = Check.refusal(text, Check.session(status: "T"))
            #expect(refusal?.code == "25001" && refusal?.message == "VACUUM cannot run inside a transaction block" && refusal?.rule == "transaction.run-alone",
                    "\(text)")
        }
        #expect(Check.forward("SELECT 1; VACUUM SORT ONLY t")?.statements.last?.refusal?.code == "25001")
    }

    @Test("VACUUM RECLUSTER looks the table up and refuses a materialized view, an interleaved sort key and ALL distribution for a user who may vacuum it, without the server's VACUUM")
    func recluster() throws {
        let statement = try #require(Check.statements("VACUUM RECLUSTER public.t BOOST").first)
        #expect(statement.sql.hasPrefix("DO $m$DECLARE") && statement.sql.hasSuffix("END$m$") && !statement.sql.contains("VACUUM ("))
        #expect(statement.sql.contains("subject oid := $s$public.t$s$::regclass;"))
        #expect(statement.sql.contains("IF pg_standin.may_maintain(session_user, subject, 'VACUUM') THEN"))
        #expect(statement.sql.contains("attributes.diststyle = 'ALL' OR (attributes.diststyle = 'AUTO' AND attributes.effective_diststyle = 'ALL')"))
        for object in ["materialized views", "tables with interleaved sort keys", "tables with ALL distribution style"] {
            #expect(statement.sql.contains("RAISE EXCEPTION USING ERRCODE = '0A000', MESSAGE = $s$VACUUM RECLUSTER isn't supported on \(object)$s$;"), "\(object)")
        }
        #expect(statement.commandTag == "VACUUM" && statement.queryType == "UTILITY")
        #expect(statement.rules.contains("command.vacuum") && statement.rules.contains("command.vacuum-recluster"))
        let temporary = try #require(Check.statements("VACUUM RECLUSTER #t").first)
        #expect(temporary.sql.contains("subject oid := $s$pg_temp.t$s$::regclass;") && temporary.rules.contains("syntax.temp-names"))
    }

    @Test("Each VACUUM that completes is recorded by the server's superuser with its user, process, table, kind, threshold and BOOST; the server's VACUUM keeps its warnings about tables the user may not vacuum from the client")
    func vacuumRecord() throws {
        let records = [
            ("VACUUM", "$s$puggle$s$, NULL, NULL, 'Full', NULL, false, 4242"),
            ("VACUUM FULL public.t TO 99 PERCENT BOOST", "$s$puggle$s$, $s$public$s$, $s$t$s$, 'Full', 99, true, 4242"),
            ("VACUUM SORT ONLY public.t TO 99 PERCENT BOOST", "$s$puggle$s$, $s$public$s$, $s$t$s$, 'Sort', 99, true, 4242"),
            ("VACUUM DELETE ONLY \"T\" TO 90 PERCENT BOOST", "$s$puggle$s$, NULL, $s$t$s$, 'Delete', 90, false, 4242"),
            ("VACUUM RECLUSTER sales.t", "$s$puggle$s$, $s$sales$s$, $s$t$s$, 'Recluster', NULL, false, 4242"),
            ("VACUUM REINDEX #t FORCE", "$s$puggle$s$, NULL, $s$t$s$, 'Reindex', NULL, false, 4242"),
            ("VACUUM dev.public.t TO 0 PERCENT", "$s$puggle$s$, $s$public$s$, $s$t$s$, 'Full', 0, false, 4242"),
            ("VACUUM SORT ONLY", "$s$puggle$s$, NULL, NULL, 'Sort', NULL, false, 4242"),
        ]
        for (text, arguments) in records {
            let statement = try #require(Check.statements(text).first)
            #expect(statement.effects == [.superuserSQL("SELECT pg_standin.record_vacuum(\(arguments))")], "\(text)")
            #expect(statement.rules.contains("command.vacuum-record"), "\(text)")
            // Only the server's VACUUM warns of the tables it skips; the forms the stand-in only looks up say nothing.
            let runsVacuum = statement.sql.hasPrefix("VACUUM")
            #expect(statement.dropsWarnings == runsVacuum && statement.rules.contains("command.vacuum-warnings") == runsVacuum, "\(text)")
        }
        let caseSensitive = try #require(Check.statements("VACUUM \"Sales\".\"T\"", Check.session(caseSensitive: true)).first)
        #expect(caseSensitive.effects == [.superuserSQL("SELECT pg_standin.record_vacuum($s$puggle$s$, $s$Sales$s$, $s$T$s$, 'Full', NULL, false, 4242)")])
        // A VACUUM refused, and an ANALYZE, record nothing and keep the server's warnings.
        let refused = try #require(Check.forward("VACUUM t", Check.session(status: "T"))?.statements.first)
        #expect(refused.effects.isEmpty && !refused.dropsWarnings)
        let analyzed = try #require(Check.statements("ANALYZE t").first)
        #expect(analyzed.effects.isEmpty && !analyzed.dropsWarnings)
    }

    @Test("VACUUM's options where the page rules them out refuse the whole text as a syntax error at the option, as does anything else after it")
    func vacuumOptions() throws {
        // TO, BOOST and FORCE need a table, REINDEX and RECLUSTER take no threshold, REINDEX no BOOST, SORT ONLY and
        // RECLUSTER no FORCE, and a threshold is an integer from 0 to 100.
        let options = [
            ("VACUUM TO 75 PERCENT", "TO"), ("VACUUM SORT ONLY BOOST", "BOOST"), ("VACUUM FORCE", "FORCE"), ("vacuum reindex listing to 75 percent", "to"),
            ("VACUUM RECLUSTER t TO 75 PERCENT", "TO"), ("VACUUM REINDEX t BOOST", "BOOST"), ("VACUUM SORT ONLY t FORCE", "FORCE"),
            ("VACUUM RECLUSTER t BOOST FORCE", "FORCE"), ("VACUUM t TO 101 PERCENT", "101"), ("VACUUM t TO 7.5 PERCENT", "7.5"),
        ]
        for (text, token) in options {
            let refusal = Check.textRefusal(text)
            #expect(refusal?.code == "42601" && refusal?.message == "syntax error at or near \"\(token)\"" && refusal?.position == Check.position(of: token, in: text)
                    && refusal?.rule == "command.vacuum-option", "\(text)")
        }
        for text in ["VACUUM REINDEX", "VACUUM RECLUSTER"] {
            #expect(Check.textRefusal(text)?.message == "syntax error at end of input", "\(text)")
        }
        #expect(Check.textRefusal("VACUUM t FORCE BOOST")?.message == "syntax error at or near \"BOOST\"")
        #expect(Check.textRefusal("VACUUM SORT t")?.message == "syntax error at or near \"t\"")
        let end = try #require(Check.textRefusal("VACUUM t TO 75"))
        #expect(end.code == "42601" && end.message == "syntax error at end of input" && end.position == 15 && end.rule == "command.syntax-end")
        #expect(Check.textRefusal("VACUUM t BOOST now")?.message == "syntax error at or near \"now\"")
    }

    // MARK: ANALYZE

    @Test("ANALYZE in Redshift's forms calls pg_standin.analyze with the table, its columns, PREDICATE COLUMNS and VERBOSE, takes its tag from the result, and runs inside a transaction block too")
    func analyze() throws {
        let call = "SELECT pg_standin.analyze("
        let forms = [
            ("ANALYZE", "NULL::regclass, NULL::text[], false, false)"), ("analyze verbose", "NULL::regclass, NULL::text[], false, true)"),
            ("analyze venue", "$s$venue$s$::regclass, NULL::text[], false, false)"),
            ("analyze venue(venueid, \"VenueName\")", "$s$venue$s$::regclass, ARRAY[$s$venueid$s$, $s$venuename$s$]::text[], false, false)"),
            ("analyze event predicate columns", "$s$event$s$::regclass, NULL::text[], true, false)"),
            ("ANALYZE VERBOSE public.sales (qtysold) ALL COLUMNS", "$s$public.sales$s$::regclass, ARRAY[$s$qtysold$s$]::text[], false, true)"),
            ("ANALYZE PREDICATE COLUMNS", "NULL::regclass, NULL::text[], true, false)"), ("ANALYZE VERBOSE ALL COLUMNS", "NULL::regclass, NULL::text[], false, true)"),
            ("ANALYZE #t", "$s$pg_temp.t$s$::regclass, NULL::text[], false, false)"), ("ANALYZE \"Sales\"", "$s$\"sales\"$s$::regclass, NULL::text[], false, false)"),
        ]
        for (text, arguments) in forms {
            let statement = try #require(Check.statements(text).first)
            #expect(statement.sql == call + arguments, "\(text)")
            #expect(statement.commandTagFromResult && statement.commandTag == nil && statement.queryType == "UTILITY", "\(text)")
            #expect(statement.rules.contains("command.analyze") && statement.dropsErrorContext, "\(text)")
        }
        let caseSensitive = try #require(Check.statements("ANALYZE \"Sales\" (\"Qty\", price)", Check.session(caseSensitive: true)).first)
        #expect(caseSensitive.sql == call + "$s$\"Sales\"$s$::regclass, ARRAY[$s$Qty$s$, $s$price$s$]::text[], false, false)")
        // Redshift runs ANALYZE in a block; only VACUUM's kind must run alone.
        let block = try #require(Check.forward("BEGIN; ANALYZE t; COMMIT"))
        #expect(block.statements.allSatisfy { $0.refusal == nil } && block.statements[1].sql == call + "$s$t$s$::regclass, NULL::text[], false, false)")
        #expect(Check.statements("ANALYZE t", Check.session(status: "T")).first?.refusal == nil)
    }

    @Test("ANALYZE's other forms refuse the whole text as a syntax error: a column list without a table, an empty or unclosed one, one holding anything but names, and words after it")
    func analyzeSyntax() throws {
        let syntax = [
            ("ANALYZE (a)", "(", 9), ("ANALYZE t ()", ")", 12), ("ANALYZE t (a.b)", ".", 13), ("ANALYZE t (a,)", ")", 14), ("ANALYZE t (1)", "1", 12),
            ("ANALYZE t PREDICATE", "PREDICATE", 11), ("ANALYZE t COLUMNS", "COLUMNS", 11), ("ANALYZE t ALL COLUMNS now", "now", 23), ("ANALYZE t u", "u", 11),
            ("ANALYZE VERBOSE VERBOSE t", "t", 25),
        ]
        for (text, token, position) in syntax {
            let refusal = Check.textRefusal(text)
            #expect(refusal?.code == "42601" && refusal?.message == "syntax error at or near \"\(token)\"" && refusal?.position == position,
                    "\(text): \(String(describing: refusal))")
        }
        #expect(Check.textRefusal("ANALYZE t (a")?.message == "syntax error at end of input")
        #expect(Check.textRefusal("ANALYSE t")?.code == "42601")
    }

    // MARK: ANALYZE COMPRESSION

    @Test("ANALYZE COMPRESSION queries pg_standin.analyze_compression with the table, its columns and COMPROWS, tagged ANALYZE COMPRESSION; COMPROWS without a table or out of its range fails when it runs")
    func analyzeCompression() throws {
        let call = "SELECT * FROM pg_standin.analyze_compression("
        let forms = [
            ("ANALYZE COMPRESSION", "NULL::regclass, NULL::text[], NULL)"), ("analyze compression listing", "$s$listing$s$::regclass, NULL::text[], NULL)"),
            ("analyze compression sales(qtysold, commission, saletime)",
             "$s$sales$s$::regclass, ARRAY[$s$qtysold$s$, $s$commission$s$, $s$saletime$s$]::text[], NULL)"),
            ("ANALYZE COMPRESSION public.t COMPROWS 1000", "$s$public.t$s$::regclass, NULL::text[], 1000)"),
            ("ANALYZE COMPRESSION #t (\"A\") COMPROWS 1000000000", "$s$pg_temp.t$s$::regclass, ARRAY[$s$a$s$]::text[], 1000000000)"),
        ]
        for (text, arguments) in forms {
            let statement = try #require(Check.statements(text).first)
            #expect(statement.sql == call + arguments, "\(text)")
            #expect(statement.commandTag == "ANALYZE COMPRESSION" && !statement.commandTagFromResult && statement.queryType == "UTILITY", "\(text)")
            #expect(statement.rules.contains("command.analyze-compression") && statement.dropsErrorContext, "\(text)")
        }
        #expect(Check.forward("BEGIN; ANALYZE COMPRESSION t; COMMIT")?.statements.allSatisfy { $0.refusal == nil } == true)

        let noTable = try #require(Check.refusal("ANALYZE COMPRESSION COMPROWS 1000"))
        #expect(noTable.code == "42601" && noTable.message == "COMPROWS requires a table name" && noTable.position == nil && noTable.rule == "command.compression-rows")
        for text in ["ANALYZE COMPRESSION t COMPROWS 999", "ANALYZE COMPRESSION t COMPROWS 1000000001", "ANALYZE COMPRESSION t (a) COMPROWS 99999999999999999999"] {
            let range = try #require(Check.refusal(text))
            #expect(range.code == "22023" && range.message == "COMPROWS must be between 1000 and 1000000000" && range.rule == "command.compression-rows-range", "\(text)")
        }
        // A syntax error comes before either.
        let syntax = [
            ("ANALYZE COMPRESSION (a)", "("), ("ANALYZE COMPRESSION t COMPROWS 1000.5", "1000.5"), ("ANALYZE COMPRESSION t COMPROWS x", "x"),
            ("ANALYZE COMPRESSION t PREDICATE COLUMNS", "PREDICATE"), ("ANALYZE COMPRESSION t (a) u", "u"), ("ANALYZE COMPRESSION COMPROWS 5 t", "t"),
            ("ANALYZE COMPRESSION t ()", ")"),
        ]
        for (text, token) in syntax {
            let refusal = Check.textRefusal(text)
            #expect(refusal?.code == "42601" && refusal?.message == "syntax error at or near \"\(token)\"", "\(text): \(String(describing: refusal))")
        }
        #expect(Check.textRefusal("ANALYZE COMPRESSION t COMPROWS")?.message == "syntax error at end of input")
    }

    // MARK: The rules

    @Test("The maintenance area's rules are in the rule table, each following AWS's pages; none claims words the pages don't give")
    func rules() {
        let ids = RedshiftStandInRules.maintenanceRules.map(\.id)
        #expect(ids == ["command.vacuum", "command.vacuum-option", "command.vacuum-skip", "command.vacuum-recluster", "command.vacuum-record",
                        "command.vacuum-warnings", "command.analyze", "command.analyze-compression", "command.compression-rows",
                        "command.compression-rows-range"])
        for rule in RedshiftStandInRules.maintenanceRules {
            #expect(RedshiftStandInRules.byID[rule.id] == rule, "\(rule.id)")
            #expect(!rule.sources.isEmpty && rule.sources.allSatisfy { $0.hasPrefix("dg/") && $0.hasSuffix(".html") }, "\(rule.id)")
            #expect(!rule.isDocumentedText && !rule.isGap, "\(rule.id)")
            #expect((rule.code == nil) == (rule.message == nil), "\(rule.id)")
        }
    }
}
