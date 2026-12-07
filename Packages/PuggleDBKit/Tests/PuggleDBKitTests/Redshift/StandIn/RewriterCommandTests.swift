import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The stand-in's SQL rewriter over whole texts: the rule table, statements sent as written or rewritten with spans back
/// to the client's text, TRUNCATE's commits, statements that can't run in a transaction block, PostgreSQL's own commands,
/// VACUUM, and what the query log keeps of each statement. COPY and UNLOAD are RedshiftStandInRewriterLoadTests'.
@Suite("Redshift stand-in rewriter: statements, transactions and commands")
struct RedshiftStandInRewriterCommandTests {
    typealias Check = RedshiftStandInRewriterCheck
    typealias Rules = RedshiftStandInRules
    typealias Span = RedshiftStandInSpan

    @Test("Every rule has an ID of its own, a summary and at least one AWS page; a refusal has a SQLSTATE and words, a gap neither; every ID finds its rule")
    func ruleTable() {
        let ids = Rules.table.map(\.id)
        #expect(Set(ids).count == ids.count)
        for rule in Rules.table {
            #expect(!rule.summary.isEmpty && !rule.sources.isEmpty, "\(rule.id)")
            for source in rule.sources {
                #expect((source.hasPrefix("dg/") || source.hasPrefix("mgmt/")) && source.hasSuffix(".html") && !source.contains(" "), "\(rule.id): \(source)")
            }
            if let code = rule.code {
                #expect(code.count == 5 && rule.message?.isEmpty == false, "\(rule.id)")
            }
            if rule.isGap {
                #expect(rule.code == nil && rule.message == nil, "\(rule.id)")
            }
            #expect(Rules.byID[rule.id] == rule)
        }
        #expect(Rules.gapSentence("USE") == "The local Redshift stand-in doesn't support USE.")
    }

    @Test("The parameters the rewriter knows are the ones the setup's pg_standin.parameters() lists, kept natively by PostgreSQL or not alike")
    func parametersMatchTheSetup() throws {
        let sql = RedshiftStandInSetupSQL.functions.sql
        let start = try #require(sql.range(of: "FUNCTION pg_standin.parameters()"))
        let end = try #require(sql.range(of: "$f$;", range: start.upperBound..<sql.endIndex))
        var listed: [String: Bool] = [:]
        for match in sql[start.upperBound..<end.lowerBound].matches(of: /\('([a-z_]+)', '[^']*', (true|false)\)/) {
            listed[String(match.1)] = match.2 == "true"
        }
        #expect(listed.count == Rules.parameters.count)
        #expect(Set(listed.keys) == Set(Rules.parameters.keys))
        for (name, native) in listed {
            #expect(Rules.parameters[name]?.isNative == native, "\(name)")
        }
    }

    @Test("A statement Redshift and PostgreSQL read alike goes as written, with one span over the whole text; several statements keep what's between them")
    func asWritten() throws {
        let one = try #require(Check.forward("SELECT 1"))
        #expect(one.sql == "SELECT 1" && one.spans == [Span(sqlOffset: 0, textOffset: 0, length: 8)] && !one.readsQueryLog)
        let statement = try #require(one.statements.first)
        #expect(one.statements.count == 1 && statement.sql == "SELECT 1" && statement.logText == "SELECT 1" && statement.refusal == nil)
        #expect(statement.queryType == "SELECT" && statement.isLeaderNodeOnly && statement.commandTag == nil && !statement.isHidden)

        let text = "SELECT a FROM t; -- and then\n  UPDATE t SET a = 2 ;"
        let several = try #require(Check.forward(text))
        #expect(several.sql == text)
        #expect(several.spans == [Span(sqlOffset: 0, textOffset: 0, length: text.unicodeScalars.count)])
        #expect(several.statements.map(\.sql) == ["SELECT a FROM t", "UPDATE t SET a = 2"])
        #expect(several.statements.map(\.queryType) == ["SELECT", "UPDATE"])
        #expect(several.statements.map(\.isLeaderNodeOnly) == [false, false])

        let empty = try #require(Check.forward(" ; "))
        #expect(empty.sql == " ; " && empty.statements.isEmpty)
    }

    @Test("Rewritten statements keep spans for what they copy, counted in characters, with the stand-in's own text between them")
    func spans() throws {
        let nvl = try #require(Check.forward("SELECT NVL(a, 0) FROM t"))
        #expect(nvl.sql == "SELECT coalesce(a, 0) FROM t")
        #expect(nvl.spans == [Span(sqlOffset: 0, textOffset: 0, length: 7), Span(sqlOffset: 15, textOffset: 10, length: 13)])

        let accented = try #require(Check.forward("SELECT 'é', NVL(a, 0) FROM t"))
        #expect(accented.sql == "SELECT 'é', coalesce(a, 0) FROM t")
        #expect(accented.spans == [Span(sqlOffset: 0, textOffset: 0, length: 12), Span(sqlOffset: 20, textOffset: 15, length: 13)])

        let committed = try #require(Check.forward("INSERT INTO t VALUES (1); TRUNCATE t"))
        #expect(committed.sql == "INSERT INTO t VALUES (1); COMMIT; " + Self.truncate("\"t\""))
        #expect(committed.spans == [Span(sqlOffset: 0, textOffset: 0, length: 26)])

        let refused = try #require(Check.forward("SELECT 1; CREATE INDEX i ON t (a); SELECT 2"))
        let refusal = try #require(refused.statements[1].refusal)
        #expect(refused.statements.map(\.sql) == ["SELECT 1", refusal.backendSQL, "SELECT 2"])
        #expect(refused.sql == "SELECT 1; \(refusal.backendSQL); SELECT 2")
        #expect(refusal.code == "0A000" && refusal.message == "CREATE INDEX is not supported")
        #expect(refusal.backendSQL.hasSuffix(" pg_standin.refuse($s$0A000$s$, $s$CREATE INDEX is not supported$s$, NULL, NULL, NULL)"))
    }

    /// TRUNCATE of `table`, as the backend names it, through the stand-in's function.
    static func truncate(_ table: String) -> String {
        "DO $d$BEGIN PERFORM pg_standin.truncate($s$\(table)$s$); END$d$"
    }

    @Test("TRUNCATE commits the transaction it runs in: the stand-in commits first inside a block or after other statements of the text, unseen, and again before the statements after it; not in a failed block; in the extended protocol the front runs the commit")
    func truncateCommits() throws {
        let truncateT = Self.truncate("\"t\"")
        let alone = try #require(Check.forward("TRUNCATE t"))
        #expect(alone.sql == truncateT && alone.statements.count == 1)
        #expect(alone.statements[0].rules == ["command.truncate", "table.truncate", "transaction.truncate-commits"] && alone.statements[0].queryType == "UTILITY")
        #expect(alone.statements[0].commandTag == "TRUNCATE TABLE" && alone.statements[0].dropsErrorContext)

        let block = try #require(Check.forward("TRUNCATE TABLE t", Check.session(status: "T")))
        #expect(block.sql == "COMMIT; " + truncateT)
        #expect(block.statements.map(\.isHidden) == [true, false] && block.statements.map(\.sql) == ["COMMIT", truncateT])
        #expect(block.statements[0].isLeaderNodeOnly && block.statements[0].queryType == "UTILITY")

        #expect(Check.sql("TRUNCATE t", Check.session(status: "E")) == "TRUNCATE t")

        let parsed = try #require(Check.forward("TRUNCATE t", Check.session(status: "T", isExtendedQuery: true)))
        #expect(parsed.sql == truncateT && parsed.statements.map(\.isHidden) == [true, false] && parsed.statements[0].sql == "COMMIT")

        #expect(Check.sql("INSERT INTO t VALUES (1); TRUNCATE t; SELECT a FROM t") == "INSERT INTO t VALUES (1); COMMIT; \(truncateT); COMMIT; SELECT a FROM t")
        #expect(Check.sql("BEGIN; TRUNCATE t") == "BEGIN; COMMIT; " + truncateT)
        #expect(Check.sql("BEGIN; TRUNCATE t; TRUNCATE u") == "BEGIN; COMMIT; \(truncateT); COMMIT; " + Self.truncate("\"u\""))
        #expect(Check.sql("TRUNCATE t; INSERT INTO t VALUES (1)") == "\(truncateT); COMMIT; INSERT INTO t VALUES (1)")
        // The table as the backend names it: folded, # as the session's temporary schema; another database's is refused.
        #expect(Check.sql("TRUNCATE s.\"T\"") == Self.truncate("\"s\".\"t\""))
        #expect(Check.sql("TRUNCATE #stage") == Self.truncate("pg_temp.\"stage\""))
        #expect(Check.sql("TRUNCATE dev.public.t") == Self.truncate("\"public\".\"t\""))
        #expect(Check.refusal("TRUNCATE other.public.t")?.message == "cross-database references are not implemented: \"other.public.t\"")
        #expect(Check.sql("TRUNCATE \"we$d$ird\"") == "DO $d1$BEGIN PERFORM pg_standin.truncate($s$\"we$d$ird\"$s$); END$d1$")
        // A refused TRUNCATE commits nothing.
        #expect(Check.statements("TRUNCATE stl_query", Check.session(.serverless, status: "T")).first?.refusal?.code == "42P01")
        #expect(Check.forward("TRUNCATE stl_query", Check.session(.serverless, status: "T"))?.statements.contains(where: \.isHidden) == false)

        let only = try #require(Check.textRefusal("TRUNCATE ONLY t"))
        #expect(only.code == "42601" && only.message == "syntax error at or near \"ONLY\"" && only.position == 10 && only.rule == "command.syntax")
        let two = try #require(Check.textRefusal("TRUNCATE t, u"))
        #expect(two.message == "syntax error at or near \",\"" && two.position == 11)
    }

    @Test("VACUUM, CREATE and DROP DATABASE, CREATE and DROP LIBRARY, CREATE EXTERNAL TABLE and ALTER TABLE APPEND are refused inside a transaction block, where a text of several statements counts as one; the ones the stand-in can't play are refused in its words outside one")
    func runAlone() throws {
        let vacuum = try #require(Check.refusal("VACUUM", Check.session(status: "T")))
        #expect(vacuum.code == "25001" && vacuum.message == "VACUUM cannot run inside a transaction block" && vacuum.position == 1)
        #expect(vacuum.rule == "transaction.run-alone" && !vacuum.isGap && vacuum.logText == "VACUUM")

        let several = try #require(Check.forward("SELECT 1; VACUUM t"))
        #expect(several.statements[0].sql == "SELECT 1" && several.statements[0].refusal == nil)
        #expect(several.statements[1].refusal?.code == "25001" && several.statements[1].refusal?.position == 11)

        #expect(Check.refusal("CREATE DATABASE d", Check.session(status: "T"))?.message == "CREATE DATABASE cannot run inside a transaction block")
        #expect(Check.refusal("DROP DATABASE d; SELECT 1")?.message == "DROP DATABASE cannot run inside a transaction block")
        #expect(Check.refusal("CREATE EXTERNAL TABLE s.t (a int) STORED AS PARQUET LOCATION 's3://bucket/t/'", Check.session(status: "T"))?.message
            == "CREATE EXTERNAL TABLE cannot run inside a transaction block")
        #expect(Check.refusal("ALTER TABLE t APPEND FROM u", Check.session(status: "T"))?.message == "ALTER TABLE APPEND cannot run inside a transaction block")
        #expect(Check.refusal("DROP LIBRARY l", Check.session(status: "T"))?.message == "DROP LIBRARY cannot run inside a transaction block")

        let append = try #require(Check.refusal("ALTER TABLE t APPEND FROM u"))
        #expect(append.code == "0A000" && append.message == "The local Redshift stand-in doesn't support ALTER TABLE APPEND." && append.isGap)
        #expect(append.rule == "command.gap" && append.position == 1)
        #expect(Check.refusal("CREATE LIBRARY l LANGUAGE plpythonu FROM 's3://bucket/l.zip'")?.message
            == "The local Redshift stand-in doesn't support CREATE LIBRARY.")
        #expect(Check.refusal("USE dev")?.message == "The local Redshift stand-in doesn't support USE.")
    }

    @Test("PostgreSQL's own commands: the kinds PostgreSQL 8.0 had are refused as not supported when they run; later syntax and unknown commands refuse the whole text; Redshift's own kinds pass")
    func postgresOnly() throws {
        let index = try #require(Check.refusal("CREATE INDEX i ON t (a)"))
        #expect(index.code == "0A000" && index.message == "CREATE INDEX is not supported" && index.position == 1 && index.rule == "command.postgresql-only")
        let notSupported = [
            ("CREATE UNIQUE INDEX i ON t (a)", "CREATE INDEX"), ("drop sequence s", "DROP SEQUENCE"), ("CREATE TRIGGER g AFTER INSERT ON t FOR EACH ROW EXECUTE PROCEDURE f()", "CREATE TRIGGER"),
            ("CREATE TYPE k AS (a int)", "CREATE TYPE"), ("LISTEN c", "LISTEN"), ("NOTIFY c", "NOTIFY"), ("SAVEPOINT a", "SAVEPOINT"),
            ("ROLLBACK TO SAVEPOINT a", "ROLLBACK TO SAVEPOINT"), ("EXPLAIN ANALYZE SELECT 1", "EXPLAIN ANALYZE"),
            ("SET TRANSACTION READ ONLY", "SET TRANSACTION"), ("CLUSTER t", "CLUSTER"), ("CHECKPOINT", "CHECKPOINT"),
        ]
        for (text, command) in notSupported {
            #expect(Check.refusal(text)?.message == "\(command) is not supported", "\(text)")
        }

        let extensionRefusal = try #require(Check.textRefusal("SELECT 1; CREATE EXTENSION e"))
        #expect(extensionRefusal.code == "42601" && extensionRefusal.message == "syntax error at or near \"EXTENSION\"" && extensionRefusal.position == 18)
        let syntax = [
            ("EXPLAIN (COSTS OFF) SELECT 1", "("), ("REFRESH MATERIALIZED VIEW CONCURRENTLY v", "CONCURRENTLY"), ("COMMIT PREPARED 'x'", "PREPARED"),
            ("PREPARE TRANSACTION 'x'", "'x'"), ("ALTER VIEW v RENAME TO w", "VIEW"), ("CREATE EXTERNAL THING x", "THING"), ("FOOBAR", "FOOBAR"),
            ("START t", "t"),
        ]
        for (text, token) in syntax {
            let refusal = Check.textRefusal(text)
            #expect(refusal?.message == "syntax error at or near \"\(token)\"" && refusal?.position == Check.position(of: token, in: text), "\(text)")
        }
        // Redshift renames a view, or gives it a new owner, with ALTER TABLE.
        #expect(Check.textRefusal("ALTER VIEW v OWNER TO bob")?.rule == "command.syntax")
        for text in [
            "ALTER TABLE v RENAME TO w", "ALTER TABLE v OWNER TO bob",
            "CREATE MATERIALIZED VIEW v AS SELECT a FROM t", "DROP MATERIALIZED VIEW v", "ALTER DEFAULT PRIVILEGES GRANT SELECT ON TABLES TO GROUP g",
            "CREATE OR REPLACE PROCEDURE p() AS $$ BEGIN NULL; END $$ LANGUAGE plpgsql", "CREATE EXTERNAL SCHEMA s FROM DATA CATALOG DATABASE 'd'",
            "BEGIN TRANSACTION ISOLATION LEVEL SERIALIZABLE", "START TRANSACTION", "END", "ABORT",
        ] {
            #expect(Check.statements(text).first?.refusal == nil, "\(text)")
        }
    }

    @Test("The query log keeps a statement with its passwords and keys masked, typed as SYS_QUERY_HISTORY types it; statements only the leader node runs say so")
    func logged() throws {
        var admin = Check.session()
        admin.isSuperuser = true
        let created = try #require(Check.statements("CREATE USER bob PASSWORD 'Secret-Pass-1' CREATEDB", admin).first)
        #expect(created.logText == "CREATE USER bob PASSWORD '***' CREATEDB" && created.rules.contains("command.log-mask"))
        #expect(Check.statements("ALTER USER bob WITH PASSWORD 'md5abc'").first?.logText == "ALTER USER bob WITH PASSWORD '***'")
        #expect(Check.statements("ALTER USER bob PASSWORD DISABLE").first?.logText == "ALTER USER bob PASSWORD DISABLE")

        let types = [
            ("SELECT 1", "SELECT"), ("WITH a AS (SELECT 1) SELECT * FROM a", "SELECT"), ("(SELECT 1)", "SELECT"), ("SELECT a INTO t2 FROM t", "CTAS"),
            ("CREATE TEMP TABLE t2 AS SELECT a FROM t", "CTAS"), ("CREATE TABLE t2 (a int)", "DDL"), ("CREATE VIEW v AS SELECT 1", "DDL"),
            ("ALTER TABLE t ADD COLUMN b int", "DDL"), ("DROP SCHEMA s", "DDL"), ("INSERT INTO t VALUES (1)", "INSERT"), ("UPDATE t SET a = 1", "UPDATE"),
            ("DELETE FROM t", "DELETE"), ("TRUNCATE t", "UTILITY"), ("GRANT SELECT ON t TO bob", "UTILITY"), ("REVOKE SELECT ON t FROM bob", "UTILITY"),
            ("COMMENT ON TABLE t IS 'x'", "UTILITY"), ("CREATE USER bob PASSWORD DISABLE", "UTILITY"), ("ALTER USER bob CONNECTION LIMIT 2", "UTILITY"),
            ("DROP DATABASE d", "UTILITY"), ("EXPLAIN SELECT * FROM t", "UTILITY"), ("SET query_group TO 'q'", "UTILITY"), ("SHOW search_path", "UTILITY"),
            ("VACUUM", "UTILITY"), ("CALL p()", "UTILITY"), ("COMMIT", "UTILITY"),
        ]
        for (text, type) in types {
            #expect(Check.statements(text).last?.queryType == type, "\(text)")
        }

        let leader = [
            ("SELECT 1", true), ("SELECT * FROM pg_catalog.pg_class", true), ("SELECT * FROM pg_namespace", true),
            ("SELECT * FROM information_schema.tables", true), ("WITH c AS (SELECT 1 AS a) SELECT a FROM c", true), ("EXPLAIN SELECT * FROM t", true),
            ("SET query_group TO 'q'", true), ("SHOW search_path", true), ("BEGIN", true), ("SELECT * FROM t", false),
            ("SELECT * FROM svv_table_info", false), ("SELECT * FROM sys_query_history", false), ("INSERT INTO t VALUES (1)", false),
            ("SELECT 1 WHERE EXISTS (SELECT 1 FROM t)", false),
        ]
        for (text, isLeaderNodeOnly) in leader {
            #expect(Check.statements(text).last?.isLeaderNodeOnly == isLeaderNodeOnly, "\(text)")
        }
        #expect(Check.forward("SELECT * FROM sys_query_history")?.readsQueryLog == true)
        #expect(Check.forward("SELECT * FROM stv_recents")?.readsQueryLog == true)
        #expect(Check.forward("SELECT * FROM svv_table_info")?.readsQueryLog == false)
    }

    @Test("On a Serverless workgroup the views that only store data from provisioned clusters don't exist: every STL, STV, SVCS and SVL view and the SVV views AWS marks provisioned-only, named without a schema or in pg_catalog; the cluster has them all")
    func provisionedOnlyViews() throws {
        let serverless = Check.session(.serverless)
        let stl = try #require(Check.refusal("SELECT * FROM stl_query", serverless))
        #expect(stl.code == "42P01" && stl.message == "relation \"stl_query\" does not exist" && stl.position == 15)
        #expect(!stl.isGap && stl.rule == "system.provisioned-only")
        #expect(Check.refusal("SELECT * FROM pg_catalog.SVV_VACUUM_PROGRESS", serverless)?.message == "relation \"pg_catalog.svv_vacuum_progress\" does not exist")
        let joined = try #require(Check.refusal("SELECT s.* FROM sys_query_history q JOIN stv_sessions s ON s.process = q.session_id", serverless))
        #expect(joined.message == "relation \"stv_sessions\" does not exist" && joined.position == 42)
        for view in ["stl_load_errors", "stv_inflight", "svcs_query_summary", "svl_qlog", "svv_diskusage", "svv_query_inflight", "svv_query_state",
                     "svv_schema_quota_state", "svv_vacuum_summary"] {
            #expect(Check.refusal("SELECT 1 WHERE EXISTS (SELECT 1 FROM \(view))", serverless)?.code == "42P01", "\(view)")
        }
        for text in ["SELECT * FROM sys_load_error_detail", "SELECT * FROM sys_query_history", "SELECT * FROM sys_vacuum_history", "SELECT * FROM svv_table_info",
                     "SELECT * FROM svv_redshift_schema_quota", "SELECT * FROM public.stl_mine", "SELECT * FROM pg_catalog.pg_class"] {
            #expect(Check.statements(text, serverless).first?.refusal == nil, "\(text)")
        }
        #expect(Check.statements("SELECT * FROM stl_query").first?.refusal == nil)
        #expect(Check.statements("SELECT * FROM svv_vacuum_progress").first?.refusal == nil)
    }
}
