import Foundation
import Testing
@testable import PuggleDBKit

/// The explorer tree against a scripted server: the top folders (and the Cluster on Aurora), databases with the
/// system’s shown or not, each folder’s nodes and labels, Aurora’s instances from the topology, search results that land
/// where the tree puts them, and listing errors in sentences.
@Suite("MySQL explorer tree", .timeLimit(.minutes(1)))
struct MySQLExplorerTreeTests {
    typealias Fake = MySQLCatalogFake

    static let showAll = MySQLExplorerOptions(showsAllDatabases: true, showsSystemDatabases: true)

    func tree(_ server: MySQLServerInfo? = Fake.mysql80, options: MySQLExplorerOptions = MySQLExplorerOptions()) -> MySQLExplorerTree {
        MySQLExplorerTree(server: server, options: options)
    }

    static let databaseRows = Fake.table([
        ["name": "information_schema", "character_set": "utf8mb3", "collation": "utf8mb3_general_ci", "encryption": "N"],
        ["name": "mysql", "character_set": "utf8mb4", "collation": "utf8mb4_0900_ai_ci", "encryption": "N"],
        ["name": "shop", "character_set": "utf8mb4", "collation": "utf8mb4_0900_ai_ci", "encryption": "N"],
    ])

    static var shopNode: RelationalExplorerNode { MySQLExplorerNodes.database("shop", system: false, showsAllDatabases: true) }

    // MARK: Roots and databases

    @Test("MySQL’s top folders are Databases, Users and Roles, and Aurora adds its Cluster named from the profile or the endpoint: catches a Cluster node on plain MySQL")
    func roots() async throws {
        let plain = try await tree().roots(session: Fake.session(rules: []))
        #expect(plain.map(\.id) == ["databases", "users", "roles"])
        var profile = MySQLProfile(name: "Aurora", kind: .auroraMySQL, host: "puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com")
        profile.aws?.clusterIdentifier = nil
        let session = CatalogMySQLSession(base: Fake.session(server: Fake.aurora3, rules: []), profile: profile, server: Fake.aurora3)
        let aurora = try await tree(Fake.aurora3).roots(session: session)
        #expect(aurora.map(\.kind) == ["databases", "users", "roles", "cluster"])
        #expect(aurora.last?.title == "puggledb-test" && aurora.last?.detail == "Aurora MySQL 3.10.2" && aurora.last?.isExpandable == true)
        profile.aws?.clusterIdentifier = "prod-cluster"
        let named = CatalogMySQLSession(base: Fake.session(server: Fake.aurora3, rules: []), profile: profile, server: Fake.aurora3)
        #expect(try await tree(Fake.aurora3).roots(session: named).last?.title == "prod-cluster")
    }

    @Test("System databases stay hidden unless asked for, then sit in a System Databases folder; a one-database profile lists only it: catches mysql shown to everyone")
    func databases() async throws {
        let session = Fake.session(rules: [.init("FROM information_schema.SCHEMATA", Self.databaseRows)])
        let databases = MySQLExplorerNodes.databasesFolder
        let hidden = try await tree().children(of: databases, session: session)
        #expect(hidden.map(\.title) == ["shop"] && hidden[0].id == "databases/database:shop" && hidden[0].detail == "utf8mb4_0900_ai_ci")
        #expect(hidden[0].target == .other(kind: "database", database: "shop", schema: nil, name: "shop", parent: nil) && hidden[0].database == "shop")
        let shown = try await tree(options: Self.showAll).children(of: databases, session: session)
        #expect(shown.map(\.kind) == ["systemDatabases", "database"])
        let system = try await tree(options: Self.showAll).children(of: shown[0], session: session)
        #expect(system.map(\.id) == ["databases/systemDatabases/database:information_schema", "databases/systemDatabases/database:mysql"])
        let one = try await tree(options: MySQLExplorerOptions(showsAllDatabases: false, database: "mysql")).children(of: databases, session: session)
        #expect(one.map(\.id) == ["databases/database:mysql"])
    }

    @Test("A database’s folders are Tables, Views, Stored Procedures, Functions and Events, badged when the scheduler is off: catches events shown as if they ran")
    func databaseFolders() async throws {
        let off = Fake.session(rules: [.init("@@event_scheduler", Fake.table([["event_scheduler": "OFF"]]))])
        let folders = try await tree().children(of: Self.shopNode, session: off)
        #expect(folders.map(\.kind) == ["tables", "views", "storedProcedures", "functions", "events"])
        #expect(folders.map(\.id).first == "databases/database:shop/tables" && folders.allSatisfy { $0.database == "shop" })
        #expect(folders.last?.badges == [RelationalExplorerBadge("Scheduler off", style: .warning)])
        let on = Fake.session(rules: [.init("@@event_scheduler", Fake.table([["event_scheduler": "ON"]]))])
        #expect(try await tree().children(of: Self.shopNode, session: on).last?.badges == [])
    }

    // MARK: Tables and their parts

    static func tablesSession() -> ScriptedRelationalSession {
        Fake.session(rules: [.init("TABLE_TYPE IN ('BASE TABLE')", Fake.table([
            Fake.object("orders", rows: "1234"), Fake.object("archive", engine: "MyISAM", rows: "1"), Fake.object("events_2026", options: "partitioned"),
        ])), .init("TABLE_TYPE IN ('VIEW', 'SYSTEM VIEW')", Fake.table([Fake.object("v_orders", type: "VIEW")]))])
    }

    @Test("Tables show their row estimates, engines other than InnoDB and partitioning; their folders follow: catches a Partitions folder on every table, or Checks before 8.0.16")
    func tables() async throws {
        let folder = MySQLExplorerNodes.folder(.tables, under: Self.shopNode)
        let tables = try await tree().children(of: folder, session: Self.tablesSession())
        #expect(tables.map(\.id) == ["databases/database:shop/tables/table:orders", "databases/database:shop/tables/table:archive",
                                     "databases/database:shop/tables/table:events_2026"])
        #expect(tables[0].detail == "~1,234 rows" && tables[0].object == RelationalObjectRef(database: "shop", schema: "", name: "orders"))
        #expect(tables[0].target == .object(RelationalObjectRef(database: "shop", schema: "", name: "orders"), .table))
        #expect(tables[1].badges == [RelationalExplorerBadge("MyISAM")] && tables[2].badges == [RelationalExplorerBadge("Partitioned")])
        #expect(try await tree().children(of: tables[0], session: Self.tablesSession()).map(\.kind) == ["columns", "indexes", "foreignKeys", "checks", "triggers"])
        #expect(try await tree().children(of: tables[2], session: Self.tablesSession()).map(\.kind).last == "partitions")
        #expect(!(try await tree(Fake.server("8.0.15")).children(of: tables[0], session: Self.tablesSession()).map(\.kind).contains("checks")))
        let views = try await tree().children(of: MySQLExplorerNodes.folder(.views, under: Self.shopNode), session: Self.tablesSession())
        #expect(views.first?.kind == "view" && views.first?.detail == nil)
        #expect(try await tree().children(of: views[0], session: Self.tablesSession()).map(\.kind) == ["columns"])
    }

    static var ordersNode: RelationalExplorerNode {
        MySQLExplorerNodes.object(RelationalObject(ref: MySQLCatalogReaderTests.orders, kind: .table), under: shopNode, engine: "InnoDB")
    }

    @Test("Columns, indexes, foreign keys, checks and triggers read with their details, badges and targets: catches an invisible index shown as one in use")
    func tableParts() async throws {
        let session = Fake.session(rules: MySQLCatalogReaderTests.detailRules())
        let tree = tree()
        let folders = try await tree.children(of: Self.ordersNode, session: session)
        let columns = try await tree.children(of: folders[0], session: session)
        #expect(columns.first?.detail == "PK, bigint unsigned, not null, auto_increment" && columns.first?.symbol == "key.fill")
        #expect(columns.first { $0.title == "customer_id" }?.detail == "FK, int, null")
        #expect(columns.first { $0.title == "secret" }?.badges == [RelationalExplorerBadge("Invisible")])
        #expect(columns.first { $0.title == "total" }?.badges == [RelationalExplorerBadge("Generated", style: .info)])
        #expect(columns.first?.target == .other(kind: "column", database: "shop", schema: nil, name: "id", parent: MySQLCatalogReaderTests.orders))
        let indexes = try await tree.children(of: folders[1], session: session)
        #expect(indexes.first?.title == "PRIMARY" && indexes.first?.detail == "Primary · id")
        #expect(indexes.first { $0.title == "idx_name" }?.detail == "name(10) DESC, price")
        #expect(indexes.first { $0.title == "idx_hidden" }?.isDimmed == true)
        #expect(indexes.first { $0.title == "uq_fn" }?.detail == "Unique · (abs(`price`))")
        let keys = try await tree.children(of: folders[2], session: session)
        #expect(keys.map(\.detail) == ["(customer_id) → customers(id) · on delete set null, on update cascade"])
        #expect(keys.first?.target == .other(kind: "foreignKey", database: "shop", schema: nil, name: "fk_customer", parent: MySQLCatalogReaderTests.orders))
        let checks = try await tree.children(of: folders[3], session: session)
        #expect(checks.first { $0.title == "chk_off" }?.badges == [RelationalExplorerBadge("Not enforced")])
        let triggers = try await tree.children(of: folders[4], session: session)
        #expect(triggers.map(\.detail) == ["BEFORE INSERT"] && triggers.first?.target == .trigger(MySQLCatalogReaderTests.orders, "trg_bi"))
    }

    // MARK: Routines and events

    @Test("Procedures and functions show their arguments and results, and expand to their parameters with a return value last: catches OUT parameters shown as IN")
    func routines() async throws {
        let session = Fake.session(rules: [
            .init("FROM information_schema.ROUTINES", respond: { sql, _ in
                if sql.contains("ROUTINE_TYPE = 'FUNCTION'") {
                    return Fake.table([["name": "f_double", "routine_type": "FUNCTION", "returns": "int", "definer": "admin@%", "security_type": "DEFINER"]])
                }
                return Fake.table([["name": "p_kids", "routine_type": "PROCEDURE", "returns": nil, "definer": "admin@%", "security_type": "INVOKER"]])
            }),
            .init("FROM information_schema.PARAMETERS", Fake.table([
                ["routine": "f_double", "routine_type": "FUNCTION", "position": "0", "mode": nil, "name": nil, "type": "int"],
                ["routine": "f_double", "routine_type": "FUNCTION", "position": "1", "mode": "IN", "name": "x", "type": "int"],
                ["routine": "p_kids", "routine_type": "PROCEDURE", "position": "1", "mode": "IN", "name": "pid", "type": "int"],
                ["routine": "p_kids", "routine_type": "PROCEDURE", "position": "2", "mode": "OUT", "name": "n", "type": "bigint"],
            ])),
        ])
        let procedures = try await tree().children(of: MySQLExplorerNodes.folder(.storedProcedures, under: Self.shopNode), session: session)
        #expect(procedures.map(\.id) == ["databases/database:shop/storedProcedures/storedProcedure:p_kids"])
        #expect(procedures.first?.detail == "(IN pid int, OUT n bigint)")
        let parameters = try await tree().children(of: try #require(procedures.first), session: session)
        #expect(parameters.map(\.detail) == ["IN · int", "OUT · bigint"])
        let functions = try await tree().children(of: MySQLExplorerNodes.folder(.functions, under: Self.shopNode), session: session)
        #expect(functions.first?.detail == "(x int) → int")
        let functionParts = try await tree().children(of: try #require(functions.first), session: session)
        #expect(functionParts.map(\.kind) == ["parameter", "returnValue"] && functionParts.last?.detail == "int")
    }

    @Test("Events show their schedules, and disabled ones are dimmed and badged: catches a disabled event that looks like it runs")
    func events() async throws {
        let session = Fake.session(rules: [.init("FROM information_schema.EVENTS", Fake.table([
            ["name": "cleanup", "definer": "admin@%", "time_zone": "SYSTEM", "event_type": "RECURRING", "execute_at": nil, "interval_value": "1",
             "interval_field": "DAY", "starts": nil, "ends": nil, "status": "DISABLED", "on_completion": "PRESERVE", "comment": "", "body": "SELECT 1",
             "last_executed": nil, "sql_mode": ""],
        ]))])
        let events = try await tree().children(of: MySQLExplorerNodes.folder(.events, under: Self.shopNode), session: session)
        #expect(events.first?.detail == "Every 1 day" && events.first?.isDimmed == true && events.first?.badges == [RelationalExplorerBadge("Disabled")])
        #expect(events.first?.target == .other(kind: "event", database: "shop", schema: nil, name: "cleanup", parent: nil))
    }

    // MARK: Accounts

    @Test("Without a MySQL session the users and roles are read from the mysql schema, roles told apart and MySQL’s own accounts hidden: catches a role listed as a locked user")
    func accounts() async throws {
        let session = Fake.session(rules: [.init("FROM mysql.user", Fake.table([
            ["user": "admin", "host": "%", "account_locked": "N", "password_expired": "N", "plugin": "mysql_native_password", "empty_password": "0", "is_granted": "0"],
            ["user": "mysql.sys", "host": "localhost", "account_locked": "Y", "password_expired": "N", "plugin": "caching_sha2_password", "empty_password": "0",
             "is_granted": "0"],
            ["user": "app_read", "host": "%", "account_locked": "Y", "password_expired": "Y", "plugin": "caching_sha2_password", "empty_password": "1", "is_granted": "0"],
            ["user": "old", "host": "%", "account_locked": "Y", "password_expired": "N", "plugin": "caching_sha2_password", "empty_password": "0", "is_granted": "0"],
        ]))])
        let users = try await tree().children(of: MySQLExplorerNodes.folder(.users, under: nil), session: session)
        #expect(users.map(\.title) == ["admin@%", "old@%"] && users[1].isDimmed && users[1].badges == [RelationalExplorerBadge("Locked", style: .warning)])
        #expect(users[0].target == .other(kind: "user", database: nil, schema: nil, name: "`admin`@`%`", parent: nil) && users[0].id == "users/user:admin.%25")
        let roles = try await tree().children(of: MySQLExplorerNodes.folder(.roles, under: nil), session: session)
        #expect(roles.map(\.title) == ["app_read@%"])
        let withSystem = try await tree(options: Self.showAll).children(of: MySQLExplorerNodes.folder(.users, under: nil), session: session)
        #expect(withSystem.map(\.title).contains("mysql.sys@localhost"))
    }

    // MARK: The Aurora cluster

    @Test("The Cluster lists the instances the reached one sees, the writer badged, the one reached marked, readers with their lag, a silent one dimmed: catches a reader shown as the writer")
    func cluster() async throws {
        let now = Date()
        let info = AuroraInstanceInfo(auroraVersion: "3.10.2", serverID: "instance-2", isWriter: false, topology: [
            AuroraReplicaStatus(serverID: "instance-1", sessionID: AuroraReplicaStatus.writerSessionID, cpuPercent: 12.4, lastUpdate: now),
            AuroraReplicaStatus(serverID: "instance-2", sessionID: "a1b2", replicaLagMs: 19.6, cpuPercent: 3, lastUpdate: now),
            AuroraReplicaStatus(serverID: "instance-3", sessionID: "c3d4", replicaLagMs: 11, lastUpdate: now.addingTimeInterval(-900)),
        ], readAt: now)
        let session = CatalogMySQLSession(base: Fake.session(server: Fake.aurora3, rules: []), server: Fake.aurora3, aurora: info)
        let cluster = MySQLExplorerNodes.folder(.cluster, under: nil, title: "puggledb-test")
        let instances = try await tree(Fake.aurora3).children(of: cluster, session: session)
        #expect(instances.map(\.title) == ["instance-1", "instance-2", "instance-3"])
        #expect(instances[0].badges == [RelationalExplorerBadge("Writer", style: .accent)] && instances[0].detail == "CPU 12%")
        #expect(instances[1].badges == [RelationalExplorerBadge("Reader", style: .info), RelationalExplorerBadge("Connected")])
        #expect(instances[1].detail == "lag 20 ms · CPU 3%" && instances[1].values["role"] == "reader")
        #expect(instances[2].isDimmed && instances[2].badges.contains(RelationalExplorerBadge("Not reporting", style: .warning)))
        #expect(instances[0].id == "cluster/instance:instance-1")
    }

    @Test("A Cluster read before the topology asks for it, and a single instance without one lists itself: catches an empty Cluster after a failover")
    func clusterRefresh() async throws {
        let refreshed = AuroraInstanceInfo(auroraVersion: "3.10.2", serverID: "instance-1", isWriter: true)
        let session = CatalogMySQLSession(base: Fake.session(server: Fake.aurora3, rules: []), server: Fake.aurora3, refreshed: refreshed)
        let instances = try await tree(Fake.aurora3).children(of: MySQLExplorerNodes.folder(.cluster, under: nil), session: session)
        #expect(session.refreshCount == 1)
        #expect(instances.map(\.title) == ["instance-1"] && instances[0].badges == [RelationalExplorerBadge("Writer", style: .accent), RelationalExplorerBadge("Connected")])
    }

    // MARK: Search

    @Test("Search finds databases, tables, routines, events, triggers and columns with the tree’s own ids, case ignored, system databases left out, at most the limit: catches a search result that can’t be revealed")
    func search() async throws {
        let session = Fake.session(rules: [
            .init("information_schema.SCHEMATA", Fake.table([["db": "orderly", "collation": "utf8mb4_0900_ai_ci"]])),
            .init("information_schema.ROUTINES", Fake.table([["db": "shop", "name": "order_total", "routine_type": "FUNCTION"]])),
            .init("information_schema.EVENTS", Fake.table([["db": "shop", "name": "order_purge", "status": "DISABLED"]])),
            .init("information_schema.TRIGGERS", Fake.table([["db": "shop", "name": "order_audit", "table_name": "orders", "timing": "AFTER", "event": "UPDATE"]])),
            .init("FROM information_schema.COLUMNS AS c", Fake.table([["db": "shop", "table_name": "lines", "name": "order_id", "column_type": "int",
                                                                      "position": "2", "table_type": "BASE TABLE"]])),
            .init("FROM information_schema.TABLES WHERE LOWER(TABLE_NAME)", Fake.table([["db": "shop", "name": "orders", "table_type": "BASE TABLE",
                                                                                         "engine": "InnoDB", "row_count": "5", "create_options": "",
                                                                                         "comment": ""]])),
        ])
        let found = try await tree().search("ORDER", session: session, limit: 10)
        #expect(found.map(\.kind) == ["database", "table", "function", "event", "trigger", "column"])
        let table = try #require(found.first { $0.kind == "table" })
        #expect(table.id == "databases/database:shop/tables/table:orders" && table.detail == "shop")
        #expect(found.first { $0.kind == "function" }?.id == "databases/database:shop/functions/function:order_total")
        #expect(found.first { $0.kind == "trigger" }?.id == "databases/database:shop/tables/table:orders/triggers/trigger:order_audit")
        let column = try #require(found.first { $0.kind == "column" })
        #expect(column.id == "databases/database:shop/tables/table:lines/columns/column:order_id")
        #expect(MySQLExplorerTree.ancestorIDs(of: column.id) == ["databases", "databases/database:shop", "databases/database:shop/tables",
                                                                 "databases/database:shop/tables/table:lines", "databases/database:shop/tables/table:lines/columns"])
        let sent = session.sentSQL
        #expect(sent.allSatisfy { $0.contains("LIKE '%order%' ESCAPE '!'") })
        #expect(sent.first?.contains("SCHEMA_NAME NOT IN ('information_schema', 'mysql', 'performance_schema', 'sys')") == true)
        #expect(sent.first?.hasSuffix("LIMIT 10") == true)
        let limited = try await tree().search("order", session: session, limit: 2)
        #expect(limited.count == 2)
        #expect(try await tree().search("   ", session: session, limit: 5).isEmpty)
    }

    // MARK: Errors

    @Test("A folder the server won’t list throws a sentence that says what was being listed: catches a raw access-denied error in the sidebar")
    func listingErrors() async throws {
        let session = Fake.session(rules: [.init("FROM information_schema.EVENTS", Fake.error(1142, "SELECT command denied to user 'jane'@'%'", sqlState: "42000"))])
        do {
            _ = try await tree().children(of: MySQLExplorerNodes.folder(.events, under: Self.shopNode), session: session)
            Issue.record("A refused listing read as an empty folder.")
        } catch let error as MySQLCatalogError {
            #expect(error.message.hasPrefix("PuggleDB couldn’t list the events: SELECT command denied"))
        }
    }
}
