import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The stand-in's sharing rules at the run's fronts, over its PostgreSQL server: a datashare made on the cluster and
/// granted to the workgroup's namespace, inbound there and made into a database; external schemas and tables made,
/// changed and dropped; DROP TABLE of schema-qualified tables. Each statement's tag, Redshift's refusals inside a
/// transaction block, and errors and notices without the context of the stand-in's own functions. Every name has a
/// random suffix, and each test drops what it made, however it ends.
@Suite("Live: Redshift stand-in datashares and external tables", .serialized, .enabled(if: RedshiftLive.isAvailable), .timeLimit(.minutes(3)))
struct RedshiftStandInRewriterSharingLiveTests {
    typealias Front = RedshiftStandInFrontLiveTests
    typealias Client = RedshiftStandInTestClient

    static func suffix() -> String {
        String(UInt32.random(in: 1...UInt32.max), radix: 16)
    }

    /// The ErrorResponse a text ended with.
    static func error(_ messages: [RedshiftStandInWireMessage]) -> RedshiftStandInWireNotice? {
        messages.first { $0.kind == "E" }?.notice
    }

    /// The NOTICEs a text got, by their words.
    static func notices(_ messages: [RedshiftStandInWireMessage]) -> [RedshiftStandInWireNotice] {
        messages.compactMap(\.notice).filter { $0.severity == "NOTICE" }
    }

    /// A text's CommandComplete tags; an error it gets instead fails the test.
    static func tags(_ client: Client, _ sql: String) async throws -> [String] {
        let messages = try await client.query(sql)
        if let error = error(messages) { Issue.record("\(sql): \(error.value("C") ?? "") \(error.message)") }
        return messages.compactMap(\.tag)
    }

    /// The error a text gets inside a transaction block, which is then rolled back.
    static func errorInBlock(_ client: Client, _ sql: String) async throws -> RedshiftStandInWireNotice? {
        let messages = try await client.query("BEGIN; " + sql)
        _ = try await client.query("ROLLBACK")
        return error(messages)
    }

    /// Runs `body` with puggle_admin signed in to the cluster and to the workgroup. However it ends, both sessions
    /// close, then `cleanUp`'s statements run in new sessions, the workgroup's first, each one whether or not the
    /// last one ran.
    static func withAdmins(cleanUp: (workgroup: [String], cluster: [String]), _ body: (Client, Client) async throws -> Void) async throws {
        let cluster = try await Front.signedIn(Front.cluster, user: "puggle_admin").client
        let workgroup: Client
        do {
            workgroup = try await Front.signedIn(Front.workgroup, user: "puggle_admin").client
        } catch {
            cluster.close()
            throw error
        }
        var failure: (any Error)?
        do {
            try await body(cluster, workgroup)
        } catch {
            failure = error
        }
        cluster.close()
        workgroup.close()
        await Self.run(cleanUp.workgroup, at: Front.workgroup)
        await Self.run(cleanUp.cluster, at: Front.cluster)
        if let failure { throw failure }
    }

    /// Runs statements as puggle_admin at an endpoint, ignoring what fails: what a test made may be gone already.
    static func run(_ statements: [String], at endpoint: String) async {
        guard !statements.isEmpty, let client = try? await Front.signedIn(endpoint, user: "puggle_admin").client else { return }
        for statement in statements {
            _ = try? await client.query(statement)
        }
        client.close()
    }

    @Test("A datashare made on the cluster and granted to the workgroup's namespace: tagged as Redshift tags each statement, inbound on the workgroup with its objects, made into a shared database there only outside a transaction block, revoked and dropped, its errors without the stand-in's context")
    func datashareAcrossNamespaces() async throws {
        let suffix = Self.suffix()
        let schema = "rs_sh_live_\(suffix)", share = "rs_sh_live_share_\(suffix)", database = "rs_sh_live_db_\(suffix)"
        try await Self.withAdmins(cleanUp: (workgroup: ["DROP DATABASE \(database)", "DROP DATABASE \(database)_2"],
                                            cluster: ["DROP DATASHARE \(share)", "DROP SCHEMA \(schema) CASCADE"])) { cluster, workgroup in
            let producer = try #require(try await Front.row(cluster, "SELECT current_namespace").first ?? nil)
            let consumer = try #require(try await Front.row(workgroup, "SELECT current_namespace").first ?? nil)
            #expect(producer != consumer)
            #expect(try await Self.tags(cluster, "CREATE SCHEMA \(schema); CREATE TABLE \(schema).orders (id integer)") == ["CREATE SCHEMA", "CREATE TABLE"])
            #expect(try await Self.tags(cluster, "CREATE DATASHARE \(share)") == ["CREATE DATASHARE"])
            #expect(try await Self.tags(cluster, "BEGIN; ALTER DATASHARE \(share) ADD SCHEMA \(schema); ALTER DATASHARE \(share) ADD TABLE \(schema).orders; COMMIT")
                    == ["BEGIN", "ALTER DATASHARE", "ALTER DATASHARE", "COMMIT"])
            #expect(try await Self.tags(cluster, "GRANT USAGE ON DATASHARE \(share) TO NAMESPACE '\(consumer.uppercased())'") == ["GRANT"])

            let shares = "SELECT share_type, producer_namespace, consumer_database FROM svv_datashares WHERE share_name = '\(share)'"
            #expect(try await Front.rows(cluster, shares) == [["OUTBOUND", producer, nil]])
            #expect(try await Front.rows(cluster, "SELECT consumer_namespace FROM svv_datashare_consumers WHERE share_name = '\(share)'") == [[consumer]])
            #expect(try await Front.rows(workgroup, shares) == [["INBOUND", producer, nil]])
            #expect(try await Front.rows(workgroup, "SELECT share_type, object_type, object_name FROM svv_datashare_objects WHERE share_name = '\(share)' ORDER BY 2, 3")
                    == [["INBOUND", "schema", schema], ["INBOUND", "table", "\(schema).orders"]])

            // A database from it on the workgroup: refused inside a transaction block, made on its own as a shared database.
            let make = "CREATE DATABASE \(database) FROM DATASHARE \(share) OF NAMESPACE '\(producer)'"
            let inBlock = try await Self.errorInBlock(workgroup, make)
            #expect(inBlock?.value("C") == "25001" && inBlock?.message == "CREATE DATABASE cannot run inside a transaction block")
            #expect(try await Self.tags(workgroup, make) == ["CREATE DATABASE"])
            #expect(try await Front.rows(workgroup, shares) == [["INBOUND", producer, database]])
            #expect(try await Front.rows(workgroup, "SELECT database_type FROM svv_redshift_databases WHERE database_name = '\(database)'") == [["shared"]])

            // Errors in the stand-in's functions' words, without their context.
            let missing = Self.error(try await workgroup.query("CREATE DATABASE \(database)_2 FROM DATASHARE \(share)_none OF NAMESPACE '\(producer)'"))
            #expect(missing?.value("C") == "42704" && missing?.message == "datashare \"\(share)_none\" does not exist" && missing?.value("W") == nil)
            let taken = Self.error(try await workgroup.query(make))
            #expect(taken?.value("C") == "42P04" && taken?.message == "database \"\(database)\" already exists" && taken?.value("W") == nil)
            let second = Self.error(try await workgroup.query("CREATE DATABASE \(database)_2 FROM DATASHARE \(share) OF NAMESPACE '\(producer)'"))
            #expect(second?.value("C") == "42710" && second?.message == "datashare \"\(share)\" already has a consumer database \"\(database)\"")
            #expect(try await Front.rows(workgroup, "SELECT count(*) FROM pg_database WHERE datname = '\(database)_2'") == [["0"]])
            let twice = Self.error(try await cluster.query("CREATE DATASHARE \(share)"))
            #expect(twice?.value("C") == "42710" && twice?.message == "datashare \"\(share)\" already exists" && twice?.value("W") == nil)
            let privilege = Self.error(try await cluster.query("GRANT SHARE ON DATASHARE \(share) TO NAMESPACE '\(consumer)'"))
            #expect(privilege?.value("C") == "0LP01" && privilege?.message == "invalid privilege type SHARE for datashare")

            // Revoked, the workgroup no longer sees it; then the database and the datashare go.
            #expect(try await Self.tags(cluster, "REVOKE USAGE ON DATASHARE \(share) FROM NAMESPACE '\(consumer)'") == ["REVOKE"])
            #expect(try await Front.rows(workgroup, shares) == [])
            #expect(try await Self.tags(workgroup, "DROP DATABASE \(database)") == ["DROP DATABASE"])
            #expect(try await Self.tags(cluster, "DROP DATASHARE \(share)") == ["DROP DATASHARE"])
            #expect(try await Front.rows(cluster, shares) == [])
        }
    }

    @Test("An external schema and its tables: CREATE EXTERNAL SCHEMA tagged CREATE SCHEMA, CREATE EXTERNAL TABLE and ALTER TABLE's external clauses only outside a transaction block, SVV_EXTERNAL_* after each, DROP TABLE of an external and a local table together, and DROP SCHEMA … DROP EXTERNAL DATABASE with its notice, its refusal and CASCADE")
    func externalTables() async throws {
        let suffix = Self.suffix()
        let schema = "rs_ext_live_\(suffix)", second = "rs_ext_live_b_\(suffix)", local = "rs_ext_live_l_\(suffix)", catalog = "rs_extdb_\(suffix)"
        try await Self.withAdmins(cleanUp: (workgroup: [], cluster: ["DROP SCHEMA \(schema) CASCADE", "DROP SCHEMA \(second) CASCADE",
                                                                     "DROP SCHEMA \(local) CASCADE", "DROP SCHEMA \(local)_r CASCADE"])) { cluster, _ in
            let role = "arn:aws:iam::123456789012:role/mySpectrumRole"
            #expect(try await Self.tags(cluster, """
                CREATE EXTERNAL SCHEMA \(schema) FROM DATA CATALOG DATABASE '\(catalog)' IAM_ROLE '\(role)' CREATE EXTERNAL DATABASE IF NOT EXISTS
                """) == ["CREATE SCHEMA"])
            let schemas = "SELECT eskind, databasename, esoptions FROM svv_external_schemas WHERE schemaname = '\(schema)'"
            #expect(try await Front.rows(cluster, schemas) == [["1", catalog, #"{"IAM_ROLE":"\#(role)"}"#]])
            // IF NOT EXISTS over a schema that's there changes nothing.
            #expect(try await Self.tags(cluster, "CREATE EXTERNAL SCHEMA IF NOT EXISTS \(schema) FROM DATA CATALOG DATABASE 'elsewhere' IAM_ROLE default")
                    == ["CREATE SCHEMA"])
            #expect(try await Front.rows(cluster, schemas) == [["1", catalog, #"{"IAM_ROLE":"\#(role)"}"#]])

            let create = """
                CREATE EXTERNAL TABLE \(schema).sales (salesid integer, pricepaid decimal(8,2), saletime timestamp)
                PARTITIONED BY (saledate date)
                ROW FORMAT DELIMITED FIELDS TERMINATED BY '|'
                STORED AS TEXTFILE
                LOCATION 's3://amzn-s3-demo-bucket/tickit/spectrum/sales/'
                TABLE PROPERTIES ('numRows'='172000')
                """
            let inBlock = try await Self.errorInBlock(cluster, create)
            #expect(inBlock?.value("C") == "25001" && inBlock?.message == "CREATE EXTERNAL TABLE cannot run inside a transaction block")
            #expect(try await Self.tags(cluster, create) == ["CREATE EXTERNAL TABLE"])
            let table = "SELECT location, input_format, serialization_lib, serde_parameters, parameters FROM svv_external_tables WHERE schemaname = '\(schema)'"
            #expect(try await Front.rows(cluster, table) == [["s3://amzn-s3-demo-bucket/tickit/spectrum/sales/", "org.apache.hadoop.mapred.TextInputFormat",
                                                              "org.apache.hadoop.hive.serde2.lazy.LazySimpleSerDe", #"{"field.delim":"|"}"#,
                                                              #"{"numRows":"172000"}"#]])
            #expect(try await Front.rows(cluster, """
                SELECT columnname, external_type, columnnum, part_key FROM svv_external_columns WHERE schemaname = '\(schema)' ORDER BY columnnum
                """) == [["salesid", "integer", "1", "0"], ["pricepaid", "decimal(8,2)", "2", "0"], ["saletime", "timestamp", "3", "0"], ["saledate", "date", "4", "1"]])
            let duplicate = Self.error(try await cluster.query(create))
            #expect(duplicate?.value("C") == "42P07" && duplicate?.message == "relation \"sales\" already exists" && duplicate?.value("W") == nil)

            // Partitions, as the ALTER TABLE page adds, moves and drops them.
            #expect(try await Self.tags(cluster, """
                alter table \(schema).sales add if not exists
                partition(saledate='2008-01-01') location 's3://amzn-s3-demo-bucket/tickit/spectrum/sales_partition/saledate=2008-01/'
                partition(saledate='2008-02-01') location 's3://amzn-s3-demo-bucket/tickit/spectrum/sales_partition/saledate=2008-02/'
                """) == ["ALTER TABLE"])
            let partitions = #"SELECT "values", location FROM svv_external_partitions WHERE schemaname = '\#(schema)' ORDER BY 1"#
            #expect(try await Front.rows(cluster, partitions) == [
                [#"["2008-01-01"]"#, "s3://amzn-s3-demo-bucket/tickit/spectrum/sales_partition/saledate=2008-01/"],
                [#"["2008-02-01"]"#, "s3://amzn-s3-demo-bucket/tickit/spectrum/sales_partition/saledate=2008-02/"],
            ])
            let existing = Self.error(try await cluster.query("ALTER TABLE \(schema).sales ADD PARTITION (saledate='2008-01-01') LOCATION 's3://b/x/'"))
            #expect(existing?.value("C") == "42710" && existing?.value("W") == nil)
            #expect(try await Self.tags(cluster, "ALTER TABLE \(schema).sales PARTITION (saledate='2008-01-01') SET LOCATION 's3://b/new/'") == ["ALTER TABLE"])
            #expect(try await Self.tags(cluster, "ALTER TABLE \(schema).sales DROP PARTITION (saledate='2008-02-01')") == ["ALTER TABLE"])
            #expect(try await Front.rows(cluster, partitions) == [[#"["2008-01-01"]"#, "s3://b/new/"]])

            // The table's format, location and properties.
            let alterInBlock = try await Self.errorInBlock(cluster, "ALTER TABLE \(schema).sales SET FILE FORMAT PARQUET")
            #expect(alterInBlock?.value("C") == "25001" && alterInBlock?.message == "ALTER EXTERNAL TABLE cannot run inside a transaction block")
            #expect(try await Self.tags(cluster, "ALTER TABLE \(schema).sales SET FILE FORMAT PARQUET") == ["ALTER TABLE"])
            #expect(try await Self.tags(cluster, "ALTER TABLE \(schema).sales SET LOCATION 's3://b/sales/'") == ["ALTER TABLE"])
            #expect(try await Self.tags(cluster, "ALTER TABLE \(schema).sales SET TABLE PROPERTIES ('numRows'='170000')") == ["ALTER TABLE"])
            #expect(try await Front.rows(cluster, table) == [["s3://b/sales/", "org.apache.hadoop.hive.ql.io.parquet.MapredParquetInputFormat",
                                                              "org.apache.hadoop.hive.ql.io.parquet.serde.ParquetHiveSerDe", #"{"field.delim":"|"}"#,
                                                              #"{"numRows":"170000"}"#]])

            // DROP TABLE of the external table and a local one together, outside a transaction block only.
            #expect(try await Self.tags(cluster, "CREATE SCHEMA \(local); CREATE TABLE \(local).t (a integer)") == ["CREATE SCHEMA", "CREATE TABLE"])
            let dropInBlock = try await Self.errorInBlock(cluster, "DROP TABLE \(schema).sales, \(local).t")
            #expect(dropInBlock?.value("C") == "25001" && dropInBlock?.message == "DROP EXTERNAL TABLE cannot run inside a transaction block")
            #expect(dropInBlock?.value("W") == nil)
            #expect(try await Self.tags(cluster, "DROP TABLE \(schema).sales, \(local).t") == ["DROP TABLE"])
            #expect(try await Front.rows(cluster, "SELECT count(*) FROM svv_external_tables WHERE schemaname = '\(schema)'") == [["0"]])
            #expect(try await Front.rows(cluster, """
                SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname IN ('\(schema)', '\(local)')
                """) == [["0"]])

            // DROP SCHEMA … DROP EXTERNAL DATABASE: refused while another schema's tables use the database, done with CASCADE.
            #expect(try await Self.tags(cluster, "CREATE EXTERNAL SCHEMA \(second) FROM DATA CATALOG DATABASE '\(catalog)' IAM_ROLE default")
                    == ["CREATE SCHEMA"])
            #expect(try await Self.tags(cluster, "CREATE EXTERNAL TABLE \(second).events (id bigint) STORED AS PARQUET LOCATION 's3://b/events/'")
                    == ["CREATE EXTERNAL TABLE"])
            let restricted = Self.error(try await cluster.query("DROP SCHEMA \(schema) DROP EXTERNAL DATABASE"))
            #expect(restricted?.value("C") == "2BP01" && restricted?.message == "cannot drop external database \(catalog) because other objects depend on it")
            #expect(restricted?.value("H") == "Use DROP ... CASCADE to drop the dependent objects too." && restricted?.value("W") == nil)
            #expect(try await Self.tags(cluster, "DROP SCHEMA \(schema) DROP EXTERNAL DATABASE CASCADE") == ["DROP SCHEMA"])
            #expect(try await Front.rows(cluster, "SELECT schemaname FROM svv_external_schemas WHERE schemaname IN ('\(schema)', '\(second)')") == [[second]])
            #expect(try await Front.rows(cluster, "SELECT count(*) FROM svv_external_tables WHERE schemaname = '\(second)'") == [["0"]])
            // A schema over another database of the cluster has no external database: a notice, and the schema goes.
            #expect(try await Self.tags(cluster, "CREATE EXTERNAL SCHEMA \(local)_r FROM REDSHIFT DATABASE 'dev' SCHEMA 'public'") == ["CREATE SCHEMA"])
            let noticed = try await cluster.query("DROP SCHEMA \(local)_r DROP EXTERNAL DATABASE")
            #expect(Self.error(noticed) == nil && noticed.compactMap(\.tag) == ["DROP SCHEMA"])
            #expect(Self.notices(noticed).map(\.message) == ["no external database exists for schema \"\(local)_r\""])
            #expect(Self.notices(noticed).allSatisfy { $0.value("W") == nil })
            #expect(try await Self.tags(cluster, "DROP SCHEMA \(second); DROP SCHEMA \(local)") == ["DROP SCHEMA", "DROP SCHEMA"])
        }
    }

    @Test("DROP TABLE naming schema-qualified tables: ordinary and temporary tables go as PostgreSQL drops them, inside a transaction block too, with its notice for IF EXISTS and its error for a table that isn't there, neither with the stand-in's context")
    func dropTables() async throws {
        let name = "rs_sh_live_t_\(Self.suffix())"
        try await Self.withAdmins(cleanUp: (workgroup: [], cluster: ["DROP TABLE IF EXISTS public.\(name)"])) { cluster, _ in
            #expect(try await Self.tags(cluster, "CREATE TABLE public.\(name) (a integer); CREATE TABLE #\(name) (a integer)") == ["CREATE TABLE", "CREATE TABLE"])
            #expect(try await Self.tags(cluster, "BEGIN; DROP TABLE public.\(name), #\(name); COMMIT") == ["BEGIN", "DROP TABLE", "COMMIT"])
            #expect(try await Front.rows(cluster, "SELECT count(*) FROM pg_class WHERE relname = '\(name)'") == [["0"]])
            let skipped = try await cluster.query("DROP TABLE IF EXISTS public.\(name)")
            #expect(Self.error(skipped) == nil && skipped.compactMap(\.tag) == ["DROP TABLE"])
            #expect(Self.notices(skipped).map(\.message) == ["table \"\(name)\" does not exist, skipping"])
            #expect(Self.notices(skipped).allSatisfy { $0.value("W") == nil })
            let missing = Self.error(try await cluster.query("DROP TABLE public.\(name)"))
            #expect(missing?.value("C") == "42P01" && missing?.message == "table \"\(name)\" does not exist" && missing?.value("W") == nil)
        }
    }
}
