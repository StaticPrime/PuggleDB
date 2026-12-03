import Foundation
import Testing
@testable import PuggleDBKit

/// The catalog reader against a scripted server whose replies are shaped like MySQL 8.0’s and 8.4’s
/// `information_schema` (checked on the live servers): objects, columns with every attribute, details, routines,
/// events, definitions and completions.
@Suite("MySQL catalog reader", .timeLimit(.minutes(1)))
struct MySQLCatalogReaderTests {
    typealias Fake = MySQLCatalogFake

    static let orders = RelationalObjectRef(database: "shop", schema: "", name: "orders")

    /// The `orders` table’s columns, one of each kind of attribute.
    static let orderColumns: [[String: String?]] = [
        Fake.column("id", position: 1, type: "bigint unsigned", nullable: false, key: "PRI", extra: "auto_increment"),
        Fake.column("customer_id", position: 2, type: "int", key: "MUL"),
        Fake.column("name", position: 3, type: "varchar(40)", defaultValue: "it's \\ x", key: "MUL", collation: "latin1_swedish_ci", comment: "name 'q'"),
        Fake.column("price", position: 4, type: "decimal(10,2)", nullable: false, defaultValue: "0.00"),
        Fake.column("flags", position: 5, type: "bit(4)", defaultValue: "b'101'"),
        Fake.column("bin", position: 6, type: "varbinary(8)", defaultValue: "0x616263"),
        Fake.column("made", position: 7, type: "datetime(3)", nullable: false, defaultValue: "CURRENT_TIMESTAMP(3)",
                    extra: "DEFAULT_GENERATED on update CURRENT_TIMESTAMP(3)"),
        Fake.column("touched", position: 8, type: "timestamp", extra: "on update CURRENT_TIMESTAMP"),
        Fake.column("label", position: 9, type: "varchar(20)", defaultValue: "concat(_utf8mb4\\'a\\',_utf8mb4\\'\\\\\\'b\\')", extra: "DEFAULT_GENERATED",
                    collation: "utf8mb4_0900_ai_ci"),
        Fake.column("status", position: 10, type: "enum('new','it''s done')", nullable: false, defaultValue: "new", collation: "utf8mb4_0900_ai_ci"),
        Fake.column("total", position: 11, type: "decimal(12,2)", extra: "STORED GENERATED", generation: "(`price` * 2)"),
        Fake.column("full_name", position: 12, type: "varchar(90)", extra: "VIRTUAL GENERATED", collation: "utf8mb4_0900_ai_ci",
                    generation: "concat(`name`,_utf8mb4\\' \\',`status`)"),
        Fake.column("secret", position: 13, type: "int", defaultValue: "7", extra: "INVISIBLE"),
        Fake.column("g", position: 14, type: "point", nullable: false, key: "MUL", srid: "4326"),
        Fake.column("w", position: 15, type: "timestamp", nullable: false, extra: "on update CURRENT_TIMESTAMP"),
    ]

    static let orderIndexes: [[String: String?]] = [
        Fake.indexPart("PRIMARY", column: "id", unique: true),
        Fake.indexPart("fk_customer", column: "customer_id"),
        Fake.indexPart("idx_name", column: "name", collation: "D", subPart: "10"),
        Fake.indexPart("idx_name", seq: 2, column: "price"),
        Fake.indexPart("idx_fn", column: nil, expression: "lower(`label`)"),
        Fake.indexPart("uq_fn", column: nil, unique: true, expression: "abs(`price`)"),
        Fake.indexPart("sp_g", column: "g", subPart: "32", type: "SPATIAL"),
        Fake.indexPart("idx_hidden", column: "flags", visible: false, comment: "hidden 'one'"),
    ]

    static let createOrders = """
        CREATE TABLE `orders` (
          `id` bigint unsigned NOT NULL AUTO_INCREMENT,
          PRIMARY KEY (`id`)
        ) ENGINE=InnoDB AUTO_INCREMENT=1042 DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci STATS_PERSISTENT=1 ROW_FORMAT=DYNAMIC COMMENT='Orders'
        """

    /// Rules for the `orders` table’s details.
    static func detailRules(indexes: [[String: String?]] = orderIndexes, columns: [[String: String?]] = orderColumns,
                            options: String = "row_format=DYNAMIC stats_persistent=1") -> [Fake.Rule] {
        [
            .init("information_schema_stats_expiry", Fake.ok),
            .init("AVG_ROW_LENGTH", Fake.table([["name": "orders", "table_type": "BASE TABLE", "engine": "InnoDB", "row_format": "Dynamic", "row_count": "12",
                                                "avg_row_length": "1365", "data_length": "16384", "index_length": "131072", "data_free": "0",
                                                "auto_increment": "100", "create_time": "2026-12-01 10:00:00", "update_time": nil,
                                                "collation": "utf8mb4_0900_ai_ci", "create_options": options, "comment": "Orders"]])),
            .init("FROM information_schema.COLUMNS", Fake.table(columns)),
            .init("FROM information_schema.STATISTICS", Fake.table(indexes)),
            .init("JOIN information_schema.REFERENTIAL_CONSTRAINTS", Fake.table([
                Fake.foreignKey("fk_customer", column: "customer_id", referencedTable: "customers", referencedColumn: "id", update: "CASCADE", delete: "SET NULL"),
            ])),
            .init("WHERE REFERENCED_TABLE_SCHEMA", Fake.table([["table_schema": "shop", "table_name": "lines", "name": "fk_order", "column_name": "order_id",
                                                               "referenced_column": "id", "position": "1"]])),
            .init("information_schema.CHECK_CONSTRAINTS", Fake.table([
                ["name": "chk_price", "enforced": "YES", "check_clause": "((`price` >= 0) and (`name` <> _utf8mb4\\'it\\\\\\'s\\'))"],
                ["name": "chk_off", "enforced": "NO", "check_clause": "(`price` < 1000000)"],
            ])),
            .init("FROM information_schema.TRIGGERS", Fake.table([
                ["name": "trg_bi", "table_name": "orders", "event": "INSERT", "timing": "BEFORE", "action_order": "1",
                 "body": "SET NEW.name = trim(NEW.name)", "definer": "admin@%", "sql_mode": "STRICT_TRANS_TABLES", "created": "2026-12-01 10:00:00.00"],
            ])),
            .init("SHOW CREATE TABLE", Fake.showCreateTable("orders", createOrders)),
            .init("INNODB_TABLES", Fake.table([["row_versions": "3"]])),
            .init("innodb_index_stats", Fake.table([["index_name": "PRIMARY", "bytes": "16384"], ["index_name": "idx_name", "bytes": "32768"]])),
            .init("table_io_waits_summary_by_index_usage", Fake.table([["index_name": "PRIMARY", "read_count": "7"]])),
        ]
    }

    // MARK: Queries

    @Test("No catalog query gives a column a reserved word for its name: catches a query the server refuses, quietly where PuggleDB can do without it (index reads)")
    func aliases() {
        let ref = Self.orders
        let queries = [
            MySQLCatalogSQL.databases(server: nil), MySQLCatalogSQL.objects(in: "shop"), MySQLCatalogSQL.table(ref), MySQLCatalogSQL.columns(in: "shop"),
            MySQLCatalogSQL.indexes(ref, server: nil), MySQLCatalogSQL.foreignKeys(in: "shop"), MySQLCatalogSQL.referencingKeys(ref), MySQLCatalogSQL.checks(ref),
            MySQLCatalogSQL.triggers(in: "shop"), MySQLCatalogSQL.partitions(ref), MySQLCatalogSQL.view(ref), MySQLCatalogSQL.rowVersions(ref),
            MySQLCatalogSQL.indexSizes(ref), MySQLCatalogSQL.indexReads(ref), MySQLCatalogSQL.routines(in: "shop"), MySQLCatalogSQL.parameters(in: "shop"),
            MySQLCatalogSQL.events(in: "shop"), MySQLCatalogSQL.viewTableUsage(in: "shop"), MySQLCatalogSQL.viewRoutineUsage(in: "shop"),
            MySQLCatalogSQL.exactCount(ref), MySQLCatalogSQL.accounts,
        ]
        for query in queries {
            let words = query.split { $0.isWhitespace || $0 == "," || $0 == ")" }.map { $0.lowercased() }
            let reserved = zip(words, words.dropFirst()).filter { $0.0 == "as" && MySQLVocabulary.reservedKeywords.contains($0.1) }.map(\.1)
            #expect(reserved.isEmpty, "\(reserved.joined(separator: ", ")) in \(query)")
        }
    }

    // MARK: Objects

    @Test("A database’s objects are its tables and views with row estimates, sizes, comments and traits: catches a view listed as a table, or a partitioned table without its badge")
    func objects() async throws {
        let session = Fake.session(rules: [.init("FROM information_schema.TABLES WHERE TABLE_SCHEMA = 'shop' ORDER BY", Fake.table([
            Fake.object("orders", rows: "12", data: "16384", index: "16384", comment: "Orders"),
            Fake.object("events_2026", options: "partitioned"),
            Fake.object("v_orders", type: "VIEW"),
        ]))])
        let objects = try await MySQLCatalogReader(server: Fake.mysql80).objects(in: "", database: "shop", session: session)
        #expect(objects.map(\.ref.name) == ["orders", "events_2026", "v_orders"])
        #expect(objects[0].kind == .table && objects[0].estimatedRows == 12 && objects[0].totalSize == 32768 && objects[0].comment == "Orders")
        #expect(objects[0].ref.schema.isEmpty && objects[0].ref.database == "shop")
        #expect(objects[1].traits.contains(.partitioned))
        #expect(objects[2].kind == .view && objects[2].estimatedRows == -1 && objects[2].comment == nil)
        let system = Fake.session(rules: [.init("TABLE_SCHEMA = 'performance_schema'", Fake.table([Fake.object("threads", engine: "PERFORMANCE_SCHEMA")]))])
        let systemObjects = try await MySQLCatalogReader(server: Fake.mysql80).allObjects(in: "performance_schema", session: system)
        #expect(systemObjects.first?.traits.contains(.system) == true && systemObjects.first?.totalSize == nil)
    }

    @Test("Schemas are one unnamed schema standing for the database, so shared code reads its objects once: catches completions that never load MySQL routines")
    func schemas() async throws {
        let schemas = try await MySQLCatalogReader(server: nil).schemas(in: "shop", session: Fake.session(rules: []))
        #expect(schemas == [RelationalSchema(name: "", isSystem: false)])
    }

    // MARK: Columns

    @Test("Columns carry every MySQL attribute in the shared types: catches ON UPDATE, INVISIBLE, SRID or AUTO_INCREMENT lost when a column is changed")
    func columns() async throws {
        let session = Fake.session(rules: Self.detailRules())
        let columns = try await MySQLCatalogReader(server: Fake.mysql80).columnsWithFacts(of: Self.orders, session: session)
        func column(_ name: String) throws -> (column: RelationalColumnInfo, facts: MySQLColumnFacts) {
            try #require(columns.first { $0.column.name == name })
        }
        let id = try column("id")
        #expect(id.column.identity == .byDefault && id.column.isPrimaryKey && !id.column.isNullable && id.column.isWritable && id.facts.isUnsigned)
        #expect(try column("customer_id").column.references == RelationalForeignKeyTarget(table: RelationalObjectRef(database: "shop", schema: "", name: "customers"),
                                                                                         columns: ["id"]))
        let name = try column("name")
        #expect(name.column.defaultExpression == "'it''s \\\\ x'" && name.column.collation == "latin1_swedish_ci" && name.column.comment == "name 'q'")
        #expect(name.facts.characterSet == "latin1")
        #expect(try column("price").column.defaultExpression == "0.00")
        #expect(try column("flags").column.defaultExpression == "b'101'")
        #expect(try column("bin").column.defaultExpression == "0x616263")
        #expect(try column("made").column.defaultExpression == "CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3)")
        #expect(try column("made").facts.onUpdate == "CURRENT_TIMESTAMP(3)")
        #expect(try column("touched").column.defaultExpression == "NULL ON UPDATE CURRENT_TIMESTAMP")
        #expect(try column("w").column.defaultExpression == "ON UPDATE CURRENT_TIMESTAMP")
        #expect(try column("label").column.defaultExpression == "(concat(_utf8mb4'a',_utf8mb4'\\'b'))")
        let status = try column("status")
        #expect(status.column.type.category == .enumeration && status.column.type.enumLabels == ["new", "it's done"])
        #expect(status.column.defaultExpression == "'new'")
        let total = try column("total")
        #expect(total.column.computedExpression == "(`price` * 2)" && total.column.isPersisted && total.column.defaultExpression == nil)
        #expect(!total.column.isWritable && total.facts.generation == .stored)
        #expect(try column("full_name").column.computedExpression == "concat(`name`,_utf8mb4' ',`status`)")
        #expect(try column("full_name").facts.generation == .virtual)
        let secret = try column("secret")
        #expect(secret.column.isHidden && secret.facts.isInvisible && secret.column.defaultExpression == "7")
        let point = try column("g")
        #expect(point.column.type.name == "point SRID 4326" && point.facts.srid == 4326)
    }

    @Test("A table that isn’t there throws MySQL’s 1146 error in a sentence: catches an empty column list shown for a dropped table")
    func missingTable() async throws {
        let session = Fake.session(rules: [.init("FROM information_schema.COLUMNS", Fake.empty(["name"]))])
        do {
            _ = try await MySQLCatalogReader(server: Fake.mysql80).columns(of: Self.orders, session: session)
            Issue.record("A missing table read as having no columns.")
        } catch let error as any RelationalServerError {
            #expect(error.serverMessage.number == 1146 && error.serverMessage.code == "42S02")
            #expect(error.serverMessage.message.contains("“shop.orders” doesn’t exist"))
        }
    }

    @Test("Text defaults follow the server’s sql_mode for backslashes: catches a default that changes when the script runs")
    func backslashDefaults() async throws {
        let server = MySQLServerInfo(versionString: "8.0.46", sqlMode: "NO_BACKSLASH_ESCAPES")
        let session = Fake.session(server: server, rules: [.init("FROM information_schema.COLUMNS", Fake.table([
            Fake.column("name", position: 1, type: "varchar(10)", defaultValue: "a\\b"),
        ])), .init("REFERENTIAL_CONSTRAINTS", Fake.empty())])
        let columns = try await MySQLCatalogReader(server: server).columns(of: Self.orders, session: session)
        #expect(columns.first?.defaultExpression == "'a\\b'")
    }

    @Test("Columns of a whole database come in one query, keyed by table: catches a query per table on a database of thousands")
    func columnsByObject() async throws {
        let session = Fake.session(rules: [.init("FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = 'shop' ORDER BY", Fake.table([
            Fake.column("id", table: "orders", position: 1, type: "int"), Fake.column("id", table: "customers", position: 1, type: "int"),
            Fake.column("name", table: "customers", position: 2, type: "varchar(40)"),
        ]))])
        let byObject = try await MySQLCatalogReader(server: Fake.mysql80).columnsByObject(in: "", database: "shop", session: session)
        #expect(byObject["customers"]?.map(\.name) == ["id", "name"] && byObject["orders"]?.count == 1)
        #expect(session.sentSQL.count == 1)
    }

    // MARK: Details

    @Test("Details give PRIMARY first, prefixes and expressions as MySQL writes them, and functional unique indexes only as indexes: catches a row identity built on an expression")
    func detailsIndexes() async throws {
        let session = Fake.session(rules: Self.detailRules())
        let details = try await MySQLCatalogReader(server: Fake.mysql80).mysqlDetails(of: Self.orders, session: session)
        let indexes = details.details.indexes
        #expect(indexes.first?.name == "PRIMARY" && indexes.first?.isPrimary == true && indexes.first?.isClustered == true)
        #expect(indexes.first?.size == 16384 && indexes.first?.scans == 7)
        let prefix = try #require(indexes.first { $0.name == "idx_name" })
        #expect(prefix.keys == [RelationalIndexKey(column: "`name`(10)", isDescending: true, isExpression: true), RelationalIndexKey(column: "price")])
        #expect(prefix.definition == "CREATE INDEX `idx_name` ON `shop`.`orders` (`name`(10) DESC, `price`)")
        let functional = try #require(indexes.first { $0.name == "uq_fn" })
        #expect(functional.keys == [RelationalIndexKey(column: "abs(`price`)", isExpression: true)] && functional.isUnique)
        #expect(functional.definition == "CREATE UNIQUE INDEX `uq_fn` ON `shop`.`orders` ((abs(`price`)))")
        let spatial = try #require(details.facts(ofIndex: "sp_g"))
        #expect(spatial.isSpatial && spatial.parts.first?.prefixLength == nil)
        let hidden = try #require(indexes.first { $0.name == "idx_hidden" })
        #expect(hidden.definition == "CREATE INDEX `idx_hidden` ON `shop`.`orders` (`flags`) COMMENT 'hidden ''one''' INVISIBLE")
        #expect(details.facts(ofIndex: "idx_hidden")?.isVisible == false)
        #expect(details.details.constraints.filter { $0.kind == .unique }.isEmpty)
        #expect(details.details.rowIdentity == ["id"] && details.rowIdentityProblem == nil)
    }

    @Test("Details give foreign keys both ways, checks unescaped with NOT ENFORCED ones disabled, triggers, options and properties: catches a check that fails to run when scripted")
    func detailsConstraints() async throws {
        let session = Fake.session(rules: Self.detailRules())
        let details = try await MySQLCatalogReader(server: Fake.mysql80).mysqlDetails(of: Self.orders, session: session)
        let key = try #require(details.details.constraints.first { $0.kind == .foreignKey })
        #expect(key.definition == "FOREIGN KEY (`customer_id`) REFERENCES `customers` (`id`) ON DELETE SET NULL ON UPDATE CASCADE")
        #expect(key.onDelete == .setNull && key.onUpdate == .cascade)
        #expect(details.details.referencedBy == [RelationalConstraintReference(table: RelationalObjectRef(database: "shop", schema: "", name: "lines"),
                                                                               constraint: "fk_order", columns: ["order_id"], referencedColumns: ["id"])])
        let checks = details.details.constraints.filter { $0.kind == .check }
        #expect(checks.first { $0.name == "chk_price" }?.definition == "((`price` >= 0) and (`name` <> _utf8mb4'it\\'s'))")
        #expect(checks.first { $0.name == "chk_off" }?.isEnabled == false)
        #expect(details.details.triggers.first?.definition == "CREATE TRIGGER `trg_bi` BEFORE INSERT ON `orders` FOR EACH ROW SET NEW.name = trim(NEW.name)")
        #expect(details.triggers.first?.definer == "admin@%")
        #expect(details.options.engine == "InnoDB" && details.options.rowFormat == "DYNAMIC" && details.options.statsPersistent == "1")
        #expect(details.options.autoIncrement == 1042 && details.options.characterSet == "utf8mb4" && details.options.comment == "Orders")
        #expect(details.rowVersions == 3 && details.estimatedRows == 12 && details.createStatement.hasPrefix("CREATE TABLE `orders`"))
        let properties = details.details.properties
        #expect(properties["Engine"] == "InnoDB" && properties["Next AUTO_INCREMENT"] == "1042" && properties["Instant changes"] == "3 of 64")
        #expect(properties["Options"] == "row_format=DYNAMIC stats_persistent=1" && properties["Row format"] == "Dynamic")
        // The table’s statistics are read fresh, and the setting put back.
        let sent = session.sentSQL
        let fresh = try #require(sent.firstIndex(of: "SET SESSION information_schema_stats_expiry = 0"))
        let tableRead = try #require(sent.firstIndex { $0.contains("AVG_ROW_LENGTH") })
        let back = try #require(sent.firstIndex(of: "SET SESSION information_schema_stats_expiry = DEFAULT"))
        #expect(fresh < tableRead && tableRead < back)
        #expect(Set(session.calls.map(\.database)) == ["shop"])
    }

    @Test("A table without a primary key identifies rows by a unique key on NOT NULL columns, or says why it can’t: catches edits that change every matching row")
    func rowIdentity() async throws {
        let columns = [Fake.column("code", position: 1, type: "varchar(10)", nullable: false), Fake.column("note", position: 2, type: "text")]
        let unique = [Fake.indexPart("uq_code", column: "code", unique: true)]
        let keyed = Fake.session(rules: Self.detailRules(indexes: unique, columns: columns))
        let details = try await MySQLCatalogReader(server: Fake.mysql80).mysqlDetails(of: Self.orders, session: keyed)
        #expect(details.rowIdentity == ["code"] && details.details.constraints.first?.kind == .unique)
        let bare = Fake.session(rules: Self.detailRules(indexes: [], columns: columns))
        let none = try await MySQLCatalogReader(server: Fake.mysql80).mysqlDetails(of: Self.orders, session: bare)
        #expect(none.rowIdentity.isEmpty)
        #expect(none.rowIdentityProblem?.contains("no primary key") == true)
    }

    @Test("A partitioned table’s partitions and subpartitions come with their clause: catches subpartitions listed as partitions")
    func partitions() async throws {
        var rules = Self.detailRules(options: "partitioned")
        rules.insert(.init("information_schema.PARTITIONS", Fake.table([
            ["name": "p2019", "subpartition": "p2019sp0", "position": "1", "sub_position": "1", "method": "RANGE", "sub_method": "HASH",
             "expression": "`yr`", "sub_expression": "`id`", "description": "2020", "row_count": "5", "data_length": "16384", "index_length": "0", "comment": ""],
            ["name": "p2019", "subpartition": "p2019sp1", "position": "1", "sub_position": "2", "method": "RANGE", "sub_method": "HASH",
             "expression": "`yr`", "sub_expression": "`id`", "description": "2020", "row_count": "6", "data_length": "16384", "index_length": "0", "comment": ""],
            ["name": "pmax", "subpartition": "pmaxsp0", "position": "2", "sub_position": "1", "method": "RANGE", "sub_method": "HASH",
             "expression": "`yr`", "sub_expression": "`id`", "description": "MAXVALUE", "row_count": "0", "data_length": "16384", "index_length": "0",
             "comment": "last"],
        ])), at: 0)
        let details = try await MySQLCatalogReader(server: Fake.mysql80).mysqlDetails(of: Self.orders, session: Fake.session(rules: rules))
        let partitioning = try #require(details.partitioning)
        #expect(partitioning.method == "RANGE" && partitioning.expression == "`yr`" && partitioning.subpartitionMethod == "HASH")
        #expect(partitioning.partitions.map(\.name) == ["p2019", "pmax"])
        #expect(partitioning.partitions[0].subpartitions.count == 2 && partitioning.partitions[0].estimatedRows == 11)
        #expect(partitioning.partitions[1].description == "MAXVALUE" && partitioning.partitions[1].comment == "last")
        #expect(details.details.object.traits.contains(.partitioned))
        #expect(details.details.properties["Partitioning"] == "RANGE (`yr`) SUBPARTITION BY HASH (`id`) · 2 partitions")
    }

    @Test("A view’s details give its query as SHOW CREATE VIEW writes it, with its algorithm, definer and check option: catches a view’s query qualified with its database")
    func viewDetails() async throws {
        let ref = RelationalObjectRef(database: "shop", schema: "", name: "v_orders")
        let session = Fake.session(rules: [
            .init("information_schema_stats_expiry", Fake.ok),
            .init("AVG_ROW_LENGTH", Fake.table([Fake.object("v_orders", type: "VIEW")])),
            .init("FROM information_schema.COLUMNS", Fake.table([Fake.column("id", table: "v_orders", position: 1, type: "bigint unsigned", nullable: false)])),
            .init("FROM information_schema.VIEWS", Fake.table([["check_option": "CASCADED", "is_updatable": "YES", "definer": "admin@%",
                                                                "security_type": "INVOKER"]])),
            .init("SHOW CREATE VIEW", Fake.showCreateView("v_orders", "CREATE ALGORITHM=MERGE DEFINER=`admin`@`%` SQL SECURITY INVOKER VIEW `v_orders` AS select `orders`.`id` AS `id` from `orders` WITH CASCADED CHECK OPTION")),
        ])
        let details = try await MySQLCatalogReader(server: Fake.mysql80).mysqlDetails(of: ref, session: session)
        #expect(details.details.object.kind == .view)
        #expect(details.details.viewDefinition == "select `orders`.`id` AS `id` from `orders` WITH CASCADED CHECK OPTION")
        #expect(details.view == MySQLViewInfo(algorithm: "MERGE", definer: "admin@%", securityType: "INVOKER", checkOption: "CASCADED", isUpdatable: true,
                                              query: "select `orders`.`id` AS `id` from `orders` WITH CASCADED CHECK OPTION"))
        #expect(details.details.properties["Algorithm"] == "MERGE" && details.details.properties["Check option"] == "CASCADED")
    }

    // MARK: Routines and events

    @Test("Routines give their arguments and returns, and a procedure and function of one name stay apart: catches two routines merged into one")
    func routines() async throws {
        let session = Fake.session(rules: [
            .init("FROM information_schema.ROUTINES", Fake.table([
                ["name": "kids", "routine_type": "FUNCTION", "returns": "int", "comment": "counts", "definer": "admin@%", "security_type": "DEFINER",
                 "is_deterministic": "YES", "data_access": "READS SQL DATA", "sql_mode": "", "created": nil, "last_altered": nil, "language": "SQL"],
                ["name": "kids", "routine_type": "PROCEDURE", "returns": nil, "comment": "", "definer": "admin@%", "security_type": "INVOKER",
                 "is_deterministic": "NO", "data_access": "CONTAINS SQL", "sql_mode": "", "created": nil, "last_altered": nil, "language": "SQL"],
            ])),
            .init("FROM information_schema.PARAMETERS", Fake.table([
                ["routine": "kids", "routine_type": "FUNCTION", "position": "0", "mode": nil, "name": nil, "type": "int"],
                ["routine": "kids", "routine_type": "FUNCTION", "position": "1", "mode": "IN", "name": "pid", "type": "int"],
                ["routine": "kids", "routine_type": "PROCEDURE", "position": "1", "mode": "IN", "name": "pid", "type": "int"],
                ["routine": "kids", "routine_type": "PROCEDURE", "position": "2", "mode": "OUT", "name": "n", "type": "bigint"],
                ["routine": "kids", "routine_type": "PROCEDURE", "position": "3", "mode": "INOUT", "name": "s", "type": "varchar(20)"],
            ])),
        ])
        let infos = try await MySQLCatalogReader(server: Fake.mysql80).routineInfos(in: "shop", session: session)
        let function = try #require(infos.first { $0.routine.kind == .function })
        #expect(function.routine.arguments == "pid int" && function.routine.result == "int" && function.returns == "int" && function.isDeterministic)
        #expect(function.routine.comment == "counts" && function.parameters.count == 1)
        let procedure = try #require(infos.first { $0.routine.kind == .procedure })
        #expect(procedure.routine.arguments == "IN pid int, OUT n bigint, INOUT s varchar(20)" && procedure.routine.result.isEmpty)
        #expect(procedure.parameters.filter(\.isOutput).map(\.name) == ["n", "s"] && procedure.securityType == "INVOKER")
        #expect(function.routine.id != procedure.routine.id)
    }

    @Test("Events read their schedules, one-time or recurring, and their state: catches a disabled event shown as running")
    func events() async throws {
        let session = Fake.session(rules: [.init("FROM information_schema.EVENTS", Fake.table([
            ["name": "cleanup", "definer": "admin@%", "time_zone": "SYSTEM", "event_type": "RECURRING", "execute_at": nil, "interval_value": "1",
             "interval_field": "DAY", "starts": "2030-01-01 00:00:00", "ends": nil, "status": "DISABLED", "on_completion": "PRESERVE", "comment": "nightly",
             "body": "DELETE FROM kid WHERE price < 0", "last_executed": nil, "sql_mode": "STRICT_TRANS_TABLES"],
            ["name": "once", "definer": "admin@%", "time_zone": "+00:00", "event_type": "ONE TIME", "execute_at": "2031-01-01 00:00:00",
             "interval_value": nil, "interval_field": nil, "starts": nil, "ends": nil, "status": "ENABLED", "on_completion": "NOT PRESERVE", "comment": "",
             "body": "SELECT 1", "last_executed": nil, "sql_mode": ""],
        ]))])
        let events = try await MySQLCatalogReader(server: Fake.mysql80).events(in: "shop", session: session)
        #expect(events[0].schedule == .every(value: "1", field: "DAY", starts: "2030-01-01 00:00:00", ends: nil))
        #expect(events[0].schedule.clause == "EVERY 1 DAY STARTS '2030-01-01 00:00:00'" && events[0].schedule.summary == "Every 1 day")
        #expect(!events[0].isEnabled && events[0].preservesOnCompletion && events[0].comment == "nightly")
        #expect(events[1].schedule == .at("2031-01-01 00:00:00") && events[1].isEnabled && events[1].comment == nil)
        #expect(events[1].target == .other(kind: "event", database: "shop", schema: nil, name: "once", parent: nil))
    }

    // MARK: Definitions

    @Test("Definitions are SHOW CREATE’s statements with a semicolon, compound bodies between DELIMITER lines, read in the object’s database: catches a view qualified by another database")
    func definitions() async throws {
        let reader = MySQLCatalogReader(server: Fake.mysql80)
        let session = Fake.session(rules: [
            .init("SHOW CREATE TABLE `shop`.`orders`", in: "shop", Fake.showCreateTable("orders", Self.createOrders)),
            .init("SHOW CREATE PROCEDURE `shop`.`kids`", in: "shop", Fake.showCreateRoutine("kids", "CREATE DEFINER=`admin`@`%` PROCEDURE `kids`()\nBEGIN SELECT 1; SELECT 2; END")),
            .init("SHOW CREATE EVENT `shop`.`cleanup`", in: "shop", Fake.showCreateEvent("cleanup", "CREATE DEFINER=`admin`@`%` EVENT `cleanup` ON SCHEDULE EVERY 1 DAY DO DELETE FROM t")),
            .init("SHOW CREATE DATABASE `shop`", in: "", Fake.rows(["Database", "Create Database"], [["shop", "CREATE DATABASE `shop` /*!40100 DEFAULT CHARACTER SET utf8mb4 */"]])),
            .init("FROM information_schema.STATISTICS", Fake.table(Self.orderIndexes)),
        ])
        #expect(try await reader.definition(of: .object(Self.orders, .table), session: session) == Self.createOrders + ";\n")
        let routine = RelationalRoutine(database: "shop", schema: "", name: "kids", routineID: "PROCEDURE", kind: .procedure)
        #expect(try await reader.definition(of: .routine(routine), session: session)
            == "DELIMITER //\nCREATE DEFINER=`admin`@`%` PROCEDURE `kids`()\nBEGIN SELECT 1; SELECT 2; END//\nDELIMITER ;\n")
        #expect(try await reader.definition(of: .other(kind: "event", database: "shop", schema: nil, name: "cleanup", parent: nil), session: session)
            == "CREATE DEFINER=`admin`@`%` EVENT `cleanup` ON SCHEDULE EVERY 1 DAY DO DELETE FROM t;\n")
        #expect(try await reader.definition(of: .other(kind: "database", database: "shop", schema: nil, name: "shop", parent: nil), session: session)
            == "CREATE DATABASE `shop` /*!40100 DEFAULT CHARACTER SET utf8mb4 */;\n")
        #expect(try await reader.definition(of: .index(Self.orders, "idx_name"), session: session)
            == "CREATE INDEX `idx_name` ON `shop`.`orders` (`name`(10) DESC, `price`);\n")
        await #expect(throws: MySQLCatalogError.self) { try await reader.definition(of: .schema(database: "shop", name: "x"), session: session) }
    }

    @Test("An account’s definition leaves its password hash out and keeps an IAM user’s plugin: catches scripts that hand out password hashes")
    func accounts() {
        let user = "CREATE USER `admin`@`%` IDENTIFIED WITH 'caching_sha2_password' AS 0x24412430303524 DEFAULT ROLE `rds_superuser_role`@`%` REQUIRE NONE"
        #expect(MySQLScriptingAccounts.withoutPasswordHash(user)
            == "CREATE USER `admin`@`%` IDENTIFIED WITH 'caching_sha2_password' BY '<password, text,>' DEFAULT ROLE `rds_superuser_role`@`%` REQUIRE NONE")
        let quoted = "CREATE USER `old`@`%` IDENTIFIED WITH 'mysql_native_password' AS '*2470C0C06DEE42FD1618BB99005ADCA2EC9D1E19' REQUIRE NONE"
        #expect(MySQLScriptingAccounts.withoutPasswordHash(quoted) == "CREATE USER `old`@`%` IDENTIFIED WITH 'mysql_native_password' BY '<password, text,>' REQUIRE NONE")
        let iam = "CREATE USER `jane_iam`@`%` IDENTIFIED WITH 'AWSAuthenticationPlugin' AS 'RDS' REQUIRE SSL"
        #expect(MySQLScriptingAccounts.withoutPasswordHash(iam) == iam)
        #expect(MySQLScriptingAccounts.ifNotExists("CREATE USER `a`@`%`") == "CREATE USER IF NOT EXISTS `a`@`%`")
    }

    // MARK: Completions and counts

    @Test("The completion catalog reads databases, objects, every column and routines in four queries, with empty schemas: catches completions that offer a blank schema")
    func completionCatalog() async throws {
        let session = Fake.session(rules: [
            .init("FROM information_schema.SCHEMATA", Fake.table([["name": "shop", "character_set": "utf8mb4", "collation": "utf8mb4_0900_ai_ci", "encryption": "N"],
                                                                  ["name": "mysql", "character_set": "utf8mb4", "collation": "utf8mb4_0900_ai_ci", "encryption": "N"]])),
            .init("FROM information_schema.TABLES WHERE TABLE_SCHEMA = 'shop'", Fake.table([Fake.object("orders")])),
            .init("FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = 'shop' ORDER BY", Fake.table([Fake.column("id", position: 1, type: "int")])),
            .init("FROM information_schema.ROUTINES", Fake.empty()),
        ])
        let catalog = try await MySQLCatalogReader(server: Fake.mysql80).completionCatalog(database: "shop", session: session)
        #expect(catalog.databases == ["shop", "mysql"] && catalog.schemas.isEmpty && catalog.defaultSchemas.isEmpty)
        #expect(catalog.columns[Self.orders]?.map(\.name) == ["id"] && catalog.objects.count == 1)
        #expect(session.sentSQL.count == 4)
    }

    @Test("An exact count runs COUNT(*) with the time limit given: catches a count that runs forever on a huge table")
    func exactCount() async throws {
        let session = Fake.session(rules: [.init("SELECT COUNT(*) AS row_count FROM `shop`.`orders`", Fake.table([["row_count": "12345678901"]]))])
        let count = try await MySQLCatalogReader(server: Fake.mysql80).exactRowCount(of: Self.orders, session: session, timeout: .seconds(5))
        #expect(count == 12_345_678_901)
        #expect(session.calls.first?.options.timeout == .seconds(5))
    }
}
