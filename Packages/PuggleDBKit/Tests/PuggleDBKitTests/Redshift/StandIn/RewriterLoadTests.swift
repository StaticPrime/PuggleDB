import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The stand-in's SQL rewriter over COPY and UNLOAD: one from or to Amazon S3, alone in its text, becomes the `.load`
/// the front hands its loader, with the table, the column list, the authorization and the options read as the loader
/// reads them; COPY from the client, a file on the server, Amazon EMR or Amazon DynamoDB is refused, and so is a COPY
/// or UNLOAD that shares its text with other statements.
@Suite("Redshift stand-in rewriter: COPY and UNLOAD")
struct RedshiftStandInRewriterLoadTests {
    typealias Check = RedshiftStandInRewriterCheck
    typealias Option = RedshiftStandInLoadOption

    /// The load of a text's one statement, after checking what else the front gets with it: no refusal, the query
    /// log's type and text, the load's rule, and the stand-in's sentence for the server should a front send it.
    static func load(_ text: String, _ session: RedshiftStandInSQLSession = Check.session(),
                     sourceLocation: SourceLocation = #_sourceLocation) -> RedshiftStandInLoadStatement? {
        let statements = Check.statements(text, session, sourceLocation: sourceLocation)
        guard statements.count == 1, let statement = statements.first, statement.effects.count == 1,
              case .load(let load) = statement.effects[0] else {
            Issue.record("\(text) isn't one load: \(statements)", sourceLocation: sourceLocation)
            return nil
        }
        #expect(statement.refusal == nil && statement.queryType == load.kind.rawValue, sourceLocation: sourceLocation)
        #expect(statement.rules.contains(load.kind.rule.id) && statement.dropsErrorContext, sourceLocation: sourceLocation)
        #expect(statement.sql.hasPrefix("SELECT pg_standin.refuse(") && statement.sql.contains("\(load.kind.rawValue) outside its loader"),
                sourceLocation: sourceLocation)
        #expect(load.logText == statement.logText, sourceLocation: sourceLocation)
        return load
    }

    /// The options of a COPY from Amazon S3 with `IAM_ROLE default` and then `options`.
    static func copyOptions(_ options: String, sourceLocation: SourceLocation = #_sourceLocation) -> [Option]? {
        load("COPY t FROM 's3://bucket/k' IAM_ROLE default " + options, sourceLocation: sourceLocation)?.options
    }

    /// The options of an UNLOAD to Amazon S3 with `IAM_ROLE default` and then `options`.
    static func unloadOptions(_ options: String, sourceLocation: SourceLocation = #_sourceLocation) -> [Option]? {
        load("UNLOAD ('SELECT 1') TO 's3://bucket/k_' IAM_ROLE default " + options, sourceLocation: sourceLocation)?.options
    }

    @Test("The load rules are in the table, with the IDs the COPY and UNLOAD rules had before they moved to the load area")
    func rules() {
        let ids = RedshiftStandInRules.loadRules.map(\.id)
        #expect(ids == ["load.copy", "load.unload", "command.copy-source", "command.copy-gap", "command.unload-gap"])
        for rule in RedshiftStandInRules.loadRules {
            #expect(RedshiftStandInRules.byID[rule.id] == rule && !RedshiftStandInRules.commandRules.contains(rule), "\(rule.id)")
        }
        #expect(RedshiftStandInLoadStatement.Kind.copy.rule == RedshiftStandInRules.copy)
        #expect(RedshiftStandInLoadStatement.Kind.unload.rule == RedshiftStandInRules.unload)
    }

    @Test("COPY from Amazon S3 as PuggleDB's sheet writes it, one clause to a line, becomes the load: the table and columns, the role, and every option named as the loader reads it")
    func copyAsTheSheetWritesIt() throws {
        let text = """
            COPY public.orders (id, note)
            FROM 's3://puggledb-live-checks/orders/'
            IAM_ROLE 'arn:aws:iam::123456789012:role/puggledb-copy'
            FORMAT AS CSV QUOTE AS ''''
            DELIMITER ';'
            GZIP
            MANIFEST
            REGION 'us-east-1'
            IGNOREHEADER 1
            DATEFORMAT 'auto'
            TIMEFORMAT 'auto'
            NULL AS '\\\\N'
            EMPTYASNULL
            BLANKSASNULL
            ACCEPTINVCHARS AS '?'
            TRUNCATECOLUMNS
            MAXERROR 10
            EXPLICIT_IDS
            FILLRECORD
            IGNOREBLANKLINES
            TRIMBLANKS
            REMOVEQUOTES
            ESCAPE
            ROUNDEC
            ACCEPTANYDATE
            ENCODING UTF16
            COMPUPDATE OFF
            STATUPDATE ON
            SERIALIZETOJSON
            NOLOAD
            """
        let load = try #require(Self.load(text))
        #expect(load.kind == .copy && load.database == nil && load.schema == "public" && load.table == "orders" && load.columns == ["id", "note"])
        #expect(load.query == nil && load.location == "s3://puggledb-live-checks/orders/")
        #expect(load.authorization == [Option("IAM_ROLE", "arn:aws:iam::123456789012:role/puggledb-copy")])
        #expect(load.options == [
            Option("CSV"), Option("QUOTE", "'"), Option("DELIMITER", ";"), Option("GZIP"), Option("MANIFEST"), Option("REGION", "us-east-1"),
            Option("IGNOREHEADER", "1"), Option("DATEFORMAT", "auto"), Option("TIMEFORMAT", "auto"), Option("NULL AS", "\\N"), Option("EMPTYASNULL"),
            Option("BLANKSASNULL"), Option("ACCEPTINVCHARS", "?"), Option("TRUNCATECOLUMNS"), Option("MAXERROR", "10"), Option("EXPLICIT_IDS"),
            Option("FILLRECORD"), Option("IGNOREBLANKLINES"), Option("TRIMBLANKS"), Option("REMOVEQUOTES"), Option("ESCAPE"), Option("ROUNDEC"),
            Option("ACCEPTANYDATE"), Option("ENCODING", "UTF16"), Option("COMPUPDATE", "OFF"), Option("STATUPDATE", "ON"), Option("SERIALIZETOJSON"),
            Option("NOLOAD"),
        ])
        #expect(load.logText == text)
    }

    @Test("Every format line the sheet writes, FORMAT and AS left out of the name and the format's argument its value; flags and optional arguments as the reference spells them")
    func copyFormats() {
        #expect(Self.copyOptions("FORMAT AS CSV") == [Option("CSV")])
        #expect(Self.copyOptions("CSV QUOTE '|' DELIMITER '\\t'") == [Option("CSV"), Option("QUOTE", "|"), Option("DELIMITER", "\t")])
        #expect(Self.copyOptions("DELIMITER '|'") == [Option("DELIMITER", "|")])
        #expect(Self.copyOptions("FORMAT AS DELIMITER AS '|~|'") == [Option("DELIMITER", "|~|")])
        #expect(Self.copyOptions("FIXEDWIDTH 'id:8,name:20'") == [Option("FIXEDWIDTH", "id:8,name:20")])
        #expect(Self.copyOptions("FORMAT AS JSON 'auto'") == [Option("JSON", "auto")])
        #expect(Self.copyOptions("FORMAT JSON 'auto ignorecase'") == [Option("JSON", "auto ignorecase")])
        #expect(Self.copyOptions("JSON AS 's3://bucket/paths.json'") == [Option("JSON", "s3://bucket/paths.json")])
        #expect(Self.copyOptions("FORMAT AS JSON") == [Option("JSON")])
        #expect(Self.copyOptions("FORMAT AS AVRO 'auto'") == [Option("AVRO", "auto")])
        #expect(Self.copyOptions("FORMAT AS PARQUET") == [Option("PARQUET")])
        #expect(Self.copyOptions("AS ORC") == [Option("ORC")])
        #expect(Self.copyOptions("SHAPEFILE SIMPLIFY AUTO 1.1E-05") == [Option("SHAPEFILE", "SIMPLIFY AUTO 1.1E-05")])
        #expect(Self.copyOptions("SHAPEFILE") == [Option("SHAPEFILE")])
        #expect(Self.copyOptions("BZIP2 LZOP ZSTD ENCRYPTED SSH") == [Option("BZIP2"), Option("LZOP"), Option("ZSTD"), Option("ENCRYPTED"), Option("SSH")])
        #expect(Self.copyOptions("ACCEPTINVCHARS IGNOREALLERRORS COMPUPDATE STATUPDATE") == [
            Option("ACCEPTINVCHARS"), Option("IGNOREALLERRORS"), Option("COMPUPDATE"), Option("STATUPDATE"),
        ])
        #expect(Self.copyOptions("compupdate preset maxerror as 5 ignoreheader as 2 comprows 1000000 readratio 50") == [
            Option("COMPUPDATE", "PRESET"), Option("MAXERROR", "5"), Option("IGNOREHEADER", "2"), Option("COMPROWS", "1000000"), Option("READRATIO", "50"),
        ])
        #expect(Self.copyOptions("REGION AS 'eu-west-1' ENCODING AS iso88591 DATEFORMAT AS 'MM-DD-YYYY' TIMEFORMAT AS 'epochsecs'") == [
            Option("REGION", "eu-west-1"), Option("ENCODING", "ISO88591"), Option("DATEFORMAT", "MM-DD-YYYY"), Option("TIMEFORMAT", "epochsecs"),
        ])
        #expect(Self.copyOptions("MASTER_SYMMETRIC_KEY 'k' ENCRYPTED")?.first == Option("MASTER_SYMMETRIC_KEY", "k"))
        // The loader refuses what the options mean; the rewriter only reads them.
        #expect(Self.copyOptions("CSV CSV")?.count == 2)
    }

    @Test("COPY's table: database, schema and table folded as the session folds names, a # name a temporary table, quoted names kept in case with enable_case_sensitive_identifier on")
    func copyTables() throws {
        let three = try #require(Self.load("COPY dev.Sales.\"Orders\" FROM 's3://b/k' IAM_ROLE default"))
        #expect(three.database == "dev" && three.schema == "sales" && three.table == "orders" && three.columns == nil)
        let temporary = try #require(Self.load("COPY #Staging (A) FROM 's3://b/k' IAM_ROLE default"))
        #expect(temporary.schema == "pg_temp" && temporary.table == "staging" && temporary.columns == ["a"])
        #expect(Check.statements("COPY #staging FROM 's3://b/k' IAM_ROLE default").first?.rules.contains("syntax.temp-names") == true)
        let quoted = try #require(Self.load("COPY \"Orders\" (\"Id\", note) FROM 's3://b/k' IAM_ROLE default", Check.session(caseSensitive: true)))
        #expect(quoted.schema == nil && quoted.table == "Orders" && quoted.columns == ["Id", "note"])
        let folded = try #require(Self.load("COPY \"Orders\" (\"Id\") FROM 's3://b/k' IAM_ROLE default"))
        #expect(folded.table == "orders" && folded.columns == ["id"])
    }

    @Test("COPY's authorization in the order written: IAM_ROLE default or a chain of roles, the access keys, and [WITH] CREDENTIALS [AS]; the log keeps the secrets masked")
    func copyAuthorization() throws {
        let chain = try #require(Self.load("COPY t FROM 's3://b/k' IAM_ROLE 'arn:aws:iam::123456789012:role/a,arn:aws:iam::210987654321:role/b' CSV"))
        #expect(chain.authorization == [Option("IAM_ROLE", "arn:aws:iam::123456789012:role/a,arn:aws:iam::210987654321:role/b")])
        #expect(chain.options == [Option("CSV")])
        // Options may come before the authorization.
        #expect(Self.load("COPY t FROM 's3://b/k' CSV IAM_ROLE DEFAULT")?.authorization == [Option("IAM_ROLE", "default")])

        let keys = try #require(Self.load("COPY t FROM 's3://b/k' ACCESS_KEY_ID 'AKIAEXAMPLE' SECRET_ACCESS_KEY 'abc' SESSION_TOKEN 'tok' GZIP"))
        #expect(keys.authorization == [Option("ACCESS_KEY_ID", "AKIAEXAMPLE"), Option("SECRET_ACCESS_KEY", "abc"), Option("SESSION_TOKEN", "tok")])
        #expect(keys.options == [Option("GZIP")])
        #expect(keys.logText == "COPY t FROM 's3://b/k' ACCESS_KEY_ID 'AKIAEXAMPLE' SECRET_ACCESS_KEY '***' SESSION_TOKEN '***' GZIP")

        let credentials = try #require(Self.load("COPY t FROM 's3://bucket/k' CREDENTIALS 'aws_access_key_id=AKIA;aws_secret_access_key=abc'"))
        #expect(credentials.authorization == [Option("CREDENTIALS", "aws_access_key_id=AKIA;aws_secret_access_key=abc")])
        #expect(credentials.logText == "COPY t FROM 's3://bucket/k' CREDENTIALS '***'")
        let statement = try #require(Check.statements("COPY t FROM 's3://bucket/k' CREDENTIALS 'aws_access_key_id=AKIA;aws_secret_access_key=abc'").first)
        #expect(statement.logText == "COPY t FROM 's3://bucket/k' CREDENTIALS '***'" && statement.rules.contains("command.log-mask"))
        #expect(Self.load("COPY t FROM 's3://b/k' WITH CREDENTIALS AS 'aws_iam_role=arn:aws:iam::123456789012:role/a'")?.authorization
            == [Option("CREDENTIALS", "aws_iam_role=arn:aws:iam::123456789012:role/a")])
        // No authorization is the loader's to refuse.
        #expect(Self.load("COPY t FROM 's3://b/k' CSV")?.authorization == [])
    }

    @Test("UNLOAD to Amazon S3 as PuggleDB's sheet writes it becomes the load: its query with the quotes undone, the location, the role and every option")
    func unloadAsTheSheetWritesIt() throws {
        let text = """
            UNLOAD ('SELECT * FROM public.orders WHERE status = ''open''')
            TO 's3://puggledb-live-checks/orders_'
            IAM_ROLE default
            FORMAT AS CSV
            PARTITION BY (status) INCLUDE
            MANIFEST VERBOSE
            HEADER
            DELIMITER AS ';'
            ADDQUOTES
            NULL AS 'NULL'
            ESCAPE
            ENCRYPTED AUTO
            GZIP
            ALLOWOVERWRITE
            PARALLEL OFF
            MAXFILESIZE 100 MB
            REGION 'us-east-1'
            EXTENSION 'csv'
            """
        let load = try #require(Self.load(text))
        #expect(load.kind == .unload && load.table == nil && load.columns == nil)
        #expect(load.query == "SELECT * FROM public.orders WHERE status = 'open'" && load.location == "s3://puggledb-live-checks/orders_")
        #expect(load.authorization == [Option("IAM_ROLE", "default")])
        #expect(load.options == [
            Option("CSV"), Option("PARTITION BY", "status INCLUDE"), Option("MANIFEST", "VERBOSE"), Option("HEADER"), Option("DELIMITER", ";"),
            Option("ADDQUOTES"), Option("NULL AS", "NULL"), Option("ESCAPE"), Option("ENCRYPTED", "AUTO"), Option("GZIP"), Option("ALLOWOVERWRITE"),
            Option("PARALLEL", "OFF"), Option("MAXFILESIZE", "100 MB"), Option("REGION", "us-east-1"), Option("EXTENSION", "csv"),
        ])
        #expect(load.logText == text)
    }

    @Test("UNLOAD's other forms: PARQUET and JSON, MANIFEST and ENCRYPTED alone, KMS_KEY_ID, CLEANPATH, NULL without AS, sizes in GB or without a unit, PARTITION BY without INCLUDE")
    func unloadForms() {
        #expect(Self.unloadOptions("FORMAT PARQUET") == [Option("PARQUET")])
        #expect(Self.unloadOptions("FORMAT AS JSON") == [Option("JSON")])
        #expect(Self.unloadOptions("MANIFEST KMS_KEY_ID 'key' ENCRYPTED CLEANPATH BZIP2 ZSTD") == [
            Option("MANIFEST"), Option("KMS_KEY_ID", "key"), Option("ENCRYPTED"), Option("CLEANPATH"), Option("BZIP2"), Option("ZSTD"),
        ])
        #expect(Self.unloadOptions("NULL '' FIXEDWIDTH AS 'a:1' PARALLEL") == [Option("NULL AS", ""), Option("FIXEDWIDTH", "a:1"), Option("PARALLEL")])
        #expect(Self.unloadOptions("MAXFILESIZE AS 6.2 GB ROWGROUPSIZE 64") == [Option("MAXFILESIZE", "6.2 GB"), Option("ROWGROUPSIZE", "64")])
        #expect(Self.unloadOptions("PARTITION BY (a, \"B\")") == [Option("PARTITION BY", "a, b")])
        #expect(Self.unloadOptions("MASTER_SYMMETRIC_KEY 'k' ENCRYPTED")?.first == Option("MASTER_SYMMETRIC_KEY", "k"))
        #expect(Self.load("UNLOAD ($$SELECT 'x'$$) TO 's3://b/k_' IAM_ROLE default")?.query == "SELECT 'x'")
    }

    @Test("A COPY or UNLOAD alone in a Parse's text, or inside a transaction block, failed or not, is a load too: the loader runs it in the session's transaction")
    func loadsAnywhere() {
        let text = "COPY t FROM 's3://b/k' IAM_ROLE default CSV"
        #expect(Self.load(text, Check.session(isExtendedQuery: true))?.table == "t")
        #expect(Self.load(text, Check.session(status: "T"))?.table == "t")
        #expect(Self.load(text, Check.session(status: "E"))?.table == "t")
        #expect(Self.load("UNLOAD ('SELECT 1') TO 's3://b/k_' IAM_ROLE default;", Check.session(status: "T"))?.query == "SELECT 1")
    }

    @Test("A COPY or UNLOAD that shares its text with other statements is refused in the stand-in's words when it runs, after the statements before it")
    func withOtherStatements() throws {
        let copy = try #require(Check.refusal("SELECT 1; COPY t FROM 's3://b/k' IAM_ROLE default CSV"))
        #expect(copy.code == "0A000" && copy.isGap && copy.rule == "command.copy-gap")
        #expect(copy.message == "The local Redshift stand-in doesn't support COPY with other statements in the same query.")
        #expect(copy.position == Check.position(of: "COPY", in: "SELECT 1; COPY t FROM 's3://b/k' IAM_ROLE default CSV"))
        let statements = Check.statements("SELECT 1; COPY t FROM 's3://b/k' IAM_ROLE default CSV")
        #expect(statements.count == 2 && statements[0].refusal == nil && statements[1].effects.isEmpty)

        let unload = try #require(Check.refusal("BEGIN; UNLOAD ('SELECT 1') TO 's3://b/k_' IAM_ROLE default; COMMIT"))
        #expect(unload.message == "The local Redshift stand-in doesn't support UNLOAD with other statements in the same query.")
        #expect(unload.isGap && unload.rule == "command.unload-gap")
        // A syntax error refuses the whole text first, as anywhere.
        #expect(Check.textRefusal("SELECT 1; COPY t FROM 's3://b/k' IAM_ROLE default BOGUS")?.message == "syntax error at or near \"BOGUS\"")
    }

    @Test("COPY from the client or a file on the server is refused in Redshift's words, and from Amazon EMR or Amazon DynamoDB in the stand-in's, whatever options follow")
    func otherSources() throws {
        let dynamo = try #require(Check.refusal("COPY t (a, b) FROM 'dynamodb://Orders' READRATIO 50"))
        #expect(dynamo.message == "The local Redshift stand-in doesn't support COPY from Amazon DynamoDB." && dynamo.isGap && dynamo.rule == "command.copy-gap")
        #expect(dynamo.position == 1)
        #expect(Check.refusal("COPY t FROM 'emr://j-1/part-*'")?.message == "The local Redshift stand-in doesn't support COPY from Amazon EMR.")

        let stdin = try #require(Check.refusal("COPY t FROM STDIN"))
        #expect(stdin.code == "XX000" && stdin.message == "LOAD source is not supported. (Hint: only S3 or DynamoDB or EMR based load is allowed)")
        #expect(!stdin.isGap && stdin.rule == "command.copy-source")
        #expect(Check.refusal("COPY t FROM STDIN WITH CSV")?.rule == "command.copy-source")
        #expect(Check.refusal("COPY t FROM '/tmp/t.csv'")?.code == "XX000")
        #expect(Check.refusal("COPY t (a,, b) FROM '/tmp/t.csv' NONSENSE")?.rule == "command.copy-source")
        #expect(Check.textRefusal("COPY t TO STDOUT")?.message == "syntax error at or near \"TO\"")
        #expect(Check.textRefusal("COPY t FROM 42")?.message == "syntax error at or near \"42\"")
    }

    @Test("A word that isn't one of the command's options, an argument of the wrong kind or missing, and a table name or column list that isn't one refuse the whole text as a syntax error at it")
    func syntaxErrors() {
        /// Checks that `text` is refused whole at `token`, which starts the last `fragment` in it, or at its end.
        func refused(_ text: String, at token: String?, fragment: String? = nil, sourceLocation: SourceLocation = #_sourceLocation) {
            guard let refusal = Check.textRefusal(text, sourceLocation: sourceLocation) else { return }
            #expect(refusal.code == "42601" && refusal.rule.hasPrefix("command.syntax"), "\(text)", sourceLocation: sourceLocation)
            guard let token else {
                #expect(refusal.message == "syntax error at end of input", "\(text)", sourceLocation: sourceLocation)
                #expect(refusal.position == text.unicodeScalars.count + 1, "\(text)", sourceLocation: sourceLocation)
                return
            }
            #expect(refusal.message == "syntax error at or near \"\(token)\"", "\(text)", sourceLocation: sourceLocation)
            let range = text.range(of: fragment ?? token, options: .backwards)
            let position = range.map { text.unicodeScalars.distance(from: text.unicodeScalars.startIndex, to: $0.lowerBound) + 1 }
            #expect(refusal.position == position, "\(text)", sourceLocation: sourceLocation)
        }
        let copy = "COPY t FROM 's3://b/k'"
        refused(copy + " IAM_ROLE default BOGUS", at: "BOGUS")
        refused(copy + " IAM_ROLE", at: nil)
        refused(copy + " IAM_ROLE 42", at: "42")
        refused(copy + " IAM_ROLE default IGNOREHEADER 'one'", at: "'one'")
        refused(copy + " IAM_ROLE default MAXERROR AS", at: nil)
        refused(copy + " IAM_ROLE default NULL '\\\\N'", at: "'\\\\N'")
        refused(copy + " IAM_ROLE default , CSV", at: ",")
        refused(copy + " IAM_ROLE default FORMAT AS HEADER", at: "HEADER")
        refused(copy + " IAM_ROLE default FORMAT AS", at: nil)
        refused(copy + " IAM_ROLE default JSON AS", at: nil)
        refused(copy + " IAM_ROLE default ENCODING 'UTF8'", at: "'UTF8'")
        refused(copy + " IAM_ROLE default WITH CSV", at: "WITH")
        refused(copy + " IAM_ROLE default HEADER", at: "HEADER")
        refused("COPY t () FROM 's3://b/k' IAM_ROLE default", at: ")", fragment: ") FROM")
        refused("COPY t (a b) FROM 's3://b/k' IAM_ROLE default", at: "b", fragment: "b)")
        refused("COPY t (a, 1) FROM 's3://b/k' IAM_ROLE default", at: "1", fragment: "1)")
        refused("COPY a.b.c.d FROM 's3://b/k' IAM_ROLE default", at: ".", fragment: ".d")
        let unload = "UNLOAD ('SELECT 1') TO 's3://b/k_'"
        refused(unload + " IAM_ROLE default FORMAT AS AVRO", at: "AVRO")
        refused(unload + " IAM_ROLE default AS CSV", at: "AS")
        refused(unload + " IAM_ROLE default PARTITION (a)", at: "(", fragment: "(a)")
        refused(unload + " IAM_ROLE default PARTITION BY ()", at: ")")
        refused(unload + " IAM_ROLE default MAXFILESIZE MB", at: "MB")
        refused(unload + " IAM_ROLE default IGNOREHEADER 1", at: "IGNOREHEADER")
        refused("UNLOAD ('SELECT 1')", at: nil)
        refused("UNLOAD ('SELECT 1') TO s3", at: "s3")
    }

    @Test("The front hands its loader exactly the texts the rewriter made a load of, by simple query and through the extended protocol, in a block or not: a COPY or UNLOAD alone, and never one among other statements, a refused one, or any other statement")
    func frontsLoads() throws {
        let alone = ["COPY t FROM 's3://b/k' IAM_ROLE default CSV", "UNLOAD ('SELECT 1') TO 's3://b/k_' IAM_ROLE default;"]
        for text in alone {
            for session in [Check.session(), Check.session(status: "T", isExtendedQuery: true)] {
                let forward = try #require(Check.forward(text, session))
                let (statement, load) = try #require(RedshiftStandInStatements.load(in: forward, database: "dev"), "\(text)")
                #expect(statement.effects == [.load(load)] && load.location.hasPrefix("s3://b/k"))
                // Text the stand-in's SQL sends to another database's connection never is.
                var elsewhere = forward
                elsewhere.database = "other"
                #expect(RedshiftStandInStatements.load(in: elsewhere, database: "dev") == nil)
            }
        }
        let others = ["SELECT 1; COPY t FROM 's3://b/k' IAM_ROLE default", "UNLOAD ('SELECT 1') TO 's3://b/k_' IAM_ROLE default; SELECT 1",
                      "COPY t FROM STDIN", "COPY t FROM 'dynamodb://Table' IAM_ROLE default", "SELECT 1", "TRUNCATE t"]
        for text in others {
            let forward = try #require(Check.forward(text))
            #expect(RedshiftStandInStatements.load(in: forward, database: "dev") == nil, "\(text)")
        }
    }
}
