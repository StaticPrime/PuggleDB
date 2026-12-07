import Foundation
import Testing
@testable import PuggleDBKit

/// Redshift's explorer tree against canned replies: the databases, schemas, folders, tables, views, routines, columns
/// and keys each level reads, the cluster or workgroup after the databases, and Find in Explorer's results with the
/// ids the tree gives them.
@Suite("Redshift explorer tree")
struct RedshiftExplorerTreeTests {
    typealias Canned = RedshiftCatalogCanned

    /// A Redshift session signed in with `profile` that answers as `scripted` does.
    final class ProfiledSession: RedshiftSession, @unchecked Sendable {
        let scripted: ScriptedRelationalSession
        let profile: RedshiftProfile

        init(_ scripted: ScriptedRelationalSession, profile: RedshiftProfile) {
            self.scripted = scripted
            self.profile = profile
        }

        var kind: DatabaseKind { scripted.kind }
        var dialect: any RelationalDialect { scripted.dialect }
        var serverDescription: String { scripted.serverDescription }
        var serverVersion: String { scripted.serverVersion }
        var user: String { scripted.user }
        var isReadOnly: Bool { scripted.isReadOnly }
        var defaultDatabase: String { scripted.defaultDatabase }
        func databases() async throws -> [RelationalDatabase] { try await scripted.databases() }
        func execute(_ sql: String, parameters: [RelationalParameter], in database: String, options: RelationalExecuteOptions) async throws
            -> [RelationalResult] {
            try await scripted.execute(sql, parameters: parameters, in: database, options: options)
        }
        func run(_ sql: String, parameters: [RelationalParameter], in database: String, options: RelationalExecuteOptions)
            -> AsyncThrowingStream<RelationalEvent, any Error> {
            scripted.run(sql, parameters: parameters, in: database, options: options)
        }
        func withConnection<T: Sendable>(to database: String, _ body: @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
            try await scripted.withConnection(to: database, body)
        }
        func openConnection(to database: String) async throws -> any RelationalConnection { try await scripted.openConnection(to: database) }
        func openRedshiftConnection(to database: String) async throws -> any RedshiftConnection { throw CancellationError() }
        func disconnect() async { await scripted.disconnect() }
    }

    @Test("The roots: Databases, the Sharing area's Datashares, then the cluster or workgroup the session signed in to, read from its profile without SQL")
    func roots() async throws {
        let tree = RedshiftExplorerTree()
        let scripted = Canned.session([:])
        #expect(try await tree.roots(session: scripted).map(\.id) == ["databases", RedshiftSharingExplorer.folder.id])

        let cluster = ProfiledSession(scripted, profile: RedshiftProfile(host: "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com"))
        let clusterRoots = try await tree.roots(session: cluster)
        #expect(clusterRoots.map(\.id) == ["databases", "datashares", "cluster"] && clusterRoots.map(\.kind) == ["databases", "datashares", "cluster"])
        #expect(clusterRoots[2].title == "Cluster" && clusterRoots[2].detail == "examplecluster" && clusterRoots[2].symbol == "server.rack")
        #expect(!clusterRoots[2].isExpandable && clusterRoots[2].database == nil && clusterRoots[2].target == nil)

        let workgroup = ProfiledSession(scripted, profile: RedshiftProfile(deployment: .serverless, workgroupName: "analytics"))
        let workgroupRoots = try await tree.roots(session: workgroup)
        #expect(workgroupRoots.map(\.id) == ["databases", "datashares", "workgroup"] && workgroupRoots[2].title == "Workgroup")
        #expect(workgroupRoots[2].detail == "analytics" && workgroupRoots[2].symbol == "cloud" && !workgroupRoots[2].isExpandable)
        #expect(RedshiftExplorerTree.branches.contains { $0.handles(RedshiftSharingExplorer.folder) }
            && !RedshiftExplorerTree.branches.contains { $0.handles(clusterRoots[0]) || $0.handles(clusterRoots[2]) })
        let unnamed = try await tree.roots(session: ProfiledSession(scripted, profile: RedshiftProfile(host: "127.0.0.1")))
        #expect(unnamed.last?.kind == "cluster" && unnamed.last?.detail == nil)
        #expect(scripted.sentSQL.isEmpty)
    }

    @Test("Each level reads what it shows: databases, schemas with their types, folders, tables and views, routines, columns and keys")
    func levels() async throws {
        let sql = RedshiftCatalogSQL()
        let session = Canned.session(byDatabase: [
            "dev": [
                "SHOW DATABASES": Canned.show(Canned.databaseColumns, [
                    ["database_name": "sales_share", "database_owner": "100", "database_type": "shared"],
                    ["database_name": "dev", "database_owner": "1", "database_type": "local"],
                ]),
                "SHOW SCHEMAS FROM DATABASE dev": Canned.show(Canned.schemaColumns, [
                    ["database_name": "dev", "schema_name": "pg_catalog", "schema_owner": "1", "schema_type": "local"],
                    ["database_name": "dev", "schema_name": "spectrum", "schema_owner": "100", "schema_type": "external", "source_database": "events"],
                    ["database_name": "dev", "schema_name": "public", "schema_owner": "1", "schema_type": "local"],
                ]) + [.message(Canned.warning("Couldn't read the datashare's schemas."))],
                "SHOW TABLES FROM SCHEMA dev.public": Canned.show(Canned.tableColumns, [
                    Canned.table("sales", ["dist_style": "KEY"]),
                    Canned.table("scratch", type: "TABLE", subtype: "TEMPORARY TABLE"),
                    Canned.table("clicks", type: "EXTERNAL TABLE", subtype: ""),
                    Canned.table("v1", type: "VIEW", subtype: "REGULAR VIEW"),
                    Canned.table("lbv", type: "VIEW", subtype: "LATE BINDING VIEW"),
                    Canned.table("mv", type: "VIEW", subtype: "MATERIALIZED VIEW"),
                    Canned.table("mv_tbl__mv__0"),
                ]),
                "SHOW FUNCTIONS FROM SCHEMA dev.public": Canned.show(Canned.functionColumns, [
                    ["database_name": "dev", "schema_name": "public", "function_name": "f_add", "argument_list": "integer, integer", "return_type": "integer"],
                ]),
                "SHOW PROCEDURES FROM SCHEMA dev.public": Canned.show(Canned.procedureColumns, [
                    ["database_name": "dev", "schema_name": "public", "procedure_name": "load_sales", "argument_list": "character varying"],
                ]),
                "SHOW COLUMNS FROM TABLE dev.public.sales": Canned.show(Canned.columnColumns, [
                    Canned.column("id", 1, "bigint", ["column_default": "\"identity\"(1234, 0, '1,1'::text)", "is_nullable": "NO"]),
                    Canned.column("listid", 2, "integer", ["dist_key": "true"]),
                    Canned.column("dateid", 3, "smallint", ["sort_key": "1", "encoding": "raw"]),
                ]),
                "SHOW CONSTRAINTS PRIMARY KEYS FROM TABLE dev.public.sales": Canned.show(Canned.primaryKeyColumns, [
                    ["database_name": "dev", "schema_name": "public", "table_name": "sales", "pk_name": "sales_pkey", "column_name": "id", "key_seq": "1"],
                ]),
                "SHOW CONSTRAINTS FOREIGN KEYS FROM TABLE dev.public.sales": Canned.show(Canned.foreignKeyColumns, []),
                RedshiftCatalogStatements.catalogConstraints(schema: "public", table: "sales", sql: sql): Canned.show(
                    ["constraint_name", "constraint_type", "definition"], [
                        ["constraint_name": "sales_listid_key", "constraint_type": "u", "definition": "UNIQUE (listid)"],
                    ]),
                RedshiftCatalogStatements.materializedViews(database: "dev", schema: "public", name: nil, sql: sql): Canned.show(Canned.materializedViewColumns, [
                    ["database_name": "dev", "schema_name": "public", "user_name": "awsuser", "name": "mv", "is_stale": "t", "state": "1"],
                ]),
            ],
        ])
        let tree = RedshiftExplorerTree()
        let root = try #require(try await tree.roots(session: session).first)
        #expect(root.kind == "databases" && root.title == "Databases" && root.isExpandable)

        let databases = try await tree.children(of: root, session: session)
        #expect(databases.map(\.id) == ["databases/database:dev", "databases/database:sales_share"])
        #expect(databases.map { $0.values["type"] } == ["local", "shared"] && databases.map(\.kind) == ["database", "database"])
        #expect(databases[0].badges.map(\.text) == ["Current"] && databases[1].badges.map(\.text) == ["Datashare"])
        #expect(databases[0].database == "dev" && databases[0].target == .other(kind: "database", database: "dev", schema: nil, name: "dev", parent: nil))

        let schemas = try await tree.children(of: databases[0], session: session)
        #expect(schemas.map(\.title) == ["public", "spectrum", "pg_catalog", "Couldn't read the datashare's schemas."])
        #expect(schemas.map(\.kind) == ["schema", "schema", "schema", "notice"])
        #expect(schemas.prefix(3).map { $0.values["type"] } == ["local", "external", "local"])
        #expect(schemas[1].badges.map(\.text) == ["External"] && schemas[1].detail == "events" && schemas[2].badges.map(\.text) == ["System"])
        #expect(schemas[0].target == .schema(database: "dev", name: "public") && schemas[3].target == nil && !schemas[3].isExpandable)

        let publicFolders = try await tree.children(of: schemas[0], session: session)
        #expect(publicFolders.map(\.kind) == ["tables", "views", "functions", "procedures"])
        #expect(publicFolders[0].id == "databases/database:dev/schema:public/tables" && publicFolders[0].values["schema"] == "public")
        #expect(try await tree.children(of: schemas[1], session: session).map(\.kind) == ["tables"])

        let tables = try await tree.children(of: publicFolders[0], session: session)
        #expect(tables.map(\.title) == ["clicks", "sales", "scratch"] && tables.allSatisfy { $0.kind == "table" })
        func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: "dev", schema: "public", name: name) }
        #expect(tables[0].target == .object(ref("clicks"), .externalTable) && tables[0].badges.map(\.text) == ["External"])
        #expect(tables[1].target == .object(ref("sales"), .table) && tables[1].detail == "KEY" && tables[1].object == ref("sales"))
        #expect(tables[2].badges.map(\.text) == ["Temporary"] && tables[1].id == "databases/database:dev/schema:public/tables/table:sales")

        let views = try await tree.children(of: publicFolders[1], session: session)
        #expect(views.map(\.title) == ["lbv", "mv", "v1"] && views.allSatisfy { $0.kind == "view" })
        #expect(views[0].badges.map(\.text) == ["Late-Binding"] && views[1].badges.map(\.text) == ["Materialized", "Stale"])
        #expect(views[1].target == .object(ref("mv"), .materializedView) && views[2].target == .object(ref("v1"), .view))

        let functions = try await tree.children(of: publicFolders[2], session: session)
        #expect(functions.map(\.title) == ["f_add(integer, integer)"] && functions[0].kind == "function" && functions[0].detail == "integer")
        let procedures = try await tree.children(of: publicFolders[3], session: session)
        #expect(procedures.map(\.title) == ["load_sales(character varying)"] && procedures[0].kind == "procedure")
        #expect(session.sentSQL.filter { $0.hasPrefix("SHOW FUNCTIONS") || $0.hasPrefix("SHOW PROCEDURES") }
            == ["SHOW FUNCTIONS FROM SCHEMA dev.public", "SHOW PROCEDURES FROM SCHEMA dev.public"])

        #expect(try await tree.children(of: tables[1], session: session).map(\.kind) == ["columns", "keys"])
        #expect(try await tree.children(of: tables[0], session: session).map(\.kind) == ["columns"])
        #expect(try await tree.children(of: views[0], session: session).map(\.kind) == ["columns"])

        let salesFolders = try await tree.children(of: tables[1], session: session)
        let columns = try await tree.children(of: salesFolders[0], session: session)
        #expect(columns.map(\.title) == ["id", "listid", "dateid"] && columns.allSatisfy { $0.kind == "column" && $0.object == ref("sales") })
        #expect(columns[0].badges.map(\.text) == ["Identity"] && columns[0].detail == "bigint, not null" && columns[0].values["identity"] == "IDENTITY(1, 1)")
        #expect(columns[1].badges.map(\.text) == ["Dist Key"] && columns[2].badges.map(\.text) == ["Sort Key 1"] && columns[2].values["encoding"] == "raw")
        #expect(columns[0].id == "databases/database:dev/schema:public/tables/table:sales/columns/column:id")

        let keys = try await tree.children(of: salesFolders[1], session: session)
        #expect(keys.map(\.kind) == ["primaryKey", "uniqueKey"] && keys.map(\.title) == ["sales_pkey", "sales_listid_key"])
        #expect(keys[0].target == .other(kind: "primaryKey", database: "dev", schema: "public", name: "sales_pkey", parent: ref("sales")))
        #expect(!session.sentSQL.contains { $0.contains("EXPORTED") })
    }

    @Test("Find in Explorer: databases, schemas, tables and views whose names match, with the ids the tree gives them")
    func search() async throws {
        let pattern = "'%sal%'"
        let session = Canned.session([
            "SHOW DATABASES": Canned.show(Canned.databaseColumns, [
                ["database_name": "dev", "database_type": "local"], ["database_name": "sales_share", "database_type": "shared"],
            ]),
            "SELECT * FROM svv_all_schemas WHERE schema_name ILIKE \(pattern) ORDER BY database_name, schema_name LIMIT 10": Canned.show(Canned.schemaColumns, [
                ["database_name": "dev", "schema_name": "sales", "schema_type": "local"],
            ]),
            "SELECT * FROM svv_all_tables WHERE table_name ILIKE \(pattern) ORDER BY database_name, schema_name, table_name LIMIT 10": Canned.show(
                ["database_name", "schema_name", "table_name", "table_type"], [
                    ["database_name": "dev", "schema_name": "public", "table_name": "mv_tbl__sales_mv__0", "table_type": "TABLE"],
                    ["database_name": "dev", "schema_name": "public", "table_name": "sales", "table_type": "TABLE"],
                    ["database_name": "dev", "schema_name": "public", "table_name": "sales_v", "table_type": "VIEW"],
                    ["database_name": "dev", "schema_name": "spectrum", "table_name": "sales_events", "table_type": "EXTERNAL TABLE"],
                ]),
        ])
        let found = try await RedshiftExplorerTree().search("sal", session: session, limit: 10)
        #expect(found.map(\.id) == [
            "databases/database:sales_share",
            "databases/database:dev/schema:sales",
            "databases/database:dev/schema:public/tables/table:sales",
            "databases/database:dev/schema:public/views/view:sales_v",
            "databases/database:dev/schema:spectrum/tables/table:sales_events",
        ])
        #expect(found[4].target == .object(RelationalObjectRef(database: "dev", schema: "spectrum", name: "sales_events"), .externalTable))
        #expect(RedshiftExplorerTree.ancestorIDs(of: found[2].id) == ["databases", "databases/database:dev", "databases/database:dev/schema:public",
                                                                       "databases/database:dev/schema:public/tables"])
        let sent = session.sentSQL.count
        #expect(try await RedshiftExplorerTree().search("SAL", session: session, limit: 1).map(\.id) == ["databases/database:sales_share"])
        #expect(session.sentSQL.dropFirst(sent) == ["SHOW DATABASES"])
        #expect(try await RedshiftExplorerTree().search("  ", session: session, limit: 10).isEmpty)
    }

    @Test("Ids escape what would split a path, and search patterns take * and % as any run")
    func idsAndPatterns() {
        #expect(RedshiftExplorerTree.escape("a/b.c:d%") == "a%2Fb%2Ec%3Ad%25" && RedshiftExplorerTree.escape("café") == "caf%C3%A9")
        #expect(RedshiftExplorerTree.likePattern("a_b*c") == "'%a\\\\_b%c%'" && RedshiftExplorerTree.likePattern("it's") == "'%it''s%'")
        #expect(RedshiftExplorerTree.matches("Sales_Share", "sal*sh") && !RedshiftExplorerTree.matches("dev", "sal"))
        #expect(RedshiftExplorerKind.allCases.filter(\.isFolder) == [.databases, .tables, .views, .functions, .procedures, .columns, .keys])
    }
}
