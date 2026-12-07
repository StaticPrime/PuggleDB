import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// Datashares between namespaces and external tables on the live run's server, with the setup's functions called the
/// way the sharing rules call them: a datashare outbound in the namespace that made it and inbound in the one it's
/// granted to, a database made from it, and external tables made, changed and dropped with their external databases.
/// Each test drops what it made, however it ends.
extension RedshiftStandInSetupSQLLiveTests {
    /// The DO block the sharing rules run in a statement's place: `body` between BEGIN and END.
    static func sharingBlock(_ body: String...) -> String {
        "DO " + RedshiftStandInSQLText.dollarQuoted("BEGIN " + body.joined(separator: " ") + " END")
    }

    /// A text value, dollar-quoted as the sharing rules write it (the server reads plain literals with backslash escapes).
    static func text(_ value: String) -> String {
        RedshiftStandInSQLText.dollarQuoted(value)
    }

    /// The error `sql` gets on `link`, or nil when it runs.
    static func refusal(_ sql: String, on link: RedshiftStandInBackendLink) async throws -> RedshiftStandInWireNotice? {
        do {
            _ = try await link.run(sql)
            return nil
        } catch let refusal as RedshiftStandInBackendRefusal {
            return refusal.notice
        }
    }

    /// Every row of `sql`'s last result on `link`.
    static func rows(_ sql: String, on link: RedshiftStandInBackendLink) async throws -> [[String?]] {
        try await link.run(sql).last?.rows ?? []
    }

    /// A connection of its own as `role`, in the namespace given.
    static func session(_ role: Role, namespace: String) async throws -> RedshiftStandInBackendLink {
        let link = try await fixture().open(role)
        do {
            _ = try await link.run("SET pg_standin.namespace TO '\(namespace)'")
        } catch {
            await link.close()
            throw error
        }
        return link
    }

    // MARK: Datashares between namespaces

    @Test("A datashare is outbound in the namespace that made it; granted to another, it's inbound there with its objects and DESC DATASHARE … OF NAMESPACE describes it; a database made from it is recorded there, and only there")
    func datashareNamespaces() async throws {
        let fixture = try Self.fixture()
        let share = "sql_share_" + fixture.suffix, schema = "sql_share_s_" + fixture.suffix, database = "sql_share_db_" + fixture.suffix
        let producer = "5f0c1a6e-1111-4111-8111-000000000001", consumer = "5f0c1a6e-2222-4222-8222-000000000002"
        let account = fixture.configuration.account
        let producing = try await Self.session(.admin, namespace: producer)
        let consuming: RedshiftStandInBackendLink, user: RedshiftStandInBackendLink
        do {
            consuming = try await Self.session(.admin, namespace: consumer)
        } catch {
            await producing.close()
            throw error
        }
        do {
            user = try await Self.session(.user, namespace: consumer)
        } catch {
            await producing.close()
            await consuming.close()
            throw error
        }
        func cleanUp() async {
            for link in [producing, consuming, user] { await link.close() }
            _ = try? await Self.rows("""
                SELECT pg_standin.drop_datashare('\(share)') FROM pg_standin.datashares WHERE share_name = '\(share)';
                DROP SCHEMA IF EXISTS \(schema) CASCADE
                """, as: .admin)
        }
        do {
            _ = try await producing.run("CREATE SCHEMA \(schema); CREATE TABLE \(schema).orders (id int)")
            _ = try await producing.run(Self.sharingBlock(
                "PERFORM pg_standin.create_datashare(\(Self.text(share)), false);",
                "PERFORM pg_standin.alter_datashare(\(Self.text(share)), \(Self.text(#"{"action":"add","object_type":"schema","objects":["\#(schema)"]}"#)));",
                "PERFORM pg_standin.alter_datashare(\(Self.text(share)), \(Self.text(#"{"action":"add","object_type":"table","objects":["\"\#(schema)\".\"orders\""]}"#)));",
                // A namespace's GUID in any case.
                "PERFORM pg_standin.grant_datashare(\(Self.text(share)), 'USAGE', 'namespace', \(Self.text(consumer.uppercased())), true);"))

            let shares = "SELECT share_type, producer_account, producer_namespace, consumer_database FROM svv_datashares WHERE share_name = '\(share)'"
            #expect(try await Self.rows(shares, on: producing) == [["OUTBOUND", account, producer, nil]])
            #expect(try await Self.rows(shares, on: consuming) == [["INBOUND", account, producer, nil]])
            let objects = "SELECT share_type, object_type, object_name FROM svv_datashare_objects WHERE share_name = '\(share)' ORDER BY 2, 3"
            #expect(try await Self.rows(objects, on: producing) == [["OUTBOUND", "schema", schema], ["OUTBOUND", "table", schema + ".orders"]])
            #expect(try await Self.rows(objects, on: consuming) == [["INBOUND", "schema", schema], ["INBOUND", "table", schema + ".orders"]])
            // A user granted ALTER on it sees its objects without USAGE on their schema.
            _ = try await producing.run("SELECT pg_standin.grant_datashare('\(share)', 'ALTER', 'user', '\(fixture.other)', true)")
            let other = try await Self.session(.other, namespace: producer)
            let seen: [[String?]]
            do {
                seen = try await Self.rows(objects, on: other)
            } catch {
                await other.close()
                throw error
            }
            await other.close()
            #expect(seen == [["OUTBOUND", "schema", schema], ["OUTBOUND", "table", schema + ".orders"]])
            let consumers = "SELECT consumer_namespace FROM svv_datashare_consumers WHERE share_name = '\(share)'"
            #expect(try await Self.rows(consumers, on: producing) == [[consumer]])
            #expect(try await Self.rows(consumers, on: consuming) == [])

            // DESC DATASHARE: the share this namespace makes without OF, the one another namespace grants it with OF.
            func describe(_ account: String?, _ namespace: String?) -> String {
                "SELECT share_type, object_type, object_name FROM pg_standin.desc_datashare('\(share)', "
                    + (account.map { "'\($0)'" } ?? "NULL") + ", " + (namespace.map { "'\($0)'" } ?? "NULL") + ")"
            }
            let inbound: [[String?]] = [["INBOUND", "schema", schema], ["INBOUND", "table", schema + ".orders"]]
            #expect(try await Self.rows(describe(nil, producer.uppercased()), on: consuming) == inbound)
            #expect(try await Self.rows(describe(account, producer), on: consuming) == inbound)
            #expect(try await Self.rows(describe(nil, nil), on: producing) == [["OUTBOUND", "schema", schema], ["OUTBOUND", "table", schema + ".orders"]])
            for (account, namespace) in [(nil, nil), ("000000000000", producer), (nil, consumer)] as [(String?, String?)] {
                let refusal = try await Self.refusal(describe(account, namespace), on: consuming)
                #expect(refusal?.value("C") == "42704" && refusal?.message == "datashare \"\(share)\" does not exist", "\(account ?? "-") \(namespace ?? "-")")
            }

            // A database from it: in the namespace it's granted to, of this account, under a name that isn't taken, by a
            // superuser or a user with CREATEDB.
            func make(_ name: String, _ account: String?, _ namespace: String) -> String {
                "SELECT pg_standin.create_datashare_database('\(name)', '\(share)', " + (account.map { "'\($0)'" } ?? "NULL") + ", '\(namespace)', false)"
            }
            for (sql, link) in [(make(database, nil, consumer), consuming), (make(database, nil, producer), producing),
                                (make(database, "000000000000", producer), consuming)] {
                let refusal = try await Self.refusal(sql, on: link)
                #expect(refusal?.value("C") == "42704" && refusal?.message == "datashare \"\(share)\" does not exist", "\(sql)")
            }
            let taken = try await Self.refusal(make(fixture.database, nil, producer), on: consuming)
            #expect(taken?.value("C") == "42P04" && taken?.message == "database \"\(fixture.database)\" already exists")
            let denied = try await Self.refusal(make(database, nil, producer), on: user)
            #expect(denied?.value("C") == "42501" && denied?.message == "permission denied to create database")
            _ = try await consuming.run(make(database, account, producer.uppercased()))
            #expect(try await Self.value("SELECT consumer_database FROM pg_standin.datashare_consumers WHERE share_name = '\(share)'", as: .superuser)
                    == database)
            // SVV_DATASHARES names the database once it's there (the front makes it after the function has run).
            #expect(try await Self.rows(shares, on: consuming) == [["INBOUND", account, producer, nil]])
            // One database to a datashare: while the one made from it is there, another is refused.
            _ = try await Self.rows("UPDATE pg_standin.datashare_consumers SET consumer_database = '\(fixture.database)' WHERE share_name = '\(share)'",
                                    as: .superuser)
            #expect(try await Self.rows(shares, on: consuming) == [["INBOUND", account, producer, fixture.database]])
            let second = try await Self.refusal(make(database, nil, producer), on: consuming)
            #expect(second?.value("C") == "42710" && second?.message == "datashare \"\(share)\" already has a consumer database \"\(fixture.database)\"")

            // Revoked, it's gone from the consumer's namespace.
            _ = try await producing.run("SELECT pg_standin.grant_datashare('\(share)', 'USAGE', 'namespace', '\(consumer)', false)")
            #expect(try await Self.rows(shares, on: consuming) == [])
            #expect(try await Self.rows(shares, on: producing) == [["OUTBOUND", account, producer, nil]])
        } catch {
            await cleanUp()
            throw error
        }
        await cleanUp()
    }

    // MARK: External tables

    @Test("An external table keeps its columns, partition columns, SERDEPROPERTIES and properties; ALTER TABLE's clauses change its location, format, properties and partitions; only its schema's owner or a superuser makes or changes one")
    func externalTables() async throws {
        let fixture = try Self.fixture()
        let schema = "sql_ext_" + fixture.suffix, catalog = "sql_extdb_" + fixture.suffix
        func create(_ table: String, _ definition: String) -> String {
            "SELECT pg_standin.create_external_table('\(schema)', '\(table)', \(Self.text(definition)))"
        }
        func alter(_ change: String, table: String = "sales") -> String {
            "SELECT pg_standin.alter_external_table('\(schema)', '\(table)', \(Self.text(change)))"
        }
        let definition = #"{"columns":[{"name":"salesid","type":"integer"},{"name":"pricepaid","type":"decimal(8,2)"}],"#
            + #""input_format":"org.apache.hadoop.mapred.TextInputFormat","location":"s3://amzn-s3-demo-bucket/tickit/spectrum/sales/","#
            + #""output_format":"org.apache.hadoop.hive.ql.io.HiveIgnoreKeyTextOutputFormat","parameters":{"numRows":"172000"},"#
            + #""partition_columns":[{"name":"saledate","type":"date"},{"name":"eventid","type":"int"}],"serde_parameters":{"field.delim":"|"},"#
            + #""serialization_lib":"org.apache.hadoop.hive.serde2.lazy.LazySimpleSerDe"}"#
        do {
            _ = try await Self.rows("GRANT CREATE ON DATABASE \(fixture.database) TO \(fixture.user)", as: .superuser)
            _ = try await Self.rows(Self.sharingBlock(#"CREATE SCHEMA "\#(schema)";"#,
                                                      "PERFORM pg_standin.register_external_schema('\(schema)', 'DATA CATALOG', '\(catalog)', '{}');"))
            _ = try await Self.rows(create("sales", definition))
            let table = "SELECT location, input_format, output_format, serialization_lib, serde_parameters, parameters FROM svv_external_tables "
                + "WHERE schemaname = '\(schema)' AND tablename = 'sales'"
            #expect(try await Self.rows(table) == [["s3://amzn-s3-demo-bucket/tickit/spectrum/sales/", "org.apache.hadoop.mapred.TextInputFormat",
                                                    "org.apache.hadoop.hive.ql.io.HiveIgnoreKeyTextOutputFormat", "org.apache.hadoop.hive.serde2.lazy.LazySimpleSerDe",
                                                    #"{"field.delim":"|"}"#, #"{"numRows":"172000"}"#]])
            #expect(try await Self.rows("""
                SELECT columnname, external_type, columnnum, part_key FROM svv_external_columns
                 WHERE schemaname = '\(schema)' AND tablename = 'sales' ORDER BY columnnum
                """) == [["salesid", "integer", "1", "0"], ["pricepaid", "decimal(8,2)", "2", "0"], ["saledate", "date", "3", "1"], ["eventid", "int", "4", "2"]])

            // A name taken by an external table or a table, a schema that isn't external, a user who doesn't own the schema.
            _ = try await Self.rows("CREATE TABLE \(schema).local_t (a int)")
            for name in ["sales", "local_t"] {
                let taken = try await Self.refusal(create(name, definition))
                #expect(taken?.value("C") == "42P07" && taken?.message == "relation \"\(name)\" already exists")
            }
            let local = try await Self.refusal("SELECT pg_standin.create_external_table('public', 'x', '{}')")
            #expect(local?.value("C") == "3F000" && local?.message == "external schema \"public\" does not exist")
            let other = try await Self.refusal(create("other_t", definition), as: .other)
            #expect(other?.value("C") == "42501" && other?.message == "must be owner of schema \(schema)")
            _ = try await Self.rows(create("admin_t", #"{"columns":[{"name":"a","type":"int"}]}"#), as: .admin)

            // The table's location, file format and properties (set over the ones it has).
            _ = try await Self.rows(alter(#"{"location":"s3://b/sales/"}"#))
            _ = try await Self.rows(alter(#"{"file_format":"PARQUET","input_format":"I","output_format":"O","serialization_lib":"S"}"#))
            _ = try await Self.rows(alter(#"{"parameters":{"numRows":"170000","skip.header.line.count":"1"}}"#))
            #expect(try await Self.rows(table) == [["s3://b/sales/", "I", "O", "S", #"{"field.delim":"|"}"#,
                                                    #"{"numRows":"170000","skip.header.line.count":"1"}"#]])

            // Partitions: added with the table's formats as they are then, each once unless IF NOT EXISTS, moved, dropped.
            let add = #"{"add_partitions":[{"location":"s3://b/2008-01/","values":[["saledate","2008-01-01"],["eventid","7"]]},"#
                + #"{"location":"s3://b/2008-02/","values":[["eventid","8"],["saledate","2008-02-01"]]}],"if_not_exists":false}"#
            _ = try await Self.rows(alter(add))
            let partitions = """
                SELECT "values", location, input_format, serialization_lib, serde_parameters, compressed, parameters FROM svv_external_partitions
                 WHERE schemaname = '\(schema)' AND tablename = 'sales' ORDER BY 1
                """
            #expect(try await Self.rows(partitions) == [[#"["2008-01-01","7"]"#, "s3://b/2008-01/", "I", "S", #"{"field.delim":"|"}"#, "0", "{}"],
                                                         [#"["2008-02-01","8"]"#, "s3://b/2008-02/", "I", "S", #"{"field.delim":"|"}"#, "0", "{}"]])
            let again = try await Self.refusal(alter(add))
            #expect(again?.value("C") == "42710" && again?.message == #"partition ["2008-01-01", "7"] of \#(schema).sales already exists"#)
            _ = try await Self.rows(alter(add.replacingOccurrences(of: #""if_not_exists":false"#, with: #""if_not_exists":true"#)))
            _ = try await Self.rows(alter(#"{"partition":[["eventid","7"],["saledate","2008-01-01"]],"partition_location":"s3://b/moved/"}"#))
            _ = try await Self.rows(alter(#"{"drop_partition":[["saledate","2008-02-01"],["eventid","8"]]}"#))
            #expect(try await Self.rows(partitions) == [[#"["2008-01-01","7"]"#, "s3://b/moved/", "I", "S", #"{"field.delim":"|"}"#, "0", "{}"]])

            // A partition named wrongly, a table without partitions or that isn't there, a user who doesn't own the schema.
            for (change, table, code, message) in [
                (#"{"drop_partition":[["saledate","2008-02-01"],["eventid","8"]]}"#, "sales", "42704",
                 #"partition ["2008-02-01", "8"] of \#(schema).sales does not exist"#),
                (#"{"drop_partition":[["salesid","1"],["eventid","8"]]}"#, "sales", "42703", "column \"salesid\" is not a partition column of \(schema).sales"),
                (#"{"drop_partition":[["eventid","1"],["eventid","2"]]}"#, "sales", "42601", "partition column \"eventid\" specified more than once"),
                (#"{"drop_partition":[["eventid","1"]]}"#, "sales", "42601",
                 "a partition of \(schema).sales needs a value for each partition column: saledate, eventid"),
                (#"{"drop_partition":[["a","1"]]}"#, "admin_t", "42809", "table \"\(schema).admin_t\" is not partitioned"),
                (#"{"location":"s3://b/"}"#, "nothing", "42P01", "relation \"\(schema).nothing\" does not exist"),
            ] {
                let refusal = try await Self.refusal(alter(change, table: table))
                #expect(refusal?.value("C") == code && refusal?.message == message, "\(change)")
            }
            #expect(try await Self.refusal(alter(#"{"location":"s3://b/"}"#), as: .other)?.value("C") == "42501")
        } catch {
            _ = try? await Self.rows("DROP SCHEMA IF EXISTS \(schema) CASCADE", as: .admin)
            throw error
        }
        _ = try await Self.rows("DROP SCHEMA \(schema) CASCADE")
        #expect(try await Self.value("SELECT count(*) FROM svv_external_tables WHERE schemaname = '\(schema)'") == "0")
    }

    @Test("DROP TABLE the sharing rules' way drops external tables with local ones in one statement, outside a transaction block, by their schema's owner; DROP SCHEMA … DROP EXTERNAL DATABASE drops the tables of every schema over that database, needing CASCADE when there are any, and refuses a Hive metastore's")
    func externalDrops() async throws {
        let fixture = try Self.fixture()
        // Names in the order the views sort them.
        let first = "sql_extd_a_" + fixture.suffix, second = "sql_extd_b_" + fixture.suffix, hive = "sql_extd_h_" + fixture.suffix
        let catalog = "sql_extdbd_" + fixture.suffix
        func register(_ schema: String, _ source: String) -> String {
            Self.sharingBlock(#"CREATE SCHEMA "\#(schema)";"#, "PERFORM pg_standin.register_external_schema('\(schema)', '\(source)', '\(catalog)', '{}');")
        }
        func table(_ name: String, in schema: String) -> String {
            "SELECT pg_standin.create_external_table('\(schema)', '\(name)', \(Self.text(#"{"columns":[{"name":"a","type":"int"}]}"#)))"
        }
        func drop(_ tables: [(schema: String, table: String)], inBlock: Bool) -> String {
            let names = tables.map { #"["\#($0.schema)","\#($0.table)"]"# }.joined(separator: ",")
            return Self.sharingBlock("PERFORM pg_standin.drop_external_tables(\(Self.text(#"{"tables":[\#(names)]}"#)), \(inBlock));",
                                     "DROP TABLE " + tables.map { #""\#($0.schema)"."\#($0.table)""# }.joined(separator: ", ") + ";")
        }
        func dropDatabases(_ schemas: [String], cascade: Bool) -> String {
            let names = schemas.map { #""\#($0)""# }.joined(separator: ",")
            return Self.sharingBlock("PERFORM pg_standin.drop_external_databases(\(Self.text(#"{"schemas":[\#(names)]}"#)), \(cascade));",
                                     "DROP SCHEMA " + schemas.map { #""\#($0)""# }.joined(separator: ", ") + (cascade ? " CASCADE;" : ";"))
        }
        let tables = "SELECT schemaname, tablename FROM svv_external_tables WHERE schemaname IN ('\(first)', '\(second)') ORDER BY 1, 2"
        do {
            _ = try await Self.rows("GRANT CREATE ON DATABASE \(fixture.database) TO \(fixture.user)", as: .superuser)
            _ = try await Self.rows(register(first, "DATA CATALOG") + "; " + register(second, "DATA CATALOG") + "; CREATE TABLE \(first).local_t (a int)")
            _ = try await Self.rows(table("one", in: first) + "; " + table("two", in: first) + "; " + table("three", in: second))

            // Inside a transaction block, or by a user who doesn't own the schema: refused, and nothing goes.
            let inBlock = try await Self.refusal(drop([(first, "one"), (first, "local_t")], inBlock: true))
            #expect(inBlock?.value("C") == "25001" && inBlock?.message == "DROP EXTERNAL TABLE cannot run inside a transaction block")
            let other = try await Self.refusal(drop([(first, "one")], inBlock: false), as: .other)
            #expect(other?.value("C") == "42501" && other?.message == "must be owner of relation one")
            let kept = try await Self.rows(tables)
            #expect(kept == [[first, "one"], [first, "two"], [second, "three"]])

            // The schema's owner drops an external table and a table together; nothing of the external one is left.
            _ = try await Self.rows(drop([(first, "one"), (first, "local_t")], inBlock: false))
            let left = try await Self.rows(tables)
            #expect(left == [[first, "two"], [second, "three"]])
            #expect(try await Self.value("SELECT count(*) FROM pg_class WHERE relnamespace = '\(first)'::regnamespace") == "0")
            // A name that's neither is the DROP TABLE's to report.
            #expect(try await Self.refusal(drop([(first, "nothing")], inBlock: false))?.value("C") == "42P01")

            // The external database: refused while tables use it, unless CASCADE, which drops every schema's tables over it.
            let restricted = try await Self.refusal(dropDatabases([first], cascade: false))
            #expect(restricted?.value("C") == "2BP01" && restricted?.message == "cannot drop external database \(catalog) because other objects depend on it")
            #expect(restricted?.value("H") == "Use DROP ... CASCADE to drop the dependent objects too.")
            _ = try await Self.rows(register(hive, "HIVE METASTORE"))
            let metastore = try await Self.refusal(dropDatabases([hive], cascade: true))
            #expect(metastore?.value("C") == "0A000" && metastore?.message == "DROP EXTERNAL DATABASE doesn't support external databases stored in a HIVE metastore")
            _ = try await Self.rows(dropDatabases([first], cascade: true))
            let none = try await Self.rows(tables)
            #expect(none == [])
            let schemas = try await Self.rows("SELECT schemaname FROM svv_external_schemas WHERE schemaname IN ('\(first)', '\(second)', '\(hive)') ORDER BY 1")
            #expect(schemas == [[second], [hive]])
        } catch {
            _ = try? await Self.rows("DROP SCHEMA IF EXISTS \(first), \(second), \(hive) CASCADE", as: .admin)
            throw error
        }
        _ = try await Self.rows("DROP SCHEMA \(second), \(hive) CASCADE")
    }
}
