import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift datashares")
struct RedshiftDatashareTests {
    static let namespace = "13b8833d-17c6-4f16-8fe4-1a018f5ed00d"
    static let other = "a1b2c3d4-0000-4f16-8fe4-1a018f5ed00d"

    @Test("Making a datashare adds its schema before its tables and grants it to its consumer, a note for each statement: catches a table added before its schema, which Redshift refuses")
    func create() {
        let change = RedshiftDatashares.create("SalesShare", objects: [.table(schema: "public", name: "tickit_sales_redshift")],
                                               consumers: [.namespace(Self.namespace)], database: "dev")
        #expect(change.statements == [
            "CREATE DATASHARE salesshare",
            "ALTER DATASHARE salesshare ADD SCHEMA public",
            "ALTER DATASHARE salesshare ADD TABLE public.tickit_sales_redshift",
            "GRANT USAGE ON DATASHARE salesshare TO NAMESPACE '\(Self.namespace)'",
        ])
        #expect(!change.runsAlone && !change.isDestructive)
        #expect(change.notes.contains("Makes datashare salesshare, sharing from database dev."))
        #expect(change.notes.contains("Shares schema public with its consumers: namespace \(Self.namespace)."))
        #expect(change.notes.contains("Shares table public.tickit_sales_redshift with its consumers: namespace \(Self.namespace)."))
        #expect(change.notes.contains("Lets namespace \(Self.namespace) make a database from salesshare and read everything it shares."))
        #expect(change.notes.contains("Schema public is shared first: a datashare shares a schema before what’s in it."))
        let open = RedshiftDatashares.create("Open", publiclyAccessible: true, database: "dev")
        #expect(open.statements == ["CREATE DATASHARE \"open\" SET PUBLICACCESSIBLE = TRUE"], "OPEN is reserved, so the folded name is quoted")
        #expect(open.notes == ["Makes datashare open, sharing from database dev. Consumers whose clusters are publicly accessible can use it too."])
        let partners = RedshiftDatashares.create("partners", publiclyAccessible: true, database: "dev")
        #expect(partners.statements == ["CREATE DATASHARE partners SET PUBLICACCESSIBLE = TRUE"])
        #expect(RedshiftDatashares.nameProblem(" ") == "Type a name for the datashare.")
    }

    @Test("Adding groups each kind into one statement, schemas first, and grants procedures: catches a stored procedure sent to ALTER DATASHARE, which shares them only by GRANT")
    func adding() {
        let change = RedshiftDatashares.add([
            .allFunctions(schema: "sales"),
            .table(schema: "public", name: "a"),
            .function(schema: "public", name: "f", arguments: "integer,  character varying "),
            .table(schema: "public", name: "Order Lines"),
            .procedure(schema: "public", name: "refresh", arguments: ""),
            .allTables(schema: "sales"),
            .schema("reports"),
        ], to: "salesshare", sharedSchemas: ["public"])
        #expect(change.statements == [
            "ALTER DATASHARE salesshare ADD SCHEMA sales, reports",
            "ALTER DATASHARE salesshare ADD TABLE public.a, public.\"Order Lines\"",
            "ALTER DATASHARE salesshare ADD FUNCTION public.f(integer, character varying)",
            "ALTER DATASHARE salesshare ADD ALL TABLES IN SCHEMA sales",
            "ALTER DATASHARE salesshare ADD ALL FUNCTIONS IN SCHEMA sales",
            "GRANT EXECUTE ON PROCEDURE public.refresh() TO DATASHARE salesshare",
        ])
        #expect(change.notes.first == "Shares schema sales, schema reports with no one yet: nothing is shared until a consumer is granted the datashare.")
        #expect(change.notes.contains("Schema sales is shared first: a datashare shares a schema before what’s in it."))
        #expect(change.notes.contains("Sharing a schema shares nothing in it by itself: add its tables, views and functions too."))
        let withTables = RedshiftDatashares.add([.schema("sales"), .allTables(schema: "sales")], to: "salesshare", sharedSchemas: [])
        #expect(!withTables.notes.contains("Sharing a schema shares nothing in it by itself: add its tables, views and functions too."))
        #expect(RedshiftDatashareObject.table(schema: "public", name: "").problem == "Choose what’s shared.")
        #expect(RedshiftDatashareObject.function(schema: "public", name: "f", arguments: "integer; DROP TABLE t").problem?.hasPrefix("An argument’s type has") == true)
        #expect(RedshiftDatashareObject.allTables(schema: "public").problem == nil)
    }

    @Test("Removing takes what a schema shares before the schema, and revokes procedures: catches a schema removed while its tables are still shared")
    func removing() {
        let shared = [
            RedshiftDatashareObjectInfo(shareName: "salesshare", type: "schema", name: "public"),
            RedshiftDatashareObjectInfo(shareName: "salesshare", type: "table", name: "public.sales"),
            RedshiftDatashareObjectInfo(shareName: "salesshare", type: "view", name: "public.\"Big Spenders\""),
            RedshiftDatashareObjectInfo(shareName: "salesshare", type: "procedure", name: "public.refresh(integer)"),
            RedshiftDatashareObjectInfo(shareName: "salesshare", type: "table", name: "other.t"),
        ]
        let change = RedshiftDatashares.remove([.schema("public")], from: "salesshare", shared: shared)
        #expect(change.statements == [
            "REVOKE EXECUTE ON PROCEDURE public.refresh(integer) FROM DATASHARE salesshare",
            "ALTER DATASHARE salesshare REMOVE TABLE public.sales, public.\"Big Spenders\"",
            "ALTER DATASHARE salesshare REMOVE SCHEMA public",
        ])
        #expect(change.isDestructive && change.notes.last == "Consumers lose what’s removed at once.")
        #expect(change.notes.contains("Stops sharing table public.sales, table public.Big Spenders."))
    }

    @Test("Settings, grants, revokes and drops say who gains or loses what: catches a cross-account grant reviewed without the authorization it waits for")
    func grantsAndSettings() {
        let open = RedshiftDatashares.setPubliclyAccessible(false, share: "salesshare")
        #expect(open.statements == ["ALTER DATASHARE salesshare SET PUBLICACCESSIBLE = FALSE"] && open.isDestructive)
        let includeNew = RedshiftDatashares.setIncludeNew(true, schema: "public", share: "salesshare")
        #expect(includeNew.statements == ["ALTER DATASHARE salesshare SET INCLUDENEW = TRUE FOR SCHEMA public"])
        #expect(includeNew.notes.contains("Only a superuser can change this."))
        let account = RedshiftDatashares.grantUsage(on: "salesshare", to: .account("123456789012"))
        #expect(account.statements == ["GRANT USAGE ON DATASHARE salesshare TO ACCOUNT '123456789012'"])
        #expect(account.notes.contains { $0.hasPrefix("An administrator of this AWS account authorizes it in the AWS console") })
        #expect(RedshiftDatashares.grantUsage(on: "salesshare", to: .account("123456789012", viaDataCatalog: true)).statements
            == ["GRANT USAGE ON DATASHARE salesshare TO ACCOUNT '123456789012' VIA DATA CATALOG"])
        let revoke = RedshiftDatashares.revokeUsage(on: "salesshare", from: [.namespace(Self.namespace), .account("123456789012")])
        #expect(revoke.statements == ["REVOKE USAGE ON DATASHARE salesshare FROM NAMESPACE '\(Self.namespace)'",
                                      "REVOKE USAGE ON DATASHARE salesshare FROM ACCOUNT '123456789012'"])
        #expect(revoke.isDestructive && revoke.notes[1] == "AWS account 123456789012 loses salesshare at once: databases made from it there stop reading.")
        let drop = RedshiftDatashares.drop("salesshare")
        #expect(drop.statements == ["DROP DATASHARE salesshare"] && drop.isDestructive && drop.notes[0].hasSuffix("This can’t be undone."))
        #expect(RedshiftDatashareConsumer.namespace("13b8833d").problem?.hasPrefix("“13b8833d” isn’t a namespace’s GUID") == true)
        #expect(RedshiftDatashareConsumer.namespace(Self.namespace.uppercased()).problem == nil)
        #expect(RedshiftDatashareConsumer.account("12345678901").problem == "An AWS account number is 12 digits.")
    }

    @Test("A database is made from a datashare of a namespace, in another account or this one, on its own: catches CREATE DATABASE sent inside a transaction, which Redshift refuses")
    func consumerDatabase() {
        let local = RedshiftDatashares.createDatabase("Sales_DB", from: "salesshare", producerNamespace: Self.namespace, withPermissions: true)
        #expect(local.statements == ["CREATE DATABASE sales_db WITH PERMISSIONS FROM DATASHARE salesshare OF NAMESPACE '\(Self.namespace)'"])
        #expect(local.runsAlone && local.notes.contains("Users and roles need USAGE on sales_db and permission on each object in it to read them."))
        let remote = RedshiftDatashares.createDatabase("sales_db", from: "salesshare", producerNamespace: Self.namespace, producerAccount: "123456789012")
        #expect(remote.statements == ["CREATE DATABASE sales_db FROM DATASHARE salesshare OF ACCOUNT '123456789012' NAMESPACE '\(Self.namespace)'"])
        #expect(remote.notes.contains("Anyone granted USAGE on sales_db reads everything in it."))
        #expect(remote.notes.contains("A datashare from another AWS account is associated with this namespace in the AWS console first."))
        #expect(RedshiftDatashares.databaseProblem("sales_db", producerNamespace: "", producerAccount: "") == "Type the producer namespace’s GUID.")
        #expect(RedshiftDatashares.databaseProblem("sales_db", producerNamespace: Self.namespace, producerAccount: "12") == "The producer’s AWS account number is 12 digits.")
        #expect(RedshiftDatashares.databaseProblem("sales_db", producerNamespace: Self.namespace, producerAccount: "") == nil)
    }

    @Test("SVV_DATASHARES and SHOW DATASHARES read alike, whatever case Redshift writes their words in: catches an inbound datashare listed as outbound")
    func readingShares() {
        let svv = RedshiftDatashares.datashares(from: Scripted.result(
            ["share_name", "share_id", "share_owner", "source_database", "consumer_database", "share_type", "createdate", "is_publicaccessible", "share_acl",
             "producer_account", "producer_namespace", "managed_by"], [
                ["salesshare", "3", "100", "dev", nil, "OUTBOUND", "2020-10-23 18:13:59", "f", nil, "123456789012", Self.namespace, nil],
                ["adx_share", "4", "100", "dev", nil, "OUTBOUND", "2021-01-01 00:00:00", "t", nil, "123456789012", Self.namespace, "ADX"],
                ["marketing", nil, nil, nil, "marketing_db", "INBOUND", nil, "False", nil, "210987654321", Self.other, nil],
            ]))
        #expect(svv.map(\.name) == ["adx_share", "salesshare", "marketing"])
        #expect(svv[0].isManagedByDataExchange && svv[0].isPubliclyAccessible && !svv[1].isPubliclyAccessible)
        #expect(svv[1].ownerID == 100 && svv[1].sourceDatabase == "dev" && svv[1].direction == .outbound)
        #expect(svv[2].direction == .inbound && svv[2].consumerDatabase == "marketing_db" && svv[2].producerNamespace == Self.other)
        let shown = RedshiftDatashares.datashares(from: Scripted.result(
            ["share_name", "share_owner", "source_database", "consumer_database", "share_type", "createdate", "is_publicaccessible", "share_acl",
             "producer_account", "producer_namespace"], [
                ["salesshare", "100", "dev", nil, "outbound", "2020-10-23 18:13:59", "True", nil, "123456789012", Self.namespace],
            ]))
        #expect(shown == [RedshiftDatashareInfo(name: "salesshare", direction: .outbound, ownerID: 100, sourceDatabase: "dev", created: "2020-10-23 18:13:59",
                                                isPubliclyAccessible: true, producerAccount: "123456789012", producerNamespace: Self.namespace)])
        #expect(RedshiftDatashares.showSQL() == "SHOW DATASHARES" && RedshiftDatashares.showSQL(like: "sales%") == "SHOW DATASHARES LIKE 'sales%'")
        #expect(RedshiftDatashares.describeSQL(svv[1]) == "DESC DATASHARE salesshare")
        #expect(RedshiftDatashares.describeSQL(svv[2]) == "DESC DATASHARE marketing OF ACCOUNT '210987654321' NAMESPACE '\(Self.other)'")
        #expect(RedshiftDatashares.namespace(from: Scripted.result(["current_namespace"], [[" \(Self.namespace) "]])) == Self.namespace)
        #expect(RedshiftDatashares.userNames(from: Scripted.result(["usesysid", "usename"], [["100", "rdsdb"], ["101", "IAM:alice"]])) == [100: "rdsdb", 101: "IAM:alice"])
    }

    @Test("Shared objects read from SVV_DATASHARE_OBJECTS or DESC DATASHARE, kept to the datashare's producer: catches another producer's datashare of the same name mixed in")
    func readingObjects() {
        let inbound = RedshiftDatashareInfo(name: "marketing", direction: .inbound, producerAccount: "210987654321", producerNamespace: Self.other)
        let result = Scripted.result(["share_type", "share_name", "object_type", "object_name", "producer_account", "producer_namespace", "include_new"], [
            ["INBOUND", "marketing", "table", "public.campaigns", "210987654321", Self.other, nil],
            ["INBOUND", "marketing", "schema", "public", "210987654321", Self.other, "t"],
            ["INBOUND", "marketing", "table", "public.leads", "999999999999", Self.namespace, nil],
            ["OUTBOUND", "marketing", "table", "public.mine", "123456789012", Self.namespace, nil],
            ["INBOUND", "marketing", "late binding view", "public.\"Lead View\"", "210987654321", Self.other, nil],
            ["INBOUND", "marketing", "function", "public.score(integer, double precision)", "210987654321", Self.other, nil],
        ])
        let objects = RedshiftDatashares.objects(from: result, of: inbound)
        #expect(objects.map(\.name) == ["public", "public.\"Lead View\"", "public.campaigns", "public.score(integer, double precision)"])
        #expect(objects[0].kind == .schema && objects[0].includesNew && objects[0].object == .schema("public"))
        #expect(objects[1].kind == .lateBindingView && objects[1].object == .table(schema: "public", name: "Lead View"))
        #expect(objects[3].object == .function(schema: "public", name: "score", arguments: "integer, double precision"))
        #expect(RedshiftDatashareObjectInfo(shareName: "s", type: "function", name: "public.f").object == nil)
        #expect(RedshiftDatashareObjectInfo(shareName: "s", type: "model", name: "public.m").object == nil)
        // DESC DATASHARE writes its words in capitals.
        let described = RedshiftDatashares.objects(from: Scripted.result(["producer_account", "producer_namespace", "share_type", "share_name", "object_type", "object_name", "include_new"], [
            ["123456789012", Self.namespace, "OUTBOUND", "salesshare", "TABLE", "public.tickit_sales_redshift", ""],
        ]))
        #expect(described.first?.kind == .table && described.first?.direction == .outbound)
        #expect(RedshiftDatashares.objectsSQL(share: "it's") == "SELECT * FROM svv_datashare_objects WHERE share_name = 'it''s'")
    }

    @Test("Consumers read from SVV_DATASHARE_CONSUMERS are revoked by account when they're in another one: catches a cross-account consumer revoked by a namespace it was never granted")
    func readingConsumers() {
        let consumers = RedshiftDatashares.consumers(from: Scripted.result(["share_name", "consumer_account", "consumer_namespace", "share_date"], [
            ["salesshare", "123456789012", Self.namespace, "2020-10-23 18:13:59"],
            ["salesshare", "210987654321", Self.other, "2020-10-24 09:00:00"],
            ["salesshare", "210987654322", "", "2020-10-25 09:00:00"],
        ]))
        #expect(consumers.count == 3)
        #expect(consumers[0].consumer(producerAccount: "123456789012") == .namespace(Self.namespace))
        #expect(consumers[1].consumer(producerAccount: "123456789012") == .account("210987654321"))
        #expect(consumers[2].consumer(producerAccount: "") == .account("210987654322"))
        #expect(RedshiftDatashares.consumersSQL(share: "salesshare") == "SELECT * FROM svv_datashare_consumers WHERE share_name = 'salesshare' ORDER BY share_date")
    }
}
