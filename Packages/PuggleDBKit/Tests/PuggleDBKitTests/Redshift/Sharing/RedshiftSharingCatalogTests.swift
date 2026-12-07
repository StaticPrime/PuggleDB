import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift sharing reads")
struct RedshiftSharingCatalogTests {
    static let namespace = "13b8833d-17c6-4f16-8fe4-1a018f5ed00d"

    static func session(_ respond: @escaping ScriptedRelationalSession.Responder) -> ScriptedRelationalSession {
        ScriptedRelationalSession(kind: .redshift, dialect: RedshiftDialect(), serverDescription: "Amazon Redshift 1.0.77467", serverVersion: "1.0.77467",
                                  user: "puggle", defaultDatabase: "dev", databases: [RelationalDatabase(name: "dev")], respond: respond)
    }

    static func warning(_ text: String) -> RelationalEvent {
        .message(RelationalMessage(severity: .warning, code: "01000", message: text))
    }

    @Test("A datashare's warnings come back beside the rows Redshift could read, each once, and nothing else is sent: catches a datashare problem dropped because it wasn't an error")
    func warnings() async throws {
        let session = Self.session { sql, _, database in
            #expect(database == "dev")
            guard sql == RedshiftDatashares.listSQL else { return [.message(Scripted.error("Not scripted: \(sql)"))] }
            return [Self.warning("Datashare marketing from namespace 9f… is unavailable."), .message(RelationalMessage(severity: .info, message: "INFO: done"))]
                + Scripted.resultSet(["share_name", "share_type", "producer_namespace"], [["salesshare", "OUTBOUND", Self.namespace]])
                + [Self.warning("Datashare marketing from namespace 9f… is unavailable.")]
        }
        let read = try await RedshiftSharingCatalog(session: session, database: "dev").datashares()
        #expect(read.value.map(\.name) == ["salesshare"])
        #expect(read.warnings == ["Datashare marketing from namespace 9f… is unavailable."])
        #expect(session.sentSQL == [RedshiftDatashares.listSQL])
    }

    @Test("An error is thrown in Redshift's words: catches a refused read shown as an empty list")
    func errors() async throws {
        let session = Self.session { _, _, _ in
            [.message(RelationalMessage(severity: .error, code: "42501", message: "permission denied for relation svv_external_schemas"))]
        }
        let error = await #expect(throws: RelationalStatementError.self) { try await RedshiftSharingCatalog(session: session, database: "dev").externalSchemas() }
        #expect(error?.localizedDescription == "permission denied for relation svv_external_schemas")
    }

    @Test("Partitions read their whole locations from SHOW EXTERNAL TABLE … PARTITION only when one may be cut: catches a second query billed on Serverless when none was needed")
    func partitions() async throws {
        let table = RelationalObjectRef(database: "dev", schema: "spectrum", name: "sales_part")
        let long = "s3://bucket/" + String(repeating: "a", count: 140) + "/saledate=2008-01/"
        let cut = String(long.prefix(128))
        let show = """
            CREATE EXTERNAL TABLE spectrum.sales_part (salesid int)
            PARTITIONED BY (saledate char(10))
            STORED AS PARQUET
            LOCATION 's3://bucket/';
            ALTER TABLE spectrum.sales_part ADD IF NOT EXISTS PARTITION (saledate='2008-01') LOCATION '\(long)';
            ALTER TABLE spectrum.sales_part ADD IF NOT EXISTS PARTITION (saledate='2008-02') LOCATION 's3://bucket/saledate=2008-02/';
            """
        var locations = [["2008-01", cut], ["2008-02", "s3://bucket/saledate=2008-02/"]]
        let replies: @Sendable ([[String]]) -> ScriptedRelationalSession = { rows in
            Self.session { sql, _, _ in
                switch sql {
                case RedshiftExternalTables.partitionsSQL(of: table):
                    return Scripted.resultSet(["schemaname", "tablename", "values", "location"],
                                              rows.map { row -> RelationalRow in ["spectrum", "sales_part", "[\"\(row[0])\"]", row[1]] })
                case RedshiftExternalTables.showPartitionsSQL(of: table):
                    return [Self.warning("Partition list read from the catalog.")] + Scripted.resultSet(["ddl"], [[show]])
                default:
                    return [.message(Scripted.error("Not scripted: \(sql)"))]
                }
            }
        }
        let session = replies(locations)
        let read = try await RedshiftSharingCatalog(session: session, database: "dev").partitions(of: table)
        #expect(read.value.map(\.location) == [long, "s3://bucket/saledate=2008-02/"])
        #expect(read.warnings == ["Partition list read from the catalog."])
        #expect(session.sentSQL == [RedshiftExternalTables.partitionsSQL(of: table), "SHOW EXTERNAL TABLE spectrum.sales_part PARTITION"])
        locations[0][1] = "s3://bucket/saledate=2008-01/"
        let short = replies(locations)
        let shortRead = try await RedshiftSharingCatalog(session: short, database: "dev").partitions(of: table)
        #expect(shortRead.value.map(\.values) == [["2008-01"], ["2008-02"]] && shortRead.warnings.isEmpty)
        #expect(short.sentSQL == [RedshiftExternalTables.partitionsSQL(of: table)])
    }

    @Test("The namespace, external schemas, tables, columns, objects and consumers are each one query in the connection's database: catches a read sent to another database")
    func reads() async throws {
        let table = RelationalObjectRef(database: "dev", schema: "spectrum", name: "sales")
        let share = RedshiftDatashareInfo(name: "salesshare", direction: .outbound, producerNamespace: Self.namespace)
        let session = Self.session { sql, _, _ in
            switch sql {
            case RedshiftDatashares.namespaceSQL: return Scripted.resultSet(["current_namespace"], [[Self.namespace]])
            case RedshiftDatashares.usersSQL: return Scripted.resultSet(["usesysid", "usename"], [["100", "puggle_admin"]])
            case RedshiftExternalSchemas.listSQL: return Scripted.resultSet(["schemaname", "eskind", "databasename"], [["spectrum", "1", "spectrumdb"]])
            case RedshiftExternalSchemas.databasesSQL: return Scripted.resultSet(["databasename", "eskind"], [["spectrumdb", "1"]])
            case RedshiftExternalTables.listSQL(schema: "spectrum"): return Scripted.resultSet(["schemaname", "tablename"], [["spectrum", "sales"]])
            case RedshiftExternalTables.columnsSQL(of: table): return Scripted.resultSet(["columnname", "external_type", "columnnum", "part_key"], [["salesid", "int", "1", "0"]])
            case RedshiftDatashares.objectsSQL(share: "salesshare"):
                return Scripted.resultSet(["share_type", "share_name", "object_type", "object_name"], [["OUTBOUND", "salesshare", "table", "public.sales"]])
            case RedshiftDatashares.describeSQL(share): return Scripted.resultSet(["share_type", "share_name", "object_type", "object_name"], [["OUTBOUND", "salesshare", "TABLE", "public.sales"]])
            case RedshiftDatashares.consumersSQL(share: "salesshare"):
                return Scripted.resultSet(["share_name", "consumer_account", "consumer_namespace", "share_date"], [["salesshare", "123456789012", Self.namespace, "2020-10-23"]])
            case RedshiftDatashares.showSQL(like: "sales%"): return Scripted.resultSet(["share_name", "share_type"], [["salesshare", "outbound"]])
            default: return [.message(Scripted.error("Not scripted: \(sql)"))]
            }
        }
        let catalog = RedshiftSharingCatalog(session: session, database: "dev")
        #expect(try await catalog.namespace() == Self.namespace)
        #expect(try await catalog.userNames() == [100: "puggle_admin"])
        #expect(try await catalog.externalSchemas().value.map(\.name) == ["spectrum"])
        #expect(try await catalog.externalDatabases().value.map(\.name) == ["spectrumdb"])
        #expect(try await catalog.externalTables(inSchema: "spectrum").value.map(\.ref) == [table])
        #expect(try await catalog.externalColumns(of: table).value.map(\.name) == ["salesid"])
        #expect(try await catalog.objects(of: share).value.map(\.name) == ["public.sales"])
        #expect(try await catalog.describe(share).value.map(\.kind) == [.table])
        #expect(try await catalog.consumers(of: "salesshare").value.map(\.namespace) == [Self.namespace])
        #expect(try await catalog.shownDatashares(like: "sales%").value.map(\.direction) == [.outbound])
        #expect(session.calls.allSatisfy { $0.database == "dev" && !$0.isDedicated })
        #expect(session.calls.count == 10)
    }

    @Test("Names typed for something new fold only ASCII letters, unless the session keeps case; names Redshift gave are quoted as they are: catches Ünal folded to ünal")
    func names() {
        #expect(RedshiftSharingNames.newName("  Sales Share ") == "sales share")
        #expect(RedshiftSharingNames.newName("Ünal") == "Ünal")
        #expect(RedshiftSharingNames.newName("Sales", dialect: RedshiftDialect(isCaseSensitiveIdentifier: true)) == "Sales")
        #expect(RedshiftSharingNames.quoted("sales share") == "\"sales share\"")
        #expect(RedshiftSharingNames.qualified(schema: "public", name: "Order Lines") == "public.\"Order Lines\"")
        #expect(RedshiftSharingNames.problem("a\u{7}b", naming: "the datashare") == "The name of the datashare has a control character in it.")
        #expect(RedshiftSharingWarnings.warnings(in: [RelationalMessage(severity: .notice, message: "schema \"x\" already exists, skipping", detail: " ")]) == ["schema \"x\" already exists, skipping"])
        #expect(RedshiftSharingWarnings.warnings(in: [RelationalMessage(severity: .warning, message: "the producer is paused", detail: "Its objects are as they were."),
                                                      RelationalMessage(severity: .warning, message: "Read again.", detail: "Then wait.")])
                == ["the producer is paused. Its objects are as they were.", "Read again. Then wait."])
        #expect(RedshiftSharingChange(statements: ["A", "B"]).script == "A;\n\nB;")
    }
}
