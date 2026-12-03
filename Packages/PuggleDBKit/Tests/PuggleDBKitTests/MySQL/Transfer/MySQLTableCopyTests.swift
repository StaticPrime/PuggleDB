import Foundation
import Testing
@testable import PuggleDBKit

/// MySQL’s table copy, through the shared `RelationalTableCopy`: each table made from `SHOW CREATE TABLE`, its rows bulk
/// loaded, foreign keys among the copied tables added last, and the existing-table policies, renames and refusals.
@Suite("MySQL table copy", .timeLimit(.minutes(1)))
struct MySQLTableCopyTests {
    static let customersDefinition = """
        CREATE TABLE `customers` (
          `id` int NOT NULL AUTO_INCREMENT,
          `name` varchar(40) DEFAULT NULL,
          PRIMARY KEY (`id`)
        ) ENGINE=InnoDB AUTO_INCREMENT=3 DEFAULT CHARSET=utf8mb4
        """
    static let ordersDefinition = """
        CREATE TABLE `orders` (
          `id` int NOT NULL,
          `customer_id` int DEFAULT NULL,
          `photo` blob,
          `total` decimal(10,2) NOT NULL DEFAULT '0.00',
          `doubled` decimal(11,2) GENERATED ALWAYS AS ((`total` * 2)) VIRTUAL,
          PRIMARY KEY (`id`),
          KEY `customer_id` (`customer_id`),
          CONSTRAINT `orders_ibfk_1` FOREIGN KEY (`customer_id`) REFERENCES `customers` (`id`),
          CONSTRAINT `orders_chk_1` CHECK ((`total` >= 0))
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
        """

    /// A server as the copy’s questions see it.
    struct Server: Sendable {
        var database = "shop"
        var databases: Set<String> = ["shop", "archive"]
        /// Objects by database.
        var objects: [String: [(String, String)]] = ["shop": [("customers", "BASE TABLE"), ("orders", "BASE TABLE"), ("recent", "VIEW")], "archive": []]
        var definitions: [String: String] = ["customers": MySQLTableCopyTests.customersDefinition, "orders": MySQLTableCopyTests.ordersDefinition]
        /// Columns by table: name, DATA_TYPE, COLUMN_TYPE, IS_NULLABLE, EXTRA, COLLATION_NAME.
        var columns: [String: [[String?]]] = [
            "customers": [["id", "int", "int", "NO", "auto_increment", nil], ["name", "varchar", "varchar(40)", "YES", "", "utf8mb4_0900_ai_ci"]],
            "orders": [["id", "int", "int", "NO", "", nil], ["customer_id", "int", "int", "YES", "", nil], ["photo", "blob", "blob", "YES", "", nil],
                       ["total", "decimal", "decimal(10,2)", "NO", "", nil], ["doubled", "decimal", "decimal(11,2)", "YES", "VIRTUAL GENERATED", nil]],
            "recent": [["id", "int", "int", "NO", "", nil], ["name", "varchar", "varchar(40)", "YES", "", "utf8mb4_0900_ai_ci"]],
        ]
        var rows: [String: [RelationalRow]] = ["customers": [["1", "Ann"], ["2", "Bob"]], "orders": [["10", "1", "0A0B", "12.50"], ["11", "2", nil, "0.00"]],
                                               "recent": [["1", "Ann"]]]
        /// What tells the server from others, and (on Aurora) when the tables were made.
        var identity: RelationalRow = ["server-a", "host-a", "3306"]
        var made = "2026-12-01 10:00:00"
        /// Refuses what only PROCESS lets an account read, as a server does for an ordinary account.
        var lacksProcess = false
        /// LOAD DATA keeps every row unless the file holds this value.
        var refusedValue: String?
        /// A table whose structure changed after the snapshot.
        var changedTable: String?
        /// The engine the server says has no transactions.
        var engine: String?

        func respond(_ sql: String, _ loaded: [UInt8]?, _ connectionDatabase: String) throws -> [RelationalEvent] {
            func rows(_ list: [[String?]], _ names: [String]) -> [RelationalEvent] { Scripted.resultSet(names, list) }
            let quoted = sql.components(separatedBy: "'")
            if sql.contains("information_schema.ENGINES") { return rows(engine.map { [[$0]] } ?? [], ["ENGINE"]) }
            if sql.hasPrefix("SELECT CONVERT(CREATE_TIME") { return rows([[made]], ["made"]) }
            if sql.contains("information_schema.SCHEMATA") { return rows(databases.contains(quoted[1]) ? [[quoted[1]]] : [], ["SCHEMA_NAME"]) }
            if sql.contains("information_schema.TABLES WHERE TABLE_SCHEMA") { return rows((objects[quoted[1]] ?? []).map { [$0.0, $0.1] }, ["TABLE_NAME", "TABLE_TYPE"]) }
            if sql.contains("information_schema.COLUMNS") { return rows(columns[quoted[3]] ?? [], ["COLUMN_NAME", "DATA_TYPE", "COLUMN_TYPE", "IS_NULLABLE", "EXTRA", "COLLATION_NAME"]) }
            if sql.contains("INNODB_TABLES") {
                if lacksProcess { return [.message(MySQLTransferTest.error("Access denied; you need (at least one of) the PROCESS privilege(s) for this operation", number: 1227, state: "42000"))] }
                return rows([identity], ["a", "b", "c"])
            }
            if sql.hasPrefix("SELECT @@server_uuid") || sql.contains("REPLICA_HOST_STATUS") { return rows([identity], ["a", "b", "c"]) }
            if sql.hasPrefix("SHOW CREATE TABLE") {
                let name = sql.components(separatedBy: "`")[3]
                return rows([[name, definitions[name]]], ["Table", "Create Table"])
            }
            if sql.hasPrefix("SELECT @@GLOBAL.local_infile") { return MySQLTransferTest.facts(sqlMode: "NO_AUTO_VALUE_ON_ZERO") }
            if sql.hasPrefix("SELECT COUNT(*)") { return rows([["2"]], ["COUNT(*)"]) }
            if let loaded {
                let file = MySQLTransferTest.rows(ofLoadFile: loaded)
                if let refusedValue, file.contains(where: { $0.contains(refusedValue) }) {
                    return MySQLTransferTest.loaded(file.count - 1, warnings: [MySQLTransferTest.warning("Duplicate entry '\(refusedValue)' for key 'PRIMARY'", number: 1062)])
                }
                return MySQLTransferTest.loaded(file.count)
            }
            if sql.hasPrefix("SELECT "), let range = sql.range(of: " FROM `\(database)`.`") {
                // The columns the SELECT names, in its order, from the table’s rows.
                let table = String(sql[range.upperBound...].prefix { $0 != "`" })
                if table == changedTable {
                    return [.message(MySQLTransferTest.error("Table definition has changed, please retry transaction", number: 1412, state: "HY000"))]
                }
                let names = (columns[table] ?? []).compactMap { $0.first ?? nil }
                let selected = sql[..<range.lowerBound].components(separatedBy: "`").enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
                let list = (self.rows[table] ?? []).map { row in selected.map { name in names.firstIndex(of: name).flatMap { $0 < row.count ? row[$0] : nil } } }
                return rows(list, selected)
            }
            if sql.hasPrefix("INSERT INTO") { return [Scripted.affected(sql.components(separatedBy: "), (").count)] }
            return [Scripted.affected(0)]
        }
    }

    static func session(_ server: Server, dialect: MySQLTransferTestDialect = MySQLTransferTestDialect()) -> ScriptedMySQLTransferSession {
        ScriptedMySQLTransferSession(dialect: dialect) { sql, loaded, database in try server.respond(sql, loaded, database) }
    }

    static func ref(_ name: String, in database: String = "shop") -> RelationalObjectRef {
        RelationalObjectRef(database: database, schema: "", name: name)
    }

    /// Statements a session sent that change something (not its questions).
    static func changes(_ session: ScriptedMySQLTransferSession) -> [String] {
        session.sentSQL.filter { sql in
            ["CREATE", "ALTER", "DROP", "TRUNCATE", "DELETE", "LOAD", "INSERT"].contains(where: { sql.hasPrefix($0) })
        }
    }

    @Test("Tables are made on the target from the source’s own definition (referenced ones first), their rows loaded, and their foreign keys added among the copies once every table has its rows: catches an AUTO_INCREMENT table refused for having no key, or a key that points at the original")
    func copiesTables() async throws {
        let source = Self.session(Server())
        var targetServer = Server()
        targetServer.database = "archive"
        let target = Self.session(targetServer)
        let copy = RelationalTableCopy(sources: [Self.ref("orders"), Self.ref("customers")], targetDatabase: "archive", targetSchema: "")
        let report = try await copy.run(from: source, to: target)
        #expect(report.documents == 4 && report.issues.isEmpty && report.failed == 0)
        #expect(report.parts.map(\.name) == ["archive.customers", "archive.orders"])
        let changes = Self.changes(target)
        #expect(changes.count == 5)
        #expect(changes[0] == "CREATE TABLE `archive`.`customers` (\n  `id` int NOT NULL AUTO_INCREMENT,\n  `name` varchar(40) DEFAULT NULL,\n  PRIMARY KEY (`id`)\n) "
            + "ENGINE=InnoDB AUTO_INCREMENT=3 DEFAULT CHARSET=utf8mb4")
        #expect(changes[1].hasPrefix("LOAD DATA LOCAL INFILE"))
        #expect(changes[2].hasPrefix("CREATE TABLE `archive`.`orders` (") && !changes[2].contains("FOREIGN KEY") && changes[2].contains("CONSTRAINT `orders_chk_1`"))
        #expect(changes[4] == "ALTER TABLE `archive`.`orders` ADD CONSTRAINT `orders_ibfk_1` FOREIGN KEY (`customer_id`) REFERENCES `archive`.`customers` (`id`)")
        let loads = target.connections.flatMap(\.connection.sentLoads)
        #expect(loads.map { MySQLTransferTest.rows(ofLoadFile: $0.bytes) } == [[["1", "Ann"], ["2", "Bob"]], [["10", "1", "0A0B", "12.50"], ["11", "2", nil, "0.00"]]])
        #expect(loads[1].statement.contains("(`id`, `customer_id`, @puggledb_v2, `total`) SET `photo` = UNHEX(@puggledb_v2)"))
        let read = try #require(source.sentSQL.first { $0.contains("FROM `shop`.`orders`") && !$0.hasPrefix("SELECT COUNT") })
        // Bytes are read as plain HEX: a CONCAT around it would give NULL past max_allowed_packet.
        #expect(read == "SELECT CAST(`id` AS CHAR), CAST(`customer_id` AS CHAR), HEX(`photo`), CAST(`total` AS CHAR) FROM `shop`.`orders`")
        // Every table is read in one snapshot, started before anything is read.
        #expect(Array(source.dedicatedSQL.prefix(3)) == ["SET SESSION sql_mode = '', time_zone = '+00:00', sql_quote_show_create = 1",
                                                         "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ", "START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY"])
        #expect(target.dedicatedSQL.first == "SET SESSION sql_mode = 'NO_AUTO_VALUE_ON_ZERO', time_zone = '+00:00'")
    }

    @Test("A copy under another name in the same database renames its constraints, points its keys at the copies, and numbers its own rows when identity values aren’t kept; onto itself it’s refused: catches a duplicate constraint name or a table emptied by its own copy")
    func renamedCopy() async throws {
        let session = Self.session(Server())
        let copy = RelationalTableCopy(sources: [Self.ref("orders"), Self.ref("customers")], targetDatabase: "shop", targetSchema: "",
                                       renames: [Self.ref("orders"): "orders_copy", Self.ref("customers"): "customers_copy"], keepsIdentity: false)
        let report = try await copy.run(from: session, to: session)
        #expect(report.issues.isEmpty && report.documents == 4)
        let changes = Self.changes(session)
        let customers = try #require(changes.first { $0.hasPrefix("CREATE TABLE `shop`.`customers_copy`") })
        #expect(!customers.contains("AUTO_INCREMENT=3") && customers.contains("AUTO_INCREMENT,"))
        #expect(changes.contains { $0.hasPrefix("CREATE TABLE `shop`.`orders_copy`") && $0.contains("CONSTRAINT `orders_copy_chk_1`") })
        #expect(changes.contains("ALTER TABLE `shop`.`orders_copy` ADD CONSTRAINT `orders_copy_ibfk_1` FOREIGN KEY (`customer_id`) REFERENCES `shop`.`customers_copy` (`id`)"))
        let loads = session.connections.flatMap(\.connection.sentLoads)
        #expect(loads.first?.statement.contains("(`name`)") == true && MySQLTransferTest.rows(ofLoadFile: loads[0].bytes) == [["Ann"], ["Bob"]])
        let onto = RelationalTableCopy(sources: [Self.ref("orders")], targetDatabase: "shop", targetSchema: "")
        await #expect(throws: TransferError("shop.orders can’t be copied onto itself. Choose another name or database for the copy.")) {
            _ = try await onto.run(from: session, to: session)
        }
        let swapped = RelationalTableCopy(sources: [Self.ref("orders"), Self.ref("customers")], targetDatabase: "shop", targetSchema: "",
                                          renames: [Self.ref("orders"): "customers", Self.ref("customers"): "customers_old"])
        await #expect(throws: TransferError("shop.orders can’t be pasted as shop.customers, which is being copied too. Give it another name.")) {
            _ = try await swapped.run(from: session, to: session)
        }
    }

    @Test("A table that’s there is emptied, replaced or added to as the copy says, and rows go into the columns both tables have: catches a replace that keeps the old rows or a copy into columns the target lacks")
    func existingTables() async throws {
        var targetServer = Server()
        targetServer.database = "archive"
        targetServer.objects["archive"] = [("customers", "BASE TABLE")]
        targetServer.identity = ["server-b", "host-b", "3306"]
        let source = Self.session(Server())
        let truncating = Self.session(targetServer)
        _ = try await RelationalTableCopy(sources: [Self.ref("customers")], targetDatabase: "archive", targetSchema: "", existing: .truncate).run(from: source, to: truncating)
        #expect(Self.changes(truncating).first == "TRUNCATE TABLE `archive`.`customers`")
        #expect(!Self.changes(truncating).contains { $0.hasPrefix("CREATE TABLE") })
        let replacing = Self.session(targetServer)
        _ = try await RelationalTableCopy(sources: [Self.ref("customers")], targetDatabase: "archive", targetSchema: "", existing: .replace).run(from: source, to: replacing)
        #expect(Array(Self.changes(replacing).prefix(2)) == ["DROP TABLE `archive`.`customers`", "CREATE TABLE `archive`.`customers` (\n  `id` int NOT NULL AUTO_INCREMENT,\n  "
            + "`name` varchar(40) DEFAULT NULL,\n  PRIMARY KEY (`id`)\n) ENGINE=InnoDB AUTO_INCREMENT=3 DEFAULT CHARSET=utf8mb4"])
        var narrow = targetServer
        narrow.columns["customers"] = [["name", "varchar", "varchar(40)", "YES", "", nil]]
        let appending = Self.session(narrow)
        let report = try await RelationalTableCopy(sources: [Self.ref("customers")], targetDatabase: "archive", targetSchema: "").run(from: source, to: appending)
        #expect(report.documents == 2 && Self.changes(appending).count == 1)
        #expect(appending.connections.flatMap(\.connection.sentLoads).first?.statement.contains("(`name`)") == true)
    }

    @Test("A view’s copy is a table of its columns, types, collations and nullability, with its rows: catches a view copied as a view of a table that isn’t there")
    func viewCopy() async throws {
        var targetServer = Server()
        targetServer.database = "archive"
        let target = Self.session(targetServer)
        let report = try await RelationalTableCopy(sources: [Self.ref("recent")], targetDatabase: "archive", targetSchema: "").run(from: Self.session(Server()), to: target)
        #expect(report.documents == 1)
        #expect(Self.changes(target).first == "CREATE TABLE `archive`.`recent` (\n  `id` int NOT NULL,\n  `name` varchar(40) COLLATE utf8mb4_0900_ai_ci NULL\n)")
    }

    @Test("A source that isn’t there is an issue and the rest go on; a table whose rows the server refuses is dropped again and reported: catches a failed copy that leaves an empty table behind")
    func failures() async throws {
        var targetServer = Server()
        targetServer.database = "archive"
        targetServer.refusedValue = "Bob"
        let target = Self.session(targetServer)
        let copy = RelationalTableCopy(sources: [Self.ref("gone"), Self.ref("customers")], targetDatabase: "archive", targetSchema: "")
        let report = try await copy.run(from: Self.session(Server()), to: target)
        #expect(report.issues == [TransferIssue(location: "shop.gone", message: "It isn’t there, so it wasn’t copied."),
                                  TransferIssue(location: "shop.customers", message: "Duplicate entry 'Bob' for key 'PRIMARY'")])
        #expect(report.failed == 1 && report.documents == 0)
        #expect(Self.changes(target).last == "DROP TABLE IF EXISTS `archive`.`customers`")
        var missing = Server()
        missing.databases = ["shop"]
        await #expect(throws: TransferError("The database “archive” isn’t there, so nothing could be pasted into it.")) {
            _ = try await copy.run(from: Self.session(Server()), to: Self.session(missing))
        }
    }

    @Test("A table whose structure changed after the copy’s snapshot is reported in a sentence and the rest go on: catches a raw “retry transaction”")
    func changedTable() async throws {
        var sourceServer = Server()
        sourceServer.changedTable = "customers"
        var targetServer = Server()
        targetServer.database = "archive"
        let target = Self.session(targetServer)
        let report = try await RelationalTableCopy(sources: [Self.ref("customers"), Self.ref("recent")], targetDatabase: "archive", targetSchema: "")
            .run(from: Self.session(sourceServer), to: target)
        #expect(report.documents == 1 && report.failed == 1)
        #expect(report.issues == [TransferIssue(location: "shop.customers", message: "shop.customers changed while the copy was reading, so its rows can’t be read from the "
                                                + "copy’s snapshot. Copy it again when no one is changing its structure.")])
    }

    @Test("Rows copied into a table without transactions that’s there already stay when a later one is refused, and the report says so: catches a failed copy into a MyISAM table said to keep nothing")
    func targetWithoutTransactions() async throws {
        var targetServer = Server()
        targetServer.database = "archive"
        targetServer.objects["archive"] = [("customers", "BASE TABLE")]
        targetServer.refusedValue = "Bob"
        targetServer.engine = "MyISAM"
        let report = try await RelationalTableCopy(sources: [Self.ref("customers")], targetDatabase: "archive", targetSchema: "").run(from: Self.session(Server()),
                                                                                                                                     to: Self.session(targetServer))
        #expect(report.failed == 1 && report.issues == [TransferIssue(location: "shop.customers", message: "Duplicate entry 'Bob' for key 'PRIMARY'. Rows that went into "
            + "archive.customers stay there, as its storage engine, MyISAM, has no transactions.")], "\(report.issues)")
        targetServer.engine = nil
        let undone = try await RelationalTableCopy(sources: [Self.ref("customers")], targetDatabase: "archive", targetSchema: "").run(from: Self.session(Server()),
                                                                                                                                     to: Self.session(targetServer))
        #expect(undone.issues == [TransferIssue(location: "shop.customers", message: "Duplicate entry 'Bob' for key 'PRIMARY'")])
    }

    @Test("A target that the servers say is the source itself, reached through another connection, is refused before anything changes: catches an Aurora writer’s table emptied while its reader is read")
    func sameTableAnotherWay() async throws {
        var targetServer = Server()
        targetServer.objects["shop"] = [("customers", "BASE TABLE")]
        let target = Self.session(targetServer)
        let copy = RelationalTableCopy(sources: [Self.ref("customers")], targetDatabase: "shop", targetSchema: "", existing: .truncate)
        await #expect(throws: TransferError("shop.customers is shop.customers itself, reached another way, so it can’t be copied onto. Choose another name for the copy.")) {
            _ = try await copy.run(from: Self.session(Server()), to: target)
        }
        #expect(Self.changes(target).isEmpty)
    }

    @Test("Without PROCESS (an ordinary account, a partitioned table, a view) a copy onto the table itself through another connection is refused all the same, and so is a copy onto a table that’s being copied too; another server’s tables of the same names are copied onto: catches a source dropped by its own replacement")
    func ontoItselfWithoutProcess() async throws {
        var sourceServer = Server()
        sourceServer.lacksProcess = true
        var targetServer = sourceServer
        for (name, existing) in [("orders", RelationalExistingTablePolicy.replace), ("orders", .truncate), ("orders", .append), ("recent", .replace)] {
            let target = Self.session(targetServer)
            let copy = RelationalTableCopy(sources: [Self.ref(name)], targetDatabase: "shop", targetSchema: "", existing: existing)
            await #expect(throws: TransferError("shop.\(name) is shop.\(name) itself, reached another way, so it can’t be copied onto. Choose another name for the copy.")) {
                _ = try await copy.run(from: Self.session(sourceServer), to: target)
            }
            #expect(Self.changes(target).isEmpty)
        }
        // Onto another of the sources, under its name.
        let target = Self.session(targetServer)
        let onto = RelationalTableCopy(sources: [Self.ref("orders"), Self.ref("customers")], targetDatabase: "shop", targetSchema: "",
                                       renames: [Self.ref("orders"): "customers", Self.ref("customers"): "customers_old"], existing: .replace)
        await #expect(throws: TransferError("shop.orders can’t be pasted as shop.customers, which is being copied too. Give it another name.")) {
            _ = try await onto.run(from: Self.session(sourceServer), to: target)
        }
        #expect(Self.changes(target).isEmpty)
        // A name in another case is the same table where the server says so.
        var folding = MySQLTransferTestDialect()
        folding.server = MySQLServerInfo(versionString: "8.0.42", lowerCaseTableNames: 1)
        targetServer.databases.insert("SHOP")
        targetServer.objects["SHOP"] = targetServer.objects["shop"]
        let folded = Self.session(targetServer, dialect: folding)
        await #expect(throws: TransferError.self) {
            _ = try await RelationalTableCopy(sources: [Self.ref("orders")], targetDatabase: "SHOP", targetSchema: "", existing: .replace).run(from: Self.session(sourceServer), to: folded)
        }
        #expect(Self.changes(folded).isEmpty)
        // The same names on another server are other tables.
        var elsewhere = targetServer
        elsewhere.identity = ["server-b", "host-b", "3306"]
        let other = Self.session(elsewhere)
        let report = try await RelationalTableCopy(sources: [Self.ref("customers")], targetDatabase: "shop", targetSchema: "", existing: .replace).run(from: Self.session(sourceServer), to: other)
        #expect(report.documents == 2 && Self.changes(other).first == "DROP TABLE `shop`.`customers`")
    }

    @Test("On Aurora, two clusters whose writers share a name aren’t taken for one when the tables were made at different times, and one cluster’s table reached through its writer and a reader is refused: catches a copy between two accounts’ clusters refused for their instances’ names")
    func auroraClusters() async throws {
        var dialect = MySQLTransferTestDialect()
        dialect.server = MySQLServerInfo(versionString: "8.0.42", flavor: .auroraMySQL(auroraVersion: "3.10.2"))
        var server = Server()
        server.identity = ["shop-instance-1"]
        let copy = RelationalTableCopy(sources: [Self.ref("customers")], targetDatabase: "shop", targetSchema: "", existing: .replace)
        let reader = Self.session(server, dialect: dialect)
        await #expect(throws: TransferError.self) { _ = try await copy.run(from: Self.session(server, dialect: dialect), to: reader) }
        #expect(Self.changes(reader).isEmpty)
        var staging = server
        staging.made = "2026-12-02 09:00:00"
        let other = Self.session(staging, dialect: dialect)
        #expect(try await copy.run(from: Self.session(server, dialect: dialect), to: other).documents == 2)
    }

    @Test("Spatial values read as their own bytes are written as bytes, BIT values as bits and the rest as their own type, through MySQL’s INSERT writer: catches a geometry’s bytes passed to ST_GeomFromText as WKT")
    func writtenTypes() {
        func column(_ dataType: String, _ columnType: String) -> MySQLTableCopyRunner.Column {
            MySQLTableCopyRunner.Column(name: "c", dataType: dataType, columnType: columnType, isNullable: true, isGenerated: false, isAutoIncrement: false, collation: nil)
        }
        let point = column("point", "point")
        let types = [point, column("bit", "bit(10)"), column("decimal", "decimal(10,2)")].map { MySQLTableCopyRunner.writtenType($0, readFrom: $0) }
        #expect(types == [RelationalColumnType(name: "longblob", category: .binary), RelationalColumnType(name: "bit(10)", category: .bitString),
                          RelationalColumnType(name: "decimal(10,2)", category: .decimal)])
        let columns = types.map { RelationalColumn(name: "c", type: $0) }
        let statement = MySQLDialect(server: nil).insertStatements(into: MySQLTransferTest.orders, columns: columns, rows: [["0xE6100000010100000000", "101", "1.50"]],
                                                                   rowsPerStatement: 1)
        #expect(statement.first?.hasSuffix("(0xE6100000010100000000, b'101', 1.50);") == true)
    }

    @Test("Without the bulk load, rows go in as INSERT statements: catches LOAD DATA used when the copy was asked not to")
    func insertsWhenAsked() async throws {
        var targetServer = Server()
        targetServer.database = "archive"
        let target = Self.session(targetServer)
        let report = try await RelationalTableCopy(sources: [Self.ref("customers")], targetDatabase: "archive", targetSchema: "", usesBulkLoad: false)
            .run(from: Self.session(Server()), to: target)
        #expect(report.documents == 2 && target.connections.flatMap(\.connection.sentLoads).isEmpty)
        #expect(Self.changes(target).last == "INSERT INTO `archive`.`customers` (`id`, `name`) VALUES (1, 'Ann'), (2, 'Bob')")
    }
}
