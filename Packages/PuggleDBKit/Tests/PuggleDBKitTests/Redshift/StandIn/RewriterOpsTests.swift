import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// CANCEL, PG_CANCEL_BACKEND, PG_TERMINATE_BACKEND, PG_BACKEND_PID, the superuser queue and LOCK through the stand-in's
/// SQL rewriter, and the texts the setup SQL and the front give for them, which the rule table holds.
@Suite("Redshift stand-in rewriter: CANCEL, the backend functions, the superuser queue and LOCK")
struct RedshiftStandInRewriterOpsTests {
    typealias Check = RedshiftStandInRewriterCheck
    typealias Rules = RedshiftStandInRules

    // MARK: CANCEL

    @Test("CANCEL process_id runs pg_standin.cancel tagged CANCEL, on the leader node only; with a message, the front is left the message for the cancelled session; in a block and in a text of several statements alike")
    func cancel() throws {
        let plain = try #require(Check.statements("CANCEL 802").first)
        #expect(plain.sql == "CALL pg_standin.cancel(802)" && plain.commandTag == "CANCEL" && plain.rules == ["ops.cancel"])
        #expect(plain.effects == [] && plain.isLeaderNodeOnly && plain.queryType == "UTILITY" && plain.dropsErrorContext && plain.logText == "CANCEL 802")

        let message = try #require(Check.statements("cancel 802 'Long-running query'").first)
        #expect(message.sql == "CALL pg_standin.cancel(802)" && message.commandTag == "CANCEL")
        #expect(message.effects == [.cancelMessage(processID: 802, message: "Long-running query")])
        #expect(message.rules == ["ops.cancel", "ops.cancel-message"])
        #expect(Check.statements("CANCEL 802 'it''s stuck'").first?.effects == [.cancelMessage(processID: 802, message: "it's stuck")])

        // A workgroup's session_id, in a transaction block.
        let block = try #require(Check.statements("CANCEL 1073791534", Check.session(.serverless, status: "T")).first)
        #expect(block.sql == "CALL pg_standin.cancel(1073791534)" && block.commandTag == "CANCEL")

        // The superuser queue, as gsg/cancel_query.html runs it.
        let queue = Check.statements("SET query_group TO 'superuser'; CANCEL 1073791534; RESET query_group")
        #expect(queue.map(\.sql) == ["SET pg_standin.query_group = $s$superuser$s$", "CALL pg_standin.cancel(1073791534)", "RESET pg_standin.query_group"])
        #expect(queue.map(\.commandTag) == [nil, "CANCEL", nil])
        #expect(queue.first?.rules.contains("ops.superuser-queue") == true && queue.first?.effects == [.setting(name: "query_group", value: "superuser")])
    }

    @Test("CANCEL takes a whole number and at most one quoted message: anything else is a syntax error that refuses the whole text", arguments: [
        ("CANCEL", nil), ("CANCEL abc", "abc"), ("CANCEL -1", "-"), ("CANCEL 3000000000", "3000000000"), ("CANCEL 1.5", "1.5"),
        ("CANCEL 802 'a' 'b'", "'b'"), ("CANCEL 802 message", "message"), ("CANCEL 802, 803", ","), ("SELECT 1; CANCEL $$802$$", "$$802$$"),
    ] as [(String, String?)])
    func cancelSyntax(text: String, token: String?) throws {
        let refusal = try #require(Check.textRefusal(text))
        #expect(refusal.code == "42601")
        if let token {
            #expect(refusal.message == "syntax error at or near \"\(token)\"" && refusal.position == Check.position(of: token, in: text))
        } else {
            #expect(refusal.message == "syntax error at end of input" && refusal.position == text.count + 1)
        }
    }

    // MARK: The superuser queue

    @Test("SET query_group TO 'superuser' is noted as the superuser queue and kept as any label; other groups, and SET LOCAL, aren't")
    func superuserQueue() throws {
        for text in ["SET query_group TO 'superuser'", "set query_group = superuser", "SET SESSION query_group TO \"superuser\"", "SET \"query_group\" TO 'superuser'"] {
            let statement = try #require(Check.statements(text).first, "\(text)")
            #expect(statement.rules == ["ops.superuser-queue", "command.leader-node", "setting.set", "setting.query-group"], "\(text)")
            #expect(statement.sql == "SET pg_standin.query_group = $s$superuser$s$" && statement.effects == [.setting(name: "query_group", value: "superuser")],
                    "\(text)")
        }
        for text in ["SET query_group TO 'reports'", "SET query_group TO 'Superuser'", "SET query_group TO DEFAULT", "SET wlm_query_slot_count TO 2"] {
            #expect(Check.statements(text).first?.rules.contains("ops.superuser-queue") == false, "\(text)")
        }
        #expect(Check.refusal("SET LOCAL query_group TO 'superuser'")?.rule == "setting.local-gap")
    }

    // MARK: The backend functions

    @Test("PG_CANCEL_BACKEND and PG_TERMINATE_BACKEND with one argument call the stand-in's own, keeping their column names; PG_BACKEND_PID() runs as written")
    func backendFunctions() throws {
        for (text, sql) in [
            ("SELECT PG_CANCEL_BACKEND(802)", "SELECT pg_standin.pg_cancel_backend(802)"),
            ("SELECT pg_catalog.pg_terminate_backend(8585)", "SELECT pg_standin.pg_terminate_backend(8585)"),
            ("select pg_terminate_backend(pid) from stv_recents where status = 'Running'",
             "select pg_standin.pg_terminate_backend(pid) from stv_recents where status = 'Running'"),
            ("SELECT pg_cancel_backend(NULL), pg_cancel_backend('802'), pg_cancel_backend(802::smallint), pg_cancel_backend(802::int), pg_cancel_backend(-1)",
             "SELECT pg_standin.pg_cancel_backend(NULL), pg_standin.pg_cancel_backend('802'), pg_standin.pg_cancel_backend(802::smallint), pg_standin.pg_cancel_backend(802::int), pg_standin.pg_cancel_backend(-1)"),
            ("SELECT pg_cancel_backend(NVL(NULL, 802))", "SELECT pg_standin.pg_cancel_backend(coalesce(NULL, 802))"),
            // Not Redshift's: another schema's function, a definition, a missing argument (the backend's syntax error).
            ("SELECT app.pg_cancel_backend(1)", "SELECT app.pg_cancel_backend(1)"),
            ("DROP FUNCTION pg_cancel_backend(integer)", "DROP FUNCTION pg_cancel_backend(integer)"),
            ("SELECT pg_cancel_backend(1,)", "SELECT pg_cancel_backend(1,)"),
            ("SELECT PG_BACKEND_PID()", "SELECT PG_BACKEND_PID()"),
        ] {
            #expect(Check.sql(text) == sql, "\(text)")
        }
        #expect(Check.statements("SELECT PG_CANCEL_BACKEND(802)").first?.rules == ["ops.pg-cancel-backend", "command.leader-node"])
        #expect(Check.statements("SELECT PG_TERMINATE_BACKEND(802)").first?.rules == ["ops.pg-terminate-backend", "command.leader-node"])
        #expect(Check.statements("SELECT PG_BACKEND_PID()").first?.rules == ["ops.pg-backend-pid", "command.leader-node"])
    }

    @Test("PG_CANCEL_BACKEND and PG_TERMINATE_BACKEND with other arguments are refused as functions that don't exist, PostgreSQL's two-argument PG_TERMINATE_BACKEND among them", arguments: [
        ("SELECT pg_terminate_backend(8585, 5000)", "function pg_terminate_backend(integer, integer) does not exist", "pg_terminate_backend"),
        ("SELECT pg_cancel_backend()", "function pg_cancel_backend() does not exist", "pg_cancel_backend"),
        ("SELECT pg_cancel_backend(802::bigint)", "function pg_cancel_backend(bigint) does not exist", "pg_cancel_backend"),
        ("SELECT pg_cancel_backend(3000000000)", "function pg_cancel_backend(bigint) does not exist", "pg_cancel_backend"),
        ("SELECT pg_cancel_backend(1.5)", "function pg_cancel_backend(numeric) does not exist", "pg_cancel_backend"),
        ("SELECT PG_TERMINATE_BACKEND(true)", "function pg_terminate_backend(boolean) does not exist", "PG_TERMINATE_BACKEND"),
        ("SELECT pg_cancel_backend('a', 'b')", "function pg_cancel_backend(unknown, unknown) does not exist", "pg_cancel_backend"),
        ("SELECT pg_catalog.pg_cancel_backend(1, 2)", "function pg_cancel_backend(integer, integer) does not exist", "pg_catalog"),
    ])
    func backendFunctionArguments(text: String, message: String, at fragment: String) throws {
        let refusal = try #require(Check.refusal(text))
        #expect(refusal.code == "42883" && refusal.message == message && refusal.rule == "ops.backend-function-arguments")
        #expect(refusal.position == Check.position(of: fragment, in: text) && !refusal.isGap)
    }

    // MARK: LOCK

    @Test("LOCK checks that each name is a table, then locks it, in one DO block tagged LOCK TABLE, on the leader node only, the names rewritten as Redshift reads them")
    func lock() throws {
        let one = try #require(Check.statements("LOCK t").first)
        #expect(one.sql == #"DO $s1$DECLARE target record; BEGIN SELECT c.relkind, c.relname INTO target FROM pg_catalog.pg_class c WHERE c.oid = $s$t$s$::pg_catalog.regclass; IF target.relkind NOT IN ('r', 'p') THEN RAISE EXCEPTION USING ERRCODE = '42809', MESSAGE = pg_catalog.format($s$"%s" is not a table$s$, target.relname); END IF; LOCK TABLE t; END$s1$"#)
        #expect(one.commandTag == "LOCK TABLE" && one.rules == ["ops.lock"] && one.isLeaderNodeOnly && one.queryType == "UTILITY" && one.dropsErrorContext)
        #expect(one.logText == "LOCK t")

        let several = try #require(Check.statements("lock table public.event, \"Sales\", #recent").first)
        let locks = several.sql.matches(of: /LOCK TABLE ([^;]+);/).map { String($0.output.1) }
        #expect(locks == ["public.event", "\"sales\"", "pg_temp.recent"])
        let checked = several.sql.matches(of: /c\.oid = \$s\$([^$]+)\$s\$::pg_catalog\.regclass/).map { String($0.output.1) }
        #expect(checked == locks)
        #expect(several.rules == ["ops.lock", "syntax.quoted-names", "syntax.temp-names"])
        #expect(Check.statements("LOCK \"Sales\"", Check.session(caseSensitive: true)).first?.sql.contains("LOCK TABLE \"Sales\";") == true)

        // The same in a transaction block, a failed one (the backend refuses it there) and a text of several statements.
        #expect(Check.statements("LOCK t", Check.session(status: "T")).first?.sql == one.sql)
        #expect(Check.statements("LOCK t", Check.session(status: "E")).first?.sql == one.sql)
        let text = Check.statements("BEGIN; LOCK t; SELECT 1; COMMIT")
        #expect(text.map(\.commandTag) == [nil, "LOCK TABLE", nil, nil] && text[1].sql == one.sql)
        // A name holding the quote's tag gets another.
        let tagged = try #require(Check.statements("LOCK \"a$s$b\"", Check.session(caseSensitive: true)).first)
        #expect(tagged.sql.contains(#"c.oid = $s1$"a$s$b"$s1$::pg_catalog.regclass"#) && tagged.sql.hasPrefix("DO $s2$") && tagged.sql.hasSuffix("END$s2$"))
    }

    @Test("LOCK takes the page's grammar only: PostgreSQL's lock modes, NOWAIT, ONLY and * are syntax errors, as are missing names", arguments: [
        ("LOCK", nil), ("LOCK TABLE", nil), ("LOCK t,", nil), ("LOCK t IN ACCESS SHARE MODE", "IN"), ("LOCK TABLE t NOWAIT", "NOWAIT"),
        ("LOCK ONLY t", "ONLY"), ("LOCK t *", "*"), ("LOCK t, , u", ","), ("LOCK t u", "u"),
    ] as [(String, String?)])
    func lockSyntax(text: String, token: String?) throws {
        let refusal = try #require(Check.textRefusal(text))
        #expect(refusal.code == "42601")
        if let token {
            let position = token == "," ? Check.position(of: ", ,", in: text).map { $0 + 2 } : Check.position(of: token, in: text)
            #expect(refusal.message == "syntax error at or near \"\(token)\"" && refusal.position == position)
        } else {
            #expect(refusal.message == "syntax error at end of input")
        }
    }

    // MARK: The texts

    @Test("The rules hold the setup SQL's and the front's texts: the setup raises the missing session's and another user's words, and makes the backend functions as STRICT definer functions of one integer; the front words cancelled and timed-out statements as the rules do")
    func texts() throws {
        for rule in Rules.opsRules {
            #expect(Rules.byID[rule.id] == rule && Rules.table.contains(rule), "\(rule.id)")
        }
        let sql = RedshiftStandInSetupSQL.procedures.sql
        let missing = Rules.noSession.message(["pid": "%s"])
        #expect(sql.components(separatedBy: "MESSAGE = format('\(missing)', process)").count - 1 == 2)
        #expect(sql.components(separatedBy: "ERRCODE = '\(Rules.noSession.code ?? "")'").count - 1 >= 2)
        #expect(sql.components(separatedBy: "ERRCODE = '\(Rules.otherUsersSession.code ?? "")', MESSAGE = '\(Rules.otherUsersSession.message())'").count - 1 == 2)
        for name in ["pg_cancel_backend", "pg_terminate_backend"] {
            #expect(sql.contains("CREATE OR REPLACE FUNCTION pg_standin.\(name)(process integer) RETURNS integer\n    LANGUAGE plpgsql STRICT SECURITY DEFINER"),
                    "\(name)")
        }

        let request = RedshiftStandInWireNotice(severity: "ERROR", code: "57014", message: RedshiftStandInRelay.cancelledByRequest)
        let timeout = RedshiftStandInWireNotice(severity: "ERROR", code: "57014", message: RedshiftStandInRelay.cancelledByTimeout)
        #expect(RedshiftStandInRelay.cancelSentence(request, queryID: 168, message: nil) == Rules.cancelledStatement.message(["query": "168"]))
        #expect(RedshiftStandInRelay.cancelSentence(request, queryID: 168, message: "Long-running query")
                == Rules.cancelMessage.message(["message": "Long-running query"]))
        #expect(RedshiftStandInRelay.cancelSentence(timeout, queryID: 150, message: nil) == Rules.statementTimeout.message(["query": "150"]))
        #expect([Rules.cancelledStatement, Rules.cancelMessage, Rules.statementTimeout].allSatisfy { $0.code == "57014" && $0.isDocumentedText })
    }
}
