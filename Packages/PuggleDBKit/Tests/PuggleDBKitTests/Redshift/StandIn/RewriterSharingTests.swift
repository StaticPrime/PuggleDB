import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The stand-in's sharing rules over whole texts: datashares and their grants, databases made from datashares, external
/// schemas and external tables, each run as one block of the stand-in's own functions in the client's statement's place,
/// or refused as Redshift refuses it.
@Suite("Redshift stand-in rewriter: datashares, external schemas and external tables")
struct RedshiftStandInRewriterSharingTests {
    typealias Check = RedshiftStandInRewriterCheck
    typealias Rules = RedshiftStandInRules

    /// The client's one statement as the stand-in sends it.
    static func statement(_ text: String, _ session: RedshiftStandInSQLSession = Check.session(),
                          sourceLocation: SourceLocation = #_sourceLocation) -> RedshiftStandInStatement? {
        let statements = Check.statements(text, session, sourceLocation: sourceLocation)
        #expect(statements.count == 1, "\(text): \(statements)", sourceLocation: sourceLocation)
        return statements.first
    }

    /// The SQL a statement's block runs: DO with `body` between BEGIN and END, quoted as the planner quotes it.
    static func block(_ body: String...) -> String {
        "DO " + RedshiftStandInSQLText.dollarQuoted("BEGIN " + body.joined(separator: " ") + " END")
    }

    /// `PERFORM pg_standin.function(arguments);`.
    static func call(_ function: String, _ arguments: String...) -> String {
        "PERFORM pg_standin.\(function)(" + arguments.joined(separator: ", ") + ");"
    }

    /// A text value as the planner writes it.
    static func value(_ text: String) -> String {
        RedshiftStandInSQLText.dollarQuoted(text)
    }

    /// The IDs of the rules behind a text's statements or its refusal.
    static func rules(_ text: String, _ session: RedshiftStandInSQLSession = Check.session()) -> [String] {
        switch Check.rewrite(text, session) {
        case .forward(let forward): forward.statements.flatMap(\.rules)
        case .refuse(let refusal): [refusal.rule]
        default: []
        }
    }

    /// Whether a sharing rule shaped the text.
    static func isSharing(_ text: String, _ session: RedshiftStandInSQLSession = Check.session()) -> Bool {
        rules(text, session).contains { $0.hasPrefix("sharing.") }
    }

    // MARK: The rules

    @Test("Every sharing rule is in the rule table with its pages; the functions its statements call are the setup's")
    func ruleTable() throws {
        let ids = Set(Rules.table.map(\.id))
        for rule in Rules.sharingRules {
            #expect(ids.contains(rule.id) && rule.id.hasPrefix("sharing."), "\(rule.id)")
            #expect(rule.sources.allSatisfy { $0.hasPrefix("dg/") }, "\(rule.id)")
        }
        let setup = RedshiftStandInSetupSQL.parts.map(\.sql).joined(separator: "\n")
        for function in ["create_datashare(", "alter_datashare(", "drop_datashare(", "grant_datashare(", "create_datashare_database(",
                         "register_external_schema(", "create_external_table(", "alter_external_table(", "drop_external_tables(",
                         "drop_external_databases(", "set_database_setting("] {
            #expect(setup.contains("FUNCTION pg_standin." + function), "\(function)")
        }
        // Every file format STORED AS names has Hive's classes, and SET FILE FORMAT takes only formats among them.
        #expect(Set(Rules.externalFileFormats.keys) == ["PARQUET", "TEXTFILE", "ORC", "RCFILE", "SEQUENCEFILE", "AVRO"])
        #expect(Rules.alterFileFormats.isSubset(of: Set(Rules.externalFileFormats.keys)) && !Rules.alterFileFormats.contains("ORC"))
    }

    // MARK: Datashares

    @Test("CREATE DATASHARE runs the stand-in's procedure tagged CREATE DATASHARE, inside a transaction block too; MANAGEDBY ADX is a gap")
    func createDatashare() throws {
        let made = try #require(Self.statement("CREATE DATASHARE salesshare"))
        #expect(made.sql == "DO $s1$BEGIN PERFORM pg_standin.create_datashare($s$salesshare$s$, false); END$s1$")
        #expect(made.commandTag == "CREATE DATASHARE" && made.rules == ["sharing.create-datashare"] && made.dropsErrorContext && made.refusal == nil)
        #expect(Self.statement("create datashare SalesShare set publicaccessible = true")?.sql
                == Self.block(Self.call("create_datashare", Self.value("salesshare"), "true")))
        #expect(Self.statement("CREATE DATASHARE salesshare PUBLICACCESSIBLE FALSE", Check.session(status: "T"))?.sql
                == Self.block(Self.call("create_datashare", Self.value("salesshare"), "false")))
        #expect(Self.statement(#"CREATE DATASHARE "SalesShare""#, Check.session(caseSensitive: true))?.sql
                == Self.block(Self.call("create_datashare", Self.value("SalesShare"), "false")))

        #expect(Check.textRefusal("CREATE DATASHARE salesshare SET PUBLICACCESSIBLE")?.message == "syntax error at end of input")
        #expect(Check.textRefusal("CREATE DATASHARE salesshare SET OWNER puggle")?.message == "syntax error at or near \"OWNER\"")
        let text = "CREATE DATASHARE salesshare SET PUBLICACCESSIBLE TRUE, MANAGEDBY ADX"
        let gap = try #require(Check.refusal(text))
        #expect(gap.isGap && gap.code == "0A000" && gap.rule == "sharing.datashare-gap")
        #expect(gap.message == "The local Redshift stand-in doesn't support datashares managed by AWS Data Exchange (MANAGEDBY ADX).")
        #expect(gap.position == Check.position(of: "MANAGEDBY", in: text))
    }

    @Test("ALTER DATASHARE adds and removes schemas, tables, functions and every table or function of a schema, and sets PUBLICACCESSIBLE and INCLUDENEW")
    func alterDatashare() throws {
        func change(_ json: String) -> String {
            Self.call("alter_datashare", Self.value("salesshare"), Self.value(json))
        }
        let schema = try #require(Self.statement("ALTER DATASHARE salesshare ADD SCHEMA public"))
        #expect(schema.sql == Self.block(change(#"{"action":"add","object_type":"schema","objects":["public"]}"#)))
        #expect(schema.commandTag == "ALTER DATASHARE" && schema.rules == ["sharing.alter-datashare"])
        #expect(Self.statement(#"ALTER DATASHARE salesshare ADD TABLE public.orders, "Sales".customers"#)?.sql
                == Self.block(change(#"{"action":"add","object_type":"table","objects":["\"public\".\"orders\"","\"sales\".\"customers\""]}"#)))
        #expect(Self.statement("ALTER DATASHARE salesshare ADD ALL TABLES IN SCHEMA public, sales")?.sql
                == Self.block(change(#"{"action":"add","object_type":"all tables","objects":["public","sales"]}"#)))
        #expect(Self.statement("ALTER DATASHARE salesshare REMOVE FUNCTION public.f(n integer, character varying(20), double precision)")?.sql
                == Self.block(change(#"{"action":"remove","object_type":"function","objects":["\"public\".\"f\"(integer, character varying(20), double precision)"]}"#)))
        #expect(Self.statement("ALTER DATASHARE salesshare REMOVE ALL FUNCTIONS IN SCHEMA public")?.sql
                == Self.block(change(#"{"action":"remove","object_type":"all functions","objects":["public"]}"#)))
        #expect(Self.statement("ALTER DATASHARE salesshare SET PUBLICACCESSIBLE = FALSE")?.sql
                == Self.block(change(#"{"action":"set","publicly_accessible":false}"#)))
        #expect(Self.statement("ALTER DATASHARE salesshare SET PUBLICACCESSIBLE TRUE SET INCLUDENEW = TRUE FOR SCHEMA public")?.sql
                == Self.block(change(#"{"action":"set","publicly_accessible":true}"#),
                              change(#"{"action":"set","include_new":true,"schema":"public"}"#)))

        #expect(Check.textRefusal("ALTER DATASHARE salesshare ADD VIEW public.v")?.message == "syntax error at or near \"VIEW\"")
        #expect(Check.textRefusal("ALTER DATASHARE salesshare ADD SCHEMA")?.message == "syntax error at end of input")
        #expect(Check.textRefusal("ALTER DATASHARE salesshare ADD SCHEMA a b")?.message == "syntax error at or near \"b\"")
        #expect(Check.textRefusal("ALTER DATASHARE salesshare ADD FUNCTION public.f")?.message == "syntax error at end of input")
        #expect(Check.textRefusal("ALTER DATASHARE salesshare SET INCLUDENEW = TRUE")?.message == "syntax error at end of input")
        #expect(Check.textRefusal("ALTER DATASHARE salesshare")?.message == "syntax error at end of input")
    }

    @Test("DROP DATASHARE runs the stand-in's procedure tagged DROP DATASHARE")
    func dropDatashare() throws {
        let dropped = try #require(Self.statement("DROP DATASHARE salesshare"))
        #expect(dropped.sql == Self.block(Self.call("drop_datashare", Self.value("salesshare"))))
        #expect(dropped.commandTag == "DROP DATASHARE" && dropped.rules == ["sharing.drop-datashare"])
        #expect(Check.textRefusal("DROP DATASHARE salesshare CASCADE")?.message == "syntax error at or near \"CASCADE\"")
    }

    @Test("GRANT and REVOKE on a datashare: ALTER and SHARE to users, groups, roles and PUBLIC, USAGE to one namespace or account, a list of them for REVOKE")
    func datashareGrants() throws {
        func grant(_ privilege: String, _ kind: String, _ grantee: String, _ granted: Bool = true) -> String {
            Self.call("grant_datashare", Self.value("salesshare"), Self.value(privilege), Self.value(kind), Self.value(grantee), granted ? "true" : "false")
        }
        let alter = try #require(Self.statement("GRANT ALTER ON DATASHARE salesshare TO puggle"))
        #expect(alter.sql == Self.block(grant("ALTER", "user", "puggle")))
        #expect(alter.commandTag == "GRANT" && alter.rules == ["sharing.datashare-grant"] && alter.dropsErrorContext)
        #expect(Self.statement(#"GRANT ALTER, SHARE ON DATASHARE salesshare TO GROUP readers, ROLE "Analyst", PUBLIC"#)?.sql
                == Self.block(grant("ALTER", "group", "readers"), grant("ALTER", "role", "Analyst"), grant("ALTER", "public", ""),
                              grant("SHARE", "group", "readers"), grant("SHARE", "role", "Analyst"), grant("SHARE", "public", "")))
        #expect(Self.statement("GRANT SHARE ON DATASHARE salesshare TO puggle WITH GRANT OPTION")?.sql == Self.block(grant("SHARE", "user", "puggle")))
        #expect(Self.statement("REVOKE ALTER ON DATASHARE salesshare FROM puggle", Check.session(status: "T"))?.sql
                == Self.block(grant("ALTER", "user", "puggle", false)))

        let namespace = "13b8833d-17c6-4f16-8fe4-1a018f5ed00d"
        #expect(Self.statement("GRANT USAGE ON DATASHARE salesshare TO NAMESPACE '\(namespace)'")?.sql
                == Self.block(grant("USAGE", "namespace", namespace)))
        let revoke = try #require(Self.statement("REVOKE USAGE ON DATASHARE salesshare FROM NAMESPACE '\(namespace)', ACCOUNT '123456789012'"))
        #expect(revoke.sql == Self.block(grant("USAGE", "namespace", namespace, false), grant("USAGE", "account", "123456789012", false)))
        #expect(revoke.commandTag == "REVOKE")

        // GRANT USAGE names one consumer, and consumers and users don't mix.
        #expect(Check.textRefusal("GRANT USAGE ON DATASHARE salesshare TO NAMESPACE 'a1', NAMESPACE 'b2'")?.message == "syntax error at or near \",\"")
        #expect(Check.textRefusal("REVOKE USAGE ON DATASHARE salesshare FROM NAMESPACE 'a1', puggle")?.message == "syntax error at or near \"puggle\"")
        #expect(Check.textRefusal("GRANT USAGE ON DATASHARE salesshare TO NAMESPACE 'a1' WITH GRANT OPTION")?.message
                == "syntax error at or near \"WITH\"")
        #expect(Check.textRefusal("GRANT ALTER ON DATASHARE salesshare")?.message == "syntax error at end of input")

        // Permissions a datashare doesn't take, for the grantee named.
        for (text, privilege) in [("GRANT ALL ON DATASHARE salesshare TO puggle", "ALL"), ("GRANT USAGE ON DATASHARE salesshare TO puggle", "USAGE"),
                                  ("GRANT SHARE ON DATASHARE salesshare TO NAMESPACE 'a1'", "SHARE"),
                                  ("REVOKE ALTER ON DATASHARE salesshare FROM ACCOUNT '123456789012'", "ALTER")] {
            let refusal = try #require(Check.refusal(text))
            #expect(refusal.code == "0LP01" && refusal.message == "invalid privilege type \(privilege) for datashare", "\(text)")
            #expect(refusal.rule == "sharing.datashare-privilege" && refusal.position == Check.position(of: privilege, in: text), "\(text)")
        }
        let lakeFormation = "GRANT USAGE ON DATASHARE salesshare TO ACCOUNT '123456789012' VIA DATA CATALOG"
        let gap = try #require(Check.refusal(lakeFormation))
        #expect(gap.isGap && gap.message == "The local Redshift stand-in doesn't support datashares granted to AWS Lake Formation (VIA DATA CATALOG).")
        #expect(gap.position == Check.position(of: "VIA", in: lakeFormation))

        // GRANT and REVOKE without DATASHARE after ON, TO or FROM are the access rules'.
        #expect(!Self.isSharing("GRANT CREATE DATASHARE TO ROLE analyst"))
        #expect(!Self.isSharing("REVOKE ALTER DATASHARE, DROP DATASHARE FROM ROLE analyst"))
        #expect(!Self.isSharing("GRANT USAGE ON DATABASE shared_db TO puggle"))
        #expect(!Self.isSharing("GRANT SELECT ON TABLE public.datashare TO puggle"))
    }

    @Test("A stored procedure goes into a datashare with GRANT EXECUTE … TO DATASHARE and comes out with REVOKE, named by its argument types")
    func datashareProcedures() throws {
        let added = try #require(Self.statement("GRANT EXECUTE ON PROCEDURE public.refresh_summary(p_region varchar) TO DATASHARE salesshare"))
        #expect(added.sql == Self.block(Self.call("alter_datashare", Self.value("salesshare"),
                                                  Self.value(#"{"action":"add","object_type":"procedure","objects":["\"public\".\"refresh_summary\"(varchar)"]}"#))))
        #expect(added.commandTag == "GRANT" && added.rules == ["sharing.datashare-grant"])
        let removed = try #require(Self.statement("REVOKE EXECUTE ON PROCEDURE refresh_summary(varchar, date) FROM DATASHARE salesshare"))
        #expect(removed.sql == Self.block(Self.call("alter_datashare", Self.value("salesshare"),
                                                    Self.value(#"{"action":"remove","object_type":"procedure","objects":["\"refresh_summary\"(varchar, date)"]}"#))))
        #expect(removed.commandTag == "REVOKE")
        #expect(Check.textRefusal("GRANT EXECUTE ON PROCEDURE public.p TO DATASHARE salesshare")?.message == "syntax error at or near \"TO\"")
        #expect(Check.textRefusal("GRANT EXECUTE ON FUNCTION public.f(integer) TO DATASHARE salesshare")?.message
                == "syntax error at or near \"FUNCTION\"")
        #expect(Check.textRefusal("GRANT EXECUTE, ALTER ON PROCEDURE public.p() TO DATASHARE salesshare")?.message
                == "syntax error at or near \"ALTER\"")
    }

    @Test("CREATE DATABASE … FROM DATASHARE runs only outside a transaction block, records the database, and has the front make it as a shared one")
    func datashareDatabase() throws {
        let namespace = "13b8833d-17c6-4f16-8fe4-1a018f5ed00d"
        let made = try #require(Self.statement("CREATE DATABASE sales_db FROM DATASHARE salesshare OF NAMESPACE '\(namespace)'"))
        #expect(made.sql == Self.block(Self.call("create_datashare_database", Self.value("sales_db"), Self.value("salesshare"), "NULL",
                                                 Self.value(namespace), "false")))
        #expect(made.commandTag == "CREATE DATABASE" && made.rules == ["sharing.datashare-database"])
        #expect(made.effects == [.superuserSQL(#"CREATE DATABASE "sales_db" OWNER "puggle""#),
                                 .superuserSQL("SELECT pg_standin.set_database_setting($s$sales_db$s$, 'database_type', 'shared')")])
        #expect(Self.statement("create database Sales_DB with permissions from datashare SalesShare of account '123456789012' namespace '\(namespace)'")?.sql
                == Self.block(Self.call("create_datashare_database", Self.value("sales_db"), Self.value("salesshare"), Self.value("123456789012"),
                                        Self.value(namespace), "true")))

        let text = "CREATE DATABASE sales_db FROM DATASHARE salesshare OF NAMESPACE '\(namespace)'"
        let inBlock = try #require(Check.refusal(text, Check.session(status: "T")))
        #expect(inBlock.code == "25001" && inBlock.message == "CREATE DATABASE cannot run inside a transaction block" && inBlock.rule == "transaction.run-alone")
        let several = try #require(Check.forward("SELECT 1; " + text))
        #expect(several.statements.map { $0.refusal?.code } == [nil, "25001"])
        #expect(several.statements.last?.effects == [])

        #expect(Check.textRefusal("CREATE DATABASE sales_db FROM DATASHARE salesshare")?.message == "syntax error at end of input")
        #expect(Check.textRefusal("CREATE DATABASE sales_db FROM DATASHARE salesshare OF ACCOUNT '123456789012'")?.message
                == "syntax error at end of input")
        #expect(!Self.isSharing("CREATE DATABASE plain_db"))
    }

    // MARK: External schemas

    @Test("CREATE EXTERNAL SCHEMA makes the schema and records its source, external database and clauses in one step tagged CREATE SCHEMA")
    func externalSchemas() throws {
        func register(_ schema: String, _ source: String, _ database: String, _ options: String) -> String {
            Self.call("register_external_schema", Self.value(schema), Self.value(source), Self.value(database), Self.value(options))
        }
        let role = "arn:aws:iam::123456789012:role/mySpectrumRole"
        let catalog = try #require(Self.statement("""
            CREATE EXTERNAL SCHEMA spectrum FROM DATA CATALOG DATABASE 'spectrumdb' IAM_ROLE '\(role)' CREATE EXTERNAL DATABASE IF NOT EXISTS
            """))
        #expect(catalog.sql == Self.block(#"CREATE SCHEMA "spectrum";"#, register("spectrum", "DATA CATALOG", "spectrumdb", #"{"IAM_ROLE":"\#(role)"}"#)))
        #expect(catalog.commandTag == "CREATE SCHEMA" && catalog.rules == ["sharing.external-schema"] && catalog.refusal == nil)
        // FROM straight on to a clause is DATA CATALOG; a block doesn't stop it.
        #expect(Self.statement("CREATE EXTERNAL SCHEMA spectrum FROM DATABASE 'spectrumdb' IAM_ROLE default REGION 'us-west-2'", Check.session(status: "T"))?.sql
                == Self.block(#"CREATE SCHEMA "spectrum";"#, register("spectrum", "DATA CATALOG", "spectrumdb", #"{"IAM_ROLE":"default","REGION":"us-west-2"}"#)))
        #expect(Self.statement("CREATE EXTERNAL SCHEMA hive_schema FROM HIVE METASTORE DATABASE 'hive_db' URI '172.10.10.10' PORT 99 IAM_ROLE '\(role)'")?.sql
                == Self.block(#"CREATE SCHEMA "hive_schema";"#,
                              register("hive_schema", "HIVE METASTORE", "hive_db", #"{"IAM_ROLE":"\#(role)","PORT":99,"URI":"172.10.10.10","eskind":2}"#)))
        #expect(Self.statement("CREATE EXTERNAL SCHEMA local_db FROM REDSHIFT DATABASE 'dev2' SCHEMA 'public'")?.sql
                == Self.block(#"CREATE SCHEMA "local_db";"#, register("local_db", "REDSHIFT", "dev2", #"{"SCHEMA":"public"}"#)))
        #expect(Self.statement("CREATE EXTERNAL SCHEMA streams FROM KINESIS IAM_ROLE default")?.sql
                == Self.block(#"CREATE SCHEMA "streams";"#, register("streams", "KINESIS", "", #"{"IAM_ROLE":"default","eskind":9}"#)))
        #expect(Self.statement("CREATE EXTERNAL SCHEMA topics FROM MSK IAM_ROLE default AUTHENTICATION iam CLUSTER_ARN 'arn:aws:kafka:us-east-1:123456789012:cluster/c/1'")?.sql
                == Self.block(#"CREATE SCHEMA "topics";"#, register("topics", "MSK", "",
                                                                 #"{"AUTHENTICATION":"iam","CLUSTER_ARN":"arn:aws:kafka:us-east-1:123456789012:cluster/c/1","IAM_ROLE":"default","eskind":10}"#)))
        #expect(Self.statement("CREATE EXTERNAL SCHEMA apps FROM MYSQL DATABASE 'shop' URI 'db.example' PORT 3306 IAM_ROLE default SECRET_ARN 'arn:s'")?.sql
                == Self.block(#"CREATE SCHEMA "apps";"#, register("apps", "MYSQL", "shop", #"{"IAM_ROLE":"default","PORT":3306,"SECRET_ARN":"arn:s","URI":"db.example","eskind":8}"#)))

        let ifNotExists = try #require(Self.statement("CREATE EXTERNAL SCHEMA IF NOT EXISTS spectrum FROM DATA CATALOG DATABASE 'spectrumdb' IAM_ROLE default"))
        #expect(ifNotExists.sql == Self.block(
            "IF NOT EXISTS (SELECT FROM pg_catalog.pg_namespace WHERE nspname = $s$spectrum$s$) THEN CREATE SCHEMA \"spectrum\"; "
                + register("spectrum", "DATA CATALOG", "spectrumdb", #"{"IAM_ROLE":"default"}"#),
            #"ELSE CREATE SCHEMA IF NOT EXISTS "spectrum"; END IF;"#))
    }

    @Test("CREATE EXTERNAL SCHEMA refuses the clauses its page rules out for a source when it runs, and what isn't its grammar before")
    func externalSchemaClauses() throws {
        for (text, clause, source) in [
            ("CREATE EXTERNAL SCHEMA apps FROM MYSQL DATABASE 'shop' SCHEMA 'web' URI 'h' IAM_ROLE default SECRET_ARN 'a'", "SCHEMA", "MYSQL"),
            ("CREATE EXTERNAL SCHEMA h FROM HIVE METASTORE DATABASE 'd' URI 'u' IAM_ROLE default CREATE EXTERNAL DATABASE IF NOT EXISTS",
             "CREATE EXTERNAL DATABASE IF NOT EXISTS", "HIVE METASTORE"),
            ("CREATE EXTERNAL SCHEMA p FROM POSTGRES DATABASE 'd' URI 'u' IAM_ROLE 'SESSION' SECRET_ARN 'a'", "IAM_ROLE 'SESSION'", "POSTGRES"),
        ] {
            let refusal = try #require(Check.refusal(text))
            #expect(refusal.code == "0A000" && !refusal.isGap && refusal.rule == "sharing.external-schema-clause", "\(text)")
            #expect(refusal.message == "\(clause) can't be used with FROM \(source)", "\(text)")
        }
        #expect(Check.textRefusal("CREATE EXTERNAL SCHEMA spectrum")?.message == "syntax error at end of input")
        #expect(Check.textRefusal("CREATE EXTERNAL SCHEMA spectrum FROM DATA CATALOG DATABASE 'a' DATABASE 'b'")?.message
                == "syntax error at or near \"DATABASE\"")
        #expect(Check.textRefusal("CREATE EXTERNAL SCHEMA spectrum FROM DATA CATALOG DATABASE spectrumdb")?.message
                == "syntax error at or near \"spectrumdb\"")
        #expect(Check.textRefusal("CREATE EXTERNAL SCHEMA k FROM KAFKA AUTHENTICATION token URI 'b:9092'")?.message
                == "syntax error at or near \"token\"")
    }

    // MARK: External tables

    @Test("CREATE EXTERNAL TABLE records the table's columns, partition columns, row format, Hive's classes for its format, location and properties")
    func createExternalTable() throws {
        let text = """
            CREATE EXTERNAL TABLE spectrum.sales (
              salesid integer,
              pricepaid decimal(8, 2),
              saletime timestamp,
              tags array<struct<name:varchar(20), weight:int>>
            )
            PARTITIONED BY (saledate date)
            ROW FORMAT DELIMITED FIELDS TERMINATED BY '|'
            STORED AS TEXTFILE
            LOCATION 's3://amzn-s3-demo-bucket/tickit/spectrum/sales/'
            TABLE PROPERTIES ('numRows'='172000')
            """
        let made = try #require(Self.statement(text))
        let definition = #"{"columns":[{"name":"salesid","type":"integer"},{"name":"pricepaid","type":"decimal(8,2)"},{"name":"saletime","type":"timestamp"},"#
            + #"{"name":"tags","type":"array<struct<name:varchar(20),weight:int>>"}],"input_format":"org.apache.hadoop.mapred.TextInputFormat","#
            + #""location":"s3://amzn-s3-demo-bucket/tickit/spectrum/sales/","output_format":"org.apache.hadoop.hive.ql.io.HiveIgnoreKeyTextOutputFormat","#
            + #""parameters":{"numRows":"172000"},"partition_columns":[{"name":"saledate","type":"date"}],"serde_parameters":{"field.delim":"|"},"#
            + #""serialization_lib":"org.apache.hadoop.hive.serde2.lazy.LazySimpleSerDe"}"#
        #expect(made.sql == Self.block(Self.call("create_external_table", Self.value("spectrum"), Self.value("sales"), Self.value(definition))))
        #expect(made.commandTag == "CREATE EXTERNAL TABLE" && made.rules == ["sharing.external-table"] && made.dropsErrorContext)

        let parquet = try #require(Self.statement("CREATE EXTERNAL TABLE dev.Spectrum.Events (id bigint) STORED AS PARQUET LOCATION 's3://b/events/'"))
        #expect(parquet.sql == Self.block(Self.call("create_external_table", Self.value("spectrum"), Self.value("events"), Self.value(
            #"{"columns":[{"name":"id","type":"bigint"}],"input_format":"org.apache.hadoop.hive.ql.io.parquet.MapredParquetInputFormat","location":"s3://b/events/","#
                + #""output_format":"org.apache.hadoop.hive.ql.io.parquet.MapredParquetOutputFormat","parameters":{},"partition_columns":[],"serde_parameters":{},"#
                + #""serialization_lib":"org.apache.hadoop.hive.ql.io.parquet.serde.ParquetHiveSerDe"}"#))))
        let serde = try #require(Self.statement("""
            CREATE EXTERNAL TABLE spectrum.ion (doc varchar(100)) ROW FORMAT SERDE 'com.amazon.ionhiveserde.IonHiveSerDe'
            WITH SERDEPROPERTIES ('ion.encoding'='binary') STORED AS INPUTFORMAT 'com.amazon.ionhiveserde.formats.IonInputFormat'
            OUTPUTFORMAT 'com.amazon.ionhiveserde.formats.IonOutputFormat' LOCATION 's3://b/ion/'
            """))
        #expect(serde.sql == Self.block(Self.call("create_external_table", Self.value("spectrum"), Self.value("ion"), Self.value(
            #"{"columns":[{"name":"doc","type":"varchar(100)"}],"input_format":"com.amazon.ionhiveserde.formats.IonInputFormat","location":"s3://b/ion/","#
                + #""output_format":"com.amazon.ionhiveserde.formats.IonOutputFormat","parameters":{},"partition_columns":[],"#
                + #""serde_parameters":{"ion.encoding":"binary"},"serialization_lib":"com.amazon.ionhiveserde.IonHiveSerDe"}"#))))
    }

    @Test("CREATE EXTERNAL TABLE runs only outside a transaction block, needs its external schema and no column twice; CREATE EXTERNAL TABLE AS is a gap")
    func createExternalTableRefusals() throws {
        let text = "CREATE EXTERNAL TABLE spectrum.t (a int) STORED AS PARQUET LOCATION 's3://b/t/'"
        let inBlock = try #require(Check.refusal(text, Check.session(status: "T")))
        #expect(inBlock.code == "25001" && inBlock.message == "CREATE EXTERNAL TABLE cannot run inside a transaction block")
        #expect(Check.forward("SELECT 1; " + text)?.statements.last?.refusal?.code == "25001")

        for (text, code, message, at) in [
            ("CREATE EXTERNAL TABLE t (a int) STORED AS PARQUET LOCATION 's3://b/'", "3F000",
             "external table t must be qualified by an external schema name", "t (a"),
            ("CREATE EXTERNAL TABLE other.spectrum.t (a int) STORED AS PARQUET LOCATION 's3://b/'", "0A000",
             "cross-database references are not implemented: \"other.spectrum.t\"", "other"),
            ("CREATE EXTERNAL TABLE spectrum.t (a int, b date, a varchar(5)) STORED AS PARQUET LOCATION 's3://b/'", "42701",
             "column \"a\" specified more than once", "a varchar"),
            ("CREATE EXTERNAL TABLE spectrum.t (a int) PARTITIONED BY (a date) STORED AS PARQUET LOCATION 's3://b/'", "42701",
             "column \"a\" specified more than once", "a date"),
            (#"CREATE EXTERNAL TABLE spectrum.t ("$path" varchar(10)) STORED AS PARQUET LOCATION 's3://b/'"#, "42701",
             "column name \"$path\" conflicts with a system column name", #""$path""#),
        ] {
            let refusal = try #require(Check.refusal(text))
            #expect(refusal.code == code && refusal.message == message, "\(text)")
            #expect(refusal.position == Check.position(of: at, in: text), "\(text)")
        }

        let createAs = "CREATE EXTERNAL TABLE spectrum.t PARTITIONED BY (d) STORED AS PARQUET LOCATION 's3://b/t/' AS SELECT 1 AS a, current_date AS d"
        let gap = try #require(Check.refusal(createAs))
        #expect(gap.isGap && gap.rule == "sharing.external-table-gap"
                && gap.message == "The local Redshift stand-in doesn't support CREATE EXTERNAL TABLE AS, which writes its rows to Amazon S3.")
        #expect(Check.refusal(createAs, Check.session(status: "T"))?.code == "25001")

        #expect(Check.textRefusal("CREATE EXTERNAL TABLE spectrum.t (a int) LOCATION 's3://b/'")?.message == "syntax error at or near \"LOCATION\"")
        #expect(Check.textRefusal("CREATE EXTERNAL TABLE spectrum.t (a) STORED AS PARQUET LOCATION 's3://b/'")?.message == "syntax error at or near \")\"")
        #expect(Check.textRefusal("CREATE EXTERNAL TABLE spectrum.t (a int) PARTITIONED BY (d) STORED AS PARQUET LOCATION 's3://b/'")?.message
                == "syntax error at or near \")\"")
        #expect(Check.textRefusal("CREATE EXTERNAL TABLE spectrum.t (a int) STORED AS JSON LOCATION 's3://b/'")?.message == "syntax error at or near \"JSON\"")
        #expect(Check.textRefusal("CREATE EXTERNAL TABLE spectrum.t STORED AS PARQUET LOCATION 's3://b/'")?.message == "syntax error at or near \"STORED\"")
        #expect(Check.textRefusal("CREATE EXTERNAL TABLE spectrum.t (a int) STORED AS PARQUET LOCATION 's3://b/' TABLE PROPERTIES ()")?.message
                == "syntax error at or near \")\"")
    }

    @Test("ALTER TABLE's external-table clauses change the table's record outside a transaction block, tagged ALTER TABLE; other ALTER TABLEs aren't theirs")
    func alterExternalTable() throws {
        func change(_ json: String) -> String {
            Self.block(Self.call("alter_external_table", Self.value("spectrum"), Self.value("sales"), Self.value(json)))
        }
        let added = try #require(Self.statement("""
            ALTER TABLE spectrum.sales ADD IF NOT EXISTS
              PARTITION (saledate='2008-01-01') LOCATION 's3://b/2008-01/'
              PARTITION (saledate='2008-02-01') LOCATION 's3://b/2008-02/'
            """))
        #expect(added.sql == change(#"{"add_partitions":[{"location":"s3://b/2008-01/","values":[["saledate","2008-01-01"]]},"#
                                    + #"{"location":"s3://b/2008-02/","values":[["saledate","2008-02-01"]]}],"if_not_exists":true}"#))
        #expect(added.commandTag == "ALTER TABLE" && added.rules == ["sharing.external-table-alter"])
        #expect(Self.statement("ALTER TABLE spectrum.sales ADD PARTITION (saledate='2008-01-01', year=2008) LOCATION 's3://a/', PARTITION (saledate='x', year=1) LOCATION 's3://b/'")?.sql
                == change(#"{"add_partitions":[{"location":"s3://a/","values":[["saledate","2008-01-01"],["year","2008"]]},"#
                          + #"{"location":"s3://b/","values":[["saledate","x"],["year","1"]]}],"if_not_exists":false}"#))
        #expect(Self.statement(#"ALTER TABLE spectrum.sales DROP PARTITION ("SaleDate"='2008-01-01', eventid='101')"#)?.sql
                == change(#"{"drop_partition":[["saledate","2008-01-01"],["eventid","101"]]}"#))
        #expect(Self.statement("ALTER TABLE spectrum.sales PARTITION (saledate='2008-01-01') SET LOCATION 's3://b/new/'")?.sql
                == change(#"{"partition":[["saledate","2008-01-01"]],"partition_location":"s3://b/new/"}"#))
        #expect(Self.statement("ALTER TABLE dev.spectrum.sales SET LOCATION 's3://b/sales/'")?.sql == change(#"{"location":"s3://b/sales/"}"#))
        #expect(Self.statement("ALTER TABLE spectrum.sales SET FILE FORMAT PARQUET")?.sql
                == change(#"{"file_format":"PARQUET","input_format":"org.apache.hadoop.hive.ql.io.parquet.MapredParquetInputFormat","#
                          + #""output_format":"org.apache.hadoop.hive.ql.io.parquet.MapredParquetOutputFormat","#
                          + #""serialization_lib":"org.apache.hadoop.hive.ql.io.parquet.serde.ParquetHiveSerDe"}"#))
        #expect(Self.statement("ALTER TABLE spectrum.sales SET TABLE PROPERTIES ('numRows'='170000', 'skip.header.line.count'='1')")?.sql
                == change(#"{"parameters":{"numRows":"170000","skip.header.line.count":"1"}}"#))

        let text = "ALTER TABLE spectrum.sales SET LOCATION 's3://b/sales/'"
        let inBlock = try #require(Check.refusal(text, Check.session(status: "T")))
        #expect(inBlock.code == "25001" && inBlock.message == "ALTER EXTERNAL TABLE cannot run inside a transaction block")
        #expect(Check.refusal("ALTER TABLE sales SET LOCATION 's3://b/'")?.code == "3F000")
        #expect(Check.textRefusal("ALTER TABLE spectrum.sales SET FILE FORMAT ORC")?.message == "syntax error at or near \"ORC\"")
        #expect(Check.textRefusal("ALTER TABLE spectrum.sales ADD PARTITION (saledate='x')")?.message == "syntax error at end of input")
        #expect(Check.textRefusal("ALTER TABLE spectrum.sales DROP PARTITION (saledate)")?.message == "syntax error at or near \")\"")
        #expect(!Self.isSharing("ALTER TABLE public.t ADD COLUMN c int"))
        #expect(!Self.isSharing("ALTER TABLE public.t SET SCHEMA other"))
    }

    @Test("DROP TABLE naming schema-qualified tables drops the external tables among them first, in one step tagged DROP TABLE; the others go as written")
    func dropTables() throws {
        let dropped = try #require(Self.statement("DROP TABLE spectrum.sales"))
        #expect(dropped.sql == Self.block(Self.call("drop_external_tables", Self.value(#"{"tables":[["spectrum","sales"]]}"#), "false"),
                                          #"DROP TABLE "spectrum"."sales";"#))
        #expect(dropped.commandTag == "DROP TABLE" && dropped.rules == ["sharing.external-table-drop"] && dropped.dropsErrorContext)
        #expect(Self.statement(#"drop table if exists Spectrum."Sales", local_t, dev.public.t2 cascade"#, Check.session(status: "T"))?.sql
                == Self.block(Self.call("drop_external_tables", Self.value(#"{"tables":[["spectrum","sales"],["public","t2"]]}"#), "true"),
                              #"DROP TABLE IF EXISTS "spectrum"."sales", "local_t", "dev"."public"."t2" CASCADE;"#))
        #expect(Check.forward("SELECT 1; DROP TABLE spectrum.sales")?.statements.last?.sql
                == Self.block(Self.call("drop_external_tables", Self.value(#"{"tables":[["spectrum","sales"]]}"#), "true"), #"DROP TABLE "spectrum"."sales";"#))
        // A name that starts with # is a temporary table's, in pg_temp.
        #expect(Self.statement("DROP TABLE public.a, #T")?.sql
                == Self.block(Self.call("drop_external_tables", Self.value(#"{"tables":[["public","a"]]}"#), "false"), #"DROP TABLE "public"."a", pg_temp."t";"#))
        #expect(!Self.isSharing("DROP TABLE local_t"))
        #expect(!Self.isSharing("DROP TABLE spectrum.sales", Check.session(status: "E")))
    }

    @Test("DROP SCHEMA … DROP EXTERNAL DATABASE drops the external databases and then the schemas in one step tagged DROP SCHEMA")
    func dropExternalDatabases() throws {
        let dropped = try #require(Self.statement("DROP SCHEMA spectrum DROP EXTERNAL DATABASE CASCADE"))
        #expect(dropped.sql == Self.block(Self.call("drop_external_databases", Self.value(#"{"schemas":["spectrum"]}"#), "true"),
                                          #"DROP SCHEMA "spectrum" CASCADE;"#))
        #expect(dropped.commandTag == "DROP SCHEMA" && dropped.rules == ["sharing.external-database-drop"])
        #expect(Self.statement("DROP SCHEMA IF EXISTS s_sales, s_profit DROP EXTERNAL DATABASE")?.sql
                == Self.block(Self.call("drop_external_databases", Self.value(#"{"schemas":["s_sales","s_profit"]}"#), "false"),
                              #"DROP SCHEMA IF EXISTS "s_sales", "s_profit";"#))
        #expect(Self.statement("DROP SCHEMA s_spectrum DROP EXTERNAL DATABASE RESTRICT")?.sql
                == Self.block(Self.call("drop_external_databases", Self.value(#"{"schemas":["s_spectrum"]}"#), "false"), #"DROP SCHEMA "s_spectrum" RESTRICT;"#))
        #expect(Check.textRefusal("DROP SCHEMA spectrum DROP EXTERNAL DATABASE CASCADE now")?.message == "syntax error at or near \"now\"")
        #expect(!Self.isSharing("DROP SCHEMA spectrum CASCADE"))
    }
}
