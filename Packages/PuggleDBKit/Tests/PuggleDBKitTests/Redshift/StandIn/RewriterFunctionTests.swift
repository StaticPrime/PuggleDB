import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// Redshift's functions, names and clauses through the stand-in's SQL rewriter: the ones PostgreSQL writes otherwise are
/// rewritten, and a query on Redshift's compute nodes refuses leader-node-only functions, PostgreSQL's own functions and
/// syntax PostgreSQL added after 8.0, as Redshift does.
@Suite("Redshift stand-in rewriter: functions and syntax")
struct RedshiftStandInRewriterFunctionTests {
    typealias Check = RedshiftStandInRewriterCheck

    @Test("NVL, NVL2, DECODE, CONVERT and LISTAGG … WITHIN GROUP become PostgreSQL's, a call's arguments rewritten inside it")
    func restructured() throws {
        let rewrites = [
            ("SELECT nvl(a, b, 0) FROM t", "SELECT coalesce(a, b, 0) FROM t"),
            ("SELECT NVL2(a, 'set', 'unset') FROM t", "SELECT CASE WHEN (a) IS NOT NULL THEN ('set') ELSE ('unset') END FROM t"),
            ("SELECT NVL2(NVL(a, b), 1, 0) FROM t", "SELECT CASE WHEN (coalesce(a, b)) IS NOT NULL THEN (1) ELSE (0) END FROM t"),
            ("SELECT DECODE(a, 1, 'one', 2, 'two', 'other') FROM t",
             "SELECT CASE WHEN (a) IS NOT DISTINCT FROM (1) THEN ('one') WHEN (a) IS NOT DISTINCT FROM (2) THEN ('two') ELSE ('other') END FROM t"),
            ("SELECT DECODE(a, NULL, 'none') FROM t", "SELECT CASE WHEN (a) IS NOT DISTINCT FROM (NULL) THEN ('none') END FROM t"),
            ("SELECT CONVERT(integer, '42')", "SELECT CAST(('42') AS integer)"),
            ("SELECT CONVERT(varchar(10), NVL(a, '')) FROM t", "SELECT CAST((coalesce(a, '')) AS varchar(10)) FROM t"),
            ("SELECT LISTAGG(name, ', ') WITHIN GROUP (ORDER BY name DESC) FROM t", "SELECT listagg(name, ', ' ORDER BY name DESC) FROM t"),
            ("SELECT k, LISTAGG(NVL(name, '?')) WITHIN GROUP (ORDER BY NVL(name, '?')) FROM t GROUP BY k",
             "SELECT k, listagg(coalesce(name, '?') ORDER BY coalesce(name, '?')) FROM t GROUP BY k"),
            ("SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY a) FROM t", "SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY a) FROM t"),
        ]
        for (text, sql) in rewrites {
            #expect(Check.sql(text) == sql, "\(text)")
        }
        #expect(Check.statements("SELECT NVL2(a, 1, 0) FROM t").first?.rules == ["function.nvl2"])

        let decode = try #require(Check.refusal("SELECT DECODE(a, 1) FROM t"))
        #expect(decode.code == "42883" && decode.message == "function decode(text, integer) does not exist" && decode.position == 8)
        let window = try #require(Check.refusal("SELECT LISTAGG(name) WITHIN GROUP (ORDER BY name) OVER (PARTITION BY k) FROM t"))
        #expect(window.message == "The local Redshift stand-in doesn't support LISTAGG with WITHIN GROUP as a window function." && window.isGap)
    }

    @Test("Redshift's functions of its own go to the stand-in's, keeping the column names Redshift gives them; date parts written as words go as strings")
    func redshiftFunctions() throws {
        var session = Check.session()
        session.lastQueryID = 77
        session.lastUserQueryID = 76
        session.lastCopyCount = 5
        let rewrites = [
            ("SELECT SYSDATE", "SELECT pg_catalog.\"timestamp\"(pg_catalog.sysdate())"),
            ("SELECT getdate()", "SELECT pg_catalog.\"timestamp\"(pg_catalog.getdate())"),
            ("SELECT a AS sysdate, t.sysdate FROM t", "SELECT a AS sysdate, t.sysdate FROM t"),
            ("SELECT CURRENT_USER_ID", "SELECT pg_catalog.current_user_id()"),
            ("SELECT CURRENT_NAMESPACE", "SELECT pg_standin.current_namespace()"),
            ("SELECT version()", "SELECT pg_standin.version()"),
            ("SELECT current_setting('query_group')", "SELECT pg_standin.current_setting('query_group')"),
            ("SELECT pg_last_query_id(), last_user_query_id(), pg_last_copy_count()", "SELECT pg_last_query_id(77), last_user_query_id(76), pg_last_copy_count(5)"),
            ("SELECT AVG(a), pg_catalog.avg(b) FROM t", "SELECT pg_standin.avg(a), pg_standin.avg(b) FROM t"),
            ("SELECT regexp_replace(a, 'x', 'y', 2) FROM t", "SELECT pg_standin.regexp_replace(a, 'x', 'y', 2) FROM t"),
            ("SELECT ARRAY(1, 'a', NVL(b, 2)), ARRAY() FROM t",
             "SELECT pg_standin.\"array\"(pg_standin.super_value(1), pg_standin.super_value('a'), pg_standin.super_value(coalesce(b, 2))), pg_standin.\"array\"() FROM t"),
            ("SELECT ARRAY(SELECT 1)", "SELECT ARRAY(SELECT 1)"),
            ("SELECT DATEADD(day, 1, d), DATEDIFF(month, a, b), DATE_PART(dow, d) FROM t",
             "SELECT DATEADD('day', 1, d), DATEDIFF('month', a, b), pg_catalog.pgdate_part('dow', d) FROM t"),
            ("SELECT date_part('year', d), pg_catalog.date_part(month, d) FROM t",
             "SELECT pg_catalog.pgdate_part('year', d), pg_catalog.pgdate_part('month', d) FROM t"),
            ("SELECT DATEADD('day', 1, d) FROM t", "SELECT DATEADD('day', 1, d) FROM t"),
            ("SELECT * FROM #stage", "SELECT * FROM pg_temp.stage"),
            ("CREATE TABLE #stage (a int)", "CREATE TABLE pg_temp.stage (a int)"),
            ("SELECT a FROM t MINUS SELECT a FROM u", "SELECT a FROM t EXCEPT SELECT a FROM u"),
            ("SELECT TOP 10 a FROM t ORDER BY a", "SELECT  a FROM t ORDER BY a LIMIT 10"),
        ]
        for (text, sql) in rewrites {
            #expect(Check.sql(text, session) == sql, "\(text)")
        }
        #expect(Check.statements("SELECT SYSDATE").first?.rules == ["function.sysdate", "command.leader-node"])
        for text in ["SELECT TOP 10 a FROM t LIMIT 5", "SELECT * FROM (SELECT TOP 1 a FROM t) x", "SELECT TOP 1 a FROM t UNION SELECT a FROM u"] {
            let refusal = Check.refusal(text)
            #expect(refusal?.message == "The local Redshift stand-in doesn't support TOP in a subquery, beside a set operation or with LIMIT." && refusal?.isGap == true,
                    "\(text)")
        }
    }

    @Test("A query that reads user or system tables refuses leader-node-only functions and PostgreSQL's own with one INFO per function, then Redshift's error; alone, or on the catalog, they run")
    func leaderNode() throws {
        let schema = try #require(Check.refusal("SELECT current_schema(), a FROM t"))
        #expect(schema.code == "0A000" && schema.message == "Specified types or functions (one per INFO message) not supported on Redshift tables.")
        #expect(schema.notices == [RedshiftStandInNotice(message: "Function \"current_schema()\" not supported.")] && schema.position == nil)
        #expect(schema.rule == "function.leader-node" && !schema.isGap)
        #expect(schema.backendSQL.hasSuffix("NULL, NULL, ARRAY[$s$Function \"current_schema()\" not supported.$s$])"))

        let signatures = [
            ("SELECT now(), CURRENT_TIMESTAMP, a FROM t", ["now()"]),
            ("INSERT INTO t VALUES (now())", ["now()"]),
            ("SELECT has_table_privilege('t', 'select'), factorial(5) FROM t", ["has_table_privilege(text,text)", "factorial(bigint)"]),
            ("SELECT generate_series(1, 3), a FROM t", ["generate_series(integer,integer)"]),
            ("SELECT a FROM t WHERE b = pg_catalog.pg_typeof(a)::text", ["pg_typeof(text)"]),
            ("SELECT k FROM svv_table_info WHERE has_schema_privilege('public', 'usage')", ["has_schema_privilege(text,text)"]),
        ]
        for (text, functions) in signatures {
            #expect(Check.refusal(text)?.notices.map(\.message) == functions.map { "Function \"\($0)\" not supported." }, "\(text)")
        }
        for text in ["SELECT current_schema()", "SELECT now()", "SELECT generate_series(1, 3)", "SELECT relname FROM pg_class WHERE relnamespace = current_schema()::regnamespace",
                     "SELECT table_name FROM information_schema.tables WHERE table_schema = current_schema()", "SELECT myschema.now() FROM t",
                     "SELECT CONVERT(integer, a) FROM t"] {
            #expect(Check.statements(text).first?.refusal == nil, "\(text)")
        }

        let substr = try #require(Check.refusal("SELECT SUBSTR(a, 1, 2) FROM t"))
        #expect(substr.code == "0A000" && substr.message == "SUBSTR() function is not supported (Hint: use SUBSTRING instead)" && substr.position == 8)
        #expect(Check.statements("SELECT SUBSTRING(a, 1, 2) FROM t").first?.refusal == nil)
        #expect(Check.statements("SELECT SUBSTR('abc', 1, 2)").first?.refusal == nil)

        let distinct = try #require(Check.refusal("SELECT a FROM t WHERE b IS NOT DISTINCT FROM c"))
        #expect(distinct.code == "0A000" && distinct.message == "IS DISTINCT FROM is not supported" && distinct.position == 25)
        #expect(Check.statements("SELECT 1 IS DISTINCT FROM 2").first?.refusal == nil)
    }

    @Test("Syntax Redshift doesn't have refuses the whole text: E'…' strings, RETURNING, ON CONFLICT, an aggregate's FILTER and VALUES lists outside INSERT")
    func postgresSyntax() throws {
        let escape = try #require(Check.textRefusal("SELECT 1; SELECT E'a\\nb'"))
        #expect(escape.code == "42601" && escape.message == "syntax error at or near \"'a\\nb'\"" && escape.position == 19 && escape.rule == "syntax.escape-string")
        let clauses = [
            ("INSERT INTO t VALUES (1) RETURNING a", "RETURNING"), ("INSERT INTO t VALUES (1) ON CONFLICT DO NOTHING", "ON"),
            ("SELECT count(*) FILTER (WHERE a > 1) FROM t", "FILTER"), ("SELECT * FROM (VALUES (1)) v (a)", "VALUES"),
            ("UPDATE t SET a = 1 RETURNING a", "RETURNING"), ("DELETE FROM t RETURNING a", "RETURNING"),
        ]
        for (text, token) in clauses {
            let refusal = Check.textRefusal(text)
            #expect(refusal?.message == "syntax error at or near \"\(token)\"" && refusal?.position == Check.position(of: token, in: text)
                    && refusal?.rule == "syntax.postgresql-clause", "\(text)")
        }
        // VALUES on its own is a VALUES list used as a constant table too.
        let values = try #require(Check.textRefusal("VALUES (1), (2)"))
        #expect(values.message == "syntax error at or near \"VALUES\"" && values.position == 1 && values.rule == "syntax.postgresql-clause")
        for text in ["INSERT INTO t VALUES (1), (2)", "INSERT INTO t (a) VALUES (1)", "INSERT INTO t DEFAULT VALUES", "SELECT 'values', \"filter\" FROM t"] {
            #expect(Check.statements(text).first?.refusal == nil, "\(text)")
        }
    }
}
