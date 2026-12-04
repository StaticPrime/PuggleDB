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
        func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: "shop", schema: "", name: name) }
        #expect(byObject[ref("customers")]?.map(\.name) == ["id", "name"] && byObject[ref("orders")]?.count == 1)
        #expect(session.sentSQL.count == 1)
    }

    @Test("Columns of tables whose names differ only in how an accent is written stay each table’s own, by object and in completions: catches one table offered with the other’s columns, or with none")
    func equivalentNamesColumns() async throws {
        let (composed, decomposed) = ("caf\u{E9}", "cafe\u{301}")
        let session = Fake.session(rules: [
            .init("FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = 'shop' ORDER BY", Fake.table([
                Fake.column("b", table: decomposed, position: 1, type: "int"), Fake.column("a", table: composed, position: 1, type: "int"),
            ])),
            .init("FROM information_schema.TABLES WHERE TABLE_SCHEMA = 'shop'", Fake.table([Fake.object(decomposed), Fake.object(composed)])),
            .init("FROM information_schema.SCHEMATA", Fake.table([["name": "shop"]])),
            .init("FROM information_schema.ROUTINES", Fake.empty()),
        ])
        let reader = MySQLCatalogReader(server: Fake.mysql80)
        func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: "shop", schema: "", name: name) }
        let byObject = try await reader.columnsByObject(in: "", database: "shop", session: session)
        #expect(byObject.count == 2 && byObject[ref(composed)]?.map(\.name) == ["a"] && byObject[ref(decomposed)]?.map(\.name) == ["b"], "\(byObject)")
        let catalog = try await reader.completionCatalog(database: "shop", session: session)
        #expect(catalog.columns.count == 2 && catalog.columns[ref(composed)]?.map(\.name) == ["a"] && catalog.columns[ref(decomposed)]?.map(\.name) == ["b"],
                "\(catalog.columns)")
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

    /// A table with emoji where `information_schema` writes them in utf8mb3, as the live servers (8.0 to 26.10) answer for it:
    /// a default as “?” (which `SHOW CREATE TABLE` writes whole, in hexadecimal), and an expression, check or index part
    /// garbled (which `SHOW CREATE TABLE` writes with “????”). `w`, `h`, `fy` and `cw` hold real question marks.
    static func lostCharacterRules(quote: String) -> [Fake.Rule] {
        let text = "utf8mb4_0900_ai_ci"
        let columns = [
            Fake.column("id", position: 1, type: "int", nullable: false, key: "PRI"),
            Fake.column("a", position: 2, type: "varchar(40)", defaultValue: "a ? face", collation: text),
            Fake.column("q", position: 3, type: "varchar(40)", defaultValue: "it's \\ ?\n", collation: text),
            Fake.column("w", position: 4, type: "varchar(10)", defaultValue: "why?", collation: text),
            Fake.column("e", position: 5, type: "enum('x','?','y''z')", defaultValue: "?", collation: text),
            Fake.column("d", position: 6, type: "varchar(40)", defaultValue: "concat(_utf8mb4\\'ð\\',_utf8mb4\\'x\\')", extra: "DEFAULT_GENERATED", collation: text),
            Fake.column("g", position: 7, type: "varchar(80)", extra: "VIRTUAL GENERATED", collation: text, generation: "concat(`a`,_utf8mb4\\'ð\\')"),
            Fake.column("h", position: 8, type: "varchar(80)", extra: "VIRTUAL GENERATED", collation: text, generation: "concat(`a`,_utf8mb4\\'?\\')"),
        ]
        let indexes = [
            Fake.indexPart("PRIMARY", column: "id", unique: true), Fake.indexPart("fx", column: nil, expression: "concat(`a`,_utf8mb4\\'ð\\')"),
            Fake.indexPart("fy", column: "w"), Fake.indexPart("fy", seq: 2, column: nil, collation: "D", expression: "concat(`a`,_utf8mb4\\'?\\')"),
        ]
        func name(_ name: String) -> String { quote + name + quote }
        let create = """
            CREATE TABLE \(name("orders")) (
              \(name("id")) int NOT NULL,
              \(name("a")) varchar(40) DEFAULT 0x6120F09F99822066616365,
              \(name("q")) varchar(40) DEFAULT 0x69742773205C20F09F99820A,
              \(name("w")) varchar(10) DEFAULT 'why?',
              \(name("e")) enum('x','?','y''z') DEFAULT 0xF09F9982,
              \(name("d")) varchar(40) DEFAULT (concat(_utf8mb4'????',_utf8mb4'x')),
              \(name("g")) varchar(80) GENERATED ALWAYS AS (concat(`a`,_utf8mb4'????')) VIRTUAL,
              \(name("h")) varchar(80) GENERATED ALWAYS AS (concat(`a`,_utf8mb4'?')) VIRTUAL,
              PRIMARY KEY (\(name("id"))),
              KEY \(name("fx")) ((concat(`a`,_utf8mb4'????'))),
              KEY \(name("fy")) (\(name("w")),(concat(`a`,_utf8mb4'?')) DESC),
              CONSTRAINT \(name("ck")) CHECK ((`a` <> _utf8mb4'????')),
              CONSTRAINT \(name("cw")) CHECK ((`w` <> _utf8mb4'?'))
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci
            """
        var rules = detailRules(indexes: indexes, columns: columns)
        rules.insert(contentsOf: [
            .init("SHOW CREATE TABLE", Fake.showCreateTable("orders", create)),
            .init("information_schema.CHECK_CONSTRAINTS", Fake.table([["name": "ck", "enforced": "YES", "check_clause": "(`a` <> _utf8mb4\\'ð\\')"],
                                                                      ["name": "cw", "enforced": "YES", "check_clause": "(`w` <> _utf8mb4\\'?\\')"]])),
            .init("JOIN information_schema.REFERENTIAL_CONSTRAINTS", Fake.empty()), .init("WHERE REFERENCED_TABLE_SCHEMA", Fake.empty()),
        ], at: 0)
        return rules
    }

    @Test("A default with emoji, which information_schema gives as “?”, is read whole from SHOW CREATE TABLE and kept by a change planned from it; an expression, check, index part or ENUM label MySQL gives back without its emoji is marked and refused rather than written back: catches a comment change that saves a default as “a ? face”",
          arguments: ["`", "\""])
    func lostCharacters(_ quote: String) async throws {
        let details = try await MySQLCatalogReader(server: Fake.mysql80).mysqlDetails(of: Self.orders, session: Fake.session(rules: Self.lostCharacterRules(quote: quote)))
        let table = details.details
        func column(_ name: String) throws -> RelationalColumnInfo { try #require(table.columns.first { $0.name == name }) }
        let lost = "\u{FFFD}"
        #expect(try column("a").defaultExpression == "'a 🙂 face'")
        #expect(try column("q").defaultExpression == MySQLCatalogText.scriptLiteral("it's \\ 🙂\n"))
        #expect(try column("w").defaultExpression == "'why?'")
        #expect(try column("e").defaultExpression == "'🙂'" && details.columnFacts.first { $0.name == "e" }?.defaultValue == "🙂")
        #expect(try column("d").defaultExpression == "(concat(_utf8mb4'\(lost)',_utf8mb4'x'))")
        #expect(try column("g").computedExpression == "concat(`a`,_utf8mb4'\(lost)')")
        #expect(try column("h").computedExpression == "concat(`a`,_utf8mb4'?')")
        #expect(table.indexes.first { $0.name == "fx" }?.keys == [RelationalIndexKey(column: "concat(`a`,_utf8mb4'\(lost)')", isExpression: true)])
        #expect(table.indexes.first { $0.name == "fy" }?.keys.last == RelationalIndexKey(column: "concat(`a`,_utf8mb4'?')", isDescending: true, isExpression: true))
        let ck = try #require(table.constraints.first { $0.name == "ck" })
        #expect(ck.definition == "(`a` <> _utf8mb4'\(lost)')" && table.constraints.first { $0.name == "cw" }?.definition == "(`w` <> _utf8mb4'?')")

        // A change planned from them keeps what was read whole, and refuses before anything changes where it wasn’t.
        func plan(_ edits: [RelationalTableEdit]) -> [String] { MySQLAlterPlanner.plan(edits, for: table, server: Fake.mysql80).statements }
        func refused(_ statements: [String]) -> Bool { statements.first?.hasPrefix("SIGNAL SQLSTATE '45000'") == true }
        for (name, kept) in [("a", "DEFAULT 'a 🙂 face'"), ("q", "DEFAULT " + MySQLCatalogText.scriptLiteral("it's \\ 🙂\n")), ("w", "DEFAULT 'why?'"),
                             ("h", "GENERATED ALWAYS AS (concat(`a`,_utf8mb4'?')) VIRTUAL")] {
            let statements = plan([.setComment(column: name, text: "note")])
            #expect(!refused(statements) && statements.last?.contains(kept) == true, "\(name): \(statements)")
        }
        for name in ["d", "g", "e"] {
            let statements = plan([.setComment(column: name, text: "note")])
            #expect(refused(statements), "\(name): \(statements)")
        }
        var retyped = MySQLDDLStatements.draft(of: try column("e"))
        retyped.type = "enum('x','🙂','y''z')"
        #expect(!refused(plan([.alterColumn(name: "e", draft: retyped)])))
        // A label typed as “?” in a new column is the person’s own.
        #expect(!refused(plan([.addColumn(RelationalColumnDraft(name: "z", type: "enum('?','x')", collation: "utf8mb4_0900_ai_ci"))])))
        #expect(refused(plan([.dropConstraint(name: "ck"), .addConstraint(RelationalConstraintDraft(name: "ck", kind: .check, expression: ck.definition))])))
        let fx = RelationalIndexDraft(name: "fx2", keys: table.indexes.first { $0.name == "fx" }?.keys ?? [])
        #expect(refused(plan([.addIndex(fx)])))

        // Duplicate Table’s statements refuse them too.
        let dialect = MySQLDialect(server: Fake.mysql80)
        let copy = RelationalObjectRef(database: "shop", schema: "", name: "orders_copy")
        #expect(!refused(dialect.createTable(copy, columns: [MySQLDDLStatements.draft(of: try column("id")), MySQLDDLStatements.draft(of: try column("a"))], comment: "")))
        #expect(refused(dialect.createTable(copy, columns: [MySQLDDLStatements.draft(of: try column("d"))], comment: "")))
        #expect(refused(dialect.createTable(copy, columns: [MySQLDDLStatements.draft(of: try column("e"))], comment: "")))
        #expect(!refused(dialect.createTable(copy, columns: [RelationalColumnDraft(name: "e", type: "enum('x','?')", collation: "latin1_swedish_ci")], comment: "")))
        #expect(refused(dialect.addColumn(MySQLDDLStatements.draft(of: try column("g")), to: copy)))
        #expect(refused(dialect.addConstraint(RelationalConstraintDraft(name: "ck2", kind: .check, expression: ck.definition), to: copy)))
        #expect(refused(dialect.createIndex(fx, on: copy)))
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

    @Test("A view’s query keeps an emoji: it’s read from SHOW CREATE VIEW, never from information_schema’s text, which gives one as “?”: catches a view shown with question marks")
    func viewQueryWhole() async throws {
        let ref = RelationalObjectRef(database: "shop", schema: "", name: "v_faces")
        let query = "select '\u{1F642}' AS `face`,`orders`.`id` AS `id` from `orders`"
        let session = Fake.session(rules: [
            .init("information_schema_stats_expiry", Fake.ok),
            .init("AVG_ROW_LENGTH", Fake.table([Fake.object("v_faces", type: "VIEW")])),
            .init("FROM information_schema.COLUMNS", Fake.table([Fake.column("face", table: "v_faces", position: 1, type: "varchar(1)", nullable: false),
                                                                 Fake.column("id", table: "v_faces", position: 2, type: "bigint unsigned", nullable: false)])),
            .init("FROM information_schema.VIEWS", Fake.table([["check_option": "NONE", "is_updatable": "NO", "definer": "admin@%", "security_type": "DEFINER",
                                                                "view_definition": "select '?' AS `face`,`orders`.`id` AS `id` from `orders`"]])),
            .init("SHOW CREATE VIEW", Fake.showCreateView("v_faces", "CREATE ALGORITHM=UNDEFINED DEFINER=`admin`@`%` SQL SECURITY DEFINER VIEW `v_faces` AS " + query)),
        ])
        let details = try await MySQLCatalogReader(server: Fake.mysql80).mysqlDetails(of: ref, session: session)
        #expect(details.view?.query == query && details.details.viewDefinition == query, "\(details.view?.query ?? "none")")
        #expect(!session.sentSQL.contains { $0.contains("VIEW_DEFINITION") })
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

    @Test("A trigger’s or an event’s body that information_schema gives with “?” is read whole from SHOW CREATE, and only then: catches the explorer showing an emoji as “?”, or every trigger paying for a SHOW CREATE")
    func wholeBodies() async throws {
        var rules = Self.detailRules()
        rules.insert(contentsOf: [
            .init("FROM information_schema.TRIGGERS", Fake.table([
                ["name": "trg_bi", "table_name": "orders", "event": "INSERT", "timing": "BEFORE", "action_order": "1", "body": "SET NEW.name = trim(NEW.name)",
                 "definer": "admin@%", "sql_mode": "STRICT_TRANS_TABLES", "created": "2026-12-01 10:00:00.00"],
                ["name": "trg_face", "table_name": "orders", "event": "INSERT", "timing": "BEFORE", "action_order": "2",
                 "body": "SET NEW.name = concat(NEW.name, ' ?')", "definer": "admin@%", "sql_mode": "STRICT_TRANS_TABLES", "created": "2026-12-01 10:00:00.00"],
            ])),
            .init("SHOW CREATE TRIGGER `shop`.`trg_face`", Fake.showCreateTrigger("trg_face", "CREATE DEFINER=`admin`@`%` TRIGGER `trg_face` BEFORE INSERT ON `orders` "
                + "FOR EACH ROW SET NEW.name = concat(NEW.name, ' \u{1F642}')")),
            .init("FROM information_schema.EVENTS", respond: { sql, _ in
                let name = sql.contains("'tidy'") ? "tidy" : "greet"
                return Fake.table([["name": name, "definer": "admin@%", "time_zone": "SYSTEM", "event_type": "RECURRING", "execute_at": nil, "interval_value": "1",
                                    "interval_field": "DAY", "starts": "2030-01-01 00:00:00", "ends": nil, "status": "ENABLED", "on_completion": "NOT PRESERVE",
                                    "comment": "", "body": name == "tidy" ? "DELETE FROM kid WHERE price < 0" : "INSERT INTO log VALUES ('?')",
                                    "last_executed": nil, "sql_mode": "STRICT_TRANS_TABLES"]])
            }),
            .init("SHOW CREATE EVENT `shop`.`greet`", Fake.showCreateEvent("greet", "CREATE DEFINER=`admin`@`%` EVENT `greet` ON SCHEDULE EVERY 1 DAY "
                + "STARTS '2030-01-01 00:00:00' ON COMPLETION NOT PRESERVE ENABLE COMMENT 'do it?' DO INSERT INTO log VALUES ('\u{1F642}')")),
        ], at: 0)
        let session = Fake.session(rules: rules)
        let reader = MySQLCatalogReader(server: Fake.mysql80)
        let details = try await reader.mysqlDetails(of: Self.orders, session: session)
        #expect(details.triggers.map(\.body) == ["SET NEW.name = trim(NEW.name)", "SET NEW.name = concat(NEW.name, ' \u{1F642}')"], "\(details.triggers.map(\.body))")
        #expect(details.details.triggers.last?.definition.hasSuffix("FOR EACH ROW SET NEW.name = concat(NEW.name, ' \u{1F642}')") == true)
        let greet = try await reader.event(named: "greet", in: "shop", session: session)
        let tidy = try await reader.event(named: "tidy", in: "shop", session: session)
        #expect(greet.body == "INSERT INTO log VALUES ('\u{1F642}')" && tidy.body == "DELETE FROM kid WHERE price < 0", "\(greet.body) / \(tidy.body)")
        #expect(session.sentSQL.filter { $0.hasPrefix("SHOW CREATE TRIGGER") || $0.hasPrefix("SHOW CREATE EVENT") }
            == ["SHOW CREATE TRIGGER `shop`.`trg_face`", "SHOW CREATE EVENT `shop`.`greet`"], "\(session.sentSQL.filter { $0.hasPrefix("SHOW CREATE") })")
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

    // MARK: Canonically equivalent names

    @Test("Names that are canonically equivalent (é, and e with U+0301), two objects to MySQL, stay two: in the explorer’s nodes, a table’s indexes, foreign keys, references and index sizes, and routines’ parameters: catches one index or table shown for two, or two merged into one")
    func equivalentNames() async throws {
        let names = ["\u{E9}", "e\u{301}"]
        // The explorer’s nodes have an id each.
        let database = MySQLExplorerNodes.database("shop", system: false, showsAllDatabases: false)
        let tables = names.map { MySQLExplorerNodes.object(RelationalObject(ref: RelationalObjectRef(database: "shop", schema: "", name: $0), kind: .table), under: database) }
        #expect(tables[0].id != tables[1].id && Set(tables.map(\.id)).count == 2)
        let columns = names.map { MySQLExplorerNodes.item(.column, [$0], under: tables[0], title: $0) }
        #expect(columns[0].id != columns[1].id && Set(columns.map(\.id)).count == 2)
        #expect(MySQLExplorerNodes.databasesFolder.id.unicodeScalars.allSatisfy(\.isASCII) && tables.allSatisfy { $0.id.unicodeScalars.allSatisfy(\.isASCII) })
        // A table’s indexes and foreign keys, and the keys that refer to it.
        let rows = { (values: [[String: String?]]) in values.map(MySQLCatalogRow.init) }
        let indexes = MySQLCatalogKeys.indexes(rows([Fake.indexPart(names[0], column: "a"), Fake.indexPart(names[1], column: "b")]), table: Self.orders, isInnoDB: true)
        #expect(indexes.count == 2 && indexes.map { $0.index.keys.map(\.column) } == [["a"], ["b"]])
        let keys = MySQLCatalogKeys.foreignKeys(rows([Fake.foreignKey(names[0], column: "a", referencedTable: "x", referencedColumn: "id"),
                                                      Fake.foreignKey(names[1], column: "b", referencedTable: "y", referencedColumn: "id")]), table: Self.orders)
        #expect(keys.count == 2 && keys.map(\.columns) == [["a"], ["b"]])
        let references = MySQLCatalogKeys.references(rows(names.map { ["table_schema": "shop", "table_name": $0, "name": "fk", "column_name": "o", "referenced_column": "id",
                                                                       "position": "1"] }))
        #expect(references.count == 2)
        let targets = MySQLCatalogColumns.references([RelationalConstraint(name: "k1", kind: .foreignKey, columns: [names[0]], definition: "",
                                                                           foreignKey: RelationalForeignKeyTarget(table: Self.ref("x"), columns: ["id"])),
                                                      RelationalConstraint(name: "k2", kind: .foreignKey, columns: [names[1]], definition: "",
                                                                           foreignKey: RelationalForeignKeyTarget(table: Self.ref("y"), columns: ["id"]))])
        #expect(names.map { MySQLCatalogColumns.reference(of: $0, in: targets)?.table.name } == ["x", "y"])
        // Their sizes, through a table’s details.
        var rules = Self.detailRules(indexes: [Fake.indexPart(names[0], column: "id"), Fake.indexPart(names[1], column: "price")])
        rules.insert(.init("innodb_index_stats", Fake.table([["index_name": names[0], "bytes": "16384"], ["index_name": names[1], "bytes": "32768"]])), at: 0)
        let details = try await MySQLCatalogReader(server: Fake.mysql80).mysqlDetails(of: Self.orders, session: Fake.session(rules: rules))
        #expect(details.details.indexes.map(\.size) == [16384, 32768])
        // Two procedures’ parameters.
        let parameters = MySQLCatalogReader.parametersByRoutine(rows(names.enumerated().map { ["routine": $1, "routine_type": "PROCEDURE", "position": "1",
                                                                                                "mode": "IN", "name": "p\($0)", "type": "int"] }))
        #expect(names.map { MySQLCatalogReader.parameters(of: $0, kind: "PROCEDURE", in: parameters).map(\.name) } == [["p0"], ["p1"]])
    }

    static func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: "shop", schema: "", name: name) }
}
